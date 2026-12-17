import Foundation

/// Everything the extension needs to build NEPacketTunnelNetworkSettings.
public struct NetworkPlan: Equatable, Sendable {
    public static let defaultMTU: UInt16 = 1420
    /// The engine's packet buffers are fixed-size, so it takes no MTU outside this range.
    public static let mtuRange: ClosedRange<UInt16> = 68...4064
    /// IPv6 requires every link to carry 1280-byte packets (RFC 8200).
    public static let minimumIPv6MTU: UInt16 = 1280

    public var ipv4Addresses: [IPCIDR]
    public var ipv6Addresses: [IPCIDR]
    public var ipv4Routes: [IPCIDR]
    public var ipv6Routes: [IPCIDR]
    public var dnsServers: [String]
    public var dnsSearchDomains: [String]
    /// The domains the DNS servers answer for, ready for `NEDNSSettings.matchDomains`.
    /// `[""]` (every domain) for a full tunnel, and also when there are no search domains,
    /// which is what wg-quick does; the search domains on a split tunnel that has them.
    /// Empty only when the config sets no DNS servers.
    public var dnsMatchDomains: [String]
    /// The config's MTU as written, or 1420. Never adjusted: `validate` rejects a value
    /// IPv6 cannot use rather than changing it behind the user's back.
    public var mtu: UInt16
    /// Host of the first peer endpoint when it is an IP literal (without any IPv6 zone),
    /// otherwise "127.0.0.1".
    public var tunnelRemoteAddress: String

    public init(ipv4Addresses: [IPCIDR] = [], ipv6Addresses: [IPCIDR] = [], ipv4Routes: [IPCIDR] = [],
                ipv6Routes: [IPCIDR] = [], dnsServers: [String] = [], dnsSearchDomains: [String] = [],
                dnsMatchDomains: [String] = [], mtu: UInt16 = NetworkPlan.defaultMTU,
                tunnelRemoteAddress: String = "127.0.0.1") {
        self.ipv4Addresses = ipv4Addresses
        self.ipv6Addresses = ipv6Addresses
        self.ipv4Routes = ipv4Routes
        self.ipv6Routes = ipv6Routes
        self.dnsServers = dnsServers
        self.dnsSearchDomains = dnsSearchDomains
        self.dnsMatchDomains = dnsMatchDomains
        self.mtu = mtu
        self.tunnelRemoteAddress = tunnelRemoteAddress
    }
}

extension TunnelConfig {
    /// Union of all peers' AllowedIPs with host bits cleared, in first-seen order, without duplicates.
    public var allRoutes: [IPCIDR] {
        var seen = Set<IPCIDR>()
        return peers.flatMap(\.allowedIPs).map(\.networkAddress).filter { seen.insert($0).inserted }
    }

    /// True when the routes cover all of IPv4 or all of IPv6, whether as a default route
    /// or as any set of networks that together leave nothing out (two /1s, four /2s, ...).
    public var isFullTunnel: Bool {
        let routes = allRoutes
        return IPCIDR.coverEverything(routes.filter { $0.family == .v4 })
            || IPCIDR.coverEverything(routes.filter { $0.family == .v6 })
    }

    public func networkPlan() -> NetworkPlan {
        let routes = allRoutes

        let matchDomains: [String]
        if interface.dnsServers.isEmpty {
            matchDomains = []
        } else if isFullTunnel || interface.dnsSearchDomains.isEmpty {
            matchDomains = [""]
        } else {
            matchDomains = interface.dnsSearchDomains
        }

        var remote = "127.0.0.1"
        if let endpoint = peers.lazy.compactMap(\.endpoint).first, endpoint.isIPLiteral {
            remote = endpoint.hostWithoutZone
        }

        return NetworkPlan(
            ipv4Addresses: interface.addresses.filter { $0.family == .v4 },
            ipv6Addresses: interface.addresses.filter { $0.family == .v6 },
            ipv4Routes: routes.filter { $0.family == .v4 },
            ipv6Routes: routes.filter { $0.family == .v6 },
            dnsServers: interface.dnsServers,
            dnsSearchDomains: interface.dnsSearchDomains,
            dnsMatchDomains: matchDomains,
            mtu: interface.mtu ?? NetworkPlan.defaultMTU,
            tunnelRemoteAddress: remote)
    }
}
