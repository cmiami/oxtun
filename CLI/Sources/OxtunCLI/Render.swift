// Human-readable output: the `list` table and the `status` detail view.

import Foundation
import OxtunKit

struct Style {
    let enabled: Bool

    private func wrap(_ text: String, _ code: String) -> String {
        enabled ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    func bold(_ text: String) -> String { wrap(text, "1") }
    func dim(_ text: String) -> String { wrap(text, "2") }
    func red(_ text: String) -> String { wrap(text, "31") }
    func green(_ text: String) -> String { wrap(text, "32") }
    func yellow(_ text: String) -> String { wrap(text, "33") }

    func state(_ state: TunnelSummary.State) -> String {
        switch state {
        case .connected: return green(state.rawValue)
        case .connecting, .reasserting, .disconnecting: return yellow(state.rawValue)
        case .invalid: return red(state.rawValue)
        case .disconnected: return dim(state.rawValue)
        }
    }

    func health(_ health: TunnelHealth) -> String {
        let label = Render.label(health)
        switch health {
        case .healthy: return green(label)
        case .handshaking, .waitingForNetwork: return yellow(label)
        case .stale: return red(label)
        }
    }
}

enum Render {
    static func label(_ health: TunnelHealth) -> String {
        switch health {
        case .handshaking: return "handshaking"
        case .healthy: return "healthy"
        case .stale: return "stale"
        case .waitingForNetwork: return "waiting for network"
        }
    }

    static func location(_ file: String, line: Int?) -> String {
        let file = Terminal.printable(file)
        return line.map { "\(file):\($0): " } ?? "\(file): "
    }

    static func count(_ value: Int, _ noun: String) -> String {
        "\(value) \(noun)\(value == 1 ? "" : "s")"
    }

    static func seconds(_ value: TimeInterval) -> String {
        value == value.rounded() ? count(Int(value), "second") : "\(value) seconds"
    }

    private static func latestHandshake(_ runtime: TunnelRuntimeStatus) -> UInt64? {
        runtime.stats.peers.compactMap(\.lastHandshakeAgeSecs).min()
    }

    static func table(_ tunnels: [TunnelSummary], style: Style) -> String {
        guard !tunnels.isEmpty else { return "No tunnels. Import one with: \(OxtunProduct.commandName) import <file.conf>\n" }

        // Cells are (plain, styled) so widths ignore escape codes.
        typealias Cell = (plain: String, styled: String)
        func plain(_ text: String) -> Cell { (text, text) }
        let dash: Cell = ("-", style.dim("-"))

        let header = ["NAME", "STATE", "HEALTH", "ADDRESSES", "RX", "TX", "LAST HANDSHAKE"]
        let rows: [[Cell]] = tunnels.map { tunnel in
            let name = Terminal.printable(tunnel.name)
            var row: [Cell] = [
                (name, style.bold(name)),
                (tunnel.state.rawValue, style.state(tunnel.state)),
            ]
            let addresses = tunnel.addresses.map(\.description).joined(separator: ", ")
            if let runtime = tunnel.runtime {
                row.append((label(runtime.health), style.health(runtime.health)))
                row.append(addresses.isEmpty ? dash : plain(addresses))
                row.append(plain(Format.bytes(runtime.stats.peers.reduce(0) { $0 &+ $1.rxBytes })))
                row.append(plain(Format.bytes(runtime.stats.peers.reduce(0) { $0 &+ $1.txBytes })))
                row.append(latestHandshake(runtime).map { plain(Format.age(seconds: $0)) } ?? plain("never"))
            } else {
                row += [dash, addresses.isEmpty ? dash : plain(addresses), dash, dash, dash]
            }
            return row
        }

        var widths = header.map(\.count)
        for row in rows {
            for (column, cell) in row.enumerated() { widths[column] = max(widths[column], cell.plain.count) }
        }
        func line(_ cells: [Cell]) -> String {
            cells.enumerated().map { column, cell in
                // No trailing spaces after the last column.
                column == cells.count - 1 ? cell.styled
                    : cell.styled + String(repeating: " ", count: widths[column] - cell.plain.count)
            }.joined(separator: "  ")
        }
        return ([line(header.map { ($0, style.dim($0)) })] + rows.map(line)).joined(separator: "\n") + "\n"
    }

    static func details(_ tunnels: [TunnelSummary], style: Style) -> String {
        guard !tunnels.isEmpty else { return "No tunnels. Import one with: \(OxtunProduct.commandName) import <file.conf>\n" }
        return tunnels.map { details($0, style: style) }.joined(separator: "\n")
    }

    private static func details(_ tunnel: TunnelSummary, style: Style) -> String {
        var lines: [String] = []
        func field(_ name: String, _ value: String, indent: String = "  ") {
            lines.append("\(indent)\(style.dim(name + ":")) \(value)")
        }
        func list(_ values: [IPCIDR]) -> String {
            values.isEmpty ? "(none)" : values.map(\.description).joined(separator: ", ")
        }

        lines.append("\(style.dim("tunnel:")) \(style.bold(Terminal.printable(tunnel.name)))")
        field("id", tunnel.id.uuidString)
        field("state", style.state(tunnel.state))
        if let error = tunnel.lastError { field("last error", Terminal.printable(error)) }
        if let runtime = tunnel.runtime { field("health", style.health(runtime.health)) }
        field("addresses", list(tunnel.addresses))
        field("routes", list(tunnel.routes))
        field("on demand", tunnel.onDemand ? "on" : "off")
        if let blocks = tunnel.blocksOutsideTunnel { field("block outside", blocks ? "on" : "off") }

        guard let runtime = tunnel.runtime else { return lines.joined(separator: "\n") + "\n" }
        if let interface = runtime.interfaceName { field("interface", Terminal.printable(interface)) }
        if let port = runtime.stats.listenPort { field("listening port", String(port)) }
        let uptime = max(0, Date().timeIntervalSince(runtime.startedAt))
        field("started", Format.age(seconds: UInt64(uptime)))
        if !runtime.engineVersion.isEmpty { field("engine", Terminal.printable(runtime.engineVersion)) }

        // Peers print the literal in use; show the configured hostname beside it.
        let hostnames = Dictionary(runtime.resolvedEndpoints.map { (Terminal.printable($0.value), Terminal.printable($0.key)) },
                                   uniquingKeysWith: { first, _ in first })
        for peer in runtime.stats.peers {
            lines.append("")
            // Public keys are not secret; wg(8) prints them too.
            lines.append("  \(style.dim("peer:")) \(style.yellow(peer.publicKey.base64))")
            if let endpoint = peer.endpoint.map({ Terminal.printable($0) }) {
                let hostname = hostnames[endpoint].flatMap { $0 == endpoint ? nil : $0 }
                field("endpoint", hostname.map { "\($0) (\(endpoint))" } ?? endpoint, indent: "    ")
            }
            field("latest handshake", peer.lastHandshakeAgeSecs.map(Format.age(seconds:)) ?? "never", indent: "    ")
            field("transfer", "\(Format.bytes(peer.rxBytes)) received, \(Format.bytes(peer.txBytes)) sent", indent: "    ")
        }
        if runtime.stats.peers.isEmpty { field("peers", "(none)") }
        return lines.joined(separator: "\n") + "\n"
    }
}
