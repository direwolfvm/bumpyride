import Foundation
import Security

/// Keychain-backed storage for the bumpyride-web bearer token.
///
/// Layout:
///   `kSecClass`          → `kSecClassGenericPassword`
///   `kSecAttrService`    → `"me.bumpyride.web"` (per `IOS_INTEGRATION.md`)
///   `kSecAttrAccount`    → the account's sign-in identifier (`/api/me`),
///                          which may be a username rather than an email
///   `kSecValueData`      → the raw token bytes (UTF-8 of the `br_…` string)
///   `kSecAttrAccessible` → `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
///
/// Using the identifier as the account attribute means the Keychain item
/// self-describes who it belongs to; loading returns it alongside the token so we show
/// "Connected as …" without a second round trip.  Only one connection is supported
/// at a time — saving replaces any previously stored item under the same service.
/// `nonisolated`-by-method: SecItem* operations are thread-safe and we want
/// `TokenStorage` to be usable from `SyncCoordinator`'s drain context (which crosses
/// actor boundaries) without forcing MainActor hops on every Keychain access.  The
/// project's `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` would otherwise scope this
/// class to the main actor.
final class TokenStorage {
    nonisolated let service: String

    nonisolated init(service: String = "me.bumpyride.web") {
        self.service = service
    }

    struct Stored: Equatable, Sendable {
        let token: String
        let identifier: String
    }

    enum StorageError: Error {
        case keychain(status: OSStatus)
        case malformed
    }

    /// Persist a token associated with the given identifier, atomically replacing any
    /// existing connection for this service.
    nonisolated func save(token: String, identifier: String) throws {
        // Remove any existing item under this service, regardless of account.
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: identifier,
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw StorageError.keychain(status: status)
        }
    }

    /// Return the stored credentials, or `nil` if nothing is saved.
    nonisolated func load() -> Stored? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let dict = result as? [String: Any],
              let data = dict[kSecValueData as String] as? Data,
              let identifier = dict[kSecAttrAccount as String] as? String,
              let token = String(data: data, encoding: .utf8)
        else { return nil }
        return Stored(token: token, identifier: identifier)
    }

    /// Remove the stored token (if any).  Safe to call when nothing is saved.
    nonisolated func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        SecItemDelete(query as CFDictionary)
    }
}
