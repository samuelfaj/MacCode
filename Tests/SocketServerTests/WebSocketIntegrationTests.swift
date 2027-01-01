import XCTest
@testable import SocketServer
import CoreModel
import Darwin

/// QA-mac:45 -- real-socket integration coverage for `/v1/ws`. Previously only
/// `WebSocketOutboundQueue` and `pongFrame` were unit-tested; nothing exercised
/// the actual upgrade handshake or event delivery over a live socket. These tests
/// stand up a real loopback `DirectHTTPServer` and drive it with a real
/// `URLSessionWebSocketTask`, so the handshake, EventBus subscription, framed
/// delivery, and the `x-rc2-since-seq` delta slice are all proven end-to-end.
@MainActor
final class WebSocketIntegrationTests: XCTestCase {

    func testResumeCursorRequiresMatchingHostAndBootEpoch() {
        XCTAssertEqual(
            DirectHTTPServer.acceptedResumeSequence(
                requestedSinceSequence: 12,
                requestedResumeHost: "host-a",
                requestedResumeBootEpoch: 7,
                serverId: "host-a",
                bootEpoch: 7,
                currentSequence: 20
            ),
            12
        )
        XCTAssertEqual(
            DirectHTTPServer.acceptedResumeSequence(
                requestedSinceSequence: 12,
                requestedResumeHost: "host-a",
                requestedResumeBootEpoch: 6,
                serverId: "host-a",
                bootEpoch: 7,
                currentSequence: 20
            ),
            0,
            "a Mac restart must force a fresh baseline instead of replaying a prior epoch"
        )
        XCTAssertEqual(
            DirectHTTPServer.acceptedResumeSequence(
                requestedSinceSequence: 12,
                requestedResumeHost: nil,
                requestedResumeBootEpoch: nil,
                serverId: "host-a",
                bootEpoch: 7,
                currentSequence: 20
            ),
            12,
            "legacy clients without the optional envelope retain the since-seq contract"
        )
    }

    private func startServer(
        clientReceiveTimeoutSeconds: Int = 20,
        webSocketOutboundMaxQueuedBytes: Int = DirectHTTPServer.maxWebSocketOutboundQueuedBytes,
        serverId: String = "test-host",
        bootEpoch: UInt64 = 42
    ) throws -> (DirectHTTPServer, UInt16) {
        let port = UInt16.random(in: 33000...44000)
        let server = DirectHTTPServer(port: port, loopbackOnly: true,
                                      dispatcher: JSONRPCDispatcher(router: FakeRouter()),
                                      serverId: serverId,
                                      bootEpoch: bootEpoch,
                                      clientReceiveTimeoutSeconds: clientReceiveTimeoutSeconds,
                                      webSocketOutboundMaxQueuedBytes: webSocketOutboundMaxQueuedBytes)
        try server.start()
        return (server, port)
    }

    private func wsTask(port: UInt16, sinceSeq: Int64?) -> URLSessionWebSocketTask {
        var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v1/ws")!)
        if let s = sinceSeq { req.setValue("\(s)", forHTTPHeaderField: "x-rc2-since-seq") }
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        return task
    }

    /// Receive frames until one with `kind == wantedKind` arrives (skipping
    /// heartbeats and any unrelated event), or fail once the frame budget is spent.
    private func receiveEvent(_ task: URLSessionWebSocketTask, kind wantedKind: String,
                              budget: Int = 50) async throws -> [String: Any] {
        for _ in 0..<budget {
            let message = try await task.receive()
            let data: Data
            switch message {
            case .data(let d): data = d
            case .string(let s): data = Data(s.utf8)
            @unknown default: continue
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if obj["type"] as? String == "heartbeat" { continue }
            if obj["kind"] as? String == wantedKind { return obj }
        }
        XCTFail("did not receive an event of kind \(wantedKind) within the frame budget")
        return [:]
    }

    private enum TimeoutError: Error { case timedOut }

    private func receiveWithTimeout(_ task: URLSessionWebSocketTask, seconds: Double = 2) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask {
                try await task.receive()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimeoutError.timedOut
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func waitUntil(timeoutSeconds: Double = 2, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func object(from message: URLSessionWebSocketTask.Message) throws -> [String: Any] {
        let data: Data
        switch message {
        case .data(let value): data = value
        case .string(let value): data = Data(value.utf8)
        @unknown default: throw TimeoutError.timedOut
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func uniqueEventKind(_ prefix: String) -> String {
        let suffix = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        return "\(prefix).\(suffix)"
    }

    private func connectRawLoopback(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(fd)
            throw POSIXError(.ECONNREFUSED)
        }
        return fd
    }

    private func writeAll(_ data: Data, to fd: Int32) throws {
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { bytes in
                Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), data.count - offset)
            }
            guard written > 0 else { throw POSIXError(.EIO) }
            offset += written
        }
    }

    private func maskedPing(payload: [UInt8]) -> Data {
        let mask: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
        var frame: [UInt8] = [0x89, 0x80 | UInt8(payload.count)]
        frame.append(contentsOf: mask)
        frame.append(contentsOf: payload.enumerated().map { index, byte in
            byte ^ mask[index & 3]
        })
        return Data(frame)
    }

    private func receiveRaw(
        from fd: Int32,
        until expected: Data,
        timeoutSeconds: Double = 2
    ) async -> Data {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var received = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            let count = Darwin.recv(fd, &bytes, bytes.count, MSG_DONTWAIT)
            if count > 0 {
                received.append(bytes, count: count)
                if received.range(of: expected) != nil { return received }
            } else if count == 0 {
                return received
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return received
    }

    func test_CONN001_firstFrameIsCanonicalWelcomeBeforeReplay() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let baseline = EventBus.shared.currentSeq
        let task = wsTask(port: port, sinceSeq: baseline)
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let obj = try object(from: await receiveWithTimeout(task))
        XCTAssertEqual(obj["type"] as? String, "welcome",
                       "the authenticated socket must establish v3 identity before replay or live events")
        XCTAssertEqual(obj["protocolVersion"] as? Int, 3)
        XCTAssertEqual(obj["hostId"] as? String, "test-host")
        XCTAssertGreaterThan((obj["bootEpoch"] as? NSNumber)?.uint64Value ?? 0, 0)
        XCTAssertNotNil(obj["connectionId"] as? String)
        XCTAssertEqual((obj["currentSequence"] as? NSNumber)?.int64Value, baseline)
        XCTAssertNotNil(obj["oldestReplaySequence"])
        XCTAssertEqual((obj["heartbeatIntervalMs"] as? NSNumber)?.int64Value, 10_000)
        XCTAssertEqual((obj["heartbeatTimeoutMs"] as? NSNumber)?.int64Value, 30_000)
        XCTAssertEqual((obj["snapshotTimeoutMs"] as? NSNumber)?.int64Value, 15_000,
                       "C-03: Wi-Fi welcome advertises 15s snapshot progress budget, not heartbeat")
        XCTAssertNotEqual((obj["snapshotTimeoutMs"] as? NSNumber)?.int64Value,
                          (obj["heartbeatTimeoutMs"] as? NSNumber)?.int64Value,
                          "C-03: snapshotTimeoutMs must not equal heartbeatTimeoutMs")
        XCTAssertEqual(obj["capabilities"] as? [String], DirectHTTPServer.welcomeCapabilities(),
                       "the integration contract must track the server's negotiated capability set")
    }

    func test_C06_cellularFilterNegotiatesExtendedHeartbeatBudget() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v1/ws")!)
        req.setValue("\(EventBus.shared.currentSeq)", forHTTPHeaderField: "x-rc2-since-seq")
        req.setValue("cellular-safe", forHTTPHeaderField: "X-RC2-WS-Filter")
        req.setValue("25000", forHTTPHeaderField: "X-RC2-Heartbeat-Interval-Ms")
        req.setValue("90000", forHTTPHeaderField: "X-RC2-Heartbeat-Timeout-Ms")
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let welcome = try object(from: await receiveWithTimeout(task))
        XCTAssertEqual(welcome["type"] as? String, "welcome")
        XCTAssertEqual((welcome["heartbeatIntervalMs"] as? NSNumber)?.int64Value, 25_000,
                       "cellular-safe clients must receive the 25s cellular interval")
        XCTAssertEqual((welcome["heartbeatTimeoutMs"] as? NSNumber)?.int64Value, 90_000,
                       "cellular-safe clients must receive the 90s cellular timeout (C-06)")
        XCTAssertEqual((welcome["snapshotTimeoutMs"] as? NSNumber)?.int64Value, 45_000,
                       "C-03: cellular-safe default snapshot budget is 45s, independent of heartbeat")
    }

    func test_C03_clientProposedSnapshotTimeoutIsAcceptedSeparatelyFromHeartbeat() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v1/ws")!)
        req.setValue("\(EventBus.shared.currentSeq)", forHTTPHeaderField: "x-rc2-since-seq")
        req.setValue("cellular-safe", forHTTPHeaderField: "X-RC2-WS-Filter")
        req.setValue("25000", forHTTPHeaderField: "X-RC2-Heartbeat-Interval-Ms")
        req.setValue("90000", forHTTPHeaderField: "X-RC2-Heartbeat-Timeout-Ms")
        // Low Data client proposes 60s snapshot progress budget.
        req.setValue("60000", forHTTPHeaderField: "X-RC2-Snapshot-Timeout-Ms")
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let welcome = try object(from: await receiveWithTimeout(task))
        XCTAssertEqual((welcome["heartbeatTimeoutMs"] as? NSNumber)?.int64Value, 90_000)
        XCTAssertEqual((welcome["snapshotTimeoutMs"] as? NSNumber)?.int64Value, 60_000,
                       "C-03: host must accept client snapshotTimeoutMs proposal (clamped to 60s max)")
        XCTAssertNotEqual(
            (welcome["snapshotTimeoutMs"] as? NSNumber)?.int64Value,
            (welcome["heartbeatTimeoutMs"] as? NSNumber)?.int64Value
        )
    }

    func test_C03_negotiateSnapshotTimeoutPureHelper() {
        XCTAssertEqual(
            DirectHTTPServer.negotiateSnapshotTimeoutMs(filter: .full, proposedMs: nil),
            15_000
        )
        XCTAssertEqual(
            DirectHTTPServer.negotiateSnapshotTimeoutMs(filter: .cellularSafe(), proposedMs: nil),
            45_000
        )
        XCTAssertEqual(
            DirectHTTPServer.negotiateSnapshotTimeoutMs(filter: .cellularSafe(), proposedMs: 60_000),
            60_000
        )
        XCTAssertEqual(
            DirectHTTPServer.negotiateSnapshotTimeoutMs(filter: .full, proposedMs: 1_000),
            5_000,
            "below minimum clamps up to 5s"
        )
        XCTAssertEqual(
            DirectHTTPServer.negotiateSnapshotTimeoutMs(filter: .full, proposedMs: 120_000),
            60_000,
            "above maximum clamps down to 60s"
        )
    }

    // MARK: - X-RC2-WS-Coalesce-Window-Ms (real HTTP → batcher config)

    /// Boundary under test: WS upgrade headers on a live loopback
    /// `DirectHTTPServer` → negotiation → value passed as
    /// `WebSocketEventBatcher.delay` (observed via the test seam at construction).
    /// Does **not** time-measure frame flush latency (flaky); proves configuration.
    private func connectAndCaptureCoalescingWindowMs(
        server: DirectHTTPServer,
        port: UInt16,
        extraHeaders: [String: String] = [:]
    ) async throws -> Int {
        let captured = LockedOptionalInt()
        let expectation = expectation(description: "coalescing window observed")
        server.webSocketCoalescingWindowObserverForTests = { ms in
            captured.value = ms
            expectation.fulfill()
        }
        defer { server.webSocketCoalescingWindowObserverForTests = nil }

        var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v1/ws")!)
        req.setValue("\(EventBus.shared.currentSeq)", forHTTPHeaderField: "x-rc2-since-seq")
        for (key, value) in extraHeaders {
            req.setValue(value, forHTTPHeaderField: key)
        }
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        // Ensure the upgrade completed (welcome) so the observer path ran.
        let welcome = try object(from: await receiveWithTimeout(task))
        XCTAssertEqual(welcome["type"] as? String, "welcome",
                       "coalesce-window tests require a successful WS upgrade")

        await fulfillment(of: [expectation], timeout: 2.0)
        return try XCTUnwrap(captured.value, "batcher config observer must fire on real upgrade path")
    }

    func test_coalesceWindow_validProposal_reachesBatcherConfig() async throws {
        // WHY: measured clients must be able to propose a bounded window and have
        // the real event path configure WebSocketEventBatcher with that value —
        // not only the pure negotiate helper.
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let ms = try await connectAndCaptureCoalescingWindowMs(
            server: server,
            port: port,
            extraHeaders: ["X-RC2-WS-Coalesce-Window-Ms": "50"]
        )
        XCTAssertEqual(ms, 50,
                       "valid in-range proposal must be the delay ms configured on the batcher")
    }

    func test_coalesceWindow_legacyMissingHeader_preservesWiFiDefault() async throws {
        // WHY: pre-header clients must keep the 15 ms Wi-Fi latency budget.
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let ms = try await connectAndCaptureCoalescingWindowMs(server: server, port: port)
        XCTAssertEqual(ms, DirectHTTPServer.wsCoalescingWindowWiFiMs,
                       "missing header must keep legacy Wi-Fi default (backward compatible)")
    }

    func test_coalesceWindow_legacyMissingHeader_cellularFilter_preservesCellularDefault() async throws {
        // WHY: cellular-safe defaults must remain 100 ms when the header is absent.
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let ms = try await connectAndCaptureCoalescingWindowMs(
            server: server,
            port: port,
            extraHeaders: ["X-RC2-WS-Filter": "cellular-safe"]
        )
        XCTAssertEqual(ms, DirectHTTPServer.wsCoalescingWindowCellularMs,
                       "cellular-safe without proposal must keep the 100 ms legacy default")
    }

    func test_coalesceWindow_malformedHeader_failsClosedToDefault() async throws {
        // WHY: garbage / non-numeric proposals must not change latency behavior.
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let garbage = try await connectAndCaptureCoalescingWindowMs(
            server: server,
            port: port,
            extraHeaders: ["X-RC2-WS-Coalesce-Window-Ms": "not-a-number"]
        )
        XCTAssertEqual(garbage, DirectHTTPServer.wsCoalescingWindowWiFiMs,
                       "malformed header must fail closed to the filter default")

        let zero = try await connectAndCaptureCoalescingWindowMs(
            server: server,
            port: port,
            extraHeaders: ["X-RC2-WS-Coalesce-Window-Ms": "0"]
        )
        XCTAssertEqual(zero, DirectHTTPServer.wsCoalescingWindowWiFiMs,
                       "non-positive proposal must fail closed to the filter default")
    }

    func test_coalesceWindow_outOfRange_clampsAtBounds() async throws {
        // WHY: unbounded proposals must not create unbounded UI delay; host clamps.
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let below = try await connectAndCaptureCoalescingWindowMs(
            server: server,
            port: port,
            extraHeaders: ["X-RC2-WS-Coalesce-Window-Ms": "1"]
        )
        XCTAssertEqual(below, DirectHTTPServer.wsCoalescingWindowMinMs,
                       "below-min proposal must clamp up before batcher config")

        let above = try await connectAndCaptureCoalescingWindowMs(
            server: server,
            port: port,
            extraHeaders: ["X-RC2-WS-Coalesce-Window-Ms": "999999"]
        )
        XCTAssertEqual(above, DirectHTTPServer.wsCoalescingWindowMaxMs,
                       "above-max proposal must clamp down before batcher config")
    }

    func testWebSocketSendsImmediateFrameBeforeReceiveTimeout() async throws {
        let (server, port) = try startServer(clientReceiveTimeoutSeconds: 1)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let task = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let message = try await receiveWithTimeout(task, seconds: 0.5)
        let data: Data
        switch message {
        case .data(let d): data = d
        case .string(let s): data = Data(s.utf8)
        @unknown default:
            XCTFail("unexpected websocket message type")
            return
        }
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["type"] as? String, "welcome",
                       "the host must send v3 identity immediately and before the receive timeout")
    }

    func testWebSocketAnswersTheInitialIOSPingWhileReceivingTheImmediateWelcome() async throws {
        let (server, port) = try startServer(clientReceiveTimeoutSeconds: 5)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let task = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
        defer { task.cancel(with: .normalClosure, reason: nil) }
        let welcome = expectation(description: "the receive pump drains the immediate welcome")
        let receiver = Task {
            var sawFirstMessage = false
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard !sawFirstMessage else { continue }
                    sawFirstMessage = true
                    let data: Data
                    switch message {
                    case .data(let value): data = value
                    case .string(let value): data = Data(value.utf8)
                    @unknown default:
                        XCTFail("unexpected websocket message type")
                        return
                    }
                    let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    XCTAssertEqual(obj["type"] as? String, "welcome",
                                   "the receive pump must preserve the first application frame")
                    welcome.fulfill()
                } catch {
                    return
                }
            }
        }
        defer { receiver.cancel() }
        let pong = expectation(description: "the host answers URLSession's initial ping")
        task.sendPing { error in
            XCTAssertNil(error,
                         "iOS uses this pong as its transport barrier before replaying missed events")
            pong.fulfill()
        }

        await fulfillment(of: [pong, welcome], timeout: 2)
    }

    func testWebSocketPreservesInitialPingCoalescedWithHTTPUpgrade() async throws {
        // WHY: Foundation/iOS may put the first ping in the same TCP read as
        // the HTTP upgrade. Node-style clients normally wait for 101 before
        // writing a frame. Both wire orderings must reach wsServeLoop.
        let (server, port) = try startServer(clientReceiveTimeoutSeconds: 2)
        defer { server.stop() }
        let fd = try connectRawLoopback(port: port)
        defer { Darwin.close(fd) }
        let payload = Array("iOS".utf8)
        let requestText: String = "GET /v1/ws HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Version: 13\r\n" +
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
            "X-RC2-Since-Seq: \(EventBus.shared.currentSeq)\r\n\r\n"
        let request = Data(requestText.utf8)
        try writeAll(request + maskedPing(payload: payload), to: fd)

        let pong = Data([0x8A, UInt8(payload.count)] + payload)
        let response = await receiveRaw(from: fd, until: pong)
        XCTAssertNotNil(
            response.range(of: Data("HTTP/1.1 101 Switching Protocols".utf8)),
            "the raw client must complete the HTTP upgrade"
        )
        XCTAssertNotNil(
            response.range(of: pong),
            "the ping already buffered after the upgrade headers must receive a pong"
        )
    }

    func test_CONN002_malformedOrUnknownClientEnvelope_failsClosedWithTypedErrorAndClosing() async throws {
        for invalid in [
            "{not-json",
            #"{"protocolVersion":3,"type":"unknown","unexpected":true}"#,
            #"{"jsonrpc":"2.0","id":"1","method":"system.ping","params":{}}"#,
        ] {
            let (server, port) = try startServer()
            let task = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
            let welcome = try object(from: await receiveWithTimeout(task))
            XCTAssertEqual(welcome["type"] as? String, "welcome")

            try await task.send(.string(invalid))
            let error = try object(from: await receiveWithTimeout(task))
            XCTAssertEqual(error["type"] as? String, "error")
            XCTAssertEqual(error["protocolVersion"] as? Int, 3)
            XCTAssertEqual(error["code"] as? String, "protocolError")
            XCTAssertEqual(error["retryable"] as? Bool, false)
            XCTAssertNil(error["unexpected"], "safe protocol diagnostics must never echo unknown input fields")

            let closing = try object(from: await receiveWithTimeout(task))
            XCTAssertEqual(closing["type"] as? String, "closing")
            XCTAssertEqual(closing["reason"] as? String, "protocolError")
            XCTAssertEqual(closing["retryable"] as? Bool, false)
            task.cancel(with: .normalClosure, reason: nil)
            server.stop()
        }
    }

    func test_CONN003_eventFrameUsesWelcomeOwnershipAndContiguousSequence() async throws {
        let (server, port) = try startServer(serverId: "event-host")
        defer { server.stop() }
        let baseline = EventBus.shared.currentSeq
        let task = wsTask(port: port, sinceSeq: baseline)
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let welcome = try object(from: await receiveWithTimeout(task))
        XCTAssertEqual(welcome["type"] as? String, "welcome")
        let connectionId = try XCTUnwrap(welcome["connectionId"] as? String)
        let bootEpoch = try XCTUnwrap((welcome["bootEpoch"] as? NSNumber)?.uint64Value)
        let kind = uniqueEventKind("test.ws.typed_event")
        EventBus.shared.publishRawForTesting(kind: kind, payload: .object(["value": .number(7)]))

        let event = try await receiveEvent(task, kind: kind)
        XCTAssertEqual(event["type"] as? String, "event")
        XCTAssertEqual(event["protocolVersion"] as? Int, 3)
        XCTAssertEqual(event["connectionId"] as? String, connectionId)
        XCTAssertEqual(event["hostId"] as? String, "event-host")
        XCTAssertEqual((event["bootEpoch"] as? NSNumber)?.uint64Value, bootEpoch)
        XCTAssertEqual((event["sequence"] as? NSNumber)?.int64Value, baseline + 1)
        XCTAssertNil(event["seq"], "v3 events must use the canonical sequence field")
    }

    func testRetainedTokenSaverDigestReplaysWithoutInvalidEventClose() async throws {
        // WHY: token_saver.digest is retained before mobile reconnect. The
        // canonical underscore namespace must replay as an event instead of
        // terminating the new socket with closing.reason=invalidEvent.
        let baseline = EventBus.shared.currentSeq
        EventBus.shared.publish(
            kind: .tokenSaverDigest,
            payload: .object(["enabled": .bool(false)])
        )
        let (server, port) = try startServer(serverId: "token-saver-host")
        defer { server.stop() }
        let task = wsTask(port: port, sinceSeq: baseline)
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let welcome = try object(from: await receiveWithTimeout(task))
        XCTAssertEqual(welcome["type"] as? String, "welcome")
        let event = try await receiveEvent(task, kind: "token_saver.digest")
        XCTAssertEqual(event["type"] as? String, "event")
        XCTAssertEqual((event["sequence"] as? NSNumber)?.int64Value, baseline + 1)
        XCTAssertEqual(event["hostId"] as? String, "token-saver-host")
    }

    func test_CONN005_welcomeExposesReplayWindowForGapDetection() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        EventBus.shared.publishRawForTesting(kind: "test.ws.replay_window", payload: .object([:]))
        let expected = EventBus.shared.snapshot()
        let task = wsTask(port: port, sinceSeq: expected.lastSeq)
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let welcome = try object(from: await receiveWithTimeout(task))
        XCTAssertEqual((welcome["currentSequence"] as? NSNumber)?.int64Value, expected.lastSeq)
        XCTAssertEqual(
            (welcome["oldestReplaySequence"] as? NSNumber)?.int64Value,
            expected.recent.first?.seq ?? expected.lastSeq
        )
    }

    func test_CONN006_simultaneousSocketsUseDistinctConnectionIDsWithOneHostEpoch() async throws {
        let baselineSubscribers = EventBus.shared.subscriberCountForTests
        let (server, port) = try startServer(serverId: "stable-host")
        defer { server.stop() }

        let first = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
        let second = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
        defer {
            first.cancel(with: .normalClosure, reason: nil)
            second.cancel(with: .normalClosure, reason: nil)
        }
        async let firstMessage = receiveWithTimeout(first)
        async let secondMessage = receiveWithTimeout(second)
        let firstWelcome = try object(from: await firstMessage)
        let secondWelcome = try object(from: await secondMessage)
        let firstConnection = try XCTUnwrap(firstWelcome["connectionId"] as? String)
        let secondConnection = try XCTUnwrap(secondWelcome["connectionId"] as? String)
        XCTAssertNotEqual(secondConnection, firstConnection,
                          "connectionId must identify one physical socket, not the host process")
        XCTAssertEqual(firstWelcome["hostId"] as? String, "stable-host")
        XCTAssertEqual(secondWelcome["hostId"] as? String, "stable-host")
        XCTAssertEqual(
            (secondWelcome["bootEpoch"] as? NSNumber)?.uint64Value,
            (firstWelcome["bootEpoch"] as? NSNumber)?.uint64Value
        )

        first.cancel(with: .normalClosure, reason: nil)
        second.cancel(with: .normalClosure, reason: nil)
        let cleanedUp = await waitUntil {
            EventBus.shared.subscriberCountForTests == baselineSubscribers
        }
        XCTAssertTrue(cleanedUp)
    }

    func test_CONN006_controlledHostRestartKeepsHostIDAndChangesBootEpoch() async throws {
        let (firstServer, firstPort) = try startServer(serverId: "restart-host", bootEpoch: 41)
        let first = wsTask(port: firstPort, sinceSeq: EventBus.shared.currentSeq)
        let firstWelcome = try object(from: await receiveWithTimeout(first))
        first.cancel(with: .normalClosure, reason: nil)
        firstServer.stop()

        let (secondServer, secondPort) = try startServer(serverId: "restart-host", bootEpoch: 42)
        defer { secondServer.stop() }
        let second = wsTask(port: secondPort, sinceSeq: EventBus.shared.currentSeq)
        defer { second.cancel(with: .normalClosure, reason: nil) }
        let secondWelcome = try object(from: await receiveWithTimeout(second))

        XCTAssertEqual(firstWelcome["hostId"] as? String, secondWelcome["hostId"] as? String)
        XCTAssertEqual((firstWelcome["bootEpoch"] as? NSNumber)?.uint64Value, 41)
        XCTAssertEqual((secondWelcome["bootEpoch"] as? NSNumber)?.uint64Value, 42,
                       "a controlled process restart must publish the newly persisted boot epoch")
    }

    func test_CONN009_pingPongIsLivenessAuthorityAndWelcomeAdvertisesDeadline() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        let task = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
        defer { task.cancel(with: .normalClosure, reason: nil) }
        let welcome = try object(from: await receiveWithTimeout(task))
        XCTAssertGreaterThan((welcome["heartbeatTimeoutMs"] as? NSNumber)?.int64Value ?? 0, 0)
        let receiver = Task {
            while !Task.isCancelled {
                do { _ = try await task.receive() } catch { return }
            }
        }
        defer { receiver.cancel() }

        let pong = expectation(description: "RFC ping receives pong")
        task.sendPing { error in
            XCTAssertNil(error)
            pong.fulfill()
        }
        await fulfillment(of: [pong], timeout: 3)
    }

    func test_CONN009_typedHeartbeatFollowsWelcomeAndKeepsConnectionIdentity() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        let task = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
        defer { task.cancel(with: .normalClosure, reason: nil) }
        let welcome = try object(from: await receiveWithTimeout(task))
        XCTAssertEqual((welcome["heartbeatTimeoutMs"] as? NSNumber)?.int64Value, 30_000)
        let connectionId = try XCTUnwrap(welcome["connectionId"] as? String)

        // Wi-Fi profile interval is 10s; allow a little scheduling slack.
        let heartbeat = try object(from: await receiveWithTimeout(task, seconds: 12))
        XCTAssertEqual(heartbeat["type"] as? String, "heartbeat")
        XCTAssertEqual(heartbeat["connectionId"] as? String, connectionId)
        XCTAssertEqual(heartbeat["hostId"] as? String, welcome["hostId"] as? String)
        XCTAssertEqual(
            (heartbeat["bootEpoch"] as? NSNumber)?.uint64Value,
            (welcome["bootEpoch"] as? NSNumber)?.uint64Value
        )
        XCTAssertNotNil(heartbeat["lastReceivedSequence"])
        XCTAssertNil(heartbeat["sequence"], "typed heartbeat is sequence-neutral")
        XCTAssertFalse((heartbeat["nonce"] as? String)?.isEmpty ?? true)

        let kind = uniqueEventKind("test.ws.after_heartbeat")
        EventBus.shared.publishRawForTesting(kind: kind, payload: .object(["live": .bool(true)]))
        let event = try await receiveEvent(task, kind: kind)
        XCTAssertEqual(event["connectionId"] as? String, connectionId)
    }

    func test_CONN009_clientControlPingDoesNotSuppressTypedHeartbeat() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        let task = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
        defer { task.cancel(with: .normalClosure, reason: nil) }
        let welcome = try object(from: await receiveWithTimeout(task))
        XCTAssertEqual((welcome["heartbeatIntervalMs"] as? NSNumber)?.int64Value, 10_000)

        // Reproduce Foundation's ordering near the first heartbeat. Before the
        // fix, the server counted this control ping as useful application
        // traffic and postponed the typed heartbeat until the iOS deadline.
        try await Task.sleep(nanoseconds: 8_000_000_000)
        let pong = expectation(description: "client RFC ping receives pong")
        task.sendPing { error in
            XCTAssertNil(error)
            pong.fulfill()
        }
        await fulfillment(of: [pong], timeout: 3)

        let heartbeat = try object(from: await receiveWithTimeout(task, seconds: 4))
        XCTAssertEqual(heartbeat["type"] as? String, "heartbeat")
        XCTAssertEqual(heartbeat["connectionId"] as? String, welcome["connectionId"] as? String)
    }

    func testWebSocketCloseUnsubscribesEventBus() async throws {
        let baselineSubscribers = EventBus.shared.subscriberCountForTests
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let task = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
        let subscribed = await waitUntil {
            EventBus.shared.subscriberCountForTests > baselineSubscribers
        }
        XCTAssertTrue(subscribed, "WS handshake must create an EventBus subscription before this test can prove cleanup")

        task.cancel(with: .normalClosure, reason: nil)
        let cleanedUp = await waitUntil {
            EventBus.shared.subscriberCountForTests == baselineSubscribers
        }
        XCTAssertTrue(cleanedUp,
                      "closing a live WS task must unsubscribe from EventBus so repeated mobile reconnects do not leak subscribers")
    }

    func testSlowClientQueueFullDegradesWithoutClosing() async throws {
        // C-04: a tiny outbound budget under a large event must degrade (or
        // shed) instead of close(1013 queue_full). Socket stays open.
        let (server, port) = try startServer(webSocketOutboundMaxQueuedBytes: 128)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let task = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
        defer { task.cancel(with: .normalClosure, reason: nil) }

        // Welcome proves the connection is established before pressure.
        let welcome = try object(from: await receiveWithTimeout(task, seconds: 2))
        XCTAssertEqual(welcome["type"] as? String, "welcome")

        let kind = uniqueEventKind("test.ws.queuefull")
        // Bulk payloads that exceed the 128-byte queue budget.
        for i in 0..<4 {
            EventBus.shared.publish(kind: .agentItemDelta, payload: .object([
                "item_id": .string("i1"),
                "n": .number(Double(i)),
                "blob": .string(String(repeating: "x", count: 4_096))
            ]))
        }
        EventBus.shared.publishRawForTesting(kind: kind, payload: .object([
            "blob": .string(String(repeating: "y", count: 4_096))
        ]))

        // Let pressure land, then prove the connection was not closed for queue_full.
        // (Avoid multiple concurrent receiveWithTimeout calls — a timed-out
        // receive can leave an orphaned task.receive that deadlocks the next one.)
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(server.wsTracker.slowClientDrops, 0,
                       "C-04: queue pressure must never increment slow-client drop / close")
        // Active clients still tracked (connection not torn down by pressure).
        XCTAssertGreaterThanOrEqual(server.wsTracker.activeClients, 1,
                                    "WS client must remain connected under queue pressure")
        // A subsequent control-level ping must still be accepted (socket open).
        let pingOK = expectation(description: "post-pressure ping")
        task.sendPing { error in
            XCTAssertNil(error, "post-pressure ping must succeed when socket stayed open")
            pingOK.fulfill()
        }
        await fulfillment(of: [pingOK], timeout: 2.0)
        _ = kind
    }

    /// WHY: a fresh app launch sends x-rc2-since-seq=0, which is expired whenever
    /// the retained ring no longer reaches back to seq 0 (common: 512-event ring).
    /// Replay expiry re-anchors the delivery cursor to the live head, but the
    /// connection gap watermark must be re-anchored too -- otherwise the FIRST
    /// live event after baselineRequired reads as a gap and the server closes
    /// 1012 eventGap, and every reconnect repeats the loop.
    func testReplayExpiryDoesNotGapCloseFirstLiveEventAfterBaselineRequired() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        // Roll the shared retained ring past its default capacity so the
        // replay floor sits above 0 and since-seq=0 is deterministically expired.
        let fillerKind = uniqueEventKind("test.ws.replay_roll")
        for _ in 0...EventBus.defaultRecentLimit {
            EventBus.shared.publishRawForTesting(kind: fillerKind, payload: .object([:]))
        }

        let task = wsTask(port: port, sinceSeq: 0)
        defer { task.cancel(with: .normalClosure, reason: nil) }
        try await Task.sleep(nanoseconds: 150_000_000)   // let the upgrade + subscribe complete

        let liveKind = uniqueEventKind("test.ws.after_expiry")
        EventBus.shared.publishRawForTesting(kind: liveKind, payload: .object(["live": .bool(true)]))

        // The client must see baselineRequired BEFORE the live event, and the
        // live event must NOT be followed by a 1012 eventGap close.
        var sawBaselineRequired = false
        var sawLiveEvent = false
        for _ in 0..<50 {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await receiveWithTimeout(task, seconds: 1)
            } catch is TimeoutError where sawLiveEvent {
                return   // quiet socket after the live event: no gap close
            }
            let obj = try object(from: message)
            if obj["type"] as? String == "heartbeat" { continue }
            if obj["type"] as? String == "baselineRequired" {
                XCTAssertFalse(sawLiveEvent,
                               "baselineRequired must precede the first live event")
                sawBaselineRequired = true
                continue
            }
            if obj["type"] as? String == "closing" {
                XCTFail("replay expiry must re-anchor the gap watermark; connection closed with reason=\(obj["reason"] ?? "?") code=\(obj["code"] ?? "?") instead of staying open after the live event")
                return
            }
            if obj["kind"] as? String == liveKind {
                XCTAssertTrue(sawBaselineRequired,
                              "the live event must arrive after baselineRequired")
                sawLiveEvent = true
            }
        }
        XCTAssertTrue(sawBaselineRequired, "expired since-seq=0 must produce a baselineRequired frame")
        XCTAssertTrue(sawLiveEvent, "the first live event must be delivered on the still-open connection")
    }

    func testCompressionNegotiationDeliversDecodableEnvelope() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        // Negotiate lzfse compression via the upgrade header.
        var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v1/ws")!)
        let baseline = EventBus.shared.currentSeq
        req.setValue("\(baseline)", forHTTPHeaderField: "x-rc2-since-seq")
        req.setValue(PayloadCodec.lzfse.wireName, forHTTPHeaderField: "x-rc2-ws-encoding")
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        try await Task.sleep(nanoseconds: 150_000_000)

        // A large, highly-compressible payload so the envelope is strictly smaller
        // than the raw frame (the server only sends a binary envelope when it wins).
        let kind = uniqueEventKind("test.ws.compress")
        let big = String(repeating: "same visible state ", count: 400)
        EventBus.shared.publishRawForTesting(kind: kind, payload: .object(["blob": .string(big)]))

        for _ in 0..<50 {
            let message = try await task.receive()
            switch message {
            case .data(let envelope):
                // Binary frame => the negotiated lzfse WebSocket envelope. It must
                // decode back to the exact JSON event we published.
                let decoded = try PayloadCodec.decodeWebSocketEnvelope(envelope)
                guard let obj = try? JSONSerialization.jsonObject(with: decoded) as? [String: Any],
                      obj["kind"] as? String == kind else { continue }
                let payload = obj["payload"] as? [String: Any]
                XCTAssertEqual(payload?["blob"] as? String, big,
                    "a compression-negotiated client must receive a decodable lzfse envelope carrying the exact event")
                task.cancel(with: .normalClosure, reason: nil)
                return
            case .string(let s):
                // Text frame: only acceptable if it is NOT our large event (e.g. a
                // heartbeat); our big payload must arrive compressed as a binary frame.
                if let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
                   obj["kind"] as? String == kind {
                    XCTFail("the large negotiated-compression event must be delivered as a binary lzfse envelope, not an uncompressed text frame")
                    return
                }
            @unknown default: continue
            }
        }
        XCTFail("did not receive the compressed event within the frame budget")
    }

    func testAConversationIsViewedWhileAConnectedDeviceShowsIt() async throws {
        // WHY: work done only for a reader, as the progress sentence of a model, must stop when the phone leaves the
        // conversation or disconnects.
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)
        let first = AgentThreadID(), second = AgentThreadID()
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v1/ws")!)
        request.setValue("cellular-safe", forHTTPHeaderField: "x-rc2-ws-filter")
        request.setValue(first.value.uuidString, forHTTPHeaderField: "x-rc2-ws-interest-threads")
        let task = URLSession.shared.webSocketTask(with: request)
        task.resume()
        let connected = await waitUntil { RemoteViewedThreads.shared.contains(first) }
        XCTAssertTrue(connected)

        let next = #"{"type":"rc2.interest","thread_ids":["\#(second.value.uuidString.lowercased())"]}"#
        try await task.send(.string(next))
        let moved = await waitUntil { RemoteViewedThreads.shared.contains(second) }
        XCTAssertTrue(moved)
        XCTAssertFalse(RemoteViewedThreads.shared.contains(first))

        task.cancel(with: .normalClosure, reason: nil)
        let left = await waitUntil { !RemoteViewedThreads.shared.contains(second) }
        XCTAssertTrue(left)
    }

    func testAConnectedDeviceCountsWithoutAConversationOnScreen() async throws {
        // WHY: Insomnia lets an idle Mac sleep on battery, which must not cut off a phone that shows the thread list.
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/v1/ws")!)
        task.resume()
        let connected = await waitUntil { RemoteViewedThreads.shared.isAnyDeviceConnected }
        XCTAssertTrue(connected)
        task.cancel(with: .normalClosure, reason: nil)
        let left = await waitUntil { !RemoteViewedThreads.shared.isAnyDeviceConnected }
        XCTAssertTrue(left)
    }

    func testFilterNegotiationDropsDiagnosticKeepsCritical() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        // Negotiate the cellular-safe filter. It drops diagnostic/metrics events
        // (reducerRequired == false, non-critical) and keeps critical ones.
        var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v1/ws")!)
        let baseline = EventBus.shared.currentSeq
        req.setValue("\(baseline)", forHTTPHeaderField: "x-rc2-since-seq")
        req.setValue("cellular-safe", forHTTPHeaderField: "x-rc2-ws-filter")
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        try await Task.sleep(nanoseconds: 150_000_000)

        // Publish a DROPPED diagnostic event first, then a KEPT critical event.
        let droppedKind = uniqueEventKind("diagnostic.test")   // priority .diagnostic -> filtered out
        let keptKind = uniqueEventKind("test.ws.critical")     // default -> .critical -> kept
        EventBus.shared.publishRawForTesting(kind: droppedKind, payload: .object(["d": .bool(true)]))
        EventBus.shared.publishRawForTesting(kind: keptKind, payload: .object(["k": .bool(true)]))

        // The first non-heartbeat event must be the critical one; the diagnostic
        // event must never appear (the negotiated filter dropped it server-side).
        for _ in 0..<50 {
            let message = try await task.receive()
            let data: Data
            switch message {
            case .data(let d): data = d
            case .string(let s): data = Data(s.utf8)
            @unknown default: continue
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if obj["type"] as? String == "heartbeat" { continue }
            let k = obj["kind"] as? String
            XCTAssertNotEqual(k, droppedKind,
                "the cellular-safe filter must drop diagnostic.* events server-side; one was delivered")
            if k == keptKind {
                task.cancel(with: .normalClosure, reason: nil)
                return
            }
        }
        XCTFail("did not receive the critical event the cellular-safe filter should keep")
    }

    /// WHY: the cellular-safe filter drops diagnostic.*/metrics.* events
    /// server-side, so a filtered connection legitimately skips seqs. The gap
    /// watermark must account for filter-dropped seqs -- otherwise the next
    /// delivered event reads as a gap and the server closes 1012, and the host
    /// publishes diagnostic.ws_slow_client precisely under cellular load, so a
    /// filtered connection can dead-loop.
    func testFilteredDiagnosticSequenceHoleDoesNotGapCloseCellularSafeConnection() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v1/ws")!)
        let baseline = EventBus.shared.currentSeq
        req.setValue("\(baseline)", forHTTPHeaderField: "x-rc2-since-seq")
        req.setValue("cellular-safe", forHTTPHeaderField: "x-rc2-ws-filter")
        let task = URLSession.shared.webSocketTask(with: req)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }
        try await Task.sleep(nanoseconds: 150_000_000)

        // Contiguous publishes where the middle seq is dropped by the filter.
        let firstKind = uniqueEventKind("test.ws.kept_before_hole")
        let droppedKind = uniqueEventKind("diagnostic.hole")
        let secondKind = uniqueEventKind("test.ws.kept_after_hole")
        EventBus.shared.publishRawForTesting(kind: firstKind, payload: .object(["k": .number(1)]))
        EventBus.shared.publishRawForTesting(kind: droppedKind, payload: .object(["d": .bool(true)]))
        EventBus.shared.publishRawForTesting(kind: secondKind, payload: .object(["k": .number(3)]))

        var sawFirst = false
        var sawSecond = false
        for _ in 0..<50 {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await receiveWithTimeout(task, seconds: 1)
            } catch is TimeoutError where sawSecond {
                return   // quiet socket after the post-hole event: no gap close
            }
            let obj = try object(from: message)
            if obj["type"] as? String == "heartbeat" { continue }
            if obj["type"] as? String == "closing" {
                XCTFail("a seq dropped by the cellular-safe filter is not a gap; connection closed with reason=\(obj["reason"] ?? "?") code=\(obj["code"] ?? "?")")
                return
            }
            switch obj["kind"] as? String {
            case firstKind?: sawFirst = true
            case secondKind?:
                XCTAssertTrue(sawFirst, "kept events must arrive in seq order across the filtered hole")
                sawSecond = true
            case droppedKind?:
                XCTFail("the cellular-safe filter must drop diagnostic.* events server-side; one was delivered")
                return
            default: continue
            }
        }
        XCTAssertTrue(sawSecond, "the event after the filtered hole must be delivered on the still-open connection")
    }

    /// C02 WHY: the default (Wi-Fi, no filter header) stream also omits
    /// sequences on purpose (provider_runtime is diagnostics-only; same-item
    /// deltas coalesce). iOS treats an unfiltered stream as contiguous unless
    /// the welcome says otherwise, so every such hole became a sync.snapshot
    /// and, mid-run, a snapshot-commit gap that tore the socket down. The host
    /// must advertise `sequence.omissions.v1` on the stream that omits.
    func testUnfilteredStreamOmitsProviderRuntimeSequenceAndAdvertisesOmissions() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        let task = wsTask(port: port, sinceSeq: EventBus.shared.currentSeq)
        defer { task.cancel(with: .normalClosure, reason: nil) }
        let welcome = try object(from: await receiveWithTimeout(task))
        XCTAssertEqual(welcome["type"] as? String, "welcome")

        let firstKind = uniqueEventKind("test.ws.full_before_omission")
        let secondKind = uniqueEventKind("test.ws.full_after_omission")
        EventBus.shared.publishRawForTesting(kind: firstKind, payload: .object(["k": .number(1)]))
        EventBus.shared.publishRawForTesting(
            kind: "agent.provider_runtime.event",
            payload: .object(["d": .bool(true)])
        )
        EventBus.shared.publishRawForTesting(kind: secondKind, payload: .object(["k": .number(3)]))

        let first = try await receiveEvent(task, kind: firstKind)
        let second = try await receiveEvent(task, kind: secondKind)
        let firstSeq = try XCTUnwrap((first["sequence"] as? NSNumber)?.int64Value)
        let secondSeq = try XCTUnwrap((second["sequence"] as? NSNumber)?.int64Value)
        XCTAssertEqual(secondSeq - firstSeq, 2,
                       "the unfiltered stream drops provider_runtime but still spends its sequence")
        XCTAssertTrue(
            (welcome["capabilities"] as? [String] ?? []).contains(DirectHTTPServer.sequenceOmissionsCapability),
            "a stream that omits sequences must tell the client so a hole is not treated as loss"
        )
    }

    func testHandshakeThenDeliversPublishedEvent() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        // Subscribe from the current head so the retained backlog is skipped and
        // the only event we can receive is the one we publish next.
        let baseline = EventBus.shared.currentSeq
        let task = wsTask(port: port, sinceSeq: baseline)
        try await Task.sleep(nanoseconds: 150_000_000)   // let the upgrade + subscribe complete

        let kind = uniqueEventKind("test.ws.roundtrip")
        EventBus.shared.publishRawForTesting(kind: kind, payload: .object(["hello": .string("ws"), "n": .number(7)]))

        let obj = try await receiveEvent(task, kind: kind)
        let payload = obj["payload"] as? [String: Any]
        XCTAssertEqual(payload?["hello"] as? String, "ws",
                       "the live WS client must receive the exact payload published on EventBus after the handshake")
        XCTAssertNotNil(obj["sequence"], "delivered events must carry an ordering sequence")
        if let seq = (obj["sequence"] as? NSNumber)?.int64Value {
            XCTAssertGreaterThan(seq, baseline, "delivered seq must be strictly after the subscribed-from baseline")
        }

        task.cancel(with: .normalClosure, reason: nil)
    }

    func testSinceSeqSkipsEventsPublishedBeforeConnect() async throws {
        let (server, port) = try startServer()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 80_000_000)

        // Event A is published BEFORE the client subscribes-from-head; it must NOT
        // be delivered. Event B is published after and MUST be. The baseline is
        // captured AFTER the stale publish, so the since-seq head sits past it.
        let staleKind = uniqueEventKind("test.ws.stale")
        EventBus.shared.publishRawForTesting(kind: staleKind, payload: .object(["pre": .bool(true)]))
        let baseline = EventBus.shared.currentSeq

        let task = wsTask(port: port, sinceSeq: baseline)
        try await Task.sleep(nanoseconds: 150_000_000)

        let freshKind = uniqueEventKind("test.ws.fresh")
        EventBus.shared.publishRawForTesting(kind: freshKind, payload: .object(["post": .bool(true)]))

        // The first non-heartbeat event we see must be the fresh one -- if the stale
        // pre-connect event were delivered we would see it first (lower seq).
        for _ in 0..<50 {
            let message = try await task.receive()
            let data: Data
            switch message {
            case .data(let d): data = d
            case .string(let s): data = Data(s.utf8)
            @unknown default: continue
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if obj["type"] as? String == "heartbeat" { continue }
            let k = obj["kind"] as? String
            XCTAssertNotEqual(k, staleKind,
                              "an event published before the x-rc2-since-seq head must never be delivered (delta-slice contract)")
            if k == freshKind {
                task.cancel(with: .normalClosure, reason: nil)
                return
            }
        }
        XCTFail("did not receive the post-connect event within the frame budget")
    }
}

/// Thread-safe optional Int capture for WS upgrade test observers.
private final class LockedOptionalInt: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Int?
    var value: Int? {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}
