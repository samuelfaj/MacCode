import Darwin
import Foundation
import XCTest
@testable import AgentRuntime

final class ACPAppTerminationKillTests: XCTestCase {
    // WHY: stop() sends SIGTERM and schedules SIGKILL 2 s later. If the user quits
    // inside that window, the app exits before the escalation runs, so quit must
    // still SIGKILL a TERM-ignoring provider tree. Otherwise it survives as an orphan.
    func test_grokAppTerminationAfterStopKillsTermIgnoringChild() throws {
        let root = try makeFakeProviderRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = try writeTermIgnoringScript(root: root)

        let client = try GrokACPClient(binary: script.path, cwd: root.path, tagProcess: false)
        let pid = client.runningProcess.processIdentifier
        defer { if client.runningProcess.isRunning { kill(pid, SIGKILL) } }
        try waitForReady(root: root)

        client.stop()
        client.stopImmediatelyForAppTermination()

        XCTAssertTrue(waitForExit(client.runningProcess, within: 1), "Grok child survived app-termination after stop()")
    }

    // WHY: same quit-after-stop window as Grok; Distill shares the guard shape.
    func test_distillAppTerminationAfterStopKillsTermIgnoringChild() throws {
        let root = try makeFakeProviderRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = try writeTermIgnoringScript(root: root)

        let client = try DistillACPClient(binary: script.path, cwd: root.path, tagProcess: false)
        let pid = client.runningProcess.processIdentifier
        defer { if client.runningProcess.isRunning { kill(pid, SIGKILL) } }
        try waitForReady(root: root)

        client.stop()
        client.stopImmediatelyForAppTermination()

        XCTAssertTrue(waitForExit(client.runningProcess, within: 1), "Distill child survived app-termination after stop()")
    }

    private func makeFakeProviderRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-acp-quit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func writeTermIgnoringScript(root: URL) throws -> URL {
        let script = root.appendingPathComponent("fake-acp-trap-term")
        try #"""
        #!/bin/sh
        trap '' TERM
        touch ready
        while :; do sleep 1; done
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    // WHY: SIGTERM sent before the child installs its trap would kill it with the
    // default disposition, so the test would pass without exercising the fix.
    private func waitForReady(root: URL) throws {
        let marker = root.appendingPathComponent("ready").path
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: marker) {
            guard Date() < deadline else { throw CocoaError(.fileReadNoSuchFile) }
            usleep(10_000)
        }
    }

    private func waitForExit(_ process: Process, within seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        return !process.isRunning
    }
}
