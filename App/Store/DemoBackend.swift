#if DEBUG
import Foundation
import OxtunKit

/// In-memory backend with believable traffic, for previews and screenshots.
/// Debug builds only. Nothing here touches the Keychain or VPN preferences.
@MainActor
final class DemoBackend: TunnelBackend {
    var onStateChange: ((UUID, TunnelSummary.State) -> Void)?
    var onConfigurationsChanged: (() -> Void)?

    private struct Entry {
        var tunnel: BackendTunnel
        var startedAt = Date()
        var rx: [UInt64] = []
        var tx: [UInt64] = []
        var events: [TunnelEvent] = []
        /// Peak download rate in bytes per second; shapes the fake traffic.
        var scale: Double = 400_000
        var phase = Double.random(in: 0...6)
        var lastTick = Date()
    }

    private var entries: [UUID: Entry] = [:]
    private var order: [UUID] = []

    /// `managed` fills the list with tunnels that look installed by an administrator's profile.
    init(populated: Bool = true, managed: Bool = false) {
        guard populated else { return }
        if managed {
            add("Office", group: nil, state: .connected, scale: 2_400_000, onDemand: true, profile: true, text: Self.conf(
                address: "10.20.4.17/32", dns: "10.20.0.53, corp.example", peers: [
                    ("vpn.example.com:51820", "10.20.0.0/16, 10.21.0.0/16", 25),
                ]))
            add("Branch Network", group: nil, state: .disconnected, scale: 300_000, profile: true, text: Self.conf(
                address: "172.16.40.9/32", dns: "172.16.0.2", peers: [
                    ("gateway.example.net:51820", "172.16.0.0/16", nil),
                ]))
            return
        }
        add("Office", group: "Work", state: .connected, scale: 2_400_000, onDemand: true, text: Self.conf(
            address: "10.20.4.17/32", dns: "10.20.0.53, corp.example", peers: [
                ("vpn.example.com:51820", "10.20.0.0/16, 10.21.0.0/16", 25),
            ]))
        add("Client Network", group: "Work", state: .disconnected, scale: 300_000, text: Self.conf(
            address: "172.16.40.9/32", dns: "172.16.0.2", peers: [
                ("gateway.example.net:51820", "172.16.0.0/16", nil),
                ("198.51.100.24:51821", "172.20.8.0/22", nil),
            ]))
        add("Home Lab", group: "Personal", state: .connected, scale: 180_000, text: Self.conf(
            address: "192.168.50.12/24, fd00:50::12/64", dns: "192.168.50.1, lab.example", peers: [
                ("home.example.org:51820", "192.168.50.0/24, fd00:50::/64", 25),
            ]))
        add("Travel (Full Tunnel)", group: "Personal", state: .disconnected, scale: 6_000_000, text: Self.conf(
            address: "10.66.0.5/32", dns: "10.66.0.1", peers: [
                ("203.0.113.7:51820", "0.0.0.0/0, ::/0", 25),
            ]))
    }

    private static func randomKey() -> String {
        Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    }

    private static func conf(address: String, dns: String, peers: [(endpoint: String, allowed: String, keepalive: Int?)]) -> String {
        var lines = ["[Interface]", "PrivateKey = \(randomKey())", "Address = \(address)", "DNS = \(dns)"]
        for peer in peers {
            lines += ["", "[Peer]", "PublicKey = \(randomKey())", "Endpoint = \(peer.endpoint)", "AllowedIPs = \(peer.allowed)"]
            if let keepalive = peer.keepalive { lines.append("PersistentKeepalive = \(keepalive)") }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func add(_ name: String, group: String?, state: TunnelSummary.State, scale: Double, onDemand: Bool = false,
                     profile: Bool = false, text: String) {
        var preferences = TunnelPreferences()
        preferences.group = group
        preferences.onDemand = onDemand
        let id = UUID()
        var entry = Entry(tunnel: BackendTunnel(id: id, name: name, wgQuick: text, preferences: preferences, state: state,
                                                isProfileInstalled: profile), scale: scale)
        if state == .connected {
            entry.startedAt = Date().addingTimeInterval(-Double.random(in: 1800...9000))
            seedEvents(&entry)
        }
        resetCounters(&entry, warm: state == .connected)
        entries[id] = entry
        order.append(id)
    }

    private func peerCount(_ entry: Entry) -> Int {
        max(1, entry.tunnel.wgQuick.components(separatedBy: "[Peer]").count - 1)
    }

    private func resetCounters(_ entry: inout Entry, warm: Bool) {
        let count = peerCount(entry)
        let uptime = Date().timeIntervalSince(entry.startedAt)
        entry.rx = (0..<count).map { _ in warm ? UInt64(entry.scale * 0.2 * uptime) : 0 }
        entry.tx = (0..<count).map { _ in warm ? UInt64(entry.scale * 0.03 * uptime) : 0 }
        entry.lastTick = Date()
    }

    private func log(_ entry: inout Entry, _ kind: TunnelEvent.Kind, _ message: String, at date: Date = Date()) {
        entry.events.append(TunnelEvent(id: UInt64(entry.events.count + 1), date: date, kind: kind, message: message))
    }

    private func seedEvents(_ entry: inout Entry) {
        let start = entry.startedAt
        log(&entry, .started, "Tunnel started on utun6", at: start)
        log(&entry, .handshake, "Handshake completed with peer 1", at: start.addingTimeInterval(0.4))
        log(&entry, .sleep, "System going to sleep, tunnel suspended", at: start.addingTimeInterval(900))
        log(&entry, .wake, "System woke, tunnel resumed", at: start.addingTimeInterval(1500))
        log(&entry, .networkChanged, "Network path changed (Wi-Fi), sockets rebound", at: start.addingTimeInterval(1502))
        log(&entry, .handshake, "Handshake completed with peer 1", at: start.addingTimeInterval(1503))
    }

    // MARK: TunnelBackend

    func loadAll() async throws -> [BackendTunnel] {
        order.compactMap { entries[$0]?.tunnel }
    }

    func save(id: UUID, name: String, wgQuick: String, preferences: TunnelPreferences) async throws {
        if var entry = entries[id] {
            guard !entry.tunnel.isProfileInstalled else { throw BackendError.managed }
            entry.tunnel.name = name
            entry.tunnel.wgQuick = wgQuick
            entry.tunnel.preferences = preferences
            entries[id] = entry
        } else {
            var entry = Entry(tunnel: BackendTunnel(id: id, name: name, wgQuick: wgQuick, preferences: preferences, state: .disconnected))
            resetCounters(&entry, warm: false)
            entries[id] = entry
            order.append(id)
        }
    }

    func remove(id: UUID) async throws {
        guard entries[id]?.tunnel.isProfileInstalled != true else { throw BackendError.managed }
        entries[id] = nil
        order.removeAll { $0 == id }
    }

    func prepareToStart(waitForSetup: Bool) async throws {}

    func start(id: UUID) async throws {
        guard entries[id] != nil else { throw BackendError.tunnelNotFound }
        setState(.connecting, for: id)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, var entry = self.entries[id], entry.tunnel.state == .connecting else { return }
            entry.startedAt = Date()
            entry.events.removeAll()
            self.resetCounters(&entry, warm: false)
            self.log(&entry, .started, "Tunnel started on utun6")
            self.log(&entry, .handshake, "Handshake completed with peer 1")
            self.entries[id] = entry
            self.setState(.connected, for: id)
        }
    }

    func suspendUserTunnels() async {}

    func handOver(id: UUID, waitForSetup: Bool) async throws {}

    func stop(id: UUID) async throws {
        guard entries[id] != nil else { throw BackendError.tunnelNotFound }
        setState(.disconnecting, for: id)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.setState(.disconnected, for: id)
        }
    }

    private func setState(_ state: TunnelSummary.State, for id: UUID) {
        entries[id]?.tunnel.state = state
        onStateChange?(id, state)
    }

    func startFailure(id: UUID) async -> String? { nil }

    func send(_ request: ProviderRequest, to id: UUID) async throws -> ProviderResponse {
        guard var entry = entries[id] else { throw BackendError.tunnelNotFound }
        guard entry.tunnel.state == .connected else { throw BackendError.notRunning }
        defer { entries[id] = entry }
        switch request {
        case .status:
            return .status(advance(&entry))
        case .events:
            return .events(Array(entry.events.suffix(200)))
        case .reconnect:
            log(&entry, .reconnect, "Reconnect requested, endpoints re-resolved")
            log(&entry, .handshake, "Handshake completed with peer 1")
            return .ok
        case .store, .prune:
            return .ok
        }
    }

    private func advance(_ entry: inout Entry) -> TunnelRuntimeStatus {
        let now = Date()
        let elapsed = min(now.timeIntervalSince(entry.lastTick), 5)
        entry.lastTick = now
        entry.phase += elapsed * 0.35
        // Two slow waves plus bursts reads as real browsing traffic rather than noise.
        let wave = 0.35 + 0.3 * sin(entry.phase) + 0.2 * sin(entry.phase * 2.7 + 1)
        let burst = Double.random(in: 0...1) > 0.9 ? Double.random(in: 0.3...0.8) : 0
        let level = max(0.02, wave + burst + Double.random(in: -0.08...0.08))
        let config = try? TunnelConfig(wgQuick: entry.tunnel.wgQuick, name: entry.tunnel.name)
        let uptime = UInt64(max(0, now.timeIntervalSince(entry.startedAt)))
        var peers: [EngineStats.Peer] = []
        var resolved: [String: String] = [:]
        for (index, peer) in (config?.peers ?? []).enumerated() {
            if index < entry.rx.count {
                let share = index == 0 ? 1.0 : 0.15
                entry.rx[index] += UInt64(entry.scale * level * share * elapsed)
                entry.tx[index] += UInt64(entry.scale * level * share * 0.12 * elapsed)
            }
            var literal: String?
            if let endpoint = peer.endpoint {
                literal = endpoint.isIPLiteral ? endpoint.description : "203.0.113.\(40 + index):\(endpoint.port)"
                if !endpoint.isIPLiteral { resolved[endpoint.description] = literal }
            }
            peers.append(EngineStats.Peer(
                publicKey: peer.publicKey, endpoint: literal,
                lastHandshakeAgeSecs: (uptime + UInt64(index) * 37) % 120, hasSession: true,
                rxBytes: index < entry.rx.count ? entry.rx[index] : 0,
                txBytes: index < entry.tx.count ? entry.tx[index] : 0))
        }
        return TunnelRuntimeStatus(
            health: .healthy, interfaceName: "utun6",
            stats: EngineStats(listenPort: 51_820, peers: peers),
            resolvedEndpoints: resolved, startedAt: entry.startedAt, engineVersion: "gotatun 0.11.0 (demo)")
    }
}
#endif
