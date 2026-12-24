import Foundation

/// A problem that stops wg-quick text from being read, with its line when there is one.
public struct WgQuickError: Error, LocalizedError, Equatable, Sendable {
    public enum Section: String, Equatable, Sendable { case interface = "Interface", peer = "Peer" }

    /// What went wrong, with the values needed to phrase it in another language.
    /// `key` is a canonical key name such as "PrivateKey", or the name as written when it
    /// is not a known key. Quoted values have control characters and anything key-like removed.
    public enum Code: Equatable, Sendable {
        case missingInterfaceSection
        case missingPrivateKey
        case missingPublicKey
        case unterminatedSectionHeader
        case unknownSection(name: String)
        /// The line is not "Key = value".
        case notKeyValue
        case missingKeyName
        case keyOutsideSection(key: String)
        case keyInWrongSection(key: String, expected: Section)
        case missingValue(key: String)
        case invalidKey(key: String)
        /// URL-safe base64 ("-" and "_") where wg expects "+" and "/".
        case urlSafeKey(key: String)
        /// Decodes, but is not the exact text wg would print for those bytes.
        case nonCanonicalKey(key: String)
        case invalidAddress(value: String)
        case invalidAllowedIP(value: String)
        case zoneInAllowedIP(value: String)
        case invalidNumber(key: String, value: String, minimum: Int, maximum: Int)
        case invalidEndpoint(value: String)
        case invalidDNS(value: String)
        /// The server is not quoted: it can identify a customer.
        case invalidEncryptedDNS(EncryptedDNS.Problem)
        case invalidMatchDomain(value: String)
        /// An "#Oxtun:" line that is not a directive this version knows.
        case unknownDirective(name: String)
        /// A control, invisible or bidi character outside a comment.
        case forbiddenCharacter(codePoint: UInt32)
        case other
    }

    /// 1-based line number, nil when the problem is not tied to a line.
    public var line: Int?
    /// English text; map `code` to a localized string where one exists.
    public var message: String
    public var code: Code

    public init(line: Int? = nil, message: String, code: Code = .other) {
        self.line = line
        self.message = message
        self.code = code
    }

    public var errorDescription: String? {
        line.map { "Line \($0): \(message)" } ?? message
    }
}

/// A tunnel read from wg-quick text, with what the text said that the tunnel cannot carry.
public struct WgQuickImport: Equatable, Sendable {
    public var config: TunnelConfig
    /// Things in the text that were ignored or will not be honoured: unrecognised keys,
    /// repeated keys, `Table`, script hooks, `FwMark`, `SaveConfig`. All have `.warning` severity.
    public var notes: [ConfigIssue]

    public init(config: TunnelConfig, notes: [ConfigIssue] = []) {
        self.config = config
        self.notes = notes
    }
}

extension TunnelConfig {
    /// Parses wg-quick text.
    ///
    /// This drops the import notes; use `parse(wgQuick:name:)` or `importCheck` to see them.
    public init(wgQuick text: String, name: String) throws(WgQuickError) {
        self = try WgQuickParser.parse(text, name: name).config
    }

    /// Parses wg-quick text, keeping the notes about what was ignored.
    public static func parse(wgQuick text: String, name: String) throws(WgQuickError) -> WgQuickImport {
        try WgQuickParser.parse(text, name: name)
    }

    /// wg-quick text that parses back to an equal config (the name is not part of the text).
    public var wgQuickText: String { text(key: \.base64, encryptedDNS: \.text) }

    /// `wgQuickText` with every key (private, public and preshared) and the name of a custom
    /// encrypted DNS server replaced by "(redacted)".
    public var redactedWgQuickText: String {
        text(key: { _ in Redactor.placeholder }, encryptedDNS: \.redactedText)
    }

    private func text(key: (WGKey) -> String, encryptedDNS: (EncryptedDNS) -> String) -> String {
        var lines = ["[Interface]", "PrivateKey = \(key(interface.privateKey))"]
        if !interface.addresses.isEmpty {
            lines.append("Address = " + interface.addresses.map(\.description).joined(separator: ", "))
        }
        if let port = interface.listenPort { lines.append("ListenPort = \(port)") }
        if let mtu = interface.mtu { lines.append("MTU = \(mtu)") }
        let dns = interface.dnsServers + interface.dnsSearchDomains
        if !dns.isEmpty { lines.append("DNS = " + dns.joined(separator: ", ")) }
        if let encrypted = interface.encryptedDNS {
            lines.append(WgQuickSyntax.directive("EncryptedDNS", encryptedDNS(encrypted)))
        }
        if !interface.dnsMatchDomains.isEmpty {
            lines.append(WgQuickSyntax.directive("DNSMatchDomains", interface.dnsMatchDomains.joined(separator: ", ")))
        }

        for peer in peers {
            lines.append("")
            lines.append("[Peer]")
            lines.append("PublicKey = \(key(peer.publicKey))")
            if let psk = peer.presharedKey { lines.append("PresharedKey = \(key(psk))") }
            if !peer.allowedIPs.isEmpty {
                lines.append("AllowedIPs = " + peer.allowedIPs.map(\.description).joined(separator: ", "))
            }
            if let endpoint = peer.endpoint { lines.append("Endpoint = \(endpoint.description)") }
            if let keepalive = peer.persistentKeepalive { lines.append("PersistentKeepalive = \(keepalive)") }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// How the parser reads wg-quick text, for code that rebuilds the text from parts (such as
/// a form editor) and must see sections, settings and comments exactly where the parser does.
public enum WgQuickSyntax {
    public struct Line: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            /// Nothing but spaces, tabs and a comment.
            case blank
            /// "[name]", with the name trimmed and as written.
            case section(name: String)
            /// "name = value", both trimmed and as written, without the comment. Split at the
            /// first "=", so the value keeps a base64 key's padding. The name may be empty.
            case setting(name: String, value: String)
            /// "#Oxtun: name = value": a setting wg-quick has no key for, in a comment so that
            /// wg-quick skips it. Both parts as in `setting`; the name is empty when there is no "=".
            case directive(name: String, value: String)
            /// Anything else; the parser rejects it.
            case malformed
        }

        /// The line as written, without its line break.
        public var text: String
        public var kind: Kind

        /// The section or setting name folded the way the parser matches names: A-Z
        /// lowercased and nothing else, so a look-alike such as U+212A (Kelvin) never
        /// spells "privatekey". Compare it with "interface", "peer", "allowedips", ...
        /// A directive's name follows a "#", which no setting's can: "#encrypteddns".
        public var key: String? {
            switch kind {
            case .section(let name), .setting(let name, _): ASCII.lowercased(name)
            case .directive(let name, _): "#" + ASCII.lowercased(name)
            case .blank, .malformed: nil
            }
        }
    }

    /// The lines of `text`, split on LF, CRLF and CR only (Unicode's other line breaks,
    /// VT, FF, NEL, U+2028 and U+2029, do not end a comment). A leading BOM is dropped.
    /// "#" starts a comment anywhere on a line, except in a directive's "#Oxtun:" marker.
    public static func lines(of text: String) -> [Line] {
        scalarLines(of: text).map { scalars in
            Line(text: string(scalars[...]), kind: classify(scalars[...]).kind)
        }
    }

    /// The entries of an Address, AllowedIPs or DNS value. wg-quick turns commas into
    /// spaces and word-splits, so both separate entries; an empty value is an empty list.
    public static func listItems(_ value: String) -> [String] {
        value.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" }).map(String.init)
    }

    /// The line for a directive, as `lines(of:)` reads it.
    public static func directive(_ name: String, _ value: String) -> String { "#Oxtun: \(name) = \(value)" }

    typealias Scalars = ArraySlice<Unicode.Scalar>

    static func scalarLines(of text: String) -> [[Unicode.Scalar]] {
        var lines: [[Unicode.Scalar]] = [[]]
        var afterCR = false
        var isFirst = true
        for scalar in text.unicodeScalars {
            defer { isFirst = false }
            if isFirst, scalar == "\u{FEFF}" { continue }
            if scalar == "\n" {
                if !afterCR { lines.append([]) }
                afterCR = false
            } else if scalar == "\r" {
                lines.append([])
                afterCR = true
            } else {
                lines[lines.count - 1].append(scalar)
                afterCR = false
            }
        }
        return lines
    }

    /// `content` is the line without its comment and surrounding spaces and tabs.
    static func classify(_ raw: Scalars) -> (content: Scalars, kind: Line.Kind) {
        if let directive = directiveContent(raw) {
            let line = trimmed(directive.prefix { $0 != "#" })
            guard let equals = line.firstIndex(of: "=") else { return (line, .directive(name: "", value: "")) }
            return (line, .directive(name: string(trimmed(line[..<equals])), value: string(trimmed(line[line.index(after: equals)...]))))
        }
        var line = raw
        if let comment = line.firstIndex(of: "#") { line = line[..<comment] }
        line = trimmed(line)
        if line.isEmpty { return (line, .blank) }
        if line.first == "[" {
            guard line.last == "]", line.count >= 2 else { return (line, .malformed) }
            return (line, .section(name: string(trimmed(line.dropFirst().dropLast()))))
        }
        guard let equals = line.firstIndex(of: "=") else { return (line, .malformed) }
        return (line, .setting(name: string(trimmed(line[..<equals])), value: string(trimmed(line[line.index(after: equals)...]))))
    }

    /// What follows "#Oxtun:" at the start of a line; case and spaces around the "#" do not matter.
    /// Read this loosely on purpose: a line that only looks like a directive must not pass for a comment.
    private static func directiveContent(_ raw: Scalars) -> Scalars? {
        let line = trimmed(raw)
        guard line.first == "#" else { return nil }
        let rest = trimmed(line.dropFirst())
        let marker = "oxtun:"
        guard ASCII.lowercased(string(rest.prefix(marker.count))) == marker else { return nil }
        return rest.dropFirst(marker.count)
    }

    private static func trimmed(_ scalars: Scalars) -> Scalars {
        var result = scalars
        while let first = result.first, first == " " || first == "\t" { result.removeFirst() }
        while let last = result.last, last == " " || last == "\t" { result.removeLast() }
        return result
    }

    private static func string(_ scalars: Scalars) -> String {
        String(String.UnicodeScalarView(scalars))
    }
}

/// Follows wg-quick (darwin.bash) and wg(8) (config.c): "#" starts a comment anywhere on
/// a line and ";" means nothing; keys and section names match without regard to ASCII case.
struct WgQuickParser {
    private static let interfaceKeys = [
        "privatekey": "PrivateKey", "address": "Address", "listenport": "ListenPort", "mtu": "MTU", "dns": "DNS",
        "table": "Table", "preup": "PreUp", "postup": "PostUp", "predown": "PreDown", "postdown": "PostDown",
        "saveconfig": "SaveConfig", "fwmark": "FwMark",
    ]
    private static let peerKeys = [
        "publickey": "PublicKey", "presharedkey": "PresharedKey", "endpoint": "Endpoint",
        "allowedips": "AllowedIPs", "persistentkeepalive": "PersistentKeepalive",
    ]
    /// Settings wg-quick has no key for, all in [Interface]. See docs/ARCHITECTURE.md, "Directives".
    private static let directives = ["encrypteddns": "EncryptedDNS", "dnsmatchdomains": "DNSMatchDomains"]
    private static let hookOrder = ["PreUp", "PostUp", "PreDown", "PostDown"]

    private struct InterfaceDraft {
        var headerLine: Int
        var seen: Set<String> = []
        var privateKey: WGKey?
        var addresses: [IPCIDR] = []
        var listenPort: UInt16?
        var mtu: UInt16?
        var dnsServers: [String] = []
        var dnsSearchDomains: [String] = []
        var encryptedDNS: EncryptedDNS?
        var dnsMatchDomains: [String] = []
    }

    private struct PeerDraft {
        var headerLine: Int
        var seen: Set<String> = []
        var publicKey: WGKey?
        var presharedKey: WGKey?
        var endpoint: Endpoint?
        var allowedIPs: [IPCIDR] = []
        var persistentKeepalive: UInt16?
    }

    private enum Section { case none, interface, peer }

    private var interface: InterfaceDraft?
    private var peers: [PeerDraft] = []
    private var section = Section.none
    private var notes: [ConfigIssue] = []
    private var hooks = Set<String>()
    private var table: (value: String, line: Int)?
    private var fwMarkLine: Int?
    private var saveConfigLine: Int?

    static func parse(_ text: String, name: String) throws(WgQuickError) -> WgQuickImport {
        var parser = WgQuickParser()
        for (offset, line) in WgQuickSyntax.scalarLines(of: text).enumerated() {
            try parser.consume(line[...], number: offset + 1)
        }
        return try parser.finish(name: name)
    }

    private mutating func consume(_ raw: ArraySlice<Unicode.Scalar>, number: Int) throws(WgQuickError) {
        let (line, kind) = WgQuickSyntax.classify(raw)

        // Checked after the comment is gone: only what we act on has to be clean.
        if let bad = line.first(where: TextSafety.isForbidden) {
            let hex = String(bad.value, radix: 16, uppercase: true)
            throw WgQuickError(line: number, message: "The line contains a control or invisible character (U+\(hex)), which is not allowed in a configuration.",
                               code: .forbiddenCharacter(codePoint: bad.value))
        }

        let keyName: String
        let value: String
        switch kind {
        case .blank:
            return
        case .malformed where line.first == "[":
            throw WgQuickError(line: number, message: "Section header is missing its closing ']'.", code: .unterminatedSectionHeader)
        case .malformed:
            throw WgQuickError(line: number, message: "Expected a 'Key = value' line.", code: .notKeyValue)
        case .section(let title):
            switch ASCII.lowercased(title) {
            case "interface":
                if interface == nil {
                    interface = InterfaceDraft(headerLine: number)
                } else {
                    note("import.repeated-interface.\(number)", .repeatedInterfaceSection, line: number,
                         "There is more than one [Interface] section (line \(number)); their settings were merged, with later values replacing earlier ones.")
                }
                section = .interface
            case "peer":
                peers.append(PeerDraft(headerLine: number))
                section = .peer
            default:
                let shown = Quoting.value(title)
                throw WgQuickError(line: number, message: "Unknown section [\(shown)]; expected [Interface] or [Peer].",
                                   code: .unknownSection(name: shown))
            }
            return
        case .directive(let name, let value):
            try applyDirective(name: name, value: value, line: number)
            return
        case .setting(let name, let text):
            keyName = name
            value = text
        }
        let key = ASCII.lowercased(keyName)
        guard !key.isEmpty else {
            throw WgQuickError(line: number, message: "The line starts with '=' and has no key name.", code: .missingKeyName)
        }

        switch section {
        case .none:
            let shown = WgQuickParser.interfaceKeys[key] ?? WgQuickParser.peerKeys[key]
                ?? Quoting.keyName(keyName, valueIsEmpty: value.isEmpty)
            throw WgQuickError(line: number, message: "'\(shown)' appears before any [Interface] or [Peer] section.",
                               code: .keyOutsideSection(key: shown))
        case .interface:
            try applyToInterface(key: key, keyName: keyName, value: value, line: number)
        case .peer:
            try applyToPeer(key: key, keyName: keyName, value: value, line: number)
        }
    }

    private mutating func applyToInterface(key: String, keyName: String, value: String, line: Int) throws(WgQuickError) {
        // `interface` is set whenever the section is .interface. Taken out while it changes,
        // so appending to its lists does not copy them.
        guard var draft = interface.take() else { return }
        defer { interface = draft }

        guard let name = WgQuickParser.interfaceKeys[key] else {
            if let peerKey = WgQuickParser.peerKeys[key] {
                throw WgQuickError(line: line, message: "'\(peerKey)' belongs in a [Peer] section, not in [Interface].",
                                   code: .keyInWrongSection(key: peerKey, expected: .peer))
            }
            noteIgnoredKey(keyName, valueIsEmpty: value.isEmpty, line: line)
            return
        }

        switch key {
        case "privatekey":
            noteIfRepeated(key, name, in: &draft.seen, line: line)
            draft.privateKey = try WgQuickParser.parseKey(value, name: name, line: line)
        case "address":
            for item in WgQuickSyntax.listItems(value) {
                draft.addresses.append(try parseAddress(item, line: line))
            }
        case "listenport":
            noteIfRepeated(key, name, in: &draft.seen, line: line)
            let port = try WgQuickParser.parseNumber(value, name: name, range: 0...65535, line: line)
            // 0 means "pick a port", which is what nil means too.
            draft.listenPort = port == 0 ? nil : port
        case "mtu":
            noteIfRepeated(key, name, in: &draft.seen, line: line)
            // wg-quick stores the value and tests it with [[ -n $MTU ]], so empty means unset;
            // 0 is "automatic" in the Windows client's configs.
            if value.isEmpty || value == "0" {
                draft.mtu = nil
            } else {
                let range = Int(NetworkPlan.mtuRange.lowerBound)...Int(NetworkPlan.mtuRange.upperBound)
                draft.mtu = try WgQuickParser.parseNumber(value, name: name, range: range, line: line)
            }
        case "dns":
            for item in WgQuickSyntax.listItems(value) {
                if IPCIDR.isIPLiteral(item) {
                    draft.dnsServers.append(item)
                } else if !Hostname.isDigitsAndDots(item), !item.contains(":"), Hostname.isValid(item) {
                    draft.dnsSearchDomains.append(item)
                } else if Endpoint.isIPv6Literal(item) {
                    // Scoped ("fe80::53%en0"): it names a physical link, which the tunnel's resolver cannot use.
                    let shown = Quoting.value(item)
                    throw WgQuickError(line: line, message: "DNS server '\(shown)' has a zone ('%'), which a tunnel's DNS server cannot use; remove the zone or the server.",
                                       code: .invalidDNS(value: shown))
                } else {
                    let shown = Quoting.value(item)
                    throw WgQuickError(line: line, message: "DNS entry '\(shown)' is neither an IP address nor a search domain.",
                                       code: .invalidDNS(value: shown))
                }
            }
        case "table":
            table = (value, line)
        case "preup", "postup", "predown", "postdown":
            // The command itself is never kept or shown: hooks often embed credentials.
            hooks.insert(name)
        case "saveconfig":
            saveConfigLine = line
        case "fwmark":
            fwMarkLine = line
        default:
            break
        }
    }

    /// Every problem is an error: a directive skipped here would, for encrypted DNS, mean
    /// lookups in plain text that the user believes are encrypted.
    private mutating func applyDirective(name: String, value: String, line: Int) throws(WgQuickError) {
        let key = ASCII.lowercased(name)
        guard let shown = WgQuickParser.directives[key] else {
            let quoted = Quoting.keyName(name, valueIsEmpty: value.isEmpty)
            throw WgQuickError(line: line, message: "'\(quoted)' after #Oxtun: is not a setting this version of \(OxtunProduct.name) knows; expected '#Oxtun: Name = value'.",
                               code: .unknownDirective(name: quoted))
        }
        guard section == .interface, var draft = interface.take() else {
            throw WgQuickError(line: line, message: "'\(shown)' belongs in the [Interface] section.",
                               code: .keyInWrongSection(key: shown, expected: .interface))
        }
        defer { interface = draft }
        let items = WgQuickSyntax.listItems(value)
        guard !items.isEmpty else {
            throw WgQuickError(line: line, message: "\(shown) has no value.", code: .missingValue(key: shown))
        }

        switch key {
        case "encrypteddns":
            noteIfRepeated("#" + key, shown, in: &draft.seen, line: line)
            do {
                draft.encryptedDNS = try EncryptedDNS(value)
            } catch {
                throw WgQuickError(line: line, message: WgQuickParser.message(error), code: .invalidEncryptedDNS(error))
            }
        case "dnsmatchdomains":
            for item in items {
                let domain = item.hasSuffix(".") ? String(item.dropLast()) : item
                guard Hostname.isValid(domain), !Hostname.isDigitsAndDots(domain) else {
                    let quoted = Quoting.value(item)
                    throw WgQuickError(line: line, message: "DNSMatchDomains entry '\(quoted)' is not a domain; expected a form like corp.example.com, which includes its subdomains.",
                                       code: .invalidMatchDomain(value: quoted))
                }
                draft.dnsMatchDomains.append(domain)
            }
        default:
            break
        }
    }

    private static func message(_ problem: EncryptedDNS.Problem) -> String {
        switch problem {
        case .missing: "EncryptedDNS has no value."
        case .notAServer: "EncryptedDNS is not an encrypted DNS server; expected https://host/path, or tls:// and a host name."
        case .missingPath: "EncryptedDNS names no path; add the one the provider gives, for example https://dns.example.com/dns-query."
        case .notAnAddress: "Only the server's IP addresses can follow the server in EncryptedDNS."
        }
    }

    private mutating func applyToPeer(key: String, keyName: String, value: String, line: Int) throws(WgQuickError) {
        guard let name = WgQuickParser.peerKeys[key] else {
            if let interfaceKey = WgQuickParser.interfaceKeys[key] {
                throw WgQuickError(line: line, message: "'\(interfaceKey)' belongs in the [Interface] section, not in [Peer].",
                                   code: .keyInWrongSection(key: interfaceKey, expected: .interface))
            }
            noteIgnoredKey(keyName, valueIsEmpty: value.isEmpty, line: line)
            return
        }

        // Taken out while it changes, so appending to its lists does not copy them.
        var draft = peers.removeLast()
        defer { peers.append(draft) }

        switch key {
        case "publickey":
            noteIfRepeated(key, name, in: &draft.seen, line: line)
            draft.publicKey = try WgQuickParser.parseKey(value, name: name, line: line)
        case "presharedkey":
            noteIfRepeated(key, name, in: &draft.seen, line: line)
            draft.presharedKey = try WgQuickParser.parseKey(value, name: name, line: line)
        case "endpoint":
            noteIfRepeated(key, name, in: &draft.seen, line: line)
            guard !value.isEmpty else {
                throw WgQuickError(line: line, message: "Endpoint has no value.", code: .missingValue(key: name))
            }
            guard let endpoint = Endpoint(value) else {
                let shown = Quoting.value(value)
                throw WgQuickError(line: line, message: "Endpoint '\(shown)' is not valid; expected host:port, 1.2.3.4:port or [ipv6]:port with a port up to 65535.",
                                   code: .invalidEndpoint(value: shown))
            }
            draft.endpoint = endpoint
        case "allowedips":
            for item in WgQuickSyntax.listItems(value) {
                if item.contains("%") {
                    let shown = Quoting.value(item)
                    throw WgQuickError(line: line, message: "AllowedIPs entry '\(shown)' has an IPv6 zone ('%'), which is not allowed in AllowedIPs; remove the zone.",
                                       code: .zoneInAllowedIP(value: shown))
                }
                guard let cidr = IPCIDR(item) else {
                    let shown = Quoting.value(item)
                    throw WgQuickError(line: line, message: "AllowedIPs entry '\(shown)' is not a valid IP address or CIDR (for example 10.0.0.0/24 or ::/0).",
                                       code: .invalidAllowedIP(value: shown))
                }
                draft.allowedIPs.append(cidr)
            }
        case "persistentkeepalive":
            noteIfRepeated(key, name, in: &draft.seen, line: line)
            if ASCII.lowercased(value) == "off" {
                draft.persistentKeepalive = nil
            } else {
                let seconds = try WgQuickParser.parseNumber(value, name: name, range: 0...65535, line: line, hint: " or 'off'")
                draft.persistentKeepalive = seconds == 0 ? nil : seconds
            }
        default:
            break
        }
    }

    private mutating func finish(name: String) throws(WgQuickError) -> WgQuickImport {
        guard let interface else {
            throw WgQuickError(line: nil, message: "The configuration has no [Interface] section.", code: .missingInterfaceSection)
        }
        guard let privateKey = interface.privateKey else {
            throw WgQuickError(line: interface.headerLine, message: "The [Interface] section has no PrivateKey.", code: .missingPrivateKey)
        }
        var peerConfigs: [PeerConfig] = []
        for peer in peers {
            guard let publicKey = peer.publicKey else {
                throw WgQuickError(line: peer.headerLine, message: "This [Peer] section has no PublicKey.", code: .missingPublicKey)
            }
            peerConfigs.append(PeerConfig(publicKey: publicKey, presharedKey: peer.presharedKey, endpoint: peer.endpoint,
                                          allowedIPs: peer.allowedIPs, persistentKeepalive: peer.persistentKeepalive))
        }

        // What will behave differently from wg-quick goes first.
        var leading: [ConfigIssue] = []
        if let table {
            switch ASCII.lowercased(table.value) {
            case "", "auto", "main":
                break
            case "off":
                leading.append(ConfigIssue(
                    id: "import.table", severity: .warning,
                    message: "This configuration sets Table = off, which \(OxtunProduct.name) does not support: routes for AllowedIPs will be installed.",
                    code: .tableOff, line: table.line))
            default:
                let shown = Quoting.value(table.value)
                leading.append(ConfigIssue(
                    id: "import.table", severity: .warning,
                    message: "This configuration sets Table = \(shown), which \(OxtunProduct.name) does not support: routes for AllowedIPs will be installed in the main routing table.",
                    code: .customTable(value: shown), line: table.line))
            }
        }
        let present = WgQuickParser.hookOrder.filter(hooks.contains)
        if !present.isEmpty {
            leading.append(ConfigIssue(
                id: "import.hooks", severity: .warning,
                message: "This configuration has \(present.joined(separator: ", ")) commands. \(OxtunProduct.name) does not run them, so anything they set up, such as firewall or kill-switch rules, will be missing.",
                code: .hooksNotRun(hooks: present)))
        }
        if let fwMarkLine {
            note("import.fwmark", .fwMarkIgnored, line: fwMarkLine, "FwMark has no effect on macOS and was ignored.")
        }
        if let saveConfigLine {
            note("import.saveconfig", .saveConfigIgnored, line: saveConfigLine, "SaveConfig is not supported and was ignored.")
        }

        let config = TunnelConfig(
            name: name,
            interface: InterfaceConfig(privateKey: privateKey, addresses: interface.addresses,
                                       listenPort: interface.listenPort, mtu: interface.mtu,
                                       dnsServers: interface.dnsServers, dnsSearchDomains: interface.dnsSearchDomains,
                                       encryptedDNS: interface.encryptedDNS, dnsMatchDomains: interface.dnsMatchDomains),
            peers: peerConfigs)
        return WgQuickImport(config: config, notes: leading + notes)
    }

    // MARK: Notes

    private mutating func note(_ id: String, _ code: ConfigIssue.Code, line: Int?, _ message: String) {
        notes.append(ConfigIssue(id: id, severity: .warning, message: message, code: code, line: line))
    }

    private mutating func noteIgnoredKey(_ keyName: String, valueIsEmpty: Bool, line: Int) {
        let shown = Quoting.keyName(keyName, valueIsEmpty: valueIsEmpty)
        note("import.ignored-key.\(line)", .ignoredKey(key: shown), line: line,
             "Ignored: \(shown) on line \(line) is not a setting \(OxtunProduct.name) understands.")
    }

    /// wg keeps the last value of a repeated key; so do we, but say so.
    private mutating func noteIfRepeated(_ key: String, _ name: String, in seen: inout Set<String>, line: Int) {
        guard !seen.insert(key).inserted else { return }
        note("import.repeated-key.\(line)", .repeatedKey(key: name), line: line,
             "\(name) is set more than once; the value on line \(line) replaces the earlier one.")
    }

    // MARK: Values

    /// An interface address. A zone ("fe80::1%en0/64") is dropped with a note: the address
    /// goes on the tunnel interface itself, so there is nothing for a zone to select.
    private mutating func parseAddress(_ item: String, line: Int) throws(WgQuickError) -> IPCIDR {
        if let cidr = IPCIDR(item) { return cidr }
        if let percent = item.firstIndex(of: "%") {
            let rest = item[item.index(after: percent)...]
            let slash = rest.firstIndex(of: "/")
            let zone = String(slash.map { rest[..<$0] } ?? rest)
            let unzoned = String(item[..<percent]) + String(slash.map { rest[$0...] } ?? "")
            if Endpoint.isValidZone(zone), let cidr = IPCIDR(unzoned), cidr.family == .v6 {
                let shown = Quoting.value(item)
                note("import.address-zone.\(line).\(notes.count)", .addressZoneDropped(address: shown), line: line,
                     "The zone in Address '\(shown)' was dropped; \(cidr) is used.")
                return cidr
            }
        }
        let shown = Quoting.value(item)
        throw WgQuickError(line: line, message: "Address '\(shown)' is not a valid IP address or CIDR (for example 10.0.0.2/32 or fd00::2/128).",
                           code: .invalidAddress(value: shown))
    }

    // The value is never echoed: a mistyped private key is still mostly a private key.
    private static func parseKey(_ value: String, name: String, line: Int) throws(WgQuickError) -> WGKey {
        guard !value.isEmpty else {
            throw WgQuickError(line: line, message: "\(name) has no value.", code: .missingValue(key: name))
        }
        guard let key = WGKey(base64: value) else {
            if value.contains("-") || value.contains("_") {
                throw WgQuickError(line: line, message: "\(name) uses URL-safe base64 ('-' and '_'); WireGuard keys use '+' and '/'. Copy the key again from its source.",
                                   code: .urlSafeKey(key: name))
            }
            throw WgQuickError(line: line, message: "\(name) is not a valid WireGuard key; expected 44 base64 characters ending in '='.",
                               code: .invalidKey(key: name))
        }
        // Foundation ignores stray bits in the last character; wg does not, and silently
        // storing a different string than the user's would hide a damaged key.
        guard key.base64 == value else {
            throw WgQuickError(line: line, message: "\(name) is not a correctly encoded WireGuard key; it may be damaged or truncated. Copy the key again from its source.",
                               code: .nonCanonicalKey(key: name))
        }
        return key
    }

    private static func parseNumber(_ value: String, name: String, range: ClosedRange<Int>, line: Int,
                                    hint: String = "") throws(WgQuickError) -> UInt16 {
        guard !value.isEmpty else {
            throw WgQuickError(line: line, message: "\(name) has no value.", code: .missingValue(key: name))
        }
        guard let number = ASCII.decimal(value), range.contains(number) else {
            let shown = Quoting.value(value)
            throw WgQuickError(line: line, message: "\(name) '\(shown)' is not valid; expected a number from \(range.lowerBound) to \(range.upperBound)\(hint).",
                               code: .invalidNumber(key: name, value: shown, minimum: range.lowerBound, maximum: range.upperBound))
        }
        return UInt16(number)
    }
}
