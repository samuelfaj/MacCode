import Foundation
import CoreModel

/// Genuinely non-MainActor owner for checkpoint list SQLite query/decode.
///
/// Dispatcher and AppCommandRouter are `@MainActor`. This gateway serializes
/// list work on dedicated queues so SQLite query/decode and snapshot freeze
/// never block the main run loop. Returns only immutable `Sendable` pages.
///
/// Do not replace this with `DispatchQueue.global.sync` or a detached task that
/// races shared repository state — the queues own the work, and `SQLiteDB`
/// already serializes connection use via FULLMUTEX + its operation lock.
public final class AgentTurnCheckpointListGateway: @unchecked Sendable {
    public static let queueLabel = "io.remotecode.agent-turn-checkpoint-list"
    /// Legacy full-row lists decode every blob column; they get their own lane so
    /// one large thread cannot head-of-line block v1 metadata pages.
    public static let fullQueueLabel = "io.remotecode.agent-turn-checkpoint-list.full"

    /// Lets queued work see that its caller was cancelled.
    private final class Operation<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Error>?
        private var cancelled = false
        private var finished = false

        func install(_ continuation: CheckedContinuation<Value, Error>) {
            lock.lock()
            if cancelled || finished {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(throwing: CancellationError())
        }

        func beginWork() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return !cancelled && !finished
        }

        func finish(_ result: Result<Value, Error>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result)
        }
    }

    private let queue: DispatchQueue
    private let fullQueue: DispatchQueue
    /// Metadata page reads: WAL reader, never the writer connection.
    private let readDB: SQLiteDB
    /// Legacy full-row reads: its own WAL reader, so its blob decode cannot
    /// occupy the reader the v1 metadata page uses.
    private let fullReadDB: SQLiteDB

    // MARK: - Test probes (executor proof, not latency alone)

    /// Invoked on the list queue immediately before SQLite work (tests inject delay).
    nonisolated(unsafe) public static var queryWillRunForTesting: (() -> Void)?
    /// Extra sleep on the list queue (nanoseconds). MainActor heartbeat tests use this.
    nonisolated(unsafe) public static var queryDelayNanosecondsForTesting: UInt64 = 0
    nonisolated(unsafe) public static private(set) var queryCallCountForTesting: Int = 0
    nonisolated(unsafe) public static private(set) var queryOnMainActorCountForTesting: Int = 0
    nonisolated(unsafe) public static private(set) var queryOffMainActorCountForTesting: Int = 0

    public static func resetExecutionProbesForTesting() {
        queryWillRunForTesting = nil
        queryDelayNanosecondsForTesting = 0
        queryCallCountForTesting = 0
        queryOnMainActorCountForTesting = 0
        queryOffMainActorCountForTesting = 0
    }

    public init(db: SQLiteDB, readDB: SQLiteDB? = nil) {
        let reader = readDB ?? db
        self.readDB = reader
        self.fullReadDB = reader.makeReadOnlyPeer()
        self.queue = DispatchQueue(label: Self.queueLabel, qos: .userInitiated)
        self.fullQueue = DispatchQueue(label: Self.fullQueueLabel, qos: .userInitiated)
    }

    /// Metadata page for `agent.checkpoint.list` response_version 1.
    /// Always hops to the gateway queue — never runs query/decode on MainActor.
    public func listMetadataPage(
        threadId: AgentThreadID,
        maxEntries: Int,
        before cursor: AgentTurnCheckpointCursor?,
        expectedCatalogRevision: Int64? = nil
    ) async throws -> AgentTurnCheckpointPage {
        let operation = Operation<AgentTurnCheckpointPage>()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AgentTurnCheckpointPage, Error>) in
                operation.install(continuation)
                queue.async {
                    guard operation.beginWork() else { return }
                    Self.runProbeHooks()
                    guard operation.beginWork() else { return }
                    do {
                        let page = try AgentTurnCheckpointRepository(db: self.readDB)
                            .listMetadataPage(
                                threadId: threadId,
                                maxEntries: maxEntries,
                                before: cursor,
                                expectedCatalogRevision: expectedCatalogRevision
                            )
                        operation.finish(.success(page))
                    } catch {
                        operation.finish(.failure(error))
                    }
                }
            }
        }, onCancel: {
            operation.cancel()
        })
    }

    /// Legacy full-row list (`agent.checkpoint.list` without response_version).
    /// Own queue and own reader: decoding hundreds of MB of blobs must not delay
    /// v1 metadata pages for other clients.
    public func listFull(threadId: AgentThreadID) async throws -> [AgentTurnCheckpointSummary] {
        let operation = Operation<[AgentTurnCheckpointSummary]>()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[AgentTurnCheckpointSummary], Error>) in
                operation.install(continuation)
                fullQueue.async {
                    guard operation.beginWork() else { return }
                    Self.runProbeHooks()
                    guard operation.beginWork() else { return }
                    do {
                        let rows = try AgentTurnCheckpointRepository(db: self.fullReadDB)
                            .list(threadId: threadId)
                        operation.finish(.success(rows))
                    } catch {
                        operation.finish(.failure(error))
                    }
                }
            }
        }, onCancel: {
            operation.cancel()
        })
    }

    private static func runProbeHooks() {
        recordQueryExecutorForTesting()
        queryWillRunForTesting?()
        let delay = queryDelayNanosecondsForTesting
        if delay > 0 {
            Thread.sleep(forTimeInterval: TimeInterval(delay) / 1_000_000_000)
        }
    }

    private static func recordQueryExecutorForTesting() {
        queryCallCountForTesting += 1
        if Thread.isMainThread {
            queryOnMainActorCountForTesting += 1
        } else {
            queryOffMainActorCountForTesting += 1
        }
    }
}
