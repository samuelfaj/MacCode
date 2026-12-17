import Darwin
import Foundation
import CoreModel

public enum BotBrowserError: Error, Equatable, CustomStringConvertible {
    case callerMissing
    case crossBot
    case invalid(String)

    public var description: String {
        switch self {
        case .callerMissing:
            return "Bot browser requires RC_REMOTE_CODE_BOT_ID on the calling run."
        case .crossBot:
            return "A bot can only use its own browser."
        case .invalid(let message):
            return message
        }
    }
}

public enum BotBrowserCatalog: Sendable {
    public static let serverName = "remotecode-bot-browser"
    public static let cliArgument = "bot-browser"
    public static let callerEnvironmentKey = "RC_REMOTE_CODE_BOT_ID"
    public static let threadEnvironmentKey = "RC_REMOTE_CODE_SUBAGENT_THREAD_ID"

    public static let open = "bot_browser_open"
    public static let get = "bot_browser_get"
    public static let waitLogin = "bot_browser_wait_login"
    public static let snapshot = "bot_browser_snapshot"
    public static let act = "bot_browser_act"
    /// Host action kind for live page-state polls (login wait). NOT a tool;
    /// `toolNames` stays the five advertised tools.
    public static let stateKind = "state"
    /// `action` on a state poll that comes from `bot_browser_wait_login`; the host opens a login ManualActionRequest.
    public static let waitLoginAction = "wait_login"

    public static var toolNames: [String] { [open, get, waitLogin, snapshot, act] }

    public static func toolCatalog() -> [[String: Any]] {
        toolNames.map { name in
            [
                "name": name,
                "description": description(for: name),
                "inputSchema": schema(for: name),
            ]
        }
    }

    public static func description(for name: String) -> String {
        switch name {
        case open:
            return "Open a website in this bot's own persistent browser."
        case get:
            return "Read this bot browser's last URL, title, and website-data keys."
        case waitLogin:
            return "Tell the user to log in and wait until this bot's browser looks logged in."
        case snapshot:
            return "Read this bot browser's visible interactive elements. Call this before act."
        case act:
            return "Click, type, fill, or scroll an element from the last snapshot. Do not evaluate JavaScript."
        default:
            return name
        }
    }

    public static func schema(for name: String) -> [String: Any] {
        let botID: [String: Any] = ["bot_id": ["type": "string", "description": "Must match the calling bot or be omitted."]]
        switch name {
        case open:
            return [
                "type": "object",
                "properties": botID.merging([
                    "url": ["type": "string", "description": "Website / last website. Same field as the URL to open."],
                    "title": ["type": "string"],
                ]) { _, new in new },
                "required": ["url"],
            ]
        case get:
            return ["type": "object", "properties": botID]
        case waitLogin:
            return [
                "type": "object",
                "properties": botID.merging(["timeout_ms": ["type": "number"]]) { _, new in new },
            ]
        case snapshot:
            return ["type": "object", "properties": botID]
        case act:
            return [
                "type": "object",
                "properties": botID.merging([
                    "action": ["type": "string", "description": "click, type, fill, or scroll."],
                    "ref": ["type": "string", "description": "Element ref from bot_browser_snapshot."],
                    "text": ["type": "string"],
                ]) { _, new in new },
                "required": ["action", "ref"],
            ]
        default:
            return ["type": "object", "properties": [String: Any]()]
        }
    }
}

/// On-disk website-data + last-target store keyed by the live bot-browser mapping.
public struct BotBrowserStore: Sendable {
    public let rootDirectory: URL

    public init(appSupportDirectory: URL) {
        self.rootDirectory = appSupportDirectory.appendingPathComponent("BotBrowsers", isDirectory: true)
    }

    public static func open(environment: [String: String]) throws -> BotBrowserStore {
        let override = environment["RC_REMOTE_CODE_APP_SUPPORT_DIRECTORY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let override, !override.isEmpty else {
            throw BotBrowserError.invalid("Bot browser requires RC_REMOTE_CODE_APP_SUPPORT_DIRECTORY.")
        }
        return BotBrowserStore(appSupportDirectory: URL(fileURLWithPath: override, isDirectory: true))
    }

    public func directory(for botID: BotID) -> URL {
        rootDirectory.appendingPathComponent(BotBrowserIdentity.persistDirectoryName(for: botID), isDirectory: true)
    }

    public func writeWebsiteData(_ records: [String: String], botID: BotID) throws {
        try writeJSON(records, to: websiteDataURL(for: botID))
    }

    public func readWebsiteData(botID: BotID) throws -> [String: String] {
        try readJSON([String: String].self, from: websiteDataURL(for: botID)) ?? [:]
    }

    public func writeMarker(_ value: String, botID: BotID, key: String = "marker") throws {
        var records = try readWebsiteData(botID: botID)
        records[key] = value
        try writeWebsiteData(records, botID: botID)
    }

    public func readMarker(botID: BotID, key: String = "marker") throws -> String? {
        try readWebsiteData(botID: botID)[key]
    }

    public func persistTarget(_ target: BotBrowserTarget, botID: BotID) throws {
        try writeJSON(target, to: targetURL(for: botID))
    }

    public func loadTarget(botID: BotID) throws -> BotBrowserTarget? {
        try readJSON(BotBrowserTarget.self, from: targetURL(for: botID))
    }

    public func persistPageState(_ state: BotBrowserPageState, botID: BotID) throws {
        try writeJSON(state, to: pageStateURL(for: botID))
        var cookies = try readWebsiteData(botID: botID)
        cookies.merge(state.cookies) { _, new in new }
        try writeWebsiteData(cookies, botID: botID)
    }

    public func enqueuePendingOpen(_ target: BotBrowserTarget, botID: BotID) throws {
        var pending = try loadPendingOpens()
        pending.removeAll { $0.botID == botID.value.uuidString.lowercased() }
        pending.append(
            BotBrowserPendingOpen(
                botID: botID.value.uuidString.lowercased(),
                url: target.url,
                title: target.title
            )
        )
        try writeJSON(pending, to: pendingOpensURL)
    }

    public func loadPendingOpens() throws -> [BotBrowserPendingOpen] {
        try readJSON([BotBrowserPendingOpen].self, from: pendingOpensURL) ?? []
    }

    public func takePendingOpens() throws -> [BotBrowserPendingOpen] {
        let pending = try loadPendingOpens()
        // Empty takes must not touch the file: rewriting [] here races a
        // concurrent MCP-process enqueue (load-modify-write) and erases it.
        guard !pending.isEmpty else { return pending }
        try writeJSON([BotBrowserPendingOpen](), to: pendingOpensURL)
        return pending
    }

    public func replacePendingOpens(_ pending: [BotBrowserPendingOpen]) throws {
        try writeJSON(pending, to: pendingOpensURL)
    }

    public func enqueueAction(_ action: BotBrowserPendingAction) throws {
        try withPendingLock {
            var pending = try loadPendingActions()
            pending.removeAll { $0.id == action.id }
            pending.append(action)
            try writeJSON(pending, to: pendingActionsURL)
        }
    }

    /// Withdraws one entry. Load-modify-write under the same lock as enqueue
    /// and take, so it cannot erase another process's concurrent enqueue.
    public func removePendingAction(id: String) throws {
        try withPendingLock {
            var pending = try loadPendingActions()
            let count = pending.count
            pending.removeAll { $0.id == id }
            guard pending.count != count else { return }
            try writeJSON(pending, to: pendingActionsURL)
        }
    }

    private var pendingLockURL: URL {
        pendingActionsURL.deletingLastPathComponent().appendingPathComponent("pending-actions.lock")
    }

    /// The MCP child enqueues and the app takes and withdraws on one file, so
    /// they share a cross-process flock; `codecLock` only covers this process.
    private func withPendingLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: pendingLockURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = pendingLockURL.path.withCString { path in
            Darwin.open(path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        }
        guard descriptor >= 0 else {
            throw BotBrowserError.invalid("Bot browser queue lock is unavailable.")
        }
        defer { close(descriptor) }
        guard BoundedFileLock.acquireExclusive(
            descriptor: descriptor, style: .flock, label: "bot-browser-pending", onTimeout: .fail
        ) == .acquired else {
            throw BotBrowserError.invalid("Bot browser queue is busy. Try again.")
        }
        defer { BoundedFileLock.unlock(descriptor: descriptor, style: .flock) }
        return try body()
    }

    public func loadPendingActions() throws -> [BotBrowserPendingAction] {
        try readJSON([BotBrowserPendingAction].self, from: pendingActionsURL) ?? []
    }

    public func takePendingActions() throws -> [BotBrowserPendingAction] {
        try withPendingLock {
            let pending = try loadPendingActions()
            // Empty takes must not touch the file: rewriting [] here races a
            // concurrent MCP-process enqueue (load-modify-write) and erases it.
            guard !pending.isEmpty else { return pending }
            try writeJSON([BotBrowserPendingAction](), to: pendingActionsURL)
            return pending
        }
    }

    public func writeActionResult(_ result: BotBrowserActionResult) throws {
        Self.codecLock.lock()
        defer { Self.codecLock.unlock() }
        try actionResultsMailbox.write(result, id: result.id, encoder: Self.sharedEncoder)
    }

    public func takeActionResult(id: String) throws -> BotBrowserActionResult? {
        Self.codecLock.lock()
        defer { Self.codecLock.unlock() }
        if let taken = try actionResultsMailbox.take(BotBrowserActionResult.self, id: id, decoder: Self.sharedDecoder) {
            return taken
        }
        // Answers written before the per-id layout must still reach their
        // caller. Migrate them once instead of decoding the legacy file on
        // every poll, which held `codecLock` for the whole wait.
        try migrateLegacyActionResultsLocked()
        return try actionResultsMailbox.take(BotBrowserActionResult.self, id: id, decoder: Self.sharedDecoder)
    }

    /// Caller holds `codecLock`.
    private func migrateLegacyActionResultsLocked() throws {
        guard let legacy = try legacyActionResults() else { return }
        let mailbox = actionResultsMailbox
        for result in legacy {
            guard !FileManager.default.fileExists(atPath: mailbox.file(for: result.id).path) else { continue }
            try mailbox.write(result, id: result.id, encoder: Self.sharedEncoder)
        }
        try? FileManager.default.removeItem(at: actionResultsURL)
    }

    private var actionResultsMailbox: BotActionResultMailbox {
        BotActionResultMailbox(directory: actionResultsDirectory)
    }

    private func legacyActionResults() throws -> [BotBrowserActionResult]? {
        guard FileManager.default.fileExists(atPath: actionResultsURL.path) else { return nil }
        let data = try Data(contentsOf: actionResultsURL, options: [.mappedIfSafe])
        return try Self.sharedDecoder.decode([BotBrowserActionResult].self, from: data)
    }

    public func loadPageState(botID: BotID) throws -> BotBrowserPageState? {
        if let stored = try readJSON(BotBrowserPageState.self, from: pageStateURL(for: botID)) {
            return stored
        }
        guard let target = try loadTarget(botID: botID) else { return nil }
        return BotBrowserPageState(url: target.url, title: target.title, cookies: try readWebsiteData(botID: botID))
    }

    private func websiteDataURL(for botID: BotID) -> URL {
        directory(for: botID).appendingPathComponent("website-data.json")
    }

    private func targetURL(for botID: BotID) -> URL {
        directory(for: botID).appendingPathComponent("target.json")
    }

    private func pageStateURL(for botID: BotID) -> URL {
        directory(for: botID).appendingPathComponent("page-state.json")
    }

    private var pendingOpensURL: URL {
        rootDirectory.appendingPathComponent("pending-opens.json")
    }

    private var pendingActionsURL: URL {
        rootDirectory.appendingPathComponent("pending-actions.json")
    }

    /// Directory that holds one answer file per host action id.
    public var actionResultsDirectory: URL {
        rootDirectory.appendingPathComponent("BotBrowserActionResults", isDirectory: true)
    }

    private var actionResultsURL: URL {
        rootDirectory.appendingPathComponent("action-results.json")
    }

    // PERF: share JSON codec to avoid per-call allocation (website-data, pending opens/actions, page-state).
    private static let sharedEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private static let sharedDecoder = JSONDecoder()
    private static let codecLock = NSLock()

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        Self.codecLock.lock()
        let data: Data
        do {
            data = try Self.sharedEncoder.encode(value)
        } catch {
            Self.codecLock.unlock()
            throw error
        }
        Self.codecLock.unlock()
        try data.write(to: url, options: .atomic)
    }

    private func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        Self.codecLock.lock()
        defer { Self.codecLock.unlock() }
        return try Self.sharedDecoder.decode(type, from: data)
    }
}

/// Durable take-once answers for host actions, one file per action id. Shared
/// by the bot-browser and bot-computer mailboxes.
///
/// A polling caller used to decode one shared results array on every poll,
/// including answers abandoned by callers that already timed out. One file per
/// id keeps a poll proportional to the caller's own answer, makes a take a
/// single unlink, and lets abandoned answers be pruned without decoding them.
struct BotActionResultMailbox: Sendable {
    let directory: URL
    /// Answers nobody took this long after being written belong to a caller
    /// that already gave up on them.
    var retention: TimeInterval = 10 * 60
    var maxEntries = 32
    /// The count cap must never unlink an answer that its caller is about to
    /// poll for; answers younger than this are left for retention to bound.
    var pruneGrace: TimeInterval = 5

    func write<Value: Encodable>(_ value: Value, id: String, encoder: JSONEncoder, now: Date = Date()) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try encoder.encode(value)
        try data.write(to: file(for: id), options: .atomic)
        prune(now: now)
    }

    func take<Value: Decodable>(_ type: Value.Type, id: String, decoder: JSONDecoder) throws -> Value? {
        let path = file(for: id)
        guard let data = try? Data(contentsOf: path) else { return nil }
        let value = try decoder.decode(type, from: data)
        try? FileManager.default.removeItem(at: path)
        return value
    }

    func file(for id: String) -> URL {
        directory.appendingPathComponent("\(id).json", isDirectory: false)
    }

    private func prune(now: Date) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var survivors: [(url: URL, modified: Date)] = []
        for url in entries {
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate else { continue }
            if now.timeIntervalSince(modified) > retention {
                try? FileManager.default.removeItem(at: url)
            } else {
                survivors.append((url, modified))
            }
        }
        guard survivors.count > maxEntries else { return }
        survivors.sort { $0.modified < $1.modified }
        var excess = survivors.count - maxEntries
        for entry in survivors {
            guard excess > 0 else { break }
            guard now.timeIntervalSince(entry.modified) >= pruneGrace else { break }
            try? FileManager.default.removeItem(at: entry.url)
            excess -= 1
        }
    }
}

public struct BotBrowserPendingOpen: Codable, Equatable, Sendable {
    public var botID: String
    public var url: String
    public var title: String
}

public struct BotBrowserPendingAction: Codable, Equatable, Sendable {
    public var id: String
    public var botID: String
    public var kind: String
    public var action: String
    public var ref: String
    public var text: String
    public var url: String
    public var title: String
    /// Calling thread (`RC_REMOTE_CODE_SUBAGENT_THREAD_ID`), when the run has one.
    public var threadID: String?
    /// When the caller stops waiting. Nil only for entries queued before deadlines existed.
    public var deadline: Date?

    public init(
        id: String,
        botID: String,
        kind: String,
        action: String,
        ref: String,
        text: String,
        url: String = "",
        title: String = "",
        threadID: String? = nil,
        deadline: Date? = nil
    ) {
        self.id = id
        self.botID = botID
        self.kind = kind
        self.action = action
        self.ref = ref
        self.text = text
        self.url = url
        self.title = title
        self.threadID = threadID
        self.deadline = deadline
    }

    enum CodingKeys: String, CodingKey {
        case id, botID, kind, action, ref, text, url, title, threadID, deadline
    }

    /// Entries without a deadline predate this field; their callers gave up
    /// long ago, so they count as expired and are never performed.
    public func isExpired(at now: Date = Date()) -> Bool {
        guard let deadline else { return true }
        return now >= deadline
    }

    // url/title arrived after ship; queued JSON without them must still decode.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        botID = try container.decode(String.self, forKey: .botID)
        kind = try container.decode(String.self, forKey: .kind)
        action = try container.decode(String.self, forKey: .action)
        ref = try container.decode(String.self, forKey: .ref)
        text = try container.decode(String.self, forKey: .text)
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        threadID = try container.decodeIfPresent(String.self, forKey: .threadID)
        deadline = try container.decodeIfPresent(Date.self, forKey: .deadline)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(botID, forKey: .botID)
        try container.encode(kind, forKey: .kind)
        try container.encode(action, forKey: .action)
        try container.encode(ref, forKey: .ref)
        try container.encode(text, forKey: .text)
        try container.encode(url, forKey: .url)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(threadID, forKey: .threadID)
        try container.encodeIfPresent(deadline, forKey: .deadline)
    }
}

public struct BotBrowserActionResult: Codable, Equatable, Sendable {
    public var id: String
    public var botID: String
    public var payload: String
    public var error: String

    public init(id: String, botID: String, payload: String, error: String) {
        self.id = id
        self.botID = botID
        self.payload = payload
        self.error = error
    }
}

/// MCP writes a pending open; the app applies it through `openBotBrowser`.
public enum BotBrowserHost: Sendable {
    public static let pendingOpenNotification = Notification.Name("io.remotecode.bot-browser.pending-open")
    public static let pendingActionNotification = Notification.Name("io.remotecode.bot-browser.pending-action")

    public static func requestOpen(
        store: BotBrowserStore,
        botID: BotID,
        url: String,
        title: String?,
        notify: (Notification.Name) throws -> Void = { name in
            DistributedNotificationCenter.default().post(name: name, object: nil)
        }
    ) throws -> BotBrowserTarget {
        let service = BotBrowserService(callerBotID: botID, store: store)
        let target = try service.persistNavigation(url: url, title: title)
        try store.enqueuePendingOpen(target, botID: botID)
        try notify(pendingOpenNotification)
        return target
    }

    public static func applyPendingOpens(
        store: BotBrowserStore,
        open: (BotID, String, String?) throws -> BotBrowserTarget
    ) throws -> [BotBrowserTarget] {
        var pending = try store.loadPendingOpens()
        var applied: [BotBrowserTarget] = []
        while !pending.isEmpty {
            let item = pending.removeFirst()
            guard let uuid = UUID(uuidString: item.botID) else { continue }
            do {
                let target = try open(BotID(uuid), item.url, item.title.isEmpty ? nil : item.title)
                applied.append(target)
                try store.replacePendingOpens(pending)
            } catch {
                try store.replacePendingOpens([item] + pending)
                throw error
            }
        }
        return applied
    }

    public static let expiredMessage = BotBrowserDeadline.expiredMessage

    public static func requestAction(
        store: BotBrowserStore,
        action: BotBrowserPendingAction,
        notify: (Notification.Name) -> Void = { name in
            DistributedNotificationCenter.default().post(name: name, object: nil)
        }
    ) throws {
        try store.enqueueAction(action)
        notify(pendingActionNotification)
    }

    public static func applyPendingActions(
        store: BotBrowserStore,
        apply: (BotID, BotBrowserPendingAction) throws -> String
    ) throws {
        try applyPendingActionsSync(store: store, apply: apply)
    }

    private static func applyPendingActionsSync(
        store: BotBrowserStore,
        apply: (BotID, BotBrowserPendingAction) throws -> String
    ) throws {
        for item in try store.takePendingActions() {
            guard let uuid = UUID(uuidString: item.botID) else { continue }
            if item.isExpired() {
                try store.writeActionResult(
                    BotBrowserActionResult(id: item.id, botID: item.botID, payload: "", error: expiredMessage)
                )
                continue
            }
            do {
                let payload = try apply(BotID(uuid), item)
                try store.writeActionResult(
                    BotBrowserActionResult(id: item.id, botID: item.botID, payload: payload, error: "")
                )
            } catch {
                try store.writeActionResult(
                    BotBrowserActionResult(
                        id: item.id,
                        botID: item.botID,
                        payload: "",
                        error: String(describing: error)
                    )
                )
            }
        }
    }
}

public struct BotBrowserService: Sendable {
    public let callerBotID: BotID
    public let store: BotBrowserStore
    public let callerThreadID: String?

    public init(callerBotID: BotID, store: BotBrowserStore, callerThreadID: String? = nil) {
        self.callerBotID = callerBotID
        self.store = store
        self.callerThreadID = callerThreadID
    }

    public static func make(environment: [String: String], store: BotBrowserStore) throws -> BotBrowserService {
        guard let raw = environment[BotBrowserCatalog.callerEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let uuid = UUID(uuidString: raw) else {
            throw BotBrowserError.callerMissing
        }
        let thread = environment[BotBrowserCatalog.threadEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return BotBrowserService(
            callerBotID: BotID(uuid),
            store: store,
            callerThreadID: (thread?.isEmpty == false) ? thread : nil
        )
    }

    public func assertOwn(_ requested: BotID?) throws {
        if let requested, requested != callerBotID {
            throw BotBrowserError.crossBot
        }
    }

    public func persistNavigation(url: String, title: String?) throws -> BotBrowserTarget {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, URL(string: trimmed) != nil else {
            throw BotBrowserError.invalid("A valid URL is required.")
        }
        let target = BotBrowserTarget(url: trimmed, title: title ?? "")
        try store.persistTarget(target, botID: callerBotID)
        return target
    }

    public func open(url: String, title: String?) throws -> BotBrowserTarget {
        try BotBrowserHost.requestOpen(store: store, botID: callerBotID, url: url, title: title)
    }

    public func current() throws -> BotBrowserTarget? {
        try store.loadTarget(botID: callerBotID)
    }

    public func performHostAction(
        kind: String,
        action: String,
        ref: String,
        text: String,
        url: String = "",
        title: String = "",
        timeoutMS: Double
    ) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(max(0.2, timeoutMS / 1000))
        let pending = BotBrowserPendingAction(
            id: UUID().uuidString.lowercased(),
            botID: callerBotID.value.uuidString.lowercased(),
            kind: kind,
            action: action,
            ref: ref,
            text: text,
            url: url,
            title: title,
            threadID: callerThreadID,
            deadline: deadline
        )
        // Wake on the app's answer file instead of sampling the mailbox every
        // 30 ms; the fallback stays bounded so a missed event cannot stall.
        try? FileManager.default.createDirectory(at: store.actionResultsDirectory, withIntermediateDirectories: true)
        let watcher = DirectoryChangeWatcher(directory: store.actionResultsDirectory)
        defer { watcher?.cancel() }
        try BotBrowserHost.requestAction(store: store, action: pending)
        var fallbackInterval: TimeInterval = 0.02
        while Date() < deadline {
            if let result = try store.takeActionResult(id: pending.id) {
                if !result.error.isEmpty {
                    throw BotBrowserError.invalid(result.error)
                }
                if let data = result.payload.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    return object
                }
                return ["payload": result.payload]
            }
            let wait = min(deadline.timeIntervalSinceNow, fallbackInterval)
            if wait <= 0 { break }
            if let watcher {
                _ = watcher.wait(timeout: wait)
            } else {
                Thread.sleep(forTimeInterval: wait)
            }
            fallbackInterval = min(fallbackInterval * 2, 0.25)
        }
        // Withdraw the caller's own entry so the app never performs it after this
        // error. If the lock or the app already took it, the drain's deadline check stops it.
        try? store.removePendingAction(id: pending.id)
        throw BotBrowserError.invalid("Bot browser is not available. Keep the MacCode app running and try again.")
    }

    public func waitLogin(page: BotBrowserPageState? = nil) throws -> BotBrowserLoginWait.Result {
        let target = try store.loadTarget(botID: callerBotID)
        let url = target?.url ?? page?.url ?? ""
        let observed = try page ?? store.loadPageState(botID: callerBotID) ?? BotBrowserPageState(url: url)
        return BotBrowserLoginWait.evaluate(url: url, page: observed)
    }

    public func call(name: String, arguments: [String: Any] = [:]) throws -> [String: Any] {
        try assertOwn(Self.parseOptionalBotID(arguments["bot_id"]))
        switch name {
        case BotBrowserCatalog.open:
            // Tools and compile say website / last website. Schema key stays url.
            // set_settings leftover last_website already rejects and points
            // here, so first-chat retried last_website on open. Accept that
            // advertised name on the existing persist path.
            guard let url = Self.firstString(arguments, keys: ["url", "website", "last_website"]) else {
                throw BotBrowserError.invalid("url is required.")
            }
            // Persist first so bot_browser_get stays truthful, then drive the
            // app-owned Playwright child through the host mailbox. A refused
            // route or missing Node.js surfaces to the bot verbatim (fail
            // loud) instead of the old fire-and-forget enqueue.
            let target = try persistNavigation(url: url, title: arguments["title"] as? String)
            let payload = try performHostAction(
                kind: BotBrowserCatalog.open,
                action: "",
                ref: "",
                text: "",
                url: target.url,
                title: target.title,
                timeoutMS: 70_000
            )
            return [
                "url": payload["url"] as? String ?? target.url,
                "title": payload["title"] as? String ?? target.title,
            ]
        case BotBrowserCatalog.get:
            let target = try current()
            let data = try store.readWebsiteData(botID: callerBotID)
            return [
                "url": target?.url ?? "",
                "title": target?.title ?? "",
                "website_data_keys": Array(data.keys).sorted(),
            ]
        case BotBrowserCatalog.waitLogin:
            // One host call opens the login ManualAction; the run must end, not poll.
            _ = try performHostAction(
                kind: BotBrowserCatalog.stateKind,
                action: BotBrowserCatalog.waitLoginAction,
                ref: "",
                text: "",
                timeoutMS: 10_000
            )
            return [
                "status": "paused",
                "message": ManualActionRequest.pauseReply,
            ]
        case BotBrowserCatalog.snapshot:
            return try performHostAction(
                kind: BotBrowserCatalog.snapshot,
                action: "",
                ref: "",
                text: "",
                timeoutMS: 15_000
            )
        case BotBrowserCatalog.act:
            let action = (arguments["action"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            let allowed = Set(["click", "type", "fill", "scroll"])
            guard allowed.contains(action) else {
                throw BotBrowserError.invalid("action must be click, type, fill, or scroll.")
            }
            guard let ref = (arguments["ref"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !ref.isEmpty else {
                throw BotBrowserError.invalid("ref is required.")
            }
            // Clicks can trigger full navigations — allow 15s, not 8s.
            return try performHostAction(
                kind: BotBrowserCatalog.act,
                action: action,
                ref: ref,
                text: arguments["text"] as? String ?? "",
                timeoutMS: 15_000
            )
        default:
            throw BotBrowserError.invalid("unknown tool: \(name)")
        }
    }

    static func parseOptionalBotID(_ value: Any?) -> BotID? {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let uuid = UUID(uuidString: raw) else { return nil }
        return BotID(uuid)
    }

    static func firstString(_ arguments: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = arguments[key] as? String { return value }
        }
        return nil
    }
}
