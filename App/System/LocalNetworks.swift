import Darwin
import Foundation
import OxtunKit

/// Networks this Mac is directly attached to, used to warn about AllowedIPs
/// that would shadow the local LAN.
enum LocalNetworks {
    static func current() -> [IPCIDR] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        // Only as many bytes as each address says it has: the kernel cuts a netmask's trailing zero bytes.
        let bytes = { (sockaddr: UnsafeMutablePointer<sockaddr>) in
            ArraySlice(UnsafeRawBufferPointer(start: sockaddr, count: Int(sockaddr.pointee.sa_len)))
        }
        var result: [IPCIDR] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = entry.pointee
            let name = String(cString: interface.ifa_name)
            // Tunnels (ours and others') are not local networks.
            guard !name.hasPrefix("utun"), !name.hasPrefix("lo"),
                  interface.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = interface.ifa_addr, let mask = interface.ifa_netmask else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let host = RouteTable.addressBytes(bytes(address), family: family)
            let linkLocal = family == AF_INET ? host[0] == 169 && host[1] == 254 : host[0] == 0xfe && host[1] & 0xc0 == 0x80
            guard !linkLocal else { continue }
            let cidr = IPCIDR(family: family == AF_INET ? .v4 : .v6, addressBytes: Data(host),
                              prefixLength: RouteTable.prefixLength(bytes(mask), family: family))
            if let network = cidr?.networkAddress, !result.contains(network) { result.append(network) }
        }
        return result
    }
}
