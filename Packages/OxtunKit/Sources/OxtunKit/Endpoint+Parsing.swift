import Foundation

extension Endpoint {
    /// Parses "host:51820", "1.2.3.4:51820", "[::1]:51820" and "[fe80::1%en0]:51820".
    ///
    /// Like wg(8), an unbracketed IPv6 literal is split at its last colon. Port 0 parses, and
    /// `TunnelConfig.validate` rejects it; the unspecified addresses 0.0.0.0 and :: do not
    /// parse, as nothing can be sent to them (the engine refuses both).
    public init?(_ string: String) {
        let text = string.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        let host: String
        let portPart: Substring

        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            guard rest.hasPrefix(":") else { return nil }
            portPart = rest.dropFirst()
            // Brackets are only meaningful around an IPv6 literal.
            guard Endpoint.isIPv6Literal(host) else { return nil }
        } else {
            guard let colon = text.lastIndex(of: ":") else { return nil }
            host = String(text[..<colon])
            portPart = text[text.index(after: colon)...]
            if host.contains(":") {
                guard Endpoint.isIPv6Literal(host) else { return nil }
            } else if Hostname.isDigitsAndDots(host) {
                // Without this "999.1.1.1" would pass as a hostname and fail later in the resolver.
                guard IPCIDR.isIPLiteral(host) else { return nil }
            } else {
                guard Hostname.isValid(host) else { return nil }
            }
        }

        guard let port = ASCII.decimal(portPart), port <= 65535,
              IPCIDR(Endpoint.splitZone(host).address)?.addressBytes.allSatisfy({ $0 == 0 }) != true else { return nil }
        self.init(host: host, port: UInt16(port))
    }

    /// "host:port", with IPv6 literals re-bracketed.
    public var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// True for IPv4 and IPv6 literals, including a scoped IPv6 literal such as "fe80::1%en0".
    public var isIPLiteral: Bool {
        IPCIDR.isIPLiteral(host) || Endpoint.isIPv6Literal(host)
    }

    /// The zone of a scoped IPv6 literal host ("en0" for "fe80::1%en0"), if any.
    public var zone: String? {
        guard Endpoint.isIPv6Literal(host) else { return nil }
        return Endpoint.splitZone(host).zone
    }

    /// The host without any IPv6 zone.
    public var hostWithoutZone: String {
        zone == nil ? host : Endpoint.splitZone(host).address
    }

    static func splitZone(_ host: String) -> (address: String, zone: String?) {
        guard let percent = host.firstIndex(of: "%") else { return (host, nil) }
        return (String(host[..<percent]), String(host[host.index(after: percent)...]))
    }

    static func isValidZone(_ zone: String) -> Bool {
        let scalars = zone.unicodeScalars
        return (1...32).contains(scalars.count) && scalars.allSatisfy {
            ASCII.isLetter($0) || ASCII.isDigit($0) || $0 == "." || $0 == "_" || $0 == "-"
        }
    }

    static func isIPv6Literal(_ host: String) -> Bool {
        let (address, zone) = splitZone(host)
        if let zone, !isValidZone(zone) { return false }
        return address.contains(":") && IPCIDR.isIPLiteral(address)
    }
}
