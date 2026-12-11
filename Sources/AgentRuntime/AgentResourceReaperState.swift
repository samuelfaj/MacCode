import CoreModel
import Foundation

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
    private var endedThreads: [AgentThreadID: AgentResourceThreadEnd] = [:]
    /// Failed cleanups are retried after this deadline instead of consuming the
    /// thread's only pass.
    private var retryAt: [AgentThreadID: Date] = [:]
    private var retries: [AgentThreadID: Int] = [:]
    public static let retryDelay: TimeInterval = 60
    public static let maxRetries = 10

    public init() {}

    public var endedThreadCount: Int { endedThreads.count }

    /// A new run on the thread owns its processes again.
    public func noteRunStarted(threadId: AgentThreadID) {
        endedThreads.removeValue(forKey: threadId)
        retryAt.removeValue(forKey: threadId)
        retries.removeValue(forKey: threadId)
    }

    public func noteRunEnded(threadId: AgentThreadID, finalMessage: String?, immediate: Bool) {
        endedThreads[threadId] = AgentResourceThreadEnd(
            endedAt: Date(),
            awaiting: AgentResourceThreadEnd.isAwaiting(finalMessage: finalMessage),
            immediate: immediate
        )
    }

    /// Archive/delete: stop the thread's processes without waiting for a grace.
    public func noteThreadRemoved(threadId: AgentThreadID) {
        endedThreads[threadId] = AgentResourceThreadEnd(endedAt: .distantPast, awaiting: false, immediate: true)
    }

    public func dueThreadIDs(now: Date, onBattery: Bool) -> [AgentThreadID] {
        endedThreads.compactMap { threadId, end in
            if let retry = retryAt[threadId], now < retry { return nil }
            return AgentResourceDeadline.isDue(end, now: now, onBattery: onBattery) ? threadId : nil
        }
    }

    public func endedAtByThread() -> [String: Date] {
        Dictionary(
            endedThreads.map { ($0.key.value.uuidString.lowercased(), $0.value.endedAt) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    public func graceByThread(onBattery: Bool) -> [String: TimeInterval] {
        Dictionary(
            endedThreads.map {
                ($0.key.value.uuidString.lowercased(), AgentResourceDeadline.grace($0.value, onBattery: onBattery))
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// A processed pass consumes its due entries even when no process matched,
    /// so an empty thread does not force a snapshot every timer tick.
    public func consumeReaped(_ threadIds: [String]) {
        completeReap(threadIds, succeeded: true)
    }

    /// A cleanup that failed (stop failed, daemon unreachable or survivors)
    /// keeps its entry and retries after 60 s; after 10 failures it is dropped.
    public func completeReap(_ threadIds: [String], succeeded: Bool, now: Date = Date()) {
        let ids = Set(threadIds.map { $0.lowercased() })
        for threadId in endedThreads.keys where ids.contains(threadId.value.uuidString.lowercased()) {
            guard !succeeded else {
                endedThreads.removeValue(forKey: threadId)
                retryAt.removeValue(forKey: threadId)
                retries.removeValue(forKey: threadId)
                continue
            }
            let attempt = (retries[threadId] ?? 0) + 1
            if attempt >= Self.maxRetries {
                endedThreads.removeValue(forKey: threadId)
                retryAt.removeValue(forKey: threadId)
                retries.removeValue(forKey: threadId)
            } else {
                retries[threadId] = attempt
                retryAt[threadId] = now.addingTimeInterval(Self.retryDelay)
            }
        }
    }
}
