import Foundation
import Testing
import OxtunKit

@Suite struct IPCIDRTests {
    @Test func parsesIPv4() {
        let value = cidr("10.0.0.2/24")
        #expect(value.family == .v4)
        #expect(Array(value.addressBytes) == [10, 0, 0, 2])
        #expect(value.prefixLength == 24)
        #expect(value.description == "10.0.0.2/24")
        #expect(value.addressString == "10.0.0.2")
    }

    @Test func barePrefixDefaultsToHost() {
        #expect(cidr("10.0.0.2").prefixLength == 32)
        #expect(cidr("fd00::1").prefixLength == 128)
        #expect(cidr("10.0.0.2").description == "10.0.0.2/32")
    }

    @Test func parsesIPv6() {
        let value = cidr("fd00::1/64")
        #expect(value.family == .v6)
        #expect(value.addressBytes.count == 16)
        #expect(value.prefixLength == 64)
        #expect(value.description == "fd00::1/64")
    }

    // Padding would be carried into a DNS server or endpoint host that the system then rejects.
    @Test func rejectsSurroundingWhitespace() {
        for text in ["  192.168.1.0/24 ", "\u{00A0}1.1.1.1", "1.1.1.1\u{00A0}", " ::1 ", "\t10.0.0.1"] {
            #expect(IPCIDR(text) == nil)
        }
        #expect(Endpoint("[ ::1 ]:51820") == nil)
    }

    @Test(arguments: [
        "", "/", "/24", "10.0.0", "10.0.0.0.0", "10.0.0.256", "10.0.0.-1", "10.0.0.1/33", "10.0.0.1/-1",
        "10.0.0.1/+24", "10.0.0.1/", "10.0.0.1/24/1", "10.0.0.1/2 4", "010.0.0.1", "10.0.0.01", "1.2.3.4x",
        "0x0a.0.0.1", "example.com", "fd00::1/129", "fd00::1/x", "fd00:::1", "fe80::1%en0", "12345::1",
        "1:2:3:4:5:6:7:8:9", "[::1]", "::g", "10.0.0.1 /24", "١٠.0.0.1",
    ])
    func rejectsMalformed(_ text: String) {
        #expect(IPCIDR(text) == nil)
    }

    @Test(arguments: [
        ("::", "::"),
        ("::1", "::1"),
        ("1::", "1::"),
        ("2001:0DB8:0000:0000:0000:0000:0000:0001", "2001:db8::1"),
        // A single zero group is not compressed.
        ("2001:db8:0:1:1:1:1:1", "2001:db8:0:1:1:1:1:1"),
        // The longest run wins.
        ("2001:0:0:1:0:0:0:1", "2001:0:0:1::1"),
        // On a tie the first run wins.
        ("2001:db8:0:0:1:0:0:1", "2001:db8::1:0:0:1"),
        ("fe80:0:0:0:0:0:0:0", "fe80::"),
        ("0:0:0:0:0:0:0:1", "::1"),
        ("1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8"),
        ("0:1:0:1:0:1:0:1", "0:1:0:1:0:1:0:1"),
        ("::ffff:192.0.2.1", "::ffff:c000:201"),
        ("FD00::ABCD", "fd00::abcd"),
    ])
    func formatsIPv6(_ input: String, _ expected: String) {
        let value = cidr(input)
        #expect(value.addressString == expected)
        // Whatever we print must parse back to the same address.
        #expect(IPCIDR(value.description) == value)
    }

    @Test func networkAddressClearsHostBits() {
        #expect(cidr("10.1.2.3/24").networkAddress == cidr("10.1.2.0/24"))
        #expect(cidr("10.1.2.3/20").networkAddress == cidr("10.1.0.0/20"))
        #expect(cidr("10.1.2.3/32").networkAddress == cidr("10.1.2.3/32"))
        #expect(cidr("10.1.2.3/0").networkAddress == cidr("0.0.0.0/0"))
        #expect(cidr("10.1.2.255/31").networkAddress == cidr("10.1.2.254/31"))
        #expect(cidr("fd00:1:2:3:4:5:6:7/64").networkAddress == cidr("fd00:1:2:3::/64"))
        #expect(cidr("fd00:1:2:3:4:5:6:7/128").networkAddress == cidr("fd00:1:2:3:4:5:6:7/128"))
        #expect(cidr("fd00:1:2:3:4:5:6:7/0").networkAddress == cidr("::/0"))
        #expect(cidr("ffff:ffff::/17").networkAddress == cidr("ffff:8000::/17"))
    }

    @Test func subnetMask() {
        #expect(cidr("10.0.0.0/0").subnetMaskString == "0.0.0.0")
        #expect(cidr("10.0.0.0/1").subnetMaskString == "128.0.0.0")
        #expect(cidr("10.0.0.0/8").subnetMaskString == "255.0.0.0")
        #expect(cidr("10.0.0.0/20").subnetMaskString == "255.255.240.0")
        #expect(cidr("10.0.0.0/24").subnetMaskString == "255.255.255.0")
        #expect(cidr("10.0.0.0/31").subnetMaskString == "255.255.255.254")
        #expect(cidr("10.0.0.0/32").subnetMaskString == "255.255.255.255")
        #expect(cidr("fd00::/64").subnetMaskString == "")
    }

    @Test func defaultRoute() {
        #expect(cidr("0.0.0.0/0").isDefaultRoute)
        #expect(cidr("::/0").isDefaultRoute)
        #expect(!cidr("0.0.0.0/1").isDefaultRoute)
        #expect(!cidr("0.0.0.0/32").isDefaultRoute)
        #expect(!cidr("::/128").isDefaultRoute)
        // Host bits are kept as written, so this is not the default route until normalized.
        #expect(!cidr("10.0.0.0/0").isDefaultRoute)
        #expect(cidr("10.0.0.0/0").networkAddress.isDefaultRoute)
    }

    @Test func contains() {
        #expect(cidr("10.0.0.0/8").contains(cidr("10.1.2.0/24")))
        #expect(!cidr("10.1.2.0/24").contains(cidr("10.0.0.0/8")))
        #expect(cidr("10.0.0.0/24").contains(cidr("10.0.0.0/24")))
        #expect(cidr("10.0.0.77/24").contains(cidr("10.0.0.5")))
        #expect(!cidr("10.0.0.0/24").contains(cidr("10.0.1.5")))
        #expect(cidr("0.0.0.0/0").contains(cidr("203.0.113.9")))
        #expect(!cidr("0.0.0.0/0").contains(cidr("::1")))
        #expect(!cidr("::/0").contains(cidr("10.0.0.1")))
        #expect(cidr("::/0").contains(cidr("2001:db8::/32")))
        #expect(cidr("fd00::/8").contains(cidr("fdff::1")))
        #expect(!cidr("fd00::/8").contains(cidr("fe00::1")))
        #expect(cidr("192.168.0.0/23").contains(cidr("192.168.1.0/24")))
        #expect(!cidr("192.168.0.0/23").contains(cidr("192.168.2.0/24")))
        #expect(cidr("10.0.0.4/31").contains(cidr("10.0.0.5")))
        #expect(!cidr("10.0.0.4/31").contains(cidr("10.0.0.6")))
    }

    @Test func overlaps() {
        #expect(cidr("10.0.0.0/8").overlaps(cidr("10.1.2.0/24")))
        #expect(cidr("10.1.2.0/24").overlaps(cidr("10.0.0.0/8")))
        #expect(!cidr("10.0.0.0/24").overlaps(cidr("10.0.1.0/24")))
        #expect(!cidr("10.0.0.0/8").overlaps(cidr("fd00::/8")))
        #expect(cidr("0.0.0.0/0").overlaps(cidr("192.168.1.0/24")))
        #expect(cidr("fd00::/64").overlaps(cidr("fd00::1/128")))
    }

    @Test func memberwiseInitChecksWidthAndPrefix() {
        #expect(IPCIDR(family: .v4, addressBytes: Data([1, 2, 3]), prefixLength: 8) == nil)
        #expect(IPCIDR(family: .v4, addressBytes: Data([1, 2, 3, 4]), prefixLength: 33) == nil)
        #expect(IPCIDR(family: .v6, addressBytes: Data(count: 16), prefixLength: 128) != nil)
    }

    // Callers may hand over a slice of a larger buffer, whose indices do not start at zero.
    @Test func worksOnDataSlices() throws {
        let buffer = Data([0xAA, 0xBB, 192, 168, 7, 9, 0xCC])
        let value = try #require(IPCIDR(family: .v4, addressBytes: buffer[2..<6], prefixLength: 24))
        #expect(value.description == "192.168.7.9/24")
        #expect(value.networkAddress == cidr("192.168.7.0/24"))
        #expect(value.contains(cidr("192.168.7.200")))
        #expect(value == cidr("192.168.7.9/24"))

        let wide = Data([0xFF]) + Data([0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
        let v6 = try #require(IPCIDR(family: .v6, addressBytes: wide[1...], prefixLength: 64))
        #expect(v6.description == "fd00::1/64")
        #expect(v6.networkAddress == cidr("fd00::/64"))
    }

    @Test func codableUsesCIDRStrings() throws {
        let data = try WireCodec.encode([cidr("10.0.0.0/24"), cidr("fd00::/64")])
        #expect(String(decoding: data, as: UTF8.self) == #"["10.0.0.0/24","fd00::/64"]"#)
        #expect(try WireCodec.decode([IPCIDR].self, from: data) == [cidr("10.0.0.0/24"), cidr("fd00::/64")])
        #expect(throws: DecodingError.self) {
            try WireCodec.decode([IPCIDR].self, from: Data(#"["nope"]"#.utf8))
        }
    }
}

@Suite struct EndpointTests {
    @Test func parsesHostname() {
        let endpoint = Endpoint("vpn.example.com:51820")
        #expect(endpoint == Endpoint(host: "vpn.example.com", port: 51820))
        #expect(endpoint?.isIPLiteral == false)
        #expect(endpoint?.description == "vpn.example.com:51820")
        #expect(endpoint?.zone == nil)
    }

    @Test func parsesIPv4() {
        let endpoint = Endpoint("203.0.113.7:51820")
        #expect(endpoint == Endpoint(host: "203.0.113.7", port: 51820))
        #expect(endpoint?.isIPLiteral == true)
    }

    @Test func parsesBracketedIPv6() {
        let endpoint = Endpoint("[2001:db8::1]:443")
        #expect(endpoint == Endpoint(host: "2001:db8::1", port: 443))
        #expect(endpoint?.isIPLiteral == true)
        #expect(endpoint?.description == "[2001:db8::1]:443")
        #expect(Endpoint(" [::1]:1 ") == Endpoint(host: "::1", port: 1))
    }

    // wg(8) splits at the last colon, so this form is valid there and must import.
    @Test func parsesUnbracketedIPv6LikeWg() {
        let endpoint = Endpoint("2001:db8::1:51820")
        #expect(endpoint == Endpoint(host: "2001:db8::1", port: 51820))
        #expect(endpoint?.description == "[2001:db8::1]:51820")
    }

    @Test func carriesIPv6Zone() {
        let endpoint = Endpoint("[fe80::1%en0]:51820")
        #expect(endpoint == Endpoint(host: "fe80::1%en0", port: 51820))
        #expect(endpoint?.isIPLiteral == true)
        #expect(endpoint?.zone == "en0")
        #expect(endpoint?.hostWithoutZone == "fe80::1")
        #expect(endpoint?.description == "[fe80::1%en0]:51820")
        #expect(Endpoint(endpoint?.description ?? "") == endpoint)
        #expect(Endpoint("[fe80::1%]:51820") == nil)
        #expect(Endpoint("[fe80::1%en 0]:51820") == nil)
        #expect(Endpoint("[fe80::1%en0/x]:51820") == nil)
        // A zone only means something on an IPv6 literal.
        #expect(Endpoint("10.0.0.1%en0:51820") == nil)
        #expect(Endpoint("host%en0:51820") == nil)
    }

    @Test(arguments: [
        "", ":", "host", "host:", ":51820", "host:65536", "host:+1", "host:port", "host:51 820",
        "ho st:51820", "[2001:db8::1]", "[2001:db8::1]51820", "[2001:db8::1:51820",
        "[]:51820", "[vpn.example.com]:51820", "[1.2.3.4]:51820", "host/path:51820", "user@host:51820",
        // Digits and dots must be a real IPv4 address, not a "hostname".
        "010.1.1.1:51820", "1.2.3:51820", "999.1.1.1:51820", "1.2.3.4.5:51820", "1..2:51820",
        // RFC 1123 labels.
        "-bad.example:51820", "bad-.example:51820", "a..b:51820", ".example:51820", "ex ample.com:51820",
        "caf\u{E9}.example:51820", "a$b.example:51820", "gggg::1:51820",
    ])
    func rejectsMalformed(_ text: String) {
        #expect(Endpoint(text) == nil)
    }

    @Test func hostnameRules() {
        #expect(Endpoint("my_host.example.com.:51820")?.host == "my_host.example.com.")
        #expect(Endpoint("xn--bcher-kva.example:1") != nil)
        #expect(Endpoint("3com.example:1") != nil)
        let label63 = String(repeating: "a", count: 63)
        #expect(Endpoint("\(label63).example:1") != nil)
        #expect(Endpoint("\(label63)a.example:1") == nil)
        let long = Array(repeating: label63, count: 4).joined(separator: ".")
        #expect(long.count == 255)
        #expect(Endpoint("\(long):1") == nil)
    }

    // Nothing can be sent to these, and the engine refuses them.
    @Test func unspecifiedAddressIsNotAnEndpoint() {
        for text in ["0.0.0.0:51820", "[::]:51820", ":::51820", "[::%lo0]:51820", "[0:0::0]:51820"] {
            #expect(Endpoint(text) == nil)
        }
        #expect(Endpoint("[::1]:51820") != nil)
        #expect(Endpoint("0.0.0.1:51820") != nil)
    }

    // wg accepts port 0; validate() is where it gets flagged.
    @Test func portBounds() {
        #expect(Endpoint("h:0")?.port == 0)
        #expect(Endpoint("1.2.3.4:0")?.port == 0)
        #expect(Endpoint("h:1")?.port == 1)
        #expect(Endpoint("h:65535")?.port == 65535)
    }

    @Test func descriptionRoundTrips() {
        for text in ["a.example:1", "192.0.2.1:65535", "[fd00::2]:51820", "[fe80::2%utun3]:7"] {
            #expect(Endpoint(text)?.description == text)
        }
    }
}
