import SwiftUI
import CoreModel
import DesignSystemKit

/// Text and timing rules for the Distill `/goal` strip above the composer.
public enum DistillGoalPresentation {
    public enum Tone: Equatable { case active, paused, blocked }

    public static let symbol = "scope"
    public static let resumeCommand = "/goal resume"

    /// A finished goal leaves the strip; every other state stays visible.
    public static func isShown(_ goal: DistillLiveStatus.Goal) -> Bool {
        goal.status != "complete"
    }

    public static func title(_ goal: DistillLiveStatus.Goal) -> String {
        switch goal.status {
        case "active": return goal.planning ? L("Planning goal") : L("Pursuing goal")
        case "blocked": return L("Goal blocked")
        case "budget_limited": return L("Goal reached its token budget")
        case "power_paused": return L("Goal waits for the charger")
        default: return L("Goal paused")
        }
    }

    public static func tone(_ goal: DistillLiveStatus.Goal) -> Tone {
        switch goal.status {
        case "active": return .active
        case "blocked", "budget_limited": return .blocked
        default: return .paused
        }
    }

    /// Paused, blocked and budget-limited goals continue with `/goal resume`.
    public static func canResume(_ goal: DistillLiveStatus.Goal) -> Bool {
        !goal.isActive && isShown(goal)
    }

    /// Time spent on the goal. Distill reports it per update; while the goal
    /// runs, the time since that update is added so the clock keeps moving.
    public static func elapsedSeconds(_ goal: DistillLiveStatus.Goal, running: Bool, now: Date) -> Int {
        let reported = max(0, goal.elapsedMs) / 1000
        guard goal.isActive, running, goal.updatedAt != .distantPast else { return reported }
        return reported + max(0, Int(now.timeIntervalSince(goal.updatedAt)))
    }

    /// The objective without a leading skill or command (`/sam-goal`, `$goal`), on one line.
    public static func objectiveText(_ goal: DistillLiveStatus.Goal) -> String {
        var words = goal.objective.split(whereSeparator: \.isWhitespace)
        while let first = words.first, words.count > 1, first.hasPrefix("/") || first.hasPrefix("$") {
            words.removeFirst()
        }
        return words.joined(separator: " ")
    }

    /// "Retrying in 42s" while Distill will retry a paused goal on its own.
    public static func retryText(_ goal: DistillLiveStatus.Goal, now: Date) -> String? {
        guard !goal.isActive, let at = goal.autoRetryAt else { return nil }
        let seconds = Int(at.timeIntervalSince(now).rounded(.up))
        guard seconds > 0 else { return nil }
        return L("Retrying in %1$@", DistillLoopPresentation.compactDuration(seconds))
    }

    public static func accessibilityLabel(_ goal: DistillLiveStatus.Goal, running: Bool, now: Date) -> String {
        var parts = [
            title(goal),
            DistillLoopPresentation.compactDuration(elapsedSeconds(goal, running: running, now: now)),
            objectiveText(goal),
        ]
        if !goal.isActive, let reason = goal.pauseMessage { parts.append(reason) }
        if let retry = retryText(goal, now: now) { parts.append(retry) }
        return parts.joined(separator: ", ")
    }
}

/// The goal the open thread pursues and how long it has been at it, above the
/// composer. Paused goals offer Resume, which sends `/goal resume`.
public struct DistillGoalStrip: View {
    public let goal: DistillLiveStatus.Goal
    public let running: Bool
    public let onResume: (() async -> Void)?

    @ObservedObject private var rest = AnimationRest.shared
    @State private var expanded = false
    @State private var resuming = false

    public init(goal: DistillLiveStatus.Goal, running: Bool, onResume: (() async -> Void)?) {
        self.goal = goal
        self.running = running
        self.onResume = onResume
    }

    public var body: some View {
        if DistillGoalPresentation.isShown(goal) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                card(now: context.date)
            }
            .padding(.horizontal, DS.Space.lg)
            .padding(.vertical, DS.Space.xs)
            .accessibilityIdentifier("agent.goal.strip")
        }
    }

    private var tint: Color {
        switch DistillGoalPresentation.tone(goal) {
        case .active: return DS.Palette.accent
        case .paused: return DS.Palette.warning
        case .blocked: return DS.Palette.danger
        }
    }

    private var objective: String { DistillGoalPresentation.objectiveText(goal) }

    private func card(now: Date) -> some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            Image(systemName: DistillGoalPresentation.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(tint)
                .symbolEffect(
                    .pulse, options: .repeating, isActive: goal.isActive && running && !rest.isResting
                )
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                HStack(spacing: DS.Space.sm) {
                    Text(DistillGoalPresentation.title(goal))
                        .font(DS.Font.caption.weight(.semibold))
                        .foregroundColor(DS.Palette.text)
                        .lineLimit(1)
                    Text(DistillLoopPresentation.compactDuration(
                        DistillGoalPresentation.elapsedSeconds(goal, running: running, now: now)))
                        .font(DS.Font.caption.monospacedDigit())
                        .foregroundColor(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .accessibilityIdentifier("agent.goal.elapsed")
                }
                Text(objective)
                    .font(DS.Font.caption)
                    .foregroundColor(DS.Palette.textSecondary)
                    .lineLimit(expanded ? 12 : 1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { expanded.toggle() }
                    .help(expanded ? L("Show less") : objective)
                    .accessibilityIdentifier("agent.goal.objective")
                if !goal.isActive, let reason = goal.pauseMessage {
                    Text(reason)
                        .font(DS.Font.caption)
                        .foregroundColor(tint)
                        .lineLimit(expanded ? 12 : 2)
                        .help(reason)
                        .accessibilityIdentifier("agent.goal.reason")
                }
                if let retry = DistillGoalPresentation.retryText(goal, now: now) {
                    Text(retry)
                        .font(DS.Font.caption.monospacedDigit())
                        .foregroundColor(DS.Palette.textTertiary)
                        .accessibilityIdentifier("agent.goal.retry")
                }
            }
            if DistillGoalPresentation.canResume(goal), let onResume {
                Button { resume(onResume) } label: {
                    Text(resuming ? L("Resuming…") : L("Resume"))
                        .font(DS.Font.caption.weight(.semibold))
                        .foregroundColor(resuming ? DS.Palette.textTertiary : DS.Palette.accent)
                }
                .buttonStyle(.plain)
                .disabled(resuming)
                .accessibilityIdentifier("agent.goal.resume")
            }
        }
        .padding(.horizontal, DS.Space.lg)
        .padding(.vertical, DS.Space.sm)
        .background(DS.Palette.surfaceRaised)
        .overlay(alignment: .leading) {
            Rectangle().fill(tint).frame(width: 2)
        }
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DistillGoalPresentation.accessibilityLabel(goal, running: running, now: now))
        .accessibilityActions {
            if DistillGoalPresentation.canResume(goal), let onResume, !resuming {
                Button(L("Resume")) { resume(onResume) }
            }
            Button(expanded ? L("Show less") : L("Show more")) { expanded.toggle() }
        }
    }

    private func resume(_ action: @escaping () async -> Void) {
        resuming = true
        Task { @MainActor in
            await action()
            resuming = false
        }
    }
}
