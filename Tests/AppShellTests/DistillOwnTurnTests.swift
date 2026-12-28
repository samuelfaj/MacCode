import XCTest
@testable import AppShell
@testable import AgentRuntime
@testable import CoreModel
@testable import Persistence

/// WHY: when a background command ends after the turn that started it, Distill answers in a turn of its own.
/// MacCode did not follow that turn: the answer was neither shown nor stored, and the conversation counted
/// as idle, so that the processes of the turn were stopped after some minutes.
@MainActor
final class DistillOwnTurnTests: XCTestCase {
    func test_theAnswerAfterBackgroundWorkIsPartOfTheConversation() async throws {
        // `short`: the turn is over before MacCode has made a run of it. `waits`: it says that it waits for another command.
        for (failed, short, waits) in [
            (false, false, false), (false, true, false), (true, false, false), (true, true, false), (true, false, true), (true, true, true),
        ] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("own-turn-" + UUID().uuidString)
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
            ctx.coordinator.networkRetryDelays = [1]
            let snapshot = AgentProviderSnapshotFactory.snapshot(
                provider: .distill, models: [AgentModelDescriptor(id: "m", label: "M", provider: .distill)],
                binaryPath: program.path, authenticated: true, id: "distill", interactionModesOverride: [.default, .plan]
            )
            router.providerSnapshotsOverrideForTesting = [snapshot]
            router.rememberProviderSnapshotsForSend([snapshot])
            let thread = AgentThread(title: "build", provider: .distill, model: "m")
            try ctx.threadRepo.upsert(thread)
            func rows(_ role: AgentMessageRole) -> [String] {
                ((try? ctx.messageRepo.list(threadId: thread.id)) ?? []).filter { $0.role == role }.map(\.content)
            }
            func prompts() -> String? { try? String(contentsOf: root.appendingPathComponent("prompts"), encoding: .utf8) }

            let go = root.appendingPathComponent("go")
            if short { try Data().write(to: go) }
            if waits { try Data().write(to: root.appendingPathComponent("waits")) }
            let text = failed ? "Start the build, NETWORK DOWN" : "Start the build"
            let sent = try await router.sendAgentMessage(
                thread: thread.id, text: text, provider: nil, model: nil, permissionMode: nil, reasoningEffort: nil,
                interactionMode: .plan
            )
            let first = try XCTUnwrap(sent.runId)
            await waitUntil("the user's turn ends") { (try? ctx.runRepo.status(of: first)) == (failed ? .failed : .completed) }
            if !short {
                await waitUntil("Distill's own turn counts as running") { ctx.coordinator.activeRunId(threadId: thread.id) != nil }
                try await Task.sleep(nanoseconds: 1_500_000_000)
                XCTAssertEqual(prompts(), "plan ", "no retry beside Distill's turn, although it was due after a second")
                XCTAssertEqual(ctx.coordinator.isAutoRetryPending(threadId: thread.id), failed, "a scheduled task waits for it")
                try Data().write(to: go)
            }
            await waitUntil("its answer is stored") { rows(.assistant).contains { $0.hasSuffix("The build passed") } }
            XCTAssertTrue(IncompleteTurnContinuation.isSyntheticPrompt(rows(.user).dropFirst().first ?? ""), "shown as a system line")
            // That turn was about the build. The task that the network interrupted still has to go on.
            if failed { await waitUntil("then the failed task goes on") { rows(.assistant).last == "Went on" } }
            try await Task.sleep(nanoseconds: 1_500_000_000)
            XCTAssertEqual(rows(.user).count, failed ? 3 : 2)
            XCTAssertEqual(prompts(), failed ? "plan plan " : "plan ", "once, and in the mode of the run that failed")
            let session = try ctx.providerSessionRuntimeRepo.runtimePayloadJSON(of: thread.id) ?? nil
            XCTAssertTrue(session?.contains(#""interactionMode":"plan""#) == true, "a check on background work goes on in that mode too")
        }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(8)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), what)
    }

    /// Ends the user's turn, then answers in a turn of its own that lasts until the file `go` exists.
    private static let fakeDistill = #"""
    #!/usr/bin/env python3
    import json, os, pathlib, sys, time
    here = pathlib.Path(__file__).parent; mode = ""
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
        elif method == "session/set_mode": mode = p.get("modeId")
        if method != "session/prompt":
            send({"jsonrpc": "2.0", "id": m["id"], "result": result}); continue
        with (here / "prompts").open("a") as f: f.write(mode + " ")
        def say(text, prompt=None): send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "_meta": {"promptId": prompt or "user"}, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})
        if (here / "prompts").read_text().count(" ") > 1:
            say("Went on"); send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}}); continue
        say("Build started")
        time.sleep(0.3)
        own = "task-completed-toolu_1"
        if (here / "waits").exists(): say("[[RC_AWAITING]]\n\nThe tests still run. ", own)
        def end():
            say("passed", own)
            send({"jsonrpc": "2.0", "method": "_x.ai/session_notification", "params": {"sessionId": sid, "update": {"sessionUpdate": "turn_completed", "prompt_id": own, "stop_reason": "end_turn"}}})
        short = (here / "go").exists()
        if short: say("The build ", own); end()
        if "NETWORK DOWN" in json.dumps(p):
            send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32603, "message": "Internal error", "data": {"message": "error sending request for url (https://api.example.test)"}}})
        else:
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
        if short: continue
        say("The build ", own)
        while not (here / "go").exists() and os.getppid() != 1: time.sleep(0.02)
        end()
    """#
}
