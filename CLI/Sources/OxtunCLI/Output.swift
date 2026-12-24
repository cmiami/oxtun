// What `--json` prints.
//
// These types belong to the tool, so scripts see one shape whatever the app
// and the engine say to each other internally. Two rules: every key is
// camelCase, and fields are only ever added, never renamed or removed.

import Foundation
import OxtunKit

struct TunnelOutput: Codable, Equatable {
    struct Peer: Codable, Equatable {
        var publicKey: String
        var endpoint: String?
        var lastHandshakeAgeSeconds: UInt64?
        var hasSession: Bool
        var handshakePending: Bool
        var rxBytes: UInt64
        var txBytes: UInt64
    }

    /// A list rather than an object keyed by hostname, so no key is ever data.
    struct ResolvedEndpoint: Codable, Equatable {
        var configured: String
        var resolved: String
    }

    struct Runtime: Codable, Equatable {
        var health: String
        var interfaceName: String?
        var startedAt: Date
        var engineVersion: String
        var listenPort: UInt16?
        var transportUp: Bool
        var resolvedEndpoints: [ResolvedEndpoint]
        var peers: [Peer]
    }

    var id: String
    var name: String
    var state: String
    var addresses: [String]
    var routes: [String]
    var onDemand: Bool
    /// Whether connections outside the tunnel are blocked while it is on. Absent if the app does not say.
    var blocksOutsideTunnel: Bool?
    /// Why the last start or stop failed, as the app tells it.
    var lastError: String?
    /// Present while the tunnel is up.
    var runtime: Runtime?

    init(_ tunnel: TunnelSummary) {
        id = tunnel.id.uuidString
        name = tunnel.name
        state = tunnel.state.rawValue
        addresses = tunnel.addresses.map(\.description)
        routes = tunnel.routes.map(\.description)
        onDemand = tunnel.onDemand
        blocksOutsideTunnel = tunnel.blocksOutsideTunnel
        lastError = tunnel.lastError
        runtime = tunnel.runtime.map { runtime in
            Runtime(health: runtime.health.rawValue,
                    interfaceName: runtime.interfaceName,
                    startedAt: runtime.startedAt,
                    engineVersion: runtime.engineVersion,
                    listenPort: runtime.stats.listenPort,
                    transportUp: runtime.stats.transportUp,
                    resolvedEndpoints: runtime.resolvedEndpoints.sorted { $0.key < $1.key }
                        .map { ResolvedEndpoint(configured: $0.key, resolved: $0.value) },
                    peers: runtime.stats.peers.map {
                        Peer(publicKey: $0.publicKey.base64, endpoint: $0.endpoint,
                             lastHandshakeAgeSeconds: $0.lastHandshakeAgeSecs, hasSession: $0.hasSession,
                             handshakePending: $0.handshakePending, rxBytes: $0.rxBytes, txBytes: $0.txBytes)
                    })
        }
    }
}

struct MessageOutput: Encodable { var message: String }
struct ErrorOutput: Encodable { var error: String }
struct DiagnosticsOutput: Encodable { var diagnostics: String }
struct KeyOutput: Encodable { var privateKey: String?; var publicKey: String? }
struct CheckOutput: Encodable {
    struct Issue: Encodable { var id: String; var severity: String; var line: Int?; var message: String }
    var valid: Bool
    var issues: [Issue]
}
