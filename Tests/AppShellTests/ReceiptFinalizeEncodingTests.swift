import XCTest
import CoreModel
@testable import AppShell
import Persistence
@testable import SocketServer

/// WHY: the receipt finalize closure runs on the EventBus delivery lane. It used
/// to encode the RPC result and every event payload there and then decode every
/// persisted payload back into a `JSONValue`, so a large mutation held the lane
/// for its JSON work as well as its SQLite transaction and stalled every other
/// client's events. The encode now finishes before the commit is queued, so the
/// lane closure only runs SQLite.
@MainActor
final class ReceiptFinalizeEncodingTests: XCTestCase {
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

    private final class Latch: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        /// True only for the first caller.
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }

    func test_prepareFinalizeEncodesBeforeTheDeliveryLaneClosureIsQueued() async throws {
        let directory = NSTemporaryDirectory() + "RC2ReceiptEncode-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let writer = CommandReceiptOffMainWriter(repo: context.commandReceiptRepo)
        let blob = String(repeating: "x", count: 200_000)
        let events = [
            EventBus.MutationEventIntent(
                kind: .workspaceUpdated,
                payload: .object(["blob": .string(blob)]),
                createdAt: Date()
            ),
        ]

        let encodeStarted = expectation(description: "encode started")
        let gate = DispatchSemaphore(value: 0)
        let first = Latch()
        writer.encodeProbe.setHooks(before: {
            guard first.claim() else { return }
            encodeStarted.fulfill()
            _ = gate.wait(timeout: .now() + 5)
        })

        let produced = Flag()
        let task = Task {
            let transaction = try await writer.prepareFinalizeTransaction(
                method: "workspace.rename",
                clientRequestId: "encode-before-lane",
                ownerFingerprint: "owner",
                paramsHash: "params-hash",
                result: .object(["blob": .string(blob)]),
                events: events
            )
            produced.set()
            return transaction
        }
        await fulfillment(of: [encodeStarted], timeout: 5)

        XCTAssertFalse(
            produced.isSet,
            "the caller must wait for the encode; deferring it into the delivery-lane closure stalls other clients"
        )
        gate.signal()
        let transaction = try await task.value

        XCTAssertEqual(
            writer.encodeProbe.count,
            2,
            "the result and the event payload must be encoded before the transaction reaches the EventBus"
        )
        XCTAssertFalse(
            writer.encodeProbe.ranOnMainThread,
            "receipt payload encoding must not run on the main thread"
        )
        let prepared = writer.encodeProbe.count
        _ = try? transaction(1)
        XCTAssertEqual(
            writer.encodeProbe.count,
            prepared,
            "the lane-side closure must reuse the prepared payloads instead of encoding again"
        )
    }
}
