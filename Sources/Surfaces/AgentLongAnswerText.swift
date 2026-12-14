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
    /// The loaded `text` is a bounded history preview, not the durable body.
    var isTruncated: Bool = false
    /// Fetches the durable body when the row is truncated and the user expands.
    var loadFullBody: (() async -> String?)?

    @State private var expanded = false
    @State private var loadedFullText: String?
    @State private var isLoadingFullText = false

    private var displayedText: String {
        loadedFullText ?? text
    }

    private var canExpand: Bool {
        isTruncated || AgentLongAnswerDisplay.needsExpansion(displayedText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            AgentMessageMarkdownView(
                text: AgentLongAnswerDisplay.visibleText(displayedText, expanded: expanded),
                cacheResults: cacheMarkdown
            )
            .foregroundColor(DS.Palette.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            if canExpand {
                Button(expanded ? L("Show less") : L("Show full answer")) {
                    toggleExpansion()
                }
                .buttonStyle(.plain)
                .font(DS.Font.captionStrong)
                .foregroundColor(DS.Palette.accent)
                .disabled(isLoadingFullText)
                .accessibilityIdentifier("agent.assistantMessage.showFullAnswer")
            }
        }
    }

    private func toggleExpansion() {
        if expanded {
            expanded = false
            return
        }
        expanded = true
        guard isTruncated, loadedFullText == nil, let loadFullBody else { return }
        isLoadingFullText = true
        Task { @MainActor in
            let full = await loadFullBody()
            isLoadingFullText = false
            if let full {
                loadedFullText = full
            }
        }
    }
}
