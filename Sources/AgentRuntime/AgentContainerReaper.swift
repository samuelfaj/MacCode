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
        public let timedOut: Bool

        public init(status: Int32, stdout: String, timedOut: Bool = false) {
            self.status = status
            self.stdout = stdout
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
            return CommandResult(status: 127, stdout: "")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return CommandResult(status: 127, stdout: "")
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = finished.wait(timeout: .now() + 2)
            return CommandResult(status: -1, stdout: "", timedOut: true)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return CommandResult(
            status: process.terminationStatus,
            stdout: String(decoding: data, as: UTF8.self)
        )
    }

    public static let liveRunner: Runner = { executable, arguments, timeout in
        runProcess(executable: executable, arguments: arguments, timeout: timeout)
    }

    /// One daemon probe per pass, then one `docker ps` per thread. Only
    /// containers that carry this thread label and this app scope are stopped,
    /// and kept container ids are skipped. Returns the ids it asked Docker to
    /// stop (empty when the daemon is down or the stop failed).
    @discardableResult
    public static func reap(
        threadIds: [String],
        appScope: String,
        keptContainerIDs: Set<String>,
        dockerPath: String?,
        runner: Runner = liveRunner
    ) -> [String] {
        guard let dockerPath, !threadIds.isEmpty, !appScope.isEmpty else { return [] }
        guard daemonAvailable(dockerPath: dockerPath, runner: runner) else { return [] }

        var candidates: [String] = []
        var seen: Set<String> = []
        for threadId in threadIds {
            let result = runner(
                dockerPath,
                [
                    "ps", "-q",
                    "--filter", "label=\(threadLabel)=\(threadId)",
                    "--filter", "label=\(scopeLabel)=\(appScope)",
                ],
                commandTimeout
            )
            guard result.succeeded else {
                log.error("container list failed thread=\(threadId, privacy: .public)")
                continue
            }
            for token in result.stdout.split(whereSeparator: { $0.isWhitespace }) {
                let containerID = String(token)
                guard !keptContainerIDs.contains(containerID) else { continue }
                if seen.insert(containerID).inserted { candidates.append(containerID) }
            }
        }
        return stop(candidates, dockerPath: dockerPath, runner: runner)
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
        runner: Runner = liveRunner
    ) -> [String] {
        guard let dockerPath, !appScope.isEmpty else { return [] }
        guard daemonAvailable(dockerPath: dockerPath, runner: runner) else { return [] }

        let result = runner(
            dockerPath,
            [
                "ps",
                "--filter", "label=\(scopeLabel)=\(appScope)",
                "--format", "{{.ID}} {{.Label \"\(threadLabel)\"}}",
            ],
            commandTimeout
        )
        guard result.succeeded else {
            log.error("container list failed scope=\(appScope, privacy: .public)")
            return []
        }

        var candidates: [String] = []
        var seen: Set<String> = []
        for line in result.stdout.split(whereSeparator: { $0.isNewline }) {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count >= 2 else { continue }
            let containerID = String(fields[0])
            let threadID = String(fields[1])
            guard !threadID.isEmpty, !excludingThreads.contains(threadID) else { continue }
            guard !keptContainerIDs.contains(containerID) else { continue }
            if seen.insert(containerID).inserted { candidates.append(containerID) }
        }
        return stop(candidates, dockerPath: dockerPath, runner: runner)
    }

    private static func daemonAvailable(dockerPath: String, runner: Runner) -> Bool {
        guard runner(dockerPath, ["info"], daemonProbeTimeout).succeeded else {
            log.info("container reap skipped: docker daemon unavailable")
            return false
        }
        return true
    }

    private static func stop(_ candidates: [String], dockerPath: String, runner: Runner) -> [String] {
        guard !candidates.isEmpty else { return [] }
        let result = runner(dockerPath, ["stop"] + candidates, commandTimeout)
        guard result.succeeded else {
            log.error("container stop failed ids=\(candidates.joined(separator: ","), privacy: .public)")
            return []
        }
        log.info("stopped containers=\(candidates.joined(separator: ","), privacy: .public)")
        return candidates
    }
}
