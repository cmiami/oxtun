import Testing
import OxtunKit
@testable import OxtunAppCore

@Suite struct PeerStatusTests {
    private let key = WGKey.generatePrivate().publicKey

    private func status(age: UInt64? = nil, session: Bool = false, pending: Bool = false,
                        keepalive: UInt16? = nil, endpoint: Bool = true, tunnel: TunnelHealth = .healthy) -> PeerStatus {
        PeerStatus(EngineStats.Peer(publicKey: key, lastHandshakeAgeSecs: age, hasSession: session, handshakePending: pending),
                   peer: PeerConfig(publicKey: key, endpoint: endpoint ? Endpoint(host: "192.0.2.1", port: 51_820) : nil,
                                    persistentKeepalive: keepalive), tunnel: tunnel)
    }

    @Test func aSessionIsConnectedWhateverElseIsReported() {
        #expect(status(age: 170, session: true, pending: true, tunnel: .stale) == .connected)
    }

    @Test func aQuietPeerIsIdleNotStale() {
        #expect(status(age: 5_000) == .idle)
        #expect(status() == .idle)
        // Without an endpoint there is nowhere to send a keepalive.
        #expect(status(age: 5_000, keepalive: 25, endpoint: false) == .idle)
    }

    @Test func anUnansweredPeerWaitsThenGoesStale() {
        #expect(status(pending: true) == .waiting)
        #expect(status(age: 20, pending: true) == .waiting)
        // Idle until just now, for all the statistics say.
        #expect(status(age: 5_000, pending: true) == .waiting)
        #expect(status(age: 180, pending: true, keepalive: 25) == .stale)
        #expect(status(age: 200, keepalive: 25) == .stale)
    }

    @Test func aStaleTunnelsPeerIsStaleBeforeThreeMinutes() {
        #expect(status(age: 40, pending: true, tunnel: .stale) == .stale)
    }

    @Test func aKeyIsShortenedToItsStart() throws {
        let key = try #require(WGKey(base64: "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="))
        #expect(DisplayFormat.shortKey(key) == "xTIBA5rb\u{2026}")
    }
}
