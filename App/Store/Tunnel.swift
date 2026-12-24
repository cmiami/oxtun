import Foundation
import OxtunKit

/// One throughput sample, bytes per second.
struct RateSample: Identifiable, Equatable, Sendable {
    var id: Date { date }
    var date: Date
    var rx: Double
    var tx: Double
}

/// What the status indicator shows. Derived from handshakes, not from NEVPNStatus alone.
enum DisplayHealth: Equatable, Sendable {
    case off, connecting, healthy, degraded, error

    var label: String {
        switch self {
        case .off: String(localized: "Off", comment: "Status of a tunnel that is not connected, shown under its name, and the accessibility label of its status icon.")
        case .connecting: String(localized: "Connecting")
        case .healthy: String(localized: "Connected")
        case .degraded: String(localized: "Degraded", comment: "Accessibility label of a tunnel\u{2019}s status icon: connected, but not working properly.")
        case .error: String(localized: "Error", comment: "Accessibility label of an error icon, and the state of a tunnel that failed.")
        }
    }

    /// Shape differs per state so colour is never the only signal.
    var symbol: String {
        switch self {
        case .off: "circle"
        case .connecting: "circle.dotted"
        case .healthy: "checkmark.circle.fill"
        case .degraded: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }
}

struct Tunnel: Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var wgQuick: String
    /// Nil when the stored text does not parse (see `parseError`).
    var config: TunnelConfig?
    var parseError: String?
    var preferences: TunnelPreferences
    var state: TunnelSummary.State
    /// Installed by a configuration profile; the app never edits, exports or removes it.
    var isProfileInstalled = false
    /// Health last reported by the running tunnel. Kept here, apart from the
    /// per-second data in `TunnelLive`, because it changes rarely and drives the status indicators.
    var runtimeHealth: TunnelHealth?
    var lastError: String?
    /// Why the last start ended without connecting, from the extension. Only the command line is told; it waits on starts.
    var startFailure: String?

    var isUp: Bool { state == .connected || state == .reasserting }
    /// What a toggle should show: on while connecting too.
    var isOnOrStarting: Bool { isUp || state == .connecting }

    var health: DisplayHealth {
        if config == nil || state == .invalid { return .error }
        switch state {
        case .disconnected, .disconnecting, .invalid:
            return lastError == nil ? .off : .error
        case .connecting:
            return .connecting
        case .connected, .reasserting:
            guard let runtimeHealth else { return .connecting }
            switch runtimeHealth {
            case .healthy: return .healthy
            case .handshaking: return .connecting
            case .stale, .waitingForNetwork: return .degraded
            }
        }
    }

    /// One line describing the state in words, for labels and VoiceOver.
    var statusText: String {
        // For an administrator's tunnel the reason is withheld; `parseError` is already the whole sentence.
        if let parseError, config == nil, isProfileInstalled { return parseError }
        if let parseError, config == nil { return String(localized: "Invalid configuration: \(parseError)", comment: "Status of a tunnel whose configuration cannot be read, shown under its name. The placeholder is the reason, a full sentence.") }
        switch state {
        case .invalid: return String(localized: "Configuration unavailable")
        case .disconnected: return lastError ?? String(localized: "Off", comment: "Status of a tunnel that is not connected, shown under its name, and the accessibility label of its status icon.")
        case .disconnecting: return String(localized: "Disconnecting")
        case .connecting: return String(localized: "Connecting")
        case .connected, .reasserting:
            guard let runtimeHealth else { return String(localized: "Starting", comment: "Status of a tunnel that is being brought up, shown under its name.") }
            switch runtimeHealth {
            case .healthy: return String(localized: "Connected")
            case .handshaking: return String(localized: "Waiting for handshake")
            case .stale: return String(localized: "No recent handshake")
            case .waitingForNetwork: return String(localized: "Waiting for network")
            }
        }
    }

    var routes: [IPCIDR] { config?.allRoutes ?? [] }
}

extension Tunnel {
    /// `statusText`, with the age of the last handshake added for a healthy tunnel that has gone quiet:
    /// WireGuard lets an unused session lapse, which is normal and not a fault.
    @MainActor func statusText(live: TunnelLive) -> String {
        guard health == .healthy, let peers = live.runtime?.stats.peers, !peers.isEmpty,
              !peers.contains(where: \.hasSession), let age = live.handshakeAge else { return statusText }
        return String(localized: "Connected \u{00B7} last handshake \(DisplayFormat.age(seconds: age))",
                      comment: "Status of a connected tunnel that has been idle, shown under its name. The placeholder is a relative time such as \u{201C}5 minutes ago\u{201D}.")
    }
}

/// What a running tunnel reports every second. One observable object per tunnel,
/// so only the views that show these numbers are redrawn when they change.
@MainActor
@Observable
final class TunnelLive {
    var runtime: TunnelRuntimeStatus?
    var samples: [RateSample] = []
    var events: [TunnelEvent] = []
    /// A peer has completed a handshake this session; kept for an administrator's tunnel too, whose peers are not.
    var hasCompletedHandshake = false
    /// The cumulative counters of the last sample, the baseline for the next rate.
    @ObservationIgnored var counters: (date: Date, rx: UInt64, tx: UInt64)?
    /// The user was told that this session's tunnel went stale, and not yet that it recovered.
    @ObservationIgnored var reportedStale = false

    /// Youngest handshake across peers.
    var handshakeAge: UInt64? {
        runtime?.stats.peers.compactMap(\.lastHandshakeAgeSecs).min()
    }

    var totalRx: UInt64 { runtime?.stats.peers.reduce(0) { $0 + $1.rxBytes } ?? 0 }
    var totalTx: UInt64 { runtime?.stats.peers.reduce(0) { $0 + $1.txBytes } ?? 0 }

    func reset() {
        runtime = nil
        samples = []
        events = []
        hasCompletedHandshake = false
        counters = nil
        reportedStale = false
    }
}

/// Aggregate over all tunnels, drives the menu bar icon.
enum AggregateState: Equatable {
    case off, connecting, healthy, degraded

    var symbol: String {
        switch self {
        case .off: "circle"
        case .connecting: "circle.dotted"
        case .healthy: "checkmark.circle.fill"
        case .degraded: "exclamationmark.triangle.fill"
        }
    }

    var label: String {
        switch self {
        case .off: String(localized: "\(OxtunProduct.name): no tunnel connected", comment: "Accessibility label of the menu bar icon. The placeholder is the app\u{2019}s name.")
        case .connecting: String(localized: "\(OxtunProduct.name): connecting", comment: "Accessibility label of the menu bar icon. The placeholder is the app\u{2019}s name.")
        case .healthy: String(localized: "\(OxtunProduct.name): connected", comment: "Accessibility label of the menu bar icon. The placeholder is the app\u{2019}s name.")
        case .degraded: String(localized: "\(OxtunProduct.name): connection needs attention", comment: "Accessibility label of the menu bar icon. The placeholder is the app\u{2019}s name.")
        }
    }
}
