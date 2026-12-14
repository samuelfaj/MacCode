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

    /// 250,000 four-scalar emoji are 6.25 MB of UTF-8 and used to be rejected
    /// by byte-based transport even though they fit the old character limit.
    func test_storedFinalText_keeps250kMultiScalarEmojiWhole() {
        let body = String(repeating: "👨‍👩‍👧‍👦", count: 250_000)
        XCTAssertEqual(body.utf8.count, 6_250_000)
        let stored = AssistantTimelineState.storedFinalText(body)
        XCTAssertEqual(stored, body,
                       "a valid 250k multi-scalar answer must survive storage whole")
    }

    func test_storedFinalText_overLimit_keepsTheBeginningAndSaysItWasCut() {
        let begin = "BEGIN-answer\n"
        let end = "\nEND-answer"
        let body = begin
            + String(repeating: "👨‍👩‍👧‍👦", count: 800_000)
            + end
        XCTAssertGreaterThan(body.utf8.count, AssistantTimelineState.storedFinalTextLimit)

        let stored = AssistantTimelineState.storedFinalText(body)

        XCTAssertTrue(stored.hasPrefix(begin),
                      "an over-limit answer must keep its BEGINNING, never silently drop it")
        XCTAssertFalse(stored.hasSuffix(end),
                       "the tail beyond the safety limit is the part that is cut")
        XCTAssertTrue(stored.hasSuffix(AssistantTimelineState.storedFinalTextCutMarker),
                      "a cut answer must say it was cut at the documented limit")
        let kept = stored.dropLast(AssistantTimelineState.storedFinalTextCutMarker.count)
        let emojiBytes = "👨‍👩‍👧‍👦".utf8.count
        XCTAssertLessThanOrEqual(
            kept.utf8.count, AssistantTimelineState.storedFinalTextLimit,
            "the kept prefix must fit the UTF-8 byte limit"
        )
        XCTAssertGreaterThan(
            kept.utf8.count,
            AssistantTimelineState.storedFinalTextLimit - emojiBytes,
            "the cut lands on the last whole Character that fits the byte limit"
        )
        let expectedEmoji = (AssistantTimelineState.storedFinalTextLimit - begin.utf8.count) / emojiBytes
        XCTAssertEqual(
            String(kept).count, begin.count + expectedEmoji,
            "cutting must not split or drop an emoji grapheme"
        )
    }
}
