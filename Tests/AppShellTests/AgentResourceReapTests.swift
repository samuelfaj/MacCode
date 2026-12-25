import XCTest
@testable import AppShell
@testable import AgentRuntime
import CoreModel
import Persistence

/// WHY: some minutes after a turn MacCode stops the processes that its conversation left behind. It asked only for
/// runs. Agents that went on working after the turn lost their builds and tests each time such a pass ran, also when
/// it ran for another conversation. A turn of Distill's own is a run now, so it keeps its commands as any other run.
@MainActor
final class AgentResourceReapTests: XCTestCase {
    func test_commandsStayWhileAgentsWorkAfterATurn_andForTwoHoursAfterThat() async throws {
        for (work, isAgent) in [("own turn", true), ("subagent", true), ("server", false)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("reap-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            ProviderProcessOwnership.shared.configure(fileURL: root.appendingPathComponent("provider-processes.json"))
            let ctx = try AppContext(channel: .debug, appSupportOverride: root.path)
            let router = AppCommandRouter(context: ctx)
            ctx.router = router
            let program = root.appendingPathComponent("distill")
            try Self.fakeDistill.write(to: program, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
            ctx.distillAdapter.binaryNameOverride = program.path
            defer { ctx.distillAdapter.stopAll() }
            let snapshot = AgentProviderSnapshotFactory.snapshot(
                provider: .distill, models: [AgentModelDescriptor(id: "m", label: "M", provider: .distill)],
                binaryPath: program.path, authenticated: true, id: "distill"
            )
            router.providerSnapshotsOverrideForTesting = [snapshot]
            router.rememberProviderSnapshotsForSend([snapshot])
            let thread = AgentThread(title: "build", provider: .distill, model: "m")
            try ctx.threadRepo.upsert(thread)
            let id = thread.id.value.uuidString.lowercased()

            /// A command of the conversation, as a pass for another conversation sees it.
            func isStopped(after seconds: TimeInterval = 0) -> Bool {
                let ended = ctx.agentResourceSweepInputs()
                let command = AgentResourceReaper.AgentProcessRow(
                    pid: 4242, ppid: 1, pgid: 4242, startTimeSec: 1, command: "make test",
                    env: [AgentResourceReaper.threadMarkerKey: id, AgentResourceReaper.ownerScopeKey: root.path]
                )
                return !AgentResourceReaper.select(
                    rows: [command], ownerScope: root.path,
                    threadsInUse: Set(ctx.coordinator.activeThreadIdsSnapshot().map { $0.value.uuidString.lowercased() }),
                    endedThreads: ended.endedAt,
                    isKnownThread: { $0 == id }, now: Date().addingTimeInterval(seconds), graceFor: { ended.grace[$0] ?? 0 }, kept: [], protectedPIDs: []
                ).isEmpty
            }

            let sent = try await router.sendAgentMessage(
                thread: thread.id, text: "leave: " + work, provider: nil, model: nil, permissionMode: nil, reasoningEffort: nil
            )
            let run = try XCTUnwrap(sent.runId)
            await waitUntil("the turn ends and work goes on") {
                (try? ctx.runRepo.status(of: run)) == .completed && ctx.distillAdapter.hasLiveBackgroundWork(threadId: thread.id)
                    && (work == "own turn" ? ctx.coordinator.activeRunId(threadId: thread.id) != nil : ctx.resourceReaperState.endedThreadCount == 1)
            }
            ctx.resourceReaperState.consumeReaped([id]) // a pass was here some minutes after the turn

            XCTAssertEqual(ctx.dueAgentResourceEntries(now: Date()).count, 0)
            XCTAssertEqual(isStopped(), !isAgent, "\(work): a pass for another conversation")
            guard isAgent else { continue }

            try Data().write(to: root.appendingPathComponent("end"))
            await waitUntil("the work ends and leaves a server") {
                ctx.distillAdapter.reportedBackgroundTasks(threadId: thread.id).map(\.id) == ["server"]
            }
            XCTAssertEqual(ctx.dueAgentResourceEntries(now: Date().addingTimeInterval(301)).count, 0, "\(work): it may have said that it waits")
            XCTAssertFalse(isStopped(after: 301), "\(work): it may have said that it waits")
            XCTAssertEqual(ctx.dueAgentResourceEntries(now: Date().addingTimeInterval(7201)).map(\.threadId), [thread.id])
            XCTAssertTrue(isStopped(after: 7201), "\(work): what it left behind is stopped after two hours")
        }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(8)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), what)
    }

    /// Ends the user's turn and goes on with what its text names, until the file `end` exists.
    private static let fakeDistill = #"""
    #!/usr/bin/env python3
    import json, os, pathlib, sys, time
    here = pathlib.Path(__file__).parent
    def send(value): print(json.dumps(value), flush=True)
    for line in sys.stdin:
        m = json.loads(line); method = m.get("method"); p = m.get("params") or {}; sid = p.get("sessionId") or "s"
        if "id" not in m: continue
        result = {}
        if method == "initialize":
            result = {"protocolVersion": 1, "agentCapabilities": {"loadSession": True, "promptCapabilities": {}}}
        elif method in ("session/new", "session/load"):
            result = {"sessionId": sid, "models": {"availableModels": [{"modelId": "m", "name": "M"}], "currentModelId": "m"}}
        elif method == "session/set_model":
            result = {"_meta": {"model": {"Ok": p.get("modelId")}, "canonicalModelId": p.get("modelId")}}
        elif method == "_x.ai/session/execution_mode/set":
            result = {"mode": p.get("mode")}
        if method != "session/prompt":
            send({"jsonrpc": "2.0", "id": m["id"], "result": result}); continue
        def say(text, prompt): send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "_meta": {"promptId": prompt}, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})
        def notify(update): send({"jsonrpc": "2.0", "method": "_x.ai/session_notification", "params": {"sessionId": sid, "update": update}})
        def leave_server(): notify({"sessionUpdate": "task_backgrounded", "task_id": "server", "command": "npm run dev"})
        say("Started", "user"); send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
        text = json.dumps(p); own = "task-completed-toolu_1"; child = {"subagent_id": "c", "child_session_id": "c"}
        if "leave: own turn" in text: say("[[RC_AWAITING]] The build", own)
        elif "leave: subagent" in text: notify({"sessionUpdate": "subagent_spawned", "subagent_type": "general-purpose", "description": "review", **child})
        else: leave_server(); continue
        while not (here / "end").exists() and os.getppid() != 1: time.sleep(0.02)
        if "leave: own turn" in text: notify({"sessionUpdate": "turn_completed", "prompt_id": own, "stop_reason": "end_turn"})
        else: notify({"sessionUpdate": "subagent_finished", "status": "completed", **child})
        leave_server()
    """#
}
