import SQLite3
import XCTest
@testable import AppShell
@testable import CoreModel
@testable import Persistence

/// WHY: `markThreadRead` clears unread and marks finished runs viewed in one
/// queued hop on the writer connection. A transient lock on the finished-run
/// write used to be swallowed, and no retry ran: opening a thread silently left
/// its runs in Activity's Just finished. Once the writer's retry unit re-runs
/// the block, its second unread read already sees `has_unread = 0`, so the mark
/// must still report the clear this request committed.
@MainActor
final class MarkThreadReadRetryTests: XCTestCase {
    func test_transientLockRetriesTheBlockAndStillReportsTheUnreadClear() async throws {
        let dir = NSTemporaryDirectory() + "RC2MarkReadRetry-" + UUID().uuidString
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        let context = try AppContext(channel: .debug, appSupportOverride: dir)
        let workspaceId = WorkspaceID(UUID())
        let thread = AgentThread(
            workspaceId: workspaceId,
            title: "mark-read-retry",
            provider: .codex,
            model: "m",
            hasUnread: true
        )
        try context.threadRepo.upsert(thread)
        let run = AgentRun(
            threadId: thread.id,
            provider: .codex,
            providerInstanceId: "codex",
            model: "m",
            status: .completed,
            startedAt: Date(timeIntervalSince1970: 10),
            finishedAt: Date(timeIntervalSince1970: 20)
        )
        try context.runRepo.upsert(run)

        // One SQLITE_BUSY on the finished-run SELECT: the unread clear has
        // committed, the finished-run stamps have not, and the block has to
        // back off and re-run.
        let injection = MarkReadBusyInjection(db: context.db)
        context.db.beforeStatementStepForTesting = { injection.inject(on: $0) }
        defer { context.db.beforeStatementStepForTesting = nil }

        let gateway = AgentAppReadGateway(db: context.db, readDB: context.readDB)
        let mark = try await gateway.markThreadRead(threadId: thread.id)

        XCTAssertTrue(injection.didInject, "the injected transient lock was never used")
        XCTAssertEqual(mark.viewedRunIDs, [run.id], "the retried block must finish the run stamps")
        XCTAssertNotNil(
            try AgentRunResultRepository(db: context.db).get(runId: run.id)?.viewedAt,
            "a contended writer must not leave the run in Just finished"
        )
        XCTAssertTrue(mark.cleared, "a retried mark_read hid the unread clear it committed")
        XCTAssertEqual(mark.workspaceId, workspaceId)
        XCTAssertEqual(try context.threadRepo.get(id: thread.id)?.hasUnread, false)
    }
}

private final class MarkReadBusyInjection: @unchecked Sendable {
    private let lock = NSLock()
    private let db: SQLiteDB
    private var injected = false

    init(db: SQLiteDB) {
        self.db = db
    }

    var didInject: Bool {
        lock.lock()
        defer { lock.unlock() }
        return injected
    }

    func inject(on sql: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !injected,
              sql.contains("FROM agent_runs r LEFT JOIN agent_run_results") else {
            return
        }
        injected = true
        // Consumed by the step that is about to run this statement.
        db.injectedResultCodesForTesting.append(SQLITE_BUSY)
    }
}
