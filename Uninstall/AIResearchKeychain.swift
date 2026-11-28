import Foundation
import Security

enum AIResearchKeychain {
    private static func item(for provider: AIResearchProvider) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Bundle.main.bundleIdentifier ?? "ch.lkmc.Uninstall",
            kSecAttrAccount as String: "\(provider.rawValue)-api-key",
        ]
    }

    static func hasKey(for provider: AIResearchProvider) throws -> Bool {
        let status = SecItemCopyMatching(item(for: provider) as CFDictionary, nil)
        if status == errSecItemNotFound { return false }
        try check(status)
        return true
    }

    static func load(for provider: AIResearchProvider) throws -> String? {
        var query = item(for: provider)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw StorageError.unavailable
        }
        return key
    }

    static func save(_ input: String, for provider: AIResearchProvider) throws {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...1024).contains(key.utf8.count),
              key.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw StorageError.invalidKey
        }

        let item = item(for: provider)
        let attributes = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let newItem = item.merging(attributes) { _, new in new }
            try check(SecItemAdd(newItem as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    static func remove(for provider: AIResearchProvider) throws {
        let status = SecItemDelete(item(for: provider) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw StorageError.unavailable }
    }

    private enum StorageError: LocalizedError {
        case invalidKey
        case unavailable

        var errorDescription: String? {
            switch self {
            case .invalidKey: "Enter an API key without spaces."
            case .unavailable: "Uninstall couldn’t access the macOS Keychain."
            }
        }
    }
}
