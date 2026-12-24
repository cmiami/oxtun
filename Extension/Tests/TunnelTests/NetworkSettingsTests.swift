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

    @Test func dnsOverHTTPS() throws {
        let dns = try #require(try build(address: "10.0.0.2/24", allowed: "0.0.0.0/0", dns: """
            DNS = 10.9.0.1, search.example
            #Oxtun: EncryptedDNS = https://dns.example.com/dns-query, 192.0.2.53
            """).dnsSettings as? NEDNSOverHTTPSSettings)
        #expect(dns.serverURL?.absoluteString == "https://dns.example.com/dns-query")
        #expect(dns.servers == ["192.0.2.53"])
        #expect(dns.searchDomains == ["search.example"])
        #expect(dns.matchDomains == [""])
        #expect(!dns.allowFailover)
    }

    @Test func dnsOverTLSForSomeDomains() throws {
        let dns = try #require(try build(address: "10.0.0.2/24", allowed: "10.9.0.0/16", dns: """
            #Oxtun: EncryptedDNS = tls://dns.example.com, 10.9.0.53
            #Oxtun: DNSMatchDomains = corp.example.com
            """).dnsSettings as? NEDNSOverTLSSettings)
        #expect(dns.serverName == "dns.example.com")
        #expect(dns.servers == ["10.9.0.53"])
        #expect(dns.matchDomains == ["corp.example.com"])
        #expect(dns.matchDomainsNoSearch)
        #expect(!dns.allowFailover)
    }

    @Test func plainDNSForSomeDomains() throws {
        let dns = try #require(try build(address: "10.0.0.2/24", allowed: "10.9.0.0/16",
                                         dns: "DNS = 10.9.0.1\n#Oxtun: DNSMatchDomains = corp.example.com").dnsSettings)
        #expect(dns.dnsProtocol == .cleartext)
        #expect(dns.matchDomains == ["corp.example.com"])
        #expect(dns.matchDomainsNoSearch)
    }

    /// A profile's text never passes through the app: the extension itself must refuse it.
    @Test func aBrokenDirectiveStopsTheStart() async {
        let harness = Harness()
        await #expect(throws: TunnelError.self) {
            _ = try await harness.prepare(Sample.config(interface: "#Oxtun: EncryptedDNS = dns.example.com"))
        }
    }
}
