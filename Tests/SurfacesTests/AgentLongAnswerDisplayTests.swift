import XCTest
@testable import Surfaces

final class AgentLongAnswerDisplayTests: XCTestCase {

    func test_longAnswer_showsBoundedPreview_thenTheWholeTextOnExpand() {
        let end = "\nEND-answer"
        let body = "BEGIN-answer\n" + String(repeating: "a", count: 250_000) + end

        XCTAssertTrue(AgentLongAnswerDisplay.needsExpansion(body),
                      "a 250k answer must offer the rest of the text")
        let preview = AgentLongAnswerDisplay.visibleText(body, expanded: false)
        XCTAssertEqual(preview.count, AgentLongAnswerDisplay.previewCharacterLimit)
        XCTAssertTrue(preview.hasPrefix("BEGIN-answer\n"),
                      "the collapsed preview starts at the beginning of the answer")

        let full = AgentLongAnswerDisplay.visibleText(body, expanded: true)
        XCTAssertEqual(full, body,
                       "expanding must show the whole stored answer, not a re-capped slice")
        XCTAssertTrue(full.hasSuffix(end))
    }

    func test_shortAnswer_isNeverPreviewed() {
        let body = String(repeating: "b", count: AgentLongAnswerDisplay.previewCharacterLimit)
        XCTAssertFalse(AgentLongAnswerDisplay.needsExpansion(body),
                       "exactly the preview limit still fits without a button")
        XCTAssertEqual(AgentLongAnswerDisplay.visibleText(body, expanded: false), body)
    }
}
