import Foundation
import OxtunKit

// The kit reports problems as codes with English text. These are the user's-language wordings;
// a code the app does not know yet falls back to the kit's text.

extension ConfigIssue {
    /// The finding in the user's language, with its line when it has one.
    var localizedText: String {
        let text = Self.text(for: code) ?? message
        guard let line else { return text }
        return String(localized: "Line \(line): \(text)",
                      comment: "A problem in a configuration file, in the editor footer, the tunnel\u{2019}s notice and after an import. The first placeholder is a line number, the second describes the problem in a full sentence.")
    }

    private static func family(_ family: IPCIDR.Family) -> String {
        family == .v4 ? "IPv4" : "IPv6"
    }

    private static func text(for code: Code) -> String? {
        switch code {
        case .noAddress:
            String(localized: "The interface has no address. Add one under Addresses.")
        case .mtuOutOfRange(let mtu):
            String(localized: "MTU \(String(mtu)) is out of range. Use a value from 68 to 4064; 1420 is the usual choice.")
        case .mtuBelowIPv6Minimum(let mtu):
            String(localized: "MTU \(String(mtu)) is below 1280, the minimum for IPv6, and the interface has an IPv6 address. Raise the MTU to at least 1280 or remove the IPv6 address.")
        case .noPeers:
            String(localized: "There is no peer, so there is nothing to connect to. Add a peer.")
        case .peerHasOwnKey(let peer):
            String(localized: "Peer \(peer) has this interface\u{2019}s own public key. Enter the other side\u{2019}s public key.")
        case .peerHasNoAllowedIPs(let peer):
            String(localized: "Peer \(peer) has no Allowed IPs, so no traffic will be sent to it.")
        case .peerHasNoEndpoint(let peer):
            String(localized: "Peer \(peer) has no endpoint and the interface has no listen port, so neither side can start the connection.")
        case .peerEndpointPortZero(let peer):
            String(localized: "Peer \(peer)\u{2019}s endpoint uses port 0. Enter the port the peer listens on.")
        case .duplicatePeerKey(let peer, let firstPeer):
            String(localized: "Peer \(peer) has the same public key as peer \(firstPeer). Each peer needs its own key.")
        case .allowedIPsRepeated(let route, let peers):
            String(localized: "\(route.description) is in the Allowed IPs of peers \(peers.map(String.init).formatted(.list(type: .and))). Only peer \(peers.last ?? 0) will receive that traffic.",
                   comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. The first placeholder is a network such as 10.0.0.0/16, the second a list of peer positions such as \u{201C}1 and 2\u{201D}, the third one peer position. Positions start at 1.")
        case .allowedIPsNested(let inner, let innerPeer, let outer, let outerPeer):
            String(localized: "\(inner.description) of peer \(innerPeer) lies inside \(outer.description) of peer \(outerPeer). Traffic for \(inner.description) goes to peer \(innerPeer).",
                   comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. In order: a network such as 10.0.0.0/24, a peer\u{2019}s position, a wider network such as 10.0.0.0/16, another peer\u{2019}s position, the first network again, the first peer\u{2019}s position. Positions start at 1.")
        case .overlapsNotAllListed(let listed, let total):
            String(localized: "\(total) Allowed IPs overlaps were found; the first \(listed) are shown.")
        case .defaultRouteWithoutAddress(let family):
            String(localized: "All \(Self.family(family)) traffic is routed into the tunnel, but the interface has no \(Self.family(family)) address, so \(Self.family(family)) will not work while the tunnel is connected.",
                   comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. All three placeholders are the same: IPv4 or IPv6.")
        case .routesWithoutAddress(let family, let count):
            String(localized: "\(count) \(Self.family(family)) routes go into the tunnel, but the interface has no \(Self.family(family)) address, so that traffic will not get through.",
                   comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. The first placeholder is how many routes; the second and third are both IPv4 or both IPv6.")
        case .routeOverlapsLocalNetwork(let route, let local):
            String(localized: "Tunnel route \(route.description) overlaps the network \(local.description) this Mac is on. Traffic for addresses in both may go to the wrong one while you are here.")
        case .addressOverlapsLocalNetwork(let address, let local):
            String(localized: "The tunnel address \(address.description) overlaps the network \(local.description) this Mac is on.")
        case .dnsAppliesToAllDomains:
            String(localized: "The DNS servers will be used for all lookups while the tunnel is up. Add search domains to use them only for those domains.")
        case .encryptedDNSReplacesServers:
            String(localized: "Encrypted DNS is used instead of this configuration\u{2019}s DNS servers. Names only those servers know will not be found.")
        case .encryptedDNSWithoutAddresses:
            String(localized: "The encrypted DNS server has no IP address listed, so its name may be looked up without encryption. Add its IP addresses after it.")
        case .encryptedDNSOutsideTunnel:
            String(localized: "The encrypted DNS server is not fully covered by Allowed IPs, so lookups may reach it outside the tunnel. They are still encrypted.")
        case .matchDomainsWithoutDNS:
            String(localized: "DNS is limited to some domains, but there is no DNS server. Add one or choose encrypted DNS.")
        case .matchDomainsOnFullTunnel:
            String(localized: "All traffic goes through the tunnel, but its DNS is limited to some domains. Other lookups may go to the network\u{2019}s own DNS servers, outside the tunnel and unencrypted.")
        case .ignoredKey(let key):
            String(localized: "\u{201C}\(key)\u{201D} is not a setting \(OxtunProduct.name) knows and is ignored.", comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. A setting name as written in the file, then the app\u{2019}s name.")
        case .repeatedKey(let key):
            String(localized: "\(key) appears more than once; the values are combined or the last one is used.")
        case .repeatedInterfaceSection:
            String(localized: "There is more than one [Interface] section. They are read as one.",
                   comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. Do not translate [Interface].")
        case .tableOff:
            String(localized: "\u{201C}Table = off\u{201D} has no effect: \(OxtunProduct.name) always adds routes for the Allowed IPs.",
                   comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. Do not translate Table = off. The placeholder is the app\u{2019}s name.")
        case .customTable(let value):
            String(localized: "\u{201C}Table = \(value)\u{201D} has no effect: \(OxtunProduct.name) adds routes to the main routing table.",
                   comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. Do not translate Table. The first placeholder is the value as written, the second the app\u{2019}s name.")
        case .hooksNotRun(let hooks):
            String(localized: "\(OxtunProduct.name) does not run scripts, so these are ignored: \(hooks.formatted(.list(type: .and))).",
                   comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. The first placeholder is the app\u{2019}s name, the second a list of setting names such as \u{201C}PostUp and PreDown\u{201D}, which are not translated.")
        case .fwMarkIgnored:
            String(localized: "FwMark has no effect on macOS and is ignored.", comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. Do not translate FwMark.")
        case .saveConfigIgnored:
            String(localized: "SaveConfig is ignored.", comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. Do not translate SaveConfig.")
        case .addressZoneDropped(let address):
            String(localized: "The zone was removed from the address \(address).",
                   comment: "Problem found in a tunnel\u{2019}s configuration; shown in the editor footer, the tunnel\u{2019}s notice and after an import. The placeholder is an IPv6 address. A zone is the part after % in an IPv6 address.")
        case .syntax(let code):
            WgQuickError.text(for: code)
        case .invalidName(let problem):
            problem.localizedText
        case .other:
            nil
        }
    }
}

extension WgQuickError {
    /// The problem in the user's language, with its line when it has one.
    var localizedText: String {
        let text = Self.text(for: code) ?? message
        guard let line else { return text }
        return String(localized: "Line \(line): \(text)",
                      comment: "A problem in a configuration file, in the editor footer, the tunnel\u{2019}s notice and after an import. The first placeholder is a line number, the second describes the problem in a full sentence.")
    }

    static func text(for code: Code) -> String? {
        switch code {
        case .missingInterfaceSection:
            String(localized: "There is no [Interface] section.", comment: "Reason a configuration file could not be read; shown in the editor footer and when an import fails. Do not translate [Interface].")
        case .missingPrivateKey:
            String(localized: "The interface has no private key.")
        case .missingPublicKey:
            String(localized: "A peer has no public key.")
        case .unterminatedSectionHeader:
            String(localized: "A section name is missing its closing bracket.")
        case .unknownSection(let name):
            String(localized: "\u{201C}\(name)\u{201D} is not a section WireGuard knows. Use [Interface] or [Peer].",
                   comment: "Reason a configuration file could not be read; shown in the editor footer and when an import fails. The placeholder is the section name as written. Do not translate [Interface] or [Peer].")
        case .notKeyValue:
            String(localized: "This line is not of the form \u{201C}Key = value\u{201D}.")
        case .missingKeyName:
            String(localized: "This line has a value but no key name.")
        case .keyOutsideSection(let key):
            String(localized: "\(key) comes before any section. Put it under [Interface] or [Peer].",
                   comment: "Reason a configuration file could not be read; shown in the editor footer and when an import fails. The placeholder is a setting name from the file. Do not translate [Interface] or [Peer].")
        case .keyInWrongSection(let key, let expected):
            String(localized: "\(key) belongs in the [\(expected.rawValue)] section.",
                   comment: "Reason a configuration file could not be read; shown in the editor footer and when an import fails. The first placeholder is a setting name from the file, such as Endpoint; the second is Interface or Peer. Do not translate either.")
        case .missingValue(let key):
            String(localized: "\(key) has no value.")
        case .invalidKey(let key):
            String(localized: "\(key) is not a valid key. A key is 44 characters ending in \u{201C}=\u{201D}.")
        case .urlSafeKey(let key):
            String(localized: "\(key) uses \u{201C}-\u{201D} or \u{201C}_\u{201D}. WireGuard keys use \u{201C}+\u{201D} and \u{201C}/\u{201D} instead.")
        case .nonCanonicalKey(let key):
            String(localized: "\(key) is not a valid key. Copy it again from where it was generated.")
        case .invalidAddress(let value):
            String(localized: "\u{201C}\(value)\u{201D} is not a valid address. Use a form like 10.0.0.2/32.")
        case .invalidAllowedIP(let value):
            String(localized: "\u{201C}\(value)\u{201D} is not a valid network. Use a form like 10.0.0.0/16.")
        case .zoneInAllowedIP(let value):
            String(localized: "\u{201C}\(value)\u{201D} has a zone, which Allowed IPs cannot have.",
                   comment: "Reason a configuration file could not be read; shown in the editor footer and when an import fails. The placeholder is the entry as written. A zone is the part after % in an IPv6 address.")
        case .invalidNumber(let key, let value, let minimum, let maximum):
            String(localized: "\(key) is \u{201C}\(value)\u{201D}; use a number from \(String(minimum)) to \(String(maximum)).")
        case .invalidEndpoint(let value):
            String(localized: "\u{201C}\(value)\u{201D} is not a valid endpoint. Use host:port, for example vpn.example.com:51820.")
        case .invalidDNS(let value):
            String(localized: "\u{201C}\(value)\u{201D} is not a valid DNS server or search domain.")
        case .invalidEncryptedDNS(let problem):
            switch problem {
            case .missing: String(localized: "\("EncryptedDNS") has no value.")
            case .notAServer: String(localized: "This is not an encrypted DNS server. Use an https:// address, or tls:// and a host name.")
            case .missingPath: String(localized: "The encrypted DNS address has no path. Add the one the provider gives, such as /dns-query.")
            case .notAnAddress: String(localized: "Only the server\u{2019}s IP addresses can follow the encrypted DNS server.")
            }
        case .invalidMatchDomain(let value):
            String(localized: "\u{201C}\(value)\u{201D} is not a domain. Use a form like corp.example.com; its subdomains are included.")
        case .unknownDirective(let name):
            String(localized: "\u{201C}\(name)\u{201D} is not an \(OxtunProduct.name) setting this version knows. Check its spelling or update the app.",
                   comment: "Reason a configuration file could not be read; shown in the editor footer and when an import fails. A setting name as written after #Oxtun: in the file, then the app\u{2019}s name.")
        case .forbiddenCharacter:
            String(localized: "The configuration contains an invisible or control character. Remove it and try again.")
        case .other:
            nil
        }
    }
}

extension TunnelNameProblem {
    var localizedText: String {
        switch self {
        case .empty:
            String(localized: "Give the tunnel a name.")
        case .tooLong:
            String(localized: "The name is too long. Use \(TunnelConfig.maximumNameLength) characters or fewer.")
        case .surroundingWhitespace:
            String(localized: "The name cannot start or end with a space.")
        case .forbiddenFirstCharacter:
            String(localized: "The name cannot start with \u{201C}-\u{201D} or \u{201C}.\u{201D}.")
        case .forbiddenCharacter:
            String(localized: "The name cannot contain / \\ : $ quotes, backticks or invisible characters.")
        }
    }
}
