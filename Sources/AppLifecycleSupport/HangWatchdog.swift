import Foundation
import Darwin

/// Forensic-only MainActor hang detector (plan-final W0).
///
/// Pings the main queue periodically from an off-main timer. When acknowledgements
/// stop while the host is still awake, records a breach. **Never** mutates agent
/// run/thread status — only diagnostics.
public enum HangWatchdogAwakeState: String, Sendable, Equatable {
    case awake
    case displaySleep
    case appNap
    case unknown
}

/// Pure classification of a heartbeat gap. Sleep-aware: a long gap during
/// display sleep is not a hang (plan-final E-F-003).
public enum HangWatchdogGapKind: String, Sendable, Equatable {
    case hangLikely
    case suspendedOrSleep
    case normal
}

public enum HangWatchdogClassifier {
    /// Classifies an observed gap between scheduled main pings.
    /// - Parameters:
    ///   - gapSeconds: wall time a main ping waited for its answer
    ///   - hangThresholdSeconds: breach threshold while awake
    ///   - awake: current host awake state
    public static func classifyGap(
        gapSeconds: TimeInterval,
        hangThresholdSeconds: TimeInterval,
        awake: HangWatchdogAwakeState
    ) -> HangWatchdogGapKind {
        guard gapSeconds >= hangThresholdSeconds else { return .normal }
        switch awake {
        case .displaySleep, .appNap:
            return .suspendedOrSleep
        case .awake:
            return .hangLikely
        case .unknown:
            // Fail closed toward suspended so we never claim hang without awake proof.
            return .suspendedOrSleep
        }
    }

    /// Boot continuity: when boot UUID changes, prior PID samples belong to another boot.
    public static func bootIdChanged(previous: String?, current: String) -> Bool {
        guard let previous, !previous.isEmpty else { return false }
        return previous != current
    }
}

/// Side-context pack captured on hang breach (allowlisted, no secrets).
public struct HangWatchdogSideContext: Sendable, Equatable {
    /// Active agent threads (not OS provider processes; heartbeats report those).
    public var activeAgentThreadCount: Int
    public var recoveryInFlight: Bool
    public var bootId: String
    public var pid: Int32
    public var sampleCountRequested: Int

    public init(
        activeAgentThreadCount: Int = 0,
        recoveryInFlight: Bool = false,
        bootId: String = "",
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        sampleCountRequested: Int = 3
    ) {
        self.activeAgentThreadCount = activeAgentThreadCount
        self.recoveryInFlight = recoveryInFlight
        self.bootId = bootId
        self.pid = pid
        self.sampleCountRequested = sampleCountRequested
    }

    public var lifecycleLine: String {
        [
            "hang_breach",
            "activeAgentThreads=\(activeAgentThreadCount)",
            "recoveryInFlight=\(recoveryInFlight ? 1 : 0)",
            "bootId=\(bootId)",
            "pid=\(pid)",
            "samplesRequested=\(sampleCountRequested)"
        ].joined(separator: " ")
    }
}

public struct HangWatchdogBreach: Sendable, Equatable {
    public var gapSeconds: TimeInterval
    public var kind: HangWatchdogGapKind
    public var awake: HangWatchdogAwakeState
    public var sideContext: HangWatchdogSideContext
    public var at: Date

    public init(
        gapSeconds: TimeInterval,
        kind: HangWatchdogGapKind,
        awake: HangWatchdogAwakeState,
        sideContext: HangWatchdogSideContext,
        at: Date = Date()
    ) {
        self.gapSeconds = gapSeconds
        self.kind = kind
        self.awake = awake
        self.sideContext = sideContext
        self.at = at
    }
}

/// Thread-safe box for awake state (shared between NSWorkspace observers and watchdog).
public final class HangWatchdogAwakeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: HangWatchdogAwakeState
    public init(initial: HangWatchdogAwakeState) { _value = initial }
    public var value: HangWatchdogAwakeState {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

/// Off-main hang watchdog. Forensic only — callbacks must not flip run status.
public final class HangWatchdog: @unchecked Sendable {
    public typealias MainPinger = (@escaping @Sendable () -> Void) -> Void
    public typealias AwakeProvider = () -> HangWatchdogAwakeState
    public typealias SideContextProvider = () -> HangWatchdogSideContext
    public typealias BreachHandler = (HangWatchdogBreach) -> Void
    /// Called on the watchdog queue on each tick that finds a ping unanswered, with
    /// its gap, its kind, and when it was sent (constant for the whole hang episode).
    public typealias GapObserver = (_ gapSeconds: TimeInterval, _ kind: HangWatchdogGapKind, _ episodeStart: Date) -> Void

    private let pingInterval: TimeInterval
    private let hangThreshold: TimeInterval
    private let mainPinger: MainPinger
    private let awakeProvider: AwakeProvider
    private let sideContextProvider: SideContextProvider
    private let onBreach: BreachHandler
    private let gapObserver: GapObserver?
    private let queue: DispatchQueue

    private var timer: DispatchSourceTimer?
    private typealias Stamp = (id: UInt64, wall: Date, uptime: TimeInterval)
    /// The ping in flight; the next one goes out only after main answers it.
    /// A hang is timed from this send, never from a late tick of our own timer.
    private var unansweredPing: Stamp?
    private var lastPingID: UInt64 = 0
    /// Main writes the time it answered a ping here, so a tick that runs late
    /// still measures the real answer latency.
    private let answerLock = NSLock()
    private var lastAnswer: Stamp?
    private var lastBreachAt: Date?
    private let breachCooldown: TimeInterval
    private var started = false

    public init(
        pingInterval: TimeInterval = 1.0,
        hangThreshold: TimeInterval = 2.0,
        breachCooldown: TimeInterval = 30.0,
        queue: DispatchQueue = DispatchQueue(label: "io.remotecode.hang-watchdog"),
        mainPinger: @escaping MainPinger = { ack in
            DispatchQueue.main.async { ack() }
        },
        awakeProvider: @escaping AwakeProvider = { .unknown },
        sideContextProvider: @escaping SideContextProvider = { HangWatchdogSideContext() },
        onBreach: @escaping BreachHandler = { _ in },
        gapObserver: GapObserver? = nil
    ) {
        self.pingInterval = max(0.2, pingInterval)
        self.hangThreshold = max(pingInterval, hangThreshold)
        self.breachCooldown = max(0, breachCooldown)
        self.queue = queue
        self.mainPinger = mainPinger
        self.awakeProvider = awakeProvider
        self.sideContextProvider = sideContextProvider
        self.onBreach = onBreach
        self.gapObserver = gapObserver
    }

    public func start() {
        queue.async {
            guard !self.started else { return }
            self.started = true
            self.unansweredPing = nil
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.pingInterval, repeating: self.pingInterval)
            timer.setEventHandler { [weak self] in
                self?.tick()
            }
            timer.resume()
            self.timer = timer
        }
    }

    public func stop() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.started = false
        }
    }

    /// Test seam: classify a ping left unanswered since `pingSentAt`.
    public func evaluateForTests(
        now: Date,
        pingSentAt: Date,
        wallGap: TimeInterval? = nil,
        uptimeGap: TimeInterval? = nil
    ) -> HangWatchdogBreach? {
        let wall = wallGap ?? now.timeIntervalSince(pingSentAt)
        return evaluate(now: now, wallGap: wall, uptimeGap: uptimeGap ?? wall)
    }

    private func tick() {
        let now = Date()
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if let ping = unansweredPing {
            if let answer = answer(to: ping.id) {
                // Answered since the last tick: the hang, if any, is over, so
                // report how long main took but take no stack.
                unansweredPing = nil
                if let breach = evaluate(
                    now: now,
                    wallGap: answer.wall.timeIntervalSince(ping.wall),
                    uptimeGap: max(0, answer.uptime - ping.uptime)
                ) {
                    onBreach(breach)
                }
            } else {
                let wallGap = now.timeIntervalSince(ping.wall)
                let uptimeGap = max(0, nowUptime - ping.uptime)
                if let breach = evaluate(now: now, wallGap: wallGap, uptimeGap: uptimeGap) {
                    onBreach(breach)
                }
                gapObserver?(wallGap, classify(wallGap: wallGap, uptimeGap: uptimeGap).kind, ping.wall)
            }
        }
        guard unansweredPing == nil else { return }
        lastPingID &+= 1
        let pingID = lastPingID
        unansweredPing = (pingID, Date(), ProcessInfo.processInfo.systemUptime)
        mainPinger { [weak self] in
            let answered = (pingID, Date(), ProcessInfo.processInfo.systemUptime)
            guard let self else { return }
            self.answerLock.withLock { self.lastAnswer = answered }
        }
    }

    private func answer(to pingID: UInt64) -> Stamp? {
        answerLock.withLock { lastAnswer?.id == pingID ? lastAnswer : nil }
    }

    private func evaluate(now: Date, wallGap: TimeInterval, uptimeGap: TimeInterval) -> HangWatchdogBreach? {
        let (awake, kind) = classify(wallGap: wallGap, uptimeGap: uptimeGap)
        // Record sleep gaps too (distinct kind) so the sleep branch leaves evidence.
        guard kind == .hangLikely || kind == .suspendedOrSleep else { return nil }
        if kind == .hangLikely {
            if let lastBreachAt, now.timeIntervalSince(lastBreachAt) < breachCooldown {
                return nil
            }
            lastBreachAt = now
        }
        return HangWatchdogBreach(
            gapSeconds: wallGap,
            kind: kind,
            awake: awake,
            sideContext: sideContextProvider(),
            at: now
        )
    }

    private func classify(
        wallGap: TimeInterval,
        uptimeGap: TimeInterval
    ) -> (awake: HangWatchdogAwakeState, kind: HangWatchdogGapKind) {
        // Wall clock advances during sleep; uptime does not. Large wall≫uptime ⇒ sleep.
        var awake = awakeProvider()
        if wallGap >= hangThreshold, wallGap > uptimeGap + max(1.0, hangThreshold) {
            awake = .displaySleep
        }
        let kind = HangWatchdogClassifier.classifyGap(
            gapSeconds: wallGap,
            hangThresholdSeconds: hangThreshold,
            awake: awake
        )
        return (awake, kind)
    }
}

/// Best-effort current boot UUID (empty when unavailable).
public enum HostBootIdentity {
    public static func currentBootId() -> String {
        var size = 0
        sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0)
        guard size > 1 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        let rc = sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0)
        guard rc == 0 else { return "" }
        return String(cString: buffer)
    }
}
