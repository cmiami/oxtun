import Foundation
import Testing
@testable import OxtunKit

@Suite struct EncryptedDNSTests {
    private func problem(_ text: String) -> EncryptedDNS.Problem? {
        do { _ = try EncryptedDNS(text); return nil } catch { return error }
    }

    @Test func theSchemeSelectsTheProtocol() throws {
        let https = try EncryptedDNS("https://dns.example.com:8443/dns-query, 192.0.2.53 2001:db8::53")
        #expect(https.server == .https(URL(string: "https://dns.example.com:8443/dns-query")!))
        #expect(https.addresses == ["192.0.2.53", "2001:db8::53"])
        #expect(https.text == "https://dns.example.com:8443/dns-query, 192.0.2.53, 2001:db8::53")
        #expect(try EncryptedDNS("TLS://DNS.example.com").server == .tls("dns.example.com"))
        #expect(try EncryptedDNS("https://dns.example.com/").addresses.isEmpty)
    }

    @Test func anAddressAsHostIsItsOwnServerAddress() throws {
        #expect(try EncryptedDNS("https://192.0.2.53/dns-query").addresses == ["192.0.2.53"])
        #expect(try EncryptedDNS("https://[2001:db8::53]/dns-query").addresses == ["2001:db8::53"])
        let dns = try EncryptedDNS("https://192.0.2.53/dns-query")
        #expect(try EncryptedDNS(dns.text) == dns)
    }

    @Test(arguments: [
        "dns.example.com", "http://dns.example.com/dns-query", "https://", "https:///dns-query", "tls://", "tls://192.0.2.1",
        "tls://dns.example.com:853", "tls://dns.example.com/", "https://user:pw@dns.example.com/q", "https://dns.example.com/q?token=1",
        "https://dns.example.com/dns-query{?dns}", "https://dns.example.com/q%zz", "https://-bad-/q", "https://1.2.3/q", "192.0.2.1",
        "https://dns.example.com:99999/q", "https://d\u{00FC}s.example/q",
    ])
    func refusesWhatIsNotAnEncryptedServer(_ text: String) {
        #expect(problem(text) == .notAServer)
    }

    @Test func otherProblems() {
        #expect(problem(" , ") == .missing)
        #expect(problem("https://dns.example.com") == .missingPath)
        #expect(problem("https://dns.example.com/q, other.example") == .notAnAddress)
        #expect(problem("https://dns.example.com/q, fe80::1%en0") == .notAnAddress)
        #expect(problem("https://a.example/q, https://b.example/q") == .notAnAddress)
    }

    @Test func presets() throws {
        #expect(EncryptedDNS.presets.map(\.name) == ["Cloudflare", "Quad9", "Google"])
        for preset in EncryptedDNS.presets {
            #expect(try EncryptedDNS(preset.dns.text) == preset.dns)
            #expect(Set(preset.dns.addresses.compactMap { IPCIDR($0)?.family }) == [.v4, .v6])
            guard case .https = preset.dns.server else { Issue.record("\(preset.id) is not DNS over HTTPS"); continue }
        }
    }

    @Test func aCustomServerIsHiddenAndAPresetIsNot() throws {
        for text in ["https://dns.example.com/abc123, 192.0.2.53", "tls://abc123.dns.example.com, 192.0.2.53"] {
            let dns = try EncryptedDNS(text)
            for shown in [dns.redactedText, "\(dns)", String(reflecting: dns)] {
                #expect(!shown.contains("abc123") && !shown.contains("example"))
            }
            #expect(dns.redactedText.hasSuffix("://(redacted), 192.0.2.53"))
        }
        #expect(EncryptedDNS.presets[1].dns.redactedText == EncryptedDNS.presets[1].dns.text)
    }
}

@Suite struct DirectiveTests {
    private func text(_ interface: String, allowed: String = "10.0.0.0/8", address: String = "10.0.0.2/32") -> String {
        """
        [Interface]
        PrivateKey = \(testKey(1).base64)
        Address = \(address)
        \(interface)
        [Peer]
        PublicKey = \(testKey(2).base64)
        Endpoint = 192.0.2.1:51820
        AllowedIPs = \(allowed)

        """
    }
    private func check(_ interface: String, allowed: String = "10.0.0.0/8") -> ImportCheck {
        TunnelConfig.importCheck(wgQuick: text(interface, allowed: allowed), name: "t")
    }
    private let custom = "#Oxtun: EncryptedDNS = https://dns.example.com/abc123, 10.0.0.53"

    @Test func parsesAndRoundTrips() throws {
        let config = try parsed(text(custom + "\n#Oxtun: DNSMatchDomains = corp.example.com, lan.\n#Oxtun: DNSMatchDomains = b.example")).config
        #expect(config.interface.encryptedDNS?.addresses == ["10.0.0.53"])
        #expect(config.interface.dnsMatchDomains == ["corp.example.com", "lan", "b.example"])
        #expect(try TunnelConfig(wgQuick: config.wgQuickText, name: "t") == config)
        #expect(config.wgQuickText.contains("\n#Oxtun: DNSMatchDomains = corp.example.com, lan, b.example\n"))
    }

    @Test(arguments: ["#Oxtun: EncryptedDNS = @", "  # oxtun:encrypteddns=@", "#\tOXTUN: ENCRYPTEDDNS = @ # note"])
    func spellingIsForgiving(_ line: String) throws {
        let line = line.replacingOccurrences(of: "@", with: "https://dns.example.com/q")
        #expect(try parsed(text(line)).config.interface.encryptedDNS != nil)
    }

    /// What wg-quick (darwin.bash) and wg see: everything from "#" removed.
    @Test func exportsOnlyKeysWgQuickKnows() throws {
        let config = try parsed(text(custom + "\n#Oxtun: DNSMatchDomains = lan\nDNS = 10.0.0.1")).config
        let known = ["[interface]", "[peer]", "privatekey", "address", "dns", "publickey", "endpoint", "allowedips", ""]
        for line in config.wgQuickText.split(separator: "\n", omittingEmptySubsequences: false) {
            let stripped = line.prefix { $0 != "#" }
            #expect(known.contains(stripped.prefix { $0 != "=" }.trimmingCharacters(in: .whitespaces).lowercased()))
        }
    }

    @Test func ordinaryCommentsStayComments() throws {
        for comment in ["# Oxtun is a client", "# note #Oxtun: EncryptedDNS = x", "#EncryptedDNS = x", "DNS = 10.0.0.1 #Oxtun: EncryptedDNS = x"] {
            let result = try parsed(text(comment))
            #expect(result.config.interface.encryptedDNS == nil)
            #expect(result.notes.isEmpty)
        }
    }

    /// Skipping any of these would mean plain DNS without a word.
    @Test func mistakesAreErrorsWithTheirLine() {
        let cases: [(String, WgQuickError.Code)] = [
            ("#Oxtun: EncryptDNS = https://a.example/q", .unknownDirective(name: "EncryptDNS")),
            ("#Oxtun: EncryptedDNS https://a.example/q", .unknownDirective(name: "(hidden)")),
            ("#Oxtun: EncryptedDNS =", .missingValue(key: "EncryptedDNS")),
            ("#Oxtun: EncryptedDNS = a.example", .invalidEncryptedDNS(.notAServer)),
            ("#Oxtun: EncryptedDNS = https://a.example", .invalidEncryptedDNS(.missingPath)),
            ("#Oxtun: EncryptedDNS = https://a.exam\u{200B}ple/q", .forbiddenCharacter(codePoint: 0x200B)),
            ("#Oxtun: DNSMatchDomains = *.corp.example", .invalidMatchDomain(value: "*.corp.example")),
            ("#Oxtun: DNSMatchDomains = 10.0.0.1", .invalidMatchDomain(value: "10.0.0.1")),
            ("#Oxtun: DNSMatchDomains = .", .invalidMatchDomain(value: ".")),
        ]
        for (line, code) in cases {
            let error = parseError(text(line))
            #expect(error?.code == code)
            #expect(error?.line == 4)
        }
        #expect(parseError(text("") + custom)?.code == .keyInWrongSection(key: "EncryptedDNS", expected: .interface))
        #expect(parseError(custom + "\n" + text(""))?.line == 1)
    }

    @Test func aRepeatedServerIsNotedAndTheLastWins() throws {
        let result = try parsed(text("#Oxtun: EncryptedDNS = https://a.example/q\n" + custom))
        #expect(result.notes.map(\.code) == [.repeatedKey(key: "EncryptedDNS")])
        #expect(result.config.interface.encryptedDNS?.addresses == ["10.0.0.53"])
    }

    @Test func aCustomServerNeverShows() throws {
        for line in [custom, custom + ", x", "#Oxtun: EncryptedDNS = https://abc123.example.com", "#Oxtun: EncryptedDNS = ftp://abc123/"] {
            #expect(!everythingShown(check(line)).contains("abc123"))
        }
        let config = try parsed(text(custom)).config
        #expect(!config.redactedWgQuickText.contains("abc123"))
        #expect(!"\(config)".contains("abc123"))
    }

    // MARK: Validation

    @Test func findings() {
        let public9 = "#Oxtun: EncryptedDNS = https://dns.quad9.net/dns-query, 9.9.9.9"
        #expect(check(custom).issues.isEmpty)
        #expect(check("DNS = 10.0.0.1\n" + custom).issues.map(\.code) == [.encryptedDNSReplacesServers])
        #expect(check(public9).issues.map(\.code) == [.encryptedDNSOutsideTunnel])
        #expect(check(public9, allowed: "0.0.0.0/0").issues.isEmpty)
        for preset in EncryptedDNS.presets {
            let line = "#Oxtun: EncryptedDNS = \(preset.dns.text)"
            #expect(check(line, allowed: "0.0.0.0/0").issues.isEmpty)
            #expect(!check(line, allowed: "0.0.0.0/0, ::/0").issues.map(\.code).contains(.encryptedDNSOutsideTunnel))
            #expect(check(line).issues.map(\.code) == [.encryptedDNSOutsideTunnel])
        }
        #expect(check("#Oxtun: EncryptedDNS = tls://dns.quad9.net").issues.map(\.code) == [.encryptedDNSWithoutAddresses])
        #expect(check("DNS = 10.0.0.1\n#Oxtun: DNSMatchDomains = lan").issues.isEmpty)
        #expect(check("DNS = 10.0.0.1\n#Oxtun: DNSMatchDomains = lan", allowed: "0.0.0.0/0").issues.map(\.code) == [.matchDomainsOnFullTunnel])
        let alone = check("DNS = search.example\n#Oxtun: DNSMatchDomains = lan")
        #expect(alone.errors.map(\.code) == [.matchDomainsWithoutDNS])
        #expect(!alone.canSave)
    }

    // MARK: Plan

    private func plan(_ interface: String, allowed: String = "10.0.0.0/8", address: String = "10.0.0.2/32") throws -> NetworkPlan {
        try parsed(text(interface, allowed: allowed, address: address)).config.networkPlan()
    }

    @Test func encryptedDNSReplacesPlainServersForEveryDomain() throws {
        let plan = try plan("DNS = 10.0.0.1, corp.example.com\n" + custom)
        #expect(plan.encryptedDNS != nil)
        #expect(plan.dnsServers == ["10.0.0.53"])
        #expect(plan.dnsSearchDomains == ["corp.example.com"])
        #expect(plan.dnsMatchDomains == [""])
        #expect(!plan.dnsMatchDomainsNoSearch)
    }

    @Test func explicitMatchDomainsWin() throws {
        for allowed in ["10.0.0.0/8", "0.0.0.0/0"] {
            for dns in ["DNS = 10.0.0.1, search.example", custom] {
                let plan = try plan(dns + "\n#Oxtun: DNSMatchDomains = lan", allowed: allowed)
                #expect(plan.dnsMatchDomains == ["lan"])
                #expect(plan.dnsMatchDomainsNoSearch)
            }
        }
        #expect(try plan("#Oxtun: DNSMatchDomains = lan").dnsMatchDomains.isEmpty)
    }

    @Test func addressesTheTunnelCarriesArePreferred() throws {
        let both = "#Oxtun: EncryptedDNS = https://a.example/q, 192.0.2.53, 2001:db8::53"
        #expect(try plan(both).dnsServers == ["192.0.2.53", "2001:db8::53"])
        #expect(try plan(both, allowed: "0.0.0.0/0").dnsServers == ["192.0.2.53"])
        // Routed, but without an IPv6 address the tunnel cannot carry it.
        #expect(try plan(both, allowed: "0.0.0.0/0, ::/0").dnsServers == ["192.0.2.53"])
        #expect(try plan(both, allowed: "0.0.0.0/0, ::/0", address: "10.0.0.2/32, fd00::2/128").dnsServers.count == 2)
        #expect(try plan("#Oxtun: EncryptedDNS = tls://a.example").dnsServers.isEmpty)
    }
}
