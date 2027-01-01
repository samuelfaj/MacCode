import CoreModel
import Darwin
import Foundation

/// Runs the Docker engine's virtual machine on the efficient cores while Bots work in it on battery in the low power
/// mode: the same work for less than half the energy, in two to three times the time.
///
/// The lease heartbeats of the live Bot runs drive it, so without a run the machine is always at full speed. A run
/// also gets ready and starts at full speed: that is what the user waits for, and its checks have tight time limits.
public final class BotVMPriority: @unchecked Sendable {
    public static let shared = BotVMPriority()
    static let fullSpeedStart: TimeInterval = 60
    /// Getting ready can create a container.
    static let fullSpeedPreparation: TimeInterval = 5 * 60

    private let mode: @Sendable () -> LowPowerMode
    private let findMachine: @Sendable () -> pid_t?
    private let isMachine: @Sendable (pid_t) -> Bool
    private let setBackground: @Sendable (pid_t, Bool) -> Void
    private let lock = NSLock()
    private var runs: Set<String> = []
    private var fullSpeedUntil = Date.distantPast
    private var slowed: pid_t?

    /// Tests pass their own machine, so they never touch the user's.
    init(
        mode: @escaping @Sendable () -> LowPowerMode = { .current() },
        findMachine: @escaping @Sendable () -> pid_t? = {
            BotComputerDockerCLI.isRunningUnderXCTest
                ? nil : BotVMPriority.machines(of: [BotComputerDockerCLI.engineName]).first
        },
        isMachine: @escaping @Sendable (pid_t) -> Bool = BotVMPriority.isVirtualMachine,
        setBackground: @escaping @Sendable (pid_t, Bool) -> Void = { pid, background in
            setpriority(PRIO_DARWIN_PROCESS, id_t(pid), background ? PRIO_DARWIN_BG : 0)
        }
    ) {
        self.mode = mode
        self.findMachine = findMachine
        self.isMachine = isMachine
        self.setBackground = setBackground
    }

    /// A run is about to get its machine ready.
    public func runIsComing(now: Date = Date()) {
        lock.withLock {
            fullSpeedUntil = now.addingTimeInterval(Self.fullSpeedPreparation)
            apply(now: now)
        }
    }

    public func runStarted(_ runID: String, now: Date = Date()) {
        lock.withLock {
            runs.insert(runID)
            fullSpeedUntil = now.addingTimeInterval(Self.fullSpeedStart)
            apply(now: now)
        }
    }

    /// Called every few seconds while a run lives.
    public func refresh(now: Date = Date()) {
        lock.withLock { apply(now: now) }
    }

    public func runEnded(_ runID: String, now: Date = Date()) {
        lock.withLock {
            guard runs.remove(runID) != nil else { return }
            apply(now: now)
        }
    }

    /// A session that crashed may have left a machine slow. Called once at launch, when no run is live.
    public static func restoreAfterCrash() {
        for machine in machines(of: Array(appByEngine.keys)) {
            setpriority(PRIO_DARWIN_PROCESS, id_t(machine), 0)
        }
    }

    private func apply(now: Date) {
        let wantsSlow = !runs.isEmpty && now >= fullSpeedUntil && mode().slowsCommands
            // The user drives a Bot's desktop, which must answer at once.
            && !BotComputerControl.shared.isAnyControlledByUser
        // The engine may have restarted, and its old process id may be another program's by now.
        let current = slowed.flatMap { isMachine($0) ? $0 : nil }
        if wantsSlow {
            if current == nil, let machine = findMachine() {
                setBackground(machine, true)
                slowed = machine
            }
        } else {
            if let current { setBackground(current, false) }
            slowed = nil
        }
    }

    // MARK: - The engine's process

    /// By the name `docker info` gives. Kiri and Docker Desktop use Apple's Virtualization framework.
    // ponytail: OrbStack has its own machine monitor, which this does not look for; Bots there keep full speed.
    private static let appByEngine = ["Kiri": "/Kiri.app/", "Docker Desktop": "/Docker.app/"]

    /// The framework runs the virtual CPUs in a service process of its own, one per machine. Other apps have machines
    /// too, so only one that works for the engine's app counts.
    static func machines(of engines: [String]) -> [pid_t] {
        let apps = engines.compactMap { appByEngine[$0] }
        guard !apps.isEmpty else { return [] }
        return (AgentResourceReaper.allPIDs() ?? []).filter { pid in
            guard isVirtualMachine(pid),
                  let app = responsibleProcess(pid).flatMap(ProviderProcessExecutablePath.read) else { return false }
            return apps.contains { app.contains($0) }
        }
    }

    static func isVirtualMachine(_ pid: pid_t) -> Bool {
        ProviderProcessExecutablePath.read(pid: pid)?.hasSuffix("/com.apple.Virtualization.VirtualMachine") == true
    }

    /// The app a helper process works for, as Activity Monitor and the privacy prompts name it.
    private static func responsibleProcess(_ pid: pid_t) -> pid_t? {
        typealias Lookup = @convention(c) (pid_t) -> pid_t
        let anyImage = UnsafeMutableRawPointer(bitPattern: -2)
        guard let symbol = dlsym(anyImage, "responsibility_get_pid_responsible_for_pid") else { return nil }
        let responsible = unsafeBitCast(symbol, to: Lookup.self)(pid)
        return responsible > 0 ? responsible : nil
    }
}
