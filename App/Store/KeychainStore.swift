import Foundation
import os
import Security
import OxtunKit

/// wg-quick text per tunnel, one generic password item each. This is the only
/// place the app keeps a configuration; the extension is handed the text when
/// the app starts a tunnel.
enum KeychainStore {
    struct KeychainError: UserFacingError {
        var errorDescription: String? { String(localized: "Couldn\u{2019}t save the tunnel to your Keychain. Unlock the Keychain and try again.") }
    }

    private static let log = Logger(subsystem: OxtunIdentifiers.appBundleID, category: "keychain")

    private static func baseQuery(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: OxtunIdentifiers.keychainService,
            kSecAttrAccount as String: id.uuidString,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    /// Nil only when there is no item. Any other failure throws: a locked or damaged item must not pass for a missing one.
    static func read(_ id: UUID) throws -> String? {
        var query = baseQuery(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, let text = String(data: data, encoding: .utf8) else {
            log.error("read failed: \(status)")
            throw BackendError.configurationUnreadable
        }
        return text
    }

    /// The tunnels that have an item.
    static func storedIDs() throws -> [UUID] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: OxtunIdentifiers.keychainService,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let list = items as? [[String: Any]] else {
            log.error("listing failed: \(status)")
            throw BackendError.configurationUnreadable
        }
        return list.compactMap { ($0[kSecAttrAccount as String] as? String).flatMap(UUID.init(uuidString:)) }
    }

    static func write(_ text: String, for id: UUID, label: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(text.utf8),
            kSecAttrLabel as String: "\(OxtunProduct.name): \(label)",
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(baseQuery(id) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let add = baseQuery(id).merging(attributes) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            log.error("write failed: \(status)")
            throw KeychainError()
        }
    }

    static func delete(_ id: UUID) throws {
        let status = SecItemDelete(baseQuery(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            log.error("delete failed: \(status)")
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
