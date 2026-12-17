import Foundation

/// Replaces addresses and host names with placeholders. The same address always gets the same
/// placeholder, and prefix lengths, ports and the address family are kept, so a report still
/// shows which entries refer to the same host and how the routes are shaped.
struct AddressMask {
    /// Endpoint host names from the configuration.
    var hosts: [String] = []
    /// DNS search domains from the configuration.
    var domains: [String] = []
    private var placeholders: [String: String] = [:]
    private var counts: [String: Int] = [:]

    mutating func apply(to text: String) -> String {
        var result = text
        // Longest first, so a host is not half-replaced by a domain it ends with.
        let named = hosts.map { ($0, "host") } + domains.map { ($0, "domain") }
        for (name, kind) in named.sorted(by: { $0.0.count > $1.0.count }) where !name.isEmpty {
            result = replaceName(name, in: result, kind: kind)
        }
        // Anything shaped like an address, wherever it appears (configuration, events, routes), and not
        // part of a longer word or number: what comes before it is matched too, and must not join it.
        result = replaceAddresses(in: result, pattern: "(?:^|[^0-9A-Za-z.])([0-9]{1,3}(?:\\.[0-9]{1,3}){3})", family: AF_INET, kind: "ipv4")
        return replaceAddresses(in: result, pattern: "(?:^|[^0-9A-Za-z.])([0-9A-Fa-f]*:[0-9A-Fa-f:]*[0-9A-Fa-f:])", family: AF_INET6, kind: "ipv6")
    }

    /// Replaces whole names only: a host called "gw" must not eat the middle of another word.
    private mutating func replaceName(_ name: String, in text: String, kind: String) -> String {
        func joins(_ character: Character?) -> Bool {
            guard let character else { return false }
            return character.isLetter || character.isNumber || character == "-" || character == "_"
        }
        var output = ""
        var cursor = text.startIndex
        var search = text.startIndex
        while let range = text.range(of: name, options: .caseInsensitive, range: search..<text.endIndex) {
            search = range.upperBound
            let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
            let after = range.upperBound < text.endIndex ? text[range.upperBound] : nil
            if joins(before) || joins(after) { continue }
            output += text[cursor..<range.lowerBound] + placeholder(for: name.lowercased(), kind: kind)
            cursor = range.upperBound
        }
        return output + text[cursor...]
    }

    private mutating func replaceAddresses(in text: String, pattern: String, family: Int32, kind: String) -> String {
        guard let candidates = try? Regex(pattern) else { return text }
        var output = ""
        var cursor = text.startIndex
        var storage = in6_addr()
        for match in text.matches(of: candidates) {
            guard let range = match.output[1].range else { continue }
            let token = String(text[range])
            // The pattern is loose (times of day match it); the system decides what is an address.
            guard inet_pton(family, token, &storage) == 1, token != "0.0.0.0", token != "::" else { continue }
            // The start of a longer number (a version, say) is not an address either.
            let rest = text[range.upperBound...]
            if family == AF_INET, rest.first == ".", rest.dropFirst().first?.isNumber == true { continue }
            output += text[cursor..<range.lowerBound] + placeholder(for: token.lowercased(), kind: kind)
            cursor = range.upperBound
        }
        return output + text[cursor...]
    }

    private mutating func placeholder(for value: String, kind: String) -> String {
        if let existing = placeholders[value] { return existing }
        counts[kind, default: 0] += 1
        let created = "\(kind)-\(counts[kind] ?? 0)"
        placeholders[value] = created
        return created
    }
}
