import Foundation
import OxtunKit
import Testing
@testable import OxtunTunnelCore

@Suite struct ResolverTests {
    /// Parses a numeric address the way a DNS answer arrives: as a sockaddr.
    private func isUsable(_ text: String) -> Bool {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(text, nil, &hints, &result) == 0, let result else {
            Issue.record("not an address: \(text)")
            return false
        }
        defer { freeaddrinfo(result) }
        return EndpointResolver.isUsable(result.pointee.ai_addr)
    }

    @Test(arguments: ["203.0.113.7", "10.0.0.1", "2001:db8::1", "fd00::1"])
    func usableAnswer(_ address: String) {
        #expect(isUsable(address))
    }

    // Sinkhole and captive-portal answers, loopback, link-local, multicast,
    // and scoped or mapped forms the engine cannot use.
    @Test(arguments: [
        "0.0.0.0", "0.1.2.3", "127.0.0.1", "169.254.1.1", "224.0.0.1", "255.255.255.255",
        "::", "::1", "fe80::1", "fe80::1%lo0", "ff02::1", "::ffff:1.2.3.4", "::1.2.3.4",
    ])
    func unusableAnswer(_ address: String) {
        #expect(!isUsable(address))
    }

    @Test func literalsAreNeverLookedUp() async throws {
        let literals = try [#require(Endpoint("[fe80::1%lo0]:51820")), #require(Endpoint("192.0.2.1:1"))]
        #expect(literals.allSatisfy { $0.isIPLiteral })
        #expect(await EndpointResolver.resolve(literals, timeout: 1).isEmpty)
    }

    @Test func zonedEndpointReachesTheEngineByIndex() throws {
        func engineEndpoint(_ endpoint: String) throws -> String? {
            let tunnel = try TunnelConfig(wgQuick: Sample.config(endpoint: endpoint), name: "test")
            return EngineConfig(tunnel: tunnel, resolved: [:], mtu: 1420).peers[0].endpoint
        }
        #expect(try engineEndpoint("[fe80::1%lo0]:51820") == "[fe80::1%\(TestNetwork.loopbackIndex)]:51820")
        // The interface is gone: the peer has no endpoint rather than a wrong one.
        #expect(try engineEndpoint("[fe80::1%nosuch99]:51820") == nil)
    }
}
