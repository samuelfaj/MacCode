import CoreModel
import Persistence
import XCTest
@testable import AppShell
@testable import Persistence
@testable import SocketServer

@MainActor
final class NotificationCreateOffMainTests: XCTestCase {
    /// The notification INSERT is a FULL-sync, fullfsync commit. On the MainActor it froze
    /// MacCode for 1.2 s (hang-20261210T083738.488Z), so the row must be written off main
    /// and the `notification.created` event must only fire once that row exists.
    func testNotificationRowIsWrittenOffMainBeforeEventPublishes() async throws {
        let directory = (NSTemporaryDirectory() as NSString).appendingPathComponent("NotificationOffMain-\(UUID().uuidString)")
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        let workspace = try router.createWorkspace(name: "Notif", cwd: NSTemporaryDirectory())

        var insertOnMainFlags: [Bool] = []
        context.db.beforeStatementStepForTesting = { sql in
            if sql.contains("INSERT INTO notifications") { insertOnMainFlags.append(Thread.isMainThread) }
        }
        defer { context.db.beforeStatementStepForTesting = nil }

        var rowsSeenAtEvent: [Bool] = []
        let repo = NotificationRepository(db: context.db)
        let subscription = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            guard event.kind == "notification.created", let id = event.payload.objectValue?["id"]?.stringValue else { return }
            rowsSeenAtEvent.append((try? repo.get(id: id)) != nil)
        }
        defer { EventBus.shared.unsubscribe(subscription) }

        let id = try await router.notificationCreate(
            workspaceId: workspace.id,
            title: "Build finished",
            body: "zsh",
            category: "terminal"
        )

        XCTAssertEqual(insertOnMainFlags, [false], "The INSERT must not commit on the MainActor")
        XCTAssertEqual(rowsSeenAtEvent, [true], "The event must follow the committed row")
        XCTAssertEqual(try repo.get(id: id)?.title, "Build finished")
    }
}
