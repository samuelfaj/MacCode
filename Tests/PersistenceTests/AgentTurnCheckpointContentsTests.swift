import XCTest
import CoreModel
@testable import Persistence

/// Restore points store each distinct content once (schema 108). What they give back is what a revert writes to the
/// user's files, so every value must come back exactly, also from a restore point that an earlier version wrote.
final class AgentTurnCheckpointContentsTests: XCTestCase {
    private var directory: URL!
    private var db: SQLiteDB!
    private var repo: AgentTurnCheckpointRepository!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("rc-contents-\(UUID().uuidString)")
        db = try SQLiteDB(path: directory.appendingPathComponent("remotecode.sqlite").path)
        try Schema.migrate(db)
        repo = AgentTurnCheckpointRepository(db: db)
    }

    override func tearDownWithError() throws {
        repo = nil
        db = nil
        try FileManager.default.removeItem(at: directory)
    }

    private func seedThread() throws -> AgentThread {
        let thread = AgentThread(title: "restore points", provider: .codex, model: "test")
        try AgentThreadRepository(db: db).upsert(thread)
        return thread
    }

    /// One turn in `thread` whose restore point holds `snapshots` and `diffs`.
    @discardableResult
    private func addTurn(
        _ count: Int, _ thread: AgentThread, snapshots: [AgentTurnCheckpointFileSnapshot] = [],
        diffs: [AgentTurnCheckpointFileDiff] = [], patch: String? = nil
    ) throws -> AgentTurnCheckpointSummary {
        let run = AgentRun(threadId: thread.id, provider: .codex, model: "test", status: .completed)
        try AgentRunRepository(db: db).upsert(run)
        let point = AgentTurnCheckpointSummary(
            threadId: thread.id, runId: run.id, turnId: "turn-\(count)", checkpointTurnCount: count,
            checkpointRef: "ref-\(count)", status: .ready,
            files: snapshots.map { .init(path: $0.path, kind: $0.kind, additions: 1, deletions: 2) },
            fileSnapshots: snapshots, diffPatch: patch, fileDiffs: diffs,
            completedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(count))
        )
        try repo.upsert(point)
        return point
    }

    private func file(_ path: String, _ contents: String) -> AgentTurnCheckpointFileSnapshot {
        .init(path: path, kind: "modified", contentsBase64: Data(contents.utf8).base64EncodedString())
    }

    private func number(_ sql: String) throws -> Int64 {
        let statement = try db.prepare(sql)
        return try statement.step() ? statement.columnInt64(0) : 0
    }

    private let contentCount = "SELECT COUNT(*) FROM agent_turn_checkpoint_contents;"
    private let columns = ["files_json", "file_snapshots_json", "diff_patch", "file_diffs_json"]

    /// Everything a restore point can hold, with the cases that are easy to lose.
    private var everyKindOfFile: [AgentTurnCheckpointFileSnapshot] {
        [
            file("Sources/App.swift", String(repeating: "let value = 1\n", count: 500)),
            file("empty.txt", ""),
            .init(path: "binary.dat", kind: "added", contentsBase64: Data((0...255).map { UInt8($0) }).base64EncodedString()),
            .init(path: "too-big.bin", kind: "untracked", contentsBase64: nil),
            .init(path: "wrapped.txt", kind: "modified", contentsBase64: "aGVs\nbG8="),
            .init(path: "not base64", kind: "modified", contentsBase64: "@@"),
            file("diretório/ação-🙂.md", "olá\n"),
            file("copy of App.swift", String(repeating: "let value = 1\n", count: 500)),
        ]
    }

    /// Puts the row back to what versions before schema 108 wrote: the values themselves, as text.
    private func writeAsBefore(_ point: AgentTurnCheckpointSummary) throws {
        let encoder = JSONEncoder()
        let update = try db.prepare("""
            UPDATE agent_turn_checkpoints SET files_json = ?, file_snapshots_json = ?, diff_patch = ?, file_diffs_json = ?
            WHERE thread_id = ? AND turn_id = ?;
            """)
        try update.bind(1, String(decoding: encoder.encode(point.files), as: UTF8.self))
        try update.bind(2, String(decoding: encoder.encode(point.fileSnapshots), as: UTF8.self))
        try update.bind(3, point.diffPatch)
        try update.bind(4, String(decoding: encoder.encode(point.fileDiffs), as: UTF8.self))
        try update.bind(5, point.threadId.value.uuidString)
        try update.bind(6, point.turnId)
        _ = try update.step()
    }

    func test_everyValueComesBackExactly_onTheWriterAndOnAReader() throws {
        let thread = try seedThread()
        let point = try addTurn(
            1, thread, snapshots: everyKindOfFile, diffs: [.init(path: "Sources/App.swift", patch: "@@ -1 +1 @@\n-a\n+b\n")],
            patch: String(repeating: "diff --git a/x b/x\n", count: 50)
        )
        let short = try addTurn(2, thread, patch: "short")

        for reader in [db!, try SQLiteDB(path: db.path, readonly: true)] {
            let repo = AgentTurnCheckpointRepository(db: reader)
            XCTAssertEqual(try repo.list(threadId: thread.id), [point, short])
            XCTAssertEqual(try repo.get(threadId: thread.id, checkpointTurnCount: 1), point)
            XCTAssertEqual(try repo.listAfter(threadId: thread.id, checkpointTurnCount: 1), [short])
            XCTAssertEqual(try repo.listSummaries(threadId: thread.id).map(\.files), [point.files, []])
        }
    }

    func test_whatTurnsHaveInCommonIsStoredOnce() throws {
        // WHY: 853 restore points of a real database held 2,569 distinct files but wrote them 30,824 times, 629 MB.
        let same = (0..<20).map { file("Sources/File\($0).swift", String(repeating: "line \($0)\n", count: 1_000)) }
        for thread in [try seedThread(), try seedThread()] {
            for count in 1...10 { try addTurn(count, thread, snapshots: same + [file("changed.txt", "turn \(count)")]) }
        }

        // 20 files, 10 versions of the changed one, 10 lists that name them and the one list of changes.
        XCTAssertEqual(try number(contentCount), 20 + 10 + 10 + 1)
        XCTAssertLessThan(try number("SELECT SUM(length(bytes)) FROM agent_turn_checkpoint_contents;"), 20_000)
        let last = try repo.get(threadId: try XCTUnwrap(threads().last), checkpointTurnCount: 10)
        XCTAssertEqual(last?.fileSnapshots, same + [file("changed.txt", "turn 10")])
    }

    private func threads() throws -> [AgentThreadID] {
        let statement = try db.prepare("SELECT id FROM agent_threads ORDER BY rowid;")
        var ids: [AgentThreadID] = []
        while try statement.step() { ids.append(AgentThreadID(try XCTUnwrap(UUID(uuidString: statement.columnText(0) ?? "")))) }
        return ids
    }

    func test_restorePointsOfEarlierVersionsReadTheSame_beforeAndAfterTheCleanUpConvertsThem() throws {
        let thread = try seedThread()
        let points = try (1...3).map { count in
            try addTurn(
                count, thread, snapshots: everyKindOfFile + [file("changed.txt", "turn \(count)")],
                diffs: [.init(path: "changed.txt", patch: String(repeating: "+turn \(count)\n", count: 100))],
                patch: count == 2 ? nil : String(repeating: "+turn \(count)\n", count: 100)
            )
        }
        let empty = try addTurn(4, thread)
        for point in points { try writeAsBefore(point) }
        try writeAsBefore(try addTurn(5, thread, snapshots: everyKindOfFile))
        try db.execute("UPDATE agent_turn_checkpoints SET file_snapshots_json = '{' || file_snapshots_json WHERE turn_id = 'turn-5';")
        let damaged = try number("SELECT length(file_snapshots_json) FROM agent_turn_checkpoints WHERE turn_id = 'turn-5';")
        try db.execute("DELETE FROM agent_turn_checkpoint_contents;")
        XCTAssertEqual(try repo.list(threadId: thread.id), points + [empty], "an earlier restore point must read before it is converted")

        for _ in 1...2 { // the second pass finds nothing left to do
            _ = try LocalStorageBudgetManager(db: db).cleanupExpired(compact: false)

            let result = try repo.listTolerant(threadId: thread.id)
            XCTAssertEqual(result.healthy, points + [empty])
            XCTAssertEqual(result.corruptCount, 1)
        }
        for column in columns {
            XCTAssertEqual(
                try number("SELECT COUNT(*) FROM agent_turn_checkpoints WHERE typeof(\(column)) = 'text' AND length(\(column)) > 64 AND turn_id <> 'turn-5';"), 0, column
            )
        }
        XCTAssertEqual(try number("SELECT length(file_snapshots_json) FROM agent_turn_checkpoints WHERE turn_id = 'turn-5';"), damaged,
                       "a damaged value must stay as it is")
    }

    func test_whatTheListCannotExpressStaysAsItWas() throws {
        // WHY: `@` marks a file whose content is stored apart, and a newer version may write fields this one drops.
        let thread = try seedThread()
        let marker = try addTurn(1, thread, snapshots: [file("a.txt", "a"), .init(path: "b", kind: "x", contentsBase64: "@")])
        let newer = try addTurn(2, thread, snapshots: [file("a.txt", "a")])
        try writeAsBefore(newer)
        try db.execute("""
            UPDATE agent_turn_checkpoints SET file_snapshots_json = json_insert(file_snapshots_json, '$[0].mode', 493)
            WHERE turn_id = 'turn-2';
            """)
        _ = try LocalStorageBudgetManager(db: db).cleanupExpired(compact: false)

        XCTAssertEqual(try repo.list(threadId: thread.id), [marker, newer])
        XCTAssertEqual(try number("SELECT json_extract(file_snapshots_json, '$[0].mode') FROM agent_turn_checkpoints WHERE turn_id = 'turn-2';"), 493)
    }

    func test_contentsGoWithTheirLastRestorePoint_butNotWhileADeletedConversationCanComeBack() throws {
        let kept = try seedThread(), deleted = try seedThread()
        let survivor = try addTurn(1, kept, snapshots: [file("shared.txt", "both have this")])
        let point = try addTurn(1, deleted, snapshots: [file("shared.txt", "both have this"), file("own.txt", "only here")])
        let manager = LocalStorageBudgetManager(db: db)
        let threads = AgentThreadRepository(db: db)
        let now = Date()

        let snapshot = try threads.deleteWithRelationalSnapshot(
            ids: [deleted.id], undoGCPin: .init(id: "undo", expiresAt: now.addingTimeInterval(60))
        )
        _ = try manager.cleanupExpired(now: now, compact: false)
        try threads.restore(snapshot)
        XCTAssertEqual(try repo.list(threadId: deleted.id), [point], "Undo must bring back every file")

        _ = try threads.deleteWithRelationalSnapshot(ids: [deleted.id])
        for _ in 1...2 { _ = try manager.cleanupExpired(now: now.addingTimeInterval(61), compact: false) }
        XCTAssertEqual(try number(contentCount), 3, "one shared file, its list and the list of changes")
        XCTAssertEqual(try repo.list(threadId: kept.id), [survivor])
    }

    func test_aMissingContentIsReportedInsteadOfAnEmptyFile() throws {
        // WHY: a revert writes the contents to the user's files. An empty string would empty the file.
        let thread = try seedThread()
        try addTurn(1, thread, snapshots: [file("a.txt", "contents that get lost")])
        try db.execute("DELETE FROM agent_turn_checkpoint_contents WHERE uses IS NULL;")

        XCTAssertEqual(try number(contentCount), 1, "the list that names the file")
        XCTAssertEqual(try repo.listTolerant(threadId: thread.id).corruptCount, 1)
        XCTAssertThrowsError(try repo.get(threadId: thread.id, checkpointTurnCount: 1))
    }

    func test_aReferenceInsideAStoredDiffStillProtectsItsOriginal() throws {
        // WHY: the clean-up deletes expired originals that nothing names, and SQLite cannot search compressed text.
        let store = ReversibleContentStore(db: db)
        let named = try store.store("named in a diff", at: Date(timeIntervalSince1970: 1))
        let orphan = try store.store("named nowhere", at: Date(timeIntervalSince1970: 1))
        let attachments = AgentAttachmentStore(root: directory.appendingPathComponent("agent-attachments", isDirectory: true))
        let attachment = try attachments.stage(data: Data("in a diff".utf8), displayName: "a.txt", kind: .file, mimeType: "text/plain")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: attachment.path)
        let text = "+recover \(ReversibleContentStore.marker(for: named)) \(try XCTUnwrap(attachment.sha256))\n"
        try addTurn(1, try seedThread(), diffs: [.init(path: "notes.md", patch: String(repeating: text, count: 3))])
        XCTAssertEqual(try number("SELECT COUNT(*) FROM agent_turn_checkpoints WHERE typeof(file_diffs_json) = 'blob';"), 1)

        let result = try LocalStorageBudgetManager(db: db, attachmentRoot: attachments.root)
            .cleanupExpired(now: Date(timeIntervalSince1970: 4_000_000_000), compact: false)

        XCTAssertEqual(try store.retrieveText(named), "named in a diff")
        XCTAssertNil(try store.retrieve(orphan))
        XCTAssertEqual(result.removedRows[.attachmentBlobs], 0)
    }
}
