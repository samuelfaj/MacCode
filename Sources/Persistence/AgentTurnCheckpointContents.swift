import CoreModel
import CryptoKit
import Foundation
import SQLite3

/// What restore points hold, each distinct content once and compressed (schema 108).
///
/// A turn keeps nearly every file, diff and list of the turn before it, and each restore point used to write all of it
/// again. A large column of `agent_turn_checkpoints` now holds the id of a content, as a BLOB. TEXT there is the value
/// itself: a short one, or one from before schema 108 that `convertRestorePoints` has not reached.
public enum AgentTurnCheckpointContents {
    static let table = "agent_turn_checkpoint_contents"
    private static let columns = ["files_json", "file_snapshots_json", "diff_patch", "file_diffs_json"]
    /// SHA-256 in hex. A shorter text costs less in the row itself.
    private static let idLength = 64
    /// Not base64, so a file whose content is not put back can never be restored as an empty one.
    private static let placeholder = "@"

    enum Value: Equatable {
        case text(String?)
        case id(String)

        func bind(to statement: SQLiteStatement, at index: Int32) throws {
            switch self {
            case .text(let text): try statement.bind(index, text)
            case .id(let id): try statement.bind(index, Data(id.utf8))
            }
        }
    }

    /// The contents one restore point needs. Built before the write transaction, because it hashes and compresses.
    struct Payload {
        private var contents: [(id: String, bytes: Data, uses: String?)] = []
        private let encoder: JSONEncoder = {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys // the same list must give the same bytes in every launch
            return encoder
        }()

        mutating func value(_ text: String?) throws -> Value {
            guard let text, text.utf8.count > idLength else { return .text(text) }
            return .id(try add(Data(text.utf8)))
        }

        /// Each file is a content of its own, because two turns rarely differ in more than a few files. The list keeps
        /// `placeholder` for it, and `uses` has the ids of the files in the same order.
        mutating func value(_ snapshots: [AgentTurnCheckpointFileSnapshot]) throws -> Value {
            guard !snapshots.isEmpty else { return .text("[]") }
            guard !snapshots.contains(where: { $0.contentsBase64 == placeholder }) else {
                return .text(String(decoding: try encoder.encode(snapshots), as: UTF8.self))
            }
            var uses: [String] = []
            var list: [AgentTurnCheckpointFileSnapshot] = []
            for snapshot in snapshots {
                // Base64 that does not come back the same stays in the list.
                guard let encoded = snapshot.contentsBase64, let file = Data(base64Encoded: encoded),
                      file.base64EncodedString() == encoded else {
                    list.append(snapshot)
                    continue
                }
                uses.append(try add(file))
                list.append(.init(path: snapshot.path, kind: snapshot.kind, contentsBase64: placeholder))
            }
            return .id(try add(encoder.encode(list), uses: String(decoding: encoder.encode(uses), as: UTF8.self)))
        }

        private mutating func add(_ content: Data, uses: String? = nil) throws -> String {
            var hash = SHA256()
            // The first byte tells a list from a file with the same bytes.
            hash.update(data: Data([uses == nil ? 0 : 1]))
            hash.update(data: content)
            hash.update(data: Data((uses ?? "").utf8))
            let id = hash.finalize().map { String(format: "%02x", $0) }.joined()
            contents.append((id, try (content as NSData).compressed(using: .lzfse) as Data, uses))
            return id
        }

        /// In the transaction that writes the restore point, so that `deleteUnused` never sees one without the other.
        func insert(into db: SQLiteDB) throws {
            let insert = try db.prepare("INSERT OR IGNORE INTO \(table)(id, bytes, uses) VALUES(?, ?, ?);")
            for content in contents {
                insert.reset()
                try insert.bind(1, content.id)
                try insert.bind(2, content.bytes)
                try insert.bind(3, content.uses)
                _ = try insert.step()
            }
        }
    }

    /// The text of a large column in the current row.
    public static func text(_ statement: SQLiteStatement, _ column: Int32, db: SQLiteDB) throws -> String? {
        guard let id = id(statement, column) else { return statement.columnText(column) }
        let content = try db.prepare("SELECT bytes FROM \(table) WHERE id = ?;")
        defer { content.reset() }
        try content.bind(1, id)
        _ = try content.step()
        return String(decoding: try expanded(content), as: UTF8.self)
    }

    /// The file snapshots of a `file_snapshots_json` column in the current row.
    static func snapshots(
        _ statement: SQLiteStatement, _ column: Int32, db: SQLiteDB
    ) throws -> [AgentTurnCheckpointFileSnapshot] {
        let json = try text(statement, column, db: db) ?? "[]"
        let list = try JSONDecoder().decode([AgentTurnCheckpointFileSnapshot].self, from: Data(json.utf8))
        guard let id = id(statement, column) else { return list }
        let files = try db.prepare("""
            SELECT file.bytes
            FROM \(table) AS list, json_each(list.uses) AS used
            LEFT JOIN \(table) AS file ON file.id = used.value
            WHERE list.id = ? ORDER BY used.key;
            """)
        defer { files.reset() }
        try files.bind(1, id)
        return try list.map { snapshot in
            guard snapshot.contentsBase64 == placeholder else { return snapshot }
            _ = try files.step()
            return .init(path: snapshot.path, kind: snapshot.kind, contentsBase64: try expanded(files).base64EncodedString())
        }
    }

    private static func id(_ statement: SQLiteStatement, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement.handle, column) == SQLITE_BLOB else { return nil }
        // Not `columnText`: SQLite would turn the value into TEXT, and the next call would take it for the value itself.
        return statement.columnBlob(column).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func expanded(_ content: SQLiteStatement) throws -> Data {
        guard let data = expanded(content.columnBlob(0)) else {
            throw PersistenceDataError.corruptCheckpoint("missing or damaged content")
        }
        return data
    }

    static func expanded(_ bytes: Data?) -> Data? {
        bytes.flatMap { try? ($0 as NSData).decompressed(using: .lzfse) as Data }
    }

    /// Moves what restore points from before schema 108 hold to the shared contents. Reads on `reader`, and holds
    /// `writer` for one short transaction per restore point.
    static func convertRestorePoints(reader: SQLiteDB, writer: SQLiteDB) throws {
        let large = columns.map { "(typeof(\($0)) = 'text' AND length(CAST(\($0) AS BLOB)) > \(idLength))" }
        let rowIDs = try reader.performSync { db in
            let statement = try db.prepare("SELECT rowid FROM agent_turn_checkpoints WHERE \(large.joined(separator: " OR "));")
            var rowIDs: [Int64] = []
            while try statement.step() { rowIDs.append(statement.columnInt64(0)) }
            return rowIDs
        }
        for rowID in rowIDs { try autoreleasepool { try convert(rowID, reader: reader, writer: writer) } }
    }

    private static func convert(_ rowID: Int64, reader: SQLiteDB, writer: SQLiteDB) throws {
        let old: [String?]? = try reader.performSync { db in
            let statement = try db.prepare("SELECT \(columns.joined(separator: ", ")) FROM agent_turn_checkpoints WHERE rowid = ?;")
            try statement.bind(1, rowID)
            guard try statement.step(), (0..<4).allSatisfy({ id(statement, $0) == nil }) else { return nil }
            return (0..<4).map { statement.columnText($0) }
        }
        guard let old else { return }
        var payload = Payload()
        let new = [
            try payload.value(old[0]),
            // A damaged list stays as it is, and reads as damaged.
            try old[1].flatMap(knownSnapshots).map { try payload.value($0) } ?? .text(old[1]),
            try payload.value(old[2]),
            try payload.value(old[3]),
        ]
        guard new != old.map(Value.text) else { return }
        try writer.performSync { db in
            try db.transaction {
                try payload.insert(into: db)
                // Only while the row still holds what was read.
                let update = try db.prepare("""
                    UPDATE agent_turn_checkpoints SET \(columns.map { "\($0) = ?" }.joined(separator: ", "))
                    WHERE rowid = ? AND \(columns.map { "\($0) IS ?" }.joined(separator: " AND "));
                    """)
                for (offset, value) in new.enumerated() { try value.bind(to: update, at: Int32(offset + 1)) }
                try update.bind(5, rowID)
                for (offset, value) in old.enumerated() { try update.bind(Int32(offset + 6), value) }
                _ = try update.step()
            }
        }
    }

    /// The snapshots of a list, unless it says more than this version reads.
    private static func knownSnapshots(_ json: String) -> [AgentTurnCheckpointFileSnapshot]? {
        let data = Data(json.utf8)
        guard let snapshots = try? JSONDecoder().decode([AgentTurnCheckpointFileSnapshot].self, from: data),
              let again = try? JSONEncoder().encode(snapshots),
              let all = try? JSONSerialization.jsonObject(with: data) as? NSArray,
              all.isEqual(try? JSONSerialization.jsonObject(with: again)) else { return nil }
        return snapshots
    }

    /// Deletes contents that no restore point uses any more; the files of a deleted list go with the next call.
    /// A deleted conversation can come back while its undo pin lives, so nothing goes until then.
    static func deleteUnused(_ db: SQLiteDB) throws {
        let used = columns.map { "SELECT CAST(\($0) AS TEXT) FROM agent_turn_checkpoints WHERE typeof(\($0)) = 'blob'" }
            + ["SELECT used.value FROM \(table) AS list, json_each(list.uses) AS used"]
        try db.execute("""
            DELETE FROM \(table)
            WHERE NOT EXISTS (SELECT 1 FROM agent_thread_undo_gc_pins)
              AND id NOT IN (\(used.joined(separator: " UNION ALL ")));
            """)
    }
}
