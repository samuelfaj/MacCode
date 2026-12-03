import CoreModel
import Foundation

/// Validated `host.scheduled_task.schedule_once` params: what to run and the
/// single instant it runs at.
public struct HostScheduleOnceRequest: Sendable, Equatable {
    public static let minimumDelay: TimeInterval = 60
    static let titleLimit = 80

    public let prompt: String
    public let title: String
    public let runAt: Date
    /// Agent App callers may name another workspace; nil keeps the thread's.
    public let workspace: String?

    public init(prompt: String, title: String, runAt: Date, workspace: String?) {
        self.prompt = prompt
        self.title = title
        self.runAt = runAt
        self.workspace = workspace
    }

    public init(params: [String: JSONValue], now: Date) throws {
        let prompt = params["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !prompt.isEmpty else {
            throw JSONRPCError(code: -32602, message: "Pass the instruction to run later in prompt.")
        }
        let delay = params["delay_seconds"]
        let runAtText = params["run_at"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (delay == nil) != (runAtText == nil) else {
            throw JSONRPCError(code: -32602, message: "Pass exactly one of delay_seconds or run_at.")
        }
        let runAt: Date
        if let delay {
            guard case .number(let seconds) = delay, seconds.isFinite else {
                throw JSONRPCError(code: -32602, message: "delay_seconds must be a number of seconds.")
            }
            runAt = now.addingTimeInterval(seconds)
        } else {
            guard let text = runAtText, let parsed = Self.parseInstant(text) else {
                throw JSONRPCError(code: -32602, message: "run_at must be an ISO 8601 date and time with a time zone, for example 2026-12-03T15:30:00-03:00.")
            }
            runAt = parsed
        }
        let ahead = runAt.timeIntervalSince(now)
        guard ahead >= Self.minimumDelay - 1 else {
            throw JSONRPCError(code: -32602, message: "A one-time task must run at least 1 minute from now.")
        }
        guard ahead <= RemoteCodeHostCatalog.scheduleOnceMaxDelay else {
            throw JSONRPCError(code: -32602, message: "A one-time task can run at most 366 days from now.")
        }
        let requestedTitle = params["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let workspace = params["workspace"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            prompt: prompt,
            title: Self.title(requested: requestedTitle, prompt: prompt),
            runAt: ScheduledTaskOccurrenceCalculator.canonicalInstant(runAt),
            workspace: workspace?.isEmpty == false ? workspace : nil
        )
    }

    static func title(requested: String, prompt: String) -> String {
        let source = requested.isEmpty
            ? (prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt)
            : requested
        guard source.count > titleLimit else { return source }
        return String(source.prefix(titleLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func parseInstant(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }
}
