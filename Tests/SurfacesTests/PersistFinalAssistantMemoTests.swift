import XCTest
import CoreModel
import Persistence
import AgentRuntime
@testable import Surfaces

/// The final-answer fallback writes under the coordinator's per-run id, so
/// identity — not text — decides whether a row already exists.
@MainActor
final class PersistFinalAssistantMemoTests: XCTestCase {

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

    /// Two runs that both answer "Done." are two answers, not one delivery.
    @MainActor
    func test_sameTextFromTwoRuns_persistsTwoRows() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "t2")
        let tid = try XCTUnwrap(vm.selectedThreadId)

        vm.runCoordinator(vm.coordinator, didFinish: AgentRunID(), threadId: tid,
                          status: .completed, finalMessage: "Done.",
                          providerThreadId: nil)
        let deadline1 = Date().addingTimeInterval(4)
        while (try? messageRepo.list(threadId: tid))?.contains(where: {
            $0.role == .assistant && $0.content == "Done."
        }) != true && Date() < deadline1 {
            await Task.yield()
        }

        vm.runCoordinator(vm.coordinator, didFinish: AgentRunID(), threadId: tid,
                          status: .completed, finalMessage: "Done.",
                          providerThreadId: nil)
        let deadline2 = Date().addingTimeInterval(4)
        while (try? messageRepo.list(threadId: tid))?.filter({
            $0.role == .assistant && $0.content == "Done."
        }).count != 2 && Date() < deadline2 {
            await Task.yield()
        }

        let assistantCount = try messageRepo.list(threadId: tid)
            .filter { $0.role == .assistant && $0.content == "Done." }.count
        XCTAssertEqual(assistantCount, 2,
                       "equal text from different runs is a repeat answer, not a duplicate delivery")
    }

    /// Replaying the same run must not add a second row.
    @MainActor
    func test_sameRunReplay_persistsOneRow() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "t2b")
        let tid = try XCTUnwrap(vm.selectedThreadId)
        let runId = AgentRunID()

        for _ in 0..<2 {
            vm.runCoordinator(vm.coordinator, didFinish: runId, threadId: tid,
                              status: .completed, finalMessage: "Replay.",
                              providerThreadId: nil)
            let deadline = Date().addingTimeInterval(4)
            while ((try? messageRepo.list(threadId: tid))?.contains(where: {
                $0.role == .assistant && $0.content == "Replay."
            }) != true) && Date() < deadline {
                await Task.yield()
            }
        }
        await Task.yield()
        let count = try messageRepo.list(threadId: tid)
            .filter { $0.role == .assistant && $0.content == "Replay." }.count
        XCTAssertEqual(count, 1, "the deterministic run row is insert-if-absent")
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
    /// WHY: the surface path used to append a random-id row beside the
    /// coordinator's deterministic row, so one run rendered it twice.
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
            text: "Answer R"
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
            text: "Answer H"
        )
        guard case .appended(let id) = first else {
            XCTFail("first writer must append")
            return
        }
        XCTAssertEqual(id, AgentRunCoordinator.terminalAssistantMessageId(runId: runId))

        let second = await AgentAppViewModel.persistFinalAssistantPayloadOffMain(
            repository: messageRepo, threadId: tid, runId: runId,
            text: "Answer H"
        )
        guard case .alreadyPresent = second else {
            XCTFail("second writer must detect the deterministic row")
            return
        }
        let matches = try messageRepo.list(threadId: tid).filter { $0.content == "Answer H" }
        XCTAssertEqual(matches.count, 1)
    }

    /// A failing write must leave no persisted marker, so the next finish
    /// re-reads the run row and retries instead of skipping.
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
        while failingRepo.durableGetCountForTesting == 0 && Date() < firstDeadline {
            await Task.yield()
        }

        let before = failingRepo.durableGetCountForTesting
        vm.runCoordinator(vm.coordinator, didFinish: runId, threadId: tid,
                          status: .completed, finalMessage: "Answer X", providerThreadId: nil)
        let retryDeadline = Date().addingTimeInterval(4)
        while failingRepo.durableGetCountForTesting <= before && Date() < retryDeadline {
            await Task.yield()
        }
        XCTAssertGreaterThan(failingRepo.durableGetCountForTesting, before,
                             "the failed write must stay retryable (no persisted state to skip a retry)")
        XCTAssertTrue(try realRepo.list(threadId: tid).isEmpty)
    }

    /// Off-main insert dedupes by the run id only.
    func test_persistFinalAssistantPayloadOffMain_appendsAndDedupesByIdentity() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "off-main persist")
        let tid = try XCTUnwrap(vm.selectedThreadId)
        let runId = AgentRunID()

        let first = await AgentAppViewModel.persistFinalAssistantPayloadOffMain(
            repository: messageRepo,
            threadId: tid,
            runId: runId,
            text: "Off-main answer"
        )
        guard case .appended(let firstId) = first else {
            XCTFail("first off-main persist must append a row")
            return
        }
        let replay = await AgentAppViewModel.persistFinalAssistantPayloadOffMain(
            repository: messageRepo,
            threadId: tid,
            runId: runId,
            text: "Off-main answer"
        )
        guard case .alreadyPresent = replay else {
            XCTFail("the same run id must not append a second row")
            return
        }
        let otherRun = await AgentAppViewModel.persistFinalAssistantPayloadOffMain(
            repository: messageRepo,
            threadId: tid,
            runId: AgentRunID(),
            text: "Off-main answer"
        )
        guard case .appended = otherRun else {
            XCTFail("equal text from another run is a new answer")
            return
        }
        let matches = try messageRepo.list(threadId: tid).filter {
            $0.role == .assistant && $0.content == "Off-main answer"
        }
        XCTAssertEqual(matches.count, 2)
        XCTAssertTrue(matches.contains { $0.id == firstId })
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
        XCTAssertTrue(hopBody.contains("repository.get(id: messageId)"))
        XCTAssertTrue(hopBody.contains("repository.append"))
    }

    /// WHY: a realistic long final answer must survive the fallback persist
    /// whole. The live timeline cap is a paint bound, not a storage bound.
    @MainActor
    func test_longFinalAnswer_persistsWhole() async throws {
        let (vm, messageRepo) = try makeVM()
        vm.createThread(title: "long final")
        let tid = try XCTUnwrap(vm.selectedThreadId)
        let end = "\nEND-of-answer"
        let answer = "BEGIN-of-answer\n" + String(repeating: "a", count: 250_000) + end
        XCTAssertEqual(answer.count, 250_000 + "BEGIN-of-answer\n".count + end.count)

        vm.runCoordinator(vm.coordinator, didFinish: AgentRunID(), threadId: tid,
                          status: .completed, finalMessage: answer,
                          providerThreadId: nil)

        let deadline = Date().addingTimeInterval(4)
        while (try? messageRepo.list(threadId: tid))?.contains(where: {
            $0.role == .assistant && $0.content == answer
        }) != true && Date() < deadline {
            await Task.yield()
        }

        let stored = try XCTUnwrap(
            messageRepo.list(threadId: tid).last { $0.role == .assistant }?.content
        )
        XCTAssertEqual(stored.count, answer.count,
                       "the persisted final answer must keep all 250k characters")
        XCTAssertTrue(stored.hasPrefix("BEGIN-of-answer\n"),
                      "the stored final must keep the beginning of the answer")
        XCTAssertTrue(stored.hasSuffix(end),
                      "the stored final must keep the END marker; a tail-only cap would fail here")
    }
}
