import XCTest
@testable import AppShell
import CoreModel
import AgentRuntime
@testable import Persistence

/// S-F6: the 30 s reaper timer and the scheduled-task tick used to run their
/// SQLite work on the main thread. Under writer contention (busy_timeout plus
/// retries) that froze the UI on the timer cadence. These tests watch every
/// statement the two paths step and fail if any of them runs on main.
@MainActor
final class TimerWorkOffMainTests: XCTestCase {
    // MARK: - Provider session reaper

    func test_reaperRunsItsDatabaseWorkOffMain_andHandsTheResultToMainExactlyOnce() async throws {
        let (ctx, tmp) = try makeContext("reaper-off-main")
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let now = Date(timeIntervalSince1970: 10_000)
        let idle = AgentThread(title: "idle", provider: .codex, model: "gpt-5.5")
        try ctx.threadRepo.upsert(idle)
        try ctx.providerSessionRuntimeRepo.upsert(ProviderSessionRuntime(
            threadId: idle.id, provider: .codex, status: .completed,
            resumeCursor: "idle", updatedAt: Date(timeIntervalSince1970: 1_000)
        ))

        let spy = StatementSpy(matching: ["provider_session_runtime", "agent_threads"], gateFirst: true)
        ctx.db.beforeStatementStepForTesting = spy.record
        defer {
            spy.release()
            ctx.db.beforeStatementStepForTesting = nil
        }

        var outcomes: [Result<ProviderSessionReaperResult, Error>] = []
        var completionOnMain: [Bool] = []
        let done = expectation(description: "reap finished")
        let started = ctx.reapIdleProviderSessionsOffMain(now: now, idleAge: 60) { outcome in
            completionOnMain.append(Thread.isMainThread)
            outcomes.append(outcome)
            done.fulfill()
        }
        XCTAssertTrue(started)

        // Immediate path: the call returned while the reap is parked inside its
        // first statement, so main was never blocked by it.
        let reachedDatabase = await spy.gateEntered(timeout: 5)
        XCTAssertTrue(reachedDatabase, "the reap must reach the database")
        XCTAssertFalse(
            ctx.reapIdleProviderSessionsOffMain(now: now, idleAge: 60) { _ in XCTFail("a dropped tick must not complete") },
            "a tick landing while a reap is in flight is dropped, so two reaps never race"
        )

        spy.release()
        await fulfillment(of: [done], timeout: 10)
        ctx.db.beforeStatementStepForTesting = nil

        XCTAssertFalse(spy.statements.isEmpty, "the spy must have seen the reap's statements")
        XCTAssertEqual(spy.mainThreadStatements, [], "no reaper statement may run on the main thread")
        XCTAssertEqual(completionOnMain, [true], "the result is handed over on main, exactly once")
        let result = try XCTUnwrap(outcomes.first).get()
        XCTAssertEqual(result.stoppedThreadIds, [idle.id], "the deferred reap must still stop the idle session")
        XCTAssertEqual(try ctx.providerSessionRuntimeRepo.get(threadId: idle.id)?.status, .interrupted)

        // The in-flight latch is cleared by the owner, so the next tick runs.
        let next = expectation(description: "next reap")
        XCTAssertTrue(ctx.reapIdleProviderSessionsOffMain(now: now, idleAge: 60) { _ in next.fulfill() })
        await fulfillment(of: [next], timeout: 10)
    }

    func test_reaperFailureIsReportedOnMain_leavesSessionsUntouched_andDoesNotWedgeTheTimer() async throws {
        let (ctx, tmp) = try makeContext("reaper-off-main-failure")
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let now = Date(timeIntervalSince1970: 10_000)
        let idle = AgentThread(title: "idle victim", provider: .codex, model: "gpt-5.5")
        var corruptRunning = AgentThread(
            title: "corrupt running",
            provider: .claude,
            model: "claude-opus-4-7",
            routingConfiguration: AgentRoutingConfiguration(
                mode: .auto,
                manualSelection: AgentModelSelection(provider: .claude, modelId: "claude-opus-4-7"),
                eligibleProviders: [.claude],
                revision: 2
            )
        )
        corruptRunning.status = .running
        try ctx.threadRepo.upsert(idle)
        try ctx.threadRepo.upsert(corruptRunning)
        try ctx.providerSessionRuntimeRepo.upsert(ProviderSessionRuntime(
            threadId: idle.id, provider: .codex, status: .completed,
            resumeCursor: "idle", updatedAt: Date(timeIntervalSince1970: 1_000)
        ))
        try ctx.db.execute(
            "UPDATE agent_thread_routing SET configuration_json = '{}' "
                + "WHERE thread_id = '\(corruptRunning.id.value.uuidString)';"
        )

        var failures = 0
        var onMain = false
        let done = expectation(description: "failed reap reported")
        XCTAssertTrue(ctx.reapIdleProviderSessionsOffMain(now: now, idleAge: 60) { outcome in
            onMain = Thread.isMainThread
            if case .failure = outcome { failures += 1 }
            done.fulfill()
        })
        await fulfillment(of: [done], timeout: 10)

        XCTAssertEqual(failures, 1, "the error must surface, not be swallowed")
        XCTAssertTrue(onMain)
        XCTAssertEqual(try ctx.providerSessionRuntimeRepo.get(threadId: idle.id)?.status, .completed,
                       "a failed active-thread snapshot must stop nothing")
        let retry = expectation(description: "retry runs")
        XCTAssertTrue(
            ctx.reapIdleProviderSessionsOffMain(now: now, idleAge: 60) { _ in retry.fulfill() },
            "a failed reap must clear its in-flight latch or the reaper stops for the session"
        )
        await fulfillment(of: [retry], timeout: 10)
    }

    func test_reaperTimerUsesTheOffMainEntry_becauseTheSyncPathBlocksMainOnTheWriter() throws {
        let source = try String(
            contentsOf: repositoryRoot.appendingPathComponent("Sources/AppShell/AppDelegate.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(source.range(of: "private func reapIdleProviderSessions() {"))
        let body = String(source[start.lowerBound...].prefix(900))
        XCTAssertTrue(body.contains("context.reapIdleProviderSessionsOffMain("))
        XCTAssertFalse(body.contains("try context.reapIdleProviderSessions("))
    }

    // MARK: - Scheduled task scheduler

    func test_schedulerTickRunsItsDatabaseWorkOffMain_andFinishesTheRunExactlyOnce() async throws {
        let (ctx, tmp) = try makeContext("scheduler-off-main")
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let scheduler = ScheduledTaskScheduler(context: ctx, router: AppCommandRouter(context: ctx))
        let now = Date()
        // Launch tick on an empty store: reclaim + skip, nothing to finish.
        scheduler.tick(now: now)
        await scheduler.tickTaskForTesting?.value

        let store = ScheduledTaskStore(db: ctx.db)
        let runID = try makeRunningRun(ctx: ctx, store: store, now: now, agentStatus: .completed)

        let spy = StatementSpy(matching: ["scheduled_task"], gateFirst: true)
        ctx.db.beforeStatementStepForTesting = spy.record
        defer {
            spy.release()
            ctx.db.beforeStatementStepForTesting = nil
        }

        scheduler.tick(now: now)
        // Immediate path: tick returned while its first statement is parked.
        let reachedDatabase = await spy.gateEntered(timeout: 5)
        XCTAssertTrue(reachedDatabase, "the tick must reach the database")
        let inFlight = try XCTUnwrap(scheduler.tickTaskForTesting)
        // A timer or wake tick landing now is dropped; it must not start a second pass.
        scheduler.tick(now: now)
        spy.release()
        await inFlight.value
        ctx.db.beforeStatementStepForTesting = nil

        XCTAssertNil(scheduler.tickTaskForTesting, "the tick clears its own handle when it ends")
        XCTAssertFalse(spy.statements.isEmpty)
        XCTAssertEqual(spy.mainThreadStatements, [], "no scheduler maintenance statement may run on main")
        let runs = try store.listRuns()
        XCTAssertEqual(runs.map(\.id), [runID], "the dropped tick must not create or duplicate work")
        XCTAssertEqual(runs.first?.status, .completed, "the deferred pass must still finish the run")
    }

    func test_scheduledRunEndsWhenItsConversationIsDeleted() async throws {
        // WHY: deleting the conversation stops the run and takes its row along. The scheduler
        // waited for that row without end: the task stayed Running until MacCode was restarted,
        // later slots were skipped, and the task could be neither run nor deleted.
        let (ctx, tmp) = try makeContext("scheduler-conversation-deleted")
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let store = ScheduledTaskStore(db: ctx.db)
        let router = AppCommandRouter(context: ctx)
        let scheduler = ScheduledTaskScheduler(context: ctx, router: router)
        scheduler.tick()  // spends the reclaim of the launch
        await scheduler.tickTaskForTesting?.value
        ctx.coordinator.replaceProvider(.codex, runner: RunsUntilStopped())
        let thread = AgentThread(title: "scheduled", provider: .codex, model: "gpt-5")
        try ctx.threadRepo.upsert(thread)
        let request = AgentRunRequest(threadId: thread.id, provider: .codex, model: "gpt-5", cwd: tmp, prompt: "Run tests")
        _ = try await ctx.coordinator.startRun(request)
        let task = makeDailyTask(title: "Nightly", nextRunAt: Date().addingTimeInterval(24 * 60 * 60))
        try store.save(task)
        let occurrence = try store.claimManual(taskID: task.id, now: Date(), owner: "this-process").run.id
        try store.markStarted(runID: occurrence, threadID: thread.id, agentRunID: request.runId)
        scheduler.tick()
        await scheduler.tickTaskForTesting?.value
        XCTAssertEqual(try store.run(id: occurrence)?.status, .running)

        try await router.deleteAgentThread(thread: thread.id)
        scheduler.tick()
        await scheduler.tickTaskForTesting?.value

        XCTAssertEqual(try store.run(id: occurrence)?.status, .cancelled, "nothing can end it any more")
        XCTAssertNoThrow(try store.claimManual(taskID: task.id, now: Date(), owner: "this-process"), "Run Now must work again")
    }

    func test_resumeSkipsStaleSlotWithoutAPausedTick_becauseResumeMustNotReplayPausedWork() async throws {
        // WHY: nothing may run while Schedule Tasks is paused. This slot comes due during
        // the pause with no tick after it (ticks are ~30 s apart), so resuming must still
        // skip it instead of starting it.
        let (ctx, tmp, scheduler, viewModel) = try await makeResumeFixture("scheduler-resume-stale")
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let store = ScheduledTaskStore(db: ctx.db)
        viewModel.setSchedulerActive(false)
        let stale = makeDailyTask(title: "stale", nextRunAt: Date().addingTimeInterval(-60))
        try store.save(stale)

        viewModel.setSchedulerActive(true)
        await scheduler.tickTaskForTesting?.value

        XCTAssertTrue(try store.listRuns(taskID: stale.id).isEmpty, "a slot that passed while paused must not run on resume")
        let next = try XCTUnwrap(store.get(id: stale.id)?.nextRunAt)
        XCTAssertGreaterThan(next, Date(), "the skipped slot must move to its next future occurrence")
    }

    func test_slotDueAfterResumeStillFires_becauseOnlyStaleSlotsAreSkipped() async throws {
        // WHY: the resume skip must not drop real work. An occurrence that comes due after
        // the user turns the switch back on must run on a later tick.
        let (ctx, tmp, scheduler, viewModel) = try await makeResumeFixture("scheduler-resume-upcoming")
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let store = ScheduledTaskStore(db: ctx.db)
        viewModel.setSchedulerActive(false)
        let upcoming = makeDailyTask(title: "upcoming", nextRunAt: Date().addingTimeInterval(30))
        try store.save(upcoming)

        viewModel.setSchedulerActive(true)
        await scheduler.tickTaskForTesting?.value
        XCTAssertTrue(try store.listRuns(taskID: upcoming.id).isEmpty, "a slot not yet due at resume must not run early")

        scheduler.tick(now: Date().addingTimeInterval(120))
        await scheduler.tickTaskForTesting?.value
        XCTAssertEqual(try store.listRuns(taskID: upcoming.id).count, 1, "an occurrence due after the resume must still fire")
    }

    func test_resumeWhileAlreadyActiveKeepsDueTask_becauseNoPauseMeansNoBacklog() async throws {
        // WHY: the resume skip may only follow a real paused-to-active change. A no-op
        // toggle while the switch is on must not skip a due task that was never paused.
        let (ctx, tmp, scheduler, viewModel) = try await makeResumeFixture("scheduler-resume-noop")
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let store = ScheduledTaskStore(db: ctx.db)
        let due = makeDailyTask(title: "due", nextRunAt: Date().addingTimeInterval(-60))
        try store.save(due)

        viewModel.setSchedulerActive(true)
        await scheduler.tickTaskForTesting?.value

        XCTAssertEqual(try store.listRuns(taskID: due.id).count, 1, "a due task must run when the switch was never paused")
    }

    func test_failedResumeSkipKeepsTheMarker_andTheNextPassCompletesIt() async throws {
        // WHY: the resume marker is cleared only after the skip succeeds. If the skip
        // fails, the pass must not claim the stale slot, and the retry must still skip it.
        let (ctx, tmp, scheduler, viewModel) = try await makeResumeFixture("scheduler-resume-failure")
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let store = ScheduledTaskStore(db: ctx.db)
        viewModel.setSchedulerActive(false)
        let stale = makeDailyTask(title: "stale", nextRunAt: Date().addingTimeInterval(-60))
        try store.save(stale)
        try ctx.db.execute("""
            CREATE TRIGGER fail_scheduled_task_advance
            BEFORE UPDATE OF next_run_at ON scheduled_tasks
            BEGIN
                SELECT RAISE(ABORT, 'forced scheduled task write failure');
            END;
        """)

        viewModel.setSchedulerActive(true)
        await scheduler.tickTaskForTesting?.value
        XCTAssertTrue(try store.listRuns(taskID: stale.id).isEmpty, "a failed skip must not let the stale slot be claimed")

        try ctx.db.execute("DROP TRIGGER fail_scheduled_task_advance;")
        scheduler.tick(now: Date())
        await scheduler.tickTaskForTesting?.value

        XCTAssertTrue(try store.listRuns(taskID: stale.id).isEmpty, "the retried skip must still skip the stale slot")
        let next = try XCTUnwrap(store.get(id: stale.id)?.nextRunAt)
        XCTAssertGreaterThan(next, Date(), "the retried skip must move the slot to its next future occurrence")
    }

    func test_schedulerTickFailureKeepsTheLaunchReclaimPending_andTheNextTickCompletesIt() async throws {
        let (ctx, tmp) = try makeContext("scheduler-off-main-failure")
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let now = Date()
        let store = ScheduledTaskStore(db: ctx.db)
        // A run left `running` by a previous process: the launch tick reclaims it.
        let runID = try makeRunningRun(ctx: ctx, store: store, now: now, agentStatus: .completed)
        try ctx.db.execute("""
            CREATE TRIGGER fail_scheduled_run_update
            BEFORE UPDATE ON scheduled_task_runs
            BEGIN
                SELECT RAISE(ABORT, 'forced scheduled run write failure');
            END;
        """)
        let scheduler = ScheduledTaskScheduler(context: ctx, router: AppCommandRouter(context: ctx))

        scheduler.tick(now: now)
        await scheduler.tickTaskForTesting?.value
        XCTAssertNil(scheduler.tickTaskForTesting, "a failed tick must not wedge the scheduler")
        XCTAssertEqual(try store.listRuns().first?.status, .running, "a failed write leaves the run as it was")

        try ctx.db.execute("DROP TRIGGER fail_scheduled_run_update;")
        scheduler.tick(now: now)
        await scheduler.tickTaskForTesting?.value

        let runs = try store.listRuns()
        XCTAssertEqual(runs.map(\.id), [runID])
        XCTAssertEqual(
            runs.first?.status, .completed,
            "the launch reclaim must be retried after a failure, not marked done"
        )
    }

    func test_scheduledRunEndsWhenTheUserGoesOnInItsConversationWhileARetryWaits() async throws {
        // WHY: a scheduled run fails on the network and waits to be retried. The user writes in
        // its conversation meanwhile, so that retry never starts, but it still counted as waiting:
        // the task stayed Running until MacCode was restarted, later slots were skipped, and the
        // task could be neither run nor deleted.
        for seenWhileTheUsersRunIsActive in [false, true] {
            let (ctx, tmp) = try makeContext("scheduler-user-goes-on")
            defer { try? FileManager.default.removeItem(atPath: tmp) }
            let store = ScheduledTaskStore(db: ctx.db)
            let scheduler = ScheduledTaskScheduler(context: ctx, router: AppCommandRouter(context: ctx))
            func tick() async {
                scheduler.tick()
                await scheduler.tickTaskForTesting?.value
            }
            await tick()  // spends the reclaim of the launch
            let runner = OneNetworkFailureRunner()
            ctx.coordinator.networkRetryDelays = [600]
            ctx.coordinator.replaceProvider(.codex, runner: runner)
            let thread = AgentThread(title: "scheduled", provider: .codex, model: "gpt-5")
            try ctx.threadRepo.upsert(thread)
            func run(_ prompt: String) async throws -> AgentRunID {
                let request = AgentRunRequest(threadId: thread.id, provider: .codex, model: "gpt-5", cwd: tmp, prompt: prompt)
                _ = try await ctx.coordinator.startRun(request)
                return request.runId
            }
            let failed = try await run("Run tests")
            let task = makeDailyTask(title: "Nightly", nextRunAt: Date().addingTimeInterval(24 * 60 * 60))
            try store.save(task)
            let id = try store.claimManual(taskID: task.id, now: Date(), owner: "this-process").run.id
            try store.markStarted(runID: id, threadID: thread.id, agentRunID: failed)
            await waitUntil { ctx.coordinator.isAutoRetryPending(threadId: thread.id) }
            await tick()
            XCTAssertEqual(try store.run(id: id)?.status, .running, "a retry that will come is waited for")

            let users = try await run("skip the slow ones")
            if seenWhileTheUsersRunIsActive {
                await tick()
                XCTAssertEqual(try store.run(id: id)?.status, .running, "the work goes on in the user's run")
            }
            runner.completeTheOpenRun()
            await waitUntil { (try? ctx.runRepo.status(of: users)) == .completed }
            await tick()

            XCTAssertEqual(try store.run(id: id)?.status, seenWhileTheUsersRunIsActive ? .completed : .failed)
            XCTAssertNoThrow(try store.claimManual(taskID: task.id, now: Date(), owner: "this-process"), "Run Now must work again")
        }
    }

    // MARK: - Fixtures

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition())
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func test_aRestartKeepsTheSlotThatWaitsForTheCharger_andSkipsOneThatPassedWhileClosed() async throws {
        // WHY: the card says that the task runs when the charger is connected. A daily task that a restart dropped
        // would be a whole day late.
        let (ctx, tmp, scheduler, _) = try await makeResumeFixture("held-restart")
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let store = ScheduledTaskStore(db: ctx.db)
        let held = makeDailyTask(title: "Held", nextRunAt: Date().addingTimeInterval(-3600))
        try store.save(held)
        scheduler.lowPower = { LowPowerMode(isEnabled: true, isMacSavingEnergy: true, isOnBattery: true) }
        scheduler.tick(now: Date())
        await scheduler.tickTaskForTesting?.value
        XCTAssertTrue(try store.listRuns(taskID: held.id).isEmpty)
        let missed = makeDailyTask(title: "Missed", nextRunAt: Date().addingTimeInterval(-1800))
        try store.save(missed)

        let router = AppCommandRouter(context: ctx)
        let reopened = ScheduledTaskScheduler(context: ctx, router: router)
        reopened.tick(now: Date())
        await reopened.tickTaskForTesting?.value
        XCTAssertEqual(try store.listRuns(taskID: held.id).count, 1)
        XCTAssertTrue(try store.listRuns(taskID: missed.id).isEmpty)
    }

    private func makeContext(_ name: String) throws -> (AppContext, String) {
        let tmp = NSTemporaryDirectory() + "rc2-\(name)-" + UUID().uuidString
        return (try AppContext(channel: .debug, appSupportOverride: tmp), tmp)
    }

    /// Scheduler and window view model wired as in the app. The launch skip is
    /// consumed by a first tick, so later ticks are ordinary active ticks.
    private func makeResumeFixture(
        _ name: String
    ) async throws -> (AppContext, String, ScheduledTaskScheduler, ScheduledTasksViewModel) {
        let (ctx, tmp) = try makeContext(name)
        let router = AppCommandRouter(context: ctx)
        let scheduler = ScheduledTaskScheduler(context: ctx, router: router)
        router.scheduledTaskScheduler = scheduler
        let viewModel = ScheduledTasksViewModel(context: ctx, router: router, loadImmediately: false)
        scheduler.tick(now: Date())
        await scheduler.tickTaskForTesting?.value
        return (ctx, tmp, scheduler, viewModel)
    }

    private func makeDailyTask(title: String, nextRunAt: Date) -> ScheduledTask {
        ScheduledTask(
            title: title, prompt: "Run tests", workspaceID: WorkspaceID(), workspacePathSnapshot: "/tmp",
            runAsUser: NSUserName(), runAsUID: 501, provider: .distill, providerInstanceID: "distill",
            model: "grok-4.6", reasoningEffort: .high,
            recurrence: .daily(at: ScheduledLocalTime(hour: 9, minute: 0)!), timeZoneIdentifier: "UTC",
            nextRunAt: nextRunAt
        )
    }

    /// A scheduled run already marked running and linked to an agent run that
    /// ended with `agentStatus`. The task is not due again for a day, so no
    /// tick in these tests claims new work.
    private func makeRunningRun(
        ctx: AppContext,
        store: ScheduledTaskStore,
        now: Date,
        agentStatus: AgentRunStatus
    ) throws -> UUID {
        let thread = AgentThread(title: "scheduled", provider: .codex, model: "gpt-5")
        try ctx.threadRepo.upsert(thread)
        let agentRun = AgentRun(
            threadId: thread.id, provider: .codex, model: "gpt-5", status: agentStatus,
            startedAt: now.addingTimeInterval(-60), finishedAt: now.addingTimeInterval(-1)
        )
        try ctx.runRepo.upsert(agentRun)
        let task = ScheduledTask(
            title: "Nightly", prompt: "Run tests", workspaceID: WorkspaceID(), workspacePathSnapshot: "/tmp",
            runAsUser: NSUserName(), runAsUID: 501, provider: .distill, providerInstanceID: "distill",
            model: "grok-4.6", reasoningEffort: .high,
            recurrence: .daily(at: ScheduledLocalTime(hour: 9, minute: 0)!), timeZoneIdentifier: "UTC",
            nextRunAt: now.addingTimeInterval(24 * 60 * 60)
        )
        try store.save(task)
        let claim = try store.claimManual(taskID: task.id, now: now, owner: "previous-process")
        try store.markStarted(runID: claim.run.id, threadID: thread.id, agentRunID: agentRun.id)
        return claim.run.id
    }
}

/// Drops the connection in the first run; the next one stays open until `completeTheOpenRun()`.
private final class OneNetworkFailureRunner: AgentProviderRunner, @unchecked Sendable {
    let provider: AgentProvider = .codex
    private let lock = NSLock()
    private var starts = 0
    private var open: (@Sendable (AgentRunEvent) -> Void)?

    func listModels() async -> [AgentModelDescriptor] { [] }

    func startRun(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws -> AgentRunHandle {
        onEvent(.status(.running))
        let first = lock.withLock { starts += 1; open = onEvent; return starts == 1 }
        if first {
            Task.detached {
                onEvent(.error("[retryable:network] error decoding response body"))
                onEvent(.finished(.failed, finalMessage: nil, providerThreadId: "session-1"))
            }
        }
        return AgentRunHandle(runId: request.runId, process: nil) {}
    }

    func completeTheOpenRun() {
        let onEvent = lock.withLock { open }
        onEvent?(.event(.turnCompleted(turnId: "t", finalMessage: "done")))
        onEvent?(.finished(.completed, finalMessage: "done", providerThreadId: "session-1"))
    }
}

/// Records every stepped statement whose SQL mentions one of `fragments`, and
/// optionally parks the first one until `release()` so a test can observe the
/// caller while the database work is still in progress.
private final class StatementSpy: @unchecked Sendable {
    private let lock = NSLock()
    private let fragments: [String]
    private var gatePending: Bool
    private let entered = DispatchSemaphore(value: 0)
    private let gate = DispatchSemaphore(value: 0)
    private var released = false
    private var _statements: [(sql: String, onMain: Bool)] = []

    init(matching fragments: [String], gateFirst: Bool) {
        self.fragments = fragments
        self.gatePending = gateFirst
    }

    var statements: [String] { lock.withLock { _statements.map(\.sql) } }
    var mainThreadStatements: [String] { lock.withLock { _statements.filter(\.onMain).map(\.sql) } }

    var record: (String) -> Void {
        { [self] sql in
            guard fragments.contains(where: sql.contains) else { return }
            let shouldPark = lock.withLock { () -> Bool in
                _statements.append((sql, Thread.isMainThread))
                defer { gatePending = false }
                return gatePending && !released
            }
            guard shouldPark else { return }
            entered.signal()
            // Bounded so a regression (work back on main) fails instead of hanging.
            _ = gate.wait(timeout: .now() + 5)
        }
    }

    /// Waits off main: the tick's own Task needs the main actor to start.
    func gateEntered(timeout: TimeInterval) async -> Bool {
        let entered = entered
        return await Task.detached {
            entered.wait(timeout: .now() + timeout) == .success
        }.value
    }

    func release() {
        let first = lock.withLock { () -> Bool in
            defer { released = true }
            return !released
        }
        if first { gate.signal() }
    }
}

private final class RunsUntilStopped: AgentProviderRunner, @unchecked Sendable {
    let provider: AgentProvider = .codex
    func listModels() async -> [AgentModelDescriptor] { [] }
    func startRun(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws -> AgentRunHandle {
        onEvent(.status(.running))
        return AgentRunHandle(runId: request.runId, process: nil) {
            onEvent(.finished(.cancelled, finalMessage: nil, providerThreadId: nil))
        }
    }
}
