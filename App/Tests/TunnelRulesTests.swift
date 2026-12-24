import NetworkExtension
import Testing
import OxtunKit
@testable import OxtunAppCore

@Suite struct TunnelBlockingTests {
    private func preferences(block: Bool, local: Bool = true) -> TunnelPreferences {
        var preferences = TunnelPreferences()
        preferences.blockOutsideTunnel = block
        preferences.allowLocalNetwork = local
        return preferences
    }

    private func isFullTunnel(_ allowed: String) throws -> Bool {
        let key = WGKey.generatePrivate()
        let text = "[Interface]\nPrivateKey = \(key.base64)\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = \(key.publicKey.base64)\nAllowedIPs = \(allowed)\n"
        return try TunnelConfig(wgQuick: text, name: "").isFullTunnel
    }

    @Test func offLeavesTheSystemsDefaults() {
        let fresh = TunnelBlocking(of: NETunnelProviderProtocol())
        #expect(fresh == .off)
        #expect(!fresh.isOn)
        // "Allow local network" means nothing by itself, so existing tunnels are not saved again.
        #expect(TunnelBlocking(preferences: TunnelPreferences(), required: false, isFullTunnel: true) == .off)
        #expect(TunnelBlocking(preferences: TunnelPreferences(), required: false, isFullTunnel: false) == .off)
    }

    @Test func aFullTunnelIncludesAllNetworks() {
        let proto = NETunnelProviderProtocol()
        TunnelBlocking(preferences: preferences(block: true), required: false, isFullTunnel: true).apply(to: proto)
        #expect(proto.includeAllNetworks)
        #expect(!proto.enforceRoutes)
        #expect(proto.excludeLocalNetworks)
        #expect(!proto.excludeAPNs)
        #expect(!proto.excludeCellularServices)
        #expect(proto.excludeDeviceCommunication)
    }

    @Test func aSplitTunnelEnforcesItsRoutes() {
        let proto = NETunnelProviderProtocol()
        TunnelBlocking(preferences: preferences(block: true), required: false, isFullTunnel: false).apply(to: proto)
        #expect(!proto.includeAllNetworks)
        #expect(proto.enforceRoutes)
        #expect(proto.excludeLocalNetworks)
    }

    @Test func theLocalNetworkCanBeBlockedToo() {
        for full in [true, false] {
            let blocking = TunnelBlocking(preferences: preferences(block: true, local: false), required: false, isFullTunnel: full)
            #expect(blocking.isOn)
            #expect(!blocking.excludeLocalNetworks)
        }
        #expect(!TunnelBlocking(preferences: preferences(block: true, local: false), required: false, isFullTunnel: true).excludeDeviceCommunication)
    }

    @Test func thePolicyTurnsItOn() {
        #expect(TunnelBlocking(preferences: preferences(block: false), required: true, isFullTunnel: true).includeAllNetworks)
        #expect(TunnelBlocking(preferences: preferences(block: false), required: true, isFullTunnel: false).enforceRoutes)
    }

    @Test func turningItOffClearsEveryFlag() {
        let proto = NETunnelProviderProtocol()
        let on = TunnelBlocking(preferences: preferences(block: true), required: false, isFullTunnel: true)
        on.apply(to: proto)
        #expect(TunnelBlocking(of: proto) == on)
        TunnelBlocking.off.apply(to: proto)
        #expect(TunnelBlocking(of: proto) == TunnelBlocking(of: NETunnelProviderProtocol()))
    }

    @Test func whatCountsAsAFullTunnel() throws {
        #expect(try isFullTunnel("0.0.0.0/0, ::/0"))
        #expect(try isFullTunnel("0.0.0.0/1, 128.0.0.0/1"))
        // One family is enough: the other would otherwise leave outside the tunnel.
        #expect(try isFullTunnel("0.0.0.0/0"))
        #expect(try !isFullTunnel("10.0.0.0/8, fd00::/8"))
    }
}

@Suite struct OnDemandRulesTests {
    private func rules(only: Bool = false, listed: [String] = [], ethernet: Bool = true) -> [String] {
        var preferences = TunnelPreferences()
        preferences.onDemand = true
        preferences.onDemandOnlyListed = only
        preferences.trustedSSIDs = listed
        preferences.onDemandEthernet = ethernet
        return OnDemandRules.rules(for: preferences).map { rule in
            let action = switch rule.action {
            case .connect: "connect"
            case .disconnect: "disconnect"
            case .ignore: "ignore"
            default: "other"
            }
            let interface = switch rule.interfaceTypeMatch {
            case .wiFi: "wifi"
            case .ethernet: "ethernet"
            default: "any"
            }
            return ([action, interface] + (rule.ssidMatch ?? [])).joined(separator: " ")
        }
    }

    @Test func everyNetwork() {
        #expect(rules() == ["connect wifi", "connect ethernet"])
    }

    @Test func ethernetLeftAlone() {
        #expect(rules(ethernet: false) == ["connect wifi", "ignore ethernet"])
    }

    @Test func trustedNetworksDisconnectBeforeAnythingConnects() {
        #expect(rules(listed: ["Office", "Home"]) == ["disconnect wifi Office Home", "connect wifi", "connect ethernet"])
    }

    @Test func onlyListedNetworksConnect() {
        #expect(rules(only: true, listed: ["Office"]) == ["connect wifi Office", "disconnect wifi", "connect ethernet"])
    }

    @Test func anEmptyOnlyListConnectsOnNoWiFi() {
        #expect(rules(only: true, ethernet: false) == ["disconnect wifi", "ignore ethernet"])
    }
}
