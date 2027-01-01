import AgentRuntime
import AppKit
import Combine
import CoreModel
import DesignSystemKit
import Surfaces
import SwiftUI

/// The low power mode for views and for work that must react when it changes.
@MainActor
final class LowPowerMonitor: ObservableObject {
    static let shared = LowPowerMonitor()

    /// Plugged in and not saving energy until the first `refresh()`, so a view in a test looks the same on every Mac.
    @Published private(set) var mode = LowPowerMode(isMacSavingEnergy: false, isOnBattery: false)
    /// Why the switch could not be saved.
    @Published private(set) var saveError: String?

    private let read: () -> LowPowerMode
    private let choose: (Bool) throws -> Void
    private let powerSource = MacOSExternalPowerMonitor()
    private var animationSink: AnyCancellable?
    private var isStarted = false

    init(
        read: @escaping () -> LowPowerMode = {
            LowPowerMode.invalidate()
            return .current()
        },
        choose: @escaping (Bool) throws -> Void = { try LowPowerMode.choose($0) }
    ) {
        self.read = read
        self.choose = choose
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        animationSink = $mode.map(\.isActive).removeDuplicates().sink { AnimationRest.shared.isResting = $0 }
        powerSource.onPowerStateChanged = { [weak self] _ in self?.refresh() }
        powerSource.start()
        // The switch can also be flipped in a terminal, so the user coming back from one is a reason to read it again.
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, NSApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        refresh()
    }

    func refresh() {
        let now = read()
        if now != mode { mode = now }
    }

    /// Turns the mode on or off by hand, until this Mac enters or leaves its Low Power Mode the next time.
    func turn(_ on: Bool) {
        do {
            try choose(on)
            saveError = nil
        } catch {
            saveError = Self.failure(error)
        }
        refresh()
    }

    /// Whether the mode follows this Mac. It shows at once, and goes back when Distill could not save it.
    func setAutomatic(_ automatic: Bool, save: @escaping (Bool) async throws -> Void) {
        guard automatic != mode.isAutomatic else { return }
        mode.isAutomatic = automatic
        saveError = nil
        Task {
            do {
                try await save(automatic)
            } catch {
                saveError = Self.failure(error)
            }
            refresh()
        }
    }

    private static func failure(_ error: Error) -> String {
        L("The low power switch could not be saved: %1$@", error.localizedDescription)
    }
}

extension LowPowerMode {
    static let symbol = "battery.25percent"

    /// What it does right now, in one line beside a switch that already says on or off.
    var summary: String {
        if holdsAutomaticWork { return L("Schedules wait for the charger") }
        if isActive { return L("Plugged in, agents work at full speed") }
        if !isAutomatic { return L("Agents always work at full speed") }
        return isMacSavingEnergy
            ? L("Off until this Mac enters Low Power Mode again") : L("Starts with this Mac's Low Power Mode")
    }

    /// What it does right now.
    var explanation: String {
        if holdsAutomaticWork {
            return L("Active on battery. Repeating schedules, loops and goals wait for the charger. Commands and Bots use about half the energy and take two to three times as long. What you ask for yourself still runs.")
        }
        if isActive {
            return L("Active, plugged in. Only animations are reduced. On battery, repeating schedules, loops and goals wait for the charger, and commands and Bots run slower to use about half the energy.")
        }
        if !isAutomatic { return L("Off. Agents work at full speed even while this Mac saves energy.") }
        if isMacSavingEnergy {
            return L("You turned it off. Agents work at full speed until this Mac enters its Low Power Mode again.")
        }
        return L("Off now. It turns on and off together with this Mac's Low Power Mode, and does more on battery.")
    }
}

/// Tells in Schedule Tasks why a repeating task does not run now. Empty unless the low power mode holds it.
struct LowPowerScheduleNotice: View {
    @ObservedObject var monitor = LowPowerMonitor.shared

    var body: some View {
        if monitor.mode.holdsAutomaticWork {
            AgentChoiceCallout(
                icon: LowPowerMode.symbol, tint: DS.Palette.warning,
                text: L("Low power mode: repeating tasks wait for the charger, then each one runs once. One-time tasks and Run Now still run on battery.")
            )
            .padding(.horizontal, DS.Space.xxl)
            .padding(.bottom, DS.Space.xl)
            .accessibilityIdentifier("scheduledTasks.lowPower.notice")
        }
    }
}
