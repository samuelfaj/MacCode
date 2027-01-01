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
    @Published private(set) var mode = LowPowerMode(isEnabled: true, isMacSavingEnergy: false, isOnBattery: false)
    /// Why the switch could not be saved.
    @Published private(set) var saveError: String?

    private let read: () -> LowPowerMode
    private let powerSource = MacOSExternalPowerMonitor()
    private var animationSink: AnyCancellable?
    private var isStarted = false

    init(read: @escaping () -> LowPowerMode = {
        LowPowerMode.invalidate()
        return .current()
    }) {
        self.read = read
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

    /// Flips the user's switch. It shows at once, and goes back when Distill could not save it.
    func setEnabled(_ enabled: Bool, save: @escaping (Bool) async throws -> Void) {
        guard enabled != mode.isEnabled else { return }
        mode.isEnabled = enabled
        saveError = nil
        Task {
            do {
                try await save(enabled)
            } catch {
                saveError = L("Distill could not save the low power switch: %1$@", error.localizedDescription)
            }
            refresh()
        }
    }
}

extension LowPowerMode {
    static let symbol = "battery.25percent"

    /// One line for the sidebar, which shows the mode only while the Mac saves energy.
    var summary: String {
        if !isEnabled { return L("Off") }
        return holdsAutomaticWork ? L("Schedules wait for the charger") : L("On, plugged in")
    }

    /// What it does right now.
    var explanation: String {
        if !isEnabled { return L("Off. Agents work at full speed even while this Mac saves energy.") }
        if holdsAutomaticWork {
            return L("Active on battery. Repeating schedules, loops and goals wait for the charger. Commands and Bots use about half the energy and take two to three times as long. What you ask for yourself still runs.")
        }
        if isActive {
            return L("Active, plugged in. Only animations are reduced. On battery, repeating schedules, loops and goals wait for the charger, and commands and Bots run slower to use about half the energy.")
        }
        return L("On. It starts when this Mac enters its Low Power Mode, and does more on battery.")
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

/// The mode in the sidebar footer, while the Mac saves energy: what it does now, and the switch.
struct SidebarLowPowerRow: View {
    @ObservedObject var monitor = LowPowerMonitor.shared
    let save: (Bool) async throws -> Void

    var body: some View {
        if monitor.mode.isMacSavingEnergy {
            let help = monitor.saveError ?? monitor.mode.explanation
            HStack(alignment: .center, spacing: DS.Space.sm) {
                SidebarFooterSwitch(
                    isOn: monitor.mode.isEnabled, tint: DS.Palette.warning,
                    label: L("Low power mode"), help: help, identifier: "sidebar.lowPower.toggle"
                ) { monitor.setEnabled(!monitor.mode.isEnabled, save: save) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("Low power mode"))
                        .font(DS.Font.body)
                        .foregroundColor(DS.Palette.text)
                    Text(monitor.saveError ?? monitor.mode.summary)
                        .font(DS.Font.caption2)
                        .foregroundColor(monitor.saveError == nil ? DS.Palette.textTertiary : DS.Palette.danger)
                        .accessibilityIdentifier("sidebar.lowPower.status")
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
                .help(help)
                Image(systemName: LowPowerMode.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(monitor.mode.isActive ? DS.Palette.warning : DS.Palette.textTertiary)
                    .frame(width: 36, height: 36)
                    .accessibilityHidden(true)
            }
            .frame(height: 40)
        }
    }
}

/// The switch of a row in the sidebar footer.
struct SidebarFooterSwitch: View {
    let isOn: Bool
    let tint: Color
    let label: String
    let help: String
    let identifier: String
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            withAnimation(reduceMotion ? nil : DS.Motion.micro) { toggle() }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? tint : DS.Palette.surfaceRaised)
                    .overlay(
                        Capsule()
                            .stroke(isOn ? Color.clear : DS.Palette.lineStrong.opacity(0.7), lineWidth: DS.Border.hairline)
                    )
                Circle()
                    .fill(Color.white)
                    .shadow(color: Color.black.opacity(0.18), radius: 1, x: 0, y: 1)
                    .padding(2)
            }
            .frame(width: 32, height: 18)
        }
        .buttonStyle(.plain)
        // UX-SIDEBAR-P3-INSOMNIAHIT: 36x36 matches the hit area at the other end of the row.
        .frame(width: 36, height: 36)
        .contentShape(Rectangle())
        .help(help)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? L("On") : L("Off"))
        .accessibilityHint(help)
        .accessibilityIdentifier(identifier)
    }
}
