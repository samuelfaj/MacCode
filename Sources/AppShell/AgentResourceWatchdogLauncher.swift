import AgentRuntime
import Darwin
import Foundation
import os

/// Starts the detached process that reaps MacCode's agent processes when the
/// app dies without `applicationWillTerminate` (crash, Force Quit, SIGKILL).
/// The watchdog lives in the app's own Application Support scope, so the debug
/// app and the user's app never touch each other's processes.
public enum AgentResourceWatchdogLauncher {
    public static let stateFileName = "reaper-watchdog.pid"
    private static let log = Logger(subsystem: "io.remotecode.app", category: "reaper-watchdog")

    private struct State: Codable, Equatable {
        var watchdogPID: Int32
        var watchdogStartTimeSec: Int64
        var appPID: Int32
    }

    /// Spawns one watchdog for this app pid. A watchdog left by an earlier
    /// launch whose app pid is already dead is stopped first.
    @discardableResult
    public static func start(
        appSupportDirectory: URL,
        appPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        serviceBinary: URL? = AgentSkillInstaller.resolveServiceBinary(),
        fileManager: FileManager = .default
    ) -> Int32? {
        guard let binary = serviceBinary else {
            log.error("service binary missing; crash watchdog not started")
            return nil
        }
        guard let appStart = AgentResourceWatchdog.processStartTimeSec(appPID) else { return nil }
        let stateURL = appSupportDirectory.appendingPathComponent(stateFileName)
        killStaleWatchdog(at: stateURL, fileManager: fileManager)

        let arguments = [
            binary.path,
            AgentResourceWatchdog.modeName,
            "--app-pid", String(appPID),
            "--app-start", String(appStart),
            "--owner-scope", appSupportDirectory.path,
        ]
        guard let watchdogPID = spawnDetached(binary: binary, arguments: arguments) else {
            log.error("posix_spawn failed; crash watchdog not started")
            return nil
        }
        guard let watchdogStart = AgentResourceWatchdog.processStartTimeSec(watchdogPID) else {
            _ = kill(watchdogPID, SIGTERM)
            return nil
        }
        let state = State(watchdogPID: watchdogPID, watchdogStartTimeSec: watchdogStart, appPID: appPID)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
        return watchdogPID
    }

    /// Normal quit: the quit sweep already ran, so the watchdog must exit
    /// without reaping.
    public static func stop(appSupportDirectory: URL, fileManager: FileManager = .default) {
        let stateURL = appSupportDirectory.appendingPathComponent(stateFileName)
        if let state = loadState(at: stateURL), isActiveWatchdog(state), AgentResourceWatchdog.isAlive(state.watchdogPID) {
            _ = kill(state.watchdogPID, SIGTERM)
        }
        try? fileManager.removeItem(at: stateURL)
    }

    private static func killStaleWatchdog(at stateURL: URL, fileManager: FileManager) {
        guard let state = loadState(at: stateURL), isActiveWatchdog(state) else {
            try? fileManager.removeItem(at: stateURL)
            return
        }
        guard let command = AgentResourceWatchdog.commandLine(state.watchdogPID),
              let staleAppPID = appPIDFromCommandLine(command),
              !AgentResourceWatchdog.isAlive(staleAppPID)
        else { return }
        _ = kill(state.watchdogPID, SIGTERM)
    }

    private static func isActiveWatchdog(_ state: State) -> Bool {
        guard AgentResourceWatchdog.processStartTimeSec(state.watchdogPID) == state.watchdogStartTimeSec,
              let command = AgentResourceWatchdog.commandLine(state.watchdogPID)
        else { return false }
        return command.contains(AgentResourceWatchdog.modeName)
    }

    private static func appPIDFromCommandLine(_ command: String) -> Int32? {
        let parts = command.split(separator: " ")
        guard let index = parts.firstIndex(of: "--app-pid"), parts.indices.contains(index + 1) else {
            return nil
        }
        return Int32(parts[index + 1])
    }

    private static func loadState(at url: URL) -> State? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    /// POSIX_SPAWN_SETSID keeps the watchdog out of the app's process group, so
    /// a Force Quit of the app does not take it down.
    private static func spawnDetached(binary: URL, arguments: [String]) -> Int32? {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        _ = posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        _ = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        defer { for argument in argv { free(argument) } }
        var envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment
            .map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer { for entry in envp { free(entry) } }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, binary.path, &actions, &attributes, &argv, &envp)
        return result == 0 ? pid : nil
    }
}
