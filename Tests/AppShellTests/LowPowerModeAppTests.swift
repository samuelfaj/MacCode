import SwiftUI
import XCTest
@testable import AppShell
import AgentRuntime
import CoreModel
import Persistence

/// WHY: on battery the Mac must be able to sleep once its agents are done, and must never sleep on work the user still
/// expects from it.
@MainActor
final class LowPowerModeAppTests: XCTestCase {
    private final class FakePower: InsomniaPowerManaging {
        var isAwake = false
        func activate(reason: String, options: InsomniaPowerOptions) -> Bool {
            isAwake = true
            return true
        }
        func deactivate() { isAwake = false }
        func releaseProcessAssertions() { isAwake = false }
    }

    private final class FakePowerMonitor: ExternalPowerMonitoring {
        var currentPowerState = ExternalPowerState.externalPower
        var onPowerStateChanged: (@MainActor (ExternalPowerState) -> Void)?
        func start() {}
        func stop() {}
    }

    private struct SaveFailed: LocalizedError { var errorDescription: String? { "distill not found" } }

    private var mode = LowPowerMode(isMacSavingEnergy: true, isOnBattery: true)
    private let idle = PetActivityCounts(running: 0, needsYou: 0, newResults: 0)
    private let busy = PetActivityCounts(running: 1, needsYou: 0, newResults: 0)

    private func makeMonitor() -> LowPowerMonitor {
        let monitor = LowPowerMonitor(read: { [unowned self] in mode }, choose: { [unowned self] in mode.byHand = $0 })
        monitor.refresh()
        return monitor
    }

    private func makeSidebar(
        monitor: LowPowerMonitor, powerMonitor: FakePowerMonitor? = nil, onPrompt: @escaping () -> Void = {}
    ) throws -> (AppContext, SidebarViewModel, FakePower) {
        let directory = NSTemporaryDirectory() + "RC2LowPower-" + UUID().uuidString
        let context = try AppContext(channel: .debug, appSupportOverride: directory)
        let router = AppCommandRouter(context: context)
        context.router = router
        SettingsStore(db: context.db).save(AppSettings(insomniaEnabled: true))
        let power = FakePower()
        let sidebar = SidebarViewModel(
            context: context, router: router, insomniaPower: power, powerMonitor: powerMonitor ?? FakePowerMonitor(),
            insomniaBatteryPrompt: { decide in
                onPrompt()
                decide(.keepEnabled)
            },
            operationErrorPresenter: { _, _ in }
        )
        sidebar.insomniaIdleGrace = 0.05
        sidebar.insomniaIdleCheckInterval = 0.02
        sidebar.follow(monitor)
        return (context, sidebar, power)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func test_insomniaLetsAnIdleMacSleepOnBatteryAndKeepsItAwakeForWork() async throws {
        let monitor = makeMonitor()
        let (context, sidebar, power) = try makeSidebar(monitor: monitor)
        XCTAssertTrue(power.isAwake)

        sidebar.applyActivityCounts(idle, byWorkspace: [:])
        let rested = await waitUntil { !power.isAwake }
        XCTAssertTrue(rested, "nothing runs, so the battery must not be spent on staying awake")
        XCTAssertTrue(sidebar.insomniaRests)
        XCTAssertTrue(sidebar.insomniaEnabled, "the user's Insomnia switch stays on")
        XCTAssertTrue(SettingsStore(db: context.db).load().insomniaEnabled)

        sidebar.applyActivityCounts(busy, byWorkspace: [:])
        XCTAssertTrue(power.isAwake, "a run must hold the Mac awake from its start")
        XCTAssertFalse(sidebar.insomniaRests)

        sidebar.applyActivityCounts(idle, byWorkspace: [:])
        let restedAgain = await waitUntil { !power.isAwake }
        XCTAssertTrue(restedAgain)
        mode.isOnBattery = false
        monitor.refresh()
        XCTAssertTrue(power.isAwake, "on the charger Insomnia is what it always was")
    }

    func test_insomniaStaysAwakeWhenTheUserTurnedTheModeOff() async throws {
        mode.byHand = false
        let (_, sidebar, power) = try makeSidebar(monitor: makeMonitor())
        sidebar.applyActivityCounts(idle, byWorkspace: [:])
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(power.isAwake)
    }

    func test_aOneTimeTaskKeepsTheMacAwakeUntilItsTime() async throws {
        let (context, sidebar, power) = try makeSidebar(monitor: makeMonitor())
        let store = ScheduledTaskStore(db: context.db)
        let time = Date().addingTimeInterval(3600)
        let task = makeTask(.once(at: time), nextRunAt: time)
        try store.save(task)
        sidebar.applyActivityCounts(idle, byWorkspace: [:])
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(power.isAwake, "a sleeping Mac would miss the time the user picked")

        try store.setEnabled(id: task.id, enabled: false, nextRunAt: nil)
        let rested = await waitUntil { !power.isAwake }
        XCTAssertTrue(rested)
    }

    func test_unpluggingDoesNotAskAboutInsomniaInLowPowerMode() throws {
        for (isOn, expected) in [(true, 0), (false, 1)] {
            mode.byHand = isOn
            var prompts = 0
            let powerMonitor = FakePowerMonitor()
            let (_, sidebar, _) = try makeSidebar(monitor: makeMonitor(), powerMonitor: powerMonitor) { prompts += 1 }
            powerMonitor.onPowerStateChanged?(.battery)
            XCTAssertEqual(prompts, expected, "on: \(isOn)")
            XCTAssertTrue(sidebar.insomniaEnabled)
        }
    }

    func test_aSwitchThatDistillCannotSaveGoesBackAndSaysWhy() async throws {
        let monitor = makeMonitor()
        monitor.setAutomatic(false) { _ in throw SaveFailed() }
        XCTAssertFalse(monitor.mode.isAutomatic, "the switch answers at once")
        let wentBack = await waitUntil { monitor.mode.isAutomatic }
        XCTAssertTrue(wentBack)
        XCTAssertEqual(monitor.saveError, L("The low power switch could not be saved: %1$@", "distill not found"))

        monitor.setAutomatic(false) { [unowned self] in mode.isAutomatic = $0 }
        XCTAssertNil(monitor.saveError)
        let saved = await waitUntil { !self.mode.isAutomatic }
        XCTAssertTrue(saved)
        XCTAssertFalse(monitor.mode.isAutomatic)
    }

    /// The sidebar switch says whether the mode is on right now, so it must move with the Mac and say why it is off.
    func test_theSidebarSwitchMovesWithTheMac() {
        let monitor = makeMonitor()
        XCTAssertTrue(monitor.mode.isActive)
        mode.isMacSavingEnergy = false
        monitor.refresh()
        XCTAssertFalse(monitor.mode.isActive, "the Mac left its Low Power Mode")
        XCTAssertEqual(monitor.mode.summary, L("Starts with this Mac's Low Power Mode"))
        mode.isMacSavingEnergy = true
        monitor.refresh()
        XCTAssertTrue(monitor.mode.isActive)

        monitor.turn(false)
        XCTAssertFalse(monitor.mode.isActive)
        XCTAssertEqual(monitor.mode.summary, L("Off until this Mac enters Low Power Mode again"))
        mode = LowPowerMode(isAutomatic: false, isMacSavingEnergy: true, isOnBattery: true)
        monitor.refresh()
        XCTAssertEqual(monitor.mode.summary, L("Agents always work at full speed"))

        let broken = LowPowerMonitor(read: { [unowned self] in mode }, choose: { _ in throw SaveFailed() })
        broken.turn(true)
        XCTAssertFalse(broken.mode.isActive)
        XCTAssertEqual(broken.saveError, L("The low power switch could not be saved: %1$@", "distill not found"))
    }

    /// One sidebar row stands for all modes, so it must name each one in effect, and none that is not.
    func test_theEnergyRowNamesEveryModeInEffectAndNoOther() {
        let lowPower = L("Low power mode"), insomnia = L("Insomnia"), waits = L("Schedules wait for the charger")
        func row(_ insomnia: Bool, error: String? = nil) -> [String] {
            SidebarEnergyMenu.status(mode, insomnia: insomnia, saveError: error)
        }
        XCTAssertEqual(row(false), ["\(lowPower) · \(waits)", lowPower], "a narrow sidebar keeps the name")
        XCTAssertEqual(row(true), ["\(lowPower) · \(insomnia) · \(waits)", "\(lowPower) · \(insomnia)"])
        XCTAssertEqual(row(true, error: "not saved"), ["not saved"], "the menu may be closed by the time a save fails")

        mode.isOnBattery = false
        XCTAssertEqual(row(false), [lowPower], "nothing waits on the charger")
        mode.isMacSavingEnergy = false
        XCTAssertEqual(row(true), [insomnia], "switched on, but the Mac does not save energy")
        XCTAssertEqual(row(false), [L("None on")])
        mode = LowPowerMode(byHand: false, isMacSavingEnergy: true, isOnBattery: true)
        XCTAssertEqual(row(false), [L("None on")], "the user turned it off")
    }

    /// Work that the user leaves behind with a closed lid stops if the Mac sleeps then, so the menu must not promise more.
    func test_insomniaSaysWhenTheMacSleepsAllTheSame() throws {
        let (_, sidebar, _) = try makeSidebar(monitor: makeMonitor())
        let menu = SidebarEnergyModes(vm: sidebar, monitor: makeMonitor())
        XCTAssertEqual(menu.insomniaSummary, L("Mac stays awake"))
        sidebar.setInsomniaAllowSystemSleepWhenDisplayClosed(true)
        XCTAssertEqual(menu.insomniaSummary, L("Mac stays awake until the lid closes"))
        sidebar.setInsomniaEnabled(false)
        XCTAssertEqual(menu.insomniaSummary, L("Mac sleeps as usual"))
    }

    /// The Mac leaves the label of a switch dead, so the name is a button of its own. Each must flip the mode, and once.
    func test_aModeIsFlippedByItsNameAndByItsSwitch() throws {
        final class KeyWindow: NSWindow { // the first click in any other window goes nowhere
            override var isKeyWindow: Bool { true }
        }
        let (_, sidebar, _) = try makeSidebar(monitor: makeMonitor())
        let menu = NSHostingView(rootView: SidebarEnergyModes(vm: sidebar, monitor: makeMonitor()))
        let window = KeyWindow(
            contentRect: NSRect(origin: NSPoint(x: -5000, y: -5000), size: menu.fittingSize), styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = menu
        window.orderFrontRegardless()
        defer { window.close() }
        /// Insomnia is the second row: its middle is about 86 points below the top.
        func click(x: CGFloat) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: menu.bounds.height - 86), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1
                )))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(sidebar.insomniaEnabled)
        try click(x: 90)
        XCTAssertFalse(sidebar.insomniaEnabled, "its name")
        try click(x: menu.bounds.width - 36)
        XCTAssertTrue(sidebar.insomniaEnabled, "its switch")
    }

    /// The composer keeps the keyboard while the menu is open, and there Escape stops a running agent. The menu must take
    /// that key, and give it back once it is closed.
    func test_escapeClosesTheMenuInsteadOfStoppingTheAgentBelow() throws {
        func key(_ keyCode: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                keyCode: keyCode
            ))
        }
        var closes = 0
        XCTAssertNotNil(SidebarEnergyModes.takingEscape(try key(0)) { closes += 1 }, "typing goes on below")
        XCTAssertEqual(closes, 0)
        XCTAssertNil(SidebarEnergyModes.takingEscape(try key(53)) { closes += 1 }, "the agent below never sees Escape")
        XCTAssertEqual(closes, 1)

        let (_, sidebar, _) = try makeSidebar(monitor: makeMonitor())
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 400, height: 300), styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SidebarEnergyModes(
            vm: sidebar, monitor: makeMonitor(), onEscape: { closes += 1 }
        ))
        window.orderFrontRegardless()
        defer { window.close() }
        /// The view comes and goes a moment after the window is told, and its monitor with it.
        func pressEscape(until wanted: Int) throws {
            let deadline = Date().addingTimeInterval(5)
            repeat {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                closes = 0
                NSApplication.shared.sendEvent(try key(53))
            } while closes != wanted && Date() < deadline
            XCTAssertEqual(closes, wanted)
        }
        try pressEscape(until: 1)
        window.contentView = nil
        try pressEscape(until: 0)
    }

    func test_onlyADueRepeatingTaskWaitsForTheCharger() {
        let now = Date()
        let past = now.addingTimeInterval(-60)
        let hourly = ScheduledTaskRecurrence.hourly(anchor: past, intervalHours: 1)
        XCTAssertTrue(makeTask(hourly, nextRunAt: past).waitsForCharger(mode, now: now))
        XCTAssertFalse(makeTask(hourly, nextRunAt: now.addingTimeInterval(60)).waitsForCharger(mode, now: now))
        XCTAssertFalse(makeTask(.once(at: past), nextRunAt: past).waitsForCharger(mode, now: now))
        mode.isOnBattery = false
        XCTAssertFalse(makeTask(hourly, nextRunAt: past).waitsForCharger(mode, now: now))
    }

    private func makeTask(_ recurrence: ScheduledTaskRecurrence, nextRunAt: Date) -> ScheduledTask {
        ScheduledTask(
            title: "Task", prompt: "Do it", workspaceID: WorkspaceID(), workspacePathSnapshot: "/tmp",
            runAsUser: "sam", runAsUID: 501, provider: .distill, providerInstanceID: "distill",
            model: "auto", reasoningEffort: .high, recurrence: recurrence, timeZoneIdentifier: "UTC",
            isEnabled: true, nextRunAt: nextRunAt, createdAt: Date(), updatedAt: Date()
        )
    }
}
