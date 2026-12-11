import Darwin
import Foundation
import XCTest
@testable import AgentRuntime
@testable import AppShell

/// A relaunch must not leave a watchdog from the previous app session behind,
/// and must never signal an unrelated process that happens to own a reused pid.
final class AgentResourceWatchdogLauncherTests: XCTestCase {
    private var directory: URL!
    private var pids: [pid_t] = []

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/tmp/reaper-wd-launcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for pid in pids { _ = kill(pid, SIGKILL) }
        pids = []
        try? FileManager.default.removeItem(at: directory)
    }

    func test_startKillsStaleWatchdogWhoseAppIsDead() throws {
        let deadApp = try spawn("/bin/sleep", arguments: ["600"])
        _ = kill(deadApp, SIGKILL)
        XCTAssertTrue(waitUntil(timeout: 5) { !AgentResourceWatchdog.isAlive(deadApp) })

        let stale = try spawnWatchdog(appPID: deadApp)
        try writeState(watchdog: stale, appPID: deadApp)

        let spawned = try XCTUnwrap(
            AgentResourceWatchdogLauncher.start(
                appSupportDirectory: directory,
                serviceBinary: try makeFakeService()
            ),
            "the launcher must start a watchdog"
        )
        pids.append(spawned)

        XCTAssertTrue(waitUntil(timeout: 5) { !AgentResourceWatchdog.isAlive(stale) },
                      "a watchdog whose --app-pid is dead must be stopped before the new one starts")
    }

    func test_startKeepsWatchdogWhoseAppIsStillAlive() throws {
        let liveApp = try spawn("/bin/sleep", arguments: ["600"])
        let stale = try spawnWatchdog(appPID: liveApp)
        try writeState(watchdog: stale, appPID: liveApp)

        let spawned = try XCTUnwrap(
            AgentResourceWatchdogLauncher.start(
                appSupportDirectory: directory,
                serviceBinary: try makeFakeService()
            )
        )
        pids.append(spawned)

        XCTAssertTrue(AgentResourceWatchdog.isAlive(stale),
                      "a watchdog for a live app must not be stopped")
    }

    // MARK: - Helpers

    private func writeState(watchdog: pid_t, appPID: pid_t) throws {
        let start = try XCTUnwrap(AgentResourceWatchdog.processStartTimeSec(watchdog))
        let state: [String: Int64] = [
            "watchdogPID": Int64(watchdog),
            "watchdogStartTimeSec": start,
            "appPID": Int64(appPID),
        ]
        let data = try JSONEncoder().encode(state)
        try data.write(to: directory.appendingPathComponent("reaper-watchdog.pid"), options: .atomic)
    }

    /// Command line carries `reaper-watchdog` and `--app-pid N`, which is what
    /// the launcher inspects before trusting a pid file.
    private func spawnWatchdog(appPID: pid_t) throws -> pid_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "sleep 600", "--", "--app-pid", String(appPID), "reaper-watchdog"]
        try process.run()
        pids.append(process.processIdentifier)
        return process.processIdentifier
    }

    private func spawn(_ path: String, arguments: [String]) throws -> pid_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        try process.run()
        pids.append(process.processIdentifier)
        return process.processIdentifier
    }

    private func makeFakeService() throws -> URL {
        let url = directory.appendingPathComponent("svc")
        try Data("#!/bin/sh\nwhile true; do sleep 1; done\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(50_000)
        }
        return condition()
    }
}
