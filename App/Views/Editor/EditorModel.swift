import Foundation
import Observation
import OxtunKit

/// What the editor sheet should open with.
struct EditorRequest: Identifiable, Equatable {
    let id = UUID()
    /// Nil for a new tunnel.
    var tunnelID: UUID?
    var name: String
    var wgQuick: String
    var preferences: TunnelPreferences
}

/// One [Peer] section as editable strings.
struct PeerDraft: Identifiable, Equatable {
    let id = UUID()
    var publicKey = ""
    var presharedKey = ""
    var endpoint = ""
    var allowedIPs: [String] = []
    var keepalive = ""
    /// Lines the form has no field for; written back unchanged.
    var extraLines: [String] = []

    static let everything = ["0.0.0.0/0", "::/0"]

    /// Both families go through the tunnel. A default route for one family alone is a listed subnet.
    var routesEverything: Bool {
        Set(allowedIPs.compactMap { IPCIDR($0) }.filter(\.isDefaultRoute).map(\.family)).count == 2
    }
}

/// Backs the editor. The form and the text view are two views of the same
/// wg-quick text; whichever is visible is authoritative.
@MainActor
@Observable
final class EditorModel {
    enum Mode: String, CaseIterable, Identifiable {
        case form, text
        var id: Self { self }
        var title: LocalizedStringResource {
            switch self {
            case .form: LocalizedStringResource("Form", comment: "Tunnel editor. Segment of the Form / Text switch: editing a tunnel with labelled fields.")
            case .text: LocalizedStringResource("Text", comment: "Tunnel editor. Segment of the Form / Text switch: editing a tunnel as a plain-text configuration file.")
            }
        }
    }

    let tunnelID: UUID?
    var name: String
    var preferences: TunnelPreferences
    var mode: Mode = .form {
        didSet {
            guard mode != oldValue else { return }
            if mode == .text { rawText = formText } else { load(rawText) }
        }
    }

    var privateKey = ""
    var addresses: [String] = []
    var dns: [String] = []
    var encryptsDNS = false
    /// Nil is a server of the user's own, in `customDNS`.
    var dnsPreset = EncryptedDNS.presets.first
    /// As the EncryptedDNS directive takes it: the server, then optionally its addresses.
    var customDNS = ""
    var dnsMatchDomains: [String] = []
    var listenPort = ""
    var mtu = ""
    var interfaceExtraLines: [String] = []
    var peers: [PeerDraft] = []
    var rawText = ""
    /// What the form made of the text it was loaded with. While the form still makes exactly that,
    /// the text is saved as written, comments and all.
    @ObservationIgnored private var loadedFormText = ""

    init(request: EditorRequest) {
        tunnelID = request.tunnelID
        name = request.name
        preferences = request.preferences
        load(request.wgQuick)
    }

    /// The text that will be saved.
    var currentText: String {
        guard mode == .form else { return rawText }
        let text = formText
        return text == loadedFormText ? rawText : text
    }

    var publicKey: String? {
        WGKey(base64: privateKey.trimmingCharacters(in: .whitespaces))?.publicKey.base64
    }

    func generateKeyPair() {
        privateKey = WGKey.generatePrivate().base64
    }

    // MARK: Validation

    /// The name as it will be saved; spaces typed at either end are not part of it.
    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Settings are named as `WgQuickSyntax.Line.key` folds them: "address", "publickey", "#encrypteddns".
    enum Field: Hashable {
        case name, text, addPeer, interface(String), peer(Int, String)
    }

    /// Resolve the parser's line in the generated form before hiding line numbers.
    func validate(localNetworks: [IPCIDR], conflict: String?) -> (check: ImportCheck, errors: [Field: String]) {
        let text = currentText
        var check = TunnelConfig.importCheck(wgQuick: text, name: trimmedName, localNetworks: localNetworks)
        if let conflict {
            check.issues.insert(ConfigIssue(id: "name.taken", severity: .error, message: conflict), at: 0)
        }
        var errors: [Field: String] = [:]
        for index in check.issues.indices {
            let line = check.issues[index].line
            if mode == .form { check.issues[index].line = nil }
            let issue = check.issues[index]
            guard issue.severity == .error else { continue }
            let field: Field
            switch issue.code {
            case .invalidName: field = .name
            case .other where issue.id == "name.taken": field = .name
            case _ where mode == .text: field = .text
            case .noAddress: field = .interface("address")
            case .mtuBelowIPv6Minimum, .mtuOutOfRange: field = .interface("mtu")
            case .matchDomainsWithoutDNS: field = .interface("#dnsmatchdomains")
            case .noPeers: field = .addPeer
            case .duplicatePeerKey(let peer, _): field = .peer(peer, "publickey")
            case .peerEndpointPortZero(let peer): field = .peer(peer, "endpoint")
            case .syntax:
                guard let line else { continue }
                // Lines and names as the parser reads them; fields are keyed by the folded setting name.
                let lines = WgQuickSyntax.lines(of: text).prefix(line)
                let peer = lines.filter { if case .section = $0.kind { $0.key == "peer" } else { false } }.count
                let key = lines.last?.key ?? ""
                field = peer == 0 ? .interface(key) : .peer(peer, key)
            default: continue
            }
            errors[field] = [errors[field], issue.localizedText].compactMap { $0 }.joined(separator: "\n")
        }
        return (check, errors)
    }

    /// Whether blocking cuts off everything outside the tunnel, by the same rule the backend goes by: a default
    /// route for one family is enough. Unfinished text is judged by the routing choice.
    var blocksAllNetworks: Bool {
        (try? TunnelConfig(wgQuick: currentText, name: ""))?.isFullTunnel ?? peers.contains(where: \.routesEverything)
    }

    /// Blocking then cuts the Mac off from the network's own DNS servers too, unless they are local.
    /// An encrypted resolver counts: a tunnel that blocks everything routes everything, the resolver included.
    var blockingNeedsDNS: Bool { blocksAllNetworks && !encryptsDNS && !dns.contains { IPCIDR($0) != nil } }

    // MARK: Split tunnel helper

    func setRoutesEverything(_ everything: Bool, for peerID: PeerDraft.ID) {
        guard let index = peers.firstIndex(where: { $0.id == peerID }) else { return }
        // Listed subnets stay either way: a default route covers them, and they are what is left without one.
        let listed = peers[index].allowedIPs.filter { IPCIDR($0)?.isDefaultRoute != true }
        peers[index].allowedIPs = everything ? PeerDraft.everything + listed : listed
    }

    // MARK: Text <-> form

    /// Lenient: accepts half-finished text so the form can open on anything. Lines, sections, comments
    /// and lists are read exactly as the parser reads them, so the form never turns a comment into a setting.
    private func load(_ text: String) {
        rawText = text
        privateKey = ""; addresses = []; dns = []; listenPort = ""; mtu = ""
        encryptsDNS = false; dnsPreset = EncryptedDNS.presets.first; customDNS = ""; dnsMatchDomains = []
        interfaceExtraLines = []; peers = []
        enum Section { case none, interface, peer }
        var section = Section.none
        for line in WgQuickSyntax.lines(of: text) {
            if case .section = line.kind, line.key == "interface" { section = .interface; continue }
            if case .section = line.kind, line.key == "peer" { section = .peer; peers.append(PeerDraft()); continue }
            var value = ""
            switch line.kind {
            case .setting(_, let setting), .directive(_, let setting): value = setting
            case .blank, .section, .malformed: break
            }
            // Comments, unknown settings and anything the parser rejects are written back as they are.
            if case .blank = line.kind, !line.text.contains("#") { continue }
            switch (section, line.key) {
            case (.interface, "privatekey"): privateKey = value
            case (.interface, "address"): addresses += WgQuickSyntax.listItems(value)
            case (.interface, "dns"): dns += WgQuickSyntax.listItems(value)
            case (.interface, "#encrypteddns"):
                encryptsDNS = true
                let dns = try? EncryptedDNS(value)
                dnsPreset = EncryptedDNS.presets.first { $0.dns == dns }
                customDNS = dnsPreset == nil ? value : ""
            case (.interface, "#dnsmatchdomains"): dnsMatchDomains += WgQuickSyntax.listItems(value)
            case (.interface, "listenport"): listenPort = value
            case (.interface, "mtu"): mtu = value
            case (.peer, "publickey"): peers[peers.count - 1].publicKey = value
            case (.peer, "presharedkey"): peers[peers.count - 1].presharedKey = value
            case (.peer, "endpoint"): peers[peers.count - 1].endpoint = value
            case (.peer, "allowedips"): peers[peers.count - 1].allowedIPs += WgQuickSyntax.listItems(value)
            case (.peer, "persistentkeepalive"): peers[peers.count - 1].keepalive = value
            case (.peer, _): peers[peers.count - 1].extraLines.append(line.text)
            default: interfaceExtraLines.append(line.text)
            }
        }
        loadedFormText = formText
    }

    private var formText: String {
        func clean(_ value: String) -> String { value.trimmingCharacters(in: .whitespaces) }
        var lines = ["[Interface]", "PrivateKey = \(clean(privateKey))"]
        if !addresses.isEmpty { lines.append("Address = \(addresses.joined(separator: ", "))") }
        if !clean(listenPort).isEmpty { lines.append("ListenPort = \(clean(listenPort))") }
        if !dns.isEmpty { lines.append("DNS = \(dns.joined(separator: ", "))") }
        if !clean(mtu).isEmpty { lines.append("MTU = \(clean(mtu))") }
        // An empty custom server is written too: it is an error, never a silent return to plain DNS.
        if encryptsDNS { lines.append(WgQuickSyntax.directive("EncryptedDNS", dnsPreset?.dns.text ?? clean(customDNS))) }
        if !dnsMatchDomains.isEmpty {
            lines.append(WgQuickSyntax.directive("DNSMatchDomains", dnsMatchDomains.joined(separator: ", ")))
        }
        lines += interfaceExtraLines
        for peer in peers {
            lines += ["", "[Peer]", "PublicKey = \(clean(peer.publicKey))"]
            if !clean(peer.presharedKey).isEmpty { lines.append("PresharedKey = \(clean(peer.presharedKey))") }
            if !clean(peer.endpoint).isEmpty { lines.append("Endpoint = \(clean(peer.endpoint))") }
            if !peer.allowedIPs.isEmpty { lines.append("AllowedIPs = \(peer.allowedIPs.joined(separator: ", "))") }
            if !clean(peer.keepalive).isEmpty { lines.append("PersistentKeepalive = \(clean(peer.keepalive))") }
            lines += peer.extraLines
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
