import XCTest
import CoreModel
import SocketServer
import Persistence
@testable import AppShell

@MainActor
final class FilesStateEditEchoTests: XCTestCase {
    func test_localPatchStateEcho_isMarkedAsThisMac() throws {
        // WHY: FilesSurface reveals state.selected_path for every files.state.updated event not
        // marked mac-local. A this-Mac patch echo marked mac-host carries the pre-switch selection
        // and bounces the user's file switch back to the file they just left.
        let directory = NSTemporaryDirectory() + "RC2FilesStateEcho-" + UUID().uuidString
        let root = directory + "/root"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try "first".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        defer {
            FileEditSessionStore.shared.resetForTests()
            try? FileManager.default.removeItem(atPath: directory)
        }

        let workspace = try router.createWorkspace(name: "W", cwd: root)
        let files = try router.createSurface(workspace: workspace.id, type: .files, paneID: nil, title: "Files")
        let opened = try XCTUnwrap(router.filesEditOpen(surface: files.id, path: "a.txt").objectValue)
        let sessionID = try XCTUnwrap(opened["session_id"]?.stringValue)
        let draftRevision = try XCTUnwrap(opened["draft_revision"]?.intValue)

        var stateEvents: [EventBus.Event] = []
        let token = EventBus.shared.subscribe(since: nil, asynchronous: false) { event in
            if event.kind == "files.state.updated" { stateEvents.append(event) }
        }
        defer { EventBus.shared.unsubscribe(token) }

        _ = try router.filesEditApplyPatch(
            sessionID: sessionID,
            baseDraftRevision: draftRevision,
            rangeLocation: 5,
            rangeLength: 0,
            replacement: "!",
            deviceID: "mac-local"
        )

        let echo = try XCTUnwrap(stateEvents.last, "the patch must publish a files.state.updated echo")
        XCTAssertEqual(echo.payload.objectValue?["updated_by_device"]?.stringValue, "mac-local",
            "a patch from this Mac must echo as mac-local so the editor does not reveal its stale selected_path")
    }
}
