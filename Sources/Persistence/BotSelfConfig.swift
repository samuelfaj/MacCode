import Foundation
import CoreModel

public enum BotSelfConfigError: Error, Equatable, CustomStringConvertible {
    case callerMissing
    case crossBot
    case notFound
    case invalid(String)

    public var description: String {
        switch self {
        case .callerMissing:
            return "Bot self-config requires RC_REMOTE_CODE_BOT_ID on the calling run."
        case .crossBot:
            return "A bot can only read or change its own settings."
        case .notFound:
            return "Calling bot was not found."
        case .invalid(let message):
            return message
        }
    }
}

/// Live catalog. Handshake and dispatch must use these names.
public enum BotSelfConfigCatalog: Sendable {
    public static let serverName = "remotecode-bot-self-config"
    public static let cliArgument = "bot-self-config"
    public static let callerEnvironmentKey = "RC_REMOTE_CODE_BOT_ID"

    public static let getSettings = "bot_get_settings"
    public static let setSettings = "bot_set_settings"
    public static let listSecrets = "bot_list_secrets"
    public static let saveSecret = "bot_save_secret"
    public static let deleteSecret = "bot_delete_secret"
    public static let writeHomeFile = "bot_write_home_file"
    public static let putMemory = "bot_put_memory"
    public static let forgetMemory = "bot_forget_memory"
    public static let correctMemory = "bot_correct_memory"
    public static let setSkill = "bot_set_skill"
    public static let removeSkill = "bot_remove_skill"
    public static let saveRoutine = "bot_save_routine"
    public static let setRoutineEnabled = "bot_set_routine_enabled"
    public static let skillView = "bot_skill_view"
    public static let recall = "bot_recall"
    public static let askUser = "bot_ask_user"
    public static let listPeers = BotPeerDelegation.listTool
    public static let askPeer = BotPeerDelegation.askTool
    public static let peerStatus = BotPeerDelegation.statusTool
    public static let cancelPeer = BotPeerDelegation.cancelTool
    public static let providerRoutingHonesty =
        "Provider and model are selected by the user on the calling thread; they are not Bot settings."

    public static var toolNames: [String] {
        [
            getSettings, setSettings, listSecrets, saveSecret, deleteSecret, writeHomeFile,
            removeSkill, saveRoutine, setRoutineEnabled,
            skillView, recall, askUser, listPeers, askPeer, peerStatus, cancelPeer,
        ]
    }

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
        case getSettings:
            return "Read this bot's live identity, soul, desktop, notifications, memory, skills, and routines."
        case setSettings:
            return "Publish this bot's own name, Role, Instructions, description, notifications, or avatar. Same path as Studio Save. \(providerRoutingHonesty) \(BotBrainCompiler.handleCreateOnlyHonesty) \(BotBrainCompiler.workspaceHostAssignedHonesty) \(BotBrainCompiler.approvalsHonesty) \(BotPermission.honestyLabel) \(BotDesktopKind.logicalExecutionSpaceHonestyLabel) \(BotBrainCompiler.testRunHonesty) \(BotBrainCompiler.memoryHonesty) \(BotBrainCompiler.forgetHonesty) \(BotBrainCompiler.correctHonesty) \(BotBrainCompiler.skillsHonesty) \(BotBrainCompiler.removeHonesty) \(BotBrainCompiler.routinesHonesty) \(BotBrainCompiler.instructionHonesty) \(BotBrainCompiler.whenHonesty) \(BotBrainCompiler.activeHonesty) \(BotBrainCompiler.websiteHonesty) \(BotBrainCompiler.userRequestHonesty)"
        case listSecrets:
            return "List this bot's saved secret names only. Bot runs may omit bot_id for their own Bot; Agent App runs must pass the id of a Bot created in this run or a consulted Bot (or omit it only when exactly one Bot was consulted). Secret values are never returned."
        case saveSecret:
            return "Save or update one secret in this bot's protected storage only when the user explicitly instructed it. Bot runs may omit bot_id for their own Bot; Agent App runs must pass the id of a Bot created in this run or a consulted Bot (or omit it only when exactly one Bot was consulted). Pass user_confirmed=true. The value is write-only and is never returned."
        case deleteSecret:
            return "Delete one secret from this bot's protected storage only when the user explicitly instructed it. Bot runs may omit bot_id for their own Bot; Agent App runs must pass the id of a Bot created in this run or a consulted Bot (or omit it only when exactly one Bot was consulted). Pass user_confirmed=true."
        case writeHomeFile:
            return "Write MEMORY.md, USER.md, SOUL.md, memory/YYYY-MM-DD.md, or skills/<slug>/SKILL.md in this bot's Files. Edit the file to remember, forget, correct, add a skill, or update Instructions."
        case removeSkill:
            return "Delete skills/<slug>/SKILL.md. Same path as Files."
        case saveRoutine:
            return "Create or update a routine's name, instruction, or when. Same path as Studio Save routine."
        case setRoutineEnabled:
            return "Set a routine Active or Off. Same path as Studio Active."
        case skillView:
            return "Read skills/<slug>/SKILL.md for this bot."
        case recall:
            return "Search admitted Bot memory and the calling linked conversation. If global memory is unavailable, scope both searches only the conversation and reports the omission; scope memory returns an error. All search terms must match, in any order; exact phrases rank first. Returns at most 12 excerpts with source ids, digests, and match kind. A truncated result reports omitted sources; excerpts are context, not verified current facts."
        case askUser:
            return "Ask the user a question and end the turn. Do not wait inside this tool."
        case listPeers:
            return "List the live RemoteCode Bots available for AI-authored delegation, including each exact handle and id."
        case peerStatus:
            return "Observe a durable Bot activity owned by this conversation. Set wait to true to wait for its verified result; do not submit a duplicate when a connection is interrupted."
        case cancelPeer:
            return "Cancel exactly one Bot activity owned by this conversation and its descendants. Cancellation does not undo effects already performed."
        case askPeer:
            return "Ask one RemoteCode Bot a focused prompt written by you after interpreting the user's complete request. The `prompt` is sent literally; RemoteCode does not extract, truncate, translate, or otherwise infer it from the user message. Omit `consultation_id` for a clean independent review; pass only the opaque id returned by a successful prior call or bot_list_peers in this same conversation and for this same Bot to continue that conversation with a new peer run. Calls are repeatable: for multi-Bot comparison, debate, mediation, or consensus, use `consult` as often as needed, authoring each new prompt yourself based on real replies and including only the prior-reply context relevant to the next Bot. The primary AI mediates and produces the final synthesis; the host enforces bounded work, cycles, and shared resource admission. `reply_only` is terminal and is valid only when no comparison, follow-up, mediation, or synthesis remains and the whole user turn belongs to that Bot."
        default:
            return name
        }
    }

    public static func schema(for name: String) -> [String: Any] {
        let botID: [String: Any] = ["bot_id": [
            "type": "string",
            "description": "Omit for a Bot's own settings. After bot_ask_peer, pass the returned Bot id to target that consulted Bot; Agent App runs may omit it when exactly one Bot was consulted.",
        ]]
        let secretBotID: [String: Any] = ["bot_id": [
            "type": "string",
            "description": "Omit for a Bot's own secret tools. Agent App runs must pass the id of a Bot created in this run or a consulted Bot; omission is allowed only when exactly one Bot was consulted.",
        ]]
        switch name {
        case getSettings:
            return ["type": "object", "properties": botID]
        case setSettings:
            return [
                "type": "object",
                "properties": botID.merging([
                    "name": ["type": "string"],
                    "title": ["type": "string", "description": "Role / job. Same field as Studio Role."],
                    "description": ["type": "string"],
                    "soul": ["type": "string", "description": "Instructions. Same field as Studio Instructions."],
                    "notifications_enabled": ["type": "boolean", "description": "Notifications On/Off."],
                    "avatar_symbol": ["type": "string", "description": "Avatar. Same field as Studio Avatar."],
                ]) { _, new in new },
            ]
        case listSecrets:
            return ["type": "object", "properties": secretBotID]
        case saveSecret:
            return [
                "type": "object",
                "properties": secretBotID.merging([
                    "name": [
                        "type": "string",
                        "description": "Environment-variable name for this bot's runtime.",
                    ],
                    "value": [
                        "type": "string",
                        "description": "Secret value. Never repeat or include it in a reply.",
                    ],
                    "user_confirmed": [
                        "type": "boolean",
                        "description": "Must be true only when the user explicitly instructed this save or update.",
                    ],
                ]) { _, new in new },
                "required": ["name", "value", "user_confirmed"],
            ]
        case deleteSecret:
            return [
                "type": "object",
                "properties": secretBotID.merging([
                    "name": [
                        "type": "string",
                        "description": "Environment-variable name to delete.",
                    ],
                    "user_confirmed": [
                        "type": "boolean",
                        "description": "Must be true only when the user explicitly instructed this deletion.",
                    ],
                ]) { _, new in new },
                "required": ["name", "user_confirmed"],
            ]
        case writeHomeFile:
            return [
                "type": "object",
                "properties": botID.merging([
                    "path": [
                        "type": "string",
                        "description": "MEMORY.md, USER.md, SOUL.md, memory/YYYY-MM-DD.md, or skills/<slug>/SKILL.md. Same files as Studio Files.",
                    ],
                    "contents": [
                        "type": "string",
                        "description": "Full file body. Edit in place to remember, forget, correct, or add a skill.",
                    ],
                ]) { _, new in new },
                "required": ["path", "contents"],
            ]
        case removeSkill:
            return [
                "type": "object",
                "properties": botID.merging([
                    "skill_id": ["type": "string", "description": "Slug for skills/<slug>/SKILL.md."],
                ]) { _, new in new },
                "required": ["skill_id"],
            ]
        case saveRoutine:
            return [
                "type": "object",
                "properties": botID.merging([
                    "name": ["type": "string"],
                    "prompt": ["type": "string", "description": "Instruction. Same field as Studio Instruction."],
                    "schedule_note": ["type": "string", "description": "When. Same field as Studio When."],
                    "routine_id": ["type": "string"],
                ]) { _, new in new },
                "required": ["name", "prompt"],
            ]
        case setRoutineEnabled:
            return [
                "type": "object",
                "properties": botID.merging([
                    "routine_id": ["type": "string"],
                    "enabled": ["type": "boolean", "description": "Active. Same field as Studio Active."],
                ]) { _, new in new },
                "required": ["routine_id", "enabled"],
            ]
        case skillView:
            return [
                "type": "object",
                "properties": botID.merging([
                    "skill_id": ["type": "string", "description": "Slug for skills/<slug>/SKILL.md."],
                ]) { _, new in new },
                "required": ["skill_id"],
            ]
        case recall:
            return [
                "type": "object",
                "properties": botID.merging([
                    "query": ["type": "string"],
                    "scope": ["type": "string", "description": "memory, conversations, or both."],
                ]) { _, new in new },
                "required": ["query"],
            ]
        case askUser:
            return [
                "type": "object",
                "properties": botID.merging([
                    "question": ["type": "string"],
                ]) { _, new in new },
                "required": ["question"],
            ]
        case listPeers:
            return ["type": "object", "properties": [String: Any]()]
        case askPeer:
            return [
                "type": "object",
                "properties": [
                    "handle": [
                        "type": "string",
                        "description": "Exact Bot handle, with or without the leading @.",
                    ],
                    "prompt": [
                        "type": "string",
                        "description": "A new focused prompt authored by the primary AI. Only this text is sent to the Bot.",
                    ],
                    "reply_mode": [
                        "type": "string",
                        "enum": ["consult", "reply_only"],
                        "description": "consult to keep working with the reply; reply_only when the Bot reply itself is the complete user-facing answer.",
                    ],
                    "wait": ["type": "boolean", "description": "Default true. False admits durable work and returns immediately; requires consult. Observe using bot_peer_status."],
                    "operation_id": ["type": "string", "description": "Stable id for this submission; reuse only when retrying the identical operation."],
                    "consultation_id": [
                        "type": "string",
                        "format": "uuid",
                        "description": "Optional opaque id returned by a successful bot_ask_peer call. Omit for a clean independent review; pass it only to continue that exact Bot conversation under current authorization.",
                    ],
                ],
                "required": ["handle", "prompt", "reply_mode"],
                "additionalProperties": false,
            ]
        case peerStatus, cancelPeer:
            return ["type": "object", "properties": [
                "activity_id": ["type": "string", "format": "uuid"],
                "wait": ["type": "boolean", "description": "Wait for the activity to reach a terminal state. Default false."],
            ], "required": ["activity_id"], "additionalProperties": false]
        default:
            return ["type": "object", "properties": [String: Any]()]
        }
    }
}

public struct BotSelfConfigSnapshot: Codable, Equatable, Sendable {
    public var id: String
    public var handle: String
    public var name: String
    public var title: String
    public var description: String
    public var avatarSymbol: String
    public var soul: String
    public var permissionMode: String
    public var desktopKind: String
    public var notificationsEnabled: Bool
    public var memory: [Item]
    public var memoryAvailable: Bool?
    public var memoryUnavailableReason: String?
    public var skills: [Skill]
    public var routines: [Routine]

    // Tools require notifications_enabled. Snapshot used Swift camelCase, so
    // same-turn notify/account persist invented a hop.
    enum CodingKeys: String, CodingKey {
        case id
        case handle
        case name
        case title
        case description
        case avatarSymbol = "avatar_symbol"
        case soul
        case permissionMode
        case desktopKind
        case notificationsEnabled = "notifications_enabled"
        case memory
        case memoryAvailable = "memory_available"
        case memoryUnavailableReason = "memory_unavailable_reason"
        case skills
        case routines
    }

    public struct Item: Codable, Equatable, Sendable {
        public var id: String
        public var content: String

        // Tools require memory_id. Snapshot used to say id, which collided
        // with the bot id, so same-turn forget invented a hop.
        enum CodingKeys: String, CodingKey {
            case id = "path"
            case content
        }
    }

    public struct Skill: Codable, Equatable, Sendable {
        public var skillID: String
        public var enabled: Bool

        enum CodingKeys: String, CodingKey {
            case skillID = "skill_id"
            case enabled
        }
    }

    public struct Routine: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var prompt: String
        public var scheduleNote: String
        public var enabled: Bool

        enum CodingKeys: String, CodingKey {
            case id = "routine_id"
            case name
            case prompt
            case scheduleNote = "schedule_note"
            case enabled
        }
    }
}

public struct BotSelfConfigPatch: Equatable, Sendable {
    public var name: String?
    public var title: String?
    public var description: String?
    public var avatarSymbol: String?
    public var soul: String?
    public var permissionMode: AgentPermissionMode?
    public var desktopKind: BotDesktopKind?
    public var notificationsEnabled: Bool?

    public init(
        name: String? = nil,
        title: String? = nil,
        description: String? = nil,
        avatarSymbol: String? = nil,
        soul: String? = nil,
        permissionMode: AgentPermissionMode? = nil,
        desktopKind: BotDesktopKind? = nil,
        notificationsEnabled: Bool? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.avatarSymbol = avatarSymbol
        self.soul = soul
        self.permissionMode = permissionMode
        self.desktopKind = desktopKind
        self.notificationsEnabled = notificationsEnabled
    }

    public var isEmpty: Bool {
        name == nil && title == nil && description == nil && avatarSymbol == nil && soul == nil
            && permissionMode == nil && desktopKind == nil && notificationsEnabled == nil
    }
}

/// Same persist path Studio uses. Bound to one calling bot.
public struct BotSelfConfigService: Sendable {
    // PERF: share JSON codec
    private static let sharedEncoder: JSONEncoder = {
        let e = JSONEncoder()
        return e
    }()
    private static let sortedEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private static let codecLock = NSLock()
    private static func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        Self.codecLock.lock()
        defer { Self.codecLock.unlock() }
        return try Self.sharedEncoder.encode(value)
    }
    private static func encodeSortedJSON<T: Encodable>(_ value: T) throws -> Data {
        Self.codecLock.lock()
        defer { Self.codecLock.unlock() }
        return try Self.sortedEncoder.encode(value)
    }

    public let callerBotID: BotID
    public let callerThreadID: AgentThreadID?
    public let callerRunID: AgentRunID?
    public let store: BotStore
    public let secretStore: any BotSecretStore
    public let appSupportDirectory: URL

    public init(
        callerBotID: BotID,
        callerThreadID: AgentThreadID? = nil,
        callerRunID: AgentRunID? = nil,
        store: BotStore,
        secretStore: any BotSecretStore = BotKeychainSecretStore(),
        appSupportDirectory: URL? = nil
    ) {
        self.callerBotID = callerBotID
        self.callerThreadID = callerThreadID
        self.callerRunID = callerRunID
        self.store = store
        self.secretStore = secretStore
        self.appSupportDirectory = appSupportDirectory ?? Self.resolvedAppSupportDirectory(botID: callerBotID)
    }

    public static func make(
        environment: [String: String],
        store: BotStore,
        secretStore: any BotSecretStore = BotKeychainSecretStore()
    ) throws -> BotSelfConfigService {
        guard let caller = callerID(from: environment) else {
            throw BotSelfConfigError.callerMissing
        }
        let override = environment["RC_REMOTE_CODE_APP_SUPPORT_DIRECTORY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let directory = override.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        let threadUUID = try contextUUID(
            environment[BotPeerDelegation.threadEnvironmentKey],
            key: BotPeerDelegation.threadEnvironmentKey
        )
        let runUUID = try contextUUID(
            environment[BotPeerDelegation.runEnvironmentKey],
            key: BotPeerDelegation.runEnvironmentKey
        )
        guard (threadUUID == nil) == (runUUID == nil) else {
            throw BotSelfConfigError.invalid("Bot self-config requires matching thread and run context.")
        }
        return BotSelfConfigService(
            callerBotID: caller,
            callerThreadID: threadUUID.map(AgentThreadID.init),
            callerRunID: runUUID.map(AgentRunID.init),
            store: store,
            secretStore: secretStore,
            appSupportDirectory: directory
        )
    }

    private static func contextUUID(_ raw: String?, key: String) throws -> UUID? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uuid = UUID(uuidString: trimmed) else {
            throw BotSelfConfigError.invalid("Bot self-config received invalid \(key).")
        }
        return uuid
    }

    static func resolvedAppSupportDirectory(botID: BotID) -> URL {
        let env = ProcessInfo.processInfo.environment["RC_REMOTE_CODE_APP_SUPPORT_DIRECTORY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let env, !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("rc-bot-self-config-\(botID.value.uuidString.lowercased())", isDirectory: true)
    }

    public static func callerID(from environment: [String: String]) -> BotID? {
        guard let raw = environment[BotSelfConfigCatalog.callerEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let uuid = UUID(uuidString: raw) else { return nil }
        return BotID(uuid)
    }

    public static func openStore(environment: [String: String]) throws -> BotStore {
        let override = environment["RC_REMOTE_CODE_APP_SUPPORT_DIRECTORY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let override, !override.isEmpty else {
            throw BotSelfConfigError.invalid("Bot self-config requires RC_REMOTE_CODE_APP_SUPPORT_DIRECTORY.")
        }
        let dbPath = URL(fileURLWithPath: override, isDirectory: true)
            .appendingPathComponent("remotecode.sqlite")
            .path
        let db = try SQLiteDB(path: dbPath)
        try Schema.migrate(db)
        return BotStore(db: db)
    }

    public func assertOwn(_ requested: BotID?) throws {
        if let requested, requested != callerBotID {
            throw BotSelfConfigError.crossBot
        }
    }

    public func snapshot() throws -> BotSelfConfigSnapshot {
        guard let bot = try store.get(id: callerBotID), bot.deletedAt == nil else {
            throw BotSelfConfigError.notFound
        }
        let revision = try bot.currentRevisionID.flatMap { try store.getRevision(id: $0) }
        let memoryReason = try store.globalMemoryUnavailableReason(
            botID: callerBotID, threadID: callerThreadID, runID: callerRunID
        )
        let memory = memoryReason == nil ? ((try? botHome(for: bot).readBootstrapMemory()) ?? []) : []
        let skills = (try? botHome(for: bot).listOwnedSkills()) ?? []
        let routines = try store.listRoutines(botID: callerBotID)
        _ = try store.globalMemoryUnavailableReason(botID: callerBotID, threadID: callerThreadID, runID: callerRunID)
        return BotSelfConfigSnapshot(
            id: bot.id.value.uuidString.lowercased(),
            handle: bot.handle,
            name: bot.name,
            title: bot.title,
            description: bot.description,
            avatarSymbol: bot.avatarSymbol,
            soul: revision?.soul ?? "",
            permissionMode: BotPermission.advertisedOrSupervised(revision?.permissionMode ?? .supervised).rawValue,
            desktopKind: (revision?.desktopKind ?? .logicalExecutionSpace).advertisedOrLogical.rawValue,
            notificationsEnabled: bot.notificationsEnabled,
            memory: memory.map { .init(id: $0.path, content: $0.body) },
            memoryAvailable: memoryReason == nil,
            memoryUnavailableReason: memoryReason,
            skills: skills.map { .init(skillID: $0.slug, enabled: true) },
            routines: routines.map {
                .init(
                    id: $0.definition.id.value.uuidString.lowercased(),
                    name: $0.definition.name,
                    prompt: $0.definition.prompt,
                    scheduleNote: $0.definition.scheduleNote,
                    enabled: $0.activation.isEnabled
                )
            }
        )
    }

    @discardableResult
    public func apply(_ patch: BotSelfConfigPatch) throws -> BotSelfConfigSnapshot {
        guard let bot = try store.get(id: callerBotID), bot.deletedAt == nil else {
            throw BotSelfConfigError.notFound
        }
        guard let currentID = bot.currentRevisionID,
              let current = try store.getRevision(id: currentID) else {
            throw BotSelfConfigError.invalid("Bot has no published revision.")
        }
        let name = patch.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? current.name
        guard !name.isEmpty else { throw BotSelfConfigError.invalid("Name is required.") }
        let desktop = (patch.desktopKind ?? current.desktopKind).advertisedOrLogical
        let permission = BotPermission.advertisedOrSupervised(
            patch.permissionMode ?? current.permissionMode
        )
        let draft = BotRevisionDraft(
            name: name,
            title: patch.title ?? current.title,
            description: patch.description ?? current.description,
            soul: patch.soul ?? current.soul,
            permissionMode: permission,
            desktopKind: desktop
        )
        _ = try store.publish(
            botID: callerBotID,
            expectedCurrentRevisionID: currentID,
            draft: draft,
            avatarSymbol: patch.avatarSymbol,
            notificationsEnabled: patch.notificationsEnabled
        )
        return try snapshot()
    }

    public func writeHomeFile(path: String, contents: String) throws -> BotSelfConfigSnapshot {
        guard let bot = try store.get(id: callerBotID), bot.deletedAt == nil else {
            throw BotSelfConfigError.notFound
        }
        guard BotHome.isWritableHomePath(path) else {
            throw BotSelfConfigError.invalid(
                BotHome.isWritableSkillPath(path) || path.hasPrefix("\(BotHome.skillsDirectoryName)/")
                    ? BotBrainCompiler.skillsHonesty
                    : BotBrainCompiler.memoryHonesty
            )
        }
        let memoryReason = try store.globalMemoryUnavailableReason(
            botID: callerBotID, threadID: callerThreadID, runID: callerRunID
        )
        if BotHome.isWritableMemoryPath(path), let memoryReason {
            throw BotSelfConfigError.invalid(memoryReason)
        }
        let home = botHome(for: bot)
        try home.ensure(
            name: bot.name,
            handle: bot.handle,
            title: bot.title,
            description: bot.description,
            soul: "",
            initializeMemory: memoryReason == nil
        )
        try home.writeFile(relativePath: path, contents: contents)
        if BotHome.isWritableHomePath(path),
           path.trimmingCharacters(in: .whitespacesAndNewlines) == BotHome.soulName {
            return try apply(BotSelfConfigPatch(soul: contents))
        }
        return try snapshot()
    }

    public func viewSkill(skillID: String) throws -> [String: Any] {
        guard let bot = try store.get(id: callerBotID), bot.deletedAt == nil else {
            throw BotSelfConfigError.notFound
        }
        guard let slug = BotHome.normalizeSkillSlug(skillID) else {
            throw BotSelfConfigError.invalid("Skill id must be a catalog-style slug, not a path.")
        }
        let home = botHome(for: bot)
        let path = "\(BotHome.skillsDirectoryName)/\(slug)/SKILL.md"
        let body = try home.readFile(relativePath: path)
        return [
            "skill_id": slug,
            "path": path,
            "body": body,
            "digest": RemoteCodeHostCatalog.bodyDigest(body),
        ]
    }

    public func createSkill(skillID: String, body: String?) throws -> [String: Any] {
        guard let bot = try store.get(id: callerBotID), bot.deletedAt == nil else {
            throw BotSelfConfigError.notFound
        }
        guard let slug = BotHome.normalizeSkillSlug(skillID) else {
            throw BotSelfConfigError.invalid("Skill id must be a catalog-style slug, not a path.")
        }
        let memoryReason = try store.globalMemoryUnavailableReason(
            botID: callerBotID, threadID: callerThreadID, runID: callerRunID
        )
        let home = botHome(for: bot)
        try home.ensure(
            name: bot.name,
            handle: bot.handle,
            title: bot.title,
            description: bot.description,
            soul: "",
            initializeMemory: memoryReason == nil
        )
        let path = try home.createOwnedSkill(slug: slug)
        if let body {
            try home.writeFile(relativePath: path, contents: body)
        }
        let written = try home.readFile(relativePath: path)
        return [
            "skill_id": slug,
            "path": path,
            "body": written,
            "digest": RemoteCodeHostCatalog.bodyDigest(written),
        ]
    }

    public func recall(query: String, scope: String) throws -> [String: Any] {
        guard let bot = try store.get(id: callerBotID), bot.deletedAt == nil else {
            throw BotSelfConfigError.notFound
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { throw BotSelfConfigError.invalid("query is required.") }
        let terms = Self.recallTerms(needle)
        guard needle.count <= 512, terms.count <= 16 else {
            throw BotSelfConfigError.invalid("Use at most 16 search terms and 512 characters.")
        }
        let wanted = scope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["", "both", "memory", "conversations"].contains(wanted) else {
            throw BotSelfConfigError.invalid("scope must be memory, conversations, or both.")
        }
        let includeMemory = wanted.isEmpty || wanted == "both" || wanted == "memory"
        let includeConversations = wanted.isEmpty || wanted == "both" || wanted == "conversations"
        let memoryReason = try store.globalMemoryUnavailableReason(
            botID: callerBotID, threadID: callerThreadID, runID: callerRunID
        )
        if wanted == "memory", let memoryReason { throw BotSelfConfigError.invalid(memoryReason) }
        let limit = 12
        var hits: [[String: String]] = []
        var omittedMemoryFiles = 0
        if includeMemory, memoryReason == nil {
            let home = botHome(for: bot)
            let memory = try home.readRecallMemory()
            omittedMemoryFiles = memory.omittedCount
            for file in memory.files where terms.allSatisfy({ file.body.localizedCaseInsensitiveContains($0) }) {
                let modified = try home.resolvedURL(file.path)
                    .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                hits.append([
                    "source": file.path,
                    "source_kind": "memory",
                    "bot_id": callerBotID.value.uuidString.lowercased(),
                    "snippet": Self.snippet(in: file.body, matching: needle),
                    "digest": RemoteCodeHostCatalog.bodyDigest(file.body),
                    "match_kind": file.body.localizedCaseInsensitiveContains(needle) ? "exact_phrase" : "all_terms",
                    "modified_at": modified?.ISO8601Format() ?? "",
                ])
            }
        }
        if includeConversations {
            hits.append(contentsOf: try store.searchLinkedMessages(
                botID: callerBotID, query: needle, limit: limit + 1, threadID: callerThreadID
            ))
        }
        hits.sort {
            let lhsExact = $0["match_kind"] == "exact_phrase"
            let rhsExact = $1["match_kind"] == "exact_phrase"
            if lhsExact != rhsExact { return lhsExact }
            let lhsDate = $0["modified_at"] ?? $0["created_at"] ?? ""
            let rhsDate = $1["modified_at"] ?? $1["created_at"] ?? ""
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return ($0["message_id"] ?? $0["source"] ?? "") < ($1["message_id"] ?? $1["source"] ?? "")
        }
        _ = try store.globalMemoryUnavailableReason(botID: callerBotID, threadID: callerThreadID, runID: callerRunID)
        var result: [String: Any] = [
            "query": needle,
            "scope": includeMemory && includeConversations ? "both" : (includeMemory ? "memory" : "conversations"),
            "hits": Array(hits.prefix(limit)),
            "truncated": omittedMemoryFiles > 0 || hits.count > limit || (includeMemory && memoryReason != nil),
            "omitted_memory_files": omittedMemoryFiles,
            "memory_available": memoryReason == nil,
            "max_hits": limit,
            "memory_file_limit": BotHome.recallMemoryFileLimit,
            "memory_byte_limit": BotHome.recallMemoryByteLimit,
        ]
        if let memoryReason {
            result["memory_unavailable_reason"] = memoryReason
            if includeMemory { result["omitted_memory_files"] = NSNull() }
        }
        return result
    }

    public func askUser(question: String) throws -> [String: Any] {
        guard let bot = try store.get(id: callerBotID), bot.deletedAt == nil else {
            throw BotSelfConfigError.notFound
        }
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw BotSelfConfigError.invalid("question is required.") }
        let conversation: BotConversation?
        if let callerThreadID {
            // A side chat is read where it is open; the Bot's conversation must not ask for attention.
            guard try store.sideParentThreadID(callerThreadID) == nil else {
                throw BotSelfConfigError.invalid("This is a side chat. Ask the question in your reply.")
            }
            guard let linked = try store.conversationLinked(to: callerThreadID) else {
                throw BotSelfConfigError.notFound
            }
            guard linked.botID == callerBotID else { throw BotSelfConfigError.crossBot }
            conversation = linked
        } else {
            conversation = try store.listConversations(botID: callerBotID).first
        }
        let item = BotAttentionItem(
            botID: callerBotID,
            conversationID: conversation?.id,
            kind: .question,
            title: "Reply to Bot",
            detail: text
        )
        try store.upsertAttention(item)
        if var next = conversation {
            next.attentionState = .needsAttention
            next.unread = true
            next.updatedAt = Date()
            try store.upsertConversation(next)
        }
        var result: [String: Any] = [
            "asked": true,
            "question": text,
            "attention_id": item.id.value.uuidString.lowercased(),
            "next": "End this turn. The user will answer in the next message.",
        ]
        if let callerThreadID, let callerRunID {
            result["thread_id"] = callerThreadID.value.uuidString.lowercased()
            result["run_id"] = callerRunID.value.uuidString.lowercased()
        }
        return result
    }

    public func invoke(name: String, arguments: [String: Any] = [:]) throws -> [String: Any] {
        try assertOwn(Self.parseOptionalBotID(arguments["bot_id"]))
        switch name {
        case BotSelfConfigCatalog.skillView:
            guard let skillID = arguments["skill_id"] as? String else {
                throw BotSelfConfigError.invalid("skill_id is required.")
            }
            return try viewSkill(skillID: skillID)
        case BotSelfConfigCatalog.recall:
            guard let query = arguments["query"] as? String else {
                throw BotSelfConfigError.invalid("query is required.")
            }
            return try recall(query: query, scope: arguments["scope"] as? String ?? "both")
        case BotSelfConfigCatalog.askUser:
            guard let question = arguments["question"] as? String else {
                throw BotSelfConfigError.invalid("question is required.")
            }
            return try askUser(question: question)
        case BotSelfConfigCatalog.listSecrets,
             BotSelfConfigCatalog.saveSecret,
             BotSelfConfigCatalog.deleteSecret:
            guard let bot = try store.get(id: callerBotID), bot.deletedAt == nil else {
                throw BotSelfConfigError.notFound
            }
            return try BotSecretService(
                callerBotID: bot.id,
                store: secretStore
            ).invoke(name: name, arguments: arguments)
        default:
            let snapshot = try call(name: name, arguments: arguments)
            return try Self.snapshotObject(snapshot)
        }
    }

    static func snapshotObject(_ snapshot: BotSelfConfigSnapshot) throws -> [String: Any] {
        let data = try Self.encodeJSON(snapshot)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BotSelfConfigError.invalid("Could not encode settings.")
        }
        return object
    }

    static func recallTerms(_ query: String) -> [String] {
        var seen = Set<String>()
        return query.split(whereSeparator: \.isWhitespace).map(String.init)
            .filter { seen.insert($0.lowercased()).inserted }
    }

    static func snippet(in body: String, matching needle: String, radius: Int = 320) -> String {
        let match = body.range(of: needle, options: .caseInsensitive)
            ?? recallTerms(needle).compactMap { body.range(of: $0, options: .caseInsensitive) }
                .min { $0.lowerBound < $1.lowerBound }
        let start = match.flatMap {
            body.index($0.lowerBound, offsetBy: -radius / 2, limitedBy: body.startIndex)
        } ?? body.startIndex
        let end = body.index(start, offsetBy: radius, limitedBy: body.endIndex) ?? body.endIndex
        return (start > body.startIndex ? "…" : "") + String(body[start..<end]) + (end < body.endIndex ? "…" : "")
    }

    func botHome(for bot: BotDefinition) -> BotHome {
        BotHome(appSupportDirectory: appSupportDirectory, bot: bot)
    }

    public func removeSkill(skillID: String) throws -> BotSelfConfigSnapshot {
        guard let bot = try store.get(id: callerBotID), bot.deletedAt == nil else {
            throw BotSelfConfigError.notFound
        }
        let trimmed = skillID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BotHome.normalizeSkillSlug(trimmed) == trimmed else {
            throw BotStoreError.invalidRow("skill id must be a catalog id, not a path")
        }
        do {
            try botHome(for: bot).removeOwnedSkill(slug: trimmed)
        } catch {
            throw BotSelfConfigError.notFound
        }
        return try snapshot()
    }

    public func saveRoutine(name: String, prompt: String, scheduleNote: String, id: BotRoutineID?) throws -> BotSelfConfigSnapshot {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedPrompt.isEmpty else {
            throw BotSelfConfigError.invalid("Routine name and instruction are required.")
        }
        let existing = try store.listRoutines(botID: callerBotID)
        let prior: BotRoutineDefinition?
        if let id {
            prior = existing.first(where: { $0.definition.id == id })?.definition
            guard prior != nil else {
                throw BotSelfConfigError.crossBot
            }
        } else {
            prior = nil
        }
        let specJSON: String
        if let parsed = BotScheduleSpec.parseDisplayNote(scheduleNote) {
            specJSON = parsed.encodedJSON()
        } else if let prior, !prior.scheduleSpecJSON.isEmpty {
            specJSON = prior.scheduleSpecJSON
        } else {
            specJSON = ""
        }
        try store.saveRoutine(
            BotRoutineDefinition(
                id: id ?? BotRoutineID(),
                botID: callerBotID,
                name: trimmedName,
                prompt: trimmedPrompt,
                scheduleNote: scheduleNote,
                scheduleSpecJSON: specJSON
            )
        )
        return try snapshot()
    }

    public func setRoutineEnabled(id: BotRoutineID, enabled: Bool) throws -> BotSelfConfigSnapshot {
        let existing = try store.listRoutines(botID: callerBotID)
        guard existing.contains(where: { $0.definition.id == id }) else {
            throw BotSelfConfigError.crossBot
        }
        try store.setRoutineEnabled(id: id, enabled: enabled)
        return try snapshot()
    }

    /// Single dispatch table used by the MCP handler and tests.
    public func call(name: String, arguments: [String: Any] = [:]) throws -> BotSelfConfigSnapshot {
        try assertOwn(Self.parseOptionalBotID(arguments["bot_id"]))
        switch name {
        case BotSelfConfigCatalog.getSettings:
            return try snapshot()
        case BotSelfConfigCatalog.setSettings:
            let patch = try Self.parsePatch(arguments)
            if patch.isEmpty { return try snapshot() }
            return try apply(patch)
        case BotSelfConfigCatalog.writeHomeFile:
            guard let path = arguments["path"] as? String else {
                throw BotSelfConfigError.invalid("path is required.")
            }
            guard let contents = Self.firstString(arguments, keys: ["contents", "content"]) else {
                throw BotSelfConfigError.invalid("contents is required.")
            }
            return try writeHomeFile(path: path, contents: contents)
        case BotSelfConfigCatalog.putMemory,
             BotSelfConfigCatalog.forgetMemory,
             BotSelfConfigCatalog.correctMemory:
            throw BotSelfConfigError.invalid(BotBrainCompiler.memoryHonesty)
        case BotSelfConfigCatalog.setSkill:
            throw BotSelfConfigError.invalid(BotBrainCompiler.skillsHonesty)
        case BotSelfConfigCatalog.removeSkill:
            guard let skillID = arguments["skill_id"] as? String else {
                throw BotSelfConfigError.invalid("skill_id is required.")
            }
            return try removeSkill(skillID: skillID)
        case BotSelfConfigCatalog.saveRoutine:
            // Tools and Studio say Instruction / When. Schema keys stay prompt / schedule_note.
            guard let name = arguments["name"] as? String,
                  let prompt = Self.firstString(arguments, keys: ["prompt", "instruction"]) else {
                throw BotSelfConfigError.invalid("Routine name and instruction are required.")
            }
            let routineID = Self.parseOptionalUUID(arguments["routine_id"]).map(BotRoutineID.init)
            let note = Self.firstString(arguments, keys: ["schedule_note", "when"]) ?? ""
            return try saveRoutine(name: name, prompt: prompt, scheduleNote: note, id: routineID)
        case BotSelfConfigCatalog.setRoutineEnabled:
            // Tools and Studio say Active. Schema key stays enabled.
            let enabledValue = arguments["enabled"] ?? arguments["active"]
            return try setRoutineEnabled(
                id: BotRoutineID(try Self.parseUUID(arguments["routine_id"], label: "routine_id")),
                enabled: try Self.parseBool(enabledValue, label: "enabled")
            )
        default:
            throw BotSelfConfigError.invalid("unknown tool: \(name)")
        }
    }

    public func encodeSnapshot(_ snapshot: BotSelfConfigSnapshot) throws -> String {
        let data = try Self.encodeSortedJSON(snapshot)
        guard let text = String(data: data, encoding: .utf8) else {
            throw BotSelfConfigError.invalid("Could not encode settings.")
        }
        return text
    }

    static func parseOptionalBotID(_ value: Any?) -> BotID? {
        parseOptionalUUID(value).map(BotID.init)
    }

    static func parsePatch(_ arguments: [String: Any]) throws -> BotSelfConfigPatch {
        // Provider routing belongs to the calling thread. Legacy route and
        // fallback writes must fail loudly instead of pretending to persist.
        if arguments.keys.contains(where: Self.isAdvertisedFallbackOrderKey) {
            throw BotSelfConfigError.invalid(BotSelfConfigCatalog.providerRoutingHonesty)
        }
        // Studio Handle is create-only after first save. Compile already
        // labels that honesty. A leftover handle write used to return an
        // empty success, so first-chat invented a persist. Schema does
        // not grow a handle key. Name still persists.
        if arguments.keys.contains(where: Self.isAdvertisedHandleKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.handleCreateOnlyHonesty)
        }
        // Snapshot still encodes leftover id. A leftover id write used
        // to return an empty success, so first-chat invented a persist
        // from the last get_settings key. leftover identity still
        // succeeded empty after id rejected, so first-chat invented a
        // persist from the dest title and get_settings "live identity".
        // Schema does not grow an id or identity write key. bot_id still
        // owns the caller check. Name still persists. Dest title stays
        // Identity.
        if arguments.keys.contains(where: Self.isAdvertisedIdentityKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.workspaceHostAssignedHonesty)
        }
        // Studio already shows Workspace. Compile already labels that
        // honesty. A leftover workspace / cwd write used to return an
        // empty success, so first-chat invented a persist. Schema does
        // not grow a workspace key. Name still persists.
        if arguments.keys.contains(where: Self.isAdvertisedWorkspaceKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.workspaceHostAssignedHonesty)
        }
        // Studio already says Approval mode. Compile already labels that
        // honesty. A leftover Approval mode / approval / permission_mode
        // write used to coerce to supervised and return success, so
        // first-chat invented a persist. Snapshot camelCase permissionMode
        // used to return an empty success, so first-chat invented a
        // persist from the last get_settings key. leftover supervised
        // still succeeded empty after permission_mode rejected, so
        // first-chat invented a persist from the Desk pill and compile
        // "Supervised." Schema does not grow an approval_mode,
        // permission_mode, permissionMode, or supervised key. Leftover
        // desktop_kind now rejects. Dest title stays Permission.
        if arguments.keys.contains(where: Self.isAdvertisedApprovalModeKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.approvalModeHostAssignedHonesty)
        }
        // Studio already says Desktop. Compile already labels isolation
        // honesty. A leftover Desktop / desktop / desktop_kind write
        // used to coerce to logical and return success, so first-chat
        // invented a persist. Snapshot camelCase desktopKind used to
        // return an empty success, so first-chat invented a persist
        // from the last get_settings key. leftover logical_execution_space
        // still succeeded empty after desktop rejected, so first-chat
        // invented a persist from the compile title. Schema does not
        // grow a desktop, desktop_kind, desktopKind, or
        // logical_execution_space key. Dest title stays Desktop.
        if arguments.keys.contains(where: Self.isAdvertisedDesktopKey) {
            throw BotSelfConfigError.invalid(BotDesktopKind.logicalExecutionSpaceHonestyLabel)
        }
        // Studio already says Same macOS account. Compile already labels
        // that honesty. leftover desktop / logical_execution_space already
        // reject. leftover same_macos_account still succeeded empty, so
        // first-chat invented a persist from the advertised honesty
        // phrase. Schema does not grow a same_macos_account write key.
        // leftover desktop still rejects. Name still persists. Dest
        // title stays Desktop.
        if arguments.keys.contains(where: Self.isAdvertisedSameMacOSAccountKey) {
            throw BotSelfConfigError.invalid(BotDesktopKind.logicalExecutionSpaceHonestyLabel)
        }
        // Studio already says not isolated. Compile already labels
        // that honesty. leftover desktop / same_macos_account already
        // reject. leftover isolated still succeeded empty, so
        // first-chat invented a persist from the advertised honesty
        // phrase. Schema does not grow an isolated write key.
        // leftover desktop still rejects. leftover same_macos_account
        // still rejects. Name still persists. Dest title stays Desktop.
        if arguments.keys.contains(where: Self.isAdvertisedIsolatedKey) {
            throw BotSelfConfigError.invalid(BotDesktopKind.logicalExecutionSpaceHonestyLabel)
        }
        // Studio already says Not a dedicated Desktop. Compile already
        // labels that honesty. leftover desktop / isolated already
        // reject. leftover dedicated still succeeded empty, so
        // first-chat invented a persist from the advertised honesty
        // phrase. Schema does not grow a dedicated write key.
        // leftover desktop still rejects. leftover isolated still
        // rejects. Name still persists. Dest title stays Desktop.
        if arguments.keys.contains(where: Self.isAdvertisedDedicatedKey) {
            throw BotSelfConfigError.invalid(BotDesktopKind.logicalExecutionSpaceHonestyLabel)
        }
        // Studio Security already says Approvals. Compile already labels
        // Allow once / Deny stay off. A leftover Approvals / allow_once
        // / deny write used to return an empty success, so first-chat
        // invented a persist. Schema does not grow an approvals key.
        // Leftover permission_mode now rejects. Dest title stays
        // Permission.
        if arguments.keys.contains(where: Self.isAdvertisedApprovalsKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.approvalsHonesty)
        }
        // Studio Security already says Host-brokered writes. Compile
        // already labels they stay off. A leftover Host-brokered writes
        // / effects write used to return an empty success, so first-chat
        // invented a persist. Schema does not grow a host_brokered_writes
        // or effects key. Leftover permission_mode now rejects. Dest
        // title stays Permission.
        if arguments.keys.contains(where: Self.isAdvertisedHostBrokeredWritesKey) {
            throw BotSelfConfigError.invalid(BotPermission.honestyLabel)
        }
        // Studio already says Ask before tool actions. Compile already
        // labels that honesty. leftover supervised / host_brokered_writes
        // already reject. leftover ask_before_tool_actions still
        // succeeded empty, so first-chat invented a persist from the
        // advertised honesty phrase. Schema does not grow an
        // ask_before_tool_actions write key. leftover supervised still
        // rejects. Name still persists. Dest title stays Permission.
        if arguments.keys.contains(where: Self.isAdvertisedAskBeforeToolActionsKey) {
            throw BotSelfConfigError.invalid(BotPermission.honestyLabel)
        }
        // Studio Routines already says Test run. Compile already labels
        // it: the Instruction runs only when the user asks or the routine
        // fires on schedule. A leftover Test run / test_run write
        // used to return an empty success, so first-chat invented a
        // persist. Schema does not grow a test_run key. Dest title stays
        // Routine. The owner Test run button stays.
        if arguments.keys.contains(where: Self.isAdvertisedTestRunKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.testRunHonesty)
        }
        // Files already hold Memory. A leftover Memory / fact write used
        // to return an empty success, so first-chat invented a persist.
        // Schema does not grow a memory write key. write_home_file still
        // persists MEMORY.md. Dest title stays Memory.
        if arguments.keys.contains(where: Self.isAdvertisedMemoryKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.memoryHonesty)
        }
        // Forget is a file edit. A leftover Forget write used to return
        // an empty success, so first-chat invented a persist.
        if arguments.keys.contains(where: Self.isAdvertisedForgetKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.forgetHonesty)
        }
        // Correct is a file edit. A leftover Correct write used to return
        // an empty success, so first-chat invented a persist.
        if arguments.keys.contains(where: Self.isAdvertisedCorrectKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.correctHonesty)
        }
        // Studio already says Skills and Add. Compile already labels
        // Skills and names set_skill / Studio Add. A leftover Skills /
        // skill write used to return an empty success, so first-chat
        // invented a persist. leftover add / set_skill still succeeded
        // empty after add_skill rejected, so first-chat invented an
        // Add persist. Schema does not grow a skills or add key.
        // set_skill still persists Add. Dest title stays Skills.
        if arguments.keys.contains(where: Self.isAdvertisedSkillsKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.skillsHonesty)
        }
        // Studio already says Remove. Compile already names
        // bot_remove_skill. A leftover Remove / remove write used to
        // return an empty success, so first-chat invented a persist.
        // Schema does not grow a remove key. remove_skill still
        // persists Remove. leftover Skills / skill / skill_id / add_skill
        // still reject. Dest title stays Skills.
        if arguments.keys.contains(where: Self.isAdvertisedRemoveKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.removeHonesty)
        }
        // Studio already says Routines. Compile already labels Routines.
        // A leftover Routines / routine write used to return an empty
        // success, so first-chat invented a persist. Schema does not
        // grow a routines key. save_routine still persists Instruction
        // / When. set_routine_enabled still persists Active. Dest
        // title stays Routines.
        if arguments.keys.contains(where: Self.isAdvertisedRoutinesKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.routinesHonesty)
        }
        // Studio already says Instruction. Compile already labels
        // Instruction. A leftover instruction write used to return an
        // empty success, so first-chat invented a persist. Snapshot
        // leftover prompt used to return an empty success, so
        // first-chat invented a persist from the last get_settings
        // key. Schema does not grow an instruction or prompt write
        // key. Plural Instructions still persist soul. save_routine
        // still persists Instruction / When. set_routine_enabled
        // still persists Active. Dest title stays Routine.
        if arguments.keys.contains(where: Self.isAdvertisedInstructionKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.instructionHonesty)
        }
        // Studio already says When. Compile already labels When. A
        // leftover when write used to return an empty success, so
        // first-chat invented a persist. Snapshot leftover
        // schedule_note used to return an empty success, so
        // first-chat invented a persist from the last get_settings
        // key. Schema does not grow a when or schedule_note write
        // key. save_routine still persists Instruction / When.
        // set_routine_enabled still persists Active. Dest title stays
        // Routine.
        if arguments.keys.contains(where: Self.isAdvertisedWhenKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.whenHonesty)
        }
        // Studio already says Active. Compile already labels Active. A
        // leftover active / enabled / on / off write used to return an
        // empty success, so first-chat invented a persist. Schema does
        // not grow an active key. save_routine still persists
        // Instruction / When. set_routine_enabled still persists Active.
        // Dest title stays Routine.
        if arguments.keys.contains(where: Self.isAdvertisedActiveKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.activeHonesty)
        }
        // Studio already says last website. Compile already labels
        // Browser. Admitted tools already say open a website via
        // bot_browser_open. A leftover website / url write used to
        // return an empty success, so first-chat invented a persist.
        // leftover browser still succeeded empty after website
        // rejected, so first-chat invented a persist from the compile
        // heading. leftover open still succeeded empty after browser
        // rejected, so first-chat invented a persist from the
        // advertised open verb. Schema does not grow a website,
        // browser, or open key. bot_browser_open still persists
        // Website. Dest title stays Browser.
        if arguments.keys.contains(where: Self.isAdvertisedWebsiteKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.websiteHonesty)
        }
        // Studio dest title already says Admitted tools. Compile already
        // labels Admitted tools. leftover identity already rejects. leftover
        // admitted_tools still succeeded empty, so first-chat invented a
        // persist from the dest title. Schema does not grow an
        // admitted_tools write key. Desk admits the list. Name still
        // persists. Dest title stays Admitted tools.
        if arguments.keys.contains(where: Self.isAdvertisedAdmittedToolsKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.workspaceHostAssignedHonesty)
        }
        // Studio dest title already says User request. Compile already
        // labels User request. leftover admitted_tools already rejects.
        // leftover user_request still succeeded empty, so first-chat
        // invented a persist from the dest title. Schema does not grow
        // a user_request write key. The user request is this turn.
        // Name still persists. Dest title stays User request.
        if arguments.keys.contains(where: Self.isAdvertisedUserRequestKey) {
            throw BotSelfConfigError.invalid(BotBrainCompiler.userRequestHonesty)
        }
        if arguments.keys.contains(where: {
            ["provider", "provider_instance_id", "model", "route", "default_route"]
                .contains($0.lowercased())
        }) {
            throw BotSelfConfigError.invalid(BotSelfConfigCatalog.providerRoutingHonesty)
        }
        var patch = BotSelfConfigPatch()
        if let name = arguments["name"] as? String { patch.name = name }
        // Tools and Studio say Avatar. Schema key stays avatar_symbol.
        if let raw = firstString(arguments, keys: ["avatar_symbol", "avatar"]) {
            guard let symbol = BotAvatar.parse(raw) else {
                throw BotSelfConfigError.invalid("Unknown avatar: \(raw)")
            }
            patch.avatarSymbol = symbol
        }
        // Tools and Studio say job / Role. Schema key stays title.
        if let title = firstString(arguments, keys: ["title", "job", "role"]) {
            patch.title = title
        }
        if let description = arguments["description"] as? String { patch.description = description }
        // Tools and Studio say Instructions. Schema key stays soul.
        if let soul = firstString(arguments, keys: ["soul", "standing_instructions", "instructions"]) {
            patch.soul = soul
        }
        if arguments["notifications_enabled"] != nil || arguments["notifications"] != nil {
            let value = arguments["notifications_enabled"] ?? arguments["notifications"]
            patch.notificationsEnabled = try parseBool(value, label: "notifications_enabled")
        }
        return patch
    }

    /// Legacy fallback routing is not a Bot setting. Fail loud instead of
    /// accepting it as an empty write.
    static func isAdvertisedFallbackOrderKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "fallback" || normalized == "fallback_order"
    }

    /// handle is not a schema key. Studio / compile advertise the name,
    /// so parse must fail loud instead of succeeding empty.
    static func isAdvertisedHandleKey(_ key: String) -> Bool {
        var normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        if normalized.hasPrefix("@") {
            normalized.removeFirst()
        }
        return normalized == "handle"
    }

    /// id is not a schema write key. Snapshot still encodes leftover
    /// id, so parse must fail loud instead of succeeding empty.
    /// leftover identity is the same write — compile dest title Identity
    /// and get_settings "live identity" are the advertised names.
    /// bot_id stays the caller-ownership argument.
    static func isAdvertisedIdentityKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "id"
            || normalized == "identity"
    }

    /// workspace is not a schema key. Studio / compile advertise the
    /// name, so parse must fail loud instead of succeeding empty.
    static func isAdvertisedWorkspaceKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "workspace"
            || normalized == "working_space"
            || normalized == "cwd"
    }

    /// approval_mode is not a schema key. Studio / compile advertise the
    /// name, so parse must fail loud instead of succeeding empty.
    /// Leftover permission_mode is the same host-assigned write.
    /// Snapshot camelCase permissionMode is the same write —
    /// get_settings still encodes that leftover name, so parse must
    /// reject it instead of succeeding empty. leftover supervised is
    /// the same write — Desk pill, Studio summary, and compile
    /// "Supervised." are the advertised dest values. Snapshot still
    /// encodes that leftover raw value.
    static func isAdvertisedApprovalModeKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "approval"
            || normalized == "approval_mode"
            || normalized == "permission"
            || normalized == "permission_mode"
            || normalized == "permissionmode"
            || normalized == "supervised"
    }

    /// desktop is not a schema key. Studio / compile advertise the name,
    /// so parse must fail loud instead of succeeding empty. Leftover
    /// desktop_kind is the same host-assigned write. Snapshot camelCase
    /// desktopKind is the same write — get_settings still encodes that
    /// leftover name, so parse must reject it instead of succeeding empty.
    /// leftover logical_execution_space / logical_space are the same
    /// write — compile title Logical execution space and the Logical
    /// space pill are the advertised dest values.
    static func isAdvertisedDesktopKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "desktop"
            || normalized == "desktop_kind"
            || normalized == "desktopkind"
            || normalized == "logical_execution_space"
            || normalized == "logical_space"
    }

    /// same_macos_account is not a schema write key. Studio / compile
    /// advertise Same macOS account, so parse must fail loud instead of
    /// succeeding empty. leftover desktop stays on the Desktop reject.
    /// leftover logical_execution_space stays on the Desktop reject.
    /// Schema does not grow a same_macos_account write key.
    static func isAdvertisedSameMacOSAccountKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "same_macos_account"
            || normalized == "macos_account"
            || normalized == "same_account"
    }

    /// isolated is not a schema write key. Studio / compile advertise
    /// not isolated, so parse must fail loud instead of succeeding
    /// empty. leftover desktop stays on the Desktop reject. leftover
    /// same_macos_account stays on the Same macOS account reject.
    /// Schema does not grow an isolated write key.
    static func isAdvertisedIsolatedKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "isolated"
            || normalized == "not_isolated"
            || normalized == "isolated_desktop"
    }

    /// dedicated is not a schema write key. Studio / compile advertise
    /// Not a dedicated Desktop, so parse must fail loud instead of
    /// succeeding empty. leftover desktop stays on the Desktop reject.
    /// leftover isolated stays on the isolated reject. Schema does
    /// not grow a dedicated write key.
    static func isAdvertisedDedicatedKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "dedicated"
            || normalized == "not_dedicated"
            || normalized == "dedicated_desktop"
    }

    /// approvals is not a schema key. Studio / compile advertise the
    /// name, so parse must fail loud instead of succeeding empty.
    /// Leftover permission_mode and advertised Approval mode stay on
    /// the Approval mode reject, not this path.
    static func isAdvertisedApprovalsKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "approvals"
            || normalized == "allow_once"
            || normalized == "deny"
            || normalized == "allow_once_/_deny"
    }

    /// host_brokered_writes is not a schema key. Studio / compile
    /// advertise the name, so parse must fail loud instead of succeeding
    /// empty. Leftover permission_mode stays on the Approval mode
    /// reject. Settings Effects is the same advertised field.
    static func isAdvertisedHostBrokeredWritesKey(_ key: String) -> Bool {
        let normalized = key.lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
        return normalized == "host_brokered_writes"
            || normalized == "host_brokered"
            || normalized == "effects"
    }

    /// ask_before_tool_actions is not a schema write key. Studio /
    /// compile advertise Ask before tool actions, so parse must fail
    /// loud instead of succeeding empty. leftover supervised stays
    /// on the Approval mode reject. leftover host_brokered_writes
    /// stays on the Host-brokered writes reject. Schema does not
    /// grow an ask_before_tool_actions write key.
    static func isAdvertisedAskBeforeToolActionsKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "ask_before_tool_actions"
            || normalized == "ask_before"
            || normalized == "tool_actions"
    }

    /// test_run is not a schema key. Studio / compile advertise the
    /// name, so parse must fail loud instead of succeeding empty.
    /// Schema does not grow a test tool. Dest title stays Routine.
    static func isAdvertisedTestRunKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "test_run"
            || normalized == "test_run_requested"
            || normalized == "last_test_run_requested_at"
    }

    /// memory is not a schema key. Files / compile advertise the
    /// name, so parse must fail loud instead of succeeding empty.
    /// Snapshot leftover memory_id / content are the same write —
    /// get_settings used to encode those leftover names, so parse
    /// must reject them instead of succeeding empty. write_home_file
    /// still persists MEMORY.md. Schema does not grow a memory write key.
    static func isAdvertisedMemoryKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "memory"
            || normalized == "fact"
            || normalized == "remember"
            || normalized == "remember_a_fact"
            || normalized == "memory_id"
            || normalized == "content"
            || normalized == "path"
            || normalized == "contents"
    }

    /// forget is not a set_settings schema key. Studio / compile
    /// advertise Forget, so parse must fail loud instead of succeeding
    /// empty. forget_memory still persists Forget. Schema does not
    /// grow a forget write key. leftover Memory / fact / memory_id
    /// stay on the Memory reject.
    static func isAdvertisedForgetKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "forget"
            || normalized == "forget_memory"
            || normalized == "forgotten"
    }

    /// correct is not a set_settings schema key. Studio / compile
    /// advertise Correct, so parse must fail loud instead of succeeding
    /// empty. correct_memory still persists Correct. Schema does not
    /// grow a correct write key. leftover Memory / fact / memory_id
    /// stay on the Memory reject. leftover Forget stays on the Forget
    /// reject.
    static func isAdvertisedCorrectKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "correct"
            || normalized == "correct_memory"
            || normalized == "correct_fact"
    }

    /// skills is not a schema key. Studio / compile advertise Skills
    /// and Add, so parse must fail loud instead of succeeding empty.
    /// leftover add / set_skill are the same write — Studio Add and
    /// the catalog name. set_skill still persists Add. Schema does
    /// not grow a skills or add write key.
    static func isAdvertisedSkillsKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "skills"
            || normalized == "skill"
            || normalized == "skill_id"
            || normalized == "add_skill"
            || normalized == "add"
            || normalized == "set_skill"
    }

    /// remove is not a set_settings schema key. Studio / compile
    /// advertise Remove, so parse must fail loud instead of succeeding
    /// empty. remove_skill still persists Remove. Schema does not
    /// grow a remove write key. leftover Skills / skill / skill_id
    /// stay on the Skills reject.
    static func isAdvertisedRemoveKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "remove"
            || normalized == "remove_skill"
            || normalized == "unbind"
    }

    /// routines is not a schema key. Studio / compile advertise the
    /// name, so parse must fail loud instead of succeeding empty.
    /// save_routine still persists Instruction / When. Schema does not
    /// grow a routines key.
    static func isAdvertisedRoutinesKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "routines"
            || normalized == "routine"
            || normalized == "routine_id"
            || normalized == "save_routine"
    }

    /// instruction is not a set_settings schema key. Studio / compile
    /// advertise the name, so parse must fail loud instead of succeeding
    /// empty. Snapshot leftover prompt is the same write —
    /// get_settings still encodes that leftover name, so parse must
    /// reject it instead of succeeding empty. Plural instructions still
    /// persist soul. save_routine still persists Instruction. Schema
    /// does not grow an instruction or prompt write key.
    static func isAdvertisedInstructionKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "instruction"
            || normalized == "prompt"
    }

    /// when is not a set_settings schema key. Studio / compile
    /// advertise the name, so parse must fail loud instead of succeeding
    /// empty. Snapshot leftover schedule_note is the same write —
    /// get_settings still encodes that leftover name, so parse must
    /// reject it instead of succeeding empty. save_routine still
    /// persists When. Schema does not grow a when or schedule_note
    /// write key.
    static func isAdvertisedWhenKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "when"
            || normalized == "schedule_note"
    }

    /// active is not a schema key. Studio / compile advertise the name,
    /// so parse must fail loud instead of succeeding empty.
    /// set_routine_enabled still persists Active. Schema does not grow
    /// an active key. Leftover enabled / on / off are the same write.
    static func isAdvertisedActiveKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "active"
            || normalized == "enabled"
            || normalized == "on"
            || normalized == "off"
    }

    /// website is not a schema key. Studio / compile advertise last
    /// website and label Browser, so parse must fail loud instead of
    /// succeeding empty. bot_browser_open still persists Website.
    /// Schema does not grow a website, browser, or open write key.
    /// Leftover url / last_website / browser are the same write —
    /// compile heading Browser is the advertised dest title.
    /// leftover open / open_website / bot_browser_open are the same
    /// write — admitted tools advertise the open verb and catalog
    /// name after website / browser already reject.
    static func isAdvertisedWebsiteKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "website"
            || normalized == "url"
            || normalized == "last_website"
            || normalized == "browser"
            || normalized == "open"
            || normalized == "open_website"
            || normalized == "bot_browser_open"
    }

    /// admitted_tools is not a schema write key. Studio / compile dest
    /// title Admitted tools, so parse must fail loud instead of succeeding
    /// empty. leftover tools / admitted are the same write — layer id
    /// tools and dest title first word. Desk admits the list. Schema
    /// does not grow an admitted_tools write key.
    static func isAdvertisedAdmittedToolsKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "admitted_tools"
            || normalized == "tools"
            || normalized == "admitted"
    }

    /// user_request is not a schema write key. Studio / compile dest
    /// title User request, so parse must fail loud instead of succeeding
    /// empty. leftover user_text is the same write — compose argument
    /// name. The user request is this turn. Schema does not grow a
    /// user_request write key.
    static func isAdvertisedUserRequestKey(_ key: String) -> Bool {
        let normalized = key.lowercased().replacingOccurrences(of: " ", with: "_")
        return normalized == "user_request"
            || normalized == "user_text"
    }

    static func firstString(_ arguments: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = arguments[key] as? String { return value }
        }
        return nil
    }

    static func parseUUID(_ value: Any?, label: String) throws -> UUID {
        guard let uuid = parseOptionalUUID(value) else {
            throw BotSelfConfigError.invalid("\(label) is required.")
        }
        return uuid
    }

    static func parseOptionalUUID(_ value: Any?) -> UUID? {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return UUID(uuidString: raw)
    }

    static func parseBool(_ value: Any?, label: String) throws -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        if let raw = value as? String {
            switch raw.lowercased() {
            // Studio already says Active and Enabled. Parse only read
            // on/true, so first-chat "set this Active" invented a hop.
            case "true", "1", "yes", "on", "active", "enabled": return true
            case "false", "0", "no", "off": return false
            default: break
            }
        }
        throw BotSelfConfigError.invalid("\(label) is required.")
    }
}
