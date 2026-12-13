import XCTest
import CoreModel
@testable import Surfaces

/// The automatic summary is deterministic and must never claim work the
/// timeline did not report, nor appear while the agent is still talking.
final class AgentProgressSummaryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func ms(_ secondsAgo: TimeInterval) -> Int64 {
        Int64(now.addingTimeInterval(-secondsAgo).timeIntervalSince1970 * 1_000)
    }

    private func item(
        _ id: String, _ type: AssistantItemType, secondsAgo: TimeInterval,
        body: String = "", summary: String? = nil, state: AssistantItemState = .completed
    ) -> AssistantItem {
        AssistantItem(
            id: id, turnId: "t", type: type, state: state, summary: summary,
            body: body, startedAtMs: ms(secondsAgo), finishedAtMs: ms(secondsAgo)
        )
    }

    func test_inactiveRunHasNoSummary() {
        let items = [
            item("p", .assistantMessage, secondsAgo: 400, body: "Working on it."),
            item("c", .commandExecution, secondsAgo: 300),
        ]
        XCTAssertNil(AgentProgressSummary.make(items: items, now: now, activeSubagents: 0))
    }

    func test_recentProseHasNoSummary() {
        let items = [
            item("p", .assistantMessage, secondsAgo: 30, body: "Working on it."),
            item("c", .commandExecution, secondsAgo: 10, state: .streaming),
        ]
        XCTAssertNil(AgentProgressSummary.make(items: items, now: now, activeSubagents: 0))
    }

    func test_quietRunListsCommandsFilesAndWaitingSubagent() {
        let items = [
            item("p", .assistantMessage, secondsAgo: 300, body: "Starting the e2e."),
            item("c1", .commandExecution, secondsAgo: 250),
            item("c2", .commandExecution, secondsAgo: 240),
            item("f1", .fileChange, secondsAgo: 230),
            item("s", .tool, secondsAgo: 200, body: "{}", summary: "Read file", state: .streaming),
        ]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 1),
            "Automatic summary: in the last 5 min, ran 2 commands, read 2 files, is waiting on 1 subagent."
        )
    }

    func test_countsOnlyWorkAfterTheLatestProse() {
        let items = [
            item("old", .commandExecution, secondsAgo: 500),
            item("p", .assistantMessage, secondsAgo: 300, body: "Step done."),
            item("c", .commandExecution, secondsAgo: 290),
            item("f", .fileChange, secondsAgo: 280, state: .streaming),
        ]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 0),
            "Automatic summary: in the last 5 min, ran 1 command, read 1 file."
        )
    }

    func test_subagentWaitAloneIsEnough() {
        let items = [item("p", .assistantMessage, secondsAgo: 130, body: "Delegating.")]
        XCTAssertEqual(
            AgentProgressSummary.make(items: items, now: now, activeSubagents: 2),
            "Automatic summary: in the last 2 min, is waiting on 2 subagents."
        )
    }
}
