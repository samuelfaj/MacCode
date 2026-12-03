import XCTest
import CoreModel
import Persistence
@testable import AppShell

/// A silent wake that failed is replayed from the durable outbox. The replay
/// must still carry the thread delta (thread_id, workspace_id, state, seq,
/// preview): without it the woken phone cannot tell which thread changed or
/// which seq to catch up to.
final class SilentWakeOutboxDeltaTests: XCTestCase {
    private final class SentRecords: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [SilentWakeOutboxRecord] = []
        func append(_ record: SilentWakeOutboxRecord) { lock.withLock { values.append(record) } }
        var records: [SilentWakeOutboxRecord] { lock.withLock { values } }
    }

    private var wakeOutboxFlagBefore: Bool?
    private let delta = PushConnectionHints.delta(
        threadId: "10000000-0000-0000-0000-000000000001",
        workspaceId: "30000000-0000-0000-0000-000000000003",
        state: "failed",
        kind: "agent.run.failed",
        preview: "Run ended with an error.",
        seq: "981"
    )

    override func setUp() {
        super.setUp()
        wakeOutboxFlagBefore = UserDefaults.standard.object(forKey: ConnectionFeatureFlags.wakeOutboxKey) as? Bool
        UserDefaults.standard.removeObject(forKey: "private.silentCatchUp.lastBuckets")
    }

    override func tearDown() {
        if let wakeOutboxFlagBefore {
            UserDefaults.standard.set(wakeOutboxFlagBefore, forKey: ConnectionFeatureFlags.wakeOutboxKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ConnectionFeatureFlags.wakeOutboxKey)
        }
        super.tearDown()
    }

    private func settings() throws -> SettingsRepository {
        let tmp = NSTemporaryDirectory() + "rc2-silent-delta-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        return SettingsRepository(db: db)
    }

    // WHY: records written by the previous release have no delta and must still
    // load, or the whole durable backlog would be lost on update.
    func testRecordStoredWithoutDeltaStillDecodes() throws {
        let legacy = #"{"coalesceClass":"attention","hostHint":"h","force":false,"idempotencyKey":"k","attempts":0,"enqueuedAt":0}"#
        let record = try JSONDecoder().decode(SilentWakeOutboxRecord.self, from: Data(legacy.utf8))
        XCTAssertNil(record.delta)
        XCTAssertEqual(record.idempotencyKey, "k")
    }

    // WHY: the store rebuilds the record on enqueue and on every failed attempt;
    // each rebuild used to drop fields it did not know about.
    func testStoreKeepsTheDeltaThroughEnqueueAndRetry() throws {
        let store = SilentWakeOutboxStore(settings: try settings())
        try store.enqueue(SilentWakeOutboxRecord(
            coalesceClass: .attention, hostHint: "agent.run.failed", force: false,
            payload: SilentCatchUpV1(reason: "agent_run_failed"), idempotencyKey: "catchup.attention.1", delta: delta
        ))
        let stored = try XCTUnwrap(try store.pending().first)
        XCTAssertEqual(stored.delta, delta)
        let retried = try store.recordFailure(recordID: stored.recordID, nextAttemptAt: Date())
        XCTAssertEqual(retried?.delta, delta)
        XCTAssertEqual(try store.pending().first?.delta, delta)
    }

    func testMacLiveCollapsedThreadsKeepOwnSequencesAcrossRetryAndLateAck() throws {
        let store = SilentWakeOutboxStore(settings: try settings())
        func row(_ thread: String, _ seq: Int, _ epoch: Int = 1, owner: String = "owner") -> SilentWakeOutboxRecord {
            .init(coalesceClass: .attention, hostHint: thread, force: false,
                  payload: .init(sinceSeq: String(seq), bootEpoch: String(epoch)), idempotencyKey: UUID().uuidString,
                  delta: ["thread_id": thread, "seq": String(seq)],
                  recipient: .init(accountID: "a", hostID: "h", deviceID: "d", environment: .sandbox, pairingOwner: owner))
        }
        try store.enqueue(row("a", 8))
        try store.enqueue(row("b", 10))
        let old = try XCTUnwrap(try store.pending().first)
        let deadline = Date().addingTimeInterval(60)
        _ = try store.recordFailure(recordID: old.recordID, nextAttemptAt: deadline)
        try store.enqueue(row("a", 9))
        try store.remove(old)
        let fresh = try XCTUnwrap(try store.pending().first)
        XCTAssertEqual(fresh.sinceSeq, "10")
        XCTAssertEqual(fresh.delta, ["thread_id": "b", "seq": "10", "rc2_thread_seqs": "a=9"])
        XCTAssertEqual(fresh.nextAttemptAt, deadline)
        XCTAssertEqual(fresh.attempts, 1)
        try store.enqueue(row("c", 11, owner: "other"))
        try store.enqueue(row("d", 1, 2))
        try store.enqueue(row("late", 12))
        let pending = try store.pending()
        XCTAssertEqual(Set(pending.compactMap { $0.delta?["thread_id"] }), ["c", "d"])
        XCTAssertTrue(pending.allSatisfy { $0.delta?["rc2_thread_seqs"] == nil })
    }

    func testMacLiveThreadHintsBoundedWithoutChangingNewestPreview() {
        var delta = [String: String]()
        for seq in 1...20 {
            delta = PushConnectionHints.coalescing(delta, into: ["thread_id": "t\(seq)", "seq": String(seq), "preview": "new"])
        }
        XCTAssertEqual(delta["rc2_thread_seqs"], "t19=19,t18=18,t17=17,t16=16,t15=15,t14=14,t13=13")
        XCTAssertEqual(delta["thread_id"], "t20")
        XCTAssertEqual(delta["preview"], "new")
    }

    // WHY: end to end — a live send fails, the outbox keeps it, and the replay
    // the outbox makes reaches the backend with the original thread delta.
    func testFailedSendIsReplayedWithItsThreadDelta() async throws {
        ConnectionFeatureFlags.wakeOutboxEnabled = true
        let repo = try settings()
        let accountStore = PrivateAccountSessionStore(repo: repo)
        let targetStore = PrivatePushTargetStore(repo: repo)
        let api = SilentWakeRecordingAPI()
        accountStore.save(api.session)
        try targetStore.save(pushToken: "apns-token", pushTokenType: "apns", liveActivityToken: nil, deviceId: "device-1")
        try targetStore.upsert(PrivatePushTargetRecord(deviceId: "device-1", serverId: "host-a", purpose: .alert,
            environment: .sandbox, token: "apns-token", accountID: api.session.user.id, pushTokenType: "apns"))
        let sent = SentRecords()
        let outbox = SilentWakeOutbox(
            store: SilentWakeOutboxStore(settings: repo),
            isEnabled: { true },
            send: { record in sent.append(record) }
        )
        let bridge = PrivateNotificationBridge(
            accountStore: accountStore, pushTargetStore: targetStore, api: api, settings: repo, silentWakeOutbox: outbox
        )
        bridge.setConnectionHintSources(hostId: { "host-a" })

        await bridge.deliverSilentCatchUp(
            hostHint: "agent.run.failed",
            force: false,
            payload: SilentCatchUpV1(sinceSeq: "981", reason: "agent_run_failed"),
            coalesceClass: .attention,
            delta: delta
        )
        await outbox.flush()
        let deadline = Date().addingTimeInterval(5)
        while sent.records.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let record = try XCTUnwrap(sent.records.first, "the failed send was queued and handed back for replay")
        XCTAssertEqual(record.delta, delta)

        api.script([.fail])
        do { try await bridge.performSilentCatchUpDelivery(record); XCTFail("Failed send must not acknowledge the delta") }
        catch { XCTAssertEqual(error as? PrivateAccountAPIError, .http(500)) }
        try await bridge.performSilentCatchUpDelivery(record)
        let replay = try XCTUnwrap(api.requests.last)
        XCTAssertEqual(api.requests.map(\.idempotencyKey), [record.idempotencyKey, record.idempotencyKey])
        XCTAssertTrue(replay.silent)
        for (key, value) in delta {
            XCTAssertEqual(replay.data[key], value, key)
        }
        XCTAssertEqual(replay.data["rc2_since_seq"], "981")
    }
}
