import Darwin
import Foundation

/// The kernel routing table, read with sysctl like `netstat -rn` does.
/// Cloned host routes (ARP/NDP neighbours) are left out: they are noise for
/// VPN debugging and would put LAN neighbours into a diagnostics bundle.
enum RouteTable {
    struct Entry: Equatable {
        var destination: String
        var gateway: String
        var flags: String
        var interface: String
        var isIPv6: Bool
    }

    static func entries() -> [Entry] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_DUMP2, 0]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        // Room for routes added between the two calls.
        size += size / 4
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return [] }

        var result: [Entry] = []
        var offset = 0
        let headerSize = MemoryLayout<rt_msghdr2>.size
        while offset + headerSize <= size {
            let header = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: rt_msghdr2.self) }
            let length = Int(header.rtm_msglen)
            guard length >= headerSize, offset + length <= size else { break }
            defer { offset += length }
            guard header.rtm_flags & RTF_WASCLONED == 0 else { continue }

            // Socket addresses follow the header in RTAX order, each padded to 4 bytes.
            var addresses: [Int32: ArraySlice<UInt8>] = [:]
            var cursor = offset + headerSize
            for index in 0..<RTAX_MAX where header.rtm_addrs & (1 << index) != 0 {
                guard cursor < offset + length else { break }
                let saLength = Int(buffer[cursor])
                addresses[index] = buffer[cursor..<min(cursor + saLength, offset + length)]
                cursor += saLength == 0 ? 4 : (saLength + 3) & ~3
            }
            guard let destination = addresses[RTAX_DST], destination.count >= 2 else { continue }
            let family = Int32(destination[destination.startIndex + 1])
            guard family == AF_INET || family == AF_INET6 else { continue }

            let isHost = header.rtm_flags & RTF_HOST != 0
            let width = family == AF_INET ? 32 : 128
            let prefix = isHost ? width : prefixLength(addresses[RTAX_NETMASK], family: family)
            guard let address = addressString(destination, family: family) else { continue }
            let destinationText = prefix == 0 ? "default" : (prefix == width ? address : "\(address)/\(prefix)")

            var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
            let interface = if_indextoname(UInt32(header.rtm_index), &name) != nil ? cString(name) : "-"
            result.append(Entry(destination: destinationText, gateway: gatewayString(addresses[RTAX_GATEWAY]),
                                flags: flagString(header.rtm_flags), interface: interface, isIPv6: family == AF_INET6))
        }
        return result
    }

    /// netstat-style text for the routes through one interface, IPv4 then IPv6.
    static func text(interface: String) -> String {
        let all = entries().filter { $0.interface == interface }
        guard !all.isEmpty else { return "(none)\n" }
        var out = ""
        for (title, isIPv6) in [("Internet:", false), ("Internet6:", true)] {
            let rows = all.filter { $0.isIPv6 == isIPv6 }
            guard !rows.isEmpty else { continue }
            let width = max(18, (rows.map(\.destination.count).max() ?? 0) + 2)
            let gatewayWidth = max(18, (rows.map(\.gateway.count).max() ?? 0) + 2)
            out += "\(title)\n"
            out += pad("Destination", width) + pad("Gateway", gatewayWidth) + pad("Flags", 8) + "Netif\n"
            for row in rows {
                out += pad(row.destination, width) + pad(row.gateway, gatewayWidth) + pad(row.flags, 8) + row.interface + "\n"
            }
            out += "\n"
        }
        return out
    }

    static func cString(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text + " " : text + String(repeating: " ", count: width - text.count)
    }

    static func addressBytes(_ sockaddr: ArraySlice<UInt8>, family: Int32) -> [UInt8] {
        // sockaddr_in keeps the address at offset 4, sockaddr_in6 at offset 8; the kernel truncates trailing zeros.
        let start = family == AF_INET ? 4 : 8
        let width = family == AF_INET ? 4 : 16
        var bytes = Array(sockaddr.dropFirst(start).prefix(width))
        bytes += [UInt8](repeating: 0, count: width - bytes.count)
        return bytes
    }

    private static func addressString(_ sockaddr: ArraySlice<UInt8>, family: Int32) -> String? {
        var bytes = addressBytes(sockaddr, family: family)
        // The kernel stores the scope of link-local IPv6 addresses inside the address.
        if family == AF_INET6, bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 { bytes[2] = 0; bytes[3] = 0 }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(family, bytes, &text, socklen_t(text.count)) != nil else { return nil }
        return cString(text)
    }

    static func prefixLength(_ mask: ArraySlice<UInt8>?, family: Int32) -> Int {
        guard let mask, mask.count > 1 else { return 0 }
        var bits = 0
        for byte in addressBytes(mask, family: family) {
            bits += (~byte).leadingZeroBitCount
            if byte != 0xff { break }
        }
        return bits
    }

    private static func gatewayString(_ sockaddr: ArraySlice<UInt8>?) -> String {
        guard let sockaddr, sockaddr.count >= 2 else { return "-" }
        let family = Int32(sockaddr[sockaddr.startIndex + 1])
        if family == AF_INET || family == AF_INET6 { return addressString(sockaddr, family: family) ?? "-" }
        if family == AF_LINK, sockaddr.count >= 4 {
            // sockaddr_dl.sdl_index, host byte order.
            let index = Int(sockaddr[sockaddr.startIndex + 2]) | Int(sockaddr[sockaddr.startIndex + 3]) << 8
            return "link#\(index)"
        }
        return "-"
    }

    private static func flagString(_ flags: Int32) -> String {
        let table: [(Int32, Character)] = [
            (RTF_UP, "U"), (RTF_GATEWAY, "G"), (RTF_HOST, "H"), (RTF_REJECT, "R"), (RTF_DYNAMIC, "D"),
            (RTF_MODIFIED, "M"), (RTF_CLONING, "C"), (RTF_STATIC, "S"), (RTF_BLACKHOLE, "B"),
            (RTF_IFSCOPE, "I"), (RTF_GLOBAL, "g"),
        ]
        return String(table.filter { flags & $0.0 != 0 }.map(\.1))
    }
}
