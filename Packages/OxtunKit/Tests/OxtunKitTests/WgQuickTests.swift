import Foundation
import Testing
import OxtunKit

@Suite struct WgQuickParserTests {
    let priv = testKey(1).base64
    let pub = testKey(2).base64
    let psk = testKey(3).base64

    private func interface(_ extra: String) -> String { "[Interface]\nPrivateKey = \(priv)\n\(extra)" }
    private func peer(_ extra: String) -> String { "[Interface]\nPrivateKey = \(priv)\n[Peer]\nPublicKey = \(pub)\n\(extra)" }

    @Test func parsesFullConfig() throws {
        let text = """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.0.0.2/24, fd00::2/64
        ListenPort = 51821
        MTU = 1380
        DNS = 10.0.0.1, corp.example.com, fd00::1

        [Peer]
        PublicKey = \(pub)
        PresharedKey = \(psk)
        Endpoint = vpn.example.com:51820
        AllowedIPs = 10.0.0.0/24, fd00::/64
        PersistentKeepalive = 25
        """
        let result = try TunnelConfig.parse(wgQuick: text, name: "office")
        let config = result.config
        #expect(result.notes.isEmpty)
        #expect(config.name == "office")
        #expect(config.interface.privateKey == testKey(1))
        #expect(config.interface.addresses == [cidr("10.0.0.2/24"), cidr("fd00::2/64")])
        #expect(config.interface.listenPort == 51821)
        #expect(config.interface.mtu == 1380)
        #expect(config.interface.dnsServers == ["10.0.0.1", "fd00::1"])
        #expect(config.interface.dnsSearchDomains == ["corp.example.com"])
        #expect(config.peers.count == 1)
        #expect(config.peers[0].publicKey == testKey(2))
        #expect(config.peers[0].presharedKey == testKey(3))
        #expect(config.peers[0].endpoint == Endpoint(host: "vpn.example.com", port: 51820))
        #expect(config.peers[0].allowedIPs == [cidr("10.0.0.0/24"), cidr("fd00::/64")])
        #expect(config.peers[0].persistentKeepalive == 25)
        #expect(try TunnelConfig(wgQuick: text, name: "office") == config)
    }

    @Test func minimalConfig() throws {
        let config = try TunnelConfig(wgQuick: "[Interface]\nPrivateKey=\(priv)", name: "m")
        #expect(config.interface.addresses.isEmpty)
        #expect(config.interface.listenPort == nil)
        #expect(config.interface.mtu == nil)
        #expect(config.peers.isEmpty)
    }

    @Test func keysAndSectionsAreCaseInsensitive() throws {
        let text = """
        [INTERFACE]
        privatekey = \(priv)
        ADDRESS = 10.0.0.2
        [ peer ]
        PUBLICKEY = \(pub)
        allowedips = 0.0.0.0/0
        persistentKEEPALIVE = 5
        """
        let config = try TunnelConfig(wgQuick: text, name: "c")
        #expect(config.interface.addresses == [cidr("10.0.0.2/32")])
        #expect(config.peers[0].allowedIPs == [cidr("0.0.0.0/0")])
        #expect(config.peers[0].persistentKeepalive == 5)
    }

    // U+212A KELVIN SIGN lowercases to "k" under Unicode rules; it must not spell a real key.
    @Test func keyNamesMatchASCIIOnly() throws {
        let result = try parsed(interface("Address = 10.0.0.2/32\nListenPort = 1\nListen\u{212A}ort = 2\nMT\u{FF35} = 1300"))
        #expect(result.config.interface.listenPort == 1)
        #expect(result.config.interface.mtu == nil)
        #expect(result.notes.count == 2)
        #expect(parseError("[Interface]\nPrivate\u{212A}ey = \(priv)")?.code == .missingPrivateKey)
        #expect(parseError("[\u{212A}nterface]\nPrivateKey = \(priv)") != nil)
        #expect(parseError(peer("PersistentKeepalive = \u{FF4F}ff")) != nil)
    }

    @Test func hashCommentsBlankLinesAndWhitespace() throws {
        let text = """
        # leading comment

        \t[Interface]   # trailing comment
           PrivateKey   =   \(priv)   # trailing
        Address=10.0.0.2/32#no space
        \t
        [Peer]
        PublicKey\t=\t\(pub)
        AllowedIPs = 10.0.0.0/24 ,10.1.0.0/16,, 10.2.0.0/16 ,
        """
        let result = try parsed(text)
        #expect(result.notes.isEmpty)
        #expect(result.config.interface.privateKey == testKey(1))
        #expect(result.config.interface.addresses == [cidr("10.0.0.2/32")])
        #expect(result.config.peers[0].allowedIPs == [cidr("10.0.0.0/24"), cidr("10.1.0.0/16"), cidr("10.2.0.0/16")])
    }

    // wg(8) config.c has COMMENT_CHAR '#' only, and wg-quick strips "${line%%\#*}":
    // a semicolon is ordinary text, so these lines are what wg would make of them.
    @Test func semicolonIsNotAComment() throws {
        #expect(parseError(interface("; a note"))?.code == .notKeyValue)
        #expect(parseError(interface("Address = 10.0.0.2/32 ; trailing"))?.code == .invalidAddress(value: ";"))
        let result = try parsed(interface(";Address = 10.9.9.9/32"))
        #expect(result.config.interface.addresses.isEmpty)
        #expect(result.notes.map(\.code) == [.ignoredKey(key: "(hidden)")])
    }

    @Test func crlfAndBOM() throws {
        let text = "\u{FEFF}[Interface]\r\nPrivateKey = \(priv)\r\nAddress = 10.0.0.2/32\r\n\r\n[Peer]\r\nPublicKey = \(pub)\r\n"
        let config = try TunnelConfig(wgQuick: text, name: "c")
        #expect(config.interface.addresses == [cidr("10.0.0.2/32")])
        #expect(config.peers.count == 1)
    }

    @Test func lineNumbersSurviveCRLFAndBareCR() {
        #expect(parseError("[Interface]\r\nPrivateKey = \(priv)\r\n\r\nMTU = x\r\n")?.line == 4)
        #expect(parseError("[Interface]\rPrivateKey = \(priv)\rMTU = x")?.line == 3)
        #expect(parseError("[Interface]\n\r\n\rMTU = x")?.line == 4)
    }

    // Unicode's other line breaks must not end a comment and start a live line.
    @Test(arguments: ["\u{2028}", "\u{2029}", "\u{0085}", "\u{000B}", "\u{000C}"])
    func onlyRealNewlinesSplitLines(_ separator: String) throws {
        let text = peer("AllowedIPs = 10.0.0.0/24\n# note\(separator)AllowedIPs = 0.0.0.0/0\n# x\(separator)[Peer]")
        let result = try parsed(text)
        #expect(result.config.peers.count == 1)
        #expect(result.config.peers[0].allowedIPs == [cidr("10.0.0.0/24")])
        #expect(!result.config.isFullTunnel)
        // Outside a comment the same character is refused, with its line.
        let error = parseError(peer("AllowedIPs = 10.0.0.0/24\(separator)AllowedIPs = 0.0.0.0/0"))
        #expect(error?.line == 5)
        #expect(error?.code == .forbiddenCharacter(codePoint: separator.unicodeScalars.first!.value))
    }

    @Test(arguments: [
        "\u{0000}", "\u{0007}", "\u{001B}", "\u{007F}", "\u{0080}", "\u{009F}", "\u{202A}", "\u{202E}",
        "\u{2066}", "\u{2069}", "\u{200B}", "\u{200F}", "\u{FEFF}",
    ])
    func controlAndBidiCharactersAreRejected(_ character: String) {
        let code = WgQuickError.Code.forbiddenCharacter(codePoint: character.unicodeScalars.first!.value)
        let inValue = parseError(peer("Endpoint = vpn\(character).example.com:51820"))
        #expect(inValue?.line == 5)
        #expect(inValue?.code == code)
        #expect(parseError(interface("Add\(character)ress = 10.0.0.2/32"))?.code == code)
        #expect(parseError(interface("PostUp = echo \(character)"))?.code == code)
        #expect(parseError("[Inter\(character)face]\nPrivateKey = \(priv)")?.code == code)
        #expect(inValue?.message.unicodeScalars.contains(character.unicodeScalars.first!) == false)
        // In a comment it is only text.
        #expect(parseError(interface("# comment \(character) here")) == nil)
    }

    @Test func tabsAreWhitespace() throws {
        let config = try TunnelConfig(wgQuick: interface("Address\t=\t10.0.0.2/32\t10.0.0.3/32"), name: "c")
        #expect(config.interface.addresses == [cidr("10.0.0.2/32"), cidr("10.0.0.3/32")])
    }

    // wg-quick: ADDRESSES+=( ${value//,/ } ), and the same for DNS.
    @Test func listsMayBeSeparatedByWhitespace() throws {
        let text = """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.0.0.2/24 fd00::2/64
        DNS = 1.1.1.1 8.8.8.8  corp.example.com,lan
        [Peer]
        PublicKey = \(pub)
        AllowedIPs = 10.0.0.0/24 10.1.0.0/16\t, fd00::/64
        """
        let result = try parsed(text)
        #expect(result.notes.isEmpty)
        #expect(result.config.interface.addresses == [cidr("10.0.0.2/24"), cidr("fd00::2/64")])
        #expect(result.config.interface.dnsServers == ["1.1.1.1", "8.8.8.8"])
        #expect(result.config.interface.dnsSearchDomains == ["corp.example.com", "lan"])
        #expect(result.config.peers[0].allowedIPs == [cidr("10.0.0.0/24"), cidr("10.1.0.0/16"), cidr("fd00::/64")])
    }

    @Test func emptyListsMeanNone() throws {
        let result = try parsed("[Interface]\nPrivateKey = \(priv)\nAddress =\nDNS =\n[Peer]\nPublicKey = \(pub)\nAllowedIPs =\nAllowedIPs = , ,")
        #expect(result.notes.isEmpty)
        #expect(result.config.interface.addresses.isEmpty)
        #expect(result.config.interface.dnsServers.isEmpty)
        #expect(result.config.interface.dnsSearchDomains.isEmpty)
        #expect(result.config.peers[0].allowedIPs.isEmpty)
    }

    @Test func repeatedListKeysAccumulate() throws {
        let text = """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.0.0.2/32
        Address = fd00::2/128
        DNS = 1.1.1.1
        DNS = example.org, 9.9.9.9
        [Peer]
        PublicKey = \(pub)
        AllowedIPs = 10.0.0.0/24
        AllowedIPs = 10.1.0.0/24, fd00::/64
        """
        let result = try parsed(text)
        #expect(result.notes.isEmpty)
        #expect(result.config.interface.addresses == [cidr("10.0.0.2/32"), cidr("fd00::2/128")])
        #expect(result.config.interface.dnsServers == ["1.1.1.1", "9.9.9.9"])
        #expect(result.config.interface.dnsSearchDomains == ["example.org"])
        #expect(result.config.peers[0].allowedIPs == [cidr("10.0.0.0/24"), cidr("10.1.0.0/24"), cidr("fd00::/64")])
    }

    @Test func repeatedScalarKeysLastWinsWithWarning() throws {
        let text = """
        [Interface]
        PrivateKey = \(psk)
        MTU = 1400
        ListenPort = 1
        PrivateKey = \(priv)
        MTU = 1300
        ListenPort = 2
        [Peer]
        PublicKey = \(psk)
        Endpoint = a.example:1
        PersistentKeepalive = 5
        PublicKey = \(pub)
        Endpoint = b.example:2
        PersistentKeepalive = 9
        PresharedKey = \(priv)
        PresharedKey = \(psk)
        [Peer]
        PublicKey = \(psk)
        Endpoint = c.example:3
        """
        let result = try parsed(text)
        #expect(result.config.interface.privateKey == testKey(1))
        #expect(result.config.interface.mtu == 1300)
        #expect(result.config.interface.listenPort == 2)
        #expect(result.config.peers[0].publicKey == testKey(2))
        #expect(result.config.peers[0].endpoint == Endpoint(host: "b.example", port: 2))
        #expect(result.config.peers[0].persistentKeepalive == 9)
        #expect(result.config.peers[0].presharedKey == testKey(3))
        // A key in a second peer is not a repeat.
        #expect(result.config.peers[1].endpoint == Endpoint(host: "c.example", port: 3))
        #expect(result.notes.map(\.code) == [
            .repeatedKey(key: "PrivateKey"), .repeatedKey(key: "MTU"), .repeatedKey(key: "ListenPort"),
            .repeatedKey(key: "PublicKey"), .repeatedKey(key: "Endpoint"), .repeatedKey(key: "PersistentKeepalive"),
            .repeatedKey(key: "PresharedKey"),
        ])
        #expect(result.notes.map(\.line) == [5, 6, 7, 12, 13, 14, 16])
        #expect(result.notes.allSatisfy { $0.severity == .warning })
        #expect(Set(result.notes.map(\.id)).count == result.notes.count)
    }

    @Test func secondInterfaceSectionMerges() throws {
        let text = """
        [Interface]
        PrivateKey = \(psk)
        Address = 10.0.0.2/32
        MTU = 1400
        [Peer]
        PublicKey = \(pub)
        [Interface]
        PrivateKey = \(priv)
        Address = 10.0.0.3/32
        ListenPort = 7
        """
        let result = try parsed(text)
        #expect(result.config.interface.privateKey == testKey(1))
        #expect(result.config.interface.addresses == [cidr("10.0.0.2/32"), cidr("10.0.0.3/32")])
        #expect(result.config.interface.mtu == 1400)
        #expect(result.config.interface.listenPort == 7)
        #expect(result.config.peers.count == 1)
        #expect(result.notes.map(\.code) == [.repeatedInterfaceSection, .repeatedKey(key: "PrivateKey")])
        #expect(result.notes[0].line == 7)
    }

    @Test func unknownKeysAreIgnoredWithAWarning() throws {
        let text = """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.0.0.2/32
        IncludedApplications = com.example.browser, com.example.mail
        ExcludedApplications = com.example.bank
        Jc = 4
        H1 = 1234567
        [Peer]
        PublicKey = \(pub)
        AllowedIPs = 10.0.0.0/24
        Endpoint = vpn.example.com:51820
        AdvancedSecurity = on
        """
        let result = try parsed(text)
        #expect(result.config == sampleConfig(name: "t"))
        #expect(result.notes.map(\.code) == [
            .ignoredKey(key: "IncludedApplications"), .ignoredKey(key: "ExcludedApplications"),
            .ignoredKey(key: "Jc"), .ignoredKey(key: "H1"), .ignoredKey(key: "AdvancedSecurity"),
        ])
        #expect(result.notes.map(\.line) == [4, 5, 6, 7, 12])
        #expect(result.notes[0].message.hasPrefix("Ignored: IncludedApplications on line 4"))
        #expect(result.notes.allSatisfy { $0.severity == .warning })

        let check = TunnelConfig.importCheck(wgQuick: text, name: "phone")
        #expect(check.canSave)
        #expect(check.errors.isEmpty)
        #expect(check.warnings.count == 5)
    }

    @Test func hostBitsAreKeptAsWritten() throws {
        let config = try TunnelConfig(wgQuick: peer("AllowedIPs = 10.0.0.9/24").replacingOccurrences(of: "[Peer]", with: "Address = 10.0.0.2/24\n[Peer]"), name: "c")
        #expect(config.interface.addresses[0].description == "10.0.0.2/24")
        #expect(config.peers[0].allowedIPs[0].description == "10.0.0.9/24")
    }

    @Test(arguments: ["off", "OFF", "0"])
    func keepaliveOffMeansNil(_ value: String) throws {
        #expect(try TunnelConfig(wgQuick: peer("PersistentKeepalive = \(value)"), name: "c").peers[0].persistentKeepalive == nil)
    }

    @Test func zeroMeansAutomatic() throws {
        let config = try TunnelConfig(wgQuick: interface("ListenPort = 0\nMTU = 0"), name: "c")
        #expect(config.interface.listenPort == nil)
        #expect(config.interface.mtu == nil)
        // wg-quick treats an empty MTU as unset.
        let empty = try parsed(interface("MTU ="))
        #expect(empty.config.interface.mtu == nil)
        #expect(empty.notes.isEmpty)
    }

    @Test func endpointForms() throws {
        func endpoint(_ text: String) throws -> Endpoint? {
            try TunnelConfig(wgQuick: peer("Endpoint = \(text)"), name: "c").peers[0].endpoint
        }
        #expect(try endpoint("[2001:db8::1]:51820") == Endpoint(host: "2001:db8::1", port: 51820))
        #expect(try endpoint("2001:db8::1:51820") == Endpoint(host: "2001:db8::1", port: 51820))
        #expect(try endpoint("192.0.2.1:1") == Endpoint(host: "192.0.2.1", port: 1))
        #expect(try endpoint("1.2.3.4:0") == Endpoint(host: "1.2.3.4", port: 0))
        #expect(try endpoint("[fe80::1%en0]:51820") == Endpoint(host: "fe80::1%en0", port: 51820))
    }

    @Test func addressZoneIsDroppedWithANote() throws {
        let result = try parsed(interface("Address = 10.0.0.2/32, fe80::1%en0/64\nAddress = fe80::2%utun4"))
        #expect(result.config.interface.addresses == [cidr("10.0.0.2/32"), cidr("fe80::1/64"), cidr("fe80::2/128")])
        #expect(result.notes.map(\.code) == [
            .addressZoneDropped(address: "fe80::1%en0/64"), .addressZoneDropped(address: "fe80::2%utun4"),
        ])
        #expect(result.notes.map(\.line) == [3, 4])
        let twice = try parsed(interface("Address = fe80::1%en0/64 fe80::1%en1/64"))
        #expect(Set(twice.notes.map(\.id)).count == 2)
        #expect(parseError(interface("Address = 10.0.0.2%en0/32"))?.code == .invalidAddress(value: "10.0.0.2%en0/32"))
        #expect(parseError(interface("Address = fe80::1%/64")) != nil)
        #expect(parseError(interface("Address = fe80::1%en0/129")) != nil)
    }

    @Test func zoneInAllowedIPsIsRejectedSpecifically() {
        let error = parseError(peer("AllowedIPs = fe80::/64, fe80::1%en0/128"))
        #expect(error?.line == 5)
        #expect(error?.code == .zoneInAllowedIP(value: "fe80::1%en0/128"))
        #expect(error?.message.contains("zone") == true)
    }

    // The extension cannot hand a scoped server to the system resolver, so it is refused here
    // rather than dropped at connect time, which could leave the tunnel with no DNS at all.
    @Test func scopedDNSServerIsRejected() throws {
        let error = parseError(interface("DNS = 10.0.0.1, fe80::53%en0"))
        #expect(error?.code == .invalidDNS(value: "fe80::53%en0"))
        #expect(error?.message.contains("zone") == true)
        #expect(parseError(interface("DNS = foo%bar"))?.message.contains("zone") == false)
        #expect(try TunnelConfig(wgQuick: interface("DNS = fe80::53, 10.0.0.1"), name: "c").interface.dnsServers == ["fe80::53", "10.0.0.1"])
    }

    // Only the separators wg-quick splits on; anything else around an address is part of it.
    @Test func nonASCIISpaceIsNotTrimmed() {
        #expect(parseError(interface("DNS = \u{00A0}1.1.1.1"))?.code == .invalidDNS(value: "\u{00A0}1.1.1.1"))
        #expect(parseError(peer("Endpoint = [ ::1 ]:51820"))?.code == .invalidEndpoint(value: "[ ::1 ]:51820"))
    }

    @Test func multiplePeersKeepOrder() throws {
        let text = "[Interface]\nPrivateKey = \(priv)\n[Peer]\nPublicKey = \(pub)\n[Peer]\nPublicKey = \(psk)"
        #expect(try TunnelConfig(wgQuick: text, name: "c").peers.map(\.publicKey) == [testKey(2), testKey(3)])
    }

    @Test func peerBeforeInterfaceIsAccepted() throws {
        let text = "[Peer]\nPublicKey = \(pub)\n[Interface]\nPrivateKey = \(priv)"
        #expect(try TunnelConfig(wgQuick: text, name: "c").peers.count == 1)
    }
}

@Suite struct ImportNotesTests {
    let priv = testKey(1).base64
    let pub = testKey(2).base64

    private func interface(_ extra: String) -> String {
        "[Interface]\nPrivateKey = \(priv)\nAddress = 10.0.0.2/32\n\(extra)\n[Peer]\nPublicKey = \(pub)\nAllowedIPs = 10.0.0.0/24\nEndpoint = vpn.example.com:51820"
    }

    @Test func tableOffIsWarnedAbout() throws {
        let result = try parsed(interface("Table = off"))
        #expect(result.config == sampleConfig(name: "t"))
        #expect(result.notes.count == 1)
        #expect(result.notes[0].code == .tableOff)
        #expect(result.notes[0].severity == .warning)
        #expect(result.notes[0].line == 4)
        #expect(!result.notes[0].isInformational)
        #expect(result.notes[0].message == "This configuration sets Table = off, which Oxtun does not support: routes for AllowedIPs will be installed.")
        #expect(try parsed(interface("table = OFF")).notes.map(\.code) == [.tableOff])
    }

    @Test func customTableIsWarnedAbout() throws {
        #expect(try parsed(interface("Table = 51820")).notes.map(\.code) == [.customTable(value: "51820")])
        // The last Table line decides.
        #expect(try parsed(interface("Table = off\nTable = auto")).notes.isEmpty)
        #expect(try parsed(interface("Table = auto\nTable = 7")).notes.map(\.code) == [.customTable(value: "7")])
    }

    @Test(arguments: ["auto", "AUTO", "main", ""])
    func defaultTableIsSilent(_ value: String) throws {
        #expect(try parsed(interface("Table = \(value)")).notes.isEmpty)
    }

    @Test func hooksAreNamedOnceAndNeverQuoted() throws {
        let text = interface("""
        PostUp = iptables -I OUTPUT ! -o %i -m mark ! --mark 51820 -j REJECT; curl -u admin:hunter2 https://example.com/up
        postup = echo second
        PreDown = /bin/true
        """)
        let result = try parsed(text)
        #expect(result.config == sampleConfig(name: "t"))
        #expect(result.notes.count == 1)
        #expect(result.notes[0].code == .hooksNotRun(hooks: ["PostUp", "PreDown"]))
        #expect(result.notes[0].message.contains("PostUp, PreDown"))
        #expect(!result.notes[0].message.contains("hunter2"))
        #expect(!result.notes[0].message.contains("iptables"))
        #expect(!result.notes[0].isInformational)

        let all = try parsed(interface("PostDown = a\nPreDown = b\nPostUp = c\nPreUp = d"))
        #expect(all.notes.map(\.code) == [.hooksNotRun(hooks: ["PreUp", "PostUp", "PreDown", "PostDown"])])
    }

    @Test func fwMarkAndSaveConfigAreInformational() throws {
        let result = try parsed(interface("FwMark = 0xca6c\nSaveConfig = true"))
        #expect(result.notes.map(\.code) == [.fwMarkIgnored, .saveConfigIgnored])
        #expect(result.notes.allSatisfy { $0.isInformational })
        #expect(result.notes.allSatisfy { $0.severity == .warning })
        #expect(result.notes.map(\.line) == [4, 5])
    }

    @Test func tableAndHooksComeFirst() throws {
        let result = try parsed(interface("Bogus = 1\nFwMark = 1\nPostUp = x\nTable = off"))
        #expect(result.notes.map(\.code) == [.tableOff, .hooksNotRun(hooks: ["PostUp"]), .ignoredKey(key: "Bogus"), .fwMarkIgnored])
        #expect(Set(result.notes.map(\.id)).count == 4)
    }

    @Test func importCheckCarriesNotesAndValidation() {
        let check = TunnelConfig.importCheck(wgQuick: interface("Table = off\nPostUp = x\nAddress = fd00::2/128\nMTU = 1000"), name: "office")
        #expect(check.config != nil)
        #expect(!check.canSave)
        #expect(check.errors.map(\.code) == [.mtuBelowIPv6Minimum(mtu: 1000)])
        #expect(check.warnings.map(\.code) == [.tableOff, .hooksNotRun(hooks: ["PostUp"])])
        // Errors are listed first.
        #expect(check.issues.first?.severity == .error)
    }
}

@Suite struct WgQuickErrorTests {
    let priv = testKey(1).base64
    let pub = testKey(2).base64

    private func interface(_ extra: String) -> String { "[Interface]\nPrivateKey = \(priv)\n\(extra)" }
    private func peer(_ extra: String) -> String { "[Interface]\nPrivateKey = \(priv)\n[Peer]\nPublicKey = \(pub)\n\(extra)" }

    @Test func emptyInput() {
        for text in ["", "\n\n", "# only a comment\n", "\u{FEFF}"] {
            let error = parseError(text)
            #expect(error?.line == nil)
            #expect(error?.code == .missingInterfaceSection)
            #expect(error?.message.contains("[Interface]") == true)
        }
    }

    @Test func missingPrivateKeyPointsAtSection() {
        let error = parseError("# c\n[Interface]\nAddress = 10.0.0.2/32\n")
        #expect(error?.line == 2)
        #expect(error?.code == .missingPrivateKey)
    }

    @Test func missingPublicKeyPointsAtPeer() {
        let error = parseError(interface("\n[Peer]\nAllowedIPs = 10.0.0.0/24\n[Peer]\nPublicKey = \(pub)"))
        #expect(error?.line == 4)
        #expect(error?.code == .missingPublicKey)
    }

    @Test func onlyPeersIsAnError() {
        #expect(parseError("[Peer]\nPublicKey = \(pub)")?.line == nil)
    }

    @Test func keysInTheWrongSection() {
        #expect(parseError(interface("AllowedIPs = 10.0.0.0/24"))?.code == .keyInWrongSection(key: "AllowedIPs", expected: .peer))
        #expect(parseError(peer("address = 10.0.0.2/32"))?.code == .keyInWrongSection(key: "Address", expected: .interface))
        #expect(parseError(peer("PostUp = true"))?.code == .keyInWrongSection(key: "PostUp", expected: .interface))
        #expect(parseError(peer("PostUp = true"))?.message.contains("[Interface]") == true)
    }

    @Test func structuralErrors() {
        #expect(parseError("PrivateKey = \(priv)")?.code == .keyOutsideSection(key: "PrivateKey"))
        #expect(parseError("Whatever = 1")?.code == .keyOutsideSection(key: "Whatever"))
        #expect(parseError("[Interface\nPrivateKey = \(priv)")?.code == .unterminatedSectionHeader)
        #expect(parseError("[Interfaces]\nPrivateKey = \(priv)")?.code == .unknownSection(name: "Interfaces"))
        #expect(parseError("[]\n")?.line == 1)
        #expect(parseError("[")?.code == .unterminatedSectionHeader)
        #expect(parseError(interface("just some words"))?.code == .notKeyValue)
        #expect(parseError(interface("just some words"))?.line == 3)
        #expect(parseError(interface("= value"))?.code == .missingKeyName)
    }

    @Test func missingScalarValues() {
        #expect(parseError("[Interface]\nPrivateKey =")?.code == .missingValue(key: "PrivateKey"))
        #expect(parseError(interface("ListenPort ="))?.code == .missingValue(key: "ListenPort"))
        #expect(parseError(peer("Endpoint ="))?.code == .missingValue(key: "Endpoint"))
        #expect(parseError(peer("PersistentKeepalive ="))?.code == .missingValue(key: "PersistentKeepalive"))
        #expect(parseError(peer("PresharedKey ="))?.code == .missingValue(key: "PresharedKey"))
    }

    @Test(arguments: [
        "abc", "not base64 at all!", "AAAA",
        // 31 and 33 bytes.
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        // Right length, missing padding.
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        // Hex, as some tools print keys.
        "0101010101010101010101010101010101010101010101010101010101010101",
    ])
    func invalidKeys(_ value: String) {
        let privateError = parseError("[Interface]\nPrivateKey = \(value)")
        #expect(privateError?.line == 2)
        #expect(privateError?.code == .invalidKey(key: "PrivateKey"))
        #expect(parseError(interface("[Peer]\nPublicKey = \(value)"))?.code == .invalidKey(key: "PublicKey"))
        #expect(parseError(peer("PresharedKey = \(value)"))?.code == .invalidKey(key: "PresharedKey"))
    }

    // Foundation decodes these to 32 bytes, but they are not what wg would print for those
    // bytes; accepting them would silently store a different key string than the user's.
    @Test func nonCanonicalKeysAreRejected() {
        let stray = String(repeating: "A", count: 42) + "B="
        #expect(WGKey(base64: stray) != nil)
        for text in ["[Interface]\nPrivateKey = \(stray)", interface("[Peer]\nPublicKey = \(stray)"), peer("PresharedKey = \(stray)")] {
            let error = parseError(text)
            #expect(error != nil)
            if case .nonCanonicalKey = error?.code {} else { Issue.record("expected nonCanonicalKey, got \(String(describing: error?.code))") }
            #expect(error?.message.contains(stray) == false)
        }
    }

    @Test func urlSafeKeysAreRejectedWithAClearMessage() throws {
        let standard = try #require(WGKey(rawValue: Data(repeating: 0xFB, count: 32))).base64
        let urlSafe = standard.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        #expect(urlSafe != standard)
        let error = parseError("[Interface]\nPrivateKey = \(urlSafe)")
        #expect(error?.line == 2)
        #expect(error?.code == .urlSafeKey(key: "PrivateKey"))
        #expect(error?.message.contains("URL-safe") == true)
        #expect(parseError(peer("PresharedKey = \(urlSafe)"))?.code == .urlSafeKey(key: "PresharedKey"))
    }

    @Test(arguments: ["10.0.0.300/24", "10.0.0.2/33", "fd00::/129", "example.com", "10.0.0.2/", "010.0.0.2/24"])
    func invalidCIDRs(_ value: String) {
        let address = parseError(interface("Address = \(value)"))
        #expect(address?.line == 3)
        #expect(address?.code == .invalidAddress(value: value))
        #expect(address?.message.contains(value) == true)
        let allowed = parseError(peer("AllowedIPs = 10.0.0.0/24, \(value)"))
        #expect(allowed?.line == 5)
        #expect(allowed?.code == .invalidAllowedIP(value: value))
    }

    @Test(arguments: ["65536", "-1", "abc", "+51820", "51820.0", "0x1F", "99999999999999999999"])
    func invalidListenPort(_ value: String) {
        let error = parseError(interface("ListenPort = \(value)"))
        #expect(error?.line == 3)
        #expect(error?.message.contains("ListenPort") == true)
        if case .invalidNumber(key: "ListenPort", value: _, minimum: 0, maximum: 65535) = error?.code {} else {
            Issue.record("unexpected code \(String(describing: error?.code))")
        }
    }

    // The engine's packet buffers fix the usable range at 68...4064.
    @Test(arguments: ["65536", "auto", "-5", "1", "67", "4065", "9000", "65535"])
    func invalidMTU(_ value: String) {
        let error = parseError(interface("MTU = \(value)"))
        #expect(error?.line == 3)
        #expect(error?.code == .invalidNumber(key: "MTU", value: value, minimum: 68, maximum: 4064))
        #expect(error?.message.contains("from 68 to 4064") == true)
    }

    @Test func mtuBoundsAreAccepted() throws {
        #expect(try TunnelConfig(wgQuick: interface("MTU = 68"), name: "c").interface.mtu == 68)
        #expect(try TunnelConfig(wgQuick: interface("MTU = 4064"), name: "c").interface.mtu == 4064)
    }

    @Test(arguments: ["65536", "on", "-1", "25s"])
    func invalidKeepalive(_ value: String) {
        #expect(parseError(peer("PersistentKeepalive = \(value)"))?.line == 5)
    }

    @Test(arguments: [
        "vpn.example.com", "vpn.example.com:99999", ":51820", "010.1.1.1:51820", "1.2.3:51820", "999.1.1.1:51820",
        "-vpn.example.com:51820", "vpn example.com:51820", "[vpn.example.com]:51820",
    ])
    func invalidEndpoint(_ value: String) {
        let error = parseError(peer("Endpoint = \(value)"))
        #expect(error?.line == 5)
        #expect(error?.code == .invalidEndpoint(value: value))
    }

    @Test(arguments: ["10.0.0.1/24", "1.2.3", "10.0.0.300", "-x.example", "a..b", "fd00::zz", "ex$ample.com"])
    func invalidDNS(_ value: String) {
        let error = parseError(interface("DNS = \(value)"))
        #expect(error?.line == 3)
        #expect(error?.code == .invalidDNS(value: value))
    }

    @Test func errorDescriptionIncludesLine() {
        #expect(WgQuickError(line: 12, message: "Broken.").errorDescription == "Line 12: Broken.")
        #expect(WgQuickError(line: nil, message: "Broken.").errorDescription == "Broken.")
        #expect(WgQuickError(line: 3, message: "Broken.").localizedDescription == "Line 3: Broken.")
        #expect(WgQuickError(message: "x") == WgQuickError(line: nil, message: "x"))
        #expect(WgQuickError(message: "x").code == .other)
    }
}

/// Nothing a caller can show for a broken import may contain key material.
@Suite struct ImportSecrecyTests {
    let priv = testKey(1).base64
    let pub = testKey(2).base64

    private func interface(_ extra: String) -> String { "[Interface]\nPrivateKey = \(priv)\n\(extra)" }
    private func peer(_ extra: String) -> String { "[Interface]\nPrivateKey = \(priv)\n[Peer]\nPublicKey = \(pub)\n\(extra)" }

    private func expectNoLeak(_ text: String, of secret: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let shown = everythingShown(TunnelConfig.importCheck(wgQuick: text, name: "t"))
        #expect(!shown.isEmpty, sourceLocation: sourceLocation)
        // Any 12 consecutive characters of the secret count as a leak.
        let characters = Array(secret)
        guard characters.count >= 12 else { return }
        for start in 0...(characters.count - 12) {
            let window = String(characters[start..<(start + 12)])
            #expect(!shown.contains(window), "leaked \(window)", sourceLocation: sourceLocation)
        }
    }

    @Test func misplacedKeysNeverReachAMessage() {
        let body = String(priv.dropLast())
        let texts = [
            priv,
            "\(priv)\n\(pub)\n",
            "[Interface]\n\(priv)",
            "[\(priv)]",
            interface("\(priv) = 1"),
            interface("\(body) = 1"),
            interface("Address = \(priv)"),
            interface("Address = fe80::1%\(body)/64"),
            interface("ListenPort = \(priv)"),
            interface("MTU = \(priv)"),
            interface("DNS = \(priv)"),
            interface("Table = \(priv)"),
            interface("PrivateKey2 = \(priv)"),
            interface("PostUp = wg set %i private-key \(priv)"),
            peer("Endpoint = \(priv)"),
            peer("Endpoint = \(body):51820x"),
            peer("AllowedIPs = 10.0.0.0/24, \(priv)"),
            peer("AllowedIPs = fe80::1%\(body)"),
            peer("PersistentKeepalive = \(priv)"),
            peer("Bogus\(body) = 1"),
            peer("PresharedKey = \(priv) trailing"),
            "\(priv) = \(priv)",
        ]
        for text in texts {
            expectNoLeak(text, of: body)
        }
    }

    @Test func urlSafeAndHexKeysNeverReachAMessage() throws {
        let key = try #require(WGKey(rawValue: Data((0..<32).map { UInt8(truncatingIfNeeded: 251 &- $0 &* 3) })))
        let urlSafe = key.base64.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        #expect(urlSafe.contains("-") || urlSafe.contains("_"))
        let hex = key.rawValue.map { String(format: "%02x", $0) }.joined()
        for secret in [urlSafe, String(urlSafe.dropLast()), hex] {
            for text in [
                peer("Endpoint = \(secret)"), peer("Endpoint = \(secret):51820"), interface("Address = \(secret)"),
                interface("DNS = \(secret)!"), "[Interface]\nPrivateKey = \(secret)", interface("Table = \(secret)"),
                "[\(secret)]", interface("ListenPort = \(secret)"), secret,
            ] {
                expectNoLeak(text, of: secret)
            }
        }
    }

    // Half a key (a 44-character key wrapped by a mail client) is still most of the secret.
    @Test func halfKeysNeverReachAMessage() {
        let head = String(priv.prefix(22))
        let tail = String(priv.dropFirst(22))
        for half in [head, tail] {
            for text in [
                peer("Endpoint = \(half)"), peer("Endpoint = \(half):1x"), interface("Address = \(half)"),
                interface("ListenPort = \(half)"), "[Interface]\nPrivateKey = \(head)\n\(tail)",
                "[Interface]\nPrivateKey =\n\(half)", interface("\(half)"), "[\(half)]", interface("Table = \(half)"),
                peer("AllowedIPs = \(half)"), interface("DNS = \(half)$"),
            ] {
                expectNoLeak(text, of: half)
            }
        }
    }

    @Test func keyLinesNeverQuoteTheirValue() {
        for value in ["hunter2", "short", "x y z", "éé"] {
            for text in ["[Interface]\nPrivateKey = \(value)secretish", interface("[Peer]\nPublicKey = \(value)secretish"),
                         peer("PresharedKey = \(value)secretish")] {
                let shown = everythingShown(TunnelConfig.importCheck(wgQuick: text, name: "t"))
                #expect(!shown.contains("secretish"))
            }
        }
    }

    // `oxtun check` prints these messages to a terminal; the control-character check runs
    // first, and quoting strips them again in case a path ever skips it.
    @Test func quotedValuesCarryNoControlCharacters() {
        let texts = [
            peer("Endpoint = \u{1B}[31mred\u{1B}[0m:1"), interface("Address = 10.0.0.2\u{7}/32"),
            interface("Bo\u{1B}[2Jgus = 1"), "[Pe\u{1B}er]", "\u{1B}]0;title\u{7} = 1", interface("Table = \u{202E}ffo"),
            interface("DNS = a\u{0}b"),
        ]
        for text in texts {
            let shown = everythingShown(TunnelConfig.importCheck(wgQuick: text, name: "t"))
            #expect(!shown.isEmpty)
            for scalar in shown.unicodeScalars where scalar != "\n" {
                #expect(scalar.properties.generalCategory != .control)
                #expect(scalar.properties.generalCategory != .format)
            }
        }
    }

    @Test func ordinaryValuesAreStillQuoted() {
        #expect(parseError(peer("Endpoint = vpn.example.com"))?.message.contains("'vpn.example.com'") == true)
        #expect(parseError(interface("Address = 10.0.0.300/24"))?.message.contains("'10.0.0.300/24'") == true)
        #expect(parseError(interface("ListenPort = 70000"))?.message.contains("'70000'") == true)
        #expect(parseError(interface("Address = 2001:0db8:85a3:0000:0000:8a2e:0370:733g/64"))?.message
            .contains("2001:0db8:85a3:0000:0000:8a2e:0370:733g/64") == true)
    }
}

@Suite struct WgQuickSerializerTests {
    @Test func serializesInConventionalOrder() {
        let config = TunnelConfig(
            name: "x",
            interface: InterfaceConfig(privateKey: testKey(1), addresses: [cidr("10.0.0.2/24"), cidr("fd00::2/64")],
                                       listenPort: 51821, mtu: 1380, dnsServers: ["10.0.0.1"],
                                       dnsSearchDomains: ["corp.example.com"]),
            peers: [PeerConfig(publicKey: testKey(2), presharedKey: testKey(3),
                               endpoint: Endpoint(host: "2001:db8::1", port: 51820),
                               allowedIPs: [cidr("0.0.0.0/0"), cidr("::/0")], persistentKeepalive: 25)])
        #expect(config.wgQuickText == """
        [Interface]
        PrivateKey = \(testKey(1).base64)
        Address = 10.0.0.2/24, fd00::2/64
        ListenPort = 51821
        MTU = 1380
        DNS = 10.0.0.1, corp.example.com

        [Peer]
        PublicKey = \(testKey(2).base64)
        PresharedKey = \(testKey(3).base64)
        AllowedIPs = 0.0.0.0/0, ::/0
        Endpoint = [2001:db8::1]:51820
        PersistentKeepalive = 25

        """)
    }

    @Test func roundTrips() throws {
        let configs = [
            TunnelConfig(name: "bare", interface: InterfaceConfig(privateKey: testKey(1))),
            sampleConfig(),
            TunnelConfig(
                name: "full",
                interface: InterfaceConfig(privateKey: testKey(1), addresses: [cidr("10.0.0.2/24"), cidr("fd00::2/64")],
                                           listenPort: 1, mtu: 4064, dnsServers: ["10.0.0.1", "fd00::1"],
                                           dnsSearchDomains: ["corp.example.com", "lan"]),
                peers: [
                    PeerConfig(publicKey: testKey(2), presharedKey: testKey(3),
                               endpoint: Endpoint(host: "2001:db8::1", port: 51820),
                               allowedIPs: [cidr("0.0.0.0/0"), cidr("::/0")], persistentKeepalive: 25),
                    PeerConfig(publicKey: testKey(4)),
                    PeerConfig(publicKey: testKey(5), endpoint: Endpoint(host: "192.0.2.9", port: 65535),
                               allowedIPs: [cidr("10.9.8.7/16")], persistentKeepalive: 65535),
                    PeerConfig(publicKey: testKey(6), endpoint: Endpoint(host: "fe80::1%en0", port: 0)),
                ]),
        ]
        for config in configs {
            let reparsed = try TunnelConfig.parse(wgQuick: config.wgQuickText, name: config.name)
            #expect(reparsed.config == config)
            #expect(reparsed.notes.isEmpty)
            #expect(reparsed.config.wgQuickText == config.wgQuickText)
        }
    }

    @Test func parsedTextRoundTrips() throws {
        let text = """
        [interface]
        privatekey=\(testKey(1).base64)
        address = 10.0.0.2 fe80::9%en0/64
        dns = corp.example.com, 10.0.0.1
        PostUp = something
        [peer]
        publickey=\(testKey(2).base64)
        allowedips = 10.0.0.77/24
        endpoint = VPN.Example.com:51820
        """
        let config = try TunnelConfig(wgQuick: text, name: "n")
        #expect(try TunnelConfig(wgQuick: config.wgQuickText, name: "n") == config)
        #expect(config.peers[0].endpoint?.host == "VPN.Example.com")
    }
}

@Suite struct TunnelNameTests {
    @Test(arguments: ["office", "Home VPN", "wg0", "Büro (Berlin)", "café ☕", "a", "tunnel-2.backup", "名前", "a&b", "100%",
                     // ZWJ emoji sequence and Persian with ZWNJ.
                     "Home \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}"])
    func validNames(_ name: String) {
        #expect(TunnelConfig.isValidName(name))
        #expect(TunnelConfig.nameProblem(name) == nil)
        #expect(TunnelConfig.sanitizedName(name) == name)
    }

    @Test func rejections() {
        #expect(TunnelConfig.nameProblem("") == .empty)
        #expect(TunnelConfig.nameProblem(" office") == .surroundingWhitespace)
        #expect(TunnelConfig.nameProblem("office ") == .surroundingWhitespace)
        #expect(TunnelConfig.nameProblem("office\u{A0}") == .surroundingWhitespace)
        #expect(TunnelConfig.nameProblem("-rf") == .forbiddenFirstCharacter)
        #expect(TunnelConfig.nameProblem("--help") == .forbiddenFirstCharacter)
        #expect(TunnelConfig.nameProblem(".hidden") == .forbiddenFirstCharacter)
        #expect(TunnelConfig.nameProblem("..") == .forbiddenFirstCharacter)
        #expect(TunnelConfig.nameProblem(String(repeating: "a", count: 65)) == .tooLong)
        #expect(TunnelConfig.nameProblem(String(repeating: "a", count: 64)) == nil)
        #expect(TunnelConfig.maximumNameLength == 64)
    }

    @Test(arguments: [
        "a/b", "a\\b", "a:b", "a$b", "a`b", "a\"b", "a'b", "$(reboot)", "`id`", "../../etc/passwd",
        "a\nb", "a\tb", "a\u{0}b", "a\u{1B}[31mb", "a\u{7F}b", "a\u{85}b", "a\u{202E}b", "a\u{2066}b", "a\u{200B}b", "a\u{200E}b", "a\u{200F}b", "a\u{202A}b", "a\u{2069}b", "a\u{2060}b", "a\u{AD}b",
        "a\u{2028}b", "a\u{FEFF}b",
    ])
    func forbiddenCharacters(_ name: String) {
        #expect(!TunnelConfig.isValidName(name))
        if case .forbiddenCharacter = TunnelConfig.nameProblem(name) {} else {
            Issue.record("expected forbiddenCharacter for \(name.debugDescription)")
        }
        #expect(TunnelConfig.isValidName(TunnelConfig.sanitizedName(name)))
    }

    @Test func sanitizer() {
        #expect(TunnelConfig.sanitizedName("  my/tunnel: $HOME `x` \"q\" 'r'  ") == "mytunnel HOME x q r")
        #expect(TunnelConfig.sanitizedName("--force") == "force")
        #expect(TunnelConfig.sanitizedName("../../etc/passwd") == "etcpasswd")
        #expect(TunnelConfig.sanitizedName("") == "Tunnel")
        #expect(TunnelConfig.sanitizedName("///") == "Tunnel")
        #expect(TunnelConfig.sanitizedName(" - . ") == "Tunnel")
        #expect(TunnelConfig.sanitizedName(String(repeating: "x", count: 200)).count == 64)
        #expect(TunnelConfig.sanitizedName(String(repeating: "x", count: 63) + " yy") == String(repeating: "x", count: 63))
        #expect(TunnelConfig.sanitizedName("a\u{202E}b\u{1B}c") == "abc")
    }
}

@Suite struct ImportCheckTests {
    let good = sampleConfig().wgQuickText

    @Test func goodConfigCanBeSaved() {
        let check = TunnelConfig.importCheck(wgQuick: good, name: "office")
        #expect(check.canSave)
        #expect(check.issues.isEmpty)
        #expect(check.config == sampleConfig(name: "office"))
    }

    @Test func parseErrorBlocksSave() {
        let check = TunnelConfig.importCheck(wgQuick: "[Interface]\nMTU = x", name: "office")
        #expect(!check.canSave)
        #expect(check.config == nil)
        #expect(check.issues.count == 1)
        #expect(check.issues[0].severity == .error)
        #expect(check.issues[0].line == 2)
        #expect(check.issues[0].code == .syntax(.invalidNumber(key: "MTU", value: "x", minimum: 68, maximum: 4064)))
        #expect(check.issues[0].message == "MTU 'x' is not valid; expected a number from 68 to 4064.")
    }

    // Both of these used to be saveable because nothing validated at save.
    @Test func validationErrorsBlockSave() {
        let tinyMTU = TunnelConfig.importCheck(wgQuick: good.replacingOccurrences(of: "[Peer]", with: "MTU = 1\n[Peer]")
            .replacingOccurrences(of: "\n\nMTU", with: "\nMTU"), name: "office")
        #expect(!tinyMTU.canSave)
        #expect(tinyMTU.errors.map(\.code) == [.syntax(.invalidNumber(key: "MTU", value: "1", minimum: 68, maximum: 4064))])

        let noPeers = TunnelConfig.importCheck(wgQuick: "[Interface]\nPrivateKey = \(testKey(1).base64)\nAddress = 10.0.0.2/32", name: "office")
        #expect(noPeers.config != nil)
        #expect(!noPeers.canSave)
        #expect(noPeers.errors.map(\.code) == [.noPeers])
    }

    @Test func warningsDoNotBlockSave() {
        let check = TunnelConfig.importCheck(wgQuick: good, name: "office", localNetworks: [cidr("10.0.0.0/24")])
        #expect(check.canSave)
        #expect(check.warnings.map(\.code) == [.routeOverlapsLocalNetwork(route: cidr("10.0.0.0/24"), local: cidr("10.0.0.0/24"))])
    }

    @Test func badNameBlocksSave() {
        let check = TunnelConfig.importCheck(wgQuick: good, name: "$(reboot)")
        #expect(check.config != nil)
        #expect(!check.canSave)
        #expect(check.errors.map(\.code) == [.invalidName(.forbiddenCharacter(codePoint: 0x24))])
        #expect(TunnelConfig.importCheck(wgQuick: good, name: "").errors.map(\.code) == [.invalidName(.empty)])
        // validate() alone does not judge names: existing tunnels keep working.
        #expect(sampleConfig(name: "$(reboot)").validate().isEmpty)
        let escape = TunnelConfig.importCheck(wgQuick: good, name: "a\u{1B}[31m")
        #expect(escape.errors.first?.message.unicodeScalars.contains("\u{1B}") == false)
    }

    @Test func nameAndSyntaxErrorsAreBothReported() {
        let check = TunnelConfig.importCheck(wgQuick: "nonsense", name: "")
        #expect(check.errors.count == 2)
        #expect(Set(check.issues.map(\.id)).count == 2)
    }
}

// What an editor that rebuilds the text from fields reads; it must agree with the parser.
@Suite struct WgQuickSyntaxTests {
    @Test func linesAreReadAsTheParserReadsThem() {
        let text = "\u{FEFF}[Peer] # office\r\n  # note\u{2028}AllowedIPs = 0.0.0.0/0\rPrivate\u{212A}ey = x\nPublicKey = abc= # c\n= v\n[Peer\nbare\n"
        let lines = WgQuickSyntax.lines(of: text)
        #expect(lines.map(\.kind) == [
            .section(name: "Peer"),
            // A Unicode line separator does not end a comment.
            .blank,
            .setting(name: "Private\u{212A}ey", value: "x"),
            .setting(name: "PublicKey", value: "abc="),
            .setting(name: "", value: "v"),
            .malformed,
            .malformed,
            .blank,
        ])
        #expect(lines[1].text == "  # note\u{2028}AllowedIPs = 0.0.0.0/0")
        #expect(lines.map(\.key) == ["peer", nil, "private\u{212A}ey", "publickey", "", nil, nil, nil])
        #expect(WgQuickSyntax.listItems("10.0.0.1/32,fd00::1  10.0.0.2\t, ") == ["10.0.0.1/32", "fd00::1", "10.0.0.2"])
    }

    // The same text through the parser: the separator hid the route in the comment.
    @Test func parserAgrees() throws {
        let config = try TunnelConfig(wgQuick: """
            [Interface]
            PrivateKey = \(testKey(1).base64)
            [Peer] # office
            PublicKey = \(testKey(2).base64)
            # note\u{2028}AllowedIPs = 0.0.0.0/0
            """, name: "t")
        #expect(config.peers.count == 1)
        #expect(config.peers[0].allowedIPs.isEmpty)
    }
}
