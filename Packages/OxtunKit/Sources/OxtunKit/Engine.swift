import Foundation

extension EngineConfig {
    /// Builds the engine document for a tunnel.
    ///
    /// `resolved` maps `Endpoint.description` to a literal "ip:port". An endpoint that is
    /// already an IP literal is used as written when `resolved` has no entry for it; a
    /// scoped IPv6 literal has its interface name replaced by the interface index, the
    /// only zone form the engine parses, and is left out while that interface is absent.
    /// Peers whose hostname endpoint is unresolved are included without an endpoint.
    /// A network listed by several peers goes only to the last of them, as in wg(8): the engine
    /// re-adds a peer's networks whenever that peer changes, so a network left with an earlier
    /// peer would move to it when, say, only its endpoint is updated.
    /// `bindInterfaceIndex` is passed through; see `EngineConfig.bindInterfaceIndex`.
    public init(tunnel: TunnelConfig, resolved: [String: String], mtu: UInt16, bindInterfaceIndex: UInt32? = nil) {
        // The engine routes on networks; strict CIDR parsers reject set host bits.
        var taken = Set<IPCIDR>()
        let peers = tunnel.peers.reversed().map { peer -> Peer in
            var literal: String?
            if let endpoint = peer.endpoint {
                literal = resolved[endpoint.description] ?? EngineConfig.literal(for: endpoint)
            }
            let allowed = peer.allowedIPs.map(\.networkAddress).filter { taken.insert($0).inserted }
            return Peer(publicKey: peer.publicKey, presharedKey: peer.presharedKey, endpoint: literal,
                        allowedIPs: allowed, persistentKeepalive: peer.persistentKeepalive)
        }
        self.init(privateKey: tunnel.interface.privateKey, listenPort: tunnel.interface.listenPort,
                  mtu: mtu, bindInterfaceIndex: bindInterfaceIndex, peers: peers.reversed())
    }

    private static func literal(for endpoint: Endpoint) -> String? {
        guard endpoint.isIPLiteral else { return nil }
        guard let zone = endpoint.zone else { return endpoint.description }
        var index = ASCII.decimal(zone).flatMap { UInt32(exactly: $0) } ?? 0
        if index == 0 { index = if_nametoindex(zone) }
        guard index != 0 else { return nil }
        return "[\(endpoint.hostWithoutZone)%\(index)]:\(endpoint.port)"
    }
}

extension TunnelHealth {
    /// A handshake older than this no longer counts as connected.
    public static let handshakeFreshnessSeconds: UInt64 = 180
}
