import XCTest
import AgentRuntime
import CoreModel
@testable import AppShell
@testable import Surfaces

/// Side chat tabs are temporary: they must not outlive their ephemeral thread
/// row, their parent thread, or a cleared view-model selection.
@MainActor
final class SideChatLifecycleTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AgentProvider.selectableForTesting = AgentProvider.allCases
    }

    override class func tearDown() {
        AgentProvider.selectableForTesting = nil
        super.tearDown()
    }

    private func makeRouter(_ dir: String) throws -> (AppContext, AppCommandRouter) {
        let ctx = try AppContext(channel: .debug, appSupportOverride: dir)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router
        return (ctx, router)
    }

    private func agentSurfaces(in workspace: WorkspaceID) -> [AgentAppSurface] {
        SurfaceRegistry.shared.all().compactMap { $0 as? AgentAppSurface }
            .filter { $0.viewModel.workspaceID == workspace }
    }

    private func closeAndUnregisterAgentSurfaces(workspace: WorkspaceID) {
        for surface in agentSurfaces(in: workspace) {
            surface.close()
            SurfaceRegistry.shared.unregister(surface.descriptor.id)
        }
    }

    private func layoutDescriptors(in node: LayoutNode) -> [SurfaceDescriptor] {
        switch node {
        case .pane(let pane): return pane.surfaces
        case .split(let split): return split.children.flatMap { layoutDescriptors(in: $0) }
        }
    }

    private func waitUntil(timeout: TimeInterval = 6, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    /// WHY: a restored layout still carrying a side chat descriptor whose ephemeral
    /// row is gone (launch sweep / closed elsewhere) used to recreate a normal agent
    /// tab bound to the dead id. It must be dropped instead.
    func test_restoreDropsSideChatTabWhoseEphemeralRowIsGone() throws {
        let dir = NSTemporaryDirectory() + "RC2SideLifecycleRestore-" + UUID().uuidString
        let missingSide = AgentThreadID()
        var workspaceId: WorkspaceID!
        do {
            let (ctx, router) = try makeRouter(dir)
            let ws = try router.createWorkspace(name: "SideRestore", cwd: NSTemporaryDirectory())
            workspaceId = ws.id
            let sideDesc = SurfaceDescriptor(
                type: .agentApp,
                title: "Side chat",
                iconName: "plus.circle",
                metadata: [
                    "workspace": ws.id.value.uuidString,
                    "selected_thread": missingSide.value.uuidString,
                    "side_thread": missingSide.value.uuidString,
                ]
            )
            try ctx.apply(.addSurface(ws.id, paneID: nil, descriptor: sideDesc))
            ctx.saveSnapshot()
            closeAndUnregisterAgentSurfaces(workspace: ws.id)
        }

        let (ctx2, router2) = try makeRouter(dir)
        defer { closeAndUnregisterAgentSurfaces(workspace: workspaceId) }
        router2.reinstantiateRestoredSurfaces()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let restored = agentSurfaces(in: workspaceId)
        XCTAssertEqual(restored.count, 1, "only the default agent tab restores; the dead side tab must be dropped")
        XCTAssertFalse(restored.contains(where: { $0.viewModel.selectedThreadId == missingSide }),
                       "no restored tab may bind to the deleted ephemeral id")
        let remaining = ctx2.state.workspaces[workspaceId].flatMap { layoutDescriptors(in: $0.layout) } ?? []
        XCTAssertFalse(remaining.contains(where: { $0.metadata["side_thread"] == missingSide.value.uuidString }),
                       "the dead side tab descriptor must be removed from the restored layout")
    }

    /// WHY: deleting a parent thread used to leave its ephemeral side threads and
    /// their side chat panes alive, pointing at a parent that no longer exists.
    func test_deletingParentDeletesSideThreadAndClosesSidePane() async throws {
        let (ctx, router) = try makeRouter(NSTemporaryDirectory() + "RC2SideLifecycleDelete-" + UUID().uuidString)
        let ws = try router.createWorkspace(name: "SideDelete", cwd: NSTemporaryDirectory())
        defer { closeAndUnregisterAgentSurfaces(workspace: ws.id) }
        let seeded = Set(agentSurfaces(in: ws.id).map { $0.descriptor.id })
        let main = try router.createAgentThread(workspace: ws.id, title: "Main", provider: .distill, model: "main-a", permissionMode: .supervised, reasoningEffort: .medium)
        let sourceDesc = try router.createSurface(workspace: ws.id, type: .agentApp, paneID: nil, title: "Agent App")
        let source = try XCTUnwrap(SurfaceRegistry.shared.surface(sourceDesc.id) as? AgentAppSurface)
        source.viewModel.selectThread(main.id)
        let side = AgentThread(workspaceId: ws.id, title: "Side chat", provider: .distill, model: "main-a", parentThreadId: main.id, isEphemeral: true)
        try ctx.threadRepo.upsert(side)
        router.openSideChatSplit(workspace: ws.id, sourceSurface: sourceDesc.id, threadId: side.id, seed: nil)
        let sidePane = try XCTUnwrap(agentSurfaces(in: ws.id).first(where: {
            !seeded.contains($0.descriptor.id) && $0.descriptor.id != sourceDesc.id
        }), "precondition: the side chat pane opened")
        XCTAssertEqual(sidePane.viewModel.selectedThreadId, side.id, "precondition: the pane shows the side thread")
        let sideSurfaceID = sidePane.descriptor.id

        try await router.deleteAgentThread(thread: main.id)

        XCTAssertNil(try ctx.threadRepo.get(id: side.id), "deleting a parent must delete its ephemeral side thread row")
        XCTAssertNil(SurfaceRegistry.shared.surface(sideSurfaceID), "the side chat pane must close with its parent")
        let remaining = ctx.state.workspaces[ws.id].flatMap { layoutDescriptors(in: $0.layout) } ?? []
        XCTAssertFalse(remaining.contains(where: { $0.id == sideSurfaceID }), "the closed side pane must leave the layout")
    }

    /// WHY: the pane close handler read the view model's live selection, so a side
    /// chat whose selection was cleared/changed leaked its ephemeral thread. The
    /// descriptor's side_thread metadata must drive the close instead.
    func test_closingSidePaneAfterSelectionClearedStillDeletesSideThread() async throws {
        let (ctx, router) = try makeRouter(NSTemporaryDirectory() + "RC2SideLifecycleClose-" + UUID().uuidString)
        let ws = try router.createWorkspace(name: "SideClose", cwd: NSTemporaryDirectory())
        defer { closeAndUnregisterAgentSurfaces(workspace: ws.id) }
        let seeded = Set(agentSurfaces(in: ws.id).map { $0.descriptor.id })
        let main = try router.createAgentThread(workspace: ws.id, title: "Main", provider: .distill, model: "main-a", permissionMode: .supervised, reasoningEffort: .medium)
        let sourceDesc = try router.createSurface(workspace: ws.id, type: .agentApp, paneID: nil, title: "Agent App")
        let source = try XCTUnwrap(SurfaceRegistry.shared.surface(sourceDesc.id) as? AgentAppSurface)
        source.viewModel.selectThread(main.id)
        let side = AgentThread(workspaceId: ws.id, title: "Side chat", provider: .distill, model: "main-a", parentThreadId: main.id, isEphemeral: true)
        try ctx.threadRepo.upsert(side)
        router.openSideChatSplit(workspace: ws.id, sourceSurface: sourceDesc.id, threadId: side.id, seed: nil)
        let sidePane = try XCTUnwrap(agentSurfaces(in: ws.id).first(where: {
            !seeded.contains($0.descriptor.id) && $0.descriptor.id != sourceDesc.id
        }), "precondition: the side chat pane opened")
        XCTAssertEqual(sidePane.viewModel.selectedThreadId, side.id, "precondition: the pane shows the side thread")

        // Selection moves away from the side thread; the descriptor still names it.
        sidePane.viewModel.selectThread(main.id)
        XCTAssertNotEqual(sidePane.viewModel.selectedThreadId, side.id, "precondition: selection was cleared off the side thread")
        sidePane.close()

        let deleted = await waitUntil { (try? ctx.threadRepo.get(id: side.id)) == nil }
        XCTAssertTrue(deleted, "closing the pane must delete the side thread from its side_thread metadata")
    }

    /// WHY: the router removes the side tab's layout node before the surface closes,
    /// so the close handler lost the side thread id and deleted the view model's
    /// current selection instead. Once the user moved that selection to a durable
    /// thread, the side chat leaked and the durable thread was at risk.
    func test_routerCloseSurfaceAfterSelectionMovedDeletesSideThreadOnly() async throws {
        let (ctx, router) = try makeRouter(NSTemporaryDirectory() + "RC2SideLifecycleRouterClose-" + UUID().uuidString)
        let ws = try router.createWorkspace(name: "SideRouterClose", cwd: NSTemporaryDirectory())
        defer { closeAndUnregisterAgentSurfaces(workspace: ws.id) }
        let seeded = Set(agentSurfaces(in: ws.id).map { $0.descriptor.id })
        let main = try router.createAgentThread(workspace: ws.id, title: "Main", provider: .distill, model: "main-a", permissionMode: .supervised, reasoningEffort: .medium)
        let sourceDesc = try router.createSurface(workspace: ws.id, type: .agentApp, paneID: nil, title: "Agent App")
        let source = try XCTUnwrap(SurfaceRegistry.shared.surface(sourceDesc.id) as? AgentAppSurface)
        source.viewModel.selectThread(main.id)
        let side = AgentThread(workspaceId: ws.id, title: "Side chat", provider: .distill, model: "main-a", parentThreadId: main.id, isEphemeral: true)
        try ctx.threadRepo.upsert(side)
        router.openSideChatSplit(workspace: ws.id, sourceSurface: sourceDesc.id, threadId: side.id, seed: nil)
        let sidePane = try XCTUnwrap(agentSurfaces(in: ws.id).first(where: {
            !seeded.contains($0.descriptor.id) && $0.descriptor.id != sourceDesc.id
        }), "precondition: the side chat pane opened")
        XCTAssertEqual(sidePane.viewModel.selectedThreadId, side.id, "precondition: the pane shows the side thread")
        let sideSurfaceID = sidePane.descriptor.id

        sidePane.viewModel.selectThread(main.id)
        XCTAssertNotEqual(sidePane.viewModel.selectedThreadId, side.id, "precondition: selection moved to the durable thread")
        try router.closeSurface(workspace: ws.id, surface: sideSurfaceID)

        let deleted = await waitUntil { (try? ctx.threadRepo.get(id: side.id)) == nil }
        XCTAssertTrue(deleted, "closing the side tab must delete its side thread, not the view model's current selection")
        XCTAssertNotNil(try ctx.threadRepo.get(id: main.id), "closing the side tab must never delete the durable thread the selection moved to")
    }
}
