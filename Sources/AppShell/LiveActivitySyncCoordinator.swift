import Foundation
import AgentRuntime
import CoreModel
import Persistence

public struct LiveActivityHostIdentity: Equatable, Sendable {
    public let serverId: String
    public let bootEpoch: UInt64
    public let activityGeneration: UInt64
}

public enum LiveActivityIdentityStore {
    private static let bootEpochKey = "live_activity.boot_epoch"
    private static let activityGenerationKey = "live_activity.activity_generation"

    public static func beginBoot(settings: SettingsRepository) throws -> LiveActivityHostIdentity {
        let serverId: String
        if let stored = try settings.get("server_id"), !stored.isEmpty {
            serverId = stored
        } else {
            serverId = UUID().uuidString
            try settings.set("server_id", serverId)
        }
        let previousBoot = UInt64(try settings.get(bootEpochKey) ?? "") ?? 0
        let bootEpoch = previousBoot &+ 1
        try settings.set(bootEpochKey, String(bootEpoch))
        let generation = UInt64(try settings.get(activityGenerationKey) ?? "") ?? 0
        return LiveActivityHostIdentity(
            serverId: serverId,
            bootEpoch: bootEpoch,
            activityGeneration: generation
        )
    }

    public static func persistActivityGeneration(
        _ generation: UInt64,
        settings: SettingsRepository
    ) throws {
        try settings.set(activityGenerationKey, String(generation))
    }
}

public enum PrivateLiveActivityProjectionPhase: String, Codable, Equatable, Sendable {
    case running
    case completed
    case failed
}

/// A canonical inbox card to review in the authenticated foreground app.
/// Contains no question text and grants no authority to execute an action.
public struct TitioLiveActivityFocus: Codable, Equatable, Sendable {
    public let botId: String
    public let conversationId: String
    public let messageId: String
    public let actionId: String
    public let questionRevision: Int
}

/// Versioned ActivityKit content-state shared by the Mac host, backend, and iOS.
/// Dates stay integer Unix seconds on the wire; clients construct `Date` locally.
public struct PrivateLiveActivityProjectionV2: Codable, Equatable, Sendable {
    public let title: String
    public let statusLine: String
    public let preview: String
    public let petState: String?
    public let titioFocus: TitioLiveActivityFocus?
    public let phase: PrivateLiveActivityProjectionPhase
    public let activeThreadCount: Int
    public let updatedAt: Double
    public let runStartDate: Double?
    public let workspaceId: String?
    public let threadId: String?
    public let protocolVersion: Int
    public let activityKey: String
    public let sessionId: String
    public let hostId: String
    public let epoch: String
    public let revision: Int64

    public init(
        title: String = "MacCode",
        statusLine: String,
        preview: String = "MacCode",
        petState: String? = nil,
        titioFocus: TitioLiveActivityFocus? = nil,
        phase: PrivateLiveActivityProjectionPhase,
        activeThreadCount: Int,
        updatedAt: Double,
        runStartDate: Double? = nil,
        workspaceId: String? = nil,
        threadId: String? = nil,
        protocolVersion: Int = 2,
        activityKey: String = "active-threads",
        sessionId: String,
        hostId: String,
        epoch: String,
        revision: Int64
    ) {
        self.title = title
        self.statusLine = statusLine
        self.preview = preview
        self.petState = petState
        self.titioFocus = titioFocus
        self.phase = phase
        self.activeThreadCount = activeThreadCount
        self.updatedAt = updatedAt
        self.runStartDate = runStartDate
        self.workspaceId = workspaceId
        self.threadId = threadId
        self.protocolVersion = protocolVersion
        self.activityKey = activityKey
        self.sessionId = sessionId
        self.hostId = hostId
        self.epoch = epoch
        self.revision = revision
    }

    public var legacyContentState: PrivateLiveActivityContentState {
        PrivateLiveActivityContentState(
            title: "Titio",
            statusLine: statusLine,
            preview: preview,
            phase: phase.rawValue,
            activeThreadCount: activeThreadCount,
            updatedAt: updatedAt,
            runStartDate: runStartDate,
            workspaceId: workspaceId,
            threadId: threadId,
            petState: petState,
            titioFocus: titioFocus
        )
    }
}

public struct LiveActivitySyncDelivery: Codable, Equatable, Sendable {
    public let event: PrivateLiveActivityEvent
    public let projection: PrivateLiveActivityProjectionV2
    public let activityGeneration: UInt64
    public let idempotencyKey: String
    public var urgency: String?
    public var reconcilesPriorSessions: Bool?
}

public enum LiveActivitySyncCause: Equatable, Sendable {
    case started
    case changed
    case finished(AgentRunStatus)
    case launchReconciliation
}

public enum LiveActivityTokenBindingError: Error, Equatable {
    case missingActivityID
    case unknownAuthoritativeScope
}

private final class LiveActivityTokenScopeBinder: @unchecked Sendable {
    private let lock = NSLock()
    private let serverId: String
    private let bootEpoch: UInt64
    private var currentGeneration: UInt64
    private var knownScopes: Set<LiveActivityTokenOwnership>
    private var ownershipByTargetActivity: [String: LiveActivityTokenOwnership]

    init(
        serverId: String,
        bootEpoch: UInt64,
        initialGeneration: UInt64,
        initialTargets: [PrivatePushTargetRecord]
    ) {
        self.serverId = serverId
        self.bootEpoch = bootEpoch
        self.currentGeneration = initialGeneration
        let current = Self.ownership(
            activityId: "",
            serverId: serverId,
            bootEpoch: bootEpoch,
            generation: initialGeneration
        )
        var known = Set<LiveActivityTokenOwnership>()
        known.insert(current)
        var mappings: [String: LiveActivityTokenOwnership] = [:]
        for target in initialTargets {
            guard let ownership = target.ownership else { continue }
            known.insert(ownership)
            mappings[Self.mappingKey(target: target, activityId: ownership.activityId)] = ownership
        }
        self.knownScopes = known
        self.ownershipByTargetActivity = mappings
    }

    func recordGeneration(_ generation: UInt64) {
        lock.withLock {
            currentGeneration = generation
            knownScopes.insert(Self.ownership(
                activityId: "",
                serverId: serverId,
                bootEpoch: bootEpoch,
                generation: generation
            ))
        }
    }

    func bind(_ target: PrivatePushTargetRecord) throws -> PrivatePushTargetRecord {
        guard target.purpose == .activityUpdate else { return target }
        guard let activityId = target.activityId, !activityId.isEmpty else {
            throw LiveActivityTokenBindingError.missingActivityID
        }
        return try lock.withLock {
            let mappingKey = Self.mappingKey(target: target, activityId: activityId)
            if let existing = ownershipByTargetActivity[mappingKey] {
                return target.bound(to: existing)
            }
            let ownership: LiveActivityTokenOwnership
            if let proposed = target.ownership {
                let scopeMarker = Self.ownership(
                    activityId: "",
                    serverId: proposed.hostId,
                    bootEpoch: proposed.bootEpoch,
                    generation: proposed.activityGeneration
                )
                guard knownScopes.contains(scopeMarker),
                      proposed.activitySessionId == scopeMarker.activitySessionId else {
                    throw LiveActivityTokenBindingError.unknownAuthoritativeScope
                }
                ownership = proposed
            } else if target.bootEpoch != nil || target.activitySessionId != nil {
                throw LiveActivityTokenBindingError.unknownAuthoritativeScope
            } else {
                ownership = Self.ownership(
                    activityId: activityId,
                    serverId: serverId,
                    bootEpoch: bootEpoch,
                    generation: currentGeneration
                )
            }
            ownershipByTargetActivity[mappingKey] = ownership
            return target.bound(to: ownership)
        }
    }

    private static func ownership(
        activityId: String,
        serverId: String,
        bootEpoch: UInt64,
        generation: UInt64
    ) -> LiveActivityTokenOwnership {
        LiveActivityTokenOwnership(
            activityId: activityId,
            hostId: serverId,
            bootEpoch: bootEpoch,
            activityGeneration: generation,
            activitySessionId: "\(serverId):\(bootEpoch):\(generation)"
        )
    }

    private static func mappingKey(target: PrivatePushTargetRecord, activityId: String) -> String {
        "\(target.deviceId)|\(target.environment.rawValue)|\(activityId)"
    }
}

/// Owns the periodic wake only while the serialized lifecycle says a remote
/// activity is open or still needs a start/end retry.
private final class LiveActivityHeartbeatScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private let intervalNanoseconds: UInt64
    private let fire: @Sendable () -> Void
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(intervalNanoseconds: UInt64, fire: @escaping @Sendable () -> Void) {
        self.intervalNanoseconds = intervalNanoseconds
        self.fire = fire
    }

    func setActive(_ active: Bool) {
        lock.withLock {
            if active {
                guard task == nil else { return }
                generation &+= 1
                let expectedGeneration = generation
                let intervalNanoseconds = intervalNanoseconds
                task = Task { [weak self] in
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(nanoseconds: intervalNanoseconds)
                        } catch {
                            return
                        }
                        guard self?.fireIfCurrent(expectedGeneration) == true else { return }
                    }
                }
            } else {
                generation &+= 1
                task?.cancel()
                task = nil
            }
        }
    }

    func cancel() {
        setActive(false)
    }

    private func fireIfCurrent(_ expectedGeneration: UInt64) -> Bool {
        lock.withLock {
            guard task != nil, generation == expectedGeneration else { return false }
            fire()
            return true
        }
    }

    deinit {
        task?.cancel()
    }
}

/// One long-lived mailbox serializes lifecycle transitions and network delivery.
/// Callers submit synchronously from coordinator callbacks; no per-event
/// unstructured Task can reorder start/update/end.
public final class LiveActivitySyncCoordinator: @unchecked Sendable {
    public typealias Targets = @Sendable (LiveActivitySyncDelivery) throws -> [LiveActivityAcceptanceTarget]
    public typealias Delivery = @Sendable (LiveActivitySyncDelivery, [LiveActivityAcceptanceTarget]) async throws -> Void
    public typealias DeliveryError = @Sendable (Error, LiveActivitySyncDelivery) -> Void
    public typealias TokenRegistration = @Sendable (PrivatePushTargetRecord) async throws -> Void
    public struct RegistrationReceipt: Sendable {
        let isCurrent: @Sendable () -> Bool
        let accept: @Sendable () -> Bool
        public init(isCurrent: @escaping @Sendable () -> Bool, accept: @escaping @Sendable () -> Bool) {
            self.isCurrent = isCurrent
            self.accept = accept
        }
    }
    public typealias PrepareRegistration = @Sendable (PrivatePushTargetRecord) throws -> RegistrationReceipt
    public typealias TokenRegistrationError = @Sendable (Error, PrivatePushTargetRecord) -> Void

    private enum Command: @unchecked Sendable {
        case registerToken(PrivatePushTargetRecord, RegistrationReceipt)
        case registrationFailed(PrivatePushTargetRecord, RegistrationReceipt)
        /// The backend now holds this device lane's token version.
        case laneRegistered(String)
        case projection(ActiveRunProjection, LiveActivitySyncCause, Date)
        /// Pet-surface copy (active ∪ needs-you ∪ completed). Nil ends attention-
        /// only cards; run projection can still keep the activity alive.
        case surface(PetLiveActivityCopy.Output?, Date)
        case titio(TitioInboxSnapshot, Date)
        case runningOutsideAgentCoordinator(Int, Date)
        case heartbeat(Date)
        case flush(CheckedContinuation<Void, Never>)
    }

    private let continuation: AsyncStream<Command>.Continuation
    private let serverId: String
    private let prepareRegistration: PrepareRegistration
    private let tokenScopeBinder: LiveActivityTokenScopeBinder
    private let heartbeatScheduler: LiveActivityHeartbeatScheduler
    private var worker: Task<Void, Never>?

    /// Keep remote Live Activities under ActivityKit stale budget while runs are
    /// active — even when no turn.completed event arrives for a long stretch.
    public static let heartbeatIntervalNanoseconds: UInt64 = 30_000_000_000

    /// Transient network/outbox failures should not drop a lifecycle transition
    /// forever; retry a few times before surfacing `onDeliveryError`.
    public static let deliveryMaxAttempts: Int = 3

    /// ActivityKit drops an individual card near eight hours, and the iOS owner
    /// rolls its local mirror at seven. A remotely owned card has no owner-side
    /// rollover, so the host advertising the work has to close the generation
    /// before that limit and open its successor.
    public static let maximumActivityLifetimeSeconds: TimeInterval = 7 * 60 * 60

    /// A registration that fails must recover without waiting for the phone to
    /// publish the same token version again; retry it a bounded number of times.
    public static let registrationMaxAttempts: Int = 4

    public static func defaultDeliveryRetryDelayNanoseconds(attempt: Int) -> UInt64 {
        // attempt is 0-based after the first failure.
        switch attempt {
        case 0: return 200_000_000
        case 1: return 500_000_000
        default: return 1_000_000_000
        }
    }

    public static func defaultRegistrationRetryDelayNanoseconds(attempt: Int) -> UInt64 {
        // attempt is 0-based after the first failure.
        switch attempt {
        case 0: return 500_000_000
        case 1: return 1_000_000_000
        default: return 2_000_000_000
        }
    }

    /// One `active-threads` lane per paired device/environment. The host is fixed
    /// per coordinator, so only these two parts identify a lane here.
    private static func laneKey(
        deviceId: String,
        environment: PrivatePushEnvironment
    ) -> String {
        "\(environment.rawValue)|\(deviceId)"
    }

    public init(
        serverId: String,
        bootEpoch: UInt64,
        initialActivityGeneration: UInt64 = 0,
        initialTokenTargets: [PrivatePushTargetRecord] = [],
        hasLegacyActivityTarget: Bool = false,
        prepareRegistration: @escaping PrepareRegistration = { _ in .init(isCurrent: { true }, accept: { true }) },
        registerToken: @escaping TokenRegistration = { _ in },
        onTokenRegistrationError: @escaping TokenRegistrationError = { _, _ in },
        onDeliveryError: @escaping DeliveryError = { _, _ in },
        targets: @escaping Targets,
        deliver: @escaping Delivery,
        heartbeatIntervalNanoseconds: UInt64 = LiveActivitySyncCoordinator.heartbeatIntervalNanoseconds,
        onHeartbeatTick: @escaping @Sendable () -> Void = {},
        deliveryMaxAttempts: Int = LiveActivitySyncCoordinator.deliveryMaxAttempts,
        deliveryRetryDelayNanoseconds: @escaping @Sendable (Int) -> UInt64 =
            LiveActivitySyncCoordinator.defaultDeliveryRetryDelayNanoseconds,
        registrationRetryDelayNanoseconds: @escaping @Sendable (Int) -> UInt64 =
            LiveActivitySyncCoordinator.defaultRegistrationRetryDelayNanoseconds
    ) {
        let tokenScopeBinder = LiveActivityTokenScopeBinder(
            serverId: serverId,
            bootEpoch: bootEpoch,
            initialGeneration: initialActivityGeneration,
            initialTargets: initialTokenTargets
        )
        self.serverId = serverId
        self.prepareRegistration = prepareRegistration
        self.tokenScopeBinder = tokenScopeBinder
        let maxAttempts = max(1, deliveryMaxAttempts)
        let maxRegistrationAttempts = max(1, Self.registrationMaxAttempts)
        let hasInitialActivityTarget = initialTokenTargets.contains {
            $0.supportsLiveActivityV2 && $0.purpose != .alert && $0.serverId == serverId
        }
        var capturedContinuation: AsyncStream<Command>.Continuation?
        let stream = AsyncStream<Command> { capturedContinuation = $0 }
        let commandContinuation = capturedContinuation!
        self.continuation = commandContinuation
        let heartbeatScheduler = LiveActivityHeartbeatScheduler(
            intervalNanoseconds: heartbeatIntervalNanoseconds
        ) {
            commandContinuation.yield(.heartbeat(Date()))
            onHeartbeatTick()
        }
        self.heartbeatScheduler = heartbeatScheduler
        self.worker = Task {
            var latest = ActiveRunProjection(runs: [])
            var surface: PetLiveActivityCopy.Output?
            var titio: TitioInboxSnapshot?
            var runningOutsideAgentCoordinator = 0
            var wasPresent = false
            var needsRetry = false
            var activityGeneration = initialActivityGeneration
            var stateRevision: UInt64 = 0
            /// Status of the newest finished run. A terminal card retried by the
            /// heartbeat, or ended by a later surface/Titio change, must still
            /// show how the run ended, not the cause of the retry.
            var lastFinishedStatus: AgentRunStatus?
            /// A terminal that has not crossed the backend yet. It keeps the
            /// identity and content it was built with, and it owns the lane until
            /// accepted: a new run must become a new generation, never an update
            /// of the generation that still owes its end.
            var pendingTerminal: LiveActivitySyncDelivery?
            /// When this generation's start was accepted; drives the rollover
            /// that keeps a long run covered past one card's lifetime.
            var startedAt: Date?
            /// Lanes whose start for the current generation was accepted.
            var startedLanes = Set<String>()
            var failedRegistrations: [String: (PrivatePushTargetRecord, RegistrationReceipt)] = [:]
            var registrationTasks: [String: Task<Void, Never>] = [:]

            func presentNow() -> Bool {
                if let titio { return titio.openDecisions > 0 || latest.activeRunCount + runningOutsideAgentCoordinator > 0 }
                return surface != nil || latest.activeRunCount > 0
            }

            /// Builds one lifecycle delivery and advances the revision it carries.
            func build(
                event: PrivateLiveActivityEvent,
                cause: LiveActivitySyncCause,
                keepalive: Bool = false,
                now: Date
            ) -> LiveActivitySyncDelivery {
                stateRevision &+= 1
                if event == .start {
                    stateRevision = 1
                }
                var delivery = LiveActivitySyncCoordinator.delivery(
                    projection: latest,
                    runningOutsideAgentCoordinator: runningOutsideAgentCoordinator,
                    surface: surface,
                    titio: titio,
                    cause: cause,
                    lastFinishedStatus: lastFinishedStatus,
                    event: event,
                    serverId: serverId,
                    bootEpoch: bootEpoch,
                    activityGeneration: activityGeneration,
                    stateRevision: stateRevision,
                    now: now
                )
                if keepalive && event == .update && delivery.projection.phase == .running &&
                    (delivery.projection.activeThreadCount > 0 || delivery.projection.petState == "question" || delivery.projection.titioFocus != nil) {
                    delivery.urgency = "keepalive"
                }
                if cause == .launchReconciliation { delivery.reconcilesPriorSessions = true }
                return delivery
            }

            /// Same generation and idempotency key as this generation's accepted
            /// start. The backend start slot is keyed by host/boot/generation and
            /// device, so a device learned mid-run opens its own card while an
            /// already-started device receives no second one.
            func startAssertion(now: Date) -> LiveActivitySyncDelivery {
                LiveActivitySyncCoordinator.delivery(
                    projection: latest,
                    runningOutsideAgentCoordinator: runningOutsideAgentCoordinator,
                    surface: surface,
                    titio: titio,
                    cause: .changed,
                    lastFinishedStatus: lastFinishedStatus,
                    event: .start,
                    serverId: serverId,
                    bootEpoch: bootEpoch,
                    activityGeneration: activityGeneration,
                    stateRevision: 1,
                    now: now
                )
            }

            /// Only recipients durably accepted for this delivery own its transition.
            func send(_ delivery: LiveActivitySyncDelivery, only lanes: Set<String>? = nil) async -> Set<String>? {
                var lastError: Error?
                for attempt in 0..<maxAttempts {
                    do {
                        var candidates = try targets(delivery)
                        if delivery.event == .update {
                            let missing = Set(candidates.map(\.recipientLane)).subtracting(startedLanes)
                            if !missing.isEmpty {
                                let stamp = Date(timeIntervalSince1970: delivery.projection.updatedAt)
                                if let accepted = await send(startAssertion(now: stamp), only: missing) {
                                    startedLanes.formUnion(accepted)
                                }
                                candidates = try targets(delivery)
                            }
                        }
                        let recipients = delivery.event == .update ? startedLanes : lanes
                        let selected = candidates.filter { recipients?.contains($0.recipientLane) ?? true }
                        if selected.isEmpty, delivery.reconcilesPriorSessions == true || ((delivery.event == .start || delivery.event == .end) && lanes != nil) { return [] }
                        guard !selected.isEmpty else { throw PrivateAccountAPIError.invalidResponse }
                        do {
                            try await deliver(delivery, selected)
                        } catch LiveActivityAcceptanceOutboxError.transitionNotDurable(let lost) where delivery.event == .start {
                            let error = LiveActivityAcceptanceOutboxError.transitionNotDurable(recordIDs: lost)
                            let lostIDs = Set(lost)
                            let retained = selected.filter {
                                !lostIDs.contains(LiveActivityAcceptanceRecord(delivery: delivery, target: $0).recordID)
                            }
                            guard !retained.isEmpty else { throw error }
                            onDeliveryError(error, delivery)
                            return Set(retained.map(\.recipientLane))
                        }
                        return Set(selected.map(\.recipientLane))
                    } catch {
                        lastError = error
                        if attempt + 1 < maxAttempts {
                            let delay = deliveryRetryDelayNanoseconds(attempt)
                            if delay > 0 {
                                try? await Task.sleep(nanoseconds: delay)
                            }
                        }
                    }
                }
                if let lastError {
                    onDeliveryError(lastError, delivery)
                }
                return nil
            }

            /// Shared start/update/end decision for projection, surface, and
            /// heartbeat. Heartbeat is not present-only: it retries a stranded
            /// terminal and a failed start as well.
            func publishLifecycle(cause: LiveActivitySyncCause, heartbeat: Bool = false, now: Date) async {
                // At most: send a pending terminal, roll, then start/update.
                for _ in 0..<4 {
                    if let pending = pendingTerminal {
                        var terminal = pending
                        if case .finished = cause, pending.projection.phase == .running {
                            // The run ended while a rollover end was waiting: the
                            // card must show the outcome, not the rollover content.
                            terminal = build(event: .end, cause: cause, now: now)
                            pendingTerminal = terminal
                        }
                        if let accepted = await send(terminal, only: terminal.reconcilesPriorSessions == true ? nil : startedLanes) {
                            if accepted.isEmpty, terminal.reconcilesPriorSessions == true {
                                // Keep the correction until a recipient appears, without polling an idle host.
                                needsRetry = true
                                heartbeatScheduler.setActive(presentNow())
                                return
                            }
                            // An end whose lanes all left the targets has no card left to close.
                            pendingTerminal = nil
                            wasPresent = false
                            startedAt = nil
                            startedLanes = []
                        } else {
                            needsRetry = true
                            heartbeatScheduler.setActive(true)
                            return
                        }
                    }
                    let nowPresent = presentNow()
                    if nowPresent, wasPresent {
                        if let startedAt,
                           now.timeIntervalSince(startedAt) >= LiveActivitySyncCoordinator.maximumActivityLifetimeSeconds {
                            // ActivityKit ends the individual card near its limit;
                            // close this generation so its successor can open.
                            pendingTerminal = build(event: .end, cause: cause, now: now)
                            continue
                        }
                        let delivered = await send(build(
                            event: .update,
                            cause: cause,
                            keepalive: heartbeat && !needsRetry,
                            now: now
                        ))
                        needsRetry = delivered == nil
                        heartbeatScheduler.setActive(true)
                        return
                    }
                    if nowPresent {
                        lastFinishedStatus = nil
                        activityGeneration &+= 1
                        tokenScopeBinder.recordGeneration(activityGeneration)
                        stateRevision = 0
                        startedLanes = []
                        if let accepted = await send(build(event: .start, cause: cause, now: now)) {
                            wasPresent = true
                            startedAt = now
                            startedLanes = accepted
                            needsRetry = false
                        } else {
                            needsRetry = true
                        }
                        heartbeatScheduler.setActive(true)
                        return
                    }
                    if wasPresent {
                        pendingTerminal = build(event: .end, cause: cause, now: now)
                        continue
                    }
                    needsRetry = false
                    heartbeatScheduler.setActive(false)
                    return
                }
            }

            func register(_ target: PrivatePushTargetRecord, receipt: RegistrationReceipt) {
                let lane = LiveActivitySyncCoordinator.laneKey(
                    deviceId: target.deviceId,
                    environment: target.environment
                )
                let recipient = LiveActivityAcceptanceTarget.v2(target).recipientLane
                // Remote registration runs off the mailbox, serialized per
                // lane so token versions register in order without holding
                // every other device's lifecycle behind them.
                let previous = registrationTasks[lane]
                registrationTasks[lane] = Task {
                    await previous?.value
                    for attempt in 0..<maxRegistrationAttempts {
                        guard receipt.isCurrent() else { return }
                        do {
                            try await registerToken(target)
                            guard receipt.accept() else { return }
                            commandContinuation.yield(.laneRegistered(recipient))
                            return
                        } catch {
                            if attempt + 1 < maxRegistrationAttempts {
                                let delay = registrationRetryDelayNanoseconds(attempt)
                                if delay > 0 {
                                    try? await Task.sleep(nanoseconds: delay)
                                }
                            } else {
                                onTokenRegistrationError(error, target)
                                commandContinuation.yield(.registrationFailed(target, receipt))
                            }
                        }
                    }
                }
            }

            for await command in stream {
                switch command {
                case .registerToken(let target, let receipt):
                    failedRegistrations.removeValue(forKey: LiveActivityStartRegistrations.slot(target))
                    register(target, receipt: receipt)
                case .registrationFailed(let target, let receipt):
                    if receipt.isCurrent() { failedRegistrations[LiveActivityStartRegistrations.slot(target)] = (target, receipt) }
                case .laneRegistered(let lane):
                    if pendingTerminal?.reconcilesPriorSessions == true || (!wasPresent && presentNow()) {
                        await publishLifecycle(cause: .changed, now: Date())
                        continue
                    }
                    // A start may never overtake a terminal that still owes the lane.
                    guard pendingTerminal == nil,
                          wasPresent,
                          !startedLanes.contains(lane) else {
                        continue
                    }
                    if let accepted = await send(startAssertion(now: Date()), only: [lane]) {
                        startedLanes.formUnion(accepted)
                    } else {
                        needsRetry = true
                        heartbeatScheduler.setActive(true)
                    }
                case .projection(let projection, let cause, let now):
                    latest = projection
                    if case .finished(let status) = cause { lastFinishedStatus = status }
                    if cause == .launchReconciliation {
                        surface = nil
                        lastFinishedStatus = nil
                        if activityGeneration == 0, !hasInitialActivityTarget, !hasLegacyActivityTarget {
                            // No prior generation or activity target exists to correct.
                            await publishLifecycle(cause: .changed, now: now)
                            continue
                        }
                        activityGeneration &+= 1
                        tokenScopeBinder.recordGeneration(activityGeneration)
                        stateRevision = 0
                        // The correction is the only evidence the prior card is
                        // closed. It stays pending until accepted, so a storage or
                        // targeting failure here is retried instead of lost.
                        pendingTerminal = build(event: .end, cause: cause, now: now)
                        wasPresent = false
                        startedLanes = []
                        await publishLifecycle(cause: cause, now: now)
                        continue
                    }
                    await publishLifecycle(cause: cause, now: now)
                case .runningOutsideAgentCoordinator(let count, let now):
                    guard count != runningOutsideAgentCoordinator else { continue }
                    runningOutsideAgentCoordinator = count
                    if titio != nil { await publishLifecycle(cause: .changed, now: now) }
                case .titio(let inbox, let now):
                    titio = inbox
                    await publishLifecycle(cause: .changed, now: now)
                case .surface(let content, let now):
                    guard needsRetry || (titio == nil && surface != content) else { continue }
                    surface = content
                    await publishLifecycle(cause: .changed, now: now)
                case .heartbeat(let now):
                    if presentNow(), !failedRegistrations.isEmpty {
                        let retries = failedRegistrations.values
                        failedRegistrations.removeAll()
                        for (target, receipt) in retries where receipt.isCurrent() {
                            register(target, receipt: receipt)
                        }
                    }
                    await publishLifecycle(cause: .changed, heartbeat: true, now: now)
                case .flush(let barrier):
                    for task in registrationTasks.values {
                        await task.value
                    }
                    barrier.resume()
                }
            }
        }
    }

    deinit {
        continuation.finish()
        worker?.cancel()
        heartbeatScheduler.cancel()
    }

    public func submit(_ projection: ActiveRunProjection, cause: LiveActivitySyncCause, now: Date = Date()) {
        continuation.yield(.projection(projection, cause, now))
    }

    func submitRunningOutsideAgentCoordinator(_ count: Int, now: Date = Date()) {
        continuation.yield(.runningOutsideAgentCoordinator(count, now))
    }

    /// Publish pet-identical Live Activity copy (active + needs-you + completed).
    public func submitTitio(_ inbox: TitioInboxSnapshot, now: Date = Date()) {
        continuation.yield(.titio(inbox, now))
    }

    public func submitSurface(_ content: PetLiveActivityCopy.Output?, now: Date = Date()) {
        continuation.yield(.surface(content, now))
    }

    @discardableResult
    public func submitTokenRegistration(_ target: PrivatePushTargetRecord, admit: (PrivatePushTargetRecord) throws -> Void = { _ in }) throws -> PrivatePushTargetRecord {
        if target.supportsLiveActivityV2, target.purpose != .alert, target.serverId != serverId {
            throw LiveActivityTokenBindingError.unknownAuthoritativeScope
        }
        let bound = try tokenScopeBinder.bind(target)
        try admit(bound)
        if bound.supportsLiveActivityV2, bound.purpose != .alert {
            let registered = try prepareRegistration(bound)
            continuation.yield(.registerToken(bound, registered))
        }
        return bound
    }

    public func submitHeartbeat(now: Date = Date()) {
        continuation.yield(.heartbeat(now))
    }

    public func flush() async {
        await withCheckedContinuation { continuation in
            self.continuation.yield(.flush(continuation))
        }
    }

    private static func delivery(
        projection: ActiveRunProjection,
        runningOutsideAgentCoordinator: Int,
        surface: PetLiveActivityCopy.Output?,
        titio: TitioInboxSnapshot?,
        cause: LiveActivitySyncCause,
        lastFinishedStatus: AgentRunStatus? = nil,
        event: PrivateLiveActivityEvent,
        serverId: String,
        bootEpoch: UInt64,
        activityGeneration: UInt64,
        stateRevision: UInt64,
        now: Date
    ) -> LiveActivitySyncDelivery {
        let sessionId = "\(serverId):\(bootEpoch):\(activityGeneration)"
        // The run outcome a card shows once nothing runs: this command's own
        // finish, else the newest finish seen (a heartbeat retry carries none).
        let finishedStatus: AgentRunStatus?
        if case .finished(let status) = cause { finishedStatus = status } else { finishedStatus = lastFinishedStatus }
        // A voluntary stop is terminal but not a success: the v1 terminal
        // mapping and the iOS local snapshot both read `.cancelled` as
        // failed/"Stopped" with the interrupted pet, never as completion.
        let finishedFailed = finishedStatus == .failed || finishedStatus == .interrupted
        let finishedCancelled = finishedStatus == .cancelled
        let title: String
        let statusLine: String
        let preview: String
        let phase: PrivateLiveActivityProjectionPhase
        let count: Int
        let threadId: String?
        let workspaceId: String?
        let runStartDate: Double?

        // Running projection always wins over attention-only pet surface so the
        // Lock Screen cannot show "done/failed" while ActiveRunProjection still
        // has host-owned runs (Ready for you vs LA split-brain).
        if let titio {
            count = projection.activeRunCount + runningOutsideAgentCoordinator
            phase = count > 0 || titio.openDecisions > 0
                ? .running
                : finishedFailed || finishedCancelled ? .failed : .completed
            title = "Titio"
            if titio.openDecisions > 0 {
                statusLine = titio.openDecisions == 1 ? L("1 question needs you") : L("%1$@ questions need you", titio.openDecisions)
                preview = count > 0 ? L("%1$@ running · Open Titio to reply", count) : L("Open Titio to reply")
            } else if count > 0 {
                statusLine = count == 1 ? L("Following 1 run") : L("Following %1$@ runs", count)
                preview = L("Titio will bring updates here")
            } else if finishedCancelled {
                statusLine = L("Stopped")
                preview = titio.unreadCount > 0 ? L("Open Titio to review") : L("No pending questions or running work")
            } else {
                statusLine = titio.unreadCount > 0 ? L("%1$@ unread updates", titio.unreadCount) : L("Up to date")
                preview = titio.unreadCount > 0 ? L("Open Titio to review") : L("No pending questions or running work")
            }
            threadId = titio.threadID.value.uuidString
            workspaceId = nil
            runStartDate = nil
        } else if projection.activeRunCount > 0 {
            phase = .running
            count = projection.activeRunCount
            if let surface, surface.activeThreadCount > 0 {
                // Surface has live actives — keep its detail lines, but never
                // let title bury the running count (most important LA signal).
                title = PetLiveActivityCopy.runningTitle(count: count)
                statusLine = surface.statusLine
                preview = surface.preview
                threadId = surface.threadId
                workspaceId = surface.workspaceId
                runStartDate = surface.runStartDate.map { $0.timeIntervalSince1970 }
            } else {
                // Projection knows runs; pet surface missing or attention-only.
                threadId = count == 1 ? projection.runs.first?.threadId.value.uuidString : nil
                workspaceId = nil
                title = PetLiveActivityCopy.runningTitle(count: count)
                if let surface {
                    statusLine = surface.statusLine.isEmpty ? L("Running") : surface.statusLine
                    preview = surface.preview.isEmpty ? title : surface.preview
                } else {
                    statusLine = L("Running")
                    preview = title
                }
                runStartDate = nil
            }
        } else if let surface {
            title = surface.title
            statusLine = surface.statusLine
            preview = surface.preview
            phase = surface.phase
            count = surface.activeThreadCount
            threadId = surface.threadId
            workspaceId = surface.workspaceId
            runStartDate = surface.runStartDate.map { $0.timeIntervalSince1970 }
        } else {
            if let finishedStatus {
                phase = finishedStatus == .completed ? .completed : .failed
            } else {
                phase = .failed
            }
            count = 0
            threadId = nil
            workspaceId = nil
            runStartDate = nil
            title = "MacCode"
            statusLine = finishedCancelled ? L("Stopped") : phase == .completed ? L("Finished") : L("Failed")
            preview = "MacCode"
        }
        let contentState = PrivateLiveActivityProjectionV2(
            title: title,
            statusLine: statusLine,
            preview: preview,
            petState: titio.map { $0.openDecisions > 0 ? "question" : count > 0 ? "coding" : finishedCancelled ? "interrupted" : phase == .failed ? "failed" : "success" },
            titioFocus: event != .end && phase == .running ? titio?.focus : nil,
            phase: phase,
            activeThreadCount: count,
            updatedAt: Double(Int64(now.timeIntervalSince1970)),
            runStartDate: runStartDate,
            workspaceId: workspaceId,
            threadId: threadId,
            sessionId: sessionId,
            hostId: serverId,
            epoch: String(bootEpoch),
            revision: Int64(stateRevision)
        )
        let key = "activity.\(serverId).\(bootEpoch).\(activityGeneration).\(stateRevision).\(event.rawValue)"
        return LiveActivitySyncDelivery(
            event: event,
            projection: contentState,
            activityGeneration: activityGeneration,
            idempotencyKey: key
        )
    }
}
