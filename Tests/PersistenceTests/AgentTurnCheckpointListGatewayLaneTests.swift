import XCTest
@testable import Persistence
import CoreModel

/// WHY: the legacy full-row checkpoint list decodes every blob column, so it used
/// to occupy the same serial lane and reader as the v1 metadata page. One large
/// thread could head-of-line block every other client's checkpoint browser, and a
/// client that timed out still paid for the abandoned work.
final class AgentTurnCheckpointListGatewayLaneTests: XCTestCase {
    private func makeDB() throws -> SQLiteDB {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RC2CheckpointLane-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let db = try SQLiteDB(path: dir.appendingPathComponent("checkpoints.sqlite").path)
        try Schema.migrate(db)
        return db
    }

    private func makeGateway(_ db: SQLiteDB) -> AgentTurnCheckpointListGateway {
        AgentTurnCheckpointListGateway(db: db, readDB: db.makeReadOnlyPeer())
    }

    func test_legacyFullListDoesNotDelayMetadataPage() async throws {
        let db = try makeDB()
        let gateway = makeGateway(db)
        let threadId = AgentThreadID(UUID())

        AgentTurnCheckpointListGateway.resetExecutionProbesForTesting()
        defer { AgentTurnCheckpointListGateway.resetExecutionProbesForTesting() }

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        AgentTurnCheckpointListGateway.queryWillRunForTesting = {
            AgentTurnCheckpointListGateway.queryWillRunForTesting = nil
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }

        let fullList = Task { try await gateway.listFull(threadId: threadId) }
        await Task.detached { entered.wait() }.value

        let started = DispatchTime.now()
        let page = try await gateway.listMetadataPage(threadId: threadId, maxEntries: 10, before: nil)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- started.uptimeNanoseconds) / 1_000_000

        release.signal()
        _ = try await fullList.value

        XCTAssertEqual(page.items.count, 0)
        XCTAssertLessThan(elapsedMs, 1_000,
                          "a legacy full list must not delay a v1 metadata page (took \(elapsedMs) ms)")
    }

    func test_cancelledQueuedMetadataPageDoesNotRunSQLiteWork() async throws {
        let db = try makeDB()
        let gateway = makeGateway(db)
        let threadId = AgentThreadID(UUID())

        AgentTurnCheckpointListGateway.resetExecutionProbesForTesting()
        defer { AgentTurnCheckpointListGateway.resetExecutionProbesForTesting() }

        let blockerStarted = DispatchSemaphore(value: 0)
        let releaseBlocker = DispatchSemaphore(value: 0)
        AgentTurnCheckpointListGateway.queryWillRunForTesting = {
            AgentTurnCheckpointListGateway.queryWillRunForTesting = nil
            blockerStarted.signal()
            _ = releaseBlocker.wait(timeout: .now() + 10)
        }

        let blocker = Task { try await gateway.listMetadataPage(threadId: threadId, maxEntries: 10, before: nil) }
        await Task.detached { blockerStarted.wait() }.value

        let queued = Task { try await gateway.listMetadataPage(threadId: threadId, maxEntries: 10, before: nil) }
        try await Task.sleep(nanoseconds: 50_000_000)
        queued.cancel()
        releaseBlocker.signal()

        _ = try await blocker.value
        do {
            _ = try await queued.value
            XCTFail("a metadata page cancelled while queued must not return a result")
        } catch is CancellationError {}

        XCTAssertEqual(AgentTurnCheckpointListGateway.queryCallCountForTesting, 1,
                       "the abandoned page must not spend SQLite work on a timed-out client")
    }
}
