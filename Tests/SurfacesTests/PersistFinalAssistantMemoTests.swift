import XCTest
import CoreModel
import Persistence
import AgentRuntime
@testable import Surfaces

/// PERF-MAC_AGENT-012: validates `shouldReloadForFinal` — the pure seam that
/// decides when `persistFinalAssistantIfMissing` must reload the full thread
/// message list versus safely skipping the O(history) DB query.
///
/// WHY the seam exists:
/// Before this fix every completion with a new final text fired `messageRepo.list`
/// for the whole thread (O(thread) main-actor DB read). The per-thread ID memo
/// (`lastPersistedFinalIdByThread`) records the `AgentMessageID` this surface
/// wrote in the current session. When the ID is present, the surface owns the
/// DB state for that thread from this session, so a new (different-text) final
/// can be appended directly — no list needed. When the ID is absent (first
/// completion in a session) a one-time reload guards against a prior session
/// or path having already persisted the same text.
///
/// Correctness argument:
/// - If id == nil → unknown DB state → reload (pessimistic, correct).
/// - If id != nil → we persisted the previous final; content memo already
///   confirmed the incoming text differs; the previous row is in DB with
///   different content, so appending the new text cannot create a duplicate.
/// - On revert, both the content memo and the ID memo are cleared so the
///   next completion falls back to the safe reload path.
@MainActor
final class PersistFinalAssistantMemoTests: XCTestCase {

    // MARK: - shouldReloadForFinal

    /// No session ID → reload required.
    /// WHY: first completion in a session; DB state is unknown; a prior session
    /// may have written the same final. Reload is the only way to confirm.
    func test_shouldReload_whenNoSessionId() {
        let result = AgentAppViewModel.shouldReloadForFinal(
            lastPersistedId: nil,
            lastPersistedKey: nil,
            incomingKey: "some final answer"
        )
        XCTAssertTrue(result,
                      "no session ID means DB state is unknown — reload required to prevent a duplicate persist")
    }

    /// No session ID, even if content key happens to be set → reload required.
    /// WHY: content key without ID can arise if the memo was partially cleared;
    /// the ID is the authoritative proof of session ownership.
    func test_shouldReload_whenNoSessionId_evenIfContentKeyPresent() {
        let result = AgentAppViewModel.shouldReloadForFinal(
            lastPersistedId: nil,
            lastPersistedKey: "old answer",
            incomingKey: "new answer"
        )
        XCTAssertTrue(result,
                      "the ID memo is the session ownership proof; a content key without an ID is not sufficient to skip the reload")
    }

    /// Session ID present → skip reload.
    /// WHY: we wrote to this thread this session; DB state is known; the content
    /// memo already confirmed the incoming text is different, so appending is safe.
    func test_shouldNotReload_whenSessionIdPresent() {
        let id = AgentMessageID()
        let result = AgentAppViewModel.shouldReloadForFinal(
            lastPersistedId: id,
            lastPersistedKey: "previous final",
            incomingKey: "new final"
        )
        XCTAssertFalse(result,
                       "session ID present means this surface owns the last persisted row; the new text can be appended without a full thread reload")
    }

    /// Session ID present, content key nil → skip reload.
    /// WHY: content key may be absent if the session just started from a
    /// partial state; the ID is sufficient to skip.
    func test_shouldNotReload_whenSessionIdPresent_contentKeyNil() {
        let id = AgentMessageID()
        let result = AgentAppViewModel.shouldReloadForFinal(
            lastPersistedId: id,
            lastPersistedKey: nil,
            incomingKey: "some answer"
        )
        XCTAssertFalse(result,
                       "ID presence alone is sufficient to skip reload; content key absence is irrelevant")
    }

    // MARK: - Integration: persistFinalAssistantIfMissing via VM

    private func makeVM() throws -> (AgentAppViewModel, AgentMessageRepository) {
        let tmp = NSTemporaryDirectory() + "rc2-persist-final-memo-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: tmp).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let coord = AgentRunCoordinator(
            runRepo: runRepo, messageRepo: messageRepo, threadRepo: threadRepo,
            providers: [
                .codex: FakeProviderRunner(provider: .codex),
                .claude: FakeProviderRunner(provider: .claude)
            ]
        )
        let vm = AgentAppViewModel(
            workspaceID: WorkspaceID(), cwd: tmp,
            coordinator: coord, threadRepo: threadRepo, messageRepo: messageRepo
        )
        return (vm, messageRepo)
    }

    /// First completion in a session: one assistant message must be written to DB.
    /// WHY: without a session ID the reload path runs, confirms the text is
    /// absent, and the append fires. A missing append = lost final message.
    @MainActor
    func test_firstCompletion_persistsToDB() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "t1")
        let tid = try XCTUnwrap(vm.selectedThreadId)
        let runId = AgentRunID()

        vm.runCoordinator(vm.coordinator, didFinish: runId, threadId: tid,
                          status: .completed, finalMessage: "Answer A",
                          providerThreadId: nil)

        // Wait for the @MainActor Task in didFinish to execute.
        let deadline = Date().addingTimeInterval(4)
        while (try? messageRepo.list(threadId: tid))?.contains(where: {
            $0.role == .assistant && $0.content == "Answer A"
        }) != true && Date() < deadline {
            await Task.yield()
        }

        let msgs = try messageRepo.list(threadId: tid)
        XCTAssertTrue(msgs.contains(where: { $0.role == .assistant && $0.content == "Answer A" }),
                      "the first completion must persist the final assistant message to DB; losing it means the thread history is corrupt")
    }

    /// Second call with the SAME text must not create a duplicate row.
    /// WHY: the content-equality fast path (PERF-MAC_AGENT-006) must detect the
    /// duplicate and return early; writing twice would corrupt the dedup view.
    @MainActor
    func test_sameTextTwice_noDuplicate() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "t2")
        let tid = try XCTUnwrap(vm.selectedThreadId)
        let runId1 = AgentRunID()
        let runId2 = AgentRunID()

        vm.runCoordinator(vm.coordinator, didFinish: runId1, threadId: tid,
                          status: .completed, finalMessage: "Answer B",
                          providerThreadId: nil)

        let deadline1 = Date().addingTimeInterval(4)
        while (try? messageRepo.list(threadId: tid))?.contains(where: {
            $0.role == .assistant && $0.content == "Answer B"
        }) != true && Date() < deadline1 {
            await Task.yield()
        }

        vm.runCoordinator(vm.coordinator, didFinish: runId2, threadId: tid,
                          status: .completed, finalMessage: "Answer B",
                          providerThreadId: nil)

        await Task.yield()
        await Task.yield()

        let msgs = try messageRepo.list(threadId: tid)
        let assistantCount = msgs.filter { $0.role == .assistant && $0.content == "Answer B" }.count
        XCTAssertEqual(assistantCount, 1,
                       "identical final text must not produce a second DB row; deduplication is required for correct transcript rendering")
    }

    /// Second call with DIFFERENT text must persist a new row without a full reload.
    /// WHY: once the ID memo is set, the new final skips O(history) list and appends
    /// directly. The result must still appear in DB — skipping reload must not
    /// silently drop the message.
    @MainActor
    func test_differentTextSecond_persists() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "t3")
        let tid = try XCTUnwrap(vm.selectedThreadId)
        let runId1 = AgentRunID()
        let runId2 = AgentRunID()

        vm.runCoordinator(vm.coordinator, didFinish: runId1, threadId: tid,
                          status: .completed, finalMessage: "Answer C",
                          providerThreadId: nil)

        let deadline1 = Date().addingTimeInterval(4)
        while (try? messageRepo.list(threadId: tid))?.contains(where: {
            $0.role == .assistant && $0.content == "Answer C"
        }) != true && Date() < deadline1 {
            await Task.yield()
        }

        vm.runCoordinator(vm.coordinator, didFinish: runId2, threadId: tid,
                          status: .completed, finalMessage: "Answer D",
                          providerThreadId: nil)

        let deadline2 = Date().addingTimeInterval(4)
        while (try? messageRepo.list(threadId: tid))?.contains(where: {
            $0.role == .assistant && $0.content == "Answer D"
        }) != true && Date() < deadline2 {
            await Task.yield()
        }

        let msgs = try messageRepo.list(threadId: tid)
        XCTAssertTrue(msgs.contains(where: { $0.role == .assistant && $0.content == "Answer D" }),
                      "a new final answer after the ID memo is set must still be persisted — skipping reload must not silently discard the message")
    }

    /// A final the coordinator already persisted under its deterministic row id
    /// must not be appended again by the surface path.
    /// WHY: with a session ID memo present (`shouldReload == false`) the old path
    /// appended unconditionally, so one run rendered two final-answer rows.
    @MainActor
    func test_coordinatorFinalRow_notDuplicatedBySurfacePersist() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "t4")
        let tid = try XCTUnwrap(vm.selectedThreadId)

        vm.runCoordinator(vm.coordinator, didFinish: AgentRunID(), threadId: tid,
                          status: .completed, finalMessage: "Answer E",
                          providerThreadId: nil)
        let deadline = Date().addingTimeInterval(4)
        while (try? messageRepo.list(threadId: tid))?.contains(where: {
            $0.role == .assistant && $0.content == "Answer E"
        }) != true && Date() < deadline {
            await Task.yield()
        }

        let runId = AgentRunID()
        try messageRepo.append(AgentMessage(
            id: AgentRunCoordinator.terminalAssistantMessageId(runId: runId),
            threadId: tid,
            role: .assistant,
            content: "Answer F"
        ))
        vm.runCoordinator(vm.coordinator, didFinish: runId, threadId: tid,
                          status: .completed, finalMessage: "Answer F",
                          providerThreadId: nil)
        await Task.yield()
        await Task.yield()

        let matches = try messageRepo.list(threadId: tid)
            .filter { $0.role == .assistant && $0.content == "Answer F" }
        XCTAssertEqual(matches.count, 1,
                       "the run's final answer must exist once; a coordinator row plus a surface row render twice")
    }

    /// Sanitized coordinator row and raw provider text are the same final answer.
    /// WHY: exact equality alone let a control-token suffix survive as a second row.
    func test_sanitizedCoordinatorRow_notDuplicatedByRawText() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "t5")
        let tid = try XCTUnwrap(vm.selectedThreadId)
        try messageRepo.append(AgentMessage(threadId: tid, role: .assistant, content: "Answer G"))

        let outcome = await AgentAppViewModel.persistFinalAssistantPayloadOffMain(
            repository: messageRepo,
            threadId: tid,
            runId: AgentRunID(),
            text: "Answer G <|eos|>",
            shouldReload: true
        )
        guard case .alreadyPresent = outcome else {
            XCTFail("normalized row content must suppress the duplicate append")
            return
        }
    }

    /// A failed write must surface as failure, not as a successful append.
    func test_failedWrite_isReportedAsFailed() async throws {
        let (vm, _) = try makeVM()
        vm.createThread(title: "t6")
        let tid = try XCTUnwrap(vm.selectedThreadId)
        let dir = NSTemporaryDirectory() + "rc2-persist-final-readonly-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: dir).run()
        // DELETE journal keeps a readonly reader usable while every write fails.
        try db.execute("PRAGMA journal_mode=DELETE;")
        let readOnly = try SQLiteDB(path: db.path, readonly: true)
        let repo = AgentMessageRepository(db: readOnly)

        let outcome = await AgentAppViewModel.persistFinalAssistantPayloadOffMain(
            repository: repo,
            threadId: tid,
            runId: AgentRunID(),
            text: "Answer R",
            shouldReload: true
        )
        guard case .failed = outcome else {
            XCTFail("a readonly append must report failure, not appended")
            return
        }
        XCTAssertTrue(try repo.list(threadId: tid).isEmpty)
    }

    /// Both writers use the coordinator's run id, so a second write converges
    /// on one row instead of appending a duplicate.
    func test_twoWritersSameRunId_produceOneRow() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "t7")
        let tid = try XCTUnwrap(vm.selectedThreadId)
        let runId = AgentRunID()

        let first = await AgentAppViewModel.persistFinalAssistantPayloadOffMain(
            repository: messageRepo, threadId: tid, runId: runId,
            text: "Answer H", shouldReload: true
        )
        guard case .appended(let id) = first else {
            XCTFail("first writer must append")
            return
        }
        XCTAssertEqual(id, AgentRunCoordinator.terminalAssistantMessageId(runId: runId))

        let second = await AgentAppViewModel.persistFinalAssistantPayloadOffMain(
            repository: messageRepo, threadId: tid, runId: runId,
            text: "Answer H", shouldReload: false
        )
        guard case .alreadyPresent = second else {
            XCTFail("second writer must detect the deterministic row")
            return
        }
        let matches = try messageRepo.list(threadId: tid).filter { $0.content == "Answer H" }
        XCTAssertEqual(matches.count, 1)
    }

    /// Failing write must not claim the session memo, or the next finish would
    /// take the same-text fast path and never retry.
    @MainActor
    func test_failingWrite_doesNotMarkPersisted() async throws {
        let dir = NSTemporaryDirectory() + "rc2-persist-final-fail-" + UUID().uuidString
        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: dir).run()
        try db.execute("PRAGMA journal_mode=DELETE;")
        let threadRepo = AgentThreadRepository(db: db)
        let realRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let readOnly = try SQLiteDB(path: db.path, readonly: true)
        let failingRepo = AgentMessageRepository(db: readOnly)
        let coord = AgentRunCoordinator(
            runRepo: runRepo, messageRepo: realRepo, threadRepo: threadRepo,
            providers: [.codex: FakeProviderRunner(provider: .codex)]
        )
        let vm = AgentAppViewModel(
            workspaceID: WorkspaceID(), cwd: dir,
            coordinator: coord, threadRepo: threadRepo, messageRepo: failingRepo
        )
        vm.createThread(title: "t8")
        let tid = try XCTUnwrap(vm.selectedThreadId)
        let runId = AgentRunID()
        vm.runCoordinator(vm.coordinator, didFinish: runId, threadId: tid,
                          status: .completed, finalMessage: "Answer X", providerThreadId: nil)
        let firstDeadline = Date().addingTimeInterval(4)
        while failingRepo.listRecentCountForTesting == 0 && Date() < firstDeadline {
            await Task.yield()
        }

        let before = failingRepo.listRecentCountForTesting
        vm.runCoordinator(vm.coordinator, didFinish: runId, threadId: tid,
                          status: .completed, finalMessage: "Answer X", providerThreadId: nil)
        let retryDeadline = Date().addingTimeInterval(4)
        while failingRepo.listRecentCountForTesting <= before && Date() < retryDeadline {
            await Task.yield()
        }
        XCTAssertGreaterThan(failingRepo.listRecentCountForTesting, before,
                             "the failed write must stay retryable instead of taking the memo fast path")
        XCTAssertTrue(try realRepo.list(threadId: tid).isEmpty)
    }

    /// First-completion list+append must hop off MainActor like open-bundle.
    /// WHY: AgentAppViewModel is @MainActor; a 100-row listRecent on finish
    /// used to hitch the UI actor. The payload helper is the off-main seam.
    func test_persistFinalAssistantPayloadOffMain_appendsAndDedupes() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "off-main persist")
        let tid = try XCTUnwrap(vm.selectedThreadId)

        let first = await AgentAppViewModel.persistFinalAssistantPayloadOffMain(
            repository: messageRepo,
            threadId: tid,
            runId: AgentRunID(),
            text: "Off-main answer",
            shouldReload: true
        )
        guard case .appended(let firstId) = first else {
            XCTFail("first off-main persist must append a row")
            return
        }
        let second = await AgentAppViewModel.persistFinalAssistantPayloadOffMain(
            repository: messageRepo,
            threadId: tid,
            runId: AgentRunID(),
            text: "Off-main answer",
            shouldReload: true
        )
        guard case .alreadyPresent = second else {
            XCTFail("reload path must not append a duplicate final")
            return
        }
        let msgs = try messageRepo.list(threadId: tid)
        let matches = msgs.filter { $0.role == .assistant && $0.content == "Off-main answer" }
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.id, firstId)
    }

    func test_persistFinalAssistant_sourceHopsListAndAppendOffMain() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Sources/Surfaces/AgentAppSurface.swift"),
            encoding: .utf8
        )
        let persistRange = try XCTUnwrap(source.range(of: "func persistFinalAssistantIfMissing"))
        let persistBody = String(source[persistRange.lowerBound...].prefix(1_600))
        XCTAssertTrue(
            persistBody.contains("persistFinalAssistantPayloadOffMain"),
            "finish persist must hop list+append off MainActor"
        )
        XCTAssertFalse(
            persistBody.contains("messageRepo.listRecent"),
            "listRecent must not remain on the MainActor persist path"
        )
        let hopRange = try XCTUnwrap(source.range(of: "func persistFinalAssistantPayloadOffMain"))
        let hopBody = String(source[hopRange.lowerBound...].prefix(2_400))
        XCTAssertTrue(hopBody.contains("Task.detached"))
        XCTAssertTrue(hopBody.contains("repository.listRecent"))
        XCTAssertTrue(hopBody.contains("repository.append"))
    }
}
