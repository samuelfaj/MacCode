import XCTest
@testable import AppShell
import CoreModel
import Persistence
@testable import SocketServer

@MainActor
final class NotificationPetProjectionEventTests: XCTestCase {
    func test_notificationRPCMutationsPublishExactlyOneSafeRefreshEventEach() async throws {
        let directory = NSTemporaryDirectory() + "RC2NotificationPetRPC-\(UUID().uuidString)"
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        let workspace = try router.createWorkspace(name: "Pet", cwd: NSTemporaryDirectory())
        let dispatcher = JSONRPCDispatcher(router: router)
        var events: [EventBus.Event] = []
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind.hasPrefix("notification.") { events.append(event) }
        }
        defer { EventBus.shared.unsubscribe(token) }

        let created = await dispatcher.dispatch(JSONRPCRequest(
            jsonrpc: "2.0",
            id: .number(1),
            method: "notification.create",
            params: [
                "workspace_id": .string(workspace.id.value.uuidString),
                "title": .string("private prompt"),
                "body": .string("token=hunter2"),
                "category": .string(PetNotificationCategory.gitCompleted.rawValue)
            ]
        ))
        let id = try XCTUnwrap(created.result?.objectValue?["id"]?.stringValue)
        _ = await dispatcher.dispatch(JSONRPCRequest(
            jsonrpc: "2.0",
            id: .number(2),
            method: "notification.mark_read",
            params: ["id": .string(id)]
        ))
        _ = await dispatcher.dispatch(JSONRPCRequest(
            jsonrpc: "2.0",
            id: .number(3),
            method: "notification.dismiss",
            params: ["id": .string(id)]
        ))

        XCTAssertEqual(events.map(\.kind), [
            "notification.created", "notification.read", "notification.dismissed"
        ], "Each committed RPC mutation must have one canonical refresh event.")
        let encoded = events.map { String(describing: $0.payload) }.joined(separator: " ")
        XCTAssertFalse(encoded.contains("private prompt"))
        XCTAssertFalse(encoded.contains("hunter2"))
        XCTAssertTrue(encoded.contains(id))
    }

    func test_notificationMutationsPublishSafeProjectionRefreshEvents() async throws {
        let directory = NSTemporaryDirectory() + "RC2NotificationPet-\(UUID().uuidString)"
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        let workspace = try router.createWorkspace(name: "Pet", cwd: NSTemporaryDirectory())
        var events: [EventBus.Event] = []
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind.hasPrefix("notification.") { events.append(event) }
        }
        defer { EventBus.shared.unsubscribe(token) }

        let id = try await router.notificationCreate(
            workspaceId: workspace.id,
            title: "private prompt",
            body: "token=hunter2",
            category: PetNotificationCategory.gitCompleted.rawValue
        )
        let rows = try await router.notificationList(workspaceId: workspace.id, unreadOnly: true)
        let row = try XCTUnwrap(rows.first { $0["id"]?.stringValue == id })
        XCTAssertEqual(row["title"]?.stringValue, "private prompt")
        XCTAssertEqual(row["body"]?.stringValue, "token=hunter2", "Content belongs in the scoped read, not the shared refresh event")
        try router.notificationMarkRead(id: id)
        try router.notificationDismiss(id: id)

        XCTAssertEqual(events.map(\.kind), [
            "notification.created", "notification.read", "notification.dismissed"
        ])
        let encoded = events.map { String(describing: $0.payload) }.joined(separator: " ")
        XCTAssertFalse(encoded.contains("private prompt"))
        XCTAssertFalse(encoded.contains("hunter2"))
        XCTAssertTrue(encoded.contains(id))
    }

    func test_agentAttentionNotificationKeepsAgentSurfaceInPersistenceAndEvent() async throws {
        let directory = NSTemporaryDirectory() + "RC2AgentAttentionRPC-\(UUID().uuidString)"
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        let workspace = try router.createWorkspace(name: "Agent", cwd: NSTemporaryDirectory())
        let surfaceID = SurfaceID(UUID())
        var events: [EventBus.Event] = []
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind == "notification.created" { events.append(event) }
        }
        defer { EventBus.shared.unsubscribe(token) }

        let id = try await router.notificationCreate(
            workspaceId: workspace.id,
            surfaceId: surfaceID,
            title: "Agent input requested",
            body: "Review the active Agent thread",
            category: PetNotificationCategory.agentAttention.rawValue
        )

        let notification = try XCTUnwrap(
            NotificationRepository(db: context.db).list().first { $0.id == id }
        )
        XCTAssertEqual(notification.surfaceId, surfaceID)
        let payload = try XCTUnwrap(events.first?.payload.objectValue)
        XCTAssertEqual(payload["id"]?.stringValue, id)
        XCTAssertEqual(payload["surface_id"]?.stringValue, surfaceID.value.uuidString)
        XCTAssertEqual(payload["category"]?.stringValue, PetNotificationCategory.agentAttention.rawValue)
    }

    /// WHY: iOS rehydrates notifications through notification.list after a
    /// reconnect. The persisted row must expose the same Bot routing tuple as
    /// the completed mutation readback that produced notification.created.
    func testMacDispatchNotificationListMatchesCompletedReadbackOnReadLane() async throws {
        let directory = NSTemporaryDirectory() + "RC2BotAttentionNotification-\(UUID().uuidString)"
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        let authority = BotRemoteControlAuthority(
            db: context.db,
            store: context.botStore,
            settings: SettingsStore(db: context.db),
            appSupportDirectory: context.appSupportDirectory
        )
        let profileID = "ios-bot-profile"
        let hostID = "bot-host"
        try BotAttentionPushBindingStore(db: context.db).bind(
            profileID: profileID,
            hostID: hostID,
            deviceID: "ios-bot-device"
        )
        let created = try authority.dispatch(method: "bot.create", params: [
            "client_request_id": "notification-list-bot",
            "name": "List Bot",
        ])
        let botID = try XCTUnwrap(created["bot_id"] as? String)
        _ = try authority.dispatch(method: "bot.send", params: [
            "client_request_id": "notification-list-send",
            "host_id": hostID,
            "bot_id": botID,
            "text": "Finish for iOS",
        ])
        let stopped = try authority.dispatch(method: "bot.force_stop", params: [
            "client_request_id": "notification-list-stop",
            "host_id": hostID,
            "bot_id": botID,
        ])
        let readback = try XCTUnwrap(stopped["readback"] as? [String: Any])
        let notification = try XCTUnwrap(readback["notification"] as? [String: Any])
        let notificationID = try XCTUnwrap(notification["id"] as? String)
        AgentAppReadGateway.resetExecutionProbesForTesting()
        let rows = try await router.notificationList(workspaceId: nil, unreadOnly: false)
        XCTAssertGreaterThan(AgentAppReadGateway.readOffMainActorCountForTesting, 0)
        XCTAssertEqual(AgentAppReadGateway.readOnMainActorCountForTesting, 0)
        let listed = try XCTUnwrap(rows.first { $0["id"]?.stringValue == notificationID })
        for key in [
            "id", "title", "body", "category", "profile_id", "host_id",
            "attention_item_id", "notification_id", "bot_id", "source",
        ] {
            XCTAssertEqual(listed[key]?.stringValue, notification[key] as? String, key)
        }
        XCTAssertNil(listed["conversation_id"])
    }

    func test_serverFailureProjectionReopensStableRowAndPublishesSafeRefreshEvents() throws {
        let db = try SQLiteDB(path: ":memory:")
        try Schema.migrate(db)
        let repository = NotificationRepository(db: db)
        var events: [EventBus.Event] = []
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind.hasPrefix("notification.") { events.append(event) }
        }
        defer { EventBus.shared.unsubscribe(token) }

        let id = try AppDelegate.projectPetServerFailure(server: "rc2 socket", repository: repository)
        try AppDelegate.resolvePetServerFailure(server: "rc2 socket", repository: repository)
        _ = try AppDelegate.projectPetServerFailure(server: "rc2 socket", repository: repository)

        XCTAssertEqual(id, "pet.server-failure.rc2-socket")
        let unread = try XCTUnwrap(repository.list(unreadOnly: true).first)
        XCTAssertEqual(unread.id, id, "A recurring listener failure must become unread again after an earlier recovery.")
        XCTAssertEqual(unread.title, "Restore remote access")
        XCTAssertNil(unread.body, "Listener errors and addresses must never enter the Pet row.")
        XCTAssertEqual(events.map(\.kind), ["notification.created", "notification.read", "notification.created"])
        let encoded = events.map { String(describing: $0.payload) }.joined(separator: " ")
        XCTAssertTrue(encoded.contains(id))
        XCTAssertFalse(encoded.contains("socket error"))
    }

    func test_petBulkClearUsesCanonicalMutationEventsForEveryChangedRow() async throws {
        let directory = NSTemporaryDirectory() + "RC2PetReadSync-\(UUID().uuidString)"
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        let workspace = try router.createWorkspace(name: "Pet", cwd: NSTemporaryDirectory())
        var thread = try router.createAgentThread(
            workspace: workspace.id,
            title: "finished",
            provider: .codex,
            model: "fake-model",
            permissionMode: .supervised,
            reasoningEffort: .medium
        )
        thread.status = .completed
        thread.hasUnread = true
        try context.threadRepo.upsert(thread)
        let notificationID = try await router.notificationCreate(
            workspaceId: workspace.id,
            title: "safe stored title",
            body: nil,
            category: PetNotificationCategory.gitCompleted.rawValue
        )
        var events: [EventBus.Event] = []
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind == "agent.thread.read" || event.kind == "notification.read" {
                events.append(event)
            }
        }
        defer { EventBus.shared.unsubscribe(token) }
        let store = PetAttentionStore(
            threadRepository: context.threadRepo,
            callbackRepository: context.providerPendingCallbackRepo,
            notificationRepository: NotificationRepository(db: context.db),
            markAgentThreadRead: { try router.markAgentThreadRead(thread: $0) },
            markNotificationRead: { try router.notificationMarkRead(id: $0) }
        )

        XCTAssertEqual(try store.markAllRead(), 2)

        XCTAssertEqual(events.map(\.kind), ["agent.thread.read", "notification.read"])
        XCTAssertFalse(try XCTUnwrap(context.threadRepo.get(id: thread.id)).hasUnread)
        XCTAssertNotNil(try XCTUnwrap(
            NotificationRepository(db: context.db).list().first { $0.id == notificationID }
        ).readAt)
    }
}

/// Titio hub + paired phone alerts: the phone skips its own local
/// notification only for notices that Titio's push really delivers.
@MainActor
final class TitioNoticeKeyEventTests: XCTestCase {
    func test_withoutAPushTargetTheEventCarriesNoTitioKeySoThePhoneStillAlerts() async throws {
        // WHY: iOS drops its local notification when notification.created has
        // titio_notice_key. Without a signed-in, subscribed account and a
        // registered push target no Titio push goes out, so the key would
        // leave that phone with no alert at all.
        let directory = NSTemporaryDirectory() + "RC2TitioKey-\(UUID().uuidString)"
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        context.titioNoticeCenter.start(subscribeToEvents: false)
        XCTAssertTrue(context.titioNoticeCenter.isEnabled(SettingsStore(db: context.db).load()))
        XCTAssertFalse(context.privateNotificationBridge.hasAlertPushTarget)
        var events: [EventBus.Event] = []
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind == "notification.created" { events.append(event) }
        }
        defer { EventBus.shared.unsubscribe(token) }

        _ = try await router.notificationCreate(workspaceId: nil, title: "Deploy", body: "done", category: nil)

        XCTAssertEqual(events.count, 1)
        XCTAssertNil(events.first?.payload.objectValue?["titio_notice_key"])
        XCTAssertNil(events.first?.payload.objectValue?["title"], "Refresh events must not expose private notification text.")
        XCTAssertNil(events.first?.payload.objectValue?["body"])
        XCTAssertEqual(events.first?.payload.objectValue?["soundEnabled"], .bool(false))
    }
}
