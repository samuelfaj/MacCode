import Darwin
import Foundation
import RemoteCodeTreaty

/// One phone session carried as DATA/CLOSE frames on the Mac's host socket.
/// It looks like a relay WebSocket to `RelaySecureChannel`.
final class RelayVirtualSocket: RelayWebSocket, @unchecked Sendable {
    let id: UUID
    private let host: RelayWebSocket
    private let lock = NSLock()
    private var queue: [Data] = []
    private var waiters: [CheckedContinuation<RelayMessage, Error>] = []
    private var closed = false

    init(id: UUID, host: RelayWebSocket) {
        self.id = id
        self.host = host
    }

    var isClosed: Bool { lock.withLock { closed } }

    func deliver(_ payload: Data) {
        let waiter = lock.withLock { () -> CheckedContinuation<RelayMessage, Error>? in
            guard !closed else { return nil }
            if waiters.isEmpty { queue.append(payload); return nil }
            return waiters.removeFirst()
        }
        waiter?.resume(returning: .binary(payload))
    }

    /// The relay or the host socket ended this session; nothing is sent back.
    func remoteClosed() {
        let pending = lock.withLock { () -> [CheckedContinuation<RelayMessage, Error>] in
            closed = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in pending { waiter.resume(throwing: URLError(.networkConnectionLost)) }
    }

    func send(_ data: Data) async throws {
        guard !isClosed else { throw URLError(.networkConnectionLost) }
        try await host.send(RelayMux.encode(.data(session: id, payload: data)))
    }

    func sendText(_ text: String) async throws {
        throw RelayChannelError.unexpectedTextFrame
    }

    func receiveMessage() async throws -> RelayMessage {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !queue.isEmpty {
                let payload = queue.removeFirst()
                lock.unlock()
                continuation.resume(returning: .binary(payload))
            } else if closed {
                lock.unlock()
                continuation.resume(throwing: URLError(.networkConnectionLost))
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func close(code: Int) {
        guard lock.withLock({ () -> Bool in
            defer { closed = true }
            return !closed
        }) else { return }
        remoteClosed()
        let host = self.host
        let frame = RelayMux.encode(.close(session: id, code: UInt16(clamping: code)))
        Task { try? await host.send(frame) }
    }
}

/// Per-stream outbound queues for one mux session. One writer still sends every
/// frame, so the Noise nonce order is the send order; picking one frame per
/// stream instead of one FIFO keeps a bulk response from delaying a short
/// response or heartbeat on another stream.
final class RelayInnerOutboundQueue: @unchecked Sendable {
    static let totalBudgetBytes = 4 * 1_048_576
    static let minimumStreamBudgetBytes = 32 * 1_024

    private let lock = NSLock()
    private var control: [Data] = []
    private var frames: [UInt32: [Data]] = [:]
    private var bytes: [UInt32: Int] = [:]
    private var order: [UInt32] = []
    private var accepting = Set<UInt32>()
    private var wakeupPending = false

    /// True once this stream holds its fair share of the session budget. Only
    /// that stream's reader waits; every other stream keeps reading.
    func isSaturated(stream: UInt32, activeStreams: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let share = max(
            Self.minimumStreamBudgetBytes,
            Self.totalBudgetBytes / max(1, activeStreams)
        )
        return (bytes[stream] ?? 0) >= share
    }

    func open(stream: UInt32) {
        lock.withLock { _ = accepting.insert(stream) }
    }

    /// Stream ids are single-use. Discard unsent frames even after local EOF,
    /// and revoke admission before a racing socket read can enqueue more DATA.
    func discard(stream: UInt32) {
        lock.withLock {
            accepting.remove(stream)
            frames[stream] = nil
            bytes[stream] = nil
            order.removeAll { $0 == stream }
        }
    }

    /// True when the writer must be woken; a burst shares one wakeup.
    @discardableResult
    func enqueue(_ frame: Data, stream: UInt32, closing: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard accepting.contains(stream) else { return false }
        if closing { accepting.remove(stream) }
        if frames[stream] == nil {
            frames[stream] = []
            order.append(stream)
        }
        frames[stream]!.append(frame)
        bytes[stream, default: 0] += frame.count
        return markWakeupLocked()
    }

    /// Rejected OPEN has no DATA; its CLOSE may overtake unrelated stream queues.
    @discardableResult
    func enqueueControl(_ frame: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        control.append(frame)
        return markWakeupLocked()
    }

    /// The writer consumes a wakeup before draining; anything enqueued after
    /// this point requests another wakeup, so no frame is left without one.
    func beginDrain() {
        lock.lock(); wakeupPending = false; lock.unlock()
    }

    private func markWakeupLocked() -> Bool {
        guard !wakeupPending else { return false }
        wakeupPending = true
        return true
    }

    /// One frame per round-robin turn, control first. A stream's DATA/CLOSE keep
    /// their relative order because they share that stream's queue.
    func dequeue() -> Data? {
        lock.lock(); defer { lock.unlock() }
        if !control.isEmpty { return control.removeFirst() }
        while !order.isEmpty {
            let stream = order.removeFirst()
            guard var queued = frames[stream], !queued.isEmpty else {
                frames[stream] = nil
                bytes[stream] = nil
                continue
            }
            let frame = queued.removeFirst()
            bytes[stream] = max(0, (bytes[stream] ?? 0) - frame.count)
            if queued.isEmpty {
                frames[stream] = nil
                bytes[stream] = nil
            } else {
                frames[stream] = queued
                order.append(stream)
            }
            return frame
        }
        return nil
    }
}

/// Splits one Noise session into many HTTP connections to the local server.
/// Every inner stream gets its own socketpair, exactly like a legacy relay stream.
final class RelayInnerMuxBridge: @unchecked Sendable {
    private final class Inner: @unchecked Sendable {
        let fd: Int32
        let inbound: AsyncStream<Data>.Continuation
        private let lock = NSLock()
        private var endedValue = false
        private var live = 2
        init(fd: Int32, inbound: AsyncStream<Data>.Continuation) {
            self.fd = fd
            self.inbound = inbound
        }
        var ended: Bool { lock.withLock { endedValue } }
        /// True only the first time.
        func markEnded() -> Bool { lock.withLock { defer { endedValue = true }; return !endedValue } }
        /// True when both the reader and the writer finished; then the fd may be closed.
        func release() -> Bool { lock.withLock { live -= 1; return live == 0 } }
    }

    private let channel: RelaySecureChannel
    private let server: DirectHTTPServer
    private let peer: String
    private let lock = NSLock()
    private var inners: [UInt32: Inner] = [:]
    private var usedIds = Set<UInt32>()
    private let outbound = RelayInnerOutboundQueue()
    private let wakeups: AsyncStream<Void>
    private let wakeupSink: AsyncStream<Void>.Continuation

    init(channel: RelaySecureChannel, server: DirectHTTPServer, peer: String) {
        self.channel = channel
        self.server = server
        self.peer = peer
        (wakeups, wakeupSink) = AsyncStream.makeStream(of: Void.self)
    }

    /// Returns when the session ends; every inner connection is closed by then.
    func run() async {
        // One writer keeps the Noise nonce order equal to the send order.
        let writer = Task { [channel, outbound, wakeups] in
            var failed = false
            for await _ in wakeups {
                if failed { break }
                outbound.beginDrain()
                while let frame = outbound.dequeue() {
                    do { try await channel.send(frame) } catch { failed = true; break }
                }
            }
            channel.close(code: 1000)
        }
        receive: while let plaintext = try? await channel.receive() {
            guard let frame = RelayMux.decodeInner(plaintext) else { continue }
            switch frame {
            case .open(let id):
                guard open(id) else {
                    channel.close(code: 4400)
                    break receive
                }
            case .data(let id, let payload):
                lock.withLock { inners[id] }?.inbound.yield(payload)
            case .close(let id):
                outbound.discard(stream: id)
                lock.withLock { inners[id] }?.inbound.finish()
            }
        }
        let open = lock.withLock { Array(inners.values) }
        for inner in open { end(inner, notify: false) }
        wakeupSink.finish()
        writer.cancel()
        await writer.value
    }

    private func isStreamSaturated(_ id: UInt32) -> Bool {
        let active = lock.withLock { inners.count }
        return outbound.isSaturated(stream: id, activeStreams: active)
    }

    private func enqueue(_ frame: Data, stream: UInt32, closing: Bool = false) {
        if outbound.enqueue(frame, stream: stream, closing: closing) { _ = wakeupSink.yield(()) }
    }

    private func enqueueControl(_ frame: Data) {
        if outbound.enqueueControl(frame) { _ = wakeupSink.yield(()) }
    }

    /// False for a reused id, which is a protocol violation.
    private func open(_ id: UInt32) -> Bool {
        let accepted = lock.withLock { () -> Bool? in
            guard usedIds.insert(id).inserted else { return nil }
            return inners.count < RelayMux.maxInnerStreams
        }
        guard let accepted else { return false }
        guard accepted else {
            enqueueControl(RelayMux.encode(.close(stream: id)))
            return true
        }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            enqueueControl(RelayMux.encode(.close(stream: id)))
            return true
        }
        let (a, b) = (pair[0], pair[1])
        var yes: Int32 = 1
        for fd in [a, b] {
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            DirectHTTPServer.enableCloseOnExec(fd)
        }
        guard server.registerRelayConnection(fd: a) else {
            // The registry already shut down and closed `a` on rejection; closing
            // it again could close an unrelated descriptor that reused the number.
            Darwin.close(b)
            enqueueControl(RelayMux.encode(.close(stream: id)))
            return true
        }
        _ = fcntl(b, F_SETFL, fcntl(b, F_GETFL) | O_NONBLOCK)
        let (inbound, inboundSink) = AsyncStream.makeStream(of: Data.self)
        let inner = Inner(fd: b, inbound: inboundSink)
        outbound.open(stream: id)
        lock.withLock { inners[id] = inner }
        let server = self.server, peer = self.peer
        Thread.detachNewThread { server.serveRelayConnection(fd: a, peer: peer) }

        // iPhone -> Mac: in order, never blocking the session receive loop.
        Task { [weak self] in
            var delivered = true
            for await chunk in inbound {
                if await !RelayHostClient.writeAll(b, chunk) { delivered = false; break }
            }
            // A phone CLOSE needs no answer; a local write failure must reach the phone.
            self?.end(inner, id: id, notify: !delivered)
            if inner.release() { Darwin.close(b) }
        }
        // Mac -> iPhone
        Thread.detachNewThread { [weak self] in
            var buffer = [UInt8](repeating: 0, count: RelayMux.maxInnerPayload)
            while !inner.ended {
                if self?.isStreamSaturated(id) == true {
                    usleep(5_000)
                    continue
                }
                var pfd = pollfd(fd: b, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 500)
                if ready < 0, errno == EINTR { continue }
                if ready < 0 { break }
                if ready == 0 { continue }
                let n = read(b, &buffer, buffer.count)
                if n < 0, errno == EINTR || errno == EAGAIN { continue }
                if n <= 0 { break }
                self?.enqueue(
                    RelayMux.encode(.data(stream: id, payload: Data(buffer[0..<n]))),
                    stream: id
                )
            }
            self?.end(inner, id: id, notify: true)
            if inner.release() { Darwin.close(b) }
        }
        return true
    }

    private func end(_ inner: Inner, id: UInt32? = nil, notify: Bool) {
        guard inner.markEnded() else { return }
        if let id {
            lock.withLock { if inners[id] === inner { inners[id] = nil } }
            // Same stream queue as DATA: a CLOSE must never overtake response bytes.
            if notify { enqueue(RelayMux.encode(.close(stream: id)), stream: id, closing: true) }
        }
        shutdown(inner.fd, SHUT_RDWR)
        inner.inbound.finish()
    }
}
