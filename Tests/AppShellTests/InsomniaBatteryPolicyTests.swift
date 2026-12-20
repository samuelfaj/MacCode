import XCTest
import AppKit
@testable import AppShell
import CoreModel
import Persistence

/// WHY: Insomnia on battery used to hold PreventUserIdleDisplaySleep, so the
/// screen stayed lit and drained the MacBook. Only the system-sleep
/// assertions may survive on battery by default; the user may opt into
/// keeping the display awake on battery too.
final class InsomniaBatteryPolicyTests: XCTestCase {
    private let awakeInputs = (
        allowDisplaySleep: false,
        allowScreenSaverAfter45MinutesOfInactivity: false,
        inactiveLongEnoughForScreenSaver: false
    )

    func test_displayPreventionHoldsOnlyWhileOnExternalPower() {
        XCTAssertTrue(InsomniaDisplaySleepPolicy.shouldPreventDisplaySleep(
            insomniaEnabled: true,
            onBattery: false,
            allowDisplaySleep: awakeInputs.allowDisplaySleep,
            allowDisplaySleepOnBattery: true,
            allowScreenSaverAfter45MinutesOfInactivity: awakeInputs.allowScreenSaverAfter45MinutesOfInactivity,
            inactiveLongEnoughForScreenSaver: awakeInputs.inactiveLongEnoughForScreenSaver
        ), "on AC an active Insomnia session keeps the display awake")
        XCTAssertFalse(InsomniaDisplaySleepPolicy.shouldPreventDisplaySleep(
            insomniaEnabled: true,
            onBattery: true,
            allowDisplaySleep: awakeInputs.allowDisplaySleep,
            allowDisplaySleepOnBattery: true,
            allowScreenSaverAfter45MinutesOfInactivity: awakeInputs.allowScreenSaverAfter45MinutesOfInactivity,
            inactiveLongEnoughForScreenSaver: awakeInputs.inactiveLongEnoughForScreenSaver
        ), "on battery the display must be allowed to sleep by default")
    }

    func test_displayPreventionOnBatteryOptInKeepsDisplayAwake() {
        XCTAssertTrue(InsomniaDisplaySleepPolicy.shouldPreventDisplaySleep(
            insomniaEnabled: true,
            onBattery: true,
            allowDisplaySleep: false,
            allowDisplaySleepOnBattery: false,
            allowScreenSaverAfter45MinutesOfInactivity: false,
            inactiveLongEnoughForScreenSaver: false
        ), "unchecking allow-display-sleep-on-battery keeps the display awake on battery")
        XCTAssertFalse(InsomniaDisplaySleepPolicy.shouldPreventDisplaySleep(
            insomniaEnabled: true,
            onBattery: true,
            allowDisplaySleep: true,
            allowDisplaySleepOnBattery: false,
            allowScreenSaverAfter45MinutesOfInactivity: false,
            inactiveLongEnoughForScreenSaver: false
        ), "the existing allow-display-sleep opt-out still wins on battery")
        XCTAssertFalse(InsomniaDisplaySleepPolicy.shouldPreventDisplaySleep(
            insomniaEnabled: true,
            onBattery: true,
            allowDisplaySleep: false,
            allowDisplaySleepOnBattery: false,
            allowScreenSaverAfter45MinutesOfInactivity: true,
            inactiveLongEnoughForScreenSaver: true
        ), "the 45-minute screen saver setting still releases the display assertion on battery")
        for flag in [true, false] {
            XCTAssertTrue(InsomniaDisplaySleepPolicy.shouldPreventDisplaySleep(
                insomniaEnabled: true,
                onBattery: false,
                allowDisplaySleep: false,
                allowDisplaySleepOnBattery: flag,
                allowScreenSaverAfter45MinutesOfInactivity: false,
                inactiveLongEnoughForScreenSaver: false
            ), "on AC the battery option is irrelevant")
        }
    }

    func test_displayPreventionKeepsExistingOptOuts() {
        let base = (insomniaEnabled: true, onBattery: false)
        XCTAssertFalse(InsomniaDisplaySleepPolicy.shouldPreventDisplaySleep(
            insomniaEnabled: base.insomniaEnabled,
            onBattery: base.onBattery,
            allowDisplaySleep: true,
            allowDisplaySleepOnBattery: true,
            allowScreenSaverAfter45MinutesOfInactivity: false,
            inactiveLongEnoughForScreenSaver: false
        ))
        XCTAssertFalse(InsomniaDisplaySleepPolicy.shouldPreventDisplaySleep(
            insomniaEnabled: base.insomniaEnabled,
            onBattery: base.onBattery,
            allowDisplaySleep: false,
            allowDisplaySleepOnBattery: true,
            allowScreenSaverAfter45MinutesOfInactivity: true,
            inactiveLongEnoughForScreenSaver: true
        ), "the 45-minute screen saver setting still releases the display assertion")
        XCTAssertFalse(InsomniaDisplaySleepPolicy.shouldPreventDisplaySleep(
            insomniaEnabled: false,
            onBattery: false,
            allowDisplaySleep: false,
            allowDisplaySleepOnBattery: true,
            allowScreenSaverAfter45MinutesOfInactivity: false,
            inactiveLongEnoughForScreenSaver: false
        ), "an inactive session never holds an assertion")
    }

    // MARK: - Sidebar wiring

    @MainActor
    private final class FakePowerManager: InsomniaPowerManaging {
        var onBatteryValues: [Bool] = []
        func activate(reason: String, options: InsomniaPowerOptions) -> Bool { true }
        func deactivate() {}
        func releaseProcessAssertions() {}
        func setOnBattery(_ onBattery: Bool) { onBatteryValues.append(onBattery) }
    }

    @MainActor
    private final class FakePowerMonitor: ExternalPowerMonitoring {
        var currentPowerState: ExternalPowerState
        var onPowerStateChanged: (@MainActor (ExternalPowerState) -> Void)?
        init(powerState: ExternalPowerState) { self.currentPowerState = powerState }
        func start() {}
        func stop() {}
        @MainActor
        func send(_ state: ExternalPowerState) {
            currentPowerState = state
            onPowerStateChanged?(state)
        }
    }

    @MainActor
    func test_powerSourceChangesReachThePowerManager() throws {
        let dir = NSTemporaryDirectory() + "RC2InsomniaBattery-" + UUID().uuidString
        let ctx = try AppContext(channel: .debug, appSupportOverride: dir)
        let router = AppCommandRouter(context: ctx)
        ctx.router = router
        SettingsStore(db: ctx.db).save(AppSettings(insomniaEnabled: true))
        let monitor = FakePowerMonitor(powerState: .externalPower)
        let power = FakePowerManager()
        let vm = SidebarViewModel(
            context: ctx,
            router: router,
            insomniaPower: power,
            powerMonitor: monitor,
            insomniaBatteryPrompt: { $0(.keepEnabled) },
            operationErrorPresenter: { _, _ in }
        )
        XCTAssertTrue(vm.insomniaEnabled)

        power.onBatteryValues.removeAll()
        monitor.send(.battery)
        XCTAssertEqual(power.onBatteryValues, [true],
                       "unplugging must tell the power manager to drop the display assertion")

        monitor.send(.externalPower)
        XCTAssertEqual(power.onBatteryValues, [true, false],
                       "plugging back in must let the display assertion return")
        XCTAssertTrue(vm.insomniaEnabled, "power-source changes must not end the Insomnia session")
    }
}
