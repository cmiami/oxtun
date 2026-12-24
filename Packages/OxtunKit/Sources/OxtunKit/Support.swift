import Foundation

/// Non-secret per-tunnel settings, stored by the app in UserDefaults.
public struct TunnelPreferences: Codable, Equatable, Sendable {
    public var onDemand: Bool
    /// On-demand disconnects on these Wi-Fi networks, or with `onDemandOnlyListed` on all others.
    public var trustedSSIDs: [String]
    /// Turns the list around: on Wi-Fi, on-demand connects only on the networks in `trustedSSIDs`.
    public var onDemandOnlyListed: Bool
    /// Whether on-demand also applies on wired networks.
    public var onDemandEthernet: Bool
    public var group: String?
    /// The kill switch: traffic meant for the tunnel never leaves outside it.
    public var blockOutsideTunnel: Bool
    /// With `blockOutsideTunnel`: hosts on the local network stay reachable directly.
    public var allowLocalNetwork: Bool

    public init() {
        onDemand = false
        trustedSSIDs = []
        onDemandOnlyListed = false
        onDemandEthernet = true
        group = nil
        blockOutsideTunnel = false
        allowLocalNetwork = true
    }

    // Missing keys fall back to defaults so preferences saved by an older build still load.
    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        onDemand = try container.decodeIfPresent(Bool.self, forKey: .onDemand) ?? onDemand
        trustedSSIDs = try container.decodeIfPresent([String].self, forKey: .trustedSSIDs) ?? trustedSSIDs
        onDemandOnlyListed = try container.decodeIfPresent(Bool.self, forKey: .onDemandOnlyListed) ?? onDemandOnlyListed
        onDemandEthernet = try container.decodeIfPresent(Bool.self, forKey: .onDemandEthernet) ?? onDemandEthernet
        group = try container.decodeIfPresent(String.self, forKey: .group)
        blockOutsideTunnel = try container.decodeIfPresent(Bool.self, forKey: .blockOutsideTunnel) ?? blockOutsideTunnel
        allowLocalNetwork = try container.decodeIfPresent(Bool.self, forKey: .allowLocalNetwork) ?? allowLocalNetwork
    }
}

public enum Format {
    /// "42.8 MB". Units are powers of 1024, matching what wg(8) reports.
    public static func bytes(_ count: UInt64) -> String {
        let units = ["KB", "MB", "GB", "TB", "PB", "EB"]
        if count < 1024 { return "\(count) B" }
        // Hand-rolled rather than ByteCountFormatter so output does not vary with the user's locale.
        var scaled = Double(count) / 1024
        var unit = 0
        // 1023.96 KB would print as "1024.0 KB"; move up a unit instead.
        while scaled >= 1023.95, unit < units.count - 1 {
            scaled /= 1024
            unit += 1
        }
        let tenths = Int((scaled * 10).rounded())
        return "\(tenths / 10).\(tenths % 10) \(units[unit])"
    }

    /// "8 seconds ago".
    public static func age(seconds: UInt64) -> String {
        switch seconds {
        case 0: return "just now"
        case ..<60: return plural(seconds, "second")
        case ..<3600: return plural(seconds / 60, "minute")
        case ..<86400: return plural(seconds / 3600, "hour")
        default: return plural(seconds / 86400, "day")
        }
    }

    private static func plural(_ value: UInt64, _ unit: String) -> String {
        "\(value) \(unit)\(value == 1 ? "" : "s") ago"
    }
}

/// The JSON encoding shared by the app, the extension, the CLI and the engine.
public enum WireCodec {
    /// Compact single-line JSON with sorted keys and ISO 8601 dates (whole seconds).
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        // Never pretty-printed: the control socket carries one JSON object per line.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}
