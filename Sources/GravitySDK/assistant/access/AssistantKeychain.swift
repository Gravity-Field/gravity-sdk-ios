import CryptoKit
import Foundation
import Security

/// Strings kept in the Keychain of this device, readable after the first unlock.
/// Unreadable entries are dropped. Calls block and must not run on the main thread.
internal final class AssistantKeychain {

    static let shared = AssistantKeychain()

    private static let TAG = "AssistantStorage"
    private static let service = "ai.gravityfield.gravity-sdk.assistant"

    private init() {}

    func read(_ key: String) -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            GravityLogger.i(prefix: Self.TAG, "Stored value is unavailable: OSStatus \(status)")
            return nil
        }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            GravityLogger.i(prefix: Self.TAG, "Stored value is unreadable")
            remove(key)
            return nil
        }
        return value
    }

    /// Returns false if the value could not be stored.
    @discardableResult
    func write(_ key: String, _ value: String) -> Bool {
        let data = Data(value.utf8)
        var status = SecItemUpdate(
            baseQuery(key) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if status == errSecItemNotFound {
            var attributes = baseQuery(key)
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            GravityLogger.i(prefix: Self.TAG, "Value is kept in memory only: OSStatus \(status)")
            return false
        }
        return true
    }

    func remove(_ key: String) {
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            GravityLogger.i(prefix: Self.TAG, "Stored value is not removed: OSStatus \(status)")
        }
    }

    private func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account(key),
        ]
    }

    /// Hashed so that section and uid are not stored in plain text.
    private func account(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
