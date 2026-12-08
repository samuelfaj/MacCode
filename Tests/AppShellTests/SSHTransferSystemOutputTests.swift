import AppKit
import Darwin
import XCTest
@testable import AppShell
import CoreModel
@testable import SocketServer
@testable import Surfaces

/// WHY: an scp result is arbitrary-size. It must stream through the terminal's
/// single system-output source, and a busy terminal must refuse before scp runs.
@MainActor
final class SSHTransferSystemOutputTests: XCTestCase {
    private struct NoopSSHPasswordStore: SSHPasswordStoring {
        func save(account: String, password: String) {}
        func load(account: String) -> String? { nil }
        func delete(account: String) {}
    }

    private final class TerminalBackedTransferSurface: NSObject, SSHTransferSurface {
        let descriptor = SurfaceDescriptor(
            type: .ssh, title: "scp stream", metadata: ["workspace": WorkspaceID().value.uuidString])
        let view = NSView()
        let sshTransferProfile: SSHHostProfile? = SSHHostProfile(label: "T", destination: "example.invalid")
        let terminal: TerminalSurface
        var transferTerminal: TerminalSurface? { terminal }

        init(terminal: TerminalSurface) { self.terminal = terminal }
        var isBusy: Bool { false }
        func focus() {}
        func unfocus() {}
        func close() { terminal.close() }
        func sendText(_ text: String) {}
        func readText() -> String { terminal.readText() }
        func snapshot() -> [String: String] { [:] }
        func appendSystemText(_ raw: String) { terminal.appendSystemText(raw) }
    }

    private final class RunCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private static let eightMiB = String(repeating: "x", count: 8 * 1024 * 1024 - 1) + "\n"

    private func makeFixture(
        counter: RunCounter,
        commandRunner: AppCommandRouter.SSHCommandRunner? = nil
    ) throws -> (AppCommandRouter, TerminalBackedTransferSurface) {
        let context = try AppContext(
            channel: .debug,
            appSupportOverride: NSTemporaryDirectory() + "RC2SCPStream-" + UUID().uuidString
        )
        let router = AppCommandRouter(
            context: context,
            sshPasswordStore: NoopSSHPasswordStore(),
            sshCommandRunner: commandRunner ?? { _, _, _ in
                counter.bump()
                return (exitCode: 0, output: Self.eightMiB)
            }
        )
        context.router = router
        let terminal = try TerminalSurface(
            workspaceID: WorkspaceID(),
            title: "scp terminal",
            launch: .sshPlaceholder(cwd: NSTemporaryDirectory())
        )
        let surface = TerminalBackedTransferSurface(terminal: terminal)
        SurfaceRegistry.shared.register(surface)
        return (router, surface)
    }

    override func tearDown() {
        let surfaces = SurfaceRegistry.shared.all()
        surfaces.forEach { $0.close() }
        surfaces.forEach { SurfaceRegistry.shared.unregister($0.descriptor.id) }
        super.tearDown()
    }

    private func waitForStreamEnd(_ terminal: TerminalSurface) async {
        let deadline = Date().addingTimeInterval(30)
        while terminal.systemOutputOwnedForTesting, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(terminal.systemOutputOwnedForTesting)
    }

    func testSyncTransferStreamsEightMiBResultThenCompletionNotice() async throws {
        let counter = RunCounter()
        let (router, surface) = try makeFixture(counter: counter)
        let result = try router.sshTransferUpload(
            surface: surface.descriptor.id, localPath: "/tmp/a", remotePath: "/tmp/b")
        XCTAssertEqual(result.objectValue?["ok"], .bool(true))
        XCTAssertEqual(result.objectValue?["output"]?.stringValue?.utf8.count, Self.eightMiB.utf8.count)
        await waitForStreamEnd(surface.terminal)
        XCTAssertTrue(surface.terminal.readText().contains("[ssh upload completed]"))
        XCTAssertFalse(surface.terminal.runtimeHealth().outputPartial)
    }

    func testBusyTerminalRefusesSyncTransferBeforeTheCommandRuns() async throws {
        let counter = RunCounter()
        let (router, surface) = try makeFixture(counter: counter)
        let held = try XCTUnwrap(surface.terminal.reserveSystemOutput())
        XCTAssertThrowsError(try router.sshTransferUpload(
            surface: surface.descriptor.id, localPath: "/tmp/a", remotePath: "/tmp/b")
        ) { error in
            XCTAssertEqual((error as? JSONRPCError)?.code, -32021)
        }
        XCTAssertEqual(counter.count, 0, "scp must not run when the output slot is taken")
        held.cancel()
    }

    func testAsyncTransferNeverRunsAfterItsTargetIsRemovedWhileWaitingForAdmission() async throws {
        let counter = RunCounter()
        let (router, surface) = try makeFixture(counter: counter)
        let held = try XCTUnwrap(surface.terminal.reserveSystemOutput())
        let id = surface.descriptor.id
        let task = Task { @MainActor in
            try await router.sshTransferDownloadAsync(surface: id, remotePath: "/tmp/b", localPath: "/tmp/a")
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(counter.count, 0)
        SurfaceRegistry.shared.unregister(id)
        surface.close()
        do {
            _ = try await task.value
            XCTFail("a removed target must never become an admitted legacy fallback")
        } catch {
            XCTAssertEqual(error as? LayoutError, .surfaceNotFound)
        }
        XCTAssertEqual(counter.count, 0)
        held.cancel()
    }

    func testAsyncTransferWaitsForAdmissionThenStreamsOnce() async throws {
        let counter = RunCounter()
        let (router, surface) = try makeFixture(counter: counter)
        let held = try XCTUnwrap(surface.terminal.reserveSystemOutput())
        let id = surface.descriptor.id
        let task = Task { @MainActor in
            try await router.sshTransferDownloadAsync(surface: id, remotePath: "/tmp/b", localPath: "/tmp/a")
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(counter.count, 0, "no result may be produced while admission is pending")
        held.cancel()
        let result = try await task.value
        XCTAssertEqual(result.objectValue?["ok"], .bool(true))
        XCTAssertEqual(counter.count, 1)
        await waitForStreamEnd(surface.terminal)
        XCTAssertTrue(surface.terminal.readText().contains("[ssh download completed]"))
    }

    // WHY: Cancel Transfer must stop the scp process. Before the fix scp ran to the
    // end, the file still landed, and the app announced "completed" for a transfer
    // the user had cancelled.
    func testCancelledAsyncTransferTerminatesScpAndPublishesNoCompletion() async throws {
        let launched = PIDRecorder()
        let runner = makeSleepingScpRunner(launched: launched)
        let events = EventRecorder()
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { events.append($0) }
        defer { EventBus.shared.unsubscribe(token) }
        let (router, surface) = try makeFixture(counter: RunCounter(), commandRunner: runner)
        defer {
            if let pid = launched.value, kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
        let id = surface.descriptor.id
        let transfer = Task { @MainActor in
            try await router.sshTransferDownloadAsync(surface: id, remotePath: "/tmp/b", localPath: "/tmp/a")
        }
        let launchDeadline = Date().addingTimeInterval(10)
        while launched.value == nil, Date() < launchDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let scpPID = try XCTUnwrap(launched.value, "the fake scp must launch before the cancel")

        transfer.cancel()
        let killDeadline = Date().addingTimeInterval(2)
        while kill(scpPID, 0) == 0, Date() < killDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotEqual(kill(scpPID, 0), 0, "cancel must terminate scp within 2 s")

        do {
            _ = try await transfer.value
            XCTFail("a cancelled transfer must not resolve as a successful result")
        } catch {
            XCTAssertTrue(error is CancellationError, "got \(error)")
        }
        XCTAssertFalse(events.kinds.contains("ssh.transfer.completed"), "a cancelled transfer must not announce completion")
        let finished = events.payloads(kind: "ssh.transfer.finished")
        XCTAssertEqual(finished.count, 1)
        XCTAssertEqual(finished.first?.objectValue?["result"], .string("cancelled"))
    }

    // WHY: the cancel path must not change a normal transfer: an scp that exits 0
    // still lands the file and must keep announcing completion.
    func testUncancelledTransferStillPublishesCompletion() async throws {
        let events = EventRecorder()
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { events.append($0) }
        defer { EventBus.shared.unsubscribe(token) }
        let (router, surface) = try makeFixture(counter: RunCounter(), commandRunner: { _, _, _ in (exitCode: 0, output: "") })
        let result = try await router.sshTransferDownloadAsync(surface: surface.descriptor.id, remotePath: "/tmp/b", localPath: "/tmp/a")
        XCTAssertEqual(result.objectValue?["ok"], .bool(true))
        XCTAssertEqual(events.kinds.filter { $0 == "ssh.transfer.completed" }.count, 1)
        XCTAssertEqual(events.kinds.filter { $0 == "ssh.transfer.finished" }.count, 0)
    }

    /// Fake scp: a real child that sleeps until terminated, reporting its pid through `launched`.
    private func makeSleepingScpRunner(launched: PIDRecorder) -> AppCommandRouter.SSHCommandRunner {
        { _, _, _ in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "exec sleep 30"]
            try process.run()
            launched.set(process.processIdentifier)
            SSHTransferProcessHandle.current?.attach(process)
            process.waitUntilExit()
            SSHTransferProcessHandle.current?.detach()
            return (exitCode: process.terminationStatus, output: "")
        }
    }

    // WHY: closing an SSH tab must stop its running scp. Before the fix the close
    // path left the transfer running, so the file still landed and the app then
    // announced "completed" for a tab the user had closed.
    func testClosingSSHTabTerminatesRunningScpAndPublishesNoCompletion() async throws {
        let launched = PIDRecorder()
        let events = EventRecorder()
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { events.append($0) }
        defer { EventBus.shared.unsubscribe(token) }
        let (router, _) = try makeFixture(counter: RunCounter(), commandRunner: makeSleepingScpRunner(launched: launched))
        let ssh = try SSHSurface(workspaceID: WorkspaceID(), cwd: NSTemporaryDirectory(), title: "ssh", router: router)
        ssh.selectHostForTesting(SSHHostProfile(label: "T", destination: "example.invalid"))
        SurfaceRegistry.shared.register(ssh)
        defer {
            SurfaceRegistry.shared.unregister(ssh.descriptor.id)
            if let pid = launched.value, kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }

        ssh.runTransferForTesting(upload: false, localPath: "/tmp/a", remotePath: "/tmp/b")
        let launchDeadline = Date().addingTimeInterval(10)
        while launched.value == nil, Date() < launchDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let scpPID = try XCTUnwrap(launched.value, "the fake scp must launch before the tab closes")

        ssh.closeAndDeletePersistedHistory()
        let killDeadline = Date().addingTimeInterval(2)
        while kill(scpPID, 0) == 0, Date() < killDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotEqual(kill(scpPID, 0), 0, "closing the tab must terminate scp within 2 s")

        let rowDeadline = Date().addingTimeInterval(5)
        while ssh.cancelledCountForTesting == 0, Date() < rowDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(ssh.cancelledCountForTesting, 1, "the transfer row must end Cancelled, not completed")
        XCTAssertFalse(events.kinds.contains("ssh.transfer.completed"), "a closed tab must not announce completion")
        XCTAssertEqual(events.payloads(kind: "ssh.transfer.finished").first?.objectValue?["result"], .string("cancelled"))
    }
}

private final class PIDRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: pid_t?

    var value: pid_t? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ pid: pid_t) {
        lock.lock()
        stored = pid
        lock.unlock()
    }
}

private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [EventBus.Event] = []

    func append(_ event: EventBus.Event) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    var kinds: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage.map { $0.kind }
    }

    func payloads(kind: String) -> [JSONValue] {
        lock.lock()
        defer { lock.unlock() }
        return storage.filter { $0.kind == kind }.map { $0.payload }
    }
}

extension SSHTransferSystemOutputTests {
    func testCreateOnlyTransferNeverReplacesAnOccupiedDestinationOnRetry() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let bytes = Data((0...255).map(UInt8.init))
        try bytes.write(to: source)
        for upload in [true, false] {
            let dest = root.appendingPathComponent("a 'quoted' file " + String(upload))
            let local = upload ? source : dest, remote = upload ? dest : source
            let args = SSHGuardedTransfer.arguments(upload: upload, local: local.path, remote: remote.path,
                                                    profile: SSHHostProfile(label: "fixture", destination: "unused.invalid"))
            let sshIndex = try XCTUnwrap(args.firstIndex(of: "/usr/bin/ssh"))
            func run() throws -> Int32 {
                try AppCommandRouter.runCommandBlocking(executable: "/usr/bin/python3",
                    arguments: Array(args[..<sshIndex]) + ["/bin/sh", "-c"], password: nil).exitCode
            }
            XCTAssertEqual(try run(), 0)
            XCTAssertEqual(try Data(contentsOf: dest), bytes)
            let edited = Data("independent edit".utf8)
            try edited.write(to: dest)
            XCTAssertEqual(try run(), 73)
            XCTAssertEqual(try Data(contentsOf: dest), edited)
            try FileManager.default.removeItem(at: dest)
            try FileManager.default.createSymbolicLink(at: dest, withDestinationURL: source)
            XCTAssertEqual(try run(), 73)
            XCTAssertEqual(try Data(contentsOf: source), bytes)
        }
    }

    func testGuardedPublicationRejectsLateCollisionAndIncompleteInput() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let program = SSHGuardedTransfer.endpoint + #"""

import io
path = sys.argv[1]
packet = b'RCF1' + (1).to_bytes(8, 'big') + b'a' + hashlib.sha256(b'a').digest()
try: receive(path, io.BytesIO(packet[:-1]), lambda: True)
except ValueError: pass
else: raise AssertionError('incomplete file published')
assert not os.path.lexists(path)
def race():
    with open(path, 'xb') as other: other.write(b'other')
    return True
try: receive(path, io.BytesIO(packet), race)
except FileExistsError: pass
else: raise AssertionError('late destination overwritten')
"""#
        let dest = root.appendingPathComponent("destination")
        let result = try AppCommandRouter.runCommandBlocking(executable: "/usr/bin/python3", arguments: ["-I", "-c", program, dest.path], password: nil)
        XCTAssertEqual(result.exitCode, 0, result.output)
        XCTAssertEqual(try Data(contentsOf: dest), Data("other".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["destination"])
    }
}
