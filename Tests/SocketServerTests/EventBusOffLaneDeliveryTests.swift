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

    func test_slowSubscriberDoesNotDelayPublisher() {
        let bus = EventBus(asynchronousFanout: true)
        let delivered = expectation(description: "handler finished")
        _ = bus.subscribe(since: 0) { _ in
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

    func test_backlogReplayRunsOffTheDeliveryLaneAndKeepsReplayBeforeLive() {
        let bus = EventBus(recentLimit: 64, asynchronousFanout: true)
        for index in 0..<40 {
            bus.publish(kind: .workspaceUpdated, payload: .object(["index": .number(Double(index))]))
        }

        let replayStarted = expectation(description: "replay started")
        let replayDone = expectation(description: "replay done")
        let seen = SequenceLog()
        let begin = Date()
        let id = bus.subscribe(since: 0) { event in
            seen.append(event.seq)
            if event.seq == 1 { replayStarted.fulfill() }
            Thread.sleep(forTimeInterval: 0.02)
            if event.seq == 40 { replayDone.fulfill() }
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

        wait(for: [replayDone], timeout: 10)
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
