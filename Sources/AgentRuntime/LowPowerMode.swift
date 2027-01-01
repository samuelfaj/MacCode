import CoreGraphics
import CoreModel
import Foundation
import os

/// The low power mode, as this Mac, its power source and the user's switch make it right now.
///
/// It follows the Mac's own Low Power Mode. The switch lives in Distill's `config.toml`, so MacCode, the terminal and
/// every running agent agree on it, whichever of them the user turned it off in.
public struct LowPowerMode: Equatable, Sendable {
    /// The user's switch; on unless turned off.
    public var isEnabled: Bool
    /// The Mac is in its own Low Power Mode.
    public var isMacSavingEnergy: Bool
    public var isOnBattery: Bool
    /// Nobody is looking at this Mac, so it is awake only for its work.
    public var isDisplayAsleep: Bool

    public init(isEnabled: Bool, isMacSavingEnergy: Bool, isOnBattery: Bool, isDisplayAsleep: Bool = false) {
        self.isEnabled = isEnabled
        self.isMacSavingEnergy = isMacSavingEnergy
        self.isOnBattery = isOnBattery
        self.isDisplayAsleep = isDisplayAsleep
    }

    public var isActive: Bool { isEnabled && isMacSavingEnergy }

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
        let isEnabled = isEnabled(home: DistillProvisioner.homeURL(environment: environment))
        if let path = environment[hostPowerFileEnvironmentKey] {
            let power = (try? Data(contentsOf: URL(fileURLWithPath: path)))
                .flatMap { try? JSONDecoder().decode(HostPower.self, from: $0) }
            return LowPowerMode(
                isEnabled: isEnabled,
                isMacSavingEnergy: power?.low_power_mode ?? false,
                isOnBattery: power?.on_battery ?? false,
                isDisplayAsleep: power?.display_off ?? false
            )
        }
        // Tests must give the same result on every Mac, whatever its battery does.
        if BotComputerDockerCLI.isRunningUnderXCTest {
            return LowPowerMode(isEnabled: isEnabled, isMacSavingEnergy: false, isOnBattery: false)
        }
        let display = CGMainDisplayID()
        return LowPowerMode(
            isEnabled: isEnabled,
            isMacSavingEnergy: ProcessInfo.processInfo.isLowPowerModeEnabled,
            isOnBattery: AgentResourceReaper.isOnBattery(),
            isDisplayAsleep: display == 0 || CGDisplayIsAsleep(display) != 0
        )
    }

    /// Makes the next `current()` read everything again, after a change this process knows of.
    public static func invalidate() {
        cache.withLock { $0 = nil }
    }

    static func isEnabled(home: URL) -> Bool {
        guard let text = try? String(contentsOf: home.appendingPathComponent("config.toml"), encoding: .utf8) else {
            return true
        }
        return isEnabled(config: text)
    }

    /// `[power] low_power_mode`; a missing key means on, as in Distill.
    static func isEnabled(config text: String) -> Bool {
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
