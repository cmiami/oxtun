import OxtunKit

/// Something that happened to a tunnel that is worth a notification.
enum TunnelNotice: Equatable, Sendable {
    /// A peer that should be answering has stopped.
    case stale
    /// A tunnel reported as stale is working again.
    case recovered
    /// A start ended without connecting.
    case failedToConnect
    /// A running tunnel was ended by an error, not by the user.
    case stopped

    /// What a health report calls for. The extension has already waited out the seconds after a wake or a
    /// network change before it says `.stale`, so nothing is delayed or counted again here. Losing the
    /// network is not news, and only a tunnel reported as stale can recover.
    static func after(_ health: TunnelHealth, reportedStale: Bool) -> TunnelNotice? {
        switch health {
        case .stale: reportedStale ? nil : .stale
        case .healthy: reportedStale ? .recovered : nil
        case .handshaking, .waitingForNetwork: nil
        }
    }
}
