import XCTest
@testable import Persistence
import SQLite3

/// WHY: a statement that hits SQLITE_BUSY used to sleep its whole backoff while
/// holding the connection-wide operation gate. One contended write therefore
/// parked every other repository on that connection (event log, command
/// receipts, run upserts, paired-device reads) for seconds. The gate must be
/// free between attempts; each attempt still runs serialized.
final class SQLiteRetryGateTests: XCTestCase {
    private func makeDB() throws -> SQLiteDB {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("RC2RetryGate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let db = try SQLiteDB(path: dir.appendingPathComponent("retry.sqlite").path)
        try db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT NOT NULL);")
        return db
    }

    func test_backoffSleepDoesNotHoldTheConnectionGate() throws {
        let db = try makeDB()
        db.injectedResultCodesForTesting = [SQLITE_BUSY]
        db.busyRetryMaxAttemptsForTesting = 4
        db.busyRetryMaxSleepNanosecondsForTesting = 2_000_000_000

        let sleeping = DispatchSemaphore(value: 0)
        let releaseSleep = DispatchSemaphore(value: 0)
        db.busyRetrySleepForTesting = { _ in
            db.busyRetrySleepForTesting = nil
            sleeping.signal()
            _ = releaseSleep.wait(timeout: .now() + 10)
        }

        var writeError: Error?
        let writeDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            do { try db.execute("INSERT INTO t(id, v) VALUES (1, 'ok');") } catch { writeError = error }
            writeDone.signal()
        }

        XCTAssertEqual(sleeping.wait(timeout: .now() + 5), .success,
                       "the injected BUSY must drive the write into its backoff sleep")

        // While the failed statement backs off, another repository must still be
        // able to run a serialized operation on this connection.
        let gateFree = expectation(description: "connection gate free during backoff")
        DispatchQueue.global(qos: .userInitiated).async {
            db.performSync { _ in }
            gateFree.fulfill()
        }
        let waitResult = XCTWaiter.wait(for: [gateFree], timeout: 2)

        releaseSleep.signal()
        XCTAssertEqual(writeDone.wait(timeout: .now() + 5), .success)
        XCTAssertNil(writeError)
        XCTAssertEqual(waitResult, .completed,
                       "retry backoff must happen outside the connection gate")

        let stmt = try db.prepare("SELECT v FROM t WHERE id = 1;")
        XCTAssertTrue(try stmt.step())
        XCTAssertEqual(stmt.columnText(0), "ok")
    }
}
