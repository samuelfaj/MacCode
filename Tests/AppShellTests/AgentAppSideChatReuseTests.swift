import XCTest
import AgentRuntime
import CoreModel
@testable import AppShell
@testable import Surfaces

/// `/side` from an Agent App tab while its side pane is open reuses that pane.
/// The replaced side thread must be closed and the pane's close must delete the
/// current side thread exactly once, so no ephemeral thread or provider fork is
/// left behind until the next launch.
@MainActor
final class AgentAppSideChatReuseTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AgentProvider.selectableForTesting = AgentProvider.allCases
    }

    override class func tearDown() {
        AgentProvider.selectableForTesting = nil
        super.tearDown()
    }

    private func makeRouter() throws -> (AppContext, AppCommandRouter) {
        let dir = NSTemporaryDirectory() + "RC2SideReuse-" + UUID().uuidString
        let ctx = try AppContext(channel: .debug, appSupportOverride: dir)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router
        return (ctx, router)
    }

    private func agentSurfaces(in workspace: WorkspaceID) -> [AgentAppSurface] {
        SurfaceRegistry.shared.all().compactMap { $0 as? AgentAppSurface }
            .filter { $0.viewModel.workspaceID == workspace }
    }

    private func waitUntil(timeout: TimeInterval = 6, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    func test_reusingTheSidePaneClosesTheReplacedSideThreadAndClosesTheCurrentOneOnce() async throws {
        // WHY: a second /side from the same tab used to bind the open side pane to
        // a new thread without closing the old one, so the first ephemeral thread
        // and its provider fork stayed until the next launch. Closing the pane then
        // deleted only the current thread, and each reuse stacked another close
        // handler, so the same thread could be compensated more than once.
        let (ctx, router) = try makeRouter()
        let ws = try router.createWorkspace(name: "SideReuse", cwd: NSTemporaryDirectory())
        // createWorkspace seeds its own agent tab; only the surfaces made below are under test.
        let seeded = Set(agentSurfaces(in: ws.id).map { $0.descriptor.id })
        let adapter = ForkingDeskAdapter(inner: OneShotProviderAdapter(runner: ControlledBotHandoffRunner(provider: .distill)))
        ctx.coordinator.replaceProviderAdapter(.distill, adapter: adapter)
        let main = try router.createAgentThread(workspace: ws.id, title: "Main", provider: .distill, model: "main-a", permissionMode: .supervised, reasoningEffort: .medium)
        let sourceDesc = try router.createSurface(workspace: ws.id, type: .agentApp, paneID: nil, title: "Agent App")
        let source = try XCTUnwrap(SurfaceRegistry.shared.surface(sourceDesc.id) as? AgentAppSurface)
        source.viewModel.selectThread(main.id)
        defer {
            for surface in agentSurfaces(in: ws.id) {
                surface.close()
                SurfaceRegistry.shared.unregister(surface.descriptor.id)
            }
        }
        func sidePanes() -> [AgentAppSurface] {
            agentSurfaces(in: ws.id).filter { !seeded.contains($0.descriptor.id) && $0.descriptor.id != sourceDesc.id }
        }

        let first = try await router.sideAgentThread(sourceThreadId: main.id, text: nil)
        router.openSideChatSplit(workspace: ws.id, sourceSurface: sourceDesc.id, threadId: first.id, seed: nil)
        let second = try await router.sideAgentThread(sourceThreadId: main.id, text: nil)
        router.openSideChatSplit(workspace: ws.id, sourceSurface: sourceDesc.id, threadId: second.id, seed: nil)

        let firstClosed = await waitUntil { (try? ctx.threadRepo.get(id: first.id)) == nil }
        XCTAssertTrue(firstClosed, "the replaced side thread must be deleted when the pane rebinds, not left until launch")
        XCTAssertNotNil(try ctx.threadRepo.get(id: second.id), "the shown side chat keeps its thread")
        let panes = sidePanes()
        XCTAssertEqual(panes.count, 1, "reuse keeps one side pane")
        XCTAssertEqual(panes.first?.viewModel.selectedThreadId, second.id)

        let side = try XCTUnwrap(panes.first)
        side.close()
        let secondClosed = await waitUntil { (try? ctx.threadRepo.get(id: second.id)) == nil }
        XCTAssertTrue(secondClosed, "closing the side pane deletes the current side thread")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(adapter.compensatedChildIDs, [first.id, second.id], "each side thread's provider fork is compensated once: the replaced one on reuse, the current one on pane close")
    }
}
