import XCTest
import CoreModel
@testable import AppShell
@testable import Surfaces

/// WHY: a hidden Files tab kept its recursive FSEvents watcher armed, so every
/// file write in the repo (agent saves, builds) re-listed loaded folders and
/// re-ran `git status` until the tab was closed. Nobody can see a hidden tab, so
/// it must stop watching, and it must catch up with one tree + git refresh when
/// shown again so the user never sees a stale tree or stale git markers first.
@MainActor
final class FilesHiddenWatcherTests: XCTestCase {
    private var directory: String!
    private var root: String!
    private var context: AppContext!
    private var router: AppCommandRouter!

    override func setUpWithError() throws {
        directory = NSTemporaryDirectory() + "RC2FilesHidden-" + UUID().uuidString
        root = directory + "/repo"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try "a".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
        try git(["init", "-q"])
        try git(["add", "-A"])
        try git(["-c", "user.email=a@b", "-c", "user.name=t", "commit", "-qm", "init"])
        context = try AppContext(channel: .debug, appSupportOverride: directory + "/support")
        router = AppCommandRouter(context: context)
        context.router = router
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: directory)
    }

    func test_hiddenFilesTabStopsWatcher_andShowingAgainCatchesUpWithOneRefresh() throws {
        // Dirty before the restored-hidden load: a git pass that ran on load would list this file.
        try "dirty".write(toFile: root + "/dirty.txt", atomically: true, encoding: .utf8)
        let (surface, id) = try makeSurface()
        defer { tearDown(surface, id) }

        // A tab restored hidden at launch must not arm the watcher or run git when its state loads.
        pump(1.0)
        XCTAssertNil(surface.model.fileWatcher, "a tab restored hidden must not start the FSEvents stream on load")
        XCTAssertTrue(surface.model.gitStatuses.isEmpty, "a tab restored hidden must not run git status on load")

        SurfaceRegistry.shared.setVisibleSurfaceIDs([id])
        XCTAssertNotNil(surface.model.fileWatcher, "a visible tab watches its folder")

        SurfaceRegistry.shared.setVisibleSurfaceIDs([])
        XCTAssertNil(surface.model.fileWatcher, "a hidden tab must not keep the FSEvents stream")

        try "b".write(toFile: root + "/hidden.txt", atomically: true, encoding: .utf8)
        pump(1.0)
        XCTAssertFalse(surface.model.entries.contains { $0.name == "hidden.txt" },
                       "a hidden tab must not refresh its tree on file writes")
        XCTAssertNil(surface.model.gitStatuses["hidden.txt"],
                     "a hidden tab must not run git status on file writes")

        SurfaceRegistry.shared.setVisibleSurfaceIDs([id])
        XCTAssertNotNil(surface.model.fileWatcher, "showing the tab again re-arms the watcher")
        let caughtUp = waitUntil(3) {
            surface.model.entries.contains { $0.name == "hidden.txt" }
                && surface.model.gitStatuses["hidden.txt"] == .untracked
        }
        XCTAssertTrue(caughtUp, "a file created while hidden appears in the tree and as an untracked git marker after the catch-up refresh")
    }

    /// WHY: a tab can be shown in the same turn it was registered hidden, before its
    /// deferred initial load runs. Re-arming must not wait for that load, and the load
    /// must not arm a second stream on top of the one already running.
    func test_shownBeforeDeferredInitialLoad_armsWatcherOnceAndLoadsTree() throws {
        let (surface, id) = try makeSurface()
        defer { tearDown(surface, id) }

        SurfaceRegistry.shared.setVisibleSurfaceIDs([id])
        let armed = try XCTUnwrap(surface.model.fileWatcher, "showing the tab arms the watcher before its initial load")

        pump(0.2)
        XCTAssertTrue(surface.model.fileWatcher === armed, "the deferred initial load must not replace the running watcher")
        XCTAssertTrue(surface.model.entries.contains { $0.name == "a.txt" }, "the tree still loads its root after the early show")
    }

    /// WHY: FSEvents blocks already queued on the main queue when the stream stops can still
    /// fire after the tab is hidden. They must not schedule a tree or git refresh on that tab.
    func test_watcherCallbackQueuedBeforeHideIsIgnoredWhileHidden() throws {
        let (surface, id) = try makeSurface()
        defer { tearDown(surface, id) }
        pump(0.5)
        XCTAssertTrue(surface.model.entries.contains { $0.name == "a.txt" }, "the hidden tab loads its root before the callback")

        try "b".write(toFile: root + "/late.txt", atomically: true, encoding: .utf8)
        surface.model.explorerWatcherDidFire([""])
        XCTAssertNil(surface.model.watcherRefreshTimer, "a hidden tab must not schedule a debounced refresh from a stale callback")
        pump(1.0)
        XCTAssertFalse(surface.model.entries.contains { $0.name == "late.txt" }, "a hidden tab must not re-list its tree from a stale callback")
        XCTAssertNil(surface.model.gitStatuses["late.txt"], "a hidden tab must not run git status from a stale callback")
    }

    private func makeSurface() throws -> (FilesSurface, SurfaceID) {
        let workspace = try router.createWorkspace(name: "files-hidden", cwd: root)
        // createWorkspace queues a visibility reconcile that would hide this surface (it is not in the
        // layout) mid-test. Run it before the surface exists so the test controls visibility alone.
        drainMainQueue()
        let surface = FilesSurface(workspaceID: workspace.id, cwd: root, router: router, initialState: nil)
        // The shared registry is what router lookups (filesStateGet) resolve a surface through.
        SurfaceRegistry.shared.register(surface)
        return (surface, surface.descriptor.id)
    }

    private func tearDown(_ surface: FilesSurface, _ id: SurfaceID) {
        SurfaceRegistry.shared.unregister(id)
        surface.close()
    }

    private func git(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", root] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git \(args.joined(separator: " ")) must succeed")
    }

    private func drainMainQueue() {
        var drained = false
        DispatchQueue.main.async { drained = true }
        let deadline = Date().addingTimeInterval(1)
        while !drained, Date() < deadline, RunLoop.main.run(mode: .default, before: deadline) {}
        XCTAssertTrue(drained, "queued main-queue work must finish before the surface is created")
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { pump(0.02) }
        return condition()
    }
}
