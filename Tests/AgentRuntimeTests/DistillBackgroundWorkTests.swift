import XCTest
@testable import AgentRuntime

/// WHY: Distill ends a turn while its subagents, background tasks and
/// workflows keep running in the same agent process. The host decides from
/// this tracker whether restarting that process would kill live work, and
/// whether a subagent whose parent turn ended is still running.
final class DistillBackgroundWorkTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testSubagentRunsFromSpawnUntilItsFinish() {
        var work = DistillBackgroundWork()
        let child = "01A1E791-91B2-79F3-9EA3-A8014B2419A6"
        work.apply(update: subagent("subagent_spawned", child), promptId: "user-prompt", live: true, at: start)
        XCTAssertTrue(work.isRunning(subagent: child.lowercased()), "a spawned subagent runs until Distill reports its end")
        XCTAssertTrue(work.isRunning(subagent: child), "receipts carry the child id upper-cased; the match must not depend on case")
        XCTAssertFalse(work.isEmpty)

        work.apply(update: subagent("subagent_finished", child, status: "completed"), promptId: nil, live: true, at: start)
        XCTAssertFalse(work.isRunning(subagent: child))
        XCTAssertTrue(work.isEmpty)
    }

    func testLoadTimeRowsOnlyEndWork() {
        // WHY: a new process never inherits its predecessor's running work, so a
        // replayed spawn must not make the host believe a subagent still runs.
        var work = DistillBackgroundWork()
        let child = UUID().uuidString
        work.apply(update: subagent("subagent_spawned", child), promptId: nil, live: false, at: start)
        XCTAssertFalse(work.isRunning(subagent: child))
        XCTAssertNil(work.lastReportAt, "load-time rows are not fresh activity")

        work.apply(update: subagent("subagent_spawned", child), promptId: nil, live: true, at: start)
        work.apply(
            update: subagent("subagent_finished", child, status: "cancelled"),
            promptId: nil, live: false, at: start
        )
        XCTAssertFalse(work.isRunning(subagent: child), "a load-time finish still ends the subagent")
    }

    func testBackgroundTasksFollowDistillsSnapshot() {
        var work = DistillBackgroundWork()
        work.apply(update: ["sessionUpdate": "task_backgrounded", "task_id": "build-1", "description": "Watch CI for PR #98"], promptId: nil, live: true, at: start)
        work.apply(update: ["sessionUpdate": "task_backgrounded", "task_id": "tests-2"], promptId: nil, live: true, at: start)
        work.apply(update: ["sessionUpdate": "background_tasks", "tasks": [["task_id": "build-1"], ["task_id": "tests-2", "command": "swift test"]]], promptId: nil, live: true, at: start)
        XCTAssertEqual(work.reportedTasks.map(\.id), ["build-1", "tests-2"])
        XCTAssertEqual(work.reportedTasks.compactMap(\.description), ["Watch CI for PR #98", "swift test"])

        work.apply(
            update: ["sessionUpdate": "task_completed", "task_snapshot": ["task_id": "build-1"]],
            promptId: nil, live: true, at: start
        )
        XCTAssertEqual(work.reportedTasks.map(\.id), ["tests-2"])

        // The snapshot is authoritative: anything it no longer lists has ended.
        work.apply(update: ["sessionUpdate": "background_tasks", "tasks": []], promptId: nil, live: true, at: start)
        XCTAssertTrue(work.reportedTasks.isEmpty)
    }

    func testAGoalThatWaitsForTheChargerIsRememberedAndTheTurnThatGoesOnWithItIsFollowed() {
        // WHY: Distill goes on with such a goal by itself, in a turn nobody asked MacCode for. Unfollowed, its answer
        // would be neither shown nor stored.
        var work = DistillBackgroundWork()
        func goal(_ status: String, live: Bool = true) {
            work.apply(update: ["sessionUpdate": "goal_updated", "status": status], promptId: nil, live: live, at: start)
        }
        func turn(_ id: String) {
            work.apply(update: ["sessionUpdate": "agent_message_chunk"], promptId: id, live: true, at: start)
        }
        goal("active")
        turn("goal-summary-0")
        XCTAssertFalse(work.isFollowed("goal-summary-0"), "a round of a goal that never waited belongs to its own turn")
        work.apply(update: ["sessionUpdate": "turn_completed", "prompt_id": "goal-summary-0"], promptId: nil, live: true, at: start)

        goal("power_paused")
        XCTAssertTrue(work.goalWaitsForCharger)
        XCTAssertFalse(work.hasAgentsAtWork, "waiting is not working: the Mac may sleep meanwhile")
        goal("active")
        XCTAssertFalse(work.goalWaitsForCharger)
        turn("goal-summary-1")
        turn("goal-summary-2")
        XCTAssertTrue(work.isFollowed("goal-summary-1"))
        XCTAssertFalse(work.isFollowed("goal-summary-2"))

        goal("power_paused", live: false)
        XCTAssertFalse(work.goalWaitsForCharger, "a new process watches no charger for the goal it loaded")
    }

    func testFinishedRowsOfTheSnapshotDoNotKeepTheProcess() {
        // WHY: Distill keeps finished commands in this list. Counted as running, they
        // kept every conversation that had used one resident until MacCode quit.
        var work = DistillBackgroundWork()
        let rows: [[String: Any]] = [
            ["task_id": "build-1", "status": "completed", "exit_code": 0],
            ["task_id": "tests-2", "status": "failed", "exit_code": 1],
            ["task_id": "server-3", "status": "running", "command": "npm run dev"],
        ]
        work.apply(update: ["sessionUpdate": "background_tasks", "tasks": rows], promptId: nil, live: true, at: start)
        XCTAssertEqual(work.reportedTasks.map(\.id), ["server-3"], "only a command that still runs can be cut by a restart")

        work.apply(update: ["sessionUpdate": "background_tasks", "tasks": Array(rows.prefix(2))], promptId: nil, live: true, at: start)
        XCTAssertTrue(work.isEmpty)
        XCTAssertFalse(work.isBusy(now: start.addingTimeInterval(60), quietPeriod: 30), "the idle release waits only for the quiet period")
    }

    func testOnlyAnActiveWorkflowRuns() {
        var work = DistillBackgroundWork()
        work.apply(update: workflow("wf_1", status: "active"), promptId: nil, live: true, at: start)
        XCTAssertEqual(work.reportedTasks.map(\.id), ["wf_1"])

        work.apply(update: workflow("wf_1", status: "user_paused"), promptId: nil, live: true, at: start)
        XCTAssertTrue(work.reportedTasks.isEmpty, "a paused workflow runs nothing a restart could kill")

        work.apply(update: workflow("wf_2", status: "active"), promptId: nil, live: true, at: start)
        work.apply(update: workflow("wf_2", status: "interrupted"), promptId: nil, live: true, at: start)
        XCTAssertTrue(work.isEmpty)
    }

    func testAgentTurnRunsUntilItsTurnCompletes() {
        // WHY: when a subagent finishes, Distill starts a turn of its own to
        // handle the result. Restarting the process mid-turn would cut it.
        var work = DistillBackgroundWork()
        let wake = "subagent-completed-01a1e791-91b2-79f3-9ea3-a8014b2419a6"
        work.apply(update: chunk(), promptId: wake, live: true, at: start)
        XCTAssertEqual(work.agentTurns, [wake])

        work.apply(update: ["sessionUpdate": "turn_completed", "prompt_id": wake], promptId: nil, live: true, at: start)
        XCTAssertTrue(work.agentTurns.isEmpty)

        // Distill stamps the session's current prompt id on later updates too;
        // a finished agent turn must not reopen from that stale id.
        work.apply(update: chunk(), promptId: wake, live: true, at: start)
        XCTAssertTrue(work.agentTurns.isEmpty)

        work.apply(update: chunk(), promptId: "3a53b13d-f1ff-47d7-83d8-cb7094d8c9b6", live: true, at: start)
        XCTAssertTrue(work.agentTurns.isEmpty, "a user prompt is the host's own turn, not background work")
    }

    func testRecentFinishKeepsTheSessionBusyUntilItsQuietPeriodPasses() {
        // WHY: the agent turn Distill starts for a finished subagent follows the
        // finish; restarting in that gap would kill the turn before it shows up.
        var work = DistillBackgroundWork()
        let child = UUID().uuidString
        work.apply(update: subagent("subagent_spawned", child), promptId: nil, live: true, at: start)
        work.apply(
            update: subagent("subagent_finished", child, status: "completed"),
            promptId: nil, live: true, at: start.addingTimeInterval(5)
        )
        XCTAssertTrue(work.isEmpty)
        XCTAssertTrue(work.isBusy(now: start.addingTimeInterval(20), quietPeriod: 30))
        XCTAssertFalse(work.isBusy(now: start.addingTimeInterval(36), quietPeriod: 30))
        XCTAssertFalse(DistillBackgroundWork().isBusy(now: start, quietPeriod: 30), "a session that never reported work is idle")
    }

    private func subagent(_ kind: String, _ id: String, status: String? = nil) -> [String: Any] {
        var update: [String: Any] = ["sessionUpdate": kind, "subagent_id": id, "child_session_id": id]
        if let status { update["status"] = status }
        return update
    }

    private func workflow(_ id: String, status: String) -> [String: Any] {
        ["sessionUpdate": "workflow_updated", "run_id": id, "status": status]
    }

    private func chunk() -> [String: Any] {
        ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "working"]]
    }
}
