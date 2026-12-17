import Foundation

extension IPCIDR {
    /// Parses "10.0.0.2/24", "10.0.0.2" (/32), "fd00::1/64" or "fd00::1" (/128), and
    /// nothing around them: not even spaces, which would end up in a DNS server or endpoint.
    public init?(_ string: String) {
        let parts = string.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let addressPart = parts.first, !addressPart.isEmpty else { return nil }

        let family: Family
        let bytes: [UInt8]
        if let v4 = IPCIDR.parseIPv4(addressPart) {
            family = .v4
            bytes = v4
        } else if let v6 = IPCIDR.parseIPv6(addressPart) {
            family = .v6
            bytes = v6
        } else {
            return nil
        }

        var prefix = bytes.count * 8
        if parts.count == 2 {
            guard let parsed = ASCII.decimal(parts[1]), parsed <= bytes.count * 8 else { return nil }
            prefix = parsed
        }
        self.init(family: family, addressBytes: Data(bytes), prefixLength: prefix)
    }

    public var description: String { "\(addressString)/\(prefixLength)" }

    /// The address without the prefix length. IPv6 is written per RFC 5952.
    public var addressString: String {
        let bytes = Array(addressBytes)
        switch family {
        case .v4: return bytes.map(String.init).joined(separator: ".")
        case .v6: return IPCIDR.formatIPv6(bytes)
        }
    }

    /// The same prefix with host bits cleared.
    public var networkAddress: IPCIDR {
        let mask = IPCIDR.mask(prefixLength: prefixLength, width: addressBytes.count)
        let masked = zip(Array(addressBytes), mask).map { $0 & $1 }
        // Width and prefix are unchanged, so the checked init cannot fail.
        return IPCIDR(family: family, addressBytes: Data(masked), prefixLength: prefixLength) ?? self
    }

    /// Dotted netmask for IPv4 ("255.255.255.0"); empty for IPv6.
    public var subnetMaskString: String {
        guard family == .v4 else { return "" }
        return IPCIDR.mask(prefixLength: prefixLength, width: 4).map(String.init).joined(separator: ".")
    }

    public var isDefaultRoute: Bool {
        prefixLength == 0 && addressBytes.allSatisfy { $0 == 0 }
    }

    /// True when every address in `other` is also in this network.
    public func contains(_ other: IPCIDR) -> Bool {
        guard family == other.family, prefixLength <= other.prefixLength else { return false }
        let mask = IPCIDR.mask(prefixLength: prefixLength, width: addressBytes.count)
        let mine = Array(addressBytes)
        let theirs = Array(other.addressBytes)
        for index in mask.indices where (mine[index] ^ theirs[index]) & mask[index] != 0 {
            return false
        }
        return true
    }

    /// True when the two networks share at least one address.
    public func overlaps(_ other: IPCIDR) -> Bool {
        contains(other) || other.contains(self)
    }

    /// Whether `string` is a bare IPv4 or IPv6 literal (no prefix length).
    static func isIPLiteral(_ string: String) -> Bool {
        !string.contains("/") && IPCIDR(string) != nil
    }

    private static func mask(prefixLength: Int, width: Int) -> [UInt8] {
        (0..<width).map { index in
            let bits = min(8, max(0, prefixLength - index * 8))
            return bits == 0 ? 0 : UInt8(truncatingIfNeeded: 0xFF00 >> bits)
        }
    }

    // Strict dotted quad. Leading zeros are rejected because inet_aton-style
    // parsers read them as octal, so "010.0.0.1" is ambiguous.
    private static func parseIPv4(_ text: Substring) -> [UInt8]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard part.count <= 3, let value = ASCII.decimal(part), value <= 255,
                  part.count == 1 || part.first != "0" else { return nil }
            bytes.append(UInt8(value))
        }
        return bytes
    }

    private static func parseIPv6(_ text: Substring) -> [UInt8]? {
        // Pre-filter so scoped ("fe80::1%en0") or otherwise odd input never reaches inet_pton.
        guard text.contains(":"), text.unicodeScalars.allSatisfy({ scalar in
            scalar == ":" || scalar == "." || (scalar.isASCII && scalar.properties.isASCIIHexDigit)
        }) else { return nil }
        var address = in6_addr()
        guard inet_pton(AF_INET6, String(text), &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    // RFC 5952: lowercase, no leading zeros, longest run of two or more zero groups becomes "::".
    private static func formatIPv6(_ bytes: [UInt8]) -> String {
        let groups = (0..<8).map { UInt16(bytes[$0 * 2]) << 8 | UInt16(bytes[$0 * 2 + 1]) }
        var bestStart = -1
        var bestLength = 0
        var index = 0
        while index < 8 {
            guard groups[index] == 0 else { index += 1; continue }
            var end = index
            while end < 8, groups[end] == 0 { end += 1 }
            if end - index > bestLength {
                bestStart = index
                bestLength = end - index
            }
            index = end
        }
        if bestLength < 2 { bestStart = -1 }

        var out = ""
        index = 0
        while index < 8 {
            if index == bestStart {
                out += "::"
                index += bestLength
                continue
            }
            if !out.isEmpty, !out.hasSuffix(":") { out += ":" }
            out += String(groups[index], radix: 16)
            index += 1
        }
        return out
    }
}
