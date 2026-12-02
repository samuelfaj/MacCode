import XCTest
@testable import AgentRuntime
@testable import AppShell
@testable import CoreModel
@testable import Persistence
@testable import SocketServer

/// WHY: paired-device reads used to run on the MainActor dispatcher — one
/// SQLite point select per settings key, whole plan-notes bodies, the schedule
/// list (including a getpwent walk), checkpoint diff blobs, mark-read writes,
/// and per-row JSON encoding. Every RPC from every phone and the Mac UI queued
/// behind them. These tests pin the work to the off-main hops and prove the
/// wire shapes did not move.
@MainActor
final class AgentReadPathOffMainTests: XCTestCase {
    private func makeContext() throws -> AppContext {
        let dir = NSTemporaryDirectory() + "RC2AgentReadOffMain-" + UUID().uuidString
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return try AppContext(channel: .debug, appSupportOverride: dir)
    }

    private func makeRouter(_ context: AppContext) -> AppCommandRouter {
        let router = AppCommandRouter(context: context)
        context.router = router
        return router
    }

    private func seedThread(
        _ context: AppContext,
        marker: String,
        eventCount: Int = 6
    ) throws -> (AgentThreadID, AgentRunID) {
        let thread = AgentThread(title: "thread \(marker)", provider: .codex, model: "gpt-5")
        try context.threadRepo.upsert(thread)
        let run = AgentRun(
            threadId: thread.id,
            provider: .codex,
            model: "gpt-5",
            status: .completed,
            startedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        try context.runRepo.upsert(run)
        for seq in 1...eventCount {
            try context.runRepo.appendStreamEvent(
                runId: run.id,
                seq: seq,
                kind: "turnStarted",
                payloadJSON: #"{"turnStarted":{"turnId":"\#(marker)-turn-\#(seq)"}}"#
            )
        }
        return (thread.id, run.id)
    }

    private func request(
        _ method: String,
        _ params: [String: JSONValue],
        id: Int = 1
    ) -> JSONRPCRequest {
        JSONRPCRequest(jsonrpc: "2.0", id: .number(id), method: method, params: params)
    }

    // MARK: - settings.get

    func test_settingsGetReadsOffMainActorAndKeepsValues() async throws {
        let context = try makeContext()
        let router = makeRouter(context)
        try router.settingsSet(key: "theme", value: "dark")
        let dispatcher = JSONRPCDispatcher(router: router)
        AgentAppReadGateway.resetExecutionProbesForTesting()
        defer { AgentAppReadGateway.resetExecutionProbesForTesting() }

        let response = await dispatcher.dispatch(request(
            "settings.get",
            ["keys": .array([.string("theme"), .string("first_run_completed")])]
        ))

        XCTAssertNil(response.error)
        XCTAssertEqual(response.result?.objectValue?["theme"], .string("dark"))
        XCTAssertEqual(AgentAppReadGateway.readOffMainActorCountForTesting, 1)
        XCTAssertEqual(AgentAppReadGateway.readOnMainActorCountForTesting, 0)
    }

    // MARK: - agent.plan.notes.* + paging CPU

    func test_planNotesReadAndPageDigestRunOffMainActor() async throws {
        let context = try makeContext()
        let router = makeRouter(context)
        let dispatcher = JSONRPCDispatcher(router: router)
        let thread = AgentThreadID()
        let body = String(repeating: "plan notes line\n", count: 2_000)
        try router.saveAgentPlanNotes(thread: thread, notes: body)
        let digest = PlanNotesProjectionV1.contentDigest(of: body)

        var probeCalls = 0
        var probeOnMain = false
        var digestCalls = 0
        var digestOnMain = false
        let probeLock = NSLock()
        PlanNotesProjectionV1.cpuProbeForTesting = {
            probeLock.lock()
            probeCalls += 1
            probeOnMain = probeOnMain || Thread.isMainThread
            probeLock.unlock()
        }
        PlanNotesProjectionV1.digestProbeForTesting = {
            probeLock.lock()
            digestCalls += 1
            digestOnMain = digestOnMain || Thread.isMainThread
            probeLock.unlock()
        }
        AgentAppReadGateway.resetExecutionProbesForTesting()
        defer {
            PlanNotesProjectionV1.cpuProbeForTesting = nil
            PlanNotesProjectionV1.digestProbeForTesting = nil
            AgentAppReadGateway.resetExecutionProbesForTesting()
        }

        let response = await dispatcher.dispatch(request(
            "agent.plan.notes.get",
            [
                "thread_id": .string(thread.value.uuidString),
                "protocol_version": .number(1),
                "offset_bytes": .number(0),
                "max_bytes": .number(1_024),
                "content_digest": .string(digest),
            ]
        ))

        XCTAssertNil(response.error)
        let page = try XCTUnwrap(response.result?.objectValue)
        XCTAssertEqual(page["content_digest"], .string(digest))
        XCTAssertEqual(page["notes"]?.stringValue?.utf8.count, 1_024)
        XCTAssertEqual(page["has_more"], .bool(true))
        XCTAssertEqual(AgentAppReadGateway.readOffMainActorCountForTesting, 1)
        XCTAssertEqual(AgentAppReadGateway.readOnMainActorCountForTesting, 0)
        probeLock.lock()
        XCTAssertEqual(probeCalls, 1, "page()+digest must run on the detached hop")
        XCTAssertFalse(probeOnMain, "plan-notes page work must never run on MainActor")
        XCTAssertEqual(digestCalls, 1, "page digest must run off MainActor")
        XCTAssertFalse(digestOnMain, "page digest must never run on MainActor")
        probeLock.unlock()

        // Digest-CAS save hashes the prior and the new body off MainActor too.
        let saved = await dispatcher.dispatch(request(
            "agent.plan.notes.save",
            [
                "thread_id": .string(thread.value.uuidString),
                "notes": .string(body + "tail"),
                "protocol_version": .number(1),
                "expected_content_digest": .string(digest),
            ],
            id: 2
        ))
        XCTAssertNil(saved.error)
        XCTAssertEqual(saved.result?.objectValue?["ok"], .bool(true))
        probeLock.lock()
        XCTAssertGreaterThanOrEqual(probeCalls, 2)
        XCTAssertFalse(probeOnMain)
        // CAS prior-body digest + new-body digest both ran off MainActor, and
        // publishing the compact event reused the precomputed digest.
        XCTAssertGreaterThanOrEqual(digestCalls, 3, "save CAS hashes must run off MainActor")
        XCTAssertFalse(digestOnMain, "save CAS/publish must never hash on MainActor")
        probeLock.unlock()
        XCTAssertEqual(try router.agentPlanNotes(thread: thread), body + "tail")
    }

    // MARK: - scheduled_task.list

    func test_scheduledTaskListReadsAndEncodesOffMainActor() async throws {
        let context = try makeContext()
        let router = makeRouter(context)
        let workspace = try router.createWorkspace(name: "Schedule", cwd: NSTemporaryDirectory())
        let bot = try context.botStore.create(name: "Writer", title: "", description: "", handle: "writer")
        let spec = BotScheduleSpec(model: "auto")
        try context.botStore.saveRoutine(BotRoutineDefinition(
            botID: bot.id,
            name: "Digest",
            prompt: "Summarize",
            scheduleNote: spec.displayNote(),
            scheduleSpecJSON: spec.encodedJSON()
        ))
        SettingsStore(db: context.db).update { $0.scheduledTasksActive = true }
        let dispatcher = JSONRPCDispatcher(router: router)
        AgentAppReadGateway.resetExecutionProbesForTesting()
        defer { AgentAppReadGateway.resetExecutionProbesForTesting() }

        let response = await dispatcher.dispatch(request("scheduled_task.list", [:]))

        XCTAssertNil(response.error)
        let result = try XCTUnwrap(response.result?.objectValue)
        XCTAssertEqual(result["bot_tasks"]?.arrayValue?.count, 1)
        XCTAssertEqual(result["bot_tasks"]?.arrayValue?.first?.objectValue?["title"], .string("Digest"))
        XCTAssertEqual(result["scheduler_active"], .bool(true))
        XCTAssertEqual(result["workspaces"]?.arrayValue?.first?.objectValue?["id"],
                       .string(workspace.id.value.uuidString.lowercased()))
        XCTAssertEqual(result["workspaces"]?.arrayValue?.first?.objectValue?["cwd"], .string(workspace.cwd))
        XCTAssertFalse(result["users"]?.arrayValue?.isEmpty ?? true)
        XCTAssertEqual(AgentAppReadGateway.readOffMainActorCountForTesting, 1)
        XCTAssertEqual(AgentAppReadGateway.readOnMainActorCountForTesting, 0)
    }

    // MARK: - agent.checkpoint.diff

    func test_checkpointDiffReadsAndDecodesOffMainActor() async throws {
        let context = try makeContext()
        let router = makeRouter(context)
        let (thread, run) = try seedThread(context, marker: "checkpoint", eventCount: 1)
        try context.turnCheckpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread,
            runId: run,
            turnId: "turn-1",
            checkpointTurnCount: 1,
            checkpointRef: "ref",
            status: .ready,
            files: [],
            fileDiffs: [AgentTurnCheckpointFileDiff(path: "a.txt", patch: "+hello\n")]
        ))
        let dispatcher = JSONRPCDispatcher(router: router)
        AgentAppReadGateway.resetExecutionProbesForTesting()
        defer { AgentAppReadGateway.resetExecutionProbesForTesting() }

        let response = await dispatcher.dispatch(request(
            "agent.checkpoint.diff",
            [
                "thread_id": .string(thread.value.uuidString),
                "turn_count": .number(1),
                "expected_run_id": .string(run.value.uuidString),
            ]
        ))

        XCTAssertNil(response.error)
        XCTAssertEqual(response.result, .string("+hello\n"))
        XCTAssertEqual(AgentAppReadGateway.readOffMainActorCountForTesting, 1)
        XCTAssertEqual(AgentAppReadGateway.readOnMainActorCountForTesting, 0)
    }

    // MARK: - agent.thread.mark_read

    func test_markReadWritesOffMainActorAndStillClearsUnread() async throws {
        let context = try makeContext()
        let router = makeRouter(context)
        let thread = AgentThread(title: "unread", provider: .codex, model: "gpt-5", hasUnread: true)
        try context.threadRepo.upsert(thread)
        let dispatcher = JSONRPCDispatcher(router: router)
        AgentAppReadGateway.resetExecutionProbesForTesting()
        defer { AgentAppReadGateway.resetExecutionProbesForTesting() }

        let response = await dispatcher.dispatch(request(
            "agent.thread.mark_read",
            ["thread_id": .string(thread.id.value.uuidString)]
        ))

        XCTAssertNil(response.error)
        XCTAssertEqual(response.result, .bool(true))
        XCTAssertEqual(try context.threadRepo.get(id: thread.id)?.hasUnread, false)
        XCTAssertGreaterThanOrEqual(AgentAppReadGateway.readOffMainActorCountForTesting, 1)
        XCTAssertEqual(AgentAppReadGateway.readOnMainActorCountForTesting, 0)
    }

    // MARK: - legacy agent.thread.read mirror wait

    private func hold(_ lock: NSRecursiveLock) -> (release: DispatchSemaphore, done: DispatchSemaphore) {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            lock.lock()
            started.signal()
            _ = release.wait(timeout: .now() + 10)
            lock.unlock()
            done.signal()
        }
        started.wait()
        return (release, done)
    }

    private final class LockedDate: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Date?
        func set(_ date: Date) { lock.lock(); stored = date; lock.unlock() }
        var value: Date? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    func test_legacyThreadReadWaitsForItsMirrorLockWithoutBlockingMain() async throws {
        let context = try makeContext()
        let router = makeRouter(context)
        let dispatcher = JSONRPCDispatcher(router: router)
        let (thread, _) = try seedThread(context, marker: "legacy")

        let held = hold(context.coordinator.mirrorEventLockForTesting(threadId: thread))
        let markerAt = LockedDate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            markerAt.set(Date())
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.6) {
            held.release.signal()
        }

        let response = await dispatcher.dispatch(request(
            "agent.thread.read",
            [
                "thread_id": .string(thread.value.uuidString),
                "include_event_watermark": .bool(true),
                "event_limit": .number(500),
            ]
        ))
        let finishedAt = Date()
        held.done.wait()

        XCTAssertNil(response.error)
        let events = response.result?.objectValue?["events"]?.arrayValue ?? []
        XCTAssertEqual(events.count, 6)
        let marker = try XCTUnwrap(markerAt.value, "the main thread must run while the legacy read waits")
        XCTAssertLessThan(
            marker, finishedAt,
            "the legacy mirror wait must not hold MainActor (marker \(marker) finished \(finishedAt))"
        )
    }

    // MARK: - per-row JSON encoding

    private final class EncodingProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var sawMain = false
        func record() {
            lock.lock()
            count += 1
            sawMain = sawMain || Thread.isMainThread
            lock.unlock()
        }
        var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
        var ranOnMain: Bool { lock.lock(); defer { lock.unlock() }; return sawMain }
    }

    func test_threadListEncodesRowsOffMainActor() async throws {
        let context = try makeContext()
        let router = makeRouter(context)
        for index in 0..<5 {
            try context.threadRepo.upsert(AgentThread(title: "t\(index)", provider: .codex, model: "gpt-5"))
        }
        let dispatcher = JSONRPCDispatcher(router: router)
        let probe = EncodingProbe()
        JSONRPCDispatcher.rowEncodingProbeForTesting = { probe.record() }
        defer { JSONRPCDispatcher.rowEncodingProbeForTesting = nil }

        let response = await dispatcher.dispatch(request("agent.thread.list", [:]))

        XCTAssertNil(response.error)
        XCTAssertEqual(response.result?.arrayValue?.count, 5)
        XCTAssertEqual(probe.calls, 1)
        XCTAssertFalse(probe.ranOnMain, "thread rows must be encoded off MainActor")
    }

    func test_messageListsEncodeRowsOffMainActor() async throws {
        let context = try makeContext()
        let router = makeRouter(context)
        let thread = AgentThread(title: "messages", provider: .codex, model: "gpt-5")
        try context.threadRepo.upsert(thread)
        for index in 0..<20 {
            try context.messageRepo.append(AgentMessage(
                threadId: thread.id,
                role: index.isMultiple(of: 2) ? .user : .assistant,
                content: "message \(index)",
                createdAt: Date(timeIntervalSince1970: 1_800_000_000 + TimeInterval(index))
            ))
        }
        try context.queuedMessageRepo.upsert(AgentQueuedMessage(
            threadId: thread.id,
            text: "queued",
            position: 1
        ))
        let dispatcher = JSONRPCDispatcher(router: router)
        let probe = EncodingProbe()
        JSONRPCDispatcher.rowEncodingProbeForTesting = { probe.record() }
        defer { JSONRPCDispatcher.rowEncodingProbeForTesting = nil }

        let legacy = await dispatcher.dispatch(request(
            "agent.message.list",
            ["thread_id": .string(thread.id.value.uuidString), "limit": .number(20)]
        ))
        XCTAssertNil(legacy.error)
        XCTAssertEqual(legacy.result?.arrayValue?.count, 20)

        let page = await dispatcher.dispatch(request(
            "agent.message.list",
            [
                "thread_id": .string(thread.id.value.uuidString),
                "limit": .number(10),
                "pagination": .bool(true),
            ],
            id: 2
        ))
        XCTAssertNil(page.error)
        XCTAssertEqual(page.result?.objectValue?["messages"]?.arrayValue?.count, 10)

        let v1 = await dispatcher.dispatch(request(
            "agent.message.list",
            [
                "thread_id": .string(thread.id.value.uuidString),
                "limit": .number(10),
                "response_version": .number(1),
                "max_body_bytes": .number(Double(AgentMessageTransport.listMaxBodyBytesCap)),
            ],
            id: 3
        ))
        XCTAssertNil(v1.error)
        XCTAssertNotNil(v1.result?.objectValue?["messages"])

        let queued = await dispatcher.dispatch(request(
            "agent.message.queue.list",
            ["thread_id": .string(thread.id.value.uuidString)],
            id: 4
        ))
        XCTAssertNil(queued.error)
        XCTAssertEqual(queued.result?.arrayValue?.count, 1)

        XCTAssertGreaterThanOrEqual(probe.calls, 4)
        XCTAssertFalse(probe.ranOnMain, "message rows must be encoded off MainActor")
    }

    func test_eventsRecentBuildsEnvelopesOffMainActor() async throws {
        let context = try makeContext()
        let router = makeRouter(context)
        let dispatcher = JSONRPCDispatcher(router: router)
        for index in 0..<5 {
            EventBus.shared.publish(kind: .agentThreadCreated, payload: .object(["n": .number(Double(index))]))
        }
        let probe = EncodingProbe()
        JSONRPCDispatcher.rowEncodingProbeForTesting = { probe.record() }
        defer { JSONRPCDispatcher.rowEncodingProbeForTesting = nil }

        let response = await dispatcher.dispatch(request(
            "events.recent",
            ["since_seq": .number(0)]
        ))

        XCTAssertNil(response.error)
        let events = response.result?.objectValue?["events"]?.arrayValue ?? []
        XCTAssertFalse(events.isEmpty)
        XCTAssertEqual(probe.calls, 1)
        XCTAssertFalse(probe.ranOnMain, "event envelopes must be built off MainActor")
    }
}
