import AppKit
import XCTest
import CoreModel
import Surfaces
@testable import AppShell

/// Focus-follows-click: clicking a pane's content area must route a
/// focusPane command so Cmd+W / Cmd+D act on the correct pane.
///
/// The tests of the pure `PaneTabsView.focusPaneCommand` seam need no
/// AppKit window. The seam is the smallest unit
/// that can be wrong: if it returns nil when it should return a target
/// (or vice-versa), Cmd+W will close the wrong pane's tab.
@MainActor
final class PaneFocusFollowsClickTests: XCTestCase {

    /// Keeps its clicks, as a terminal does.
    private final class KeepsClicks: NSView {
        var takesFirstClick = true
        var clicks = 0
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { takesFirstClick }
        override func mouseDown(with event: NSEvent) { clicks += 1 }
        override func rightMouseDown(with event: NSEvent) { clicks += 1 }
    }

    func test_aClickIntoTheContentOfAPaneMakesItTheFocusedOne() throws {
        // WHY: the content of a pane keeps the click, so the pane never heard of it, and the one that was focused before
        // stayed it. Cmd+W then closed its tab, with a running shell, instead of the one in which the user was typing.
        let support = NSTemporaryDirectory() + "RC2PaneClick-" + UUID().uuidString
        let context = try AppContext(channel: .debug, appSupportOverride: support)
        let router = AppCommandRouter(context: context)
        context.router = router
        let controller = MainWindowController(context: context, router: router)
        router.windowController = controller
        controller.window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 720), display: false)
        controller.window.animationBehavior = .none
        controller.window.orderFront(nil)
        defer {
            controller.window.orderOut(nil)
            for surface in SurfaceRegistry.shared.all() { surface.close(); SurfaceRegistry.shared.unregister(surface.descriptor.id) }
            try? FileManager.default.removeItem(atPath: support)
        }
        let ws = try router.createWorkspace(name: "click", cwd: NSTemporaryDirectory())
        func workspace() throws -> Workspace { try XCTUnwrap(context.state.workspaces[ws.id]) }
        let left = try XCTUnwrap(workspace().layout.paneIDs().first)
        let hidden = try XCTUnwrap(workspace().layout.find(paneID: left)?.surfaces.first)
        let front = try router.createSurface(workspace: ws.id, type: .agentApp, paneID: left, title: nil)
        let other = try router.splitPane(workspace: ws.id, paneID: left, direction: .right, surfaceType: .files, title: nil)
        let right = try XCTUnwrap(workspace().focusedPaneID)
        XCTAssertNotEqual(left, right)
        // From a pane without an Agent App, the sidebar and the command palette take the tab that is seen.
        XCTAssertEqual(router.preferredAgentAppSurface(in: ws.id)?.descriptor.id, front.id)

        controller.refreshFromState()
        controller.flushPendingRefresh()
        controller.window.contentView?.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(SurfaceRegistry.shared.surface(front.id)).view
        XCTAssertTrue(view.window === controller.window)
        let content = KeepsClicks(frame: view.frame)
        try XCTUnwrap(view.superview).addSubview(content)
        func event(_ kind: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: controller.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        // The window of a test is never the key window. Here the test says whether it is one. AppKit asks the system instead,
        // so in the round with the window in front the content gets no click; in the app it does.
        var isKey = true
        let getter = try XCTUnwrap(class_getInstanceMethod(NSWindow.self, #selector(getter: NSWindow.isKeyWindow)))
        let answer: @convention(block) (AnyObject) -> Bool = { _ in isKey }
        let original = method_setImplementation(getter, imp_implementationWithBlock(answer))
        defer { method_setImplementation(getter, original) }

        let middle = content.convert(NSPoint(x: content.bounds.midX, y: content.bounds.midY), to: nil)
        let edge = NSPoint(x: controller.window.frame.width - 1, y: middle.y)
        try router.focusPane(workspace: ws.id, pane: left)
        // Not with `sendEvent`: the resize that the press begins would wait for the mouse.
        try XCTUnwrap(controller.window as? InteractiveTitlebarWindow).focusPane(under: event(.leftMouseDown, at: edge))
        XCTAssertEqual(try workspace().focusedPaneID, left, "a press at the edge of the right pane, which resizes the window")

        for (name, kind, inFront, takesFirstClick, clicks, focused) in [
            ("a click into the window in front", NSEvent.EventType.leftMouseDown, true, false, 0, left),
            ("a click that only brings the window to the front", .leftMouseDown, false, false, 0, right),
            ("the same on a view that takes it", .leftMouseDown, false, true, 1, left),
            ("a right click", .rightMouseDown, false, false, 1, left),
        ] {
            try router.focusPane(workspace: ws.id, pane: right)
            (isKey, content.takesFirstClick, content.clicks) = (inFront, takesFirstClick, 0)
            controller.window.sendEvent(try event(kind, at: middle))
            XCTAssertEqual(content.clicks, clicks, name)
            XCTAssertEqual(try workspace().focusedPaneID, focused, name)
        }
        XCTAssertTrue(controller.closeFocusedSurface(in: controller.window))
        XCTAssertEqual(try workspace().layout.find(paneID: right)?.surfaces.map(\.id), [other.id])
        XCTAssertEqual(try workspace().layout.find(paneID: left)?.surfaces.map(\.id), [hidden.id])
    }

    // MARK: - focusPaneCommand pure resolver

    /// Clicking into an unfocused pane must yield a focus command.
    /// If it returns nil, the click is silently ignored and focus stays
    /// on the wrong pane, breaking every keyboard shortcut that uses
    /// focusedPaneID.
    func test_focusPaneCommand_returnsTarget_whenPaneIsNotFocused() {
        let workspace = WorkspaceID()
        let clickedPane = PaneID()
        let otherPane = PaneID()

        let result = PaneTabsView.focusPaneCommand(
            currentFocusedPaneID: otherPane,
            paneID: clickedPane,
            workspaceID: workspace
        )

        XCTAssertNotNil(result,
            "clicking an unfocused pane must produce a focus command; nil means " +
            "the click is dropped and keyboard shortcuts keep targeting the wrong pane")
        XCTAssertEqual(result?.pane, clickedPane,
            "the focus command must name the clicked pane, not the previously focused one")
        XCTAssertEqual(result?.workspace, workspace,
            "the focus command must carry the correct workspace so the reducer updates the right workspace state")
    }

    /// Clicking the pane that is already focused must return nil so the
    /// router skips a redundant state write. A non-nil return here would
    /// trigger unnecessary reconcile / refreshFromState cycles on every
    /// click inside the active pane.
    func test_focusPaneCommand_returnsNil_whenPaneAlreadyFocused() {
        let workspace = WorkspaceID()
        let pane = PaneID()

        let result = PaneTabsView.focusPaneCommand(
            currentFocusedPaneID: pane,
            paneID: pane,
            workspaceID: workspace
        )

        XCTAssertNil(result,
            "clicking the already-focused pane must be a no-op; a non-nil result " +
            "would cause redundant state mutations on every click inside the active pane")
    }

    /// When no pane is focused yet (nil currentFocusedPaneID), a click
    /// into any pane must produce a focus command. This covers the fresh
    /// workspace case before any pane has been explicitly focused.
    func test_focusPaneCommand_returnsTarget_whenNoCurrentFocus() {
        let workspace = WorkspaceID()
        let clickedPane = PaneID()

        let result = PaneTabsView.focusPaneCommand(
            currentFocusedPaneID: nil,
            paneID: clickedPane,
            workspaceID: workspace
        )

        XCTAssertNotNil(result,
            "with no prior focused pane, the first click must establish focus so " +
            "Cmd+W targets the correct pane immediately")
        XCTAssertEqual(result?.pane, clickedPane)
        XCTAssertEqual(result?.workspace, workspace)
    }

    /// The focused-pane check compares IDs by value, not by reference.
    /// Two distinct PaneID values that are equal must be treated as the
    /// same pane so round-tripping through serialization stays idempotent.
    func test_focusPaneCommand_idempotent_acrossDistinctObjectsWithSameID() {
        let rawUUID = UUID()
        let workspace = WorkspaceID()
        let focused = PaneID(rawUUID)
        let clicked = PaneID(rawUUID)  // same underlying UUID, different object

        let result = PaneTabsView.focusPaneCommand(
            currentFocusedPaneID: focused,
            paneID: clicked,
            workspaceID: workspace
        )

        XCTAssertNil(result,
            "equal PaneIDs with different Swift object identity must still be treated " +
            "as already-focused so deserialized state does not trigger spurious focus mutations")
    }

    // MARK: - focusPane router method

    /// focusPane is a no-op when the pane is already focused.
    /// A redundant state mutation here would trigger unnecessary UI rebuilds.
    func test_focusPane_isNoOp_whenPaneAlreadyFocused() throws {
        let tmp = NSTemporaryDirectory() + "RC2FocusPaneTest-" + UUID().uuidString
        let ctx = try AppContext(channel: .debug, appSupportOverride: tmp)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router

        let ws = try router.createWorkspace(name: "focus-noop", cwd: NSTemporaryDirectory())
        guard case .pane(let pane) = ws.layout else { return XCTFail("expected single pane") }

        // The workspace already points focusedPaneID at the only pane.
        let before = ctx.state.workspaces[ws.id]?.focusedPaneID

        XCTAssertNoThrow(
            try router.focusPane(workspace: ws.id, pane: pane.id),
            "focusPane on the already-focused pane must not throw"
        )

        let after = ctx.state.workspaces[ws.id]?.focusedPaneID
        XCTAssertEqual(before, after,
            "no-op focusPane must not change focusedPaneID, avoiding unnecessary reconcile cycles")
    }

    /// focusPane updates focusedPaneID when targeting an unfocused pane.
    /// This is the live path that makes Cmd+W close the right pane's tab.
    func test_focusPane_updatesFocusedPaneID_whenPaneChanges() throws {
        let tmp = NSTemporaryDirectory() + "RC2FocusPaneSwitch-" + UUID().uuidString
        let ctx = try AppContext(channel: .debug, appSupportOverride: tmp)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router

        let ws = try router.createWorkspace(name: "focus-switch", cwd: NSTemporaryDirectory())
        guard case .pane(let pane) = ws.layout else { return XCTFail("expected single pane") }

        // Split to get a second pane.
        let ptv = PaneTabsView(pane: pane, router: router)
        XCTAssertNotNil(ptv.performSplit(.right, type: .browser, title: "browser"))

        let updated = try XCTUnwrap(ctx.state.workspaces[ws.id])
        guard case .split(let split) = updated.layout,
              let secondPaneID = split.children.last?.paneIDs().first else {
            return XCTFail("expected two-pane split after performSplit")
        }

        // Simulate clicking the second pane's content area.
        try router.focusPane(workspace: ws.id, pane: secondPaneID)

        let final = try XCTUnwrap(ctx.state.workspaces[ws.id])
        XCTAssertEqual(final.focusedPaneID, secondPaneID,
            "clicking the right pane must update focusedPaneID so Cmd+W closes " +
            "the right-pane tab instead of the left-pane tab")
    }
}
