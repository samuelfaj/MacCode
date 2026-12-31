import CryptoKit
import XCTest
import CoreModel
@testable import Persistence

/// Timing benches over a read-only copy of a real database. Skipped unless
/// `RC_PERF_DB_COPY` names one, so CI never depends on private data. Each bench
/// warms once, then prints the median of `RC_PERF_SAMPLES` (default 7) runs.
final class LiveDataPerfBenchTests: XCTestCase {
    private func openCopy() throws -> SQLiteDB {
        guard let path = ProcessInfo.processInfo.environment["RC_PERF_DB_COPY"], !path.isEmpty else {
            throw XCTSkip("RC_PERF_DB_COPY is not set")
        }
        return try SQLiteDB(path: path, readonly: true)
    }

    private func bench(_ name: String, _ body: () throws -> Void) rethrows {
        let count = Int(ProcessInfo.processInfo.environment["RC_PERF_SAMPLES"] ?? "") ?? 7
        try body()
        var samples: [Double] = []
        for _ in 0..<count {
            let start = DispatchTime.now().uptimeNanoseconds
            try body()
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        let median = samples.sorted()[samples.count / 2]
        let rendered = samples.map { String(format: "%.2f", $0) }.joined(separator: ",")
        print("PERF_BENCH name=\(name) median_ms=\(String(format: "%.2f", median)) samples_ms=[\(rendered)]")
    }

    /// Launch/24 h storage retention against a fresh APFS clone of the copy per
    /// sample (cleanup deletes, so the read-only copy is never opened writable).
    /// A probe thread keeps taking the connection gate the way a main-thread
    /// `SettingsRepository.get` does; its longest wait is the longest single
    /// lock hold the pass imposes on everyone else.
    func test_bench_launchStorageRetention() throws {
        try benchStorageRetention(name: "storage.retention", seedOrphan: false)
    }

    /// Same pass when it actually deletes an original: one expired,
    /// unreferenced `rc_reversible_content` row is seeded into each clone, so
    /// the delete transaction runs (the real copy alone never reaches it).
    func test_bench_launchStorageRetentionDeletingAnOrphan() throws {
        try benchStorageRetention(name: "storage.retention.orphan", seedOrphan: true)
    }

    private func benchStorageRetention(name: String, seedOrphan: Bool) throws {
        guard let source = ProcessInfo.processInfo.environment["RC_PERF_DB_COPY"], !source.isEmpty,
              let workDir = ProcessInfo.processInfo.environment["RC_PERF_WORK_DIR"], !workDir.isEmpty else {
            throw XCTSkip("RC_PERF_DB_COPY / RC_PERF_WORK_DIR are not set")
        }
        let count = Int(ProcessInfo.processInfo.environment["RC_PERF_SAMPLES"] ?? "") ?? 7
        var totals: [Double] = []
        var holds: [Double] = []
        var writeHolds: [Double] = []
        for sample in 0...count {
            let clone = (workDir as NSString).appendingPathComponent("retention-clone.sqlite")
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: clone + suffix) }
            // FileManager.copyItem clones on APFS (copy-on-write, no 1.5 GB write).
            try FileManager.default.copyItem(atPath: source, toPath: clone)
            let db = try SQLiteDB(path: clone)
            try Schema.migrate(db)
            if seedOrphan {
                _ = try ReversibleContentStore(db: db).store("perf bench orphan \(sample)", at: Date(timeIntervalSince1970: 1))
            }
            // Longest BEGIN IMMEDIATE…COMMIT span: the writer-lock part of the
            // probe's wait, free of scheduling noise on a loaded host.
            let maxWriteTransaction = LockedMax()
            var transactionStart: UInt64?
            db.beforeExecuteForTesting = { sql in
                let now = DispatchTime.now().uptimeNanoseconds
                if sql.hasPrefix("BEGIN IMMEDIATE") {
                    transactionStart = now
                } else if sql.hasPrefix("COMMIT") || sql.hasPrefix("ROLLBACK"), let begin = transactionStart {
                    maxWriteTransaction.record(Double(now - begin) / 1_000_000)
                    transactionStart = nil
                }
            }
            let stop = DispatchSemaphore(value: 0)
            let probeDone = DispatchSemaphore(value: 0)
            let maxWait = LockedMax()
            // The probe runs at main-thread QoS, as the readers it stands in for do.
            let probe = Thread {
                while stop.wait(timeout: .now()) == .timedOut {
                    let start = DispatchTime.now().uptimeNanoseconds
                    _ = try? db.performSync { database in try database.prepare("SELECT 1;").step() }
                    maxWait.record(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                    usleep(200)
                }
                probeDone.signal()
            }
            probe.qualityOfService = .userInteractive
            probe.start()
            // Off main, like production (backgroundWriterQueue).
            let start = DispatchTime.now().uptimeNanoseconds
            var outcome: Result<LocalStorageCleanupResult, Error>!
            let cleanupDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                outcome = Result { try LocalStorageBudgetManager(db: db).cleanupExpired(compact: false) }
                cleanupDone.signal()
            }
            cleanupDone.wait()
            let total = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            let result = try outcome.get()
            stop.signal()
            probeDone.wait()
            db.beforeExecuteForTesting = nil
            let removed = LocalStorageClass.allCases.map { "\($0.rawValue)=\(result.removedRows[$0] ?? 0)" }
            print("PERF_SAMPLE name=\(name) sample=\(sample) total_ms=\(String(format: "%.2f", total)) max_lock_wait_ms=\(String(format: "%.2f", maxWait.value)) max_write_txn_ms=\(String(format: "%.2f", maxWriteTransaction.value)) removed=[\(removed.joined(separator: ","))]")
            // Sample 0 is a warm-up and is not counted.
            if sample > 0 {
                totals.append(total)
                holds.append(maxWait.value)
                writeHolds.append(maxWriteTransaction.value)
            }
        }
        func median(_ values: [Double]) -> String { String(format: "%.2f", values.sorted()[values.count / 2]) }
        print("PERF_BENCH name=\(name).total median_ms=\(median(totals)) samples_ms=[\(totals.map { String(format: "%.2f", $0) }.joined(separator: ","))]")
        print("PERF_BENCH name=\(name).max_lock_wait median_ms=\(median(holds)) samples_ms=[\(holds.map { String(format: "%.2f", $0) }.joined(separator: ","))]")
        print("PERF_BENCH name=\(name).max_write_txn median_ms=\(median(writeHolds)) samples_ms=[\(writeHolds.map { String(format: "%.2f", $0) }.joined(separator: ","))]")
    }

    /// The storage clean-up rewrites what every restore point holds and deletes receipts. Runs it on a clone of a real
    /// database and compares what the app reads from it before and after.
    func test_storageCleanupKeepsEveryRestorePointAndNewestReceipt() throws {
        guard let source = ProcessInfo.processInfo.environment["RC_PERF_DB_COPY"], !source.isEmpty,
              let workDir = ProcessInfo.processInfo.environment["RC_PERF_WORK_DIR"], !workDir.isEmpty else {
            throw XCTSkip("RC_PERF_DB_COPY / RC_PERF_WORK_DIR are not set")
        }
        let clone = (workDir as NSString).appendingPathComponent("cleanup-clone.sqlite")
        func removeClone() { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: clone + suffix) } }
        removeClone()
        defer { removeClone() }
        try FileManager.default.copyItem(atPath: source, toPath: clone)
        let db = try SQLiteDB(path: clone)
        try db.enableFullDurability()
        try Schema.migrate(db)
        // The app ends the runs of the last session at launch.
        try db.execute("UPDATE agent_runs SET status = 'interrupted' WHERE status IN ('pending', 'running');")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        func rows(_ sql: String) throws -> [[String?]] {
            let statement = try db.prepare(sql)
            var rows: [[String?]] = []
            while try statement.step() { rows.append((0..<2).map { statement.columnText($0) }) }
            return rows
        }
        /// Digest of every restore point as the app reads it, by conversation.
        func restorePoints() throws -> (digests: [String: String], count: Int, damaged: Int) {
            let repo = AgentTurnCheckpointRepository(db: db)
            var digests: [String: String] = [:], count = 0, damaged = 0
            for thread in try rows("SELECT DISTINCT thread_id, NULL FROM agent_turn_checkpoints;").compactMap({ $0[0] }) {
                try autoreleasepool {
                    let result = try repo.listTolerant(threadId: AgentThreadID(XCTUnwrap(UUID(uuidString: thread))))
                    var hash = SHA256()
                    for point in result.healthy { hash.update(data: try encoder.encode(point)) }
                    digests[thread] = hash.finalize().description
                    count += result.healthy.count
                    damaged += result.corruptCount
                }
            }
            return (digests, count, damaged)
        }
        func receipts() throws -> [String: String] {
            let store = BotStore(db: db)
            var digests: [String: String] = [:]
            for row in try rows("SELECT DISTINCT bot_id, conversation_id FROM bot_context_receipts;") {
                let bot = BotID(try XCTUnwrap(row[0].flatMap(UUID.init(uuidString:))))
                let conversation = row[1].flatMap(UUID.init(uuidString:)).map(BotConversationID.init)
                let newest = try XCTUnwrap(try store.latestContextReceipt(botID: bot, conversationID: conversation))
                digests["\(row)"] = SHA256.hash(data: try encoder.encode(newest)).description
            }
            return digests
        }
        func size() throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: clone)[.size] as? Int) }

        /// Rows whose parent is gone; a real database already has some.
        func orphans() throws -> Int { try rows("PRAGMA foreign_key_check;").count }

        let points = try restorePoints(), newest = try receipts(), before = try size(), orphansBefore = try orphans()
        /// Seconds that the work takes, and the longest wait of a reader of the app meanwhile, in ms.
        func timed(_ work: () throws -> Void) throws -> (seconds: Double, wait: Double) {
            let longestWait = LockedMax(), stop = LockedMax(), readerEnded = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                while stop.value == 0 {
                    let asked = DispatchTime.now().uptimeNanoseconds
                    _ = try? db.performSync { database in try database.prepare("SELECT 1;").step() }
                    longestWait.record(Double(DispatchTime.now().uptimeNanoseconds - asked) / 1_000_000)
                    Thread.sleep(forTimeInterval: 0.005)
                }
                readerEnded.signal()
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let outcome = Result { try work() }
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            stop.record(1)
            readerEnded.wait()
            try outcome.get()
            return (seconds, longestWait.value)
        }
        let manager = LocalStorageBudgetManager(db: db)
        let cleanup = try timed { _ = try manager.cleanupExpired(compact: false) }
        let compaction = try timed {
            let result = try manager.compactDatabaseIfSafe(minimumFreeShare: 0.25)
            XCTAssertTrue(result.compacted, "\(String(describing: result.reason))")
        }
        _ = try LocalStorageBudgetManager(db: db).passiveCheckpoint()
        let pointsAfter = try restorePoints(), newestAfter = try receipts(), after = try size()

        XCTAssertEqual(pointsAfter.digests, points.digests)
        XCTAssertEqual(pointsAfter.count, points.count)
        XCTAssertEqual(pointsAfter.damaged, points.damaged)
        XCTAssertEqual(newestAfter, newest)
        XCTAssertEqual(try rows("SELECT COUNT(*), NULL FROM bot_context_receipts;")[0][0], "\(newest.count)")
        XCTAssertEqual(try rows("PRAGMA integrity_check;").map { $0[0] }, ["ok"])
        XCTAssertLessThanOrEqual(try orphans(), orphansBefore)
        print("""
            STORAGE_CLEANUP restore_points=\(points.count) conversations=\(points.digests.count) damaged=\(points.damaged) \
            same_after=\(pointsAfter.digests == points.digests) newest_receipts=\(newest.count) same_after=\(newestAfter == newest) \
            file_bytes_before=\(before) after=\(after) \
            cleanup_s=\(String(format: "%.1f", cleanup.seconds)) longest_wait_ms=\(Int(cleanup.wait)) \
            compaction_s=\(String(format: "%.1f", compaction.seconds)) longest_wait_ms=\(Int(compaction.wait))
            """)
    }

    /// Opening Settings takes this snapshot while the main thread reads on the
    /// app's connection. `main_read_max_wait` is the longest such read waits
    /// meanwhile; `total` is how long the usage numbers take to arrive. Sample 0
    /// is not counted: on a fresh clone of the copy it is the cold-file read.
    func test_bench_storageUsageSnapshot() throws {
        let db = try openCopy()
        let manager = LocalStorageBudgetManager(db: db)
        let count = Int(ProcessInfo.processInfo.environment["RC_PERF_SAMPLES"] ?? "") ?? 7
        var waits: [Double] = []
        var totals: [Double] = []
        for sample in 0...count {
            let finished = DispatchSemaphore(value: 0)
            var total: Result<Double, Error>!
            let begin = DispatchTime.now().uptimeNanoseconds
            // Off main, like production (`Task.detached` at utility priority).
            DispatchQueue.global(qos: .utility).async {
                total = Result {
                    _ = try manager.snapshot()
                    return Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000
                }
                finished.signal()
            }
            var longest = 0.0
            while finished.wait(timeout: .now()) == .timedOut {
                let start = DispatchTime.now().uptimeNanoseconds
                _ = try db.performSync { try $0.prepare("SELECT 1;").step() }
                longest = max(longest, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                usleep(200)
            }
            let elapsed = try total.get()
            print("PERF_SAMPLE name=storage.snapshot sample=\(sample) main_read_max_wait_ms=\(String(format: "%.2f", longest)) total_ms=\(String(format: "%.2f", elapsed))")
            if sample > 0 {
                waits.append(longest)
                totals.append(elapsed)
            }
        }
        for (metric, samples) in [("main_read_max_wait", waits), ("total", totals)] {
            let rendered = samples.map { String(format: "%.2f", $0) }.joined(separator: ",")
            print("PERF_BENCH name=storage.snapshot.\(metric) median_ms=\(String(format: "%.2f", samples.sorted()[samples.count / 2])) samples_ms=[\(rendered)]")
        }
    }

    func test_bench_scheduledTaskActivePoll() throws {
        let store = ScheduledTaskStore(db: try openCopy())
        // One tick of the Scheduled Tasks poll while a run is active.
        try bench("scheduled.activePollTick") {
            _ = try store.listActiveRuns()
            _ = try store.listRuns(taskID: nil, limit: 200)
            _ = try store.listActiveRuns()
        }
    }

    func test_bench_scheduledTaskOverviewHistoryRefresh() throws {
        let store = ScheduledTaskStore(db: try openCopy())
        // The store work of one Scheduled Tasks reloadRuns() on the overview
        // (no task selected): history is no longer read there.
        try bench("scheduled.overviewReloadRuns") {
            _ = try store.listActiveRuns()
        }
    }

    func test_bench_performSyncWithAWarmStatementCache() throws {
        let db = try openCopy()
        // A long-lived connection caches every distinct SQL string it ran.
        for index in 0..<300 {
            try db.performSync { db in
                let statement = try db.prepare("SELECT \(index);")
                _ = try statement.step()
            }
        }
        try bench("sqlite.performSync.x1000.cache300") {
            for _ in 0..<1000 {
                try db.performSync { db in
                    let statement = try db.prepare("SELECT 1;")
                    _ = try statement.step()
                }
            }
        }
    }

    func test_bench_botsExactAssistantCheckpointLookup() throws {
        let db = try openCopy()
        // The thread with the heaviest checkpoint payload and its latest run.
        let pick = try db.prepare("""
            SELECT thread_id, run_id FROM agent_turn_checkpoints
            WHERE thread_id = (
                SELECT thread_id FROM agent_turn_checkpoints GROUP BY thread_id
                ORDER BY SUM(LENGTH(file_snapshots_json) + LENGTH(COALESCE(diff_patch, '')) + LENGTH(file_diffs_json)) DESC
                LIMIT 1
            )
            ORDER BY checkpoint_turn_count DESC LIMIT 1;
        """)
        guard try pick.step(),
              let thread = pick.columnText(0).flatMap(UUID.init(uuidString:)),
              let run = pick.columnText(1).flatMap(UUID.init(uuidString:)) else {
            throw XCTSkip("no checkpoints in the copy")
        }
        let threadID = AgentThreadID(thread), runID = AgentRunID(run)
        let repo = AgentTurnCheckpointRepository(db: db)
        // What exactAssistantMessage reads to find the run's assistant message.
        try bench("bots.exactAssistantCheckpointLookup") {
            _ = try repo.latestAssistantMessageReference(threadId: threadID, runId: runID)?.assistantMessageId
        }
    }
}

private final class LockedMax: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0.0
    var value: Double { lock.lock(); defer { lock.unlock() }; return current }
    func record(_ sample: Double) { lock.lock(); current = max(current, sample); lock.unlock() }
}
