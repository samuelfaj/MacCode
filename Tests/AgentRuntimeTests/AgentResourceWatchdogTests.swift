import Darwin
import Foundation
import XCTest
@testable import AgentRuntime

/// A crash or Force Quit skips `applicationWillTerminate`, so the app cannot
/// reap. WHY: the watchdog must stop the dead app's marked children anyway,
/// and only those — another app scope or an unmarked sibling must survive.
final class AgentResourceWatchdogTests: XCTestCase {
    private var directory: URL!
    private var spawned: [pid_t] = []

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/tmp/reaper-wd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for pid in spawned {
            _ = kill(pid, SIGKILL)
        }
        spawned = []
        try? FileManager.default.removeItem(at: directory)
    }

    func test_deadAppReapsMarkedChildAndLeavesUnmarkedSibling() throws {
        let fakeApp = try spawn("/bin/sleep", arguments: ["600"], environment: [:])
        let appStart = try XCTUnwrap(AgentResourceWatchdog.processStartTimeSec(fakeApp))

        let markedBinary = try adHocCopy(named: "sleep-marked")
        let siblingBinary = try adHocCopy(named: "sleep-sibling")
        let threadId = UUID().uuidString
        let marked = try spawn(markedBinary.path, arguments: ["600"], environment: [
            "RC_REMOTE_CODE_SUBAGENT_THREAD_ID": threadId,
            "RC_REMOTE_CODE_APP_SUPPORT_DIRECTORY": directory.path,
        ])
        let sibling = try spawn(siblingBinary.path, arguments: ["600"], environment: [:])

        // The kernel may not expose the child's env on the first read.
        XCTAssertTrue(
            waitUntil(timeout: 5) {
                AgentResourceReaper.snapshot().contains { $0.pid == marked && $0.threadId != nil }
            },
            "marked child env never became visible"
        )

        let reaped = expectation(description: "watchdog reaped after app death")
        let scope = directory.path
        DispatchQueue.global(qos: .userInitiated).async {
            AgentResourceWatchdog.waitForExit(pid: fakeApp, startTimeSec: appStart)
            AgentResourceWatchdog.reapOrphansOfDeadApp(ownerScope: scope, termWait: 5)
            reaped.fulfill()
        }

        _ = kill(fakeApp, SIGKILL)
        wait(for: [reaped], timeout: 15)
        XCTAssertTrue(waitForTermination(marked, timeout: 15),
                      "marked child of the dead app must be stopped")
        spawned.removeAll { $0 == marked }
        XCTAssertTrue(AgentResourceWatchdog.isAlive(sibling), "an unmarked sibling must survive")
    }

    func test_otherAppScopeIsNeverSelected() {
        let otherScope = "/tmp/reaper-wd-other-\(UUID().uuidString)"
        let marked = AgentResourceReaper.AgentProcessRow(
            pid: 4242,
            ppid: 1,
            pgid: 4242,
            startTimeSec: 100,
            command: "bun run dev",
            env: [
                AgentResourceReaper.threadMarkerKey: UUID().uuidString,
                AgentResourceReaper.ownerScopeKey: otherScope,
            ]
        )
        let mine = AgentResourceReaper.AgentProcessRow(
            pid: 4243,
            ppid: 1,
            pgid: 4243,
            startTimeSec: 100,
            command: "bun run dev",
            env: [
                AgentResourceReaper.threadMarkerKey: UUID().uuidString,
                AgentResourceReaper.ownerScopeKey: directory.path,
            ]
        )
        let targets = AgentResourceWatchdog.selectOrphans(
            rows: [marked, mine],
            ownerScope: directory.path,
            kept: [],
            now: Date()
        )
        XCTAssertEqual(targets.flatMap(\.pids), [4243])
    }

    // MARK: - Helpers

    private func adHocCopy(named name: String) throws -> URL {
        let destination = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: destination)
        let codesign = Process()
        codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesign.arguments = ["--force", "--sign", "-", destination.path]
        codesign.standardError = FileHandle.nullDevice
        try codesign.run()
        codesign.waitUntilExit()
        XCTAssertEqual(codesign.terminationStatus, 0, "ad-hoc signing \(name) failed")
        return destination
    }

    /// Own session per child (`POSIX_SPAWN_SETSID`) so the three processes do
    /// not share a process group: group-level inheritance would otherwise make
    /// the unmarked sibling look like an agent child of the marked one.
    private func spawn(_ path: String, arguments: [String], environment: [String: String]) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        _ = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) }
        argv.append(nil)
        defer { for argument in argv { free(argument) } }
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer { for entry in envp { free(entry) } }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, nil, &attributes, &argv, &envp)
        XCTAssertEqual(result, 0, "posix_spawn \(path) failed")
        spawned.append(pid)
        return pid
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return condition()
    }

    /// A child spawned with `posix_spawn` keeps answering `kill(pid, 0)` as a
    /// zombie until this process reaps it, so termination is observed with
    /// `waitpid` instead of the liveness check.
    private func waitForTermination(_ pid: pid_t, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var status: Int32 = 0
        while Date() < deadline {
            if waitpid(pid, &status, WNOHANG) == pid { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return waitpid(pid, &status, WNOHANG) == pid
    }
}
