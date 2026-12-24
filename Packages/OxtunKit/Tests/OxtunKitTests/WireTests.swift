import Foundation
import Testing
import OxtunKit

private func jsonObject(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
    try WireCodec.decode(T.self, from: try WireCodec.encode(value))
}

// ISO 8601 carries whole seconds, so wire dates must be whole seconds to compare equal.
private let wireDate = Date(timeIntervalSince1970: 1_800_000_000)

@Suite struct EngineConfigTests {
    @Test func encodesTheDocumentedShape() throws {
        let tunnel = TunnelConfig(
            name: "x",
            interface: InterfaceConfig(privateKey: testKey(1), addresses: [cidr("10.0.0.2/32")], listenPort: 51820),
            peers: [PeerConfig(publicKey: testKey(2), presharedKey: testKey(3),
                               endpoint: Endpoint(host: "vpn.example.com", port: 51820),
                               allowedIPs: [cidr("10.0.0.0/24"), cidr("fd00::/64")], persistentKeepalive: 25)])
        let config = EngineConfig(tunnel: tunnel, resolved: ["vpn.example.com:51820": "203.0.113.7:51820"], mtu: 1420,
                                  bindInterfaceIndex: 14)
        let data = try WireCodec.encode(config)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("\n"))
        #expect(!text.contains("\\/"))

        let object = try jsonObject(data)
        #expect(Set(object.keys) == ["private_key", "listen_port", "mtu", "bind_interface_index", "peers"])
        #expect(object["bind_interface_index"] as? Int == 14)
        #expect(object["private_key"] as? String == testKey(1).base64)
        #expect(object["listen_port"] as? Int == 51820)
        #expect(object["mtu"] as? Int == 1420)

        let peers = try #require(object["peers"] as? [[String: Any]])
        #expect(peers.count == 1)
        #expect(Set(peers[0].keys) == ["public_key", "preshared_key", "endpoint", "allowed_ips", "persistent_keepalive"])
        #expect(peers[0]["public_key"] as? String == testKey(2).base64)
        #expect(peers[0]["preshared_key"] as? String == testKey(3).base64)
        #expect(peers[0]["endpoint"] as? String == "203.0.113.7:51820")
        #expect(peers[0]["allowed_ips"] as? [String] == ["10.0.0.0/24", "fd00::/64"])
        #expect(peers[0]["persistent_keepalive"] as? Int == 25)

        #expect(try roundTrip(config) == config)
    }

    @Test func omitsNilOptionals() throws {
        let tunnel = TunnelConfig(name: "x", interface: InterfaceConfig(privateKey: testKey(1)),
                                  peers: [PeerConfig(publicKey: testKey(2))])
        let data = try WireCodec.encode(EngineConfig(tunnel: tunnel, resolved: [:], mtu: 1280))
        let object = try jsonObject(data)
        #expect(Set(object.keys) == ["private_key", "mtu", "peers"])
        let peers = try #require(object["peers"] as? [[String: Any]])
        #expect(Set(peers[0].keys) == ["public_key", "allowed_ips"])
        #expect(peers[0]["allowed_ips"] as? [String] == [])
        #expect(!String(decoding: data, as: UTF8.self).contains("null"))
    }

    @Test func endpointResolution() {
        let tunnel = sampleConfig(peers: [
            PeerConfig(publicKey: testKey(2), endpoint: Endpoint(host: "a.example", port: 1)),
            PeerConfig(publicKey: testKey(3), endpoint: Endpoint(host: "b.example", port: 2)),
            PeerConfig(publicKey: testKey(4), endpoint: Endpoint(host: "192.0.2.1", port: 3)),
            PeerConfig(publicKey: testKey(5), endpoint: Endpoint(host: "2001:db8::1", port: 4)),
            PeerConfig(publicKey: testKey(6), endpoint: Endpoint(host: "192.0.2.2", port: 5)),
            PeerConfig(publicKey: testKey(7)),
        ])
        let config = EngineConfig(tunnel: tunnel, resolved: [
            "a.example:1": "[2001:db8::7]:1",
            "192.0.2.2:5": "198.51.100.1:5",
        ], mtu: 1420)
        #expect(config.peers.map(\.endpoint) == [
            "[2001:db8::7]:1",
            // Unresolved hostname: the peer stays, without an endpoint.
            nil,
            // Literals need no resolution.
            "192.0.2.1:3",
            "[2001:db8::1]:4",
            // An explicit mapping still wins for a literal.
            "198.51.100.1:5",
            nil,
        ])
        #expect(config.peers.map(\.publicKey) == (2...7).map { testKey($0) })
        #expect(config.privateKey == testKey(1))
        #expect(config.mtu == 1420)
        #expect(config.listenPort == nil)
    }

    // The engine parses endpoints with Rust's SocketAddr, which takes a numeric scope only.
    @Test func scopedEndpointsUseTheInterfaceIndex() {
        let loopback = if_nametoindex("lo0")
        #expect(loopback != 0)
        let tunnel = sampleConfig(peers: [
            PeerConfig(publicKey: testKey(2), endpoint: Endpoint("[fe80::1%lo0]:51820")),
            PeerConfig(publicKey: testKey(3), endpoint: Endpoint("[fe80::2%7]:1")),
            // An interface that does not exist (yet): no endpoint rather than a wrong one.
            PeerConfig(publicKey: testKey(4), endpoint: Endpoint("[fe80::3%nosuchif99]:1")),
            PeerConfig(publicKey: testKey(5), endpoint: Endpoint("[fe80::4%lo0]:2")),
        ])
        #expect(tunnel.peers.allSatisfy { $0.endpoint != nil })
        let config = EngineConfig(tunnel: tunnel, resolved: ["[fe80::4%lo0]:2": "[fe80::4%99]:2"], mtu: 1420)
        #expect(config.peers.map(\.endpoint) == ["[fe80::1%\(loopback)]:51820", "[fe80::2%7]:1", nil, "[fe80::4%99]:2"])
    }

    @Test func allowedIPsAreNetworkNormalized() {
        let tunnel = sampleConfig(peers: [
            PeerConfig(publicKey: testKey(2), allowedIPs: [cidr("10.0.0.9/24"), cidr("10.0.0.0/24"), cidr("fd00::1/64")]),
        ])
        let config = EngineConfig(tunnel: tunnel, resolved: [:], mtu: 1420)
        #expect(config.peers[0].allowedIPs == [cidr("10.0.0.0/24"), cidr("fd00::/64")])
    }

    // The engine re-adds a peer's networks whenever that peer is reconfigured, so a network
    // left with peer 1 would move to it on a mere endpoint update. Only the last peer keeps it.
    @Test func aRepeatedNetworkGoesOnlyToTheLastPeer() {
        let tunnel = sampleConfig(peers: [
            PeerConfig(publicKey: testKey(2), allowedIPs: [cidr("10.0.0.0/16"), cidr("10.1.0.0/16"), cidr("fd00::/64")]),
            PeerConfig(publicKey: testKey(3), allowedIPs: [cidr("10.0.0.9/16"), cidr("10.0.1.0/24")]),
            PeerConfig(publicKey: testKey(4), allowedIPs: [cidr("fd00::/64")]),
        ])
        let config = EngineConfig(tunnel: tunnel, resolved: [:], mtu: 1420)
        #expect(config.peers.map(\.publicKey) == [testKey(2), testKey(3), testKey(4)])
        #expect(config.peers.map(\.allowedIPs) == [
            [cidr("10.1.0.0/16")],
            // A network inside another peer's is a different route and stays where it is.
            [cidr("10.0.0.0/16"), cidr("10.0.1.0/24")],
            [cidr("fd00::/64")],
        ])
    }
}

@Suite struct EngineStatsTests {
    @Test func decodesTheDocumentedShape() throws {
        let json = """
        {
          "listen_port": 51820,
          "transport_up": true,
          "tun_closed": false,
          "peers": [{
            "public_key": "\(testKey(2).base64)",
            "endpoint": "203.0.113.7:51820",
            "last_handshake_age_secs": 8,
            "has_session": true,
            "handshake_pending": false,
            "rx_bytes": 44879052,
            "tx_bytes": 1258291
          }, {
            "public_key": "\(testKey(3).base64)",
            "endpoint": null,
            "last_handshake_age_secs": null,
            "has_session": false,
            "handshake_pending": true,
            "rx_bytes": 0,
            "tx_bytes": 18446744073709551615
          }]
        }
        """
        let stats = try WireCodec.decode(EngineStats.self, from: Data(json.utf8))
        #expect(stats == EngineStats(listenPort: 51820, transportUp: true, tunClosed: false, peers: [
            .init(publicKey: testKey(2), endpoint: "203.0.113.7:51820", lastHandshakeAgeSecs: 8,
                  hasSession: true, handshakePending: false, rxBytes: 44_879_052, txBytes: 1_258_291),
            .init(publicKey: testKey(3), endpoint: nil, lastHandshakeAgeSecs: nil,
                  hasSession: false, handshakePending: true, rxBytes: 0, txBytes: .max),
        ]))
        #expect(try roundTrip(stats) == stats)
    }

    // Suspended or peerless engine: no socket, so no port.
    @Test func decodesTransportDownAndClosedTun() throws {
        let json = #"{"listen_port":null,"transport_up":false,"tun_closed":true,"peers":[]}"#
        let stats = try WireCodec.decode(EngineStats.self, from: Data(json.utf8))
        #expect(stats == EngineStats(listenPort: nil, transportUp: false, tunClosed: true, peers: []))
    }

    // The engine always emits these keys; a document without them is not one of ours.
    @Test(arguments: ["transport_up", "tun_closed", "has_session", "handshake_pending"])
    func requiresEveryStatusKey(_ missing: String) throws {
        let peer: [String: Any] = ["public_key": testKey(2).base64, "endpoint": NSNull(), "last_handshake_age_secs": NSNull(),
                                   "has_session": true, "handshake_pending": false, "rx_bytes": 1, "tx_bytes": 2]
        let document: [String: Any] = ["listen_port": 1, "transport_up": true, "tun_closed": false, "peers": [peer]]
        _ = try WireCodec.decode(EngineStats.self, from: JSONSerialization.data(withJSONObject: document))

        var brokenPeer = peer
        brokenPeer[missing] = nil
        var broken = document
        broken[missing] = nil
        broken["peers"] = [brokenPeer]
        #expect(throws: DecodingError.self) {
            try WireCodec.decode(EngineStats.self, from: JSONSerialization.data(withJSONObject: broken))
        }
    }

    @Test func rejectsBadKeys() {
        let json = #"{"transport_up":true,"tun_closed":false,"peers":[{"public_key":"short","has_session":false,"handshake_pending":false,"rx_bytes":1,"tx_bytes":2}]}"#
        #expect(throws: DecodingError.self) {
            try WireCodec.decode(EngineStats.self, from: Data(json.utf8))
        }
    }
}

@Suite struct WireCodecTests {
    private var runtime: TunnelRuntimeStatus {
        TunnelRuntimeStatus(
            health: .healthy, interfaceName: "utun7",
            stats: EngineStats(listenPort: 51820, peers: [
                .init(publicKey: testKey(2), endpoint: "203.0.113.7:51820", lastHandshakeAgeSecs: 8, rxBytes: 10, txBytes: 20),
            ]),
            resolvedEndpoints: ["vpn.example.com:51820": "203.0.113.7:51820"],
            startedAt: wireDate, engineVersion: "oxtun-engine 0.1.0 (gotatun 0.11.0)")
    }

    @Test func providerRequests() throws {
        for request in [ProviderRequest.status, .events, .reconnect,
                        .store(tunnelID: UUID().uuidString, wgQuick: "[Interface]"),
                        .store(tunnelID: UUID().uuidString, wgQuick: nil),
                        .prune(TunnelListing(tunnelIDs: [UUID(), UUID()], listedAt: Date())),
                        .prune(TunnelListing(tunnelIDs: [], listedAt: wireDate))] {
            #expect(try roundTrip(request) == request)
        }
    }

    /// One unreadable ID must void the listing, not shorten it: what is missing gets deleted.
    @Test func aListingWithABadIDIsRefused() throws {
        let first = UUID(), second = UUID()
        func decode(_ last: String) throws -> TunnelListing {
            let json = #"{"listedAt":1,"tunnelIDs":["\#(first.uuidString)","\#(last)"]}"#
            return try WireCodec.decode(TunnelListing.self, from: Data(json.utf8))
        }
        #expect(try decode(second.uuidString).tunnelIDs == [first, second])
        #expect(throws: DecodingError.self) { try decode("x") }
    }

    @Test func providerResponses() throws {
        let responses: [ProviderResponse] = [
            .status(runtime),
            .events([]),
            .events([TunnelEvent(id: 1, date: wireDate, kind: .started, message: "Tunnel started"),
                     TunnelEvent(id: 2, date: wireDate.addingTimeInterval(60), kind: .handshake, message: "Handshake")]),
            .ok,
            .failure("it broke: \"badly\"\nsecond line"),
        ]
        for response in responses {
            #expect(try roundTrip(response) == response)
        }
    }

    @Test func controlRequests() throws {
        let requests: [ControlRequest] = [
            .list, .status(tunnel: nil), .status(tunnel: "office"), .up(tunnel: "office"), .down(tunnel: "office"),
            .reconnect(tunnel: "office"),
            .importConfig(name: "new", wgQuick: sampleConfig().wgQuickText, replace: true),
            .importConfig(name: "", wgQuick: "", replace: false),
            .remove(tunnel: "office"), .diagnostics(tunnel: "naïve ✓"),
        ]
        for request in requests {
            #expect(try roundTrip(request) == request)
        }
    }

    @Test func controlResponses() throws {
        let summaries = [
            TunnelSummary(id: UUID(), name: "office", state: .connected, addresses: [cidr("10.0.0.2/32")],
                          routes: [cidr("10.0.0.0/24"), cidr("::/0")], onDemand: true, runtime: runtime, blocksOutsideTunnel: true),
            TunnelSummary(id: UUID(), name: "home", state: .disconnected),
        ]
        let responses: [ControlResponse] = [
            .tunnels(summaries), .tunnels([]), .ok(message: "done"), .diagnostics("line 1\nline 2"),
            .failure(message: "no such tunnel"),
        ]
        for response in responses {
            #expect(try roundTrip(response) == response)
        }
    }

    @Test func everyEnumCaseRoundTrips() throws {
        for health in [TunnelHealth.handshaking, .healthy, .stale, .waitingForNetwork] {
            #expect(try roundTrip(health) == health)
        }
        let kinds: [TunnelEvent.Kind] = [.started, .stopped, .handshake, .endpointChanged, .networkChanged,
                                         .sleep, .wake, .reconnect, .warning, .error]
        for kind in kinds {
            #expect(try roundTrip(kind) == kind)
        }
        let states: [TunnelSummary.State] = [.disconnected, .connecting, .connected, .reasserting, .disconnecting, .invalid]
        for state in states {
            #expect(try roundTrip(state) == state)
        }
    }

    // The control socket is one JSON object per line, so encoded messages must never contain a newline.
    @Test func outputIsOneLine() throws {
        let data = try WireCodec.encode(ControlRequest.importConfig(name: "n", wgQuick: "a\nb\r\nc", replace: false))
        #expect(!data.contains(UInt8(ascii: "\n")))
        #expect(!data.contains(UInt8(ascii: "\r")))
    }

    @Test func outputIsDeterministicWithISO8601Dates() throws {
        let event = TunnelEvent(id: 7, date: wireDate, kind: .wake, message: "a/b")
        let text = String(decoding: try WireCodec.encode(event), as: UTF8.self)
        #expect(text == #"{"date":"2027-01-15T08:00:00Z","id":7,"kind":"wake","message":"a/b"}"#)
    }

    @Test func decodeFailsOnGarbage() {
        #expect(throws: (any Error).self) {
            try WireCodec.decode(ControlRequest.self, from: Data("not json".utf8))
        }
        #expect(throws: (any Error).self) {
            try WireCodec.decode(ControlRequest.self, from: Data(#"{"nonsense":{}}"#.utf8))
        }
    }
}

@Suite struct TunnelPreferencesTests {
    @Test func defaults() {
        let preferences = TunnelPreferences()
        #expect(!preferences.onDemand)
        #expect(preferences.trustedSSIDs.isEmpty)
        #expect(preferences.onDemandEthernet)
        #expect(preferences.group == nil)
        #expect(!preferences.onDemandOnlyListed)
        #expect(!preferences.blockOutsideTunnel)
        #expect(preferences.allowLocalNetwork)
    }

    @Test func roundTrips() throws {
        var preferences = TunnelPreferences()
        preferences.onDemand = true
        preferences.trustedSSIDs = ["Home", "Café ✓"]
        preferences.onDemandEthernet = false
        preferences.group = "Work"
        preferences.onDemandOnlyListed = true
        preferences.blockOutsideTunnel = true
        preferences.allowLocalNetwork = false
        #expect(try roundTrip(preferences) == preferences)
        #expect(try roundTrip(TunnelPreferences()) == TunnelPreferences())
    }

    @Test func missingKeysUseDefaults() throws {
        let decoded = try WireCodec.decode(TunnelPreferences.self, from: Data(#"{"onDemand":true}"#.utf8))
        var expected = TunnelPreferences()
        expected.onDemand = true
        #expect(decoded == expected)
        #expect(try WireCodec.decode(TunnelPreferences.self, from: Data("{}".utf8)) == TunnelPreferences())
    }
}

@Suite struct FormatTests {
    @Test func bytes() {
        #expect(Format.bytes(0) == "0 B")
        #expect(Format.bytes(1) == "1 B")
        #expect(Format.bytes(1023) == "1023 B")
        #expect(Format.bytes(1024) == "1.0 KB")
        #expect(Format.bytes(1536) == "1.5 KB")
        #expect(Format.bytes(44_879_052) == "42.8 MB")
        #expect(Format.bytes(1_258_291) == "1.2 MB")
        #expect(Format.bytes(1_048_575) == "1.0 MB")
        #expect(Format.bytes(1_048_576) == "1.0 MB")
        #expect(Format.bytes(1_073_741_824) == "1.0 GB")
        #expect(Format.bytes(5 * 1_099_511_627_776) == "5.0 TB")
        #expect(Format.bytes(.max) == "16.0 EB")
    }

    @Test func age() {
        #expect(Format.age(seconds: 0) == "just now")
        #expect(Format.age(seconds: 1) == "1 second ago")
        #expect(Format.age(seconds: 8) == "8 seconds ago")
        #expect(Format.age(seconds: 59) == "59 seconds ago")
        #expect(Format.age(seconds: 60) == "1 minute ago")
        #expect(Format.age(seconds: 179) == "2 minutes ago")
        #expect(Format.age(seconds: 3599) == "59 minutes ago")
        #expect(Format.age(seconds: 3600) == "1 hour ago")
        #expect(Format.age(seconds: 86399) == "23 hours ago")
        #expect(Format.age(seconds: 86400) == "1 day ago")
        #expect(Format.age(seconds: 10 * 86400) == "10 days ago")
    }
}
