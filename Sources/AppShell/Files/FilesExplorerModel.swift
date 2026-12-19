import AppKit
import CoreServices
import CoreModel
import SocketServer

/// Git state shown on Explorer rows. Colors follow VS Code's dark defaults.
enum ExplorerGitStatus: Equatable {
    case modified, added, untracked, deleted, conflicted, ignored
    /// Folder that contains changed descendants.
    case containsChanges

    var badge: String? {
        switch self {
        case .modified: return "M"
        case .added: return "A"
        case .untracked: return "U"
        case .deleted: return "D"
        case .conflicted: return "!"
        case .ignored, .containsChanges: return nil
        }
    }

    /// vscode: extensions/git/package.json gitDecoration.*ResourceForeground (dark).
    var colorHex: UInt32 {
        switch self {
        case .modified, .containsChanges: return 0xE2C08D
        case .added: return 0x81B88B
        case .untracked: return 0x73C991
        case .deleted: return 0xC74E39
        case .conflicted: return 0xE4676B
        case .ignored: return 0x8C8C8C
        }
    }
}

/// Parses `git status --porcelain=v1 -z` output into workspace-relative statuses.
/// `prefix` is `git rev-parse --show-prefix` (the workspace's path inside the repo, with a
/// trailing slash, or empty). Paths outside the workspace are dropped. Every ancestor folder of
/// a changed path is marked `.containsChanges`.
func parseGitPorcelain(_ output: String, prefix: String) -> [String: ExplorerGitStatus] {
    var result: [String: ExplorerGitStatus] = [:]
    let records = output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
    var index = 0
    while index < records.count {
        let record = records[index]
        index += 1
        guard record.count > 3 else { continue }
        let x = record[record.startIndex]
        let y = record[record.index(after: record.startIndex)]
        var path = String(record.dropFirst(3))
        // Renames and copies carry the original path as the next record.
        if x == "R" || x == "C" { index += 1 }
        if path.hasSuffix("/") { path.removeLast() }
        guard path.hasPrefix(prefix) else { continue }
        let relative = String(path.dropFirst(prefix.count))
        guard !relative.isEmpty else { continue }
        let status: ExplorerGitStatus
        switch (x, y) {
        case ("?", "?"): status = .untracked
        case ("!", "!"): status = .ignored
        case ("U", _), (_, "U"), ("A", "A"), ("D", "D"): status = .conflicted
        case ("A", _): status = .added
        case ("D", _), (_, "D"): status = .deleted
        default: status = .modified
        }
        result[relative] = status
        guard status != .ignored else { continue }
        var parent = (relative as NSString).deletingLastPathComponent
        while !parent.isEmpty, parent != "." {
            if result[parent] == nil { result[parent] = .containsChanges }
            parent = (parent as NSString).deletingLastPathComponent
        }
    }
    return result
}

/// Runs the git commands of one explorer status refresh. `cancel()` terminates the child that is
/// running so a hung git does not outlive the explorer; a cancelled run returns nil.
final class GitStatusRunner: @unchecked Sendable {
    private let lock = NSLock()
    private let executable: URL
    private var current: Process?
    private var cancelled = false

    init(executable: URL) {
        self.executable = executable
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let current, current.isRunning { current.terminate() }
    }

    func run(root: String, args: [String]) -> String? {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-C", root] + args
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard start(process) else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        lock.lock()
        if current === process { current = nil }
        lock.unlock()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func start(_ process: Process) -> Bool {
        lock.lock()
        let alive = !cancelled
        lock.unlock()
        guard alive else { return false }
        // Spawn outside the lock: cancel() runs on the MainActor and must not wait for fork/exec.
        do { try process.run() } catch { return false }
        lock.lock()
        defer { lock.unlock() }
        // cancel() may have run during the spawn and could not see this process yet.
        guard !cancelled else {
            process.terminate()
            return false
        }
        current = process
        return true
    }
}

/// Runs git off the main thread; returns nil when the folder is not a repository.
func readGitStatuses(root: String, runner: GitStatusRunner) -> [String: ExplorerGitStatus]? {
    guard let prefix = runner.run(root: root, args: ["rev-parse", "--show-prefix"])?.trimmingCharacters(in: .whitespacesAndNewlines),
          let status = runner.run(root: root, args: ["status", "--porcelain=v1", "-z", "--untracked-files=all"]) else { return nil }
    return parseGitPorcelain(status, prefix: prefix)
}

/// FSEvents stream over the workspace root. Callbacks arrive on the main queue with the
/// workspace-relative directories that changed.
final class ExplorerFileWatcher {
    private var stream: FSEventStreamRef?
    private let root: String
    private let onChange: (Set<String>) -> Void

    init?(root: String, onChange: @escaping (Set<String>) -> Void) {
        self.root = (root as NSString).standardizingPath
        self.onChange = onChange
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<ExplorerFileWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            watcher.handle(Array(list.prefix(count)))
        }
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(nil, callback, &context, [self.root] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        FSEventStreamStart(stream)
    }

    deinit { stop() }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func handle(_ paths: [String]) {
        var dirs = Set<String>()
        // FSEvents reports /private/var for /var roots.
        let roots = [root, "/private" + root]
        for raw in paths {
            let path = (raw as NSString).standardizingPath
            guard let base = roots.first(where: { path == $0 || path.hasPrefix($0 + "/") }) else { continue }
            let relative = String(path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if relative == ".git" || relative.hasPrefix(".git/") {
                dirs.insert(".git")
                continue
            }
            dirs.insert((relative as NSString).deletingLastPathComponent)
        }
        if !dirs.isEmpty { onChange(dirs) }
    }
}

extension FilesViewModel {
    /// Folder new items go into: the given selection's folder, a file's parent, else the root.
    func explorerTargetDirectory(for entry: FileEntry?) -> String {
        guard let entry else { return currentDirectory }
        if entry.isDirectory { return entry.relativePath }
        let parent = (entry.relativePath as NSString).deletingLastPathComponent
        return parent == "." ? "" : parent
    }

    /// Expands every folder above `relativePath` (lazily listing each) and returns its entry.
    @discardableResult
    func expandAncestors(of relativePath: String) -> FileEntry? {
        let parts = relativePath.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return nil }
        var level = entries
        var path = ""
        for (index, part) in parts.enumerated() {
            path = path.isEmpty ? part : path + "/" + part
            guard let match = level.first(where: { $0.relativePath == path }) else { return nil }
            if index == parts.count - 1 { return match }
            guard match.isDirectory else { return nil }
            expandedPaths.insert(path)
            level = treeStore.children(at: path)
        }
        return nil
    }

    /// Re-list loaded directories without losing expansion or selection. `directories` limits the
    /// refresh to those paths (and the root); nil refreshes everything loaded.
    func refreshTree(directories: Set<String>? = nil) {
        // Invalidate any in-flight off-main pass: this synchronous read is newer.
        treeRefreshGeneration &+= 1
        let loaded = Set(treeStore.cachedDirectoryPaths)
        let targets = directories.map { $0.intersection(loaded) } ?? loaded
        for path in targets {
            treeStore.invalidate(path: path)
            _ = treeStore.children(at: path)
        }
        if directories == nil || directories!.contains(currentDirectory) {
            if let result = try? router?.fsWorkspaceList(workspace: workspaceID, path: currentDirectory) {
                entries = mapEntries(result)
                treeStore.replaceRoots(entries)
            }
        }
        // Drop expansion for folders that no longer exist.
        let alive = expandedPaths.filter { path in
            FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent(path))
        }
        if alive != expandedPaths { expandedPaths = alive }
        treeRevision &+= 1
        refreshGitStatus()
    }

    /// FSEvents arrive in bursts — one agent save can report hundreds of paths.
    /// Coalesce them so a burst costs one listing pass instead of one per event.
    func explorerDidObserveChanges(_ dirs: Set<String>) {
        guard !dirs.isEmpty else { return }
        pendingWatcherDirs.formUnion(dirs)
        watcherRefreshTimer?.invalidate()
        watcherRefreshTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushWatcherRefresh() }
        }
    }

    func flushWatcherRefresh() {
        watcherRefreshTimer = nil
        let dirs = pendingWatcherDirs
        pendingWatcherDirs = []
        guard !dirs.isEmpty else { return }
        refreshTreeOffMain(directories: dirs)
    }

    /// Latest-wins watcher refresh. Directory listings run off the MainActor in
    /// bounded parallel batches; the cache is only touched if no newer pass
    /// started while they were in flight.
    func refreshTreeOffMain(directories: Set<String>) {
        guard let router else { return }
        // Folders of a superseded pass were never applied; this pass lists them too.
        let requested = inFlightRefreshDirs.union(directories)
        let loaded = Set(treeStore.cachedDirectoryPaths)
        let targets = requested.intersection(loaded)
        let refreshCurrentDirectory = requested.contains(currentDirectory)
        let expanded = expandedPaths
        let workspace = workspaceID
        let rootPath = root
        let currentDirectoryPath = currentDirectory
        treeRefreshGeneration &+= 1
        let generation = treeRefreshGeneration
        // Single-flight: cancel the previous pass so a burst of watcher events
        // cannot pile slow listings on top of each other.
        treeRefreshTask?.cancel()
        inFlightRefreshDirs = refreshCurrentDirectory ? targets.union([currentDirectoryPath]) : targets
        treeRefreshTask = Task { @MainActor [weak self] in
            var listings: [String: JSONValue?] = [:]
            var pending = targets
            if refreshCurrentDirectory { pending.insert(currentDirectoryPath) }
            let pendingPaths = Array(pending)
            var index = 0
            while index < pendingPaths.count {
                if Task.isCancelled { return }
                let chunk = Array(pendingPaths[index..<min(index + 8, pendingPaths.count)])
                index += 8
                let batch = await withTaskGroup(of: (String, JSONValue?).self) { group in
                    for path in chunk {
                        group.addTask {
                            (path, try? await router.fsWorkspaceListOffMain(workspace: workspace, path: path))
                        }
                    }
                    var results: [(String, JSONValue?)] = []
                    for await result in group { results.append(result) }
                    return results
                }
                for (path, value) in batch { listings[path] = value }
            }
            if Task.isCancelled { return }
            let alive = await Task.detached(priority: .utility) {
                expanded.filter { path in
                    FileManager.default.fileExists(atPath: (rootPath as NSString).appendingPathComponent(path))
                }
            }.value
            guard let self, !Task.isCancelled,
                  generation == self.treeRefreshGeneration,
                  self.currentDirectory == currentDirectoryPath else { return }
            self.inFlightRefreshDirs = []
            for (path, value) in listings {
                guard let value else {
                    self.treeStore.invalidate(path: path)
                    continue
                }
                let items = self.mapEntries(value)
                self.treeStore.setCachedChildren(items, for: path)
                if path == currentDirectoryPath && refreshCurrentDirectory {
                    self.entries = items
                    self.treeStore.replaceRoots(items)
                }
            }
            // Drop expansion only for folders the snapshot saw disappear; folders
            // the user expanded while the pass was in flight stay expanded.
            let dead = expanded.subtracting(alive)
            let nextExpanded = self.expandedPaths.subtracting(dead)
            if nextExpanded != self.expandedPaths { self.expandedPaths = nextExpanded }
            self.treeRevision &+= 1
            self.refreshGitStatus()
        }
    }

    func scheduleExpansionPersist() {
        guard !restoringExpansion else { return }
        expansionPersistTimer?.invalidate()
        expansionPersistTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.persistExpansionNow() }
        }
    }

    func persistExpansionNow() {
        expansionPersistTimer = nil
        _ = try? router?.filesStateUpdate(surface: surfaceID, patch: [
            "expanded_dirs": .array(expandedPaths.sorted().map { JSONValue.string($0) })
        ], baseRevision: nil, deviceID: "mac-local")
    }

    /// Re-expand persisted folders that still exist, parents first.
    func restoreExpansion(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        restoringExpansion = true
        defer { restoringExpansion = false }
        var restored = Set<String>()
        for path in paths.sorted(by: { $0.split(separator: "/").count < $1.split(separator: "/").count }) {
            let absolute = (root as NSString).appendingPathComponent(path)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: absolute, isDirectory: &isDir), isDir.boolValue else { continue }
            _ = treeStore.children(at: path)
            restored.insert(path)
        }
        expandedPaths = restored
        treeRevision &+= 1
    }

    func startExplorerWatching() {
        guard fileWatcher == nil, FileManager.default.fileExists(atPath: root) else { return }
        fileWatcher = ExplorerFileWatcher(root: root) { [weak self] dirs in
            MainActor.assumeIsolated { self?.explorerWatcherDidFire(dirs) }
        }
    }

    /// FSEvents blocks queued before `stop()` can still arrive after a hide; ignore them.
    func explorerWatcherDidFire(_ dirs: Set<String>) {
        guard !explorerHidden else { return }
        if dirs == [".git"] {
            refreshGitStatus()
        } else {
            explorerDidObserveChanges(dirs.subtracting([".git"]))
        }
    }

    func stopExplorerWatching() {
        fileWatcher?.stop()
        fileWatcher = nil
        watcherRefreshTimer?.invalidate()
        watcherRefreshTimer = nil
        pendingWatcherDirs = []
        treeRefreshTask?.cancel()
        treeRefreshTask = nil
        // The next visible refresh covers every cached folder, so the carried set is dropped.
        inFlightRefreshDirs = []
        // Drops a git status result still in flight so it cannot land on a hidden tab. Terminates its
        // git process and frees the single-flight slot now: a git that ignores SIGTERM must not block
        // the next refresh.
        gitGeneration &+= 1
        gitRefreshPending = false
        gitStatusRunner?.cancel()
        gitStatusRunner = nil
    }

    /// A hidden tab releases its FSEvents stream and any pending refresh.
    func didBecomeHidden() {
        explorerHidden = true
        stopExplorerWatching()
    }

    /// Re-arms the watcher and runs one coalesced tree + git refresh so changes made
    /// while hidden show up. A tab that was never hidden is armed by loadInitialState.
    func didBecomeVisible() {
        guard explorerHidden else { return }
        explorerHidden = false
        startExplorerWatching()
        refreshTreeOffMain(directories: Set(treeStore.cachedDirectoryPaths).union([currentDirectory]))
    }

    /// Latest-wins git refresh; stale results are discarded. One git status run at a time: calls
    /// that arrive while one runs collapse into a single trailing run.
    func refreshGitStatus() {
        gitGeneration &+= 1
        guard gitStatusRunner == nil else {
            gitRefreshPending = true
            return
        }
        startGitStatusRun()
    }

    /// `gitStatusRunner` is the single-flight slot and doubles as the run's token: cancelling clears
    /// it, so a cancelled run that finishes later sees a different (or no) token and does nothing.
    private func startGitStatusRun() {
        gitRefreshPending = false
        let generation = gitGeneration
        let root = self.root
        let runner = GitStatusRunner(executable: gitExecutable)
        gitStatusRunner = runner
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let statuses = readGitStatuses(root: root, runner: runner) ?? [:]
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.gitStatusRunner === runner else { return }
                    self.gitStatusRunner = nil
                    if self.gitGeneration == generation, self.gitStatuses != statuses {
                        self.gitStatuses = statuses
                    }
                    if self.gitRefreshPending { self.startGitStatusRun() }
                }
            }
        }
    }
}
