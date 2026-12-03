import XCTest
import RemoteCodeTreaty
@testable import SocketServer

/// WHY: every publishing RPC and every WebSocket connect used to serialize on
/// one global delivery lane. A slow subscriber, a long backlog replay or a
/// payload byte walk held that lane, so one client stalled all publishers and
/// all other clients' event streams. These tests pin the separation: the lane
/// reserves sequence and state, the fan-out lane runs handlers, and neither a
/// slow handler nor a backlog replay nor the ring byte walk may delay a
/// publisher or a state reader.
final class EventBusOffLaneDeliveryTests: XCTestCase {
    private final class SequenceLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int64] = []

        func append(_ value: Int64) {
            lock.lock()
            values.append(value)
            lock.unlock()
        }

        var all: [Int64] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// True only for the first caller.
    private final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    /// WHY: fan-out runs on its own lane, so a slow subscriber used to let the
    /// queue and every retained Event payload grow without bound. Past the cap
    /// a publisher delivers inline after the queued batches, which throttles it
    /// without reordering or dropping events.
    func test_slowSubscriberThrottlesPublisherOnceTheFanoutBacklogIsBounded() {
        let bus = EventBus(asynchronousFanout: true, maxPendingFanoutBatches: 1)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let first = Latch()
        _ = bus.subscribe(since: 0, asynchronous: true) { _ in
            guard first.claim() else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }

        bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("first")]))
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)

        let published = Flag()
        DispatchQueue(label: "rc2.fanout.backpressure").async {
            bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("second")]))
            published.set()
        }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(
            published.isSet,
            "a publish past the fan-out cap must wait for the slow subscriber instead of queueing more work"
        )

        release.signal()
        let deadline = Date().addingTimeInterval(5)
        while !published.isSet, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(published.isSet, "the publisher resumes once the backlog drains")
        XCTAssertEqual(bus.currentSeq, 2)
    }

    /// WHY: `publish` is called from MainActor RPC handlers. Waiting for a
    /// stuck subscriber there freezes the Mac UI, so an over-cap backlog must
    /// drain cooperatively instead.
    func test_mainThreadPublishDoesNotWaitForAFullFanoutBacklog() {
        XCTAssertTrue(Thread.isMainThread)
        let bus = EventBus(
            asynchronousFanout: true,
            maxPendingFanoutBatches: 1,
            maxPendingFanoutBytes: 1_000_000
        )
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let first = Latch()
        _ = bus.subscribe(since: 0, asynchronous: true) { _ in
            guard first.claim() else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }

        bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("first")]))
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)

        let begin = Date()
        bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("second")]))
        let blockedSeconds = Date().timeIntervalSince(begin)
        XCTAssertLessThan(
            blockedSeconds,
            0.1,
            "a main-thread publish must not wait for the slow subscriber"
        )

        release.signal()
        bus.flushFanout()
        XCTAssertEqual(bus.currentSeq, 2)
        XCTAssertEqual(bus.shedFanoutBatchesForTesting, 0, "bytes stay under the cap, so nothing is shed")
    }

    /// WHY: the batch cap alone retains arbitrarily many bytes: each queued
    /// batch can hold a multi-MB draft or patch. Past the byte cap the bus must
    /// shed fan-out (the ring and event log still hold the event) instead of
    /// pinning the payloads behind a slow subscriber.
    func test_fanoutByteBacklogShedsInsteadOfRetainingUnboundedPayloads() {
        let bus = EventBus(
            asynchronousFanout: true,
            maxPendingFanoutBatches: 100,
            maxPendingFanoutBytes: 1_024
        )
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let first = Latch()
        let delivered = SequenceLog()
        _ = bus.subscribe(since: 0, asynchronous: true) { event in
            delivered.append(event.seq)
            guard first.claim() else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }

        bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("first")]))
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)

        bus.publish(kind: .workspaceUpdated, payload: .object([
            "draft": .string(String(repeating: "x", count: 5_000)),
        ]))
        XCTAssertEqual(bus.shedFanoutBatchesForTesting, 1)

        release.signal()
        bus.flushFanout()
        XCTAssertEqual(delivered.all, [1], "the shed batch never reaches the subscriber")
        XCTAssertEqual(bus.currentSeq, 2)
        XCTAssertEqual(
            bus.recentEvents(since: 0, maxBytes: nil).events.map(\.seq),
            [1, 2],
            "the shed event stays in the replay ring"
        )
    }

    /// WHY: a shed batch still has to resolve the commit that queued it. If it
    /// does not, `commitPersistedEvents` waits forever and enqueued commit
    /// tickets never resolve, so the mutation request never replies.
    func test_shedFanoutBatchStillResolvesTheCommitWaiter() {
        let bus = EventBus(
            asynchronousFanout: true,
            maxPendingFanoutBatches: 100,
            maxPendingFanoutBytes: 1_024
        )
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let first = Latch()
        _ = bus.subscribe(since: 0, asynchronous: true) { _ in
            guard first.claim() else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }

        bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("first")]))
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)

        let finished = DispatchSemaphore(value: 0)
        let committed = SequenceLog()
        DispatchQueue.global(qos: .userInitiated).async {
            let events = (try? bus.commitPersistedEvents { floor in
                [EventBus.Event(seq: floor + 1, kind: "workspace.updated", payload: .object([
                    "draft": .string(String(repeating: "x", count: 5_000)),
                ]), ts: 1)]
            }) ?? []
            for event in events { committed.append(event.seq) }
            finished.signal()
        }
        XCTAssertEqual(
            finished.wait(timeout: .now() + 5),
            .success,
            "a shed fan-out batch must still resolve the persisted commit waiter"
        )
        release.signal()
        bus.flushFanout()
        XCTAssertEqual(committed.all, [2])
        XCTAssertEqual(bus.shedFanoutBatchesForTesting, 1)
    }

    /// WHY: a reserved receipt commit is the largest batch the bus queues, so
    /// it must obey the same byte cap as a publish. Shedding its transport
    /// fan-out keeps the backlog bounded; the event stays in the ring and the
    /// ticket still resolves.
    func test_reservedCommitFanoutObeysTheByteCap() {
        let bus = EventBus(
            asynchronousFanout: true,
            maxPendingFanoutBatches: 100,
            maxPendingFanoutBytes: 1_024
        )
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let first = Latch()
        _ = bus.subscribe(since: 0, asynchronous: true) { _ in
            guard first.claim() else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }

        bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("first")]))
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)

        let intents = [EventBus.MutationEventIntent(
            kind: .workspaceUpdated,
            payload: .object(["draft": .string(String(repeating: "x", count: 5_000))]),
            createdAt: Date(timeIntervalSince1970: 1)
        )]
        let ticket = bus.enqueuePersistedCommit(reserving: intents) { floor in
            intents.enumerated().map { index, intent in
                EventBus.Event(
                    seq: floor + Int64(index) + 1,
                    kind: intent.kind.rawValue,
                    payload: intent.payload,
                    ts: 1
                )
            }
        }
        XCTAssertEqual(
            bus.shedFanoutBatchesForTesting,
            1,
            "the reserved batch is shed under the same byte cap as a publish"
        )
        release.signal()
        bus.flushFanout()
        let resolved = expectation(description: "reserved commit resolved")
        let committed = SequenceLog()
        Task {
            let events = (try? await ticket.value()) ?? []
            for event in events { committed.append(event.seq) }
            resolved.fulfill()
        }
        wait(for: [resolved], timeout: 5)
        XCTAssertEqual(committed.all, [2])
        XCTAssertEqual(
            bus.recentEvents(since: 0, maxBytes: nil).events.map(\.seq),
            [1, 2],
            "the shed receipt event stays in the replay ring"
        )
    }

    func test_dec03PendingReceiptCannotBecomeAReusableReplayCursor() async {
        let bus = EventBus(asynchronousFanout: true)
        let release = DispatchSemaphore(value: 0)
        let intent = EventBus.MutationEventIntent(kind: .workspaceRenamed, payload: .object([:]), createdAt: Date())
        let ticket = bus.enqueuePersistedCommit(reserving: [intent]) { _ in
            _ = release.wait(timeout: .now() + 5)
            throw JSONRPCError.internalError
        }
        let pending = bus.recentEvents(since: 0, maxBytes: nil)
        XCTAssertEqual(pending.lastSeq, 0)
        XCTAssertTrue(pending.events.isEmpty)
        XCTAssertEqual(bus.healthCounters().retainedCount, 0)
        XCTAssertEqual(bus.snapshotMetadata().sequence, 0)
        XCTAssertEqual(bus.durableReplayPlan(since: 0).outcome, .live)
        let late = SequenceLog()
        let joined = bus.subscribeFromCurrent { late.append($0.seq) }
        XCTAssertEqual(joined.cursor, 0)
        let wire = SequenceLog()
        _ = bus.subscribeDetectingReplayExpiry(since: 0, asynchronous: true, onReplayExpired: {
            wire.append(-$0.sequence)
        }) { wire.append($0.seq) }
        let durable = bus.subscribeDurableReplay(since: 0)
        XCTAssertEqual(durable.plan.outcome, .baselineRequired)
        XCTAssertEqual(durable.plan.head, 1)
        bus.unsubscribe(durable.id)
        release.signal()
        do { _ = try await ticket.value(); XCTFail("failed receipt resolved as success") } catch {}
        bus.publish(kind: .workspaceUpdated, payload: .object([:]))
        XCTAssertTrue(bus.flushFanout(timeout: 5))
        XCTAssertEqual(late.all, [2], "failed rows never reach a subscriber installed during the write")
        XCTAssertEqual(wire.all, [-1, 2], "the explicit baseline fence is never reused")
        XCTAssertTrue(bus.recentEvents(since: pending.lastSeq, maxBytes: nil).requiresBaseline)
        XCTAssertEqual(bus.recentEvents(since: durable.plan.head, maxBytes: nil).events.map(\.seq), [2])
        XCTAssertEqual(bus.durableReplayPlan(since: pending.lastSeq).outcome, .baselineRequired)
        XCTAssertEqual(bus.durableReplayPlan(since: durable.plan.head).ringBacklog.map(\.seq), [2])
    }

    func test_dec03MatchingSequenceAloneCannotAuthorizeReceiptPayload() async {
        let bus = EventBus(asynchronousFanout: true)
        let intent = EventBus.MutationEventIntent(kind: .workspaceRenamed, payload: .object([:]), createdAt: Date())
        let ticket = bus.enqueuePersistedCommit(reserving: [intent]) { floor in
            [EventBus.Event(seq: floor + 1, kind: intent.kind.rawValue, payload: .object(["other": .bool(true)]), ts: 1)]
        }
        do { _ = try await ticket.value(); XCTFail("different row accepted for reservation") } catch {}
        XCTAssertEqual(bus.currentSeq, 0)
        XCTAssertTrue(bus.snapshot().recent.isEmpty)
        bus.publish(kind: .workspaceUpdated, payload: .object([:]))
        XCTAssertEqual(bus.currentSeq, 2)
        XCTAssertTrue(bus.recentEvents(since: 0, maxBytes: nil).requiresBaseline)
    }

    func test_dec03LateReplayUsesReceiptRowsInOrderAcrossAnInterveningPublish() async throws {
        let bus = EventBus(recentLimit: 3, asynchronousFanout: true)
        let release = DispatchSemaphore(value: 0)
        let intent = EventBus.MutationEventIntent(kind: .workspaceRenamed, payload: .object([:]), createdAt: Date())
        let ticket = bus.enqueuePersistedCommit(reserving: [intent, intent]) { floor in
            _ = release.wait(timeout: .now() + 5)
            return [1, 2].map { EventBus.Event(seq: floor + $0, kind: intent.kind.rawValue, payload: intent.payload, ts: 17) }
        }
        let seen = SequenceLog()
        _ = bus.subscribe(since: 0, asynchronous: true) { seen.append($0.seq) }
        bus.publish(kind: .workspaceUpdated, payload: .object([:]))
        let inline = SequenceLog()
        let joined = bus.subscribeFromCurrent { inline.append($0.seq) }
        XCTAssertEqual(joined.cursor, 0)
        let during = bus.recentEvents(since: 0, maxBytes: nil)
        XCTAssertTrue(during.requiresBaseline)
        XCTAssertEqual(during.events.map(\.seq), [3])
        XCTAssertEqual(bus.durableReplayPlan(since: 0).outcome, .baselineRequired)
        release.signal()
        _ = try await ticket.value()
        XCTAssertTrue(bus.flushFanout(timeout: 5))
        XCTAssertEqual(seen.all, [1, 2, 3])
        XCTAssertEqual(inline.all, [1, 2, 3])
        let ready = bus.recentEvents(since: 0, maxBytes: nil)
        XCTAssertFalse(ready.requiresBaseline)
        XCTAssertEqual(ready.events.map(\.seq), [1, 2, 3])
        XCTAssertEqual(ready.events.prefix(2).map(\.ts), [17, 17], "replay uses the receipt rows, not draft timestamps")
        bus.publish(kind: .workspaceUpdated, payload: .object([:]))
        XCTAssertEqual(bus.snapshot().recent.map(\.seq), [2, 3, 4])
    }

    /// WHY: a reserved receipt commit used to call in-process subscribers from
    /// the fan-out lane, so one handler could run on the delivery lane and the
    /// fan-out lane at once. Inline delivery must stay on the delivery lane.
    func test_reservedCommitRunsInProcessSubscribersOnTheDeliveryLane() {
        let bus = EventBus(asynchronousFanout: true)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let id = bus.subscribe(since: 0) { event in
            guard event.kind == RemoteCodeEventKind.workspaceUpdated.rawValue else { return }
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        defer { bus.unsubscribe(id) }

        let intents = [EventBus.MutationEventIntent(
            kind: .workspaceUpdated,
            payload: .object(["name": .string("reserved")]),
            createdAt: Date(timeIntervalSince1970: 1)
        )]
        let ticket = bus.enqueuePersistedCommit(reserving: intents) { floor in
            intents.enumerated().map { index, intent in
                EventBus.Event(
                    seq: floor + Int64(index) + 1,
                    kind: intent.kind.rawValue,
                    payload: intent.payload,
                    ts: 1
                )
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)

        // The in-process handler occupies the delivery lane, so a publisher must
        // wait for it instead of running its inline delivery beside it.
        let published = Flag()
        DispatchQueue.global(qos: .userInitiated).async {
            bus.publish(kind: .agentRunCompleted, payload: .object([:]))
            published.set()
        }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(
            published.isSet,
            "inline delivery must run on the delivery lane, serialized with publishers"
        )
        release.signal()
        let deadline = Date().addingTimeInterval(5)
        while !published.isSet, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(published.isSet, "the publisher resumes once the handler returns")
        let resolved = expectation(description: "reserved commit resolved")
        Task {
            _ = try? await ticket.value()
            resolved.fulfill()
        }
        wait(for: [resolved], timeout: 5)
    }

    /// WHY: the shared bus streams a backlog in slices after `subscribe`
    /// returns, so an interest update that arrives mid-replay must apply to the
    /// slices that have not been mapped yet.
    func test_interestUpdateMidReplayAppliesToRemainingSlices() {
        let bus = EventBus(recentLimit: 512, asynchronousFanout: true)
        for index in 0..<200 {
            bus.publish(kind: .agentItemDelta, payload: .object([
                "thread_id": .string(index % 2 == 0 ? "wanted" : "other"),
                "index": .number(Double(index)),
            ]))
        }

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let first = Latch()
        let delivered = SequenceLog()
        let id = bus.subscribe(since: 0, filter: .full, asynchronous: true) { event in
            delivered.append(event.seq)
            if first.claim() {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
        // The fan-out lane is blocked inside the first slice; later slices have not started.
        bus.updateSubscriberFilter(id, filter: .cellularSafe(interestThreadIds: ["wanted"]))
        release.signal()
        bus.flushFanout()
        bus.unsubscribe(id)

        let seqs = delivered.all
        XCTAssertEqual(
            Array(seqs.prefix(64)),
            Array(1...64).map(Int64.init),
            "the slice already being mapped keeps the filter it started with"
        )
        let remaining = seqs.dropFirst(64)
        XCTAssertFalse(remaining.isEmpty)
        XCTAssertTrue(
            remaining.allSatisfy { ($0 - 1) % 2 == 0 },
            "slices mapped after the interest update must drop the other thread's deltas"
        )
    }

    func test_dec03OtherSubscriberGetsLiveEventBetweenReplaySlices() {
        let bus = EventBus(recentLimit: 256, asynchronousFanout: true)
        for _ in 1...192 { bus.publish(kind: .workspaceUpdated, payload: .object([:])) }
        let replay = SequenceLog(), liveAt = SequenceLog()
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        _ = bus.subscribe(since: 192, asynchronous: true) { _ in liveAt.append(Int64(replay.all.count)) }
        _ = bus.subscribeDetectingReplayExpiry(since: 0, asynchronous: true, onReplayExpired: { _ in
            XCTFail("retained backlog must not expire")
        }) { event in
            replay.append(event.seq)
            if event.seq == 1 { started.signal(); _ = resume.wait(timeout: .now() + 5) }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        bus.publish(kind: .workspaceUpdated, payload: .object([:]))
        resume.signal()
        XCTAssertTrue(bus.flushFanout(timeout: 5))
        XCTAssertEqual(liveAt.all, [64])
        XCTAssertEqual(replay.all, (1...193).map(Int64.init))
    }

    func test_dec03LiveHoldYieldsWhileFinishingReplay() {
        let bus = EventBus(asynchronousFanout: true)
        for _ in 1...128 { bus.publish(kind: .workspaceUpdated, payload: .object([:])) }
        let seen = SequenceLog(), markerAt = SequenceLog()
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        _ = bus.subscribe(since: 128, asynchronous: true) { event in
            if event.seq == 289 { markerAt.append(Int64(seen.all.count)) }
        }
        _ = bus.subscribe(since: 0, asynchronous: true) { event in
            seen.append(event.seq)
            if event.seq == 1 || event.seq == 129 { started.signal(); _ = resume.wait(timeout: .now() + 5) }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        for _ in 129...288 { bus.publish(kind: .workspaceUpdated, payload: .object([:])) }
        resume.signal()
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        bus.publish(kind: .workspaceUpdated, payload: .object([:]))
        resume.signal()
        XCTAssertTrue(bus.flushFanout(timeout: 5))
        XCTAssertEqual(markerAt.all, [192], "the live hold drains one slice, not all 160 items")
        XCTAssertEqual(seen.all, (1...289).map(Int64.init))
    }

    func test_dec03UnsubscribeReleasesInterleavedReplayPressure() {
        let bus = EventBus(recentLimit: 256, asynchronousFanout: true, maxPendingFanoutBytes: 256)
        for _ in 1...192 { bus.publish(kind: .workspaceUpdated, payload: .object([:])) }
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let seen = SequenceLog()
        _ = bus.subscribe(since: 192, asynchronous: true) { seen.append($0.seq) }
        let replay = bus.subscribe(since: 0, asynchronous: true) { event in
            if event.seq == 1 || event.seq == 65 {
                started.signal(); _ = resume.wait(timeout: .now() + 5)
            }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        let payload = JSONValue.object(["v": .string(String(repeating: "x", count: 256))])
        bus.publish(kind: .workspaceUpdated, payload: payload)
        resume.signal()
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        bus.publish(kind: .workspaceUpdated, payload: payload)
        bus.unsubscribe(replay)
        bus.publish(kind: .workspaceUpdated, payload: payload)
        resume.signal()
        XCTAssertTrue(bus.flushFanout(timeout: 5))
        XCTAssertEqual(seen.all, [193, 195], "only the batch over the live hold's byte budget was shed")
    }

    func test_slowSubscriberDoesNotDelayPublisher() {
        let bus = EventBus(asynchronousFanout: true)
        let delivered = expectation(description: "handler finished")
        _ = bus.subscribe(since: 0, asynchronous: true) { _ in
            Thread.sleep(forTimeInterval: 0.3)
            delivered.fulfill()
        }

        let begin = Date()
        bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("first")]))
        let publishSeconds = Date().timeIntervalSince(begin)

        XCTAssertLessThan(
            publishSeconds,
            0.1,
            "publish must return after the sequence reservation, not after a subscriber's 300 ms handler"
        )
        wait(for: [delivered], timeout: 5)
        XCTAssertEqual(bus.currentSeq, 1)
    }

    /// WHY: async fan-out is per subscriber. A slow transport connection must
    /// not delay a publisher whose in-process subscribers depend on seeing the
    /// event before `publish` returns.
    func test_inProcessSubscriberRunsBeforePublishReturnsWhileSlowTransportSubscriberDoesNotDelayIt() {
        let bus = EventBus(asynchronousFanout: true)
        let seenBeforeReturn = Flag()
        let syncID = bus.subscribe(since: 0) { event in
            guard event.kind == RemoteCodeEventKind.workspaceUpdated.rawValue else { return }
            seenBeforeReturn.set()
        }
        defer { bus.unsubscribe(syncID) }
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let slowID = bus.subscribe(since: 0, asynchronous: true) { _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        defer { bus.unsubscribe(slowID) }

        let begin = Date()
        bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("first")]))
        let publishSeconds = Date().timeIntervalSince(begin)

        XCTAssertTrue(
            seenBeforeReturn.isSet,
            "an in-process subscriber must run before publish returns"
        )
        XCTAssertLessThan(
            publishSeconds,
            0.1,
            "a slow transport subscriber must not delay the publisher"
        )
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
        release.signal()
        bus.flushFanout()
    }

    func test_backlogReplayRunsOffTheDeliveryLaneAndKeepsReplayBeforeLive() {
        let bus = EventBus(recentLimit: 64, asynchronousFanout: true)
        for index in 0..<40 {
            bus.publish(kind: .workspaceUpdated, payload: .object(["index": .number(Double(index))]))
        }

        let replayStarted = expectation(description: "replay started")
        let liveDone = expectation(description: "live event after replay")
        let seen = SequenceLog()
        let begin = Date()
        let id = bus.subscribe(since: 0, asynchronous: true) { event in
            seen.append(event.seq)
            if event.seq == 1 { replayStarted.fulfill() }
            Thread.sleep(forTimeInterval: 0.02)
            if event.seq == 41 { liveDone.fulfill() }
        }
        let subscribeSeconds = Date().timeIntervalSince(begin)

        XCTAssertLessThan(
            subscribeSeconds,
            0.2,
            "subscribe must not stream the whole backlog on the caller's thread before returning"
        )
        wait(for: [replayStarted], timeout: 2)

        // A publisher while the backlog is still replaying must not wait for it.
        let publishBegin = Date()
        bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("live")]))
        XCTAssertLessThan(
            Date().timeIntervalSince(publishBegin),
            0.1,
            "a live publish must not queue behind another connection's backlog replay"
        )

        wait(for: [liveDone], timeout: 10)
        let expected = (1...41).map(Int64.init)
        XCTAssertEqual(seen.all, expected, "replayed backlog must reach the subscriber before live events, in sequence order")
        bus.unsubscribe(id)
    }

    func test_expiredCursorReanchorsBeforeAnyLiveEvent() {
        let bus = EventBus(recentLimit: 4, recentByteLimit: 1_000_000, asynchronousFanout: true)
        for _ in 0..<6 {
            bus.publish(kind: .workspaceUpdated, payload: .object([:]))
        }

        let order = SequenceLog()
        let reanchoring = expectation(description: "reanchor started")
        let liveDelivered = expectation(description: "live event delivered")
        _ = bus.subscribeDetectingReplayExpiry(
            since: 0,
            asynchronous: true,
            onReplayExpired: { _ in
                order.append(-1)
                reanchoring.fulfill()
                Thread.sleep(forTimeInterval: 0.2)
            },
            onFilteredEvent: { _ in },
            { event in
                order.append(event.seq)
                liveDelivered.fulfill()
            }
        )

        wait(for: [reanchoring], timeout: 3)
        // Published while the client is still reanchoring: it must not reach the
        // client before the watermark moved, or the first live event reads as a
        // gap and the socket closes.
        bus.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("live")]))
        wait(for: [liveDelivered], timeout: 5)

        XCTAssertEqual(
            order.all,
            [-1, 7],
            "the expired-cursor reanchor must run before any live event for that subscriber"
        )
    }

    func test_payloadByteWalkDoesNotHoldTheStateLock() {
        let bus = EventBus(asynchronousFanout: true)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        bus.sizeWalkProbeForTesting = {
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }

        let payload = JSONValue.object([
            "draft": .string(String(repeating: "x", count: 1_000_000)),
        ])
        DispatchQueue.global(qos: .userInitiated).async {
            bus.publish(kind: .workspaceUpdated, payload: payload)
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success, "the publish must reach the payload byte walk")

        let begin = Date()
        _ = bus.snapshotMetadata()
        let readSeconds = Date().timeIntervalSince(begin)
        release.signal()

        XCTAssertLessThan(
            readSeconds,
            0.5,
            "snapshotMetadata must not wait for the publish's payload byte walk"
        )
    }

    func test_batcherAdmissionReusesTheCachedFrameByteCount() {
        let frame = KnownConnectionEventFrame(
            event: EventBus.KnownEvent(
                seq: 1,
                kind: .workspaceUpdated,
                payload: ["blob": .string(String(repeating: "x", count: 500_000))],
                ts: 1
            ),
            connectionId: "connection",
            hostId: "host",
            bootEpoch: 1
        )
        // Thread-scoped: a walk from another suite on another thread cannot
        // perturb this count.
        let walksBefore = EventBus.jsonValueWalkCountForTesting

        let batcher = WebSocketEventBatcher(
            enabled: true,
            filter: .full,
            sendKnownEvent: { _ in }
        )
        batcher.enqueue(frame)
        _ = batcher.admissionSnapshot()
        batcher.flush()

        XCTAssertEqual(
            EventBus.jsonValueWalkCountForTesting,
            walksBefore,
            "batcher admission must use the frame's cached wire size, not re-walk the payload per subscriber"
        )
    }

    func test_frameEncodingOnOneThreadDoesNotWaitForAnother() {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        // Unique connection id: the probe only fires for this connection, so a
        // concurrent encode from another suite cannot consume it.
        let connectionId = "encode-probe-" + UUID().uuidString
        ConnectionTransportFrame.encodeProbeForTesting = (
            connectionId: connectionId,
            run: {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        )
        defer { ConnectionTransportFrame.encodeProbeForTesting = nil }

        let frame = ConnectionTransportFrame.closing(ConnectionClosingFrame(
            protocolVersion: ConnectionTransportFrame.protocolVersion,
            type: "closing",
            connectionId: connectionId,
            hostId: "host",
            bootEpoch: 1,
            code: 1000,
            reason: "done",
            retryable: false,
            retryAfterMs: nil
        ))
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? frame.encoded()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success, "the first encode must start")

        let begin = Date()
        _ = try? frame.encoded()
        let encodeSeconds = Date().timeIntervalSince(begin)
        release.signal()

        XCTAssertLessThan(
            encodeSeconds,
            0.5,
            "a frame for another connection must not queue behind a slow encode holding a process-wide codec lock"
        )
    }
}
