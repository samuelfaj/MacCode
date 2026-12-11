import Foundation
import os

/// Stops containers an agent thread started. The managed `docker` shim labels
/// `run`/`create` containers with the thread and app scope, so the reaper only
/// ever stops containers that carry both labels. It never removes a container.
public enum AgentContainerReaper {
    static let log = Logger(subsystem: "io.remotecode.agent", category: "container-reaper")

    public static let threadLabel = "io.remotecode.thread"
    public static let scopeLabel = "io.remotecode.scope"
    /// The daemon probe must fail fast: no Docker means the reaper pass skips.
    public static let daemonProbeTimeout: TimeInterval = 2
    public static let commandTimeout: TimeInterval = 20

    public struct CommandResult: Sendable, Equatable {
        public let status: Int32
        public let stdout: String
        public let stderrTail: String
        public let timedOut: Bool

        public init(status: Int32, stdout: String, stderrTail: String = "", timedOut: Bool = false) {
            self.status = status
            self.stdout = stdout
            self.stderrTail = stderrTail
            self.timedOut = timedOut
        }

        public var succeeded: Bool { !timedOut && status == 0 }
    }

    public typealias Runner = @Sendable (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) -> CommandResult

    /// Real docker binary from PATH or the standard install dirs. The managed
    /// shim is skipped so the reaper can never recurse through it.
    public static func dockerPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> String? {
        let managed = [
            environment["RC_REMOTE_CODE_MANAGED_BIN"] ?? "",
            fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".remote-code/bin").path,
        ]
        .filter { !$0.isEmpty }
        .map { URL(fileURLWithPath: $0).standardizedFileURL.path }

        var directories = (environment["PATH"] ?? "")
            .split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init)
        directories.append(contentsOf: ["/usr/local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin"])

        var seen: Set<String> = []
        for directory in directories {
            let normalized = URL(fileURLWithPath: directory).standardizedFileURL.path
            guard seen.insert(normalized).inserted, !managed.contains(normalized) else { continue }
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent("docker").path
            guard fileManager.isExecutableFile(atPath: candidate) else { continue }
            let text = (try? String(contentsOfFile: candidate, encoding: .utf8)) ?? ""
            if text.contains(AgentSkillInstaller.dockerShimMarker) { continue }
            return candidate
        }
        return nil
    }

    /// Blocks the calling thread (Process wait + timeout); callers dispatch it
    /// off the main actor.
    public static func runProcess(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) -> CommandResult {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return CommandResult(status: 127, stdout: "", stderrTail: "not executable")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let output = LockedOutput(limit: 4 * 1024 * 1024)
        // Drain both pipes while the command runs, otherwise a finite command
        // that prints more than the pipe buffer blocks and looks like a timeout.
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            output.append(handle.availableData, toStderr: false)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            output.append(handle.availableData, toStderr: true)
        }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            output.finish()
            return CommandResult(status: 127, stdout: "", stderrTail: error.localizedDescription)
        }
        var timedOut = false
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 2)
            }
        }
        output.finish()
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        let stderrTail = output.stderrTail
        if timedOut {
            log.error("docker command timed out command=\(arguments.prefix(3).joined(separator: " "), privacy: .public) stderr=\(stderrTail, privacy: .public)")
        }
        return CommandResult(
            status: timedOut ? -1 : process.terminationStatus,
            stdout: output.stdout,
            stderrTail: stderrTail,
            timedOut: timedOut
        )
    }

    private final class LockedOutput: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var out = Data()
        private var err = Data()

        init(limit: Int) { self.limit = limit }

        func append(_ data: Data, toStderr: Bool) {
            guard !data.isEmpty else { return }
            lock.withLock {
                if toStderr {
                    err.append(data)
                    if err.count > limit { err = err.suffix(limit) }
                } else {
                    out.append(data)
                    if out.count > limit { out = out.suffix(limit) }
                }
            }
        }

        func finish() { lock.withLock { } }

        var stdout: String { lock.withLock { String(decoding: out, as: UTF8.self) } }
        var stderrTail: String {
            lock.withLock {
                String(decoding: err.suffix(2048), as: UTF8.self)
            }
        }
    }

    public static let liveRunner: Runner = { executable, arguments, timeout in
        runProcess(executable: executable, arguments: arguments, timeout: timeout)
    }

    /// One daemon probe per pass, then one `docker ps` per thread. Only
    /// containers that carry this thread label and this app scope are stopped,
    /// and kept container ids are skipped. Returns the ids it asked Docker to
    /// stop (empty when the daemon is down or the stop failed).
    public struct ReapOutcome: Sendable, Equatable {
        public let stopped: [String]
        /// False when the daemon was unreachable, a list failed or a stop failed.
        public let complete: Bool

        public init(stopped: [String], complete: Bool) {
            self.stopped = stopped
            self.complete = complete
        }
    }

    @discardableResult
    public static func reap(
        threadIds: [String],
        appScope: String,
        keptContainerIDs: Set<String>,
        dockerPath: String?,
        isThreadActive: (String) -> Bool = { _ in false },
        runner: Runner = liveRunner
    ) -> [String] {
        reapDetailed(
            threadIds: threadIds,
            appScope: appScope,
            keptContainerIDs: keptContainerIDs,
            dockerPath: dockerPath,
            isThreadActive: isThreadActive,
            runner: runner
        ).stopped
    }

    /// Lists the scope once and filters thread labels in Swift, case-insensitively,
    /// so an older uppercase label is still matched.
    public static func reapDetailed(
        threadIds: [String],
        appScope: String,
        keptContainerIDs: Set<String>,
        dockerPath: String?,
        isThreadActive: (String) -> Bool = { _ in false },
        runner: Runner = liveRunner
    ) -> ReapOutcome {
        guard let dockerPath, !threadIds.isEmpty, !appScope.isEmpty else {
            return ReapOutcome(stopped: [], complete: true)
        }
        guard daemonAvailable(dockerPath: dockerPath, runner: runner) else {
            return ReapOutcome(stopped: [], complete: false)
        }
        let wanted = Set(threadIds.map { $0.lowercased() })
        let listed = listScope(appScope: appScope, dockerPath: dockerPath, runner: runner)
        guard let listed else { return ReapOutcome(stopped: [], complete: false) }
        let candidates = listed.filter { !wanted.isDisjoint(with: $0.threadIds) }
        return stop(candidates, keptContainerIDs: keptContainerIDs, dockerPath: dockerPath, isThreadActive: isThreadActive, runner: runner)
    }

    /// Scope-wide pass for launch, quit and the crash watchdog: list every
    /// container carrying this app scope, group by its thread label, and stop
    /// the ones whose thread has no active run. A container without a thread
    /// label is never stopped.
    @discardableResult
    public static func reapScope(
        appScope: String,
        excludingThreads: Set<String>,
        keptContainerIDs: Set<String>,
        dockerPath: String?,
        isThreadActive: (String) -> Bool = { _ in false },
        runner: Runner = liveRunner
    ) -> [String] {
        reapScopeDetailed(
            appScope: appScope,
            excludingThreads: excludingThreads,
            keptContainerIDs: keptContainerIDs,
            dockerPath: dockerPath,
            isThreadActive: isThreadActive,
            runner: runner
        ).stopped
    }

    public static func reapScopeDetailed(
        appScope: String,
        excludingThreads: Set<String>,
        keptContainerIDs: Set<String>,
        dockerPath: String?,
        isThreadActive: (String) -> Bool = { _ in false },
        runner: Runner = liveRunner
    ) -> ReapOutcome {
        guard let dockerPath, !appScope.isEmpty else {
            return ReapOutcome(stopped: [], complete: true)
        }
        guard daemonAvailable(dockerPath: dockerPath, runner: runner) else {
            return ReapOutcome(stopped: [], complete: false)
        }
        guard let listed = listScope(appScope: appScope, dockerPath: dockerPath, runner: runner) else {
            return ReapOutcome(stopped: [], complete: false)
        }
        let excluded = Set(excludingThreads.map { $0.lowercased() })
        let candidates = listed.filter { entry in
            guard !entry.threadIds.isEmpty else { return false }
            return entry.threadIds.isDisjoint(with: excluded)
        }
        return stop(candidates, keptContainerIDs: keptContainerIDs, dockerPath: dockerPath, isThreadActive: isThreadActive, runner: runner)
    }

    struct ListedContainer: Equatable {
        let id: String
        /// Lowercased thread labels. A container can only carry one.
        let threadIds: Set<String>
    }

    /// `--no-trunc` keeps the ids canonical; the label is lowercased in Swift so
    /// labels written before the shim normalized case still match.
    static func listScope(appScope: String, dockerPath: String, runner: Runner) -> [ListedContainer]? {
        let result = runner(
            dockerPath,
            [
                "ps", "--no-trunc",
                "--filter", "label=\(scopeLabel)=\(appScope)",
                "--format", "{{.ID}} {{.Label \"\(threadLabel)\"}}",
            ],
            commandTimeout
        )
        guard result.succeeded else {
            log.error("container list failed scope=\(appScope, privacy: .public) stderr=\(result.stderrTail, privacy: .public)")
            return nil
        }
        return result.stdout.split(whereSeparator: { $0.isNewline }).compactMap { line in
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard let first = fields.first else { return nil }
            let id = String(first)
            let threads = fields.dropFirst().map { String($0).lowercased() }.filter { !$0.isEmpty }
            return ListedContainer(id: id, threadIds: Set(threads))
        }
    }

    /// True only when the container carries this app scope and the caller's
    /// thread label (both compared lowercased).
    public static func containerOwned(
        byThread thread: String,
        appScope: String,
        containerID: String,
        dockerPath: String?,
        runner: Runner = liveRunner
    ) -> Bool {
        guard let dockerPath, !appScope.isEmpty else { return false }
        let result = runner(
            dockerPath,
            ["inspect", "--format", "{{json .Config.Labels}}", containerID],
            commandTimeout
        )
        guard result.succeeded,
              let data = result.stdout.data(using: .utf8),
              let labels = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              labels[scopeLabel] == appScope else { return false }
        return labels[threadLabel]?.lowercased() == thread.lowercased()
    }

    public static func containerOwned(
        byScope appScope: String, containerID: String, dockerPath: String?, runner: Runner = liveRunner
    ) -> Bool {
        guard let dockerPath, !appScope.isEmpty else { return false }
        let result = runner(dockerPath, ["inspect", "--format", "{{json .Config.Labels}}", containerID], commandTimeout)
        guard result.succeeded,
              let data = result.stdout.data(using: .utf8),
              let labels = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return false }
        return labels[scopeLabel] == appScope
    }

    /// A kept id may be a full 64-char id or Docker's 12-char form.
    static func isKept(_ containerID: String, keptContainerIDs: Set<String>) -> Bool {
        let id = containerID.lowercased()
        return keptContainerIDs.contains { kept in
            let other = kept.lowercased()
            let shorter = id.count <= other.count ? id : other
            let longer = id.count <= other.count ? other : id
            return shorter.count >= 12 && longer.hasPrefix(shorter)
        }
    }

    private static func daemonAvailable(dockerPath: String, runner: Runner) -> Bool {
        let result = runner(dockerPath, ["info"], daemonProbeTimeout)
        guard result.succeeded else {
            log.info("container reap skipped: docker daemon unavailable stderr=\(result.stderrTail, privacy: .public)")
            return false
        }
        return true
    }

    /// One stop per container, each preceded by the ownership/activity check.
    private static func stop(
        _ candidates: [ListedContainer],
        keptContainerIDs: Set<String>,
        dockerPath: String,
        isThreadActive: (String) -> Bool,
        runner: Runner
    ) -> ReapOutcome {
        var stopped: [String] = []
        var complete = true
        for candidate in candidates {
            guard !isKept(candidate.id, keptContainerIDs: keptContainerIDs) else { continue }
            guard candidate.threadIds.allSatisfy({ !isThreadActive($0) }) else { continue }
            let result = runner(dockerPath, ["stop", candidate.id], commandTimeout)
            guard result.succeeded else {
                complete = false
                log.error("container stop failed id=\(candidate.id, privacy: .public) stderr=\(result.stderrTail, privacy: .public)")
                continue
            }
            stopped.append(candidate.id)
        }
        if !stopped.isEmpty {
            log.info("stopped containers=\(stopped.joined(separator: ","), privacy: .public)")
        }
        return ReapOutcome(stopped: stopped, complete: complete)
    }
}
