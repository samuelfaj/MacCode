import Foundation
import CoreModel
import Persistence
import AgentRuntime

/// Coalesces multi-surface Agent App work for one workspace.
///
/// Without this, N open Agent tabs each subscribe to EventBus and each call
/// `reloadThreads()` / `reloadQueuedMessages()` / subagent poll on their own.
/// One create/delete therefore became N SQLite cap transactions and N queue reads.
///
/// Contract:
/// - At most one cap+list per workspace per debounce window.
/// - At most one queue reload apply pass per workspace per debounce window.
/// - One shared subagent activity poll round runs across all workspaces.
/// - Cap/list run off the MainActor; apply stays on MainActor.
@MainActor
public final class AgentWorkspaceRailReloadCoordinator {
    public static let shared = AgentWorkspaceRailReloadCoordinator()

    public struct RailSnapshot: Sendable {
        public let workspaceID: WorkspaceID
        public let threads: [AgentThread]
        public let prunedThreadIDs: [AgentThreadID]
        public let errorDescription: String?

        public init(
            workspaceID: WorkspaceID,
            threads: [AgentThread],
            prunedThreadIDs: [AgentThreadID],
            errorDescription: String? = nil
        ) {
            self.workspaceID = workspaceID
            self.threads = threads
            self.prunedThreadIDs = prunedThreadIDs
            self.errorDescription = errorDescription
        }
    }

    private struct WeakBox {
        weak var viewModel: AgentAppViewModel?
    }

    private var members: [WorkspaceID: [ObjectIdentifier: WeakBox]] = [:]
    private var railDebounceTasks: [WorkspaceID: Task<Void, Never>] = [:]
    private var queueDebounceTasks: [WorkspaceID: Task<Void, Never>] = [:]
    private var subagentActivityRefreshTasks: [WorkspaceID: Task<Void, Never>] = [:]
    private var subagentActivityRefreshGenerations: [WorkspaceID: UInt64] = [:]
    private var subagentPollTask: Task<Void, Never>?
    /// Bumped by every local thread create/delete; a rail load that started at an
    /// older value is stale and must not be applied.
    private var localThreadMutationGenerations: [WorkspaceID: UInt64] = [:]
    /// Debounce window for EventBus fan-out storms.
    public var debounceNanoseconds: UInt64 = 50_000_000
    /// Shared subagent badge poll interval (was 2s per open surface).
    public var subagentPollNanoseconds: UInt64 = 2_000_000_000

    #if DEBUG
    private var subagentPollHasMembersForTesting: (() -> Bool)?
    private var subagentPollSleepForTesting: ((UInt64) async throws -> Void)?
    private var subagentPollRoundForTesting: (() async -> Void)?
    private var railSnapshotLoadForTesting: ((AgentAppViewModel) async -> RailSnapshot)?
    private var subagentActivityRefreshSleepForTesting: ((UInt64) async throws -> Void)?
    private var subagentActivityRefreshRoundForTesting: ((Set<AgentThreadID>) async -> Void)?
    private var subagentActivityRefreshApplyForTesting: ((Set<AgentThreadID>) -> Void)?
    private var subagentActivityRefreshSelectedThreadIDsForTesting: (() -> Set<AgentThreadID>)?
    var subagentPollIsRunningForTesting: Bool { subagentPollTask != nil }
    #endif

    private init() {}

    #if DEBUG
    init(
        subagentPollNanoseconds: UInt64,
        hasMembers: (() -> Bool)?,
        sleep: @escaping (UInt64) async throws -> Void,
        pollRound: @escaping () async -> Void,
        railSnapshotLoad: ((AgentAppViewModel) async -> RailSnapshot)? = nil,
        subagentActivityRefreshSleep: ((UInt64) async throws -> Void)? = nil,
        subagentActivityRefreshRound: ((Set<AgentThreadID>) async -> Void)? = nil,
        subagentActivityRefreshApply: ((Set<AgentThreadID>) -> Void)? = nil,
        subagentActivityRefreshSelectedThreadIDs: (() -> Set<AgentThreadID>)? = nil
    ) {
        self.subagentPollNanoseconds = subagentPollNanoseconds
        subagentPollHasMembersForTesting = hasMembers
        subagentPollSleepForTesting = sleep
        subagentPollRoundForTesting = pollRound
        railSnapshotLoadForTesting = railSnapshotLoad
        subagentActivityRefreshSleepForTesting = subagentActivityRefreshSleep
        subagentActivityRefreshRoundForTesting = subagentActivityRefreshRound
        subagentActivityRefreshApplyForTesting = subagentActivityRefreshApply
        subagentActivityRefreshSelectedThreadIDsForTesting = subagentActivityRefreshSelectedThreadIDs
    }

    func reconcileSubagentPollForTesting() {
        guard hasSubagentPollMembers else { return }
        ensureSubagentPoll()
    }

    func cancelSubagentPollForTesting() {
        let task = subagentPollTask
        task?.cancel()
    }
    #endif

    public func register(_ viewModel: AgentAppViewModel) {
        let key = ObjectIdentifier(viewModel)
        var bucket = members[viewModel.workspaceID] ?? [:]
        bucket[key] = WeakBox(viewModel: viewModel)
        members[viewModel.workspaceID] = bucket
        viewModel.subagentPollCoordinator = self
        ensureSubagentPoll()
    }

    /// Re-arms the shared badge poll. The loop exits once no selected thread is
    /// running or showing live subagents, so every path that can make one live
    /// (run status, selection, rail reload, a live snapshot) calls this.
    /// Idempotent: a running loop is kept, never cancelled or duplicated.
    public func subagentPollTargetMayBeLive() {
        ensureSubagentPoll()
    }

    public func unregister(_ viewModel: AgentAppViewModel) {
        let key = ObjectIdentifier(viewModel)
        let workspaceID = viewModel.workspaceID
        guard var bucket = members[workspaceID] else { return }
        bucket.removeValue(forKey: key)
        if viewModel.subagentPollCoordinator === self {
            viewModel.subagentPollCoordinator = nil
        }
        if bucket.isEmpty {
            members.removeValue(forKey: workspaceID)
            railDebounceTasks[workspaceID]?.cancel()
            railDebounceTasks.removeValue(forKey: workspaceID)
            queueDebounceTasks[workspaceID]?.cancel()
            queueDebounceTasks.removeValue(forKey: workspaceID)
        } else {
            members[workspaceID] = bucket
        }
        // The shared loop observes no live target before its next round and
        // exits itself. Do not cancel here: a detached receipt read cannot be
        // cancelled safely, and a replacement loop could overlap it.
    }

    /// EventBus / external path: coalesce N surface notifications into one rail load.
    public func requestCoalescedReload(workspaceID: WorkspaceID) {
        // Lifecycle events (including LaunchAgent-owned runs) arrive here.
        ensureSubagentPoll()
        railDebounceTasks[workspaceID]?.cancel()
        railDebounceTasks[workspaceID] = Task { @MainActor [weak self] in
            let delay = self?.debounceNanoseconds ?? 50_000_000
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await self?.flushRail(workspaceID)
        }
    }

    /// Call after a local create, delete or restore commits, before its reload request.
    public func noteLocalThreadMutation(workspaceID: WorkspaceID) {
        localThreadMutationGenerations[workspaceID, default: 0] &+= 1
    }

    /// For callers that apply a rail snapshot directly (no coalesced reload follows):
    /// repeats `load` until no local mutation committed while it ran.
    public func freshRailSnapshot(
        workspaceID: WorkspaceID,
        load: () async -> RailSnapshot
    ) async -> RailSnapshot {
        while true {
            let generation = localThreadMutationGenerations[workspaceID, default: 0]
            let snapshot = await load()
            if generation == localThreadMutationGenerations[workspaceID, default: 0] {
                return snapshot
            }
        }
    }

    /// Coalesce queue reloads so N tabs do not each hit SQLite on the same event.
    public func requestCoalescedQueueReload(workspaceID: WorkspaceID) {
        queueDebounceTasks[workspaceID]?.cancel()
        queueDebounceTasks[workspaceID] = Task { @MainActor [weak self] in
            let delay = self?.debounceNanoseconds ?? 50_000_000
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            self?.flushQueue(workspaceID)
        }
    }

    /// Coalesce status-driven receipt refreshes across every surface in a
    /// workspace. The receipt read is off-main and the generation check keeps a
    /// slow, cancelled read from overwriting a newer lifecycle result.
    public func requestCoalescedSubagentActivityRefresh(
        workspaceID: WorkspaceID
    ) {
        // Every run status event (including `.running`) arrives here.
        ensureSubagentPoll()
        let generation = (subagentActivityRefreshGenerations[workspaceID] ?? 0) &+ 1
        subagentActivityRefreshGenerations[workspaceID] = generation
        subagentActivityRefreshTasks[workspaceID]?.cancel()
        subagentActivityRefreshTasks[workspaceID] = Task { @MainActor [weak self] in
            let delay = self?.debounceNanoseconds ?? 50_000_000
            #if DEBUG
            if let sleep = self?.subagentActivityRefreshSleepForTesting {
                try? await sleep(delay)
            } else {
                try? await Task.sleep(nanoseconds: delay)
            }
            #else
            try? await Task.sleep(nanoseconds: delay)
            #endif
            guard !Task.isCancelled else { return }
            await self?.flushSubagentActivityRefresh(
                workspaceID: workspaceID,
                generation: generation
            )
        }
    }

    private func ensureSubagentPoll() {
        guard subagentPollTask == nil else { return }
        // One loop owns every workspace round. The receipt reads themselves run
        // off-main, but they must not overlap: all workspaces share one receipt
        // store and its cross-process mutex. Starting one repeating task per
        // workspace caused concurrent full scans every two seconds.
        subagentPollTask = Task { @MainActor [weak self] in
            defer { self?.subagentPollTask = nil }
            while !Task.isCancelled {
                let interval = self?.subagentPollNanoseconds ?? 2_000_000_000
                #if DEBUG
                if let sleep = self?.subagentPollSleepForTesting {
                    try? await sleep(interval)
                } else {
                    try? await Task.sleep(nanoseconds: interval)
                }
                #else
                try? await Task.sleep(nanoseconds: interval)
                #endif
                guard !Task.isCancelled else { return }
                guard let self else { return }
                guard self.hasSubagentPollMembers else { return }
                await self.runSubagentPollRound()
                guard self.hasSubagentPollMembers else { return }
            }
        }
    }

    /// True only while a round would do work: some surface's selected thread
    /// is starting/running or shows live subagents. Idle or hidden Agent tabs
    /// used to keep this 2s MainActor wake alive for the app's lifetime.
    private var hasSubagentPollMembers: Bool {
        #if DEBUG
        if let hasMembers = subagentPollHasMembersForTesting {
            return hasMembers()
        }
        #endif
        for bucket in members.values {
            for box in bucket.values {
                if let viewModel = box.viewModel,
                   !viewModel.isDisposedForReloadCoordination,
                   Self.isSubagentPollTarget(viewModel) {
                    return true
                }
            }
        }
        return false
    }

    /// Completed idle threads are refreshed by lifecycle events instead.
    private static func isSubagentPollTarget(_ viewModel: AgentAppViewModel) -> Bool {
        guard viewModel.selectedThreadId != nil else { return false }
        return viewModel.selectedThreadRunIsStartingOrRunning || viewModel.subagentActivity.isLive
    }

    private func runSubagentPollRound() async {
        #if DEBUG
        if let pollRound = subagentPollRoundForTesting {
            await pollRound()
            return
        }
        #endif
        let workspaceIDs = Array(members.keys)
        await flushSubagents(workspaceIDs)
    }

    private func flushRail(_ workspaceID: WorkspaceID) async {
        let live = liveViewModels(for: workspaceID)
        guard let lead = live.first else { return }
        let generation = localThreadMutationGenerations[workspaceID, default: 0]
        #if DEBUG
        let snapshot: RailSnapshot
        if let railSnapshotLoadForTesting {
            snapshot = await railSnapshotLoadForTesting(lead)
        } else {
            snapshot = await lead.loadRailSnapshotOffMainActor()
        }
        #else
        let snapshot = await lead.loadRailSnapshotOffMainActor()
        #endif
        // A create or delete committed while this load ran: applying the list
        // would drop the new row or bring back the deleted one. Reload instead.
        guard generation == localThreadMutationGenerations[workspaceID, default: 0] else {
            requestCoalescedReload(workspaceID: workspaceID)
            return
        }
        for viewModel in live {
            viewModel.applyRailSnapshot(snapshot)
        }
    }

    private func flushQueue(_ workspaceID: WorkspaceID) {
        for viewModel in liveViewModels(for: workspaceID) {
            viewModel.reloadQueuedMessages()
        }
    }

    private func flushSubagents(_ workspaceIDs: [WorkspaceID]) async {
        // One receipt-store scan serves the complete app round. Surfaces with no
        // selected thread stay empty without adding work.
        let targets: [(viewModel: AgentAppViewModel, threadId: AgentThreadID)] = workspaceIDs.flatMap { workspaceID in
            liveViewModels(for: workspaceID).compactMap { viewModel in
                guard let threadId = viewModel.selectedThreadId,
                      Self.isSubagentPollTarget(viewModel) else { return nil }
                return (viewModel, threadId)
            }
        }
        guard let lead = targets.first else { return }
        let threadIDs = Array(Set(targets.map(\.threadId)))
        let snapshots = await lead.viewModel.loadSubagentActivitySnapshotsOffMainActor(for: threadIDs)
        for target in targets {
            target.viewModel.applySubagentActivity(
                snapshots[target.threadId] ?? .empty,
                loadedFor: target.threadId
            )
        }
    }

    private func flushSubagentActivityRefresh(
        workspaceID: WorkspaceID,
        generation: UInt64
    ) async {
        guard subagentActivityRefreshGenerations[workspaceID] == generation else { return }
        // Event thread IDs only trigger the coalesced read. A child lifecycle
        // event must still refresh a surface currently showing its parent.
        let live = liveViewModels(for: workspaceID)
        #if DEBUG
        if let refreshRound = subagentActivityRefreshRoundForTesting,
           let selectedThreadIDs = subagentActivityRefreshSelectedThreadIDsForTesting?() {
            await refreshRound(selectedThreadIDs)
            guard subagentActivityRefreshGenerations[workspaceID] == generation else { return }
            subagentActivityRefreshApplyForTesting?(selectedThreadIDs)
            clearSubagentActivityRefreshIfCurrent(workspaceID: workspaceID, generation: generation)
            return
        }
        #endif
        let targets: [(viewModel: AgentAppViewModel, threadId: AgentThreadID)] = live
            .compactMap { viewModel in
                guard let threadId = viewModel.selectedThreadId else { return nil }
                return (viewModel, threadId)
            }
        guard let lead = targets.first else {
            clearSubagentActivityRefreshIfCurrent(workspaceID: workspaceID, generation: generation)
            return
        }
        let targetThreadIDs = Set(targets.map(\.threadId))
        let snapshots = await lead.viewModel.loadSubagentActivitySnapshotsOffMainActor(
            for: Array(targetThreadIDs),
            persistLifecycleReconciliation: true
        )
        guard subagentActivityRefreshGenerations[workspaceID] == generation else { return }
        for target in targets {
            target.viewModel.applySubagentActivity(
                snapshots[target.threadId] ?? .empty,
                loadedFor: target.threadId
            )
        }
        clearSubagentActivityRefreshIfCurrent(workspaceID: workspaceID, generation: generation)
    }

    private func clearSubagentActivityRefreshIfCurrent(
        workspaceID: WorkspaceID,
        generation: UInt64
    ) {
        guard subagentActivityRefreshGenerations[workspaceID] == generation else { return }
        subagentActivityRefreshTasks.removeValue(forKey: workspaceID)
    }

    private func liveViewModels(for workspaceID: WorkspaceID) -> [AgentAppViewModel] {
        guard var bucket = members[workspaceID] else { return [] }
        var live: [AgentAppViewModel] = []
        for (key, box) in bucket {
            if let vm = box.viewModel, !vm.isDisposedForReloadCoordination {
                live.append(vm)
            } else {
                bucket.removeValue(forKey: key)
            }
        }
        if bucket.isEmpty {
            members.removeValue(forKey: workspaceID)
        } else {
            members[workspaceID] = bucket
        }
        return live.sorted { ObjectIdentifier($0).debugDescription < ObjectIdentifier($1).debugDescription }
    }
}
