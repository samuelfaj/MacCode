import XCTest
import CoreModel
@testable import AppShell
import Persistence
@testable import SocketServer

/// WHY: the receipt finalize closure runs on the EventBus delivery lane. It used
/// to encode the RPC result and every event payload there and then decode every
/// persisted payload back into a `JSONValue`, so a large mutation held the lane
/// for its JSON work as well as its SQLite transaction and stalled every other
/// client's events. Encoding is now done when the transaction is built; the lane
/// only runs SQLite.
@MainActor
final class ReceiptFinalizeEncodingTests: XCTestCase {
    func test_finalizeEncodesPayloadsBeforeTheDeliveryLaneClosureRuns() throws {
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

        let before = CommandReceiptOffMainWriter.encodeCountForTesting
        let transaction = writer.finalizeTransaction(
            method: "workspace.rename",
            clientRequestId: "encode-before-lane",
            ownerFingerprint: "owner",
            paramsHash: "params-hash",
            result: .object(["blob": .string(blob)]),
            events: events
        )
        let deadline = Date().addingTimeInterval(5)
        while CommandReceiptOffMainWriter.encodeCountForTesting - before < 2, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        let afterPreparation = CommandReceiptOffMainWriter.encodeCountForTesting

        XCTAssertEqual(
            afterPreparation - before,
            2,
            "the result and the event payload must be encoded when the transaction is built, not on the EventBus delivery lane"
        )
        XCTAssertFalse(
            CommandReceiptOffMainWriter.lastEncodeOnMainThreadForTesting,
            "receipt payload encoding must not run on the main thread"
        )
        _ = try? transaction(1)
        XCTAssertEqual(
            CommandReceiptOffMainWriter.encodeCountForTesting,
            afterPreparation,
            "the lane-side closure must reuse the prepared payloads instead of encoding again"
        )
    }
}
