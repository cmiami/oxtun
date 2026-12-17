import Foundation
import Testing
import OxtunKit

private func withRoutes(_ list: [String], addresses: [String] = ["10.0.0.2/32", "fd00::2/128"]) -> TunnelConfig {
    var config = sampleConfig(peers: [
        PeerConfig(publicKey: testKey(2), endpoint: Endpoint(host: "a.example", port: 1), allowedIPs: list.map(cidr)),
    ])
    config.interface.addresses = addresses.map(cidr)
    return config
}

@Suite struct RouteTests {
    @Test func allRoutesNormalizesAndDeduplicates() {
        let config = sampleConfig(peers: [
            PeerConfig(publicKey: testKey(2), allowedIPs: [cidr("10.0.0.9/24"), cidr("fd00::5/64"), cidr("10.0.0.0/24")]),
            PeerConfig(publicKey: testKey(3), allowedIPs: [cidr("10.0.0.200/24"), cidr("192.168.5.1/32")]),
        ])
        #expect(config.allRoutes == [cidr("10.0.0.0/24"), cidr("fd00::/64"), cidr("192.168.5.1/32")])
    }

    @Test func fullTunnelDetection() {
        #expect(withRoutes(["0.0.0.0/0"]).isFullTunnel)
        #expect(withRoutes(["::/0"]).isFullTunnel)
        #expect(withRoutes(["10.0.0.0/8", "0.0.0.0/0", "::/0"]).isFullTunnel)
        #expect(withRoutes(["0.0.0.0/1", "128.0.0.0/1"]).isFullTunnel)
        #expect(withRoutes(["::/1", "8000::/1"]).isFullTunnel)
        // Written with host bits; still the default route once normalized.
        #expect(withRoutes(["10.0.0.1/0"]).isFullTunnel)
        #expect(!withRoutes(["0.0.0.0/1"]).isFullTunnel)
        #expect(!withRoutes(["0.0.0.0/1", "8000::/1"]).isFullTunnel)
        #expect(!withRoutes(["10.0.0.0/8"]).isFullTunnel)
        #expect(!withRoutes([]).isFullTunnel)
        #expect(!sampleConfig(peers: []).isFullTunnel)
    }

    // Coverage is computed, not pattern-matched: any exact cover of the address space counts.
    @Test func fullTunnelFromAnyExactCover() {
        #expect(withRoutes(["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/2", "192.0.0.0/2"]).isFullTunnel)
        #expect(withRoutes(["192.0.0.0/2", "0.0.0.0/2", "128.0.0.0/2", "64.0.0.0/2"]).isFullTunnel)
        #expect(withRoutes(["0.0.0.0/1", "128.0.0.0/2", "192.0.0.0/3", "224.0.0.0/3"]).isFullTunnel)
        #expect(withRoutes(["0.0.0.0/1", "128.0.0.0/2", "192.0.0.0/2", "10.0.0.0/8", "200.1.2.3/32"]).isFullTunnel)
        #expect(withRoutes(["::/2", "4000::/2", "8000::/2", "c000::/2"]).isFullTunnel)
        #expect(withRoutes(["::/1", "8000::/2", "c000::/3", "e000::/4", "f000::/4"]).isFullTunnel)
        // The classic "everything except" list built from prefixes of every length.
        let everything = (1...32).map { length -> String in
            let value = UInt32(1) << UInt32(32 - length)
            return "\(value >> 24).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)/\(length)"
        } + ["0.0.0.0/32"]
        #expect(withRoutes(everything).isFullTunnel)
        #expect(!withRoutes(Array(everything.dropLast())).isFullTunnel)

        #expect(!withRoutes(["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/2"]).isFullTunnel)
        #expect(!withRoutes(["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/2", "192.0.0.0/3"]).isFullTunnel)
        #expect(!withRoutes(["0.0.0.0/1", "128.0.0.0/2", "192.0.0.0/3", "224.0.0.0/4"]).isFullTunnel)
        #expect(!withRoutes(["0.0.0.0/2", "64.0.0.0/2", "8000::/2", "c000::/2"]).isFullTunnel)
        #expect(!withRoutes(["0.0.0.1/32", "255.255.255.255/32"]).isFullTunnel)
    }

    @Test func coverAcrossPeersCounts() {
        let config = sampleConfig(peers: [
            PeerConfig(publicKey: testKey(2), allowedIPs: [cidr("0.0.0.0/1")]),
            PeerConfig(publicKey: testKey(3), allowedIPs: [cidr("128.0.0.0/1")]),
        ])
        #expect(config.isFullTunnel)
    }
}

@Suite struct NetworkPlanTests {
    @Test func splitsByFamily() {
        var config = sampleConfig(peers: [
            PeerConfig(publicKey: testKey(2), endpoint: Endpoint(host: "203.0.113.7", port: 51820),
                       allowedIPs: [cidr("10.0.0.5/24"), cidr("fd00::9/64"), cidr("172.16.0.0/12")]),
        ])
        config.interface.addresses = [cidr("10.0.0.2/24"), cidr("fd00::2/64")]
        let plan = config.networkPlan()
        #expect(plan.ipv4Addresses == [cidr("10.0.0.2/24")])
        #expect(plan.ipv6Addresses == [cidr("fd00::2/64")])
        #expect(plan.ipv4Routes == [cidr("10.0.0.0/24"), cidr("172.16.0.0/12")])
        #expect(plan.ipv6Routes == [cidr("fd00::/64")])
        #expect(plan.tunnelRemoteAddress == "203.0.113.7")
    }

    // The user's MTU is never rewritten; validate() refuses what cannot work instead.
    @Test func mtuIsTheUsersValueOrTheDefault() {
        var config = sampleConfig()
        #expect(config.networkPlan().mtu == 1420)
        config.interface.mtu = 1300
        #expect(config.networkPlan().mtu == 1300)
        config.interface.addresses.append(cidr("fd00::2/64"))
        config.interface.mtu = 1000
        #expect(config.networkPlan().mtu == 1000)
        #expect(config.validate().map(\.code) == [.mtuBelowIPv6Minimum(mtu: 1000)])
        config.interface.mtu = 4000
        #expect(config.networkPlan().mtu == 4000)
        config.interface.mtu = nil
        #expect(config.networkPlan().mtu == 1420)
    }

    @Test func dnsMatchDomains() {
        var config = sampleConfig()
        #expect(config.networkPlan().dnsMatchDomains == [])

        // wg-quick behaviour: DNS servers without search domains answer for everything,
        // so the plan says so and the extension needs no fallback of its own.
        config.interface.dnsServers = ["10.0.0.1"]
        #expect(!config.isFullTunnel)
        #expect(config.networkPlan().dnsMatchDomains == [""])
        #expect(config.networkPlan().dnsServers == ["10.0.0.1"])

        config.interface.dnsSearchDomains = ["corp.example.com", "lan"]
        #expect(config.networkPlan().dnsMatchDomains == ["corp.example.com", "lan"])
        #expect(config.networkPlan().dnsSearchDomains == ["corp.example.com", "lan"])

        config.peers[0].allowedIPs = [cidr("0.0.0.0/0")]
        #expect(config.networkPlan().dnsMatchDomains == [""])
        #expect(config.networkPlan().dnsSearchDomains == ["corp.example.com", "lan"])

        config.peers[0].allowedIPs = [cidr("0.0.0.0/1"), cidr("128.0.0.0/2"), cidr("192.0.0.0/2")]
        #expect(config.networkPlan().dnsMatchDomains == [""])

        // Search domains without servers give the resolver nothing to match against.
        config.interface.dnsServers = []
        #expect(config.networkPlan().dnsMatchDomains == [])
    }

    @Test func tunnelRemoteAddress() {
        var config = sampleConfig()
        #expect(config.networkPlan().tunnelRemoteAddress == "127.0.0.1")
        config.peers[0].endpoint = Endpoint(host: "2001:db8::1", port: 1)
        #expect(config.networkPlan().tunnelRemoteAddress == "2001:db8::1")
        // A zone is not part of an address NetworkExtension accepts.
        config.peers[0].endpoint = Endpoint(host: "fe80::1%en0", port: 1)
        #expect(config.networkPlan().tunnelRemoteAddress == "fe80::1")
        config.peers[0].endpoint = nil
        #expect(config.networkPlan().tunnelRemoteAddress == "127.0.0.1")
        // The first peer that has an endpoint decides.
        config.peers.append(PeerConfig(publicKey: testKey(3), endpoint: Endpoint(host: "192.0.2.4", port: 1)))
        #expect(config.networkPlan().tunnelRemoteAddress == "192.0.2.4")
        config.peers = []
        #expect(config.networkPlan().tunnelRemoteAddress == "127.0.0.1")
    }

    @Test func publicInitHasUsableDefaults() {
        let plan = NetworkPlan()
        #expect(plan.mtu == 1420)
        #expect(plan.tunnelRemoteAddress == "127.0.0.1")
        #expect(plan.ipv4Routes.isEmpty)
    }
}

@Suite struct ValidationTests {
    private func ids(_ issues: [ConfigIssue], _ severity: ConfigIssue.Severity) -> [String] {
        issues.filter { $0.severity == severity }.map(\.id)
    }

    @Test func cleanConfigHasNoIssues() {
        #expect(sampleConfig().validate() == [])
        #expect(sampleConfig().validate(localNetworks: [cidr("192.168.1.0/24")]) == [])
    }

    @Test func noPeers() {
        let issues = sampleConfig(peers: []).validate()
        #expect(ids(issues, .error) == ["peers.none"])
        #expect(issues.map(\.code) == [.noPeers])
    }

    @Test func noAddress() {
        var config = sampleConfig()
        config.interface.addresses = []
        #expect(config.validate().map(\.code) == [.noAddress])
        #expect(config.validate()[0].severity == .error)
    }

    @Test func peerWithoutAllowedIPs() {
        var config = sampleConfig()
        config.peers[0].allowedIPs = []
        let issues = config.validate()
        #expect(issues.map(\.code) == [.peerHasNoAllowedIPs(peer: 1)])
        #expect(ids(issues, .error).isEmpty)
    }

    @Test func peerWithoutEndpoint() {
        var config = sampleConfig()
        config.peers[0].endpoint = nil
        #expect(config.validate().map(\.code) == [.peerHasNoEndpoint(peer: 1)])
        config.interface.listenPort = 51820
        #expect(config.validate() == [])
    }

    // The engine refuses port 0, so the tunnel could never start.
    @Test func endpointPortZeroIsAnError() {
        var config = sampleConfig()
        config.peers[0].endpoint = Endpoint("1.2.3.4:0")
        let issues = config.validate()
        #expect(issues.map(\.code) == [.peerEndpointPortZero(peer: 1)])
        #expect(issues[0].severity == .error)
        #expect(!TunnelConfig.importCheck(wgQuick: config.wgQuickText, name: "x").canSave)
    }

    @Test func duplicatePeerKeys() {
        var config = sampleConfig()
        config.peers.append(PeerConfig(publicKey: testKey(2), endpoint: Endpoint(host: "b.example", port: 1),
                                       allowedIPs: [cidr("10.0.0.0/24")]))
        let issues = config.validate()
        #expect(issues.map(\.code) == [.duplicatePeerKey(peer: 2, firstPeer: 1)])
        #expect(issues[0].severity == .error)
    }

    @Test func ownPublicKeyAsPeer() {
        var config = sampleConfig()
        config.peers[0].publicKey = config.interface.privateKey.publicKey
        #expect(config.validate().map(\.code) == [.peerHasOwnKey(peer: 1)])
    }

    @Test func overlappingAllowedIPs() {
        let config = sampleConfig(peers: [
            PeerConfig(publicKey: testKey(2), endpoint: Endpoint(host: "a.example", port: 1),
                       allowedIPs: [cidr("10.0.0.0/8"), cidr("192.168.9.0/24")]),
            PeerConfig(publicKey: testKey(3), endpoint: Endpoint(host: "b.example", port: 1),
                       allowedIPs: [cidr("10.1.0.0/16"), cidr("192.168.9.7/24"), cidr("172.16.0.0/12")]),
        ])
        let issues = config.validate()
        #expect(ids(issues, .error).isEmpty)
        #expect(issues.map(\.code) == [
            .allowedIPsNested(inner: cidr("10.1.0.0/16"), innerPeer: 2, outer: cidr("10.0.0.0/8"), outerPeer: 1),
            .allowedIPsRepeated(route: cidr("192.168.9.0/24"), peers: [1, 2]),
        ])
        #expect(issues[0].message.contains("goes to peer 2"))
        #expect(issues[1].message.contains("peers 1 and 2"))
        #expect(issues[1].message.contains("only peer 2"))
    }

    @Test func nestedOverlapNamesTheMoreSpecificPeer() {
        let config = sampleConfig(peers: [
            PeerConfig(publicKey: testKey(2), endpoint: Endpoint(host: "a.example", port: 1), allowedIPs: [cidr("10.1.0.0/16")]),
            PeerConfig(publicKey: testKey(3), endpoint: Endpoint(host: "b.example", port: 1), allowedIPs: [cidr("0.0.0.0/0")]),
        ])
        #expect(config.validate().map(\.code) == [
            .allowedIPsNested(inner: cidr("10.1.0.0/16"), innerPeer: 1, outer: cidr("0.0.0.0/0"), outerPeer: 2),
        ])
    }

    @Test func overlapIsReportedAgainstTheNearestEnclosingNetwork() {
        func peer(_ seed: UInt8, _ routes: [String]) -> PeerConfig {
            PeerConfig(publicKey: testKey(seed), endpoint: Endpoint(host: "a.example", port: 1), allowedIPs: routes.map(cidr))
        }
        var config = sampleConfig(peers: [
            peer(2, ["10.0.0.0/8", "10.1.1.0/24"]), peer(3, ["10.1.0.0/16"]), peer(4, ["10.1.1.0/24", "10.200.0.0/16"]),
            peer(5, ["10.1.1.0/24", "fd00::/8"]), peer(6, ["fd00:1::/32"]),
        ])
        config.interface.addresses.append(cidr("fd00::2/128"))
        #expect(config.validate().map(\.code) == [
            .allowedIPsNested(inner: cidr("10.1.0.0/16"), innerPeer: 2, outer: cidr("10.0.0.0/8"), outerPeer: 1),
            .allowedIPsRepeated(route: cidr("10.1.1.0/24"), peers: [1, 3, 4]),
            .allowedIPsNested(inner: cidr("10.1.1.0/24"), innerPeer: 4, outer: cidr("10.1.0.0/16"), outerPeer: 2),
            .allowedIPsNested(inner: cidr("10.200.0.0/16"), innerPeer: 3, outer: cidr("10.0.0.0/8"), outerPeer: 1),
            .allowedIPsNested(inner: cidr("fd00:1::/32"), innerPeer: 5, outer: cidr("fd00::/8"), outerPeer: 4),
        ])
    }

    // 3000 peers used to take 25 seconds in a quadratic pairwise comparison.
    @Test(.timeLimit(.minutes(1))) func manyPeersValidateQuickly() {
        var peers: [PeerConfig] = []
        for index in 0..<3000 {
            var raw = Data(repeating: 0, count: 32)
            raw[0] = UInt8(index & 0xFF)
            raw[1] = UInt8(index >> 8)
            raw[2] = 1
            peers.append(PeerConfig(
                publicKey: WGKey(rawValue: raw)!, endpoint: Endpoint(host: "a.example", port: 1),
                allowedIPs: [cidr("10.\(index / 256).\(index % 256).0/24"), cidr("10.0.0.0/8"), cidr("0.0.0.0/0"),
                             cidr("fd00:\(String(index, radix: 16))::/32")]))
        }
        let config = sampleConfig(peers: peers)
        let clock = ContinuousClock()
        var issues: [ConfigIssue] = []
        let elapsed = clock.measure { issues = config.validate(localNetworks: [cidr("192.168.1.0/24")]) }
        #expect(elapsed < .seconds(2))
        // Capped, with a note saying how many there were.
        let overlaps = issues.filter {
            switch $0.code {
            case .allowedIPsRepeated, .allowedIPsNested: return true
            default: return false
            }
        }
        #expect(overlaps.count == 20)
        #expect(issues.contains { $0.code == .overlapsNotAllListed(listed: 20, total: 3001) })
        #expect(Set(issues.map(\.id)).count == issues.count)
        #expect(issues.allSatisfy { $0.message.count < 400 })
    }

    @Test func localNetworkCollision() {
        let config = withRoutes(["192.168.1.0/24", "10.0.0.0/8", "fd00::/64"])
        // The local network is given as an interface address, host bits included.
        let issues = config.validate(localNetworks: [cidr("192.168.1.23/24"), cidr("172.20.0.0/16"), cidr("fd00::7/64")])
        #expect(ids(issues, .error).isEmpty)
        #expect(issues.map(\.code) == [
            .routeOverlapsLocalNetwork(route: cidr("192.168.1.0/24"), local: cidr("192.168.1.0/24")),
            .routeOverlapsLocalNetwork(route: cidr("fd00::/64"), local: cidr("fd00::/64")),
        ])
        #expect(issues[0].message.contains("192.168.1.0/24"))
    }

    @Test func localNetworkCollisionNamesBothSubnets() {
        let issues = withRoutes(["10.0.0.0/8"]).validate(localNetworks: [cidr("10.20.30.0/24"), cidr("10.20.30.0/24")])
        #expect(issues.count == 1)
        #expect(issues[0].message.contains("10.0.0.0/8"))
        #expect(issues[0].message.contains("10.20.30.0/24"))
    }

    @Test func fullTunnelDoesNotCollideWithLocalNetworks() {
        let covers = [
            ["0.0.0.0/0", "::/0"], ["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"],
            ["0.0.0.0/2", "64.0.0.0/2", "128.0.0.0/2", "192.0.0.0/2", "::/0"],
            // A full tunnel that also names the LAN explicitly.
            ["0.0.0.0/0", "192.168.1.0/24", "::/0"],
        ]
        for routes in covers {
            #expect(withRoutes(routes).validate(localNetworks: [cidr("192.168.1.0/24"), cidr("fe80::/64")]) == [])
        }
        // Only IPv4 is fully routed here, so the IPv6 route still collides.
        let mixed = withRoutes(["0.0.0.0/0", "fd00::/8"]).validate(localNetworks: [cidr("192.168.1.0/24"), cidr("fd00:1::/64")])
        #expect(mixed.map(\.code) == [.routeOverlapsLocalNetwork(route: cidr("fd00::/8"), local: cidr("fd00:1::/64"))])
        // Half the address space is not a full tunnel.
        let half = withRoutes(["0.0.0.0/1"]).validate(localNetworks: [cidr("10.1.2.0/24")])
        #expect(half.map(\.code) == [.routeOverlapsLocalNetwork(route: cidr("0.0.0.0/1"), local: cidr("10.1.2.0/24"))])
    }

    // Address = 192.168.1.50/24 installs a connected route for 192.168.1.0/24 whatever AllowedIPs say.
    @Test func interfaceSubnetCollidesWithLocalNetwork() {
        let config = withRoutes(["10.9.0.0/16"], addresses: ["192.168.1.50/24", "fd00:1::5/64", "172.16.0.9/32"])
        let issues = config.validate(localNetworks: [cidr("192.168.1.0/24"), cidr("fd00:1::/64"), cidr("172.16.0.0/24")])
        #expect(issues.map(\.code) == [
            .addressOverlapsLocalNetwork(address: cidr("192.168.1.0/24"), local: cidr("192.168.1.0/24")),
            .addressOverlapsLocalNetwork(address: cidr("fd00:1::/64"), local: cidr("fd00:1::/64")),
        ])
        #expect(issues.allSatisfy { $0.severity == .warning })
        #expect(issues[0].message.contains("192.168.1.0/24"))

        // Still reported on a full tunnel: the connected route is there either way.
        let full = withRoutes(["0.0.0.0/0", "::/0"], addresses: ["192.168.1.50/24", "fd00::2/128"])
        #expect(full.validate(localNetworks: [cidr("192.168.0.0/16")]).map(\.code) == [
            .addressOverlapsLocalNetwork(address: cidr("192.168.1.0/24"), local: cidr("192.168.0.0/16")),
        ])
    }

    // A warning, not an error: this is one of the most common provider configs, and the
    // routes are installed anyway so the family is dropped inside the tunnel, not leaked.
    @Test func defaultRouteWithoutAddressOfThatFamilyIsAWarning() {
        // The common leak: "::/0" in AllowedIPs with an IPv4-only interface.
        let v6Leak = withRoutes(["0.0.0.0/0", "::/0"], addresses: ["10.0.0.2/32"]).validate()
        #expect(v6Leak.map(\.code) == [.defaultRouteWithoutAddress(family: .v6)])
        #expect(v6Leak[0].severity == .warning)
        #expect(v6Leak[0].message == "This tunnel routes all IPv6 traffic but has no IPv6 address, so IPv6 will not work while it is connected.")

        let v4Leak = withRoutes(["0.0.0.0/0", "::/0"], addresses: ["fd00::2/128"]).validate()
        #expect(v4Leak.map(\.code) == [.defaultRouteWithoutAddress(family: .v4)])
        #expect(v4Leak[0].severity == .warning)
        #expect(v4Leak[0].message == "This tunnel routes all IPv4 traffic but has no IPv4 address, so IPv4 will not work while it is connected.")

        // A cover built from halves is a default route too.
        let halves = withRoutes(["0.0.0.0/0", "::/1", "8000::/1"], addresses: ["10.0.0.2/32"]).validate()
        #expect(halves.map(\.code) == [.defaultRouteWithoutAddress(family: .v6)])

        #expect(withRoutes(["0.0.0.0/0", "::/0"]).validate() == [])
        #expect(withRoutes(["0.0.0.0/0"], addresses: ["10.0.0.2/32"]).validate() == [])
    }

    @Test func otherRoutesWithoutAddressOfThatFamilyAreAWarning() {
        let issues = withRoutes(["10.0.0.0/8", "fd00::/8", "2001:db8::/32"], addresses: ["10.0.0.2/32"]).validate()
        #expect(issues.map(\.code) == [.routesWithoutAddress(family: .v6, count: 2)])
        #expect(issues[0].severity == .warning)
        #expect(issues[0].message == "This tunnel routes some IPv6 networks but has no IPv6 address, so those networks will not be reachable while it is connected.")
        let v4 = withRoutes(["10.0.0.0/8", "fd00::/8"], addresses: ["fd00::2/128"]).validate()
        #expect(v4.map(\.code) == [.routesWithoutAddress(family: .v4, count: 1)])
    }

    @Test func commonProviderConfigCanBeSaved() {
        let text = withRoutes(["0.0.0.0/0", "::/0"], addresses: ["10.0.0.2/32"]).wgQuickText
        let check = TunnelConfig.importCheck(wgQuick: text, name: "provider")
        #expect(check.canSave)
        #expect(check.warnings.map(\.code) == [.defaultRouteWithoutAddress(family: .v6)])
        // No Address at all is still an error.
        let none = TunnelConfig.importCheck(wgQuick: withRoutes(["0.0.0.0/0", "::/0"], addresses: []).wgQuickText, name: "x")
        #expect(!none.canSave)
        #expect(none.errors.map(\.code) == [.noAddress])
    }

    // The plan keeps the routes and names the family, so the extension decides nothing itself.
    @Test func planListsRoutesForFamiliesWithoutAddress() {
        let v6 = withRoutes(["0.0.0.0/0", "::/0", "fd00::/8"], addresses: ["10.0.0.2/32"]).networkPlan()
        #expect(v6.ipv6Addresses.isEmpty)
        #expect(v6.ipv6Routes == [cidr("::/0"), cidr("fd00::/8")])
        #expect(v6.ipv4Routes == [cidr("0.0.0.0/0")])

        let v4 = withRoutes(["10.0.0.0/8", "::/0"], addresses: ["fd00::2/128"]).networkPlan()
        #expect(v4.ipv4Addresses.isEmpty)
        #expect(v4.ipv4Routes == [cidr("10.0.0.0/8")])
    }

    @Test func mtuChecks() {
        var config = sampleConfig()
        // 68...4064 is what the engine's fixed packet buffers can carry.
        for mtu: UInt16 in [0, 67, 4065, 9000, 65535] {
            config.interface.mtu = mtu
            let issues = config.validate()
            #expect(issues.map(\.code) == [.mtuOutOfRange(mtu: mtu)])
            #expect(issues.first?.severity == .error)
            #expect(issues.first?.message.contains("from 68 to 4064") == true)
        }
        for mtu: UInt16 in [68, 576, 1420, 4064] {
            config.interface.mtu = mtu
            #expect(config.validate() == [])
        }
        #expect(NetworkPlan.mtuRange == 68...4064)

        // Below the IPv6 minimum is an error, not something to fix up silently.
        config.interface.addresses.append(cidr("fd00::2/64"))
        config.interface.mtu = 1279
        #expect(config.validate().map(\.code) == [.mtuBelowIPv6Minimum(mtu: 1279)])
        #expect(config.validate()[0].severity == .error)
        #expect(config.networkPlan().mtu == 1279)
        config.interface.mtu = 1280
        #expect(config.validate() == [])
    }

    @Test func dnsOnSplitTunnelIsInformational() {
        var config = sampleConfig()
        config.interface.dnsServers = ["10.0.0.1"]
        let issues = config.validate()
        #expect(issues.map(\.code) == [.dnsAppliesToAllDomains])
        #expect(issues[0].isInformational)
        #expect(issues[0].severity == .warning)
        // The text must agree with what the plan does.
        #expect(issues[0].message.contains("every DNS lookup"))
        #expect(config.networkPlan().dnsMatchDomains == [""])

        config.interface.dnsSearchDomains = ["corp.example.com"]
        #expect(config.validate() == [])
        config.interface.dnsSearchDomains = []
        config.peers[0].allowedIPs = [cidr("0.0.0.0/0")]
        #expect(config.validate() == [])
    }

    @Test func issueIDsAreUnique() {
        var config = sampleConfig(peers: [
            PeerConfig(publicKey: testKey(2), allowedIPs: [cidr("10.0.0.0/8"), cidr("10.0.0.0/8"), cidr("192.168.0.0/16")]),
            PeerConfig(publicKey: testKey(3), allowedIPs: [cidr("10.0.0.0/8"), cidr("10.2.0.0/16"), cidr("192.168.1.0/24")]),
            PeerConfig(publicKey: testKey(4), endpoint: Endpoint(host: "a.example", port: 0), allowedIPs: [cidr("fd00::/8")]),
            PeerConfig(publicKey: testKey(4)),
        ])
        config.interface.addresses = [cidr("192.168.1.9/24")]
        config.interface.mtu = 50
        config.interface.dnsServers = ["1.1.1.1"]
        let issues = config.validate(localNetworks: [cidr("192.168.1.0/24"), cidr("10.0.0.0/24")])
        #expect(issues.count > 10)
        #expect(Set(issues.map(\.id)).count == issues.count)
        #expect(issues.allSatisfy { !$0.message.isEmpty && $0.code != .other })
    }

    @Test func messagesNeverContainKeys() {
        var config = sampleConfig()
        config.peers.append(config.peers[0])
        config.peers.append(PeerConfig(publicKey: config.interface.privateKey.publicKey))
        for issue in config.validate() {
            #expect(Redactor.redact(issue.message) == issue.message)
        }
    }

    @Test func documentedInitStillWorks() {
        let issue = ConfigIssue(id: "x", severity: .warning, message: "m")
        #expect(issue.code == .other)
        #expect(issue.line == nil)
        #expect(!issue.isInformational)
    }
}
