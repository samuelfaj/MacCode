import Foundation
import os

private let externalLog = Logger(subsystem: "io.remotecode.agent", category: "external-resources")

/// Compose projects and booted simulators an agent thread started. The shims
/// append JSONL under the app scope; this type reads it for the reapers.
public enum AgentExternalResources {
    public static let composeFileName = "agent-compose-projects.jsonl"
    public static let simulatorFileName = "agent-simulators.jsonl"

    public struct ComposeProject: Sendable, Equatable, Decodable {
        public let thread: String
        public let scope: String
        public let project: String
        public let cwd: String?
    }

    public struct BootedSimulator: Sendable, Equatable, Decodable {
        public let thread: String
        public let scope: String
        public let udid: String
    }

    static func lines(path: String) -> [[String: Any]] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        }
    }

    /// Compose normalizes project names to lowercase `[a-z0-9_-]`.
    public static func sanitizeProjectName(_ raw: String) -> String {
        let lower = raw.lowercased()
        var out = ""
        for character in lower {
            if character.isLetter || character.isNumber || character == "-" || character == "_" {
                out.append(character)
            } else if !out.isEmpty && out.last != "-" {
                out.append("-")
            }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "-_."))
    }

    public static func composeProjects(appScope: String, threadIds: Set<String>) -> [ComposeProject] {
        let path = (appScope as NSString).appendingPathComponent(composeFileName)
        return lines(path: path).compactMap { raw in
            guard let thread = raw["thread"] as? String,
                  let scope = raw["scope"] as? String,
                  let project = raw["project"] as? String,
                  !project.isEmpty,
                  (threadIds.isEmpty || threadIds.contains(thread.lowercased())),
                  scope == appScope else { return nil }
            return ComposeProject(thread: thread.lowercased(), scope: scope, project: project, cwd: raw["cwd"] as? String)
        }
    }

    /// Records for this scope; `udid` may be a device name when the agent
    /// booted by name, so callers must resolve against the booted list.
    public static func simulators(appScope: String, threadIds: Set<String>) -> [BootedSimulator] {
        let path = (appScope as NSString).appendingPathComponent(simulatorFileName)
        return lines(path: path).compactMap { raw in
            guard let thread = raw["thread"] as? String,
                  let scope = raw["scope"] as? String,
                  let udid = raw["udid"] as? String,
                  !udid.isEmpty,
                  (threadIds.isEmpty || threadIds.contains(thread.lowercased())),
                  scope == appScope else { return nil }
            return BootedSimulator(thread: thread.lowercased(), scope: scope, udid: udid.lowercased())
        }
    }

    /// Booted simulator udids, or nil when the query failed (caller must not
    /// guess). Injected runner keeps tests off real xcrun.
    public static func bootedUDIDs(
        xcrunPath: String,
        runner: AgentContainerReaper.Runner = AgentContainerReaper.liveRunner
    ) -> Set<String>? {
        let result = runner(xcrunPath, ["simctl", "list", "devices", "booted", "-j"], 15)
        guard result.succeeded,
              let root = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any],
              let devices = root["devices"] as? [String: Any] else {
            externalLog.error("simulator list failed stderr=\(result.stderrTail, privacy: .public)")
            return nil
        }
        var booted: Set<String> = []
        for list in devices.values {
            guard let entries = list as? [[String: Any]] else { continue }
            for entry in entries where (entry["state"] as? String) == "Booted" {
                if let udid = entry["udid"] as? String { booted.insert(udid.lowercased()) }
            }
        }
        return booted
    }

    /// Shuts down recorded booted simulators of the reaped threads, skipping
    /// kept ones and threads that resumed. Tests inject the runner.
    @discardableResult
    public static func reapSimulators(
        appScope: String,
        threadIds: Set<String>,
        kept: Set<String>,
        isThreadActive: (String) -> Bool,
        xcrunPath: String = "/usr/bin/xcrun",
        runner: AgentContainerReaper.Runner = AgentContainerReaper.liveRunner
    ) -> Bool {
        let recorded = simulators(appScope: appScope, threadIds: threadIds)
        guard !recorded.isEmpty else { return true }
        guard let booted = bootedUDIDs(xcrunPath: xcrunPath, runner: runner) else { return false }
        var complete = true
        for record in recorded {
            guard !isThreadActive(record.thread), !kept.contains(record.udid) else { continue }
            for udid in booted where udid == record.udid || udid.hasPrefix(record.udid) {
                let result = runner(xcrunPath, ["simctl", "shutdown", udid], 30)
                if !result.succeeded {
                    complete = false
                    externalLog.error("simulator shutdown failed udid=\(udid, privacy: .public) stderr=\(result.stderrTail, privacy: .public)")
                } else {
                    externalLog.info("simulator shut down udid=\(udid, privacy: .public) thread=\(record.thread, privacy: .public)")
                }
            }
        }
        return complete
    }

    public struct UnknownOwner: Sendable, Equatable {
        public let pid: Int32
        public let command: String
        public let reason: String
    }

    /// Processes of this uid with no thread marker that listen on TCP or ran
    /// over an hour. They are reported only, never stopped.
    public static func unknownOwners(
        rows: [AgentResourceReaper.AgentProcessRow],
        ownPID: Int32,
        now: Date = Date(),
        lsofPath: String = "/usr/sbin/lsof",
        runner: AgentContainerReaper.Runner = AgentContainerReaper.liveRunner
    ) -> [UnknownOwner] {
        let uid = getuid()
        let listeners = runner(lsofPath, ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-u", "\(uid)", "-F", "p"], 10)
        var listening: Set<Int32> = []
        if listeners.succeeded {
            listening = Set(listeners.stdout.split(whereSeparator: \.isNewline).compactMap { line in
                line.hasPrefix("p") ? Int32(line.dropFirst()) : nil
            })
        }
        let nowSec = Int64(now.timeIntervalSince1970)
        return rows.compactMap { row in
            guard row.pid != ownPID, row.ppid == 1 else { return nil }
            guard row.env[AgentResourceReaper.threadMarkerKey] == nil else { return nil }
            guard !isSystemOrBundled(row.command) else { return nil }
            guard !isOwnHelper(row.command) else { return nil }
            let listens = listening.contains(row.pid)
            let old = nowSec - row.startTimeSec > 3600
            guard listens || old else { return nil }
            return UnknownOwner(pid: row.pid, command: row.command, reason: listens ? "listening" : "old")
        }
    }

    /// System daemons and code inside any app bundle are never ours to own.
    static func isSystemOrBundled(_ command: String) -> Bool {
        // Commands can live inside bundle paths with spaces ("Visual Studio
        // Code.app"), so never split at the first space to find the path.
        guard command.contains("/") else { return true }
        let excluded = [
            "/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/bin/",
            "/Library/Apple/", "/Library/Developer/", "/Library/Application Support/",
            "/Applications/Xcode", "/sbin/",
        ]
        if excluded.contains(where: { command.hasPrefix($0) }) { return true }
        return command.contains(".app/Contents/")
    }

    static func isOwnHelper(_ command: String) -> Bool {
        command.contains("RemoteCodeDistillService") || command.contains("reaper-watchdog")
            || command.contains("RemoteCodeDebug.app") || command.contains("MacCode.app")
    }

    /// Stops containers of recorded compose projects, never `compose down`.
    @discardableResult
    public static func reapComposeProjects(
        appScope: String,
        threadIds: Set<String>,
        keptContainerIDs: Set<String>,
        isThreadActive: (String) -> Bool,
        dockerPath: String?,
        runner: AgentContainerReaper.Runner = AgentContainerReaper.liveRunner
    ) -> Bool {
        guard let dockerPath else { return true }
        let projects = composeProjects(appScope: appScope, threadIds: threadIds)
        guard !projects.isEmpty else { return true }
        var complete = true
        for project in projects {
            guard !isThreadActive(project.thread) else { continue }
            let listed = runner(
                dockerPath,
                ["ps", "--no-trunc", "-q", "--filter", "label=com.docker.compose.project=\(project.project)"],
                15
            )
            guard listed.succeeded else {
                complete = false
                externalLog.error("compose list failed project=\(project.project, privacy: .public) stderr=\(listed.stderrTail, privacy: .public)")
                continue
            }
            for id in listed.stdout.split(whereSeparator: \.isWhitespace).map(String.init) {
                guard !AgentContainerReaper.isKept(id, keptContainerIDs: keptContainerIDs) else { continue }
                let stopped = runner(dockerPath, ["stop", id], 30)
                if !stopped.succeeded {
                    complete = false
                    externalLog.error("compose stop failed id=\(id, privacy: .public) stderr=\(stopped.stderrTail, privacy: .public)")
                }
            }
        }
        return complete
    }
}
