import XCTest
@testable import AppShell
@testable import CoreModel
@testable import Persistence

/// WHY: the checkpoint list gateway used to be built on the writer connection, so
/// a v1 page ran its catalog-revision read, page scan and per-row decode inside
/// the writer's operation gate. Event appends, command receipts and run upserts
/// waited for the whole page, and a busy writer delayed the page. Paired-device
/// checkpoint reads must run on a WAL reader.
@MainActor
final class AgentCheckpointReadIsolationTests: XCTestCase {
    private func makeContext() throws -> AppContext {
        let dir = NSTemporaryDirectory() + "RC2CheckpointIsolation-" + UUID().uuidString
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return try AppContext(channel: .debug, appSupportOverride: dir)
    }

    private func holdWriter(_ writer: SQLiteDB) -> (release: DispatchSemaphore, done: DispatchSemaphore) {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            writer.performSync { db in
                try? db.execute("BEGIN IMMEDIATE;")
                started.signal()
                _ = release.wait(timeout: .now() + 5)
                try? db.execute("COMMIT;")
            }
            done.signal()
        }
        started.wait()
        return (release, done)
    }

    func test_checkpointPageReadsWhileWriterIsHeld() async throws {
        let context = try makeContext()
        XCTAssertFalse(context.readDB === context.db,
                       "file-backed hosts must give checkpoint reads their own connection")
        let thread = AgentThread(title: "checkpoints", provider: .codex, model: "m")
        try context.threadRepo.upsert(thread)

        let held = holdWriter(context.db)
        let started = DispatchTime.now()
        let page = try await context.checkpointListGateway.listMetadataPage(
            threadId: thread.id,
            maxEntries: 20,
            before: nil
        )
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- started.uptimeNanoseconds) / 1_000_000
        held.release.signal()
        held.done.wait()

        XCTAssertEqual(page.items.count, 0)
        XCTAssertLessThan(elapsedMs, 250,
                          "checkpoint pages must not wait for the writer gate (took \(elapsedMs) ms)")
    }
}
