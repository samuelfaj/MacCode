import CoreModel
import Foundation

/// Pure trigger rules for the automatic progress summary. A summary is allowed
/// only while the run is active, the agent has been quiet long enough, the last
/// summary is old enough, and the per-run budget is not spent.
public struct ProgressSummaryPolicy: Sendable, Equatable {
    public static let defaultSilence: TimeInterval = 120
    public static let defaultSpacing: TimeInterval = 180
    public static let defaultMaximumPerRun = 10

    public var silence: TimeInterval
    public var spacing: TimeInterval
    public var maximumPerRun: Int

    public init(
        silence: TimeInterval = ProgressSummaryPolicy.defaultSilence,
        spacing: TimeInterval = ProgressSummaryPolicy.defaultSpacing,
        maximumPerRun: Int = ProgressSummaryPolicy.defaultMaximumPerRun
    ) {
        self.silence = silence
        self.spacing = spacing
        self.maximumPerRun = maximumPerRun
    }

    /// Debug-only shortening for a live canary; release builds always wait 120 s.
    public static func silence(environment: [String: String]) -> TimeInterval {
        #if DEBUG
        if let raw = environment["RC2_PROGRESS_SUMMARY_SILENCE_SECONDS"],
           let value = TimeInterval(raw), value >= 0, value.isFinite {
            return value
        }
        #endif
        return defaultSilence
    }

    public func allows(
        enabled: Bool,
        now: Date,
        lastProseAt: Date?,
        runStartedAt: Date,
        lastSummaryAt: Date?,
        summaryCount: Int
    ) -> Bool {
        guard enabled, summaryCount < maximumPerRun else { return false }
        let reference = lastProseAt ?? runStartedAt
        guard now.timeIntervalSince(reference) >= silence else { return false }
        if let lastSummaryAt, now.timeIntervalSince(lastSummaryAt) < spacing { return false }
        return true
    }
}

/// One model call's output, plus where its text came from.
public enum AgentProgressSummarySource: String, Sendable, Equatable {
    case model
    case events
}

public struct AgentProgressSummaryResult: Sendable, Equatable {
    public let text: String
    public let generatedAt: Date
    public let source: AgentProgressSummarySource

    public init(text: String, generatedAt: Date, source: AgentProgressSummarySource) {
        self.text = text
        self.generatedAt = generatedAt
        self.source = source
    }
}

/// Runs the provider CLI headless for the summary. Tests inject a fake.
public protocol ProgressSummaryWriting: Sendable {
    func summarize(route: TitioVoiceRoute, prompt: String, timeout: TimeInterval) async throws -> String
}

public struct CLIProgressSummaryWriter: ProgressSummaryWriting {
    public init() {}

    public func summarize(route: TitioVoiceRoute, prompt: String, timeout: TimeInterval) async throws -> String {
        let writer = TitioVoiceCLIWriter { _ in route }
        return try await writer.write(
            TitioVoiceRequest(purpose: .status, prompt: prompt, threadID: nil),
            timeout: timeout
        )
    }
}

/// Cheap model per provider; never the thread's expensive main model.
public struct AgentProgressSummarizer: Sendable {
    public static let timeout: TimeInterval = 30
    public static let maxTextCharacters = 600

    private let writer: any ProgressSummaryWriting

    public init(writer: any ProgressSummaryWriting = CLIProgressSummaryWriter()) {
        self.writer = writer
    }

    public static func cheapModel(for provider: AgentProvider) -> String {
        switch provider {
        case .distill: return "claude/claude-haiku-5-5"
        case .claude: return "haiku"
        case .codex: return "gpt-5.4-mini"
        case .grok: return "grok-4.7-build-fast"
        }
    }

    public static func route(for request: AgentRunRequest) -> TitioVoiceRoute? {
        let configured = request.providerBinary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let binary = configured.isEmpty
            ? (ProcessLocator.resolve(request.provider.rawValue) ?? "")
            : configured
        guard !binary.isEmpty else { return nil }
        return TitioVoiceRoute(
            provider: request.provider,
            binaryPath: binary,
            model: cheapModel(for: request.provider),
            environment: request.environment,
            runAsUser: request.runAsUser
        )
    }

    /// Nil only when the model call produced nothing and no deterministic
    /// fallback exists. Any failure keeps the event-count sentence instead.
    public func summarize(
        route: TitioVoiceRoute?,
        prompt: String,
        fallback: String?,
        now: Date = Date()
    ) async -> AgentProgressSummaryResult? {
        if let route {
            do {
                let raw = try await writer.summarize(route: route, prompt: prompt, timeout: Self.timeout)
                if let text = Self.sanitize(raw) {
                    return AgentProgressSummaryResult(text: text, generatedAt: now, source: .model)
                }
            } catch {
                // The deterministic sentence is honest; never surface the CLI error.
            }
        }
        guard let fallback = Self.sanitize(fallback) else { return nil }
        return AgentProgressSummaryResult(text: fallback, generatedAt: now, source: .events)
    }

    static func sanitize(_ raw: String?) -> String? {
        guard let text = raw.flatMap(TitioVoiceOutput.sanitize)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty else { return nil }
        guard text.count > maxTextCharacters else { return text }
        return String(text.prefix(maxTextCharacters - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    public static func payloadJSON(_ result: AgentProgressSummaryResult) -> String {
        let object: [String: Any] = [
            "progress_summary": [
                "text": result.text,
                "generated_at": ISO8601DateFormatter().string(from: result.generatedAt),
                "source": result.source.rawValue,
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return #"{"progress_summary":{"source":"events","text":""}}"#
        }
        return json
    }
}

/// Condenses run events for the cheap model without ids, JSON or file contents.
public enum ProgressSummaryPromptBuilder {
    public static let maxEvents = 40
    public static let maxBytes = 6 * 1_024

    public static func build(
        items: [AssistantItem],
        lastUserMessage: String,
        activeSubagents: [String]
    ) -> String {
        let language = languageName(in: lastUserMessage)
        let window = Array(items.suffix(maxEvents))
        var lines = window.compactMap(condense(_:))
        if let latestProse = items.last(where: {
            $0.type == .assistantMessage && !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }), !window.contains(where: { $0.id == latestProse.id }) {
            lines.insert("Earlier the agent said: " + sanitize(latestProse.body, max: 400), at: 0)
        }
        let header = """
        You write a progress update for a person waiting on a coding agent.
        Reply with 1-2 plain sentences in \(language): what the agent did and what it is doing now.
        Never mention tool names, ids, JSON, file paths, commands or markdown.

        The user's latest message:
        \(sanitize(lastUserMessage, max: 500))

        Recent work (oldest first):
        """
        var footer = ""
        if !activeSubagents.isEmpty {
            footer += "\n\nActive subagents:\n" + activeSubagents.prefix(10)
                .map { "- " + sanitize($0, max: 240) }
                .joined(separator: "\n")
        }
        footer += "\n\nWrite only the update sentence or sentences."
        func prompt() -> String {
            header + "\n" + lines.map { "- " + $0 }.joined(separator: "\n") + footer
        }
        var text = prompt()
        // Drop the oldest lines first; the newest work is what the summary must name.
        while text.utf8.count > maxBytes, !lines.isEmpty {
            lines.removeFirst()
            text = prompt()
        }
        return utf8Clip(text, maxBytes: maxBytes)
    }

    static func condense(_ item: AssistantItem) -> String? {
        let status: String? = {
            switch item.state {
            case .streaming: return "running"
            case .failed: return "failed"
            case .cancelled: return "cancelled"
            case .completed: return nil
            }
        }()
        let description: String
        switch item.type {
        case .assistantMessage:
            description = sanitize(item.body, max: 400)
        case .commandExecution:
            description = "Ran command: " + sanitize(item.summary ?? "command", max: 240)
        case .fileChange:
            description = "Edited a file" + (item.summary.map { ": " + sanitize($0, max: 160) } ?? "")
        case .tool, .mcpToolCall, .dynamicToolCall, .collabToolCall:
            description = "Used a tool" + (item.summary.map { ": " + sanitize($0, max: 160) } ?? "")
        case .webSearch:
            description = "Searched the web" + (item.summary.map { ": " + sanitize($0, max: 160) } ?? "")
        case .error:
            description = "Hit an error: " + sanitize(item.summary ?? item.body, max: 200)
        case .reasoning:
            return nil
        default:
            description = item.summary.map { sanitize($0, max: 200) } ?? "Did more work"
        }
        guard !description.isEmpty else { return nil }
        return status.map { "\(description) (\($0))" } ?? description
    }

    /// JSON objects/arrays, UUIDs and id assignments never reach the cheap model.
    static func sanitize(_ raw: String, max: Int) -> String {
        var text = raw.replacingOccurrences(of: "\r", with: " ")
        for _ in 0..<3 {
            text = text.replacingOccurrences(
                of: #"\{[^{}]*\}"#, with: " ", options: .regularExpression
            )
            text = text.replacingOccurrences(
                of: #"\[[^\[\]]*\]"#, with: " ", options: .regularExpression
            )
        }
        text = text.replacingOccurrences(
            of: #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#,
            with: " ", options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"(?i)\b(?:id|ids|run_id|thread_id|item_id|session_id)\s*[:=]\s*\S+"#,
            with: " ", options: .regularExpression
        )
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > max else { return text }
        return String(text.prefix(max - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func languageName(in text: String) -> String {
        let language = TitioNoticeCopy.detectedLanguage(text)
            ?? TitioNoticeCopy.language(forPreferences: Locale.preferredLanguages)
        return Locale(identifier: "en_US").localizedString(forLanguageCode: language.rawValue) ?? "English"
    }

    static func utf8Clip(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var result = ""
        var bytes = 0
        for character in text {
            let size = String(character).utf8.count
            if bytes + size > maxBytes { break }
            result.append(character)
            bytes += size
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Per-run event window and rate-limit state. The coordinator feeds every
/// AssistantEvent; only this type's lock is taken for summary work.
final class AgentProgressRunState: @unchecked Sendable {
    public struct Snapshot: Sendable {
        let request: AgentRunRequest
        let runStartedAt: Date
        let items: [AssistantItem]
        let lastProseAt: Date?
        let activeSubagents: [String]
    }

    private static let maxItems = 60
    private let request: AgentRunRequest
    private let runStartedAt: Date
    private let lock = NSLock()
    private var items: [AssistantItem] = []
    private var activeSubagents: [String: String] = [:]
    private var lastProseAt: Date?
    private var lastSummaryAt: Date?
    private var summaryCount = 0
    private var inFlight = false

    init(request: AgentRunRequest, runStartedAt: Date) {
        self.request = request
        self.runStartedAt = runStartedAt
    }

    func record(_ event: AssistantEvent, now: Date) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case .itemStarted(let item):
            upsert(item, now: now)
        case .itemDelta(let itemId, let bodyAppend, let outputAppend, let summary):
            guard let index = items.firstIndex(where: { $0.id == itemId }) else { return }
            var item = items[index]
            if let bodyAppend {
                item.body = String((item.body + bodyAppend).prefix(1_200))
            }
            _ = outputAppend
            if let summary { item.summary = summary }
            items[index] = item
            markProseActivity(item, now: now)
        case .itemState(let itemId, let state):
            update(itemId) { item in
                item.state = state
                if state != .streaming { item.finishedAtMs = ms(now) }
            }
            if let item = items.first(where: { $0.id == itemId }) { markProseActivity(item, now: now) }
        case .itemCompleted(let itemId, let state):
            update(itemId) { item in
                item.state = state
                item.finishedAtMs = ms(now)
            }
            if let item = items.first(where: { $0.id == itemId }) { markProseActivity(item, now: now) }
        case .itemProgress(let itemId, let progress):
            update(itemId) { $0.progress = progress }
        case .providerRuntime(let runtime):
            recordSubagent(runtime)
        case .contextCompaction(let summary):
            appendSynthetic(type: .contextCompaction, summary: summary ?? "Compacted the conversation", now: now)
        case .error(let message, _):
            appendSynthetic(type: .error, summary: message, now: now)
        default:
            break
        }
    }

    func beginSummary(now: Date, policy: ProgressSummaryPolicy, enabled: Bool) -> Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        // A stalled streaming reply is still the agent talking: no paid model call.
        guard !inFlight, !latestProseIsStreaming,
              policy.allows(
                enabled: enabled,
                now: now,
                lastProseAt: lastProseAt,
                runStartedAt: runStartedAt,
                lastSummaryAt: lastSummaryAt,
                summaryCount: summaryCount
              ) else { return nil }
        inFlight = true
        summaryCount += 1
        lastSummaryAt = now
        var snapshotItems = items
        if let lastProseAt,
           let index = snapshotItems.lastIndex(where: {
               $0.type == .assistantMessage && !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
           }) {
            // Keep the deterministic sentence's quiet window aligned with the
            // last real prose delta, not just when that item started.
            snapshotItems[index].finishedAtMs = ms(lastProseAt)
        }
        return Snapshot(
            request: request,
            runStartedAt: runStartedAt,
            items: snapshotItems,
            lastProseAt: lastProseAt,
            activeSubagents: Array(activeSubagents.values).sorted()
        )
    }

    func endSummary() {
        lock.lock()
        inFlight = false
        lock.unlock()
    }

    private func upsert(_ item: AssistantItem, now: Date) {
        var copy = item
        copy.body = String(item.body.prefix(1_200))
        copy.output = nil
        copy.resourcePath = nil
        copy.summary = item.summary.map { String($0.prefix(300)) }
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = copy
        } else {
            items.append(copy)
            if items.count > Self.maxItems { items.removeFirst(items.count - Self.maxItems) }
        }
        markProseActivity(copy, now: now)
    }

    private func update(_ itemId: String, _ mutate: (inout AssistantItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == itemId }) else { return }
        mutate(&items[index])
    }

    /// Caller holds `lock`.
    private var latestProseIsStreaming: Bool {
        items.last(where: {
            $0.type == .assistantMessage && !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })?.state == .streaming
    }

    private func markProseActivity(_ item: AssistantItem, now: Date) {
        guard item.type == .assistantMessage,
              !item.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        lastProseAt = now
    }

    private func appendSynthetic(type: AssistantItemType, summary: String, now: Date) {
        let item = AssistantItem(
            id: "summary-\(items.count)-\(ms(now))",
            turnId: "summary",
            type: type,
            state: .completed,
            summary: String(summary.prefix(300)),
            startedAtMs: ms(now),
            finishedAtMs: ms(now)
        )
        items.append(item)
        if items.count > Self.maxItems { items.removeFirst(items.count - Self.maxItems) }
    }

    private func recordSubagent(_ runtime: ProviderRuntimeEvent) {
        guard runtime.provider == .distill,
              let data = runtime.payloadJSON.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let update = payload["update"] as? [String: Any] ?? payload
        let kind = update["sessionUpdate"] as? String ?? runtime.method
        guard kind.hasPrefix("subagent_"),
              let id = (update["subagent_id"] as? String) ?? (update["child_session_id"] as? String) else { return }
        if kind == "subagent_finished" {
            activeSubagents.removeValue(forKey: id)
            return
        }
        if let description = (update["description"] as? String) ?? (update["subagent_type"] as? String),
           !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            activeSubagents[id] = String(description.prefix(200))
        } else if activeSubagents[id] == nil {
            activeSubagents[id] = "subagent"
        }
    }

    private func ms(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1_000)
    }
}
