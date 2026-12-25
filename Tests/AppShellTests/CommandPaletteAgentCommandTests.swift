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

    /// Fills the palette's list and runs one of its rows, as Return and a double click do.
    private func run(_ id: String, in palette: CommandPalette) throws {
        palette.rebuildCommands()
        func find(_ view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap(find).first
        }
        let table = try XCTUnwrap(palette.window.contentView.flatMap(find))
        let row = try XCTUnwrap(palette.commandIDsForTesting.firstIndex(of: id), "no row \(id)")
        table.selectRowIndexes([row], byExtendingSelection: false)
        _ = (table.target as? NSObject)?.perform(table.doubleAction)
        XCTAssertEqual(palette.lastExecutedCommandID, id)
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
}
