import XCTest
@testable import AgentRuntime
import CoreModel
import Persistence

/// Side chat thread lifecycle: cap, close, and fork status.
final class SideThreadLifecycleTests: XCTestCase {
    private enum TestFailure: Error { case compensation }

    private final class SideAdapter: AgentProviderAdapter, @unchecked Sendable {
        let provider: AgentProvider
        let forkSafety: AgentProviderForkSafety

        private let lock = NSLock()
        private var childrenByKey: [String: String] = [:]
        private var _forkRequests: [AgentProviderForkRequest] = []
        private var _compensationCalls = 0
        private var _failCompensation = false
        private var _sessions: Set<AgentThreadID> = []
        private var _stopSessionCalls: [AgentThreadID] = []

        init(provider: AgentProvider = .codex) {
            self.provider = provider
            self.forkSafety = .keyedIdempotent(compensationSupported: true)
        }

        var forkRequests: [AgentProviderForkRequest] { withLock { _forkRequests } }
        var compensationCalls: Int { withLock { _compensationCalls } }
        var stopSessionCalls: [AgentThreadID] { withLock { _stopSessionCalls } }

        func failCompensation(_ fail: Bool) { withLock { _failCompensation = fail } }
        func openSession(threadId: AgentThreadID) { withLock { _sessions.insert(threadId) } }

        func forkThread(_ request: AgentProviderForkRequest) async throws -> String {
            try withLock {
                _forkRequests.append(request)
                if let existing = childrenByKey[request.idempotencyKey] { return existing }
                let child = "provider-child-\(request.childThreadId.value.uuidString.lowercased())"
                childrenByKey[request.idempotencyKey] = child
                return child
            }
        }

        func compensateFork(
            _ request: AgentProviderForkRequest,
            providerChildThreadId: String
        ) async throws {
            try withLock {
                _compensationCalls += 1
                if _failCompensation { throw TestFailure.compensation }
                if childrenByKey[request.idempotencyKey] == providerChildThreadId {
                    childrenByKey.removeValue(forKey: request.idempotencyKey)
                }
            }
        }

        func hasSession(threadId: AgentThreadID) -> Bool { withLock { _sessions.contains(threadId) } }
        func listModels() async -> [AgentModelDescriptor] { [] }
        func startSession(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws -> AgentRunHandle {
            AgentRunHandle(runId: request.runId, process: nil, cancel: {})
        }
        func sendTurn(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws -> AgentRunHandle {
            AgentRunHandle(runId: request.runId, process: nil, cancel: {})
        }
        func interruptTurn(threadId: AgentThreadID) throws {}
        func respondToRequest(threadId: AgentThreadID, requestId: String, response: AgentProviderRequestResponse) async throws {}
        func respondToUserInput(threadId: AgentThreadID, requestId: String, text: String) throws {}
        func stopSession(threadId: AgentThreadID) throws {
            withLock {
                _stopSessionCalls.append(threadId)
                _sessions.remove(threadId)
            }
        }
        func recoverSession(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws {}
        func listSessions() -> [AgentProviderSessionSummary] { [] }
        func readThread(threadId: AgentThreadID) async throws -> [AssistantEvent] { [] }
        func rollbackThread(threadId: AgentThreadID, toTurnId: String) async throws {}
        func stopAll() {}
        func streamEvents(threadId: AgentThreadID, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) throws {}

        private func withLock<T>(_ body: () throws -> T) rethrows -> T {
            lock.lock(); defer { lock.unlock() }
            return try body()
        }
    }

    private func makeDB() throws -> SQLiteDB {
        let db = try SQLiteDB(path: ":memory:")
        try Schema.migrate(db)
        return db
    }

    private func makeCoordinator(
        db: SQLiteDB,
        adapter: SideAdapter
    ) -> AgentRunCoordinator {
        AgentRunCoordinator(
            runRepo: AgentRunRepository(db: db),
            messageRepo: AgentMessageRepository(db: db),
            threadRepo: AgentThreadRepository(db: db),
            providerSessionRepo: ProviderSessionRuntimeRepository(db: db),
            providerAdapters: [adapter.provider: adapter]
        )
    }

    private func makeRootWorkspaceDB() throws -> (SQLiteDB, AgentThreadRepository) {
        let root = NSTemporaryDirectory() + "rc2-side-lifecycle-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: root).run()
        return (db, AgentThreadRepository(db: db))
    }

    /// WHY: the 20-thread workspace cap is a rail cap. A side chat is hidden
    /// from the rail, so it must neither take a slot (raising the count that
    /// triggers eviction) nor be selected as an eviction victim.
    func test_workspaceThreadCap_ignoresEphemeralRows() throws {
        let db = try makeDB()
        let repo = AgentThreadRepository(db: db)
        let workspaceId = WorkspaceID()

        let old = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        let durableA = AgentThread(workspaceId: workspaceId, title: "a", provider: .codex, model: "m", status: .completed, createdAt: old, updatedAt: old)
        let durableB = AgentThread(workspaceId: workspaceId, title: "b", provider: .codex, model: "m", status: .completed, createdAt: newer, updatedAt: newer)
        // Oldest row, so without the ephemeral guard it would be the first victim.
        let side = AgentThread(
            workspaceId: workspaceId, title: "side", provider: .codex, model: "m",
            status: .pending, createdAt: old.addingTimeInterval(-100), updatedAt: old.addingTimeInterval(-100),
            parentThreadId: durableA.id, isEphemeral: true
        )
        try repo.upsert(durableA)
        try repo.upsert(durableB)
        try repo.upsert(side)

        let deleted = try repo.enforceWorkspaceThreadLimit(workspaceId: workspaceId, limit: 2)
        XCTAssertEqual(deleted, [], "side threads must not count toward occupancy or be evicted")
        XCTAssertNotNil(try repo.get(id: side.id), "ephemeral side thread must survive the cap")
        XCTAssertNotNil(try repo.get(id: durableA.id))
        XCTAssertNotNil(try repo.get(id: durableB.id))

        // Preflight projects occupancy the same way: with 1 durable + 1 side at
        // limit 1, the side row must not inflate the projected count past the
        // one eligible durable victim.
        let secondWorkspace = WorkspaceID()
        let durableC = AgentThread(workspaceId: secondWorkspace, title: "c", provider: .codex, model: "m", status: .completed)
        let sideC = AgentThread(
            workspaceId: secondWorkspace, title: "side c", provider: .codex, model: "m",
            status: .pending, parentThreadId: durableC.id, isEphemeral: true
        )
        try repo.upsert(durableC)
        try repo.upsert(sideC)
        XCTAssertNoThrow(try repo.preflightWorkspaceThreadInsertion(workspaceId: secondWorkspace, limit: 1))
    }

    /// WHY: a deleted parent thread must not leave its side chat rows behind,
    /// while side chats of other parents and durable forks of the same parent
    /// must survive.
    func test_closeSideThreads_deletesOnlyEphemeralChildrenOfParent() async throws {
        let (db, repo) = try makeRootWorkspaceDB()
        let adapter = SideAdapter()
        let coordinator = makeCoordinator(db: db, adapter: adapter)

        let parent = AgentThread(workspaceId: WorkspaceID(), title: "parent", provider: .codex, model: "model", status: .completed)
        let otherParent = AgentThread(workspaceId: parent.workspaceId, title: "other", provider: .codex, model: "model", status: .completed)
        try repo.upsert(parent)
        try repo.upsert(otherParent)
        let side = AgentThread(title: "side", provider: .codex, model: "model", status: .pending, parentThreadId: parent.id, isEphemeral: true)
        let otherSide = AgentThread(title: "other side", provider: .codex, model: "model", status: .pending, parentThreadId: otherParent.id, isEphemeral: true)
        let durableFork = AgentThread(title: "fork", provider: .codex, model: "model", status: .pending, parentThreadId: parent.id, isEphemeral: false)
        try repo.upsert(side)
        try repo.upsert(otherSide)
        try repo.upsert(durableFork)

        XCTAssertEqual(try repo.ephemeralChildThreadIDs(parentIds: [parent.id]), [side.id])
        XCTAssertTrue(try repo.ephemeralChildThreadIDs(parentIds: []).isEmpty)

        await coordinator.closeSideThreads(parentThreadIds: [parent.id])

        XCTAssertNil(try repo.get(id: side.id), "side child of the deleted parent must be removed")
        XCTAssertNotNil(try repo.get(id: otherSide.id), "another parent's side chat must survive")
        XCTAssertNotNil(try repo.get(id: durableFork.id), "a durable fork is not an ephemeral child")
    }

    /// WHY: closing a side chat must stop the launched provider session (an
    /// idle session skips `stopRun`), and a failed provider compensation must
    /// be logged but still remove the local row so the side chat cannot linger.
    func test_closeSideThread_stopsSessionAndDeletesRowWhenCompensationThrows() async throws {
        let (db, repo) = try makeRootWorkspaceDB()
        let adapter = SideAdapter()
        adapter.failCompensation(true)
        let coordinator = makeCoordinator(db: db, adapter: adapter)

        let parent = AgentThread(workspaceId: WorkspaceID(), title: "parent", provider: .codex, model: "model", status: .completed)
        try repo.upsert(parent)
        let side = AgentThread(
            title: "side", provider: .codex, model: "model",
            providerThreadId: "provider-side-child", status: .pending,
            parentThreadId: parent.id, isEphemeral: true
        )
        try repo.upsert(side)
        adapter.openSession(threadId: side.id)

        try await coordinator.closeSideThread(threadId: side.id)

        XCTAssertEqual(adapter.stopSessionCalls, [side.id], "the side session must be released before deletion")
        XCTAssertEqual(adapter.compensationCalls, 1)
        XCTAssertNil(try repo.get(id: side.id), "the local row must still be deleted after a compensation failure")
    }

    /// WHY: a side chat has no transcript and no run until the user sends one;
    /// persisting the fork's `.completed` status showed a false "completed"
    /// pill. Durable fork children keep `.completed`.
    func test_ephemeralForkChild_isPendingBeforeAnyRun() async throws {
        let (db, repo) = try makeRootWorkspaceDB()
        let adapter = SideAdapter()
        let coordinator = makeCoordinator(db: db, adapter: adapter)
        let parent = AgentThread(
            workspaceId: WorkspaceID(), title: "parent", provider: .codex, model: "model",
            providerThreadId: "provider-parent", status: .completed
        )
        try repo.upsert(parent)
        let side = AgentThread(
            workspaceId: parent.workspaceId, title: "side", provider: parent.provider,
            model: parent.model, parentThreadId: parent.id, isEphemeral: true
        )
        let durable = AgentThread(
            workspaceId: parent.workspaceId, title: "fork", provider: parent.provider,
            model: parent.model, parentThreadId: parent.id, isEphemeral: false
        )

        let forkedSide = try await coordinator.forkThread(sourceThreadId: parent.id, childThread: side)
        XCTAssertEqual(forkedSide.status, .pending)
        XCTAssertEqual(try repo.get(id: side.id)?.status, .pending, "ephemeral side child must not start `.completed`")

        let forkedDurable = try await coordinator.forkThread(sourceThreadId: parent.id, childThread: durable)
        XCTAssertEqual(forkedDurable.status, .completed, "durable forks stay `.completed`")
    }
}
