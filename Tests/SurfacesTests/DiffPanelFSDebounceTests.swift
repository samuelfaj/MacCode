import XCTest
@testable import Surfaces

/// WHY: an FSEvents batch that landed inside the 2 s debounce window was
/// dropped with no retry, so the changed-file list kept the state from before
/// the last write of a burst (save, formatter pass, agent multi-edit) until the
/// user pressed Refresh or wrote again. The window must still rate-limit
/// refreshes, but a batch inside it must refresh once when the window ends.
@MainActor
final class DiffPanelFSDebounceTests: XCTestCase {
    private var cwd = ""

    override func setUpWithError() throws {
        cwd = NSTemporaryDirectory() + "rc2-diff-debounce-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: cwd)
    }

    func test_eventInsideWindowIsNotDroppedAndRefreshesOnceWhenWindowEnds() {
        let git = FakeGitClient()
        let vm = DiffPanelViewModel(cwd: cwd, gitClient: git)
        defer { vm.stopFSWatcher() }
        var now = Date(timeIntervalSince1970: 1_000)
        vm.fsClock = { now }
        let before = git.summaryCallCount
        vm.didBecomeVisible()
        waitUntil("visible refresh lands") { git.summaryCallCount == before + 1 }
        spin(0.1)
        let base = git.summaryCallCount

        vm.handleFSEvent() // A: outside any window, refreshes now
        waitUntil("A refreshes") { git.summaryCallCount == base + 1 }

        now = now.addingTimeInterval(0.5)
        vm.handleFSEvent() // B: inside the 2 s window, must not be lost
        spin(0.2)
        XCTAssertEqual(git.summaryCallCount, base + 1, "B waits for the window; it does not refresh early")

        waitUntil("B refreshes once the window ends", timeout: 4) { git.summaryCallCount == base + 2 }
        spin(2.2) // one more full window with no events
        XCTAssertEqual(git.summaryCallCount, base + 2, "B causes exactly one trailing refresh, not a repeat")
    }

    func test_severalEventsInOneWindowCoalesceIntoOneTrailingRefresh() {
        let git = FakeGitClient()
        let vm = DiffPanelViewModel(cwd: cwd, gitClient: git)
        defer { vm.stopFSWatcher() }
        var now = Date(timeIntervalSince1970: 1_000)
        vm.fsClock = { now }
        let before = git.summaryCallCount
        vm.didBecomeVisible()
        waitUntil("visible refresh lands") { git.summaryCallCount == before + 1 }
        spin(0.1)
        let base = git.summaryCallCount

        vm.handleFSEvent() // A opens the window
        waitUntil("A refreshes") { git.summaryCallCount == base + 1 }

        for offset in [0.2, 0.6, 1.0, 1.8] { // all inside the same 2 s window
            now = Date(timeIntervalSince1970: 1_000 + offset)
            vm.handleFSEvent()
        }
        spin(0.2)
        XCTAssertEqual(git.summaryCallCount, base + 1, "events inside the window do not refresh early")

        waitUntil("one trailing refresh", timeout: 4) { git.summaryCallCount == base + 2 }
        spin(2.2)
        XCTAssertEqual(git.summaryCallCount, base + 2, "four events in one window produce one trailing refresh")
    }

    /// WHY: a panel hidden with a trailing refresh pending must not run it after
    /// it is shown again inside the same window. The stream is back up by then,
    /// so a leftover refresh would repeat a git summary the show already ran.
    func test_hidingThePanelCancelsThePendingTrailingRefresh() {
        let git = FakeGitClient()
        let vm = DiffPanelViewModel(cwd: cwd, gitClient: git)
        defer { vm.stopFSWatcher() }
        var now = Date(timeIntervalSince1970: 1_000)
        vm.fsClock = { now }
        let before = git.summaryCallCount
        vm.didBecomeVisible()
        waitUntil("visible refresh lands") { git.summaryCallCount == before + 1 }
        spin(0.1)
        let base = git.summaryCallCount

        vm.handleFSEvent() // A opens the window
        waitUntil("A refreshes") { git.summaryCallCount == base + 1 }
        now = now.addingTimeInterval(0.5)
        vm.handleFSEvent() // B arms a trailing refresh for the window end
        vm.stopFSWatcher() // what DiffPanelSurface.didBecomeHidden calls
        vm.didBecomeVisible() // shown again inside the same window
        waitUntil("show refreshes") { git.summaryCallCount == base + 2 }
        spin(2.2) // past the original window end

        XCTAssertEqual(git.summaryCallCount, base + 2, "a panel hidden with a refresh pending must not run it after being shown again")
        XCTAssertTrue(vm.isWatchingFileSystem)
    }

    private func waitUntil(_ desc: String, timeout: TimeInterval = 5, _ cond: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(cond(), "timed out waiting for: \(desc)")
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
