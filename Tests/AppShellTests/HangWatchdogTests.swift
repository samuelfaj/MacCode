import XCTest
@testable import AppLifecycleSupport

/// plan-final W0: hang classifier is sleep-aware and forensic-only.
final class HangWatchdogTests: XCTestCase {
    func test_classifyGap_awakeLongGap_isHangLikely() {
        let kind = HangWatchdogClassifier.classifyGap(
            gapSeconds: 5,
            hangThresholdSeconds: 2,
            awake: .awake
        )
        XCTAssertEqual(kind, .hangLikely)
    }

    func test_classifyGap_displaySleepLongGap_isNotHang() {
        // E-F-003: 509s gap during display sleep is not hang proof.
        let kind = HangWatchdogClassifier.classifyGap(
            gapSeconds: 509,
            hangThresholdSeconds: 2,
            awake: .displaySleep
        )
        XCTAssertEqual(kind, .suspendedOrSleep)
    }

    func test_classifyGap_unknownAwake_failClosedToSuspended() {
        let kind = HangWatchdogClassifier.classifyGap(
            gapSeconds: 10,
            hangThresholdSeconds: 2,
            awake: .unknown
        )
        XCTAssertEqual(kind, .suspendedOrSleep)
    }

    func test_classifyGap_belowThreshold_isNormal() {
        let kind = HangWatchdogClassifier.classifyGap(
            gapSeconds: 0.5,
            hangThresholdSeconds: 2,
            awake: .awake
        )
        XCTAssertEqual(kind, .normal)
    }

    func test_bootIdChanged() {
        XCTAssertFalse(HangWatchdogClassifier.bootIdChanged(previous: nil, current: "a"))
        XCTAssertFalse(HangWatchdogClassifier.bootIdChanged(previous: "a", current: "a"))
        XCTAssertTrue(HangWatchdogClassifier.bootIdChanged(previous: "a", current: "b"))
    }

    func test_watchdogBreach_doesNotRequireRunStatusMutation() {
        // Contract: HangWatchdogBreach is pure diagnostics payload.
        let breach = HangWatchdogBreach(
            gapSeconds: 3,
            kind: .hangLikely,
            awake: .awake,
            sideContext: HangWatchdogSideContext(activeAgentThreadCount: 2, bootId: "boot")
        )
        XCTAssertTrue(breach.sideContext.lifecycleLine.contains("hang_breach"))
        // The count comes from active agent threads, so the line must not call
        // it provider processes (the heartbeat owns that real process count).
        XCTAssertTrue(breach.sideContext.lifecycleLine.contains("activeAgentThreads=2"))
        XCTAssertFalse(breach.sideContext.lifecycleLine.contains("providerProcesses"))
    }

    func test_evaluateForTests_emitsBreachWhenAwakeAndPingUnanswered() {
        let watchdog = HangWatchdog(
            pingInterval: 0.2,
            hangThreshold: 1.0,
            breachCooldown: 0,
            mainPinger: { _ in },
            awakeProvider: { .awake },
            sideContextProvider: { HangWatchdogSideContext(bootId: "t") },
            onBreach: { _ in }
        )
        let now = Date()
        // Equal wall/uptime gaps → hang, not sleep.
        let breach = watchdog.evaluateForTests(
            now: now,
            pingSentAt: now.addingTimeInterval(-3),
            wallGap: 3,
            uptimeGap: 3
        )
        XCTAssertNotNil(breach)
        XCTAssertEqual(breach?.kind, .hangLikely)
    }

    func test_evaluateForTests_wallAheadOfUptime_isSleepNotHang() {
        let watchdog = HangWatchdog(
            pingInterval: 0.2,
            hangThreshold: 2.0,
            breachCooldown: 0,
            mainPinger: { _ in },
            awakeProvider: { .awake }, // even if stale awake flag…
            sideContextProvider: { HangWatchdogSideContext(bootId: "t") },
            onBreach: { _ in }
        )
        let now = Date()
        let breach = watchdog.evaluateForTests(
            now: now,
            pingSentAt: now.addingTimeInterval(-509),
            wallGap: 509,
            uptimeGap: 0.1
        )
        XCTAssertNotNil(breach)
        XCTAssertEqual(breach?.kind, .suspendedOrSleep)
        XCTAssertEqual(breach?.awake, .displaySleep)
    }

    private final class Breaches: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [HangWatchdogBreach] = []
        var all: [HangWatchdogBreach] { lock.lock(); defer { lock.unlock() }; return _all }
        func append(_ breach: HangWatchdogBreach) { lock.lock(); _all.append(breach); lock.unlock() }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        /// Returns the count before this call.
        func next() -> Int { lock.lock(); defer { value += 1; lock.unlock() }; return value }
    }

    /// App Nap delays the watchdog's own timer while main answers every ping at
    /// once. A late tick is not a hang; only a slow answer from main is.
    func test_lateTickAfterEveryPingWasAnswered_isNotAHang() {
        let queue = DispatchQueue(label: "test.hang-watchdog.late-tick")
        let breaches = Breaches()
        let watchdog = HangWatchdog(
            pingInterval: 0.2,
            hangThreshold: 0.5,
            breachCooldown: 0,
            queue: queue,
            mainPinger: { ack in ack() }, // main answers every ping at once
            awakeProvider: { .awake },
            onBreach: { breaches.append($0) }
        )
        watchdog.start()
        Thread.sleep(forTimeInterval: 0.6)
        // Hold the watchdog's queue the way a throttled timer would: no tick
        // for 1.5 s, three times the hang threshold.
        queue.sync { Thread.sleep(forTimeInterval: 1.5) }
        Thread.sleep(forTimeInterval: 0.6)
        watchdog.stop()
        queue.sync {}

        XCTAssertTrue(breaches.all.isEmpty, "late ticks reported as hangs: \(breaches.all.map { ($0.kind, $0.gapSeconds) })")
    }

    /// The other half of the contract: a ping the main thread never answers is
    /// still a hang, measured from when that ping was sent.
    func test_pingTheMainThreadNeverAnswers_isAHang() {
        let queue = DispatchQueue(label: "test.hang-watchdog.unanswered")
        let breaches = Breaches()
        let watchdog = HangWatchdog(
            pingInterval: 0.2,
            hangThreshold: 0.5,
            breachCooldown: 0,
            queue: queue,
            mainPinger: { _ in }, // the main thread never runs the ping
            awakeProvider: { .awake },
            onBreach: { breaches.append($0) }
        )
        let startedAt = Date()
        watchdog.start()
        Thread.sleep(forTimeInterval: 1.2)
        watchdog.stop()
        queue.sync {}

        let first = breaches.all.first
        XCTAssertEqual(first?.kind, .hangLikely)
        XCTAssertGreaterThanOrEqual(first?.gapSeconds ?? 0, 0.5)
        // The ping goes out at the first tick, never before start() + 0.2 s.
        let sinceStart = first.map { $0.at.timeIntervalSince(startedAt) } ?? 0
        XCTAssertLessThanOrEqual(first?.gapSeconds ?? 1, sinceStart - 0.19, "gap must be timed from the ping send")
    }

    /// A hang that ends between two late ticks is still reported, with the time
    /// main really took to answer, and without a stack (main is idle again).
    func test_slowAnswerBetweenLateTicks_isReportedWithItsRealLatencyAndNoStack() {
        let queue = DispatchQueue(label: "test.hang-watchdog.slow-answer")
        let breaches = Breaches()
        let observedHang = Breaches()
        let pings = Counter()
        let watchdog = HangWatchdog(
            pingInterval: 0.2,
            hangThreshold: 0.5,
            breachCooldown: 0,
            queue: queue,
            mainPinger: { ack in
                guard pings.next() == 0 else { ack(); return }
                // Main takes 0.8 s to answer the first ping, and the watchdog's
                // timer is held back for 1.5 s, so no tick runs until after it.
                queue.async { Thread.sleep(forTimeInterval: 1.5) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) { ack() }
            },
            awakeProvider: { .awake },
            onBreach: { breaches.append($0) },
            gapObserver: { gap, kind, _ in
                if kind == .hangLikely {
                    observedHang.append(HangWatchdogBreach(gapSeconds: gap, kind: kind, awake: .awake, sideContext: HangWatchdogSideContext()))
                }
            }
        )
        watchdog.start()
        Thread.sleep(forTimeInterval: 2.5)
        watchdog.stop()
        queue.sync {}

        XCTAssertEqual(breaches.all.map(\.kind), [.hangLikely], "\(breaches.all.map { ($0.kind, $0.gapSeconds) })")
        let gap = breaches.all.first?.gapSeconds ?? 0
        XCTAssertGreaterThanOrEqual(gap, 0.75, "gap must be main's answer latency")
        XCTAssertLessThan(gap, 1.4, "gap must not include the watchdog's own lateness")
        XCTAssertTrue(observedHang.all.isEmpty, "a finished hang must not be sampled")
    }
}
