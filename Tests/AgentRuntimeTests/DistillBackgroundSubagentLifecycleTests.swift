import XCTest
@testable import AgentRuntime
@testable import CoreModel
@testable import Persistence

/// WHY (2026-11-17): a Distill turn ended while six background subagents kept
/// running. The Subagents rows turned "Unknown" in the same second, the 45 s
/// background-await nudge then started a new run, the new run restarted the
/// Distill process (every send carries a fresh delegation capability), and the
/// restart killed the subagents. Distill reported them `cancelled`, but that
/// report arrived after the turn and was dropped, so they stayed "Unknown".
final class DistillBackgroundSubagentLifecycleTests: ProviderProcessTestCase {
    private struct Harness {
        let root: URL
        let thread: AgentThread
        let threadRepo: AgentThreadRepository
        let runRepo: AgentRunRepository
        let runtime: AgentOrchestrationRuntime
        let adapter: DistillACPAdapter
        let coordinator: AgentRunCoordinator
    }

    func test_backgroundSubagentStaysWorkingAfterItsTurnAndEndsWithDistillsReport() async throws {
        let harness = try makeHarness()
        defer { dispose(harness) }
        let child = UUID()
        try plan(harness, spawn: [child], text: "Started a background helper.")

        let first = request(harness, prompt: "start a helper")
        _ = try await harness.coordinator.startRun(first)
        try await waitUntil { (try? harness.runRepo.status(of: first.runId)) == .completed }

        let tasks = harness.coordinator.reportedBackgroundTasks(threadId: harness.thread.id)
        XCTAssertEqual(tasks.map(\.id), [child.uuidString.lowercased()])
        XCTAssertEqual(tasks.first?.description, "impl")
        XCTAssertTrue(harness.coordinator.reportedBackgroundTasks(threadId: AgentThreadID()).isEmpty)

        // The badge's persisting reconciliation must not demote a running child.
        _ = try harness.runtime.activityReceipts(threadIds: [harness.thread.id], persistLifecycleReconciliation: true)
        XCTAssertEqual(try receipt(harness, child).lifecycleStatus, .accepted, "a subagent Distill still runs is Working, not Unknown")
        XCTAssertTrue(harness.adapter.isNativeSubagentRunning(threadId: harness.thread.id, childRunId: AgentRunID(child)))
        XCTAssertEqual(
            harness.adapter.listSessions().first?.toolsMayStillRun, true,
            "the idle-session reaper must not release a process that runs a subagent"
        )

        try finish(harness, child, status: "completed")
        let ended = try await waitForReceipt(harness, child) { $0.lifecycleStatus == .finalized }
        XCTAssertEqual(ended.finalRunStatus, .completed, "Distill's report after the turn reaches the ledger")
        XCTAssertFalse(harness.adapter.isNativeSubagentRunning(threadId: harness.thread.id, childRunId: AgentRunID(child)))
        XCTAssertTrue(harness.coordinator.reportedBackgroundTasks(threadId: harness.thread.id).isEmpty)
    }

    func test_subagentKilledByAProcessRestartEndsCancelledInsteadOfUnknown() async throws {
        let harness = try makeHarness()
        defer { dispose(harness) }
        let child = UUID()
        try plan(harness, spawn: [child], text: "Started a background helper.")
        let first = request(harness, prompt: "start a helper")
        _ = try await harness.coordinator.startRun(first)
        try await waitUntil { (try? harness.runRepo.status(of: first.runId)) == .completed }

        // A user send restarts the process; the new one reports the child cancelled while loading.
        let second = request(harness, prompt: "how is it going?")
        _ = try await harness.coordinator.startRun(second)
        try await waitUntil { (try? harness.runRepo.status(of: second.runId)) == .completed }
        XCTAssertEqual(records(harness).filter { $0["method"] as? String == "session/load" }.count, 1)

        let ended = try await waitForReceipt(harness, child) { $0.lifecycleStatus == .finalized }
        XCTAssertEqual(ended.finalRunStatus, .cancelled, "the restart's real outcome, not Unknown")
    }

    func test_autoContinuationWaitsForBackgroundSubagentsInsteadOfRestartingDistill() async throws {
        let harness = try makeHarness(quietPeriod: 0.3)
        defer { dispose(harness) }
        harness.coordinator.backgroundAwaitContinuationDelay = 0.05
        harness.coordinator.backgroundWorkRecheckInterval = 0.05
        let child = UUID()
        try plan(harness, spawn: [child], text: "[[RC_AWAITING]]\n\nWaiting for the helper to finish.")

        let first = request(harness, prompt: "start a helper", permission: .fullAccess)
        _ = try await harness.coordinator.startRun(first)
        try await waitUntil { (try? harness.runRepo.status(of: first.runId)) == .completed }

        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(count(harness, "initialize"), 1, "the nudge must not restart Distill while its subagent runs")
        XCTAssertEqual(count(harness, "session/prompt"), 1)
        XCTAssertEqual(try receipt(harness, child).lifecycleStatus, .accepted)

        try finish(harness, child, status: "completed")
        try await waitUntil { self.count(harness, "session/prompt") == 2 }
        XCTAssertEqual(
            try receipt(harness, child).finalRunStatus, .completed,
            "the subagent ended on its own before the nudge ran"
        )
    }

    func test_automaticRetryWaitsForBackgroundSubagentsInsteadOfRestartingDistill() async throws {
        // WHY: ten seconds after a network failure MacCode resumed the run in a new process, and that
        // cut the subagents that the failed turn had started. A server that it had started is no reason to wait.
        let harness = try makeHarness(quietPeriod: 2)
        defer { dispose(harness) }
        let child = UUID()
        try await failOnTheNetwork(harness, retryAfter: 0.05, leaving: [child])
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertEqual(count(harness, "initialize"), 1, "the retry must not restart Distill while its subagent runs")
        XCTAssertTrue(harness.coordinator.isAutoRetryPending(threadId: harness.thread.id), "it still comes")

        var thread = try XCTUnwrap(harness.threadRepo.get(id: harness.thread.id))
        thread.permissionMode = .supervised
        try harness.threadRepo.upsert(thread)
        let permissions = NSMutableArray()
        harness.coordinator.onRunPrepared = { request, _ in permissions.add(request.permissionMode.rawValue) }
        try finish(harness, child, status: "completed")
        try await waitUntil(timeout: 1) { harness.coordinator.idleThreadsWithAgentsAtWork().isEmpty } // for the clean-up, at once
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(count(harness, "session/prompt"), 1, "Distill may still begin a turn for the subagent that ended")
        try await waitUntil { self.count(harness, "session/prompt") == 2 }
        XCTAssertEqual(try receipt(harness, child).finalRunStatus, .completed, "the subagent ended on its own before the retry")
        XCTAssertEqual(permissions as? [String], [AgentPermissionMode.supervised.rawValue], "lowered while the retry waited")
    }

    func test_stopCallsOffAnAutomaticRetryThatWaits() async throws {
        // WHY: Stop did nothing when no run was active, so the failed run went on a moment later.
        let harness = try makeHarness()
        defer { dispose(harness) }
        try await failOnTheNetwork(harness, retryAfter: 1, leaving: [])
        try await waitUntil { harness.coordinator.isAutoRetryPending(threadId: harness.thread.id) }
        harness.coordinator.stopRun(threadId: harness.thread.id)
        XCTAssertFalse(harness.coordinator.isAutoRetryPending(threadId: harness.thread.id))
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(count(harness, "session/prompt"), 1, "nothing starts after Stop")
    }

    func test_theCheckOnAWaitingAgentFollowsWhatTheUserDidMeanwhile() async throws {
        // WHY: an agent can wait for hours. Stop did nothing then, because no run was active, and the check that
        // followed started with the full access of the run before, also when the user had taken it away.
        for stops in [false, true] {
            let harness = try makeHarness(quietPeriod: 0.1)
            defer { dispose(harness) }
            harness.coordinator.backgroundAwaitContinuationDelay = 0.05
            harness.coordinator.backgroundWorkRecheckInterval = 0.05
            let child = UUID()
            try plan(harness, spawn: [child], text: "[[RC_AWAITING]]\n\nWaiting for the helper to finish.")
            let first = request(harness, prompt: "start a helper", permission: .fullAccess)
            _ = try await harness.coordinator.startRun(first)
            try await waitUntil { (try? harness.runRepo.status(of: first.runId)) == .completed }

            try await Task.sleep(nanoseconds: 300_000_000) // the check is planned a moment after the run ended
            try harness.threadRepo.setPermissionMode(of: harness.thread.id, permissionMode: .supervised)
            let permissions = NSMutableArray()
            harness.coordinator.onRunPrepared = { request, _ in permissions.add(request.permissionMode.rawValue) }
            if stops { harness.coordinator.stopRun(threadId: harness.thread.id) }
            try finish(harness, child, status: "completed")
            if stops {
                try await Task.sleep(nanoseconds: 2_500_000_000)
                XCTAssertEqual(count(harness, "session/prompt"), 1, "nothing starts after Stop")
            } else {
                try await waitUntil { self.count(harness, "session/prompt") == 2 }
                XCTAssertEqual(permissions as? [String], [AgentPermissionMode.supervised.rawValue])
            }
        }
    }

    func test_aCommandThatNeverEndsHoldsTheCheckOnAWaitingAgentForALimitedTime() async throws {
        // WHY: an agent waits in a shell loop for a line that a crashed build never writes. The check on it held
        // back as long as the loop ran, so nobody went on with the task until the user wrote.
        let harness = try makeHarness(quietPeriod: 0.1)
        defer { dispose(harness) }
        harness.coordinator.backgroundAwaitContinuationDelay = 0.05
        harness.coordinator.backgroundWorkRecheckInterval = 0.05
        harness.coordinator.backgroundCommandWaitLimit = 0.5
        let kept = NSMutableArray(), checks = NSMutableArray()
        harness.coordinator.keepsAProcess = { _ in kept.count > 0 }
        harness.coordinator.onRunPrepared = { request, _ in checks.add(request.runId.description) }
        let child = UUID()
        try plan(harness, spawn: [child], text: "[[RC_AWAITING]]\n\nWaiting for the build log.", command: "until grep done log; do sleep 5; done")
        let first = request(harness, prompt: "build", permission: .fullAccess)
        _ = try await harness.coordinator.startRun(first)
        try await waitUntil { (try? harness.runRepo.status(of: first.runId)) == .completed }
        checks.removeAllObjects()

        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(checks.count, 0, "a subagent holds it as long as it works")
        kept.add("a server that the user asked to keep")
        try finish(harness, child, status: "completed")
        _ = try await waitForReceipt(harness, child) { $0.finalRunStatus == .completed }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(checks.count, 0, "and so does a process that the user asked to keep")
        kept.removeAllObjects()
        try await waitUntil { self.count(harness, "session/prompt") == 2 }
        XCTAssertEqual(count(harness, "initialize"), 2, "the check comes although the loop still runs")
    }

    func test_subagentSpawnedAfterTheTurnEndedJoinsThatTurn() async throws {
        // WHY: a background workflow spawns its next phase after the turn ended.
        let harness = try makeHarness()
        defer { dispose(harness) }
        let first = request(harness, prompt: "run the workflow")
        _ = try await harness.coordinator.startRun(first)
        try await waitUntil { (try? harness.runRepo.status(of: first.runId)) == .completed }

        let child = UUID()
        try trigger(harness, "spawn-\(child.uuidString.lowercased())", "")
        let spawned = try await waitForReceipt(harness, child) { $0.lifecycleStatus == .accepted }
        let parent = try XCTUnwrap(harness.runtime.receipt(runId: first.runId))
        XCTAssertEqual(spawned.parentReceiptId, parent.id)
        XCTAssertEqual(spawned.provider, .distill)

        try finish(harness, child, status: "failed")
        let ended = try await waitForReceipt(harness, child) { $0.lifecycleStatus == .finalized }
        XCTAssertEqual(ended.finalRunStatus, .failed, "a failed helper never counts as done")
    }

    // MARK: - Harness

    private func makeHarness(quietPeriod: TimeInterval = 0) throws -> Harness {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("distill-bg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let agent = try writeAgent(root: root)
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: root.appendingPathComponent("support").path).run()
        let threadRepo = AgentThreadRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let thread = AgentThread(title: "background subagents", provider: .distill, model: "main")
        try threadRepo.upsert(thread)
        let runtime = AgentOrchestrationRuntime(
            repository: AgentOrchestrationRepository(db: db),
            packageVerification: { false },
            killSwitch: { true }
        )
        let adapter = DistillACPAdapter(binaryNameOverride: agent.path, backgroundWorkQuietPeriod: quietPeriod)
        let coordinator = AgentRunCoordinator(
            runRepo: runRepo,
            messageRepo: AgentMessageRepository(db: db),
            threadRepo: threadRepo,
            providerSessionRepo: ProviderSessionRuntimeRepository(db: db),
            orchestrationRuntime: runtime,
            providerAdapters: [.distill: adapter]
        )
        return Harness(root: root, thread: thread, threadRepo: threadRepo, runRepo: runRepo, runtime: runtime, adapter: adapter, coordinator: coordinator)
    }

    private func dispose(_ harness: Harness) {
        harness.adapter.stopAll()
        try? FileManager.default.removeItem(at: harness.root)
    }

    private func request(_ harness: Harness, prompt: String, permission: AgentPermissionMode = .supervised) -> AgentRunRequest {
        AgentRunRequest(
            threadId: harness.thread.id,
            provider: .distill,
            model: "main",
            cwd: harness.root.path,
            prompt: prompt,
            permissionMode: permission
        )
    }

    /// A full-access run starts subagents and a server and then fails on the network: MacCode will resume it by itself.
    private func failOnTheNetwork(_ harness: Harness, retryAfter delay: TimeInterval, leaving children: [UUID]) async throws {
        harness.coordinator.networkRetryDelays = [delay]
        harness.coordinator.backgroundWorkRecheckInterval = 0.05
        try plan(harness, spawn: children, text: "Started.", command: "npm run dev", networkFails: true)
        let run = request(harness, prompt: "start", permission: .fullAccess)
        _ = try await harness.coordinator.startRun(run)
        try await waitUntil { (try? harness.runRepo.status(of: run.runId)) == .failed }
    }

    private func plan(_ harness: Harness, spawn: [UUID], text: String, command: String = "", networkFails: Bool = false) throws {
        let plan: [String: Any] = ["spawn": spawn.map { $0.uuidString.lowercased() }, "text": text, "command": command, "networkFails": networkFails]
        try JSONSerialization.data(withJSONObject: plan)
            .write(to: harness.root.appendingPathComponent("next-prompt.json"))
    }

    private func finish(_ harness: Harness, _ child: UUID, status: String) throws {
        try trigger(harness, "finish-\(child.uuidString.lowercased())", status)
    }

    private func trigger(_ harness: Harness, _ name: String, _ contents: String) throws {
        let staging = harness.root.appendingPathComponent(".\(name)")
        try contents.write(to: staging, atomically: true, encoding: .utf8)
        try FileManager.default.moveItem(at: staging, to: harness.root.appendingPathComponent(name))
    }

    private func receipt(_ harness: Harness, _ child: UUID) throws -> AgentOrchestrationAdmissionReceipt {
        try XCTUnwrap(harness.runtime.receipt(runId: AgentRunID(child)))
    }

    private func waitForReceipt(
        _ harness: Harness,
        _ child: UUID,
        timeout: TimeInterval = 15,
        _ condition: @escaping (AgentOrchestrationAdmissionReceipt) -> Bool
    ) async throws -> AgentOrchestrationAdmissionReceipt {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let receipt = try harness.runtime.receipt(runId: AgentRunID(child)), condition(receipt) {
                return receipt
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let last = try harness.runtime.receipt(runId: AgentRunID(child))
        XCTFail("timed out; last receipt state: \(String(describing: last?.lifecycleStatus)) \(String(describing: last?.finalRunStatus))")
        throw CancellationError()
    }

    private func records(_ harness: Harness) -> [[String: Any]] {
        let url = harness.root.appendingPathComponent("requests.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    private func count(_ harness: Harness, _ method: String) -> Int {
        records(harness).filter { $0["method"] as? String == method }.count
    }

    private func waitUntil(timeout: TimeInterval = 15, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Distill-shaped ACP agent: subagents run in the agent process, keep
    /// reporting after the turn ends, and a new process reports the ones its
    /// predecessor was running as cancelled while it loads the session.
    private func writeAgent(root: URL) throws -> URL {
        let url = root.appendingPathComponent("distill-agent")
        let script = """
        #!/usr/bin/env python3
        import json, pathlib, sys, threading, time
        root = pathlib.Path(\(String(reflecting: root.path)))
        requests = root / "requests.jsonl"
        running = root / "running.txt"
        lock = threading.Lock()
        SESSION = "bg-session"
        models = {"currentModelId":"main","availableModels":[{"modelId":"main","name":"Main"}]}
        def send(value):
            with lock:
                sys.stdout.write(json.dumps(value) + "\\n")
                sys.stdout.flush()
        def notify(update):
            send({"jsonrpc":"2.0","method":"x.ai/session_notification","params":{"sessionId":SESSION,"update":update}})
        def running_children():
            return [c for c in running.read_text().split() if c] if running.exists() else []
        def set_running(children):
            running.write_text("\\n".join(children))
        def subagent(kind, child, **extra):
            update = {"sessionUpdate":kind,"subagent_id":child,"child_session_id":child}
            update.update(extra)
            return update
        def watch():
            while True:
                for trigger in sorted(root.glob("spawn-*")):
                    child = trigger.name[len("spawn-"):]
                    trigger.unlink()
                    set_running(running_children() + [child])
                    notify(subagent("subagent_spawned", child, subagent_type="general-purpose", description="review"))
                for trigger in sorted(root.glob("finish-*")):
                    child = trigger.name[len("finish-"):]
                    status = trigger.read_text().strip() or "completed"
                    trigger.unlink()
                    set_running([c for c in running_children() if c != child])
                    notify(subagent("subagent_finished", child, status=status))
                time.sleep(0.02)
        threading.Thread(target=watch, daemon=True).start()
        for line in sys.stdin:
            message = json.loads(line)
            method = message.get("method")
            params = message.get("params", {})
            with lock:
                with requests.open("a") as out:
                    out.write(json.dumps({"method":method, "sessionId":params.get("sessionId")}) + "\\n")
            if method == "initialize":
                send({"jsonrpc":"2.0","id":message["id"],"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":True}}})
            elif method == "session/new":
                send({"jsonrpc":"2.0","id":message["id"],"result":{"sessionId":SESSION,"models":models}})
            elif method == "session/load":
                for child in running_children():
                    notify(subagent("subagent_finished", child, status="cancelled", error="interrupted by process restart"))
                set_running([])
                send({"jsonrpc":"2.0","id":message["id"],"result":{"models":models}})
            elif method == "session/prompt":
                plan_file = root / "next-prompt.json"
                plan = json.loads(plan_file.read_text()) if plan_file.exists() else {}
                if plan_file.exists():
                    plan_file.unlink()
                for child in plan.get("spawn", []):
                    set_running(running_children() + [child])
                    notify(subagent("subagent_spawned", child, subagent_type="general-purpose", description="impl"))
                text = plan.get("text", "done")
                send({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":SESSION,"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":text}}}})
                if plan.get("command"):
                    notify({"sessionUpdate":"task_backgrounded","task_id":"command","command":plan["command"]})
                if plan.get("networkFails"):
                    send({"jsonrpc":"2.0","id":message["id"],"error":{"code":-32603,"message":"Internal error","data":{"message":"error sending request for url (https://api.example.test)"}}})
                else:
                    send({"jsonrpc":"2.0","id":message["id"],"result":{"stopReason":"end_turn"}})
            elif method == "_x.ai/session/execution_mode/set":
                send({"jsonrpc":"2.0","id":message["id"],"result":{"mode":params.get("mode")}})
            elif "id" in message:
                send({"jsonrpc":"2.0","id":message["id"],"result":{}})
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}
