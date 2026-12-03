import XCTest
import CoreModel
import Persistence
import SocketServer
@testable import AppShell

/// F5: the push bridge's hourly silent-wake budget and its two Live Activity rules.
///
/// The bridge has no clock seam, so every test runs inside one instant: budget
/// sends are forced (the 30 s bucket is not what is measured), the rolling
/// window is exercised by writing the stored budget value, and the 30 s bucket
/// key is removed before each send that stands for a later wake.
final class SilentWakeBudgetBridgeTests: XCTestCase {
    private static let legacyBucketKey = "private.silentCatchUp.lastBucket"
    private static let bucketsKey = "private.silentCatchUp.lastBuckets"
    private static let budgetKey = "private.silentWake.budget.v1"

    private var wakeOutboxFlagBefore: Bool?

    override func setUp() {
        super.setUp()
        wakeOutboxFlagBefore = UserDefaults.standard.object(forKey: ConnectionFeatureFlags.wakeOutboxKey) as? Bool
        // Flag off: a failed send is dropped, so no background replay adds a request.
        ConnectionFeatureFlags.wakeOutboxEnabled = false
        UserDefaults.standard.removeObject(forKey: Self.legacyBucketKey)
        clearCoalesceBuckets()
    }

    override func tearDown() {
        if let wakeOutboxFlagBefore {
            UserDefaults.standard.set(wakeOutboxFlagBefore, forKey: ConnectionFeatureFlags.wakeOutboxKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ConnectionFeatureFlags.wakeOutboxKey)
        }
        super.tearDown()
    }

    // MARK: - Hourly budget (table B1, table P1)

    func testHourlyBudgetDropsExcessAndKeepsTheAttentionSlot() async throws {
        // WHY: Apple's guidance is two or three silent pushes per hour. Inside
        // it the plan's order holds: progress, git and `other` take only the
        // first slot, a notification or a boot wake the first two, and the
        // third is kept for attention.
        let fixture = try makeFixture()
        let bridge = fixture.makeBridge()
        let droppedBefore = HostWakeMetrics.shared.count(.budgetDropped)

        let order: [MaterialWakeCoalesceClass] = [
            .runProgress, .git, .other, .notification, .boot, .boot, .attention, .attention,
        ]
        for coalesceClass in order {
            await send(coalesceClass, on: bridge)
        }

        XCTAssertEqual(
            fixture.api.requests.map { $0.data["rc2_reason"] },
            ["run_progress", "notification", "attention"],
            "three wakes an hour: the first of any class, the second not progress, the third attention only"
        )
        XCTAssertTrue(fixture.api.requests.allSatisfy(\.silent))
        XCTAssertEqual(
            HostWakeMetrics.shared.count(.budgetDropped) - droppedBefore,
            5,
            "git, other, boot, boot and the fourth attention wake are dropped and counted, never deferred"
        )
    }

    func testBudgetSlotsReturnAfterTheWindow() async throws {
        // WHY: the hour is rolling. Three delivered wakes must not silence the
        // phone for ever: the stored list is counted through its window, never
        // by its length.
        let fixture = try makeFixture()
        let bridge = fixture.makeBridge()

        try fixture.settings.set(Self.budgetKey, Self.budgetValue(device: "device-1", sentSecondsAgo: 3601))
        await send(.runProgress, on: bridge)
        await send(.boot, on: bridge)
        await send(.attention, on: bridge)
        XCTAssertEqual(fixture.api.requests.count, 3, "wakes older than one hour cost no slot")

        try fixture.settings.set(Self.budgetKey, Self.budgetValue(device: "device-1", sentSecondsAgo: 10))
        await send(.attention, on: bridge)
        XCTAssertEqual(fixture.api.requests.count, 3, "three wakes inside the hour leave no slot, not even for attention")
    }

    func testUndeliveredAnswerNeitherConsumesNorLeaksASlot() async throws {
        // WHY: the budget counts delivered pushes. A send the backend answers
        // "not delivered" costs no slot, and it must give back its in-flight
        // count: a leak would shrink the budget until the next relaunch.
        let fixture = try makeFixture()
        let bridge = fixture.makeBridge()
        fixture.api.script([.notDelivered, .notDelivered, .notDelivered])

        for _ in 0..<6 {
            await send(.attention, on: bridge)
        }
        XCTAssertEqual(fixture.api.requests.count, 6, "three undelivered answers leave all three slots free")

        await send(.attention, on: bridge)
        XCTAssertEqual(fixture.api.requests.count, 6, "the three delivered wakes used the hour")
    }

    func testForcedWakeIsInsideTheBudget() async throws {
        // WHY: `force` exists to pass the 30 s bucket. No push is outside the
        // hourly budget, the forced boot wake included (plan section 9, item 4).
        let fixture = try makeFixture()
        let bridge = fixture.makeBridge()
        for _ in 0..<3 {
            await send(.attention, on: bridge)
        }

        await bridge.deliverSilentCatchUp(
            hostHint: "host.boot_epoch",
            force: true,
            payload: SilentCatchUpV1(reason: "host_boot_epoch"),
            coalesceClass: .boot
        )

        XCTAssertEqual(fixture.api.requests.count, 3)
        XCTAssertFalse(fixture.api.requests.contains { $0.data["rc2_reason"] == "host_boot_epoch" })
    }

    func testFailedSilentSendDoesNotConsumeBudget() async throws {
        // WHY: three backend failures must not silence attention for an hour.
        let fixture = try makeFixture()
        let bridge = fixture.makeBridge()
        fixture.api.script([.fail, .fail, .fail])

        for _ in 0..<6 {
            await send(.attention, on: bridge)
        }
        XCTAssertEqual(fixture.api.requests.count, 6, "a send that threw costs no slot and releases its in-flight count")

        await send(.attention, on: bridge)
        XCTAssertEqual(fixture.api.requests.count, 6, "the three delivered wakes used the hour")
    }

    func testBudgetSurvivesANewBridgeOnTheSameSettings() async throws {
        // WHY: a relaunch or a crash loop must not mint a fresh budget, so the
        // delivered times are on disk, not in the bridge.
        let fixture = try makeFixture()
        let first = fixture.makeBridge()
        for _ in 0..<3 {
            await send(.attention, on: first)
        }
        XCTAssertEqual(fixture.api.requests.count, 3)

        let relaunched = fixture.makeBridge()
        await send(.attention, on: relaunched)

        XCTAssertEqual(fixture.api.requests.count, 3, "the relaunched bridge reads the hour its predecessor used")
    }

    func testBudgetBelongsToThePushTargetDevice() async throws {
        // WHY: the counter is the phone's, not the Mac's. iOS throttles per
        // device, so another push target starts with its own hour.
        let fixture = try makeFixture()
        let bridge = fixture.makeBridge()
        for _ in 0..<4 {
            await send(.attention, on: bridge)
        }
        XCTAssertEqual(fixture.api.requests.count, 3, "device-1 used its hour")

        try fixture.targetStore.save(
            pushToken: "apns-token-2",
            pushTokenType: "apns",
            liveActivityToken: nil,
            deviceId: "device-2"
        )
        await send(.attention, on: bridge)

        XCTAssertEqual(fixture.api.requests.count, 4, "device-2 has a budget of its own")
    }

    func testLegacyBudgetEntryMigratesWithoutDroppingItsThreeWakeHistory() async throws {
        // WHY: upgraded clients must honor the device budget written by earlier builds.
        let fixture = try makeFixture()
        let now = Date().timeIntervalSince1970
        try fixture.settings.set(
            Self.budgetKey,
            "{\"device\":\"device-1\",\"sent\":[\(now),\(now),\(now)]}"
        )

        await send(.attention, on: fixture.makeBridge())

        XCTAssertTrue(fixture.api.requests.isEmpty, "three legacy wakes already used device-1's hourly budget")
    }

    func testSwitchingDevicesDoesNotEraseHourlyWakeHistory() async throws {
        // WHY: switching the registered target must not mint another hourly budget for a device.
        let fixture = try makeFixture()
        let bridge = fixture.makeBridge()

        await send(.attention, on: bridge)
        await send(.attention, on: bridge)
        fixture.targetStore.clear()
        try fixture.targetStore.save(
            pushToken: "apns-token-2",
            pushTokenType: "apns",
            liveActivityToken: nil,
            deviceId: "device-2"
        )
        await send(.attention, on: bridge)
        fixture.targetStore.clear()
        try fixture.targetStore.save(
            pushToken: "apns-token-1",
            pushTokenType: "apns",
            liveActivityToken: nil,
            deviceId: "device-1"
        )
        await send(.attention, on: bridge)
        XCTAssertEqual(fixture.api.requests.count, 4, "device-1's third wake remains admitted after switching away and back")

        await send(.attention, on: bridge)
        XCTAssertEqual(fixture.api.requests.count, 4, "device-1's fourth wake is refused across device switches")
    }

    func testInFlightWakeBudgetIsScopedToItsDeviceAcrossSwitches() async throws {
        // WHY: one device's pending sends must not reduce another device's independent budget.
        let fixture = try makeFixture()
        let bridge = fixture.makeBridge()
        fixture.api.script([.hold])
        let pendingA = Task {
            await send(.attention, on: bridge)
        }
        await fixture.api.waitUntilHeld()

        fixture.targetStore.clear()
        try fixture.targetStore.save(
            pushToken: "apns-token-2",
            pushTokenType: "apns",
            liveActivityToken: nil,
            deviceId: "device-2"
        )
        for _ in 0..<3 {
            await send(.attention, on: bridge)
        }
        XCTAssertEqual(fixture.api.requests.count, 4, "device-2 gets all three slots while device-1 send remains pending")

        fixture.api.releaseHeld()
        await pendingA.value
    }

    func testOutboxReplayIsInsideTheBudget() async throws {
        // WHY: the durable replay must not be a way around the budget. A
        // refused record throws, so the outbox keeps it instead of dropping it.
        let fixture = try makeFixture()
        let bridge = fixture.makeBridge()
        for _ in 0..<3 {
            await send(.attention, on: bridge)
        }
        try fixture.bindAlert()
        let record = SilentWakeOutboxRecord(
            coalesceClass: .runProgress,
            hostHint: "agent.run.completed",
            force: true,
            payload: SilentCatchUpV1(reason: "agent_run_completed"),
            idempotencyKey: "catchup.run_progress.replay",
            recipient: SilentWakeRecipient(accountID: "user-1", hostID: "server-1", deviceID: "device-1", environment: .sandbox)
        )

        do {
            try await bridge.performSilentCatchUpDelivery(record)
            XCTFail("a replay the budget refuses must not report success")
        } catch {
            guard let error = error as? SilentWakeOutboxError, case .budgetDeferred(let date) = error else { return XCTFail("Missing budget deadline") }
            XCTAssertGreaterThan(date.timeIntervalSinceNow, 3500)
        }
        XCTAssertEqual(fixture.api.requests.count, 3, "the refused replay makes no request")
    }

    func testOutboxReplaySettlesItsBudgetSlotOnEveryExit() async throws {
        // WHY: a replay takes an in-flight slot like any send. An exit that
        // does not give it back shrinks the hour until the next relaunch, and
        // a delivered replay that is not written down is a wake outside the
        // budget after one.
        let record = SilentWakeOutboxRecord(
            coalesceClass: .attention,
            hostHint: "agent.run.failed",
            force: true,
            payload: SilentCatchUpV1(reason: "attention"),
            idempotencyKey: "catchup.attention.replay",
            recipient: SilentWakeRecipient(accountID: "user-1", hostID: "server-1", deviceID: "device-1", environment: .sandbox)
        )

        let undelivered = try makeFixture()
        try undelivered.bindAlert()
        let undeliveredBridge = undelivered.makeBridge()
        undelivered.api.script([.notDelivered])
        do {
            try await undeliveredBridge.performSilentCatchUpDelivery(record)
            XCTFail("an undelivered replay must stay queued")
        } catch {
            XCTAssertEqual(error as? SilentWakeOutboxError, .notDelivered("apns/throttled"))
        }
        for _ in 0..<4 {
            await send(.attention, on: undeliveredBridge)
        }
        XCTAssertEqual(undelivered.api.requests.count, 4, "an undelivered replay leaves all three slots free")

        let thrown = try makeFixture()
        try thrown.bindAlert()
        let thrownBridge = thrown.makeBridge()
        thrown.api.script([.fail])
        do {
            try await thrownBridge.performSilentCatchUpDelivery(record)
            XCTFail("a replay that threw must stay queued")
        } catch {
            XCTAssertNil(error as? SilentWakeOutboxError, "the backend's own error is passed on")
        }
        for _ in 0..<4 {
            await send(.attention, on: thrownBridge)
        }
        XCTAssertEqual(thrown.api.requests.count, 4, "a replay that threw leaves all three slots free")

        let delivered = try makeFixture()
        try delivered.bindAlert()
        try await delivered.makeBridge().performSilentCatchUpDelivery(record)
        // A second bridge reads the disk only: no in-flight count can explain the refusal.
        let relaunched = delivered.makeBridge()
        for _ in 0..<3 {
            await send(.attention, on: relaunched)
        }
        XCTAssertEqual(delivered.api.requests.count, 3, "the delivered replay used one of the three slots")
    }

    // MARK: - Live Activity (D6)

    func testProgressWakeRefreshesAppWhileLiveActivityActiveForDevice() async throws {
        let fixture = try makeFixture()
        try fixture.targetStore.upsert(Self.activityRow(deviceId: "device-1"))
        let bridge = fixture.makeBridge()

        await send(.runProgress, on: bridge)
        await send(.runProgress, on: bridge)
        await send(.attention, on: bridge)
        XCTAssertEqual(fixture.api.requests.map { $0.data["rc2_reason"] }, ["run_progress", "attention"])
    }

    func testReplayedProgressWakeReachesAppWhileLiveActivityActiveForDevice() async throws {
        let fixture = try makeFixture()
        try fixture.targetStore.upsert(Self.activityRow(deviceId: "device-1"))
        try fixture.bindAlert()
        let record = SilentWakeOutboxRecord(
            coalesceClass: .runProgress,
            hostHint: "agent.run.completed",
            force: true,
            payload: SilentCatchUpV1(reason: "agent_run_completed"),
            idempotencyKey: "catchup.run_progress.replay",
            recipient: SilentWakeRecipient(accountID: "user-1", hostID: "server-1", deviceID: "device-1", environment: .sandbox)
        )

        try await fixture.makeBridge().performSilentCatchUpDelivery(record)

        XCTAssertEqual(fixture.api.requests.map { $0.data["rc2_reason"] }, ["agent_run_completed"])
    }

    func testFinishWithAStaleOrForeignActivityRowShowsTheBanner() async throws {
        // WHY: the wake that replaces a suppressed finish banner can now be
        // dropped by the budget. A stale row, or another phone's row, must not
        // hide the banner too: a finish must not end with neither.
        let content = try XCTUnwrap(RemoteCodeNotificationContent.threadOutcome(
            threadId: "thread-1",
            workspaceId: "ws-1",
            title: "Build fix",
            phase: .completed
        ))

        let stale = try makeFixture()
        try stale.targetStore.upsert(Self.activityRow(
            deviceId: "device-1",
            updatedAt: Date().addingTimeInterval(-(PrivatePushTargetStore.activityUpdateRetention + 1))
        ))
        await stale.makeBridge().deliverThreadOutcomeRemote(content, phase: .completed)
        let staleFirst = try XCTUnwrap(stale.api.requests.first)
        XCTAssertFalse(staleFirst.silent, "a card that ended hours ago does not hide the banner")
        XCTAssertEqual(staleFirst.title, "Thread finished")

        let foreign = try makeFixture()
        try foreign.targetStore.upsert(Self.activityRow(deviceId: "device-2"))
        await foreign.makeBridge().deliverThreadOutcomeRemote(content, phase: .completed)
        let foreignFirst = try XCTUnwrap(foreign.api.requests.first)
        XCTAssertFalse(foreignFirst.silent, "another phone's card does not hide this phone's banner")
        XCTAssertEqual(foreignFirst.title, "Thread finished")

        // A fresh card no longer hides the banner either: finishes keep their
        // alert until a durable receipt proves the card covered the same run.
        let legacy = try makeFixture(deviceId: nil)
        try legacy.targetStore.upsert(Self.activityRow(deviceId: "device-1"))
        await legacy.makeBridge().deliverThreadOutcomeRemote(content, phase: .completed)
        XCTAssertEqual(legacy.api.requests.count, 2, "this device has its own silent coalescing bucket")
        XCTAssertEqual(legacy.api.requests.first?.silent, false)
    }

    func testBoundFanoutKeepsPeerBudgetsAndAccountsSeparate() async throws {
        let f = try makeFixture()
        try f.bindAlert()
        try f.bindAlert("ipad", token: "tablet")
        try f.bindAlert("old", token: "other-account", account: "retired")
        try f.bindAlert("other", token: "other-host", host: "different-host")
        try f.bindAlert("removed", token: "no-longer-trusted", owner: "revoked")
        try f.settings.set(Self.budgetKey, Self.budgetValue(device: "device-1", sentSecondsAgo: 7))
        let content = try XCTUnwrap(RemoteCodeNotificationContent.threadOutcome(threadId: "t", workspaceId: "w", title: "Done", phase: .completed))
        let accepted = await f.makeBridge().deliver(content)
        XCTAssertTrue(accepted)
        let alerts = f.api.requests.filter { !$0.silent }
        XCTAssertEqual(Set(alerts.map(\.token)), ["apns-token", "tablet"])
        XCTAssertEqual(Set(alerts.map(\.idempotencyKey)).count, 2)
        XCTAssertEqual(f.api.requests.filter(\.silent).map(\.token), ["tablet"])
    }

    func testPendingPreviewResolvesOnlyTheOriginalOwnerAfterTokenRotation() async throws {
        let f = try makeFixture()
        try f.bindAlert(token: "rotated")
        let bridge = f.makeBridge()
        func record(_ owner: SilentWakeRecipient?) -> SilentWakeOutboxRecord {
            SilentWakeOutboxRecord(coalesceClass: .attention, hostHint: "thread", force: true,
                payload: SilentCatchUpV1(), idempotencyKey: "original-key", delta: ["preview": "pending"], recipient: owner)
        }
        for owner: SilentWakeRecipient? in [nil, .init(accountID: "old", hostID: "server-1", deviceID: "device-1", environment: .sandbox),
            .init(accountID: "user-1", hostID: "other", deviceID: "device-1", environment: .sandbox),
            .init(accountID: "user-1", hostID: "server-1", deviceID: "ipad", environment: .sandbox),
            .init(accountID: "user-1", hostID: "server-1", deviceID: "device-1", environment: .production)] {
            do { try await bridge.performSilentCatchUpDelivery(record(owner)); XCTFail("Missing recipient proof") }
            catch { XCTAssertEqual(error as? SilentWakeOutboxError, .discarded) }
        }
        XCTAssertTrue(f.api.requests.isEmpty)
        try await bridge.performSilentCatchUpDelivery(record(.init(accountID: "user-1", hostID: "server-1", deviceID: "device-1", environment: .sandbox)))
        XCTAssertEqual(f.api.requests.map(\.token), ["rotated"])
        XCTAssertEqual(f.api.requests.first?.idempotencyKey, "original-key")
    }

    func testRetryPolicyDistinguishesAPNsTransportFromRegistrationFailures() {
        for code in ["apns/timeout", "apns/request-error", "apns/TooManyRequests", "apns/ServiceUnavailable",
                     "apns/TooManyProviderTokenUpdates", "apns/status-429", "apns/status-503", "status-500",
                     "fcm/messaging/server-unavailable", "fcm/messaging/internal-error",
                     "fcm/messaging/quota-exceeded", "push/provider-unavailable-apns", "push/provider-unavailable-fcm",
                     "apns/no-sender-configured", "messaging/no-sender-configured"] {
            XCTAssertTrue(PrivatePushDeliveryResult(delivered: false, errorCode: code, shouldDropSubscription: false).retryable, code)
        }
        for code: String? in ["apns/BadDeviceToken", "apns/Unregistered", "apns/BadPayload", "apns/status-400",
                              "fcm/messaging/registration-token-not-registered"] {
            XCTAssertFalse(PrivatePushDeliveryResult(delivered: false, errorCode: code, shouldDropSubscription: false).retryable)
        }
        XCTAssertTrue(PrivatePushDeliveryResult(delivered: false, errorCode: nil, shouldDropSubscription: false).retryable,
                      "an unknown provider shape is not proof of a permanent failure")
        XCTAssertFalse(PrivatePushDeliveryResult(delivered: false, errorCode: "apns/timeout", shouldDropSubscription: true).retryable)
    }

    func testVisibleAlertRetriesTransientProviderResultWithOneKey() async throws {
        // WHY: the backend answers HTTP 200 with `delivered: false` when APNs
        // throttles; that must not drop the visible completion banner.
        let fixture = try makeFixture()
        try fixture.bindAlert()
        let bridge = fixture.makeBridge()
        let unavailable = try JSONDecoder().decode(PrivatePushDeliveryResult.self, from: Data(
            #"{"delivered":false,"errorCode":"apns/NewProviderReason","providerHTTPStatus":503,"providerRetryable":true,"shouldDropSubscription":false}"#.utf8
        ))
        XCTAssertEqual(unavailable.providerHTTPStatus, 503)
        fixture.api.script([.result(unavailable), .delivered])

        let delivered = await bridge.deliver(try visibleContent())

        XCTAssertTrue(delivered)
        let visible = fixture.api.requests.filter { !$0.silent }
        XCTAssertEqual(visible.count, 2)
        XCTAssertEqual(Set(visible.map(\.idempotencyKey)).count, 1)
    }

    func testMacAlertCancelledBatchDoesNotSendAfterRetryBackoff() async throws {
        let fixture = try makeFixture()
        try fixture.bindAlert()
        fixture.api.holdNextVisibleTransientCall()
        let bridge = fixture.makeBridge()
        let content = try visibleContent()
        let delivery = Task { await bridge.deliver(content) }
        await fixture.api.waitUntilHeld()
        delivery.cancel()
        fixture.api.releaseHeld()
        let accepted = await delivery.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(fixture.api.requests.count, 1, "cancellation must not replay the POST or start a fallback")
    }

    func testMacAlertReregistrationPreservesAuthorizedRetry() async throws {
        let fixture = try makeFixture()
        try fixture.bindAlert()
        fixture.api.holdNextVisibleTransientCall()
        let bridge = fixture.makeBridge()
        let content = try visibleContent()
        let delivery = Task { await bridge.deliver(content) }
        await fixture.api.waitUntilHeld()
        try fixture.bindAlert()
        fixture.api.releaseHeld()
        let delivered = await delivery.value
        XCTAssertTrue(delivered)
        let visible = fixture.api.requests.filter { !$0.silent }
        XCTAssertEqual(visible.count, 2)
        XCTAssertEqual(Set(visible.map(\.idempotencyKey)).count, 1)
    }

    func testMacAlertLegacyRegistrationIsPerDeviceAndTypedRouteWinsOnlyItsDevice() throws {
        let f = try makeFixture()
        func save(_ device: String, _ token: String, _ activity: String?) throws {
            try f.targetStore.save(pushToken: token, pushTokenType: "apns", liveActivityToken: activity, deviceId: device)
        }
        try save("device-1", "old", "activity-1")
        try save("device-2", "two", "activity-2")
        XCTAssertTrue(f.targetStore.legacyTargetMatches(pushToken: "old", pushTokenType: "apns", liveActivityToken: nil, deviceId: "device-1"))
        try save("device-1", "one", nil)
        let legacy = try f.targetStore.alertTargets(accountID: "user-1", hostID: "server-1")
        XCTAssertEqual(Set(legacy.compactMap(\.liveActivityToken)), ["activity-1", "activity-2"])
        try f.bindAlert(token: "typed")
        let mixed = try f.targetStore.alertTargets(accountID: "user-1", hostID: "server-1")
        XCTAssertEqual(Set(mixed.map(\.pushToken)), ["typed", "two"])
        try f.targetStore.retireAlert(try XCTUnwrap(mixed.first { $0.deviceId == "device-2" }))
        XCTAssertEqual(try f.targetStore.alertTargets(accountID: "user-1", hostID: "server-1").map(\.pushToken), ["typed"])
    }

    func testVisibleAlertDoesNotRetryPermanentProviderResult() async throws {
        // WHY: a permanent rejection is the provider's final answer; replaying
        // it only hammers the backend.
        let fixture = try makeFixture()
        try fixture.bindAlert()
        let bridge = fixture.makeBridge()
        fixture.api.script([.permanent, .delivered])

        let delivered = await bridge.deliver(try visibleContent())

        XCTAssertFalse(delivered)
        XCTAssertEqual(fixture.api.requests.filter { !$0.silent }.count, 1)
    }

    func testVisibleAlertRetriesMalformedProviderResponse() async throws {
        // WHY: an undecodable answer is not proof of permanent rejection; a
        // retry must still get the banner through.
        let fixture = try makeFixture()
        try fixture.bindAlert()
        let bridge = fixture.makeBridge()
        fixture.api.script([.malformed, .delivered])

        let delivered = await bridge.deliver(try visibleContent())

        XCTAssertTrue(delivered)
        XCTAssertEqual(fixture.api.requests.filter { !$0.silent }.count, 2)
    }

    func testVisibleAlertRetryStopsAfterRecipientRevocation() async throws {
        // WHY: retries must revalidate the pairing; a revoked phone must not
        // receive the second POST.
        let fixture = try makeFixture()
        try fixture.bindAlert(token: "v2-alert-token")
        let bridge = fixture.makeBridge()
        fixture.api.holdNextVisibleTransientCall()
        let content = try visibleContent()

        let delivery = Task { await bridge.deliver(content) }
        await fixture.api.waitUntilHeld()
        try fixture.targetStore.invalidate(
            deviceId: "device-1", serverId: "server-1", purpose: .alert, environment: .sandbox
        )
        fixture.api.releaseHeld()

        let delivered = await delivery.value
        XCTAssertFalse(delivered)
        XCTAssertEqual(fixture.api.requests.filter { !$0.silent }.count, 1,
                       "the second attempt must not post to the revoked target")
    }

    func testVisibleFanoutIsNotBlockedByTheFirstWakeDrain() async throws {
        // WHY: an iPhone wake is independent of the iPad banner. A slow drain
        // for the first target must not delay the second target's alert.
        ConnectionFeatureFlags.wakeOutboxEnabled = true
        let fixture = try makeFixture()
        try fixture.bindAlert()
        try fixture.bindAlert("device-2", token: "apns-token-2")
        let bridge = fixture.makeBridge()
        fixture.api.holdNextSilentCall()
        let content = try visibleContent()

        let delivery = Task { await bridge.deliver(content) }
        await fixture.api.waitUntilHeld()

        let deadline = Date().addingTimeInterval(2)
        while fixture.api.requests.filter({ !$0.silent }).count < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let visibleTokens = Set(fixture.api.requests.filter { !$0.silent }.map(\.token))
        XCTAssertEqual(visibleTokens, ["apns-token", "apns-token-2"],
                       "both visible alerts must start while the first wake is still held")

        fixture.api.releaseHeld()
        _ = await delivery.value
        await bridge.silentWakeOutboxForTests.flush()
    }

    func testMacAlertRequestAndMaterialWakeShareOnlyTheirOwnOccurrence() async throws {
        for materialFirst in [true, false] {
            clearCoalesceBuckets()
            let f = try makeFixture()
            try f.bindAlert()
            let alert = try XCTUnwrap(RemoteCodeNotificationContent.userActionNeeded(threadId: "thread", workspaceId: "workspace",
                threadTitle: nil, actionTitle: "Approve", requestId: "request", eventSeq: 11))
            func material(_ seq: Int64) async {
                await f.makeBridge().deliverSilentCatchUp(hostHint: "workspace", force: true,
                    payload: MaterialWakeCoordinator.makeSilentPayload(eventSeq: seq, reason: "agent.request.opened", bootEpoch: "7", watermark: "42"),
                    coalesceClass: MaterialWakeTaxonomy.coalesceClass(forEventKind: "agent.request.opened"))
            }
            if materialFirst { await material(11) }
            let delivered = await f.makeBridge().deliver(alert)
            XCTAssertTrue(delivered)
            if !materialFirst { await material(11) }
            await material(12)
            XCTAssertEqual(f.api.requests.filter { !$0.silent }.map { $0.data["seq"] }, ["11"])
            XCTAssertEqual(f.api.requests.filter(\.silent).map { $0.data[SilentCatchUpV1.sinceSeqKey] }, ["11", "12"])
        }
    }

    func testMacAlertTitioQuestionBindsEveryProfileOnlyToItsOwnPhone() async throws {
        let f = try makeFixture()
        let bindings = BotAttentionPushBindingStore(repo: f.settings)
        f.targetStore.clear()
        var deviceIDs: [String] = []
        for token in ["device-1", "two", "three"] {
            let code = try f.trust.createPairingCode()
            let device = try XCTUnwrap(try f.trust.redeemPairingCode(code.code, deviceName: token)?.0)
            let owner = LocalAuthAdapter.opaqueAuthorizedOwnerFingerprint(stableIdentity: "token:\(device.tokenHash)")
            try f.bindAlert(device.id, token: token, owner: owner)
            deviceIDs.append(device.id)
            if token != "three" { try bindings.bind(profileID: "profile-" + token, hostID: "server-1", deviceID: device.id) }
        }
        let info = RemoteCodeNotificationContent.titioNoticeUserInfo(botID: "bot", conversationID: "chat", messageID: "message",
            noticeKey: "question", identifier: "question", profileID: nil, hostID: "server-1", includeBotIdWithoutProfile: true, canReply: true)
        let bridge = f.makeBridge()
        XCTAssertEqual(bridge.alertPushTargetDeviceIDs, deviceIDs.sorted())
        let delivered = await bridge.deliver(.titioNotice(identifier: "question", body: "Question", userInfo: info, canReply: true))
        XCTAssertTrue(delivered)
        let alerts = f.api.requests.filter { !$0.silent }
        XCTAssertEqual(alerts.count, 3)
        for alert in alerts {
            let bound = alert.token != "three"
            XCTAssertEqual(alert.data["profileId"], bound ? "profile-" + alert.token : nil)
            XCTAssertEqual(alert.data["botId"], bound ? "bot" : nil)
            XCTAssertEqual(alert.data["categoryIdentifier"], bound ? RemoteCodeNotificationContent.titioQuestionCategoryIdentifier
                : RemoteCodeNotificationContent.titioNoticeCategoryIdentifier)
        }
    }

    func testMacAlertMaterialAndVisibleFanoutMakeProgressWhilePeerIsHeld() async throws {
        for visible in [false, true] {
            ConnectionFeatureFlags.wakeOutboxEnabled = true
            let f = try makeFixture()
            try f.bindAlert()
            try f.bindAlert("device-2", token: "tablet")
            let bridge = f.makeBridge()
            if visible { f.api.holdNextVisibleTransientCall() } else { f.api.holdNextSilentCall() }
            let content = try visibleContent()
            let task = Task {
                if visible { _ = await bridge.deliver(content) }
                else { await send(.attention, on: bridge) }
            }
            await f.api.waitUntilHeld()
            let deadline = Date().addingTimeInterval(2)
            while Set(f.api.requests.filter { $0.silent != visible }.map(\.token)).count < 2, Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(Set(f.api.requests.filter { $0.silent != visible }.map(\.token)), ["apns-token", "tablet"])
            f.api.releaseHeld()
            await task.value
        }
    }

    func testAlertDeltaOmitsUnknownEventSeqAndKeepsWatermarkHint() async throws {
        // WHY: the delivery-time watermark can belong to a newer event; a
        // delayed completion must not claim it as its own revision.
        let fixture = try makeFixture()
        try fixture.bindAlert()
        let bridge = fixture.makeBridge()

        await bridge.deliver(try visibleContent())

        let alert = try XCTUnwrap(fixture.api.requests.first { !$0.silent })
        XCTAssertNil(alert.data["seq"])
        XCTAssertEqual(alert.data["rc2_wm"], "42")
        XCTAssertEqual(alert.data["state"], "completed")
    }

    func testDelayedCompletionUsesItsPublishedSequenceAndGroupedCompletionOmitsIt() async throws {
        let fixture = try makeFixture()
        try fixture.bindAlert()
        let bridge = fixture.makeBridge()
        let bus = EventBus()
        let firstSequence = try XCTUnwrap(bus.publishReturningSequence(kind: .agentRunFinished, payload: .object([
            "thread_id": .string("thread-1"), "run_id": .string("run-1")
        ])))
        let secondSequence = try XCTUnwrap(bus.publishReturningSequence(kind: .agentRunFinished, payload: .object([
            "thread_id": .string("thread-2"), "run_id": .string("run-2")
        ])))
        let first = try XCTUnwrap(RemoteCodeNotificationContent.threadOutcome(
            threadId: "thread-1", runId: "run-1", workspaceId: "ws-1", title: nil,
            phase: .completed, eventSeq: firstSequence
        ))
        let second = try XCTUnwrap(RemoteCodeNotificationContent.threadOutcome(
            threadId: "thread-2", runId: "run-2", workspaceId: "ws-1", title: nil,
            phase: .completed, eventSeq: secondSequence
        ))

        await bridge.deliverThreadOutcomeRemote(first, phase: .completed)
        let grouped = try XCTUnwrap(RemoteCodeNotificationContent.groupedOutcomes([first, second]))
        await bridge.deliverThreadOutcomeRemote(grouped, phase: .completed)

        let alerts = fixture.api.requests.filter { !$0.silent }
        XCTAssertEqual(alerts.count, 2)
        let firstAlert = try XCTUnwrap(alerts.first)
        let originalEvent = try XCTUnwrap(bus.snapshot().recent.first { $0.payload.objectValue?["run_id"]?.stringValue == "run-1" })
        XCTAssertEqual(firstAlert.data["seq"], String(originalEvent.seq))
        XCTAssertNotEqual(firstAlert.data["seq"], String(bus.currentSeq))
        XCTAssertEqual(firstAlert.data["rc2_wm"], "42", "the current watermark stays a sync hint only")
        XCTAssertNil(alerts.last?.data["seq"], "a grouped alert cannot claim one run's revision")
    }

    func testTransientResultReplaysOriginalKeyButPermanentResultDoesNot() async throws {
        ConnectionFeatureFlags.wakeOutboxEnabled = true
        let f = try makeFixture()
        try f.bindAlert()
        let bridge = f.makeBridge()
        f.api.script([.notDelivered, .delivered, .permanent])
        await send(.attention, on: bridge)
        let deadline = Date().addingTimeInterval(5)
        while f.api.requests.count < 2 && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        await bridge.silentWakeOutboxForTests.flush()
        XCTAssertEqual(f.api.requests.count, 2)
        XCTAssertEqual(Set(f.api.requests.map(\.idempotencyKey)).count, 1)
        await send(.attention, on: bridge)
        XCTAssertEqual(f.api.requests.count, 3)
        XCTAssertTrue(try SilentWakeOutboxStore(settings: f.settings).pending().isEmpty)
    }

    func testBudgetRefusalKeepsNewestWatermarkUntilAvailableSlot() async throws {
        ConnectionFeatureFlags.wakeOutboxEnabled = true
        let f = try makeFixture()
        try f.bindAlert()
        let bridge = f.makeBridge()
        try f.settings.set(Self.budgetKey, Self.budgetValue(device: "device-1", sentSecondsAgo: 3597))
        for seq in ["80", "81"] {
            await bridge.deliverSilentCatchUp(hostHint: "progress", force: true, payload: SilentCatchUpV1(watermark: seq), coalesceClass: .runProgress)
        }
        XCTAssertTrue(f.api.requests.isEmpty)
        let rows = try SilentWakeOutboxStore(settings: f.settings).pending()
        XCTAssertEqual(rows.map(\.watermark), ["81"])
        XCTAssertNotNil(rows.first?.nextAttemptAt)
        let deadline = Date().addingTimeInterval(7)
        while f.api.requests.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        await bridge.silentWakeOutboxForTests.flush()
        XCTAssertEqual(f.api.requests.map { $0.data["rc2_wm"] }, ["81"])
    }

    // MARK: - Helpers

    private struct Fixture {
        let trust: DeviceTrustRepository
        let settings: SettingsRepository
        let accountStore: PrivateAccountSessionStore
        let targetStore: PrivatePushTargetStore
        let api: SilentWakeRecordingAPI

        /// A bridge over this fixture's stores. A second one stands for a relaunch.
        func bindAlert(_ device: String = "device-1", token: String = "apns-token", account: String = "user-1", host: String = "server-1", owner: String? = nil) throws {
            try targetStore.upsert(PrivatePushTargetRecord(deviceId: device, serverId: host, purpose: .alert,
                environment: .sandbox, token: token, accountID: account, pushTokenType: "apns", pairingOwner: owner))
        }

        func makeBridge(silentWakeOutbox: SilentWakeOutbox? = nil) -> PrivateNotificationBridge {
            let bridge = PrivateNotificationBridge(
                accountStore: accountStore,
                pushTargetStore: targetStore,
                api: api,
                settings: settings,
                silentWakeOutbox: silentWakeOutbox
            )
            bridge.setConnectionHintSources(
                hostId: { "server-1" }, watermark: { "42" },
                bootEpoch: { "7" }
            )
            return bridge
        }
    }

    /// Its own settings database (never an `AppContext`, which builds a second
    /// bridge), a signed-in subscribed account and one push target.
    private func makeFixture(deviceId: String? = "device-1") throws -> Fixture {
        let tmp = NSTemporaryDirectory() + "rc2-silent-wake-budget-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let settings = SettingsRepository(db: db)
        let accountStore = PrivateAccountSessionStore(repo: settings)
        let targetStore = PrivatePushTargetStore(repo: settings)
        let api = SilentWakeRecordingAPI()
        accountStore.save(api.session)
        try targetStore.save(
            pushToken: "apns-token",
            pushTokenType: "apns",
            liveActivityToken: nil,
            deviceId: deviceId
        )
        return Fixture(
            trust: DeviceTrustRepository(db: db),
            settings: settings,
            accountStore: accountStore,
            targetStore: targetStore,
            api: api
        )
    }

    private func visibleContent() throws -> RemoteCodeNotificationContent {
        try XCTUnwrap(RemoteCodeNotificationContent.threadOutcome(
            threadId: "thread-1", runId: "run-1", workspaceId: "ws-1", title: "Build fix", phase: .completed
        ))
    }

    /// Forced, so the 30 s bucket is not what is measured; the reason names the class.
    private func send(_ coalesceClass: MaterialWakeCoalesceClass, on bridge: PrivateNotificationBridge) async {
        await bridge.deliverSilentCatchUp(
            hostHint: "h",
            force: true,
            payload: SilentCatchUpV1(reason: coalesceClass.rawValue),
            coalesceClass: coalesceClass
        )
    }

    /// A real renewal is 300 s later, in another 30 s bucket.
    private func clearCoalesceBuckets() {
        UserDefaults.standard.removeObject(forKey: Self.bucketsKey)
    }

    /// The stored budget value with three delivered wakes of the same age.
    private static func budgetValue(device: String, sentSecondsAgo age: TimeInterval) -> String {
        let sent = Date().timeIntervalSince1970 - age
        return "{\"device\":\"\(device)\",\"sent\":[\(sent),\(sent),\(sent)]}"
    }

    private static func activityRow(deviceId: String, updatedAt: Date = Date()) -> PrivatePushTargetRecord {
        PrivatePushTargetRecord(
            deviceId: deviceId,
            serverId: "server-1",
            purpose: .activityUpdate,
            environment: .sandbox,
            token: "activity-update-token",
            activityGeneration: 1,
            activityId: "activity-1",
            bootEpoch: 1,
            activitySessionId: "server-1:1:1",
            contractVersion: 2,
            capabilities: ["live_activity_v2"],
            updatedAt: updatedAt
        )
    }
}

// MARK: - Test doubles

/// Records every `deliverAlert` call and answers it from a script. Internal
/// (not file-private) because other test files reuse it.
final class SilentWakeRecordingAPI: PrivateAccountAPI, @unchecked Sendable {
    struct Request: Equatable, Sendable {
        let title: String
        let token: String
        let data: [String: String]
        let idempotencyKey: String
        let silent: Bool
    }

    /// How one `deliverAlert` call is answered. A call with no scripted answer is delivered.
    enum Answer: Sendable {
        case delivered
        /// The backend answered without delivering (`delivered: false`, no throw).
        case notDelivered
        case result(PrivatePushDeliveryResult)
        case permanent
        /// The call throws.
        case fail
        /// The call answers a body the client cannot decode.
        case malformed
        /// The call is recorded, then parked until `releaseHeld()`, then delivered.
        case hold
    }

    let session = PrivateAccountSession(
        accessToken: "access-token",
        refreshToken: "refresh-token",
        user: PrivateAccountUser(
            daysRemaing: 30,
            daysRemaining: 30,
            email: "test@example.com",
            id: "user-1",
            subscribed: true
        )
    )

    private let lock = NSLock()
    private var recorded: [Request] = []
    private var scripted: [Answer] = []
    private var heldCall: CheckedContinuation<Void, Never>?
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var holdNextSilent = false
    private var holdNextVisibleTransient = false

    /// Every `deliverAlert` call so far, alert and silent, in call order.
    var requests: [Request] { lock.withLock { recorded } }

    /// Parks the next silent send until `releaseHeld()` answers delivered.
    func holdNextSilentCall() { lock.withLock { holdNextSilent = true } }

    /// Parks the next visible send until `releaseHeld()`, then returns
    /// `delivered: false` so the caller may retry it.
    func holdNextVisibleTransientCall() { lock.withLock { holdNextVisibleTransient = true } }

    /// Answers for the next calls, one per call, in order.
    func script(_ answers: [Answer]) {
        lock.withLock { scripted.append(contentsOf: answers) }
    }

    /// Returns once a `.hold` call is parked inside `deliverAlert`.
    func waitUntilHeld() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyHeld = lock.withLock { () -> Bool in
                if heldCall != nil || released { return true }
                heldWaiters.append(continuation)
                return false
            }
            if alreadyHeld { continuation.resume() }
        }
    }

    /// Lets the parked call answer delivered. A later `.hold` is not parked.
    func releaseHeld() {
        lock.lock()
        released = true
        let call = heldCall
        heldCall = nil
        let waiters = heldWaiters
        heldWaiters.removeAll()
        lock.unlock()
        call?.resume()
        waiters.forEach { $0.resume() }
    }

    func deliverAlert(
        accessToken: String,
        title: String,
        body: String,
        data: [String: String],
        pushToken: String,
        pushTokenType: String,
        idempotencyKey: String,
        silent: Bool
    ) async throws -> PrivatePushDeliveryResult {
        let (answer, parkSilent, parkVisibleTransient) = lock.withLock { () -> (Answer, Bool, Bool) in
            recorded.append(Request(title: title, token: pushToken, data: data, idempotencyKey: idempotencyKey, silent: silent))
            let parkSilent = silent && holdNextSilent
            if parkSilent { holdNextSilent = false }
            let parkVisible = !silent && holdNextVisibleTransient
            if parkVisible { holdNextVisibleTransient = false }
            return (scripted.isEmpty ? .delivered : scripted.removeFirst(), parkSilent, parkVisible)
        }
        if parkSilent || parkVisibleTransient {
            await parkUntilReleased()
            if parkVisibleTransient {
                return PrivatePushDeliveryResult(delivered: false, errorCode: "apns/throttled", shouldDropSubscription: false)
            }
            return PrivatePushDeliveryResult(delivered: true, errorCode: nil, shouldDropSubscription: false)
        }
        switch answer {
        case .delivered:
            break
        case .result(let result):
            return result
        case .permanent:
            return PrivatePushDeliveryResult(delivered: false, errorCode: "apns/BadPayload", shouldDropSubscription: false)
        case .notDelivered:
            return PrivatePushDeliveryResult(delivered: false, errorCode: "apns/throttled", shouldDropSubscription: false)
        case .fail:
            throw PrivateAccountAPIError.http(500)
        case .malformed:
            throw PrivateAccountAPIError.invalidResponse
        case .hold:
            await parkUntilReleased()
        }
        return PrivatePushDeliveryResult(delivered: true, errorCode: nil, shouldDropSubscription: false)
    }

    private func parkUntilReleased() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume()
            } else {
                heldCall = continuation
                let waiters = heldWaiters
                heldWaiters.removeAll()
                lock.unlock()
                waiters.forEach { $0.resume() }
            }
        }
    }

    func login(email: String, password: String) async throws -> PrivateAccountSession { session }
    func currentUser(accessToken: String) async throws -> PrivateAccountUser { session.user }
    func refresh(refreshToken: String) async throws -> PrivateAccountSession { session }
    func logout(refreshToken: String) async throws {}
    func billingOverview(accessToken: String) async throws -> PrivateBillingOverview {
        PrivateBillingOverview(
            plan: .init(billingPeriod: "monthly", priceUsd: 4.99, provider: "test", trialDays: 0),
            subscription: PrivateSubscriptionSnapshot(
                daysRemaing: 30,
                daysRemaining: 30,
                email: "test@example.com",
                endsAt: nil,
                portalUrl: nil,
                renewsAt: nil,
                status: "active",
                subscribed: true,
                trialEndsAt: nil
            )
        )
    }
    func createPortal(accessToken: String) async throws -> URL {
        URL(string: "https://example.com")!
    }
    func deliverLiveActivity(
        accessToken: String,
        event: String,
        contentState: PrivateLiveActivityContentState,
        timestampSeconds: Int64,
        liveActivityToken: String,
        pushToken: String,
        pushTokenType: String,
        idempotencyKey: String
    ) async throws -> PrivatePushDeliveryResult {
        PrivatePushDeliveryResult(delivered: true, errorCode: nil, shouldDropSubscription: false)
    }
}
