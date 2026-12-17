import Foundation
import NetworkExtension
import OxtunKit
import Testing
@testable import OxtunTunnelCore

/// Opt-in: the bridge against the real engine archive, with a datagram
/// socket pair standing in for the utun. Run with OXTUN_REAL_ENGINE=1.
@Suite(.serialized) struct RealEngineTests {
    private func document(bindIndex: UInt32?) throws -> EngineConfig {
        let text = """
            [Interface]
            PrivateKey = \(WGKey.generatePrivate().base64)
            Address = 10.0.0.2/24
            [Peer]
            PublicKey = \(WGKey.generatePrivate().publicKey.base64)
            Endpoint = 127.0.0.1:51820
            AllowedIPs = 10.9.0.0/16
            PersistentKeepalive = 25

            """
        var document = EngineConfig(tunnel: try TunnelConfig(wgQuick: text, name: "test"), resolved: [:], mtu: 1420)
        document.bindInterfaceIndex = bindIndex
        return document
    }

    @Test func linksTheRealEngine() {
        #expect(Engine.version.hasPrefix("oxtun-engine"))
    }

    /// A whole session on the live environment: start, reconnect, sleep, wake, stop.
    @Test func sessionLifecycle() async throws {
        var pair: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0)
        defer { close(pair[1]) }
        let text = """
            [Interface]
            PrivateKey = \(WGKey.generatePrivate().base64)
            Address = 10.0.0.2/24
            [Peer]
            PublicKey = \(WGKey.generatePrivate().publicKey.base64)
            Endpoint = 192.0.2.1:51820
            AllowedIPs = 10.9.0.0/16
            PersistentKeepalive = 25

            """
        let session = TunnelSession(events: EventLog())
        let provider = NEPacketTunnelProvider()
        _ = try await session.prepare(wgQuick: text, name: "test", hooks: ProviderHooks(provider: provider))
        try await session.start(tunFD: pair[0], interfaceName: "utun-test")
        await session.startWasReported()

        func status() async throws -> TunnelRuntimeStatus {
            guard case .status(let status) = await session.status() else { throw TunnelError.notRunning }
            return status
        }
        var current = try await status()
        #expect(current.engineVersion.hasPrefix("oxtun-engine"))
        #expect(current.health == .handshaking)
        #expect(current.stats.peers.first?.hasSession == false)
        #expect(!current.stats.tunClosed)

        #expect(await session.reconnect() == .ok)
        await session.reconnecting?.value
        await session.sleep()
        await session.wake()
        current = try await status()
        #expect(current.stats.peers.count == 1)
        #expect(!current.stats.tunClosed)

        let began = ContinuousClock().now
        await session.stop(reason: "test")
        #expect(ContinuousClock().now - began < .seconds(3))
    }

    @Test func bindIndexFollowsReconfigure() async throws {
        var pair: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0)
        defer { close(pair[1]) }
        let loopback = if_nametoindex("lo0")

        let engine = try await Engine.start(config: try document(bindIndex: loopback), tunFD: pair[0])
        var stats = try #require(await engine.stats())
        #expect(stats.transportUp)
        #expect(!stats.tunClosed)
        #expect(stats.peers.count == 1)
        #expect(stats.peers[0].hasSession == false)

        // An interface that does not exist: the document is applied, the
        // socket cannot be opened, and the engine says so.
        #expect(await engine.reconfigure(try document(bindIndex: 9999)) == nil)
        stats = try #require(await engine.stats())
        #expect(!stats.transportUp)
        #expect(await engine.rebind() == false)

        #expect(await engine.reconfigure(try document(bindIndex: loopback)) == nil)
        stats = try #require(await engine.stats())
        #expect(stats.transportUp)
        #expect(await engine.rebind())

        #expect(await engine.suspend())
        #expect(await engine.resume())
        #expect(await engine.stop(timeout: 5))
        #expect(await engine.stats() == nil)
    }
}
