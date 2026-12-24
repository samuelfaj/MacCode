import CryptoKit
import Darwin
import Foundation
import Persistence
import RemoteCodeTreaty
import os

/// Relay link state for the account avatar badge: green, yellow, red.
public enum RelayHostStatus: Equatable, Sendable {
    /// The host socket is open: iPhones can reach this Mac through the relay.
    case connected
    /// Opening or reopening the host socket.
    case connecting
    /// Stopped (no problem given), or off the relay for the given reason while the client keeps trying.
    case offline(RelayHostProblem?)

    /// One relay is enough for the iPhone, so the best link wins. With both down, a relay that answered
    /// says more than one that did not.
    static func combined(_ links: [RelayHostStatus]) -> RelayHostStatus {
        if links.contains(.connected) { return .connected }
        if links.contains(.connecting) { return .connecting }
        return links.first { $0 != .offline(.unreachable) } ?? links.first ?? .offline(nil)
    }
}

/// Why the Mac is not on the relay.
public enum RelayHostProblem: Equatable, Sendable {
    case signedOut
    /// The relay refused the account session; the client renews it before each new attempt.
    case sessionRejected
    /// No network, no DNS, no TLS, or no answer in time.
    case unreachable
    /// The relay, or the proxy in front of it, answered with this HTTP status.
    case refused(Int)
    /// Another Mac with the same identity keeps taking this Mac's place.
    case replaced
}

/// Keeps the Mac's `/v1/host` socket open on the relay and bridges every relay
/// stream into the local HTTP server through a socketpair. Untrusted initiator keys never reach the HTTP server.
public final class RelayHostClient: @unchecked Sendable {
    private final class Stream {
        let socket: RelayWebSocket
        var deviceId: String?
        var fd: Int32 = -1
        var terminated = false
        init(socket: RelayWebSocket) { self.socket = socket }
    }

    private let server: DirectHTTPServer
    private let relayBase: URL
    private let serverId: String
    private let hostStatic: Curve25519.KeyAgreement.PrivateKey
    private let accessToken: @Sendable () -> String?
    /// Whose session `accessToken` belongs to.
    private let accountId: @Sendable () -> String?
    /// Renews the Private session after the relay rejected the stored token.
    private let refreshAccessToken: @Sendable (_ rejected: String) async -> Void
    private let trustedDeviceForRelayKey: @Sendable (Data) -> String?
    private let webSocketFactory: @Sendable (URLRequest) -> RelayWebSocket
    private let pingInterval: TimeInterval
    private let rxTimeout: TimeInterval
    private let openTimeout: TimeInterval
    private let probeTimeout: TimeInterval

    /// NSLog text is hidden by macOS 27; these lines stay readable in Console.
    private static let log = Logger(subsystem: "io.remotecode.app", category: "relay")

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var hostSocket: RelayWebSocket?
    private var hostRx: RxClock?
    private var dialedAccount: String?
    private var streams: [String: Stream] = [:]
    private var connected = false
    private var running = false
    /// Set by `reconnectNow()`: the next reconnect wait is skipped.
    private var skipWait = false
    /// Set for the backoff after repeated 401s: a refresh that saves posts an
    /// account change every time, and honouring it would dial at network speed.
    private var authBackoff = false
    private var revokeObserver: NSObjectProtocol?

    public var onStatusChange: ((Bool) -> Void)?

    /// Posted on the main queue with the new `RelayHostStatus` as the object.
    public static let statusDidChangeNotification = Notification.Name("rc2RelayHostStatusDidChange")
    /// Failed attempts in a row before the badge turns red instead of yellow.
    static let offlineAfterFailures = 3
    private static let hostReplacedCloseCode = 4001
    /// A registration that lasts this long ends a run of displacements.
    static let settledSeconds: TimeInterval = 600
    /// The relay refuses an attempt this app has already replaced with a newer one, so the count
    /// goes on across clients: a late attempt of a stopped client is an old one too.
    private static let instance = UUID().uuidString
    private static var dials = 0
    private static let statusLock = NSLock()
    private static var links: [(client: ObjectIdentifier, status: RelayHostStatus)] = []
    /// Best status of the running clients; read when a view appears.
    public static var currentStatus: RelayHostStatus {
        statusLock.withLock { .combined(links.map(\.status)) }
    }

    /// `nil` takes a stopped client out of the combined status; its loop may still be ending and must not
    /// put it back.
    private func publish(_ status: RelayHostStatus?) {
        let id = ObjectIdentifier(self)
        let (before, after) = Self.statusLock.withLock { () -> (RelayHostStatus, RelayHostStatus) in
            let before = RelayHostStatus.combined(Self.links.map(\.status))
            guard status == nil || isRunning() else { return (before, before) }
            let index = Self.links.firstIndex { $0.client == id }
            switch (index, status) {
            case (let index?, let status?): Self.links[index].status = status
            case (let index?, nil): Self.links.remove(at: index)
            case (nil, let status?): Self.links.append((id, status))
            case (nil, nil): break
            }
            return (before, .combined(Self.links.map(\.status)))
        }
        guard before != after else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.statusDidChangeNotification, object: after)
        }
    }

    public var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return connected
    }

    public init(
        server: DirectHTTPServer,
        relayBase: URL,
        serverId: String,
        hostStatic: Curve25519.KeyAgreement.PrivateKey,
        accessToken: @escaping @Sendable () -> String?,
        accountId: @escaping @Sendable () -> String? = { nil },
        refreshAccessToken: @escaping @Sendable (_ rejected: String) async -> Void = { _ in },
        trustedDeviceForRelayKey: @escaping @Sendable (Data) -> String?,
        webSocketFactory: @escaping @Sendable (URLRequest) -> RelayWebSocket = { URLSessionRelayWebSocket($0) },
        pingInterval: TimeInterval = 10,
        rxTimeout: TimeInterval = 25,
        openTimeout: TimeInterval = 15,
        probeTimeout: TimeInterval = 3
    ) {
        self.server = server
        self.relayBase = relayBase
        self.serverId = serverId
        self.hostStatic = hostStatic
        self.accessToken = accessToken
        self.accountId = accountId
        self.refreshAccessToken = refreshAccessToken
        self.trustedDeviceForRelayKey = trustedDeviceForRelayKey
        self.webSocketFactory = webSocketFactory
        self.pingInterval = pingInterval
        self.rxTimeout = rxTimeout
        self.openTimeout = openTimeout
        self.probeTimeout = probeTimeout
    }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        running = true
        authBackoff = false
        skipWait = false
        revokeObserver = NotificationCenter.default.addObserver(
            forName: DeviceTrustRepository.deviceRevokedNotification, object: nil, queue: nil
        ) { [weak self] note in
            if let id = note.userInfo?["deviceId"] as? String { self?.closeStreams(deviceId: id) }
        }
        task = Task { [weak self] in await self?.runLoop() }
    }

    public func stop() {
        lock.lock()
        running = false
        let loop = task
        task = nil
        let sleeper = sleepTask
        let host = hostSocket
        let open = Array(streams.values)
        let observer = revokeObserver
        revokeObserver = nil
        lock.unlock()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        loop?.cancel()
        sleeper?.cancel()
        host?.close(code: 1000)
        for stream in open { terminate(stream, code: 1001) }
        setConnected(false)
        publish(nil)
    }

    /// The Private session changed: reconnect with it. An open socket stays while the same account is signed
    /// in, so a refresh one relay asked for does not cut the iPhones on the other relay.
    public func accountChanged() {
        let account = currentAccount()
        lock.lock()
        if authBackoff || (connected && dialedAccount == account) { lock.unlock(); return }
        // Latched like reconnectNow: a change that lands before the next wait
        // starts must still skip it (a displaced Mac can wait minutes).
        skipWait = running
        let sleeper = sleepTask
        let host = hostSocket
        let open = Array(streams.values)
        lock.unlock()
        host?.close(code: 1000)
        sleeper?.cancel()
        for stream in open { terminate(stream, code: 1001) }
    }

    /// The network changed. A socket that still answers keeps the iPhones it carries; a dead one is
    /// replaced after `probeTimeout` instead of the receive limit.
    public func networkChanged() {
        let (host, rx) = lock.withLock { connected ? (hostSocket, hostRx) : (nil, nil) }
        guard let host, let rx else { return reconnectNow() }
        let asked = Date()
        // Its own task: a send on a dead link may never return.
        Task { try? await host.sendText(#"{"type":"ping"}"#) }
        Task { [weak self, probeTimeout] in
            try? await Task.sleep(nanoseconds: UInt64(probeTimeout * 1_000_000_000))
            guard let self, rx.lastReceived < asked, self.lock.withLock({ self.hostSocket === host }) else { return }
            Self.log.notice("network changed, no answer on the open socket: dialing again")
            self.reconnectNow()
        }
    }

    /// Wake: drop the current host socket and reconnect without waiting out backoff. `keepingSocket` is for a person's
    /// request: it only ends the wait, so asking twice does not cut a dial that needs a few seconds.
    public func reconnectNow(keepingSocket: Bool = false) {
        lock.lock()
        guard running else { lock.unlock(); return }
        skipWait = true
        let sleeper = sleepTask
        let host = keepingSocket ? nil : hostSocket
        lock.unlock()
        host?.close(code: 1000)
        sleeper?.cancel()
    }

    var openStreamCount: Int {
        lock.lock(); defer { lock.unlock() }
        return streams.count
    }

    /// Closes open relay streams of a revoked device (also on `DeviceTrustRepository.deviceRevokedNotification`).
    public func closeStreams(deviceId: String) {
        lock.lock()
        let matching = streams.values.filter { $0.deviceId == deviceId }
        lock.unlock()
        for stream in matching { terminate(stream, code: 4401) }
    }

    // MARK: - Control loop

    private func setConnected(_ value: Bool) {
        lock.lock()
        let changed = connected != value
        connected = value
        lock.unlock()
        if value { publish(.connected) }
        if changed { onStatusChange?(value) }
    }

    /// nil when signed out.
    private func currentAccount() -> String? {
        guard let token = accessToken(), !token.isEmpty else { return nil }
        return accountId() ?? token
    }

    private func isRunning() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    /// Reconnect delay. `roll` is a uniform sample in 0...1. An opened socket reconnects at once (0–250 ms);
    /// otherwise exponential 1, 2, 4, 8 s, capped at 15 s, with ±20% jitter.
    static func reconnectDelay(opened: Bool, failures: Int, roll: Double) -> Double {
        if opened { return roll * 0.25 }
        let base = min(15, pow(2, Double(max(failures, 1) - 1)))
        return base * (0.8 + 0.4 * roll)
    }

    /// Wait before taking the place back from another host with the same identity. Two such Macs settle
    /// at one attempt every 5 minutes each; neither ever stops trying.
    static func displacedDelay(displacements: Int, roll: Double) -> Double {
        let base = [2, 10, 60, 300][min(max(displacements, 1), 4) - 1]
        return Double(base) * (0.8 + 0.4 * roll)
    }

    private func wait(_ seconds: Double) async {
        let sleeper = Task<Void, Never> { _ = try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        lock.lock()
        if skipWait { skipWait = false; lock.unlock(); sleeper.cancel(); return }
        sleepTask = sleeper
        lock.unlock()
        if !isRunning() { sleeper.cancel() }
        await sleeper.value
        lock.lock(); sleepTask = nil; skipWait = false; lock.unlock()
    }

    private func authorizedRequest(_ url: URL, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    /// Ends only when the client is stopped. Whatever closed the last socket, there is a next attempt.
    private func runLoop() async {
        let relay = relayBase.host ?? "-"
        var failures = 0
        var displacements = 0
        var consecutiveAuthRejections = 0
        var problem: RelayHostProblem?
        while !Task.isCancelled, isRunning() {
            // Read before the token: a sign-in that lands between the two must look like a change.
            let account = accountId()
            guard let token = accessToken(), !token.isEmpty else {
                publish(.offline(.signedOut))
                await wait(60)
                continue
            }
            publish(problem.map(RelayHostStatus.offline) ?? .connecting)
            let dial = Self.statusLock.withLock { Self.dials += 1; return Self.dials }
            var hostRequest = authorizedRequest(RelayEndpoints.host(base: relayBase, serverId: serverId), token: token)
            hostRequest.setValue("1", forHTTPHeaderField: RelayMux.hostHeader)
            hostRequest.setValue("\(Self.instance):\(dial)", forHTTPHeaderField: RelayMux.dialHeader)
            let socket = webSocketFactory(hostRequest)
            lock.lock(); hostSocket = socket; dialedAccount = account ?? token; lock.unlock()
            let dialed = Date()
            let opened = await serveHost(socket)
            let lasted = Date().timeIntervalSince(dialed)
            let closeCode = (socket as? RelayCloseCodeReporting)?.closeCode
            failures = opened ? 0 : failures + 1
            lock.lock(); hostSocket = nil; hostRx = nil; lock.unlock()
            socket.close(code: 1000)
            // The relay rejected the session. Retrying the same token never
            // succeeds: refresh it, or let the refresher clear a dead session
            // so the loop waits for a new sign-in instead of dialling forever.
            let upgradeStatus = opened ? nil : (socket as? RelayHTTPStatusReporting)?.upgradeHTTPStatus
            consecutiveAuthRejections = upgradeStatus == 401 ? consecutiveAuthRejections + 1 : 0
            if consecutiveAuthRejections >= 2 {
                lock.withLock { authBackoff = true; skipWait = false }
            }
            if upgradeStatus == 401 {
                await refreshAccessToken(token)
            }
            // A stop()+start() during the awaited refresh owns the state now;
            // the cancelled loop must not mark the new connection as down.
            guard !Task.isCancelled, isRunning() else { break }
            setConnected(false)
            let replaced = closeCode == Self.hostReplacedCloseCode
            if lasted >= Self.settledSeconds { displacements = 0 }
            if replaced { displacements += 1 }
            problem = Self.problem(replacedAgain: replaced && displacements > 1, failures: failures,
                                   upgradeStatus: upgradeStatus)
            let roll = Double.random(in: 0...1)
            let delay = replaced
                ? Self.displacedDelay(displacements: displacements, roll: roll)
                : Self.reconnectDelay(opened: opened, failures: failures, roll: roll)
            Self.log.notice("""
                relay=\(relay, privacy: .public) dial=\(dial) closed opened=\(opened) lasted=\(Int(lasted))s \
                http=\(upgradeStatus ?? 0) code=\(closeCode ?? 0) failures=\(failures) \
                displacements=\(displacements) next=\(delay, format: .fixed(precision: 1))s
                """)
            publish(problem.map(RelayHostStatus.offline) ?? .connecting)
            if lock.withLock({ authBackoff }) { lock.withLock { skipWait = false } }
            await wait(delay)
            lock.withLock { authBackoff = false }
        }
    }

    /// What the badge names; nil while a short interruption is still just "connecting".
    static func problem(replacedAgain: Bool, failures: Int, upgradeStatus: Int?) -> RelayHostProblem? {
        if replacedAgain { return .replaced }
        guard failures >= offlineAfterFailures else { return nil }
        switch upgradeStatus {
        case 401: return .sessionRejected
        case 409: return .replaced
        case let status? where status >= 400: return .refused(status)
        default: return .unreachable
        }
    }

    /// Returns true when the relay answered at least once (a successful open).
    private func serveHost(_ socket: RelayWebSocket) async -> Bool {
        let rx = RxClock(openLimit: openTimeout, steadyLimit: rxTimeout)
        lock.withLock { hostRx = rx }
        let pinger = Task {
            while !Task.isCancelled {
                do { try await socket.sendText(#"{"type":"ping"}"#) }
                catch { socket.close(code: 1000); return }
                do { try await Task.sleep(nanoseconds: UInt64(pingInterval * 1_000_000_000)) }
                catch { return }
            }
        }
        // Receive deadlines must progress even if the outbound socket stalls.
        let watchdog = Task {
            let tick = min(1, pingInterval)
            while !Task.isCancelled {
                if rx.expired { socket.close(code: 1000); return }
                do { try await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000)) }
                catch { return }
            }
        }
        var sessions: [UUID: RelayVirtualSocket] = [:]
        defer {
            pinger.cancel()
            watchdog.cancel()
            // The host socket carried these sessions; without it they are gone.
            for session in sessions.values { session.remoteClosed() }
        }
        var opened = false
        var mux = false
        while !Task.isCancelled {
            guard let message = try? await socket.receiveMessage() else { break }
            rx.touch()
            if !opened {
                opened = true
                setConnected(true)
                Self.log.notice("relay=\(self.relayBase.host ?? "-", privacy: .public) registered")
            }
            if case .binary(let data) = message {
                guard mux, let frame = RelayMux.decodeHost(data) else { continue }
                switch frame {
                case .open(let id, let innerMux):
                    guard sessions[id] == nil else { continue }
                    let session = RelayVirtualSocket(id: id, host: socket)
                    sessions[id] = session
                    Task { [weak self] in
                        await self?.serveSession(id.uuidString.lowercased(), socket: session, innerMux: innerMux)
                    }
                case .data(let id, let payload):
                    sessions[id]?.deliver(payload)
                case .close(let id, _):
                    sessions.removeValue(forKey: id)?.remoteClosed()
                }
                continue
            }
            if case .text(let text) = message, case .hello(let version)? = RelayMux.control(text) {
                mux = version >= 1
                continue
            }
            sessions = sessions.filter { !$0.value.isClosed }
            guard case .text(let text) = message,
                  let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
                  object["type"] as? String == "open",
                  let streamId = object["stream"] as? String,
                  Self.isValidStreamId(streamId) else { continue }
            Task { [weak self] in await self?.handleStream(streamId) }
        }
        return opened
    }

    static func isValidStreamId(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64
            && id.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A)
                || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D }
    }

    // MARK: - Streams

    private func handleStream(_ id: String) async {
        guard let token = accessToken(), !token.isEmpty, isRunning() else { return }
        let socket = webSocketFactory(
            authorizedRequest(RelayEndpoints.stream(base: relayBase, serverId: serverId, streamId: id), token: token))
        await serveSession(id, socket: socket, innerMux: false)
    }

    /// One phone session: Noise respond, device trust, then either one HTTP
    /// connection (legacy) or many, split by inner mux frames.
    private func serveSession(_ id: String, socket: RelayWebSocket, innerMux: Bool) async {
        guard isRunning() else { socket.close(code: 1001); return }
        let started = Date()
        let stream = Stream(socket: socket)
        lock.lock(); streams[id] = stream; lock.unlock()

        var resolvedDevice: String?
        let channel: RelaySecureChannel
        let initiatorKey: Data
        do {
            (channel, initiatorKey) = try await RelaySecureChannel.respond(
                socket: socket, responderStatic: hostStatic, serverId: serverId,
                isTrusted: { key in
                    resolvedDevice = self.trustedDeviceForRelayKey(key)
                    return resolvedDevice != nil
                })
        } catch {
            finish(id, stream)
            Self.log.notice("stream=\(id, privacy: .public) handshake_failed")
            return
        }
        guard let deviceId = resolvedDevice else {
            socket.close(code: 4401)
            finish(id, stream)
            return
        }
        if innerMux {
            lock.lock()
            stream.deviceId = deviceId
            let aborted = stream.terminated
            lock.unlock()
            if aborted || trustedDeviceForRelayKey(initiatorKey) != deviceId {
                socket.close(code: 4401)
                finish(id, stream)
                return
            }
            await RelayInnerMuxBridge(channel: channel, server: server, peer: "relay:" + deviceId).run()
            channel.close(code: 1000)
            finish(id, stream)
            Self.log.notice("session=\(id, privacy: .public) device=\(deviceId, privacy: .public) mux=1 duration=\(Int(Date().timeIntervalSince(started)))s")
            return
        }

        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            socket.close(code: 1013)
            finish(id, stream)
            return
        }
        let (a, b) = (pair[0], pair[1])
        var yes: Int32 = 1
        for fd in [a, b] {
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            DirectHTTPServer.enableCloseOnExec(fd)
        }
        guard server.registerRelayConnection(fd: a) else {
            Darwin.close(b)
            socket.close(code: 1013)
            finish(id, stream)
            return
        }
        lock.lock()
        stream.deviceId = deviceId
        stream.fd = b
        let aborted = stream.terminated
        lock.unlock()
        // stop() or a revoke may have run between the handshake and now; the
        // shutdown makes the HTTP session and both pumps end right away.
        if aborted || trustedDeviceForRelayKey(initiatorKey) != deviceId {
            socket.close(code: 4401)
            shutdown(b, SHUT_RDWR)
        }

        // `b` is non-blocking: the async tasks never park a cooperative thread,
        // and the reader thread waits in poll().
        _ = fcntl(b, F_SETFL, fcntl(b, F_GETFL) | O_NONBLOCK)
        let counters = ByteCounters()
        let live = LiveCount(3)
        let peer = "relay:" + deviceId
        let server = self.server
        Thread.detachNewThread {
            server.serveRelayConnection(fd: a, peer: peer)
        }
        let (outbound, outboundSink) = AsyncStream.makeStream(of: Data.self)
        let teardown: @Sendable () -> Void = {
            counters.markEnded()
            shutdown(b, SHUT_RDWR)
            outboundSink.finish()
        }
        let end: @Sendable () -> Void = { [weak self] in
            teardown()
            guard live.decrement() == 0 else { return }
            self?.finish(id, stream)
            Darwin.close(b)
            Self.log.notice("""
                stream=\(id, privacy: .public) device=\(deviceId, privacy: .public) bytes_in=\(counters.toMac) \
                bytes_out=\(counters.fromMac) duration=\(Int(Date().timeIntervalSince(started)))s
                """)
        }
        // Mac -> iPhone: blocking-style read loop on its own thread.
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                if counters.ended { break }
                if counters.pendingOutbound > 1_048_576 { usleep(5_000); continue }
                var pfd = pollfd(fd: b, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 500)
                if ready < 0, errno == EINTR { continue }
                if ready < 0 { break }
                if ready == 0 { continue }
                let n = read(b, &buffer, buffer.count)
                if n < 0, errno == EINTR || errno == EAGAIN { continue }
                if n <= 0 { break }
                counters.addPending(n)
                outboundSink.yield(Data(buffer[0..<n]))
            }
            end()
        }
        Task {
            for await chunk in outbound {
                do { try await channel.send(chunk) } catch { break }
                counters.sentFromMac(chunk.count)
            }
            // Everything the HTTP server wrote has been sent; now close the relay side.
            channel.close(code: 1000)
            end()
        }
        // iPhone -> Mac
        Task {
            while let data = try? await channel.receive() {
                if await !Self.writeAll(b, data) { break }
                counters.addToMac(data.count)
            }
            end()
        }
    }

    private func finish(_ id: String, _ stream: Stream) {
        lock.lock()
        if streams[id] === stream { streams[id] = nil }
        lock.unlock()
    }

    private func terminate(_ stream: Stream, code: Int) {
        lock.lock()
        stream.terminated = true
        // Under the lock: `end` removes the stream before it closes the fd.
        if stream.fd >= 0 { shutdown(stream.fd, SHUT_RDWR) }
        lock.unlock()
        stream.socket.close(code: code)
    }

    static func writeAll(_ fd: Int32, _ data: Data) async -> Bool {
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { raw in
                write(fd, raw.baseAddress! + offset, raw.count - offset)
            }
            if n > 0 { offset += n; continue }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN {
                if (try? await Task.sleep(nanoseconds: 2_000_000)) == nil { return false }
                continue
            }
            return false
        }
        return true
    }
}

private final class RxClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    private var received = false
    private let openLimit: TimeInterval
    private let steadyLimit: TimeInterval
    init(openLimit: TimeInterval, steadyLimit: TimeInterval) {
        self.openLimit = openLimit
        self.steadyLimit = steadyLimit
    }
    /// Before the first message the limit is `openLimit`; afterwards `steadyLimit` of silence is dead.
    func touch() { lock.lock(); last = Date(); received = true; lock.unlock() }
    var lastReceived: Date { lock.withLock { last } }
    var expired: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(last) > (received ? steadyLimit : openLimit)
    }
}

private final class ByteCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var toMacValue: Int64 = 0
    private var fromMacValue: Int64 = 0
    private var pending = 0
    private var endedValue = false
    func markEnded() { lock.lock(); endedValue = true; lock.unlock() }
    var ended: Bool { lock.lock(); defer { lock.unlock() }; return endedValue }
    func addToMac(_ n: Int) { lock.lock(); toMacValue += Int64(n); lock.unlock() }
    func addPending(_ n: Int) { lock.lock(); pending += n; lock.unlock() }
    func sentFromMac(_ n: Int) { lock.lock(); pending -= n; fromMacValue += Int64(n); lock.unlock() }
    var pendingOutbound: Int { lock.lock(); defer { lock.unlock() }; return pending }
    var toMac: Int64 { lock.lock(); defer { lock.unlock() }; return toMacValue }
    var fromMac: Int64 { lock.lock(); defer { lock.unlock() }; return fromMacValue }
}

private final class LiveCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ value: Int) { self.value = value }
    func decrement() -> Int { lock.lock(); defer { lock.unlock() }; value -= 1; return value }
}
