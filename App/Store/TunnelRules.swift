import NetworkExtension
import OxtunKit

/// "Block connections outside the tunnel" as the flags macOS knows.
///
/// A tunnel that takes all traffic gets `includeAllNetworks`: macOS then drops whatever does not go through the
/// tunnel, also while it connects or reconnects. For a tunnel with listed subnets that would cut off the rest of
/// the network, so it gets `enforceRoutes`: its subnets are reached through the tunnel only, whatever routes the
/// local network or an app sets, and other traffic is left alone. macOS ignores the second flag when the first is set.
struct TunnelBlocking: Equatable, Sendable {
    var includeAllNetworks = false
    var enforceRoutes = false
    var excludeLocalNetworks = false
    // Only macOS's exceptions to `includeAllNetworks`; on is the system's default. Left on, push notifications
    // would go around a tunnel that carries all traffic, which they do not without blocking.
    var excludeAPNs = true
    var excludeCellularServices = true
    var excludeDeviceCommunication = true

    static let off = TunnelBlocking()

    var isOn: Bool { includeAllNetworks || enforceRoutes }
}

extension TunnelBlocking {
    /// `required`: an administrator's policy turns blocking on whatever the preferences say.
    init(preferences: TunnelPreferences, required: Bool, isFullTunnel: Bool) {
        guard preferences.blockOutsideTunnel || required else { return }
        includeAllNetworks = isFullTunnel
        enforceRoutes = !isFullTunnel
        excludeLocalNetworks = preferences.allowLocalNetwork
        if includeAllNetworks {
            excludeAPNs = false
            excludeCellularServices = false
            // Xcode's connection to an iPhone, for example.
            excludeDeviceCommunication = preferences.allowLocalNetwork
        }
    }

    /// The flags a VPN configuration has now.
    init(of configuration: NEVPNProtocol?) {
        guard let configuration else { return }
        includeAllNetworks = configuration.includeAllNetworks
        enforceRoutes = configuration.enforceRoutes
        excludeLocalNetworks = configuration.excludeLocalNetworks
        excludeAPNs = configuration.excludeAPNs
        excludeCellularServices = configuration.excludeCellularServices
        excludeDeviceCommunication = configuration.excludeDeviceCommunication
    }

    /// Sets every flag, so that turning blocking off clears what an earlier save set.
    func apply(to configuration: NEVPNProtocol?) {
        configuration?.includeAllNetworks = includeAllNetworks
        configuration?.enforceRoutes = enforceRoutes
        configuration?.excludeLocalNetworks = excludeLocalNetworks
        configuration?.excludeAPNs = excludeAPNs
        configuration?.excludeCellularServices = excludeCellularServices
        configuration?.excludeDeviceCommunication = excludeDeviceCommunication
    }
}

enum OnDemandRules {
    /// The first rule that matches the current network wins, so the listed networks come first.
    static func rules(for preferences: TunnelPreferences) -> [NEOnDemandRule] {
        var rules: [NEOnDemandRule] = []
        func add(_ rule: NEOnDemandRule, _ interface: NEOnDemandRuleInterfaceType, _ networks: [String]? = nil) {
            rule.interfaceTypeMatch = interface
            rule.ssidMatch = networks
            rules.append(rule)
        }
        let listed = preferences.trustedSSIDs
        if preferences.onDemandOnlyListed {
            if !listed.isEmpty { add(NEOnDemandRuleConnect(), .wiFi, listed) }
            add(NEOnDemandRuleDisconnect(), .wiFi)
        } else {
            if !listed.isEmpty { add(NEOnDemandRuleDisconnect(), .wiFi, listed) }
            add(NEOnDemandRuleConnect(), .wiFi)
        }
        add(preferences.onDemandEthernet ? NEOnDemandRuleConnect() : NEOnDemandRuleIgnore(), .ethernet)
        return rules
    }
}
