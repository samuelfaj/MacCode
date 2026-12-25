import AppKit
import XCTest
@testable import AgentRuntime
@testable import AppShell
@testable import CoreModel
@testable import Surfaces
import Persistence

@MainActor
final class CommandPaletteAgentCommandTests: XCTestCase {
    private struct Fixture {
        let context: AppContext
        let router: AppCommandRouter
        let workspace: WorkspaceID
        let palette: CommandPalette
        let tabs: [AgentAppSurface]
    }

    /// A workspace with `count` Agent App tabs. A new workspace has one already.
    private func makeFixture(tabs count: Int) throws -> Fixture {
        let root = NSTemporaryDirectory() + "RC2PaletteAgent-" + UUID().uuidString
        let cwd = root + "-cwd"
        try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
        let context = try AppContext(channel: .debug, appSupportOverride: root)
        let router = AppCommandRouter(context: context)
        context.router = router
        let workspace = try router.createWorkspace(name: "palette", cwd: cwd).id
        func tabsOfTheWorkspace() -> [AgentAppSurface] {
            SurfaceRegistry.shared.all().compactMap { $0 as? AgentAppSurface }.filter { $0.viewModel.workspaceID == workspace }
        }
        while tabsOfTheWorkspace().count < count {
            _ = try router.createSurface(workspace: workspace, type: .agentApp, paneID: nil, title: nil)
        }
        let tabs = tabsOfTheWorkspace()
        XCTAssertEqual(tabs.count, count)
        addTeardownBlock { @MainActor in
            for tab in tabs { tab.close(); SurfaceRegistry.shared.unregister(tab.descriptor.id) }
            for folder in [root, cwd] { try? FileManager.default.removeItem(atPath: folder) }
        }
        return Fixture(context: context, router: router, workspace: workspace, palette: CommandPalette(router: router), tabs: tabs)
    }

    /// Fills the palette's list and runs one of its rows, as Return and a double click do. Gives back what the row says.
    @discardableResult
    private func run(_ id: String, in palette: CommandPalette, whileOpen: () -> Void = {}) throws -> [String] {
        palette.rebuildCommands()
        func find(_ view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap(find).first
        }
        let table = try XCTUnwrap(palette.window.contentView.flatMap(find))
        let row = try XCTUnwrap(palette.commandIDsForTesting.firstIndex(of: id), "no row \(id)")
        table.selectRowIndexes([row], byExtendingSelection: false)
        func labels(_ view: NSView) -> [String] {
            ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
        }
        let texts = palette.tableView(table, viewFor: nil, row: row).map(labels) ?? []
        whileOpen()
        _ = (table.target as? NSObject)?.perform(table.doubleAction)
        XCTAssertEqual(palette.lastExecutedCommandID, id)
        return texts
    }

    func test_agentCommandsActOnTheTabInFront() throws {
        // WHY: the palette took any Agent App tab of the workspace. With two of them, New Thread and the model went to a tab
        // that is not seen, or not, from one launch of MacCode to the next.
        let f = try makeFixture(tabs: 2)
        for (front, behind) in [(f.tabs[0], f.tabs[1]), (f.tabs[1], f.tabs[0])] {
            try f.router.focusSurface(workspace: f.workspace, surface: front.descriptor.id)
            let before = (front.viewModel.selectedThreadId, behind.viewModel.selectedThreadId)
            try run("agent.thread.new", in: f.palette)
            XCTAssertNotEqual(front.viewModel.selectedThreadId, before.0)
            XCTAssertEqual(behind.viewModel.selectedThreadId, before.1)
        }
    }

    func test_aModelPickedInThePaletteBelongsToTheThread() throws {
        // WHY: the palette changed only what the composer shows. The pick was gone after another thread was opened, and new
        // threads did not start with it, while the same pick in the composer is stored.
        let f = try makeFixture(tabs: 1)
        let vm = f.tabs[0].viewModel
        let suite = "palette-" + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        vm.lastModelStore = AgentLastModelStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let models = ["main-a", "main-b"].map { AgentModelDescriptor(id: $0, label: $0, provider: vm.provider) }
        let ready = AgentProviderSnapshotFactory.snapshot(
            provider: vm.provider, models: models, binaryPath: "/usr/bin/true", authenticated: true, id: vm.providerInstanceId)
        vm.providerSnapshots = [ready]
        vm.availableModels = models
        vm.createThread(title: "New thread")
        let thread = try XCTUnwrap(vm.selectedThreadId)
        func storedModel(_ id: AgentThreadID) throws -> String? { try f.context.threadRepo.get(id: id)?.model }
        vm.setModel("main-a")

        try run("agent.model.main-b", in: f.palette)
        XCTAssertEqual(vm.model, "main-b")
        XCTAssertEqual(try storedModel(thread), "main-b")
        vm.createThread(title: "Another")
        XCTAssertEqual(vm.model, "main-b", "new threads start with it")
        vm.selectThread(thread)
        XCTAssertEqual(vm.model, "main-b")

        // Read-only while a run works, as in the composer, also when it starts while the palette is open.
        vm.setModel("main-b")
        try run("agent.model.main-a", in: f.palette, whileOpen: { vm.isScheduledThreadRunning = { $0 == thread } })
        XCTAssertTrue(vm.selectedThreadRunIsStartingOrRunning)
        XCTAssertEqual(vm.model, "main-b")
        let texts = try run("agent.model.main-b", in: f.palette)
        XCTAssertTrue(texts.contains { $0.contains("Read-only while running") }, "\(texts)")
        XCTAssertEqual(vm.statusMessage, "")
        vm.isScheduledThreadRunning = nil

        // Nor while the provider cannot run, nor in a conversation of a provider that MacCode does not run any more.
        vm.providerSnapshots = []
        try run("agent.model.main-a", in: f.palette)
        XCTAssertEqual(try storedModel(thread), "main-b")
        vm.providerSnapshots = [ready]
        let old = AgentThread(workspaceId: f.workspace, title: "Old", provider: .codex, model: "gpt-5.5")
        try f.context.threadRepo.upsert(old)
        vm.reloadThreads()
        vm.selectThread(old.id)
        vm.provider = .distill  // as a load of the providers can do while an old conversation without messages is open
        XCTAssertTrue(vm.selectedProviderCanRun)
        XCTAssertTrue(vm.isLegacyProviderThread)
        try run("agent.model.main-b", in: f.palette)
        XCTAssertEqual(try storedModel(old.id), "gpt-5.5")
    }
}
