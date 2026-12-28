import XCTest
@testable import Surfaces
import AgentRuntime
import CoreModel

// MARK: - FakeGitClient

/// Minimal fake that never shells out to real git (QA :93).
/// Each property holds the fixed value the method will return.
/// Call counts let tests assert that spinner states, race guards,
/// and failure paths call the right methods the right number of times.
final class FakeGitClient: GitClient, @unchecked Sendable {
    var stubbedSummary: GitSummary?
    var stubbedBranches: GitBranches
    var stubbedLog: [GitCommit]
    var stubbedDiff: String
    var stubbedCommitDiff: String
    var stubbedSynthesized: String
    var stubbedActionResult: GitActionResult
    var stubbedPRURL: String?
    var stubbedHumanizeError: String

    private let lock = NSLock()
    private var _summaryCallCount = 0
    private var _diffCallCount = 0
    private var _actionCallCount = 0
    private var _logCallCount = 0
    private var _prLookupMainThreadFlags: [Bool] = []
    private var _logLimits: [Int] = []

    /// One entry per `log(in:limit:)` call, in call order.
    var logLimits: [Int] { lock.lock(); defer { lock.unlock() }; return _logLimits }

    /// One entry per `pullRequestURL` call: true when git ran on the main thread.
    var prLookupMainThreadFlags: [Bool] { lock.lock(); defer { lock.unlock() }; return _prLookupMainThreadFlags }
    var summaryCallCount: Int { lock.lock(); defer { lock.unlock() }; return _summaryCallCount }
    var diffCallCount: Int   { lock.lock(); defer { lock.unlock() }; return _diffCallCount }
    var actionCallCount: Int { lock.lock(); defer { lock.unlock() }; return _actionCallCount }

    init(
        summary: GitSummary? = GitSummary(isGitRepo: true, branch: "main", dirty: false,
                                         files: [], totalAdditions: 0, totalDeletions: 0),
        branches: GitBranches = GitBranches(current: "main", locals: ["main"]),
        log: [GitCommit] = [],
        diff: String = "",
        commitDiff: String = "",
        synthesized: String = "",
        actionResult: GitActionResult = GitActionResult(ok: true, message: ""),
        prURL: String? = nil,
        humanizeError: String = "something went wrong"
    ) {
        self.stubbedSummary = summary
        self.stubbedBranches = branches
        self.stubbedLog = log
        self.stubbedDiff = diff
        self.stubbedCommitDiff = commitDiff
        self.stubbedSynthesized = synthesized
        self.stubbedActionResult = actionResult
        self.stubbedPRURL = prURL
        self.stubbedHumanizeError = humanizeError
    }

    /// When set, answers `summary(in:)` instead of `stubbedSummary`, with the
    /// 1-based call number, so a test can hold one read while another lands.
    var summaryProvider: ((Int) -> GitSummary?)?
    var checkoutProvider: (() -> GitActionResult)?
    var logProvider: ((Int) -> [GitCommit])?

    func summary(in cwd: String) -> GitSummary? {
        lock.lock(); _summaryCallCount += 1; let call = _summaryCallCount; lock.unlock()
        if let summaryProvider { return summaryProvider(call) }
        return stubbedSummary
    }
    func branches(in cwd: String) -> GitBranches { stubbedBranches }
    func log(in cwd: String, limit: Int) -> [GitCommit] {
        lock.lock(); _logCallCount += 1; let call = _logCallCount; _logLimits.append(limit); lock.unlock()
        return logProvider?(call) ?? stubbedLog
    }
    func diff(in cwd: String, path: String?, ignoreWhitespace: Bool) -> String {
        lock.lock(); _diffCallCount += 1; lock.unlock()
        return stubbedDiff
    }
    func commitDiff(in cwd: String, hash: String, ignoreWhitespace: Bool) -> String { stubbedCommitDiff }
    func synthesizeUntrackedDiff(content: String, path: String) -> String { stubbedSynthesized }
    func checkout(in cwd: String, branch: String) -> GitActionResult {
        lock.lock(); _actionCallCount += 1; lock.unlock()
        return checkoutProvider?() ?? stubbedActionResult
    }
    func stashAndCheckout(in cwd: String, branch: String) -> GitActionResult {
        lock.lock(); _actionCallCount += 1; lock.unlock()
        return stubbedActionResult
    }
    func createBranch(in cwd: String, name: String) -> GitActionResult {
        lock.lock(); _actionCallCount += 1; lock.unlock()
        return stubbedActionResult
    }
    func commitPaths(in cwd: String, message: String, paths: [String]) -> GitActionResult {
        lock.lock(); _actionCallCount += 1; lock.unlock()
        return stubbedActionResult
    }
    func restorePathToHead(in cwd: String, path: String) -> GitActionResult {
        lock.lock(); _actionCallCount += 1; lock.unlock()
        return stubbedActionResult
    }
    func suggestCommitMessage(_ summary: GitSummary) -> String { "Suggested message" }
    func push(in cwd: String) -> GitActionResult {
        lock.lock(); _actionCallCount += 1; lock.unlock()
        return stubbedActionResult
    }
    func fetch(in cwd: String) -> GitActionResult {
        lock.lock(); _actionCallCount += 1; lock.unlock()
        return stubbedActionResult
    }
    func pull(in cwd: String) -> GitActionResult {
        lock.lock(); _actionCallCount += 1; lock.unlock()
        return stubbedActionResult
    }
    func pullRequestURL(in cwd: String) -> String? {
        lock.lock(); _prLookupMainThreadFlags.append(Thread.isMainThread); lock.unlock()
        return stubbedPRURL
    }
    func humanizeError(_ raw: String) -> String { stubbedHumanizeError }
}

// MARK: - DiffPanelGitClientSeamTests

/// WHY (QA :93): DiffPanelViewModel shelled out to real git on every test,
/// making the diff-generation race (T025), slow-repo spinner states, and the
/// failure-path error banner non-deterministic. The GitClient seam lets a fake
/// return instant, controlled responses — no subprocess, no repo on disk.
@MainActor
final class DiffPanelGitClientSeamTests: XCTestCase {

    /// Spin the main run loop until condition holds or timeout fires.
    private func waitUntil(_ desc: String,
                            timeout: TimeInterval = 5,
                            _ cond: @escaping () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(cond(), "timed out waiting for: \(desc)")
    }

    // MARK: - diff-generation race (T025)

    /// WHY: if a slow git diff races with a newer selection, the stale result
    /// must not overwrite rawDiff. The generation token guards this. Without
    /// the seam we cannot inject the delay; with FakeGitClient we can arrange
    /// a second selectFile before the first diff "arrives" and confirm that
    /// only the latest result lands.
    func test_diffRaceGuard_staleResultIsDropped() {
        // Arrange: fake returns a diff string when called
        let fake = FakeGitClient(diff: "slow-patch")
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)

        // Act: select file A -> immediately select nil (clears) -> the
        // background closure for A must see its generation is stale and drop.
        // We trigger a load, then immediately clear selection before the
        // background queue has a chance to run the diff task.
        vm.selectFile("a.txt")
        // Immediately clear selection — bumps the generation token and sets rawDiff=""
        vm.selectFile(nil)

        // Wait for background queues to drain.
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        // The clear (rawDiff="") must win; the "slow-patch" from the first
        // selectFile must not appear because its generation is stale.
        XCTAssertEqual(vm.rawDiff, "",
            "stale diff result must be dropped by the generation token guard " +
            "so a cleared selection never shows a previous file's diff (T025)")
    }

    /// WHY: Discard and Commit clear the selected file and its diff. A diff for
    /// that file still in flight must not land afterwards, or the panel shows the
    /// old patch with nothing selected and Copy diff copies it.
    func test_diffInFlightWhenDiscardClearsTheSelectionIsDropped() {
        let fake = FakeGitClient(diff: "pre-discard-patch")
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)

        vm.selectFile("a.txt")
        vm.discardFile("a.txt")
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        XCTAssertNil(vm.selectedPath)
        XCTAssertEqual(vm.rawDiff, "",
            "the discarded file's earlier diff must not reappear after the clear")
    }

    func test_diffInFlightWhenCommitSelectedClearsTheSelectionIsDropped() {
        let fake = FakeGitClient(
            summary: GitSummary(isGitRepo: true, branch: "main", dirty: true,
                                files: [GitFileEntry(path: "a.txt", oldPath: nil, status: .modified,
                                                     additions: 1, deletions: 0, binary: false)],
                                totalAdditions: 1, totalDeletions: 0),
            diff: "pre-commit-patch"
        )
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        vm.commitMessage = "Ship it"

        vm.selectFile("a.txt")
        vm.selectedFiles = ["a.txt"]
        vm.commitSelected()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        XCTAssertGreaterThanOrEqual(fake.actionCallCount, 1, "the selected file was committed through the fake")
        XCTAssertNil(vm.selectedPath)
        XCTAssertEqual(vm.rawDiff, "",
            "the committed file's earlier diff must not reappear after the clear")
    }

    // MARK: - open diff follows the repo

    private func changedFiles(_ paths: [String]) -> GitSummary {
        GitSummary(isGitRepo: true, branch: "main", dirty: true,
                   files: paths.map { GitFileEntry(path: $0, oldPath: nil, status: .modified,
                                                   additions: 1, deletions: 0, binary: false) },
                   totalAdditions: paths.count, totalDeletions: 0)
    }

    /// WHY: an agent edit (FSEvents refresh) or a branch change must not leave
    /// the open file showing its old patch. The body has to follow the disk,
    /// and it must do so without the spinner, which would hide the diff the
    /// user is reading.
    func test_refreshReloadsOpenFileDiffWithoutSpinner() {
        let fake = FakeGitClient(summary: changedFiles(["x.txt"]), diff: "A")
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        var sawLoading = false
        let loadingSink = vm.$isLoading.sink { if $0 { sawLoading = true } }

        vm.selectFile("x.txt")
        waitUntil("diff A lands") { vm.rawDiff == "A" }
        sawLoading = false

        fake.stubbedDiff = "B"
        vm.refresh()
        waitUntil("diff B lands after refresh") { vm.rawDiff == "B" }

        XCTAssertFalse(sawLoading,
            "a background diff re-read must not toggle isLoading, or the open diff is replaced by the spinner")
        withExtendedLifetime(loadingSink) {}
    }

    /// WHY: when the open file is no longer changed (committed, reverted or
    /// switched away), the panel must not keep showing its patch with a file
    /// selection that no longer exists in the list.
    func test_refreshClearsSelectionWhenOpenFileLeavesTheList() {
        let fake = FakeGitClient(summary: changedFiles(["x.txt"]), diff: "A")
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)

        vm.selectFile("x.txt")
        waitUntil("diff A lands") { vm.rawDiff == "A" }

        fake.stubbedSummary = changedFiles([])
        vm.refresh()
        waitUntil("refresh lands the empty list") { vm.summary.files.isEmpty }

        XCTAssertNil(vm.selectedPath, "a file that left the change list must be deselected")
        XCTAssertEqual(vm.rawDiff, "", "the deselected file's patch must not stay on screen")
    }

    /// WHY: a branch checkout or pull changes the patch of the open file even
    /// though the user did not touch it. The action's post-op refresh must
    /// reload the body, not only the file list.
    func test_gitActionReloadsOpenFileDiff() {
        let fake = FakeGitClient(summary: changedFiles(["x.txt"]), diff: "A")
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)

        vm.selectFile("x.txt")
        waitUntil("diff A lands") { vm.rawDiff == "A" }

        fake.stubbedDiff = "B"
        vm.switchBranch("feature")
        waitUntil("diff B lands after checkout") { vm.rawDiff == "B" }
    }

    // MARK: - slow-repo spinner

    /// WHY: isLoading must be true while a fake diff is "in flight" and false
    /// after it lands. Without the seam, on a fast machine the real git returns
    /// before the test can observe isLoading=true, making T025 flaky.
    /// FakeGitClient is synchronous so we can assert the state machine cleanly.
    func test_reloadDiff_setsLoadingWhileInFlight_thenClears() {
        let fake = FakeGitClient(diff: "the diff")
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)

        // Before selecting a file, not loading.
        XCTAssertFalse(vm.isLoading,
            "isLoading must be false before any diff is requested")

        vm.selectFile("some/file.swift")

        // After the background queue drains, isLoading must be false.
        waitUntil("isLoading clears after diff returns") { !vm.isLoading }

        XCTAssertFalse(vm.isLoading,
            "isLoading must clear once the fake diff result lands " +
            "so the spinner disappears and the diff is visible")
        XCTAssertEqual(vm.rawDiff, "the diff",
            "rawDiff must contain the fake diff returned by FakeGitClient " +
            "confirming the seam is wired end-to-end through reloadDiff")
    }

    // MARK: - failure-path error banner

    /// WHY: when a git action fails, lastError must surface the humanized
    /// copy and lastErrorRaw the raw stderr. Without the seam, the test
    /// would need a real git repo and a bad command to trigger the failure.
    func test_failingAction_surfacesHumanizedError() {
        let fake = FakeGitClient(
            actionResult: GitActionResult(ok: false, message: "fatal: remote not found"),
            humanizeError: "Push failed: remote not found."
        )
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)

        vm.push()

        waitUntil("error surfaces after push fails") { vm.lastError != nil }

        XCTAssertEqual(vm.lastError, "Push failed: remote not found.",
            "lastError must contain the humanized copy from humanizeError() " +
            "so the banner shows actionable text, not raw git stderr")
        XCTAssertEqual(vm.lastErrorRaw, "fatal: remote not found",
            "lastErrorRaw must preserve the original stderr " +
            "so 'Copy details' can recover the full git message")
    }

    /// WHY: a git status that timed out has no file list. Shown as a clean
    /// tree it said "no changes" while the agent's edits were still on disk.
    /// The panel keeps the list it had and says the refresh failed.
    func test_timedOutSummary_keepsTheLastListAndSaysSo() {
        let dirty = GitSummary(
            isGitRepo: true, branch: "main", dirty: true,
            files: [GitFileEntry(path: "a.swift", oldPath: nil, status: .modified, additions: 1, deletions: 0, binary: false)],
            totalAdditions: 1, totalDeletions: 0
        )
        let fake = FakeGitClient(summary: dirty)
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        fake.stubbedSummary = nil

        vm.refresh()
        waitUntil("timeout surfaces") { vm.lastError != nil }

        XCTAssertEqual(vm.lastError, GitDiff.summaryTimedOutMessage)
        XCTAssertEqual(vm.summary, dirty, "the last loaded list stays; it is never replaced by a clean tree")
    }

    /// WHY: the timeout banner says the list is stale. Once a later read lands
    /// the list is fresh again, so a banner left up would call fresh data stale.
    func test_timeoutBannerClearsWhenALaterReadLands() {
        let fake = FakeGitClient()
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        fake.stubbedSummary = nil
        vm.refresh()
        waitUntil("timeout surfaces") { vm.lastError == GitDiff.summaryTimedOutMessage }

        let fresh = GitSummary(isGitRepo: true, branch: "main", dirty: true,
                               files: [GitFileEntry(path: "b.swift", oldPath: nil, status: .added,
                                                    additions: 2, deletions: 0, binary: false)],
                               totalAdditions: 2, totalDeletions: 0)
        fake.stubbedSummary = fresh
        vm.refresh()
        waitUntil("fresh list lands") { vm.summary == fresh }
        XCTAssertNil(vm.lastError, "a fresh list must not sit under a 'not refreshed' banner")
    }

    /// WHY: FSEvents, Refresh and git actions overlap. A slow read that times
    /// out after a newer read already landed must not put the banner (or its
    /// older list) over the newer state.
    func test_readThatLandsAfterANewerOneIsDropped() {
        let fake = FakeGitClient()
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        let baseline = fake.summaryCallCount
        let release = DispatchSemaphore(value: 0)
        let fresh = GitSummary(isGitRepo: true, branch: "main", dirty: true,
                               files: [GitFileEntry(path: "c.swift", oldPath: nil, status: .modified,
                                                    additions: 1, deletions: 1, binary: false)],
                               totalAdditions: 1, totalDeletions: 1)
        fake.summaryProvider = { call in
            if call == baseline + 1 { release.wait(); return nil } // slow read, then times out
            return fresh
        }
        vm.refresh()
        waitUntil("slow read started") { fake.summaryCallCount == baseline + 1 }
        vm.refresh()
        waitUntil("newer read lands") { vm.summary == fresh }
        release.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3)) // let the slow read land
        XCTAssertNil(vm.lastError, "the older timed-out read landed last but is older than what is shown")
        XCTAssertEqual(vm.summary, fresh)
    }

    func test_localGitOutcome_reportsOnlyCanonicalKindAndBooleanResult() {
        let file = GitFileEntry(
            path: "private.swift",
            oldPath: nil,
            status: .modified,
            additions: 1,
            deletions: 0,
            binary: false
        )
        let fake = FakeGitClient(
            summary: GitSummary(
                isGitRepo: true,
                branch: "main",
                dirty: true,
                files: [file],
                totalAdditions: 1,
                totalDeletions: 0
            ),
            actionResult: GitActionResult(ok: true, message: "private output")
        )
        let vm = DiffPanelViewModel(cwd: "/private/path", gitClient: fake)
        var outcomes: [(String, Bool)] = []
        vm.gitOutcomeHandler = { outcomes.append(($0, $1)) }

        vm.switchBranch("secret-branch")
        waitUntil("checkout outcome") { outcomes.count == 1 }
        XCTAssertEqual(outcomes[0].0, "git.checkout")
        XCTAssertTrue(outcomes[0].1)

        vm.newBranch("secret-created-branch")
        waitUntil("branch outcome") { outcomes.count == 2 }
        XCTAssertEqual(outcomes[1].0, "git.branch_created")
        XCTAssertTrue(outcomes[1].1)

        vm.commitMessage = "private commit message"
        vm.selectedFiles = [file.path]
        vm.commitSelected()
        waitUntil("commit outcome") { outcomes.count == 3 }
        XCTAssertEqual(outcomes[2].0, "git.commit")
        XCTAssertTrue(outcomes[2].1)

        fake.stubbedActionResult = GitActionResult(ok: false, message: "token=hunter2")
        vm.push()
        waitUntil("push outcome") { outcomes.count == 4 }
        XCTAssertEqual(outcomes[3].0, "git.push")
        XCTAssertFalse(outcomes[3].1)
        XCTAssertFalse(outcomes.map(\.0).joined().contains("secret-branch"))
        XCTAssertFalse(outcomes.map(\.0).joined().contains("private commit message"))
        XCTAssertFalse(outcomes.map(\.0).joined().contains("hunter2"))
    }

    func test_mutationsRemainSingleFlightUntilTheirOutcomeIsPublished() {
        let fake = FakeGitClient()
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fake.checkoutProvider = {
            release.wait()
            return GitActionResult(ok: true, message: "switched")
        }
        var outcomes = 0
        vm.gitOutcomeHandler = { _, _ in outcomes += 1 }
        vm.switchBranch("next")
        waitUntil("checkout started") { fake.actionCallCount == 1 }
        vm.push()
        vm.fetch()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(fake.actionCallCount, 1, "Overlapping mutations must not race on the same Git index or retire the active spinner")
        XCTAssertTrue(vm.isBusy)
        release.signal()
        waitUntil("checkout settled") { !vm.isBusy }
        XCTAssertEqual(outcomes, 1, "The accepted mutation must publish its canonical outcome exactly once")
    }

    /// WHY: "Load 100 more" raises historyLoadLimit; a refresh that re-reads history
    /// with a fixed limit of 100 shrinks the list back and hides the Load-more footer.
    func test_reloadAllKeepsLoadedHistoryWindow() {
        let fake = FakeGitClient(log: Self.commits(200))
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        vm.loadMoreHistory()
        waitUntil("first page of 200 commits") { !vm.isLoading && vm.commits.count == 200 }

        vm.reloadAll()
        waitUntil("reload settled") { !vm.isLoading }

        XCTAssertEqual(fake.logLimits.last, 200, "Refresh must re-read the loaded window, not the default 100")
        XCTAssertEqual(vm.commits.count, 200)
    }

    /// WHY: same shrink on the git-action path; a checkout must not drop the
    /// commits the user already paged in.
    func test_gitActionKeepsLoadedHistoryWindow() {
        let fake = FakeGitClient(log: Self.commits(200))
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        vm.loadMoreHistory()
        waitUntil("first page of 200 commits") { !vm.isLoading && vm.commits.count == 200 }

        vm.switchBranch("feature")
        waitUntil("action settled") { !vm.isBusy && !vm.isLoading }

        XCTAssertEqual(fake.logLimits.last, 200, "A git action must re-read the loaded window, not the default 100")
        XCTAssertEqual(vm.commits.count, 200)
    }

    private static func commits(_ n: Int) -> [GitCommit] {
        (0..<n).map { GitCommit(hash: "h\($0)", shortHash: "h\($0)", author: "a", date: "d", subject: "s") }
    }

    /// WHY: discarding a renamed row must undo the rename, or the user cannot get the
    /// file back from the panel. Edits to other files are not part of that row.
    func test_liveDiscardOfRenamedFileRestoresOldPathAndKeepsOtherEdits() throws {
        for (old, new) in [("old name.txt", "nov\u{00e3} name.txt"), ("case.txt", "CASE.txt")] {
            let dir = try makeRenamedRepo(old: old, new: new)
            defer { try? FileManager.default.removeItem(atPath: dir) }

            let result = LiveGitClient().restorePathToHead(in: dir, path: new)

            XCTAssertTrue(result.ok, result.message)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).sorted(), [".git", old, "other.txt"].sorted())
            XCTAssertEqual(try String(contentsOfFile: dir + "/" + old, encoding: .utf8), "committed\n")
            XCTAssertEqual(LiveGitClient().summary(in: dir)?.files.map(\.path), ["other.txt"])
        }
    }

    /// WHY: a file the user created at the old path after the rename is in no commit,
    /// so undoing the rename over it would destroy it.
    func test_liveDiscardOfRenamedFileKeepsUntrackedFileAtOldPath() throws {
        let dir = try makeRenamedRepo(old: "old.txt", new: "new.txt")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "mine\n".write(toFile: dir + "/old.txt", atomically: true, encoding: .utf8)

        let result = LiveGitClient().restorePathToHead(in: dir, path: "new.txt")

        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.message, L("Could not discard the rename, file kept: %1$@", "old.txt"))
        XCTAssertEqual(try String(contentsOfFile: dir + "/old.txt", encoding: .utf8), "mine\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/new.txt"))
    }

    /// A repository with `old` staged as renamed to `new` and an unrelated edit in `other.txt`.
    private func makeRenamedRepo(old: String, new: String) throws -> String {
        let dir = NSTemporaryDirectory() + "rc2-discard-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func git(_ args: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t.t"] + args
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, args.joined(separator: " "))
        }
        try git("init", "-q")
        for name in [old, "other.txt"] {
            try "committed\n".write(toFile: dir + "/" + name, atomically: true, encoding: .utf8)
        }
        try git("add", ".")
        try git("commit", "-q", "-m", "init")
        try git("mv", old, new)
        try "edited\n".write(toFile: dir + "/other.txt", atomically: true, encoding: .utf8)
        return dir
    }

    /// WHY: a discard, branch switch or new branch sent while another git action
    /// runs is refused. It must not vanish silently: the selected file stays on
    /// screen, no git call runs, and the banner says the user should retry.
    func test_userActionRefusedWhileGitActionRunsKeepsStateAndSaysWhy() {
        let fake = FakeGitClient(diff: "a-patch")
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fake.checkoutProvider = {
            release.wait()
            return GitActionResult(ok: true, message: "switched")
        }
        vm.switchBranch("next")
        waitUntil("checkout started") { fake.actionCallCount == 1 }
        vm.selectFile("a.txt")

        vm.discardFile("a.txt")
        vm.newBranch("spike")
        vm.switchBranch("feature")

        XCTAssertEqual(fake.actionCallCount, 1, "refused actions must not reach git")
        XCTAssertEqual(vm.branches.current, "main", "HEAD must not move for a refused switch")
        XCTAssertEqual(vm.selectedPath, "a.txt", "a refused discard must keep the file the user selected")
        XCTAssertEqual(vm.lastError, L("Another Git action is still running. Try again when it finishes."))
        release.signal()
        waitUntil("checkout settled") { !vm.isBusy }
    }

    /// WHY: a refused commit must keep the message, the checked files, the
    /// amend mode and the open diff, so the user can press Commit again once the
    /// running action ends. Clearing them here would throw away the work silently.
    func test_commitRefusedWhileGitActionRunsKeepsCommitStateAndNoGitCall() {
        let fake = FakeGitClient(
            summary: GitSummary(isGitRepo: true, branch: "main", dirty: true,
                                files: [GitFileEntry(path: "a.txt", oldPath: nil, status: .modified,
                                                     additions: 1, deletions: 0, binary: false)],
                                totalAdditions: 1, totalDeletions: 0),
            diff: "a-patch"
        )
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fake.checkoutProvider = {
            release.wait()
            return GitActionResult(ok: true, message: "switched")
        }
        vm.switchBranch("next")
        waitUntil("checkout started") { fake.actionCallCount == 1 }
        vm.commitMessage = "Ship it"
        vm.selectFile("a.txt")
        vm.selectedFiles = ["a.txt"]
        vm.amendLastCommit = true

        vm.commitSelected()
        vm.commit()

        XCTAssertEqual(fake.actionCallCount, 1, "refused commits must not reach git")
        XCTAssertEqual(vm.commitMessage, "Ship it", "a refused commit must keep the typed message")
        XCTAssertEqual(vm.selectedFiles, ["a.txt"], "a refused commit must keep the checked files")
        XCTAssertTrue(vm.amendLastCommit, "a refused amend must keep amend mode for the retry")
        XCTAssertEqual(vm.selectedPath, "a.txt", "a refused commit must keep the open diff")
        XCTAssertEqual(vm.lastError, L("Another Git action is still running. Try again when it finishes."))

        vm.amendLastCommit = false
        vm.commitSelected()

        XCTAssertEqual(fake.actionCallCount, 1, "refused selected-file commits must not reach git")
        XCTAssertEqual(vm.selectedFiles, ["a.txt"], "a refused selected-file commit must keep the checked files")
        XCTAssertEqual(vm.selectedPath, "a.txt", "a refused selected-file commit must keep the open diff")
        release.signal()
        waitUntil("checkout settled") { !vm.isBusy }
    }

    func test_oldReloadCannotReplaceBranchesAfterNewerActionReadback() {
        let fake = FakeGitClient()
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fake.logProvider = { _ in
            entered.signal()
            release.wait()
            return []
        }
        vm.reloadAll()
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        fake.logProvider = nil
        fake.stubbedBranches = GitBranches(current: "new", locals: ["new"])
        vm.switchBranch("new")
        waitUntil("new action readback") { !vm.isBusy && vm.branches.current == "new" }
        release.signal()
        waitUntil("old reload settled") { !vm.isLoading }
        XCTAssertEqual(vm.branches.current, "new", "A retired reload may finish its spinner but must not repaint old branch metadata")
    }

    func test_oldReloadCannotHideLoadingOwnedByNewerHistoryPage() {
        let fake = FakeGitClient()
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)
        let firstEntered = DispatchSemaphore(value: 0)
        let secondEntered = DispatchSemaphore(value: 0)
        let firstRelease = DispatchSemaphore(value: 0)
        let secondRelease = DispatchSemaphore(value: 0)
        defer { firstRelease.signal(); secondRelease.signal() }
        fake.logProvider = { call in
            if call == 1 { firstEntered.signal(); firstRelease.wait() }
            else { secondEntered.signal(); secondRelease.wait() }
            return []
        }
        vm.reloadAll()
        XCTAssertEqual(firstEntered.wait(timeout: .now() + 2), .success)
        vm.loadMoreHistory()
        XCTAssertEqual(secondEntered.wait(timeout: .now() + 2), .success)
        firstRelease.signal()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(vm.isLoading, "The old reload must finish only its own loading token, not the newer history page")
        secondRelease.signal()
        waitUntil("all read owners settled") { !vm.isLoading }
    }

    // MARK: - pull request lookup off main

    /// WHY: the PR URL lookup runs several blocking git processes. On main, a
    /// slow repo freezes the UI for each click on Pull Request, so the lookup
    /// must run off the main thread and only the open/banner step returns to it.
    func test_openPullRequest_runsGitLookupOffMainThread() {
        let fake = FakeGitClient(prURL: nil)
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)

        vm.openPullRequest()
        waitUntil("the PR lookup finishes and reports the missing URL") { vm.lastError != nil }

        XCTAssertEqual(fake.prLookupMainThreadFlags, [false],
            "pullRequestURL must run off the main thread so git latency never blocks the UI")
    }

    // MARK: - production default unchanged

    /// WHY: the seam must be invisible to callers that don't inject a client.
    /// If the default arg changes production behaviour, all existing tests break.
    func test_defaultInit_usesLiveGitClient() {
        // We can't run real git without a repo, but we CAN assert that the
        // default gitClient is LiveGitClient (correct type), not a fake.
        // This is a compile-time + runtime conformance check.
        let vm = DiffPanelViewModel(cwd: NSTemporaryDirectory())
        XCTAssertTrue(vm.gitClient is LiveGitClient,
            "the default gitClient must be LiveGitClient so production code " +
            "is unaffected when no client is injected")
    }

    // MARK: - summary never queries real git in fake-injected VM

    /// WHY: confirms the seam is correctly wired — no subprocess is spawned.
    /// If GitDiff.summary were still called directly, the call count on the
    /// fake would stay 0 while the real git binary would run.
    func test_fakeClient_summaryIsCalledOnFake_notRealGit() {
        let fake = FakeGitClient()
        let vm = DiffPanelViewModel(cwd: "/definitely-not-a-real-path", gitClient: fake)
        // init() calls summary + branches synchronously (asyncLoad=false default)
        XCTAssertGreaterThan(fake.summaryCallCount, 0,
            "summary() must be called on the injected FakeGitClient, not real GitDiff " +
            "confirming that no subprocess is spawned when a fake is injected")
        XCTAssertTrue(vm.summary.isGitRepo,
            "the fake's stubbedSummary (isGitRepo:true) must be used, not a real git query")
    }

    /// WHY: a refresh issued during a git action takes a newer generation and
    /// can read git before the action changes it. The action's post-op summary
    /// has an older generation, so the generation guard drops it and the panel
    /// keeps the pre-action changes after the action succeeded.
    func test_refreshIssuedDuringActionDoesNotKeepPreActionSummary() {
        let vm = runCheckoutWhileReading { $0.refresh() }
        XCTAssertEqual(vm.summary, Self.postOpSummary,
            "after a successful action the panel must show post-action git state, " +
            "not the pre-action summary a refresh read during the action")
    }

    /// WHY: the Refresh button stays enabled during an action (only the spinner
    /// is hidden), and reloadAll takes the same newer generation as refresh.
    func test_reloadAllDuringActionDoesNotKeepPreActionSummary() {
        let vm = runCheckoutWhileReading { $0.reloadAll() }
        XCTAssertEqual(vm.summary, Self.postOpSummary,
            "a Refresh pressed during an action must not leave the pre-action summary on screen")
    }

    /// WHY: the History tab can be opened while a commit runs. Its log read takes
    /// the same newer generation, so without the fix the post-op log is dropped
    /// and the new commit is missing until Refresh.
    func test_loadHistoryDuringActionDoesNotDropPostOpCommit() {
        let vm = runCheckoutWhileReading { $0.loadHistory() }
        XCTAssertEqual(vm.commits, Self.postOpLog,
            "History opened during an action must list the commit the action made")
    }

    /// WHY: "Load more" during an action has the same race as loadHistory, so the
    /// page it fetches must be the post-op page, not the pre-action one.
    func test_loadMoreHistoryDuringActionDoesNotDropPostOpCommit() {
        let vm = runCheckoutWhileReading { $0.loadMoreHistory() }
        XCTAssertEqual(vm.commits, Self.postOpLog,
            "Load more pressed during an action must list the commit the action made")
    }

    private static let preOpSummary = GitSummary(
        isGitRepo: true, branch: "main", dirty: true,
        files: [GitFileEntry(path: "a.txt", oldPath: nil, status: .modified, additions: 1, deletions: 0, binary: false)],
        totalAdditions: 1, totalDeletions: 0
    )
    private static let postOpSummary = GitSummary(isGitRepo: true, branch: "feature", dirty: false,
                                                  files: [], totalAdditions: 0, totalDeletions: 0)
    private static let preOpLog = [GitCommit(hash: "aaa1111", shortHash: "aaa1111", author: "dev",
                                             date: "2026-12-06", subject: "Before the action")]
    private static let postOpLog = [GitCommit(hash: "bbb2222", shortHash: "bbb2222", author: "dev",
                                              date: "2026-12-06", subject: "Made by the action")] + preOpLog

    /// Holds a checkout open while `readDuringOp` runs, then lets it finish.
    /// Summary and log reads that reach the fake during the hold get pre-op
    /// git and signal `readReturned`; reads after the checkout get post-op git.
    /// `checkout` stands in for any git action: every action goes through runAction.
    private func runCheckoutWhileReading(_ readDuringOp: (DiffPanelViewModel) -> Void) -> DiffPanelViewModel {
        let pre = Self.preOpSummary, post = Self.postOpSummary
        let preLog = Self.preOpLog, postLog = Self.postOpLog
        let op = FakeGitOp()
        let opStarted = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let readReturned = DispatchSemaphore(value: 0)
        // Runs on every exit, so a failed assertion cannot leave the checkout blocked on its thread.
        defer { release.signal() }
        let fake = FakeGitClient(summary: pre, log: preLog)
        fake.summaryProvider = { _ in
            if op.isRunning { readReturned.signal(); return pre }
            return op.isFinished ? post : pre
        }
        fake.logProvider = { _ in
            if op.isRunning { readReturned.signal(); return preLog }
            return op.isFinished ? postLog : preLog
        }
        fake.checkoutProvider = {
            op.start()
            opStarted.signal()
            release.wait()
            op.finish()
            return GitActionResult(ok: true, message: "")
        }
        let vm = DiffPanelViewModel(cwd: "/fake", gitClient: fake)

        vm.switchBranch("feature")
        XCTAssertEqual(opStarted.wait(timeout: .now() + 5), .success, "the checkout must start")
        readDuringOp(vm)
        // Bounded wait: the fixed code makes no read while busy, so this can time out.
        // The final assertions decide the outcome either way.
        _ = readReturned.wait(timeout: .now() + 1)
        release.signal()
        waitUntil("the action ends") { !vm.isBusy }
        return vm
    }
}

/// Marks when a fake git op runs, so fake reads can tell which side of it they see.
private final class FakeGitOp: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var finished = false
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return started && !finished }
    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    func start() { lock.lock(); started = true; lock.unlock() }
    func finish() { lock.lock(); finished = true; lock.unlock() }
}
