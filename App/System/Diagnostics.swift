import Foundation
import OxtunKit

/// Plain-text diagnostics for a bug report. Keys are always removed; addresses and
/// host names are replaced with placeholders unless the user asks to include them.
enum Diagnostics {
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(version) (\(build))"
    }

    /// Without `includeConfiguration` (tunnels an administrator installed) the report carries
    /// status and events only: nothing from the configuration, not even redacted.
    @MainActor
    static func bundle(for tunnel: Tunnel, live: TunnelLive, includeConfiguration: Bool, includeAddresses: Bool = false) -> String {
        let report = fullReport(for: tunnel, live: live, includeConfiguration: includeConfiguration)
        guard includeConfiguration, !includeAddresses else { return report }
        var mask = AddressMask()
        if let config = tunnel.config {
            mask.hosts = config.peers.compactMap(\.endpoint).filter { !$0.isIPLiteral }.map(\.host)
            mask.domains = config.interface.dnsSearchDomains + config.interface.dnsMatchDomains
        }
        return mask.apply(to: report)
    }

    @MainActor
    private static func fullReport(for tunnel: Tunnel, live: TunnelLive, includeConfiguration: Bool) -> String {
        let stamp = ISO8601DateFormatter()
        var out = "\(OxtunProduct.name) diagnostics\n"
        out += "Generated: \(stamp.string(from: Date()))\n"
        out += "App: \(appVersion)\n"
        out += "Engine: \(live.runtime?.engineVersion ?? "not running")\n"
        out += "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)\n\n"

        out += "== Tunnel ==\n"
        out += "Name: \(tunnel.name)\n"
        out += "State: \(tunnel.state.rawValue) (\(tunnel.statusText))\n"
        if includeConfiguration {
            out += "On demand: \(tunnel.preferences.onDemand ? "yes" : "no")"
            // SSIDs can identify a location; report only how many there are.
            out += ", \(tunnel.preferences.onDemandOnlyListed ? "only on listed" : "trusted") networks: \(tunnel.preferences.trustedSSIDs.count), Ethernet: \(tunnel.preferences.onDemandEthernet ? "yes" : "no")\n"
        }
        if includeConfiguration {
            out += "Block outside tunnel: \(tunnel.preferences.blockOutsideTunnel ? "yes" : "no"), allow local network: \(tunnel.preferences.allowLocalNetwork ? "yes" : "no")\n"
        }
        if includeConfiguration, let error = tunnel.lastError { out += "Last error: \(error)\n" }

        if includeConfiguration { out += "\n== Configuration (redacted) ==\n" + configurationText(tunnel) }

        out += "\n== Runtime ==\n"
        if tunnel.isUp, let runtime = live.runtime {
            out += "Health: \(runtime.health.rawValue)\nInterface: \(runtime.interfaceName ?? "-")\n"
            out += "Started: \(stamp.string(from: runtime.startedAt))\n"
            // An administrator's tunnel has no peers or counters here: the store keeps none for it.
            if includeConfiguration {
                if let port = runtime.stats.listenPort { out += "Listen port: \(port)\n" }
                for (host, literal) in runtime.resolvedEndpoints.sorted(by: { $0.key < $1.key }) {
                    out += "Resolved: \(host) -> \(literal)\n"
                }
                for (index, peer) in runtime.stats.peers.enumerated() {
                    let handshake = peer.lastHandshakeAgeSecs.map { "\($0)s ago" } ?? "never"
                    out += "Peer \(index + 1): endpoint \(peer.endpoint ?? "-"), handshake \(handshake), rx \(peer.rxBytes) B, tx \(peer.txBytes) B\n"
                }
            }
        } else {
            out += "(not running)\n"
        }

        out += "\n== Events ==\n"
        if live.events.isEmpty { out += "(none)\n" }
        for event in live.events {
            // Messages can name endpoints and addresses, which belong to the configuration.
            let message = includeConfiguration ? " " + event.message : ""
            out += "\(stamp.string(from: event.date)) [\(event.kind.rawValue)]\(message)\n"
        }

        // Only the tunnel's own routes: the rest of the table describes the user's other networks.
        if includeConfiguration, tunnel.isUp, let interface = live.runtime?.interfaceName {
            out += "\n== Routes via \(interface) ==\n" + RouteTable.text(interface: interface)
        }
        // Keys are removed from all of it, whatever line they turn up in (an error, a status, an event).
        return Redactor.redact(out)
    }

    @MainActor
    private static func configurationText(_ tunnel: Tunnel) -> String {
        guard let config = tunnel.config else { return "(does not parse: \(tunnel.parseError ?? "unknown error"))\n" }
        var out = config.redactedWgQuickText
        if !out.hasSuffix("\n") { out += "\n" }
        let issues = config.validate(localNetworks: LocalNetworks.current())
        if !issues.isEmpty {
            out += "\n== Validation ==\n"
            for issue in issues { out += "[\(issue.severity == .error ? "error" : "warning")] \(issue.message)\n" }
        }
        return out
    }
}
