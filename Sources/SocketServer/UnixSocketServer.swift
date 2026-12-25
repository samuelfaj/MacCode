import Foundation
import Darwin
import CoreModel

/// Pure helper: builds the `server.listener` EventBus event payload for the
/// Unix-domain socket server. Mirrors `serverListenerEventPayload` in
/// HTTPServer.swift so subscribers can treat both servers uniformly.
/// - Parameters:
///   - bound: `true` on success, `false` on failure.
///   - path: The filesystem path the socket was (attempted to be) bound to.
public func unixSocketListenerEventPayload(bound: Bool, path: String) -> [String: Any] {
    return [
        "bound": bound,
        "address": path,
        "port": 0
    ]
}

/// Same-user local IPC server. The filesystem socket is owner-only (`0600`),
/// and requests intentionally use shared domain handlers without remote
/// transport identity or durable transport receipts.
public final class UnixSocketServer: @unchecked Sendable {
    /// Peak inbound JSON-RPC line reassembly per Unix client.
    /// Keep at 1 MiB: host-catalog methods such as `agent.plan.notes.save` still
    /// admit full-body legacy requests in the 512 KiB–1 MiB range; dropping the
    /// shared line ceiling below that disconnects without a JSON-RPC error.
    static let maxClientLineBytes = 1024 * 1024
    /// Peak per-connection outbound EventBus stream backlog. Was 1 MiB; 512 KiB
    /// matches LineBuffer / provider pipe ceilings.
    static let maxStreamQueuedBytes = 512 * 1024
    /// Events of one stream that wait for its client: all that the bus keeps for a replay, and what comes meanwhile.
    static let maxStreamPendingBytes = EventBus.defaultRecentByteLimit + maxStreamQueuedBytes
    /// The next kept event is queued when the client has read all but this much. Below the smallest limit of the queue.
    static let streamPageBytes = 32 * 1024
    static let streamReadTimeout: TimeInterval = 1
    /// Upper bound on the half-close wait for a stream replay. Longer than a
    /// slow client session, short enough that one stuck subscriber cannot hold
    /// every disconnecting Unix connection's fd open.
    static let streamReplayDrainTimeout: TimeInterval = 5
    static let maxConnectedClients = 64
    static let maxActiveRequests = 64
    private static let defaultLocalRequestTimeout: DispatchTimeInterval = .seconds(5)
    /// Shared bounded longer Unix deadline for `agent.message.send` and every
    /// host-catalog RPC. Ordinary local RPC keeps `defaultLocalRequestTimeout`.
    private static let agentMessageSendLocalRequestTimeout: DispatchTimeInterval = .seconds(
        Int(RemoteCodeHostCatalog.unixServerDeadline.rounded(.towardZero))
    )
    private static let botPeerAskLocalRequestTimeout: DispatchTimeInterval = .seconds(
        Int(BotPeerDelegation.peerConsultationTimeout.rounded(.towardZero))
    )

    public let socketPath: String
    private let dispatcher: JSONRPCDispatcher
    private var listenFD: Int32 = -1
    private var socketPathLockFD: Int32 = -1
    private var socketFileIdentity: stat?
    private var acceptThread: Thread?
    private let lifecycleLock = NSLock()
    /// Wakes read loops parked on the global request cap so a saturated
    /// connection waits for capacity instead of being torn down.
    private let requestAdmissionCondition = NSCondition()
    private var running = false
    private var starting = false
    private var stopping = false
    private var startCancellationRequested = false
    private var lifecycleGeneration: UInt64 = 0
    private var clientFDs: Set<Int32> = []
    /// Identity per accepted connection: an fd number can be reused, so a
    /// delayed timeout must compare this id before shutting a socket down.
    private var clientConnectionIDs: [Int32: UInt64] = [:]
    private var nextConnectionID: UInt64 = 0
    private var activeRequestCount = 0
    private let localRequestTimeout: DispatchTimeInterval
    private let agentMessageSendRequestTimeout: DispatchTimeInterval
    private let botPeerAskRequestTimeout: DispatchTimeInterval
    private let activeRequestLimit: Int
    private let localRequestHandlerForTesting: (@MainActor @Sendable (JSONRPCRequest) async -> JSONRPCResponse)?
    var listenerFDObserverForTesting: (@Sendable (Int32) -> Void)?
    var acceptedFDObserverForTesting: (@Sendable (Int32) -> Void)?
    var outboundWriteWillBeginForTesting: (@Sendable (Data) -> Void)?
    /// Latest peer-progress timestamp for `bot.peer.ask` (thread_id, run_id).
    public var botPeerAskProgress: (@Sendable (String, String) -> Date?)?
    public var botPeerActivityProgress: (@Sendable (String, String) -> Date?)?
    var listenFDForTesting: Int32 {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        return listenFD
    }
    var acceptedClientCountForTesting: Int {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        return clientFDs.count
    }
    var activeRequestCountForTesting: Int {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        return activeRequestCount
    }

    public init(socketPath: String, dispatcher: JSONRPCDispatcher) {
        self.socketPath = socketPath
        self.dispatcher = dispatcher
        self.localRequestTimeout = Self.defaultLocalRequestTimeout
        self.agentMessageSendRequestTimeout = Self.agentMessageSendLocalRequestTimeout
        self.botPeerAskRequestTimeout = Self.botPeerAskLocalRequestTimeout
        self.activeRequestLimit = Self.maxActiveRequests
        self.localRequestHandlerForTesting = nil
    }

    init(
        socketPath: String,
        dispatcher: JSONRPCDispatcher,
        localRequestTimeoutForTesting: DispatchTimeInterval,
        agentMessageSendRequestTimeoutForTesting: DispatchTimeInterval? = nil,
        botPeerAskRequestTimeoutForTesting: DispatchTimeInterval? = nil,
        activeRequestLimitForTesting: Int,
        localRequestHandlerForTesting: @escaping @MainActor @Sendable (JSONRPCRequest) async -> JSONRPCResponse
    ) {
        self.socketPath = socketPath
        self.dispatcher = dispatcher
        self.localRequestTimeout = localRequestTimeoutForTesting
        self.agentMessageSendRequestTimeout =
            agentMessageSendRequestTimeoutForTesting ?? localRequestTimeoutForTesting
        self.botPeerAskRequestTimeout =
            botPeerAskRequestTimeoutForTesting ?? Self.botPeerAskLocalRequestTimeout
        self.activeRequestLimit = max(1, activeRequestLimitForTesting)
        self.localRequestHandlerForTesting = localRequestHandlerForTesting
    }

    public func start() throws {
        lifecycleLock.lock()
        guard !running, !starting, !stopping else {
            lifecycleLock.unlock()
            throw POSIXError(.EALREADY)
        }
        starting = true
        startCancellationRequested = false
        lifecycleLock.unlock()
        var committedStart = false
        defer {
            if !committedStart {
                lifecycleLock.lock()
                starting = false
                lifecycleLock.unlock()
                publishListenerState(bound: false)
            }
        }

        let listenerFD = socket(AF_UNIX, SOCK_STREAM, 0)
        if listenerFD < 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var pathLockFD: Int32 = -1
        var boundIdentity: stat?
        defer {
            if !committedStart {
                close(listenerFD)
                if let boundIdentity { removeSocket(matching: boundIdentity) }
                if pathLockFD >= 0 { close(pathLockFD) }
            }
        }
        listenerFDObserverForTesting?(listenerFD)
        guard Self.enableCloseOnExec(listenerFD) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxPath = MemoryLayout.size(ofValue: addr.sun_path)
        if pathBytes.count > maxPath {
            throw NSError(domain: "RemoteCode.Socket", code: 1, userInfo: [NSLocalizedDescriptionKey: "socket path too long: \(socketPath)"])
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { tp in
            tp.withMemoryRebound(to: CChar.self, capacity: maxPath) { tbase in
                pathBytes.withUnsafeBufferPointer { src in
                    for i in 0..<src.count { tbase[i] = src[i] }
                }
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        // Keep this lock file: unlinking it would let another process lock a
        // different inode. The descriptor owns the path until stop completes.
        pathLockFD = open(socketPath + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard pathLockFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard flock(pathLockFD, LOCK_EX | LOCK_NB) == 0 else {
            throw POSIXError(.EADDRINUSE)
        }
        try removeStaleSocket(address: &addr)
        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenerFD, sa, addrLen)
            }
        }
        if bindResult < 0 {
            let savedErrno = errno
            let msg = String(cString: strerror(savedErrno))
            throw NSError(domain: "RemoteCode.Socket", code: Int(savedErrno), userInfo: [NSLocalizedDescriptionKey: "bind: \(msg)"])
        }
        var identity = stat()
        guard lstat(socketPath, &identity) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        boundIdentity = identity
        // Establish same-user scope before the socket begins listening. A
        // permission failure is fatal; never expose the local IPC endpoint
        // with permissions inherited from the process umask.
        if chmod(socketPath, 0o600) < 0 {
            let savedErrno = errno
            let msg = String(cString: strerror(savedErrno))
            throw NSError(
                domain: "RemoteCode.Socket",
                code: Int(savedErrno),
                userInfo: [NSLocalizedDescriptionKey: "chmod: \(msg)"]
            )
        }
        if Darwin.listen(listenerFD, 16) < 0 {
            let savedErrno = errno
            let msg = String(cString: strerror(savedErrno))
            throw NSError(domain: "RemoteCode.Socket", code: Int(savedErrno), userInfo: [NSLocalizedDescriptionKey: "listen: \(msg)"])
        }
        lifecycleLock.lock()
        guard !startCancellationRequested else {
            lifecycleLock.unlock()
            throw POSIXError(.ECANCELED)
        }
        listenFD = listenerFD
        socketPathLockFD = pathLockFD
        socketFileIdentity = identity
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        running = true
        starting = false
        lifecycleLock.unlock()
        committedStart = true

        let t = Thread { [weak self] in
            self?.acceptLoop(listenerFD: listenerFD, generation: generation)
        }
        t.name = "RC2.SocketAccept"
        t.start()
        lifecycleLock.lock()
        if running, lifecycleGeneration == generation {
            acceptThread = t
        }
        lifecycleLock.unlock()

        guard isRunning(generation: generation) else { return }

        // Publish success event so AppDelegate (or any observer) can surface
        // the server status without polling. Mirrors HTTPServer's pattern.
        publishListenerState(bound: true)
    }

    private func publishListenerState(bound: Bool) {
        let payload = unixSocketListenerEventPayload(bound: bound, path: socketPath)
        EventBus.shared.publish(kind: .serverListener, payload: .object(payload.mapValues { v -> JSONValue in
            if let b = v as? Bool { return .bool(b) }
            if let i = v as? Int { return .number(Double(i)) }
            if let s = v as? String { return .string(s) }
            return .string("\(v)")
        }))
    }

    public func stop() {
        lifecycleLock.lock()
        guard !stopping else {
            lifecycleLock.unlock()
            return
        }
        stopping = true
        running = false
        if starting { startCancellationRequested = true }
        for fd in clientFDs { shutdown(fd, SHUT_RDWR) }
        let listenerFD = listenFD
        listenFD = -1
        let pathLockFD = socketPathLockFD
        socketPathLockFD = -1
        let identity = socketFileIdentity
        socketFileIdentity = nil
        lifecycleLock.unlock()
        requestAdmissionCondition.lock()
        requestAdmissionCondition.broadcast()
        requestAdmissionCondition.unlock()
        if listenerFD >= 0 {
            shutdown(listenerFD, SHUT_RDWR)
            close(listenerFD)
        }
        if let identity { removeSocket(matching: identity) }
        if pathLockFD >= 0 { close(pathLockFD) }
        lifecycleLock.lock()
        stopping = false
        lifecycleLock.unlock()
    }

    /// The path lock serializes stale-file recovery across app launches. Probe
    /// existing sockets too: a live listener may not use our lock (e.g. an
    /// already-running app during an update).
    private func removeStaleSocket(address: inout sockaddr_un) throws {
        var identity = stat()
        guard lstat(socketPath, &identity) == 0 else {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard identity.st_mode & S_IFMT == S_IFSOCK else { throw POSIXError(.EADDRINUSE) }
        let probeFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probeFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(probeFD) }
        guard Self.enableCloseOnExec(probeFD),
              fcntl(probeFD, F_SETFL, O_NONBLOCK) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(probeFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        // Only a refused connection proves the socket is abandoned. A live,
        // busy, or inaccessible listener must keep its path.
        guard connected < 0, errno == ECONNREFUSED else { throw POSIXError(.EADDRINUSE) }
        guard removeSocket(matching: identity) else { throw POSIXError(.EADDRINUSE) }
    }

    @discardableResult
    private func removeSocket(matching identity: stat) -> Bool {
        var current = stat()
        guard lstat(socketPath, &current) == 0,
              current.st_dev == identity.st_dev,
              current.st_ino == identity.st_ino else { return false }
        return unlink(socketPath) == 0
    }

    private func acceptLoop(listenerFD: Int32, generation: UInt64) {
        var retryBackoff = AcceptRetryBackoff()
        while isRunning(generation: generation) {
            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let client = accept(listenerFD, &clientAddr, &clientLen)
            if client < 0 {
                if !isRunning(generation: generation) { return }
                if let delay = retryBackoff.delay(afterErrno: errno) { usleep(delay) }
                continue
            }
            retryBackoff.reset()
            guard Self.enableCloseOnExec(client) else {
                close(client)
                continue
            }
            guard let connectionID = registerClient(client, generation: generation) else {
                shutdown(client, SHUT_RDWR)
                close(client)
                if isRunning(generation: generation) {
                    EventBus.shared.publish(kind: .diagnosticUnixClientLimit, payload: .object([
                        "max_clients": .number(Double(Self.maxConnectedClients))
                    ]))
                }
                continue
            }
            acceptedFDObserverForTesting?(client)
            disableSIGPIPE(fd: client)
            DispatchQueue.global().async { [weak self] in
                guard let self else {
                    shutdown(client, SHUT_RDWR)
                    close(client)
                    return
                }
                self.handleClient(fd: client, connectionID: connectionID, generation: generation)
            }
        }
    }

    private func isRunning(generation: UInt64) -> Bool {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        return running && lifecycleGeneration == generation
    }

    private func registerClient(_ fd: Int32, generation: UInt64) -> UInt64? {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        guard running,
              lifecycleGeneration == generation,
              clientFDs.count < Self.maxConnectedClients else { return nil }
        nextConnectionID &+= 1
        let connectionID = nextConnectionID
        clientFDs.insert(fd)
        clientConnectionIDs[fd] = connectionID
        return connectionID
    }

    private func releaseClient(_ fd: Int32, connectionID: UInt64) {
        lifecycleLock.lock()
        let wasOwned = clientConnectionIDs[fd] == connectionID
        if wasOwned {
            clientConnectionIDs.removeValue(forKey: fd)
            clientFDs.remove(fd)
        }
        lifecycleLock.unlock()
        guard wasOwned else { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    /// Shuts a client socket down only while this connection still owns the
    /// descriptor. A timeout task that resumes after teardown can outlive the
    /// fd; the connection id keeps the delayed shutdown off a reused number.
    private func shutdownIfOwned(_ fd: Int32, connectionID: UInt64) {
        lifecycleLock.lock()
        if clientConnectionIDs[fd] == connectionID {
            shutdown(fd, SHUT_RDWR)
        }
        lifecycleLock.unlock()
    }

    private func beginRequest(generation: UInt64) -> Bool {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        guard running,
              lifecycleGeneration == generation,
              activeRequestCount < activeRequestLimit else { return false }
        activeRequestCount += 1
        return true
    }

    private func endRequest() {
        lifecycleLock.lock()
        let wasActive = activeRequestCount > 0
        activeRequestCount = max(0, activeRequestCount - 1)
        lifecycleLock.unlock()
        guard wasActive else { return }
        requestAdmissionCondition.lock()
        requestAdmissionCondition.broadcast()
        requestAdmissionCondition.unlock()
    }

    private func disableSIGPIPE(fd: Int32) {
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    @discardableResult
    static func enableCloseOnExec(
        _ fd: Int32,
        getFlags: (Int32) -> Int32 = { fcntl($0, F_GETFD) },
        setFlags: (Int32, Int32) -> Int32 = { fcntl($0, F_SETFD, $1) }
    ) -> Bool {
        guard fd >= 0 else { return false }
        let flags = getFlags(fd)
        guard flags >= 0 else { return false }
        guard flags & FD_CLOEXEC == 0 else { return true }
        return setFlags(fd, flags | FD_CLOEXEC) == 0
    }

    private func handleClient(fd: Int32, connectionID: UInt64, generation: UInt64) {
        let streamSubscription = UnixStreamSubscriptionState()
        let connectionRequests = UnixConnectionRequestState()
        let outboundReference = UnixOutboundQueueReference()
        let outbound = WebSocketOutboundQueue(
            label: "rc2.unix.outbound",
            maxQueuedBytes: Self.maxStreamQueuedBytes,
            writer: { [weak self] data in
                self?.write(fd: fd, data: data) ?? false
            },
            onClose: { [weak self] reason in
                if let subscription = streamSubscription.requestCleanup() {
                    EventBus.shared.unsubscribe(subscription)
                }
                let queuedBytes = outboundReference.value?.queuedByteCount ?? 0
                self?.shutdownIfOwned(fd, connectionID: connectionID)
                EventBus.shared.publish(kind: .diagnosticUnixSlowClient, payload: .object([
                    "reason": .string(reason),
                    "queued_bytes": .number(Double(queuedBytes)),
                    "max_queued_bytes": .number(Double(Self.maxStreamQueuedBytes))
                ]))
            }
        )
        outboundReference.value = outbound
        let pipeline = UnixConnectionReplyPipeline(outbound: outbound) { [weak self] in
            self?.shutdownIfOwned(fd, connectionID: connectionID)
        }
        // PERF: stream events encode on this connection's own serial queue, not
        // on the EventBus delivery lane every subscriber and publisher shares.
        let streamLane = UnixStreamEncodeLane(
            label: "rc2.unix.stream-encode",
            maxPendingBytes: Self.maxStreamPendingBytes
        )
        defer {
            pipeline.close()
            streamLane.close()
            if let subscription = streamSubscription.requestCleanup() {
                EventBus.shared.unsubscribe(subscription)
            }
            outbound.close()
            shutdown(fd, SHUT_RDWR)
            outbound.finish()
            releaseClient(fd, connectionID: connectionID)
        }
        // PERF: reuse codecs for the connection lifetime. Responses encode from
        // whichever task completes them, so that encoder is lock-protected.
        // `streamEncoder` is only touched on the stream encode lane.
        let decoder = JSONDecoder()
        let encoder = UnixResponseEncoder()
        let streamEncoder = JSONEncoder()
        var buffer = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        while isRunning(generation: generation) {
            let n = read(fd, &tmp, tmp.count)
            if n <= 0 {
                if n == 0 {
                    // The client stopped writing but may still be waiting for
                    // replies it already asked for. Enqueueing into the
                    // outbound queue is not enough: the writer must reach the
                    // socket before teardown closes the queue and shuts it down.
                    //
                    // A stream frame's install closure runs while the pipeline
                    // drains, so wait for the replies first. Only then can the
                    // connection's replay be queued on the fan-out lane; flush
                    // it (bounded, so a stuck subscriber cannot pin teardown)
                    // and drain the encode lane it feeds.
                    let drainTimeout = Self.timeoutSeconds(botPeerAskRequestTimeout)
                    streamLane.drain()
                    pipeline.waitUntilDrained(timeout: drainTimeout)
                    if streamSubscription.hasInstalledStream {
                        _ = EventBus.shared.flushFanout(timeout: Self.streamReplayDrainTimeout)
                        streamLane.drain()
                    }
                    _ = outbound.waitForRoom(atMost: 0, timeout: drainTimeout)
                }
                break
            }
            buffer.append(tmp, count: n)
            if buffer.count > Self.maxClientLineBytes {
                // The line is never parsed, so the id is unknown. Without a reply
                // the client sees a bare close and cannot tell the request was refused.
                if let slot = pipeline.reserveSlot() {
                    let resp = JSONRPCResponse(id: nil, error: JSONRPCError(
                        code: -32600,
                        message: "Request line exceeds \(Self.maxClientLineBytes) bytes"
                    ))
                    pipeline.complete(slot: slot, frame: .response(encoder.encode(resp)))
                    // Teardown closes the outbound queue, so the reply must reach
                    // the socket first. Same wait as the half-close path above.
                    let drainTimeout = Self.timeoutSeconds(botPeerAskRequestTimeout)
                    pipeline.waitUntilDrained(timeout: drainTimeout)
                    _ = outbound.waitForRoom(atMost: 0, timeout: drainTimeout)
                }
                return
            }
            // process line-delimited JSON
            while let nlIdx = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nlIdx)
                buffer.removeSubrange(buffer.startIndex...nlIdx)
                if lineData.isEmpty { continue }
                // Single decode per line (avoids a second JSONDecoder pass in
                // submitRequest for ordinary request/response traffic).
                let req: JSONRPCRequest
                do {
                    req = try decoder.decode(JSONRPCRequest.self, from: lineData)
                } catch {
                    guard let slot = pipeline.reserveSlot() else { return }
                    let resp = JSONRPCResponse(id: nil, error: .parseError)
                    pipeline.complete(slot: slot, frame: .response(encoder.encode(resp)))
                    continue
                }
                // Special-case events.stream so this connection becomes a
                // long-lived event feed instead of a single request/response.
                if req.method == "events.stream" {
                    let since: Int64 = req.params?["after_seq"]?.intValue.map(Int64.init) ?? 0
                    // As in `events.recent`: events after this cursor are no longer kept, so the client misses them.
                    // So it does when the numbers began again below its cursor, as after a crash.
                    let kept = EventBus.shared.recentEvents(since: since, maxBytes: nil)
                    let missesEvents = since > 0 && (kept.requiresBaseline || since > kept.lastSeq)
                    let ack = JSONRPCResponse(id: req.id, result: .object([
                        "subscribed": .bool(true), "requires_baseline": .bool(missesEvents)
                    ]))
                    guard let ackData = encoder.encode(ack),
                          let slot = pipeline.reserveSlot() else { return }
                    // The pipeline detaches the previous subscription before
                    // this ack is queued and subscribes only after it, so no
                    // stale event can be written after the ack with the old id.
                    pipeline.complete(slot: slot, frame: .stream(
                        ack: ackData,
                        detach: {
                            let replacement = streamSubscription.replaceSubscription()
                            if let existing = replacement.oldID {
                                EventBus.shared.unsubscribe(existing)
                            }
                            return replacement.generation
                        },
                        install: { streamGeneration in
                            let replayEnd = EventBus.shared.currentSeq
                            let id = EventBus.shared.subscribe(since: since, asynchronous: true) { ev in
                                guard streamSubscription.isCurrent(streamGeneration) else { return }
                                var nodeBudget = 128
                                let weight = Self.estimatedStreamEventBytes(
                                    ev.payload,
                                    nodeBudget: &nodeBudget
                                )
                                let accepted = streamLane.submit(weight: weight) {
                                    guard streamSubscription.isCurrent(streamGeneration) else { return }
                                    let payload: [String: JSONValue] = [
                                        "seq": .number(Double(ev.seq)),
                                        "kind": .string(ev.kind),
                                        "ts": .number(ev.ts),
                                        "payload": ev.payload
                                    ]
                                    let resp = JSONRPCResponse(id: req.id, result: .object(payload))
                                    guard let data = Self.encode(response: resp, encoder: streamEncoder) else { return }
                                    // The kept events come all at once: they go at the pace of the client.
                                    if ev.seq <= replayEnd { streamLane.waitForClient(outbound, before: data.count) }
                                    guard let result = streamSubscription.enqueueIfCurrent(
                                        streamGeneration,
                                        { outbound.enqueue(data) }
                                    ) else { return }
                                    switch result {
                                    case .accepted, .closed:
                                        break
                                    case .queueFull:
                                        _ = outbound.terminate(errorData: nil, closingData: nil, reason: "queue_full")
                                    }
                                }
                                if !accepted, !streamLane.isClosed {
                                    _ = outbound.terminate(errorData: nil, closingData: nil, reason: "encode_backlog")
                                }
                            }
                            guard streamSubscription.install(id, generation: streamGeneration) else {
                                EventBus.shared.unsubscribe(id)
                                // A newer events.stream superseded this frame;
                                // the connection stays open. Only teardown
                                // closes it.
                                return !streamSubscription.isCleanupRequested
                            }
                            return true
                        }
                    ))
                    continue
                }
                guard submitRequest(
                    req: req,
                    pipeline: pipeline,
                    generation: generation,
                    encoder: encoder,
                    connectionRequests: connectionRequests
                ) else { return }
            }
        }
    }

    /// Admits one request and starts it concurrently. The reply is handed to
    /// `pipeline`, which keeps request order on the wire. Returns false when the
    /// connection must close (server stopped, not because the cap is full).
    private func submitRequest(
        req: JSONRPCRequest,
        pipeline: UnixConnectionReplyPipeline,
        generation: UInt64,
        encoder: UnixResponseEncoder,
        connectionRequests: UnixConnectionRequestState
    ) -> Bool {
        guard awaitRequestSlot(
            generation: generation,
            hasInFlight: { connectionRequests.hasInFlight }
        ) else { return false }
        guard let slot = pipeline.reserveSlot() else {
            // The connection is already closing; release the admission slot the
            // handler will never consume.
            endRequest()
            return false
        }
        connectionRequests.begin()
        let waitsForPeer = Self.waitsForPeerProgress(req)
        let requestTimeout = Self.requestTimeout(
            for: req,
            local: localRequestTimeout,
            agentMessageSend: agentMessageSendRequestTimeout,
            botPeerAsk: botPeerAskRequestTimeout
        )
        let waiter = UnixResponseWaiter()
        // The CommandRouting conformance is @preconcurrency, so the
        // compiler will not insert an actor hop when the dispatcher
        // calls a main-actor method. An explicit @MainActor Task keeps
        // every synchronous AppKit/SwiftUI call on the main actor.
        let task = Task { @MainActor in
            defer {
                connectionRequests.finish()
                self.endRequest()
            }
            let response: JSONRPCResponse
            if let localRequestHandlerForTesting {
                response = await localRequestHandlerForTesting(req)
            } else {
                response = await dispatcher.dispatchUnixSocket(req)
            }
            waiter.finish(response)
        }
        // Awaiting suspends this task instead of parking the connection thread
        // for the whole RPC deadline, so pipelined requests keep running.
        Task {
            if waitsForPeer {
                guard await self.awaitBotPeerAskProgress(
                    waiter: waiter,
                    task: task,
                    req: req,
                    outbound: pipeline.outbound,
                    timeout: requestTimeout
                ) else {
                    pipeline.close(shutDownSocket: true)
                    return
                }
            } else if !(await waiter.wait(nanoseconds: Self.timeoutNanoseconds(requestTimeout))) {
                task.cancel()
                EventBus.shared.publish(kind: .diagnosticUnixRequestTimeout, payload: .object([
                    "method": .string(req.method),
                    "timeout_seconds": .number(Self.timeoutSeconds(requestTimeout))
                ]))
                pipeline.close(shutDownSocket: true)
                return
            }
            guard let response = waiter.value else { return }
            pipeline.complete(slot: slot, frame: .response(encoder.encode(response)))
        }
        return true
    }

    /// Admits one request. A connection that already has replies in flight
    /// waits for a global slot instead of being closed, so it cannot lose those
    /// replies when it briefly used every slot. A fresh request on a saturated
    /// server keeps the existing global backpressure: diagnose and close.
    private func awaitRequestSlot(
        generation: UInt64,
        hasInFlight: () -> Bool
    ) -> Bool {
        var publishedLimitDiagnostic = false
        while true {
            if beginRequest(generation: generation) { return true }
            guard isRunning(generation: generation) else { return false }
            if !publishedLimitDiagnostic {
                publishedLimitDiagnostic = true
                EventBus.shared.publish(kind: .diagnosticUnixRequestLimit, payload: .object([
                    "max_active_requests": .number(Double(activeRequestLimit))
                ]))
            }
            guard hasInFlight() else { return false }
            requestAdmissionCondition.lock()
            // Recheck under the condition: an endRequest that already ran
            // before this wait must not be missed.
            if beginRequest(generation: generation) {
                requestAdmissionCondition.unlock()
                return true
            }
            _ = requestAdmissionCondition.wait(until: Date().addingTimeInterval(0.05))
            requestAdmissionCondition.unlock()
        }
    }

    private static func waitsForPeerProgress(_ req: JSONRPCRequest) -> Bool {
        req.method == "bot.peer.ask"
            || (req.method == "bot.peer.status" && req.params?["wait"]?.boolValue == true)
    }

    private static func requestTimeout(
        for req: JSONRPCRequest,
        local: DispatchTimeInterval,
        agentMessageSend: DispatchTimeInterval,
        botPeerAsk: DispatchTimeInterval
    ) -> DispatchTimeInterval {
        if waitsForPeerProgress(req) {
            return botPeerAsk
        }
        if req.method == "agent.message.send"
            || RemoteCodeHostCatalog.usesUnixCatalogDeadline(req.method) {
            return agentMessageSend
        }
        return local
    }

    private func awaitBotPeerAskProgress(
        waiter: UnixResponseWaiter,
        task: Task<Void, Never>,
        req: JSONRPCRequest,
        outbound: WebSocketOutboundQueue,
        timeout: DispatchTimeInterval
    ) async -> Bool {
        let idle = Self.timeoutSeconds(timeout)
        var lastProgress = Date()
        let sliceNanoseconds: UInt64 = idle <= 0.25 ? 20_000_000 : 250_000_000
        let threadID = req.params?["thread_id"]?.stringValue ?? ""
        let runID = req.params?["run_id"]?.stringValue ?? ""
        while true {
            if await waiter.wait(nanoseconds: sliceNanoseconds) {
                return true
            }
            if task.isCancelled { return false }
            let progress = req.method == "bot.peer.status"
                ? botPeerActivityProgress?(threadID, req.params?["activity_id"]?.stringValue ?? "")
                : botPeerAskProgress?(threadID, runID)
            if let progress,
               progress > lastProgress {
                lastProgress = progress
                _ = outbound.enqueue(Data([BotPeerDelegation.peerConsultationKeepaliveByte]))
            }
            if !BotPeerDelegation.peerConsultationStillActive(
                lastProgress: lastProgress,
                idle: idle
            ) {
                task.cancel()
                EventBus.shared.publish(kind: .diagnosticUnixRequestTimeout, payload: .object([
                    "method": .string(req.method),
                    "timeout_seconds": .number(idle)
                ]))
                return false
            }
        }
    }

    private static func timeoutSeconds(_ timeout: DispatchTimeInterval) -> Double {
        switch timeout {
        case .seconds(let value):
            return Double(value)
        case .milliseconds(let value):
            return Double(value) / 1_000
        case .microseconds(let value):
            return Double(value) / 1_000_000
        case .nanoseconds(let value):
            return Double(value) / 1_000_000_000
        case .never:
            return -1
        @unknown default:
            return 0
        }
    }

    /// Deadline in nanoseconds for an async wait. `.never` degrades to a very
    /// long sleep so the wait still suspends instead of spinning.
    private static func timeoutNanoseconds(_ timeout: DispatchTimeInterval) -> UInt64 {
        let seconds = timeoutSeconds(timeout)
        guard seconds >= 0 else { return 10 * 365 * 24 * 60 * 60 * 1_000_000_000 }
        return UInt64(seconds * 1_000_000_000)
    }

    static func encode(response: JSONRPCResponse, encoder: JSONEncoder) -> Data? {
        guard var data = try? encoder.encode(response) else { return nil }
        data.append(0x0A)
        return data
    }

    /// Cheap bounded estimate of an event payload's encoded size for the
    /// stream lane's byte budget. It visits at most `nodeBudget` values and
    /// counts string UTF-8 bytes, so it never serializes the payload on the
    /// EventBus delivery lane the lane exists to keep free.
    static func estimatedStreamEventBytes(_ value: JSONValue, nodeBudget: inout Int) -> Int {
        guard nodeBudget > 0 else { return 0 }
        nodeBudget -= 1
        switch value {
        case .null:
            return 4
        case .bool(let flag):
            return flag ? 4 : 5
        case .number:
            return 8
        case .string(let text):
            return 2 + text.utf8.count
        case .array(let items):
            var total = 2
            var visited = 0
            for item in items {
                guard nodeBudget > 0 else { break }
                visited += 1
                total += 1 + estimatedStreamEventBytes(item, nodeBudget: &nodeBudget)
            }
            // Floor for elements the node budget skipped, so a huge array is
            // still accounted once the walk stops early.
            total += max(0, items.count - visited) * 2
            return total
        case .object(let object):
            var total = 2
            for (key, item) in object {
                guard nodeBudget > 0 else { break }
                total += key.utf8.count + 3
                    + estimatedStreamEventBytes(item, nodeBudget: &nodeBudget)
            }
            return total
        }
    }

    private func write(fd: Int32, data: Data) -> Bool {
        outboundWriteWillBeginForTesting?(data)
        var succeeded = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0, errno == EINTR { continue }
                if n <= 0 {
                    succeeded = false
                    return
                }
                written += n
            }
        }
        return succeeded
    }
}

/// Coordinates the EventBus UUID with cleanup that can happen while the
/// `events.stream` install is still subscribing and queuing its replay on the
/// fan-out lane. Without this handshake a queue overflow can close the socket
/// before the subscription is recorded, leaving the UUID orphaned in EventBus.
private final class UnixStreamSubscriptionState: @unchecked Sendable {
    private let lock = NSLock()
    private var subscriptionID: UUID?
    private var cleanupRequested = false
    /// True once an events.stream install handed a subscription to this
    /// connection. Only then can a queued replay be waiting at EOF.
    private var installedStream = false
    /// Bumped on every replacement and teardown. Frames captured for an older
    /// generation are dropped instead of landing after the new ack with the
    /// previous request id.
    private var generation: UInt64 = 0

    /// Detaches the current subscription and invalidates its in-flight frames.
    func replaceSubscription() -> (oldID: UUID?, generation: UInt64) {
        lock.lock()
        generation &+= 1
        let oldID = subscriptionID
        subscriptionID = nil
        let current = generation
        lock.unlock()
        return (oldID, current)
    }

    var isCleanupRequested: Bool {
        lock.lock(); defer { lock.unlock() }
        return cleanupRequested
    }

    func isCurrent(_ generation: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !cleanupRequested && generation == self.generation
    }

    /// Enqueues while holding the generation lock, so a replacement cannot
    /// complete between the staleness check and the enqueue.
    func enqueueIfCurrent(
        _ generation: UInt64,
        _ body: () -> WebSocketOutboundQueue.EnqueueResult
    ) -> WebSocketOutboundQueue.EnqueueResult? {
        lock.lock(); defer { lock.unlock() }
        guard !cleanupRequested, generation == self.generation else { return nil }
        return body()
    }

    func install(_ id: UUID, generation: UInt64) -> Bool {
        lock.lock()
        guard !cleanupRequested, generation == self.generation else {
            lock.unlock()
            return false
        }
        subscriptionID = id
        installedStream = true
        lock.unlock()
        return true
    }

    var hasInstalledStream: Bool {
        lock.lock(); defer { lock.unlock() }
        return installedStream
    }

    func requestCleanup() -> UUID? {
        lock.lock()
        cleanupRequested = true
        generation &+= 1
        let id = subscriptionID
        subscriptionID = nil
        lock.unlock()
        return id
    }
}

/// Tracks one connection's in-flight requests so a pipelined line that finds
/// the global cap full waits for capacity instead of closing the connection
/// and dropping the replies already in flight.
private final class UnixConnectionRequestState: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = 0

    var hasInFlight: Bool {
        lock.lock(); defer { lock.unlock() }
        return inFlight > 0
    }

    func begin() {
        lock.lock()
        inFlight += 1
        lock.unlock()
    }

    func finish() {
        lock.lock()
        inFlight = max(0, inFlight - 1)
        lock.unlock()
    }
}

private final class UnixOutboundQueueReference: @unchecked Sendable {
    private let lock = NSLock()
    private weak var storage: WebSocketOutboundQueue?

    var value: WebSocketOutboundQueue? {
        get {
            lock.lock(); defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock(); storage = newValue; lock.unlock()
        }
    }
}

/// Locks around one connection's reusable response encoder: replies are encoded
/// by whichever task completed them, and by the stream subscriber's raw path.
private final class UnixResponseEncoder: @unchecked Sendable {
    private let lock = NSLock()
    private let encoder = JSONEncoder()

    func encode(_ response: JSONRPCResponse) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return UnixSocketServer.encode(response: response, encoder: encoder)
    }
}

/// Serial lane that encodes one connection's stream events and hands the bytes
/// to the bounded outbound queue in event order, off the EventBus delivery lane.
private final class UnixStreamEncodeLane: @unchecked Sendable {
    private let lock = NSLock()
    private let queue: DispatchQueue
    /// Byte budget for retained events; each pending closure holds its payload.
    private let maxPendingBytes: Int
    private var pendingBytes = 0
    private var closed = false
    private var clientStalled = false // used on `queue` only

    init(label: String, maxPendingBytes: Int) {
        self.queue = DispatchQueue(label: label)
        self.maxPendingBytes = max(1, maxPendingBytes)
    }

    var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    /// Called on the lane for a kept event. A replay can be larger than the queue of the connection, so the event
    /// waits until the client has read most of what is queued. A client that does not read is not waited for again
    /// before it does: the limit of the queue cuts it off.
    func waitForClient(_ outbound: WebSocketOutboundQueue, before byteCount: Int) {
        let limit = max(0, UnixSocketServer.streamPageBytes - byteCount)
        if clientStalled, outbound.queuedByteCount > limit { return }
        clientStalled = outbound.waitForRoom(atMost: limit, timeout: UnixSocketServer.streamReadTimeout) == .timedOut
    }

    /// Waits until every submitted encode/enqueue has run. Called before the
    /// connection tears down its outbound queue, so an event already accepted by
    /// the bus is not dropped between the stream lane and the socket.
    func drain() {
        queue.sync {}
    }

    /// Returns false when the connection is closing or the retained payloads
    /// already reached the byte budget. A single event on an idle lane is
    /// admitted regardless of size so one large payload cannot lock it out.
    func submit(weight: Int, _ work: @escaping @Sendable () -> Void) -> Bool {
        let cost = max(0, weight)
        lock.lock()
        guard !closed else {
            lock.unlock()
            return false
        }
        if pendingBytes > 0, pendingBytes + cost > maxPendingBytes {
            lock.unlock()
            return false
        }
        pendingBytes += cost
        lock.unlock()
        queue.async { [self] in
            work()
            lock.lock()
            pendingBytes = max(0, pendingBytes - cost)
            lock.unlock()
        }
        return true
    }
}

/// First-result-wins async wait for one Unix request's reply. Replaces the
/// semaphore that parked the connection thread for the whole RPC deadline.
private final class UnixResponseWaiter: @unchecked Sendable {
    private struct Waiter {
        var continuation: CheckedContinuation<Bool, Never>?
    }

    private let lock = NSLock()
    private var response: JSONRPCResponse?
    private var finished = false
    private var waiters: [UInt64: Waiter] = [:]
    private var nextWaiterID: UInt64 = 0

    var value: JSONRPCResponse? {
        lock.lock(); defer { lock.unlock() }
        return response
    }

    func finish(_ response: JSONRPCResponse) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        self.response = response
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending.values {
            waiter.continuation?.resume(returning: true)
        }
    }

    /// Suspends until the reply arrives or `nanoseconds` elapse. Returns true
    /// when the reply arrived; callers read it from `value`.
    func wait(nanoseconds: UInt64) async -> Bool {
        guard let id = registerWaiter() else { return true }

        let timer = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: nanoseconds)
            self.expireWaiter(id)
        }
        defer { timer.cancel() }

        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            attach(continuation, to: id)
        }
    }

    /// Registers a waiter id, or nil when the reply already arrived. Kept
    /// synchronous so the async `wait` never locks directly.
    private func registerWaiter() -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return nil }
        let id = nextWaiterID
        nextWaiterID &+= 1
        waiters[id] = Waiter()
        return id
    }

    private func attach(_ continuation: CheckedContinuation<Bool, Never>, to id: UInt64) {
        lock.lock()
        guard var waiter = waiters[id] else {
            // Resolved before the continuation attached.
            let arrived = finished
            lock.unlock()
            continuation.resume(returning: arrived)
            return
        }
        waiter.continuation = continuation
        waiters[id] = waiter
        lock.unlock()
    }

    private func expireWaiter(_ id: UInt64) {
        lock.lock()
        guard let waiter = waiters.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        lock.unlock()
        waiter.continuation?.resume(returning: false)
    }
}

/// Orders one Unix connection's replies. Requests run concurrently, but their
/// replies reach the socket in request order, and a stream mode switch
/// subscribes only after every earlier reply is queued (ack before replay).
private final class UnixConnectionReplyPipeline: @unchecked Sendable {
    /// Bound on replies reserved ahead of the one that may be emitted. In-flight
    /// admitted requests never exceed `UnixSocketServer.maxActiveRequests` (64);
    /// the rest is headroom for replies that legitimately complete out of order.
    static let maxOutstandingRepliesPerConnection = 256

    enum Frame {
        /// Encoded `\n`-terminated reply, or nil for a request with no reply.
        case response(Data?)
        /// `detach` removes the previous subscription and returns the new
        /// generation; `install` subscribes for that generation.
        case stream(
            ack: Data,
            detach: @Sendable () -> UInt64,
            install: @Sendable (UInt64) -> Bool
        )
    }

    let outbound: WebSocketOutboundQueue
    private let condition = NSCondition()
    private let closeConnection: @Sendable () -> Void
    private var nextSlot: UInt64 = 0
    private var nextToEmit: UInt64 = 0
    private var pending: [UInt64: Frame] = [:]
    private var closed = false

    init(outbound: WebSocketOutboundQueue, closeConnection: @escaping @Sendable () -> Void) {
        self.outbound = outbound
        self.closeConnection = closeConnection
    }

    func reserveSlot() -> UInt64? {
        condition.lock(); defer { condition.unlock() }
        guard !closed else { return nil }
        // Replies complete concurrently, but they can only be emitted at the
        // head. A client that pipelines parse errors or stream acks behind one
        // slow admitted request (minutes for bot.peer.ask) would otherwise grow
        // the out-of-order backlog without bound; close it instead.
        guard nextSlot - nextToEmit < Self.maxOutstandingRepliesPerConnection else {
            return nil
        }
        let slot = nextSlot
        nextSlot &+= 1
        return slot
    }

    func complete(slot: UInt64, frame: Frame) {
        var mustClose = false
        condition.lock()
        if !closed {
            pending[slot] = frame
            mustClose = drainLocked()
        }
        condition.unlock()
        condition.broadcast()
        if mustClose { close(shutDownSocket: true) }
    }

    /// Blocks until every reserved reply has been emitted. A client that
    /// half-closed its write side still expects replies it already asked for.
    func waitUntilDrained(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        condition.lock()
        while !closed, nextToEmit < nextSlot, Date() < deadline {
            _ = condition.wait(until: min(deadline, Date().addingTimeInterval(0.05)))
        }
        condition.unlock()
    }

    /// Stops emitting. `shutDownSocket` also wakes the blocked read so the
    /// reader thread runs the connection teardown exactly once.
    func close(shutDownSocket: Bool = false) {
        condition.lock()
        let becameClosed = !closed
        closed = true
        pending.removeAll()
        condition.unlock()
        condition.broadcast()
        if shutDownSocket, becameClosed { closeConnection() }
    }

    /// Emits contiguous completed slots in request order. Call with the
    /// condition held. Returns true when the connection has to close.
    private func drainLocked() -> Bool {
        while let frame = pending.removeValue(forKey: nextToEmit) {
            nextToEmit &+= 1
            switch frame {
            case .response(let data):
                if let data { _ = outbound.enqueueReply(data) }
            case .stream(let ack, let detach, let install):
                // Detach before the ack reaches the wire: no event from the
                // previous subscription can be written after it, and its
                // in-flight frames are stale from this moment on.
                let generation = detach()
                guard outbound.enqueue(ack) == .accepted else {
                    _ = outbound.terminate(errorData: nil, closingData: nil, reason: "queue_full")
                    return true
                }
                // Subscribe only once the ack is queued, so replay and live
                // events cannot overtake it.
                guard install(generation) else { return true }
            }
        }
        return false
    }
}
