import XCTest
import AppKit
import SwiftUI
@testable import AppShell
import AgentRuntime
import CoreModel
import Persistence

@MainActor
final class InsomniaSidebarTests: XCTestCase {
    @MainActor
    private final class FakeInsomniaPowerManager: InsomniaPowerManaging {
        var activateReasons: [String] = []
        var activateOptions: [InsomniaPowerOptions] = []
        var deactivateCount = 0
        var shouldActivate = true

        func activate(reason: String, options: InsomniaPowerOptions) -> Bool {
            activateReasons.append(reason)
            activateOptions.append(options)
            return shouldActivate
        }

        func deactivate() {
            deactivateCount += 1
        }

        func releaseProcessAssertions() {}

        var deferredFailureHandler: (@MainActor () -> Void)?
        func setDeferredActivationFailureHandler(_ handler: @escaping @MainActor () -> Void) {
            deferredFailureHandler = handler
        }
    }

    private final class FakeExternalPowerMonitor: ExternalPowerMonitoring {
        var currentPowerState: ExternalPowerState
        var onPowerStateChanged: (@MainActor (ExternalPowerState) -> Void)?
        var startCount = 0
        var stopCount = 0

        init(powerState: ExternalPowerState = .externalPower) {
            self.currentPowerState = powerState
        }

        func start() {
            startCount += 1
        }

        func stop() {
            stopCount += 1
        }

        @MainActor
        func send(_ state: ExternalPowerState) {
            currentPowerState = state
            onPowerStateChanged?(state)
        }
    }

    private func make(
        dir: String = NSTemporaryDirectory() + "RC2Insomnia-" + UUID().uuidString,
        seedSettings: AppSettings? = nil,
        power: FakeInsomniaPowerManager? = nil,
        powerMonitor: ExternalPowerMonitoring = FakeExternalPowerMonitor(),
        insomniaBatteryPrompt: @escaping SidebarViewModel.InsomniaBatteryPrompt = { $0(.keepEnabled) },
        operationErrorPresenter: @escaping SidebarViewModel.OperationErrorPresenter = { _, _ in }
    ) throws -> (AppContext, AppCommandRouter, SidebarViewModel, FakeInsomniaPowerManager) {
        let power = power ?? FakeInsomniaPowerManager()
        let ctx = try AppContext(channel: .debug, appSupportOverride: dir)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router
        if let seedSettings {
            SettingsStore(db: ctx.db).save(seedSettings)
        }
        let vm = SidebarViewModel(
            context: ctx,
            router: router,
            insomniaPower: power,
            powerMonitor: powerMonitor,
            insomniaBatteryPrompt: insomniaBatteryPrompt,
            operationErrorPresenter: operationErrorPresenter
        )
        return (ctx, router, vm, power)
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    func test_defaultInactiveWhenUserHasNotChangedToggle() throws {
        let (ctx, _, vm, power) = try make()

        XCTAssertFalse(vm.insomniaEnabled)
        XCTAssertFalse(SettingsStore(db: ctx.db).load().insomniaEnabled,
                       "a user with no saved Insomnia choice must launch macOS without asking for an admin password")
        XCTAssertTrue(power.activateReasons.isEmpty,
                      "default inactive Insomnia must not acquire macOS keep-awake assertions on launch")
    }

    func test_accountUsageRefreshesFromProviderTokenUsageEvents() async throws {
        let (ctx, router, vm, _) = try make()
        let workspaceDir = NSTemporaryDirectory() + "RC2AccountUsageWorkspace-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: workspaceDir, withIntermediateDirectories: true)
        let workspace = try router.createWorkspace(name: "usage", cwd: workspaceDir)
        let thread = AgentThread(
            workspaceId: workspace.id,
            title: "usage",
            provider: .codex,
            model: "gpt-test"
        )
        try ctx.threadRepo.upsert(thread)
        let run = AgentRun(
            threadId: thread.id,
            provider: .codex,
            model: "gpt-test",
            status: .running,
            startedAt: Date()
        )
        try ctx.runRepo.upsert(run)

        ctx.coordinator.onAssistantEvent?(
            .tokenUsage(AssistantTokenUsage(inputTokens: 120, outputTokens: 80, totalTokens: 200)),
            thread.id,
            run.id
        )

        // Delivery is debounced twice (provider-usage flush, then the usage-changed post),
        // so the deadline covers both windows plus scheduling slack under a loaded run.
        let refreshed = await waitUntil(
            timeout: AppContext.providerUsageDebounceInterval + AppContext.usageNotificationMinimumInterval + 3
        ) { vm.accountUsageSnapshot.usedTokens == 200 }
        XCTAssertTrue(refreshed,
                      "sidebar account-usage figure must refresh when Claude/Codex provider usage is recorded")
        // Provider token-usage events record REAL provider spend only. Savings
        // are measured at compression time and live in the DB ledger — they are
        // never synthesised here from a fixed ratio (the old behavior reported a
        // fabricated 276). usage.json must therefore show zero "saved".
        XCTAssertEqual(vm.accountUsageSnapshot.measuredSavedTokens, 0,
                       "token-usage events must not fabricate savings from an assumed compression ratio")
    }

    func test_toggleOffPersistsAndReloadsOff() throws {
        let dir = NSTemporaryDirectory() + "RC2InsomniaOff-" + UUID().uuidString
        let (ctx, _, vm, power) = try make(dir: dir, seedSettings: AppSettings(insomniaEnabled: true))

        vm.setInsomniaEnabled(false)

        let disabled = SettingsStore(db: ctx.db).load()
        XCTAssertFalse(vm.insomniaEnabled)
        XCTAssertFalse(disabled.insomniaEnabled, "turning Insomnia off must persist the inactive session")
        XCTAssertGreaterThan(power.deactivateCount, 0,
                             "turning Insomnia off must release the macOS keep-awake assertion")

        let (_, _, reloaded, reloadedPower) = try make(dir: dir)
        XCTAssertFalse(reloaded.insomniaEnabled)
        XCTAssertTrue(reloadedPower.activateReasons.isEmpty,
                      "a saved off choice must survive relaunch and must not reacquire keep-awake")
    }

    func test_toggleOnPersistsAndReloadsOn() throws {
        let dir = NSTemporaryDirectory() + "RC2InsomniaOn-" + UUID().uuidString
        let (ctx, _, vm, power) = try make(dir: dir, seedSettings: AppSettings(insomniaEnabled: false))

        vm.setInsomniaEnabled(true)

        XCTAssertTrue(vm.insomniaEnabled)
        XCTAssertTrue(SettingsStore(db: ctx.db).load().insomniaEnabled,
                      "turning Insomnia on must persist the active session")
        XCTAssertEqual(power.activateReasons, ["MacCode Insomnia"],
                       "turning Insomnia on must acquire the macOS keep-awake assertion")

        let (_, _, reloaded, reloadedPower) = try make(dir: dir)
        XCTAssertTrue(reloaded.insomniaEnabled)
        XCTAssertEqual(reloadedPower.activateReasons, ["MacCode Insomnia"],
                       "a saved on choice must survive relaunch and reacquire keep-awake")
    }

    /// Real manager with the helper, IOKit read and IOKit write stubbed, so no
    /// pmset, helper or clamshell change ever runs in tests.
    private func makeDeferredPowerManager(
        runPrivilegedPMSet: @escaping (Bool, Int32?, URL?, URL?) -> Bool
    ) -> MacOSInsomniaPowerManager {
        MacOSInsomniaPowerManager(seams: .init(
            runPrivilegedPMSet: runPrivilegedPMSet,
            rootDomainSleepDisabled: { false },
            setClamshellSleepDisabled: { _ in false }
        ))
    }

    private func makeSidebarWithPower(
        dir: String,
        power: InsomniaPowerManaging,
        operationErrorPresenter: @escaping SidebarViewModel.OperationErrorPresenter
    ) throws -> (AppContext, SidebarViewModel) {
        let ctx = try AppContext(channel: .debug, appSupportOverride: dir)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router
        SettingsStore(db: ctx.db).save(AppSettings(insomniaEnabled: false))
        let vm = SidebarViewModel(
            context: ctx,
            router: router,
            insomniaPower: power,
            powerMonitor: FakeExternalPowerMonitor(),
            insomniaBatteryPrompt: { $0(.keepEnabled) },
            operationErrorPresenter: operationErrorPresenter
        )
        return (ctx, vm)
    }

    /// WHY: activate() returns true before the privileged pmset enable runs.
    /// When that enable is denied (admin prompt cancelled), the assertions are
    /// released; the toggle must then turn off, persist off and tell the user,
    /// otherwise the Mac idle-sleeps while the UI still says it is kept awake.
    /// WHY: the Settings > Insomnia toggle has to start and release the real keep-awake
    /// session right away. If it only persists, the sidebar shows the wrong state and
    /// macOS keeps sleeping until the next launch.
    func test_settingsInsomniaToggleAppliesToLiveSidebarSession() async throws {
        let (ctx, _, vm, power) = try make()
        let settingsVM = SettingsViewModel(context: ctx)

        settingsVM.setInsomniaEnabled(true)

        let turnedOn = await waitUntil { vm.insomniaEnabled && power.activateReasons == ["MacCode Insomnia"] }
        XCTAssertTrue(turnedOn, "Settings turning Insomnia on must start the sidebar session and acquire the keep-awake assertion")

        let deactivatesBefore = power.deactivateCount
        settingsVM.setInsomniaEnabled(false)

        let turnedOff = await waitUntil { !vm.insomniaEnabled && power.deactivateCount > deactivatesBefore }
        XCTAssertTrue(turnedOff, "Settings turning Insomnia off must end the sidebar session and release the keep-awake assertion")
        XCTAssertFalse(SettingsStore(db: ctx.db).load().insomniaEnabled)
    }

    /// Records which thread each Settings read ran on and numbers the reads.
    private final class SettingsReadProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var onMainFlags: [Bool] = []

        func record(onMain: Bool) -> Int {
            lock.withLock {
                onMainFlags.append(onMain)
                return onMainFlags.count - 1
            }
        }

        var onMain: [Bool] { lock.withLock { onMainFlags } }
    }

    /// WHY: a Settings change reaches the sidebar through a fresh SQLite read. That read must
    /// not run on the MainActor, or a busy database freezes the UI before the power state moves.
    func test_settingsInsomniaReadRunsOffMainActorAndAppliesAfterward() async throws {
        let (ctx, _, vm, power) = try make()
        let probe = SettingsReadProbe()
        vm.insomniaSettingsLoaderForTesting = {
            _ = probe.record(onMain: Thread.isMainThread)
            Thread.sleep(forTimeInterval: 0.3)
            return AppSettings(insomniaEnabled: true)
        }
        let settingsVM = SettingsViewModel(context: ctx)

        settingsVM.setInsomniaEnabled(true)

        XCTAssertFalse(vm.insomniaEnabled,
                       "the slow read must not run inline; the sidebar keeps its state until the read lands")
        let applied = await waitUntil(timeout: 3) { vm.insomniaEnabled }
        XCTAssertTrue(applied, "the completed read must apply Insomnia to the sidebar")
        XCTAssertEqual(probe.onMain, [false], "the Settings read must run off the MainActor")
        XCTAssertEqual(power.activateReasons, ["MacCode Insomnia"])
    }

    /// WHY: rapid Settings changes must end on the newest choice. An older read that returns
    /// last must not re-enable a session the user already turned off.
    func test_settingsInsomniaLatestChangeWinsOverSlowerStaleRead() async throws {
        let (ctx, _, vm, power) = try make()
        let probe = SettingsReadProbe()
        let gate = DispatchSemaphore(value: 0)
        vm.insomniaSettingsLoaderForTesting = {
            if probe.record(onMain: Thread.isMainThread) == 0 {
                gate.wait()
                return AppSettings(insomniaEnabled: true)
            }
            return AppSettings(insomniaEnabled: false)
        }
        let settingsVM = SettingsViewModel(context: ctx)

        settingsVM.setInsomniaEnabled(true)
        let firstStarted = await waitUntil { probe.onMain.count == 1 }
        XCTAssertTrue(firstStarted, "the on read must be in flight before the user turns Insomnia off")

        settingsVM.setInsomniaEnabled(false)
        let secondStarted = await waitUntil { probe.onMain.count == 2 }
        XCTAssertTrue(secondStarted)

        gate.signal()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(vm.insomniaEnabled, "the newest choice (off) must win over the older on read that returned last")
        XCTAssertTrue(power.activateReasons.isEmpty,
                      "a stale on read must not acquire keep-awake after the user turned Insomnia off")
    }

    /// WHY: closing the window ends the session and persists it off. A Settings read that was
    /// already in flight with enabled=true must not bring Insomnia back and re-acquire keep-awake
    /// after the window has closed.
    func test_windowCloseDuringPendingSettingsReadDoesNotReenableInsomnia() async throws {
        let (ctx, _, vm, power) = try make()
        let probe = SettingsReadProbe()
        let gate = DispatchSemaphore(value: 0)
        vm.insomniaSettingsLoaderForTesting = {
            _ = probe.record(onMain: Thread.isMainThread)
            gate.wait()
            return AppSettings(insomniaEnabled: true)
        }
        let settingsVM = SettingsViewModel(context: ctx)

        settingsVM.setInsomniaEnabled(true)
        let readStarted = await waitUntil { probe.onMain.count == 1 }
        XCTAssertTrue(readStarted, "the Settings read must be in flight when the window closes")

        vm.disableInsomniaForAppClose()
        gate.signal()
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertFalse(vm.insomniaEnabled, "closing the window must leave the sidebar off")
        XCTAssertFalse(SettingsStore(db: ctx.db).load().insomniaEnabled,
                       "closing the window must keep the persisted value off")
        XCTAssertTrue(power.activateReasons.isEmpty,
                      "a stale enabled read after window close must not acquire keep-awake")
    }

    /// WHY: a deferred privileged-enable failure ends the session and must win over a Settings
    /// read that was already in flight. Otherwise the denied session is re-activated and the
    /// privileged enable is attempted again without the user asking.
    func test_deferredActivationFailureDuringPendingSettingsReadDoesNotReactivate() async throws {
        let (ctx, _, vm, power) = try make()
        let probe = SettingsReadProbe()
        let gate = DispatchSemaphore(value: 0)
        vm.insomniaSettingsLoaderForTesting = {
            _ = probe.record(onMain: Thread.isMainThread)
            gate.wait()
            return AppSettings(insomniaEnabled: true)
        }
        let settingsVM = SettingsViewModel(context: ctx)

        vm.setInsomniaEnabled(true)
        XCTAssertEqual(power.activateReasons, ["MacCode Insomnia"])
        settingsVM.setInsomniaEnabled(true)
        let readStarted = await waitUntil { probe.onMain.count == 1 }
        XCTAssertTrue(readStarted, "the Settings read must be in flight when the enable is denied")

        power.deferredFailureHandler?()
        gate.signal()
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertFalse(vm.insomniaEnabled, "the denied enable must leave the sidebar off")
        XCTAssertFalse(SettingsStore(db: ctx.db).load().insomniaEnabled,
                       "the denied enable must persist off")
        XCTAssertEqual(power.activateReasons, ["MacCode Insomnia"],
                       "a stale enabled read after a denied enable must not repeat the privileged activation")
        XCTAssertGreaterThan(power.deactivateCount, 0)
    }

    func test_deferredPrivilegedEnableFailureTurnsInsomniaOffAndReportsError() async throws {
        let dir = NSTemporaryDirectory() + "RC2InsomniaDeferred-" + UUID().uuidString
        var errors: [(String, String)] = []
        let power = makeDeferredPowerManager { disabled, _, _, _ in
            XCTAssertTrue(disabled, "only the enable is privileged in this flow")
            return false
        }
        let (ctx, vm) = try makeSidebarWithPower(dir: dir, power: power) { message, detail in
            errors.append((message, detail))
        }

        vm.setInsomniaEnabled(true)
        XCTAssertTrue(vm.insomniaEnabled)
        XCTAssertTrue(power.holdsProcessAssertionsForTesting,
                      "the keep-awake assertions are acquired before the privileged enable is attempted")
        await power.privilegedQueue?.value

        XCTAssertFalse(power.holdsProcessAssertionsForTesting,
                       "a denied enable must release the keep-awake assertions it acquired")
        XCTAssertFalse(vm.insomniaEnabled,
                       "a denied enable must not leave the sidebar showing Keeping Mac awake")
        XCTAssertFalse(SettingsStore(db: ctx.db).load().insomniaEnabled,
                       "the failed session must persist off so the next launch does not repeat it silently")
        XCTAssertEqual(errors.count, 1,
                       "the user must be told why the toggle snapped off, as for a synchronous failure")
        XCTAssertEqual(errors.first?.0, L("Insomnia could not keep the display or system awake"))
    }

    /// WHY: the privileged enable can fail after the user has already started a
    /// newer session (toggled again or changed a keep-awake option). The stale
    /// failure must not release or switch off the session that replaced it.
    func test_staleDeferredFailureDoesNotDisableReplacementSession() async throws {
        let dir = NSTemporaryDirectory() + "RC2InsomniaStale-" + UUID().uuidString
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        var errors: [(String, String)] = []
        let power = makeDeferredPowerManager { disabled, _, _, _ in
            if disabled { gate.wait() }
            return false
        }
        let (ctx, vm) = try makeSidebarWithPower(dir: dir, power: power) { message, detail in
            errors.append((message, detail))
        }

        vm.setInsomniaEnabled(true)
        let staleQueue = power.privilegedQueue
        gate.signal()
        // The stale enable fails only after this replacement activation returns.
        // Its failure check runs on the main actor, so it cannot interleave here.
        vm.setInsomniaAllowSystemSleepWhenDisplayClosed(true)
        await staleQueue?.value

        XCTAssertTrue(vm.insomniaEnabled,
                      "a stale deferred failure must not switch off the newer session")
        XCTAssertTrue(SettingsStore(db: ctx.db).load().insomniaEnabled,
                      "a stale deferred failure must not persist the newer session off")
        XCTAssertTrue(power.holdsProcessAssertionsForTesting,
                      "a stale deferred failure must not release the newer session's assertions")
        XCTAssertTrue(errors.isEmpty,
                      "a stale deferred failure must not show an error for a session the user kept on")
    }

    func test_appCloseDisablesInsomniaAndPreventsRelaunchReactivation() throws {
        let dir = NSTemporaryDirectory() + "RC2InsomniaClose-" + UUID().uuidString
        let (ctx, _, vm, power) = try make(dir: dir, seedSettings: AppSettings(insomniaEnabled: false))

        vm.setInsomniaEnabled(true)
        vm.disableInsomniaForAppClose()

        XCTAssertFalse(vm.insomniaEnabled)
        XCTAssertFalse(SettingsStore(db: ctx.db).load().insomniaEnabled,
                       "closing the macOS app must persist Insomnia off so keep-awake cannot outlive the app session")
        XCTAssertGreaterThan(power.deactivateCount, 0,
                             "closing the macOS app must release all Insomnia power assertions")

        let (_, _, reloaded, reloadedPower) = try make(dir: dir)
        XCTAssertFalse(reloaded.insomniaEnabled)
        XCTAssertTrue(reloadedPower.activateReasons.isEmpty,
                      "reopening the app after a normal close must not silently restart Insomnia")
    }

    func test_unpluggingMacBookWhileInsomniaEnabledPromptsAndCanDisable() throws {
        let monitor = FakeExternalPowerMonitor(powerState: .externalPower)
        var promptCount = 0
        let (ctx, _, vm, power) = try make(
            seedSettings: AppSettings(insomniaEnabled: false),
            powerMonitor: monitor,
            insomniaBatteryPrompt: { completion in
                promptCount += 1
                completion(.disable)
            }
        )

        vm.setInsomniaEnabled(true)
        monitor.send(.battery)

        XCTAssertEqual(promptCount, 1,
                       "unplugging while Insomnia is active must ask before letting a keep-awake session drain battery")
        XCTAssertFalse(vm.insomniaEnabled)
        XCTAssertFalse(SettingsStore(db: ctx.db).load().insomniaEnabled,
                       "choosing Disable Insomnia from the battery warning must persist the safer off state")
        XCTAssertGreaterThan(power.deactivateCount, 0,
                             "choosing Disable Insomnia from the battery warning must release keep-awake assertions")
    }

    func test_unpluggingMacBookWhileInsomniaEnabledCanKeepSession() throws {
        let monitor = FakeExternalPowerMonitor(powerState: .externalPower)
        var promptCount = 0
        let (ctx, _, vm, power) = try make(
            seedSettings: AppSettings(insomniaEnabled: false),
            powerMonitor: monitor,
            insomniaBatteryPrompt: { completion in
                promptCount += 1
                completion(.keepEnabled)
            }
        )

        vm.setInsomniaEnabled(true)
        let deactivateCountBeforeWarning = power.deactivateCount
        monitor.send(.battery)

        XCTAssertEqual(promptCount, 1,
                       "unplugging while Insomnia is active must let the user intentionally keep the session on")
        XCTAssertTrue(vm.insomniaEnabled)
        XCTAssertTrue(SettingsStore(db: ctx.db).load().insomniaEnabled,
                      "choosing Keep Insomnia On must not silently turn off a requested keep-awake session")
        XCTAssertEqual(power.deactivateCount, deactivateCountBeforeWarning,
                       "choosing Keep Insomnia On must not release the active keep-awake assertion")
    }

    /// WHY: on 2026-10-29 the battery warning was a blocking modal on the main
    /// actor; every remote RPC waited behind it and the iPhone could not
    /// connect for 84 minutes. The warning must return at once, ask only once
    /// while open, and apply the answer whenever the user gives it.
    func test_batteryWarningDoesNotBlockWhileUnanswered() throws {
        let monitor = FakeExternalPowerMonitor(powerState: .externalPower)
        var pending: [@MainActor (SidebarViewModel.InsomniaBatteryDecision) -> Void] = []
        let (_, _, vm, _) = try make(
            seedSettings: AppSettings(insomniaEnabled: false),
            powerMonitor: monitor,
            insomniaBatteryPrompt: { completion in pending.append(completion) }
        )

        vm.setInsomniaEnabled(true)
        monitor.send(.battery)
        XCTAssertEqual(pending.count, 1, "the warning is shown")
        XCTAssertTrue(vm.insomniaEnabled, "nothing changes until the user answers")

        monitor.send(.externalPower)
        monitor.send(.battery)
        XCTAssertEqual(pending.count, 1, "an unplug while the warning is open does not stack a second one")

        pending[0](.disable)
        XCTAssertFalse(vm.insomniaEnabled, "a late answer still applies")

        vm.setInsomniaEnabled(true)
        monitor.send(.externalPower)
        monitor.send(.battery)
        XCTAssertEqual(pending.count, 2, "after the answer the next unplug warns again")
    }

    func test_batteryNotificationWhileInsomniaOffDoesNotPrompt() throws {
        let monitor = FakeExternalPowerMonitor(powerState: .externalPower)
        var promptCount = 0
        let (_, _, vm, _) = try make(
            seedSettings: AppSettings(insomniaEnabled: false),
            powerMonitor: monitor,
            insomniaBatteryPrompt: { completion in
                promptCount += 1
                completion(.disable)
            }
        )

        monitor.send(.battery)

        XCTAssertEqual(promptCount, 0,
                       "battery warnings must not interrupt users when Insomnia is already off")
        XCTAssertFalse(vm.insomniaEnabled)
    }

    func test_launchingAlreadyOnBatteryDoesNotPromptWithoutUnplugTransition() throws {
        let monitor = FakeExternalPowerMonitor(powerState: .battery)
        var promptCount = 0
        let (_, _, vm, _) = try make(
            seedSettings: AppSettings(insomniaEnabled: false),
            powerMonitor: monitor,
            insomniaBatteryPrompt: { completion in
                promptCount += 1
                completion(.disable)
            }
        )

        vm.setInsomniaEnabled(true)
        monitor.send(.battery)

        XCTAssertEqual(promptCount, 0,
                       "the warning is for an unplug event, not for every refresh while already on battery")
        XCTAssertTrue(vm.insomniaEnabled)
    }

    func test_optionsPersistAndUpdateActiveSession() throws {
        let (ctx, _, vm, power) = try make(seedSettings: AppSettings(insomniaEnabled: false))

        vm.setInsomniaAllowDisplaySleep(false)
        vm.setInsomniaAllowSystemSleepWhenDisplayClosed(true)
        vm.setInsomniaAllowScreenSaverAfter45MinutesOfInactivity(false)
        var settings = SettingsStore(db: ctx.db).load()
        XCTAssertFalse(settings.insomniaAllowDisplaySleep)
        XCTAssertTrue(settings.insomniaAllowSystemSleepWhenDisplayClosed)
        XCTAssertFalse(settings.insomniaAllowScreenSaverAfter45MinutesOfInactivity)
        XCTAssertTrue(power.activateOptions.isEmpty,
                      "changing Insomnia options while inactive must persist preferences without starting a session")

        vm.setInsomniaEnabled(true)
        settings = SettingsStore(db: ctx.db).load()
        XCTAssertTrue(settings.insomniaEnabled)
        XCTAssertEqual(power.activateOptions.last, InsomniaPowerOptions(
            allowDisplaySleep: false,
            allowSystemSleepWhenDisplayClosed: true,
            allowScreenSaverAfter45MinutesOfInactivity: false,
            allowDisplaySleepOnBattery: true
        ))

        vm.setInsomniaAllowDisplaySleep(true)
        XCTAssertEqual(power.activateOptions.last, InsomniaPowerOptions(
            allowDisplaySleep: true,
            allowSystemSleepWhenDisplayClosed: true,
            allowScreenSaverAfter45MinutesOfInactivity: false,
            allowDisplaySleepOnBattery: true
        ), "adjusting options while active must immediately restart the active keep-awake assertion")
    }

    func test_allowDisplaySleepOnBatteryPersistsAndReachesActiveSession() throws {
        let (ctx, _, vm, power) = try make(seedSettings: AppSettings(insomniaEnabled: true))
        XCTAssertTrue(vm.insomniaAllowDisplaySleepOnBattery,
                      "keeping battery display sleep must stay the default")
        XCTAssertEqual(power.activateOptions.last?.allowDisplaySleepOnBattery, true)

        vm.setInsomniaAllowDisplaySleepOnBattery(false)
        XCTAssertFalse(SettingsStore(db: ctx.db).load().insomniaAllowDisplaySleepOnBattery)
        XCTAssertEqual(power.activateOptions.last?.allowDisplaySleepOnBattery, false,
                       "unchecking the battery option must restart the active session with it off")
    }

    func test_windowlessOperationErrorDoesNotStarveMainQueue() async {
        let app = NSApplication.shared
        guard app.keyWindow == nil, app.modalWindow == nil else {
            XCTFail("windowless error regression requires no existing key or modal window")
            return
        }
        let returned = expectation(description: "error presenter returned")
        let delivered = expectation(description: "main-queue work delivered")
        var probeEnqueued = false
        var deliveredDuringModal = false

        // A run-loop timer can dismiss the alert even if the main queue is starved.
        let watchdog = Timer(timeInterval: 3, repeats: false) { _ in
            MainActor.assumeIsolated {
                if let window = app.modalWindow {
                    app.abortModal()
                    window.orderOut(nil)
                }
            }
        }
        let probe = Timer(timeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard !probeEnqueued, let window = app.modalWindow else { return }
                probeEnqueued = true
                DispatchQueue.main.async {
                    deliveredDuringModal = app.modalWindow === window
                    app.abortModal()
                    window.orderOut(nil)
                    delivered.fulfill()
                }
            }
        }
        for timer in [watchdog, probe] {
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .modalPanel)
        }
        defer {
            watchdog.invalidate()
            probe.invalidate()
        }

        DispatchQueue.main.async {
            SidebarViewModel.defaultOperationErrorPresenter(
                message: "Connection regression test",
                detail: "Remote RPC work must run before this alert is dismissed."
            )
            returned.fulfill()
        }
        await fulfillment(of: [returned, delivered], timeout: 5)
        XCTAssertTrue(deliveredDuringModal,
                      "a windowless operation error must not hold main-actor RPC work until dismissal")
    }

    func test_powerAssertionFailurePersistsOff() throws {
        let power = FakeInsomniaPowerManager()
        power.shouldActivate = false
        let (ctx, _, vm, _) = try make(seedSettings: AppSettings(insomniaEnabled: false), power: power)

        vm.setInsomniaEnabled(true)

        let settings = SettingsStore(db: ctx.db).load()
        XCTAssertFalse(vm.insomniaEnabled)
        XCTAssertFalse(settings.insomniaEnabled,
                       "if macOS refuses the keep-awake assertion, the sidebar must fail loud by returning to off state")
        XCTAssertEqual(power.activateReasons, ["MacCode Insomnia"])
    }
}
