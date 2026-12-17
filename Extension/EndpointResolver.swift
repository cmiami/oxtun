import Darwin
import dnssd
import Foundation
import OxtunKit

/// Turns endpoint hostnames into the "ip:port" literals the engine needs.
///
/// Lookups go through DNS-SD rather than getaddrinfo so they can be scoped to
/// the physical interface. Under a full tunnel the system resolver is the
/// tunnel's own DNS server, which is unreachable exactly when a dead endpoint
/// needs re-resolving; a scoped query uses that interface's resolvers and
/// leaves through it.
enum EndpointResolver {
    /// Lookups block in poll(), so they stay off the cooperative pool.
    private static let queue = DispatchQueue(label: "cc.oxtun.Oxtun.resolver", qos: .userInitiated, attributes: .concurrent)

    /// Resolves every hostname endpoint concurrently. The result is keyed by
    /// `Endpoint.description`; names that failed or timed out are absent. IP
    /// literals (including scoped ones such as fe80::1%en0) are not looked up
    /// and do not appear: `EngineConfig` uses them as written. A name whose answer still contains its
    /// entry in `current` keeps that literal, so round-robin DNS does not look
    /// like an address change. `interface` (e.g. "en0") scopes the queries;
    /// nil uses the system default resolver.
    static func resolve(_ endpoints: [Endpoint], timeout: TimeInterval, current: [String: String] = [:],
                        interface: String? = nil) async -> [String: String] {
        let unique = Array(Set(endpoints.filter { !$0.isIPLiteral }))
        return await withTaskGroup(of: (String, String?).self) { group in
            for endpoint in unique {
                let key = endpoint.description
                let keep = current[key]
                group.addTask {
                    (key, await resolve(endpoint, timeout: timeout, keeping: keep, interface: interface))
                }
            }
            var result: [String: String] = [:]
            for await (key, literal) in group {
                if let literal { result[key] = literal }
            }
            return result
        }
    }

    private static func resolve(_ endpoint: Endpoint, timeout: TimeInterval, keeping current: String?,
                                interface: String?) async -> String? {
        let host = endpoint.host
        let port = endpoint.port
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            queue.async {
                let candidates = lookup(host: host, port: port, interface: interface, timeout: timeout)
                if let current, candidates.contains(current) {
                    continuation.resume(returning: current)
                } else {
                    continuation.resume(returning: candidates.first)
                }
            }
        }
    }

    /// Addresses gathered by the DNS-SD callback for one query.
    private final class Answers {
        var v4: [String] = []
        var v6: [String] = []
        var v4Done: Bool
        var v6Done = false
        var v4Seen = false
        var v6Seen = false
        var discarded = 0

        init(wantV4: Bool) {
            v4Done = !wantV4
        }

        /// IPv4 wins as soon as it is complete; IPv6 only matters once IPv4 came back empty.
        var finished: Bool {
            v4Done && (!v4.isEmpty || v6Done)
        }
    }

    /// Blocking lookup, bounded by `timeout`. Returns every IPv4 literal, or
    /// every IPv6 literal when there is no usable IPv4; empty on failure.
    static func lookup(host: String, port: UInt16, interface: String?, timeout: TimeInterval) -> [String] {
        let index = interface.map { if_nametoindex($0) } ?? 0
        if interface != nil && index == 0 {
            Log.resolver.warning("scoping interface has gone; using the default resolver")
        }
        // On an IPv6-only (NAT64) network A records exist but cannot be reached.
        let wantV4 = hasRoutableIPv4(interface: index == 0 ? nil : interface)
        let protocols = DNSServiceProtocol(kDNSServiceProtocol_IPv6 | (wantV4 ? kDNSServiceProtocol_IPv4 : 0))

        let answers = Answers(wantV4: wantV4)
        let context = Unmanaged.passUnretained(answers).toOpaque()
        var service: DNSServiceRef?
        // ReturnIntermediates reports "no such record" per family instead of waiting forever.
        let status = DNSServiceGetAddrInfo(
            &service, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates), index, protocols, host,
            { _, flags, _, error, _, address, _, context in
                guard let context else { return }
                let answers = Unmanaged<Answers>.fromOpaque(context).takeUnretainedValue()
                let more = flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) != 0
                guard let address else {
                    // An error that names no family ends the whole query.
                    if error != DNSServiceErrorType(kDNSServiceErr_NoError) {
                        answers.v4Done = true
                        answers.v6Done = true
                    }
                    return
                }
                let family = Int32(address.pointee.sa_family)
                if error == DNSServiceErrorType(kDNSServiceErr_NoError),
                   flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 {
                    if EndpointResolver.isUsable(address), let text = EndpointResolver.numericHost(address) {
                        if family == AF_INET, !answers.v4.contains(text) { answers.v4.append(text) }
                        if family == AF_INET6, !answers.v6.contains(text) { answers.v6.append(text) }
                    } else {
                        answers.discarded += 1
                    }
                }
                // Negative answers still carry a sockaddr naming the family.
                if family == AF_INET { answers.v4Seen = true }
                if family == AF_INET6 { answers.v6Seen = true }
                // MoreComing describes the whole batch, not one family: when it
                // clears, every family heard from so far is complete.
                if !more {
                    if answers.v4Seen { answers.v4Done = true }
                    if answers.v6Seen { answers.v6Done = true }
                }
            }, context)
        guard status == DNSServiceErrorType(kDNSServiceErr_NoError), let service else {
            Log.resolver.warning("lookup of \(host, privacy: .private) could not start: \(status, privacy: .public)")
            return []
        }
        defer { DNSServiceRefDeallocate(service) }

        // The callback only runs inside DNSServiceProcessResult on this thread,
        // so `answers` needs no locking.
        let descriptor = DNSServiceRefSockFD(service)
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(Int64(timeout * 1000))
        while !answers.finished {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollDescriptor, 1, Int32(min(remaining / .milliseconds(1), 60_000)) + 1)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0, DNSServiceProcessResult(service) == DNSServiceErrorType(kDNSServiceErr_NoError) else { break }
        }

        let literals = answers.v4.isEmpty
            ? answers.v6.map { "[\($0)]:\(port)" }
            : answers.v4.map { "\($0):\(port)" }
        let scope = index == 0 ? "default resolver" : "scoped to \(interface ?? "")"
        if literals.isEmpty {
            Log.resolver.warning("lookup of \(host, privacy: .private) failed (\(scope, privacy: .public)); \(answers.discarded, privacy: .public) unusable answer(s) discarded")
        } else {
            Log.resolver.info("lookup of \(host, privacy: .private) (\(scope, privacy: .public)): \(literals.count, privacy: .public) address(es), \(answers.discarded, privacy: .public) discarded")
        }
        return literals
    }

    /// Whether `interface` (or, for nil, any physical-looking interface) has a
    /// non-link-local IPv4 address.
    private static func hasRoutableIPv4(interface: String?) -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return true }
        defer { freeifaddrs(head) }
        var cursor = head
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            guard let address = entry.pointee.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            if let interface {
                guard name == interface else { continue }
            } else if name.hasPrefix("lo") || name.hasPrefix("utun") {
                continue
            }
            let host = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            // Skip 169.254/16 (self-assigned, also what a NAT64 CLAT-less host shows).
            if host >> 16 != 0xA9FE && host >> 24 != 127 { return true }
        }
        return false
    }

    /// Whether a DNS answer can be a WireGuard endpoint. Sinkhole resolvers and
    /// captive portals answer with 0.0.0.0 or ::, and scoped or link-local
    /// addresses print with a zone the engine cannot parse; such an answer
    /// means "unresolved", not "use this".
    static func isUsable(_ address: UnsafePointer<sockaddr>) -> Bool {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            let host = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let first = host >> 24
            // 0/8 "this network", loopback, link-local, multicast and reserved (incl. broadcast).
            return first != 0 && first != 127 && host >> 16 != 0xA9FE && first < 224
        case AF_INET6:
            return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                guard pointer.pointee.sin6_scope_id == 0 else { return false }
                let bytes = withUnsafeBytes(of: pointer.pointee.sin6_addr) { Array($0) }
                let leadingZeros = bytes.prefix(while: { $0 == 0 }).count
                // :: and ::1, and anything else in ::/96 (IPv4-compatible).
                if leadingZeros >= 12 { return false }
                // IPv4-mapped ::ffff:0:0/96.
                if leadingZeros == 10 && bytes[10] == 0xFF && bytes[11] == 0xFF { return false }
                // Link-local fe80::/10 and multicast ff00::/8.
                if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 { return false }
                return bytes[0] != 0xFF
            }
        default:
            return false
        }
    }

    private static func numericHost(_ address: UnsafePointer<sockaddr>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(address.pointee.sa_len)
        guard getnameinfo(address, length, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
