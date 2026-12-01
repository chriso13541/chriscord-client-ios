import Foundation
import Security

/// Keeps the unlocked account seed in the iOS Keychain ("Remember on this
/// iPhone"), so the passphrase (and its ~1s Argon2id) is only needed once.
/// Stored with ThisDeviceOnly: it never syncs to iCloud or goes into backups.
enum Keychain {
    private static let service = "net.generative-systems.chriscord"
    private static let account = "account-seed"

    static func saveSeed(_ seedHex: String) {
        deleteSeed()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: Data(seedHex.utf8),
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func loadSeed() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deleteSeed() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
