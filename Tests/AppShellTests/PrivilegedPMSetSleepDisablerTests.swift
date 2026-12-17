import XCTest
@testable import AppShell

private struct PMSetRequest: Equatable {
    let disabled: Bool
    let watchProcessID: Int32?
    let stopFile: URL?
    let sessionDirectory: URL?
}

/// Fake helper for the manager. The first enable blocks until released, which
/// lets a test end or replace the session while the privileged enable is in flight.
private final class BlockingFirstEnableHelper {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private(set) var requests: [PMSetRequest] = []
    private(set) var sessionDirectories: [URL] = []
    private var stopFile: URL?
    private var sleepDisabled = false
    private var blockedFirst = false
    private let failingEnableIndexes: Set<Int>
    private let lock = NSLock()

    init(failingEnableIndexes: Set<Int> = []) {
        self.failingEnableIndexes = failingEnableIndexes
    }

    /// Root domain reads true only while the helper's watcher has not been stopped.
    func rootDomainSleepDisabled() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let stopFile else { return sleepDisabled }
        return sleepDisabled && !FileManager.default.fileExists(atPath: stopFile.path)
    }

    func runPrivilegedPMSet(
        disabled: Bool,
        watchProcessID: Int32?,
        stopFileURL: URL?,
        sessionDirectory: URL?
    ) -> Bool {
        lock.lock()
        let shouldBlock = disabled && !blockedFirst
        blockedFirst = blockedFirst || disabled
        let index = requests.count
        requests.append(PMSetRequest(
            disabled: disabled,
            watchProcessID: watchProcessID,
            stopFile: stopFileURL,
            sessionDirectory: sessionDirectory
        ))
        if let sessionDirectory { sessionDirectories.append(sessionDirectory) }
        lock.unlock()
        if shouldBlock {
            entered.signal()
            release.wait()
        }
        lock.lock(); defer { lock.unlock() }
        guard disabled, !failingEnableIndexes.contains(index) else { return false }
        stopFile = stopFileURL
        sleepDisabled = true
        return true
    }
}

final class PrivilegedPMSetSleepDisablerTests: XCTestCase {
    func test_turningOffWhileEnableIsInFlightDoesNotLeaveClamshellSleepDisabled() async throws {
        // WHY: lid-close sleep stays blocked with Insomnia off until quit if an
        // enable that finishes after the toggle-off is never undone.
        let helper = BlockingFirstEnableHelper()
        let manager = MacOSInsomniaPowerManager(seams: .init(
            runPrivilegedPMSet: helper.runPrivilegedPMSet,
            rootDomainSleepDisabled: helper.rootDomainSleepDisabled,
            setClamshellSleepDisabled: { _ in false }
        ))
        defer { manager.releaseProcessAssertions() }

        manager.activate(reason: "test", options: .init(
            allowDisplaySleep: true,
            allowSystemSleepWhenDisplayClosed: false,
            allowScreenSaverAfter45MinutesOfInactivity: false
        ))
        XCTAssertEqual(helper.entered.wait(timeout: .now() + 5), .success,
                       "the privileged enable must be in flight before the toggle-off")
        let enable = try XCTUnwrap(manager.clamshellEnableTask)

        manager.deactivate()
        helper.release.signal()
        await enable.value

        XCTAssertFalse(helper.rootDomainSleepDisabled(),
                       "after the stale enable completes, clamshell sleep must be restored, not left disabled")
        let stopFile = try XCTUnwrap(helper.requests.first?.stopFile,
                                     "the enable must have started a helper watcher")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stopFile.path),
                      "restoring sleep after a stale enable must signal the helper to clear SleepDisabled")
        addTeardownBlock { for dir in helper.sessionDirectories { try? FileManager.default.removeItem(at: dir) } }
    }

    func test_failedStaleEnableDoesNotReleaseNewerSession() async throws {
        // WHY: a privileged failure from an old session must not drop the keep-awake
        // assertions of the session the user just turned on, or the Mac sleeps while
        // Insomnia shows on.
        let helper = BlockingFirstEnableHelper(failingEnableIndexes: [0])
        let manager = MacOSInsomniaPowerManager(seams: .init(
            runPrivilegedPMSet: helper.runPrivilegedPMSet,
            rootDomainSleepDisabled: helper.rootDomainSleepDisabled,
            setClamshellSleepDisabled: { _ in false }
        ))
        defer { manager.releaseProcessAssertions() }
        let options = InsomniaPowerOptions(
            allowDisplaySleep: true,
            allowSystemSleepWhenDisplayClosed: false,
            allowScreenSaverAfter45MinutesOfInactivity: false
        )

        manager.activate(reason: "test", options: options)
        XCTAssertEqual(helper.entered.wait(timeout: .now() + 5), .success,
                       "the first privileged enable must be in flight before the new session")
        let staleEnable = try XCTUnwrap(manager.clamshellEnableTask)

        manager.activate(reason: "test", options: options)
        let newerEnable = try XCTUnwrap(manager.clamshellEnableTask)
        await newerEnable.value
        helper.release.signal()
        await staleEnable.value

        XCTAssertTrue(manager.sessionActive,
                      "a failing enable from a replaced session must not end the newer session")
        XCTAssertEqual(helper.requests.filter { !$0.disabled }.count, 0,
                       "a stale failure must not trigger any privileged disable")
        addTeardownBlock { for dir in helper.sessionDirectories { try? FileManager.default.removeItem(at: dir) } }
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
