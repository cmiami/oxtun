// Contract.swift — FROZEN shared types.
//
// Every target (app, extension, CLI) builds against these. Add new files to
// OxtunKit freely, but change the shapes in this file only by agreement,
// because the app, the extension and the CLI serialize them to each other.

import Foundation

// MARK: - Names

/// The product's names, defined once for the app, the extension, the CLI and the kit.
public enum OxtunProduct {
    public static let name = "Oxtun"
    public static let commandName = "oxtun"
}

// MARK: - Identifiers

public enum OxtunIdentifiers {
    public static let appBundleID = "cc.oxtun.Oxtun"
    public static let extensionBundleID = "cc.oxtun.Oxtun.tunnel"
    /// `NETunnelProviderProtocol.providerConfiguration` key holding the tunnel UUID string.
    public static let providerConfigTunnelIDKey = "TunnelID"
    /// Key for the tunnel's wg-quick text. It is used in two places and nowhere else:
    ///  - in the `options` dictionary the app passes to `startVPNTunnel(options:)`, which
    ///    macOS hands to the extension in memory;
    ///  - in an MDM VPN payload's `VendorConfig` (see `ManagedVPNPayloadKey`).
    /// The standalone app must never write it into `providerConfiguration`: macOS keeps VPN
    /// configurations in /Library/Preferences/com.apple.networkextension.plist, which every
    /// local user can read. The extension keeps its own root-only copy for on-demand starts.
    public static let wgQuickConfigKey = "WgQuickConfig"
    /// Start-option key (Bool true): store the supplied configuration for this tunnel, or
    /// delete the stored copy when no configuration is supplied, then end the start without
    /// bringing a tunnel up.
    public static let startOptionStoreOnlyKey = "StoreOnly"
    /// Start-option key (Data, a `TunnelListing` encoded with `WireCodec`): the extension drops
    /// its copies of tunnels that are not listed. It accompanies every start the app makes with
    /// its own options; starts made by macOS carry none, and then nothing is dropped.
    public static let startOptionListingKey = "TunnelListing"
    /// NSError code (domain `extensionBundleID`) that ends a store-only start: the
    /// configuration was stored and no tunnel was brought up. The app treats it as success.
    public static let storeOnlyCompletedErrorCode = 10
    /// NSError code (domain `extensionBundleID`) that ends a store-only start whose copy
    /// could not be stored or erased.
    public static let storeOnlyFailedErrorCode = 11
    /// Keychain service for tunnel configurations (wg-quick text, one item per tunnel).
    public static let keychainService = "cc.oxtun.Oxtun.tunnels"
    /// File name of the CLI control socket in ~/Library/Application Support/<appBundleID>/control/.
    public static let controlSocketName = "control.sock"
}

// MARK: - Keys

/// A 32-byte Curve25519 key (private, public or preshared), carried as raw bytes.
public struct WGKey: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: Data

    /// Fails unless `rawValue` is exactly 32 bytes.
    public init?(rawValue: Data) {
        guard rawValue.count == 32 else { return nil }
        self.rawValue = rawValue
    }

    /// Standard base64 with padding, as used by wg(8). Fails on anything else.
    public init?(base64: String) {
        guard let data = Data(base64Encoded: base64), data.count == 32 else { return nil }
        self.rawValue = data
    }

    public var base64: String { rawValue.base64EncodedString() }

    /// Never prints key material: keys are redacted in logs and string interpolation.
    public var description: String { "WGKey(redacted)" }

    public init(from decoder: Decoder) throws {
        let string = try decoder.singleValueContainer().decode(String.self)
        guard let key = WGKey(base64: string) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid WireGuard key"))
        }
        self = key
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(base64)
    }
}

// MARK: - Addresses

/// An IPv4 or IPv6 network in CIDR form. `address` keeps host bits as written
/// (interface addresses need them); use `networkAddress` for routing.
public struct IPCIDR: Hashable, Sendable, Codable, CustomStringConvertible {
    public enum Family: String, Sendable, Codable { case v4, v6 }

    public let family: Family
    /// 4 or 16 bytes, network byte order.
    public let addressBytes: Data
    public let prefixLength: Int

    public init?(family: Family, addressBytes: Data, prefixLength: Int) {
        let width = family == .v4 ? 4 : 16
        guard addressBytes.count == width, (0...(width * 8)).contains(prefixLength) else { return nil }
        self.family = family
        self.addressBytes = addressBytes
        self.prefixLength = prefixLength
    }

    // `init?(_ string: String)`, `description` ("10.0.0.2/24"), `addressString`,
    // `networkAddress`, `contains(_:)`, `overlaps(_:)`, `subnetMaskString` are
    // implemented in IPCIDR+Parsing.swift.

    public init(from decoder: Decoder) throws {
        let string = try decoder.singleValueContainer().decode(String.self)
        guard let value = IPCIDR(string) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid CIDR \(string)"))
        }
        self = value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// A peer endpoint as written in a config: a hostname or IP literal, plus port.
public struct Endpoint: Hashable, Sendable, CustomStringConvertible {
    /// Hostname, IPv4 literal, or IPv6 literal WITHOUT brackets.
    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    // `init?(_ string: String)` (accepts "host:port", "1.2.3.4:51820", "[::1]:51820"),
    // `description` (re-brackets IPv6) and `isIPLiteral` are implemented in Endpoint+Parsing.swift.
}

// MARK: - Tunnel configuration (wg-quick semantics)

public struct InterfaceConfig: Hashable, Sendable {
    public var privateKey: WGKey
    public var addresses: [IPCIDR]
    public var listenPort: UInt16?
    public var mtu: UInt16?
    /// DNS server IP literals, in order.
    public var dnsServers: [String]
    /// DNS search domains (the non-IP entries of wg-quick's `DNS =` line).
    public var dnsSearchDomains: [String]
    /// Replaces `dnsServers` when set (the `EncryptedDNS` directive, see WgQuick.swift).
    public var encryptedDNS: EncryptedDNS?
    /// The only domains the tunnel's DNS answers for; empty leaves it to `networkPlan()`
    /// (the `DNSMatchDomains` directive).
    public var dnsMatchDomains: [String]

    public init(privateKey: WGKey, addresses: [IPCIDR] = [], listenPort: UInt16? = nil, mtu: UInt16? = nil,
                dnsServers: [String] = [], dnsSearchDomains: [String] = [],
                encryptedDNS: EncryptedDNS? = nil, dnsMatchDomains: [String] = []) {
        self.privateKey = privateKey
        self.addresses = addresses
        self.listenPort = listenPort
        self.mtu = mtu
        self.dnsServers = dnsServers
        self.dnsSearchDomains = dnsSearchDomains
        self.encryptedDNS = encryptedDNS
        self.dnsMatchDomains = dnsMatchDomains
    }
}

public struct PeerConfig: Hashable, Sendable {
    public var publicKey: WGKey
    public var presharedKey: WGKey?
    public var endpoint: Endpoint?
    public var allowedIPs: [IPCIDR]
    public var persistentKeepalive: UInt16?

    public init(publicKey: WGKey, presharedKey: WGKey? = nil, endpoint: Endpoint? = nil,
                allowedIPs: [IPCIDR] = [], persistentKeepalive: UInt16? = nil) {
        self.publicKey = publicKey
        self.presharedKey = presharedKey
        self.endpoint = endpoint
        self.allowedIPs = allowedIPs
        self.persistentKeepalive = persistentKeepalive
    }
}

/// A complete tunnel. Contains secrets: persist ONLY in the Keychain, as
/// wg-quick text (see `TunnelConfig.wgQuickText` / `init(wgQuick:name:)` in WgQuick.swift).
public struct TunnelConfig: Hashable, Sendable {
    public var name: String
    public var interface: InterfaceConfig
    public var peers: [PeerConfig]

    public init(name: String, interface: InterfaceConfig, peers: [PeerConfig] = []) {
        self.name = name
        self.interface = interface
        self.peers = peers
    }
}

// MARK: - Engine documents (JSON over the C ABI, see engine/include/oxtun_engine.h)

public struct EngineConfig: Sendable, Codable, Equatable {
    public struct Peer: Sendable, Codable, Equatable {
        public var publicKey: WGKey
        public var presharedKey: WGKey?
        /// Resolved literal: "203.0.113.7:51820" or "[2001:db8::1]:51820".
        public var endpoint: String?
        public var allowedIPs: [IPCIDR]
        public var persistentKeepalive: UInt16?

        public init(publicKey: WGKey, presharedKey: WGKey? = nil, endpoint: String? = nil,
                    allowedIPs: [IPCIDR] = [], persistentKeepalive: UInt16? = nil) {
            self.publicKey = publicKey
            self.presharedKey = presharedKey
            self.endpoint = endpoint
            self.allowedIPs = allowedIPs
            self.persistentKeepalive = persistentKeepalive
        }

        enum CodingKeys: String, CodingKey {
            case publicKey = "public_key"
            case presharedKey = "preshared_key"
            case endpoint
            case allowedIPs = "allowed_ips"
            case persistentKeepalive = "persistent_keepalive"
        }
    }

    public var privateKey: WGKey
    public var listenPort: UInt16?
    /// 68...4064 (the engine's packet buffers are fixed-size).
    public var mtu: UInt16
    /// `if_nametoindex` of the physical interface the engine's UDP socket must use, so a
    /// full tunnel cannot route the engine's own packets into itself. nil = not bound.
    public var bindInterfaceIndex: UInt32?
    public var peers: [Peer]

    public init(privateKey: WGKey, listenPort: UInt16? = nil, mtu: UInt16,
                bindInterfaceIndex: UInt32? = nil, peers: [Peer]) {
        self.privateKey = privateKey
        self.listenPort = listenPort
        self.mtu = mtu
        self.bindInterfaceIndex = bindInterfaceIndex
        self.peers = peers
    }

    enum CodingKeys: String, CodingKey {
        case privateKey = "private_key"
        case listenPort = "listen_port"
        case mtu
        case bindInterfaceIndex = "bind_interface_index"
        case peers
    }
}

public struct EngineStats: Sendable, Codable, Equatable {
    public struct Peer: Sendable, Codable, Equatable {
        public var publicKey: WGKey
        public var endpoint: String?
        /// Seconds since the last completed handshake. Keeps counting after the session
        /// is dropped; nil only if there has been none since the engine started.
        public var lastHandshakeAgeSecs: UInt64?
        /// A session exists now (dropped by rebind, resume, and 180 s after the last handshake).
        public var hasSession: Bool
        /// No session, and handshake messages were sent within the last 15 s.
        public var handshakePending: Bool
        public var rxBytes: UInt64
        public var txBytes: UInt64

        public init(publicKey: WGKey, endpoint: String? = nil, lastHandshakeAgeSecs: UInt64? = nil,
                    hasSession: Bool = false, handshakePending: Bool = false,
                    rxBytes: UInt64 = 0, txBytes: UInt64 = 0) {
            self.publicKey = publicKey
            self.endpoint = endpoint
            self.lastHandshakeAgeSecs = lastHandshakeAgeSecs
            self.hasSession = hasSession
            self.handshakePending = handshakePending
            self.rxBytes = rxBytes
            self.txBytes = txBytes
        }

        enum CodingKeys: String, CodingKey {
            case publicKey = "public_key"
            case endpoint
            case lastHandshakeAgeSecs = "last_handshake_age_secs"
            case hasSession = "has_session"
            case handshakePending = "handshake_pending"
            case rxBytes = "rx_bytes"
            case txBytes = "tx_bytes"
        }
    }

    public var listenPort: UInt16?
    /// A UDP socket is bound and receiving. Also false while suspended and while there
    /// are no peers; when a bind fails the engine retries by itself.
    public var transportUp: Bool
    /// The utun reported end of file: the interface is gone and the tunnel must be cancelled.
    public var tunClosed: Bool
    public var peers: [Peer]

    public init(listenPort: UInt16? = nil, transportUp: Bool = true, tunClosed: Bool = false,
                peers: [Peer] = []) {
        self.listenPort = listenPort
        self.transportUp = transportUp
        self.tunClosed = tunClosed
        self.peers = peers
    }

    enum CodingKeys: String, CodingKey {
        case listenPort = "listen_port"
        case transportUp = "transport_up"
        case tunClosed = "tun_closed"
        case peers
    }
}

// MARK: - App <-> extension messages (NETunnelProviderSession.sendProviderMessage, JSON)

public enum ProviderRequest: Sendable, Codable, Equatable {
    /// Live statistics and health.
    case status
    /// The tunnel's most recent timeline entries (at most 200), oldest first.
    case events
    /// Force DNS re-resolution of endpoints and a fresh handshake.
    case reconnect
    /// Store `wgQuick` as the extension's copy for `tunnelID`, or delete that copy when
    /// `wgQuick` is nil, without affecting the running tunnel. Answered with `.ok` or `.failure`.
    case store(tunnelID: String, wgQuick: String?)
    /// Delete the extension's copies of all tunnels that are not listed, without affecting the
    /// running tunnel. Answered with `.ok` or `.failure`.
    case prune(TunnelListing)
}

/// Every tunnel that had a VPN configuration when the app listed them.
public struct TunnelListing: Sendable, Codable, Equatable {
    public var tunnelIDs: Set<UUID>
    /// When the listing began, in seconds since 1970 (`WireCodec` dates are whole seconds). A
    /// tunnel's configuration is saved before its copy is handed over, so a copy written earlier
    /// than this belongs to a listed tunnel or a deleted one; about a later copy the listing says nothing.
    public var listedAt: TimeInterval

    public init(tunnelIDs: Set<UUID>, listedAt: Date) {
        self.tunnelIDs = tunnelIDs
        self.listedAt = listedAt.timeIntervalSince1970
    }
}

public enum ProviderResponse: Sendable, Codable, Equatable {
    case status(TunnelRuntimeStatus)
    case events([TunnelEvent])
    case ok
    case failure(String)
}

/// What "connected" really means: derived from handshakes, not from NEVPNStatus.
public enum TunnelHealth: String, Sendable, Codable {
    /// Engine running, no peer has completed a handshake yet.
    case handshaking
    /// Nothing is wrong: a peer has a session, or the tunnel is idle with nothing owed.
    case healthy
    /// A peer that should be answering has not completed a handshake for 180 seconds.
    case stale
    /// Waiting for a usable network path or for endpoint DNS.
    case waitingForNetwork
}

public struct TunnelRuntimeStatus: Sendable, Codable, Equatable {
    public var health: TunnelHealth
    public var interfaceName: String?
    public var stats: EngineStats
    /// Endpoint hostname -> literal currently in use, e.g. "vpn.example.com:51820" -> "203.0.113.7:51820".
    public var resolvedEndpoints: [String: String]
    public var startedAt: Date
    public var engineVersion: String

    public init(health: TunnelHealth, interfaceName: String? = nil, stats: EngineStats = .init(),
                resolvedEndpoints: [String: String] = [:], startedAt: Date, engineVersion: String) {
        self.health = health
        self.interfaceName = interfaceName
        self.stats = stats
        self.resolvedEndpoints = resolvedEndpoints
        self.startedAt = startedAt
        self.engineVersion = engineVersion
    }
}

public struct TunnelEvent: Sendable, Codable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Codable {
        case started, stopped, handshake, endpointChanged, networkChanged, sleep, wake, reconnect, warning, error
    }

    /// Increasing within one tunnel's provider, starting at 1.
    public var id: UInt64
    public var date: Date
    public var kind: Kind
    /// Human readable, already redacted (no key material).
    public var message: String

    public init(id: UInt64, date: Date, kind: Kind, message: String) {
        self.id = id
        self.date = date
        self.kind = kind
        self.message = message
    }
}

// MARK: - CLI <-> app control protocol (Unix socket, one JSON object per line)

public enum ControlRequest: Sendable, Codable, Equatable {
    case list
    case status(tunnel: String?)
    case up(tunnel: String)
    case down(tunnel: String)
    case reconnect(tunnel: String)
    /// Import wg-quick text under `name`. Fails if the name exists unless `replace`.
    case importConfig(name: String, wgQuick: String, replace: Bool)
    case remove(tunnel: String)
    /// Redacted diagnostics bundle (config with keys removed, routes, events).
    case diagnostics(tunnel: String)
}

public struct TunnelSummary: Sendable, Codable, Equatable, Identifiable {
    public enum State: String, Sendable, Codable {
        case disconnected, connecting, connected, reasserting, disconnecting, invalid
    }

    public var id: UUID
    public var name: String
    public var state: State
    public var addresses: [IPCIDR]
    /// Union of all peers' AllowedIPs.
    public var routes: [IPCIDR]
    public var onDemand: Bool
    /// Present while the tunnel is up.
    public var runtime: TunnelRuntimeStatus?
    /// Why the last start or stop failed, in the user's words. Managed tunnels carry only the
    /// generic administrator message. Nil when nothing failed.
    public var lastError: String?
    /// A peer has completed a handshake since the tunnel came up. Set for managed tunnels too,
    /// whose `runtime` withholds peer statistics.
    public var hasCompletedHandshake: Bool
    /// Whether the tunnel is set to block connections outside it. Nil from an app that predates the setting.
    public var blocksOutsideTunnel: Bool?

    public init(id: UUID, name: String, state: State, addresses: [IPCIDR] = [], routes: [IPCIDR] = [],
                onDemand: Bool = false, runtime: TunnelRuntimeStatus? = nil, lastError: String? = nil,
                hasCompletedHandshake: Bool = false, blocksOutsideTunnel: Bool? = nil) {
        self.id = id
        self.name = name
        self.state = state
        self.addresses = addresses
        self.routes = routes
        self.onDemand = onDemand
        self.runtime = runtime
        self.lastError = lastError
        self.hasCompletedHandshake = hasCompletedHandshake
        self.blocksOutsideTunnel = blocksOutsideTunnel
    }
}

public enum ControlResponse: Sendable, Codable, Equatable {
    case tunnels([TunnelSummary])
    case ok(message: String)
    case diagnostics(String)
    case failure(message: String)
}

// MARK: - Managed deployment (MDM)

/// Keys an administrator sets for the app's preference domain (the app bundle id)
/// through a configuration profile. They are honoured only when forced by a profile
/// (`CFPreferencesAppValueIsForced`), so a user cannot turn management on or off.
public enum ManagedPolicyKey {
    /// Bool. True puts the app in managed mode: tunnels come only from MDM VPN payloads
    /// and the user cannot add, edit, duplicate, export or delete them.
    public static let managed = "Managed"
    /// Bool, default true. False removes the user's connect/disconnect control; the
    /// administrator's on-demand rules in the VPN payload decide when the tunnel is up.
    public static let allowUserToggle = "AllowUserToggle"
    /// Bool, default true. A managed app still updates itself whenever the update can be
    /// installed without administrator credentials; it never asks a managed user for them.
    /// False turns the updater off so the administrator deploys versions.
    public static let allowUpdates = "AllowUpdates"
    /// Bool, default false. True turns "Block connections outside the tunnel" on for every tunnel
    /// the user created. Unlike the other keys it does not need `managed`: under management only a
    /// profile's tunnels run, and those carry their own flags in the VPN payload.
    public static let blockOutsideTunnel = "BlockOutsideTunnel"
}

/// Key inside the MDM VPN payload's `VendorConfig` dictionary holding the tunnel's
/// wg-quick text. macOS delivers `VendorConfig` to the extension as its provider
/// configuration. A profile-delivered configuration therefore sits in macOS's
/// world-readable VPN preferences; see docs/MDM.md.
public enum ManagedVPNPayloadKey {
    public static let wgQuick = OxtunIdentifiers.wgQuickConfigKey
}

public struct ManagedPolicy: Sendable, Equatable {
    public var isManaged: Bool
    public var allowUserToggle: Bool
    /// Whether the app may check for and install its own updates.
    public var allowUpdates: Bool
    /// Whether the user's own tunnels must block connections outside them.
    public var requiresBlocking: Bool

    public init(isManaged: Bool, allowUserToggle: Bool, allowUpdates: Bool, requiresBlocking: Bool = false) {
        self.isManaged = isManaged
        self.allowUserToggle = allowUserToggle
        self.allowUpdates = allowUpdates
        self.requiresBlocking = requiresBlocking
    }

    /// The default when no profile manages the app: the user owns their tunnels.
    public static let standalone = ManagedPolicy(isManaged: false, allowUserToggle: true,
                                                 allowUpdates: true)
}
