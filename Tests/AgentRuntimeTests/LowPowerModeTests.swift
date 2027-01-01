import XCTest
@testable import AgentRuntime

/// The switch is one key in Distill's `config.toml`. If this reader disagreed with Distill, MacCode would hold schedules
/// the agents consider free, or the other way around.
final class LowPowerModeTests: XCTestCase {
    func test_missingSwitchMeansOnAsInDistill() {
        XCTAssertTrue(LowPowerMode.isEnabled(config: ""))
        XCTAssertTrue(LowPowerMode.isEnabled(config: "[power]\nprevent_sleep = true\n"))
        XCTAssertTrue(LowPowerMode.isEnabled(home: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")))
    }

    func test_onlyThePowerSectionDecides() {
        XCTAssertFalse(LowPowerMode.isEnabled(config: "[power]\nlow_power_mode = false # off for the trip\n"))
        XCTAssertFalse(LowPowerMode.isEnabled(config: "[ui]\ntheme = \"dark\"\n\n[power] # energy\n  low_power_mode=false\n"))
        XCTAssertTrue(LowPowerMode.isEnabled(config: "[power]\nlow_power_mode = true\n"))
        XCTAssertTrue(LowPowerMode.isEnabled(config: "[other]\nlow_power_mode = false\n"))
        XCTAssertTrue(LowPowerMode.isEnabled(config: "[power]\n# low_power_mode = false\n"))
        XCTAssertFalse(LowPowerMode.isEnabled(config: "[power]\nlow_power_mode = false\n[power.other]\nlow_power_mode = true\n"))
    }

    /// The guest has no switch of its own, so a user who turned the mode off must reach it through this file.
    func test_theHostPowerFileCarriesTheBatteryAndTheSwitch() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("low-power-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("host-power.json")
        let guest = ["DISTILL_HOME": home.path, LowPowerMode.hostPowerFileEnvironmentKey: file.path]
        XCTAssertFalse(LowPowerMode.read(environment: guest).isActive, "no file reads as mains power")

        var mac = LowPowerMode(isEnabled: true, isMacSavingEnergy: true, isOnBattery: true, isDisplayAsleep: true)
        try mac.hostPowerFileContents.write(to: file)
        XCTAssertEqual(
            String(decoding: mac.hostPowerFileContents, as: UTF8.self),
            #"{"display_off":true,"low_power_mode":true,"on_battery":true}"#, "the keys are Distill's"
        )
        XCTAssertEqual(LowPowerMode.read(environment: guest), mac)

        mac.isEnabled = false
        try mac.hostPowerFileContents.write(to: file)
        XCTAssertFalse(LowPowerMode.read(environment: guest).holdsAutomaticWork)
    }

    func test_commandsKeepFullSpeedPluggedInOrWithTheDisplayAsleep() {
        var mode = LowPowerMode(isEnabled: true, isMacSavingEnergy: true, isOnBattery: true)
        XCTAssertTrue(mode.slowsCommands)
        mode.isDisplayAsleep = true
        XCTAssertFalse(mode.slowsCommands)
        XCTAssertTrue(mode.holdsAutomaticWork, "a dark display does not charge the battery")
        mode = LowPowerMode(isEnabled: true, isMacSavingEnergy: true, isOnBattery: false)
        XCTAssertFalse(mode.slowsCommands)
    }

    func test_automaticWorkWaitsOnlyOnBatteryWithBothSwitchesOn() {
        for isEnabled in [true, false] {
            for isMacSavingEnergy in [true, false] {
                for isOnBattery in [true, false] {
                    let mode = LowPowerMode(
                        isEnabled: isEnabled, isMacSavingEnergy: isMacSavingEnergy, isOnBattery: isOnBattery
                    )
                    XCTAssertEqual(mode.isActive, isEnabled && isMacSavingEnergy)
                    XCTAssertEqual(mode.holdsAutomaticWork, isEnabled && isMacSavingEnergy && isOnBattery)
                }
            }
        }
    }
}
