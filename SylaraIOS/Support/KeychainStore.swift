import Foundation
import Security

/// Minimal keychain wrapper for the online session cookies.
///
/// Deliberately not a general-purpose helper: the app stores exactly one kind of
/// secret — a provider session cookie — and a general one invites storing things
/// that should not be stored.
///
/// It lives in its own file now because there is one entry per account instead
/// of one for the install. The account *name* is the store's own key
/// (`account.<slot>.cookie`), so several accounts can hold a cookie at once
/// without one overwriting another.
enum KeychainStore {
    /// Shared service identifier. Changing it orphans every stored cookie, which
    /// reads to the user as "all accounts were logged out".
    static let service = "com.sylara.ios.online"

    static func set(_ value: String, for account: String) {
        guard let data = value.data(using: .utf8) else { return }
        // Update-then-add: `SecItemAdd` fails with `errSecDuplicateItem` once the
        // item exists, and a silent failure here would mean the login never
        // survives a relaunch.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert.merge(attributes) { current, _ in current }
            SecItemAdd(insert as CFDictionary, nil)
        }
    }

    static func string(for account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return value
    }

    static func remove(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
