import OxtunKit
import Testing
@testable import OxtunTunnelCore

@Suite struct HealthModelTests {
    private let key = WGKey.generatePrivate().publicKey

    private func sample(age: UInt64?, session: Bool, pending: Bool) -> EngineStats.Peer {
        EngineStats.Peer(publicKey: key, endpoint: "192.0.2.1:1", lastHandshakeAgeSecs: age,
                         hasSession: session, handshakePending: pending)
    }

    private func health(_ conditions: [PeerCondition], everHandshaked: Bool, transportDown: Bool = false,
                        settling: Bool = false, previous: TunnelHealth = .healthy,
                        unresolved: Bool = false, pathSatisfied: Bool = true) -> TunnelHealth {
        TunnelAssessment.health(
            pathSatisfied: pathSatisfied, allEndpointsUnresolved: unresolved, transportDown: transportDown,
            conditions: conditions, everHandshaked: everHandshaked, settling: settling, previous: previous)
    }

    @Test func peerConditions() {
        let never = sample(age: nil, session: false, pending: false)
        #expect(PeerCondition(sample: never, keepalive: nil) == .idle)
        #expect(PeerCondition(sample: never, keepalive: 25) == .unanswered)
        #expect(PeerCondition(sample: nil, keepalive: nil) == .idle)
        #expect(PeerCondition(sample: nil, keepalive: 25) == .unanswered)
        #expect(PeerCondition(sample: sample(age: 2400, session: false, pending: false), keepalive: nil) == .idle)
        #expect(PeerCondition(sample: sample(age: 2400, session: false, pending: true), keepalive: nil) == .unanswered)
        #expect(PeerCondition(sample: sample(age: 1, session: true, pending: false), keepalive: 25) == .connected)
    }

    @Test func tunnelHealth() {
        // Never used or idle: nothing is wrong.
        #expect(health([.idle], everHandshaked: false) == .healthy)
        #expect(health([.idle], everHandshaked: true) == .healthy)
        #expect(health([.unanswered], everHandshaked: false) == .handshaking)
        #expect(health([.unanswered], everHandshaked: true) == .stale)
        #expect(health([.unanswered], everHandshaked: true, settling: true) == .healthy)
        #expect(health([.unanswered], everHandshaked: true, settling: true, previous: .stale) == .stale)
        #expect(health([.idle], everHandshaked: true, transportDown: true) == .stale)
        #expect(health([.idle], everHandshaked: true, transportDown: true, settling: true) == .healthy)
        // A peer that reached us first is connected even if no name resolved.
        #expect(health([.connected], everHandshaked: true, previous: .waitingForNetwork, unresolved: true) == .healthy)
        #expect(health([.unanswered], everHandshaked: false, unresolved: true) == .waitingForNetwork)
        #expect(health([.connected], everHandshaked: true, pathSatisfied: false) == .waitingForNetwork)
    }

    @Test func reasserting() {
        func value(_ health: TunnelHealth, _ conditions: [PeerCondition], transportDown: Bool = false,
                   settling: Bool = false, current: Bool = false, pathSatisfied: Bool = true) -> Bool {
            TunnelAssessment.reasserting(pathSatisfied: pathSatisfied, health: health, transportDown: transportDown,
                                         conditions: conditions, settling: settling, current: current)
        }
        #expect(value(.stale, [.idle], transportDown: true))
        #expect(value(.stale, [.unanswered]))
        #expect(value(.waitingForNetwork, [.idle]))
        #expect(value(.healthy, [.connected], pathSatisfied: false))
        // Healthy always clears it, also inside the settle window.
        #expect(!value(.healthy, [.unanswered], settling: true, current: true))
        // Otherwise the settle window holds whatever was set.
        #expect(value(.stale, [.unanswered], settling: true, current: true))
        #expect(!value(.handshaking, [.unanswered], settling: true, current: false))
    }

    @Test func peerTimeline() {
        let base = ContinuousClock().now
        var track = PeerTrack()
        func update(_ sample: EngineStats.Peer, at seconds: Int64) -> [PeerTrack.Change] {
            track.update(with: sample, keepalive: nil, now: base + .seconds(seconds), quietRecovery: .seconds(15))
        }
        let up = sample(age: 1, session: true, pending: false)

        #expect(update(up, at: 0) == [.firstHandshake])
        // Dropped by a rebind and back within the quiet period: not news.
        #expect(update(sample(age: 6, session: false, pending: true), at: 5) == [])
        #expect(update(up, at: 10) == [])
        // Idle expiry, then traffic again: not news either.
        #expect(update(sample(age: 2400, session: false, pending: false), at: 2410) == [])
        #expect(update(up, at: 2420) == [])
        // A real outage is.
        #expect(update(sample(age: 30, session: false, pending: true), at: 2450) == [])
        #expect(track.silence(now: base + .seconds(2600), startedAt: base) == .seconds(180))
        #expect(update(up, at: 2520) == [.reestablished(afterSeconds: 70)])

        var moved = sample(age: 1, session: true, pending: false)
        moved.endpoint = "192.0.2.2:1"
        #expect(update(moved, at: 2530) == [.endpointChanged(from: "192.0.2.1:1", to: "192.0.2.2:1")])
        #expect(PeerTrack().silence(now: base + .seconds(42), startedAt: base) == .seconds(42))
    }

    @Test func backoffDoublesToTheMaximum() {
        var backoff = Backoff()
        var expected = 5.0
        for _ in 0..<8 {
            let delay = backoff.next() / .seconds(1)
            #expect(delay >= expected * 0.8 && delay <= min(expected * 1.2, 120))
            expected = min(expected * 2, 120)
        }
        backoff = Backoff()
        #expect(backoff.next() <= .seconds(6))
    }
}
