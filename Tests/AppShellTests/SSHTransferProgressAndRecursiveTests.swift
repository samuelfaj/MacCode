import AppKit
import XCTest
@testable import AppShell
@testable import CoreModel
@testable import SocketServer
@testable import Surfaces

// P1: SSH transfer progress parsing, recursive (folder) scp argv building, the
// large-tree confirm policy, and the cooperative per-row cancel flow.
//
// The progress parser, recursive-command builder, and large-tree policy are pure
// (non-MainActor) so they are tested directly. The cancel/progress queue logic
// lives on the @MainActor surface and is tested via its testing accessors with a
// nil router (no network).

final class SSHTransferProgressParserTests: XCTestCase {
    // WHY: scp emits one rewritten stderr line per file like
    // "bigfile.iso  23%  118MB  5.8MB/s  01:23 ETA". The per-row progress bar is
    // only meaningful if we extract the percent (and ideally the byte count)
    // from that exact shape. A regression that stopped reading the percent token
    // would fail here.
    func testParsesTypicalScpProgressLine() {
        let sample = SSHTransferProgressParser.parse("bigfile.iso    23%  118MB   5.8MB/s   01:23 ETA")
        XCTAssertEqual(sample?.percent, 23)
        XCTAssertEqual(sample?.bytes, Int64(118 * 1_048_576))
    }

    // WHY: 100% completion must be representable so the bar can reach full;
    // off-by-one bounds (e.g. rejecting 100) would leave transfers visually stuck.
    func testParsesHundredPercent() {
        XCTAssertEqual(SSHTransferProgressParser.parse("f.dat 100% 4096KB 9.0MB/s 00:00")?.percent, 100)
    }

    // WHY: scp rewrites the line via carriage returns; a buffered read can hand us
    // several samples joined by \r. We must surface the freshest (last) one, not
    // the stale leading one, or the bar would lag/jump backward.
    func testTakesFreshestSampleFromCarriageReturnBuffer() {
        let buffered = "f 10%  10MB 1MB/s 00:09\rf 60%  60MB 1MB/s 00:04"
        XCTAssertEqual(SSHTransferProgressParser.parse(buffered)?.percent, 60)
    }

    // WHY: banners, host-key notices, and error text must NOT be misread as
    // progress, or the row would show garbage percentages. nil = "leave the row
    // untouched".
    func testNonProgressLinesReturnNil() {
        XCTAssertNil(SSHTransferProgressParser.parse("Warning: Permanently added 'host' to known hosts."))
        XCTAssertNil(SSHTransferProgressParser.parse("Permission denied (publickey,password)."))
        XCTAssertNil(SSHTransferProgressParser.parse(""))
    }

    // WHY: a stray token ending in '%' that isn't a real 0..100 percent (e.g. a
    // file literally named "50%off") must not be accepted as progress.
    func testRejectsOutOfRangeOrNonNumericPercent() {
        XCTAssertNil(SSHTransferProgressParser.parse("weird 250% token"))
        XCTAssertNil(SSHTransferProgressParser.parse("file abc% token"))
    }

    // WHY: scp size tokens come in several units; the byte conversion underlies
    // any future byte-accurate reporting, so each unit must convert correctly.
    func testByteCountUnitConversion() {
        XCTAssertEqual(SSHTransferProgressParser.parseByteCount("1024KB"), 1_048_576)
        XCTAssertEqual(SSHTransferProgressParser.parseByteCount("2MB"), 2_097_152)
        XCTAssertEqual(SSHTransferProgressParser.parseByteCount("1GB"), 1_073_741_824)
        XCTAssertEqual(SSHTransferProgressParser.parseByteCount("512"), 512)
        XCTAssertNil(SSHTransferProgressParser.parseByteCount("notasize"))
    }
}

final class SSHRecursiveTransferCommandTests: XCTestCase {
    private func profile(
        destination: String = "user@example.com",
        port: Int? = nil,
        identityFile: String? = nil,
        options: [String] = []
    ) -> SSHHostProfile {
        SSHHostProfile(label: "h", destination: destination, port: port, identityFile: identityFile, options: options)
    }

    // WHY: the shared scp helpers omit "-r", so folder transfers silently no-op.
    // The whole point of this builder is to inject "-r" and order source/dest for
    // an UPLOAD. If "-r" is dropped or the operands are swapped, recursive upload
    // breaks; this pins both.
    func testUploadArgvIsRecursiveAndOrderedLocalThenRemote() {
        let args = SSHRecursiveTransferCommand.scpRecursiveArguments(
            profile: profile(),
            upload: true,
            localPath: "/tmp/dir",
            remotePath: "/srv/app"
        )
        XCTAssertTrue(args.contains("-r"), "recursive flag missing => folder copy no-ops")
        XCTAssertEqual(args.suffix(2), ["/tmp/dir", "user@example.com:/srv/app"])
    }

    // WHY: download must reverse the operand order (remote source -> local dest);
    // a swap would upload an empty/nonexistent local path over the remote tree.
    func testDownloadArgvIsRecursiveAndOrderedRemoteThenLocal() {
        let args = SSHRecursiveTransferCommand.scpRecursiveArguments(
            profile: profile(),
            upload: false,
            localPath: "/tmp/dest",
            remotePath: "/srv/app"
        )
        XCTAssertTrue(args.contains("-r"))
        XCTAssertEqual(args.suffix(2), ["user@example.com:/srv/app", "/tmp/dest"])
    }

    // WHY: scp uses uppercase "-P" for port (ssh uses lowercase). Identity and
    // -o options must also be forwarded, or recursive transfers to non-default
    // ports / keyed hosts would fail where single-file transfers succeed.
    func testForwardsPortIdentityAndOptions() {
        let args = SSHRecursiveTransferCommand.scpRecursiveArguments(
            profile: profile(port: 2222, identityFile: "/home/k/id_ed25519", options: ["Compression=yes"]),
            upload: true,
            localPath: "/a",
            remotePath: "/b"
        )
        XCTAssertEqual(adjacent(args, flag: "-P"), "2222")
        XCTAssertEqual(adjacent(args, flag: "-i"), "/home/k/id_ed25519")
        XCTAssertEqual(adjacent(args, flag: "-o"), "ConnectTimeout=6")
        XCTAssertTrue(args.contains("Compression=yes"))
    }

    private func adjacent(_ args: [String], flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}

@MainActor
final class SSHFolderUploadArgvTests: XCTestCase {
    private struct NoopSSHPasswordStore: SSHPasswordStoring {
        func save(account: String, password: String) {}
        func load(account: String) -> String? { nil }
        func delete(account: String) {}
    }

    private final class ArgvCapture: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [[String]] = []
        func record(_ args: [String]) { lock.lock(); stored.append(args); lock.unlock() }
        var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private final class TransferSurface: NSObject, SSHTransferSurface {
        let descriptor = SurfaceDescriptor(
            type: .ssh, title: "folder upload", metadata: ["workspace": WorkspaceID().value.uuidString])
        let view = NSView()
        let sshTransferProfile: SSHHostProfile? = SSHFolderUploadArgvTests.profile
        var isBusy: Bool { false }
        func focus() {}
        func unfocus() {}
        func close() {}
        func sendText(_ text: String) {}
        func readText() -> String { "" }
        func snapshot() -> [String: String] { [:] }
        func appendSystemText(_ raw: String) {}
    }

    private static let profile = SSHHostProfile(
        label: "F", destination: "user@example.com", port: 2222,
        identityFile: "/home/k/id_ed25519", options: ["Compression=yes"])

    private var roots: [URL] = []

    override func tearDown() {
        SurfaceRegistry.shared.all().forEach { $0.close() }
        SurfaceRegistry.shared.all().forEach { SurfaceRegistry.shared.unregister($0.descriptor.id) }
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        roots = []
        super.tearDown()
    }

    private func makeRouter(capture: ArgvCapture) throws -> (AppCommandRouter, SurfaceID) {
        let context = try AppContext(
            channel: .debug,
            appSupportOverride: NSTemporaryDirectory() + "RC2FolderUpload-" + UUID().uuidString)
        let router = AppCommandRouter(
            context: context,
            sshPasswordStore: NoopSSHPasswordStore(),
            sshCommandRunner: { _, arguments, _ in
                capture.record(arguments)
                return (exitCode: 0, output: "")
            })
        context.router = router
        let surface = TransferSurface()
        SurfaceRegistry.shared.register(surface)
        return (router, surface.descriptor.id)
    }

    /// Returns "<root>/project" holding one file, so the same tree serves as folder and file source.
    private func makeFolder() throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RC2FolderUpload-" + UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "x".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        roots.append(root)
        return folder.path
    }

    // WHY: a folder dropped on the remote pane reaches the router as a plain upload.
    // Without "-r", scp refuses it ("not a regular file") and the folder never lands
    // on the remote host. The folder must use the same host, port, identity and
    // options as a file upload, or it reaches a different host than the file did.
    func testAsyncFolderUploadUsesRecursiveScpWithFileUploadBaseFlags() async throws {
        let capture = ArgvCapture()
        let (router, surfaceID) = try makeRouter(capture: capture)
        let folder = try makeFolder()
        let file = folder + "/a.txt"

        _ = try await router.sshTransferUploadAsync(surface: surfaceID, localPath: folder, remotePath: "/srv/app/project")
        _ = try await router.sshTransferUploadAsync(surface: surfaceID, localPath: file, remotePath: "/srv/a.txt")

        XCTAssertEqual(capture.calls.count, 2)
        let folderArgs = capture.calls[0]
        XCTAssertTrue(folderArgs.contains("-r"), "folder upload without -r fails in scp")
        XCTAssertEqual(folderArgs.suffix(2), [folder, "user@example.com:/srv/app"])
        XCTAssertEqual(folderArgs.filter { $0 != "-r" },
                       SSHCommandBuilder.scpUploadArguments(profile: Self.profile, localPath: folder, remotePath: "/srv/app"))

        // WHY: a file upload must stay byte-for-byte the plain scp argv; "-r" on a file is a needless recursive walk.
        let fileArgs = capture.calls[1]
        XCTAssertFalse(fileArgs.contains("-r"))
        XCTAssertEqual(fileArgs,
                       SSHCommandBuilder.scpUploadArguments(profile: Self.profile, localPath: file, remotePath: "/srv/a.txt"))
    }

    // WHY: the synchronous upload path (RPC) must select the same recursive argv for a
    // folder, or a folder sent through it fails in scp while the async path succeeds.
    func testSyncFolderUploadUsesRecursiveScp() throws {
        let capture = ArgvCapture()
        let (router, surfaceID) = try makeRouter(capture: capture)
        let folder = try makeFolder()

        _ = try router.sshTransferUpload(surface: surfaceID, localPath: folder, remotePath: "/srv/app/project")

        XCTAssertEqual(capture.calls.first.map { $0.filter { $0 != "-r" } },
                       SSHCommandBuilder.scpUploadArguments(profile: Self.profile, localPath: folder, remotePath: "/srv/app"))
        XCTAssertTrue(capture.calls.first?.contains("-r") == true, "folder upload without -r fails in scp")
    }

    // WHY: scp -r nests the folder when the target already exists: "host:/srv/app/project"
    // with an existing /srv/app/project writes /srv/app/project/project and still exits 0,
    // so the row says completed while the user's folder is not updated. The destination
    // must be the parent so scp creates or updates /srv/app/project.
    func testFolderUploadToSameNamedRemoteFolderTargetsParent() async throws {
        let capture = ArgvCapture()
        let (router, surfaceID) = try makeRouter(capture: capture)
        let folder = try makeFolder()

        _ = try await router.sshTransferUploadAsync(surface: surfaceID, localPath: folder, remotePath: "/srv/app/project")

        XCTAssertEqual(capture.calls.first?.last, "user@example.com:/srv/app")
    }

    // WHY: a remote name that differs from the folder name is a rename chosen by the
    // user. Re-parenting it would upload under the old name, so the path must stay as given.
    func testFolderUploadToDifferentlyNamedRemoteKeepsRemotePath() async throws {
        let capture = ArgvCapture()
        let (router, surfaceID) = try makeRouter(capture: capture)
        let folder = try makeFolder()

        _ = try await router.sshTransferUploadAsync(surface: surfaceID, localPath: folder, remotePath: "/srv/app/renamed")

        XCTAssertEqual(capture.calls.first?.last, "user@example.com:/srv/app/renamed")
    }

    // WHY: relative and root-level targets and a trailing slash must map to a real parent.
    // A wrong parent (empty or doubled slash) would send the folder to a different path.
    func testFolderUploadParentEdgeCases() async throws {
        let capture = ArgvCapture()
        let (router, surfaceID) = try makeRouter(capture: capture)
        let folder = try makeFolder()
        let cases: [(remote: String, expected: String)] = [
            ("project", "user@example.com:."),
            ("/project", "user@example.com:/"),
            ("/srv/app/project/", "user@example.com:/srv/app")
        ]

        for (remote, expected) in cases {
            _ = try await router.sshTransferUploadAsync(surface: surfaceID, localPath: folder, remotePath: remote)
            XCTAssertEqual(capture.calls.last?.last, expected, "remote path \(remote)")
        }
    }
}

final class SSHLargeTreeConfirmTests: XCTestCase {
    // WHY: the confirm exists so a user never kicks off a huge silent recursive
    // copy by accident. Small trees must NOT prompt (avoid nag fatigue); large
    // ones MUST. These pin both sides of each threshold so a loosened comparison
    // (>= vs >) or a wrong constant is caught.
    func testConfirmsOnlyForLargeTrees() {
        XCTAssertFalse(SSHLargeTreeConfirm.needsConfirm(fileCount: 5, totalBytes: 1024))
        XCTAssertFalse(SSHLargeTreeConfirm.needsConfirm(
            fileCount: SSHLargeTreeConfirm.fileCountThreshold,
            totalBytes: SSHLargeTreeConfirm.byteThreshold))
        XCTAssertTrue(SSHLargeTreeConfirm.needsConfirm(
            fileCount: SSHLargeTreeConfirm.fileCountThreshold + 1,
            totalBytes: 0))
        XCTAssertTrue(SSHLargeTreeConfirm.needsConfirm(
            fileCount: 0,
            totalBytes: SSHLargeTreeConfirm.byteThreshold + 1))
    }
}

@MainActor
final class SSHTransferCancelFlowTests: XCTestCase {
    private func makeSurface() throws -> SSHSurface {
        try SSHSurface(workspaceID: WorkspaceID(), cwd: "/tmp", title: "t", router: nil)
    }

    // WHY: the user's cancel must visibly move the active row out of "Queued" and
    // into "Cancelled". If markCancelled failed to flip the row, the cancel
    // control would be a no-op and the queue would lie about state.
    func testCancelMarksQueuedRowCancelled() throws {
        let surface = try makeSurface()
        surface.enqueueForTesting(upload: true, localPath: "/a/f.txt", remotePath: "/b/f.txt")
        XCTAssertEqual(surface.queuedCountForTesting, 1)

        let marked = surface.markCancelledForTesting(localPath: "/a/f.txt", remotePath: "/b/f.txt")
        XCTAssertTrue(marked)
        XCTAssertEqual(surface.cancelledCountForTesting, 1)
        XCTAssertEqual(surface.queuedCountForTesting, 0)
    }

    // WHY: progress updates must promote a queued row to "Transferring" and carry
    // the clamped percent so the per-row bar advances. A regression that left the
    // row "Queued" or dropped the percent would freeze the visible progress.
    func testProgressPromotesRowAndStoresClampedPercent() throws {
        let surface = try makeSurface()
        surface.enqueueForTesting(upload: false, localPath: "/dl/x", remotePath: "/srv/x")

        surface.updateProgressForTesting(localPath: "/dl/x", remotePath: "/srv/x", percent: 150)
        XCTAssertEqual(surface.transferringCountForTesting, 1)
        XCTAssertEqual(surface.queueProgressForTesting(localPath: "/dl/x", remotePath: "/srv/x"), 100)

        surface.updateProgressForTesting(localPath: "/dl/x", remotePath: "/srv/x", percent: 42)
        XCTAssertEqual(surface.queueProgressForTesting(localPath: "/dl/x", remotePath: "/srv/x"), 42)
    }

    // WHY: cancel must work mid-transfer, not just while queued. After progress
    // promotes the row to "Transferring", a cancel must still flip it to
    // "Cancelled" so a user can abort a slow large copy.
    func testCancelWorksWhileTransferring() throws {
        let surface = try makeSurface()
        surface.enqueueForTesting(upload: true, localPath: "/a/big", remotePath: "/b/big")
        surface.updateProgressForTesting(localPath: "/a/big", remotePath: "/b/big", percent: 30)
        XCTAssertEqual(surface.transferringCountForTesting, 1)

        XCTAssertTrue(surface.markCancelledForTesting(localPath: "/a/big", remotePath: "/b/big"))
        XCTAssertEqual(surface.cancelledCountForTesting, 1)
        XCTAssertEqual(surface.transferringCountForTesting, 0)
    }
}

@MainActor
final class SSHTransferQueueFIFOTests: XCTestCase {
    // Stands in for scp: each call is held until the test releases it, so the
    // test controls which transfer is in flight.
    // Like the router: cancelling the Task aborts the held transfer with CancellationError.
    @MainActor
    private final class FakeScp: @unchecked Sendable {
        private(set) var started: [String] = []
        private(set) var finished = 0
        private(set) var aborted: [String] = []
        private(set) var maxInFlight = 0
        private var inFlight = 0
        private var held: [String: CheckedContinuation<Void, Error>] = [:]

        func run(localPath: String) async throws -> JSONValue {
            started.append(localPath)
            inFlight += 1
            maxInFlight = max(maxInFlight, inFlight)
            defer { inFlight -= 1 }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { held[localPath] = $0 }
            } onCancel: {
                Task { @MainActor in self.abort(localPath: localPath) }
            }
            finished += 1
            return .object(["ok": .bool(true)])
        }

        func release(_ localPath: String) { held.removeValue(forKey: localPath)?.resume() }

        private func abort(localPath: String) {
            guard let continuation = held.removeValue(forKey: localPath) else { return }
            aborted.append(localPath)
            continuation.resume(throwing: CancellationError())
        }
    }

    private func makeSurface(_ scp: FakeScp) throws -> SSHSurface {
        let surface = try SSHSurface(workspaceID: WorkspaceID(), cwd: "/tmp", title: "t", router: nil)
        surface.transferExecutorForTesting = { _, localPath, _ in try await scp.run(localPath: localPath) }
        return surface
    }

    private func enqueueThree(_ surface: SSHSurface) {
        for name in ["/a/1", "/a/2", "/a/3"] {
            surface.runTransferForTesting(upload: true, localPath: name, remotePath: "/r" + name)
        }
    }

    // Yields to main-actor work until the condition holds (bounded, so a missing
    // transfer fails instead of hanging).
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        var spins = 0
        while !condition() && spins < 10_000 {
            spins += 1
            await Task.yield()
        }
        return condition()
    }

    // Lets every already-spawned transfer reach its first suspension point.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    // WHY: scp holds the terminal's single output lease, so two transfers on one tab
    // overlapping can only fail with "terminal output busy" after the admission wait.
    // Queued files must run one at a time, in selection order, or the later ones fail.
    func testQueuedTransfersRunOneAtATimeInOrder() async throws {
        let scp = FakeScp()
        let surface = try makeSurface(scp)
        enqueueThree(surface)

        let firstStarted = await waitUntil { scp.started.count >= 1 }
        XCTAssertTrue(firstStarted)
        await settle()
        XCTAssertEqual(scp.started, ["/a/1"])
        XCTAssertEqual(scp.maxInFlight, 1)

        scp.release("/a/1")
        let secondStarted = await waitUntil { scp.started.count >= 2 }
        XCTAssertTrue(secondStarted)
        scp.release("/a/2")
        let thirdStarted = await waitUntil { scp.started.count >= 3 }
        XCTAssertTrue(thirdStarted)
        scp.release("/a/3")
        let drained = await waitUntil { surface.queuedCountForTesting == 0 }
        XCTAssertTrue(drained)

        XCTAssertEqual(scp.started, ["/a/1", "/a/2", "/a/3"])
        XCTAssertEqual(scp.finished, 3)
        XCTAssertEqual(scp.maxInFlight, 1)
    }

    // WHY: a user who cancels a queued file expects it never to be copied. If the
    // cancelled row still ran, the file would land after the user said no while the
    // row showed Cancelled.
    func testCancelledQueuedTransferNeverStarts() async throws {
        let scp = FakeScp()
        let surface = try makeSurface(scp)
        enqueueThree(surface)
        let firstStarted = await waitUntil { scp.started.count >= 1 }
        XCTAssertTrue(firstStarted)

        surface.requestCancelForTesting(localPath: "/a/2", remotePath: "/r/a/2")
        scp.release("/a/1")
        let thirdStarted = await waitUntil { scp.started.count >= 2 }
        XCTAssertTrue(thirdStarted)
        scp.release("/a/3")
        let drained = await waitUntil { surface.queuedCountForTesting == 0 }
        XCTAssertTrue(drained)

        XCTAssertEqual(scp.started, ["/a/1", "/a/3"])
        XCTAssertEqual(surface.cancelledCountForTesting, 1)
        XCTAssertEqual(scp.maxInFlight, 1)
    }

    // WHY: cancelling a file that is already copying must stop it and must not stall
    // the files queued behind it. The user expects the next file to start, and the
    // cancelled file's scp must not be left running.
    func testCancelRunningTransferStopsItAndStartsNextQueued() async throws {
        let scp = FakeScp()
        let surface = try makeSurface(scp)
        enqueueThree(surface)
        let firstStarted = await waitUntil { scp.started.count >= 1 }
        XCTAssertTrue(firstStarted)

        surface.requestCancelForTesting(localPath: "/a/1", remotePath: "/r/a/1")
        let secondStarted = await waitUntil { scp.started.count >= 2 }
        XCTAssertTrue(secondStarted)
        XCTAssertEqual(scp.aborted, ["/a/1"])
        scp.release("/a/2")
        let thirdStarted = await waitUntil { scp.started.count >= 3 }
        XCTAssertTrue(thirdStarted)
        scp.release("/a/3")
        let drained = await waitUntil { surface.queuedCountForTesting == 0 && scp.finished == 2 }
        XCTAssertTrue(drained)

        XCTAssertEqual(scp.started, ["/a/1", "/a/2", "/a/3"])
        XCTAssertEqual(surface.cancelledCountForTesting, 1)
        XCTAssertEqual(scp.maxInFlight, 1)
    }

    // WHY: closing a tab must not keep copying its files in the background after the
    // user closed it: the running scp is aborted and the queued files never start.
    func testCloseAbortsRunningAndDropsQueuedTransfers() async throws {
        let scp = FakeScp()
        let surface = try makeSurface(scp)
        enqueueThree(surface)
        let firstStarted = await waitUntil { scp.started.count >= 1 }
        XCTAssertTrue(firstStarted)

        surface.close()
        let aborted = await waitUntil { scp.aborted == ["/a/1"] && surface.cancelledCountForTesting == 3 }
        XCTAssertTrue(aborted)
        await settle()

        XCTAssertEqual(scp.started, ["/a/1"])
        XCTAssertEqual(scp.finished, 0)
    }
}
