import Testing
@testable import OxtunAppCore

@Suite struct AddressMaskTests {
    @Test func addressesKeepPrefixAndPort() {
        var mask = AddressMask()
        let out = mask.apply(to: "Address = 10.0.0.2/32, fd00::2/64\nEndpoint = 203.0.113.7:51820")
        #expect(out == "Address = ipv4-1/32, ipv6-1/64\nEndpoint = ipv4-2:51820")
    }

    @Test func placeholdersAreStable() {
        var mask = AddressMask()
        let out = mask.apply(to: "10.0.0.2 then 10.0.0.3 then 10.0.0.2")
        #expect(out == "ipv4-1 then ipv4-2 then ipv4-1")
        #expect(mask.apply(to: "10.0.0.3") == "ipv4-2")
    }

    @Test func unspecifiedAddressesAndNonAddressesStay() {
        var mask = AddressMask()
        let text = "AllowedIPs = 0.0.0.0/0, ::/0 at 18:32:20, version 1.2.3.4.5"
        #expect(mask.apply(to: text) == text)
    }

    @Test func addressAfterAWordIsMasked() {
        var mask = AddressMask()
        #expect(mask.apply(to: "resolved:fd00::1 via [2001:db8::2]:51820, gw:10.0.0.1") == "resolved:ipv6-1 via [ipv6-2]:51820, gw:ipv4-1")
    }

    @Test func hostNamesAreReplacedWhole() {
        var mask = AddressMask()
        mask.hosts = ["gw", "vpn.example.com"]
        mask.domains = ["example.com"]
        let out = mask.apply(to: "Endpoint = VPN.example.com:51820\nEndpoint = gw:51820\nDNS = example.com\nlogwriter and gw-backup stay")
        #expect(out == "Endpoint = host-1:51820\nEndpoint = host-2:51820\nDNS = domain-1\nlogwriter and gw-backup stay")
    }
}
