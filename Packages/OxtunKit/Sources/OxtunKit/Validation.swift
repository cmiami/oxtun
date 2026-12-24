import Foundation

/// A finding about a tunnel configuration. Errors mean the tunnel cannot work, or would not
/// do what it says, as written; warnings are things the user should know about.
public struct ConfigIssue: Equatable, Sendable, Identifiable {
    public enum Severity: Sendable { case warning, error }

    /// What the issue is, with the values needed to phrase it in another language.
    /// Peer numbers are 1-based, in the order the peers appear in the config.
    public enum Code: Equatable, Sendable {
        // Found by `validate`.
        case noAddress
        case mtuOutOfRange(mtu: UInt16)
        case mtuBelowIPv6Minimum(mtu: UInt16)
        case noPeers
        case peerHasOwnKey(peer: Int)
        case peerHasNoAllowedIPs(peer: Int)
        case peerHasNoEndpoint(peer: Int)
        case peerEndpointPortZero(peer: Int)
        case duplicatePeerKey(peer: Int, firstPeer: Int)
        /// The same network is in several peers' AllowedIPs; the last of `peers` gets the traffic.
        case allowedIPsRepeated(route: IPCIDR, peers: [Int])
        case allowedIPsNested(inner: IPCIDR, innerPeer: Int, outer: IPCIDR, outerPeer: Int)
        /// More AllowedIPs overlaps exist than the `listed` ones reported.
        case overlapsNotAllListed(listed: Int, total: Int)
        /// Routes cover a whole address family the interface has no address in. A warning:
        /// that family stops working while connected, but nothing leaks.
        case defaultRouteWithoutAddress(family: IPCIDR.Family)
        case routesWithoutAddress(family: IPCIDR.Family, count: Int)
        case routeOverlapsLocalNetwork(route: IPCIDR, local: IPCIDR)
        case addressOverlapsLocalNetwork(address: IPCIDR, local: IPCIDR)
        /// Informational: DNS servers on a split tunnel without search domains.
        case dnsAppliesToAllDomains
        /// Informational: the encrypted server replaces the DNS servers of the wg-quick text.
        case encryptedDNSReplacesServers
        /// The system has to look up the encrypted server's name, perhaps with the network's plain DNS.
        case encryptedDNSWithoutAddresses
        /// Informational: lookups can reach the encrypted server outside the tunnel.
        case encryptedDNSOutsideTunnel
        case matchDomainsWithoutDNS
        /// Everything is routed through the tunnel, but DNS is limited to some domains.
        case matchDomainsOnFullTunnel

        // Found while reading wg-quick text; see `WgQuickImport.notes`.
        case ignoredKey(key: String)
        case repeatedKey(key: String)
        case repeatedInterfaceSection
        case tableOff
        case customTable(value: String)
        /// Canonical hook names present, e.g. ["PostUp", "PreDown"].
        case hooksNotRun(hooks: [String])
        /// Informational.
        case fwMarkIgnored
        /// Informational.
        case saveConfigIgnored
        case addressZoneDropped(address: String)

        // Added by `importCheck`.
        case syntax(WgQuickError.Code)
        case invalidName(TunnelNameProblem)

        case other
    }

    /// Stable for a given finding, unique within one result.
    public var id: String
    public var severity: Severity
    /// English text; map `code` to a localized string where one exists.
    public var message: String
    public var code: Code
    /// 1-based line in the wg-quick text, for findings tied to one.
    public var line: Int?

    public init(id: String, severity: Severity, message: String, code: Code = .other, line: Int? = nil) {
        self.id = id
        self.severity = severity
        self.message = message
        self.code = code
        self.line = line
    }

    /// True for notes that need no action. They carry `.warning` severity.
    public var isInformational: Bool {
        switch code {
        case .dnsAppliesToAllDomains, .encryptedDNSReplacesServers, .encryptedDNSOutsideTunnel, .fwMarkIgnored, .saveConfigIgnored: return true
        default: return false
        }
    }
}

extension TunnelConfig {
    /// At most this many AllowedIPs overlaps are reported individually.
    static let overlapIssueLimit = 20

    /// Checks the config for mistakes the parser cannot see.
    ///
    /// `localNetworks` are the subnets of the networks the Mac is currently on; a tunnel
    /// route or interface subnet overlapping one of them is reported as a warning.
    ///
    /// This sees only the config. Findings from the wg-quick text itself (ignored keys,
    /// `Table = off`, hooks) come from `TunnelConfig.importCheck`, which also runs this.
    public func validate(localNetworks: [IPCIDR] = []) -> [ConfigIssue] {
        var issues: [ConfigIssue] = []
        var ids = Set<String>()
        func add(_ severity: ConfigIssue.Severity, _ id: String, _ code: ConfigIssue.Code, _ message: String) {
            guard ids.insert(id).inserted else { return }
            issues.append(ConfigIssue(id: id, severity: severity, message: message, code: code))
        }

        let hasAddress: [IPCIDR.Family: Bool] = [
            .v4: interface.addresses.contains { $0.family == .v4 },
            .v6: interface.addresses.contains { $0.family == .v6 },
        ]

        if interface.addresses.isEmpty {
            add(.error, "interface.no-address", .noAddress,
                "The interface has no Address, so the tunnel has no IP address to send from.")
        }
        if let mtu = interface.mtu {
            let range = NetworkPlan.mtuRange
            if !range.contains(mtu) {
                add(.error, "interface.mtu-range", .mtuOutOfRange(mtu: mtu),
                    "MTU \(mtu) is out of range; use a value from \(range.lowerBound) to \(range.upperBound) (1420 is the usual choice).")
            } else if mtu < NetworkPlan.minimumIPv6MTU, hasAddress[.v6] == true {
                add(.error, "interface.mtu-ipv6", .mtuBelowIPv6Minimum(mtu: mtu),
                    "MTU \(mtu) is below 1280, the minimum for IPv6, and the interface has an IPv6 address. Raise the MTU to at least 1280 or remove the IPv6 address.")
            }
        }

        if peers.isEmpty {
            add(.error, "peers.none", .noPeers,
                "The configuration has no [Peer] section, so there is nothing to connect to.")
        }

        let ownPublicKey = interface.privateKey.publicKey
        var firstPeerWithKey: [WGKey: Int] = [:]
        var duplicatePeers = Set<Int>()
        for (index, peer) in peers.enumerated() {
            let number = index + 1
            let label = "Peer \(number)"
            if peer.publicKey == ownPublicKey {
                add(.warning, "peer.\(number).own-key", .peerHasOwnKey(peer: number),
                    "\(label) has this interface's own public key; it should be the other side's public key.")
            }
            if peer.allowedIPs.isEmpty {
                add(.warning, "peer.\(number).no-allowed-ips", .peerHasNoAllowedIPs(peer: number),
                    "\(label) has no AllowedIPs, so no traffic will be sent to it.")
            }
            if peer.endpoint == nil, interface.listenPort == nil {
                add(.warning, "peer.\(number).no-endpoint", .peerHasNoEndpoint(peer: number),
                    "\(label) has no Endpoint and the interface has no ListenPort, so neither side can start the connection.")
            }
            if peer.endpoint?.port == 0 {
                add(.error, "peer.\(number).endpoint-port-zero", .peerEndpointPortZero(peer: number),
                    "\(label) has an Endpoint with port 0, which cannot be connected to.")
            }
            if let first = firstPeerWithKey[peer.publicKey] {
                duplicatePeers.insert(index)
                add(.error, "peer.\(number).duplicate-key.\(first)", .duplicatePeerKey(peer: number, firstPeer: first),
                    "\(label) has the same PublicKey as peer \(first); each peer needs its own key.")
            } else {
                firstPeerWithKey[peer.publicKey] = number
            }
        }

        for overlap in allowedIPsOverlaps(skipping: duplicatePeers) {
            switch overlap {
            case let .repeated(route, peerNumbers):
                let last = peerNumbers[peerNumbers.count - 1]
                add(.warning, "peers.repeated.\(route)", .allowedIPsRepeated(route: route, peers: peerNumbers),
                    "AllowedIPs \(route) is listed for \(TunnelConfig.peerList(peerNumbers)); only peer \(last) will receive that traffic.")
            case let .nested(inner, innerPeer, outer, outerPeer):
                add(.warning, "peers.nested.\(inner).\(outer)",
                    .allowedIPsNested(inner: inner, innerPeer: innerPeer, outer: outer, outerPeer: outerPeer),
                    "AllowedIPs \(inner) of peer \(innerPeer) lies inside \(outer) of peer \(outerPeer); traffic for \(inner) goes to peer \(innerPeer).")
            case let .truncated(listed, total):
                add(.warning, "peers.overlaps-truncated", .overlapsNotAllListed(listed: listed, total: total),
                    "\(total) overlaps between peers' AllowedIPs were found; only the first \(listed) are listed.")
            }
        }

        let routes = allRoutes
        var familyIsFullyRouted: [IPCIDR.Family: Bool] = [:]
        for family in [IPCIDR.Family.v4, .v6] {
            let familyRoutes = routes.filter { $0.family == family }
            let full = IPCIDR.coverEverything(familyRoutes)
            familyIsFullyRouted[family] = full
            // The routes are still installed, so the traffic enters the tunnel and is dropped
            // rather than leaking, as with wg-quick.
            guard !familyRoutes.isEmpty, !interface.addresses.isEmpty, hasAddress[family] != true else { continue }
            let name = family == .v4 ? "IPv4" : "IPv6"
            if full {
                add(.warning, "routes.\(family.rawValue).no-address.default", .defaultRouteWithoutAddress(family: family),
                    "This tunnel routes all \(name) traffic but has no \(name) address, so \(name) will not work while it is connected.")
            } else {
                add(.warning, "routes.\(family.rawValue).no-address", .routesWithoutAddress(family: family, count: familyRoutes.count),
                    "This tunnel routes some \(name) networks but has no \(name) address, so those networks will not be reachable while it is connected.")
            }
        }

        let locals = Set(localNetworks.map(\.networkAddress).filter { $0.prefixLength > 0 }).sorted(by: IPCIDR.displayOrder)
        if !locals.isEmpty {
            // A full tunnel overlaps every network by design; that is not a collision.
            for route in routes where familyIsFullyRouted[route.family] != true {
                for local in locals where route.overlaps(local) {
                    add(.warning, "route.\(route).local.\(local)", .routeOverlapsLocalNetwork(route: route, local: local),
                        "Tunnel route \(route) overlaps the local network \(local) you are connected to; traffic for addresses in both may go to the wrong network while you are here.")
                }
            }
            // The interface's own subnet becomes a connected route whatever AllowedIPs say.
            for address in interface.addresses where address.prefixLength < address.addressBytes.count * 8 {
                let subnet = address.networkAddress
                for local in locals where subnet.overlaps(local) {
                    add(.warning, "address.\(subnet).local.\(local)", .addressOverlapsLocalNetwork(address: subnet, local: local),
                        "The interface subnet \(subnet) overlaps the local network \(local) you are connected to; traffic for addresses in both may go to the wrong network while you are here.")
                }
            }
        }

        if !interface.dnsServers.isEmpty, !peers.isEmpty, !familyIsFullyRouted.values.contains(true), interface.dnsSearchDomains.isEmpty,
           interface.encryptedDNS == nil, interface.dnsMatchDomains.isEmpty {
            add(.warning, "dns.all-domains", .dnsAppliesToAllDomains,
                "DNS servers are set without search domains, so every DNS lookup goes to them while the tunnel is up, even though only some traffic is routed through it.")
        }
        if let encrypted = interface.encryptedDNS {
            if !interface.dnsServers.isEmpty {
                add(.warning, "dns.encrypted-replaces", .encryptedDNSReplacesServers,
                    "EncryptedDNS is used instead of the servers under DNS, so names only those servers know will not resolve.")
            }
            if encrypted.addresses.isEmpty {
                add(.warning, "dns.encrypted-no-address", .encryptedDNSWithoutAddresses,
                    "EncryptedDNS lists no IP address for its server, so macOS may look up the server's name with the network's own DNS. Add its IP addresses after the server.")
            } else if !peers.isEmpty, !networkPlan().dnsServers.allSatisfy(self.routes) {
                // Judged by the addresses macOS is given, which leave out those the tunnel cannot carry.
                add(.warning, "dns.encrypted-outside", .encryptedDNSOutsideTunnel,
                    "The encrypted DNS server is not in AllowedIPs, so lookups may go to it outside the tunnel. They are still encrypted.")
            }
        }
        if !interface.dnsMatchDomains.isEmpty {
            if interface.dnsServers.isEmpty, interface.encryptedDNS == nil {
                add(.error, "dns.match-without-dns", .matchDomainsWithoutDNS,
                    "DNSMatchDomains is set, but there is no DNS server to use for those domains. Set DNS or EncryptedDNS.")
            } else if familyIsFullyRouted.values.contains(true) {
                add(.warning, "dns.match-full-tunnel", .matchDomainsOnFullTunnel,
                    "All traffic is routed through the tunnel, but its DNS is limited to some domains. Other lookups may go to the network's own DNS servers, outside the tunnel and unencrypted.")
            }
        }

        return issues
    }

    private static func peerList(_ numbers: [Int]) -> String {
        let shown = numbers.prefix(5).map(String.init)
        if numbers.count > 5 { return "peers " + shown.joined(separator: ", ") + " and \(numbers.count - 5) more" }
        if shown.count == 2 { return "peers \(shown[0]) and \(shown[1])" }
        return "peers " + shown.dropLast().joined(separator: ", ") + " and " + (shown.last ?? "")
    }

    private enum Overlap {
        case repeated(route: IPCIDR, peers: [Int])
        case nested(inner: IPCIDR, innerPeer: Int, outer: IPCIDR, outerPeer: Int)
        case truncated(listed: Int, total: Int)
    }

    /// Overlaps between different peers' AllowedIPs, in O(n log n): after sorting by network,
    /// everything that contains a network is on a stack of its ancestors.
    private func allowedIPsOverlaps(skipping skipped: Set<Int>) -> [Overlap] {
        var entries: [(network: IPCIDR, peer: Int)] = []
        for (index, peer) in peers.enumerated() where !skipped.contains(index) {
            for network in Set(peer.allowedIPs.map(\.networkAddress)) {
                entries.append((network, index + 1))
            }
        }
        entries.sort { lhs, rhs in
            lhs.network == rhs.network ? lhs.peer < rhs.peer : IPCIDR.displayOrder(lhs.network, rhs.network)
        }

        var result: [Overlap] = []
        var total = 0
        func record(_ overlap: Overlap) {
            total += 1
            if result.count < TunnelConfig.overlapIssueLimit { result.append(overlap) }
        }

        // Each stack entry is a network and the peer that ends up owning it (the last to list it).
        var stack: [(network: IPCIDR, owner: Int)] = []
        var start = 0
        while start < entries.count {
            var end = start
            while end < entries.count, entries[end].network == entries[start].network { end += 1 }
            let network = entries[start].network
            let peerNumbers = entries[start..<end].map(\.peer)
            let owner = peerNumbers[peerNumbers.count - 1]

            if peerNumbers.count > 1 { record(.repeated(route: network, peers: peerNumbers)) }
            while let top = stack.last, !top.network.contains(network) { stack.removeLast() }
            // Reported against the nearest enclosing network only; that is the one whose traffic it takes.
            if let outer = stack.last, outer.owner != owner {
                record(.nested(inner: network, innerPeer: owner, outer: outer.network, outerPeer: outer.owner))
            }
            stack.append((network, owner))
            start = end
        }

        if total > result.count { result.append(.truncated(listed: result.count, total: total)) }
        return result
    }
}

extension IPCIDR {
    /// Deterministic order: IPv4 first, then by address, then shorter prefixes first,
    /// so a network sorts directly before everything it contains.
    static func displayOrder(_ lhs: IPCIDR, _ rhs: IPCIDR) -> Bool {
        if lhs.family != rhs.family { return lhs.family == .v4 }
        let a = Array(lhs.addressBytes)
        let b = Array(rhs.addressBytes)
        if a != b { return a.lexicographicallyPrecedes(b) }
        return lhs.prefixLength < rhs.prefixLength
    }

    /// Whether networks of one family together cover its whole address space, however
    /// that is spelled: a default route, two /1s, four /2s, or any other exact cover.
    static func coverEverything(_ networks: [IPCIDR]) -> Bool {
        guard let family = networks.first?.family else { return false }
        let sorted = networks.filter { $0.family == family }.map(\.networkAddress).sorted(by: displayOrder)
        // Sweep upwards: `next` is the lowest address not yet covered.
        var next = [UInt8](repeating: 0, count: family == .v4 ? 4 : 16)
        for network in sorted {
            let first = Array(network.addressBytes)
            if next.lexicographicallyPrecedes(first) { return false }
            var last = first
            for bit in network.prefixLength..<(first.count * 8) {
                last[bit / 8] |= 0x80 >> UInt8(bit % 8)
            }
            if last.lexicographicallyPrecedes(next) { continue }
            // next = last + 1; running off the top means the sweep reached the end.
            var index = last.count - 1
            while index >= 0, last[index] == 0xFF {
                last[index] = 0
                index -= 1
            }
            if index < 0 { return true }
            last[index] += 1
            next = last
        }
        return false
    }
}
