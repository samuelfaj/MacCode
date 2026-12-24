import CoreModel
import Foundation
import os

private let reaperStateLog = Logger(subsystem: "io.remotecode.agent", category: "resource-reaper")

/// One thread's run-terminal record: when it ended, whether the agent declared
/// it still waits on background work (`[[RC_AWAITING]]`), and whether the run
/// was non-interactive (peer consult or scheduled task) and must end at once.
public struct AgentResourceThreadEnd: Sendable, Equatable {
    public let endedAt: Date
    public let awaiting: Bool
    public let immediate: Bool

    public init(endedAt: Date, awaiting: Bool, immediate: Bool) {
        self.endedAt = endedAt
        self.awaiting = awaiting
        self.immediate = immediate
    }

    /// True when the marker the agent writes to hold its processes survives:
    /// the final message starts with `[[RC_AWAITING]]` on its first line.
    public static func isAwaiting(finalMessage: String?) -> Bool {
        guard let text = finalMessage else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(BackgroundAwaitContinuation.awaitingMarker)
    }
}

/// Pure deadline arithmetic, kept free of the actor so tests can pin it.
public enum AgentResourceDeadline {
    public static func grace(_ end: AgentResourceThreadEnd, onBattery: Bool) -> TimeInterval {
        AgentResourceReaper.grace(onBattery: onBattery, awaiting: end.awaiting, immediate: end.immediate)
    }

    public static func isDue(_ end: AgentResourceThreadEnd, now: Date, onBattery: Bool) -> Bool {
        now >= end.endedAt.addingTimeInterval(grace(end, onBattery: onBattery))
    }
}

/// Thread deadline bookkeeping the app feeds from run lifecycle callbacks.
/// Snapshotting and signalling stay in `AgentResourceReaper`; this only says
/// which threads are due.
@MainActor
public final class AgentResourceReaperState {
    private struct Entry {
        var end: AgentResourceThreadEnd
        var generation: Int
    }

    private var endedThreads: [AgentThreadID: Entry] = [:]
    /// Failed cleanups are retried with capped exponential backoff; they are
    /// never dropped while the process tree may still be alive.
    private var retryAt: [AgentThreadID: Date] = [:]
    private var retries: [AgentThreadID: Int] = [:]
    private var lastGeneration = 0
    public static let retryDelay: TimeInterval = 60
    public static let maxRetryDelay: TimeInterval = 30 * 60

    public init() {}

    public var endedThreadCount: Int { endedThreads.count }

    /// A new run on the thread owns its processes again.
    public func noteRunStarted(threadId: AgentThreadID) {
        endedThreads.removeValue(forKey: threadId)
        retryAt.removeValue(forKey: threadId)
        retries.removeValue(forKey: threadId)
    }

    public func noteRunEnded(threadId: AgentThreadID, finalMessage: String?, immediate: Bool) {
        lastGeneration += 1
        endedThreads[threadId] = Entry(
            end: AgentResourceThreadEnd(
                endedAt: Date(),
                awaiting: AgentResourceThreadEnd.isAwaiting(finalMessage: finalMessage),
                immediate: immediate
            ),
            generation: lastGeneration
        )
    }

    /// Agents that the thread's last run left behind still work and need their commands: its grace runs from the
    /// last look that found them at work, also when it had run out or a pass had been here before. It is the grace
    /// of a run that waits: whether a turn that the provider began by itself said so at its end is not known here.
    public func noteAgentsAtWork(threadId: AgentThreadID, at now: Date) {
        lastGeneration += 1
        endedThreads[threadId] = Entry(
            end: AgentResourceThreadEnd(endedAt: now, awaiting: true, immediate: false),
            generation: lastGeneration
        )
    }

    /// Archive/delete: stop the thread's processes without waiting for a grace.
    public func noteThreadRemoved(threadId: AgentThreadID) {
        lastGeneration += 1
        retryAt.removeValue(forKey: threadId)
        endedThreads[threadId] = Entry(
            end: AgentResourceThreadEnd(endedAt: .distantPast, awaiting: false, immediate: true),
            generation: lastGeneration
        )
    }

    public func dueThreadIDs(now: Date, onBattery: Bool) -> [AgentThreadID] {
        dueEntries(now: now, onBattery: onBattery).map(\.threadId)
    }

    /// A dispatched pass carries its generation so a completion cannot clear a
    /// newer turn's deadline.
    public func dueEntries(now: Date, onBattery: Bool) -> [(threadId: AgentThreadID, generation: Int)] {
        endedThreads.compactMap { threadId, entry in
            if let retry = retryAt[threadId], now < retry { return nil }
            return AgentResourceDeadline.isDue(entry.end, now: now, onBattery: onBattery)
                ? (threadId, entry.generation)
                : nil
        }
    }

    public func endedAtByThread() -> [String: Date] {
        Dictionary(
            endedThreads.map { ($0.key.value.uuidString.lowercased(), $0.value.end.endedAt) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    public func graceByThread(onBattery: Bool) -> [String: TimeInterval] {
        Dictionary(
            endedThreads.map {
                ($0.key.value.uuidString.lowercased(), AgentResourceDeadline.grace($0.value.end, onBattery: onBattery))
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// A processed pass consumes its due entries even when no process matched,
    /// so an empty thread does not force a snapshot every timer tick.
    public func consumeReaped(_ threadIds: [String]) {
        completeReap(threadIds, succeeded: true)
    }

    /// Clears only the generation that was dispatched. A failed cleanup keeps
    /// its entry and retries with 60 s doubling up to 30 min; it is never
    /// dropped while the resources may still exist.
    public func completeReap(
        _ threadIds: [String],
        generations: [String: Int] = [:],
        succeeded: Bool,
        cause: String? = nil,
        now: Date = Date()
    ) {
        let ids = Set(threadIds.map { $0.lowercased() })
        for (threadId, entry) in endedThreads {
            let key = threadId.value.uuidString.lowercased()
            guard ids.contains(key) else { continue }
            if let generation = generations[key], generation != entry.generation { continue }
            guard !succeeded else {
                endedThreads.removeValue(forKey: threadId)
                retryAt.removeValue(forKey: threadId)
                retries.removeValue(forKey: threadId)
                continue
            }
            let attempt = (retries[threadId] ?? 0) + 1
            retries[threadId] = attempt
            let delay = min(Self.retryDelay * pow(2, Double(attempt - 1)), Self.maxRetryDelay)
            retryAt[threadId] = now.addingTimeInterval(delay)
            reaperStateLog.error("resource.cleanup.retry thread=\(key, privacy: .public) attempt=\(attempt, privacy: .public) delay=\(delay, privacy: .public) cause=\(cause ?? "unknown", privacy: .public)")
        }
    }
}
