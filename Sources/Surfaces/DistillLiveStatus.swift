import Foundation
import CoreModel
import AgentRuntime

/// Live Distill ACP status (compaction, model, subagents) folded from
/// `providerRuntime` events so the running strip can mirror the Distill TUI.
/// Pure value type: only runtime events touch it, never per-token events.
public struct DistillLiveStatus: Equatable, Sendable {
    public struct Subagent: Equatable, Sendable, Identifiable {
        public var id: String
        public var childSessionId: String?
        public var type: String
        public var description: String
        public var model: String?
        public var effort: String?
        public var tokensUsed: Int
        public var durationMs: Int
        public var receivedAt: Date
        public var compactingSince: Date?
        /// `completed` / `failed` / `cancelled` once the subagent ended.
        public var finishedStatus: String?
        /// Latest tool call title from `subagent_progress`; cleared when the subagent ends.
        public var lastActivity: String? = nil

        public var isActive: Bool { finishedStatus == nil }
        public var isCompacting: Bool { isActive && compactingSince != nil }

        /// "general-purpose" → "General", "explore" → "Explore".
        public var typeLabel: String {
            let first = type.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " }).first.map(String.init) ?? type
            guard let head = first.first else { return L("Agent") }
            return head.uppercased() + first.dropFirst()
        }

        public var phaseText: String {
            switch finishedStatus {
            case nil: return isCompacting ? L("Compacting") : L("Running")
            case "completed": return L("Done")
            case "failed": return L("Failed")
            case "cancelled": return L("Cancelled")
            default: return L("Done")
            }
        }

        /// Model without its provider prefix ("meta/muse-spark" → "muse-spark").
        public var shortModel: String? {
            guard let model, !model.isEmpty else { return nil }
            return model.split(separator: "/").last.map(String.init) ?? model
        }

        public func elapsedSeconds(now: Date) -> Int {
            let base = max(0, durationMs) / 1000
            guard isActive else { return base }
            return base + max(0, Int(now.timeIntervalSince(receivedAt)))
        }
    }

    /// `/goal` progress folded from `goal_updated`.
    public struct Goal: Equatable, Sendable {
        public var id: String
        public var objective: String
        /// active / user_paused / back_off_paused / no_progress_paused / infra_paused / power_paused / blocked / budget_limited / complete
        public var status: String
        /// idle / planning / executing
        public var phase: String
        public var tokensUsed: Int
        public var tokenBudget: Int?
        public var elapsedMs: Int
        public var rounds: Int
        /// Why Distill paused the goal (`pause_message`), shown under a paused goal.
        public var pauseMessage: String? = nil
        /// The planner is still writing the goal's plan.
        public var planning: Bool = false
        /// When Distill retries an infrastructure pause on its own.
        public var autoRetryAt: Date? = nil
        /// When `elapsedMs` was reported; an active goal keeps counting from here.
        public var updatedAt: Date = .distantPast

        public var isActive: Bool { status == "active" }
    }

    /// `/loop` task folded from `scheduled_task_*`.
    public struct ScheduledTask: Equatable, Sendable, Identifiable {
        public var id: String
        public var prompt: String
        public var humanSchedule: String?
        public var lastFiredAt: Date?
    }

    /// Distill background task from `background_tasks`, so a wait row can name what it waits on.
    public struct BackgroundTask: Equatable, Sendable, Identifiable {
        public var id: String
        public var command: String?
        public var description: String?
        /// running / completed / failed / killed, as Distill reports it.
        public var status: String
        public var exitCode: Int?
        /// Distill's capture of the task's stdout and stderr.
        public var outputFile: String?
        public var startedAt: Date?

        public var isRunning: Bool { status == "running" }
    }

    public struct Operation: Equatable, Sendable {
        public var id: String
        public var sequence: Int
        public var revision: Int
        public var label: String
        /// Wire phase id, independent of the localized label.
        public var phase: String
        public var stalled: Bool
        public var lastProgressAt: Date
        public var phaseStartedAt: Date
    }
    public var operation: Operation?

    /// `waitingOnBackground`: every running tool is a background-task wait, where silence is expected.
    /// `activeSubagents`: subagents still working; the main agent's silent tool is waiting on them.
    public func operationHeadline(now: Date, waitingOnBackground: Bool = false, activeSubagents: Int = 0) -> String? {
        guard guestRecoveryText == nil, let operation else { return nil }
        let waiting = waitingOnBackground || activeSubagents > 0
        let waited = DistillLoopPresentation.compactDuration(max(0, Int(now.timeIntervalSince(operation.phaseStartedAt))))
        if activeSubagents > 0, operation.label == "Running tool" {
            return L("Waiting on %1$@ %2$@ · %3$@", activeSubagents, activeSubagents == 1 ? "subagent" : "subagents", waited)
        }
        if waitingOnBackground, operation.phase == "executing_tool" {
            return L("Waiting for background task · %1$@", waited)
        }
        let quiet = DistillLoopPresentation.compactDuration(max(0, Int(now.timeIntervalSince(operation.lastProgressAt))))
        // Silence while waiting on background work or subagents is expected,
        // so it must not read as a stall.
        if operation.stalled, !waiting { return L("%1$@ · no output for %2$@", operation.label, quiet) }
        return L("%1$@ · updated %2$@ ago", operation.label, quiet)
    }

    /// Primary strip copy: the human action or wait reason and its elapsed time.
    /// Provider details (model, effort, routing) stay in the strip's tooltip.
    public func primaryHeadline(
        now: Date,
        waitingOnBackground: Bool = false,
        activeSubagents: Int = 0,
        toolDescription: String? = nil
    ) -> String? {
        guard guestRecoveryText == nil, let operation else { return nil }
        let phase = DistillLoopPresentation.compactDuration(
            max(0, Int(now.timeIntervalSince(operation.phaseStartedAt)))
        )
        if activeSubagents > 0 {
            return L("Waiting on %1$@ %2$@ · %3$@", activeSubagents,
                     activeSubagents == 1 ? "subagent" : "subagents", phase)
        }
        if waitingOnBackground, operation.phase == "executing_tool" {
            return L("Waiting for background task · %1$@", phase)
        }
        if operation.stalled {
            let quiet = DistillLoopPresentation.compactDuration(
                max(0, Int(now.timeIntervalSince(operation.lastProgressAt)))
            )
            return L("%1$@ · no output for %2$@", operation.label, quiet)
        }
        if operation.phase == "executing_tool", let toolDescription, !toolDescription.isEmpty {
            return L("%1$@ · %2$@", toolDescription, phase)
        }
        if operation.phase == "waiting_model" {
            return L("%1$@ · %2$@", L("Thinking…"), phase)
        }
        return L("%1$@ · %2$@", operation.label, phase)
    }

    /// True only for a stalled operation that is not silently waiting on
    /// background work or subagents; a expected wait must stay calm.
    public func showsStalledWarning(waitingOnBackground: Bool = false, activeSubagents: Int = 0) -> Bool {
        guard let operation, operation.stalled else { return false }
        return !(waitingOnBackground || activeSubagents > 0)
    }

    public static let maxSubagents = 50
    public static let maxScheduledTasks = 50
    public static let maxBackgroundTasks = 50

    /// Run these events belong to; the owner resets the value when it changes.
    public var runId: AgentRunID?
    public var mainCompactingSince: Date?
    public var model: String?
    public var effort: String?
    /// The mode the session runs in (Distill's raw value: normal, ultrafast, ultracode, ultrasave, 100x).
    public var executionMode: String?
    /// `auto` when Distill picks the mode per request, else the fixed choice.
    public var executionModeChoice: String?
    public var subagents: [Subagent] = []
    public var goal: Goal?
    public var scheduledTasks: [ScheduledTask] = []
    /// Session-wide, so they outlive the run that started them.
    public var backgroundTasks: [BackgroundTask] = []
    /// Guest run startup ("Starting Linux agent…") until its agent is up.
    public var guestStage: DistillGuestStage?
    public var guestStageSince: Date?
    /// Latest automatic progress sentence from the host, model or event-count fallback.
    public var progressSummary: ProgressSummary?

    public struct ProgressSummary: Equatable, Sendable {
        public var text: String
        public var generatedAt: Date
        public var source: String

        public init(text: String, generatedAt: Date, source: String) {
            self.text = text
            self.generatedAt = generatedAt
            self.source = source
        }
    }

    public init(runId: AgentRunID? = nil) {
        self.runId = runId
    }

    public var compactingSubagent: Subagent? {
        subagents.last(where: { $0.isCompacting })
    }

    private var guestRecoveryText: String? {
        switch guestStage {
        case .diagnosing, .repairing, .verifying, .recovered, .repairFailed: return guestStage?.text
        default: return nil
        }
    }

    /// "Subagent (<description>): Compacting…" / "Compacting…" / nil (keep existing copy).
    public var headline: String? {
        if let guestRecoveryText { return guestRecoveryText }
        if let operation { return operation.stalled ? L("%1$@ · no output", operation.label) : operation.label }
        if let sub = compactingSubagent { return L("Subagent (%1$@): Compacting…", sub.description) }
        if mainCompactingSince != nil { return L("Compacting…") }
        if let text = guestStage?.text { return text }
        return nil
    }

    /// Start of the compaction the headline describes.
    public var headlineSince: Date? {
        if guestRecoveryText != nil { return guestStageSince }
        return compactingSubagent?.compactingSince ?? mainCompactingSince
            ?? (guestStage?.text != nil ? guestStageSince : nil)
    }

    /// "<model> <effort>" of whoever the headline describes (else the main agent).
    public var modelEffortText: String? {
        let sub = compactingSubagent
        let name = sub != nil ? sub?.model : model
        let level = sub != nil ? sub?.effort : effort
        let text = [name, level].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        return text.isEmpty ? nil : text
    }

    /// "auto → ultracode" while Auto picks the mode, "ultracode" when it is fixed.
    public var executionModeText: String? {
        guard let mode = executionMode?.lowercased(), !mode.isEmpty else { return nil }
        let choice = executionModeChoice?.lowercased()
        return choice == nil || choice == "auto" ? "auto → \(mode)" : mode
    }

    /// "deepseek-v4.1-flash-eco (max)": a subagent's model and effort, as the Distill TUI shows them.
    public static func modelEffortLabel(model: String?, effort: String?) -> String? {
        guard let model, !model.isEmpty else { return nil }
        let name = model.split(separator: "/").last.map(String.init) ?? model
        guard let effort, !effort.isEmpty else { return name }
        return effort.hasPrefix("auto") ? "\(name) \(effort)" : "\(name) (\(effort))"
    }

    /// Latest tool call per running subagent, keyed like the native Subagents
    /// receipt (`child_session_id`, else `subagent_id`, as a run UUID).
    /// Everything Distill reported about one child, keyed like `activityByChildRun`.
    public struct SubagentDetail: Equatable, Sendable {
        public var type: String
        public var description: String
        public var model: String?
        public var effort: String?
        public var tokensUsed: Int
        public var durationMs: Int
        public var activity: String?
    }

    /// Live and finished children, so a done row keeps its model, effort and token count.
    public var detailByChildRun: [AgentRunID: SubagentDetail] {
        var map: [AgentRunID: SubagentDetail] = [:]
        for sub in subagents {
            guard let uuid = UUID(uuidString: sub.childSessionId ?? sub.id) else { continue }
            let activity = sub.isActive ? sub.lastActivity?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            map[AgentRunID(uuid)] = SubagentDetail(
                type: sub.type, description: sub.description, model: sub.model, effort: sub.effort,
                tokensUsed: sub.tokensUsed, durationMs: sub.durationMs,
                activity: activity?.isEmpty == false ? activity : nil)
        }
        return map
    }

    public var activityByChildRun: [AgentRunID: String] {
        var map: [AgentRunID: String] = [:]
        for sub in subagents where sub.isActive {
            guard let text = sub.lastActivity?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  let uuid = UUID(uuidString: sub.childSessionId ?? sub.id) else { continue }
            map[AgentRunID(uuid)] = text
        }
        return map
    }

    public var isEmpty: Bool {
        headline == nil && modelEffortText == nil && executionMode == nil && subagents.isEmpty
            && goal == nil && scheduledTasks.isEmpty
    }

    /// 135000 → "135k", 1500 → "1.5k", 950 → "950".
    public static func formatTokens(_ n: Int) -> String {
        func scaled(_ value: Double, _ suffix: String) -> String {
            let rounded = (value * 10).rounded() / 10
            return rounded == rounded.rounded()
                ? "\(Int(rounded))\(suffix)"
                : String(format: "%.1f%@", rounded, suffix)
        }
        if n < 1_000 { return "\(max(0, n))" }
        if n < 10_000 { return scaled(Double(n) / 1_000, "k") }
        if n < 1_000_000 { return "\(n / 1_000)k" }
        return scaled(Double(n) / 1_000_000, "M")
    }

    public static func isCarrierMethod(_ method: String) -> Bool {
        ProviderRuntimeEvent.isLiveStatusCarrier(method: method)
    }

    /// The goal as the newest persisted `goal_updated` left it, so a reopened
    /// thread shows its goal before Distill reports again.
    public static func latestGoal(in events: [ProviderRuntimeEvent]) -> Goal? {
        var status = DistillLiveStatus()
        for event in events where event.provider == .distill && event.payloadJSON.contains("goal_updated") {
            status.apply(
                method: event.method,
                payloadJSON: event.payloadJSON,
                receivedAt: Date(timeIntervalSince1970: TimeInterval(event.receivedAtMs) / 1000)
            )
        }
        return status.goal
    }

    /// Background tasks as the persisted `background_tasks` reports left them, so a
    /// reopened thread can name what a running wait is waiting on.
    public static func latestBackgroundTasks(in events: [ProviderRuntimeEvent]) -> [BackgroundTask] {
        var status = DistillLiveStatus()
        for event in events where event.provider == .distill && event.payloadJSON.contains("background_tasks") {
            status.apply(method: event.method, payloadJSON: event.payloadJSON)
        }
        return status.backgroundTasks
    }

    /// Fold one Distill runtime event. Unrelated methods/kinds are ignored.
    public mutating func apply(method: String, payloadJSON: String, receivedAt: Date = Date()) {
        guard Self.isCarrierMethod(method),
              let data = payloadJSON.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        if method == "_remotecode/progress_summary" {
            guard let summary = payload["progress_summary"] as? [String: Any],
                  let text = (summary["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty,
                  let source = summary["source"] as? String,
                  source == "model" || source == "events" else { return }
            let generatedAt = (summary["generated_at"] as? String)
                .flatMap { ISO8601DateFormatter().date(from: $0) } ?? receivedAt
            progressSummary = ProgressSummary(
                text: String(text.prefix(600)),
                generatedAt: generatedAt,
                source: source
            )
            return
        }
        if method == "_remotecode/operation" {
            guard let id = payload["operationId"] as? String,
                  let sequence = payload["sequence"] as? Int,
                  let revision = payload["revision"] as? Int,
                  revision > (operation?.revision ?? 0),
                  let phase = payload["phase"] as? String,
                  let age = payload["lastProgressAgeMs"] as? Double, age.isFinite, age >= 0,
                  let elapsed = payload["phaseElapsedMs"] as? Double, elapsed.isFinite, elapsed >= 0 else { return }
            let label: String
            switch phase {
            case "loading_configuration": label = L("Loading configuration")
            case "preparing_session": label = L("Preparing conversation")
            case "waiting_model": label = L("Waiting for model")
            case "executing_tool": label = L("Running tool")
            case "waiting_authorization": label = L("Waiting for authorization")
            default: return
            }
            var lastProgress = receivedAt.addingTimeInterval(-age / 1000)
            if let previous = operation, previous.id == id {
                guard sequence >= previous.sequence else { return }
                if sequence == previous.sequence { lastProgress = min(lastProgress, previous.lastProgressAt) }
            }
            operation = Operation(id: id, sequence: sequence, revision: revision, label: label, phase: phase,
                stalled: payload["stalled"] as? Bool ?? false, lastProgressAt: lastProgress,
                phaseStartedAt: receivedAt.addingTimeInterval(-elapsed / 1000))
            return
        }
        if method.hasSuffix("x.ai/session/execution_mode/changed") {
            guard let mode = Self.string(payload["mode"]) else { return }
            executionMode = mode
            executionModeChoice = Self.string(payload["choice"]) ?? executionModeChoice
            return
        }
        if method == DistillGuestStage.runtimeMethod {
            guard let stage = (payload["stage"] as? String).flatMap(DistillGuestStage.init(rawValue:)) else { return }
            if stage != guestStage { guestStageSince = receivedAt }
            guestStage = stage == .ready ? nil : stage
            if stage == .ready { guestStageSince = nil }
            return
        }
        let update: [String: Any]
        if let nested = payload["update"] as? [String: Any] {
            update = nested
        } else if payload["sessionUpdate"] != nil {
            update = payload
        } else {
            // Plain ACP kind carried as the method name with fields at the root.
            var rebuilt = payload
            rebuilt["sessionUpdate"] = method
            update = rebuilt
        }
        let sessionId = payload["sessionId"] as? String ?? update["sessionId"] as? String
        guard let kind = update["sessionUpdate"] as? String else { return }

        switch kind {
        case "auto_compact_started":
            setCompacting(sessionId: sessionId, since: receivedAt)
        case "auto_compact_completed", "auto_compact_failed", "auto_compact_cancelled":
            setCompacting(sessionId: sessionId, since: nil)
        case "subagent_spawned":
            guard let id = Self.string(update["subagent_id"]) ?? Self.string(update["child_session_id"]) else { return }
            var sub = subagent(id: id, receivedAt: receivedAt)
            sub.childSessionId = Self.string(update["child_session_id"]) ?? sub.childSessionId
            sub.type = Self.string(update["subagent_type"]) ?? sub.type
            sub.description = Self.string(update["description"]) ?? sub.description
            sub.model = Self.string(update["model"]) ?? sub.model
            sub.receivedAt = receivedAt
            store(sub)
        case "subagent_progress":
            guard let id = Self.string(update["subagent_id"]) ?? Self.string(update["child_session_id"]) else { return }
            var sub = subagent(id: id, receivedAt: receivedAt)
            sub.childSessionId = Self.string(update["child_session_id"]) ?? sub.childSessionId
            sub.durationMs = Self.int(update["duration_ms"]) ?? sub.durationMs
            sub.tokensUsed = Self.int(update["tokens_used"]) ?? sub.tokensUsed
            sub.model = Self.string(update["active_model"]) ?? sub.model
            sub.effort = Self.string(update["active_reasoning_effort"]) ?? sub.effort
            sub.lastActivity = Self.lastString(update["recent_activity"])
                ?? Self.lastString(update["tools_used"]) ?? sub.lastActivity
            sub.receivedAt = receivedAt
            store(sub)
        case "subagent_finished":
            guard let id = Self.string(update["subagent_id"]) ?? Self.string(update["child_session_id"]) else { return }
            var sub = subagent(id: id, receivedAt: receivedAt)
            sub.finishedStatus = Self.string(update["status"]) ?? "completed"
            sub.durationMs = Self.int(update["duration_ms"]) ?? sub.durationMs
            sub.tokensUsed = Self.int(update["tokens_used"]) ?? sub.tokensUsed
            sub.compactingSince = nil
            sub.lastActivity = nil
            store(sub)
        case "model_changed":
            model = Self.string(update["model_id"]) ?? model
            effort = Self.string(update["reasoning_effort"]) ?? effort
        case "effort_applied":
            // Per-call model and effort after Jev routing. A resident session sends
            // model_changed only when the model changes, so this is often the only report
            // of the model in use ("auto (medium)" showed no model). The catalog id from
            // model_changed stays while it names the same model.
            if let used = Self.string(update["model_id"]),
               model.flatMap(Self.bareModelId) != Self.bareModelId(used) {
                model = used
            }
            guard let level = Self.string(update["reasoning_effort"]) else { return }
            effort = update["auto"] as? Bool == true ? "auto (\(level))" : level
        case "goal_updated":
            let status = Self.string(update["status"]) ?? "active"
            guard status != "cleared" else { goal = nil; return }
            guard let objective = Self.string(update["objective"]) ?? goal?.objective else { return }
            // Every update carries the whole goal state, so an absent pause
            // message or retry time means there is none now.
            goal = Goal(
                id: Self.string(update["goal_id"]) ?? goal?.id ?? "goal",
                objective: objective,
                status: status,
                phase: Self.string(update["phase"]) ?? goal?.phase ?? "idle",
                tokensUsed: Self.int(update["tokens_used"]) ?? goal?.tokensUsed ?? 0,
                tokenBudget: Self.int(update["token_budget"]) ?? goal?.tokenBudget,
                elapsedMs: Self.int(update["elapsed_ms"]) ?? goal?.elapsedMs ?? 0,
                rounds: Self.int(update["total_worker_rounds"]) ?? goal?.rounds ?? 0,
                pauseMessage: Self.string(update["pause_message"]),
                planning: update["planning"] as? Bool ?? false,
                autoRetryAt: Self.int(update["auto_retry_at_ms"]).map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) },
                updatedAt: receivedAt
            )
        case "scheduled_task_created", "scheduled_task_fired":
            guard let id = Self.string(update["task_id"]) else { return }
            let index = scheduledTasks.firstIndex(where: { $0.id == id })
            var task = index.map { scheduledTasks[$0] }
                ?? ScheduledTask(id: id, prompt: "", humanSchedule: nil, lastFiredAt: nil)
            task.prompt = Self.string(update["prompt"]) ?? task.prompt
            task.humanSchedule = Self.string(update["human_schedule"]) ?? task.humanSchedule
            if kind == "scheduled_task_fired" { task.lastFiredAt = receivedAt }
            if let index {
                scheduledTasks[index] = task
            } else {
                scheduledTasks.append(task)
                if scheduledTasks.count > Self.maxScheduledTasks { scheduledTasks.removeFirst() }
            }
        case "background_tasks":
            for raw in update["tasks"] as? [[String: Any]] ?? [] {
                guard let id = Self.string(raw["task_id"]) else { continue }
                let task = BackgroundTask(
                    id: id,
                    command: Self.string(raw["command"]),
                    description: Self.string(raw["description"]),
                    status: Self.string(raw["status"]) ?? "running",
                    exitCode: Self.int(raw["exit_code"]),
                    outputFile: Self.string(raw["output_file"]),
                    startedAt: Self.isoDate(raw["started_at"]))
                if let index = backgroundTasks.firstIndex(where: { $0.id == id }) {
                    backgroundTasks[index] = task
                } else {
                    backgroundTasks.append(task)
                    if backgroundTasks.count > Self.maxBackgroundTasks { backgroundTasks.removeFirst() }
                }
            }
        case "scheduled_task_deleted":
            guard let id = Self.string(update["task_id"]) else { return }
            scheduledTasks.removeAll(where: { $0.id == id })
        default:
            break
        }
    }

    /// Distill-advertised slash command (`available_commands_update`).
    public struct AdvertisedCommand: Equatable, Sendable {
        public var name: String
        public var description: String?
        public var hint: String?

        /// Composer subtitle: "<description> · <hint>".
        public var subtitle: String? {
            let parts = [description, hint].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    /// Replace-all list from an `available_commands_update` runtime event; nil for other methods.
    public static func advertisedCommands(method: String, payloadJSON: String) -> [AdvertisedCommand]? {
        guard method == "available_commands_update",
              let data = payloadJSON.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let raw = (payload["availableCommands"] as? [[String: Any]])
            ?? ((payload["update"] as? [String: Any])?["availableCommands"] as? [[String: Any]])
            ?? []
        return raw.compactMap { entry in
            guard let name = Self.string(entry["name"]) else { return nil }
            return AdvertisedCommand(
                name: name,
                description: Self.string(entry["description"]),
                hint: Self.string((entry["input"] as? [String: Any])?["hint"])
            )
        }
    }

    private mutating func setCompacting(sessionId: String?, since: Date?) {
        if let sessionId,
           let index = subagents.firstIndex(where: { $0.childSessionId == sessionId }) {
            subagents[index].compactingSince = since
        } else {
            mainCompactingSince = since
        }
    }

    private func subagent(id: String, receivedAt: Date) -> Subagent {
        subagents.first(where: { $0.id == id }) ?? Subagent(
            id: id,
            childSessionId: nil,
            type: "agent",
            description: "",
            model: nil,
            effort: nil,
            tokensUsed: 0,
            durationMs: 0,
            receivedAt: receivedAt,
            compactingSince: nil,
            finishedStatus: nil
        )
    }

    private mutating func store(_ sub: Subagent) {
        if let index = subagents.firstIndex(where: { $0.id == sub.id }) {
            subagents[index] = sub
        } else {
            subagents.append(sub)
            if subagents.count > Self.maxSubagents { subagents.removeFirst() }
        }
    }

    private static func string(_ value: Any?) -> String? {
        guard let s = value as? String, !s.isEmpty else { return nil }
        return s
    }

    /// "claude/claude-sonnet-5-5" → "claude-sonnet-5-5".
    private static func bareModelId(_ model: String) -> String {
        model.split(separator: "/").last.map(String.init) ?? model
    }

    /// "2026-12-06T22:28:00.913318+00:00". Distill writes microseconds, which
    /// ISO8601DateFormatter does not read, so the fraction is dropped.
    static func isoDate(_ value: Any?) -> Date? {
        guard var text = string(value) else { return nil }
        if let dot = text.firstIndex(of: ".") {
            let end = text[dot...].dropFirst().firstIndex(where: { !$0.isNumber }) ?? text.endIndex
            text.removeSubrange(dot..<end)
        }
        return ISO8601DateFormatter().date(from: text)
    }

    private static func lastString(_ value: Any?) -> String? {
        string((value as? [Any])?.last)
    }

    private static func int(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double, d.isFinite { return Int(d) }
        return nil
    }
}
