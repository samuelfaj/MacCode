import CoreModel
import Foundation

/// What the rows of a chat read from their texts, read once per text. While an agent works, every row is drawn again
/// many times a second, and hardly any text changes.
@MainActor
final class AgentChatRowTexts {
    /// A text of the agent, without the markers that only the host reads.
    struct Answer {
        let shown: String
        /// In a Bot conversation the ready-made answers show as a card.
        let shownWithoutChoices: String
        let copiedWithoutChoices: String

        init(_ text: String) {
            shown = BackgroundAwaitContinuation.strippingAwaitingMarker(text)
            shownWithoutChoices = BotChoicesBlock.parse(shown).text
            copiedWithoutChoices = TitioNoticeBlock.visibleText(shown)
        }
    }

    struct UserMessage {
        let isPeerHop: Bool
        let isSyntheticPrompt: Bool
        let mentionsSomebody: Bool
        let quotedExcerpt: String?

        init(_ text: String) {
            isPeerHop = BotPeerTranscript.isHostHopUserText(text)
            isSyntheticPrompt = IncompleteTurnContinuation.isSyntheticPrompt(text)
            mentionsSomebody = !BotMentionParser.mentionTokens(in: text).isEmpty
            quotedExcerpt = AgentReplyQuote.parse(text)?.excerpt
        }
    }

    struct AssistantMessage {
        let task: BotParallelTask?
        let activity: BotPeerActivitySnapshot?
        let peer: (caption: String, name: String, handle: String, avatarSymbol: String)?
        let notice: TitioNoticeBlock?
        let choices: BotChoicesBlock?
        let answer: Answer

        init(_ text: String) {
            task = BotParallelTask.parse(text)
            activity = BotPeerTranscript.parseActivity(text)
            let reply = BotPeerTranscript.parse(text)
            peer = reply.map { ($0.caption, $0.name, $0.handle, $0.avatarSymbol) }
            notice = TitioNoticeBlock.parse(text).block
            choices = BotChoicesBlock.parse(text).choices
            answer = Answer(reply?.body ?? (notice == nil ? text : TitioNoticeBlock.visibleText(text)))
        }
    }

    private struct Known<Value> {
        private var values: [String: (text: String, value: Value)] = [:]

        /// Comparing a text with itself does not read it, so an unchanged one costs a lookup.
        @MainActor
        mutating func value(_ text: String, id: String, read: (String) -> Value) -> Value {
            if let known = values[id], known.text == text { return known.value }
            if values.count >= 1_000 { values.removeAll() }
            AgentChatRowTexts.readCountForTesting += 1
            let value = read(text)
            values[id] = (text, value)
            return value
        }
    }

    private var users = Known<UserMessage>()
    private var assistants = Known<AssistantMessage>()
    private var answers = Known<Answer>()
    static var readCountForTesting = 0

    func user(_ message: AgentMessage) -> UserMessage {
        users.value(message.content, id: message.id.value.uuidString, read: UserMessage.init)
    }

    func assistant(_ message: AgentMessage) -> AssistantMessage {
        assistants.value(message.content, id: message.id.value.uuidString, read: AssistantMessage.init)
    }

    /// A text inside a turn; provider item ids repeat from turn to turn, so `id` needs both.
    func answer(_ text: String, id: String) -> Answer {
        answers.value(text, id: id, read: Answer.init)
    }
}
