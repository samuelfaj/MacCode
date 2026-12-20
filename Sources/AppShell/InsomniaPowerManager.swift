import Foundation
import AppKit
import IOKit.pwr_mgt
import CoreGraphics
import AgentRuntime

public struct InsomniaPowerOptions: Equatable, Sendable {
    public static let defaultSession = InsomniaPowerOptions(
        allowDisplaySleep: true,
        allowSystemSleepWhenDisplayClosed: false,
        allowScreenSaverAfter45MinutesOfInactivity: true,
        allowDisplaySleepOnBattery: true
    )

    public let allowDisplaySleep: Bool
    public let allowSystemSleepWhenDisplayClosed: Bool
    public let allowScreenSaverAfter45MinutesOfInactivity: Bool
    public let allowDisplaySleepOnBattery: Bool

    public init(
        allowDisplaySleep: Bool,
        allowSystemSleepWhenDisplayClosed: Bool,
        allowScreenSaverAfter45MinutesOfInactivity: Bool,
        allowDisplaySleepOnBattery: Bool
    ) {
        self.allowDisplaySleep = allowDisplaySleep
        self.allowSystemSleepWhenDisplayClosed = allowSystemSleepWhenDisplayClosed
        self.allowScreenSaverAfter45MinutesOfInactivity = allowScreenSaverAfter45MinutesOfInactivity
        self.allowDisplaySleepOnBattery = allowDisplaySleepOnBattery
    }
}

@MainActor
public protocol InsomniaPowerManaging: AnyObject {
    @discardableResult
    func activate(reason: String, options: InsomniaPowerOptions) -> Bool
    func deactivate()
    func releaseProcessAssertions()
    /// Tells the manager the Mac's current power source. Battery drops the
    /// display-sleep assertion unless the option disables that drop; system
    /// sleep stays prevented.
    func setOnBattery(_ onBattery: Bool)
    /// Reports a privileged enable that failed after activate() had already
    /// returned true. Fires on the main actor only for the session still active.
    func setDeferredActivationFailureHandler(_ handler: @escaping @MainActor () -> Void)
}

extension InsomniaPowerManaging {
    public func setOnBattery(_ onBattery: Bool) {}
    public func setDeferredActivationFailureHandler(_ handler: @escaping @MainActor () -> Void) {}
}

@MainActor
public final class MacOSInsomniaPowerManager: InsomniaPowerManaging {
    private static let screenSaverInactivityInterval: TimeInterval = 45 * 60
    // deinit is nonisolated and runs only after the last reference is gone, so it
    // may read these handles directly to release them.
    nonisolated(unsafe) private(set) var systemSleepAssertion: IOPMAssertionID = 0
    nonisolated(unsafe) private var closedDisplaySleepAssertion: IOPMAssertionID = 0
    nonisolated(unsafe) private var displaySleepAssertion: IOPMAssertionID = 0
    private var clamshellSleepDisabled = false
    private var onBattery = false
    private(set) var sessionActive = false
    /// Bumped whenever the session ends or is replaced; async privileged completions compare against it.
    private var sessionGeneration = 0
    private var reason: String = "MacCode Insomnia"
    private var options: InsomniaPowerOptions = .defaultSession
    private var screenSaverTimer: Timer?
    /// Tail of the privileged op queue. Ops run one at a time on the main actor, so
    /// helper session and SleepDisabled ownership never interleave across sessions.
    private(set) var privilegedQueue: Task<Void, Never>?
    /// A timed-out watcher clear is still pending. The next enable waits for it.
    private var clearPending = false

    /// Test seam: whether any keep-awake assertion is currently held.
    var holdsProcessAssertionsForTesting: Bool {
        systemSleepAssertion != 0 || closedDisplaySleepAssertion != 0 || displaySleepAssertion != 0
    }
    private var deferredActivationFailureHandler: (@MainActor () -> Void)?

    /// Replaces the privileged helper and the IOKit calls. Only tests set it, so
    /// the real pmset helper and the Mac's power state are never touched.
    struct Seams {
        let runPrivilegedPMSet: (Bool, Int32?, URL?, URL?) -> Bool
        let rootDomainSleepDisabled: () -> Bool
        let setClamshellSleepDisabled: (Bool) -> Bool
        /// Replaces the cached-helper stop-file write. Tests only.
        var disableCachedPermission: (() -> Bool)? = nil
    }
    private let seams: Seams?
    private lazy var privilegedPMSet = PrivilegedPMSetSleepDisabler(
        runPrivilegedPMSet: seams?.runPrivilegedPMSet ?? { disabled, watchProcessID, stopFile, sessionDirectory in
            RunAsUserProcessBootstrap.runPrivilegedPMSet(
                disabled: disabled,
                watchProcessID: watchProcessID,
                stopFile: stopFile,
                sessionDirectory: sessionDirectory
            )
        },
        rootDomainSleepDisabled: { [weak self] in
            self?.rootDomainSleepDisabled() ?? false
        }
    )

    public init() {
        seams = nil
    }

    init(seams: Seams) {
        self.seams = seams
    }

    @discardableResult
    public func activate(reason: String, options: InsomniaPowerOptions) -> Bool {
        if clamshellSleepDisabled, options.allowSystemSleepWhenDisplayClosed {
            deactivate()
        } else {
            releaseProcessAssertions()
        }
        self.reason = reason
        self.options = options

        let level = IOPMAssertionLevel(kIOPMAssertionLevelOn)
        let systemStatus = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            level,
            reason as CFString,
            &systemSleepAssertion
        )

        guard systemStatus == kIOReturnSuccess else {
            deactivate()
            return false
        }

        if !options.allowSystemSleepWhenDisplayClosed {
            guard createClosedDisplaySleepAssertion() else {
                deactivate()
                return false
            }
            // PERF: privileged pmset path is slow (admin dialog + poll).
            // Fire it on a background Task so activate() returns to the
            // main actor immediately; deactivate() is called if it fails.
            let generation = sessionGeneration
            enqueuePrivileged { [weak self] in
                await self?.enableClamshellSleep(generation: generation)
            }
        }
        if shouldPreventDisplaySleep(), !createDisplaySleepAssertion() {
            deactivate()
            return false
        }
        startScreenSaverTimerIfNeeded()
        sessionActive = true
        return true
    }

    public func setOnBattery(_ onBattery: Bool) {
        guard onBattery != self.onBattery else { return }
        self.onBattery = onBattery
        guard sessionActive else { return }
        refreshDisplaySleepAssertion()
    }

    public func setDeferredActivationFailureHandler(_ handler: @escaping @MainActor () -> Void) {
        deferredActivationFailureHandler = handler
    }

    public func releaseProcessAssertions() {
        sessionGeneration += 1
        sessionActive = false
        screenSaverTimer?.invalidate()
        screenSaverTimer = nil
        if systemSleepAssertion != 0 {
            IOPMAssertionRelease(systemSleepAssertion)
            systemSleepAssertion = 0
        }
        if closedDisplaySleepAssertion != 0 {
            IOPMAssertionRelease(closedDisplaySleepAssertion)
            closedDisplaySleepAssertion = 0
        }
        releaseDisplaySleepAssertion()
    }

    public func deactivate() {
        releaseProcessAssertions()
        guard clamshellSleepDisabled else { return }
        enqueuePrivileged { [weak self] in
            await self?.disableClamshellSleep()
        }
    }

    /// Appends a privileged op behind the ops already queued. Callers never await
    /// the enqueue itself, so an op may enqueue another op without deadlocking.
    private func enqueuePrivileged(_ operation: @escaping @MainActor () async -> Void) {
        let previous = privilegedQueue
        privilegedQueue = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    /// Runs one enable. The session generation is checked when the op starts and
    /// again after the helper returns. A session that ended in between keeps nothing
    /// and never fails or touches a newer session.
    private func enableClamshellSleep(generation: Int) async {
        guard generation == sessionGeneration else { return }
        let enabled = await ensureClamshellSleepDisabledAsync()
        if generation == sessionGeneration {
            if !enabled {
                deactivate()
                deferredActivationFailureHandler?()
            }
        } else if enabled {
            // The newer session's enable is queued behind this op, so undo ours first.
            await disableClamshellSleep()
        }
    }

    private func disableClamshellSleep() async {
        if !setClamshellSleepDisabled(false) || rootDomainSleepDisabled() {
            await runPrivilegedDeactivateAsync()
        } else {
            clamshellSleepDisabled = rootDomainSleepDisabled()
        }
    }

    private func createClosedDisplaySleepAssertion() -> Bool {
        guard closedDisplaySleepAssertion == 0 else { return true }
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &closedDisplaySleepAssertion
        )
        if status != kIOReturnSuccess {
            closedDisplaySleepAssertion = 0
        }
        return status == kIOReturnSuccess
    }

    private func setClamshellSleepDisabled(_ disabled: Bool) -> Bool {
        if let seams {
            guard seams.setClamshellSleepDisabled(disabled) else { return false }
            clamshellSleepDisabled = disabled
            return true
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }

        var connection = io_connect_t()
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess else {
            return false
        }
        defer { IOServiceClose(connection) }

        var outputCount: UInt32 = 0
        let input: [UInt64] = [disabled ? 1 : 0]
        let status = input.withUnsafeBufferPointer { buffer in
            IOConnectCallScalarMethod(
                connection,
                UInt32(kPMSetClamshellSleepState),
                buffer.baseAddress,
                1,
                nil,
                &outputCount
            )
        }
        guard status == kIOReturnSuccess else { return false }
        if rootDomainSleepDisabled(service) != disabled { return false }
        clamshellSleepDisabled = disabled
        return true
    }

    /// Pure IOKit read with no manager state. The privileged helper queue calls it off the main actor.
    nonisolated private func rootDomainSleepDisabled() -> Bool {
        if let seams { return seams.rootDomainSleepDisabled() }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        return rootDomainSleepDisabled(service)
    }

    nonisolated private func rootDomainSleepDisabled(_ service: io_service_t) -> Bool {
        guard let value = IORegistryEntryCreateCFProperty(
            service,
            "SleepDisabled" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return false
        }
        return (value as? Bool) == true
    }

    // PERF: async poll — uses Task.sleep instead of Thread.sleep so the
    // calling thread (never main) is not burned during the 2 s wait.
    private func waitForRootDomainSleepDisabledAsync(_ disabled: Bool) async -> Bool {
        let timeout: TimeInterval = 2
        let intervalNs: UInt64 = 50_000_000 // 50 ms
        let start = Date()
        while true {
            let elapsed = Date().timeIntervalSince(start)
            let satisfied = rootDomainSleepDisabled() == disabled
            switch InsomniaPollDecider.pollDecision(elapsed: elapsed, timeout: timeout, satisfied: satisfied) {
            case .done: return true
            case .timedOut: return false
            case .keepPolling: try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    // PERF: async variant of ensureClamshellSleepDisabled — the privileged
    // pmset helper is dispatched to a detached background task so the main
    // actor is never blocked.
    private func ensureClamshellSleepDisabledAsync() async -> Bool {
        if clearPending {
            // A previous watcher still holds SleepDisabled. Its exit would undo this enable.
            guard await waitForRootDomainSleepDisabledAsync(false) else { return false }
            clearPending = false
        }
        if rootDomainSleepDisabled() {
            clamshellSleepDisabled = true
            return true
        }
        if setClamshellSleepDisabled(true) { return true }
        // Capture privilegedPMSet reference so the detached task can call it
        // without capturing self (avoids retain cycle and actor isolation issues).
        let pmSet = privilegedPMSet
        let succeeded = await Task.detached(priority: .userInitiated) {
            pmSet.setDisabled(true)
        }.value
        guard succeeded else {
            NSLog("RemoteCode Insomnia privileged pmset failed.")
            return false
        }
        let effective = rootDomainSleepDisabled()
        if effective { clamshellSleepDisabled = true }
        return effective
    }

    // PERF: async variant of the privileged-pmset disable path used in deactivate.
    // The cached stop-file write, the cached-helper wait and the one-shot helper
    // call all run off the main actor. The queue keeps this op ordered.
    private func runPrivilegedDeactivateAsync() async {
        let pmSet = privilegedPMSet
        let seamCached = seams?.disableCachedPermission
        let cachedDisabled = await Task.detached(priority: .userInitiated) {
            seamCached?() ?? pmSet.disableUsingCachedPermission()
        }.value
        if cachedDisabled {
            if !(await waitForRootDomainSleepDisabledAsync(false)) {
                NSLog("RemoteCode Insomnia cached pmset disable did not clear before timeout.")
                clearPending = true
            }
        } else {
            // One-shot privileged disable — the helper blocks; run detached.
            let succeeded = await Task.detached(priority: .userInitiated) {
                pmSet.setDisabled(false)
            }.value
            if succeeded {
                clamshellSleepDisabled = false
            }
        }
        clamshellSleepDisabled = rootDomainSleepDisabled()
    }

    private func createDisplaySleepAssertion() -> Bool {
        guard displaySleepAssertion == 0 else { return true }
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &displaySleepAssertion
        )
        return status == kIOReturnSuccess
    }

    private func releaseDisplaySleepAssertion() {
        if displaySleepAssertion != 0 {
            IOPMAssertionRelease(displaySleepAssertion)
            displaySleepAssertion = 0
        }
    }

    private func shouldPreventDisplaySleep() -> Bool {
        InsomniaDisplaySleepPolicy.shouldPreventDisplaySleep(
            insomniaEnabled: true,
            onBattery: onBattery,
            allowDisplaySleep: options.allowDisplaySleep,
            allowDisplaySleepOnBattery: options.allowDisplaySleepOnBattery,
            allowScreenSaverAfter45MinutesOfInactivity: options.allowScreenSaverAfter45MinutesOfInactivity,
            inactiveLongEnoughForScreenSaver: inactiveLongEnoughForScreenSaver()
        )
    }

    private func inactiveLongEnoughForScreenSaver() -> Bool {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .null)
            >= Self.screenSaverInactivityInterval
    }

    private func startScreenSaverTimerIfNeeded() {
        guard !options.allowDisplaySleep,
              options.allowScreenSaverAfter45MinutesOfInactivity else { return }
        scheduleNextScreenSaverCheck()
    }

    /// PERF-MAC_SHELL_WINDOW-007: instead of a fixed 60s poll for the
    /// app's lifetime, reschedule adaptively: when the user is far below
    /// the 45m inactivity threshold, sleep most of the way to it (capped at
    /// 5 minutes) so the timer fires rarely; only near the threshold do we
    /// poll at the fine 60s cadence. This lets App Nap engage between
    /// checks while keeping the assertion transition accurate.
    private func scheduleNextScreenSaverCheck() {
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .null)
        let remaining = Self.screenSaverInactivityInterval - idle
        let interval: TimeInterval = remaining <= 60 ? 60 : min(300, remaining - 30)
        screenSaverTimer?.invalidate()
        screenSaverTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            // The timer is scheduled on the main run loop, so this runs on the main actor.
            MainActor.assumeIsolated { self?.refreshDisplaySleepAssertion() }
        }
    }

    private func refreshDisplaySleepAssertion() {
        if shouldPreventDisplaySleep() {
            _ = createDisplaySleepAssertion()
        } else {
            releaseDisplaySleepAssertion()
        }
        // Keep the adaptive cadence going while screen-saver mode is active.
        if !options.allowDisplaySleep, options.allowScreenSaverAfter45MinutesOfInactivity {
            scheduleNextScreenSaverCheck()
        }
    }

    deinit {
        if systemSleepAssertion != 0 { IOPMAssertionRelease(systemSleepAssertion) }
        if closedDisplaySleepAssertion != 0 { IOPMAssertionRelease(closedDisplaySleepAssertion) }
        if displaySleepAssertion != 0 { IOPMAssertionRelease(displaySleepAssertion) }
    }
}

// MARK: - Poll decision helper (pure, testable)

/// Decides the next action for a verification poll loop.
enum InsomniaPollDecision: Equatable {
    case keepPolling
    case done
    case timedOut
}

/// Pure, nonisolated decision logic for the root-domain sleep-disabled
/// verification poll. Extracted so it can be unit-tested without any
/// manager state or async machinery.
enum InsomniaPollDecider {
    nonisolated static func pollDecision(
        elapsed: TimeInterval,
        timeout: TimeInterval,
        satisfied: Bool
    ) -> InsomniaPollDecision {
        if satisfied { return .done }
        if elapsed >= timeout { return .timedOut }
        return .keepPolling
    }
}

// MARK: - Display-sleep policy (pure, testable)

/// Whether Insomnia may hold `PreventUserIdleDisplaySleep`. On battery the
/// display sleeps by default; only the system-sleep assertions stay, unless
/// `allowDisplaySleepOnBattery` is false.
enum InsomniaDisplaySleepPolicy {
    nonisolated static func shouldPreventDisplaySleep(
        insomniaEnabled: Bool,
        onBattery: Bool,
        allowDisplaySleep: Bool,
        allowDisplaySleepOnBattery: Bool,
        allowScreenSaverAfter45MinutesOfInactivity: Bool,
        inactiveLongEnoughForScreenSaver: Bool
    ) -> Bool {
        guard insomniaEnabled else { return false }
        if onBattery, allowDisplaySleepOnBattery { return false }
        if allowDisplaySleep { return false }
        if allowScreenSaverAfter45MinutesOfInactivity, inactiveLongEnoughForScreenSaver {
            return false
        }
        return true
    }
}

// MARK: -

final class PrivilegedPMSetSleepDisabler: @unchecked Sendable {
    private struct Session {
        let directory: URL
        let stopFile: URL
    }

    private let fileManager: FileManager
    private let processIdentifier: Int32
    private let makeSessionDirectory: () -> URL
    private let runPrivilegedPMSet: (Bool, Int32?, URL?, URL?) -> Bool
    private let rootDomainSleepDisabled: () -> Bool
    private var session: Session?

    init(
        fileManager: FileManager = .default,
        processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier,
        makeSessionDirectory: @escaping () -> URL = {
            FileManager.default.temporaryDirectory
                .appendingPathComponent("RemoteCodeInsomnia-\(UUID().uuidString)", isDirectory: true)
        },
        runPrivilegedPMSet: @escaping (Bool, Int32?, URL?, URL?) -> Bool,
        rootDomainSleepDisabled: @escaping () -> Bool
    ) {
        self.fileManager = fileManager
        self.processIdentifier = processIdentifier
        self.makeSessionDirectory = makeSessionDirectory
        self.runPrivilegedPMSet = runPrivilegedPMSet
        self.rootDomainSleepDisabled = rootDomainSleepDisabled
    }

    @discardableResult
    func setDisabled(_ disabled: Bool) -> Bool {
        if disabled {
            return enableWithReusablePermission()
        }
        let succeeded = runOneShotPMSet(disabled: false)
        if succeeded {
            session = nil
        }
        return succeeded
    }

    @discardableResult
    func disableUsingCachedPermission() -> Bool {
        guard let session else { return false }
        do {
            try Data().write(to: session.stopFile, options: .atomic)
            self.session = nil
            return true
        } catch {
            NSLog("RemoteCode Insomnia failed to signal cached pmset helper: %@", error.localizedDescription)
            return false
        }
    }

    private func enableWithReusablePermission() -> Bool {
        let session = makeSession()
        do {
            try fileManager.createDirectory(
                at: session.directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            NSLog("RemoteCode Insomnia failed to create pmset helper state: %@", error.localizedDescription)
            return false
        }

        guard runPrivilegedPMSet(true, processIdentifier, session.stopFile, session.directory) else {
            removeSessionDirectory(session)
            return false
        }
        guard rootDomainSleepDisabled() else {
            _ = signal(session)
            return false
        }
        self.session = session
        return true
    }

    private func runOneShotPMSet(disabled: Bool) -> Bool {
        runPrivilegedPMSet(disabled, nil, nil, nil)
    }

    private func makeSession() -> Session {
        let directory = makeSessionDirectory()
        return Session(
            directory: directory,
            stopFile: directory.appendingPathComponent("disable", isDirectory: false)
        )
    }

    private func signal(_ session: Session) -> Bool {
        do {
            try Data().write(to: session.stopFile, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func removeSessionDirectory(_ session: Session) {
        try? fileManager.removeItem(at: session.directory)
    }

}
