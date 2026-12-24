import OxtunKit

/// What the peer list says about one peer. Reads the statistics the way the extension's `PeerCondition`
/// does for the tunnel as a whole.
enum PeerStatus: Equatable, Sendable {
    /// A session exists now.
    case connected
    /// No session, and nothing waiting for one: normal for a peer with no traffic.
    case idle
    /// Handshakes go unanswered, but not for long enough to call it a fault.
    case waiting
    /// The peer has stopped answering.
    case stale

    /// `peer` is the configuration of the same peer: with an endpoint and a keepalive it is meant to
    /// hold a session all the time.
    init(_ sample: EngineStats.Peer, peer: PeerConfig?, tunnel: TunnelHealth) {
        let keepsAlive = peer?.endpoint != nil && (peer?.persistentKeepalive ?? 0) > 0
        if sample.hasSession {
            self = .connected
        } else if !sample.handshakePending, !keepsAlive {
            self = .idle
        } else if let age = sample.lastHandshakeAgeSecs, tunnel == .stale || keepsAlive && age >= TunnelHealth.handshakeFreshnessSeconds {
            // Without a keepalive an old handshake may only mean that the peer was idle until just now.
            self = .stale
        } else {
            self = .waiting
        }
    }

    var health: DisplayHealth {
        switch self {
        case .connected: .healthy
        case .idle: .off
        case .waiting: .connecting
        case .stale: .degraded
        }
    }

    var label: String {
        switch self {
        case .connected: String(localized: "Connected")
        case .idle: String(localized: "Idle", comment: "Main window, list of a connected tunnel\u{2019}s peers. Status of a peer with no traffic and so no session, which is normal.")
        case .waiting: String(localized: "Waiting for handshake")
        case .stale: String(localized: "No recent handshake")
        }
    }
}
