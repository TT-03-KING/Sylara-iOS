import Foundation
import Observation
import Security
import WebKit

/// The signed-in state of the online source.
///
/// Everything that needs an account on the provider side is gated on the
/// `MUSIC_U` cookie, so this type's whole job is to hold one cookie string and
/// put it somewhere it survives a relaunch.
///
/// The cookie is a bearer credential — anyone holding it can act as the user —
/// so it goes to the keychain rather than `UserDefaults`, which is backed up and
/// readable from the app container.
@MainActor
@Observable
final class OnlineSession {
    private static let cookieAccount = "online.session.cookie"

    /// A ready-to-send `Cookie` header value, or empty when signed out.
    private(set) var cookie: String

    var isLoggedIn: Bool { !cookie.isEmpty }

    init() {
        cookie = KeychainStore.string(for: Self.cookieAccount) ?? ""
        if !cookie.isEmpty {
            AppLog.log("Online session restored from keychain")
        }
    }

    /// Takes the cookie the login web view produced.
    ///
    /// Only `MUSIC_U` is strictly required to be signed in, but the whole header
    /// is kept: the site also wants `__csrf` for anything that writes, and
    /// hand-picking cookie names is how a login that "worked" turns into requests
    /// that are silently treated as anonymous.
    func adopt(cookie newValue: String) {
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        cookie = trimmed
        KeychainStore.set(trimmed, for: Self.cookieAccount)
        AppLog.log("Online session adopted, cookie fields=\(trimmed.split(separator: ";").count)")
    }

    /// Signs out locally and clears the web view's own storage.
    ///
    /// Both halves matter: leaving the web data store in place means the next
    /// time the login sheet opens, the site is still signed in and the sheet
    /// closes instantly — which reads as "the logout did not work".
    func signOut() async {
        cookie = ""
        KeychainStore.remove(Self.cookieAccount)
        await Self.clearWebData()
        AppLog.log("Online session signed out")
    }

    private static func clearWebData() async {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await withCheckedContinuation { continuation in
            store.removeData(ofTypes: types, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }
}

/// Minimal keychain wrapper for one string value.
///
/// Deliberately not a general-purpose helper: the app has exactly one secret, and
/// a general one invites storing things that should not be stored.
private enum KeychainStore {
    private static let service = "com.sylara.ios.online"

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
