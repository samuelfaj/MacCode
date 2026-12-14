import XCTest
@testable import CoreModel

final class StoredFinalTextTests: XCTestCase {

    func test_storedFinalText_keepsARealisticFinalAnswerWhole() {
        let begin = "BEGIN-answer\n"
        let end = "\nEND-answer"
        let body = begin + String(repeating: "a", count: 250_000) + end
        let stored = AssistantTimelineState.storedFinalText(body)
        XCTAssertEqual(stored, body,
                       "a 250k final answer must be stored whole; losing it corrupts thread history")
        XCTAssertTrue(stored.hasPrefix(begin))
        XCTAssertTrue(stored.hasSuffix(end))
    }

    func test_storedFinalText_overLimit_keepsTheBeginningAndSaysItWasCut() {
        let begin = "BEGIN-answer\n"
        let end = "\nEND-answer"
        let body = begin + String(repeating: "a", count: 4_000_000) + end
        XCTAssertEqual(body.count, 4_000_000 + begin.count + end.count)

        let stored = AssistantTimelineState.storedFinalText(body)

        XCTAssertTrue(stored.hasPrefix(begin),
                      "an over-limit answer must keep its BEGINNING, never silently drop it")
        XCTAssertFalse(stored.hasSuffix(end),
                       "the tail beyond the safety limit is the part that is cut")
        XCTAssertTrue(stored.hasSuffix(AssistantTimelineState.storedFinalTextCutMarker),
                      "a cut answer must say it was cut at the documented limit")
        XCTAssertEqual(stored.count,
                       4_000_000 + AssistantTimelineState.storedFinalTextCutMarker.count)
    }
}
