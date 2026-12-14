import XCTest
import AgentRuntime
import CoreModel
@testable import Surfaces

final class DistillLiveStatusTests: XCTestCase {

    func test_theModeAndTheWorkersModelReadLikeTheDistillTUI() {
        // WHY: the status line named only the main model, so a turn whose
        // subagents ran on the worker looked as if the worker was never used,
        // and Auto's mode was invisible.
        var status = DistillLiveStatus()
        XCTAssertNil(status.executionModeText)
        status.apply(method: "x.ai/session/execution_mode/changed",
                     payloadJSON: #"{"sessionId":"s","mode":"ultracode","choice":"auto","reason":"plan then fan out"}"#)
        XCTAssertEqual(status.executionModeText, "auto → ultracode")
        XCTAssertFalse(status.isEmpty)
        status.apply(method: "_x.ai/session/execution_mode/changed",
                     payloadJSON: #"{"sessionId":"s","mode":"ultrasave","choice":"ultrasave"}"#)
        XCTAssertEqual(status.executionModeText, "ultrasave", "a fixed mode has no arrow")
        status.apply(method: "x.ai/session/execution_mode/changed", payloadJSON: #"{"sessionId":"s"}"#)
        XCTAssertEqual(status.executionModeText, "ultrasave", "a notice without a mode changes nothing")

        status.apply(method: "x.ai/session_notification", payloadJSON: #"{"sessionId":"s","update":{"sessionUpdate":"subagent_progress","subagent_id":"w1","active_model":"openrouter/deepseek-v4.1-flash-eco","active_reasoning_effort":"max"}}"#)
        let worker = status.subagents.first
        XCTAssertEqual(DistillLiveStatus.modelEffortLabel(model: worker?.model, effort: worker?.effort),
                       "deepseek-v4.1-flash-eco (max)")
        XCTAssertEqual(DistillLiveStatus.modelEffortLabel(model: "claude-opus-5-5", effort: "auto (high)"),
                       "claude-opus-5-5 auto (high)")
        XCTAssertNil(DistillLiveStatus.modelEffortLabel(model: nil, effort: "max"))
    }

    func test_guestRecoveryIsVisibleOverThePreviousProviderOperation() {
        var status = DistillLiveStatus()
        let start = Date(timeIntervalSince1970: 1_000)
        status.apply(method: "_remotecode/operation",
            payloadJSON: #"{"operationId":"open","sequence":1,"revision":1,"phase":"loading_configuration","lastProgressAgeMs":0,"phaseElapsedMs":0}"#,
            receivedAt: start)
        status.apply(method: DistillGuestStage.runtimeMethod,
            payloadJSON: #"{"stage":"repairing"}"#, receivedAt: start.addingTimeInterval(2))
        XCTAssertEqual(status.headline, "Repairing Linux agent catalog…")
        XCTAssertNil(status.operationHeadline(now: start.addingTimeInterval(3)), "the timed operation label must not cover recovery")
        XCTAssertEqual(status.headlineSince, start.addingTimeInterval(2))
        status.apply(method: DistillGuestStage.runtimeMethod, payloadJSON: #"{"stage":"ready"}"#)
        XCTAssertEqual(status.headline, "Loading configuration")
        XCTAssertNotNil(status.operationHeadline(now: start.addingTimeInterval(4)))
        XCTAssertNil(status.guestStageSince)
    }

    func test_operationHeartbeatDoesNotResetProgressAndOlderUpdatesCannotReplaceNewWork() throws {
        var status = DistillLiveStatus()
        let start = Date(timeIntervalSince1970: 1_000)
        func apply(_ id: String, _ revision: Int, _ age: Double, _ now: Date, stalled: Bool = false) throws {
            let payload: [String: Any] = ["operationId": id, "sequence": 1, "revision": revision,
                "phase": "executing_tool", "lastProgressAgeMs": age, "phaseElapsedMs": age, "stalled": stalled]
            let data = try JSONSerialization.data(withJSONObject: payload)
            status.apply(method: "_remotecode/operation", payloadJSON: String(decoding: data, as: UTF8.self), receivedAt: now)
        }
        try apply("first", 1, 2_000, start)
        let progress = status.operation?.lastProgressAt
        try apply("first", 2, 0, start.addingTimeInterval(5))
        XCTAssertEqual(status.operation?.lastProgressAt, progress, "a heartbeat cannot move the last real progress forward")
        XCTAssertEqual(status.operationHeadline(now: start.addingTimeInterval(5)), "Running tool · updated 7 s ago")
        try apply("second", 3, 700_000, start.addingTimeInterval(6), stalled: true)
        try apply("first", 2, 0, start.addingTimeInterval(7))
        XCTAssertEqual(status.operation?.id, "second", "an older operation cannot replace the current one")
        XCTAssertEqual(status.operationHeadline(now: start.addingTimeInterval(7)), "Running tool · no output for 11 min")
        // WHY: a tool that only waits on a background task is silent by design; "no output" there reads as a hang.
        XCTAssertEqual(status.operationHeadline(now: start.addingTimeInterval(7), waitingOnBackground: true),
                       "Waiting for background task · 11 min")
        // WHY: while subagents work the main agent is quiet on purpose; say who it waits on, not "no output".
        XCTAssertEqual(status.operationHeadline(now: start.addingTimeInterval(7), waitingOnBackground: true, activeSubagents: 1),
                       "Waiting on 1 subagent · 11 min")
        XCTAssertEqual(status.operationHeadline(now: start.addingTimeInterval(7), activeSubagents: 3),
                       "Waiting on 3 subagents · 11 min")
    }

    /// The primary strip is one human action plus elapsed time; provider routing
    /// metadata belongs in the tooltip, never the primary line.
    func test_primaryHeadline_hasNoProviderMetadata() throws {
        var status = DistillLiveStatus()
        let start = Date(timeIntervalSince1970: 1_000)
        func payload(_ phase: String) -> String {
            #"{"operationId":"op","sequence":1,"revision":1,"phase":"\#(phase)","lastProgressAgeMs":0,"phaseElapsedMs":0}"#
        }
        status.apply(method: "_remotecode/operation", payloadJSON: payload("waiting_model"), receivedAt: start)
        status.apply(method: "_x.ai/session/models/changed",
                     payloadJSON: #"{"model":{"id":"claude/claude-haiku-5-5"},"reasoningEffort":"medium"}"#,
                     receivedAt: start)
        status.apply(method: "_x.ai/session/execution_mode/changed",
                     payloadJSON: #"{"mode":"normal","choice":"auto"}"#,
                     receivedAt: start)

        let line = try XCTUnwrap(status.primaryHeadline(now: start.addingTimeInterval(7)))
        XCTAssertEqual(line, "Thinking… · 7 s")
        XCTAssertFalse(line.contains("claude"))
        XCTAssertFalse(line.contains("auto"))
        XCTAssertFalse(line.contains("updated"))
        XCTAssertFalse(line.contains("medium"))
    }

    func test_primaryHeadline_usesTheRunningToolDescription() throws {
        var status = DistillLiveStatus()
        let start = Date(timeIntervalSince1970: 1_000)
        status.apply(
            method: "_remotecode/operation",
            payloadJSON: #"{"operationId":"op","sequence":1,"revision":1,"phase":"executing_tool","lastProgressAgeMs":0,"phaseElapsedMs":0}"#,
            receivedAt: start
        )
        XCTAssertEqual(
            status.primaryHeadline(now: start.addingTimeInterval(4), toolDescription: "Run sleep 5"),
            "Run sleep 5 · 4 s"
        )
        XCTAssertEqual(status.primaryHeadline(now: start.addingTimeInterval(4)), "Running tool · 4 s")
        XCTAssertEqual(
            status.primaryHeadline(now: start.addingTimeInterval(4), waitingOnBackground: true),
            "Waiting for background task · 4 s"
        )
    }

    /// A stalled operation that is really waiting must stay calm: no "no output"
    /// text and no red warning styling.
    func test_stalledOperationWhileWaiting_readsCalm() throws {
        var status = DistillLiveStatus()
        let start = Date(timeIntervalSince1970: 1_000)
        let payload: [String: Any] = [
            "operationId": "think", "sequence": 1, "revision": 1,
            "phase": "waiting_model", "lastProgressAgeMs": 300_000,
            "phaseElapsedMs": 300_000, "stalled": true,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        status.apply(method: "_remotecode/operation",
                     payloadJSON: String(decoding: data, as: UTF8.self),
                     receivedAt: start)

        XCTAssertEqual(status.operationHeadline(now: start.addingTimeInterval(300)),
                       "Waiting for model · no output for 10 min")
        XCTAssertTrue(status.showsStalledWarning())

        XCTAssertEqual(status.operationHeadline(now: start.addingTimeInterval(300), activeSubagents: 1),
                       "Waiting for model · updated 10 min ago",
                       "a stall while waiting on a subagent must not read as a hang")
        XCTAssertFalse(status.showsStalledWarning(activeSubagents: 1))
        XCTAssertEqual(status.operationHeadline(now: start.addingTimeInterval(300), waitingOnBackground: true),
                       "Waiting for model · updated 10 min ago")
        XCTAssertFalse(status.showsStalledWarning(waitingOnBackground: true))
    }
    private let method = "x.ai/session_notification"

    private func send(_ s: inout DistillLiveStatus, _ session: String, _ update: [String: Any], at: Date = Date()) {
        var u = update
        u["sessionUpdate"] = u["sessionUpdate"] ?? ""
        let data = try! JSONSerialization.data(withJSONObject: ["sessionId": session, "update": u])
        s.apply(method: method, payloadJSON: String(data: data, encoding: .utf8)!, receivedAt: at)
    }

    private func spawn(_ s: inout DistillLiveStatus) {
        send(&s, "main", ["sessionUpdate": "subagent_spawned", "subagent_id": "a1", "child_session_id": "c1",
                          "subagent_type": "general-purpose", "description": "goal plan writer"])
        send(&s, "main", ["sessionUpdate": "subagent_progress", "subagent_id": "a1", "child_session_id": "c1",
                          "duration_ms": 51_000, "tokens_used": 10,
                          "active_model": "meta/muse-spark-1.3-contributor", "active_reasoning_effort": "low"])
    }

    /// The strip must show the effort the call really runs at, not the session's
    /// configured default, and say when Jev is choosing it.
    func test_effortApplied_replacesConfiguredDefaultWithTheEffortInUse() {
        var s = DistillLiveStatus()
        send(&s, "main", ["sessionUpdate": "model_changed", "model_id": "claude/claude-opus-5-5", "reasoning_effort": "max"])
        XCTAssertEqual(s.modelEffortText, "claude/claude-opus-5-5 max")
        send(&s, "main", ["sessionUpdate": "effort_applied", "model_id": "claude-opus-5-5", "reasoning_effort": "low", "auto": true])
        XCTAssertEqual(s.modelEffortText, "claude/claude-opus-5-5 auto (low)")
        send(&s, "main", ["sessionUpdate": "effort_applied", "model_id": "claude-opus-5-5", "reasoning_effort": "high", "auto": false])
        XCTAssertEqual(s.modelEffortText, "claude/claude-opus-5-5 high")
        XCTAssertTrue(ProviderRuntimeEvent.isLiveStatusCarrier(method: "effort_applied"))
    }

    /// WHY: a resident Distill session sends model_changed only when the model changes,
    /// so on most turns the strip read "Running tool · updated 27s ago · auto (medium)"
    /// with no model. effort_applied names the model each call uses; the strip must
    /// always show it, and follow Jev when it routes a call to another model.
    func test_effortAppliedWithoutModelChanged_stillNamesTheModelInUse() {
        var s = DistillLiveStatus()
        send(&s, "main", ["sessionUpdate": "effort_applied", "model_id": "gpt-6.1-sol", "reasoning_effort": "medium", "auto": true])
        XCTAssertEqual(s.modelEffortText, "gpt-6.1-sol auto (medium)")
        send(&s, "main", ["sessionUpdate": "effort_applied", "model_id": "claude-sonnet-5-5", "reasoning_effort": "low", "auto": true])
        XCTAssertEqual(s.modelEffortText, "claude-sonnet-5-5 auto (low)")
        send(&s, "main", ["sessionUpdate": "effort_applied", "reasoning_effort": "high"])
        XCTAssertEqual(s.modelEffortText, "claude-sonnet-5-5 high", "an update without model_id keeps the last model")
    }

    /// PR distill#59: the Subagents popover names the tool call a running child is on,
    /// keyed by the same run id the native receipt uses, and drops it once the child ends.
    func test_subagentRecentActivity_showsLatestToolCallOnlyWhileRunning() {
        var s = DistillLiveStatus()
        let child = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
        send(&s, "main", ["sessionUpdate": "subagent_progress", "subagent_id": "a1", "child_session_id": child,
                          "tools_used": ["bash"], "recent_activity": ["Read `a.rs`", "Edit `foo.rs`"]])
        XCTAssertEqual(s.subagents[0].lastActivity, "Edit `foo.rs`", "newest title is last")
        XCTAssertEqual(s.activityByChildRun[AgentRunID(UUID(uuidString: child)!)], "Edit `foo.rs`")
        send(&s, "main", ["sessionUpdate": "subagent_progress", "subagent_id": "a1", "child_session_id": child,
                          "tools_used": ["bash", "grep"]])
        XCTAssertEqual(s.subagents[0].lastActivity, "grep", "older Distill without recent_activity falls back to tools_used")
        send(&s, "main", ["sessionUpdate": "subagent_finished", "subagent_id": "a1", "status": "completed"])
        XCTAssertNil(s.subagents[0].lastActivity)
        XCTAssertTrue(s.activityByChildRun.isEmpty, "a finished child must not keep a stale live line")
    }

    func test_childCompaction_namesSubagentSoUserSeesWhoIsBusy() {
        var s = DistillLiveStatus()
        spawn(&s)
        send(&s, "c1", ["sessionUpdate": "auto_compact_started"])
        XCTAssertEqual(s.headline, "Subagent (goal plan writer): Compacting…")
        XCTAssertEqual(s.subagents[0].phaseText, "Compacting")
        XCTAssertEqual(s.subagents[0].typeLabel, "General")
        XCTAssertEqual(s.modelEffortText, "meta/muse-spark-1.3-contributor low")
        XCTAssertNil(s.mainCompactingSince)
    }

    func test_guestStage_showsRealStartupProgressWithItsElapsedTime_thenGivesTheStripBack() throws {
        // WHY (AGENTS.md loading rules): a guest send must be acknowledged at
        // once with what is really happening, and the strip must return to
        // the turn's own status once the guest agent is up.
        var s = DistillLiveStatus()
        let start = Date()
        func stage(_ value: DistillGuestStage, at: Date) throws {
            guard case .providerRuntime(let runtime) = value.runtimeEvent else { return XCTFail("not a runtime event") }
            XCTAssertTrue(DistillLiveStatus.isCarrierMethod(runtime.method))
            s.apply(method: runtime.method, payloadJSON: runtime.payloadJSON, receivedAt: at)
        }
        try stage(.starting, at: start)
        XCTAssertEqual(s.headline, "Starting Linux agent…")
        XCTAssertEqual(s.headlineSince, start)
        XCTAssertFalse(s.isEmpty, "the strip renders the stage")
        let later = start.addingTimeInterval(3)
        try stage(.startingVM, at: later)
        XCTAssertEqual(s.headline, "Starting the bot's Linux VM…")
        XCTAssertEqual(s.headlineSince, later, "each stage counts its own time")
        send(&s, "main", ["sessionUpdate": "auto_compact_started"])
        XCTAssertEqual(s.headline, "Compacting…", "compaction outranks the startup stage")
        send(&s, "main", ["sessionUpdate": "auto_compact_completed"])
        try stage(.ready, at: later.addingTimeInterval(1))
        XCTAssertNil(s.headline)
        XCTAssertNil(s.headlineSince)
    }

    func test_mainCompaction_togglesHeadlineOnStartAndComplete() {
        var s = DistillLiveStatus()
        XCTAssertNil(s.headline)
        send(&s, "main", ["sessionUpdate": "auto_compact_started"])
        XCTAssertEqual(s.headline, "Compacting…")
        send(&s, "main", ["sessionUpdate": "auto_compact_completed"])
        XCTAssertNil(s.headline)
    }

    func test_finished_marksStatusAndStopsCompactingHeadline() {
        var s = DistillLiveStatus()
        spawn(&s)
        send(&s, "c1", ["sessionUpdate": "auto_compact_started"])
        send(&s, "main", ["sessionUpdate": "subagent_finished", "subagent_id": "a1", "status": "failed"])
        XCTAssertNil(s.headline)
        XCTAssertEqual(s.subagents[0].phaseText, "Failed")
    }

    func test_unrelatedMethodIgnored_soOtherProvidersEventsDoNotChangeStrip() {
        var s = DistillLiveStatus()
        s.apply(method: "available_commands_update", payloadJSON: "{}")
        send(&s, "main", ["sessionUpdate": "plan"])
        XCTAssertTrue(s.isEmpty)
    }

    func test_goalActiveThenCleared_stripShowsGoalOnlyWhileItExists() {
        var s = DistillLiveStatus()
        let at = Date(timeIntervalSince1970: 1_000)
        send(&s, "main", ["sessionUpdate": "goal_updated", "goal_id": "g1", "objective": "ship it",
                          "status": "active", "phase": "executing", "token_budget": 100_000,
                          "tokens_used": 12_000, "elapsed_ms": 5_000, "total_worker_rounds": 2], at: at)
        XCTAssertEqual(s.goal?.objective, "ship it")
        XCTAssertEqual(s.goal?.elapsedMs, 5_000)
        XCTAssertEqual(s.goal?.updatedAt, at, "the strip's clock counts from the update")
        XCTAssertEqual(s.goal?.rounds, 2)
        send(&s, "main", ["sessionUpdate": "goal_updated", "goal_id": "g1", "status": "cleared"])
        XCTAssertNil(s.goal)
        XCTAssertTrue(s.scheduledTasks.isEmpty)
    }

    /// Field shape of a real Distill planner pause (2026-11-30, Developer Bot).
    func test_pausedGoal_keepsReasonAndRetryTime_andAResumeClearsThem() {
        var s = DistillLiveStatus()
        send(&s, "main", ["sessionUpdate": "goal_updated", "goal_id": "g1", "objective": "ship it",
                          "status": "infra_paused", "phase": "idle", "elapsed_ms": 1_451,
                          "pause_message": "No plan was produced. Retry with /goal resume.",
                          "auto_retry_at_ms": 2_000_000])
        XCTAssertEqual(s.goal?.pauseMessage, "No plan was produced. Retry with /goal resume.")
        XCTAssertEqual(s.goal?.autoRetryAt, Date(timeIntervalSince1970: 2_000))
        send(&s, "main", ["sessionUpdate": "goal_updated", "goal_id": "g1", "objective": "ship it",
                          "status": "active", "phase": "executing", "planning": true])
        XCTAssertNil(s.goal?.pauseMessage, "every update carries the full state; no message means none")
        XCTAssertNil(s.goal?.autoRetryAt)
        XCTAssertEqual(s.goal?.planning, true)
    }

    func test_latestGoal_readsTheNewestPersistedGoalAndIgnoresOtherEvents() {
        func event(_ update: [String: Any], ms: Int64) -> ProviderRuntimeEvent {
            let payload: [String: Any] = ["sessionId": "main", "update": update]
            let json = String(data: try! JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!
            return ProviderRuntimeEvent(provider: .distill, source: "grok.acp", method: "_x.ai/session_notification",
                                        payloadJSON: json, receivedAtMs: ms)
        }
        let events = [
            event(["sessionUpdate": "goal_updated", "goal_id": "g1", "objective": "old", "status": "active"], ms: 1_000),
            event(["sessionUpdate": "goal_updated", "goal_id": "g1", "objective": "ship it", "status": "user_paused",
                   "elapsed_ms": 60_000], ms: 2_000),
            event(["sessionUpdate": "auto_compact_started"], ms: 3_000),
        ]
        let goal = DistillLiveStatus.latestGoal(in: events)
        XCTAssertEqual(goal?.objective, "ship it")
        XCTAssertEqual(goal?.status, "user_paused")
        XCTAssertEqual(goal?.updatedAt, Date(timeIntervalSince1970: 2))
        XCTAssertNil(DistillLiveStatus.latestGoal(in: [events[2]]))
    }

    func test_scheduledTaskCreatedFiredDeleted_loopsLineTracksLiveTasks() {
        var s = DistillLiveStatus()
        let fired = Date(timeIntervalSince1970: 100)
        send(&s, "main", ["sessionUpdate": "scheduled_task_created", "task_id": "t1", "prompt": "check ci",
                          "human_schedule": "every 5m"])
        XCTAssertEqual(s.scheduledTasks.map(\.id), ["t1"])
        XCTAssertEqual(s.scheduledTasks[0].humanSchedule, "every 5m")
        send(&s, "main", ["sessionUpdate": "scheduled_task_fired", "task_id": "t1"], at: fired)
        XCTAssertEqual(s.scheduledTasks[0].lastFiredAt, fired)
        XCTAssertEqual(s.scheduledTasks[0].prompt, "check ci")
        send(&s, "main", ["sessionUpdate": "scheduled_task_deleted", "task_id": "t1"])
        XCTAssertTrue(s.isEmpty)
    }

    func test_advertisedCommands_foldIntoComposerSuggestionsWithDescriptionAndHint() throws {
        // WHY: the composer must show Distill's own catalog (skills, /loop, ...) instead of a stale static list.
        let json = #"{"availableCommands":[{"name":"loop","description":"Run on interval","input":{"hint":"<interval> <prompt>"}}]}"#
        let commands = try XCTUnwrap(DistillLiveStatus.advertisedCommands(method: "available_commands_update", payloadJSON: json))
        XCTAssertEqual(commands.map(\.name), ["loop"])
        XCTAssertNil(DistillLiveStatus.advertisedCommands(method: "plan", payloadJSON: json))

        let out = AgentComposerSuggestions.suggestions(
            for: "/lo",
            snapshot: nil,
            localSlashCommands: [],
            extraCommands: commands.map { "/\($0.name)" },
            commandSubtitles: ["loop": try XCTUnwrap(commands[0].subtitle)]
        )
        XCTAssertEqual(out.first?.title, "/loop")
        XCTAssertEqual(out.first?.subtitle, "Run on interval · <interval> <prompt>")
    }

    func test_tokenFormatting_matchesTuiStyle() {
        XCTAssertEqual(DistillLiveStatus.formatTokens(135_000), "135k")
        XCTAssertEqual(DistillLiveStatus.formatTokens(1_500), "1.5k")
        XCTAssertEqual(DistillLiveStatus.formatTokens(950), "950")
    }
}
