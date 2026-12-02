import XCTest

@testable import CoreModel

/// `surface.read_text` (include_metadata) and `surface.read_history` need a
/// delivery barrier before they capture `surface_seq`, but the dispatcher that
/// calls them is @MainActor. The barrier must therefore not block the caller's
/// executor while the bus runs the sink's base64 encode and the EventBus
/// fanout; it must still publish before the sequence is captured.
final class SurfaceOutputFlushBarrierTests: XCTestCase {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }

    func testAsyncFlushBarrierLetsTheMainActorRunWhileTheDeliveryLaneIsBusy() async {
        let bus = SurfaceOutputBus()
        let surfaceID = SurfaceID()
        let sinkStarted = expectation(description: "sink started")
        let releaseSink = DispatchSemaphore(value: 0)
        let flushFinished = Flag()
        let delivered = Flag()

        bus.sink = { _ in
            sinkStarted.fulfill()
            releaseSink.wait()
            delivered.set()
        }
        bus.emit(surfaceID, Data("pending".utf8))

        let flush = Task {
            await bus.flushNowAsync(surfaceID)
            flushFinished.set()
        }

        await fulfillment(of: [sinkStarted], timeout: 2)

        // The awaiting handler's executor must be free while the delivery lane
        // is busy. A blocking barrier would keep the MainActor here.
        let mainActorRan = await MainActor.run { true }
        XCTAssertTrue(mainActorRan)
        XCTAssertFalse(
            flushFinished.isSet,
            "the flush must not report completion before the sink published the frame"
        )
        XCTAssertFalse(delivered.isSet)

        releaseSink.signal()
        await flush.value

        XCTAssertTrue(delivered.isSet)
        XCTAssertEqual(
            bus.currentSequence(surfaceID),
            1,
            "a sequence captured after the awaited barrier must include this flush"
        )
    }

    func testAsyncFlushBarrierPublishesPendingOutputBeforeReturning() async {
        let bus = SurfaceOutputBus()
        let surfaceID = SurfaceID()
        let lock = NSLock()
        var chunks: [String] = []

        bus.sink = { frame in
            lock.lock()
            chunks.append(String(decoding: frame.data, as: UTF8.self))
            lock.unlock()
        }
        bus.emit(surfaceID, Data("complete ".utf8))
        bus.emit(surfaceID, Data("history".utf8))

        await bus.flushNowAsync(surfaceID)

        lock.lock()
        let observed = chunks
        lock.unlock()
        XCTAssertEqual(
            observed,
            ["complete history"],
            "the history read must observe the flushed terminal batch"
        )
        XCTAssertEqual(bus.currentSequence(surfaceID), 1)
    }
}
