import NetworkExtension
import OxtunKit
import Testing
@testable import OxtunTunnelCore

@Suite struct NetworkSettingsTests {
    private struct Shape: Equatable {
        var v4Addresses: [String]?
        var v4Masks: [String]?
        var v4Routes: [String]?
        var v6Addresses: [String]?
        var v6Prefixes: [Int]?
        var v6Routes: [String]?
    }

    private func build(address: String, allowed: String, dns: String = "") throws -> NEPacketTunnelNetworkSettings {
        let text = Sample.config(address: address, endpoint: nil, allowed: allowed, interface: dns)
        return NetworkSettings.build(plan: try TunnelConfig(wgQuick: text, name: "test").networkPlan())
    }

    private func shape(_ settings: NEPacketTunnelNetworkSettings) -> Shape {
        let v4 = settings.ipv4Settings
        let v6 = settings.ipv6Settings
        return Shape(
            v4Addresses: v4?.addresses, v4Masks: v4?.subnetMasks,
            v4Routes: v4?.includedRoutes?.map { "\($0.destinationAddress)/\($0.destinationSubnetMask)" },
            v6Addresses: v6?.addresses, v6Prefixes: v6?.networkPrefixLengths.map(\.intValue),
            v6Routes: v6?.includedRoutes?.map { "\($0.destinationAddress)/\($0.destinationNetworkPrefixLength)" })
    }

    // A family with routes but no address still gets its routes, on
    // address-less settings: otherwise that traffic would bypass the tunnel.
    @Test func routesAreInstalledForAFamilyWithoutAddress() throws {
        #expect(shape(try build(address: "10.0.0.2/32", allowed: "0.0.0.0/0, ::/0")) == Shape(
            v4Addresses: ["10.0.0.2"], v4Masks: ["255.255.255.255"], v4Routes: ["0.0.0.0/0.0.0.0"],
            v6Addresses: [], v6Prefixes: [], v6Routes: ["::/0"]))
        #expect(shape(try build(address: "10.0.0.2/32", allowed: "10.9.0.0/16, fd00:9::/64")) == Shape(
            v4Addresses: ["10.0.0.2"], v4Masks: ["255.255.255.255"], v4Routes: ["10.9.0.0/255.255.0.0"],
            v6Addresses: [], v6Prefixes: [], v6Routes: ["fd00:9::/64"]))
        #expect(shape(try build(address: "fd00::2/64", allowed: "0.0.0.0/0, ::/0")) == Shape(
            v4Addresses: [], v4Masks: [], v4Routes: ["0.0.0.0/0.0.0.0"],
            v6Addresses: ["fd00::2"], v6Prefixes: [64], v6Routes: ["::/0"]))
    }

    @Test func aFamilyWithoutRoutesGetsNoSettings() throws {
        #expect(shape(try build(address: "10.0.0.2/24", allowed: "10.9.0.0/16")) == Shape(
            v4Addresses: ["10.0.0.2"], v4Masks: ["255.255.255.0"], v4Routes: ["10.9.0.0/255.255.0.0"]))
    }

    @Test func dns() throws {
        // Split tunnel with DNS servers and no search domain: match everything.
        let split = try build(address: "10.0.0.2/24", allowed: "10.9.0.0/16", dns: "DNS = 10.9.0.1")
        #expect(split.dnsSettings?.servers == ["10.9.0.1"])
        #expect(split.dnsSettings?.matchDomains == [""])
        #expect(try build(address: "10.0.0.2/24", allowed: "0.0.0.0/0").dnsSettings == nil)
    }
}
