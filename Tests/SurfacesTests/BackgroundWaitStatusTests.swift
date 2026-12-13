import XCTest
import AgentRuntime
import CoreModel
@testable import Surfaces

final class BackgroundWaitStatusTests: XCTestCase {
    private let reportJSON = #"""
    {"sessionId":"s","update":{"sessionUpdate":"background_tasks","tasks":[
      {"task_id":"t-run","kind":"bash","status":"running","started_at":"2026-12-06T22:28:00.913318+00:00",
       "description":"Fourth real round on the rejected views","command":"cd /p && bun gen.ts > /tmp/r4.log 2>&1; grep X /tmp/r4.log",
       "output_file":"/s/terminal/a.log"},
      {"task_id":"t-done","kind":"bash","status":"completed","exit_code":0,"command":"bun test"}]}}
    """#

    private func waitItem(_ ids: [String]) -> AssistantItem {
        let body = #"{"task_ids":[\#(ids.map { "\"\($0)\"" }.joined(separator: ","))],"timeout_ms":3600000}"#
        return AssistantItem(id: "w", turnId: "t", type: .tool, state: .streaming,
                             summary: "get_command_or_subagent_output", body: body, startedAtMs: 0)
    }

    func test_aWaitRowNamesTheTaskItWaitsOn() throws {
        // WHY: the wait row said only "1 task · timeout 59m", so a user could not tell
        // which background task the agent was waiting for.
        var status = DistillLiveStatus()
        status.apply(method: "_x.ai/session_notification", payloadJSON: reportJSON)
        XCTAssertEqual(status.backgroundTasks.map(\.id), ["t-run", "t-done"])
        let task = try XCTUnwrap(status.backgroundTasks.first)
        XCTAssertEqual(task.startedAt?.timeIntervalSince1970 ?? 0, 1796596080, accuracy: 1,
                       "Distill's microsecond timestamps must parse, or the running time is lost")

        let tasks = BackgroundWaitPresentation.tasks(for: waitItem(["t-run"]), in: status.backgroundTasks)
        XCTAssertEqual(tasks.map(\.id), ["t-run"])
        XCTAssertEqual(BackgroundWaitPresentation.title(tasks[0]), "Fourth real round on the rejected views")

        var finished = waitItem(["t-run"])
        finished.state = .completed
        XCTAssertTrue(BackgroundWaitPresentation.tasks(for: finished, in: status.backgroundTasks).isEmpty,
                      "a finished wait keeps its plain row")

        // A newer report for the same task updates it in place, so a new run keeps the name.
        status.apply(method: "_x.ai/session_notification", payloadJSON: #"{"update":{"sessionUpdate":"background_tasks","tasks":[{"task_id":"t-run","status":"failed","exit_code":2}]}}"#)
        XCTAssertEqual(status.backgroundTasks.count, 2)
        XCTAssertEqual(status.backgroundTasks.first?.exitCode, 2)
    }

    func test_theWatchedFilesIncludeWhereTheCommandRedirectsItsOutput() {
        // WHY: a command that redirects to its own log leaves Distill's capture empty
        // until it ends, so only the redirect target shows whether it is still working.
        let paths = BackgroundTaskOutputProbe.watchedPaths(
            command: "cd /p && bun gen.ts > /tmp/r4.log 2>&1; make 2>>/tmp/err.log | tee -a ~/t.log >/dev/null",
            outputFile: "/s/a.log")
        XCTAssertEqual(paths, ["/s/a.log", "/tmp/r4.log", "/tmp/err.log", NSHomeDirectory() + "/t.log"])
    }

    func test_statusSaysWhetherTheTaskIsStillWritingOutput() throws {
        // WHY: "No output yet · still running" looked the same for a working task and a
        // silent one; the age of the last output is what tells them apart.
        let start = Date(timeIntervalSince1970: 0)
        let task = DistillLiveStatus.BackgroundTask(id: "t", status: "running", startedAt: start)
        let now = start.addingTimeInterval(5_040)
        let fresh = BackgroundTaskOutputSnapshot(lastWriteAt: now.addingTimeInterval(-12), lastLine: "VISTA 3", path: "/l")
        let fine = BackgroundWaitPresentation.status(task, output: fresh, outputReadable: true, now: now)
        XCTAssertEqual(fine.text, "Running 1 h 24 min · last output 12 s ago")
        XCTAssertFalse(fine.quiet)

        let stale = BackgroundTaskOutputSnapshot(lastWriteAt: now.addingTimeInterval(-1_800), lastLine: nil, path: "/l")
        let quiet = BackgroundWaitPresentation.status(task, output: stale, outputReadable: true, now: now)
        XCTAssertEqual(quiet.text, "Running 1 h 24 min · no new output for 30 min")
        XCTAssertTrue(quiet.quiet)

        XCTAssertTrue(BackgroundWaitPresentation.status(task, output: nil, outputReadable: true, now: now).quiet)
        XCTAssertEqual(BackgroundWaitPresentation.status(task, output: nil, outputReadable: false, now: now).text,
                       "Running 1 h 24 min", "a task on another host claims nothing about its output")
        let failed = DistillLiveStatus.BackgroundTask(id: "t", status: "failed", exitCode: 2, startedAt: start)
        XCTAssertEqual(BackgroundWaitPresentation.status(failed, output: nil, outputReadable: true, now: now).text,
                       "Failed · exit 2")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("run.log")
        try Data("step 1\n\u{1B}[32mstep 2\u{1B}[0m\n 40%\r 80%\n\n".utf8).write(to: log)
        let snapshot = try XCTUnwrap(BackgroundTaskOutputProbe.read(paths: ["/nope", log.path], since: Date().addingTimeInterval(-60)))
        XCTAssertEqual(snapshot.lastLine, "80%", "color codes and progress redraws are not the last line")
        XCTAssertNil(BackgroundTaskOutputProbe.read(paths: [log.path], since: Date().addingTimeInterval(60)),
                     "a file written before the task started is not its output")
    }
}
