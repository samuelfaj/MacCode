import XCTest
@testable import AppShell
@testable import AgentRuntime
@testable import CoreModel
@testable import SocketServer
@testable import Surfaces
import Persistence

/// Deleting a conversation through the router (workspace sidebar "Delete…", Bot Desk,
/// group rooms, `agent.thread.delete`) must tell every open Agent App tab and every
/// paired client, exactly once.
///
/// WHY: open tabs and the iPhone learn about a deletion only from the thread lifecycle
/// event. The router deleted the row without publishing it, so a tab that had the
/// conversation open kept the deleted thread on screen (rail row, transcript, composer,
/// goal) and the iPhone kept listing it, until something else reloaded the list.
@MainActor
final class RouterThreadDeletionLifecycleTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AgentProvider.selectableForTesting = AgentProvider.allCases
    }

    override class func tearDown() {
        AgentProvider.selectableForTesting = nil
        super.tearDown()
    }

    private func closeAndUnregisterAgentSurfaces(workspace: WorkspaceID) {
        for s in SurfaceRegistry.shared.all() {
            if let a = s as? AgentAppSurface, a.viewModel.workspaceID == workspace {
                a.close()
                SurfaceRegistry.shared.unregister(a.descriptor.id)
            }
        }
    }

    private func openTab(_ name: String) throws -> (AppContext, AppCommandRouter, WorkspaceID, AgentAppSurface) {
        let dir = NSTemporaryDirectory() + "RC2RouterDelete-" + UUID().uuidString
        let ctx = try AppContext(channel: .debug, appSupportOverride: dir)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router
        let workspace = try router.createWorkspace(name: name, cwd: NSTemporaryDirectory())
        let tab = try XCTUnwrap(SurfaceRegistry.shared.all().compactMap { $0 as? AgentAppSurface }
            .first { $0.viewModel.workspaceID == workspace.id })
        return (ctx, router, workspace.id, tab)
    }

    /// The tab's own list reload fails, as a busy store can, so only the router's
    /// deletion notice can take the row off the tab; production reloads are coalesced
    /// and off the interaction turn anyway.
    private func failListReloads(_ tab: AgentAppSurface) {
        tab.viewModel.setReloadThreadListForTesting {
            throw NSError(domain: "RouterThreadDeletionLifecycleTests.listReload", code: 1)
        }
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    func test_deletingTheOpenConversationThroughTheRouterClosesItInTheTabAndTellsClientsOnce() async throws {
        let (ctx, router, workspace, tab) = try openTab("ROUTER-DELETE-ONE")
        defer { closeAndUnregisterAgentSurfaces(workspace: workspace) }
        let victim = AgentThread(workspaceId: workspace, title: "deleted from the sidebar", provider: .codex, model: "m")
        try ctx.threadRepo.upsert(victim)
        tab.viewModel.reloadThreads()
        tab.viewModel.selectThread(victim.id, markRead: false)
        await tab.viewModel.waitForSelectThreadHydrationForTesting()
        XCTAssertEqual(tab.viewModel.selectedThreadId, victim.id, "precondition: the tab shows the conversation")

        var events: [String] = []
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind == "agent.thread.deleted" {
                events.append(event.payload.objectValue?["thread_id"]?.stringValue ?? "")
            }
        }
        defer { EventBus.shared.unsubscribe(token) }
        failListReloads(tab)
        defer { tab.viewModel.setReloadThreadListForTesting(nil) }

        try await router.deleteAgentThread(thread: victim.id)
        try await settle { tab.viewModel.selectedThreadId == nil && !events.isEmpty }

        XCTAssertNil(tab.viewModel.selectedThreadId, "the open tab must leave the deleted conversation")
        XCTAssertFalse(tab.viewModel.threads.contains { $0.id == victim.id }, "the rail must drop the deleted row")
        XCTAssertEqual(events, [victim.id.value.uuidString], "paired clients hear about the deletion once")
    }

    func test_deletingSeveralConversationsThroughTheRouterTellsTabsAndClientsOnce() async throws {
        let (ctx, router, workspace, tab) = try openTab("ROUTER-DELETE-MANY")
        defer { closeAndUnregisterAgentSurfaces(workspace: workspace) }
        let first = AgentThread(workspaceId: workspace, title: "group room one", provider: .codex, model: "m")
        let second = AgentThread(workspaceId: workspace, title: "group room two", provider: .codex, model: "m")
        try ctx.threadRepo.upsert(first)
        try ctx.threadRepo.upsert(second)
        tab.viewModel.reloadThreads()
        tab.viewModel.selectThread(first.id, markRead: false)
        await tab.viewModel.waitForSelectThreadHydrationForTesting()
        XCTAssertEqual(tab.viewModel.selectedThreadId, first.id)

        var events: [[String]] = []
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind == "agent.thread.deleted_many" {
                events.append(event.payload.objectValue?["thread_ids"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            }
        }
        defer { EventBus.shared.unsubscribe(token) }
        failListReloads(tab)
        defer { tab.viewModel.setReloadThreadListForTesting(nil) }

        try await router.deleteAgentThreads([first.id, second.id])
        try await settle { tab.viewModel.selectedThreadId == nil && !events.isEmpty }

        XCTAssertNil(tab.viewModel.selectedThreadId)
        XCTAssertFalse(tab.viewModel.threads.contains { $0.id == first.id || $0.id == second.id })
        XCTAssertEqual(events.map(Set.init), [Set([first.id.value.uuidString, second.id.value.uuidString])])
    }

    /// An iPhone delete arrives as `agent.thread.delete`; the event now comes from the
    /// router, so the RPC must not publish a second copy.
    func test_deletingOverRPCClosesTheOpenTabAndPublishesOnce() async throws {
        let (ctx, router, workspace, tab) = try openTab("ROUTER-DELETE-RPC")
        defer { closeAndUnregisterAgentSurfaces(workspace: workspace) }
        let victim = AgentThread(workspaceId: workspace, title: "deleted from the iPhone", provider: .codex, model: "m")
        try ctx.threadRepo.upsert(victim)
        tab.viewModel.reloadThreads()
        tab.viewModel.selectThread(victim.id, markRead: false)
        await tab.viewModel.waitForSelectThreadHydrationForTesting()
        XCTAssertEqual(tab.viewModel.selectedThreadId, victim.id)

        var events: [String] = []
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind == "agent.thread.deleted" {
                events.append(event.payload.objectValue?["thread_id"]?.stringValue ?? "")
            }
        }
        defer { EventBus.shared.unsubscribe(token) }
        failListReloads(tab)
        defer { tab.viewModel.setReloadThreadListForTesting(nil) }

        let response = await JSONRPCDispatcher(router: router).dispatch(JSONRPCRequest(
            jsonrpc: "2.0", id: .number(1), method: "agent.thread.delete",
            params: ["thread_id": .string(victim.id.value.uuidString)]
        ))
        XCTAssertNil(response.error)
        try await settle { tab.viewModel.selectedThreadId == nil && !events.isEmpty }

        XCTAssertNil(tab.viewModel.selectedThreadId)
        XCTAssertEqual(events, [victim.id.value.uuidString])
    }

    /// `agent.thread.delete_many` keeps its wire kind even for one thread: clients
    /// that asked for a batch hear `agent.thread.deleted_many` once.
    func test_batchRPCWithOneThreadStillPublishesTheBatchKindOnce() async throws {
        let (ctx, router, workspace, tab) = try openTab("ROUTER-DELETE-RPC-BATCH")
        defer { closeAndUnregisterAgentSurfaces(workspace: workspace) }
        let victim = AgentThread(workspaceId: workspace, title: "batch of one", provider: .codex, model: "m")
        try ctx.threadRepo.upsert(victim)
        tab.viewModel.reloadThreads()

        var kinds: [String] = []
        let token = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind.hasPrefix("agent.thread.deleted") { kinds.append(event.kind) }
        }
        defer { EventBus.shared.unsubscribe(token) }

        let response = await JSONRPCDispatcher(router: router).dispatch(JSONRPCRequest(
            jsonrpc: "2.0", id: .number(1), method: "agent.thread.delete_many",
            params: ["thread_ids": .array([.string(victim.id.value.uuidString)])]
        ))
        XCTAssertNil(response.error)
        try await settle { !kinds.isEmpty }

        XCTAssertEqual(kinds, ["agent.thread.deleted_many"])
        XCTAssertNil(try ctx.threadRepo.get(id: victim.id))
    }
}
