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
        let edits = after.filter { $0.type == .fileChange }.count
        let reads = after.filter(isFileRead(_:)).count
        var parts: [String] = []
        if commands > 0 {
            parts.append(commands == 1
                ? L("ran %1$@ command", commands)
                : L("ran %1$@ commands", commands))
        }
        if edits > 0 {
            parts.append(edits == 1
                ? L("edited %1$@ file", edits)
                : L("edited %1$@ files", edits))
        }
        if reads > 0 {
            parts.append(reads == 1
                ? L("read %1$@ file", reads)
                : L("read %1$@ files", reads))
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

    private static let readToolNames: Set<String> = [
        "read", "readfile", "read_file", "readfiles", "view", "view_image", "open_file", "cat",
    ]

    /// A `.fileChange` is an edit, not a read. Reads are tool calls whose name
    /// is a read tool (`Read`, `read_file`, `view`, …).
    private static func isFileRead(_ item: AssistantItem) -> Bool {
        guard item.type != .commandExecution, item.type != .fileChange else { return false }
        let source = [item.summary, bodyToolName(item)].compactMap { $0 }.joined(separator: " ")
        let name = source
            .split(whereSeparator: { $0 == " " || $0 == ":" || $0 == "·" })
            .first
            .map(String.init)?
            .lowercased()
            .replacingOccurrences(of: "-", with: "_") ?? ""
        return readToolNames.contains(name)
    }

    private static func bodyToolName(_ item: AssistantItem) -> String? {
        guard let data = item.body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["name"] as? String ?? obj["tool"] as? String
    }

    private static func date(ms: Int64) -> Date {
        ms > 0 ? Date(timeIntervalSince1970: TimeInterval(ms) / 1_000) : .distantPast
    }
}

/// Compact live-strip line for the turn's active plan. The full checklist card
/// stays the detailed view.
public enum AgentPlanProgress {
    public static func line(_ plan: AssistantActivePlan?) -> String? {
        guard let plan, !plan.steps.isEmpty else { return nil }
        // Prefer the step actually in progress; before that, the next pending step.
        guard let index = plan.steps.firstIndex(where: { $0.status == .inProgress })
            ?? plan.steps.firstIndex(where: { $0.status == .pending }) else { return nil }
        return L("Step %1$@ of %2$@ · %3$@", index + 1, plan.steps.count, plan.steps[index].title)
    }
}
