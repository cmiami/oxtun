import Foundation
import UserNotifications
import OxtunKit

/// Posts tunnel notices to Notification Center. macOS is asked for permission when there is first something
/// to say, and asks the user only once. While the app is in front its own windows show the same thing, and
/// macOS shows no banner.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let settings: AppSettings
    private let open: @MainActor (UUID) -> Void
    private let center = UNUserNotificationCenter.current()

    init(settings: AppSettings, open: @escaping @MainActor (UUID) -> Void) {
        self.settings = settings
        self.open = open
        super.init()
        center.delegate = self
    }

    /// Only the tunnel's name and a fixed sentence: a notification can be read on a locked screen, so
    /// nothing from the configuration or from the extension's own messages goes into it.
    func post(_ notice: TunnelNotice, for tunnel: Tunnel) {
        guard settings.notifications else { return }
        let content = UNMutableNotificationContent()
        content.title = tunnel.name
        content.body = notice.text
        // One notification per tunnel: a newer one takes the place of the last.
        let request = UNNotificationRequest(identifier: tunnel.id.uuidString, content: content, trigger: nil)
        Task {
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            try? await center.add(request)
        }
    }

    /// The user turned the app's notifications off in System Settings, or refused them when asked.
    static func isDenied() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let id = UUID(uuidString: response.notification.request.identifier) else { return }
        await open(id)
    }
}

private extension TunnelNotice {
    var text: String {
        switch self {
        case .stale: String(localized: "The server has stopped answering.", comment: "Notification under a tunnel\u{2019}s name: the tunnel is up, but its server no longer completes handshakes.")
        case .recovered: String(localized: "The tunnel is working again.", comment: "Notification under a tunnel\u{2019}s name, after an earlier one said that the server had stopped answering.")
        case .failedToConnect: String(localized: "Couldn\u{2019}t connect. Try again.")
        case .stopped: String(localized: "The tunnel stopped because of an error.", comment: "Notification under a tunnel\u{2019}s name: it was running and is now off, and the user did not turn it off.")
        }
    }
}
