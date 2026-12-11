import Darwin
import Foundation
import IOKit.ps
import os

/// Reaps processes an Agent run started after its thread no longer uses them.
/// Ownership comes from the environment markers every provider child inherits;
/// processes nothing can attribute are never touched.
public enum AgentResourceReaper {
    static let log = Logger(subsystem: "io.remotecode.agent", category: "resource-reaper")

    public static let threadMarkerKey = "RC_REMOTE_CODE_SUBAGENT_THREAD_ID"
    static let userTerminalKey = "RC_REMOTE_CODE_USER_TERMINAL"
    static let envKeyPrefix = "RC_REMOTE_CODE_"
    static let extraEnvKeys: Set<String> = ["GROK_SESSION_ID", "GROK_AGENT"]

    public struct AgentProcessRow: Sendable, Equatable {
        public let pid: Int32
        public let ppid: Int32
        public let pgid: Int32
        public let startTimeSec: Int64
        public let command: String
        public let env: [String: String]

        public init(pid: Int32, ppid: Int32, pgid: Int32, startTimeSec: Int64, command: String, env: [String: String]) {
            self.pid = pid
            self.ppid = ppid
            self.pgid = pgid
            self.startTimeSec = startTimeSec
            self.command = command
            self.env = env
        }

        public var threadId: String? {
            // The env carries `UUID.uuidString` (uppercase); every thread set the
            // sweeps build is lowercased, so normalize here.
            guard let value = env[threadMarkerKey], !value.isEmpty else { return nil }
            return value.lowercased()
        }

        public var isUserTerminal: Bool { env[userTerminalKey] == "1" }
    }

    /// Kernel start seconds keyed by pid, for execute() identity checks.
    public static func identityMap(_ rows: [AgentProcessRow]) -> [Int32: Int64] {
        Dictionary(rows.map { ($0.pid, $0.startTimeSec) }, uniquingKeysWith: { first, _ in first })
    }

    public struct ReapTarget: Sendable, Equatable {
        public let pids: [Int32]
        public let pgid: Int32?
        public let threadId: String
        public let reason: String
        public let command: String

        public init(pids: [Int32], pgid: Int32?, threadId: String, reason: String, command: String = "") {
            self.pids = pids
            self.pgid = pgid
            self.threadId = threadId
            self.reason = reason
            self.command = command
        }
    }

    public enum Reason {
        public static let pastGrace = "thread-ended-past-grace"
        public static let knownIdle = "known-thread-idle"
    }

    // MARK: - Snapshot

    /// Rows for every live process of the current uid. Pids that cannot be
    /// inspected (EPERM/EINVAL, races) are skipped.
    public static func snapshot() -> [AgentProcessRow] {
        let uid = getuid()
        guard let pids = allPIDs() else { return [] }
        var rows: [AgentProcessRow] = []
        rows.reserveCapacity(pids.count)
        for pid in pids where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
            guard read == size, info.pbi_uid == uid else { continue }
            guard let args = processArguments(pid: pid) else { continue }
            rows.append(
                AgentProcessRow(
                    pid: pid,
                    ppid: Int32(bitPattern: info.pbi_ppid),
                    pgid: Int32(bitPattern: info.pbi_pgid),
                    startTimeSec: Int64(bitPattern: UInt64(info.pbi_start_tvsec)),
                    command: args.command,
                    env: args.env
                )
            )
        }
        return rows
    }

    static func allPIDs() -> [Int32]? {
        // `proc_listallpids(nil, 0)` returns a PID count, not bytes.
        let probe = proc_listallpids(nil, 0)
        guard probe > 0 else { return nil }
        var capacity = Int(probe) + 64
        for _ in 0..<3 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let read = pids.withUnsafeMutableBytes { buffer in
                proc_listallpids(buffer.baseAddress, Int32(buffer.count))
            }
            guard read > 0 else { return nil }
            let count = Int(read)
            if count >= capacity {
                capacity *= 2
                continue
            }
            return pids.prefix(count).filter { $0 > 0 }.map { Int32($0) }
        }
        return nil
    }

    static func processArguments(pid: Int32) -> (command: String, env: [String: String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &bytes, &size, nil, 0) == 0 else { return nil }
        if size < bytes.count { bytes.removeLast(bytes.count - size) }
        return parseProcArgs(bytes)
    }

    /// KERN_PROCARGS2 layout: argc (Int32), NUL-terminated exec path, NUL
    /// padding, argc NUL-terminated argv strings, then NUL-terminated env
    /// strings through the end of the buffer.
    public static func parseProcArgs(_ bytes: [UInt8]) -> (command: String, env: [String: String])? {
        guard bytes.count > MemoryLayout<Int32>.size else { return nil }
        let argc = bytes.withUnsafeBytes { raw -> Int32 in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc >= 0, argc < 4096 else { return nil }

        var cursor = MemoryLayout<Int32>.size
        // Exec path: skip it, then skip the padding NULs before argv[0].
        guard skipCString(bytes, &cursor) else { return nil }
        while cursor < bytes.count, bytes[cursor] == 0 { cursor += 1 }

        var argv: [String] = []
        argv.reserveCapacity(Int(argc))
        for _ in 0..<Int(argc) {
            guard let argument = readCString(bytes, &cursor) else { return nil }
            argv.append(argument)
        }

        var env: [String: String] = [:]
        while cursor < bytes.count {
            guard let entry = readCString(bytes, &cursor) else { break }
            guard !entry.isEmpty, let equals = entry.firstIndex(of: "=") else { continue }
            let key = String(entry[entry.startIndex..<equals])
            guard key.hasPrefix(envKeyPrefix) || extraEnvKeys.contains(key) else { continue }
            env[key] = String(entry[entry.index(after: equals)...])
        }

        let command = argv.isEmpty
            ? String(decoding: bytes[MemoryLayout<Int32>.size..<max(MemoryLayout<Int32>.size, cursor)], as: UTF8.self)
            : argv.joined(separator: " ")
        return (command, env)
    }

    private static func skipCString(_ bytes: [UInt8], _ cursor: inout Int) -> Bool {
        while cursor < bytes.count, bytes[cursor] != 0 { cursor += 1 }
        guard cursor < bytes.count else { return false }
        cursor += 1
        return true
    }

    private static func readCString(_ bytes: [UInt8], _ cursor: inout Int) -> String? {
        let start = cursor
        while cursor < bytes.count, bytes[cursor] != 0 { cursor += 1 }
        guard cursor < bytes.count else { return nil }
        let value = String(decoding: bytes[start..<cursor], as: UTF8.self)
        cursor += 1
        return value
    }

    // MARK: - Kept registry

    /// `~/.remote-code/kept-resources.json`; a missing or corrupt file reads as
    /// empty so one bad write can never reap-guard nothing nor crash a sweep.
    public struct KeptResources: Sendable, Equatable {
        public let processes: [(pid: Int32, startTimeSec: Int64)]
        /// Container ids from `kind: "container"` items; the container reaper
        /// never stops one of these.
        public let containers: Set<String>
        public let simulators: Set<String>

        public init(
            processes: [(pid: Int32, startTimeSec: Int64)],
            containers: Set<String> = [],
            simulators: Set<String> = []
        ) {
            self.processes = processes
            self.containers = containers
            self.simulators = simulators
        }

        public static func == (lhs: KeptResources, rhs: KeptResources) -> Bool {
            lhs.containers == rhs.containers
                && lhs.processes.count == rhs.processes.count
                && zip(lhs.processes, rhs.processes).allSatisfy { $0.pid == $1.pid && $0.startTimeSec == $1.startTimeSec }
        }

        public static var defaultPath: String {
            if let override = ProcessInfo.processInfo.environment["RC_KEPT_RESOURCES_PATH"], !override.isEmpty {
                return override
            }
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".remote-code/kept-resources.json").path
        }

        /// Missing means empty; unreadable or corrupt means protection is
        /// unknown, so destructive cleanup must fail closed.
        public enum LoadResult: Sendable, Equatable {
            case loaded(KeptResources)
            case unknown(path: String)
        }

        public static func load(path: String = defaultPath) -> KeptResources {
            switch loadResult(path: path) {
            case .loaded(let resources): return resources
            case .unknown: return KeptResources(processes: [])
            }
        }

        public static func loadResult(path: String = defaultPath) -> LoadResult {
            guard FileManager.default.fileExists(atPath: path) else {
                return .loaded(KeptResources(processes: []))
            }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                log.error("kept-resources unreadable path=\(path, privacy: .public)")
                return .unknown(path: path)
            }
            struct File: Decodable { let items: [Item]? }
            struct Item: Decodable {
                let kind: String?
                let pid: Int32?
                let startTimeSec: Int64?
                let containerId: String?
                let udid: String?
            }
            guard let file = try? JSONDecoder().decode(File.self, from: data) else {
                log.error("kept-resources unreadable path=\(path, privacy: .public)")
                return .unknown(path: path)
            }
            let items = file.items ?? []
            let processes = items.compactMap { item -> (pid: Int32, startTimeSec: Int64)? in
                guard item.kind == nil || item.kind == "process",
                      let pid = item.pid, let start = item.startTimeSec else { return nil }
                return (pid, start)
            }
            let containers = Set(items.compactMap { item -> String? in
                guard item.kind == "container", let id = item.containerId, !id.isEmpty else { return nil }
                return id
            })
            let simulators = Set(items.compactMap { item -> String? in
                guard item.kind == "simulator", let udid = item.udid, !udid.isEmpty else { return nil }
                return udid.lowercased()
            })
            return .loaded(KeptResources(processes: processes, containers: containers, simulators: simulators))
        }
    }

    /// One kept process as written by MacCode or Distill. Unknown JSON fields
    /// and unknown item kinds survive a rewrite because the writer edits raw
    /// JSON objects, never a decoded model.
    public struct KeptResourceItem: Sendable, Equatable {
        public let id: String
        public let kind: String
        public let pid: Int32?
        public let startTimeSec: Int64?
        public let command: String?
        public let cwd: String?
        public let reason: String
        public let ownerThreadId: String?
        public let ownerSessionId: String?
        public let keptAt: String
        public let containerId: String?
        public let udid: String?
        public let name: String?

        public init(
            id: String,
            kind: String,
            pid: Int32?,
            startTimeSec: Int64?,
            command: String?,
            cwd: String?,
            reason: String,
            ownerThreadId: String?,
            ownerSessionId: String?,
            keptAt: String,
            containerId: String? = nil,
            udid: String? = nil,
            name: String? = nil
        ) {
            self.id = id
            self.kind = kind
            self.pid = pid
            self.startTimeSec = startTimeSec
            self.command = command
            self.cwd = cwd
            self.reason = reason
            self.ownerThreadId = ownerThreadId
            self.ownerSessionId = ownerSessionId
            self.keptAt = keptAt
            self.containerId = containerId
            self.udid = udid
            self.name = name
        }
    }

    public struct KeptProcessInfo: Sendable, Equatable {
        public let startTimeSec: Int64
        public let command: String
        public let cwd: String?

        public init(startTimeSec: Int64, command: String, cwd: String?) {
            self.startTimeSec = startTimeSec
            self.command = command
            self.cwd = cwd
        }
    }

    public enum KeptResourcesError: Error, Equatable {
        case processNotFound(Int32)
        case writeFailed(String)
        /// The registry is corrupt; it was renamed aside so the user can
        /// inspect it, and nothing new is written until they fix or delete it.
        case corrupt(path: String)
    }

    /// Writer for the shared `kept-resources.json` registry. Reads and writes
    /// raw JSON so fields another product wrote are never dropped.
    public struct KeptResourcesStore: Sendable {
        public let path: String
        let now: @Sendable () -> Date
        let processInfo: @Sendable (Int32) -> KeptProcessInfo?

        public init(
            path: String = KeptResources.defaultPath,
            now: @escaping @Sendable () -> Date = Date.init,
            processInfo: @escaping @Sendable (Int32) -> KeptProcessInfo? = KeptResourcesStore.liveProcessInfo
        ) {
            self.path = path
            self.now = now
            self.processInfo = processInfo
        }

        /// Real kernel start time, command line and cwd; nil when the process
        /// is gone or unreadable.
        public static func liveProcessInfo(_ pid: Int32) -> KeptProcessInfo? {
            guard let start = startTimeSec(pid), let args = processArguments(pid: pid) else { return nil }
            return KeptProcessInfo(startTimeSec: start, command: args.command, cwd: workingDirectory(pid))
        }

        /// Adds (or refreshes) a process item. Same pid and kernel start time
        /// update the existing item in place so a repeated keep is idempotent.
        @discardableResult
        public func keep(
            pid: Int32,
            reason: String,
            ownerThreadId: String?,
            ownerSessionId: String? = nil
        ) throws -> KeptResourceItem {
            guard let info = processInfo(pid) else { throw KeptResourcesError.processNotFound(pid) }
            let keptAt = Self.timestamp(now())
            return try withRegistryLock {
                var root = try loadRoot()
                var items = root["items"] as? [[String: Any]] ?? []
                let item = mergeItem(
                    pid: pid,
                    info: info,
                    reason: reason,
                    ownerThreadId: ownerThreadId,
                    ownerSessionId: ownerSessionId,
                    keptAt: keptAt,
                    items: &items
                )
                root["items"] = items
                try writeRoot(root)
                return Self.item(item)
            }
        }

        private func mergeItem(
            pid: Int32,
            info: KeptProcessInfo,
            reason: String,
            ownerThreadId: String?,
            ownerSessionId: String?,
            keptAt: String,
            items: inout [[String: Any]]
        ) -> [String: Any] {
            var item = items.first {
                ($0["kind"] as? String ?? "process") == "process"
                    && ($0["pid"] as? Int32 ?? ($0["pid"] as? Int).map(Int32.init) ?? -1) == pid
                    && Int64($0["startTimeSec"] as? Int ?? 0) == info.startTimeSec
            }
            if item == nil {
                item = [
                    "id": UUID().uuidString.lowercased(),
                    "kind": "process",
                    "pid": pid,
                    "startTimeSec": info.startTimeSec,
                    "command": info.command,
                    "cwd": info.cwd ?? NSNull(),
                    "reason": reason,
                    "ownerThreadId": ownerThreadId ?? NSNull(),
                    "ownerSessionId": ownerSessionId ?? NSNull(),
                    "keptAt": keptAt,
                ]
                items.append(item!)
            } else {
                // Re-keep merges: omitted owner ids keep whatever the other
                // product already stored, and unknown fields stay untouched.
                item?["reason"] = reason
                if let ownerThreadId { item?["ownerThreadId"] = ownerThreadId }
                if let ownerSessionId { item?["ownerSessionId"] = ownerSessionId }
                item?["keptAt"] = keptAt
                item?["command"] = info.command
                item?["cwd"] = info.cwd ?? NSNull()
                if let index = items.firstIndex(where: {
                    ($0["id"] as? String) == item?["id"] as? String
                }) {
                    items[index] = item!
                }
            }
            return item!
        }

        @discardableResult
        public func keepContainer(
            containerID: String, name: String?, reason: String, ownerThreadId: String?
        ) throws -> KeptResourceItem {
            try keepNonProcess(
                kind: "container", key: "containerId", value: containerID.lowercased(),
                extra: ["name": name ?? NSNull()], reason: reason, ownerThreadId: ownerThreadId
            )
        }

        @discardableResult
        public func keepSimulator(
            udid: String, reason: String, ownerThreadId: String?
        ) throws -> KeptResourceItem {
            try keepNonProcess(
                kind: "simulator", key: "udid", value: udid.lowercased(),
                extra: [:], reason: reason, ownerThreadId: ownerThreadId
            )
        }

        private func keepNonProcess(
            kind: String, key: String, value: String,
            extra: [String: Any], reason: String, ownerThreadId: String?
        ) throws -> KeptResourceItem {
            try withRegistryLock {
                var root = try loadRoot()
                var items = root["items"] as? [[String: Any]] ?? []
                let index = items.firstIndex {
                    ($0["kind"] as? String) == kind && ($0[key] as? String)?.lowercased() == value
                }
                var item: [String: Any]
                if let index {
                    item = items[index]
                    item["reason"] = reason
                    item["keptAt"] = Self.timestamp(now())
                    if let ownerThreadId { item["ownerThreadId"] = ownerThreadId }
                    for (field, raw) in extra { item[field] = raw }
                    items[index] = item
                } else {
                    item = [
                        "id": UUID().uuidString.lowercased(),
                        "kind": kind,
                        key: value,
                        "reason": reason,
                        "ownerThreadId": ownerThreadId ?? NSNull(),
                        "keptAt": Self.timestamp(now()),
                    ]
                    for (field, raw) in extra { item[field] = raw }
                    items.append(item)
                }
                root["items"] = items
                try writeRoot(root)
                return Self.item(item)
            }
        }

        /// Removes items whose id matches `idOrPid`, or every process item with
        /// that pid. Returns what was removed; an absent target removes nothing.
        @discardableResult
        public func release(idOrPid: String) throws -> [KeptResourceItem] {
            let target = idOrPid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty else { return [] }
            return try withRegistryLock {
                try releaseLocked(target: target)
            }
        }

        private func releaseLocked(target: String) throws -> [KeptResourceItem] {
            var root = try loadRoot()
            var items = root["items"] as? [[String: Any]] ?? []
            let pid = Int32(target)
            let removed = items.filter { item in
                if let id = item["id"] as? String, id.caseInsensitiveCompare(target) == .orderedSame { return true }
                let lowered = target.lowercased()
                if (item["containerId"] as? String)?.lowercased() == lowered
                    || (item["udid"] as? String)?.lowercased() == lowered { return true }
                guard let raw = item["pid"] else { return false }
                let itemPID = (raw as? Int32) ?? (raw as? Int).map(Int32.init)
                return pid != nil && itemPID == pid
            }
            guard !removed.isEmpty else { return [] }
            let removedIDs = Set(removed.compactMap { $0["id"] as? String })
            let removedPIDs = Set(removed.compactMap { ($0["pid"] as? Int32) ?? ($0["pid"] as? Int).map(Int32.init) })
            items.removeAll { item in
                if let id = item["id"] as? String, removedIDs.contains(id) { return true }
                let itemPID = (item["pid"] as? Int32) ?? (item["pid"] as? Int).map(Int32.init)
                return itemPID.map(removedPIDs.contains) ?? false
            }
            root["items"] = items
            try writeRoot(root)
            return removed.map(Self.item)
        }

        /// Strictly read-only: takes the shared lock and never renames or
        /// rewrites the registry. Corrupt state lists as empty but stays in
        /// the fail-closed unknown state for the automatic reapers.
        public func list() -> [KeptResourceItem] {
            guard let root = withSharedRegistryLock({ try? readRoot() }).flatMap({ $0 }),
                  let items = root["items"] as? [[String: Any]] else { return [] }
            return items.map(Self.item)
        }

        // MARK: Raw JSON

        /// Exclusive `<path>.lock` around every read-modify-write so MacCode
        /// and Distill never lose each other's items.
        private func withRegistryLock<T>(_ body: () throws -> T) throws -> T {
            try withLock(LOCK_EX, body)
        }

        private func withSharedRegistryLock<T>(_ body: () throws -> T) -> T? {
            try? withLock(LOCK_SH, body)
        }

        private func withLock<T>(_ operation: Int32, _ body: () throws -> T) throws -> T {
            let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
            let fd = open(path + ".lock", O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { throw KeptResourcesError.writeFailed("lock errno \(errno)") }
            defer { close(fd) }
            guard flock(fd, operation) == 0 else { throw KeptResourcesError.writeFailed("flock errno \(errno)") }
            defer { flock(fd, LOCK_UN) }
            return try body()
        }

        /// Missing file is an empty root. A corrupt one is renamed aside and
        /// then refused: recovery never silently starts a fresh registry.
        private func loadRoot() throws -> [String: Any] {
            if let root = try readRoot() { return root }
            let stamp = Int(now().timeIntervalSince1970)
            let corrupt = "\(path).corrupt-\(stamp)"
            try? FileManager.default.removeItem(atPath: corrupt)
            do {
                try FileManager.default.moveItem(atPath: path, toPath: corrupt)
            } catch {
                log.error("kept-resources corrupt rename failed path=\(path, privacy: .public)")
            }
            log.error("kept-resources unreadable path=\(path, privacy: .public) renamed=\(corrupt, privacy: .public) refusing_write")
            throw KeptResourcesError.corrupt(path: corrupt)
        }

        /// Missing → empty root; unreadable or malformed → nil.
        private func readRoot() throws -> [String: Any]? {
            guard FileManager.default.fileExists(atPath: path) else {
                return ["version": 1, "items": [[String: Any]]()]
            }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
            guard let object = try? JSONSerialization.jsonObject(with: data),
                  var root = object as? [String: Any],
                  root["items"] == nil || root["items"] is [[String: Any]] else { return nil }
            if root["version"] == nil { root["version"] = 1 }
            if root["items"] == nil { root["items"] = [[String: Any]]() }
            return root
        }

        private func writeRoot(_ root: [String: Any]) throws {
            guard JSONSerialization.isValidJSONObject(root) else {
                throw KeptResourcesError.writeFailed("invalid JSON object")
            }
            let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
            let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
            let temp = directory.appendingPathComponent("kept-resources.\(UUID().uuidString).tmp").path
            guard FileManager.default.createFile(
                atPath: temp,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw KeptResourcesError.writeFailed(temp)
            }
            guard rename(temp, path) == 0 else {
                let code = errno
                try? FileManager.default.removeItem(atPath: temp)
                throw KeptResourcesError.writeFailed("rename errno \(code)")
            }
        }

        private static func item(_ raw: [String: Any]) -> KeptResourceItem {
            KeptResourceItem(
                id: raw["id"] as? String ?? "",
                kind: raw["kind"] as? String ?? "process",
                pid: (raw["pid"] as? Int32) ?? (raw["pid"] as? Int).map(Int32.init),
                startTimeSec: (raw["startTimeSec"] as? Int64) ?? (raw["startTimeSec"] as? Int).map(Int64.init),
                command: raw["command"] as? String,
                cwd: raw["cwd"] as? String,
                reason: raw["reason"] as? String ?? "",
                ownerThreadId: raw["ownerThreadId"] as? String,
                ownerSessionId: raw["ownerSessionId"] as? String,
                keptAt: raw["keptAt"] as? String ?? "",
                containerId: raw["containerId"] as? String,
                udid: raw["udid"] as? String,
                name: raw["name"] as? String
            )
        }

        private static func timestamp(_ date: Date) -> String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            return formatter.string(from: date)
        }
    }

    /// Best-effort cwd for the keep item; Apple platform binaries may deny it.
    public static func workingDirectory(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return nil }
            let path = String(cString: base)
            return path.isEmpty ? nil : path
        }
    }

    // MARK: - Selection

    /// Thread a row inherits: its own marker, a single marked process group,
    /// or the nearest marked ancestor. Platform binaries hide their environment,
    /// so a child of a marked process still belongs to that thread.
    static func inheritedThread(
        _ row: AgentProcessRow,
        rowsByPID: [Int32: AgentProcessRow],
        rowsByPGID: [Int32: [AgentProcessRow]]
    ) -> String? {
        if let own = row.threadId { return own }
        if row.pgid > 1,
           let group = rowsByPGID[row.pgid] {
            let threads = Set(group.compactMap(\.threadId))
            if threads.count == 1 { return threads.first }
        }
        var seen: Set<Int32> = []
        var ppid = row.ppid
        while ppid > 1, seen.insert(ppid).inserted {
            guard let parent = rowsByPID[ppid] else { return nil }
            if let thread = parent.threadId { return thread }
            ppid = parent.ppid
        }
        return nil
    }

    /// The owning app instance travels with the same inheritance rules: a
    /// binary that hides its environment is still in its parent's scope.
    static func inheritedScope(
        _ row: AgentProcessRow,
        rowsByPID: [Int32: AgentProcessRow],
        rowsByPGID: [Int32: [AgentProcessRow]]
    ) -> String? {
        if let own = row.env[ownerScopeKey], !own.isEmpty { return own }
        if row.pgid > 1, let group = rowsByPGID[row.pgid] {
            let scopes = Set(group.compactMap { $0.env[ownerScopeKey] }.filter { !$0.isEmpty })
            if scopes.count == 1 { return scopes.first }
        }
        var seen: Set<Int32> = []
        var ppid = row.ppid
        while ppid > 1, seen.insert(ppid).inserted {
            guard let parent = rowsByPID[ppid] else { return nil }
            if let scope = parent.env[ownerScopeKey], !scope.isEmpty { return scope }
            ppid = parent.ppid
        }
        return nil
    }

    /// Env key naming the app instance that owns a process. MacCode sets it to
    /// its Application Support directory in every provider environment.
    public static let ownerScopeKey = "RC_REMOTE_CODE_APP_SUPPORT_DIRECTORY"

    /// Pure decision: which pieces of the snapshot may be stopped now.
    /// A process is only ever a candidate when it carries the agent thread
    /// marker, belongs to this app instance's scope, is not a user terminal,
    /// belongs to a thread that is not in use and whose grace expired (or a
    /// known idle thread), and is neither protected nor kept.
    public static func select(
        rows: [AgentProcessRow],
        ownerScope: String,
        threadsInUse: Set<String>,
        endedThreads: [String: Date],
        isKnownThread: (String) -> Bool = { _ in false },
        now: Date,
        graceFor: (String) -> TimeInterval,
        kept: [(pid: Int32, start: Int64)],
        protectedPIDs: Set<Int32>,
        appPID: Int32? = nil
    ) -> [ReapTarget] {
        let rowByPID = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let rowsByPGID = Dictionary(grouping: rows, by: \.pgid)
        let threadByPID = Dictionary(
            rows.compactMap { row in
                inheritedThread(row, rowsByPID: rowByPID, rowsByPGID: rowsByPGID).map { (row.pid, $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )

        let scopeByPID = Dictionary(
            rows.compactMap { row in
                inheritedScope(row, rowsByPID: rowByPID, rowsByPGID: rowsByPGID).map { (row.pid, $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        let keptKeys = Set(kept.map { "\($0.pid):\($0.start)" })
        // A kept pid only protects its group and descendants when the live
        // process still has the recorded start time; a recycled pid does not.
        let liveKeptPIDs = Set(kept.compactMap { entry -> Int32? in
            guard rowByPID[entry.pid]?.startTimeSec == entry.start else { return nil }
            return entry.pid
        })
        let keptPIDs = liveKeptPIDs
        let keptPGIDs = Set(liveKeptPIDs.compactMap { rowByPID[$0]?.pgid })

        func hasAncestor(in set: Set<Int32>, from row: AgentProcessRow) -> Bool {
            var seen: Set<Int32> = []
            var ppid = row.ppid
            while ppid > 0, seen.insert(ppid).inserted {
                if set.contains(ppid) { return true }
                guard let parent = rowByPID[ppid] else { return false }
                ppid = parent.ppid
            }
            return false
        }

        func isKept(_ row: AgentProcessRow) -> Bool {
            if keptKeys.contains("\(row.pid):\(row.startTimeSec)") { return true }
            if keptPGIDs.contains(row.pgid) { return true }
            return hasAncestor(in: keptPIDs, from: row)
        }

        func isProtected(_ row: AgentProcessRow) -> Bool {
            // The app protects only itself: every provider and every attached
            // agent child lives below it and must stay reachable.
            if let appPID, row.pid == appPID { return true }
            // A live provider root is protected, and so are its direct children
            // (MCP sidecars and bridge helpers). Those carry the resident
            // session's thread marker but belong to the provider, so an idle
            // thread must never reap them.
            return protectedPIDs.contains(row.pid) || protectedPIDs.contains(row.ppid)
        }

        func isCandidate(_ row: AgentProcessRow) -> Bool {
            guard let threadId = threadByPID[row.pid], !row.isUserTerminal else { return false }
            guard scopeByPID[row.pid] == ownerScope else { return false }
            guard !threadsInUse.contains(threadId) else { return false }
            if let endedAt = endedThreads[threadId] {
                guard now >= endedAt.addingTimeInterval(graceFor(threadId)) else { return false }
            } else {
                // No active run and no recorded end: only a thread this app
                // still knows can be idle. Anything else is not ours.
                guard isKnownThread(threadId) else { return false }
            }
            guard !isProtected(row), !isKept(row) else { return false }
            return true
        }

        let candidates = rows.filter(isCandidate)
        guard !candidates.isEmpty else { return [] }

        func reason(for threadId: String) -> String {
            endedThreads[threadId] == nil ? Reason.knownIdle : Reason.pastGrace
        }

        var targets: [ReapTarget] = []
        var groupedPIDs: Set<Int32> = []
        let groupIDs = Set(candidates.map(\.pgid)).filter { $0 > 0 }.sorted()
        for pgid in groupIDs {
            let groupRows = rows.filter { $0.pgid == pgid }
            let groupThreads = Set(groupRows.compactMap { threadByPID[$0.pid] })
            guard groupRows.count > 1,
                  groupRows.allSatisfy(isCandidate),
                  groupThreads.count == 1,
                  let threadId = groupThreads.first else { continue }
            let members = groupRows.sorted { $0.pid < $1.pid }
            targets.append(
                ReapTarget(
                    pids: members.map(\.pid),
                    pgid: pgid,
                    threadId: threadId,
                    reason: reason(for: threadId),
                    command: members.first?.command ?? ""
                )
            )
            groupedPIDs.formUnion(members.map(\.pid))
        }
        for row in candidates where !groupedPIDs.contains(row.pid) {
            let threadId = threadByPID[row.pid] ?? ""
            targets.append(
                ReapTarget(
                    pids: [row.pid],
                    pgid: nil,
                    threadId: threadId,
                    reason: reason(for: threadId),
                    command: row.command
                )
            )
        }
        return targets
    }

    /// Re-checks the ownership a selection assumed right before signalling:
    /// a thread that became active after the snapshot loses no process.
    public static func targetsStillIdle(
        _ targets: [ReapTarget],
        isThreadActive: (String) -> Bool
    ) -> [ReapTarget] {
        targets.filter { !$0.threadId.isEmpty && !isThreadActive($0.threadId) }
    }

    /// Every provider root still recorded in the process-ownership ledger with
    /// a matching kernel start time. select() protects those roots and their
    /// direct children; the app pid is passed separately as `appPID`.
    public static func protectedPIDs() -> Set<Int32> {
        var pids: Set<Int32> = []
        guard let store = ProviderProcessOwnership.shared.store(),
              let tags = try? store.load() else { return pids }
        for tag in tags {
            let pid = tag.isolatedProcessGroup ?? tag.pgid
            guard pid > 1 else { continue }
            if let identity = tag.startIdentity,
               ProviderProcessStartIdentity.read(pid: pid) == identity {
                pids.insert(pid)
            }
        }
        return pids
    }

    // MARK: - Execution

    /// SIGTERM, wait `termWait`, SIGKILL survivors. Blocks the calling thread
    /// (poll + sleep) — never call on the main actor; callers dispatch to a
    /// background queue. Each signal re-checks the kernel start time so a
    /// recycled pid is never hit.
    @discardableResult
    public static func execute(
        _ targets: [ReapTarget],
        identity: [Int32: Int64],
        termWait: TimeInterval = 10,
        totalWait: TimeInterval? = nil,
        escalate: Bool = true,
        shouldStillSignal: (ReapTarget) -> Bool = { _ in true },
        groupMembers: (Int32) -> [Int32]? = { currentGroupMembers($0) }
    ) -> Bool {
        let overallDeadline = totalWait.map { Date().addingTimeInterval($0) }
        var complete = true
        for target in targets {
            guard shouldStillSignal(target) else { continue }
            let livePIDs = target.pids.filter { pid in
                guard let expected = identity[pid] else { return false }
                return startTimeSec(pid) == expected && isAlive(pid)
            }
            guard !livePIDs.isEmpty else { continue }

            // The group may have gained members since the snapshot. killpg is
            // safe only when every current member is one of the selected pids
            // with the same start time; otherwise signal each verified pid.
            let useGroup = groupSignalAllowed(
                pgid: target.pgid,
                expected: livePIDs,
                identity: identity,
                groupMembers: groupMembers
            )
            if useGroup, let group = target.pgid {
                _ = kill(-group, SIGTERM)
            } else {
                for pid in livePIDs where identityStillMatches(pid, identity) {
                    _ = kill(pid, SIGTERM)
                }
            }

            var deadline = Date().addingTimeInterval(termWait)
            if let overallDeadline, overallDeadline < deadline { deadline = overallDeadline }
            while Date() < deadline {
                let survivors = livePIDs.filter { identityStillMatches($0, identity) && isAlive($0) }
                if survivors.isEmpty { break }
                Thread.sleep(forTimeInterval: 0.1)
            }

            let survivors = livePIDs.filter { identityStillMatches($0, identity) && isAlive($0) }
            if !survivors.isEmpty { complete = false }
            if !survivors.isEmpty, escalate, shouldStillSignal(target) {
                let groupStillOwned = groupSignalAllowed(
                    pgid: target.pgid,
                    expected: survivors,
                    identity: identity,
                    groupMembers: groupMembers
                )
                if groupStillOwned, let group = target.pgid {
                    _ = kill(-group, SIGKILL)
                }
                for pid in survivors where identityStillMatches(pid, identity) {
                    _ = kill(pid, SIGKILL)
                }
                Thread.sleep(forTimeInterval: 0.1)
                if survivors.contains(where: { identityStillMatches($0, identity) && isAlive($0) }) {
                    complete = false
                }
            }

            log.info(
                "reaped pids=\(livePIDs.map(String.init).joined(separator: ","), privacy: .public) pgid=\(target.pgid.map(String.init) ?? "-", privacy: .public) thread=\(target.threadId, privacy: .public) reason=\(target.reason, privacy: .public) command=\(String(target.command.prefix(200)), privacy: .public) survivors=\(survivors.count, privacy: .public)"
            )
        }
        return complete
    }

    static func identityStillMatches(_ pid: Int32, _ identity: [Int32: Int64]) -> Bool {
        guard let expected = identity[pid] else { return false }
        return startTimeSec(pid) == expected
    }

    static func startTimeSec(_ pid: Int32) -> Int64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int64(bitPattern: UInt64(info.pbi_start_tvsec))
    }

    public static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// Pure guard for a group signal: every current member of the pgid must be
    /// one of the selected pids and still be the same kernel process.
    static func groupSignalAllowed(
        pgid: Int32?,
        expected: [Int32],
        identity: [Int32: Int64],
        groupMembers: (Int32) -> [Int32]?
    ) -> Bool {
        guard let pgid, pgid > 1,
              let members = groupMembers(pgid),
              !members.isEmpty else { return false }
        let expectedSet = Set(expected)
        return members.allSatisfy { expectedSet.contains($0) && identityStillMatches($0, identity) }
    }

    /// Live members of a process group, or nil when the kernel refuses.
    public static func currentGroupMembers(_ pgid: Int32) -> [Int32]? {
        guard pgid > 1 else { return nil }
        let byteCount = proc_listpgrppids(pgid, nil, 0)
        guard byteCount > 0 else { return nil }
        let capacity = Int(byteCount) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let read = pids.withUnsafeMutableBytes { buffer in
            proc_listpgrppids(pgid, buffer.baseAddress, Int32(buffer.count))
        }
        guard read > 0 else { return nil }
        return pids.prefix(min(Int(read), capacity)).filter { $0 > 1 }.map { Int32($0) }
    }

    /// Pure keep admission: only a process the calling interactive run started
    /// may be kept, and only when the user asked for it in their own words.
    /// Scheduled-task and delegated/peer runs never keep (they end at once).
    public enum KeepAuthorization {
        public enum Rejection: Error, Equatable {
            case emptyReason
            case scheduledRun
            case delegatedRun
            case notOwnedByCaller
            case foreignScope
        }

        public static func check(
            rows: [AgentProcessRow],
            pid: Int32,
            callerThread: String,
            appScope: String,
            isScheduled: Bool,
            isDelegated: Bool,
            reason: String
        ) -> Result<Void, Rejection> {
            guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.emptyReason)
            }
            guard !isScheduled else { return .failure(.scheduledRun) }
            guard !isDelegated else { return .failure(.delegatedRun) }
            guard let row = rows.first(where: { $0.pid == pid }) else { return .failure(.notOwnedByCaller) }
            let rowByPID = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
            let rowsByPGID = Dictionary(grouping: rows, by: \.pgid)
            let thread = inheritedThread(row, rowsByPID: rowByPID, rowsByPGID: rowsByPGID)
            guard thread.map({ $0.caseInsensitiveCompare(callerThread) == .orderedSame }) == true else {
                return .failure(.notOwnedByCaller)
            }
            guard inheritedScope(row, rowsByPID: rowByPID, rowsByPGID: rowsByPGID) == appScope else {
                return .failure(.foreignScope)
            }
            return .success(())
        }
    }

    // MARK: - Grace
    public static func grace(onBattery: Bool, awaiting: Bool, immediate: Bool) -> TimeInterval {
        if immediate { return 0 }
        if awaiting { return 7200 }
        return onBattery ? 120 : 300
    }

    public static func isOnBattery() -> Bool {
        guard let source = IOPSGetProvidingPowerSourceType(nil)?.takeUnretainedValue() else { return false }
        return (source as String) == (kIOPSBatteryPowerValue as String)
    }
}
