import AppKit
import Foundation

@MainActor
public final class PetSystemActivityMonitor {
    public var onScreenLockChanged: ((Bool) -> Void)?
    public var onWake: (() -> Void)?
    public var onScreenParametersChanged: (() -> Void)?
    public var onDockContentsMayHaveChanged: (() -> Void)?
    public var onAccessibilityDisplayOptionsChanged: (() -> Void)?
    /// The Mac was plugged in or unplugged, or Low Power Mode was switched.
    public var onPowerChanged: (() -> Void)?

    private let workspaceNotificationCenter: NotificationCenter
    private let applicationNotificationCenter: NotificationCenter
    private let powerMonitor: ExternalPowerMonitoring
    private var notificationTokens: [(NotificationCenter, NSObjectProtocol)] = []

    public init(
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        applicationNotificationCenter: NotificationCenter = .default,
        powerMonitor: ExternalPowerMonitoring = MacOSExternalPowerMonitor()
    ) {
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.applicationNotificationCenter = applicationNotificationCenter
        self.powerMonitor = powerMonitor
    }

    public func start() {
        guard notificationTokens.isEmpty else { return }
        let workspaceCenter = workspaceNotificationCenter
        observe(workspaceCenter, name: NSWorkspace.sessionDidResignActiveNotification) { [weak self] in
            self?.onScreenLockChanged?(true)
        }
        observe(workspaceCenter, name: NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] in
            self?.onScreenLockChanged?(false)
        }
        observe(workspaceCenter, name: NSWorkspace.willSleepNotification) { [weak self] in
            self?.onScreenLockChanged?(true)
        }
        observe(workspaceCenter, name: NSWorkspace.didWakeNotification) { [weak self] in
            self?.onScreenLockChanged?(false)
            self?.onWake?()
        }
        observe(workspaceCenter, name: NSWorkspace.screensDidSleepNotification) { [weak self] in
            self?.onScreenLockChanged?(true)
        }
        observe(workspaceCenter, name: NSWorkspace.screensDidWakeNotification) { [weak self] in
            self?.onScreenLockChanged?(false)
            self?.onWake?()
        }
        observe(workspaceCenter, name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) { [weak self] in
            self?.onAccessibilityDisplayOptionsChanged?()
        }
        // Unpinned running apps add/remove Dock tiles without changing the
        // display's visibleFrame. Reconcile the pet when that shelf width can
        // change, and again when RemoteCode becomes active after Dock edits.
        observe(workspaceCenter, name: NSWorkspace.didLaunchApplicationNotification) { [weak self] in
            self?.onDockContentsMayHaveChanged?()
        }
        observe(workspaceCenter, name: NSWorkspace.didTerminateApplicationNotification) { [weak self] in
            self?.onDockContentsMayHaveChanged?()
        }
        observe(applicationNotificationCenter, name: NSApplication.didBecomeActiveNotification) { [weak self] in
            self?.onDockContentsMayHaveChanged?()
        }
        observe(applicationNotificationCenter, name: NSApplication.didChangeScreenParametersNotification) { [weak self] in
            self?.onScreenParametersChanged?()
        }
        observe(applicationNotificationCenter, name: .NSProcessInfoPowerStateDidChange) { [weak self] in
            self?.onPowerChanged?()
        }
        powerMonitor.onPowerStateChanged = { [weak self] _ in self?.onPowerChanged?() }
        powerMonitor.start()
    }

    public func stop() {
        powerMonitor.stop()
        for (center, token) in notificationTokens {
            center.removeObserver(token)
        }
        notificationTokens.removeAll()
    }

    private func observe(
        _ center: NotificationCenter,
        name: Notification.Name,
        handler: @escaping @MainActor () -> Void
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            Task { @MainActor in handler() }
        }
        notificationTokens.append((center, token))
    }
}
