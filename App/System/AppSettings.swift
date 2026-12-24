import AppKit
import Observation
import ServiceManagement
import OxtunKit

/// App-wide, non-secret settings in UserDefaults.
@MainActor
@Observable
final class AppSettings {
    private enum Key {
        static let showInDock = "showInDock"
        static let notifications = "notifications"
    }

    @ObservationIgnored private let defaults: UserDefaults

    var showInDock: Bool { didSet { defaults.set(showInDock, forKey: Key.showInDock); applyActivationPolicy() } }
    /// Notify when a tunnel stops working, recovers or fails. On unless turned off.
    var notifications: Bool { didSet { defaults.set(notifications, forKey: Key.notifications) } }
    private(set) var launchAtLogin = false
    var launchAtLoginError: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showInDock = defaults.bool(forKey: Key.showInDock)
        notifications = defaults.object(forKey: Key.notifications) as? Bool ?? true
        refreshLaunchAtLogin()
    }

    func applyActivationPolicy() {
        NSApp?.setActivationPolicy(showInDock ? .regular : .accessory)
    }

    func refreshLaunchAtLogin() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = String(localized: "Couldn\u{2019}t change the login item. Check System Settings \u{203A} General \u{203A} Login Items & Extensions.")
        }
        refreshLaunchAtLogin()
    }
}
