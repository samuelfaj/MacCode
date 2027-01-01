import XCTest
@testable import AgentRuntime

/// The mode lives in two files of Distill's home. If this reader disagreed with Distill, MacCode would hold schedules the
/// agents consider free, or the other way around.
final class LowPowerModeTests: XCTestCase {
    func test_missingSwitchMeansAutomaticAsInDistill() {
        XCTAssertTrue(LowPowerMode.isAutomatic(config: ""))
        XCTAssertTrue(LowPowerMode.isAutomatic(config: "[power]\nprevent_sleep = true\n"))
        XCTAssertTrue(LowPowerMode.isAutomatic(home: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")))
    }

    func test_onlyThePowerSectionDecides() {
        XCTAssertFalse(LowPowerMode.isAutomatic(config: "[power]\nfollow_low_power_mode = false # off for the trip\n"))
        XCTAssertFalse(LowPowerMode.isAutomatic(config: "[ui]\ntheme = \"dark\"\n\n[power] # energy\n  follow_low_power_mode=false\n"))
        XCTAssertTrue(LowPowerMode.isAutomatic(config: "[power]\nfollow_low_power_mode = true\n"))
        XCTAssertTrue(LowPowerMode.isAutomatic(config: "[other]\nfollow_low_power_mode = false\n"))
        XCTAssertTrue(LowPowerMode.isAutomatic(config: "[power]\n# follow_low_power_mode = false\n"))
        XCTAssertFalse(LowPowerMode.isAutomatic(config: "[power]\nfollow_low_power_mode = false\n[power.other]\nfollow_low_power_mode = true\n"))
    }

    /// The switch of 2.0.265 stayed on after the Mac had left its Low Power Mode, so its user turned it off by hand. The
    /// mode must still come with the Mac's next one.
    func test_theSwitchOfOlderVersionsDoesNotKeepTheModeFromFollowingTheMac() throws {
        let mac = try Mac(config: "[power]\nlow_power_mode = false\n")
        XCTAssertTrue(try mac.isOn(savingEnergy: true))
        XCTAssertFalse(try mac.isOn(savingEnergy: false))
    }

    /// The guest has no switch of its own, so a user who turned the mode off must reach it through this file.
    func test_theHostPowerFileCarriesTheBatteryAndTheSwitch() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("low-power-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("host-power.json")
        let guest = ["DISTILL_HOME": home.path, LowPowerMode.hostPowerFileEnvironmentKey: file.path]
        XCTAssertFalse(LowPowerMode.read(environment: guest).isActive, "no file reads as mains power")

        var mac = LowPowerMode(isMacSavingEnergy: true, isOnBattery: true, isDisplayAsleep: true)
        try mac.hostPowerFileContents.write(to: file)
        XCTAssertEqual(
            String(decoding: mac.hostPowerFileContents, as: UTF8.self),
            #"{"display_off":true,"low_power_mode":true,"on_battery":true}"#, "the keys are Distill's"
        )
        XCTAssertEqual(LowPowerMode.read(environment: guest), mac)

        mac.byHand = false
        try mac.hostPowerFileContents.write(to: file)
        XCTAssertFalse(LowPowerMode.read(environment: guest).holdsAutomaticWork)
    }

    func test_commandsKeepFullSpeedPluggedInOrWithTheDisplayAsleep() {
        var mode = LowPowerMode(isMacSavingEnergy: true, isOnBattery: true)
        XCTAssertTrue(mode.slowsCommands)
        mode.isDisplayAsleep = true
        XCTAssertFalse(mode.slowsCommands)
        XCTAssertTrue(mode.holdsAutomaticWork, "a dark display does not charge the battery")
        mode = LowPowerMode(isMacSavingEnergy: true, isOnBattery: false)
        XCTAssertFalse(mode.slowsCommands)
    }

    func test_automaticWorkWaitsOnlyOnBatteryWhileTheModeIsActive() {
        for isAutomatic in [true, false] {
            for isMacSavingEnergy in [true, false] {
                for isOnBattery in [true, false] {
                    let mode = LowPowerMode(
                        isAutomatic: isAutomatic, isMacSavingEnergy: isMacSavingEnergy, isOnBattery: isOnBattery
                    )
                    XCTAssertEqual(mode.isActive, isAutomatic && isMacSavingEnergy)
                    XCTAssertEqual(mode.holdsAutomaticWork, isAutomatic && isMacSavingEnergy && isOnBattery)
                }
            }
        }
    }

    /// A Mac whose Low Power Mode comes and goes, and the home that MacCode shares with Distill.
    private final class Mac {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("low-power-\(UUID().uuidString)")
        var choice: URL { LowPowerMode.choiceFile(home: home) }

        init(config: String = "") throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try config.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        }
        deinit { try? FileManager.default.removeItem(at: home) }

        private func environment(savingEnergy: Bool) throws -> [String: String] {
            let power = home.appendingPathComponent("power.json")
            try LowPowerMode(isMacSavingEnergy: savingEnergy, isOnBattery: true).hostPowerFileContents.write(to: power)
            return ["DISTILL_HOME": home.path, LowPowerMode.hostPowerFileEnvironmentKey: power.path]
        }
        func isOn(savingEnergy: Bool) throws -> Bool {
            try LowPowerMode.read(environment: environment(savingEnergy: savingEnergy)).isActive
        }
        func turn(_ on: Bool, savingEnergy: Bool) throws {
            try LowPowerMode.choose(on, environment: environment(savingEnergy: savingEnergy))
            XCTAssertEqual(try isOn(savingEnergy: savingEnergy), on, "the switch answers at once")
        }
    }

    /// The user turns it off once. Without an end to that, the mode would never again start with the Mac's.
    func test_turnedOffByHandItComesBackWithTheMacsNextLowPowerMode() throws {
        let mac = try Mac()
        try mac.turn(false, savingEnergy: true)
        XCTAssertFalse(try mac.isOn(savingEnergy: true), "holds while the Mac stays as it is")
        XCTAssertFalse(try mac.isOn(savingEnergy: false))
        XCTAssertTrue(try mac.isOn(savingEnergy: true), "the Mac entered its mode again")
    }

    func test_turnedOnByHandItStillLeavesWithTheMac() throws {
        let mac = try Mac()
        try mac.turn(true, savingEnergy: false)
        XCTAssertTrue(try mac.isOn(savingEnergy: true))
        XCTAssertFalse(try mac.isOn(savingEnergy: false), "the Mac left its mode")
    }

    func test_choosingWhatTheModeDoesAnywayLeavesNoChoiceBehind() throws {
        let mac = try Mac()
        try mac.turn(false, savingEnergy: true)
        try mac.turn(true, savingEnergy: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mac.choice.path))
        try mac.turn(true, savingEnergy: true)
    }

    func test_aModeThatDoesNotFollowTheMacIsTheUsersAlone() throws {
        let mac = try Mac(config: "[power]\nfollow_low_power_mode = false\n")
        XCTAssertFalse(try mac.isOn(savingEnergy: true))
        try mac.turn(true, savingEnergy: true)
        XCTAssertTrue(try mac.isOn(savingEnergy: false))
        XCTAssertTrue(try mac.isOn(savingEnergy: true))
        try mac.turn(false, savingEnergy: false)
        XCTAssertFalse(try mac.isOn(savingEnergy: true))
    }

    /// Many processes find the same choice over at the same time. One that is late must not take away what the user chose
    /// meanwhile.
    func test_droppingAChoiceThatIsOverLeavesANewOneAlone() throws {
        let mac = try Mac()
        try mac.turn(false, savingEnergy: true)
        let over = try XCTUnwrap(LowPowerMode.choice(at: mac.choice))
        try mac.turn(true, savingEnergy: false)
        LowPowerMode.drop(over, at: mac.choice)
        XCTAssertTrue(try mac.isOn(savingEnergy: false), "the user just turned it on")
        LowPowerMode.drop(.init(on: true, low_power_mode: false), at: mac.choice)
        LowPowerMode.drop(over, at: mac.choice)
        XCTAssertFalse(try mac.isOn(savingEnergy: false))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: mac.choice.deletingLastPathComponent().path).filter { $0.hasPrefix("low-power") },
            [], "nothing stays behind"
        )
    }

    /// Distill reads this file with a parser of its own, and writes it for MacCode.
    func test_theChoiceIsWrittenAsDistillReadsIt() throws {
        let mac = try Mac()
        try mac.turn(false, savingEnergy: true)
        XCTAssertEqual(try String(contentsOf: mac.choice, encoding: .utf8), #"{"low_power_mode":true,"on":false}"#)
        try #"{"on":false,"low_power_mode":true}"#.write(to: mac.choice, atomically: true, encoding: .utf8)
        XCTAssertFalse(try mac.isOn(savingEnergy: true))
        for broken in ["", "{", #"{"on":false}"#] {
            try broken.write(to: mac.choice, atomically: true, encoding: .utf8)
            XCTAssertTrue(try mac.isOn(savingEnergy: true), broken)
        }
    }
}
