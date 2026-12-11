import AppKit
import CoreModel
import Foundation
import Persistence
import SocketServer
import Surfaces
import SwiftUI

/// Titio: the pet as a chat Bot. It is an ordinary host Bot (handle `titio`)
/// so its desk, persistence, provider tools and iOS mirroring are the Bot
/// desk's; the host catalog adds the read-state and action tools it needs.
public enum TitioBot {
    public static let handle = TitioIdentity.handle
    public static let name = TitioIdentity.name
    public static let title = TitioIdentity.title
    public static let description = TitioIdentity.description
    public static let soul = TitioIdentity.soul

    /// Finds or creates the single Titio Bot.
    @discardableResult
    public static func ensure(store: BotStore, appSupportDirectory: URL) throws -> BotDefinition {
        if let existing = try store.list(includeHidden: true).first(where: { $0.handle == handle && $0.deletedAt == nil }) {
            // Titio stays pinned and visible, like the CEO slot.
            if !existing.pinned { try store.setPinned(id: existing.id, pinned: true) }
            if existing.hidden { try store.setHidden(id: existing.id, hidden: false) }
            return try store.get(id: existing.id) ?? existing
        }
        let bot = try store.create(
            name: name,
            title: title,
            description: description,
            handle: handle,
            soul: soul
        )
        try store.setPinned(id: bot.id, pinned: true)
        try? BotHome(appSupportDirectory: appSupportDirectory, bot: bot).ensure(
            name: bot.name, handle: bot.handle, title: bot.title, description: bot.description, soul: soul
        )
        return try store.get(id: bot.id) ?? bot
    }

    /// Finds or creates Titio's Notifications conversation (hub spec §8). Its
    /// id lives in `titio_inbox_state`; a deleted (or foreign) row is
    /// recreated with the title for `language` and the inbox counters reset.
    /// Store-only, so it runs off the MainActor. `created` is true when a new
    /// row was written (the caller publishes `bot.conversation.updated`).
    public static func ensureInboxConversation(
        store: BotStore,
        notices: TitioNoticeRepository,
        bot: BotDefinition,
        language: TitioNoticeLanguage,
        now: Date = Date()
    ) throws -> (conversation: BotConversation, created: Bool) {
        let state = try notices.inboxState()
        if let raw = state.conversationID,
           let uuid = UUID(uuidString: raw),
           let existing = try store.conversation(id: BotConversationID(uuid)),
           existing.botID == bot.id, existing.groupID == nil {
            guard existing.hidden else { return (existing, false) }
            var visible = existing
            visible.hidden = false
            try store.upsertConversation(visible)
            return (visible, false)
        }
        let conversation = BotConversation(
            botID: bot.id,
            title: TitioNoticeCopy.inboxTitle(language: language),
            createdAt: now,
            updatedAt: now
        )
        try store.upsertConversation(conversation)
        try notices.updateInboxState {
            $0.conversationID = conversation.id.value.uuidString.lowercased()
            $0.unreadCount = 0
            $0.armedReplyKey = nil
            $0.armedAt = nil
        }
        return (conversation, true)
    }

    /// The pet's idle frame: the still fallback for Titio's animated avatar.
    @MainActor public static let avatarImage: NSImage? = {
        guard let bundle = try? AppShellResourceBundle.bundle(),
              let url = bundle.url(forResource: "titio-avatar", withExtension: "png", subdirectory: "Pet")
                ?? bundle.url(forResource: "titio-avatar", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()

    /// Every Bot avatar for Titio is the animated pet, with no plate behind it.
    @MainActor public static func installAvatar() {
        BotsAvatarView.viewOverride = { avatarHandle, size in
            avatarHandle == handle ? AnyView(TitioAvatarView(size: size, matchesBotAvatars: true)) : nil
        }
    }

    /// The draft "Restore Factory Settings" publishes: Titio's built-in
    /// identity, instructions, avatar, notifications and reply style, like
    /// `BotStore.restoreTitioFactorySettings` (the paired-device path). Its
    /// desktop, conversations, files and schedules are not part of it.
    public static func factoryDraft(for bot: BotDefinition, current: BotStudioDraft) -> BotStudioDraft {
        var draft = current
        draft.botID = bot.id
        draft.name = name
        draft.title = title
        draft.description = description
        draft.handle = handle
        draft.avatarSymbol = BotBlobatarSpec.default.token
        draft.soul = soul
        draft.notificationsEnabled = true
        draft.slugFollowsName = false
        draft.verbosity = TitioIdentity.verbosity
        draft.cavemanEnabled = TitioIdentity.cavemanEnabled
        return draft
    }
}

extension AppCommandRouter {
    /// Opens Titio's desk, creating the Bot on first use.
    @discardableResult
    public func openTitio() throws -> BotID {
        guard let ctx = context else { throw JSONRPCError.internalError }
        let bot = try TitioBot.ensure(store: ctx.botStore, appSupportDirectory: ctx.appSupportDirectory)
        botsViewModel?.reload()
        _ = try openBotsDesk(botID: bot.id)
        return bot.id
    }

    /// Option+Space quick chat: starts a new Titio conversation with `text`
    /// and opens it, like starting a chat from the pet.
    @discardableResult
    public func sendTitioQuickMessage(_ text: String) -> BotConversationID? {
        guard let ctx = context, let botsViewModel else { return nil }
        do {
            let bot = try TitioBot.ensure(store: ctx.botStore, appSupportDirectory: ctx.appSupportDirectory)
            let sent = try botsViewModel.enqueueHostMessage(botID: bot.id, text: text, conversationID: nil)
            let conversation = sent.objectValue?["conversation_id"]?.stringValue
                .flatMap(UUID.init).map(BotConversationID.init)
            _ = try? openBotsDesk(botID: bot.id, conversationID: conversation)
            return conversation
        } catch {
            NSSound.beep()
            return nil
        }
    }

    public func listHostActivity(params: [String: JSONValue] = [:]) async throws -> JSONValue {
        guard let ctx = context else { throw JSONRPCError.internalError }
        if params["include_context"] != nil, params["include_context"]?.boolValue == nil {
            throw JSONRPCError.invalidParams
        }
        var filters = params
        if filters["limit"] == nil { filters["limit"] = .number(100) }
        let activity = try await activityListOffMain(params: filters)
        guard params["include_context"]?.boolValue == true else {
            return .object(["activity": activity])
        }
        let workspaces = try await listWorkspacesAuthoritative()
        let inventory = try await listAgentThreadsOffMain(workspace: nil)
        let runs = try await activeAgentRunsOffMain(threads: inventory.map(\.id))
        let hostID = ctx.liveActivityHostIdentity.serverId
        let resources = try await resourcesPayloadOffMain()
        return try await agentAppReadGateway.readActivityContext { db in
            try Self.hostActivityContext(db: db, hostID: hostID, activity: activity,
                                         workspaces: workspaces, inventory: inventory, activeRuns: runs,
                                         resources: resources)
        }
    }

    nonisolated private static func hostActivityContext(
        db: SQLiteDB, hostID: String, activity: JSONValue,
        workspaces: [Workspace], inventory: [AgentThread], activeRuns: [AgentThreadID: AgentActiveRunSnapshot],
        resources: JSONValue
    ) throws -> JSONValue {
        let names = Dictionary(uniqueKeysWithValues: workspaces.map { ($0.id, $0.name) })
        let botStore = BotStore(db: db)
        let storedBots = try botStore.list()
        let notices = TitioNoticeRepository(db: db)
        let iso = ISO8601DateFormatter()
        let threads: [JSONValue] = inventory.map { thread in
            let running = activeRuns[thread.id]
            return .object([
                "id": .string(thread.id.value.uuidString.lowercased()),
                "title": .string(thread.title),
                "workspace_id": thread.workspaceId.map { .string($0.value.uuidString.lowercased()) } ?? .null,
                "workspace": thread.workspaceId.flatMap { names[$0] }.map(JSONValue.string) ?? .null,
                "run_id": running.map { .string($0.runId.value.uuidString.lowercased()) } ?? .null,
                "provider": .string(thread.provider.rawValue),
                "status": .string(running != nil ? "running" : thread.status.rawValue),
                "updated_at": .string(iso.string(from: thread.updatedAt)),
            ])
        }
        let bots: [JSONValue] = try storedBots.map { bot in
            let conversations = try botStore.listConversations(botID: bot.id)
            return .object([
                "id": .string(bot.id.value.uuidString.lowercased()),
                "name": .string(bot.name),
                "handle": .string(bot.handle),
                "conversation_count": .number(Double(conversations.count)),
                "conversations_truncated": .bool(conversations.count > 20),
                "conversations": .array(conversations.prefix(20).map { c in
                    .object([
                        "id": .string(c.id.value.uuidString.lowercased()),
                        "title": .string(c.title),
                        "state": .string(c.attentionState.rawValue),
                        "thread_id": c.linkedAgentThreadID.map { .string($0.value.uuidString.lowercased()) } ?? .null,
                    ])
                }),
            ])
        }
        let store = ScheduledTaskStore(db: db)
        let active = Set(try store.listActiveRuns().map(\.taskID))
        let tasks: [JSONValue] = try store.list().map { task in
            .object([
                "id": .string(task.id.uuidString.lowercased()),
                "title": .string(task.title),
                "workspace_id": .string(task.workspaceID.value.uuidString.lowercased()),
                "workspace": .string(names[task.workspaceID] ?? task.workspacePathSnapshot),
                "enabled": .bool(task.isEnabled),
                "next_run_at": task.nextRunAt.map { .string(iso.string(from: $0)) } ?? .null,
                "running": .bool(active.contains(task.id)),
            ])
        }
        let botSchedules: [JSONValue] = try storedBots.flatMap { bot in
            let workspaceID = SidebarViewModel.scheduleWorkspace(
                for: bot, botStore: botStore, hostID: hostID)
            return try botStore.listRoutines(botID: bot.id).map {
                ScheduledTaskRemoteWire.encodeRoutine($0, bot: bot, workspaceID: workspaceID)
            }
        }
        let attention: [JSONValue] = try botStore.listAttention().map {
            .object([
                "id": .string($0.id.value.uuidString.lowercased()),
                "bot_id": .string($0.botID.value.uuidString.lowercased()),
                "conversation_id": $0.conversationID.map { .string($0.value.uuidString.lowercased()) } ?? .null,
                "title": .string($0.title), "detail": .string($0.detail),
            ])
        }
        let openCards = try notices.openCards(limit: 201)
        let openDecisions: [JSONValue] = openCards.prefix(200).map { row in
            .object([
                "key": .string(row.key),
                "message_id": row.messageID.map(JSONValue.string) ?? .null,
                "kind": .string(row.kind.rawValue),
                "state": .string(row.state.rawValue),
                "summary": .string(TitioNoticeCopy.body(for: TitioNoticeRenderItem(record: row), language: .en)),
                "thread_id": row.source.threadId.map(JSONValue.string) ?? .null,
                "request_id": row.source.requestId.map(JSONValue.string) ?? .null,
                "bot_id": row.source.botId.map(JSONValue.string) ?? .null,
                "conversation_id": row.source.conversationId.map(JSONValue.string) ?? .null,
                "options": .array((row.actions ?? []).enumerated().map { index, option in
                    .object([
                        "option_index": .number(Double(index)),
                        "action": .string(option.action.typeName),
                        "label": .string(option.label ?? TitioNoticeCopy.label(for: option.action, language: .en, botName: row.facts.botName)),
                    ])
                }),
            ])
        }
        return .object([
            "activity": activity,
            "workspaces": .array(workspaces.map {
                .object(["id": .string($0.id.value.uuidString.lowercased()), "name": .string($0.name), "cwd": .string($0.cwd)])
            }),
            "threads": .array(threads),
            "bots": .array(bots),
            "scheduled_tasks": .array(tasks),
            "bot_schedules": .array(botSchedules),
            "needs_you": .array(attention),
            "titio_bot_id": storedBots.first(where: { $0.handle == TitioBot.handle }).map { .string($0.id.value.uuidString.lowercased()) } ?? .null,
            "open_decisions": .array(openDecisions),
            "open_decisions_truncated": .bool(openCards.count > 200),
            "open_decision_count": .number(Double(try notices.openDecisionCount())),
            // Additive: iOS may render the Resources list; absent on older hosts.
            "resources": resources,
        ])
    }

    public func delegateHostBot(
        bot query: String,
        text: String,
        conversationID: BotConversationID?,
        callerThread: AgentThreadID,
        callerRun: AgentRunID
    ) async throws -> JSONValue {
        guard let ctx = context else { throw JSONRPCError.internalError }
        let raw = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = raw
            .trimmingCharacters(in: CharacterSet(charactersIn: "@")).lowercased()
        let bots = try ctx.botStore.list()
        let matches = bots.filter {
            if UUID(uuidString: key) != nil { return $0.id.value.uuidString.lowercased() == key }
            return $0.handle.lowercased() == key || (!raw.hasPrefix("@") && $0.name.lowercased() == key)
        }
        guard let bot = matches.first else {
            throw JSONRPCError(code: -32044, message: "No MacCode Bot named \(query).")
        }
        guard matches.count == 1 else {
            throw JSONRPCError(code: -32602, message: "More than one Bot matches \(query). Choose an id or handle: \(matches.map { "@\($0.handle)" }.sorted().joined(separator: ", ")).")
        }
        return try await sendHostBot(
            botID: bot.id, text: text, conversationID: conversationID,
            callerThread: callerThread, callerRun: callerRun
        )
    }

    private func hostWorkspace(named query: String, in ctx: AppContext) throws -> Workspace {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches = ctx.state.workspaces.values.filter {
            if UUID(uuidString: key) != nil { return $0.id.value.uuidString.lowercased() == key }
            return $0.name.lowercased() == key
        }
        guard let workspace = matches.first else {
            throw JSONRPCError(code: -32044, message: "No MacCode workspace named \(query).")
        }
        guard matches.count == 1 else {
            throw JSONRPCError(code: -32602, message: "More than one workspace is named \(query). Choose its workspace id.")
        }
        return workspace
    }

    /// `rc_schedule_once`: a one-time task asked for in conversation ("in 5
    /// minutes email my boss"). A Bot's run gets an active one-time routine of
    /// that Bot; an Agent App run gets a one-time Schedule Task in its
    /// workspace with the thread's model, effort, permission and run-as user.
    public func scheduleOnceHostTask(
        callerThread: AgentThreadID,
        clientRequestID: String?,
        request: HostScheduleOnceRequest
    ) async throws -> JSONValue {
        guard let ctx = context else { throw JSONRPCError.internalError }
        guard let thread = try ctx.threadRepo.get(id: callerThread) else {
            throw DefiniteMutationRejection(JSONRPCError(code: -32044, message: "This conversation no longer exists."))
        }
        let runAt = JSONValue.string(ISO8601DateFormatter().string(from: request.runAt))
        if let botID = thread.actor.botID ?? ctx.botStore.cachedBotID(linkedTo: callerThread) {
            var spec = BotScheduleSpec(frequency: .once, scheduledDate: request.runAt)
            if thread.provider.isSelectable {
                spec.provider = thread.provider
                spec.providerInstanceID = thread.providerInstanceId ?? thread.provider.rawValue
                spec.model = thread.model
                spec.reasoningEffort = thread.reasoningEffort
            }
            spec.permissionMode = thread.permissionMode
            let routine = BotRoutineDefinition(
                botID: botID,
                name: request.title,
                prompt: request.prompt,
                scheduleNote: spec.displayNote(),
                scheduleSpecJSON: spec.encodedJSON()
            )
            do {
                try ctx.botStore.saveRoutine(routine, enabled: true)
            } catch {
                throw DefiniteMutationRejection(JSONRPCError(code: -32602, message: String(describing: error)))
            }
            let paused = !SettingsStore(db: ctx.db).load().isBotAutonomyActive
            EventBus.shared.publish(kind: .botSchedulerUpdated, payload: .object([
                "source": .string("bot_routine"),
                "routine_id": .string(routine.id.value.uuidString.lowercased()),
                "bot_id": .string(botID.value.uuidString.lowercased()),
                "result": .string("scheduled"),
                "run_id": .null,
            ]))
            var result: [String: JSONValue] = [
                "kind": .string("bot_routine"),
                "task_id": .string(routine.id.value.uuidString.lowercased()),
                "bot_id": .string(botID.value.uuidString.lowercased()),
                "title": .string(request.title),
                "run_at": runAt,
                "enabled": .bool(true),
                "scheduler_paused": .bool(paused),
            ]
            if paused {
                result["warning"] = .string("Schedule Tasks are paused on this Mac, so this routine will not run until the user turns them back on.")
            }
            return .object(result)
        }
        let workspace: Workspace
        if let query = request.workspace {
            do { workspace = try hostWorkspace(named: query, in: ctx) } catch { throw DefiniteMutationRejection(error) }
        } else if let id = thread.workspaceId, let current = ctx.state.workspaces[id] {
            workspace = current
        } else {
            throw DefiniteMutationRejection(JSONRPCError(
                code: -32602,
                message: "This conversation has no workspace. Pass workspace with a workspace name or id."
            ))
        }
        let provider = thread.provider.isSelectable ? thread.provider : AgentProvider.defaultProvider
        var params: [String: JSONValue] = [
            "workspace_id": .string(workspace.id.value.uuidString),
            "title": .string(request.title),
            "prompt": .string(request.prompt),
            "provider": .string(provider.rawValue),
            "permission_mode": .string(thread.permissionMode.rawValue),
            "reasoning_effort": .string(thread.reasoningEffort.rawValue),
            "plan_mode": .bool(false),
            "frequencies": .array([.object([
                "frequency": .string(ScheduledTaskFrequency.once.rawValue),
                "scheduled_at": .number(request.runAt.timeIntervalSince1970),
            ])]),
            "time_zone": .string(TimeZone.current.identifier),
            "enabled": .bool(true),
        ]
        if provider == thread.provider {
            params["provider_instance_id"] = .string(thread.providerInstanceId ?? provider.rawValue)
            params["model"] = .string(thread.model)
        }
        if let user = thread.runAsUser?.shortName { params["run_as_user"] = .string(user) }
        if let clientRequestID { params["client_request_id"] = .string(clientRequestID) }
        let saved: JSONValue
        do {
            saved = try await saveScheduledTaskRemote(params: params)
        } catch {
            throw DefiniteMutationRejection(error)
        }
        var result = saved.objectValue ?? [:]
        result["task_id"] = result["task_id"] ?? result["id"] ?? .null
        result["kind"] = .string("scheduled_task")
        result["workspace"] = .string(workspace.name)
        result["run_at"] = runAt
        return .object(result)
    }

    public func runNextHostScheduledTask(workspace query: String, taskID: UUID?) throws -> JSONValue {
        guard let ctx = context else { throw JSONRPCError.internalError }
        let workspace = try hostWorkspace(named: query, in: ctx)
        let tasks = try ScheduledTaskStore(db: ctx.db).list().filter { $0.workspaceID == workspace.id }
        let task: ScheduledTask?
        if let taskID {
            task = tasks.first { $0.id == taskID }
        } else {
            task = tasks.filter(\.isEnabled).min { ($0.nextRunAt ?? .distantFuture) < ($1.nextRunAt ?? .distantFuture) }
        }
        guard let task else {
            throw JSONRPCError(code: -32044, message: "Workspace \(workspace.name) has no scheduled task to run.")
        }
        guard let scheduler = scheduledTaskScheduler else {
            throw JSONRPCError(code: -32045, message: "The in-app scheduler is not ready.")
        }
        let claim = try scheduler.claimAndRunNow(taskID: task.id)
        return .object([
            "run_id": .string(claim.run.id.uuidString.lowercased()),
            "task_id": .string(task.id.uuidString.lowercased()),
            "title": .string(task.title),
            "workspace": .string(workspace.name),
            "queued": .bool(true),
        ])
    }
}
