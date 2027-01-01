import CoreGraphics
import CoreModel
import Foundation
import os

/// The low power mode, as this Mac, its power source and the user make it right now.
///
/// It enters and leaves together with the Mac's own Low Power Mode. What the user turns on or off by hand holds until the
/// Mac enters or leaves it the next time. Both live in Distill's home, so MacCode, the terminal and every running agent
/// agree, wherever the user changed them.
public struct LowPowerMode: Equatable, Sendable {
    /// The mode enters and leaves together with the Mac; on unless the user turned that off.
    public var isAutomatic: Bool
    /// What the user chose by hand, while it holds.
    public var byHand: Bool?
    /// The Mac is in its own Low Power Mode.
    public var isMacSavingEnergy: Bool
    public var isOnBattery: Bool
    /// Nobody is looking at this Mac, so it is awake only for its work.
    public var isDisplayAsleep: Bool

    public init(
        isAutomatic: Bool = true, byHand: Bool? = nil, isMacSavingEnergy: Bool, isOnBattery: Bool,
        isDisplayAsleep: Bool = false
    ) {
        self.isAutomatic = isAutomatic
        self.byHand = byHand
        self.isMacSavingEnergy = isMacSavingEnergy
        self.isOnBattery = isOnBattery
        self.isDisplayAsleep = isDisplayAsleep
    }

    public var isActive: Bool { byHand ?? follows }

    /// What the mode does without the user.
    private var follows: Bool { isAutomatic && isMacSavingEnergy }

    /// The user wants full speed, whatever the Mac does.
    public var isTurnedOff: Bool { !(byHand ?? isAutomatic) }

    /// Work nobody asked for right now (scheduled tasks, loops, the next round of a goal) waits for the charger.
    public var holdsAutomaticWork: Bool { isActive && isOnBattery }

    /// Commands and Bots run on the efficient cores at a low clock: about half the energy, two to three times the time.
    /// Not with the display asleep: the Mac then stays awake only for them, and its idle draw over the extra time costs
    /// more than the slower clock saves.
    public var slowsCommands: Bool { holdsAutomaticWork && !isDisplayAsleep }

    /// Names a file that stands in for the battery of this computer, which a guest cannot see. Distill reads it too.
    public static let hostPowerFileEnvironmentKey = "DISTILL_HOST_POWER_FILE"

    private struct HostPower: Codable {
        var low_power_mode: Bool
        var on_battery: Bool
        var display_off: Bool
    }

    /// The content of that file. The guest has no switch of its own, so a mode that is off reads as a Mac that saves
    /// no energy.
    public var hostPowerFileContents: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let power = HostPower(low_power_mode: isActive, on_battery: isOnBattery, display_off: isDisplayAsleep)
        return (try? encoder.encode(power)) ?? Data()
    }

    private static let cache = OSAllocatedUnfairLock<(readAt: Date, mode: LowPowerMode)?>(initialState: nil)

    /// Safe on any thread. Reads one small file and a few system flags at most every two seconds.
    public static func current(now: Date = Date()) -> LowPowerMode {
        if let cached = cache.withLock({ $0 }), abs(now.timeIntervalSince(cached.readAt)) < 2 { return cached.mode }
        let mode = read(environment: ProcessInfo.processInfo.environment)
        cache.withLock { $0 = (now, mode) }
        return mode
    }

    static func read(environment: [String: String]) -> LowPowerMode {
        var mode: LowPowerMode
        if let path = environment[hostPowerFileEnvironmentKey] {
            let power = (try? Data(contentsOf: URL(fileURLWithPath: path)))
                .flatMap { try? JSONDecoder().decode(HostPower.self, from: $0) }
            mode = LowPowerMode(
                isMacSavingEnergy: power?.low_power_mode ?? false,
                isOnBattery: power?.on_battery ?? false,
                isDisplayAsleep: power?.display_off ?? false
            )
        } else if BotComputerDockerCLI.isRunningUnderXCTest {
            // Tests must give the same result on every Mac, and leave what its user chose alone.
            return LowPowerMode(isMacSavingEnergy: false, isOnBattery: false)
        } else {
            let display = CGMainDisplayID()
            mode = LowPowerMode(
                isMacSavingEnergy: ProcessInfo.processInfo.isLowPowerModeEnabled,
                isOnBattery: AgentResourceReaper.isOnBattery(),
                isDisplayAsleep: display == 0 || CGDisplayIsAsleep(display) != 0
            )
        }
        let home = DistillProvisioner.homeURL(environment: environment)
        mode.isAutomatic = isAutomatic(home: home)
        mode.byHand = standingChoice(at: choiceFile(home: home), in: mode)
        return mode
    }

    /// What the user chose by hand. Distill reads, writes and removes this file too.
    private struct Choice: Codable {
        var on: Bool
        /// Whether the Mac was in its Low Power Mode then. The choice ends when that changes.
        var low_power_mode: Bool
    }

    static func choiceFile(home: URL) -> URL { home.appendingPathComponent("low-power.json") }

    /// The user's choice, if it still holds. One that is over is removed: left in place, it would come back the next time
    /// the Mac is as it was then.
    private static func standingChoice(at file: URL, in mode: LowPowerMode) -> Bool? {
        guard let data = try? Data(contentsOf: file),
              let choice = try? JSONDecoder().decode(Choice.self, from: data) else { return nil }
        if mode.isAutomatic, choice.low_power_mode != mode.isMacSavingEnergy {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return choice.on
    }

    /// Turns the mode on or off by hand, in MacCode and in every running Distill process.
    public static func choose(_ on: Bool, environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        defer { invalidate() }
        let mode = read(environment: environment)
        let file = choiceFile(home: DistillProvisioner.homeURL(environment: environment))
        if on != mode.follows {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try encoder.encode(Choice(on: on, low_power_mode: mode.isMacSavingEnergy)).write(to: file, options: .atomic)
        } else if mode.byHand != nil {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// Makes the next `current()` read everything again, after a change this process knows of.
    public static func invalidate() {
        cache.withLock { $0 = nil }
    }

    static func isAutomatic(home: URL) -> Bool {
        guard let text = try? String(contentsOf: home.appendingPathComponent("config.toml"), encoding: .utf8) else {
            return true
        }
        return isAutomatic(config: text)
    }

    /// `[power] low_power_mode`; a missing key means on, as in Distill.
    static func isAutomatic(config text: String) -> Bool {
        var inPower = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inPower = line.hasPrefix("[power]")
                continue
            }
            guard inPower, let equals = line.firstIndex(of: "="),
                  line[..<equals].trimmingCharacters(in: .whitespaces) == "low_power_mode" else { continue }
            return !line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces).hasPrefix("false")
        }
        return true
    }
}
