import Foundation
import OxtunKit

/// Throwaway deterministic keys; never real credentials.
func testKey(_ seed: UInt8) -> WGKey {
    WGKey(rawValue: Data((0..<32).map { UInt8(truncatingIfNeeded: Int($0) * 7 + Int(seed)) }))!
}

func cidr(_ text: String) -> IPCIDR {
    guard let value = IPCIDR(text) else { fatalError("bad test CIDR \(text)") }
    return value
}

func hexData(_ hex: String) -> Data {
    var data = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        data.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return data
}

func sampleConfig(name: String = "sample", peers: [PeerConfig]? = nil) -> TunnelConfig {
    TunnelConfig(
        name: name,
        interface: InterfaceConfig(privateKey: testKey(1), addresses: [cidr("10.0.0.2/32")]),
        peers: peers ?? [PeerConfig(publicKey: testKey(2), endpoint: Endpoint(host: "vpn.example.com", port: 51820),
                                    allowedIPs: [cidr("10.0.0.0/24")])])
}

func parseError(_ text: String) -> WgQuickError? {
    do {
        _ = try TunnelConfig(wgQuick: text, name: "t")
        return nil
    } catch {
        return error
    }
}

func parsed(_ text: String) throws -> WgQuickImport {
    try TunnelConfig.parse(wgQuick: text, name: "t")
}

/// Every string a caller could show for an import: messages, codes and ids.
func everythingShown(_ check: ImportCheck) -> String {
    check.issues.flatMap { [$0.message, $0.id, String(describing: $0.code)] }.joined(separator: "\n")
}
