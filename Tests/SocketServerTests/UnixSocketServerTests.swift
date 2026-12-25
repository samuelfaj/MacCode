import XCTest
import Darwin
import CoreModel
@testable import SocketServer

final class UnixSocketServerTests: XCTestCase {
    @MainActor
    func testCompetingServerCannotDisconnectTheRunningHost() throws {
        // A second app launch must not steal the socket used by Titio and
        // scheduled runs, or remove it when that second launch shuts down.
        let path = "/tmp/rc2-u-owner-\(UUID().uuidString.prefix(8)).sock"
        let dispatcher = JSONRPCDispatcher(router: FakeRouter())
        let owner = UnixSocketServer(socketPath: path, dispatcher: dispatcher)
        let competing = UnixSocketServer(socketPath: path, dispatcher: dispatcher)
        defer {
            competing.stop()
            owner.stop()
            try? FileManager.default.removeItem(atPath: path + ".lock")
        }
        try owner.start()
        let original = try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber

        XCTAssertThrowsError(try competing.start())
        competing.stop()
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber,
            original
        )

        let client = try connectUnix(path: path)
        defer { close(client) }
        let request = #"{"jsonrpc":"2.0","id":"still-connected","method":"events.stream","params":{}}"# + "\n"
        try writeAll(fd: client, data: Data(request.utf8))
        XCTAssertTrue(try readLine(fd: client).contains(#""subscribed":true"#))
    }

    @MainActor
    func testRepeatedStopDoesNotRemoveTheNextHostsSocket() throws {
        let path = "/tmp/rc2-u-next-\(UUID().uuidString.prefix(8)).sock"
        let dispatcher = JSONRPCDispatcher(router: FakeRouter())
        let previous = UnixSocketServer(socketPath: path, dispatcher: dispatcher)
        let next = UnixSocketServer(socketPath: path, dispatcher: dispatcher)
        defer {
            previous.stop()
            next.stop()
            try? FileManager.default.removeItem(atPath: path + ".lock")
        }
        try previous.start()
        previous.stop()
        try next.start()

        previous.stop()

        let client = try connectUnix(path: path)
        defer { close(client) }
        let request = #"{"jsonrpc":"2.0","id":"next-host","method":"events.stream","params":{}}"# + "\n"
        try writeAll(fd: client, data: Data(request.utf8))
        XCTAssertTrue(try readLine(fd: client).contains(#""subscribed":true"#))
    }

    @MainActor
    func testExistingSocketIsRecoveredOnlyAfterItsListenerCloses() throws {
        // A listener from an already-running build has no path lock. Preserve
        // it while live, but reclaim the socket file left behind after a crash.
        let path = "/tmp/rc2-u-stale-\(UUID().uuidString.prefix(8)).sock"
        var previousFD = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(previousFD, 0)
        let server = UnixSocketServer(socketPath: path, dispatcher: JSONRPCDispatcher(router: FakeRouter()))
        defer {
            if previousFD >= 0 { close(previousFD) }
            server.stop()
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(atPath: path + ".lock")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        withUnsafeMutablePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                for index in bytes.indices { $0[index] = bytes[index] }
            }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(previousFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(previousFD, 16), 0)

        XCTAssertThrowsError(try server.start())
        server.stop()
        let liveClient = try connectUnix(path: path)
        close(liveClient)

        close(previousFD)
        previousFD = -1
        try server.start()
        let client = try connectUnix(path: path)
        defer { close(client) }
        let request = #"{"jsonrpc":"2.0","id":"recovered","method":"events.stream","params":{}}"# + "\n"
        try writeAll(fd: client, data: Data(request.utf8))
        XCTAssertTrue(try readLine(fd: client).contains(#""subscribed":true"#))
    }

    @MainActor
    func testFailedStartClearsListenerOwnershipBeforeStopCanCloseAReusedFD() throws {
        // WHY: a failed start used to close the descriptor without resetting
        // listenFD. A later stop could then close an unrelated PTY that reused
        // the same integer descriptor.
        let tooLongPath = "/tmp/" + String(repeating: "x", count: 180)
        let server = UnixSocketServer(
            socketPath: tooLongPath,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        let createdFD = FDFlagBox()
        server.listenerFDObserverForTesting = { createdFD.value = $0 }

        XCTAssertThrowsError(try server.start())
        XCTAssertEqual(server.listenFDForTesting, -1)
        let failedFD = try XCTUnwrap(createdFD.value)
        let reusedFD = open("/dev/null", O_RDONLY)
        XCTAssertEqual(reusedFD, failedFD, "the proof requires deterministic descriptor reuse")
        defer { close(reusedFD) }

        server.stop()
        XCTAssertGreaterThanOrEqual(
            fcntl(reusedFD, F_GETFD),
            0,
            "stop after failed start must not close a descriptor now owned by another subsystem"
        )
    }

    @MainActor
    func testBindFailureAlsoClearsListenerOwnership() throws {
        // WHY: bind/listen/chmod failures share the same stale-descriptor risk
        // as path validation and must leave stop idempotent.
        let missingParent = "/tmp/rc2-u-missing-\(UUID().uuidString.prefix(8))"
        let server = UnixSocketServer(
            socketPath: missingParent + "/server.sock",
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        let createdFD = FDFlagBox()
        server.listenerFDObserverForTesting = { createdFD.value = $0 }

        XCTAssertThrowsError(try server.start())
        XCTAssertEqual(server.listenFDForTesting, -1)
        let failedFD = try XCTUnwrap(createdFD.value)
        let reusedFD = open("/dev/null", O_RDONLY)
        XCTAssertEqual(reusedFD, failedFD, "the proof requires deterministic descriptor reuse")
        defer { close(reusedFD) }

        server.stop()
        XCTAssertGreaterThanOrEqual(fcntl(reusedFD, F_GETFD), 0)
    }

    @MainActor
    func testStopDuringStartCannotRecycleListenerBeforeStartObservesCancellation() throws {
        // WHY: stop previously closed the listener while start still held its
        // raw integer. A PTY could reuse that number before start's next fcntl
        // or bind, causing start to mutate an unrelated terminal descriptor.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-race-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        let listener = FDFlagBox()
        let listenerCreated = DispatchSemaphore(value: 0)
        let releaseStart = DispatchSemaphore(value: 0)
        let startFinished = DispatchSemaphore(value: 0)
        let startFailed = LockedUnixBool()
        server.listenerFDObserverForTesting = { descriptor in
            listener.value = descriptor
            listenerCreated.signal()
            _ = releaseStart.wait(timeout: .now() + 2)
        }

        DispatchQueue.global().async {
            do {
                try server.start()
            } catch {
                startFailed.value = true
            }
            startFinished.signal()
        }
        XCTAssertEqual(listenerCreated.wait(timeout: .now() + 1), .success)
        let listenerFD = try XCTUnwrap(listener.value)

        server.stop()
        let probe = open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(probe, 0)
        defer { close(probe) }
        XCTAssertNotEqual(
            probe,
            listenerFD,
            "the in-flight start must retain its listener until it observes cancellation"
        )

        releaseStart.signal()
        XCTAssertEqual(startFinished.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(startFailed.value)
        XCTAssertEqual(server.listenFDForTesting, -1)
        XCTAssertEqual(fcntl(probe, F_GETFD) & FD_CLOEXEC, 0,
                       "the cancelled start must not mutate the unrelated probe descriptor")
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
    }

    @MainActor
    func testRapidStopStartKeepsOldAcceptLoopsAndClientsInTheirGeneration() throws {
        // WHY: an old accept loop can wake after a fast restart. It must exit
        // on its captured generation instead of accepting from the new listener
        // or letting an old client resume when `running` becomes true again.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-gen-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }

        for cycle in 0..<25 {
            try server.start()
            let client = try connectUnix(path: socketURL.path)
            let cursor = EventBus.shared.currentSeq
            let request = #"{"jsonrpc":"2.0","id":"generation-\#(cycle)","method":"events.stream","params":{"after_seq":\#(cursor)}}"# + "\n"
            try writeAll(fd: client, data: Data(request.utf8))
            XCTAssertTrue(try readLine(fd: client).contains(#""subscribed":true"#))
            server.stop()
            Darwin.close(client)
        }

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, server.acceptedClientCountForTesting != 0 {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(server.acceptedClientCountForTesting, 0)
        XCTAssertEqual(server.activeRequestCountForTesting, 0)
        XCTAssertEqual(server.listenFDForTesting, -1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
    }

    @MainActor
    func testStopShutsDownAndReleasesAllAcceptedIdleClients() throws {
        // WHY: closing only the listener leaves every idle local client handler,
        // descriptor, and server capture alive across app stop/relaunch.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-stop-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        try server.start()
        var clients: [Int32] = []
        defer {
            clients.forEach { close($0) }
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }

        for _ in 0..<8 { clients.append(try connectUnix(path: socketURL.path)) }
        let acceptedDeadline = Date().addingTimeInterval(2)
        while Date() < acceptedDeadline, server.acceptedClientCountForTesting != clients.count {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(server.acceptedClientCountForTesting, clients.count)

        server.stop()
        for client in clients {
            XCTAssertTrue(waitForEOF(fd: client, timeout: 2))
        }
        let releaseDeadline = Date().addingTimeInterval(2)
        while Date() < releaseDeadline, server.acceptedClientCountForTesting != 0 {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(server.acceptedClientCountForTesting, 0)
        XCTAssertEqual(server.activeRequestCountForTesting, 0)
    }

    @MainActor
    func testListenerAndAcceptedDescriptorsAreCloseOnExec() throws {
        // WHY: terminal shells exec inside the app process. Inheritable IPC
        // descriptors keep listeners and dead clients alive across every shell.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-clx-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        let accepted = FDFlagBox()
        let acceptedReady = DispatchSemaphore(value: 0)
        server.acceptedFDObserverForTesting = { fd in
            accepted.value = fcntl(fd, F_GETFD)
            acceptedReady.signal()
        }
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }

        let listenerFlags = fcntl(server.listenFDForTesting, F_GETFD)
        XCTAssertGreaterThanOrEqual(listenerFlags, 0)
        XCTAssertNotEqual(listenerFlags & FD_CLOEXEC, 0)
        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        XCTAssertEqual(acceptedReady.wait(timeout: .now() + 1), .success)
        let acceptedFlags = try XCTUnwrap(accepted.value)
        XCTAssertGreaterThanOrEqual(acceptedFlags, 0)
        XCTAssertNotEqual(acceptedFlags & FD_CLOEXEC, 0)
    }

    func testCloseOnExecSetupPreservesFlagsAndFailsClosed() {
        // WHY: ignoring F_GETFD/F_SETFD failure lets every future terminal
        // child inherit the local IPC listener or an accepted client socket.
        var installedFlags: Int32?
        XCTAssertTrue(UnixSocketServer.enableCloseOnExec(
            42,
            getFlags: { _ in 0x40 },
            setFlags: { _, flags in installedFlags = flags; return 0 }
        ))
        XCTAssertEqual(installedFlags, 0x40 | FD_CLOEXEC)

        XCTAssertFalse(UnixSocketServer.enableCloseOnExec(
            42,
            getFlags: { _ in -1 },
            setFlags: { _, _ in XCTFail("setter must not run"); return 0 }
        ))
        XCTAssertFalse(UnixSocketServer.enableCloseOnExec(
            42,
            getFlags: { _ in 0 },
            setFlags: { _, _ in -1 }
        ))

        var setterCalled = false
        XCTAssertTrue(UnixSocketServer.enableCloseOnExec(
            42,
            getFlags: { _ in FD_CLOEXEC },
            setFlags: { _, _ in setterCalled = true; return -1 }
        ))
        XCTAssertFalse(setterCalled)
    }

    @MainActor
    func testSocketIsCurrentUserOwnedAndMode0600BeforeClientsConnect() throws {
        let socketURL = URL(fileURLWithPath: "/tmp/rc2-p-\(UUID().uuidString.prefix(8)).sock")
        let server = UnixSocketServer(socketPath: socketURL.path, dispatcher: JSONRPCDispatcher(router: FakeRouter()))
        try server.start()
        defer { server.stop() }

        let attributes = try FileManager.default.attributesOfItem(atPath: socketURL.path)
        XCTAssertEqual((attributes[.ownerAccountID] as? NSNumber)?.uint32Value, geteuid(),
                       "local IPC must be owned by the current user")
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.uint16Value, UInt16(0o600),
                       "local IPC must not grant group or other access")
    }

    @MainActor
    func testLocalIPCMutationUsesSharedHandlerWithoutRemoteWireIdentity() async throws {
        let router = FakeRouter()
        let dispatcher = JSONRPCDispatcher(router: router)
        let response = await dispatcher.dispatchLocalIPC(JSONRPCRequest(
            jsonrpc: "2.0",
            id: .string("local"),
            method: "workspace.create",
            params: ["name": .string("local"), "cwd": .string("/tmp")]
        ))

        XCTAssertNil(response.error)
        XCTAssertEqual(response.result?.objectValue?["name"], .string("local"))
        XCTAssertEqual(router.workspaces.count, 1,
                       "owner-only local IPC must keep the CLI domain-handler path without remote receipt fields")
    }

    @MainActor
    func testTimedOutRequestsStayGloballyBoundedUntilTheirTasksActuallyFinish() async throws {
        // WHY: a deadline can close the Unix client, but Swift cannot force a
        // non-cooperative domain handler to return. Those orphaned Tasks must
        // remain counted so repeated clients cannot stack memory forever.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-cap-\(UUID().uuidString.prefix(8)).sock"
        )
        let suspended = SuspendedUnixResponses()
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter()),
            localRequestTimeoutForTesting: .milliseconds(40),
            activeRequestLimitForTesting: 2,
            localRequestHandlerForTesting: { _ in
                await suspended.response()
            }
        )
        try server.start()
        var clients: [Int32] = []
        defer {
            suspended.resumeAll()
            clients.forEach { Darwin.close($0) }
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }

        let request = Data((#"{"jsonrpc":"2.0","id":"bounded","method":"workspace.list"}"# + "\n").utf8)
        for _ in 0..<2 {
            let client = try connectUnix(path: socketURL.path)
            clients.append(client)
            try writeAll(fd: client, data: request)
        }

        let reachedLimit = await waitUntil(timeout: 2) {
            server.activeRequestCountForTesting == 2 && suspended.count == 2
        }
        XCTAssertTrue(reachedLimit)
        let timedOutClientsReleased = await waitUntil(timeout: 2) {
            server.acceptedClientCountForTesting == 0
        }
        XCTAssertTrue(timedOutClientsReleased,
                      "timed-out client handlers must release their sockets")
        XCTAssertEqual(server.activeRequestCountForTesting, 2,
                       "timed-out but unfinished Tasks must still consume the global cap")

        let diagnosticCursor = EventBus.shared.currentSeq
        let rejected = try connectUnix(path: socketURL.path)
        clients.append(rejected)
        try writeAll(fd: rejected, data: request)
        let limitDiagnosed = await waitUntil(timeout: 1) {
            EventBus.shared.recentEvents(since: diagnosticCursor, maxBytes: nil).events
                .contains(where: { $0.kind == "diagnostic.unix_request_limit" })
        }
        XCTAssertTrue(limitDiagnosed)
        XCTAssertTrue(waitForEOF(fd: rejected, timeout: 1))
        XCTAssertEqual(server.activeRequestCountForTesting, 2)
        XCTAssertEqual(suspended.count, 2,
                       "the rejected request must not create a third domain Task")

        suspended.resumeAll()
        let tasksReleased = await waitUntil(timeout: 2) {
            server.activeRequestCountForTesting == 0
        }
        XCTAssertTrue(tasksReleased)
    }

    func testAgentAndBotSendGetBoundedLongerLocalDeadline() async throws {
        // WHY: provider preflight can legitimately exceed the generic local
        // RPC budget. Closing the socket after the mutation was accepted leaves
        // an orphan thread, while ordinary RPCs must keep their short deadline.
        // Host-catalog RPCs share that bounded longer Unix deadline so
        // rc_bot_skill_* cannot die at the 5s default while Bot Desk holds
        // MainActor; client budget is asserted separately and must outlive it.
        XCTAssertFalse(
            RemoteCodeHostCatalog.rpcMethods.contains("agent.message.send"),
            "agent send is the existing long local hop, not a catalog alias"
        )
        XCTAssertFalse(
            RemoteCodeHostCatalog.rpcMethods.contains("workspace.list"),
            "ordinary local RPC must stay on the short deadline"
        )
        XCTAssertTrue(
            RemoteCodeHostCatalog.rpcMethods.contains(RemoteCodeHostCatalog.botSkillCreateRPC)
        )
        XCTAssertTrue(
            RemoteCodeHostCatalog.rpcMethods.contains(RemoteCodeHostCatalog.botSkillViewRPC)
        )
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-agent-timeout-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = await MainActor.run {
            UnixSocketServer(
                socketPath: socketURL.path,
                dispatcher: JSONRPCDispatcher(router: FakeRouter()),
                localRequestTimeoutForTesting: .milliseconds(40),
                agentMessageSendRequestTimeoutForTesting: .milliseconds(300),
                activeRequestLimitForTesting: 2,
                localRequestHandlerForTesting: { request in
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    return JSONRPCResponse(
                        id: request.id,
                        result: .object(["status": .string("started")])
                    )
                }
            )
        }
        try server.start()
        defer {
            server.stop()
        }

        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        let longDeadlineMethods = ["agent.message.send"] + RemoteCodeHostCatalog.rpcMethods.sorted()
        XCTAssertGreaterThan(
            longDeadlineMethods.count,
            1,
            "every named host-catalog RPC must receive the bounded longer deadline"
        )
        for method in longDeadlineMethods {
            let request = Data((
                #"{"jsonrpc":"2.0","id":"long-start","method":"\#(method)","params":{"thread_id":"00000000-0000-0000-0000-000000000001","text":"hi"}}"#
                    + "\n"
            ).utf8)
            try writeAll(fd: client, data: request)

            let response = try readLine(fd: client)
            XCTAssertTrue(
                response.contains(#""status":"started""#),
                "\(method) must outlive the short local deadline"
            )
        }

        let ordinary = try connectUnix(path: socketURL.path)
        defer { Darwin.close(ordinary) }
        let diagnosticCursor = EventBus.shared.currentSeq
        try writeAll(
            fd: ordinary,
            data: Data((#"{"jsonrpc":"2.0","id":"short","method":"workspace.list","params":{}}"# + "\n").utf8)
        )
        XCTAssertTrue(
            waitForEOF(fd: ordinary, timeout: 1),
            "ordinary local RPC must keep the short deadline"
        )
        let timedOut = await waitUntil(timeout: 1) {
            EventBus.shared.recentEvents(since: diagnosticCursor, maxBytes: nil).events
                .contains(where: { $0.kind == "diagnostic.unix_request_timeout" })
        }
        XCTAssertTrue(timedOut, "ordinary local RPC must still emit the Unix timeout diagnostic")
    }

    @MainActor
    func testBotPeerAskIdleProgressOutlivesWallClock() async throws {
        // WHY: Waiting for Oliver must not fire at 10 minutes of wall time
        // while the peer is still producing updates.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-bot-peer-idle-\(UUID().uuidString.prefix(8)).sock"
        )
        let started = Date()
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter()),
            localRequestTimeoutForTesting: .milliseconds(40),
            botPeerAskRequestTimeoutForTesting: .milliseconds(80),
            activeRequestLimitForTesting: 2,
            localRequestHandlerForTesting: { request in
                try? await Task.sleep(nanoseconds: 160_000_000)
                return JSONRPCResponse(
                    id: request.id,
                    result: .object(["status": .string("replied")])
                )
            }
        )
        server.botPeerAskProgress = { _, _ in Date() }
        try server.start()
        defer { server.stop() }

        let path = socketURL.path
        let response = try await Task.detached {
            let client = try self.connectUnix(path: path)
            defer { Darwin.close(client) }
            try self.writeAll(
                fd: client,
                data: Data((
                    #"{"jsonrpc":"2.0","id":"ask","method":"bot.peer.ask","params":{"thread_id":"00000000-0000-0000-0000-000000000001","run_id":"00000000-0000-0000-0000-000000000002"}}"#
                        + "\n"
                ).utf8)
            )
            return try self.readLine(fd: client)
        }.value
        XCTAssertTrue(response.contains(#""status":"replied""#), response)
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.12)
    }

    @MainActor
    func testBotPeerStatusWaitUsesActivityProgressBeyondTheLocalDeadline() async throws {
        // A resumed observer must wait on the activity even when its current caller run is different.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-bot-status-idle-\(UUID().uuidString.prefix(8)).sock"
        )
        let started = Date()
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter()),
            localRequestTimeoutForTesting: .milliseconds(40),
            botPeerAskRequestTimeoutForTesting: .milliseconds(80),
            activeRequestLimitForTesting: 2,
            localRequestHandlerForTesting: { request in
                try? await Task.sleep(nanoseconds: 160_000_000)
                return JSONRPCResponse(
                    id: request.id,
                    result: .object(["status": .string("replied")])
                )
            }
        )
        server.botPeerActivityProgress = { _, _ in Date() }
        try server.start()
        defer { server.stop() }

        let path = socketURL.path
        let response = try await Task.detached {
            let client = try self.connectUnix(path: path)
            defer { Darwin.close(client) }
            try self.writeAll(
                fd: client,
                data: Data((
                    #"{"jsonrpc":"2.0","id":"ask","method":"bot.peer.status","params":{"wait":true,"activity_id":"00000000-0000-0000-0000-000000000003","thread_id":"00000000-0000-0000-0000-000000000001","run_id":"00000000-0000-0000-0000-000000000002"}}"#
                        + "\n"
                ).utf8)
            )
            return try self.readLine(fd: client)
        }.value
        XCTAssertTrue(response.contains(#""status":"replied""#), response)
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.12)
    }

    @MainActor
    func testBotPeerAskStillTimesOutWithoutProgress() async throws {
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-bot-peer-idle-stop-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter()),
            localRequestTimeoutForTesting: .milliseconds(40),
            botPeerAskRequestTimeoutForTesting: .milliseconds(80),
            activeRequestLimitForTesting: 2,
            localRequestHandlerForTesting: { request in
                try? await Task.sleep(nanoseconds: 250_000_000)
                return JSONRPCResponse(
                    id: request.id,
                    result: .object(["status": .string("late")])
                )
            }
        )
        try server.start()
        defer { server.stop() }

        let path = socketURL.path
        let diagnosticCursor = EventBus.shared.currentSeq
        let sawEOF = try await Task.detached {
            let client = try self.connectUnix(path: path)
            defer { Darwin.close(client) }
            try self.writeAll(
                fd: client,
                data: Data((
                    #"{"jsonrpc":"2.0","id":"ask","method":"bot.peer.ask","params":{"thread_id":"00000000-0000-0000-0000-000000000001","run_id":"00000000-0000-0000-0000-000000000002"}}"#
                        + "\n"
                ).utf8)
            )
            return self.waitForEOF(fd: client, timeout: 1)
        }.value
        XCTAssertTrue(sawEOF)
        let timedOut = await waitUntil(timeout: 1) {
            EventBus.shared.recentEvents(since: diagnosticCursor, maxBytes: nil).events
                .contains(where: { $0.kind == "diagnostic.unix_request_timeout" })
        }
        XCTAssertTrue(timedOut, "a silent Bot hop must still idle-timeout")
    }

    @MainActor
    func testEventStreamDeliversLiveEventsOverSerializedUnixSocketWriter() throws {
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-live-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(socketPath: socketURL.path, dispatcher: JSONRPCDispatcher(router: FakeRouter()))
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }
        Thread.sleep(forTimeInterval: 0.05)

        let fd = try connectUnix(path: socketURL.path)
        defer { Darwin.close(fd) }

        let startSeq = EventBus.shared.snapshot().lastSeq
        let request = #"{"jsonrpc":"2.0","id":"stream","method":"events.stream","params":{"after_seq":\#(startSeq)}}"# + "\n"
        try writeAll(fd: fd, data: Data(request.utf8))
        let ack = try readLine(fd: fd)

        let kind = "unix.test.\(UUID().uuidString)"
        EventBus.shared.publishRawForTesting(kind: kind, payload: .string("ok"))
        let event = try readLine(fd: fd)

        XCTAssertTrue(ack.contains(#""subscribed":true"#),
                      "event stream clients need an ack before waiting for live events")
        XCTAssertTrue(event.contains(kind),
                      "live events must be serialized through the Unix socket writer without dropping the frame")
    }

    @MainActor
    func testSlowEventStreamClientIsClosedAtBoundedQueueInsteadOfStackingTerminalOutput() throws {
        // WHY: surface.output can carry tens of KiB per event. A client that
        // stops reading must be disconnected at a fixed byte cap; one queued
        // DispatchWorkItem per event otherwise grows for the app's lifetime.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-slow-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        let writeGate = UnixLargeWriteGate()
        server.outboundWriteWillBeginForTesting = { writeGate.blockFirstLargeWrite($0) }
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }
        defer { writeGate.release() }
        Thread.sleep(forTimeInterval: 0.05)

        let fd = try connectUnix(path: socketURL.path)
        defer { Darwin.close(fd) }
        var receiveBuffer: Int32 = 1_024
        XCTAssertEqual(
            setsockopt(
                fd,
                SOL_SOCKET,
                SO_RCVBUF,
                &receiveBuffer,
                socklen_t(MemoryLayout<Int32>.size)
            ),
            0
        )

        let streamStart = EventBus.shared.currentSeq
        let request = #"{"jsonrpc":"2.0","id":"slow","method":"events.stream","params":{"after_seq":\#(streamStart)}}"# + "\n"
        try writeAll(fd: fd, data: Data(request.utf8))
        XCTAssertTrue(try readLine(fd: fd).contains(#""subscribed":true"#))

        let diagnosticCursor = EventBus.shared.currentSeq
        let terminalPayload = String(repeating: "A", count: 64 * 1024)
        EventBus.shared.publish(kind: .surfaceOutput, payload: .object([
            "surface_id": .string("slow-unix-terminal"),
            "seq": .number(1),
            "base64": .string(terminalPayload)
        ]))
        XCTAssertTrue(writeGate.waitUntilBlocked(timeout: 1))
        var diagnostic: EventBus.Event?
        for index in 1..<64 {
            EventBus.shared.publish(kind: .surfaceOutput, payload: .object([
                "surface_id": .string("slow-unix-terminal"),
                "seq": .number(Double(index + 1)),
                "base64": .string(terminalPayload)
            ]))
            diagnostic = EventBus.shared
                .recentEvents(since: diagnosticCursor, maxBytes: nil)
                .events
                .first(where: { $0.kind == "diagnostic.unix_slow_client" })
            if diagnostic != nil { break }
        }

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, diagnostic == nil {
            diagnostic = EventBus.shared
                .recentEvents(since: diagnosticCursor, maxBytes: nil)
                .events
                .first(where: { $0.kind == "diagnostic.unix_slow_client" })
            if diagnostic == nil { Thread.sleep(forTimeInterval: 0.01) }
        }
        let payload = try XCTUnwrap(
            diagnostic?.payload.objectValue,
            "a queue overflow must fail loud with a Unix slow-client diagnostic"
        )
        XCTAssertEqual(payload["reason"], .string("queue_full"))
        XCTAssertEqual(
            payload["max_queued_bytes"],
            .number(Double(UnixSocketServer.maxStreamQueuedBytes))
        )
        XCTAssertLessThanOrEqual(
            payload["queued_bytes"]?.intValue ?? Int.max,
            UnixSocketServer.maxStreamQueuedBytes,
            "queued terminal event payloads must never exceed the per-connection byte cap"
        )
        XCTAssertTrue(
            waitForEOF(fd: fd, timeout: 3),
            "queue overflow must shutdown the slow Unix stream so the blocked writer and subscription terminate"
        )
    }

    @MainActor
    func testAReplayLargerThanTheStreamsLimitReachesAClientThatReads() throws {
        // WHY: the bus keeps up to 2 MiB of events and a stream may hold 512 KiB. A client that read all the time
        // was cut off in the middle of the replay: `rc2 events stream` ended before the first live event.
        let socketURL = URL(fileURLWithPath: "/tmp/rc2-u-pages-\(UUID().uuidString.prefix(8)).sock")
        let server = UnixSocketServer(socketPath: socketURL.path, dispatcher: JSONRPCDispatcher(router: FakeRouter()))
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }
        Thread.sleep(forTimeInterval: 0.05)
        let cursor = EventBus.shared.currentSeq
        let sizes = Array(repeating: 64 * 1024, count: 12) + Array(repeating: 512, count: 900)
        for (index, size) in sizes.enumerated() {
            EventBus.shared.publish(kind: .workspaceUpdated, payload: .object([
                "index": .number(Double(index)), "filler": .string(String(repeating: "R", count: size)),
            ]))
        }
        let fd = try connectUnix(path: socketURL.path)
        defer { Darwin.close(fd) }
        var patience = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        let request = #"{"jsonrpc":"2.0","id":"pages","method":"events.stream","params":{"after_seq":\#(cursor)}}"# + "\n"
        try writeAll(fd: fd, data: Data(request.utf8))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            EventBus.shared.publishRawForTesting(kind: "unix.replay.live", payload: .string("marker"))
        }

        // At most 8 KiB (the buffer of the socket) every 20 ms: writes to this client block, which also lowers the limit
        // of its queue.
        var received = Data(), chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while !String(decoding: received.suffix(256), as: UTF8.self).contains("unix.replay.live") {
            let count = Darwin.read(fd, &chunk, chunk.count)
            guard count > 0 else { break }
            received.append(chunk, count: count)
            Thread.sleep(forTimeInterval: 0.02)
        }

        let events = received.split(separator: 0x0A).compactMap {
            ((try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any])?["result"] as? [String: Any]
        }.filter { $0["kind"] != nil }
        let indexes = events.compactMap { ($0["payload"] as? [String: Any])?["index"] as? Int }
        XCTAssertEqual(indexes, Array(sizes.indices), "every kept event once and in order")
        XCTAssertEqual(events.last?["kind"] as? String, "unix.replay.live", "then the live events follow")
    }

    @MainActor
    func testAStreamSaysWhenEventsAfterItsCursorAreGone() throws {
        // WHY: after a new start MacCode holds few of the events of the time before. A script that went on with
        // `rc2 events stream --after-seq N` got the next live event as if nothing were missing.
        let socketURL = URL(fileURLWithPath: "/tmp/rc2-u-gap-\(UUID().uuidString.prefix(8)).sock")
        let server = UnixSocketServer(socketPath: socketURL.path, dispatcher: JSONRPCDispatcher(router: FakeRouter()))
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }
        Thread.sleep(forTimeInterval: 0.05)
        func saysGap(after cursor: Int64) throws -> Bool {
            let fd = try connectUnix(path: socketURL.path)
            defer { Darwin.close(fd) }
            try writeAll(fd: fd, data: Data(#"{"jsonrpc":"2.0","id":"gap","method":"events.stream","params":{"after_seq":\#(cursor)}}"#.utf8) + [0x0A])
            let ack = try readLine(fd: fd)
            XCTAssertTrue(ack.contains(#""subscribed":true"#), ack)
            let gap = ack.contains(#""requires_baseline":true"#)
            XCTAssertTrue(gap || ack.contains(#""requires_baseline":false"#), ack)
            return gap
        }
        EventBus.shared.publishRawForTesting(kind: "unix.gap.before", payload: .string("marker"))
        let cursor = EventBus.shared.currentSeq
        EventBus.shared.publishRawForTesting(kind: "unix.gap.kept", payload: .string("marker"))
        XCTAssertFalse(try saysGap(after: cursor), "the event after it is kept")

        // As at a new start: the log knows five more events, the bus holds none of them.
        EventBus.shared.reloadFromPersistence(lastSeq: EventBus.shared.currentSeq + 5, recent: [])
        XCTAssertTrue(try saysGap(after: cursor))
        XCTAssertFalse(try saysGap(after: EventBus.shared.currentSeq), "a client that is up to date misses nothing")
        XCTAssertTrue(try saysGap(after: EventBus.shared.currentSeq + 1_000), "the numbers began again below its own")
        XCTAssertFalse(try saysGap(after: 0), "nor does one that names no event")
    }

    @MainActor
    func testReplayOverflowReleasesSubscriptionAfterSynchronousSubscribeReturns() throws {
        // WHY: EventBus installs a subscriber and replays synchronously before
        // subscribe returns its UUID. If replay closes the outbound queue first,
        // the socket cleanup must still remove the UUID returned moments later.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-replay-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        let writeGate = UnixLargeWriteGate()
        server.outboundWriteWillBeginForTesting = { writeGate.blockFirstLargeWrite($0) }
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }
        defer { writeGate.release() }
        Thread.sleep(forTimeInterval: 0.05)

        let subscriberBaseline = EventBus.shared.subscriberCountForTests
        let replayCursor = EventBus.shared.currentSeq
        let terminalPayload = String(repeating: "R", count: 64 * 1024)
        for index in 0..<128 {
            EventBus.shared.publish(kind: .surfaceOutput, payload: .object([
                "surface_id": .string("unix-replay-overflow"),
                "seq": .number(Double(index + 1)),
                "base64": .string(terminalPayload)
            ]))
        }
        let diagnosticCursor = EventBus.shared.currentSeq

        let fd = try connectUnix(path: socketURL.path)
        defer { Darwin.close(fd) }
        var receiveBuffer: Int32 = 1_024
        XCTAssertEqual(
            setsockopt(
                fd,
                SOL_SOCKET,
                SO_RCVBUF,
                &receiveBuffer,
                socklen_t(MemoryLayout<Int32>.size)
            ),
            0
        )
        let request = #"{"jsonrpc":"2.0","id":"replay-overflow","method":"events.stream","params":{"after_seq":\#(replayCursor)}}"# + "\n"
        try writeAll(fd: fd, data: Data(request.utf8))

        let diagnosticDeadline = Date().addingTimeInterval(3)
        var sawOverflow = false
        while Date() < diagnosticDeadline, !sawOverflow {
            sawOverflow = EventBus.shared
                .recentEvents(since: diagnosticCursor, maxBytes: nil)
                .events
                .contains(where: { $0.kind == "diagnostic.unix_slow_client" })
            if !sawOverflow { Thread.sleep(forTimeInterval: 0.01) }
        }
        XCTAssertTrue(sawOverflow, "the synchronous replay must reach the bounded outbound cap")
        XCTAssertTrue(waitForEOF(fd: fd, timeout: 3), "replay overflow must close the socket")

        let releaseDeadline = Date().addingTimeInterval(3)
        while Date() < releaseDeadline,
              EventBus.shared.subscriberCountForTests != subscriberBaseline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(
            EventBus.shared.subscriberCountForTests,
            subscriberBaseline,
            "the subscriber UUID returned after synchronous replay must not remain orphaned"
        )

        EventBus.shared.publishRawForTesting(kind: "unix.replay.post-close", payload: .string("probe"))
        XCTAssertEqual(EventBus.shared.subscriberCountForTests, subscriberBaseline)
    }

    @MainActor
    func testPipelinedRequestsRunConcurrentlyAndRepliesKeepRequestOrder() async throws {
        // WHY: a slow local RPC used to park the connection thread on a
        // semaphore until the @MainActor handler answered. A request pipelined
        // behind it could not even start, so one slow RPC stalled the whole
        // connection for its deadline.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-pipeline-\(UUID().uuidString.prefix(8)).sock"
        )
        let progress = UnixRequestProgress()
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter()),
            localRequestTimeoutForTesting: .seconds(5),
            activeRequestLimitForTesting: 8,
            localRequestHandlerForTesting: { request in
                progress.begin(request.id)
                if request.id == .string("slow") {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
                progress.end(request.id)
                return JSONRPCResponse(id: request.id, result: .object(["ok": .bool(true)]))
            }
        )
        try server.start()
        defer { server.stop() }

        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        let slow = #"{"jsonrpc":"2.0","id":"slow","method":"workspace.open","params":{}}"# + "\n"
        let fast = #"{"jsonrpc":"2.0","id":"fast","method":"workspace.list","params":{}}"# + "\n"
        // Socket reads run off the main actor: the handlers below need it.
        let replies = try await Task.detached {
            try self.writeAll(fd: client, data: Data((slow + fast).utf8))
            return [try self.readLine(fd: client), try self.readLine(fd: client)]
        }.value

        XCTAssertTrue(replies[0].contains(#""id":"slow""#), "replies must keep request order: \(replies[0])")
        XCTAssertTrue(replies[1].contains(#""id":"fast""#), "replies must keep request order: \(replies[1])")
        let fastFinished = try XCTUnwrap(progress.endTime(.string("fast")))
        let slowFinished = try XCTUnwrap(progress.endTime(.string("slow")))
        XCTAssertLessThan(
            fastFinished,
            slowFinished,
            "a pipelined fast request must not wait for the slow one to finish"
        )
    }

    @MainActor
    func testEventStreamDoesNotEncodeOnTheEventBusDeliveryLane() throws {
        // WHY: every EventBus subscriber shares one delivery lane. A Unix
        // events.stream client used to JSON-encode each event inline on that
        // lane, so attaching one delayed every other subscriber and publisher.
        // Comparing the same large publish with and without a stream client
        // isolates the client's share of the lane.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-lane-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }
        Thread.sleep(forTimeInterval: 0.05)

        let unattached = unixDeliveryLaneDelay()

        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        let streamStart = EventBus.shared.currentSeq
        let request = #"{"jsonrpc":"2.0","id":"stream","method":"events.stream","params":{"after_seq":\#(streamStart)}}"# + "\n"
        try writeAll(fd: client, data: Data(request.utf8))
        XCTAssertTrue(try readLine(fd: client).contains(#""subscribed":true"#))

        let attached = unixDeliveryLaneDelay()

        XCTAssertLessThan(
            attached - unattached,
            0.05,
            "an events.stream client must not encode on the shared delivery lane "
                + "(\(Int(attached * 1_000)) ms attached vs \(Int(unattached * 1_000)) ms unattached)"
        )
    }

    /// Time from publishing a marker to its delivery, behind one 16 MiB event.
    private func unixDeliveryLaneDelay() -> TimeInterval {
        let markerKind = "unix.lane.probe.\(UUID().uuidString)"
        let markerReceived = DispatchSemaphore(value: 0)
        let probe = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { event in
            if event.kind == markerKind { markerReceived.signal() }
        }
        defer { EventBus.shared.unsubscribe(probe) }

        // Many small objects: cheap to size, expensive to JSON-encode.
        let items = JSONValue.array((0..<100_000).map { index in
            .object(["index": .number(Double(index)), "value": .string("x")])
        })
        let started = Date()
        EventBus.shared.publish(kind: .surfaceOutput, payload: .object([
            "surface_id": .string("unix-lane-probe"),
            "seq": .number(1),
            "items": items
        ]))
        EventBus.shared.publishRawForTesting(kind: markerKind, payload: .string("probe"))
        _ = markerReceived.wait(timeout: .now() + 30)
        return Date().timeIntervalSince(started)
    }

    @MainActor
    func testHalfClosedClientStillReceivesItsInFlightReply() async throws {
        // WHY: requests now run concurrently with the read loop, so EOF can
        // arrive while a reply is still pending. A client that half-closes its
        // write side must still receive the reply it already asked for.
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-halfclose-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter()),
            localRequestTimeoutForTesting: .seconds(5),
            activeRequestLimitForTesting: 8,
            localRequestHandlerForTesting: { request in
                try? await Task.sleep(nanoseconds: 300_000_000)
                return JSONRPCResponse(id: request.id, result: .object(["ok": .bool(true)]))
            }
        )
        try server.start()
        defer { server.stop() }

        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        let request = #"{"jsonrpc":"2.0","id":"half","method":"workspace.list","params":{}}"# + "\n"
        let reply = try await Task.detached {
            try self.writeAll(fd: client, data: Data(request.utf8))
            shutdown(client, SHUT_WR)
            return try self.readLine(fd: client)
        }.value
        XCTAssertTrue(reply.contains(#""id":"half""#), "a half-closed client keeps its reply: \(reply)")
    }

    /// WHY: the shared bus streams a new subscription's replay in slices on its
    /// fan-out lane after subscribe returns. EOF can arrive while the stream
    /// slot is already emitted and the outbound queue is momentarily empty, so
    /// the teardown must wait for that replay instead of dropping it.
    @MainActor
    func testHalfClosedStreamClientReceivesTheAsyncReplayBeforeTeardown() async throws {
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-stream-eof-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        try server.start()
        defer { server.stop() }

        // Hold the shared fan-out lane so the client's replay is still queued
        // when the server observes the half-close.
        let holdEntered = DispatchSemaphore(value: 0)
        let releaseHold = DispatchSemaphore(value: 0)
        let first = UnixOnceGate()
        let blocker = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { _ in
            guard first.claim() else { return }
            holdEntered.signal()
            _ = releaseHold.wait(timeout: .now() + 5)
        }
        defer { EventBus.shared.unsubscribe(blocker) }

        let startSeq = EventBus.shared.currentSeq
        EventBus.shared.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("hold")]))
        XCTAssertEqual(holdEntered.wait(timeout: .now() + 3), .success, "the lane must be held")
        for index in 0..<200 {
            EventBus.shared.publish(kind: .workspaceUpdated, payload: .object([
                "index": .number(Double(index)),
            ]))
        }
        let expected = Int(EventBus.shared.currentSeq - startSeq)

        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        let request = #"{"jsonrpc":"2.0","id":"feed","method":"events.stream","params":{"after_seq":\#(startSeq)}}"# + "\n"
        try writeAll(fd: client, data: Data(request.utf8))
        shutdown(client, SHUT_WR)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.3) {
            releaseHold.signal()
        }

        let lines = readLinesUntilEOF(fd: client, timeout: 10)
        let seqs = lines.compactMap { line -> Int64? in
            guard line.contains(#""seq":"#) else { return nil }
            let marker = #""seq":"#
            guard let range = line.range(of: marker) else { return nil }
            let rest = line[range.upperBound...]
            let digits = rest.prefix { $0.isNumber }
            return Int64(digits)
        }
        XCTAssertEqual(
            seqs.count,
            expected,
            "every replayed event must reach the socket before the half-closed client is torn down"
        )
    }

    /// WHY: the EOF flush for a stream replay must not block teardown of a
    /// plain RPC client that never subscribed. One stuck stream subscriber
    /// would otherwise leak every disconnecting Unix client's fd.
    @MainActor
    func testHalfClosedRPCClientDoesNotWaitOnAnotherConnectionsStreamReplay() async throws {
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-rpc-eof-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        try server.start()
        defer { server.stop() }

        let holdEntered = DispatchSemaphore(value: 0)
        let releaseHold = DispatchSemaphore(value: 0)
        let first = UnixOnceGate()
        let blocker = EventBus.shared.subscribe(since: EventBus.shared.currentSeq) { _ in
            guard first.claim() else { return }
            holdEntered.signal()
            _ = releaseHold.wait(timeout: .now() + 5)
        }
        defer {
            releaseHold.signal()
            EventBus.shared.unsubscribe(blocker)
        }
        EventBus.shared.publish(kind: .workspaceUpdated, payload: .object(["marker": .string("hold")]))
        XCTAssertEqual(holdEntered.wait(timeout: .now() + 3), .success, "the lane must be held")

        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        let request = #"{"jsonrpc":"2.0","id":"plain","method":"workspace.list","params":{}}"# + "\n"
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 3) {
            releaseHold.signal()
        }
        let begin = Date()
        let reply = try await Task.detached {
            try self.writeAll(fd: client, data: Data(request.utf8))
            shutdown(client, SHUT_WR)
            return try self.readLine(fd: client)
        }.value
        let replySeconds = Date().timeIntervalSince(begin)

        XCTAssertTrue(reply.contains(#""id":"plain""#), "the RPC reply must still arrive: \(reply)")
        XCTAssertLessThan(
            replySeconds,
            1,
            "a non-stream half-close must not wait for another connection's fan-out replay"
        )
    }

    /// WHY: replies complete concurrently and can only be emitted at the head,
    /// so parse errors and stream acks behind one slow admitted request must not
    /// grow the out-of-order backlog without bound.
    @MainActor
    func testOutOfOrderReplyBacklogClosesTheConnection() async throws {
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-reply-backlog-\(UUID().uuidString.prefix(8)).sock"
        )
        let suspended = SuspendedUnixResponses()
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter()),
            localRequestTimeoutForTesting: .seconds(60),
            activeRequestLimitForTesting: 1,
            localRequestHandlerForTesting: { _ in await suspended.response() }
        )
        try server.start()
        defer {
            suspended.resumeAll()
            server.stop()
        }

        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        let slow = #"{"jsonrpc":"2.0","id":"slow","method":"workspace.list"}"# + "\n"
        try writeAll(fd: client, data: Data(slow.utf8))
        let admitted = await waitUntil(timeout: 2) { server.activeRequestCountForTesting == 1 }
        XCTAssertTrue(admitted)

        let malformed = String(repeating: "{not-json}\n", count: 264)
        _ = try? writeAll(fd: client, data: Data(malformed.utf8))
        XCTAssertTrue(
            waitForEOF(fd: client, timeout: 5),
            "the server must close a client whose out-of-order reply backlog outgrows the cap"
        )
        suspended.resumeAll()
    }

    /// WHY: rc2 opens a new socket per call, so a reply over the 512 KiB stream
    /// budget (read-text, thread list, git.diff) is the first write on its
    /// connection. Dropping it leaves the CLI waiting until its timeout even
    /// though the command already ran.
    @MainActor
    func testReplyLargerThanStreamBudgetIsDeliveredOnFreshConnection() async throws {
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-large-reply-\(UUID().uuidString.prefix(8)).sock"
        )
        let payload = String(repeating: "r", count: 600 * 1_024)
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter()),
            localRequestTimeoutForTesting: .seconds(10),
            activeRequestLimitForTesting: 1,
            localRequestHandlerForTesting: { request in
                JSONRPCResponse(id: request.id, result: .string(payload))
            }
        )
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socketURL)
        }

        let path = socketURL.path
        let reply = try await Task.detached {
            let client = try self.connectUnix(path: path)
            defer { Darwin.close(client) }
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            try self.writeAll(
                fd: client,
                data: Data((#"{"jsonrpc":"2.0","id":"large","method":"workspace.list"}"# + "\n").utf8)
            )
            return try? self.readLine(fd: client)
        }.value
        let line = try XCTUnwrap(reply, "no reply line within 3 s for a 600 KiB result")
        let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        XCTAssertEqual(object?["id"] as? String, "large")
        XCTAssertTrue(object?["result"] as? String == payload, "reply payload was truncated or replaced")
    }

    /// WHY: a request line over `maxClientLineBytes` is never parsed, so the id
    /// is unknown. A bare close reads as "delivery unknown" to the CLI and agent
    /// app, which then poll for an hour. A JSON-RPC error says the request was
    /// refused and never ran.
    @MainActor
    func testOversizeRequestLineGetsJSONRPCErrorBeforeClose() async throws {
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-oversize-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        try server.start()
        defer { server.stop() }

        let prefix = #"{"jsonrpc":"2.0","id":"big","method":"workspace.list","params":{"pad":""#
        let suffix = #""}}"#
        let padding = String(
            repeating: "a",
            count: UnixSocketServer.maxClientLineBytes + 100 - prefix.utf8.count - suffix.utf8.count
        )
        let line = Data((prefix + padding + suffix + "\n").utf8)

        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        var noSIGPIPE: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let reply = await Task.detached {
            // The server closes once it reads past the limit, so the write tail may fail.
            _ = try? self.writeAll(fd: client, data: line)
            return (try? self.readLine(fd: client)) ?? ""
        }.value
        let object = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        XCTAssertEqual(
            error?["code"] as? Int,
            -32600,
            "an oversize line must get a JSON-RPC error before the close, got: \(reply)"
        )
    }

    /// WHY: the ceiling must reject only lines over the limit. A request just under
    /// it still has to reach its handler, or ordinary large prompts would break.
    @MainActor
    func testRequestLineJustUnderLimitReachesHandler() async throws {
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-under-limit-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter()),
            localRequestTimeoutForTesting: .seconds(5),
            activeRequestLimitForTesting: 8,
            localRequestHandlerForTesting: { request in
                JSONRPCResponse(id: request.id, result: .object(["ok": .bool(true)]))
            }
        )
        try server.start()
        defer { server.stop() }

        let prefix = #"{"jsonrpc":"2.0","id":"under","method":"workspace.list","params":{"pad":""#
        let suffix = #""}}"#
        let padding = String(
            repeating: "a",
            count: UnixSocketServer.maxClientLineBytes - 1 - prefix.utf8.count - suffix.utf8.count
        )
        let line = Data((prefix + padding + suffix + "\n").utf8)

        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let reply = try await Task.detached {
            try self.writeAll(fd: client, data: line)
            return (try? self.readLine(fd: client)) ?? ""
        }.value
        XCTAssertTrue(reply.contains(#""id":"under""#), "a line under the limit reaches the handler: \(reply)")
    }

    /// WHY: an oversize send must end as the server's definite refusal. If rc2
    /// reports only "write failed" (ambiguous), Agent App keeps an empty thread
    /// and polls for up to an hour for a request the server never parsed.
    @MainActor
    func testRC2CLIReturnsOversizeRefusalWhenServerCutsTheWriteShort() async throws {
        let socketURL = URL(
            fileURLWithPath: "/tmp/rc2-u-rc2-refusal-\(UUID().uuidString.prefix(8)).sock"
        )
        let server = UnixSocketServer(
            socketPath: socketURL.path,
            dispatcher: JSONRPCDispatcher(router: FakeRouter())
        )
        try server.start()
        defer { server.stop() }

        let prefix = #"{"jsonrpc":"2.0","id":"rc2","method":"workspace.list","params":{"pad":""#
        let suffix = #""}}"#
        let padding = String(
            repeating: "a",
            count: 1_500_000 - prefix.utf8.count - suffix.utf8.count
        )
        let line = Data((prefix + padding + suffix + "\n").utf8)

        let client = try connectUnix(path: socketURL.path)
        defer { Darwin.close(client) }
        var noSIGPIPE: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size))
        // rc2 always sets SO_RCVTIMEO; without it a missing reply would hang the test.
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let outcome = await Task.detached { () -> (writeSucceeded: Bool, refusalCode: Int?) in
            // Same calls as rc2 RPC.call: write with RC2CLIWriteLoop, then read after a failed write.
            let write = RC2CLIWriteLoop.writeAll(fd: client, data: line)
            guard !write.success else { return (true, nil) }
            let refusal = RC2CLIReply.refusal(fd: client, receiveTimeoutMS: 3_000)
            let code = (refusal?["error"] as? [String: Any])?["code"] as? Int
            return (false, code)
        }.value
        XCTAssertFalse(outcome.writeSucceeded, "a 1.5 MiB line must fail the write: the server closes after its 1 MiB ceiling")
        XCTAssertEqual(
            outcome.refusalCode,
            -32600,
            "rc2 must return the server's refusal, not write failed"
        )
    }

    private func connectUnix(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        let maxPath = MemoryLayout.size(ofValue: addr.sun_path)
        XCTAssertLessThanOrEqual(bytes.count, maxPath)
        withUnsafeMutablePointer(to: &addr.sun_path) { tuple in
            tuple.withMemoryRebound(to: CChar.self, capacity: maxPath) { target in
                for i in 0..<bytes.count { target[i] = bytes[i] }
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc < 0 {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return fd
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                written += n
            }
        }
    }

    private func readLine(fd: Int32) throws -> String {
        var data = Data()
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &byte, 1)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if byte == 0x0A { break }
            data.append(byte)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func readLinesUntilEOF(fd: Int32, timeout: TimeInterval) -> [String] {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = Data()
        var lines: [String] = []
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while Date() < deadline {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                lines.append(String(decoding: line, as: UTF8.self))
                continue
            }
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                buffer.append(chunk, count: count)
                continue
            }
            if count == 0 { break }
            if errno != EINTR, errno != EAGAIN, errno != EWOULDBLOCK { break }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return lines
    }

    private func waitForEOF(fd: Int32, timeout: TimeInterval) -> Bool {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while Date() < deadline {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { return true }
            if count < 0, errno != EINTR, errno != EAGAIN, errno != EWOULDBLOCK {
                return true
            }
            if count < 0 { Thread.sleep(forTimeInterval: 0.005) }
        }
        return false
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }
}

private final class FDFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Int32?

    var value: Int32? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}

private final class LockedUnixBool: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var value: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock(); storage = newValue; lock.unlock()
        }
    }
}

/// True only for the first caller.
private final class UnixOnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

private final class UnixRequestProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var started: [JSONRPCID: Date] = [:]
    private var ended: [JSONRPCID: Date] = [:]

    func begin(_ id: JSONRPCID?) {
        lock.lock()
        started[id ?? .string("")] = Date()
        lock.unlock()
    }

    func end(_ id: JSONRPCID?) {
        lock.lock()
        ended[id ?? .string("")] = Date()
        lock.unlock()
    }

    func endTime(_ id: JSONRPCID?) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return ended[id ?? .string("")]
    }
}

private final class UnixLargeWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var didBlock = false
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    func blockFirstLargeWrite(_ data: Data) {
        guard data.count > 4_096 else { return }
        lock.lock()
        let shouldBlock = !didBlock
        didBlock = true
        lock.unlock()
        guard shouldBlock else { return }
        entered.signal()
        _ = released.wait(timeout: .now() + 5)
    }

    func waitUntilBlocked(timeout: TimeInterval) -> Bool {
        entered.wait(timeout: .now() + timeout) == .success
    }

    func release() {
        released.signal()
    }
}

@MainActor
private final class SuspendedUnixResponses {
    private var continuations: [CheckedContinuation<JSONRPCResponse, Never>] = []

    var count: Int { continuations.count }

    func response() async -> JSONRPCResponse {
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func resumeAll() {
        let pending = continuations
        continuations.removeAll(keepingCapacity: false)
        for continuation in pending {
            continuation.resume(returning: JSONRPCResponse(
                id: .string("bounded"),
                result: .object(["ok": .bool(true)])
            ))
        }
    }
}
