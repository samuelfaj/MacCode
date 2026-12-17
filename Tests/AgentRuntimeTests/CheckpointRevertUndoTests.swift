import XCTest
@testable import AgentRuntime
import CoreModel
import Persistence

/// UX-MAC-CHECKPOINT-REVERT-UNDO: a checkpoint revert overwrites the git
/// working tree and deletes the newer checkpoint + assistant-message rows. That
/// is destructive, so it must be reversible within the toast window WITHOUT
/// corrupting the workspace. These tests pin the capture+restore contract:
/// undo writes back the exact pre-revert bytes, recreates files the revert
/// removed, removes files the revert created, and re-inserts the deleted DB
/// rows — and refuses once the window has lapsed.
final class CheckpointRevertUndoTests: XCTestCase {
    private func runShell(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }

    private func mkTmpRepo(prefix: String) throws -> String {
        let dir = NSTemporaryDirectory() + prefix + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        runShell(["git", "init", "-q", "-b", "main", dir])
        runShell(["git", "-C", dir, "config", "user.email", "t@t.t"])
        runShell(["git", "-C", dir, "config", "user.name", "test"])
        try "hello\n".write(toFile: dir + "/README.md", atomically: true, encoding: .utf8)
        runShell(["git", "-C", dir, "add", "README.md"])
        runShell(["git", "-C", dir, "commit", "-q", "-m", "init"])
        return dir
    }

    // MARK: - Pure seams (no git, no disk)

    func test_affectedPaths_isTargetUnionNewer() {
        // WHY: undo must capture exactly the path set the revert can touch — the
        // target snapshot paths UNION every newer snapshot path. A narrower set
        // would leave a reverted file un-restorable; a wider set would clobber an
        // untouched file on undo.
        let target = makeCheckpoint(turnCount: 1, snapshotPaths: ["a.txt", "b.txt"])
        let newer = [
            makeCheckpoint(turnCount: 2, snapshotPaths: ["b.txt", "c.txt"]),
            makeCheckpoint(turnCount: 3, snapshotPaths: ["d.txt"])
        ]
        XCTAssertEqual(
            CheckpointRevertUndo.affectedPaths(target: target, newer: newer),
            ["a.txt", "b.txt", "c.txt", "d.txt"]
        )
    }

    func test_isWithinUndoWindow_trueBeforeAndFalseAfter() {
        // WHY: a revert must be reversible briefly, then become final. The window
        // boundary is the contract the toast relies on.
        let captured = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(CheckpointRevertUndo.isWithinUndoWindow(
            capturedAt: captured, now: captured.addingTimeInterval(5), window: 10))
        XCTAssertFalse(CheckpointRevertUndo.isWithinUndoWindow(
            capturedAt: captured, now: captured.addingTimeInterval(11), window: 10))
    }

    // MARK: - Git round-trip

    func test_undoRestoresForwardFilesAndDeletedRows() async throws {
        // WHY: the whole point of the undo is that a mis-clicked revert can be
        // taken back and the workspace + thread look exactly as they did before.
        let appSupport = NSTemporaryDirectory() + "rc2-cru-roundtrip-db-" + UUID().uuidString
        let repoDir = try mkTmpRepo(prefix: "rc2-cru-roundtrip-repo-")
        defer {
            try? FileManager.default.removeItem(atPath: appSupport)
            try? FileManager.default.removeItem(atPath: repoDir)
        }
        let targetBody = "hello\nturn one\n"
        let forwardBody = "hello\nturn two\n"
        // Forward (pre-revert) on-disk state: README has turn-two content and a
        // forward-only file later.txt exists.
        try forwardBody.write(toFile: repoDir + "/README.md", atomically: true, encoding: .utf8)
        try "later\n".write(toFile: repoDir + "/later.txt", atomically: true, encoding: .utf8)

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: appSupport).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let checkpointRepo = AgentTurnCheckpointRepository(db: db)
        let thread = AgentThread(title: "revert-undo", provider: .codex, model: "fake-model")
        let runOne = AgentRunID()
        let runTwo = AgentRunID()
        let assistantOne = AgentMessage(threadId: thread.id, role: .assistant, content: "turn one")
        let assistantTwo = AgentMessage(threadId: thread.id, role: .assistant, content: "turn two")
        try threadRepo.upsert(thread)
        try runRepo.upsert(AgentRun(id: runOne, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        try runRepo.upsert(AgentRun(id: runTwo, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        try messageRepo.append(assistantOne)
        try messageRepo.append(assistantTwo)
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runOne, turnId: "turn-1", checkpointTurnCount: 1,
            checkpointRef: "local-diff:\(runOne.value.uuidString):turn-1", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: Data(targetBody.utf8).base64EncodedString())],
            assistantMessageId: assistantOne.id
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runTwo, turnId: "turn-2", checkpointTurnCount: 2,
            checkpointRef: "local-diff:\(runTwo.value.uuidString):turn-2", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0),
                    AgentTurnCheckpointFile(path: "later.txt", kind: "untracked", additions: 0, deletions: 0)],
            fileSnapshots: [
                AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: Data(forwardBody.utf8).base64EncodedString()),
                AgentTurnCheckpointFileSnapshot(path: "later.txt", kind: "untracked", contentsBase64: Data("later\n".utf8).base64EncodedString())
            ],
            assistantMessageId: assistantTwo.id
        ))
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo, checkpointRepo: checkpointRepo,
                                              providerAdapters: [.codex: StubRollbackAdapter(provider: .codex)])

        _ = try await coordinator.revertThreadToCheckpoint(threadId: thread.id, checkpointTurnCount: 1, cwd: repoDir)

        // Sanity: the revert destroyed forward state as before.
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/README.md", encoding: .utf8), targetBody)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir + "/later.txt"))
        XCTAssertEqual(try checkpointRepo.list(threadId: thread.id).map(\.checkpointTurnCount), [1])
        XCTAssertEqual(try messageRepo.list(threadId: thread.id).map(\.content), ["turn one"])

        try coordinator.undoLastCheckpointRevert(threadId: thread.id, cwd: repoDir)

        // Files restored to FORWARD bytes.
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/README.md", encoding: .utf8), forwardBody,
                       "undo must write back the exact pre-revert file bytes")
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/later.txt", encoding: .utf8), "later\n",
                       "undo must recreate a forward-only file the revert removed")
        // DB rows restored.
        XCTAssertEqual(try checkpointRepo.list(threadId: thread.id).map(\.checkpointTurnCount), [1, 2],
                       "undo must re-insert the newer checkpoint row")
        XCTAssertEqual(try messageRepo.list(threadId: thread.id).map(\.content).sorted(), ["turn one", "turn two"],
                       "undo must re-insert the deleted assistant message row")
    }

    func test_undoRemovesFileThatWasAbsentPreRevert() async throws {
        // WHY: if a file did not exist before the revert (the revert created it
        // from a target snapshot), undo must REMOVE it — not leave a stale file.
        let appSupport = NSTemporaryDirectory() + "rc2-cru-absent-db-" + UUID().uuidString
        let repoDir = try mkTmpRepo(prefix: "rc2-cru-absent-repo-")
        defer {
            try? FileManager.default.removeItem(atPath: appSupport)
            try? FileManager.default.removeItem(atPath: repoDir)
        }
        let targetBody = "created by revert\n"
        // newPath does NOT exist on disk pre-revert; the target snapshot creates it.
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir + "/new.txt"))

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: appSupport).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let checkpointRepo = AgentTurnCheckpointRepository(db: db)
        let thread = AgentThread(title: "absent", provider: .codex, model: "fake-model")
        let runOne = AgentRunID()
        try threadRepo.upsert(thread)
        try runRepo.upsert(AgentRun(id: runOne, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runOne, turnId: "turn-1", checkpointTurnCount: 1,
            checkpointRef: "local-diff:\(runOne.value.uuidString):turn-1", status: .ready,
            files: [AgentTurnCheckpointFile(path: "new.txt", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "new.txt", kind: "modified", contentsBase64: Data(targetBody.utf8).base64EncodedString())]
        ))
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo, checkpointRepo: checkpointRepo,
                                              providerAdapters: [.codex: StubRollbackAdapter(provider: .codex)])

        _ = try await coordinator.revertThreadToCheckpoint(threadId: thread.id, checkpointTurnCount: 1, cwd: repoDir)
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/new.txt", encoding: .utf8), targetBody,
                       "revert creates the file from the target snapshot")

        try coordinator.undoLastCheckpointRevert(threadId: thread.id, cwd: repoDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir + "/new.txt"),
                       "undo must remove a file that was absent before the revert")
    }

    func test_revertKeepsTrackedFileWhenHeadRestoreFails() async throws {
        // WHY: a failed `git checkout HEAD -- <path>` (here: another git process
        // holds index.lock) only says the restore failed, not that the file is
        // absent from HEAD. Deleting the file then loses uncommitted user work
        // while the revert reports success. The file must stay and the revert must fail.
        let appSupport = NSTemporaryDirectory() + "rc2-cru-lock-db-" + UUID().uuidString
        let repoDir = try mkTmpRepo(prefix: "rc2-cru-lock-repo-")
        defer {
            try? FileManager.default.removeItem(atPath: appSupport)
            try? FileManager.default.removeItem(atPath: repoDir)
        }
        let forwardBody = "hello\nturn two\n"
        try forwardBody.write(toFile: repoDir + "/README.md", atomically: true, encoding: .utf8)
        FileManager.default.createFile(atPath: repoDir + "/.git/index.lock", contents: nil)
        defer { try? FileManager.default.removeItem(atPath: repoDir + "/.git/index.lock") }

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: appSupport).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let checkpointRepo = AgentTurnCheckpointRepository(db: db)
        let thread = AgentThread(title: "revert-lock", provider: .codex, model: "fake-model")
        let runOne = AgentRunID()
        let runTwo = AgentRunID()
        try threadRepo.upsert(thread)
        try runRepo.upsert(AgentRun(id: runOne, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        try runRepo.upsert(AgentRun(id: runTwo, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runOne, turnId: "turn-1", checkpointTurnCount: 1,
            checkpointRef: "local-diff:\(runOne.value.uuidString):turn-1", status: .ready,
            files: [AgentTurnCheckpointFile(path: "b.txt", kind: "untracked", additions: 0, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "b.txt", kind: "untracked", contentsBase64: Data("b1\n".utf8).base64EncodedString())]
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runTwo, turnId: "turn-2", checkpointTurnCount: 2,
            checkpointRef: "local-diff:\(runTwo.value.uuidString):turn-2", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: Data(forwardBody.utf8).base64EncodedString())]
        ))
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo, checkpointRepo: checkpointRepo,
                                              providerAdapters: [.codex: StubRollbackAdapter(provider: .codex)])

        // WHY: the failure text reaches the checkpoint error toast and RPC clients, so
        // it must read in the user's language. The same lock failure is repeated
        // in every supported language; the repo stays unchanged between attempts.
        defer { AppLocalization.setting = AppLocalization.automatic }
        let key = "Could not restore from HEAD, file kept: %1$@"
        // One assertion over all languages: XCTest reports only the first failing
        // assertion per test here, which would hide the other languages.
        var mismatches: [String] = []
        for language in AppLanguage.allCases {
            AppLocalization.setting = language.rawValue
            var template = key
            if language != .en {
                template = AppLocalization.translatedKeys[language.rawValue]?[key] ?? ""
            }
            let expected = template.replacingOccurrences(of: "%1$@", with: "README.md")
            do {
                _ = try await coordinator.revertThreadToCheckpoint(threadId: thread.id, checkpointTurnCount: 1, cwd: repoDir)
                mismatches.append("\(language.rawValue): revert did not throw")
            } catch {
                let message = String(describing: error)
                if expected.isEmpty || !message.contains(expected) {
                    mismatches.append("\(language.rawValue): expected [\(expected)] in [\(message)]")
                }
            }
        }
        XCTAssertEqual(mismatches, [], "every supported language must show the translated restore failure")
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/README.md", encoding: .utf8), forwardBody,
                       "a failed HEAD restore must keep the uncommitted bytes, not delete the file")
        XCTAssertEqual(try checkpointRepo.list(threadId: thread.id).map(\.checkpointTurnCount), [1, 2],
                       "a failed revert must not drop the newer checkpoint rows")
    }

    func test_revertRefusesWhenCheckpointContentWasNotCaptured() async throws {
        // WHY: a binary file (or one over the snapshot byte budget) is stored at its
        // checkpoint without bytes. Reverting to that checkpoint must not delete or
        // reset it as if it had been absent there: the user's file would be lost
        // while the revert reports success. The revert must refuse before touching
        // any file or row.
        let appSupport = NSTemporaryDirectory() + "rc2-cru-uncaptured-db-" + UUID().uuidString
        let repoDir = try mkTmpRepo(prefix: "rc2-cru-uncaptured-repo-")
        defer {
            try? FileManager.default.removeItem(atPath: appSupport)
            try? FileManager.default.removeItem(atPath: repoDir)
        }
        let binaryBytes = Data([0x89, 0x50, 0x00, 0x47])
        let forwardBody = "hello\nturn two\n"
        try binaryBytes.write(to: URL(fileURLWithPath: repoDir + "/diagram.png"))
        try forwardBody.write(toFile: repoDir + "/README.md", atomically: true, encoding: .utf8)

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: appSupport).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let checkpointRepo = AgentTurnCheckpointRepository(db: db)
        let thread = AgentThread(title: "revert-uncaptured", provider: .codex, model: "fake-model")
        let runOne = AgentRunID()
        let runTwo = AgentRunID()
        try threadRepo.upsert(thread)
        try runRepo.upsert(AgentRun(id: runOne, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        try runRepo.upsert(AgentRun(id: runTwo, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runOne, turnId: "turn-1", checkpointTurnCount: 1,
            checkpointRef: "local-diff:\(runOne.value.uuidString):turn-1", status: .ready,
            files: [AgentTurnCheckpointFile(path: "diagram.png", kind: "untracked", additions: 0, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "diagram.png", kind: "untracked", contentsBase64: nil)]
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runTwo, turnId: "turn-2", checkpointTurnCount: 2,
            checkpointRef: "local-diff:\(runTwo.value.uuidString):turn-2", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: Data(forwardBody.utf8).base64EncodedString())]
        ))
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo, checkpointRepo: checkpointRepo,
                                              providerAdapters: [.codex: StubRollbackAdapter(provider: .codex)])

        do {
            _ = try await coordinator.revertThreadToCheckpoint(threadId: thread.id, checkpointTurnCount: 1, cwd: repoDir)
            XCTFail("a revert whose checkpoint content was not captured must throw, not report success")
        } catch {
            XCTAssertTrue(String(describing: error).contains("diagram.png"), "the error must name the path it refused to touch")
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: repoDir + "/diagram.png")), binaryBytes,
                       "an uncaptured file must be left exactly as it is on disk")
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/README.md", encoding: .utf8), forwardBody,
                       "a refused revert must not change any other file")
        XCTAssertEqual(try checkpointRepo.list(threadId: thread.id).map(\.checkpointTurnCount), [1, 2],
                       "a refused revert must not drop the newer checkpoint rows")
    }

    func test_undoOutsideWindowThrowsAndLeavesStateUnchanged() async throws {
        // WHY: after the window the revert is final. A late undo must refuse and
        // must NOT mutate files or DB rows.
        let appSupport = NSTemporaryDirectory() + "rc2-cru-window-db-" + UUID().uuidString
        let repoDir = try mkTmpRepo(prefix: "rc2-cru-window-repo-")
        defer {
            try? FileManager.default.removeItem(atPath: appSupport)
            try? FileManager.default.removeItem(atPath: repoDir)
        }
        let targetBody = "hello\ntarget\n"
        let forwardBody = "hello\nforward\n"
        try forwardBody.write(toFile: repoDir + "/README.md", atomically: true, encoding: .utf8)

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: appSupport).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let checkpointRepo = AgentTurnCheckpointRepository(db: db)
        let thread = AgentThread(title: "window", provider: .codex, model: "fake-model")
        let runOne = AgentRunID()
        try threadRepo.upsert(thread)
        try runRepo.upsert(AgentRun(id: runOne, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runOne, turnId: "turn-1", checkpointTurnCount: 1,
            checkpointRef: "local-diff:\(runOne.value.uuidString):turn-1", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: Data(targetBody.utf8).base64EncodedString())]
        ))
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo, checkpointRepo: checkpointRepo,
                                              providerAdapters: [.codex: StubRollbackAdapter(provider: .codex)])

        _ = try await coordinator.revertThreadToCheckpoint(threadId: thread.id, checkpointTurnCount: 1, cwd: repoDir)
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/README.md", encoding: .utf8), targetBody)

        // 11s past capture -> outside the 10s window.
        XCTAssertThrowsError(try coordinator.undoLastCheckpointRevert(
            threadId: thread.id, cwd: repoDir, now: Date().addingTimeInterval(11)))
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/README.md", encoding: .utf8), targetBody,
                       "a late undo must not touch the workspace")
        // WHY: the snapshot holds the bytes of every file the revert touched. Once the
        // window has lapsed it can never be used, so a refused undo must release it
        // rather than keep that memory for the life of the coordinator.
        XCTAssertNil(coordinator.checkpointRevertUndoForTesting,
                     "a lapsed undo must release the snapshot")
    }

    func test_expiryReleasesOnlyTheCaptureItWasScheduledFor() async throws {
        // WHY: every revert schedules its own expiry. An expiry from a superseded
        // capture that fires late must not release a newer revert's snapshot, or the
        // user loses the undo before that newer revert's window ends.
        let appSupport = NSTemporaryDirectory() + "rc2-cru-expiry-db-" + UUID().uuidString
        let repoDir = try mkTmpRepo(prefix: "rc2-cru-expiry-repo-")
        defer {
            try? FileManager.default.removeItem(atPath: appSupport)
            try? FileManager.default.removeItem(atPath: repoDir)
        }

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: appSupport).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let checkpointRepo = AgentTurnCheckpointRepository(db: db)
        let thread = AgentThread(title: "expiry", provider: .codex, model: "fake-model")
        let runOne = AgentRunID()
        try threadRepo.upsert(thread)
        try runRepo.upsert(AgentRun(id: runOne, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runOne, turnId: "turn-1", checkpointTurnCount: 1,
            checkpointRef: "local-diff:\(runOne.value.uuidString):turn-1", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: Data("hello\ntarget\n".utf8).base64EncodedString())]
        ))
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo, checkpointRepo: checkpointRepo,
                                              providerAdapters: [.codex: StubRollbackAdapter(provider: .codex)])

        _ = try await coordinator.revertThreadToCheckpoint(threadId: thread.id, checkpointTurnCount: 1, cwd: repoDir)
        let live = try XCTUnwrap(coordinator.checkpointRevertUndoForTesting)

        coordinator.dropCheckpointRevertUndo(ifID: UUID())
        XCTAssertNotNil(coordinator.checkpointRevertUndoForTesting,
                        "an expiry for a superseded capture must not release the live snapshot")

        coordinator.dropCheckpointRevertUndo(ifID: live.id)
        XCTAssertNil(coordinator.checkpointRevertUndoForTesting,
                     "the live capture's own expiry must release its snapshot")
    }

    func test_revertToMiddleKeepsEarlierEditsOnPathsLaterTurnsTouched() async throws {
        // WHY: each checkpoint stores only the files its own run touched. Reverting to
        // turn 2 must keep the turn-1 edits to README.md and notes.md that turn 3 touched
        // again; resetting them to HEAD or deleting them throws away work the user
        // kept before turn 2 while the revert reports success.
        let appSupport = NSTemporaryDirectory() + "rc2-cru-middle-db-" + UUID().uuidString
        let repoDir = try mkTmpRepo(prefix: "rc2-cru-middle-repo-")
        defer {
            try? FileManager.default.removeItem(atPath: appSupport)
            try? FileManager.default.removeItem(atPath: repoDir)
        }
        try "hello\nturn three\n".write(toFile: repoDir + "/README.md", atomically: true, encoding: .utf8)
        try "n3\n".write(toFile: repoDir + "/notes.md", atomically: true, encoding: .utf8)
        try "b2\n".write(toFile: repoDir + "/b.txt", atomically: true, encoding: .utf8)

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: appSupport).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let checkpointRepo = AgentTurnCheckpointRepository(db: db)
        let thread = AgentThread(title: "revert-middle", provider: .codex, model: "fake-model")
        let runs = [AgentRunID(), AgentRunID(), AgentRunID()]
        try threadRepo.upsert(thread)
        for run in runs {
            try runRepo.upsert(AgentRun(id: run, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        }
        func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[0], turnId: "turn-1", checkpointTurnCount: 1,
            checkpointRef: "local-diff:\(runs[0].value.uuidString):turn-1", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0),
                    AgentTurnCheckpointFile(path: "notes.md", kind: "untracked", additions: 1, deletions: 0)],
            fileSnapshots: [
                AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: b64("hello\nturn one\n")),
                AgentTurnCheckpointFileSnapshot(path: "notes.md", kind: "untracked", contentsBase64: b64("n1\n"))
            ]
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[1], turnId: "turn-2", checkpointTurnCount: 2,
            checkpointRef: "local-diff:\(runs[1].value.uuidString):turn-2", status: .ready,
            files: [AgentTurnCheckpointFile(path: "b.txt", kind: "untracked", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "b.txt", kind: "untracked", contentsBase64: b64("b2\n"))]
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[2], turnId: "turn-3", checkpointTurnCount: 3,
            checkpointRef: "local-diff:\(runs[2].value.uuidString):turn-3", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0),
                    AgentTurnCheckpointFile(path: "notes.md", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [
                AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: b64("hello\nturn three\n")),
                AgentTurnCheckpointFileSnapshot(path: "notes.md", kind: "modified", contentsBase64: b64("n3\n"))
            ]
        ))
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo, checkpointRepo: checkpointRepo,
                                              providerAdapters: [.codex: StubRollbackAdapter(provider: .codex)])

        _ = try await coordinator.revertThreadToCheckpoint(threadId: thread.id, checkpointTurnCount: 2, cwd: repoDir)

        XCTAssertEqual(try String(contentsOfFile: repoDir + "/README.md", encoding: .utf8), "hello\nturn one\n",
                       "turn-1 edit to README.md must survive a revert to turn 2")
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/notes.md", encoding: .utf8), "n1\n",
                       "turn-1 file notes.md must survive a revert to turn 2")
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/b.txt", encoding: .utf8), "b2\n")
    }

    func test_revertToMiddleRefusesWhenEarlierCopyOfNewerPathWasNotCaptured() async throws {
        // WHY: when the earlier turn's bytes for a later-touched path were skipped, the
        // revert cannot rebuild that path. Falling back to HEAD would reset the user's
        // file; the revert must refuse before touching anything.
        let appSupport = NSTemporaryDirectory() + "rc2-cru-middle-refuse-db-" + UUID().uuidString
        let repoDir = try mkTmpRepo(prefix: "rc2-cru-middle-refuse-repo-")
        defer {
            try? FileManager.default.removeItem(atPath: appSupport)
            try? FileManager.default.removeItem(atPath: repoDir)
        }
        try "hello\nturn three\n".write(toFile: repoDir + "/README.md", atomically: true, encoding: .utf8)
        try "n3\n".write(toFile: repoDir + "/notes.md", atomically: true, encoding: .utf8)
        try "b2\n".write(toFile: repoDir + "/b.txt", atomically: true, encoding: .utf8)

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: appSupport).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let checkpointRepo = AgentTurnCheckpointRepository(db: db)
        let thread = AgentThread(title: "revert-middle-refuse", provider: .codex, model: "fake-model")
        let runs = [AgentRunID(), AgentRunID(), AgentRunID()]
        try threadRepo.upsert(thread)
        for run in runs {
            try runRepo.upsert(AgentRun(id: run, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        }
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[0], turnId: "turn-1", checkpointTurnCount: 1,
            checkpointRef: "local-diff:\(runs[0].value.uuidString):turn-1", status: .ready,
            files: [AgentTurnCheckpointFile(path: "notes.md", kind: "untracked", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "notes.md", kind: "untracked", contentsBase64: nil)]
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[1], turnId: "turn-2", checkpointTurnCount: 2,
            checkpointRef: "local-diff:\(runs[1].value.uuidString):turn-2", status: .ready,
            files: [AgentTurnCheckpointFile(path: "b.txt", kind: "untracked", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "b.txt", kind: "untracked", contentsBase64: Data("b2\n".utf8).base64EncodedString())]
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[2], turnId: "turn-3", checkpointTurnCount: 3,
            checkpointRef: "local-diff:\(runs[2].value.uuidString):turn-3", status: .ready,
            files: [AgentTurnCheckpointFile(path: "notes.md", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "notes.md", kind: "modified", contentsBase64: Data("n3\n".utf8).base64EncodedString())]
        ))
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo, checkpointRepo: checkpointRepo,
                                              providerAdapters: [.codex: StubRollbackAdapter(provider: .codex)])

        do {
            _ = try await coordinator.revertThreadToCheckpoint(threadId: thread.id, checkpointTurnCount: 2, cwd: repoDir)
            XCTFail("a revert that cannot rebuild an uncaptured earlier file must throw")
        } catch {
            XCTAssertTrue(String(describing: error).contains("notes.md"), "the error must name the path it refused to touch")
        }
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/notes.md", encoding: .utf8), "n3\n",
                       "a refused revert must not delete or reset the file")
        XCTAssertEqual(try checkpointRepo.list(threadId: thread.id).map(\.checkpointTurnCount), [1, 2, 3],
                       "a refused revert must not drop the newer checkpoint rows")
    }

    func test_revertToMiddleKeepsPathDeletedByEarlierTurn() async throws {
        // WHY: turn 1 deleted README.md (tracked in HEAD); turn 3 recreated it. Reverting
        // to turn 2 must show the state at turn 2, where README.md was already deleted.
        // Restoring it from HEAD would bring back a file the user removed before turn 2.
        let appSupport = NSTemporaryDirectory() + "rc2-cru-middle-del-db-" + UUID().uuidString
        let repoDir = try mkTmpRepo(prefix: "rc2-cru-middle-del-repo-")
        defer {
            try? FileManager.default.removeItem(atPath: appSupport)
            try? FileManager.default.removeItem(atPath: repoDir)
        }
        try "hello\nturn three\n".write(toFile: repoDir + "/README.md", atomically: true, encoding: .utf8)
        try "b2\n".write(toFile: repoDir + "/b.txt", atomically: true, encoding: .utf8)

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: appSupport).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let checkpointRepo = AgentTurnCheckpointRepository(db: db)
        let thread = AgentThread(title: "revert-middle-deleted", provider: .codex, model: "fake-model")
        let runs = [AgentRunID(), AgentRunID(), AgentRunID()]
        try threadRepo.upsert(thread)
        for run in runs {
            try runRepo.upsert(AgentRun(id: run, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        }
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[0], turnId: "turn-1", checkpointTurnCount: 1,
            checkpointRef: "local-diff:\(runs[0].value.uuidString):turn-1", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "deleted", additions: 0, deletions: 1)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "deleted", contentsBase64: nil)]
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[1], turnId: "turn-2", checkpointTurnCount: 2,
            checkpointRef: "local-diff:\(runs[1].value.uuidString):turn-2", status: .ready,
            files: [AgentTurnCheckpointFile(path: "b.txt", kind: "untracked", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "b.txt", kind: "untracked", contentsBase64: Data("b2\n".utf8).base64EncodedString())]
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[2], turnId: "turn-3", checkpointTurnCount: 3,
            checkpointRef: "local-diff:\(runs[2].value.uuidString):turn-3", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: Data("hello\nturn three\n".utf8).base64EncodedString())]
        ))
        let adapter = StubRollbackAdapter(provider: .codex)
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo, checkpointRepo: checkpointRepo,
                                              providerAdapters: [.codex: adapter])

        _ = try await coordinator.revertThreadToCheckpoint(threadId: thread.id, checkpointTurnCount: 2, cwd: repoDir)

        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDir + "/README.md"),
                       "README.md was deleted before turn 2; reverting to turn 2 must not resurrect it from HEAD")
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/b.txt", encoding: .utf8), "b2\n")
    }

    func test_revertToMiddleRefusesMalformedEarlierSourceBeforeProviderRollback() async throws {
        // WHY: the earlier turn's bytes are written back during the revert. If they are
        // corrupt, the revert must fail before the provider conversation is rolled back
        // and before any file or row changes. Otherwise the provider and the workspace
        // end up in different states while the user gets an error.
        let appSupport = NSTemporaryDirectory() + "rc2-cru-middle-corrupt-db-" + UUID().uuidString
        let repoDir = try mkTmpRepo(prefix: "rc2-cru-middle-corrupt-repo-")
        defer {
            try? FileManager.default.removeItem(atPath: appSupport)
            try? FileManager.default.removeItem(atPath: repoDir)
        }
        try "hello\nturn three\n".write(toFile: repoDir + "/README.md", atomically: true, encoding: .utf8)
        try "b2\n".write(toFile: repoDir + "/b.txt", atomically: true, encoding: .utf8)

        let (_, db) = try Bootstrap(channel: .debug, appSupportOverride: appSupport).run()
        let threadRepo = AgentThreadRepository(db: db)
        let messageRepo = AgentMessageRepository(db: db)
        let runRepo = AgentRunRepository(db: db)
        let checkpointRepo = AgentTurnCheckpointRepository(db: db)
        let thread = AgentThread(title: "revert-middle-corrupt", provider: .codex, model: "fake-model")
        let runs = [AgentRunID(), AgentRunID(), AgentRunID()]
        try threadRepo.upsert(thread)
        for run in runs {
            try runRepo.upsert(AgentRun(id: run, threadId: thread.id, provider: .codex, model: "fake-model", status: .completed))
        }
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[0], turnId: "turn-1", checkpointTurnCount: 1,
            checkpointRef: "local-diff:\(runs[0].value.uuidString):turn-1", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: "!!!not-base64")]
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[1], turnId: "turn-2", checkpointTurnCount: 2,
            checkpointRef: "local-diff:\(runs[1].value.uuidString):turn-2", status: .ready,
            files: [AgentTurnCheckpointFile(path: "b.txt", kind: "untracked", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "b.txt", kind: "untracked", contentsBase64: Data("b1\n".utf8).base64EncodedString())]
        ))
        try checkpointRepo.upsert(AgentTurnCheckpointSummary(
            threadId: thread.id, runId: runs[2], turnId: "turn-3", checkpointTurnCount: 3,
            checkpointRef: "local-diff:\(runs[2].value.uuidString):turn-3", status: .ready,
            files: [AgentTurnCheckpointFile(path: "README.md", kind: "modified", additions: 1, deletions: 0)],
            fileSnapshots: [AgentTurnCheckpointFileSnapshot(path: "README.md", kind: "modified", contentsBase64: Data("hello\nturn three\n".utf8).base64EncodedString())]
        ))
        let adapter = StubRollbackAdapter(provider: .codex)
        let coordinator = AgentRunCoordinator(runRepo: runRepo, messageRepo: messageRepo,
                                              threadRepo: threadRepo, checkpointRepo: checkpointRepo,
                                              providerAdapters: [.codex: adapter])

        do {
            _ = try await coordinator.revertThreadToCheckpoint(threadId: thread.id, checkpointTurnCount: 2, cwd: repoDir)
            XCTFail("a revert with a corrupt earlier snapshot must throw")
        } catch {
            XCTAssertTrue(String(describing: error).contains("README.md"), "the error must name the corrupt path")
        }
        XCTAssertEqual(adapter.rollbackCalls, 0, "the provider must not roll back when the workspace cannot be restored")
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/README.md", encoding: .utf8), "hello\nturn three\n")
        XCTAssertEqual(try String(contentsOfFile: repoDir + "/b.txt", encoding: .utf8), "b2\n")
        XCTAssertEqual(try checkpointRepo.list(threadId: thread.id).map(\.checkpointTurnCount), [1, 2, 3])
    }

    // MARK: - Helpers

    private func makeCheckpoint(turnCount: Int, snapshotPaths: [String]) -> AgentTurnCheckpointSummary {
        AgentTurnCheckpointSummary(
            threadId: AgentThreadID(),
            runId: AgentRunID(),
            turnId: "turn-\(turnCount)",
            checkpointTurnCount: turnCount,
            checkpointRef: "ref-\(turnCount)",
            status: .ready,
            files: [],
            fileSnapshots: snapshotPaths.map {
                AgentTurnCheckpointFileSnapshot(path: $0, kind: "modified", contentsBase64: Data("x".utf8).base64EncodedString())
            }
        )
    }
}

/// Minimal adapter: only rollbackThread is exercised by the revert path; the
/// rest are inert stubs.
private final class StubRollbackAdapter: AgentProviderAdapter, @unchecked Sendable {
    let provider: AgentProvider
    init(provider: AgentProvider) { self.provider = provider }

    func listModels() async -> [AgentModelDescriptor] { [] }
    func startSession(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws -> AgentRunHandle {
        try await sendTurn(request, onEvent: onEvent)
    }
    func sendTurn(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws -> AgentRunHandle {
        AgentRunHandle(runId: request.runId, process: nil, cancel: {})
    }
    func interruptTurn(threadId: AgentThreadID) throws {}
    func respondToRequest(threadId: AgentThreadID, requestId: String, response: AgentProviderRequestResponse) async throws {}
    func respondToUserInput(threadId: AgentThreadID, requestId: String, text: String) throws {}
    func stopSession(threadId: AgentThreadID) throws {}
    func recoverSession(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) async throws {}
    func listSessions() -> [AgentProviderSessionSummary] { [] }
    func hasSession(threadId: AgentThreadID) -> Bool { true }
    func readThread(threadId: AgentThreadID) async throws -> [AssistantEvent] { [] }
    private(set) var rollbackCalls = 0
    func rollbackThread(threadId: AgentThreadID, toTurnId: String) async throws { rollbackCalls += 1 }
    func stopAll() {}
    func streamEvents(threadId: AgentThreadID, onEvent: @escaping @Sendable (AgentRunEvent) -> Void) throws {}
}
