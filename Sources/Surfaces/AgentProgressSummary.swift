import CoreModel
import Foundation

/// Deterministic progress sentence for a quiet live run. No model call, so it
/// cannot invent work the timeline did not report.
public enum AgentProgressSummary {
    /// Silence after the last assistant prose before the summary appears.
    public static let quietThreshold: TimeInterval = 120

    public static func make(items: [AssistantItem], now: Date, activeSubagents: Int) -> String? {
        let active = activeSubagents > 0 || items.contains { $0.state == .streaming }
        guard active else { return nil }
        guard let proseIndex = items.lastIndex(where: {
            $0.type == .assistantMessage
                && !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { return nil }
        let prose = items[proseIndex]
        let proseAt = date(ms: prose.finishedAtMs ?? prose.startedAtMs)
        let quiet = now.timeIntervalSince(proseAt)
        guard quiet >= quietThreshold else { return nil }

        let after = items[(proseIndex + 1)...]
        let commands = after.filter { $0.type == .commandExecution }.count
        let files = after.filter(isFileRead(_:)).count
        var parts: [String] = []
        if commands > 0 {
            parts.append(commands == 1
                ? L("ran %1$@ command", commands)
                : L("ran %1$@ commands", commands))
        }
        if files > 0 {
            parts.append(files == 1
                ? L("read %1$@ file", files)
                : L("read %1$@ files", files))
        }
        if activeSubagents > 0 {
            parts.append(activeSubagents == 1
                ? L("is waiting on %1$@ subagent", activeSubagents)
                : L("is waiting on %1$@ subagents", activeSubagents))
        }
        guard !parts.isEmpty else { return nil }
        let elapsed = DistillLoopPresentation.compactDuration(Int(quiet))
        return L("Automatic summary: in the last %1$@, %2$@.", elapsed, parts.joined(separator: ", "))
    }

    private static func isFileRead(_ item: AssistantItem) -> Bool {
        guard item.type != .commandExecution else { return false }
        if item.type == .fileChange { return true }
        let label = [item.summary, item.body]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        return label.contains("read")
    }

    private static func date(ms: Int64) -> Date {
        ms > 0 ? Date(timeIntervalSince1970: TimeInterval(ms) / 1_000) : .distantPast
    }
}
