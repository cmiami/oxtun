import CryptoKit
import Foundation

extension WGKey {
    /// A fresh private key, clamped the same way `wg genkey` clamps its output.
    public static func generatePrivate() -> WGKey {
        var bytes = Array(Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        bytes[0] &= 248
        bytes[31] = (bytes[31] & 127) | 64
        return WGKey(rawValue: Data(bytes))!
    }

    /// The Curve25519 public key for this private key, as `wg pubkey` prints it.
    public var publicKey: WGKey {
        // CryptoKit checks only the length, which a WGKey always has, and clamps internally.
        let privateKey = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawValue)
        return WGKey(rawValue: privateKey.publicKey.rawRepresentation)!
    }
}

// Without these, dump() and debugPrint() walk the stored bytes and print the key.
extension WGKey: CustomDebugStringConvertible, CustomReflectable {
    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: EmptyCollection<Mirror.Child>(), displayStyle: .struct)
    }
}
