import CoreModel
import Foundation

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
