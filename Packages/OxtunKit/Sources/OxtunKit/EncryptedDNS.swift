import Foundation

/// An encrypted DNS resolver for a tunnel: the `EncryptedDNS` directive.
///
/// Written as the server, then optionally its IP addresses:
/// `https://dns.example.com/dns-query, 192.0.2.53` (DNS over HTTPS) or
/// `tls://dns.example.com, 192.0.2.53` (DNS over TLS).
///
/// Treat a custom server as a secret: providers put a customer's identifier in the path or
/// in a host name label. `description`, `redactedText` and every error leave it out.
public struct EncryptedDNS: Hashable, Sendable, CustomStringConvertible {
    public enum Server: Hashable, Sendable {
        /// DNS over HTTPS: a complete https URL without user, query or fragment.
        case https(URL)
        /// DNS over TLS on port 853: the host name, also checked against the certificate.
        case tls(String)
    }

    /// Why the text is not an encrypted DNS server. Carries no part of the text.
    public enum Problem: Error, Equatable, Sendable {
        case missing
        /// Neither https:// with a plain URL nor tls:// with only a host name.
        case notAServer
        /// An https address that names only the host.
        case missingPath
        /// Something other than IP addresses follows the server.
        case notAnAddress
    }

    public let server: Server
    /// The server's own IP addresses, for `NEDNSSettings.servers`. Empty when unknown.
    public let addresses: [String]

    public init(_ text: String) throws(Problem) {
        let items = WgQuickSyntax.listItems(text)
        guard let first = items.first else { throw .missing }
        server = try EncryptedDNS.server(first)
        let listed = items.dropFirst()
        guard listed.allSatisfy(IPCIDR.isIPLiteral) else { throw .notAnAddress }
        if listed.isEmpty, case .https(let url) = server, let host = EncryptedDNS.literalHost(url) {
            addresses = [host]
        } else {
            addresses = Array(listed)
        }
    }

    /// The directive's value. Parses back to an equal server.
    public var text: String { ([serverText] + addresses).joined(separator: ", ") }

    /// `text`, with the server hidden unless it is one of the public `presets`.
    public var redactedText: String {
        if EncryptedDNS.presets.contains(where: { $0.dns.server == server }) { return text }
        let scheme = switch server {
        case .https: "https://"
        case .tls: "tls://"
        }
        return ([scheme + Redactor.placeholder] + addresses).joined(separator: ", ")
    }

    public var description: String { "EncryptedDNS(\(redactedText))" }

    private var serverText: String {
        switch server {
        case .https(let url): url.absoluteString
        case .tls(let host): "tls://" + host
        }
    }

    private static func server(_ text: String) throws(Problem) -> Server {
        let folded = ASCII.lowercased(text)
        if folded.hasPrefix("tls://") {
            let host = String(folded.dropFirst("tls://".count))
            guard isHostname(host) else { throw .notAServer }
            return .tls(host)
        }
        // "{" would start a URI template variable, which the system's resolver takes no part in.
        guard folded.hasPrefix("https://"), text.unicodeScalars.allSatisfy({ $0.isASCII }),
              let parts = URLComponents(string: text, encodingInvalidCharacters: false),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              let url = parts.url, let host = parts.host,
              literalHost(url) != nil || isHostname(host) else { throw .notAServer }
        guard !parts.path.isEmpty else { throw .missingPath }
        return .https(url)
    }

    private static func isHostname(_ host: String) -> Bool {
        Hostname.isValid(host) && !Hostname.isDigitsAndDots(host)
    }

    /// The URL's host when it is an IP address, without brackets.
    private static func literalHost(_ url: URL) -> String? {
        guard let host = url.host(percentEncoded: false) else { return nil }
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return IPCIDR.isIPLiteral(bare) ? bare : nil
    }
}

extension EncryptedDNS {
    /// A public resolver offered by name.
    public struct Preset: Identifiable, Hashable, Sendable {
        public let id: String
        /// A brand name, not translated.
        public let name: String
        public let dns: EncryptedDNS
    }

    /// Every name and address is from the provider's own documentation (read 2026-12-24):
    /// - Cloudflare: https://developers.cloudflare.com/1.1.1.1/encryption/dns-over-https/make-api-requests/
    ///   and https://developers.cloudflare.com/1.1.1.1/ip-addresses/. Of the two names documented,
    ///   one.one.one.one resolves to the listed addresses; cloudflare-dns.com resolves to others,
    ///   which AllowedIPs written for 1.1.1.1 would not cover.
    /// - Quad9: https://quad9.net/service/service-addresses-and-features/ (the recommended service)
    /// - Google: https://developers.google.com/speed/public-dns/docs/doh
    ///   and https://developers.google.com/speed/public-dns/docs/using
    ///
    /// Mullvad is left out on purpose: it ended its public encrypted DNS on 2026-11-02, see
    /// https://mullvad.net/en/help/dns-over-https-and-dns-over-tls. With no plaintext fallback, a
    /// resolver that is gone would stop every lookup.
    public static let presets: [Preset] = [
        preset("cloudflare", "Cloudflare", "https://one.one.one.one/dns-query",
               "1.1.1.1", "1.0.0.1", "2606:4700:4700::1111", "2606:4700:4700::1001"),
        preset("quad9", "Quad9", "https://dns.quad9.net/dns-query",
               "9.9.9.9", "149.112.112.112", "2620:fe::fe", "2620:fe::9"),
        preset("google", "Google", "https://dns.google/dns-query",
               "8.8.8.8", "8.8.4.4", "2001:4860:4860::8888", "2001:4860:4860::8844"),
    ]

    private static func preset(_ id: String, _ name: String, _ server: String, _ addresses: String...) -> Preset {
        guard let dns = try? EncryptedDNS(([server] + addresses).joined(separator: ", ")) else {
            preconditionFailure("the \(id) preset does not parse")
        }
        return Preset(id: id, name: name, dns: dns)
    }
}
