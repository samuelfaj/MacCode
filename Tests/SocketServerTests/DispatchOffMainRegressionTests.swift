import XCTest
@testable import SocketServer
import CoreModel
import Persistence
import AgentRuntime

/// Regression coverage for dispatcher work that used to block the MainActor or
/// serialize across unrelated requests: acknowledgement fast path, mutation
/// params hashing, receipt status reads, batch read concurrency and per-workspace
/// git ordering.
@MainActor
final class DispatchOffMainRegressionTests: XCTestCase {
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value
        init(_ value: Value) { storage = value }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return storage }
            set { lock.lock(); storage = newValue; lock.unlock() }
        }
    }

    private func runGit(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " ")) failed")
    }

    private actor Meter {
        private var active = 0
        private(set) var peak = 0
        private let holdNanoseconds: UInt64

        init(holdNanoseconds: UInt64 = 20_000_000) {
            self.holdNanoseconds = holdNanoseconds
        }

        func measure(_ index: Int) async -> Int {
            active += 1
            peak = max(peak, active)
            try? await Task.sleep(nanoseconds: holdNanoseconds)
            active -= 1
            return index
        }
    }

    private actor Gate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            opened = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    /// WHY: system.ping is the client's liveness probe. It must answer without
    /// entering the MainActor, otherwise a slow UI handler delays every ack.
    func test_systemPingAnswersWithoutEnteringMainActor() async {
        let dispatcher = JSONRPCDispatcher(router: FakeRouter())
        let ranOnMainThread = Box<Bool?>(nil)
        JSONRPCDispatcher.pureAcknowledgementWillRunForTesting = {
            ranOnMainThread.value = Thread.isMainThread
        }
        defer { JSONRPCDispatcher.pureAcknowledgementWillRunForTesting = nil }

        let response = await dispatcher.dispatchLocalIPC(
            JSONRPCRequest(jsonrpc: "2.0", id: .number(7), method: "system.ping", params: nil)
        )

        XCTAssertEqual(response.result?.objectValue?["pong"], JSONValue.bool(true))
        XCTAssertEqual(ranOnMainThread.value, false, "system.ping must not answer from the MainActor")
    }

    /// WHY: attachment and image getters are pure reads, but each can hold
    /// 25 MiB plus an image re-encode. They overlap with a small dedicated
    /// ceiling so a thumbnail grid does not pin hundreds of MiB at once.
    func test_orderedBatchBoundsPayloadReadsConcurrency() async {
        let meter = Meter()
        let methods = Array(repeating: "agent.attachment.get", count: 9)
        let values = await JSONRPCDispatcher.orderedBatch(methods) { await meter.measure($0) }
        XCTAssertEqual(values, Array(0..<9))
        let peak = await meter.peak
        XCTAssertGreaterThan(peak, 1, "payload reads still overlap instead of summing latency")
        XCTAssertLessThanOrEqual(peak, JSONRPCDispatcher.maxConcurrentPayloadBatchReads)
    }

    /// WHY: checkpoint list/diff are batch-admitted reads; a legacy checkpoint
    /// batch must not run them one by one while the reply waits for the slowest.
    func test_orderedBatchRunsCheckpointReadsConcurrently() async {
        let meter = Meter()
        let methods = [
            "agent.checkpoint.list", "agent.checkpoint.diff", "agent.checkpoint.list",
        ]
        _ = await JSONRPCDispatcher.orderedBatch(methods) { await meter.measure($0) }
        let peak = await meter.peak
        XCTAssertGreaterThan(peak, 1, "checkpoint reads must run concurrently, results still indexed")
    }

    /// WHY: snapshot chunk sessions depend on sibling order (begin/chunk/commit),
    /// so widening the concurrent set must not parallelize them.
    func test_orderedBatchKeepsSnapshotSessionsSerial() async {
        let meter = Meter()
        let methods = ["sync.snapshot.begin", "sync.snapshot.commit", "agent.thread.list"]
        let values = await JSONRPCDispatcher.orderedBatch(methods) { await meter.measure($0) }
        XCTAssertEqual(values, [0, 1, 2])
        let peak = await meter.peak
        XCTAssertEqual(peak, 1, "snapshot sessions and mixed batches stay ordered")
    }

    /// WHY: params hashing is the idempotency identity. It must leave the
    /// MainActor without changing a single digest byte.
    func test_paramsHashComputesDigestOffTheCallersActor() async throws {
        let params: [String: JSONValue] = [
            "thread_id": .string("t"),
            "text": .string(String(repeating: "payload", count: 1_000)),
        ]
        let expected = try HostMutationContract.paramsHashSync(method: "agent.message.send", params)
        let ranOnMainThread = Box<Bool?>(nil)
        HostMutationContract.paramsHashWillRunForTesting = {
            ranOnMainThread.value = Thread.isMainThread
        }
        defer { HostMutationContract.paramsHashWillRunForTesting = nil }

        let digest = try await HostMutationContract.paramsHash(method: "agent.message.send", params)

        XCTAssertEqual(digest, expected, "receipt idempotency digest must stay byte-identical")
        XCTAssertEqual(ranOnMainThread.value, false, "hashing must not run on the caller's actor")
    }

    /// WHY: clients poll receipt status after every mutation. The lookup belongs
    /// on the receipt queue, not in a synchronous main-thread SQLite read.
    func test_receiptStatusReadsThroughOffMainWriter() async {
        let router = ReceiptOffMainRouter()
        router.writer.statusResult = .committed
        let dispatcher = JSONRPCDispatcher(router: router)

        let response = await dispatcher.dispatch(
            JSONRPCRequest(jsonrpc: "2.0", id: .number(1), method: "command.receipt.status", params: [
                "client_request_id": .string("op-receipt-status"),
                "method": .string("agent.message.send"),
            ]),
            mutationContext: MutationRequestContext(ownerFingerprint: "owner", hostId: "host", bootEpoch: 0)
        )

        XCTAssertNil(response.error)
        XCTAssertEqual(response.result?.objectValue?["status"], .string("committed"))
        XCTAssertEqual(router.writer.statusCallCount, 1)
        XCTAssertEqual(router.syncStatusCallCount, 0, "status must not run synchronously on MainActor")
    }

    func testMacDispatchBatchReceiptUsesAuthenticatedReadPathOnly() async throws {
        let router = ReceiptOffMainRouter()
        router.writer.statusResult = .committed
        let dispatcher = JSONRPCDispatcher(router: router)
        let batch = JSONRPCRequest(jsonrpc: "2.0", id: .number(1), method: "rpc.batch", params: ["calls": .array([
            .object(["method": .string("system.ping")]),
            .object(["method": .string("command.receipt.status"), "params": .object([
                "client_request_id": .string("op-receipt-status"), "method": .string("agent.message.send"),
            ])]),
        ])])
        let paired = await dispatcher.dispatch(batch, mutationContext: .init(ownerFingerprint: "owner", hostId: "host", bootEpoch: 0))
        let rows = try XCTUnwrap(paired.result?.arrayValue)
        XCTAssertEqual(rows.first?.objectValue?["pong"], .bool(true))
        XCTAssertEqual(rows.last?.objectValue?["status"], .string("committed"))
        XCTAssertEqual(router.writer.lastStatusOwner, "owner")
        let local = await dispatcher.dispatchLocalIPC(batch)
        XCTAssertEqual(local.result?.arrayValue?.last?.objectValue?["error"]?.objectValue?["code"], .number(-32601))
        XCTAssertEqual(router.writer.statusCallCount, 1)
    }

    func testMacDispatchDiffResponsePreservesLegacyAndCountsBeyondUTF8Window() async {
        let patch = "a🥚\nb\n"
        let bounded = await JSONRPCDispatcher.diffResponse(patch, caps: (2, 1))
        XCTAssertEqual(bounded.objectValue?["text"], .string("a"))
        XCTAssertEqual(bounded.objectValue?["total_lines"], .number(3))
        let legacy = await JSONRPCDispatcher.diffResponse(patch, caps: nil)
        XCTAssertEqual(legacy, .string(patch))
    }

    /// WHY: workspace.select checks for a prior receipt before claiming. That
    /// presence check must not read SQLite on the MainActor.
    func test_workspaceSelectAbsenceCheckReadsStatusThroughOffMainWriter() async {
        let router = ReceiptOffMainRouter()
        router.writer.statusResult = .absent
        let dispatcher = JSONRPCDispatcher(router: router)

        let response = await dispatcher.dispatch(
            JSONRPCRequest(jsonrpc: "2.0", id: .number(1), method: "workspace.select", params: [
                "client_request_id": .string("op-workspace-select"),
                "id": .string(UUID().uuidString),
            ]),
            mutationContext: MutationRequestContext(ownerFingerprint: "owner", hostId: "host", bootEpoch: 0)
        )

        XCTAssertNotNil(response.error, "an absent workspace is still a domain rejection before any claim")
        XCTAssertEqual(router.writer.statusCallCount, 1)
        XCTAssertEqual(router.syncStatusCallCount, 0, "the pre-claim check must not read SQLite on MainActor")
        XCTAssertEqual(router.claimCallCount, 0, "the absence check still runs before the durable claim")
    }

    /// WHY: a replayed mutation must not wait on a durable receipt read. The
    /// in-memory mirror answers first; the SQLite lookup is only a cold fallback.
    func test_gitCommitReplayAnswersFromVolatileReceiptBeforeDurableRead() async throws {
        let directory = NSTemporaryDirectory() + "rc2-disp-receipt-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try runGit(["init", "-q", "-b", "main", directory])
        try runGit(["-C", directory, "config", "user.email", "t@t.t"])
        try runGit(["-C", directory, "config", "user.name", "t"])
        try "one\n".write(toFile: directory + "/f.txt", atomically: true, encoding: .utf8)
        try runGit(["-C", directory, "add", "f.txt"])
        try runGit(["-C", directory, "commit", "-q", "-m", "seed"])
        try "two\n".write(toFile: directory + "/f.txt", atomically: true, encoding: .utf8)

        let router = ReceiptProbeRouter()
        router.gitCwd = directory
        let dispatcher = JSONRPCDispatcher(router: router)
        let params: [String: JSONValue] = [
            "workspace_id": .string(UUID().uuidString),
            "message": .string("commit once"),
            "client_request_id": .string("commit-replay"),
        ]
        func commitRequest() -> JSONRPCRequest {
            JSONRPCRequest(jsonrpc: "2.0", id: .number(1), method: "git.commit", params: params)
        }

        let first = await dispatcher.dispatch(commitRequest())
        XCTAssertNil(first.error)
        router.durableReceiptLookups = 0

        let replay = await dispatcher.dispatch(commitRequest())

        XCTAssertEqual(replay.result, first.result, "the replay returns the recorded result")
        XCTAssertEqual(router.durableReceiptLookups, 0, "a hot replay must not read the durable receipt store")
    }

    /// WHY: a cold durable receipt read is the fallback for a replay whose
    /// volatile entry is gone. It must not block the MainActor on SQLite.
    func test_gitCommitColdReplayReadsReceiptThroughOffMainWriter() async {
        let router = ReceiptOffMainRouter()
        router.writer.receiptResult = .object(["ok": .bool(true)])
        let dispatcher = JSONRPCDispatcher(router: router)

        let response = await dispatcher.dispatch(JSONRPCRequest(
            jsonrpc: "2.0",
            id: .number(1),
            method: "git.commit",
            params: [
                "workspace_id": .string(UUID().uuidString),
                "message": .string("replayed"),
                "client_request_id": .string("commit-cold"),
            ]
        ))

        XCTAssertEqual(response.result?.objectValue?["ok"], .bool(true))
        XCTAssertEqual(router.writer.receiptCallCount, 1)
        XCTAssertEqual(router.syncReceiptCallCount, 0, "the durable receipt read must not run synchronously on MainActor")
    }

    /// WHY: two workspaces on one repository (or a subdirectory of it) share
    /// one index, so mutations must serialize on the repository key, not the
    /// workspace id.
    func test_gitMutationsSerializeAcrossWorkspacesInOneRepository() async throws {
        let router = RepoKeyRouter()
        let dispatcher = JSONRPCDispatcher(router: router)
        let gate = Gate()
        let events = Box<[String]>([])
        let firstWorkspace = WorkspaceID()
        let secondWorkspace = WorkspaceID()
        let otherRepoWorkspace = WorkspaceID()
        router.keys[firstWorkspace] = "repo:/one"
        router.keys[secondWorkspace] = "repo:/one"
        router.keys[otherRepoWorkspace] = "repo:/two"

        let first = Task { @MainActor in
            try await dispatcher.serializedGitMutation(workspace: firstWorkspace) {
                events.value.append("first-start")
                await gate.wait()
                events.value.append("first-end")
                return JSONRPCResponse(id: nil, result: .string("first"))
            }
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let sameRepo = Task { @MainActor in
            try await dispatcher.serializedGitMutation(workspace: secondWorkspace) {
                events.value.append("same-repo")
                return JSONRPCResponse(id: nil, result: .string("same"))
            }
        }
        let otherRepo = Task { @MainActor in
            try await dispatcher.serializedGitMutation(workspace: otherRepoWorkspace) {
                events.value.append("other-repo")
                return JSONRPCResponse(id: nil, result: .string("other"))
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(
            events.value,
            ["first-start", "other-repo"],
            "another repository proceeds; the shared repository waits"
        )

        await gate.open()
        _ = try await first.value
        _ = try await sameRepo.value
        _ = try await otherRepo.value
        XCTAssertEqual(events.value, ["first-start", "other-repo", "first-end", "same-repo"])
    }

    /// WHY: git index locks are per repository. A gated push in one workspace
    /// must not hold another workspace's commit.
    func test_gitMutationsDoNotSerializeAcrossWorkspaces() async throws {
        let dispatcher = JSONRPCDispatcher(router: FakeRouter())
        let gate = Gate()
        let events = Box<[String]>([])
        let blockedWorkspace = WorkspaceID()
        let independentWorkspace = WorkspaceID()

        let blocked = Task { @MainActor in
            try await dispatcher.serializedGitMutation(workspace: blockedWorkspace) {
                await gate.wait()
                events.value.append("blocked")
                return JSONRPCResponse(id: nil, result: .string("blocked"))
            }
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let independent = Task { @MainActor in
            try await dispatcher.serializedGitMutation(workspace: independentWorkspace) {
                events.value.append("independent")
                return JSONRPCResponse(id: nil, result: .string("independent"))
            }
        }

        let deadline = Date().addingTimeInterval(2)
        while !events.value.contains("independent"), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(events.value.contains("independent"), "another workspace's git mutation must not wait for this one")

        await gate.open()
        _ = try await blocked.value
        _ = try await independent.value
    }

    /// WHY: commit is two processes and a retried push reads the first request's
    /// receipt, so one workspace must still run its mutations in arrival order.
    func test_gitMutationsKeepArrivalOrderWithinOneWorkspace() async throws {
        let dispatcher = JSONRPCDispatcher(router: FakeRouter())
        let gate = Gate()
        let events = Box<[String]>([])
        let workspace = WorkspaceID()

        let first = Task { @MainActor in
            try await dispatcher.serializedGitMutation(workspace: workspace) {
                events.value.append("first-start")
                await gate.wait()
                events.value.append("first-end")
                return JSONRPCResponse(id: nil, result: .string("first"))
            }
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let second = Task { @MainActor in
            try await dispatcher.serializedGitMutation(workspace: workspace) {
                events.value.append("second")
                return JSONRPCResponse(id: nil, result: .string("second"))
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(events.value, ["first-start"], "same workspace keeps arrival order")

        await gate.open()
        _ = try await first.value
        _ = try await second.value
        XCTAssertEqual(events.value, ["first-start", "first-end", "second"])
    }

    /// WHY: the per-repo tail used to be registered after an async key probe, so
    /// two requests for one repository could register in probe-completion order
    /// and run in reverse arrival order (a commit after a later checkout).
    @MainActor
    func test_gitMutationKeepsArrivalOrderWhenKeyProbesFinishOutOfOrder() async throws {
        let router = SlowKeyRouter()
        let dispatcher = JSONRPCDispatcher(router: router)
        let firstWorkspace = WorkspaceID()
        let secondWorkspace = WorkspaceID()
        router.keys[firstWorkspace] = "repo:/one"
        router.keys[secondWorkspace] = "repo:/one"
        router.keyDelays[firstWorkspace] = 150_000_000
        router.keyDelays[secondWorkspace] = 10_000_000
        let events = Box<[String]>([])

        let first = Task { @MainActor in
            try await dispatcher.serializedGitMutation(workspace: firstWorkspace) {
                events.value.append("first")
                return JSONRPCResponse(id: nil, result: .string("first"))
            }
        }
        // Let the first request register its arrival before the second arrives.
        try await Task.sleep(nanoseconds: 10_000_000)
        let second = Task { @MainActor in
            try await dispatcher.serializedGitMutation(workspace: secondWorkspace) {
                events.value.append("second")
                return JSONRPCResponse(id: nil, result: .string("second"))
            }
        }
        _ = try await first.value
        _ = try await second.value

        XCTAssertEqual(
            events.value,
            ["first", "second"],
            "a slow key probe on the earlier request must not let a later request run first"
        )
    }

    /// WHY: Titio's rc_host_batch waits for every inner call. Independent reads
    /// must overlap while mutations stay ordered, and the batch-level Titio
    /// identity proof must not be repeated per item.
    func test_hostBatchOverlapsIndependentReadsAndProvesTitioOnce() async throws {
        let router = HostBatchReadRouter()
        let dispatcher = JSONRPCDispatcher(router: router)
        let thread = AgentThreadID()
        let run = AgentRunID()
        let capability = String(repeating: "cd", count: 32)
        router.activeAgentDelegations[thread] = AgentActiveDelegationSnapshot(
            threadId: thread,
            runId: run,
            hostId: "host-batch-test",
            capability: capability,
            expiresAt: Date().addingTimeInterval(60)
        )
        let request = JSONRPCRequest(jsonrpc: "2.0", id: .number(1), method: RemoteCodeHostCatalog.hostBatchRPC, params: [
            "thread_id": .string(thread.value.uuidString.lowercased()),
            "run_id": .string(run.value.uuidString.lowercased()),
            BotPeerDelegation.capabilityRPCParameterKey: .string(capability),
            "calls": .array([
                .object([
                    "method": .string("bot.get"),
                    "operation_id": .string("read-a"),
                    "params": .object(["bot_id": .string(UUID().uuidString)]),
                ]),
                .object([
                    "method": .string("bot.get"),
                    "operation_id": .string("read-b"),
                    "params": .object(["bot_id": .string(UUID().uuidString)]),
                ]),
            ]),
        ])

        let response = await dispatcher.dispatchUnixSocket(request)

        XCTAssertNil(response.error)
        XCTAssertEqual(router.pairedPeak, 2, "independent inner reads must overlap")
        XCTAssertEqual(router.titioCheckCount, 1, "the batch-level Titio proof covers every item")
        XCTAssertEqual(router.authenticateCount, 3, "batch admission plus one per item; per-item admission is never inherited")
        let results = response.result?.objectValue?["results"]?.arrayValue
        XCTAssertEqual(results?.count, 2)
        XCTAssertEqual(results?[0].objectValue?["index"], .number(0))
        XCTAssertEqual(results?[1].objectValue?["index"], .number(1))
        XCTAssertNotNil(results?[0].objectValue?["result"])
        XCTAssertNotNil(results?[1].objectValue?["result"])
    }
}

// MARK: - Doubles

@MainActor
private final class ReceiptProbeRouter: FakeRouter {
    var durableReceiptLookups = 0

    override func commandReceipt(method: String, clientRequestId: String) -> JSONValue? {
        durableReceiptLookups += 1
        return super.commandReceipt(method: method, clientRequestId: clientRequestId)
    }
}

private final class OffMainReceiptWriter: CommandReceiptOffMainWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var storedStatusResult: CommandReceiptStatusResult = .absent
    private var statusCalls = 0
    private var statusOwner: String?

    var lastStatusOwner: String? { lock.withLock { statusOwner } }
    private var storedReceiptResult: JSONValue?
    private var receiptCalls = 0

    var statusResult: CommandReceiptStatusResult {
        get { lock.lock(); defer { lock.unlock() }; return storedStatusResult }
        set { lock.lock(); storedStatusResult = newValue; lock.unlock() }
    }

    var statusCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return statusCalls
    }

    var receiptResult: JSONValue? {
        get { lock.lock(); defer { lock.unlock() }; return storedReceiptResult }
        set { lock.lock(); storedReceiptResult = newValue; lock.unlock() }
    }

    var receiptCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return receiptCalls
    }

    func receipt(method: String, clientRequestId: String) async -> JSONValue? {
        lock.lock()
        receiptCalls += 1
        let value = storedReceiptResult
        lock.unlock()
        return value
    }

    func claim(
        method: String,
        clientRequestId: String,
        ownerFingerprint: String,
        paramsHash: String
    ) async throws -> CommandReceiptClaimResult {
        .claimed
    }

    func commit(
        method: String,
        clientRequestId: String,
        ownerFingerprint: String,
        paramsHash: String,
        result: JSONValue
    ) async throws {}

    func status(
        method: String,
        clientRequestId: String,
        ownerFingerprint: String
    ) async throws -> CommandReceiptStatusResult {
        recordStatusCall(ownerFingerprint)
        return statusResult
    }

    private func recordStatusCall(_ owner: String) {
        lock.lock()
        statusOwner = owner
        statusCalls += 1
        lock.unlock()
    }

    func deferredFinalizeTransaction(
        method: String,
        clientRequestId: String,
        ownerFingerprint: String,
        paramsHash: String,
        result: JSONValue,
        events: [EventBus.MutationEventIntent]
    ) -> @Sendable (Int64) throws -> [EventBus.Event] {
        { _ in [] }
    }
}

@MainActor
private final class ReceiptOffMainRouter: FakeRouter, CommandReceiptStateRouting {
    let writer = OffMainReceiptWriter()
    private(set) var syncStatusCallCount = 0
    private(set) var syncReceiptCallCount = 0
    private(set) var claimCallCount = 0

    var commandReceiptOffMainWriter: (any CommandReceiptOffMainWriting)? { writer }

    override func commandReceipt(method: String, clientRequestId: String) -> JSONValue? {
        syncReceiptCallCount += 1
        return super.commandReceipt(method: method, clientRequestId: clientRequestId)
    }

    func claimCommandReceipt(
        method: String,
        clientRequestId: String,
        ownerFingerprint: String,
        paramsHash: String
    ) throws -> CommandReceiptClaimResult {
        claimCallCount += 1
        return .claimed
    }

    func commitCommandReceipt(
        method: String,
        clientRequestId: String,
        ownerFingerprint: String,
        paramsHash: String,
        result: JSONValue
    ) throws {}

    func finalizeCommandReceipt(
        method: String,
        clientRequestId: String,
        ownerFingerprint: String,
        paramsHash: String,
        result: JSONValue,
        events: [EventBus.MutationEventIntent],
        minimumEventSequence: Int64
    ) throws -> [EventBus.Event] {
        []
    }

    func markCommandReceiptUnknown(
        method: String,
        clientRequestId: String,
        ownerFingerprint: String,
        paramsHash: String
    ) throws {}

    func releaseCommandReceiptClaim(
        method: String,
        clientRequestId: String,
        ownerFingerprint: String,
        paramsHash: String
    ) throws {}

    func commandReceiptStatus(
        method: String,
        clientRequestId: String,
        ownerFingerprint: String
    ) throws -> CommandReceiptStatusResult {
        syncStatusCallCount += 1
        return writer.statusResult
    }
}

@MainActor
private final class RepoKeyRouter: FakeRouter, GitMutationRepositoryRouting {
    var keys: [WorkspaceID: String] = [:]

    func gitMutationRepositoryKey(workspace: WorkspaceID) async -> String {
        keys[workspace] ?? "workspace:\(workspace.value.uuidString)"
    }
}

@MainActor
private final class SlowKeyRouter: FakeRouter, GitMutationRepositoryRouting {
    var keys: [WorkspaceID: String] = [:]
    var keyDelays: [WorkspaceID: UInt64] = [:]

    func gitMutationRepositoryKey(workspace: WorkspaceID) async -> String {
        if let delay = keyDelays[workspace] {
            try? await Task.sleep(nanoseconds: delay)
        }
        return keys[workspace] ?? "workspace:\(workspace.value.uuidString)"
    }
}

@MainActor
private final class HostBatchReadRouter: FakeRouter {
    var callerIsTitio = true
    private(set) var titioCheckCount = 0
    private(set) var authenticateCount = 0
    private(set) var pairedActive = 0
    private(set) var pairedPeak = 0

    override func managedHostCallerIsTitio(threadID: AgentThreadID) throws -> Bool {
        titioCheckCount += 1
        return callerIsTitio
    }

    override func authenticateManagedHostCall(
        threadID: AgentThreadID,
        runID: AgentRunID,
        delegationCapability: String?,
        mutation: Bool,
        method: String
    ) throws {
        authenticateCount += 1
        guard let delegationCapability, !delegationCapability.isEmpty else {
            throw JSONRPCError(code: -32047, message: "Host catalog requires an authenticated active run.")
        }
    }

    override func dispatchPairedBotRemote(
        method: String,
        params: [String: JSONValue]
    ) async throws -> JSONValue {
        pairedActive += 1
        pairedPeak = max(pairedPeak, pairedActive)
        try? await Task.sleep(nanoseconds: 60_000_000)
        pairedActive -= 1
        return .object(["status": .string("completed")])
    }
}
