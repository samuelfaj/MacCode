import XCTest
@testable import AppShell

private struct PMSetRequest: Equatable {
    let disabled: Bool
    let watchProcessID: Int32?
    let stopFile: URL?
    let sessionDirectory: URL?
}

/// Fake privileged helper and root-domain state. Stop-file creation clears
/// SleepDisabled at once unless `holdsStopSignal` is set. A held watcher keeps
/// SleepDisabled set until `releaseWatcher()`, like the real watcher that polls
/// every 500 ms before it runs pmset.
private final class FakePrivilegedHelper {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private let blockFirstEnable: Bool
    private let failingEnableIndexes: Set<Int>
    private let holdsStopSignal: Bool
    private var requests: [PMSetRequest] = []
    private var stopFile: URL?
    private var sleepDisabled = false

    init(blockFirstEnable: Bool = false, failingEnableIndexes: Set<Int> = [], holdsStopSignal: Bool = false) {
        self.blockFirstEnable = blockFirstEnable
        self.failingEnableIndexes = failingEnableIndexes
        self.holdsStopSignal = holdsStopSignal
    }

    var recordedRequests: [PMSetRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func rootDomainSleepDisabled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if sleepDisabled, !holdsStopSignal, let stopFile, FileManager.default.fileExists(atPath: stopFile.path) {
            sleepDisabled = false
        }
        return sleepDisabled
    }

    /// The old watcher runs `pmset disablesleep 0`, which is global, so it clears
    /// SleepDisabled for whichever session currently holds it.
    func releaseWatcher() {
        lock.lock()
        defer { lock.unlock() }
        sleepDisabled = false
    }

    func runPrivilegedPMSet(
        disabled: Bool,
        watchProcessID: Int32?,
        stopFile stopFileURL: URL?,
        sessionDirectory: URL?
    ) -> Bool {
        lock.lock()
        let index = requests.count
        requests.append(PMSetRequest(
            disabled: disabled,
            watchProcessID: watchProcessID,
            stopFile: stopFileURL,
            sessionDirectory: sessionDirectory
        ))
        let shouldBlock = blockFirstEnable && disabled && index == 0
        lock.unlock()
        if shouldBlock {
            entered.signal()
            release.wait()
        }
        lock.lock()
        defer { lock.unlock() }
        guard disabled else {
            sleepDisabled = false
            return true
        }
        guard !failingEnableIndexes.contains(index) else { return false }
        stopFile = stopFileURL
        sleepDisabled = true
        return true
    }
}

private let enableOptions = InsomniaPowerOptions(
    allowDisplaySleep: true,
    allowSystemSleepWhenDisplayClosed: false,
    allowScreenSaverAfter45MinutesOfInactivity: false,
    allowDisplaySleepOnBattery: true
)

@MainActor
private func makeManager(_ helper: FakePrivilegedHelper) -> MacOSInsomniaPowerManager {
    MacOSInsomniaPowerManager(seams: .init(
        runPrivilegedPMSet: helper.runPrivilegedPMSet,
        rootDomainSleepDisabled: helper.rootDomainSleepDisabled,
        setClamshellSleepDisabled: { _ in false }
    ))
}

/// Waits off the main actor so the manager's main-actor queue can start the enable.
private func waitUntilEntered(_ helper: FakePrivilegedHelper) async -> Bool {
    await Task.detached { helper.entered.wait(timeout: .now() + 5) == .success }.value
}

private func removeSessionDirectories(_ helper: FakePrivilegedHelper) {
    for request in helper.recordedRequests {
        if let directory = request.sessionDirectory {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

@MainActor
final class PrivilegedPMSetSleepDisablerTests: XCTestCase {
    func test_turningOffWhileEnableIsInFlightDoesNotLeaveClamshellSleepDisabled() async throws {
        // WHY: lid-close sleep stays blocked with Insomnia off until quit if an
        // enable that finishes after the toggle-off is never undone.
        let helper = FakePrivilegedHelper(blockFirstEnable: true)
        let manager = makeManager(helper)
        addTeardownBlock { removeSessionDirectories(helper) }
        defer { manager.releaseProcessAssertions() }

        manager.activate(reason: "test", options: enableOptions)
        let entered = await waitUntilEntered(helper)
        XCTAssertTrue(entered, "the privileged enable must be in flight before the toggle-off")

        manager.deactivate()
        helper.release.signal()
        await manager.privilegedQueue?.value

        XCTAssertFalse(helper.rootDomainSleepDisabled(),
                       "after the stale enable completes, clamshell sleep must be restored, not left disabled")
        let stopFile = try XCTUnwrap(helper.recordedRequests.first?.stopFile,
                                     "the enable must have started a helper watcher")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stopFile.path),
                      "restoring sleep after a stale enable must signal the helper to clear SleepDisabled")
    }

    func test_failedStaleEnableDoesNotReleaseNewerSession() async throws {
        // WHY: a privileged failure from an old session must not drop the keep-awake
        // assertions of the session the user just turned on, or the Mac sleeps while
        // Insomnia shows on.
        let helper = FakePrivilegedHelper(blockFirstEnable: true, failingEnableIndexes: [0])
        let manager = makeManager(helper)
        defer { manager.releaseProcessAssertions() }

        manager.activate(reason: "test", options: enableOptions)
        let entered = await waitUntilEntered(helper)
        XCTAssertTrue(entered, "the first privileged enable must be in flight before the new session")

        manager.activate(reason: "test", options: enableOptions)
        helper.release.signal()
        await manager.privilegedQueue?.value

        XCTAssertTrue(manager.sessionActive,
                      "a failing enable from a replaced session must not end the newer session")
        XCTAssertNotEqual(manager.systemSleepAssertion, 0,
                          "the newer session's keep-awake assertion must survive a stale failure")
        XCTAssertEqual(helper.recordedRequests.filter { !$0.disabled }.count, 0,
                       "a stale failure must not trigger any privileged disable")
    }

    func test_staleEnableCleanupRunsBeforeNewerSessionEnables() async throws {
        // WHY: the stale enable must be undone before the newer session enables.
        // Otherwise its cleanup signals the newer session's watcher, and the
        // Mac loses lid-close protection while Insomnia shows on.
        let helper = FakePrivilegedHelper(blockFirstEnable: true)
        let manager = makeManager(helper)
        addTeardownBlock { removeSessionDirectories(helper) }
        defer { manager.releaseProcessAssertions() }

        manager.activate(reason: "test", options: enableOptions)
        let entered = await waitUntilEntered(helper)
        XCTAssertTrue(entered, "the first privileged enable must be in flight")
        manager.deactivate()
        manager.activate(reason: "test", options: enableOptions)
        helper.release.signal()
        await manager.privilegedQueue?.value

        let requests = helper.recordedRequests
        XCTAssertEqual(requests.map(\.disabled), [true, true],
                       "the newer session must make its own enable after the stale one")
        let staleStop = try XCTUnwrap(requests.first?.stopFile)
        let newerStop = try XCTUnwrap(requests.last?.stopFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staleStop.path),
                      "the stale session's own watcher must be stopped")
        XCTAssertFalse(FileManager.default.fileExists(atPath: newerStop.path),
                       "the newer session's watcher must not receive a stop signal")
        XCTAssertTrue(helper.rootDomainSleepDisabled(),
                      "the newer session must keep clamshell sleep disabled")
    }

    func test_staleIOKitEnableUndoUsesIOKitWriteNotPrivilegedHelper() async throws {
        // WHY: an enable that succeeded through the IOKit write needs no helper
        // session. Undoing it through the helper can raise an admin prompt; if the
        // user cancels, SleepDisabled stays on while Insomnia shows off.
        let helper = FakePrivilegedHelper()
        var clamshellDisabled = false
        var clamshellWrites: [Bool] = []
        var manager: MacOSInsomniaPowerManager?
        let made = MacOSInsomniaPowerManager(seams: .init(
            runPrivilegedPMSet: helper.runPrivilegedPMSet,
            rootDomainSleepDisabled: { clamshellDisabled },
            setClamshellSleepDisabled: { disabled in
                clamshellWrites.append(disabled)
                clamshellDisabled = disabled
                // The session ends while its IOKit enable is in flight.
                if disabled { manager?.deactivate() }
                return true
            }
        ))
        manager = made
        defer { made.releaseProcessAssertions() }

        made.activate(reason: "test", options: enableOptions)
        await made.privilegedQueue?.value

        XCTAssertEqual(clamshellWrites, [true, false],
                       "the stale enable's undo must restore clamshell sleep through the IOKit write first")
        XCTAssertEqual(helper.recordedRequests.filter { !$0.disabled }.count, 0,
                       "the undo must not reach the privileged helper when the IOKit write restored sleep")
        XCTAssertFalse(clamshellDisabled, "clamshell sleep must be restored after the stale enable")
    }

    func test_newerSessionEnablesOnlyAfterOlderWatcherClearsSleep() async throws {
        // WHY: the watcher clears SleepDisabled about 500 ms after the stop signal.
        // A newer session that enables inside that window must wait, or the late
        // clear leaves lid-close sleep allowed while Insomnia shows on.
        let helper = FakePrivilegedHelper(holdsStopSignal: true)
        let manager = makeManager(helper)
        addTeardownBlock { removeSessionDirectories(helper) }
        defer { manager.releaseProcessAssertions() }

        manager.activate(reason: "test", options: enableOptions)
        await manager.privilegedQueue?.value
        XCTAssertTrue(helper.rootDomainSleepDisabled(), "the first session must enable clamshell sleep")

        manager.deactivate()
        manager.activate(reason: "test", options: enableOptions)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { helper.releaseWatcher() }
        await manager.privilegedQueue?.value

        XCTAssertTrue(helper.rootDomainSleepDisabled(),
                      "the newer session must keep clamshell sleep disabled after the older watcher clears")
        let requests = helper.recordedRequests
        XCTAssertEqual(requests.map(\.disabled), [true, true],
                       "the newer session must make its own enable request after the old watcher clears")
        let newerStop = try XCTUnwrap(requests.last?.stopFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newerStop.path),
                       "the newer session's watcher must not receive a stop signal")
    }

    func test_cachedDisableRunsOffMainActor() async throws {
        // WHY: the cached disable writes the helper stop file. On the main actor that
        // write blocks the UI on every toggle-off and stale-enable cleanup.
        let helper = FakePrivilegedHelper(holdsStopSignal: true)
        var cachedDisableOnMain: Bool?
        let manager = MacOSInsomniaPowerManager(seams: .init(
            runPrivilegedPMSet: helper.runPrivilegedPMSet,
            rootDomainSleepDisabled: helper.rootDomainSleepDisabled,
            setClamshellSleepDisabled: { _ in false },
            disableCachedPermission: {
                cachedDisableOnMain = Thread.isMainThread
                helper.releaseWatcher()
                return true
            }
        ))
        addTeardownBlock { removeSessionDirectories(helper) }
        defer { manager.releaseProcessAssertions() }

        manager.activate(reason: "test", options: enableOptions)
        await manager.privilegedQueue?.value
        XCTAssertTrue(helper.rootDomainSleepDisabled(), "the session must enable clamshell sleep first")

        manager.deactivate()
        await manager.privilegedQueue?.value

        XCTAssertEqual(cachedDisableOnMain, false,
                       "the cached helper signal must run off the main actor so toggle-off does not block the UI")
        XCTAssertFalse(helper.rootDomainSleepDisabled(),
                       "toggle-off must still clear clamshell sleep through the cached helper")
    }

    func test_disablingAfterPrivilegedEnableUsesCachedHelperWithoutSecondPasswordPrompt() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RC2PMSetCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var requests: [PMSetRequest] = []
        var sleepDisabled = false
        let disabler = PrivilegedPMSetSleepDisabler(
            processIdentifier: 12345,
            makeSessionDirectory: { directory },
            runPrivilegedPMSet: { disabled, watchProcessID, stopFile, sessionDirectory in
                requests.append(PMSetRequest(
                    disabled: disabled,
                    watchProcessID: watchProcessID,
                    stopFile: stopFile,
                    sessionDirectory: sessionDirectory
                ))
                sleepDisabled = disabled
                return true
            },
            rootDomainSleepDisabled: { sleepDisabled }
        )

        XCTAssertTrue(disabler.setDisabled(true),
                      "enabling closed-display Insomnia must succeed through the one-time helper request")
        XCTAssertEqual(requests.count, 1,
                       "one enable must make exactly one privileged helper request")
        let enableRequest = try XCTUnwrap(requests.first,
                                          "the successful enable must leave an inspectable helper request")
        XCTAssertTrue(enableRequest.disabled,
                      "the enable request must ask the helper to set disablesleep")
        XCTAssertEqual(enableRequest.watchProcessID, 12345,
                       "the helper must watch the app process so a crash restores sleep")
        XCTAssertEqual(enableRequest.stopFile, directory.appendingPathComponent("disable"),
                       "the helper must watch the stop file used by normal disable")
        XCTAssertEqual(enableRequest.sessionDirectory, directory,
                       "the helper must own the session directory for crash-safe cleanup")

        XCTAssertTrue(disabler.disableUsingCachedPermission(),
                      "turning Insomnia off after that grant must signal the already-authorized helper")
        XCTAssertEqual(requests.count, 1,
                       "cached disable must not issue a second privileged helper request")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("disable").path),
                      "cached disable must release the watcher through its local stop file")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["disable"],
                       "the cached session must persist only a stop signal and never password-bearing state")
    }

    func test_disablingWithoutCachedHelperFallsBackToOneShotPrivilegedPMSet() throws {
        var requests: [PMSetRequest] = []
        let disabler = PrivilegedPMSetSleepDisabler(
            processIdentifier: 12345,
            runPrivilegedPMSet: { disabled, watchProcessID, stopFile, sessionDirectory in
                requests.append(PMSetRequest(
                    disabled: disabled,
                    watchProcessID: watchProcessID,
                    stopFile: stopFile,
                    sessionDirectory: sessionDirectory
                ))
                return true
            },
            rootDomainSleepDisabled: { false }
        )

        XCTAssertFalse(disabler.disableUsingCachedPermission(),
                       "without a prior privileged enable there is no cached helper to reuse")
        XCTAssertTrue(disabler.setDisabled(false),
                      "legacy or externally-enabled disablesleep must use the one-shot helper fallback")
        XCTAssertEqual(requests.count, 1,
                       "the fallback reset must make one helper request after cached disable is unavailable")
        let disableRequest = try XCTUnwrap(requests.first,
                                           "the fallback reset must leave an inspectable helper request")
        XCTAssertFalse(disableRequest.disabled,
                       "the fallback helper request must restore disablesleep to zero")
        XCTAssertNil(disableRequest.watchProcessID,
                     "a one-shot reset must not start a process watcher")
        XCTAssertNil(disableRequest.stopFile,
                     "a one-shot reset must not depend on cached stop-file state")
        XCTAssertNil(disableRequest.sessionDirectory,
                     "a one-shot reset must not persist a watcher session")
    }
}
