import XCTest
import AppKit
import SwiftUI
import Foundation
import Darwin
import CoreModel
import SocketServer
@testable import AppShell

/// Drives the shipped NSOutlineView explorer and its model against a real temp workspace.
@MainActor
final class FileExplorerOutlineTests: XCTestCase {
    private var root: URL!
    private let service = WorkspaceFileService()
    private var router: ExplorerDiskRouter!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("files-explorer-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("src/lib/stores"), withIntermediateDirectories: true)
        try "a".write(to: root.appendingPathComponent("src/lib/stores/theme.js"), atomically: true, encoding: .utf8)
        try "b".write(to: root.appendingPathComponent("src/app.css"), atomically: true, encoding: .utf8)
        try "{}".write(to: root.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        router = ExplorerDiskRouter(root: root, service: service)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeModel() -> FilesViewModel {
        FilesViewModel(surfaceID: SurfaceID(), workspaceID: WorkspaceID(), root: root.path, router: router)
    }

    /// Hosts the real representable's NSOutlineView in a window so AppKit drives the data source.
    private func host(_ model: FilesViewModel) -> (NSWindow, NSOutlineView) {
        let view = FileExplorerOutline(model: model, showHidden: false, onNewFile: { _ in }, onNewFolder: { _ in }, onRequestDelete: { _ in })
        let hosting = NSHostingView(rootView: view.frame(width: 300, height: 600))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        pump()
        let outline = try! XCTUnwrap(Self.find(NSOutlineView.self, in: hosting))
        return (window, outline)
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews { if let found = find(type, in: sub) { return found } }
        return nil
    }

    private func pump(_ seconds: TimeInterval = 0.05) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func rowNames(_ outline: NSOutlineView) -> [String] {
        (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? ExplorerNode)?.entry.name }
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            pump(0.1)
        }
        return condition()
    }

    func test_outlineIsNativeAndListsLazily() {
        let model = makeModel()
        defer { model.close() }
        model.loadInitialState()
        let (window, outline) = host(model)
        defer { window.close() }

        XCTAssertTrue(outline is ExplorerOutlineView, "explorer must be the AppKit outline, not a SwiftUI List")
        XCTAssertEqual(outline.rowHeight, ExplorerStyle.rowHeight)
        XCTAssertEqual(rowNames(outline).sorted(), ["package.json", "src"],
            "collapsed folders must not list their children")

        let src = outline.item(atRow: rowNames(outline).firstIndex(of: "src")!)
        outline.expandItem(src)
        pump()
        XCTAssertEqual(Set(rowNames(outline)), ["src", "lib", "app.css", "package.json"],
            "expanding a folder lists its children from disk")
        XCTAssertTrue(model.expandedPaths.contains("src"), "AppKit expansion must flow into the model")
    }

    func test_createInNestedFolderRenameAndMoveHitDiskAndKeepExpansion() async throws {
        let model = makeModel()
        defer { model.close() }
        model.loadInitialState()
        model.expandedPaths = ["src", "src/lib"]
        let (window, outline) = host(model)
        defer { window.close() }

        let lib = try XCTUnwrap(model.childEntries(for: try XCTUnwrap(model.entries.first { $0.name == "src" })).first { $0.name == "lib" })
        await model.createFile(named: "new.js", in: model.explorerTargetDirectory(for: lib))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("src/lib/new.js").path))
        pump()
        XCTAssertTrue(rowNames(outline).contains("new.js"), "new file must appear without collapsing the tree")
        XCTAssertEqual(model.expandedPaths, ["src", "src/lib"])

        let created = try XCTUnwrap(model.allKnownEntry(relativePath: "src/lib/new.js"))
        await model.rename(created, to: "renamed.js")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("src/lib/renamed.js").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("src/lib/new.js").path))

        let renamed = try XCTUnwrap(model.allKnownEntry(relativePath: "src/lib/renamed.js"))
        await model.moveEntry(renamed, intoDirWithPath: "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("renamed.js").path))
        pump()
        XCTAssertTrue(rowNames(outline).contains("renamed.js"))
        XCTAssertTrue(model.expandedPaths.contains("src/lib"), "mutations must not reset expansion")
    }

    func test_expansionPersistsAndRestoresInANewModel() {
        let first = makeModel()
        first.loadInitialState()
        first.expandedPaths = ["src", "src/lib", "gone"]
        first.close()
        XCTAssertEqual(router.state["expanded_dirs"], .array([.string("gone"), .string("src"), .string("src/lib")]),
            "expanded folders must be written to surface state")

        let second = makeModel()
        defer { second.close() }
        second.loadInitialState()
        XCTAssertEqual(second.expandedPaths, ["src", "src/lib"],
            "restore must re-expand folders that still exist and drop missing ones")
    }

    func test_watcherShowsExternallyCreatedFile() throws {
        let model = makeModel()
        defer { model.close() }
        model.loadInitialState()
        let (window, outline) = host(model)
        defer { window.close() }
        try "x".write(to: root.appendingPathComponent("external.txt"), atomically: true, encoding: .utf8)
        XCTAssertTrue(waitUntil { self.rowNames(outline).contains("external.txt") },
            "FSEvents must refresh the tree when a file appears on disk")
    }

    func test_gitPorcelainParserMarksFilesAndAncestors() throws {
        let git = { (args: [String]) throws in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", self.root.path] + args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
        }
        try git(["init", "-q"])
        try git(["add", "-A"])
        try git(["-c", "user.email=a@b", "-c", "user.name=t", "commit", "-qm", "init"])
        try "changed".write(to: root.appendingPathComponent("src/lib/stores/theme.js"), atomically: true, encoding: .utf8)
        try "new".write(to: root.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)

        let gitRunner = GitStatusRunner(executable: URL(fileURLWithPath: "/usr/bin/git"))
        let statuses = try XCTUnwrap(readGitStatuses(root: root.path, runner: gitRunner))
        XCTAssertEqual(statuses["src/lib/stores/theme.js"], .modified)
        XCTAssertEqual(statuses["notes.md"], .untracked)
        XCTAssertEqual(statuses["src"], .containsChanges)
        XCTAssertEqual(statuses["src/lib/stores"], .containsChanges)
        XCTAssertNil(statuses["package.json"])

        // Workspace that is a subfolder of the repo: paths are relative to it.
        let sub = try XCTUnwrap(readGitStatuses(root: root.appendingPathComponent("src").path, runner: gitRunner))
        XCTAssertEqual(sub["lib/stores/theme.js"], .modified)
        XCTAssertNil(sub["notes.md"], "paths outside the workspace are dropped")
    }

    func test_parserHandlesRenameRecords() {
        let parsed = parseGitPorcelain("R  new.js\0old.js\0 M a/b.txt\0", prefix: "")
        XCTAssertEqual(parsed["new.js"], .modified)
        XCTAssertNil(parsed["old.js"])
        XCTAssertEqual(parsed["a/b.txt"], .modified)
        XCTAssertEqual(parsed["a"], .containsChanges)
    }

    /// PERF: FSEvents bursts used to re-list every loaded directory synchronously
    /// on the MainActor, which is the same actor that serves every RPC.
    func test_watcherBurstCoalescesToListingOnceOffTheMainActor() throws {
        let model = makeModel()
        defer { model.close() }
        model.loadInitialState()
        model.expandedPaths = ["src", "src/lib"]
        let src = try XCTUnwrap(model.entries.first { $0.name == "src" })
        _ = model.childEntries(for: src)
        let lib = try XCTUnwrap(model.childEntries(for: src).first { $0.name == "lib" })
        _ = model.childEntries(for: lib)
        XCTAssertTrue(model.allKnownEntry(relativePath: "src/lib/stores") != nil)
        router.resetListTracking()

        // Three separate FSEvents bursts inside one debounce window.
        model.explorerDidObserveChanges(["src/lib"])
        model.explorerDidObserveChanges(["src/lib"])
        model.explorerDidObserveChanges(["src/lib"])
        try "c".write(to: root.appendingPathComponent("src/lib/added.js"), atomically: true, encoding: .utf8)

        XCTAssertTrue(waitUntil { self.router.asyncListPaths.contains("src/lib") },
                      "the coalesced watcher refresh must list the changed directory")
        XCTAssertTrue(waitUntil { model.allKnownEntry(relativePath: "src/lib/added.js") != nil },
                      "refreshed listings must be applied to the tree")
        pump()
        XCTAssertEqual(router.asyncListPaths.filter { $0 == "src/lib" }.count, 1,
                       "a burst of watcher events must cost one listing per directory")
        XCTAssertEqual(router.syncListCallCount, 0,
                       "watcher refreshes must not walk directories on the MainActor")
        XCTAssertFalse(router.asyncListRanOnMainThread,
                       "off-main refresh listings must not run on the MainActor")
    }

    /// WHY: a file written under a folder while its watcher listing is still in flight must appear
    /// when a newer burst in another folder supersedes that listing. The cancelled pass never applies,
    /// so without carrying its folders forward the tree keeps stale children for that folder.
    func test_watcherPassSupersededMidListingStillRefreshesItsFolders() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src/a"), withIntermediateDirectories: true)
        try "old".write(to: root.appendingPathComponent("src/a/old.js"), atomically: true, encoding: .utf8)
        let model = makeModel()
        defer { model.close() }
        model.loadInitialState()
        // The real FSEvents stream would re-list src/a on its own and hide the race, so drive the callbacks directly.
        model.stopExplorerWatching()
        let src = try XCTUnwrap(model.entries.first { $0.name == "src" })
        let a = try XCTUnwrap(model.childEntries(for: src).first { $0.name == "a" })
        _ = model.childEntries(for: a)
        let lib = try XCTUnwrap(model.childEntries(for: src).first { $0.name == "lib" })
        _ = model.childEntries(for: lib)

        let gate = router.gateNextListing(of: "src/a")
        defer { gate.release() }
        model.explorerDidObserveChanges(["src/a"])
        XCTAssertTrue(waitUntil { gate.held }, "pass A must park after listing src/a")

        try "new".write(to: root.appendingPathComponent("src/a/new.js"), atomically: true, encoding: .utf8)
        model.explorerDidObserveChanges(["src/lib"])
        XCTAssertTrue(waitUntil { self.router.asyncListPaths.contains("src/lib") }, "pass B must start and supersede pass A")
        XCTAssertTrue(waitUntil { model.allKnownEntry(relativePath: "src/a/new.js") != nil },
                      "a file written under a folder whose listing was superseded must appear after the next pass")
        gate.release()
        pump(0.2)
        XCTAssertNotNil(model.allKnownEntry(relativePath: "src/a/new.js"),
                        "the superseded pass's stale snapshot must not overwrite the newer listing")
    }

    /// WHY: FSEvents bursts and .git events call refreshGitStatus again while a slow `git status`
    /// (large repo, stalled mount) is still running. Each call used to start another git process, so
    /// processes and threads piled up for the life of the Files tab. One run at a time, with one
    /// trailing rerun for the calls that arrived meanwhile, keeps the work bounded and still shows
    /// the latest status.
    func test_gitStatusBurstRunsOneProcessAtATimeWithOneTrailingRerun() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-git-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeGit = dir.appendingPathComponent("git")
        try """
        #!/bin/sh
        dir='\(dir.path)'
        case "$*" in
          *rev-parse*) printf 'rev-parse\\n' >> "$dir/calls.log"; exit 0 ;;
        esac
        printf 'status\\n' >> "$dir/calls.log"
        marker="$dir/live.$$"
        touch "$marker"
        ls "$dir" | grep -c '^live\\.' >> "$dir/concurrency.log"
        sleep 0.3
        rm -f "$marker"
        printf ' M tracked.txt\\000'
        """.write(to: fakeGit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeGit.path)

        let model = makeModel()
        model.gitExecutable = fakeGit
        defer { model.close() }
        for _ in 0..<5 { model.refreshGitStatus() }

        let calls = { (name: String) -> Int in
            let log = (try? String(contentsOf: dir.appendingPathComponent("calls.log"), encoding: .utf8)) ?? ""
            return log.split(separator: "\n").filter { $0 == Substring(name) }.count
        }
        XCTAssertTrue(waitUntil { calls("status") == 2 && model.gitStatuses["tracked.txt"] == .modified },
                      "five quick refreshes must end in one run plus one trailing run, and the latest status must apply")
        pump(1)
        XCTAssertEqual(calls("rev-parse"), 2, "a burst must not start more than one run beyond the trailing rerun")
        XCTAssertEqual(calls("status"), 2)
        let concurrency = (try? String(contentsOf: dir.appendingPathComponent("concurrency.log"), encoding: .utf8)) ?? ""
        let maxConcurrent = concurrency.split(separator: "\n").compactMap { Int($0) }.max() ?? 0
        XCTAssertEqual(maxConcurrent, 1, "git status processes must never run concurrently for one explorer")
    }

    /// WHY: a hung git must not outlive the Files tab. Closing the explorer has to stop the process,
    /// or every closed tab keeps a blocked git running until the machine restarts.
    func test_closingExplorerTerminatesInFlightGitStatus() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-git-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeGit = dir.appendingPathComponent("git")
        try """
        #!/bin/sh
        case "$*" in
          *rev-parse*) printf '\\n'; exit 0 ;;
        esac
        echo $$ > '\(dir.path)/pid'
        exec sleep 30
        """.write(to: fakeGit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeGit.path)

        let model = makeModel()
        model.gitExecutable = fakeGit
        model.refreshGitStatus()
        let pidFile = dir.appendingPathComponent("pid")
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: pidFile.path) }, "git status must start")
        let pid = try XCTUnwrap(Int32((try String(contentsOf: pidFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(pid, SIGKILL) }

        model.close()
        XCTAssertTrue(waitUntil(5) { kill(pid, 0) != 0 },
                      "closing the explorer must terminate the in-flight git status process")
    }

    /// WHY: a git stuck on a stalled mount can ignore SIGTERM, so cancelling it does not end the run.
    /// The Files tab is reused across hide and show, so if that orphaned run kept the single-flight
    /// slot, every later refresh would be queued forever and the git badges would stay stale until
    /// MacCode restarts. A refresh after hide must start its own run and apply it; the orphan's late
    /// result must be dropped.
    func test_refreshAfterHideAppliesWhileOrphanedGitIgnoresSigterm() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-git-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeGit = dir.appendingPathComponent("git")
        // The first `status` hangs: SIGTERM is ignored and its child holds stdout. Once the test
        // kills that child it prints a stale result that must never reach the model.
        try """
        #!/bin/sh
        dir='\(dir.path)'
        case "$*" in
          *rev-parse*) printf '\\n'; exit 0 ;;
        esac
        if [ ! -e "$dir/hung" ]; then
          touch "$dir/hung"
          echo $$ > "$dir/git.pid"
          trap '' TERM
          sleep 30 &
          echo $! > "$dir/sleep.pid"
          wait
          printf ' D stale.txt\\000'
          exit 0
        fi
        printf ' M tracked.txt\\000'
        """.write(to: fakeGit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeGit.path)

        let model = makeModel()
        model.gitExecutable = fakeGit
        defer { model.close() }
        let sleepPidFile = dir.appendingPathComponent("sleep.pid")
        let gitPidFile = dir.appendingPathComponent("git.pid")
        defer {
            // Teardown: never leave the fake git or its sleep behind.
            for file in [gitPidFile, sleepPidFile] {
                if let text = try? String(contentsOf: file, encoding: .utf8),
                   let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    kill(pid, SIGKILL)
                }
            }
        }

        model.refreshGitStatus()
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: sleepPidFile.path) }, "the hung git run must start")
        model.stopExplorerWatching()
        model.refreshGitStatus()
        XCTAssertTrue(waitUntil(5) { model.gitStatuses["tracked.txt"] == .modified },
                      "a refresh after hide must start a fresh run and apply it while the orphaned git is still alive")

        let sleepPid = try XCTUnwrap(Int32((try String(contentsOf: sleepPidFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)))
        kill(sleepPid, SIGKILL)
        pump(1)
        XCTAssertNil(model.gitStatuses["stale.txt"], "the orphaned run's late result must be ignored")
        XCTAssertEqual(model.gitStatuses["tracked.txt"], .modified)
    }

    func test_copyIntoFolderNeverOverwrites() throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("drop-\(UUID().uuidString).json")
        try "dropped".write(to: outside, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: outside) }
        let named = root.appendingPathComponent(outside.lastPathComponent)
        try "original".write(to: named, atomically: true, encoding: .utf8)
        try copyIntoFolder([outside], folder: root)
        XCTAssertEqual(try String(contentsOf: named, encoding: .utf8), "original")
        let copy = root.appendingPathComponent(outside.deletingPathExtension().lastPathComponent + " copy.json")
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "dropped")
    }
}

/// Holds one off-main listing after it has read the disk. Bounded wait so a failing test cannot hang.
private final class ListingGate: @unchecked Sendable {
    private let releaseSignal = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var heldStorage = false

    var held: Bool {
        lock.lock(); defer { lock.unlock() }
        return heldStorage
    }

    func hold() {
        lock.lock(); heldStorage = true; lock.unlock()
        _ = releaseSignal.wait(timeout: .now() + 10)
    }

    func release() { releaseSignal.signal() }
}

private final class ExplorerDiskRouter: FilesSurfaceRouting {
    let root: URL
    let service: WorkspaceFileService
    var state: [String: JSONValue] = ["current_directory": .string(""), "reader_mode": .string("source")]

    init(root: URL, service: WorkspaceFileService) {
        self.root = root
        self.service = service
    }

    func filesEditClose(sessionID: String) throws -> JSONValue {
        try FileEditSessionStore.shared.close(sessionID: sessionID)
    }

    func filesStateGet(surface: SurfaceID) throws -> JSONValue { .object(state) }

    func filesStateUpdate(surface: SurfaceID, patch: [String: JSONValue], baseRevision: Int?, deviceID: String?) throws -> JSONValue {
        for (key, value) in patch { state[key] = value }
        return .object(state)
    }

    private let trackingLock = NSLock()
    private var asyncListPathsStorage: [String] = []
    private var asyncListRanOnMainThreadStorage = false
    private var syncListCountStorage = 0
    private var gatedListing: (path: String, gate: ListingGate)?

    /// Parks the next off-main listing of `path` after it has read the disk, until `ListingGate.release()`.
    func gateNextListing(of path: String) -> ListingGate {
        let gate = ListingGate()
        trackingLock.lock(); gatedListing = (path, gate); trackingLock.unlock()
        return gate
    }

    private func takeGate(for path: String) -> ListingGate? {
        trackingLock.lock(); defer { trackingLock.unlock() }
        guard let gated = gatedListing, gated.path == path else { return nil }
        gatedListing = nil
        return gated.gate
    }

    var asyncListPaths: [String] {
        trackingLock.lock(); defer { trackingLock.unlock() }
        return asyncListPathsStorage
    }

    var asyncListRanOnMainThread: Bool {
        trackingLock.lock(); defer { trackingLock.unlock() }
        return asyncListRanOnMainThreadStorage
    }

    var syncListCallCount: Int {
        trackingLock.lock(); defer { trackingLock.unlock() }
        return syncListCountStorage
    }

    func resetListTracking() {
        trackingLock.lock(); defer { trackingLock.unlock() }
        asyncListPathsStorage = []
        asyncListRanOnMainThreadStorage = false
        syncListCountStorage = 0
    }

    func fsWorkspaceList(workspace: WorkspaceID, path: String?) throws -> JSONValue {
        trackingLock.lock(); syncListCountStorage += 1; trackingLock.unlock()
        return try service.list(root: root.path, path: path)
    }

    func fsWorkspaceListOffMain(workspace: WorkspaceID, path: String?) async throws -> JSONValue {
        let listing = service
        let rootPath = root.path
        let gate = takeGate(for: path ?? "")
        // pthread_main_np reports real isolation without the async-context
        // ban on Thread.isMainThread.
        let listed = try await Task.detached(priority: .userInitiated) { () throws -> (JSONValue, Bool) in
            let result = (try listing.list(root: rootPath, path: path), pthread_main_np() != 0)
            gate?.hold()
            return result
        }.value
        recordAsyncList(path: path ?? "", ranOnMain: listed.1)
        return listed.0
    }

    private func recordAsyncList(path: String, ranOnMain: Bool) {
        trackingLock.lock(); defer { trackingLock.unlock() }
        asyncListPathsStorage.append(path)
        asyncListRanOnMainThreadStorage = asyncListRanOnMainThreadStorage || ranOnMain
    }

    func filesEditOpen(surface: SurfaceID, path: String) throws -> JSONValue {
        try FileEditSessionStore.shared.open(surfaceID: surface, workspaceID: WorkspaceID(), root: root.path, path: path)
    }

    func fsWorkspaceRead(workspace: WorkspaceID, path: String, maxBytes: Int?) throws -> JSONValue {
        try service.read(root: root.path, path: path, maxBytes: maxBytes)
    }

    func filesEditSave(sessionID: String) async throws -> JSONValue {
        try await FileEditSessionStore.shared.save(sessionID: sessionID)
    }

    func filesEditDiscard(sessionID: String) throws -> JSONValue {
        try FileEditSessionStore.shared.discard(sessionID: sessionID)
    }

    func filesEditApplyPatch(sessionID: String, baseDraftRevision: Int, rangeLocation: Int, rangeLength: Int, replacement: String, deviceID: String?) throws -> JSONValue {
        try FileEditSessionStore.shared.applyPatch(
            sessionID: sessionID,
            baseDraftRevision: baseDraftRevision,
            rangeLocation: rangeLocation,
            rangeLength: rangeLength,
            replacement: replacement,
            deviceID: deviceID
        )
    }

    func fsWorkspaceCreateFile(workspace: WorkspaceID, path: String, content: String) async throws -> JSONValue {
        try service.createFile(root: root.path, path: path, content: content)
    }

    func fsWorkspaceCreateDirectory(workspace: WorkspaceID, path: String) async throws -> JSONValue {
        try service.createDirectory(root: root.path, path: path)
    }

    func fsWorkspaceMoveItem(workspace: WorkspaceID, sourcePath: String, destinationDirectoryPath: String) async throws -> JSONValue {
        try service.moveItem(root: root.path, sourcePath: sourcePath, destinationDirectoryPath: destinationDirectoryPath)
    }

    func fsWorkspaceRename(workspace: WorkspaceID, path: String, newName: String) async throws -> JSONValue {
        try service.rename(root: root.path, path: path, newName: newName)
    }

    func filesOpenTab(workspace: WorkspaceID, sourceSurface: SurfaceID?, paneID: PaneID?, path: String) throws -> SurfaceDescriptor {
        SurfaceDescriptor(type: .files, title: path)
    }

    func filesSplitTab(workspace: WorkspaceID, sourceSurface: SurfaceID?, paneID: PaneID?, direction: SplitDirection, path: String) throws -> SurfaceDescriptor {
        SurfaceDescriptor(type: .files, title: path)
    }
}
