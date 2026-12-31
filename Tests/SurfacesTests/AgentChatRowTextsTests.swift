import CoreModel
import XCTest
@testable import Surfaces

/// WHY: while an agent works, its chat draws every row again many times a second.
@MainActor
final class AgentChatRowTextsTests: XCTestCase {
    private func message(_ role: AgentMessageRole, _ content: String) -> AgentMessage {
        AgentMessage(threadId: AgentThreadID(), role: role, content: content)
    }

    private func reads(_ body: () -> Void) -> Int {
        let before = AgentChatRowTexts.readCountForTesting
        body()
        return AgentChatRowTexts.readCountForTesting - before
    }

    func test_anUnchangedTextIsReadOnce_andAChangedOneAgain() {
        let texts = AgentChatRowTexts()
        let question = message(.user, "hello"), reply = message(.assistant, "world")
        XCTAssertEqual(reads {
            for _ in 1...10 {
                _ = texts.user(question)
                _ = texts.assistant(reply)
                _ = texts.answer("in a turn", id: "turn/item")
            }
        }, 3)
        XCTAssertEqual(reads {
            XCTAssertEqual(texts.answer("in a turn, longer", id: "turn/item").shown, "in a turn, longer")
        }, 1)
    }

    func test_aRowShowsWhatItsMessageSays() {
        let texts = AgentChatRowTexts()
        let choices = "```choices\n{\"question\":\"Which?\",\"options\":[\"A\",\"B\"]}\n```"
        let reply = texts.assistant(message(.assistant, "Pick one.\n\n\(choices)"))
        XCTAssertEqual(reply.choices?.options, ["A", "B"])
        XCTAssertEqual(reply.answer.shownWithoutChoices, "Pick one.")
        XCTAssertEqual(reply.answer.copiedWithoutChoices, "Pick one.")
        XCTAssertTrue(reply.answer.shown.contains("```choices"), "an agent's own chat shows it as it was written")

        let notice = "```notice\n{\"key\":\"run.1\",\"kind\":\"runCompleted\"}\n```"
        let card = texts.assistant(message(.assistant, "Done.\n\n\(notice)"))
        XCTAssertEqual(card.notice?.key, "run.1")
        XCTAssertEqual(card.answer.shown, "Done.")

        let bot = BotDefinition(handle: "piper", name: "Piper", title: "", description: "")
        let peer = texts.assistant(message(.assistant, BotPeerTranscript.encode(peer: bot, text: "Hi there")))
        XCTAssertEqual(peer.peer?.name, "Piper")
        XCTAssertEqual(peer.answer.shown, "Hi there")

        XCTAssertTrue(texts.user(message(.user, "ask @piper")).mentionsSomebody)
        XCTAssertFalse(texts.user(message(.user, "ask Piper")).mentionsSomebody)
        XCTAssertEqual(texts.user(message(.user, AgentReplyQuote.compose(excerpt: "this", text: "why?"))).quotedExcerpt, "this")
    }

    /// WHY: the strip draws its elapsed time every second, and used to read the input of every running tool four times
    /// for it. Stored with the strip, the answer is there once per update.
    func test_theWorkingStripKeepsIfTheAgentOnlyWaits() {
        func waits(_ summaries: [String]) -> Bool? {
            let strip = AgentChatWorkingStatusStrip(
                startedAt: Date(), isStopping: false,
                runningTools: summaries.map {
                    AssistantItem(id: $0, turnId: "turn", type: .commandExecution, summary: $0, startedAtMs: 1)
                },
                onStop: {}
            )
            return Mirror(reflecting: strip).descendant("waitingOnBackground") as? Bool
        }
        XCTAssertEqual(waits(["Get task output"]), true)
        XCTAssertEqual(waits(["Get task output", "swift test"]), false)
        XCTAssertEqual(waits([]), false)
    }
}
