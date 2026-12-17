import Foundation
import OxtunKit

/// How one peer is doing, judged from a statistics sample.
///
/// This file is the only place that interprets engine statistics.
enum PeerCondition: Equatable, Sendable {
    /// A session exists now.
    case connected
    /// No session and nothing waiting for one: never used, or idle long
    /// enough for the session to expire. Nothing is wrong.
    case idle
    /// Handshakes are being sent (or keepalives are configured) and no session results.
    case unanswered

    /// `keepalive` is the peer's interval if it also has an endpoint to send
    /// to: only then is it meant to hold a session all the time, also in the
    /// gaps between the engine's handshake attempts.
    init(sample: EngineStats.Peer?, keepalive: UInt16?) {
        if sample?.hasSession == true {
            self = .connected
        } else if sample?.handshakePending == true || (keepalive ?? 0) > 0 {
            self = .unanswered
        } else {
            self = .idle
        }
    }
}

/// What the session remembers about a peer between samples, for the timeline.
struct PeerTrack: Sendable {
    enum Change: Equatable, Sendable {
        case firstHandshake
        case reestablished(afterSeconds: Int64)
        case endpointChanged(from: String, to: String)
    }

    private var hasBeenConnected = false
    /// Since when the peer has been unanswered.
    private var troubleSince: ContinuousClock.Instant?
    private var lastEndpoint: String?
    private var lastAge: UInt64?
    private var sampledAt: ContinuousClock.Instant?
    /// The last sample in which the peer was idle with nothing left
    /// unanswered: it owed no handshake up to then.
    private var idleAt: ContinuousClock.Instant?
    /// Unanswered since it was last connected. The engine giving up its
    /// attempts (idle again) does not settle that.
    private var owing = false

    /// Folds in a sample. A recovery is only reported when the peer was
    /// unanswered for longer than `quietRecovery`: the quick re-handshake
    /// after a rebind or wake, and an idle tunnel waking up, are not news.
    mutating func update(with sample: EngineStats.Peer, keepalive: UInt16?, now: ContinuousClock.Instant,
                         quietRecovery: Duration) -> [Change] {
        var changes: [Change] = []
        switch PeerCondition(sample: sample, keepalive: keepalive) {
        case .connected:
            if !hasBeenConnected {
                changes.append(.firstHandshake)
            } else if let troubleSince, now - troubleSince > quietRecovery {
                changes.append(.reestablished(afterSeconds: (now - troubleSince).components.seconds))
            }
            hasBeenConnected = true
            troubleSince = nil
            owing = false
        case .unanswered:
            if troubleSince == nil { troubleSince = now }
            owing = true
        case .idle:
            troubleSince = nil
            if !owing { idleAt = now }
        }
        lastAge = sample.lastHandshakeAgeSecs
        sampledAt = now

        if let current = sample.endpoint {
            if let lastEndpoint, lastEndpoint != current {
                changes.append(.endpointChanged(from: lastEndpoint, to: current))
            }
            lastEndpoint = current
        }
        return changes
    }

    /// How long the peer has owed a handshake: since the last one (or
    /// `startedAt` if there never was one), or since it was last idle, which
    /// for a tunnel that sends again after a quiet spell is far more recent.
    func silence(now: ContinuousClock.Instant, startedAt: ContinuousClock.Instant) -> Duration {
        let sinceHandshake = lastAge.flatMap { age in sampledAt.map { (now - $0) + .seconds(Int64(clamping: age)) } }
            ?? now - startedAt
        return idleAt.map { min(sinceHandshake, now - $0) } ?? sinceHandshake
    }
}

enum TunnelAssessment {
    /// The tunnel-wide health shown to the user.
    ///
    /// Idle maps to `.healthy`: a tunnel with nothing to send and nothing
    /// unanswered, including one never used yet, is connected for every
    /// practical purpose. `transportDown` means the engine has no UDP socket
    /// although it should (not suspended, has peers); it retries by itself.
    /// `settling` covers the seconds after we made the engine drop its
    /// sessions on purpose.
    static func health(pathSatisfied: Bool, allEndpointsUnresolved: Bool, transportDown: Bool,
                       conditions: [PeerCondition], everHandshaked: Bool, settling: Bool,
                       previous: TunnelHealth) -> TunnelHealth {
        guard pathSatisfied else { return .waitingForNetwork }
        // A peer that reached us first is connected even if no name resolved.
        if conditions.contains(.connected) { return .healthy }
        if allEndpointsUnresolved { return .waitingForNetwork }
        let holding = settling && previous == .healthy
        if transportDown { return holding ? .healthy : .stale }
        if conditions.contains(.unanswered) {
            guard everHandshaked else { return .handshaking }
            return holding ? .healthy : .stale
        }
        return .healthy
    }

    /// Whether to tell the system the tunnel is up but not passing traffic.
    static func reasserting(pathSatisfied: Bool, health: TunnelHealth, transportDown: Bool,
                            conditions: [PeerCondition], settling: Bool, current: Bool) -> Bool {
        if !pathSatisfied || health == .waitingForNetwork { return true }
        if health == .healthy { return false }
        // Sessions are being re-established on purpose; do not flap either way.
        if settling { return current }
        return transportDown || conditions.contains(.unanswered)
    }
}
