import Darwin
import Foundation
import os

/// Runs as a detached helper next to MacCode. When the app dies without
/// `applicationWillTerminate` (crash, Force Quit, SIGKILL), the app cannot run
/// its quit sweep, so this process waits for the app pid to exit and then reaps
/// every marked agent process of that app's own scope.
public enum AgentResourceWatchdog {
    public static let modeName = "reaper-watchdog"
    public static let defaultTermWait: TimeInterval = 10
    private static let log = Logger(subsystem: "io.remotecode.agent", category: "reaper-watchdog")

    /// Kernel start seconds for a pid, so a recycled pid is never mistaken for
    /// the app the watchdog was launched for.
    public static func processStartTimeSec(_ pid: Int32) -> Int64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int64(bitPattern: UInt64(info.pbi_start_tvsec))
    }

    public static func isAlive(_ pid: Int32) -> Bool {
        pid > 1 && kill(pid, 0) == 0
    }

    /// Full command line (argv joined) of a pid, used to identify a stale
    /// watchdog before signalling it.
    public static func commandLine(_ pid: Int32) -> String? {
        AgentResourceReaper.processArguments(pid: pid)?.command
    }

    /// Blocks until the app pid exits. Returns immediately when the pid is
    /// already gone or a different process now owns that pid.
    public static func waitForExit(pid: Int32, startTimeSec: Int64) {
        guard pid > 1, processStartTimeSec(pid) == startTimeSec else { return }
        let exited = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeProcessSource(
            identifier: pid,
            eventMask: .exit,
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { exited.signal() }
        source.resume()
        exited.wait()
        source.cancel()
    }

    /// Watchdog entry point. SIGTERM means the app is quitting on purpose and
    /// its quit sweep already ran: exit without reaping anything.
    public static func run(
        appPID: Int32,
        appStartTimeSec: Int64,
        ownerScope: String,
        termWait: TimeInterval = defaultTermWait
    ) {
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .utility))
        terminate.setEventHandler { Darwin.exit(0) }
        terminate.resume()

        waitForExit(pid: appPID, startTimeSec: appStartTimeSec)
        reapOrphansOfDeadApp(ownerScope: ownerScope, termWait: termWait)
        removeOwnPidFile(ownerScope: ownerScope)
    }

    /// Remove the launcher's pid file only when it still points at this
    /// watchdog, so a concurrent relaunch's newer file is never deleted.
    static func removeOwnPidFile(ownerScope: String) {
        let url = URL(fileURLWithPath: ownerScope).appendingPathComponent("reaper-watchdog.pid")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["watchdogPID"] as? Int32 ?? (object["watchdogPID"] as? Int).map(Int32.init)) == getpid() else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// The owner app is gone, so every marked process of this scope is an
    /// orphan: no thread is in use and every thread is treated as known-idle.
    public static func reapOrphansOfDeadApp(ownerScope: String, termWait: TimeInterval) {
        guard !ownerScope.isEmpty else { return }
        let rows = AgentResourceReaper.snapshot()
        let keptResources: AgentResourceReaper.KeptResources
        switch AgentResourceReaper.KeptResources.loadResult() {
        case .loaded(let resources):
            keptResources = resources
        case .unknown(let path):
            log.error("watchdog reap skipped kept_registry_unknown path=\(path, privacy: .public)")
            return
        }
        let kept = keptResources.processes.map {
            (pid: $0.pid, start: $0.startTimeSec)
        }
        let targets = selectOrphans(rows: rows, ownerScope: ownerScope, kept: kept, now: Date())
        if !targets.isEmpty {
            AgentResourceReaper.execute(
                targets,
                identity: AgentResourceReaper.identityMap(rows),
                termWait: termWait
            )
        }
        // The app is gone, so no thread has an active run: stop every labeled
        // container of this scope, still skipping kept ids.
        AgentContainerReaper.reapScope(
            appScope: ownerScope,
            excludingThreads: [],
            keptContainerIDs: keptResources.containers,
            dockerPath: AgentContainerReaper.dockerPath()
        )
    }

    /// Pure selection for a dead owner app. Other app scopes are untouched.
    public static func selectOrphans(
        rows: [AgentResourceReaper.AgentProcessRow],
        ownerScope: String,
        kept: [(pid: Int32, start: Int64)],
        now: Date
    ) -> [AgentResourceReaper.ReapTarget] {
        let matches = AgentResourceReaper.select(
            rows: rows,
            ownerScope: ownerScope,
            threadsInUse: [],
            endedThreads: [:],
            isKnownThread: { _ in true },
            now: now,
            graceFor: { _ in 0 },
            kept: kept,
            protectedPIDs: []
        )
        return matches
    }
}
