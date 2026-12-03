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

    func test_evaluateForTests_emitsBreachWhenAwakeAndStaleAck() {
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

    /// App Nap throttles the watchdog's own 1 s timer. On 2026-12-02 its ticks
    /// came 5-18 s apart for five hours while the main thread answered every
    /// ping (idle in all ten captured stacks), so the watchdog logged 567 false
    /// hangs and ran `sample` 705 times, pushing real hang stacks out of the
    /// 10-file ring. A late tick is not a hang: only a ping the main thread has
    /// not answered is.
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
        watchdog.start()
        Thread.sleep(forTimeInterval: 1.2)
        watchdog.stop()
        queue.sync {}

        let first = breaches.all.first
        XCTAssertEqual(first?.kind, .hangLikely)
        XCTAssertGreaterThanOrEqual(first?.gapSeconds ?? 0, 0.5)
    }
}
