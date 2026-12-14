import XCTest
import CoreModel
@testable import Surfaces

/// The Mac strip and the iPhone fold the same host carrier; an old client that
/// does not know this method must still decode the rest of the status.
final class DistillLiveStatusProgressSummaryTests: XCTestCase {
    func test_foldsHostProgressSummary() {
        var status = DistillLiveStatus()
        status.apply(
            method: "_remotecode/progress_summary",
            payloadJSON: #"{"progress_summary":{"text":"Running the tests now.","generated_at":"2026-12-13T10:00:00Z","source":"model"}}"#
        )
        XCTAssertEqual(status.progressSummary?.text, "Running the tests now.")
        XCTAssertEqual(status.progressSummary?.source, "model")
        XCTAssertEqual(status.progressSummary?.generatedAt, ISO8601DateFormatter().date(from: "2026-12-13T10:00:00Z"))
    }

    func test_ignoresUnknownSourceAndEmptyText() {
        var status = DistillLiveStatus()
        status.apply(
            method: "_remotecode/progress_summary",
            payloadJSON: #"{"progress_summary":{"text":"  ","generated_at":"2026-12-13T10:00:00Z","source":"model"}}"#
        )
        status.apply(
            method: "_remotecode/progress_summary",
            payloadJSON: #"{"progress_summary":{"text":"hello","generated_at":"2026-12-13T10:00:00Z","source":"other"}}"#
        )
        XCTAssertNil(status.progressSummary)
    }

    func test_isALiveStatusCarrier() {
        XCTAssertTrue(ProviderRuntimeEvent.isLiveStatusCarrier(method: "_remotecode/progress_summary"))
        XCTAssertTrue(DistillLiveStatus.isCarrierMethod("_remotecode/progress_summary"))
    }
}
