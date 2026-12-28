import XCTest
@testable import Surfaces
import CoreModel
@testable import Persistence
@testable import AgentRuntime

/// UX-MAC_AGENT-STOP-GHOST: a surface must only claim a thread is Working while a
/// run is genuinely active, and Stop must always be able to return the surface to
/// idle.
///
/// FIELD EVIDENCE (2026-07-29, samuel-blog workspace): thread
/// 1E2D58F4's only run finished 2026-07-28T03:36Z, yet 46 hours later the Agent
/// App painted "Working for 2765m" with a live Stop button. `agent_stream_events`
/// shows seq 1604-1613 written against that finished run at 2026-07-30T01:37:25Z —
/// ten seconds after an app relaunch — all of them the recovered codex session
/// re-announcing itself (`mcpServer/startupStatus`, then the `itemStarted` it had
/// been interrupted on). Those events re-latched the Working projection, and
/// because no run was actually alive, Stop could not undo it: the first click only
/// latched "Stopping…" and the second reported "Stop is taking longer than
/// expected" while the spinner kept counting.
@MainActor
final class AgentAppGhostRunLatchTests: XCTestCase {

    private struct Harness {
        let vm: AgentAppViewModel
        let coordinator: AgentRunCoordinator
        let threadRepo: AgentThreadRepository
        let runRepo: AgentRunRepository
        let threadId: AgentThreadID
    }

    private func makeHarness() throws -> Harness {
        let tmp = NSTemporaryDirectory() + "rc2-vm-ghost-run-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo,
                                              providers: [:])
        let workspaceID = WorkspaceID()
        let vm = AgentAppViewModel(workspaceID: workspaceID, cwd: tmp,
                                   coordinator: coordinator, threadRepo: threadRepo,
                                   messageRepo: messageRepo,
                                   promptHistoryStore: PromptHistoryStore(db: db))
        let thread = AgentThread(workspaceId: workspaceID, title: "hourly", provider: .codex,
                                 model: "gpt-5.6-sol", status: .completed)
        try threadRepo.upsert(thread)
        vm.reloadThreads()
        vm.selectThread(thread.id, markRead: false)
        return Harness(vm: vm, coordinator: coordinator, threadRepo: threadRepo,
                       runRepo: runRepo, threadId: thread.id)
    }

    /// The exact frame codex replays when a recovered app-server session reconnects.
    private func mcpStartupEvent() -> AssistantEvent {
        .providerRuntime(ProviderRuntimeEvent(
            provider: .codex,
            source: "codex",
            method: "mcpServer/startupStatus",
            payloadJSON: #"{"server":"remote-code","state":"ready"}"#,
            receivedAtMs: 1
        ))
    }

    private func waitAsync(_ desc: String, timeout: TimeInterval = 4, _ cond: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out waiting for: \(desc)")
    }

    func test_recoveredSessionEventForFinishedRunDoesNotRelatchWorking() async throws {
        let h = try makeHarness()
        // Durable truth after a relaunch: the run ended yesterday. `terminalRunIds`
        // is in-memory only, so this fresh surface has never seen it end.
        let finished = AgentRun(threadId: h.threadId, provider: .codex, model: "gpt-5.6-sol",
                                status: .completed,
                                startedAt: Date().addingTimeInterval(-46 * 3600),
                                finishedAt: Date().addingTimeInterval(-46 * 3600 + 240))
        try h.runRepo.upsert(finished)
        // The coordinator stores a stream event before fanning it out to observers
        // (store-before-loss), so a real surface only ever sees replayed content the
        // next open bundle already contains. This spec calls the observer directly,
        // which makes the event non-durable — injecting it into the still-in-flight
        // open would just be erased by the replay swap, a state production cannot
        // reach. Settle the seed open first so the paint assertion measures the gate.
        await h.vm.waitForSelectThreadHydrationForTesting()

        h.vm.runCoordinator(h.coordinator, didReceive: mcpStartupEvent(),
                            run: finished.id, threadId: h.threadId)

        // The event must still paint (this is transcript content, not a lie about
        // liveness) — that is what proves the gate is on the latch, not the stream.
        await waitAsync("replayed provider event still reaches the timeline") {
            !h.vm.timeline.providerRuntimeEvents.isEmpty
        }
        XCTAssertFalse(h.vm.isThreadStartingOrRunning(h.threadId),
                       "a stream event for a run that finished 46h ago must not make the thread Working again")
        XCTAssertNil(h.vm.currentRunId,
                     "a finished run must not become the surface's current run (Stop would target a dead run)")
        XCTAssertNil(h.vm.runStartedAt,
                     "no Working-for clock may start for a run that is not active")
        XCTAssertNotEqual(h.vm.status, .running,
                          "thread status must stay terminal so the composer sends instead of queueing")
    }

    func test_liveRunStillLatchesWorkingFromStreamEvents() async throws {
        // Guard against over-correcting: a run the coordinator has committed as
        // pending/running (events can precede handle registration) must still
        // drive the Working projection off its stream events.
        let h = try makeHarness()
        let live = AgentRun(threadId: h.threadId, provider: .codex, model: "gpt-5.6-sol",
                            status: .running)
        try h.runRepo.upsert(live)

        h.vm.runCoordinator(h.coordinator, didReceive: mcpStartupEvent(),
                            run: live.id, threadId: h.threadId)

        await waitAsync("durable running run latches Working") {
            h.vm.currentRunId == live.id && h.vm.status == .running
        }
        XCTAssertTrue(h.vm.isThreadStartingOrRunning(h.threadId))
        XCTAssertNotNil(h.vm.runStartedAt)
    }

    func test_stopClearsWorkingProjectionWhenTheRunAlreadyFinished() async throws {
        // "It's never stopping when done": the turn ends, the surface keeps
        // spinning, and Stop must be the escape hatch instead of latching
        // "Stopping…" forever on a run that no longer exists.
        let h = try makeHarness()
        let run = AgentRun(threadId: h.threadId, provider: .codex, model: "gpt-5.6-sol",
                           status: .running)
        try h.runRepo.upsert(run)
        h.vm.runCoordinator(h.coordinator, didReceive: mcpStartupEvent(),
                            run: run.id, threadId: h.threadId)
        await waitAsync("surface latches Working for the live run") {
            h.vm.isThreadStartingOrRunning(h.threadId)
        }
        // The run reaches its terminal state without the surface ever seeing
        // didFinish (workspace-filtered miss, relaunch, or a dropped observer).
        try h.runRepo.markStopped(id: run.id, status: .completed)
        XCTAssertTrue(h.vm.isThreadStartingOrRunning(h.threadId),
                      "precondition: the stale Working projection is what the user is looking at")

        h.vm.stop()

        XCTAssertFalse(h.vm.isStopping,
                       "Stop must not latch Stopping… when there is no run left to interrupt")
        XCTAssertFalse(h.vm.isThreadStartingOrRunning(h.threadId),
                       "Stop must return the thread to idle so the composer works again")
        XCTAssertNil(h.vm.currentRunId)
        XCTAssertNil(h.vm.runStartedAt)
        XCTAssertFalse(h.vm.statusMessage.contains("taking longer"),
                       "clearing a stale projection is not a stop timeout — no scary banner")
    }

    /// Ordering guard (Codex advisory, 2026-07-29): the stale-projection branch must
    /// NOT shadow the second-click force stop. The first Stop synthesizes a durable
    /// cancelled terminal with `providerTerminalAcknowledged: false` and releases
    /// coordinator ownership while the provider's own teardown is still outstanding —
    /// so at that instant the thread looks "not stoppable" even though a live adapter
    /// session remains. Only `stopAndAwaitTermination` releases that session, so a
    /// second click while `isStopping` must still reach it.
    func test_secondStopClickStillForcesProviderSessionTeardown() async throws {
        let tmp = NSTemporaryDirectory() + "rc2-vm-ghost-force-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let adapter = SessionCountingAdapter(provider: .codex)
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo,
                                              providerAdapters: [.codex: adapter])
        let workspaceID = WorkspaceID()
        let vm = AgentAppViewModel(workspaceID: workspaceID, cwd: tmp,
                                   coordinator: coordinator, threadRepo: threadRepo,
                                   messageRepo: messageRepo,
                                   promptHistoryStore: PromptHistoryStore(db: db))
        // Durably terminal thread + no coordinator ownership: exactly the window
        // right after the first Stop claimed its terminal. stopRun(threadId:) alone
        // will not touch the adapter here, so only the force path can free it.
        let thread = AgentThread(workspaceId: workspaceID, title: "force stop", provider: .codex,
                                 model: "gpt-5.6-luna", status: .completed)
        try threadRepo.upsert(thread)
        vm.reloadThreads()
        vm.selectThread(thread.id, markRead: false)
        vm.isStopping = true

        vm.stop()

        await waitAsync("second Stop click reaches provider session teardown", timeout: 12) {
            adapter.stopSessionCount > 0
        }
        await waitAsync("force stop releases the Stopping… latch", timeout: 12) {
            vm.isStopping == false
        }
    }

    func test_stopButtonStateStopsShowingAfterStaleProjectionCleared() async throws {
        let h = try makeHarness()
        let run = AgentRun(threadId: h.threadId, provider: .codex, model: "gpt-5.6-sol",
                           status: .running)
        try h.runRepo.upsert(run)
        h.vm.runCoordinator(h.coordinator, didReceive: mcpStartupEvent(),
                            run: run.id, threadId: h.threadId)
        await waitAsync("surface latches Working for the live run") {
            h.vm.selectedThreadRunIsStartingOrRunning
        }
        try h.runRepo.markStopped(id: run.id, status: .completed)
        h.vm.stop()
        XCTAssertEqual(
            AgentAppViewModel.stopButtonState(
                runActive: h.vm.selectedThreadRunIsStartingOrRunning,
                isStopping: h.vm.isStopping
            ),
            .hidden,
            "with the stale projection gone the Stop affordance must disappear, not sit on Stopping…"
        )
    }

    /// The Stopping… latch belongs to the thread that was stopped. Without that,
    /// thread A's latch follows the user to running thread B, and B's first Stop
    /// takes the force branch and tears down B's provider session.
    func test_stoppingLatchDoesNotFollowSwitchToAnotherRunningThread() async throws {
        let h = try makeSwitchHarness()
        await h.open(0)
        h.vm.stop()
        XCTAssertTrue(h.vm.isStopping, "precondition: thread A is stopping")

        await h.open(1)
        XCTAssertFalse(h.vm.isStopping,
                       "a Stopping… latch for thread A must not paint on running thread B")

        // A soft stop tears the session down once; the force branch repeats teardown
        // until termination, so the delta separates the two paths.
        let teardownsBeforeStop = h.adapter.stopSessionCount
        h.vm.stop()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(h.adapter.stopSessionCount - teardownsBeforeStop, 1,
                       "B's first Stop must be a soft interrupt, not a force stop that tears down its session")
    }

    /// Returning to the thread that is still stopping keeps its latch, so its
    /// next Stop still reaches the force path instead of looking like a fresh run.
    func test_stoppingLatchReturnsWhenSwitchingBackToStillRunningStoppedThread() async throws {
        let h = try makeSwitchHarness()
        await h.open(0)
        h.vm.stop()
        await h.open(1)
        await h.open(0)
        XCTAssertTrue(h.vm.isStopping,
                      "thread A is still tracked and was the stopped thread, so the latch must come back")
    }

    /// Two pending Stops on different threads must both survive switching. A single
    /// slot would forget A the moment B is stopped, so returning to A would show
    /// a fresh Stop instead of "Stopping… (click to force)" and the next click
    /// would soft-interrupt a run that was already asked to stop.
    func test_bothPendingStopsSurviveSwitchingBetweenThreads() async throws {
        let h = try makeSwitchHarness()
        await h.open(0)
        h.vm.stop()
        await h.open(1)
        h.vm.stop()

        await h.open(0)
        XCTAssertTrue(h.vm.isStopping, "A's Stop must still show after B was stopped")
        await h.open(1)
        XCTAssertTrue(h.vm.isStopping, "B's Stop must still show after A was re-selected")
    }

    /// A run finishing must clear only its own thread's latch. The finish of A
    /// arrives while B is selected; B's own Stop-free state must stay clean and A
    /// must not be re-latched when it is opened again, because it has no run left.
    func test_finishingStoppedThreadWhileAnotherIsSelectedLeavesNoLatch() async throws {
        let h = try makeSwitchHarness()
        await h.open(0)
        h.vm.stop()
        await h.open(1)
        XCTAssertFalse(h.vm.isStopping, "precondition: B is not stopped")

        await h.finish(0, test: self)
        XCTAssertFalse(h.vm.isStopping, "A finishing must not touch the selected thread B")
        await h.open(0)
        XCTAssertFalse(h.vm.isStopping, "A finished, so its pending Stop must not come back")
    }

    /// Stopping B must not erase A's pending latch, and B finishing must not clear
    /// A either. A is still running and was asked to stop, so reopening it must
    /// keep showing that Stop was requested.
    func test_finishingOtherThreadKeepsStillRunningStoppedThreadLatched() async throws {
        let h = try makeSwitchHarness()
        await h.open(0)
        h.vm.stop()
        await h.open(1)
        h.vm.stop()

        await h.finish(1, test: self)
        await h.open(0)
        XCTAssertTrue(h.vm.isStopping,
                      "B finishing must not clear A's latch while A is still running")
    }

    /// WHY: the scheduled-stop result is written to the view-model-wide statusMessage.
    /// If the user switches to B before it lands, B must not show "Could not stop
    /// scheduled run", because that failure belongs to A's run. The failure is still
    /// A's to report, so reselecting A must show it (not be silently dropped).
    func test_scheduledStopFailureForPreviousThreadDoesNotPaintOnSelectedThread() async throws {
        let h = try makeSwitchHarness()
        let gate = ScheduledStopGate()
        h.vm.isScheduledThreadRunning = { $0 == h.threads[0].id }
        h.vm.stopScheduledThread = { _, _ in await gate.wait() }
        await h.open(0)
        h.vm.stop()
        await waitAsync("scheduled stop of thread A is in flight") { gate.isEntered }

        await h.open(1)
        gate.release()
        // The result is stored for A only once A's Task has run past the await.
        await waitAsync("A's scheduled-stop result is held for A") {
            h.vm.pendingStopStatusForTesting(h.threads[0].id) != nil
        }
        XCTAssertEqual(h.vm.statusMessage, "",
                       "A's scheduled-stop failure must not show on the selected thread B")

        await h.open(0)
        XCTAssertEqual(h.vm.statusMessage,
                       L("Could not stop scheduled run (scheduler unavailable or run not owned)."),
                       "A's failure must show when A is reselected, not be dropped")
    }

    /// Positive control for the test above: with A still selected the same failure
    /// must reach the status line, so the empty result above proves the selection guard.
    func test_scheduledStopFailureShowsOnStillSelectedThread() async throws {
        let h = try makeSwitchHarness()
        let gate = ScheduledStopGate()
        h.vm.isScheduledThreadRunning = { $0 == h.threads[0].id }
        h.vm.stopScheduledThread = { _, _ in await gate.wait() }
        await h.open(0)
        h.vm.stop()
        await waitAsync("scheduled stop of thread A is in flight") { gate.isEntered }

        gate.release()
        let expected = L("Could not stop scheduled run (scheduler unavailable or run not owned).")
        await waitAsync("A's scheduled-stop failure reaches the status line") { h.vm.statusMessage == expected }

        XCTAssertEqual(h.vm.statusMessage, expected)
    }

    /// WHY: a refusal left in the status line ("A run is already preparing…") must
    /// not hide that this Stop did not work, or the user believes the run ended.
    func test_slowStopIsReportedOverAnOlderStatus() async throws {
        let h = try makeSwitchHarness()
        // The scheduled run outlives the coordinator stop, which returns cleanly.
        h.vm.isScheduledThreadRunning = { $0 == h.threads[0].id }
        h.vm.stopScheduledThread = { _, _ in true }
        await h.open(0)
        h.vm.stop()
        h.vm.statusMessage = L("A run is already preparing. Stop it first, or wait.")
        var ended = h.runs[0]
        ended.status = .completed
        try h.runRepo.upsert(ended)

        h.vm.stop()

        let expected = L("Stop is taking longer than expected. Try again or restart the agent.")
        await waitAsync("slow stop reaches the status line") { h.vm.statusMessage == expected }
    }

    /// WHY: when this Stop itself failed, its "Force stop:" reason says more than
    /// the generic slow-stop text and must stay.
    func test_forceStopFailureKeepsItsReason() async throws {
        let h = try makeSwitchHarness()
        // The durable row stays running, so the hard stop times out and throws.
        h.vm.coordinator.hardStopTimeout = 0.2
        h.vm.isScheduledThreadRunning = { $0 == h.threads[0].id }
        h.vm.stopScheduledThread = { _, _ in true }
        await h.open(0)
        h.vm.stop()

        h.vm.stop()

        await waitAsync("force stop reason shows") { h.vm.statusMessage.hasPrefix(L("Force stop: %1$@", "")) }
    }

    @MainActor
    private struct SwitchHarness {
        let vm: AgentAppViewModel
        let adapter: SessionCountingAdapter
        let runRepo: AgentRunRepository
        let threads: [AgentThread]
        let runs: [AgentRun]

        /// Opens thread `index` and seeds its tracked run, as a real run start would.
        func open(_ index: Int) async {
            vm.selectThread(threads[index].id, markRead: false)
            await vm.waitForSelectThreadHydrationForTesting()
            vm.seedRunThreadProjectionForTesting(runId: runs[index].id, threadId: threads[index].id)
        }

        /// Finishes thread `index`'s run through the coordinator observer seam, as
        /// the real terminal callback would, and waits until the surface dropped it.
        func finish(_ index: Int, test: AgentAppGhostRunLatchTests) async {
            vm.runCoordinator(vm.coordinator, didFinish: runs[index].id, threadId: threads[index].id,
                              status: .completed, finalMessage: nil, providerThreadId: nil)
            await test.waitAsync("finished run dropped from tracking") {
                vm.trackedRunIdForTesting(threads[index].id) == nil
            }
        }
    }

    private func makeSwitchHarness() throws -> SwitchHarness {
        let tmp = NSTemporaryDirectory() + "rc2-vm-ghost-switch-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let adapter = SessionCountingAdapter(provider: .codex)
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo,
                                              providerAdapters: [.codex: adapter])
        let workspaceID = WorkspaceID()
        let vm = AgentAppViewModel(workspaceID: workspaceID, cwd: tmp,
                                   coordinator: coordinator, threadRepo: threadRepo,
                                   messageRepo: messageRepo,
                                   promptHistoryStore: PromptHistoryStore(db: db))
        var threads: [AgentThread] = []
        var runs: [AgentRun] = []
        for title in ["thread A", "thread B"] {
            let thread = AgentThread(workspaceId: workspaceID, title: title, provider: .codex,
                                     model: "gpt-5.6-luna", status: .running)
            try threadRepo.upsert(thread)
            let run = AgentRun(threadId: thread.id, provider: .codex, model: "gpt-5.6-luna",
                               status: .running)
            try runRepo.upsert(run)
            threads.append(thread)
            runs.append(run)
        }
        vm.reloadThreads()
        return SwitchHarness(vm: vm, adapter: adapter, runRepo: runRepo, threads: threads, runs: runs)
    }
}

/// Holds a scheduled-stop call open until the test releases it, then reports "not accepted".
private final class ScheduledStopGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Bool, Never>?
    private var entered = false
    private var released = false

    var isEntered: Bool {
        lock.lock(); defer { lock.unlock() }
        return entered
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            entered = true
            if released {
                lock.unlock()
                continuation.resume(returning: false)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume(returning: false)
    }
}

/// Minimal adapter that always reports a live session and counts teardowns, so a
/// test can prove the force-stop path reached `stopSession`.
private final class SessionCountingAdapter: AgentProviderAdapter, @unchecked Sendable {
    let provider: AgentProvider
    private let lock = NSLock()
    private var _stopSessionCount = 0

    var stopSessionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _stopSessionCount
    }

    init(provider: AgentProvider) { self.provider = provider }

    func listModels() async -> [AgentModelDescriptor] { [] }
    func startSession(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws -> AgentRunHandle {
        AgentRunHandle(runId: request.runId, process: nil) {}
    }
    func sendTurn(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws -> AgentRunHandle {
        AgentRunHandle(runId: request.runId, process: nil) {}
    }
    func interruptTurn(threadId: AgentThreadID) throws {}
    func respondToRequest(threadId: AgentThreadID, requestId: String, response: AgentProviderRequestResponse) async throws {}
    func respondToUserInput(threadId: AgentThreadID, requestId: String, text: String) throws {}
    func cancelUserInput(threadId: AgentThreadID, requestId: String) throws {}
    func stopSession(threadId: AgentThreadID) throws {
        lock.lock()
        _stopSessionCount += 1
        lock.unlock()
    }
    func recoverSession(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws {}
    func listSessions() -> [AgentProviderSessionSummary] { [] }
    func hasSession(threadId: AgentThreadID) -> Bool { true }
    func readThread(threadId: AgentThreadID) async throws -> [AssistantEvent] { [] }
    func forkThread(threadId: AgentThreadID) async throws -> String { "child" }
    func forkThread(_ request: AgentProviderForkRequest) async throws -> String { "child" }
    func compensateFork(_ request: AgentProviderForkRequest, providerChildThreadId: String) async throws {}
    func rollbackThread(threadId: AgentThreadID, toTurnId: String) async throws {}
    func stopAll() {}
    func stopAllForAppTermination() {}
    func streamEvents(threadId: AgentThreadID, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) throws {}
}
