import Foundation
import NetworkExtension
import OxtunKit

/// Translates a `NetworkPlan` into NetworkExtension settings.
enum NetworkSettings {
    static func build(plan: NetworkPlan) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: plan.tunnelRemoteAddress)

        // A family with routes but no interface address still gets its routes:
        // dropping them would let
        // that traffic leave outside a tunnel the user believes is carrying it,
        // e.g. all IPv6 with Address = 10.0.0.2/32 and AllowedIPs = 0.0.0.0/0, ::/0.
        // As wireguard-apple does, the settings object is then created with no
        // addresses; the traffic enters the tunnel and is dropped by the peer,
        // as with wg-quick. Validation reports the condition as a warning.
        if !plan.ipv4Addresses.isEmpty || !plan.ipv4Routes.isEmpty {
            let ipv4 = NEIPv4Settings(
                addresses: plan.ipv4Addresses.map(\.addressString),
                subnetMasks: plan.ipv4Addresses.map(\.subnetMaskString))
            ipv4.includedRoutes = plan.ipv4Routes.map { route in
                route.isDefaultRoute
                    ? NEIPv4Route.default()
                    : NEIPv4Route(destinationAddress: route.networkAddress.addressString,
                                  subnetMask: route.subnetMaskString)
            }
            settings.ipv4Settings = ipv4
        }

        if !plan.ipv6Addresses.isEmpty || !plan.ipv6Routes.isEmpty {
            let ipv6 = NEIPv6Settings(
                addresses: plan.ipv6Addresses.map(\.addressString),
                // Capped at 120 for parity with wireguard-apple, which found
                // longer interface prefixes unreliable on utun.
                networkPrefixLengths: plan.ipv6Addresses.map { NSNumber(value: min(120, $0.prefixLength)) })
            ipv6.includedRoutes = plan.ipv6Routes.map { route in
                route.isDefaultRoute
                    ? NEIPv6Route.default()
                    : NEIPv6Route(destinationAddress: route.networkAddress.addressString,
                                  networkPrefixLength: NSNumber(value: route.prefixLength))
            }
            settings.ipv6Settings = ipv6
        }

        // No DNS in the config: leave the system resolver configuration alone.
        // (Scoped servers, fe80::53%en0, never get here: the parser refuses them.)
        if let dns = dnsSettings(plan) {
            if !plan.dnsSearchDomains.isEmpty {
                dns.searchDomains = plan.dnsSearchDomains
            }
            dns.matchDomains = plan.dnsMatchDomains
            dns.matchDomainsNoSearch = plan.dnsMatchDomainsNoSearch
            settings.dnsSettings = dns
        }

        settings.mtu = NSNumber(value: plan.mtu)
        return settings
    }

    private static func dnsSettings(_ plan: NetworkPlan) -> NEDNSSettings? {
        guard let encrypted = plan.encryptedDNS else {
            return plan.dnsServers.isEmpty ? nil : NEDNSSettings(servers: plan.dnsServers)
        }
        let settings: NEDNSSettings
        switch encrypted.server {
        case .https(let url):
            let https = NEDNSOverHTTPSSettings(servers: plan.dnsServers)
            https.serverURL = url
            settings = https
        case .tls(let host):
            let tls = NEDNSOverTLSSettings(servers: plan.dnsServers)
            tls.serverName = host
            settings = tls
        }
        // A lookup the encrypted server cannot answer fails; the system must not repeat it in
        // plain text with the network's own servers. This is the default, stated because it matters.
        settings.allowFailover = false
        return settings
    }
}
