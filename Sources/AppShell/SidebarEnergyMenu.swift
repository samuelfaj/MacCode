import AgentRuntime
import CoreModel
import DesignSystemKit
import Surfaces
import SwiftUI

/// A row of the sidebar footer: what it is, what it says now, and a click that opens more.
struct SidebarFooterRow<Leading: View>: View {
    let title: String
    /// The same thing said at different lengths, longest first. The first one that fits is shown.
    let details: [String]
    var detailColor = DS.Palette.textSecondary
    let trailingSymbol: String
    @ViewBuilder let leading: Leading

    var body: some View {
        HStack(spacing: DS.Space.md) {
            leading
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(DS.Font.bodyStrong)
                    .foregroundColor(DS.Palette.text)
                ViewThatFits(in: .horizontal) {
                    ForEach(details, id: \.self) { Text($0) }
                }
                .font(DS.Font.caption)
                .foregroundColor(detailColor)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: trailingSymbol)
                .font(DS.Font.caption2.weight(.semibold))
                .foregroundColor(DS.Palette.textSecondary)
                .frame(width: 16)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, DS.Space.sm)
        .frame(height: 44)
        .contentShape(Rectangle())
        .dsHoverFill()
    }
}

/// The modes that change how much energy agents use, behind one row that names those in effect.
struct SidebarEnergyMenu: View {
    @ObservedObject var vm: SidebarViewModel
    @ObservedObject var monitor = LowPowerMonitor.shared
    @State private var isOpen = false

    var body: some View {
        let status = Self.status(monitor.mode, insomnia: vm.insomniaEnabled, saveError: monitor.saveError)
        Button { isOpen.toggle() } label: {
            SidebarFooterRow(
                title: L("Modes"), details: status,
                detailColor: monitor.saveError == nil ? DS.Palette.textSecondary : DS.Palette.danger,
                trailingSymbol: "chevron.up.chevron.down"
            ) {
                // One neutral icon: a battery drawn almost empty read as a warning about the charge.
                SidebarEnergyModes.symbol(
                    "switch.2",
                    monitor.mode.isActive || vm.insomniaEnabled ? DS.Palette.accent : DS.Palette.textSecondary
                )
            }
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            SidebarEnergyModes(vm: vm, monitor: monitor, onEscape: { isOpen = false })
        }
        .help(status[0])
        .accessibilityLabel(L("Modes"))
        .accessibilityValue(status[0])
        .accessibilityIdentifier("sidebar.energy.menu")
    }

    /// Every mode in effect, then the effect the user may wonder about; without the latter where it does not fit.
    static func status(_ lowPower: LowPowerMode, insomnia: Bool, saveError: String? = nil) -> [String] {
        if let saveError { return [saveError] }
        var modes: [String] = []
        if lowPower.isActive { modes.append(L("Low power mode")) }
        if insomnia { modes.append(L("Insomnia")) }
        if modes.isEmpty { return [L("None on")] }
        let names = modes.joined(separator: " · ")
        return lowPower.holdsAutomaticWork ? [names + " · " + L("Schedules wait for the charger"), names] : [names]
    }
}

/// The menu of the Energy row: each mode with its effect right now and its switch.
struct SidebarEnergyModes: View {
    @ObservedObject var vm: SidebarViewModel
    @ObservedObject var monitor: LowPowerMonitor
    var onEscape: () -> Void = {}
    @State private var escapeMonitor: Any?

    static let insomniaSymbol = "moon.zzz.fill"

    /// Escape closes the menu and goes no further; every other key goes on.
    static func takingEscape(_ event: NSEvent, close: () -> Void) -> NSEvent? {
        guard event.keyCode == 53 else { return event }
        close()
        return nil
    }

    var body: some View {
        let options = insomniaOptions
        return VStack(alignment: .leading, spacing: DS.Space.md) {
            modeRow(
                L("Low power mode"), symbol: LowPowerMode.symbol, tint: DS.Palette.warning,
                detail: monitor.saveError ?? monitor.mode.summary,
                detailColor: monitor.saveError == nil ? DS.Palette.textSecondary : DS.Palette.danger,
                help: monitor.mode.explanation,
                isOn: Binding(get: { monitor.mode.isEnabled }, set: { isOn in
                    monitor.setEnabled(isOn) { [weak context = vm.context] in try await context?.setLowPowerMode($0) }
                }),
                identifier: "sidebar.lowPower.toggle"
            )
            AgentCompactMenuDivider()
            modeRow(
                L("Insomnia"), symbol: Self.insomniaSymbol, tint: DS.Palette.ultracode,
                detail: insomniaSummary,
                help: L("Insomnia keeps this Mac awake while the toggle is on. Settings can allow display sleep, closed-display sleep, or the screen saver without ending the session."),
                isOn: Binding(get: { vm.insomniaEnabled }, set: { vm.setInsomniaEnabled($0) }),
                identifier: "sidebar.insomnia.toggle"
            )
            // Shown while Insomnia is off too: without the lid option it asks for an administrator when it is turned on.
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                ForEach(options, id: \.id) { option in
                    Toggle(option.title, isOn: option.isOn)
                        .accessibilityIdentifier("sidebar.insomnia.\(option.id)")
                }
            }
            .toggleStyle(.checkbox)
            .font(DS.Font.bodyDense)
            .foregroundColor(DS.Palette.textSecondary)
            .padding(.leading, 28 + DS.Space.md)
        }
        .padding(DS.Space.xl)
        .frame(
            width: AgentModelMenuWidth.estimatedWidth(titles: options.map(\.title), min: 328, max: 384),
            alignment: .leading
        )
        .tint(DS.Palette.accent)
        .background(DS.Palette.surface)
        // The keyboard stays in the window below, where Escape stops the agent. An open menu takes that key first.
        .onAppear {
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
                Self.takingEscape($0, close: onEscape)
            }
        }
        .onDisappear {
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            escapeMonitor = nil
        }
    }

    /// The name is a button of its own: the Mac does not flip a switch when its label is clicked.
    private func modeRow(
        _ title: String, symbol name: String, tint: Color, detail: String, detailColor: Color = DS.Palette.textSecondary,
        help: String, isOn: Binding<Bool>, identifier: String
    ) -> some View {
        HStack(spacing: DS.Space.md) {
            Button { isOn.wrappedValue.toggle() } label: {
                HStack(spacing: DS.Space.md) {
                    Self.symbol(name, isOn.wrappedValue ? tint : DS.Palette.textSecondary)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(DS.Font.bodyStrong)
                            .foregroundColor(DS.Palette.text)
                        Text(detail)
                            .font(DS.Font.caption)
                            .foregroundColor(detailColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(help)
            .accessibilityHidden(true)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityHint(detail)
                .accessibilityIdentifier(identifier)
        }
    }

    private var insomniaOptions: [(id: String, title: String, isOn: Binding<Bool>)] {
        [
            ("allowDisplaySleep", L("Allow display to sleep"), Binding(
                get: { vm.insomniaAllowDisplaySleep }, set: { vm.setInsomniaAllowDisplaySleep($0) }
            )),
            ("allowDisplaySleepOnBattery", L("Allow display to sleep on battery"), Binding(
                get: { vm.insomniaAllowDisplaySleepOnBattery }, set: { vm.setInsomniaAllowDisplaySleepOnBattery($0) }
            )),
            ("allowSystemSleepWhenLidClosed", L("Allow system sleep when lid closed"), Binding(
                get: { vm.insomniaAllowSystemSleepWhenDisplayClosed },
                set: { vm.setInsomniaAllowSystemSleepWhenDisplayClosed($0) }
            )),
            ("allowScreenSaver", L("Allow screen saver after 45 min idle"), Binding(
                get: { vm.insomniaAllowScreenSaverAfter45MinutesOfInactivity },
                set: { vm.setInsomniaAllowScreenSaverAfter45MinutesOfInactivity($0) }
            )),
        ]
    }

    var insomniaSummary: String {
        if !vm.insomniaEnabled { return L("Mac sleeps as usual") }
        if vm.insomniaRests { return L("Mac can sleep, nothing is running") }
        return vm.insomniaAllowSystemSleepWhenDisplayClosed ? L("Mac stays awake until the lid closes") : L("Mac stays awake")
    }

    static func symbol(_ name: String, _ tint: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 16))
            .foregroundColor(tint)
            .accessibilityHidden(true)
    }
}
