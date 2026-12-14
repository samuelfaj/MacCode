import SwiftUI
import CoreModel
import DesignSystemKit

/// Display policy for a durable final answer that may be far larger than the
/// chat should paint at once. The data keeps the whole answer; the view paints
/// a bounded prefix until the user asks for the rest.
public enum AgentLongAnswerDisplay {
    public static let previewCharacterLimit = 60_000

    public static func needsExpansion(
        _ text: String,
        limit: Int = previewCharacterLimit
    ) -> Bool {
        guard text.utf8.count > limit else { return false }
        return text.count > limit
    }

    public static func visibleText(
        _ text: String,
        expanded: Bool,
        limit: Int = previewCharacterLimit
    ) -> String {
        guard !expanded, needsExpansion(text, limit: limit) else { return text }
        return String(text.prefix(limit))
    }
}

struct AgentLongAnswerText: View {
    let text: String
    var cacheMarkdown: Bool = true

    @State private var expanded = false

    var body: some View {
        let canExpand = AgentLongAnswerDisplay.needsExpansion(text)
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            AgentMessageMarkdownView(
                text: AgentLongAnswerDisplay.visibleText(text, expanded: expanded),
                cacheResults: cacheMarkdown
            )
            .foregroundColor(DS.Palette.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            if canExpand {
                Button(expanded ? L("Show less") : L("Show full answer")) {
                    expanded.toggle()
                }
                .buttonStyle(.plain)
                .font(DS.Font.captionStrong)
                .foregroundColor(DS.Palette.accent)
                .accessibilityIdentifier("agent.assistantMessage.showFullAnswer")
            }
        }
    }
}
