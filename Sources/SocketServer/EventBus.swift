import Foundation
import CoreModel
import RemoteCodeTreaty

/// In-process event bus that the dispatcher writes to when mutations
/// succeed. Each subscriber gets a per-connection async stream so JSON-RPC
/// `events.subscribe` notifications can be pushed back over the same
/// socket as line-delimited frames.
public final class EventBus: @unchecked Sendable {
    /// The process-wide bus runs subscriber callbacks off the delivery lane for
    /// subscribers that opt into async fan-out (network transports whose
    /// handlers encode and queue frames). Every other subscriber is called
    /// inline, so replay and live delivery stay observable on return from
    /// `publish`/`subscribe`. Instances built without the flag deliver
    /// everything inline.
    public static let shared = EventBus(asynchronousFanout: true)

    /// Posted on the main queue after a new live subscriber is installed so
    /// AppShell can re-emit sticky glanceable state (the account usage digest) to
    /// late remote clients whose replay cursor missed the last publish.
    public static let subscriberAddedNotification = Notification.Name(
        "io.remotecode.eventbus.subscriberAdded"
    )

    public struct MutationEventIntent: Sendable, Equatable {
        public let kind: RemoteCodeEventKind
        public let payload: JSONValue
        public let createdAt: Date

        public init(kind: RemoteCodeEventKind, payload: JSONValue, createdAt: Date) {
            self.kind = kind
            self.payload = payload
            self.createdAt = createdAt
        }
    }

    public final class MutationEventSink: @unchecked Sendable {
        fileprivate enum AppendResult {
            case captured
            case suppressed
            case sealed
        }

        private let lock = NSLock()
        private var intents: [MutationEventIntent] = []
        private var sealed = false

        public init() {}

        fileprivate func append(
            _ intent: MutationEventIntent,
            captureEnabled: Bool
        ) -> AppendResult {
            lock.lock()
            defer { lock.unlock() }
            guard !sealed else { return .sealed }
            guard captureEnabled else { return .suppressed }
            intents.append(intent)
            return .captured
        }

        public func seal() throws -> [MutationEventIntent] {
            lock.lock()
            defer { lock.unlock() }
            sealed = true
            return intents
        }
    }

    @TaskLocal public static var activeMutationEventSink: MutationEventSink?
    @TaskLocal public static var suppressMutationEventCapture = false

    /// Starts work whose events belong to the runtime lifecycle after the
    /// admitting mutation, not to that mutation's durable receipt range.
    /// Unstructured Tasks inherit TaskLocal values at creation, so callers
    /// must cross this boundary before creating work that can outlive a reply.
    public static func outsideMutationCapture<Value>(
        _ operation: () throws -> Value
    ) rethrows -> Value {
        try $activeMutationEventSink.withValue(nil) {
            try $suppressMutationEventCapture.withValue(false) {
                try operation()
            }
        }
    }

    public struct Event: Codable, Sendable {
        public let seq: Int64
        public let kind: String
        public let payload: JSONValue
        public let ts: Double

        public var knownKind: RemoteCodeEventKind? {
            RemoteCodeEventKind(rawValue: kind)
        }

        public var knownEvent: KnownEvent? {
            guard let kind = knownKind,
                  case .object(let payload) = payload else { return nil }
            return KnownEvent(seq: seq, kind: kind, payload: payload, ts: ts)
        }

        public init(seq: Int64, kind: String, payload: JSONValue, ts: Double) {
            self.seq = seq; self.kind = kind; self.payload = payload; self.ts = ts
        }
    }

    /// Compile-time object-payload carrier for every productive event after the
    /// EventBus publication boundary. Persisted future events remain `Event`
    /// because their kind and payload shape are intentionally forward-raw.
    public struct KnownEvent: Equatable, Sendable {
        public let seq: Int64
        public let kind: RemoteCodeEventKind
        public let payload: [String: JSONValue]
        public let ts: Double

        public init(
            seq: Int64,
            kind: RemoteCodeEventKind,
            payload: [String: JSONValue],
            ts: Double
        ) {
            self.seq = seq
            self.kind = kind
            self.payload = payload
            self.ts = ts
        }

        public var rawEvent: Event {
            Event(seq: seq, kind: kind.rawValue, payload: .object(payload), ts: ts)
        }
    }

    private let lock = NSLock()
    private let snapshotBarrierLock = NSLock()
    private let deliveryQueue = DispatchQueue(label: "com.remotecode.eventbus.delivery")
    private let deliveryQueueKey = DispatchSpecificKey<UInt8>()
    /// Callbacks of subscribers that opted into async fan-out run here, in the
    /// sequence order the delivery lane reserved them. Publishers never wait
    /// for this lane; inline subscribers run on the delivery lane instead.
    private let fanoutQueue = DispatchQueue(
        label: "com.remotecode.eventbus.fanout",
        qos: .userInitiated
    )
    private let fanoutQueueKey = DispatchSpecificKey<UInt8>()
    private let asynchronousFanout: Bool
    /// Cap on fan-out batches retained behind a slow subscriber. Past it a
    /// publisher waits for the backlog to drain instead of letting the queue
    /// (and the payloads it retains) grow without bound. The main thread never
    /// waits: it schedules the drain and relies on the byte cap below.
    private let maxPendingFanoutBatches: Int
    /// Hard cap on payload bytes retained by queued fan-out batches. A batch
    /// that would exceed it while work is already pending is shed (the event
    /// stays in the ring and event log) so a slow subscriber cannot pin
    /// gigabytes of drafts or patches.
    private let maxPendingFanoutBytes: Int
    private let pendingFanoutLock = NSLock()
    private var pendingFanoutBatches = 0
    private var pendingFanoutBytes = 0
    private var shedFanoutBatches = 0
    private var fanoutDrainScheduled = false
    /// Cooperative drains of an over-cap fan-out backlog. Used when a
    /// publisher runs on the main thread: it must not wait for a subscriber.
    private let fanoutDrainQueue = DispatchQueue(
        label: "com.remotecode.eventbus.fanout-drain",
        qos: .utility
    )
    /// Runs a persisted-commit transaction. Event-log writes use the same
    /// serial queue so a receipt's durable rows stay in sequence order.
    private let persistedCommitQueue = DispatchQueue(
        label: "com.remotecode.eventbus.persisted-commit",
        qos: .userInitiated
    )
    private var persistenceOrderExecutor: ((@escaping @Sendable () -> Void) -> Void)?
    /// Replay gates for subscriptions whose backlog is being streamed off the
    /// delivery lane; live events wait in the gate until replay finishes.
    private var replayGates: [UUID: SubscriptionReplayGate] = [:]
    // Allocation never rewinds. Only a publish, committed receipt, or explicit
    // baseline fence makes a reserved sequence visible as a cursor.
    private var lastSeq: Int64 = 0
    private var visibleSeq: Int64 = 0
    private var pendingReceipts: [Int64: ReceiptProof] = [:]

    private final class ReceiptProof {
        // Guarded by the bus lock; retained by subscriptions installed mid-commit.
        let reserved: Event
        var committed: Event?

        init(_ reserved: Event) { self.reserved = reserved }
    }
    private var domainRevisions = ConnectionDomainRevisions(
        shell: 0, surfaces: 0, agentThreads: 0, browser: 0, files: 0
    )
    /// Seq of the latest event that can change snapshot-read state. Live-only
    /// stream kinds do not advance it (see `liveOnlyStreamEventKinds`).
    private var snapshotStateRevision: Int64 = 0
    /// Seq of the latest event the `sync.snapshot` fence must retry for:
    /// `snapshotStateRevision` minus `snapshotFenceIdempotentKinds`.
    private var snapshotFenceRevision: Int64 = 0

    /// State-bearing kinds whose payload only sets absolute field values on an
    /// entity that already exists (title, color, metadata keys, unread, busy).
    /// Replaying one on top of a snapshot that already holds its value is a
    /// no-op, and replaying it on top of the older value lands on the same
    /// final state. The snapshot returns the pre-read watermark, so the client
    /// replays every such event that crossed the read; the fence therefore
    /// does not need to retry for them. Creates, closes, moves, reorders and
    /// deletes stay out of this set and still force a retry.
    public static let snapshotFenceIdempotentKinds: Set<String> = [
        "surface.renamed",
        "surface.updated",
        "surface.health",
        "workspace.updated",
        "agent.thread.updated",
    ]

    /// High-frequency stream kinds that never back snapshot state: they are
    /// not persisted (`AppDelegate.shouldPersistEvent`) and carry no thread,
    /// layout or settings mutation. The `sync.snapshot` fence ignores them so
    /// a streaming agent or printing terminal cannot starve baseline reads.
    /// `bot.run.stream` is liveness evidence of a Bot run and carries no state.
    /// `agent.account.usage.refresh` is refresh progress (four per 60 s tick)
    /// that no client projects; persisting it filled about a third of the
    /// 5,000-row event log (PL-05). The usage values ride `agent.account.usage`.
    public static let liveOnlyStreamEventKinds: Set<String> = [
        "surface.output",
        "agent.item.delta",
        "agent.item.progress",
        "agent.provider_runtime.event",
        "bot.run.stream",
        "agent.account.usage.refresh",
    ]

    /// `agent.*` kinds that never change an `agentThreads` snapshot row
    /// (`AgentThread` has no stream or usage fields): the live-only
    /// stream kinds plus usage telemetry. They must not advance the
    /// `agentThreads` domain revision, or every `knownDomainRevisions`
    /// reconnect resends the whole thread list while an agent streams.
    /// `surface.output` still advances `surfaces`: snapshot surface rows carry
    /// the time-derived `busy` flag that iOS reads.
    static let agentThreadsRevisionExemptKinds: Set<String> = liveOnlyStreamEventKinds
        .union([
            RemoteCodeEventKind.agentThreadTokenUsage.rawValue,
            RemoteCodeEventKind.agentAccountUsage.rawValue,
            RemoteCodeEventKind.agentAccountUsageRefresh.rawValue,
            RemoteCodeEventKind.agentActivityChanged.rawValue,
        ])
    private struct Subscriber {
        let id: UUID
        var filter: EventStreamFilter
        /// Network transport subscribers opt in: their handlers encode and
        /// queue frames, so a publisher must not wait for them. Every other
        /// subscriber is called inline on the delivery lane, before the
        /// publishing call returns.
        let asynchronous: Bool
        /// Called with the seq of an event this subscriber's filter dropped,
        /// so per-connection gap detection can account for the hole.
        let onFilteredEvent: (Int64) -> Void
        let handler: (Event) -> Void
    }

    /// Ordered hold for a new subscription whose backlog is replayed off the
    /// delivery lane: live items the lane fans out meanwhile are buffered and
    /// released after the replayed backlog, so the client always sees replay
    /// before live and never twice.
    final class SubscriptionReplayGate: @unchecked Sendable {
        enum Item {
            case event(Event)
            case filtered(Int64)
        }

        /// Replayed events per fan-out slice. Cancellation is re-checked between
        /// slices, so an unsubscribed connection stops streaming its old backlog
        /// and the replay never builds a full mapped copy of it.
        static let replaySliceSize = 64

        private let lock = NSLock()
        let completion = DispatchGroup()
        private var buffered = EventReplayRing<(item: Item, bytes: Int)>()
        private var bufferedBytes = 0
        private weak var bus: EventBus?
        private var live = false
        private var cancelled = false
        private let deliver: ([Item]) -> Void

        init(bus: EventBus, handler: @escaping (Event) -> Void, onFilteredEvent: @escaping (Int64) -> Void) {
            self.bus = bus
            deliver = { items in
                for item in items {
                    switch item {
                    case .event(let event): handler(event)
                    case .filtered(let sequence): onFilteredEvent(sequence)
                    }
                }
            }
        }

        /// Called by the delivery lane for an event or filtered hole that the
        /// installed subscriber sees while its backlog is still replaying.
        func receive(_ item: Item) {
            lock.lock()
            guard !cancelled else { lock.unlock(); return }
            if live {
                lock.unlock()
                deliver([item])
                return
            }
            var bytes = MemoryLayout<(item: Item, bytes: Int)>.stride
            if case .event(let event) = item { bytes += EventBus.roughJSONByteCount(event.payload) }
            // The fan-out batch releases its charge when receive returns.
            bus?.adjustFanoutBacklog(batches: 1, bytes: bytes)
            bufferedBytes += bytes
            buffered.append((item, bytes))
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            bus?.adjustFanoutBacklog(batches: -buffered.count, bytes: -bufferedBytes)
            bufferedBytes = 0
            buffered = EventReplayRing()
            lock.unlock()
        }

        /// Delivers one replayed slice unless the subscription was cancelled.
        /// Runs on the fan-out lane, so each handler call stays serialized with
        /// live fan-out and with any other replay for this bus.
        func deliverReplaySlice(_ items: [Item]) {
            lock.lock()
            let stopped = cancelled
            lock.unlock()
            guard !stopped else { return }
            deliver(items)
        }

        /// Drains at most one turn of held live items. New arrivals stay behind
        /// this batch until its handlers return, including reentrant publishes.
        func finishReplaySlice() -> Bool {
            lock.lock()
            var batch: [Item] = [], bytes = 0
            for _ in 0..<min(buffered.count, Self.replaySliceSize) {
                let next = buffered.removeFirst()
                batch.append(next.item)
                bytes += next.bytes
            }
            bufferedBytes -= bytes
            lock.unlock()
            deliver(batch)
            bus?.adjustFanoutBacklog(batches: -batch.count, bytes: -bytes)
            return lock.withLock {
                if buffered.isEmpty {
                    buffered = EventReplayRing()
                    live = !cancelled
                }
                return live || cancelled
            }
        }
    }

    // MARK: C8 durable replay state (all guarded by `lock`)

    /// Every seq in `(ringCoverageFloor, lastSeq]` is in `recent` or is a lost
    /// replay-only event recorded in `lostStreams`. Older state-bearing events
    /// come from the durable event log.
    private var ringCoverageFloor: Int64 = 0
    /// Newest lost replay-only seq per stream (ring eviction or not retained).
    private var lostStreams: [StreamGap.Stream: Int64] = [:]
    /// Newest seq whose ledger entry was dropped to bound `lostStreams`. A
    /// cursor below it cannot be told which streams lost events.
    private var lostStreamsOverflowFloor: Int64 = 0
    static let lostStreamLedgerLimit = 1_024
    /// Durable (persisted) seqs published but not yet acknowledged by the
    /// event-log writer, oldest first from `pendingDurableHead`.
    private var pendingDurableSeqs: [Int64] = []
    private var pendingDurableHead = 0
    private var acknowledgedDurableSeqs = Set<Int64>()
    /// Newest seq that may be missing from the event log (a failed write, or
    /// published before durable tracking was wired).
    private var durableHoleFloor: Int64 = 0
    private var durableReplaySourceStorage: DurableReplaySource?
    private var previousBootReplayStorage: PreviousBootReplay?
    /// Set once a quit recorded its resume state: a later non-diagnostic
    /// event would make that record lie, so it invalidates it (once).
    private var resumeRecordInvalidation: (() -> Void)?

    private var subscribers: [UUID: Subscriber] = [:]
    /// Cached flat array rebuilt only when subscribers are added or removed.
    /// publish() reads this instead of copying subscribers.values every call.
    private var subscribersSnapshot: [Subscriber] = []
    private var recent = EventReplayRing<Event>()
    private var recentBytes: Int = 0
    private let recentLimit: Int
    private let recentByteLimit: Int
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    /// Lazy encode cache for `encodedData(for:)`. Publish no longer fills this —
    /// ring accounting uses `retainedJSONByteCount` so token-rate deltas do not
    /// allocate `JSONEncoder` `Data` under `lock`.
    private var encodedCache: [Int64: Data] = [:]
    /// Byte-cost cache keyed by seq. Evicted with the recent ring.
    private var encodedSizeCache: [Int64: Int] = [:]
#if DEBUG
    /// Test seam: increments only when `encodedData(for:)` actually encodes.
    private(set) var encodeCountForTesting = 0
    /// Test seam: runs once inside the next payload byte walk of this bus, so a
    /// concurrent publish on another bus cannot consume it.
    var sizeWalkProbeForTesting: (() -> Void)?
#endif

    // QA-002: injectable clock so event timestamps (ts field) are deterministic
    // in tests. Default is real wall time. Protected by `lock` so the closure
    // swap in setClockForTests is visible to concurrent publish() calls.
    // publish() reads clock directly while holding lock (no re-entry issue).
    private var clock: @Sendable () -> Date

    public var persister: ((Event) -> Void)?
    /// Optional durability fence for persisters that submit work asynchronously.
    /// `commitPersistedEvents` invokes it from the serialized delivery lane so a
    /// receipt cannot physically overtake an earlier normal event.
    public var persistenceCommitFence: (() -> Void)?
    public var shouldRetainRecentEvent: ((Event) -> Bool)?
    /// Compact same-seq stand-in retained in place of an event that
    /// `shouldRetainRecentEvent` rejects. Without it the ring has a hole and
    /// `replayFloorLocked` collapses to head, so every resume needs a baseline.
    public var recentReplayStandIn: ((Event) -> Event?)?

    // PERF: EventLog persisters encode payload on every retained publish.
    // Share one encoder under a short lock (JSONEncoder is not thread-safe)
    // and a static `null` Data for encode failures.
    private static let persistencePayloadEncodeLock = NSLock()
    private static let persistencePayloadEncoder = JSONEncoder()
    private static let nullJSONData = Data([0x6e, 0x75, 0x6c, 0x6c]) // "null"

    /// Encode an event payload for EventLog storage. Used by AppDelegate /
    /// AppContext persisters so each publish does not allocate a JSONEncoder.
    public static func encodePayloadForPersistence(_ payload: JSONValue) -> String {
        persistencePayloadEncodeLock.lock()
        let data = (try? persistencePayloadEncoder.encode(payload)) ?? nullJSONData
        persistencePayloadEncodeLock.unlock()
        return String(data: data, encoding: .utf8) ?? "null"
    }

    public struct RecentEventsResult: Sendable {
        public let lastSeq: Int64
        public let events: [Event]
        public let truncated: Bool
        public let requiresBaseline: Bool
    }

    public struct SnapshotMetadata: Sendable, Equatable {
        public let sequence: Int64
        public let oldestReplaySequence: Int64
        public let domainRevisions: ConnectionDomainRevisions
        /// Changes only for events outside `liveOnlyStreamEventKinds`.
        public let stateRevision: Int64
        /// Changes only for events outside `liveOnlyStreamEventKinds` and
        /// `snapshotFenceIdempotentKinds`. The `sync.snapshot` fence compares this.
        public let fenceRevision: Int64
    }

    public struct SnapshotBarrierResult<Value> {
        public let state: Value
        public let metadata: SnapshotMetadata
    }

    /// Peak events retained in the in-process recent ring (and encode cache).
    /// Terminal-output stand-ins share the ring, so 128 covered only ~1 s of
    /// a busy session; memory stays bounded by `defaultRecentByteLimit`.
    public static let defaultRecentLimit = 4_096
    /// Peak payload bytes retained alongside `defaultRecentLimit`.
    /// Must cover several client replay pages: a cellular/relay round trip can
    /// otherwise evict the required prefix between baselineRequired and
    /// events.recent, forcing an endless full-snapshot loop under host churn.
    public static let defaultRecentByteLimit = 2 * 1_024 * 1_024
    /// Payload bytes allowed in queued fan-out work. A receipt payload can be
    /// several MB, so the batch count alone does not bound retained memory.
    public static let defaultPendingFanoutByteLimit = 16 * 1_024 * 1_024

    public init(
        recentLimit: Int = EventBus.defaultRecentLimit,
        recentByteLimit: Int = EventBus.defaultRecentByteLimit,
        clock: @escaping @Sendable () -> Date = { Date() },
        asynchronousFanout: Bool = false,
        maxPendingFanoutBatches: Int = 256,
        maxPendingFanoutBytes: Int = EventBus.defaultPendingFanoutByteLimit
    ) {
        self.recentLimit = max(0, recentLimit)
        self.recentByteLimit = max(0, recentByteLimit)
        self.clock = clock
        self.asynchronousFanout = asynchronousFanout
        self.maxPendingFanoutBatches = max(1, maxPendingFanoutBatches)
        self.maxPendingFanoutBytes = max(1, maxPendingFanoutBytes)
        deliveryQueue.setSpecific(key: deliveryQueueKey, value: 1)
        fanoutQueue.setSpecific(key: fanoutQueueKey, value: 1)
    }

    /// QA-002: inject a fixed or advancing clock so event timestamps are
    /// deterministic. Must not be called in production code.
    public func setClockForTests(_ clock: @escaping @Sendable () -> Date) {
        lock.lock(); defer { lock.unlock() }
        self.clock = clock
    }

    /// The highest seq published so far. A reconnecting client (or a test) can
    /// subscribe with `since: currentSeq` / the `x-rc2-since-seq` header to receive
    /// only future events, skipping the retained backlog deterministically.
    public var currentSeq: Int64 {
        lock.lock(); defer { lock.unlock() }
        return visibleSeq
    }

    public func publish(kind: RemoteCodeEventKind, payload: JSONValue) {
        _ = publishReturningSequence(kind: kind, payload: payload)
    }

    /// Returns the exact sequence only when this call published synchronously.
    public func publishReturningSequence(kind: RemoteCodeEventKind, payload: JSONValue) -> Int64? {
        // Every catalogued event payload is an object. Keep the legacy call
        // spelling for the existing producers, but make the productive carrier
        // object-typed immediately at the narrow publication boundary.
        guard case .object(let objectPayload) = payload else {
#if DEBUG
            // Legacy tests that intentionally exercise raw ring accounting use
            // this debug-only adapter. Productive release builds fail closed.
            if DispatchQueue.getSpecific(key: deliveryQueueKey) != nil {
                deliveryQueue.async { [self] in
                    publishRawSerialized(kind: kind.rawValue, payload: payload)
                }
            } else {
                let published = deliveryQueue.sync {
                    publishRawSerialized(kind: kind.rawValue, payload: payload)
                }
                if published.waitForFanout { applyFanoutBackpressure() }
            }
            return nil
#else
            preconditionFailure("Known event payload must be a JSON object: \(kind.rawValue)")
#endif
        }
        if let sink = Self.activeMutationEventSink {
            lock.lock()
            let createdAt = clock()
            lock.unlock()
            switch sink.append(
                MutationEventIntent(kind: kind, payload: .object(objectPayload), createdAt: createdAt),
                captureEnabled: !Self.suppressMutationEventCapture
            ) {
            case .captured, .suppressed:
                return nil
            case .sealed:
                NSLog(
                    "[RC2.EventBus] late mutation event escaped sealed receipt sink: %@",
                    kind.rawValue
                )
            }
        }
        // The ring byte cost walks the whole payload. Compute it here, off the
        // delivery lane and outside the state lock, so a large event (files.edit
        // draft text, agent diff) cannot stall subscribe/recentEvents readers.
        // Only events the ring keeps are walked: a kind it replaces with a
        // stand-in (`surface.output`) is accounted at the stand-in's size, and a
        // per-scalar walk of terminal output on the publisher's thread is waste.
        let payloadBytes = retainsPayloadInRing(kind: kind.rawValue, payload: objectPayload)
            ? payloadByteWalk(.object(objectPayload))
            : nil
        if DispatchQueue.getSpecific(key: deliveryQueueKey) != nil {
            deliveryQueue.async { [self] in
                publishSerialized(kind: kind, payload: objectPayload, payloadBytes: payloadBytes)
            }
            return nil
        }
        let published = deliveryQueue.sync {
            publishSerialized(kind: kind, payload: objectPayload, payloadBytes: payloadBytes)
        }
        if published.waitForFanout { applyFanoutBackpressure() }
        return published.seq
    }

    /// True when the ring keeps this event's payload, so its exact byte cost is
    /// worth walking. Evaluated before the sequence is reserved: the predicate
    /// sees a synthetic event (seq 0), and a predicate that answered `false` for
    /// an event the ring then keeps only costs a walk under the lock in
    /// `retainRecent`, never a wrong retained size.
    private func retainsPayloadInRing(kind: String, payload: [String: JSONValue]) -> Bool {
        lock.lock()
        let predicate = shouldRetainRecentEvent
        lock.unlock()
        guard let predicate else { return true }
        return predicate(Event(seq: 0, kind: kind, payload: .object(payload), ts: 0))
    }

    private func payloadByteWalk(_ value: JSONValue) -> Int {
#if DEBUG
        lock.lock()
        let probe = sizeWalkProbeForTesting
        sizeWalkProbeForTesting = nil
        lock.unlock()
        probe?()
#endif
        return Self.jsonValueByteCount(value)
    }

#if DEBUG
    /// Test-only escape hatch for forward-unknown and synthetic replay cases.
    /// Productive callers must use `publish(kind: RemoteCodeEventKind, ...)`.
    public func publishRawForTesting(kind: String, payload: JSONValue) {
        if DispatchQueue.getSpecific(key: deliveryQueueKey) != nil {
            deliveryQueue.async { [self] in publishRawSerialized(kind: kind, payload: payload) }
        } else {
            let published = deliveryQueue.sync { publishRawSerialized(kind: kind, payload: payload) }
            if published.waitForFanout { applyFanoutBackpressure() }
        }
    }
#endif

    /// Wait until every publish accepted before this call has submitted its
    /// persistence work. Lifecycle code follows this barrier by draining the
    /// persistence queue, so a concurrent publisher cannot be stranded between
    /// the EventBus delivery queue and durable storage during a graceful exit.
    public func flushPersistenceSubmissions() {
        precondition(DispatchQueue.getSpecific(key: deliveryQueueKey) == nil)
        deliveryQueue.sync {}
    }

    /// Serializes durable sequence allocation against every normal publisher.
    /// The closure commits receipt/outcome/events while the EventBus sequence is
    /// reserved; fanout and replay retention happen only after it returns.
    public func commitPersistedEvents(
        _ commit: (Int64) throws -> [Event]
    ) throws -> [Event] {
        precondition(DispatchQueue.getSpecific(key: deliveryQueueKey) == nil)
        guard asynchronousFanout else {
            return try deliveryQueue.sync {
                try performPersistedCommitOnDeliveryQueue(commit)
            }
        }
        // Fanout runs off the delivery lane; wait for it here so the caller
        // still returns with its events delivered, without blocking publishers.
        let done = DispatchSemaphore(value: 0)
        var outcome: Result<[Event], Error>!
        _ = try deliveryQueue.sync {
            try performPersistedCommitOnDeliveryQueue(commit) { result in
                outcome = result
                done.signal()
            }
        }
        done.wait()
        return try outcome.get()
    }

    /// Completion token for one `enqueuePersistedCommit` batch. It resolves
    /// exactly once, with the committed events or the commit's error.
    public final class PersistedCommitTicket: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: Result<[Event], Error>?
        private var waiter: CheckedContinuation<[Event], Error>?

        fileprivate init() {}

        fileprivate func resolve(_ result: Result<[Event], Error>) {
            lock.lock()
            if let waiter {
                self.waiter = nil
                lock.unlock()
                waiter.resume(with: result)
            } else {
                outcome = result
                lock.unlock()
            }
        }

        public func value() async throws -> [Event] {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let outcome {
                    lock.unlock()
                    continuation.resume(with: outcome)
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        }
    }

    /// C6: the same receipt commit as `commitPersistedEvents`, without blocking
    /// the caller. The commit is queued on the delivery lane before this
    /// returns, so a publish the caller makes afterwards still gets a later
    /// sequence (sequence order keeps matching effect order); the fence and the
    /// SQLite transaction then run on the delivery lane at `.userInitiated`,
    /// and the committed events fan out on the fan-out lane. The ticket resolves
    /// after that fan-out.
    public func enqueuePersistedCommit(
        _ commit: @escaping @Sendable (Int64) throws -> [Event]
    ) -> PersistedCommitTicket {
        let ticket = PersistedCommitTicket()
#if DEBUG
        lock.lock()
        pendingPersistedCommitCount += 1
        lock.unlock()
#endif
        deliveryQueue.async(qos: .userInitiated) { [self] in
            do {
                _ = try performPersistedCommitOnDeliveryQueue(commit) { result in
#if DEBUG
                    self.lock.lock()
                    self.pendingPersistedCommitCount -= 1
                    self.lock.unlock()
#endif
                    ticket.resolve(result)
                }
            } catch {
                // The completion above already carried the failure.
            }
        }
        return ticket
    }

    /// Reserves the event sequence range and queues the fan-out gate in the same
    /// synchronous step as the mutation effect, then runs the commit (encode and
    /// SQLite) on the persistence-order queue. A publish made after the effect
    /// still gets a later sequence, while the delivery lane is never held for
    /// the mutation's JSON work.
    public func enqueuePersistedCommit(
        reserving intents: [MutationEventIntent],
        _ commit: @escaping @Sendable (Int64) throws -> [Event]
    ) -> PersistedCommitTicket {
        let ticket = PersistedCommitTicket()
#if DEBUG
        lock.lock()
        pendingPersistedCommitCount += 1
        lock.unlock()
#endif
        onDeliveryLane {
            let reservation = reservePersistedCommit(intents)
            let run: @Sendable () -> Void = { [self] in
                do {
                    let events = try commit(reservation.floor)
                    completePersistedCommit(reservation, events: events, ticket: ticket)
                } catch {
                    failPersistedCommit(reservation, error: error)
                    resolvePersistedCommitTicket(ticket, result: .failure(error))
                }
            }
            if let executor = persistenceOrderExecutorLocked() {
                executor(run)
            } else {
                persistedCommitQueue.async(execute: run)
            }
        }
        return ticket
    }

    /// Installs the serial queue that also receives event-log writes, so a
    /// receipt's durable rows are inserted after earlier events and before
    /// later publishes.
    public func setPersistenceOrderExecutor(
        _ executor: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void
    ) {
        lock.lock()
        persistenceOrderExecutor = executor
        lock.unlock()
    }

    private func persistenceOrderExecutorLocked() -> ((@escaping @Sendable () -> Void) -> Void)? {
        lock.lock(); defer { lock.unlock() }
        return persistenceOrderExecutor
    }

    private final class PersistedCommitReservation: @unchecked Sendable {
        let floor: Int64
        let events: [Event]
        let subscribers: [Subscriber]
        let lastReservedSeq: Int64
        let byteEstimate: Int
        let trackedSequences: [Int64]
        /// Runs on the fan-out lane after the reserved events are delivered, so
        /// a caller that awaits the ticket observes the same delivery contract
        /// as before.
        private var deliveryCompletion: (() -> Void)?
        private let condition = NSCondition()
        private var settled = false
        private var result: Result<[(event: Event, subscribers: [Subscriber], bytes: Int)], Error>?

        init(
            floor: Int64,
            events: [Event],
            subscribers: [Subscriber],
            lastReservedSeq: Int64,
            byteEstimate: Int,
            trackedSequences: [Int64]
        ) {
            self.floor = floor
            self.events = events
            self.subscribers = subscribers
            self.lastReservedSeq = lastReservedSeq
            self.byteEstimate = byteEstimate
            self.trackedSequences = trackedSequences
        }

        func resolve(
            _ deliveries: [(event: Event, subscribers: [Subscriber], bytes: Int)],
            completion: @escaping () -> Void
        ) {
            condition.lock()
            result = .success(deliveries)
            deliveryCompletion = completion
            settled = true
            condition.broadcast()
            condition.unlock()
        }

        func resolveFailure(_ error: Error) {
            condition.lock()
            result = .failure(error)
            settled = true
            condition.broadcast()
            condition.unlock()
        }

        /// Blocks the fan-out lane only for this reservation's position: later
        /// publishes queued behind it must land after it anyway.
        func waitUntilReady() -> (
            deliveries: [(event: Event, subscribers: [Subscriber], bytes: Int)],
            completion: (() -> Void)?
        )? {
            condition.lock()
            while !settled { condition.wait() }
            let settledResult = result
            let completion = deliveryCompletion
            condition.unlock()
            guard case .success(let deliveries) = settledResult else { return nil }
            return (deliveries, completion)
        }
    }

    /// Delivery lane: reserves private sequences and queues their ordered fan-out.
    private func reservePersistedCommit(
        _ intents: [MutationEventIntent]
    ) -> PersistedCommitReservation {
        snapshotBarrierLock.lock()
        lock.lock()
        let floor = lastSeq
        let tracksDurability = persister != nil && durableReplaySourceStorage != nil
        var events: [Event] = []
        var trackedSequences: [Int64] = []
        events.reserveCapacity(intents.count)
        var invalidateResumeRecord: (() -> Void)?
        var byteEstimate = 0
        for intent in intents {
            lastSeq += 1
            let event = Event(
                seq: lastSeq,
                kind: intent.kind.rawValue,
                payload: intent.payload,
                ts: intent.createdAt.timeIntervalSince1970
            )
            invalidateResumeRecord = invalidateResumeRecord
                ?? takeResumeRecordInvalidationLocked(kind: event.kind)
            domainRevisions = Self.revisions(after: event, current: domainRevisions)
            advanceSnapshotStateRevisionLocked(after: event)
            // The exact byte walk happens on the commit queue; a rough size
            // here keeps a multi-MB draft off the delivery lane.
            let roughBytes = Self.roughJSONByteCount(event.payload)
            pendingReceipts[event.seq] = ReceiptProof(event)
            if tracksDurability, !Self.liveOnlyStreamEventKinds.contains(event.kind) {
                pendingDurableSeqs.append(event.seq)
                trackedSequences.append(event.seq)
            }
            events.append(event)
            byteEstimate += roughBytes
        }
        let subscribers = subscribersSnapshot
        let lastReservedSeq = lastSeq
        lock.unlock()
        snapshotBarrierLock.unlock()
        invalidateResumeRecord?()

        let reservation = PersistedCommitReservation(
            floor: floor,
            events: events,
            subscribers: subscribers,
            lastReservedSeq: lastReservedSeq,
            byteEstimate: byteEstimate,
            trackedSequences: trackedSequences
        )
        guard !events.isEmpty else { return reservation }

        let admitsFanout = asynchronousFanout
            ? reserveFanoutBatch(bytes: reservation.byteEstimate)
            : false
        fanoutQueue.async { [self] in
            if let outcome = reservation.waitUntilReady() {
                if asynchronousFanout {
                    let split = splitByDeliveryLane(outcome.deliveries)
                    // The commit has landed; in-process subscribers run on the
                    // delivery lane, before the ticket resolves, so they stay
                    // serialized with every other inline delivery.
                    deliveryQueue.sync { deliver(split.inline, skipUnsubscribed: true) }
                    if admitsFanout {
                        deliver(split.queued, skipUnsubscribed: true)
                    }
                } else {
                    deliveryQueue.sync { deliver(outcome.deliveries, skipUnsubscribed: true) }
                }
                outcome.completion?()
            }
            if admitsFanout {
                finishFanoutBatch(bytes: reservation.byteEstimate)
            }
        }
        return reservation
    }

    private func completePersistedCommit(
        _ reservation: PersistedCommitReservation,
        events: [Event],
        ticket: PersistedCommitTicket
    ) {
        guard events.count == reservation.events.count,
              zip(events, reservation.events).allSatisfy({
                  $0.seq == $1.seq && $0.kind == $1.kind && $0.payload == $1.payload
              }) else {
            failPersistedCommit(
                reservation,
                error: JSONRPCError.internalError
            )
            resolvePersistedCommitTicket(ticket, result: .failure(JSONRPCError.internalError))
            return
        }
        let byteCounts = Dictionary(
            uniqueKeysWithValues: events.map { ($0.seq, Self.retainedJSONByteCount($0)) }
        )
        lock.lock()
        // Normally the receipt is the tail. If ordinary publishes overtook its
        // SQLite write, restage only that suffix so ring trimming stays FIFO.
        let suffix: [(Event, Int)]
        if !events.isEmpty, let tail = recent.last, tail.seq > reservation.floor {
            let prefix = recent.prefix { $0.seq <= reservation.floor }
            suffix = recent.dropFirst(prefix.count).map { ($0, encodedSize($0)) }
            recent = EventReplayRing(prefix)
            recentBytes -= suffix.reduce(0) { $0 + $1.1 }
        } else {
            suffix = []
        }
        for event in events {
            pendingReceipts.removeValue(forKey: event.seq)?.committed = event
            visibleSeq = max(visibleSeq, event.seq)
            retainRecentOrStandIn(event, knownBytes: byteCounts[event.seq])
        }
        for (event, bytes) in suffix {
            encodedSizeCache[event.seq] = bytes
            retainRecent(event)
        }
        lock.unlock()
        acknowledgeDurablePersistence(sequences: reservation.trackedSequences, succeeded: true)
        guard !events.isEmpty else {
            resolvePersistedCommitTicket(ticket, result: .success(events))
            return
        }
        reservation.resolve(
            events.map { event in
                (
                    event: event,
                    subscribers: reservation.subscribers,
                    bytes: byteCounts[event.seq] ?? Self.roughJSONByteCount(event.payload)
                )
            },
            completion: { [self] in
                resolvePersistedCommitTicket(ticket, result: .success(events))
            }
        )
    }

    private func failPersistedCommit(_ reservation: PersistedCommitReservation, error: Error) {
        lock.lock()
        let seqs = reservation.events.map(\.seq)
        if !seqs.isEmpty {
            for seq in seqs { pendingReceipts.removeValue(forKey: seq) }
            raiseRingCoverageFloorLocked(to: reservation.lastReservedSeq)
            durableHoleFloor = max(durableHoleFloor, reservation.lastReservedSeq)
        }
        lock.unlock()
        acknowledgeDurablePersistence(sequences: reservation.trackedSequences, succeeded: false)
        reservation.resolveFailure(error)
    }

    private func resolvePersistedCommitTicket(
        _ ticket: PersistedCommitTicket,
        result: Result<[Event], Error>
    ) {
#if DEBUG
        lock.lock()
        pendingPersistedCommitCount = max(0, pendingPersistedCommitCount - 1)
        lock.unlock()
#endif
        ticket.resolve(result)
    }

#if DEBUG
    private var pendingPersistedCommitCount = 0
    /// Test probe: commits queued by `enqueuePersistedCommit` not yet resolved.
    public var pendingPersistedCommitCountForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return pendingPersistedCommitCount
    }
#endif

    private func performPersistedCommitOnDeliveryQueue(
        _ commit: (Int64) throws -> [Event],
        completion: ((Result<[Event], Error>) -> Void)? = nil
    ) throws -> [Event] {
        let fence: (() -> Void)?
        lock.lock()
        fence = persistenceCommitFence
        lock.unlock()
        fence?()
        snapshotBarrierLock.lock()
        let floor: Int64
        lock.lock()
        floor = lastSeq
        lock.unlock()
        do {
            let events = try commit(floor)
            // The ring byte walk is the only per-event CPU outside the lock
            // hold; keep it ahead of the lock so lock takers never wait on it.
            var byteCounts: [Int64: Int] = [:]
            byteCounts.reserveCapacity(events.count)
            for event in events {
                byteCounts[event.seq] = Self.retainedJSONByteCount(event)
            }
            var deliveries: [(event: Event, subscribers: [Subscriber], bytes: Int)] = []
            lock.lock()
            var invalidateResumeRecord: (() -> Void)?
            for event in events {
                invalidateResumeRecord = invalidateResumeRecord
                    ?? takeResumeRecordInvalidationLocked(kind: event.kind)
                precondition(event.seq > lastSeq)
                lastSeq = event.seq
                visibleSeq = event.seq
                domainRevisions = Self.revisions(after: event, current: domainRevisions)
                advanceSnapshotStateRevisionLocked(after: event)
                retainRecentOrStandIn(event, knownBytes: byteCounts[event.seq])
                deliveries.append((
                    event: event,
                    subscribers: subscribersSnapshot,
                    bytes: byteCounts[event.seq] ?? Self.roughJSONByteCount(event.payload)
                ))
            }
            lock.unlock()
            snapshotBarrierLock.unlock()
            invalidateResumeRecord?()
            _ = fanOut(deliveries) {
                completion?(.success(events))
            }
            return events
        } catch {
            snapshotBarrierLock.unlock()
            completion?(.failure(error))
            throw error
        }
    }

    /// Runs each subscriber's filter and handler in reservation order. On the
    /// production bus only the subscribers that opted into async fan-out go to
    /// the fan-out lane; every other subscriber runs inline, so its handler has
    /// completed when the publishing call returns. `completion` runs after the
    /// last queued handler of this batch, never under the state lock.
    private func fanOut(
        _ deliveries: [(event: Event, subscribers: [Subscriber], bytes: Int)],
        completion: (() -> Void)? = nil
    ) -> Bool {
        guard asynchronousFanout else {
            deliver(deliveries)
            completion?()
            return false
        }
        let split = splitByDeliveryLane(deliveries)
        // Synchronous subscribers see the event before `publish` returns; they
        // are never queued behind a slow transport connection.
        deliver(split.inline, skipUnsubscribed: false)
        let queued = split.queued
        guard !queued.isEmpty else {
            completion?()
            return false
        }
        let batchBytes = queued.reduce(0) { $0 + $1.bytes }
        let work: () -> Void = { [self] in
            defer { finishFanoutBatch(bytes: batchBytes) }
            deliver(queued, skipUnsubscribed: true)
            completion?()
        }
        guard reserveFanoutBatch(bytes: batchBytes) else {
            // Shed fan-out, not the event: the ring and the event log still
            // hold it, so a reconnect replays it. A slow subscriber must not
            // pin every submission's payload behind it. The completion still
            // resolves so a persisted commit's waiter never hangs.
            completion?()
            return false
        }
        fanoutQueue.async(execute: work)
        // The caller waits for the backlog once it is off the delivery lane;
        // waiting here would block the lane a handler may need.
        return fanoutBacklogIsOverCap
    }

    /// Splits one ordered batch into the subscribers that run inline on the
    /// delivery lane and the ones whose handlers go to the fan-out lane. Both
    /// keep the batch's sequence order; `asynchronousFanout` already guarantees
    /// the bus has the lane.
    private func splitByDeliveryLane(
        _ deliveries: [(event: Event, subscribers: [Subscriber], bytes: Int)]
    ) -> (
        inline: [(event: Event, subscribers: [Subscriber], bytes: Int)],
        queued: [(event: Event, subscribers: [Subscriber], bytes: Int)]
    ) {
        var inline: [(event: Event, subscribers: [Subscriber], bytes: Int)] = []
        var queued: [(event: Event, subscribers: [Subscriber], bytes: Int)] = []
        for delivery in deliveries {
            let synchronous = delivery.subscribers.filter { !$0.asynchronous }
            let asynchronous = delivery.subscribers.filter { $0.asynchronous }
            if !synchronous.isEmpty {
                inline.append((delivery.event, synchronous, delivery.bytes))
            }
            if !asynchronous.isEmpty {
                queued.append((delivery.event, asynchronous, delivery.bytes))
            }
        }
        return (inline, queued)
    }

    private func deliver(
        _ deliveries: [(event: Event, subscribers: [Subscriber], bytes: Int)],
        skipUnsubscribed: Bool = false
    ) {
        for delivery in deliveries {
            for subscriber in delivery.subscribers {
                if skipUnsubscribed, !isSubscribed(subscriber.id) { continue }
                guard let mapped = subscriber.filter.map(delivery.event) else {
                    subscriber.onFilteredEvent(delivery.event.seq)
                    continue
                }
                subscriber.handler(mapped)
            }
        }
    }

    /// Admits one batch under the byte cap. Returns false when it was shed, so
    /// publishers and reserved commits share the same bound and a shed batch
    /// never inflates the backlog counters.
    private func reserveFanoutBatch(bytes: Int) -> Bool {
        pendingFanoutLock.lock()
        let wouldExceedBytes = pendingFanoutBytes > 0
            && pendingFanoutBytes + bytes > maxPendingFanoutBytes
        if wouldExceedBytes {
            shedFanoutBatches += 1
            pendingFanoutLock.unlock()
            return false
        }
        pendingFanoutBatches += 1
        pendingFanoutBytes += bytes
        pendingFanoutLock.unlock()
        return true
    }

    private func finishFanoutBatch(bytes: Int) {
        adjustFanoutBacklog(batches: -1, bytes: -bytes)
    }

    private func adjustFanoutBacklog(batches: Int, bytes: Int) {
        pendingFanoutLock.lock()
        pendingFanoutBatches += batches
        pendingFanoutBytes += bytes
        pendingFanoutLock.unlock()
    }

    private var fanoutBacklogIsOverCap: Bool {
        pendingFanoutLock.lock()
        defer { pendingFanoutLock.unlock() }
        return pendingFanoutBatches > maxPendingFanoutBatches
    }

    /// Bounded backpressure for publishers: once the fan-out backlog is over the
    /// cap, wait for it to drain so a slow subscriber cannot retain payloads
    /// without bound. The main thread never waits: freezing the UI until a
    /// subscriber returns is worse than letting the byte cap shed this batch.
    private func applyFanoutBackpressure() {
        guard DispatchQueue.getSpecific(key: deliveryQueueKey) == nil,
              DispatchQueue.getSpecific(key: fanoutQueueKey) == nil else { return }
        if Thread.isMainThread {
            pendingFanoutLock.lock()
            let schedule = !fanoutDrainScheduled
            fanoutDrainScheduled = true
            pendingFanoutLock.unlock()
            guard schedule else { return }
            fanoutDrainQueue.async { [self] in
                fanoutQueue.sync {}
                pendingFanoutLock.lock()
                fanoutDrainScheduled = false
                pendingFanoutLock.unlock()
            }
            return
        }
        fanoutQueue.sync {}
    }

    /// True while the subscription is still installed. A queued fan-out batch
    /// must not call a handler whose connection already unsubscribed.
    private func isSubscribed(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return subscribers[id] != nil
    }

    /// Drains callbacks already queued on the fan-out lane. A durable replay
    /// calls this before going live so a buffered live event cannot arrive
    /// after the switch and duplicate a replayed one.
    public func flushFanout() {
        guard asynchronousFanout || lock.withLock({ !replayGates.isEmpty }) else { return }
        precondition(DispatchQueue.getSpecific(key: deliveryQueueKey) == nil)
        if DispatchQueue.getSpecific(key: fanoutQueueKey) != nil { return }
        let replays = lock.withLock { replayGates.values.map(\.completion) }
        fanoutQueue.sync {}
        for replay in replays { replay.wait() }
    }

    /// Waits for queued fan-out work with a deadline. A stuck subscriber must
    /// not hold a disconnecting connection's teardown open forever.
    @discardableResult
    public func flushFanout(timeout: TimeInterval) -> Bool {
        guard asynchronousFanout || lock.withLock({ !replayGates.isEmpty }) else { return true }
        guard timeout > 0 else { return false }
        precondition(DispatchQueue.getSpecific(key: deliveryQueueKey) == nil)
        if DispatchQueue.getSpecific(key: fanoutQueueKey) != nil { return true }
        let deadline = DispatchTime.now() + timeout
        let replays = lock.withLock { replayGates.values.map(\.completion) }
        let group = DispatchGroup()
        group.enter()
        fanoutQueue.async { group.leave() }
        return ([group] + replays).allSatisfy { $0.wait(timeout: deadline) == .success }
    }

    @discardableResult
    private func publishSerialized(
        kind: RemoteCodeEventKind,
        payload: [String: JSONValue],
        payloadBytes: Int? = nil
    ) -> (seq: Int64, waitForFanout: Bool) {
        publishRawSerialized(kind: kind.rawValue, payload: .object(payload), payloadBytes: payloadBytes)
    }

    @discardableResult
    private func publishRawSerialized(
        kind: String,
        payload: JSONValue,
        payloadBytes: Int? = nil
    ) -> (seq: Int64, waitForFanout: Bool) {
        snapshotBarrierLock.lock()
        lock.lock()
        lastSeq += 1
        visibleSeq = lastSeq
        let ev = Event(seq: lastSeq, kind: kind, payload: payload, ts: clock().timeIntervalSince1970)
        domainRevisions = Self.revisions(after: ev, current: domainRevisions)
        advanceSnapshotStateRevisionLocked(after: ev)
        // The payload walk already ran off the lane; only the small envelope
        // arithmetic is left for the lock hold.
        let retainedBytes = payloadBytes.map {
            Self.retainedJSONByteCount(ev, payloadBytes: $0)
        }
        retainRecentOrStandIn(ev, knownBytes: retainedBytes)
        let subs = subscribersSnapshot
        let p = persister
        if p != nil, durableReplaySourceStorage != nil,
           !Self.liveOnlyStreamEventKinds.contains(kind) {
            pendingDurableSeqs.append(ev.seq)
        }
        let invalidateResumeRecord = takeResumeRecordInvalidationLocked(kind: kind)
        lock.unlock()
        snapshotBarrierLock.unlock()
        invalidateResumeRecord?()
        let waitForFanout = fanOut([(
            event: ev,
            subscribers: subs,
            bytes: payloadBytes ?? Self.roughJSONByteCount(ev.payload)
        )])
        p?(ev)
        return (ev.seq, waitForFanout)
    }

    public func reloadFromPersistence(lastSeq: Int64, recent: [Event]) {
        // --- snapshot under lock (cheap: set + closure capture) ---
        lock.lock()
        let knownSeqs = Set(self.recent.map(\.seq))
        let retain = shouldRetainRecentEvent  // capture while holding lock, same as publish()
        lock.unlock()

        // --- precompute off the lock (filter + byte-cost walk, no JSONEncoder) ---
        // `recent` is the caller-provided immutable parameter (no lock needed).
        // `knownSeqs` and `retain` are immutable snapshots captured under the lock above.
        // Events that arrive via publish() between the two lock regions are not in
        // `recent` at all and are handled correctly by the per-event path in publish().
        var newSizes: [Int64: Int] = [:]
        let candidates = recent.filter { ev in
            guard !knownSeqs.contains(ev.seq) else { return false }
            guard retain?(ev) ?? true else { return false }
            newSizes[ev.seq] = Self.retainedJSONByteCount(ev)
            return true
        }

        // --- assign under lock (cheap: dedup check, append, sort, byte-count, trim) ---
        // Re-check against the live self.recent to handle events that publish() may have
        // added between the two lock regions; sizes are already walked via newSizes.
        lock.lock()
        self.lastSeq = max(self.lastSeq, lastSeq)
        visibleSeq = max(visibleSeq, lastSeq)
        // Everything up to the persisted head is in the event log; reloaded
        // rows (oldest first) are below it and never count as ring coverage.
        raiseRingCoverageFloorLocked(to: lastSeq)
        snapshotStateRevision = max(snapshotStateRevision, self.lastSeq)
        snapshotFenceRevision = max(snapshotFenceRevision, self.lastSeq)
        let liveKnown = Set(self.recent.map(\.seq))
        for ev in candidates where !liveKnown.contains(ev.seq) {
            let bytes = newSizes[ev.seq] ?? 0
            guard recentLimit > 0, recentByteLimit > 0, bytes <= recentByteLimit else { continue }
            encodedSizeCache[ev.seq] = bytes
            self.recent.append(ev)
            self.recentBytes += bytes
        }
        self.recent = EventReplayRing(self.recent.sorted { $0.seq < $1.seq })
        for event in self.recent {
            domainRevisions = Self.revisions(after: event, current: domainRevisions)
        }
        trimRecent()
        lock.unlock()
    }

    @discardableResult
    public func subscribe(
        since: Int64?,
        filter: EventStreamFilter = .full,
        asynchronous: Bool = false,
        _ handler: @escaping (Event) -> Void
    ) -> UUID {
        let register = { [self] in
            installSubscriber(
                since: since ?? 0,
                detectExpiry: false,
                filter: filter,
                asynchronous: asynchronous,
                onFilteredEvent: { _ in },
                handler: handler
            )
        }
        let installed: SubscriptionInstall
        if asynchronousFanout, asynchronous {
            installed = onDeliveryLane { register().install }
            replayBacklog(
                installed,
                filter: filter,
                onFilteredEvent: { _ in },
                handler: handler,
                onReplayExpired: nil
            )
        } else {
            // Inline delivery: install and replay in one lane pass, so a
            // concurrent publisher cannot deliver a live event ahead of a
            // backlog the client has not seen yet.
            installed = onDeliveryLane {
                let installed = register().install
                replayBacklog(
                    installed,
                    filter: filter,
                    onFilteredEvent: { _ in },
                    handler: handler,
                    onReplayExpired: nil
                )
                return installed
            }
        }
        Self.notifySubscriberAdded()
        return installed.id
    }

    /// Installs a subscriber and reports an expired replay cursor before any
    /// future event can be delivered. The replayed backlog and the callback run
    /// ahead of every live event: on the delivery lane when the bus delivers
    /// inline, otherwise in slices on the fan-out lane behind a replay gate.
    @discardableResult
    public func subscribeDetectingReplayExpiry(
        since: Int64,
        filter: EventStreamFilter = .full,
        asynchronous: Bool = false,
        onReplayExpired: @escaping (SnapshotMetadata) -> Void,
        onFilteredEvent: @escaping (Int64) -> Void = { _ in },
        _ handler: @escaping (Event) -> Void
    ) -> UUID {
        let register = { [self] in
            installSubscriber(
                since: since,
                detectExpiry: true,
                filter: filter,
                asynchronous: asynchronous,
                onFilteredEvent: onFilteredEvent,
                handler: handler
            )
        }
        let registration: (
            install: SubscriptionInstall,
            replayExpired: Bool,
            metadata: SnapshotMetadata,
            cursor: Int64
        )
        let replay: (SubscriptionInstall, Bool, SnapshotMetadata) -> Void = { [self] install, expired, metadata in
            replayBacklog(
                install,
                filter: filter,
                onFilteredEvent: onFilteredEvent,
                handler: handler,
                onReplayExpired: expired ? { onReplayExpired(metadata) } : nil
            )
        }
        if asynchronousFanout, asynchronous {
            registration = onDeliveryLane { register() }
            replay(registration.install, registration.replayExpired, registration.metadata)
        } else {
            // Inline delivery: install and replay in one lane pass so the
            // reanchor callback and the backlog run before any live event.
            registration = onDeliveryLane {
                let registration = register()
                replay(registration.install, registration.replayExpired, registration.metadata)
                return registration
            }
        }
        Self.notifySubscriberAdded()
        return registration.install.id
    }

    /// Atomically captures the current sequence and installs a live subscriber.
    /// Callers that must recover durable state through the captured cursor can do
    /// that work after registration without relying on the bounded recent ring to
    /// bridge a cursor-to-subscribe race.
    public func subscribeFromCurrent(
        filter: EventStreamFilter = .full,
        _ handler: @escaping (Event) -> Void
    ) -> (id: UUID, cursor: Int64) {
        let register = { [self] in
            let registration = installSubscriber(
                since: 0,
                detectExpiry: false,
                fromCurrent: true,
                filter: filter,
                asynchronous: false,
                onFilteredEvent: { _ in },
                handler: handler
            )
            if registration.install.gate != nil {
                replayBacklog(registration.install, filter: filter, onFilteredEvent: { _ in },
                              handler: handler, onReplayExpired: nil)
            }
            return (id: registration.install.id, cursor: registration.cursor)
        }
        let registered: (id: UUID, cursor: Int64)
        if DispatchQueue.getSpecific(key: deliveryQueueKey) != nil {
            registered = register()
        } else {
            registered = deliveryQueue.sync(execute: register)
        }
        Self.notifySubscriberAdded()
        return registered
    }

    private struct SubscriptionInstall {
        let id: UUID
        /// Raw retained events after the cursor; mapped by the replay step.
        let backlog: [Event]
        /// Non-nil when live events must wait for an off-lane replay.
        let gate: SubscriptionReplayGate?
        let proofs: [Int64: ReceiptProof]
        let inline: Bool
    }

    /// One lock hold: captures the replay backlog and metadata, then installs the
    /// subscriber. Live events that arrive afterwards are either gated or see the
    /// installed subscriber directly; nothing published before the install can
    /// reach it, because the fan-out batch captured its subscriber snapshot first.
    private func installSubscriber(
        since rawSince: Int64,
        detectExpiry: Bool,
        fromCurrent: Bool = false,
        filter: EventStreamFilter,
        asynchronous: Bool,
        onFilteredEvent: @escaping (Int64) -> Void,
        handler: @escaping (Event) -> Void
    ) -> (
        install: SubscriptionInstall,
        replayExpired: Bool,
        metadata: SnapshotMetadata,
        cursor: Int64
    ) {
        lock.lock()
        if detectExpiry, !pendingReceipts.isEmpty { visibleSeq = lastSeq }
        let metadata = snapshotMetadataLocked()
        let replayExpired = detectExpiry && rawSince < replayFloorLocked()
        let cursor: Int64
        if fromCurrent {
            cursor = pendingReceipts.keys.min().map { min(visibleSeq, $0 - 1) } ?? visibleSeq
        } else {
            cursor = replayExpired ? visibleSeq : rawSince
        }
        let proofs = pendingReceipts.filter { $0.key > cursor }
        var backlog = recent.filter { $0.seq > cursor }
        if !proofs.isEmpty {
            backlog.append(contentsOf: proofs.values.map(\.reserved))
            backlog.sort { $0.seq < $1.seq }
        }
        let id = UUID()
        let gate: SubscriptionReplayGate?
        // An expired cursor reanchors the client's watermark from `onReplayExpired`
        // before anything live may be enqueued, so it needs the gate even with an
        // empty backlog.
        if (asynchronousFanout && asynchronous && (replayExpired || !backlog.isEmpty)) || !proofs.isEmpty {
            let replayGate = SubscriptionReplayGate(
                bus: self,
                handler: handler,
                onFilteredEvent: onFilteredEvent
            )
            gate = replayGate
            replayGates[id] = replayGate
            subscribers[id] = Subscriber(
                id: id,
                filter: filter,
                asynchronous: asynchronous,
                onFilteredEvent: { replayGate.receive(.filtered($0)) },
                handler: { replayGate.receive(.event($0)) }
            )
        } else {
            gate = nil
            subscribers[id] = Subscriber(
                id: id,
                filter: filter,
                asynchronous: asynchronous,
                onFilteredEvent: onFilteredEvent,
                handler: handler
            )
        }
        subscribersSnapshot = Array(subscribers.values)
        lock.unlock()
        return (
            SubscriptionInstall(id: id, backlog: backlog, gate: gate, proofs: proofs,
                                inline: !asynchronousFanout || !asynchronous),
            replayExpired,
            metadata,
            cursor
        )
    }

    /// Delivers the captured backlog and then goes live. Without a gate this runs
    /// inline (same lane and order as before). With a gate the backlog is mapped
    /// and delivered in slices on the fan-out lane while live events buffer in
    /// the gate: the delivery lane never waits for a replay, and every handler
    /// call for this bus stays serialized with live fan-out.
    private func replayBacklog(
        _ install: SubscriptionInstall,
        filter: EventStreamFilter,
        onFilteredEvent: @escaping (Int64) -> Void,
        handler: @escaping (Event) -> Void,
        onReplayExpired: (() -> Void)?
    ) {
        guard let gate = install.gate else {
            onReplayExpired?()
            for event in install.backlog {
                guard let mapped = filter.map(event) else {
                    onFilteredEvent(event.seq)
                    continue
                }
                handler(mapped)
            }
            return
        }
        onReplayExpired?()
        gate.completion.enter()
        enqueueReplaySlice(install, gate: gate, start: install.backlog.startIndex)
    }

    private func enqueueReplaySlice(_ install: SubscriptionInstall, gate: SubscriptionReplayGate, start: Int) {
        fanoutQueue.async { [self] in
            let end = min(start + SubscriptionReplayGate.replaySliceSize, install.backlog.endIndex)
            let deliverSlice = { [self] in
                guard let filter = currentSubscriberFilter(install.id) else { return false }
                guard start < end else { return !gate.finishReplaySlice() }
                let items: [SubscriptionReplayGate.Item] = install.backlog[start..<end].compactMap { event in
                    let confirmed: Event
                    if let proof = install.proofs[event.seq] {
                        guard let committed = lock.withLock({ proof.committed }) else { return nil }
                        confirmed = committed
                    } else {
                        confirmed = event
                    }
                    return filter.map(confirmed).map(SubscriptionReplayGate.Item.event) ?? .filtered(confirmed.seq)
                }
                gate.deliverReplaySlice(items)
                return true
            }
            if install.inline ? deliveryQueue.sync(execute: deliverSlice) : deliverSlice() {
                enqueueReplaySlice(install, gate: gate, start: end)
                return
            }
            releaseReplayGate(install.id, gate)
            gate.completion.leave()
        }
    }

    private func releaseReplayGate(_ id: UUID, _ gate: SubscriptionReplayGate) {
        lock.lock()
        if let stored = replayGates[id], stored === gate {
            replayGates.removeValue(forKey: id)
        }
        lock.unlock()
    }

    /// Filter currently installed for `id`, or nil once it unsubscribed.
    private func currentSubscriberFilter(_ id: UUID) -> EventStreamFilter? {
        lock.lock(); defer { lock.unlock() }
        return subscribers[id]?.filter
    }

    /// Runs `work` on the delivery lane, direct when the caller already owns it.
    private func onDeliveryLane<Value>(_ work: () -> Value) -> Value {
        if DispatchQueue.getSpecific(key: deliveryQueueKey) != nil {
            return work()
        }
        return deliveryQueue.sync(execute: work)
    }

    private static func notifySubscriberAdded() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: subscriberAddedNotification, object: nil)
        }
    }

    public func unsubscribe(_ id: UUID) {
        if DispatchQueue.getSpecific(key: deliveryQueueKey) != nil {
            unsubscribeSerialized(id)
        } else {
            deliveryQueue.sync { unsubscribeSerialized(id) }
        }
    }

    /// Mid-session interest update: replace the subscriber filter without
    /// reconnecting. No-op when the id is unknown (fail open).
    public func updateSubscriberFilter(_ id: UUID, filter: EventStreamFilter) {
        if DispatchQueue.getSpecific(key: deliveryQueueKey) != nil {
            updateSubscriberFilterSerialized(id, filter: filter)
        } else {
            deliveryQueue.sync { updateSubscriberFilterSerialized(id, filter: filter) }
        }
    }

    private func updateSubscriberFilterSerialized(_ id: UUID, filter: EventStreamFilter) {
        lock.lock()
        guard var sub = subscribers[id] else {
            lock.unlock()
            return
        }
        sub.filter = filter
        subscribers[id] = sub
        subscribersSnapshot = Array(subscribers.values)
        lock.unlock()
    }

    private func unsubscribeSerialized(_ id: UUID) {
        lock.lock()
        subscribers.removeValue(forKey: id)
        let gate = replayGates.removeValue(forKey: id)
        subscribersSnapshot = Array(subscribers.values)
        lock.unlock()
        // A replay still streaming this subscription's backlog must not deliver
        // events for a connection that already went away.
        gate?.cancel()
    }

    public func snapshot() -> (lastSeq: Int64, recent: [Event]) {
        lock.lock(); defer { lock.unlock() }
        return (visibleSeq, Array(recent))
    }

    /// Cheap counters for `/v1/health` and readiness probes.
    ///
    /// Avoids re-encoding every retained event on the health path (which used
    /// to allocate under concurrent HTTP load). Uses the same `recentBytes`
    /// ring accounting publish already maintains.
    public func healthCounters() -> (
        lastSeq: Int64,
        retainedCount: Int,
        retainedBytes: Int,
        oldestRetainedSeq: Int64
    ) {
        lock.lock(); defer { lock.unlock() }
        return (visibleSeq, recent.count, recentBytes, recent.first?.seq ?? 0)
    }

    public func snapshotMetadata() -> SnapshotMetadata {
        lock.lock(); defer { lock.unlock() }
        return snapshotMetadataLocked()
    }

    public func withSnapshotBarrier<Value>(
        _ readState: () throws -> Value
    ) rethrows -> SnapshotBarrierResult<Value> {
        snapshotBarrierLock.lock()
        defer { snapshotBarrierLock.unlock() }
        let state = try readState()
        lock.lock()
        let metadata = snapshotMetadataLocked()
        lock.unlock()
        return SnapshotBarrierResult(state: state, metadata: metadata)
    }

    public func recentEvents(since: Int64, maxBytes: Int?) -> RecentEventsResult {
        // Keep ring selection and encoded-size cache access under one lock.
        // encodedSize(_:) populates a shared dictionary that publish/trim also mutate.
        lock.lock(); defer { lock.unlock() }
        let currentLastSeq = visibleSeq
        let candidates = recent.filter { $0.seq > since }
        let replayFloor = replayFloorLocked()
        let replayExpired = since < replayFloor

        guard let maxBytes, maxBytes > 0 else {
            return RecentEventsResult(lastSeq: currentLastSeq,
                                      events: candidates,
                                      truncated: replayExpired,
                                      requiresBaseline: replayExpired)
        }

        var selected: [Event] = []
        var used = 0
        var truncated = replayExpired
        for event in candidates {
            let size = encodedSize(event)
            if used + size > maxBytes {
                truncated = true
                break
            }
            selected.append(event)
            used += size
        }
        return RecentEventsResult(lastSeq: currentLastSeq,
                                  events: selected,
                                  truncated: truncated,
                                  requiresBaseline: truncated)
    }

    private func snapshotMetadataLocked() -> SnapshotMetadata {
        let replayFloor = replayFloorLocked()
        return SnapshotMetadata(
            sequence: visibleSeq,
            oldestReplaySequence: replayFloor < visibleSeq ? replayFloor + 1 : visibleSeq,
            domainRevisions: domainRevisions,
            stateRevision: snapshotStateRevision,
            fenceRevision: snapshotFenceRevision
        )
    }

    private func advanceSnapshotStateRevisionLocked(after event: Event) {
        guard !Self.liveOnlyStreamEventKinds.contains(event.kind) else { return }
        snapshotStateRevision = max(snapshotStateRevision, event.seq)
        guard !Self.snapshotFenceIdempotentKinds.contains(event.kind) else { return }
        snapshotFenceRevision = max(snapshotFenceRevision, event.seq)
    }

    /// Oldest cursor that can reach the visible head through retained events.
    private func replayFloorLocked() -> Int64 {
        var floor = visibleSeq
        for event in recent.reversed() {
            if event.seq > floor { continue }
            guard event.seq == floor else { break }
            guard floor > 0 else { break }
            floor -= 1
        }
        return floor
    }

    // MARK: - C8 durable replay

    /// Kinds the event log never stores: the live-only stream kinds plus the
    /// `surface.output.summary` ring stand-in. A lost one cannot be replayed,
    /// so durable replay reports its stream as a `StreamGap` instead.
    static let replayOnlyKinds: Set<String> = liveOnlyStreamEventKinds
        .union([RemoteCodeEventKind.surfaceOutputSummary.rawValue])

    /// Stream whose replay-only events were lost before a cursor caught up.
    public struct StreamGap: Equatable, Sendable {
        public enum Stream: Hashable, Sendable {
            /// `agent.item.delta` / `agent.item.progress`: refetch the thread tail.
            case thread(String)
            /// `surface.output` (or its summary stand-in): refetch the terminal.
            case surface(String)
        }

        public let stream: Stream
        /// The client's cursor: events after it may be missing for this stream.
        public let sinceSequence: Int64
        /// Newest lost (or, once a stream has a gap, skipped) event of this stream.
        public let throughSequence: Int64

        /// A stand-in for the lost events, so a subscriber filter can decide
        /// whether this socket would have carried them.
        var representativeEvent: Event {
            switch stream {
            case .thread(let id):
                return Event(seq: throughSequence, kind: RemoteCodeEventKind.agentItemDelta.rawValue,
                             payload: .object(["thread_id": .string(id)]), ts: 0)
            case .surface(let id):
                return Event(seq: throughSequence, kind: RemoteCodeEventKind.surfaceOutput.rawValue,
                             payload: .object(["surface_id": .string(id)]), ts: 0)
            }
        }
    }

    /// One page from the durable event log: durable events with seq in
    /// `(after, through]`, oldest first. `anchored` is false when no row with
    /// seq <= `after` is left, so retention may have pruned events after it.
    public struct DurableReplaySourcePage: Sendable {
        public let events: [Event]
        public let anchored: Bool

        public init(events: [Event], anchored: Bool) {
            self.events = events
            self.anchored = anchored
        }
    }

    /// The event log on a read-only connection.
    public struct DurableReplaySource: Sendable {
        /// `(after, through, limit)`: one page of durable events.
        public var page: @Sendable (Int64, Int64, Int) throws -> DurableReplaySourcePage
        /// `(after, through, rowLimit)`: the oldest stored rows in the range
        /// (at most `rowLimit`) and their kind + payload bytes; `anchored` as
        /// for a page (false: retention may have pruned past `after`).
        public var estimate: @Sendable (Int64, Int64, Int) throws -> (rows: Int, bytes: Int, anchored: Bool)

        public init(
            page: @escaping @Sendable (Int64, Int64, Int) throws -> DurableReplaySourcePage,
            estimate: @escaping @Sendable (Int64, Int64, Int) throws -> (rows: Int, bytes: Int, anchored: Bool)
        ) {
            self.page = page
            self.estimate = estimate
        }
    }

    /// Envelope bytes a replayed event frame adds to its kind and payload
    /// (measured: about 195 per frame on the C8 receipt workload).
    static let replayFrameOverheadBytes = 200

    /// What the previous process left for cursors from its boot epoch
    /// (written only after a clean, fully flushed shutdown).
    public struct PreviousBootReplay: Equatable, Sendable {
        public let bootEpoch: UInt64
        /// Last seq the previous boot published. This boot starts above it.
        public let highWater: Int64
        /// Replay-only events of the previous boot are all gone after a
        /// restart: the newest one per stream.
        public let lostStreams: [StreamGap.Stream: Int64]
        /// A cursor below this cannot be served (dropped ledger entries or
        /// event-log holes in the previous boot).
        public let minimumCursor: Int64

        public init(
            bootEpoch: UInt64,
            highWater: Int64,
            lostStreams: [StreamGap.Stream: Int64],
            minimumCursor: Int64
        ) {
            self.bootEpoch = bootEpoch
            self.highWater = highWater
            self.lostStreams = lostStreams
            self.minimumCursor = minimumCursor
        }
    }

    public struct DurableReplayPlan: Sendable {
        public enum Outcome: Equatable, Sendable {
            /// The cursor is at the head: nothing to replay.
            case live
            /// Replay the event log for `(since, durableThrough]`, then
            /// `ringBacklog`, then report `streamGaps`.
            case replay
            /// The cursor cannot be served: the client needs a baseline.
            case baselineRequired
        }

        public let outcome: Outcome
        public let since: Int64
        /// `lastSeq` when the plan was taken. Live delivery starts after it.
        public let head: Int64
        /// Event-log range is `(since, durableThrough]`; equal to `since`
        /// when the ring alone covers the cursor.
        public let durableThrough: Int64
        /// Ring events in `(durableThrough, head]`, unfiltered, oldest first.
        public let ringBacklog: [Event]
        public let streamGaps: [StreamGap]
        public let metadata: SnapshotMetadata
    }

    /// Wires the read side of the event log. Setting it (re)starts durable
    /// tracking: anything published before is treated as possibly missing.
    public var durableReplaySource: DurableReplaySource? {
        get {
            lock.lock(); defer { lock.unlock() }
            return durableReplaySourceStorage
        }
        set {
            lock.lock(); defer { lock.unlock() }
            durableReplaySourceStorage = newValue
            pendingDurableSeqs.removeAll()
            pendingDurableHead = 0
            acknowledgedDurableSeqs.removeAll()
            durableHoleFloor = max(durableHoleFloor, lastSeq)
        }
    }

    /// The event-log writer reports a finished batch. Failed rows are not in
    /// the log, so no cursor below them can use durable replay.
    public func acknowledgeDurablePersistence(sequences: [Int64], succeeded: Bool) {
        guard !sequences.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        if !succeeded, let newest = sequences.max() {
            durableHoleFloor = max(durableHoleFloor, newest)
        }
        acknowledgedDurableSeqs.formUnion(sequences)
        while pendingDurableHead < pendingDurableSeqs.count,
              acknowledgedDurableSeqs.remove(pendingDurableSeqs[pendingDurableHead]) != nil {
            pendingDurableHead += 1
        }
        if pendingDurableHead > 1_024, pendingDurableHead * 2 > pendingDurableSeqs.count {
            pendingDurableSeqs.removeFirst(pendingDurableHead)
            pendingDurableHead = 0
        }
    }

    /// Every durable event with seq <= this is in the event log.
    private func persistedThroughLocked() -> Int64 {
        pendingDurableHead < pendingDurableSeqs.count
            ? pendingDurableSeqs[pendingDurableHead] - 1
            : lastSeq
    }

    /// State the next boot needs to serve this boot's cursors. Nil while
    /// durable writes are still pending (the log is not complete yet).
    public func durableResumeState() -> PreviousBootReplay? {
        lock.lock(); defer { lock.unlock() }
        guard pendingReceipts.isEmpty, durableReplaySourceStorage != nil,
              persistedThroughLocked() >= lastSeq else { return nil }
        // After a restart the ring is gone too: every replay-only event of
        // this boot is lost, not only the ones the ring already dropped.
        var streams = lostStreams
        for event in recent where Self.replayOnlyKinds.contains(event.kind) {
            guard let stream = Self.replayStream(of: event) else { continue }
            streams[stream] = max(streams[stream] ?? 0, event.seq)
        }
        var minimumCursor = max(lostStreamsOverflowFloor, durableHoleFloor)
        if streams.count > Self.lostStreamLedgerLimit {
            let kept = streams.sorted { $0.value > $1.value }.prefix(Self.lostStreamLedgerLimit)
            let droppedNewest = streams.values.sorted(by: >)
                .dropFirst(Self.lostStreamLedgerLimit).first ?? 0
            minimumCursor = max(minimumCursor, droppedNewest)
            streams = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        return PreviousBootReplay(
            bootEpoch: 0,
            highWater: lastSeq,
            lostStreams: streams,
            minimumCursor: minimumCursor
        )
    }

    /// Arms `invalidate` to run once if any non-diagnostic event is published
    /// after the quit recorded its resume state.
    public func sealDurableResume(invalidate: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        resumeRecordInvalidation = invalidate
    }

    private func takeResumeRecordInvalidationLocked(kind: String) -> (() -> Void)? {
        guard let invalidate = resumeRecordInvalidation,
              !kind.hasPrefix("diagnostic.") else { return nil }
        resumeRecordInvalidation = nil
        return invalidate
    }

    /// Installs what the previous clean boot left. This boot's sequence
    /// continues above its high water, so no seq a client saw is reused.
    public func installPreviousBootReplay(_ previous: PreviousBootReplay) {
        lock.lock(); defer { lock.unlock() }
        lastSeq = max(lastSeq, previous.highWater)
        visibleSeq = max(visibleSeq, previous.highWater)
        snapshotStateRevision = max(snapshotStateRevision, lastSeq)
        snapshotFenceRevision = max(snapshotFenceRevision, lastSeq)
        raiseRingCoverageFloorLocked(to: lastSeq)
        previousBootReplayStorage = previous
    }

    public var previousBootReplay: PreviousBootReplay? {
        lock.lock(); defer { lock.unlock() }
        return previousBootReplayStorage
    }

#if DEBUG
    /// Test seam: the shared bus outlives a test that installed a record.
    public func clearPreviousBootReplayForTesting() {
        lock.lock(); defer { lock.unlock() }
        previousBootReplayStorage = nil
    }
#endif

    /// Plans a durable replay from `since`. `previousBoot` marks a cursor
    /// accepted from the previous boot epoch. `allowEventLog` is false for a
    /// cursor whose boot is unproven: only the ring may serve it.
    public func durableReplayPlan(
        since: Int64,
        previousBoot: Bool = false,
        allowEventLog: Bool = true
    ) -> DurableReplayPlan {
        lock.lock(); defer { lock.unlock() }
        return durableReplayPlanLocked(since: since, previousBoot: previousBoot, allowEventLog: allowEventLog)
    }

    private func durableReplayPlanLocked(
        since: Int64,
        previousBoot: Bool,
        allowEventLog: Bool
    ) -> DurableReplayPlan {
        let metadata = snapshotMetadataLocked()
        let head = visibleSeq
        func plan(
            _ outcome: DurableReplayPlan.Outcome,
            durableThrough: Int64 = since,
            ringBacklog: [Event] = [],
            gaps: [StreamGap] = []
        ) -> DurableReplayPlan {
            DurableReplayPlan(
                outcome: outcome,
                since: since,
                head: head,
                durableThrough: durableThrough,
                ringBacklog: ringBacklog,
                streamGaps: gaps,
                metadata: metadata
            )
        }
        guard since >= 0 else { return plan(.baselineRequired) }
        guard since < head else { return plan(.live) }
        if pendingReceipts.keys.contains(where: { $0 > since && $0 <= head }) || ringCoverageFloor > head {
            return plan(.baselineRequired)
        }
        var lost: [StreamGap.Stream: Int64] = [:]
        for (stream, seq) in lostStreams where seq > since {
            lost[stream] = seq
        }
        if previousBoot {
            guard let previous = previousBootReplayStorage,
                  since >= previous.minimumCursor,
                  since <= previous.highWater else {
                return plan(.baselineRequired)
            }
            for (stream, seq) in previous.lostStreams where seq > since {
                lost[stream] = max(lost[stream] ?? 0, seq)
            }
        }
        if since < lostStreamsOverflowFloor { return plan(.baselineRequired) }
        let durableThrough: Int64
        if since >= ringCoverageFloor {
            durableThrough = since
        } else {
            // since == 0 is a client with no state: it needs the baseline
            // whatever the log holds, so no log read is spent on it.
            guard allowEventLog, since > 0,
                  durableReplaySourceStorage != nil,
                  since >= durableHoleFloor,
                  persistedThroughLocked() >= ringCoverageFloor else {
                return plan(.baselineRequired)
            }
            durableThrough = ringCoverageFloor
        }
        var backlog: [Event] = []
        for event in recent where event.seq > durableThrough && event.seq <= head {
            // A stream that already has a gap is refetched whole by the client,
            // so its later replay-only events would only be resent bytes.
            if Self.replayOnlyKinds.contains(event.kind),
               let stream = Self.replayStream(of: event),
               let lostThrough = lost[stream] {
                lost[stream] = max(lostThrough, event.seq)
                continue
            }
            backlog.append(event)
        }
        let gaps = lost
            .map { StreamGap(stream: $0.key, sinceSequence: since, throughSequence: $0.value) }
            .sorted { $0.throughSequence < $1.throughSequence }
        return plan(.replay, durableThrough: durableThrough, ringBacklog: backlog, gaps: gaps)
    }

    /// Result of one bounded durable page.
    public struct DurableReplayPage: Sendable {
        public let events: [Event]
        /// Highest seq this page accounts for (the next `after`).
        public let coveredThrough: Int64
        public let complete: Bool
    }

    /// Reads event-log events in `(after, through]` up to `maxBytes`
    /// (always at least one event, so paging progresses). Nil when there is
    /// no source, the read failed, or retention pruned past `after`.
    public func readDurableReplayPage(
        after: Int64,
        through: Int64,
        maxBytes: Int,
        rowLimit: Int = 256
    ) -> DurableReplayPage? {
        guard after < through else {
            return DurableReplayPage(events: [], coveredThrough: through, complete: true)
        }
        guard let source = durableReplaySource,
              let page = try? source.page(after, through, max(1, rowLimit)),
              page.anchored else { return nil }
        var selected: [Event] = []
        var used = 0
        for event in page.events where event.seq > after && event.seq <= through {
            let size = Self.retainedJSONByteCount(event)
            if !selected.isEmpty, used + size > maxBytes {
                return DurableReplayPage(
                    events: selected,
                    coveredThrough: selected[selected.count - 1].seq,
                    complete: false
                )
            }
            selected.append(event)
            used += size
        }
        if page.events.count >= max(1, rowLimit), let last = selected.last {
            return DurableReplayPage(events: selected, coveredThrough: last.seq, complete: false)
        }
        return DurableReplayPage(events: selected, coveredThrough: through, complete: true)
    }

    /// Estimated wire bytes of the event-log part of `plan` plus its ring
    /// backlog, counting at most `rowLimit` log rows. Nil when the plan
    /// needs no event log (the ring alone covers the cursor, as for any
    /// client), the estimate cannot be read, or the log no longer reaches
    /// the cursor.
    public func estimatedDurableReplayBytes(_ plan: DurableReplayPlan, rowLimit: Int = .max) -> Int? {
        guard plan.outcome == .replay, plan.durableThrough > plan.since,
              let source = durableReplaySource,
              let stored = try? source.estimate(plan.since, plan.durableThrough, rowLimit),
              stored.anchored else { return nil }
        let ring = plan.ringBacklog.reduce(0) {
            $0 + Self.retainedJSONByteCount($1) + Self.replayFrameOverheadBytes
        }
        return stored.bytes + stored.rows * Self.replayFrameOverheadBytes + ring
    }

    /// True when the plan replays from the event log and that replay is
    /// estimated to cost more than `maxBytes` (or cannot be estimated): a
    /// baseline is then the cheaper honest answer. Every row costs at least
    /// `replayFrameOverheadBytes`, so the estimate stops reading one row past
    /// the most the budget can hold.
    public func durableReplayExceedsBudget(_ plan: DurableReplayPlan, maxBytes: Int) -> Bool {
        guard plan.outcome == .replay, plan.durableThrough > plan.since else { return false }
        let rowLimit = max(0, maxBytes) / Self.replayFrameOverheadBytes + 1
        guard let estimate = estimatedDurableReplayBytes(plan, rowLimit: rowLimit) else { return true }
        return estimate > maxBytes
    }

    /// Durable `events.recent`: event-log events, then ring events, one page
    /// within `maxBytes`. `truncated` means more pages follow from the last
    /// returned seq; `requiresBaseline` only when the cursor cannot be served.
    public func durableRecentEvents(
        since: Int64,
        maxBytes: Int?,
        previousBoot: Bool = false,
        allowEventLog: Bool = true,
        replayBudgetBytes: Int = DurableReplayContract.maximumReplayBytes
    ) -> (result: RecentEventsResult, streamGaps: [StreamGap]) {
        let plan = durableReplayPlan(since: since, previousBoot: previousBoot, allowEventLog: allowEventLog)
        let budget = (maxBytes ?? 0) > 0 ? maxBytes! : Int.max
        switch plan.outcome {
        case .live:
            return (RecentEventsResult(lastSeq: plan.head, events: [], truncated: false,
                                       requiresBaseline: false), [])
        case .baselineRequired:
            return (RecentEventsResult(lastSeq: plan.head, events: [], truncated: true,
                                       requiresBaseline: true), [])
        case .replay:
            break
        }
        var events: [Event] = []
        var used = 0
        if plan.durableThrough > since {
            guard !durableReplayExceedsBudget(plan, maxBytes: replayBudgetBytes),
                  let page = readDurableReplayPage(
                after: since, through: plan.durableThrough, maxBytes: budget
            ) else {
                return (RecentEventsResult(lastSeq: plan.head, events: [], truncated: true,
                                           requiresBaseline: true), [])
            }
            events = page.events
            used = page.events.reduce(0) { $0 + Self.retainedJSONByteCount($1) }
            if !page.complete {
                return (RecentEventsResult(lastSeq: plan.head, events: events, truncated: true,
                                           requiresBaseline: false), plan.streamGaps)
            }
        }
        for event in plan.ringBacklog {
            let size = Self.retainedJSONByteCount(event)
            if !events.isEmpty, used + size > budget {
                return (RecentEventsResult(lastSeq: plan.head, events: events, truncated: true,
                                           requiresBaseline: false), plan.streamGaps)
            }
            events.append(event)
            used += size
        }
        return (RecentEventsResult(lastSeq: plan.head, events: events, truncated: false,
                                   requiresBaseline: false), plan.streamGaps)
    }

    /// Subscribes for a durable replay. The subscriber buffers live events
    /// until `DurableReplaySubscription.goLive` so the caller can stream the
    /// backlog outside the delivery queue first.
    public func subscribeDurableReplay(
        since: Int64,
        previousBoot: Bool = false,
        allowEventLog: Bool = true,
        filter: EventStreamFilter = .full
    ) -> DurableReplaySubscription {
        let register = { [self] () -> DurableReplaySubscription in
            lock.lock()
            // The subscriber was not present at reservation. Reanchor instead
            // of promising a replay that depends on an unfinished transaction.
            if !pendingReceipts.isEmpty { visibleSeq = lastSeq }
            let plan = durableReplayPlanLocked(
                since: since,
                previousBoot: previousBoot,
                allowEventLog: allowEventLog
            )
            let id = UUID()
            let subscription = DurableReplaySubscription(id: id, plan: plan, bus: self)
            subscribers[id] = Subscriber(
                id: id,
                filter: filter,
                // Network transport: live frames buffer here rather than on
                // the delivery lane.
                asynchronous: true,
                onFilteredEvent: { [weak subscription] seq in subscription?.receive(.filtered(seq)) },
                handler: { [weak subscription] event in subscription?.receive(.event(event)) }
            )
            subscribersSnapshot = Array(subscribers.values)
            lock.unlock()
            Self.notifySubscriberAdded()
            return subscription
        }
        if DispatchQueue.getSpecific(key: deliveryQueueKey) != nil {
            return register()
        }
        return deliveryQueue.sync(execute: register)
    }

    /// Maps a replayed event through the subscriber's current filter.
    func mapForSubscriber(_ id: UUID, _ event: Event) -> Event? {
        lock.lock()
        let filter = subscribers[id]?.filter
        lock.unlock()
        return (filter ?? .full).map(event)
    }

    private static func replayStream(of event: Event) -> StreamGap.Stream? {
        guard case .object(let payload) = event.payload else { return nil }
        switch event.kind {
        case RemoteCodeEventKind.agentItemDelta.rawValue,
             RemoteCodeEventKind.agentItemProgress.rawValue:
            guard let thread = payload["thread_id"]?.stringValue, !thread.isEmpty else { return nil }
            return .thread(thread)
        case RemoteCodeEventKind.surfaceOutput.rawValue,
             RemoteCodeEventKind.surfaceOutputSummary.rawValue:
            guard let surface = payload["surface_id"]?.stringValue, !surface.isEmpty else { return nil }
            return .surface(surface)
        default:
            // agent.provider_runtime.event is diagnostics only.
            return nil
        }
    }

    private func recordLostReplayOnlyLocked(_ event: Event) {
        guard let stream = Self.replayStream(of: event) else { return }
        lostStreams[stream] = max(lostStreams[stream] ?? 0, event.seq)
        guard lostStreams.count > Self.lostStreamLedgerLimit,
              let oldest = lostStreams.min(by: { $0.value < $1.value }) else { return }
        lostStreams.removeValue(forKey: oldest.key)
        lostStreamsOverflowFloor = max(lostStreamsOverflowFloor, oldest.value)
    }

    /// Moves ring coverage up; replay-only ring events it passes are lost to
    /// replay from then on, so they enter the ledger.
    private func raiseRingCoverageFloorLocked(to floor: Int64) {
        guard floor > ringCoverageFloor else { return }
        for event in recent
        where event.seq > ringCoverageFloor && event.seq <= floor
            && Self.replayOnlyKinds.contains(event.kind) {
            recordLostReplayOnlyLocked(event)
        }
        ringCoverageFloor = floor
    }

    private static func revisions(
        after event: Event,
        current: ConnectionDomainRevisions
    ) -> ConnectionDomainRevisions {
        let kind = event.kind
        let shell = kind.hasPrefix("workspace.")
            || kind.hasPrefix("window.")
            || kind.hasPrefix("pane.")
            || kind == "settings.updated"
        let surfaces = kind.hasPrefix("surface.") || kind.hasPrefix("pane.")
        let agentThreads = kind.hasPrefix("agent.")
            && !agentThreadsRevisionExemptKinds.contains(kind)
        let browser = kind.hasPrefix("browser.") || kind == "surface.browser"
        let files = kind.hasPrefix("files.") || kind.hasPrefix("fs.")
        return ConnectionDomainRevisions(
            shell: shell ? max(current.shell, event.seq) : current.shell,
            surfaces: surfaces ? max(current.surfaces, event.seq) : current.surfaces,
            agentThreads: agentThreads ? max(current.agentThreads, event.seq) : current.agentThreads,
            browser: browser ? max(current.browser, event.seq) : current.browser,
            files: files ? max(current.files, event.seq) : current.files
        )
    }

    private func retainRecentOrStandIn(_ ev: Event, knownBytes: Int? = nil) {
        if shouldRetainRecentEvent?(ev) ?? true {
            if let knownBytes { encodedSizeCache[ev.seq] = knownBytes }
            retainRecent(ev)
        } else if let standIn = recentReplayStandIn?(ev), standIn.seq == ev.seq {
            retainRecent(standIn)
        } else if Self.replayOnlyKinds.contains(ev.kind) {
            recordLostReplayOnlyLocked(ev)
        } else {
            // A durable event outside the ring: only the event log has it.
            raiseRingCoverageFloorLocked(to: ev.seq)
        }
    }

    private func retainRecent(_ ev: Event) {
        let bytes = encodedSize(ev)
        guard recentLimit > 0, recentByteLimit > 0 else {
            if Self.replayOnlyKinds.contains(ev.kind) {
                recordLostReplayOnlyLocked(ev)
            } else {
                raiseRingCoverageFloorLocked(to: ev.seq)
            }
            return
        }
        // Single frame larger than the whole recent window: reclaim everything
        // older and still admit the newest event so replay keeps progressing.
        if bytes > recentByteLimit {
            raiseRingCoverageFloorLocked(to: ev.seq - 1)
            recent.removeAll()
            recentBytes = 0
            encodedCache.removeAll(keepingCapacity: true)
            encodedSizeCache.removeAll(keepingCapacity: true)
            recent.append(ev)
            recentBytes = bytes
            encodedSizeCache[ev.seq] = bytes
            return
        }
        recent.append(ev)
        recentBytes += bytes
        trimRecent()
    }

    private func trimRecent() {
        while recent.count > recentLimit || recentBytes > recentByteLimit {
            guard !recent.isEmpty else {
                recentBytes = 0
                return
            }
            let removed = recent.removeFirst()
            if Self.replayOnlyKinds.contains(removed.kind) {
                recordLostReplayOnlyLocked(removed)
            }
            ringCoverageFloor = max(ringCoverageFloor, removed.seq)
            recentBytes = max(0, recentBytes - encodedSize(removed))
            encodedCache.removeValue(forKey: removed.seq)
            encodedSizeCache.removeValue(forKey: removed.seq)
        }
    }

    // MARK: - Test-visible accessors (read-only; no production callers)

    /// WHY: flood stress tests must assert that recent buffer count stays <= recentLimit
    /// without accessing private state. Read-only; zero production impact.
    public var subscriberCountForTests: Int {
        lock.lock(); defer { lock.unlock() }
        return subscribers.count
    }

    /// WHY: flood stress tests must assert that recent buffer count stays <= recentLimit.
    /// Read-only; zero production impact.
    public var recentCountForTests: Int {
        lock.lock(); defer { lock.unlock() }
        return recent.count
    }

    /// WHY: flood stress tests must assert that accumulated bytes stay <= recentByteLimit.
    /// Read-only; zero production impact.
    public var recentBytesForTests: Int {
        lock.lock(); defer { lock.unlock() }
        return recentBytes
    }

    /// Returns the JSON-encoded bytes for `ev`, encoding at most once per event.
    /// Callers inside the lock may call this freely; the cache is also lock-protected.
    /// Production publish/retain uses `retainedJSONByteCount` instead so the
    /// token-rate path does not allocate encoder `Data`.
    func encodedData(for ev: Event) -> Data {
        if let cached = encodedCache[ev.seq] { return cached }
#if DEBUG
        encodeCountForTesting += 1
#endif
        let data = (try? encoder.encode(ev)) ?? Data()
        encodedCache[ev.seq] = data
        return data
    }

    private func encodedSize(_ ev: Event) -> Int {
        if let cached = encodedSizeCache[ev.seq] { return cached }
        let size = Self.retainedJSONByteCount(ev)
        encodedSizeCache[ev.seq] = size
        return size
    }

    /// Byte cost of `JSONEncoder` + `.sortedKeys` for a retained event, without
    /// allocating `Data`. Must stay equal to `encoder.encode(ev).count` so ring
    /// eviction and `recentEvents` truncation match the previous encode path.
    nonisolated static func retainedJSONByteCount(_ ev: Event) -> Int {
        retainedJSONByteCount(ev, payloadBytes: jsonValueByteCount(ev.payload))
    }

    /// Same cost with the payload walk already done by the publisher, off the
    /// delivery lane and outside the state lock.
    nonisolated static func retainedJSONByteCount(_ ev: Event, payloadBytes: Int) -> Int {
        // Auto-synthesized Codable keys, sorted: kind, payload, seq, ts.
        var count = 2 // {}
        count += 7 // "kind":
        count += jsonStringByteCount(ev.kind)
        count += 1 // ,
        count += 10 // "payload":
        count += payloadBytes
        count += 1 // ,
        count += 6 // "seq":
        count += jsonInt64ByteCount(ev.seq)
        count += 1 // ,
        count += 5 // "ts":
        count += jsonNumberByteCount(ev.ts)
        return count
    }

    /// Byte cost of a success `JSONRPCResponse` (jsonrpc + optional id + result)
    /// without allocating encoder `Data`. Length-equal to default `JSONEncoder`
    /// (key order does not change size). Used by agent.message list/get fit.
    nonisolated static func jsonRPCResponseByteCount(id: JSONRPCID?, result: JSONValue) -> Int {
        var count = 2 // {}
        count += 10 // "jsonrpc":
        count += 5 // "2.0"
        if let id {
            count += 1 // ,
            count += 5 // "id":
            count += jsonRPCIDByteCount(id)
        }
        count += 1 // ,
        count += 9 // "result":
        count += jsonValueByteCount(result)
        return count
    }

    nonisolated static func jsonRPCIDByteCount(_ id: JSONRPCID) -> Int {
        switch id {
        case .string(let string):
            return jsonStringByteCount(string)
        case .number(let number):
            return jsonInt64ByteCount(Int64(number))
        }
    }

#if DEBUG
    private static let payloadWalkCountKey = "io.remotecode.EventBus.payloadWalkCount"
    /// Test seam: payload byte walks this thread has performed.
    nonisolated static var jsonValueWalkCountForTesting: Int {
        (Thread.current.threadDictionary[payloadWalkCountKey] as? Int) ?? 0
    }
#endif

    /// Cheap byte estimate for fan-out backlog accounting. Unlike
    /// `jsonValueByteCount` it does not walk every Unicode scalar of a large
    /// string (terminal output is base64 and gigabytes would make the exact
    /// walk a publisher stall). Close enough to bound retained memory.
    nonisolated static func roughJSONByteCount(_ value: JSONValue) -> Int {
        switch value {
        case .null:
            return 4
        case .bool(true):
            return 4
        case .bool(false):
            return 5
        case .number(let number):
            return jsonNumberByteCount(number)
        case .string(let string):
            return string.utf8.count + 2
        case .array(let items):
            return 2 + items.reduce(0) { $0 + roughJSONByteCount($1) + 1 }
        case .object(let object):
            return 2 + object.reduce(0) { sum, entry in
                sum + entry.key.utf8.count + 3 + roughJSONByteCount(entry.value) + 1
            }
        }
    }

#if DEBUG
    /// Test probe: fan-out batches dropped because the byte backlog was full.
    var shedFanoutBatchesForTesting: Int {
        pendingFanoutLock.lock(); defer { pendingFanoutLock.unlock() }
        return shedFanoutBatches
    }
#endif

    nonisolated static func jsonValueByteCount(_ value: JSONValue) -> Int {
#if DEBUG
        // Test seam: counts payload walks per thread, so a walk from another
        // suite running in parallel cannot perturb a caller's own count.
        let walks = (Thread.current.threadDictionary[payloadWalkCountKey] as? Int) ?? 0
        Thread.current.threadDictionary[payloadWalkCountKey] = walks + 1
#endif
        switch value {
        case .null:
            return 4
        case .bool(true):
            return 4
        case .bool(false):
            return 5
        case .number(let number):
            return jsonNumberByteCount(number)
        case .string(let string):
            return jsonStringByteCount(string)
        case .array(let items):
            var count = 2
            if !items.isEmpty {
                count += items.count - 1
                for item in items { count += jsonValueByteCount(item) }
            }
            return count
        case .object(let object):
            // Key order does not change JSON length (`"a":1,"b":2` ==
            // `"b":2,"a":1`). Skip `keys.sorted()` so token-rate retain
            // does not allocate an Array under the EventBus lock.
            var count = 2
            if !object.isEmpty {
                count += object.count - 1
                for (key, value) in object {
                    count += jsonStringByteCount(key) + 1
                    count += jsonValueByteCount(value)
                }
            }
            return count
        }
    }

    nonisolated static func jsonStringByteCount(_ string: String) -> Int {
        var count = 2
        for scalar in string.unicodeScalars {
            switch scalar.value {
            case 0x08, 0x09, 0x0A, 0x0C, 0x0D, 0x22, 0x2F, 0x5C:
                count += 2
            case 0x00...0x1F:
                count += 6
            case 0x20..<0x80:
                count += 1
            case 0x80..<0x800:
                count += 2
            case 0x800..<0x10000:
                count += 3
            default:
                count += 4
            }
        }
        return count
    }

    nonisolated static func jsonInt64ByteCount(_ value: Int64) -> Int {
        if value == 0 { return 1 }
        if value == Int64.min { return 20 } // -9223372036854775808
        var n = value
        var count = 0
        if n < 0 {
            count += 1
            n = -n
        }
        while n > 0 {
            count += 1
            n /= 10
        }
        return count
    }

    /// Match `JSONEncoder` + `.sortedKeys` number fragments for `ts` and
    /// `JSONValue.number`. Exact integers stay digit-count only. Fractional
    /// values use Swift's `Double` description, which matches the encoder
    /// (unlike `JSONSerialization` of `NSNumber`, which lengthens π / 1/3).
    /// Publish `ts` is `Date().timeIntervalSince1970` — almost never an
    /// integer — so the previous `JSONSerialization.data` allocated on every
    /// token-rate retain under `lock`.
    nonisolated static func jsonNumberByteCount(_ value: Double) -> Int {
        if value == 0 {
            // `Int64(exactly: -0.0)` is 0, but JSONEncoder emits `-0`.
            return value.sign == .minus ? 2 : 1
        }
        if value.isFinite, value.rounded(.towardZero) == value,
           let exact = Int64(exactly: value) {
            return jsonInt64ByteCount(exact)
        }
        guard value.isFinite else { return 24 }
        return String(value).utf8.count
    }
}

enum AgentItemDeltaCoalescingIdentity {
    static func key(threadID: String, itemID: String, turnID: String?) -> String? {
        // Ordinary AppContext deltas do not carry a turn id. They must remain
        // in arrival-order buffering so an item-start boundary fences providers
        // that reuse the same item id in a later turn.
        guard let turnID, !turnID.isEmpty else { return nil }
        let base = "agent.item.delta:\(threadID.utf8.count):\(threadID):\(itemID.utf8.count):\(itemID)"
        return base + ":turn:\(turnID.utf8.count):\(turnID)"
    }
}

public enum EventStreamFilter: Sendable, Equatable {
    /// Default stream. Admits iOS-mirrored kinds (`workspace.*`, `surface.*`,
    /// `agent.thread.*`, `agent.item.*`, `agent.run.*`, …) but not
    /// `agent.provider_runtime.event`.
    case full
    /// Cellular volume filter. Optional interest thread ids drop high-volume
    /// agent deltas for other threads (fail open when interest is empty).
    case cellularSafe(interestThreadIds: Set<String> = [])
    /// Explicit diagnostics stream, including `agent.provider_runtime.event`.
    case diagnostics
    /// Local in-process subscribers that only care about specific kind prefixes
    /// (e.g. Agent App surfaces: `agent.thread.` / `agent.message.queue`).
    case kindPrefixes([String])

    /// True for any cellular-safe filter regardless of interest set.
    /// Prefer this over `== .cellularSafe` (associated value breaks equality).
    public var isCellularSafe: Bool {
        if case .cellularSafe = self { return true }
        return false
    }

    /// Agent App surface subscription: thread lifecycle + queue only.
    /// `agent.thread.token_usage` is excluded: it streams several times a second
    /// during a run, no thread row or queue carries it, and every subscriber
    /// here answers an admitted event with a rail or queue reload.
    public static let agentThreadAndQueue = EventStreamFilter.kindPrefixes(
        RemoteCodeEventKind.allCases
            .map(\.rawValue)
            .filter { $0.hasPrefix("agent.thread.") && $0 != RemoteCodeEventKind.agentThreadTokenUsage.rawValue }
            .sorted()
            + ["agent.message.queue", "agent.message.queued"]
    )

    /// Files tab subscription: state + edit lifecycle only.
    /// Stream kinds (`agent.item.delta` / `surface.output`) must not hop
    /// each open Files surface to the main queue.
    public static let filesSurface = EventStreamFilter.kindPrefixes([
        "files.state.",
        "files.edit."
    ])

    public static func parse(_ raw: String?) -> EventStreamFilter {
        parse(filterHeader: raw, interestThreadHeader: nil)
    }

    /// Parse filter + optional interest header (`thread-a,thread-b`).
    /// Mixed `cellular-safe` + `diagnostics` stays cellular-safe; diagnostics
    /// only wins when the header is diagnostics (not mixed).
    public static func parse(
        filterHeader: String?,
        interestThreadHeader: String?
    ) -> EventStreamFilter {
        let header = filterHeader ?? ""
        if header.range(of: "cellular-safe", options: .caseInsensitive) != nil {
            // PERF: single-pass id set avoids the map + filter intermediates
            // on the connect path; retained ids identical.
            var ids = Set<String>()
            for part in (interestThreadHeader ?? "").split(separator: ",") {
                let id = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !id.isEmpty { ids.insert(id) }
            }
            return .cellularSafe(interestThreadIds: ids)
        }
        if header.range(of: "diagnostics", options: .caseInsensitive) != nil {
            return .diagnostics
        }
        return .full
    }

    /// Mid-session interest control wire type (client → host over live WS).
    public static let interestControlType = "rc2.interest"

    /// Parse `{"type":"rc2.interest","thread_ids":[…]}`. Returns nil when the
    /// payload is not this control (caller must not treat as protocol error).
    public static func parseInterestControl(_ data: Data) -> Set<String>? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = root["type"] as? String,
              type == interestControlType else {
            return nil
        }
        guard let raw = root["thread_ids"] as? [Any] else {
            return []
        }
        let ids = raw.compactMap { value -> String? in
            guard let s = value as? String else { return nil }
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return Set(ids)
    }

    /// Apply mid-session interest onto an existing filter. Full and diagnostics
    /// filters stay themselves (fail open — interest only gates cellular-safe
    /// admissions).
    public func applyingInterestThreadIds(_ ids: Set<String>) -> EventStreamFilter {
        switch self {
        case .full:
            return .full
        case .diagnostics:
            return .diagnostics
        case .cellularSafe:
            return .cellularSafe(interestThreadIds: ids)
        case .kindPrefixes(let prefixes):
            return .kindPrefixes(prefixes)
        }
    }

    public func allows(_ event: EventBus.Event) -> Bool {
        map(event) != nil
    }

    public func coalescingKey(for event: EventBus.Event) -> String? {
        guard let known = event.knownEvent else { return nil }
        return coalescingKey(for: known)
    }

    public func coalescingKey(for event: EventBus.KnownEvent) -> String? {
        guard case .cellularSafe = self else { return nil }
        let payload = event.payload
        // C-14: last-write-wins for terminal summaries (seq + byte counts only).
        if event.kind == .surfaceOutputSummary,
           let surfaceID = payload["surface_id"]?.stringValue {
            return "\(event.kind.rawValue):\(surfaceID)"
        }
        // C-16: same thread_id + item_id merges by *concat* of append fields
        // (not LWW) so agent text stays byte-identical without crossing threads.
        if event.kind == .agentItemDelta,
           let threadID = payload["thread_id"]?.stringValue,
           let itemID = payload["item_id"]?.stringValue {
            return AgentItemDeltaCoalescingIdentity.key(
                threadID: threadID,
                itemID: itemID,
                turnID: payload["turn_id"]?.stringValue
            )
        }
        return nil
    }

    /// Whether a coalescing key uses concatenate-merge (C-16) instead of LWW.
    public func coalescingMergesByConcatenation(for event: EventBus.Event) -> Bool {
        event.knownKind == .agentItemDelta
    }

    public func coalescingMergesByConcatenation(for event: EventBus.KnownEvent) -> Bool {
        event.kind == .agentItemDelta
    }

    public func map(_ event: EventBus.Event) -> EventBus.Event? {
        if event.kind == RemoteCodeEventKind.agentProviderRuntimeEvent.rawValue,
           !admitsProviderRuntimeEvent(payload: event.payload.objectValue ?? [:]) {
            return nil
        }
        guard let known = event.knownEvent else {
            switch self {
            case .full, .diagnostics:
                return event
            case .kindPrefixes(let prefixes):
                return prefixes.contains { event.kind == $0 || event.kind.hasPrefix($0) }
                    ? event
                    : nil
            case .cellularSafe:
                // Future unknown non-diagnostic events are sequence-bearing but
                // do not alter a known projection. Preserve them for
                // forward-compatible clients while keeping volume diagnostics
                // out of the cellular stream.
                if event.kind.hasPrefix("diagnostic.") || event.kind.hasPrefix("metrics.") {
                    return nil
                }
                return event
            }
        }
        return map(known)?.rawEvent
    }

    public func map(_ event: EventBus.KnownEvent) -> EventBus.KnownEvent? {
        if event.kind == .agentProviderRuntimeEvent, !admitsProviderRuntimeEvent(payload: event.payload) {
            return nil
        }
        switch self {
        case .full, .diagnostics:
            return event
        case .kindPrefixes(let prefixes):
            for prefix in prefixes {
                if event.kind.rawValue == prefix || event.kind.rawValue.hasPrefix(prefix) {
                    return event
                }
            }
            return nil
        case .cellularSafe(let interestThreadIds):
            // `reducerRequired` means the *content* is required on the client,
            // not that every micro-token must be its own WS frame (C-16).
            let classification = EventStreamClassification.classify(event: event)
            if event.kind == .surfaceOutput {
                if Self.isGeometryOnlyTerminalOutput(event) {
                    return event
                }
                return Self.terminalOutputSummary(from: event)
            }
            // On-screen interest: drop high-volume agent deltas for other threads.
            // Fail open when interest set is empty.
            let payload = event.payload
            if !interestThreadIds.isEmpty,
               (event.kind == .agentItemDelta || event.kind == .agentItemProgress),
               let threadId = payload["thread_id"]?.stringValue ?? payload["threadId"]?.stringValue,
               !interestThreadIds.contains(threadId) {
                return nil
            }
            guard classification.reducerRequired || classification.priority == .critical else { return nil }
            return event
        }
    }

    /// `agent.provider_runtime.event` is diagnostics-only so Pet/Bots and the
    /// default iOS WS filter do not hop for ~5 Hz provider traces. The Distill
    /// live status carriers are the exception on device streams: the Mac strip
    /// (running tool, subagents, Linux VM stage) folds them live, and the iOS
    /// strip folds the same methods, so without them the phone only shows a
    /// generic working line until the next full thread read.
    private func admitsProviderRuntimeEvent(payload: [String: JSONValue]) -> Bool {
        switch self {
        case .diagnostics:
            return true
        case .full, .cellularSafe:
            guard payload["provider"]?.stringValue == AgentProvider.distill.rawValue,
                  let method = payload["method"]?.stringValue else { return false }
            return ProviderRuntimeEvent.isLiveStatusCarrier(method: method, payloadJSON: payload["payload_json"]?.stringValue ?? "")
        case .kindPrefixes:
            return false
        }
    }

    private static func isGeometryOnlyTerminalOutput(_ event: EventBus.KnownEvent) -> Bool {
        let payload = event.payload
        return payload["base64"] == nil && payload["rows"] != nil && payload["cols"] != nil
    }

    /// Recent-ring stand-in for a `surface.output` chunk: the same seq as a
    /// partial `surface.output.summary`, so replay stays contiguous and the
    /// client refetches only that terminal instead of a full baseline.
    public static func terminalOutputReplayStandIn(_ event: EventBus.Event) -> EventBus.Event? {
        guard event.kind == RemoteCodeEventKind.surfaceOutput.rawValue,
              let known = event.knownEvent else { return nil }
        return terminalOutputSummary(from: known)?.rawEvent
    }

    private static func terminalOutputSummary(
        from event: EventBus.KnownEvent
    ) -> EventBus.KnownEvent? {
        let payload = event.payload
        guard let surfaceID = payload["surface_id"] else { return nil }
        let base64Bytes = payload["base64"]?.stringValue?.utf8.count ?? 0
        var summary: [String: JSONValue] = [
            "surface_id": surfaceID,
            "partial": .bool(true),
            "encoded_bytes": .number(Double(base64Bytes))
        ]
        if let seq = payload["seq"] {
            summary["seq"] = seq
        }
        if let rows = payload["rows"] {
            summary["rows"] = rows
        }
        if let cols = payload["cols"] {
            summary["cols"] = cols
        }
        return EventBus.KnownEvent(
            seq: event.seq,
            kind: .surfaceOutputSummary,
            payload: summary,
            ts: event.ts
        )
    }
}

private struct EventStreamClassification {
    enum Priority { case critical, interactive, state, bulk, diagnostic }

    let priority: Priority
    let reducerRequired: Bool

    static func classify(event: EventBus.KnownEvent) -> EventStreamClassification {
        switch event.kind {
        case .diagnosticHTTPClOExecFailed,
             .diagnosticHTTPConnectionLimit,
             .diagnosticUnixClientLimit,
             .diagnosticUnixRequestLimit,
             .diagnosticUnixRequestTimeout,
             .diagnosticUnixSlowClient,
             .diagnosticWSConnectionClosed,
             .diagnosticWSOutboundPressure,
             .diagnosticWSSlowClient:
            return EventStreamClassification(priority: .diagnostic, reducerRequired: false)
        case .surfaceOutput, .agentItemDelta:
            return EventStreamClassification(priority: .bulk, reducerRequired: true)
        case .surfaceBrowser:
            return EventStreamClassification(priority: .interactive, reducerRequired: true)
        case .settingsUpdated:
            return EventStreamClassification(priority: .state, reducerRequired: true)
        default:
            return EventStreamClassification(priority: .critical, reducerRequired: true)
        }
    }
}
