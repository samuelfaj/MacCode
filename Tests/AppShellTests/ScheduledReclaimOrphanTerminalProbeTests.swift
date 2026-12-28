import XCTest
import CoreModel
import Persistence
@testable import AppShell

/// WHY: launch reclaim compiled the 10-column agent_runs row (including
/// error_message) just to copy status and finished_at for orphaned occurrences.
final class ScheduledReclaimOrphanTerminalProbeTests: XCTestCase {
    private func makeRepos(_ label: String) throws -> (
        AgentThreadRepository,
        AgentRunRepository
    ) {
        let tmp = NSTemporaryDirectory() + "rc2-\(label)-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        return (
            AgentThreadRepository(db: db),
            AgentRunRepository(db: db)
        )
    }

    func test_reclaimOrphans_sourceUsesTerminalProbe() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Sources/AppShell/ScheduledTaskRuntime.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(source.range(of: "private func reclaimOrphanedActiveRuns(now:"))
        let end = try XCTUnwrap(source.range(of: "private func skipMissedOccurrencesOnLaunch(now:"))
        let body = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(body.contains("context.runRepo.terminal(of: agentRunID)"))
        XCTAssertTrue(body.contains("context.runRepo.errorMessage(of: agentRunID)"))
        XCTAssertFalse(body.contains("context.runRepo.get(id: agentRunID)"))
        XCTAssertLessThan(
            try XCTUnwrap(body.range(of: "context.runRepo.terminal(of: agentRunID)")).lowerBound,
            try XCTUnwrap(body.range(of: "context.runRepo.errorMessage(of: agentRunID)")).lowerBound
        )
    }

    func test_terminalProbe_matchesStatusWithoutDurableGet() throws {
        let (threadRepo, runRepo) = try makeRepos("sched-reclaim")
        let thread = AgentThread(title: "reclaim", provider: .codex, model: "fake-model")
        try threadRepo.upsert(thread)
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let finishedAt = Date(timeIntervalSince1970: 1_700_000_012)
        let run = AgentRun(
            threadId: thread.id,
            provider: .codex,
            model: "fake-model",
            status: .completed,
            startedAt: startedAt,
            finishedAt: finishedAt,
            errorMessage: String(repeating: "e", count: 32 * 1024)
        )
        try runRepo.upsert(run)
        let getsBefore = runRepo.durableGetCountForTesting
        let probesBefore = runRepo.terminalProbeCountForTesting
        let chrome = try XCTUnwrap(runRepo.terminal(of: run.id))
        XCTAssertEqual(chrome.status, .completed)
        let probedFinished = try XCTUnwrap(chrome.finishedAt)
        XCTAssertEqual(probedFinished.timeIntervalSince1970, finishedAt.timeIntervalSince1970, accuracy: 1.0)
        XCTAssertEqual(runRepo.terminalProbeCountForTesting, probesBefore + 1)
        XCTAssertEqual(runRepo.durableGetCountForTesting, getsBefore)
        XCTAssertNil(try runRepo.terminal(of: AgentRunID()))
        let live = AgentRun(
            threadId: thread.id,
            provider: .codex,
            model: "fake-model",
            status: .running,
            startedAt: startedAt
        )
        try runRepo.upsert(live)
        let liveChrome = try XCTUnwrap(runRepo.terminal(of: live.id))
        XCTAssertEqual(liveChrome.status, .running)
        XCTAssertNil(liveChrome.finishedAt)
        XCTAssertEqual(runRepo.durableGetCountForTesting, getsBefore)
    }

    /// WHY: a run cut by quitting or a crash is the failure the user cannot have
    /// seen happen; closing it silently leaves them believing the task ran.
    @MainActor
    func test_reclaimOrphans_postsFailureNoticeOnlyForRunsClosedAsFailed() async throws {
        let tmp = NSTemporaryDirectory() + "rc2-sched-reclaim-notice-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let ctx = try AppContext(channel: .debug, appSupportOverride: tmp)
        ctx.titioNoticeCenter.start(subscribeToEvents: false)
        let store = ScheduledTaskStore(db: ctx.db)
        let threads = AgentThreadRepository(db: ctx.db)
        let runs = AgentRunRepository(db: ctx.db)

        /// An occurrence left active by the previous process. `agent` nil with
        /// `started` is a run whose agent run row is gone.
        func orphan(agent: AgentRunStatus?, started: Bool = true) throws -> (run: UUID, agentRun: AgentRunID?) {
            let task = ScheduledTask(
                title: "Nightly", prompt: "Run tests", workspaceID: WorkspaceID(), workspacePathSnapshot: "/tmp",
                runAsUser: NSUserName(), runAsUID: 501, provider: .distill, providerInstanceID: "distill",
                model: "grok-4.6", reasoningEffort: .high,
                recurrence: .daily(at: ScheduledLocalTime(hour: 9, minute: 0)!), timeZoneIdentifier: "UTC",
                nextRunAt: Date().addingTimeInterval(24 * 60 * 60)
            )
            try store.save(task)
            let claim = try store.claimManual(taskID: task.id, owner: "previous-process")
            guard started else { return (claim.run.id, nil) }
            let thread = AgentThread(title: "orphan", provider: .codex, model: "fake-model")
            try threads.upsert(thread)
            var agentRunID = AgentRunID()
            if let agent {
                let run = AgentRun(threadId: thread.id, provider: .codex, model: "fake-model", status: agent)
                try runs.upsert(run)
                agentRunID = run.id
            }
            try store.markStarted(runID: claim.run.id, threadID: thread.id, agentRunID: agentRunID)
            return (claim.run.id, agentRunID)
        }
        let interrupted = try orphan(agent: .interrupted)
        let stillRunning = try orphan(agent: .running)
        let runRowGone = try orphan(agent: nil)
        let completed = try orphan(agent: .completed)
        let cancelled = try orphan(agent: .cancelled)
        let queued = try orphan(agent: nil, started: false)

        let scheduler = ScheduledTaskScheduler(context: ctx, router: AppCommandRouter(context: ctx))
        scheduler.tick()
        await scheduler.tickTaskForTesting?.value

        let notices = TitioNoticeRepository(db: ctx.db)
        func notice(_ orphan: (run: UUID, agentRun: AgentRunID?)) throws -> TitioNoticeRecord? {
            try notices.get(key: TitioNoticeIDs.scheduledFailure(
                scheduledRunId: orphan.run.uuidString, agentRunId: orphan.agentRun?.value.uuidString))
        }
        for failed in [interrupted, stillRunning, runRowGone] {
            XCTAssertEqual(try store.run(id: failed.run)?.status, .failed)
            XCTAssertEqual(try notice(failed)?.kind, .scheduledFailed)
        }
        for other in [completed, cancelled, queued] {
            XCTAssertNotEqual(try store.run(id: other.run)?.status, .failed)
            XCTAssertNil(try notice(other))
        }
        await ctx.titioNoticeCenter.idle()
    }

    func test_terminalProbe_fasterThanDurableGet() throws {
        let (threadRepo, runRepo) = try makeRepos("sched-reclaim-bench")
        let thread = AgentThread(title: "bench", provider: .codex, model: "fake-model")
        try threadRepo.upsert(thread)
        let run = AgentRun(
            threadId: thread.id,
            provider: .codex,
            model: "fake-model",
            status: .running,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            errorMessage: String(repeating: "e", count: 32 * 1024)
        )
        try runRepo.upsert(run)
        let warmup = 3
        let samples = 5
        let iterations = 200
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return sorted[sorted.count / 2]
        }
        func timeMs(_ body: () throws -> Void) rethrows -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            try body()
            let end = DispatchTime.now().uptimeNanoseconds
            return Double(end - start) / 1_000_000.0
        }
        for _ in 0..<warmup {
            _ = try runRepo.terminal(of: run.id)
            _ = try runRepo.get(id: run.id)
        }
        var probeSamples: [Double] = []
        var getSamples: [Double] = []
        probeSamples.reserveCapacity(samples)
        getSamples.reserveCapacity(samples)
        for _ in 0..<samples {
            probeSamples.append(try timeMs {
                for _ in 0..<iterations {
                    _ = try runRepo.terminal(of: run.id)
                }
            })
            getSamples.append(try timeMs {
                for _ in 0..<iterations {
                    _ = try runRepo.get(id: run.id)
                }
            })
        }
        let probeMed = median(probeSamples)
        let getMed = median(getSamples)
        let improvement = (getMed - probeMed) / getMed * 100.0
        NSLog(
            "[perf-proof] sched-reclaim terminal_ms=%@ durable_get_ms=%@ improvement_pct=%.2f probe=%@ get=%@",
            String(probeMed), String(getMed), improvement,
            String(describing: probeSamples),
            String(describing: getSamples)
        )
        XCTAssertGreaterThan(
            improvement,
            5.0,
            "terminal probe must beat durable get by ≥5% (got \(improvement)%; probe=\(probeMed)ms get=\(getMed)ms)"
        )
    }
}
