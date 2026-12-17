import Darwin
import Foundation

/// Resolves a name through the system resolver, which is the path that
/// honours a tunnel's DNS servers and match domains.
enum DNSTester {
    struct Result: Equatable, Sendable {
        var name: String
        var answers: [String]
        var milliseconds: Double
        var error: String?
    }

    static func resolve(_ name: String) async -> Result {
        // getaddrinfo blocks, so keep it off the main actor.
        await Task.detached(priority: .userInitiated) {
            let clock = ContinuousClock()
            let start = clock.now
            var hints = addrinfo()
            hints.ai_socktype = SOCK_DGRAM
            var info: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(name, nil, &hints, &info)
            let elapsed = clock.now - start
            let milliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            guard status == 0, let first = info else {
                return Result(name: name, answers: [], milliseconds: milliseconds, error: String(cString: gai_strerror(status)))
            }
            defer { freeaddrinfo(info) }
            var answers: [String] = []
            for entry in sequence(first: first, next: { $0.pointee.ai_next }) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(entry.pointee.ai_addr, entry.pointee.ai_addrlen, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let text = RouteTable.cString(host)
                    if !answers.contains(text) { answers.append(text) }
                }
            }
            return Result(name: name, answers: answers, milliseconds: milliseconds, error: nil)
        }.value
    }
}
