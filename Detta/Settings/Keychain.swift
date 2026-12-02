import Foundation
import Security

/// The API keys, in the keychain. They never go near UserDefaults.
enum Keychain {
    private static let service = "io.tild.detta"
    private static let groqAccount = "groq-api-key"
    private static let elevenLabsAccount = "elevenlabs-api-key"

    static var groqAPIKey: String? {
        get { read(groqAccount) }
        set { store(newValue, groqAccount) }
    }

    /// ElevenLabs, for the Scribe live engine.
    static var elevenLabsAPIKey: String? {
        get { read(elevenLabsAccount) }
        set { store(newValue, elevenLabsAccount) }
    }

    private static func query(_ account: String, _ service: String = Keychain.service) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func read(_ account: String, from service: String = Keychain.service) -> String? {
        var query = query(account, service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Nil or empty deletes the key.
    private static func store(_ value: String?, _ account: String) {
        guard let value, !value.isEmpty else {
            SecItemDelete(query(account) as CFDictionary)
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        guard SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary) == errSecItemNotFound else { return }
        SecItemAdd(query(account).merging(attributes) { _, new in new } as CFDictionary, nil)
    }
}
