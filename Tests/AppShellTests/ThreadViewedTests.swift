import AppKit
import CoreModel
import Persistence
import XCTest
@testable import AppShell
@testable import Surfaces

/// What runs only for a reader (the progress sentence of a model) asks the router whether there is one.
@MainActor
final class ThreadViewedTests: XCTestCase {
    private final class Window: NSWindow {
        var isShown = true
        override var occlusionState: NSWindow.OcclusionState { isShown ? [.visible] : [] }
    }

    func test_aConversationIsViewedOnlyWhileItsChatIsOnScreen() async throws {
        let directory = NSTemporaryDirectory() + "RC2ThreadViewed-\(UUID().uuidString)"
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        let workspace = WorkspaceID()
        var thread = AgentThread(title: "t", provider: .distill, model: "m")
        thread.workspaceId = workspace
        try context.threadRepo.upsert(thread)
        let surface = AgentAppSurface(
            workspaceID: workspace, cwd: directory, coordinator: context.coordinator, threadRepo: context.threadRepo,
            messageRepo: context.messageRepo, initialThreadId: thread.id
        )
        defer { surface.close() }
        router.configureBotVMHooks(on: surface.viewModel)
        XCTAssertEqual(surface.viewModel.selectedThreadId, thread.id)
        XCTAssertFalse(router.isThreadViewed(thread.id), "not in a window yet")

        let window = Window(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let page = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        window.contentView = page
        surface.view.frame = page.bounds
        page.addSubview(surface.view)
        for _ in 0..<100 where !router.isThreadViewed(thread.id) {
            page.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(router.isThreadViewed(thread.id))
        XCTAssertFalse(router.isThreadViewed(AgentThreadID()))

        page.isHidden = true
        XCTAssertFalse(router.isThreadViewed(thread.id), "behind another tab")
        page.isHidden = false
        window.isShown = false
        XCTAssertFalse(router.isThreadViewed(thread.id), "the window is covered or minimized")
        window.isShown = true
        XCTAssertTrue(router.isThreadViewed(thread.id))
        surface.view.removeFromSuperview()
        XCTAssertFalse(router.isThreadViewed(thread.id), "the window shows another page")
    }
}
