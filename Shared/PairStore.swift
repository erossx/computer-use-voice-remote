import Foundation
import Security

/// Stores the UUID for one paired peer, without including it in diagnostics.
struct PairStore {
    private let service: String
    private let account = "paired-peer"

    init() { self.init(service: "kr.leeslab.VoiceRemote.pairing") }

    /// A distinct service isolates test items from the application's pairing.
    init(service: String) { self.service = service }

    struct Record {
        let key: String
        let legacy: Bool
    }

    func load() throws -> Record? {
        var query = try itemQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status, operation: "Read pairing")
        guard let data = result as? Data, let text = String(data:data,encoding:.utf8) else {throw StoreError.invalidValue}
        let legacy = !text.hasPrefix("v2:")
        let key = legacy ? text : String(text.dropFirst(3))
        guard UUID(uuidString:key) != nil else {throw StoreError.invalidValue}
        return Record(key:key,legacy:legacy)
    }

    func save(_ code: String) throws {
        guard UUID(uuidString: code) != nil else { throw StoreError.invalidValue }
        let query = try itemQuery()
        var attributes: [String: Any] = [kSecValueData as String: Data(("v2:" + code).utf8)]
        #if !os(macOS)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addition = try itemQuery(adding: true)
            addition.merge(attributes) { _, new in new }
            let added = SecItemAdd(addition as CFDictionary, nil)
            if added == errSecDuplicateItem {
                // Another caller may have created the single item after our update.
                try check(SecItemUpdate(query as CFDictionary, attributes as CFDictionary),
                          operation: "Update pairing")
            } else {
                try check(added, operation: "Save pairing")
            }
        } else {
            try check(status, operation: "Update pairing")
        }
    }

    func delete() throws {
        let status = SecItemDelete(try itemQuery() as CFDictionary)
        if status != errSecItemNotFound { try check(status, operation: "Delete pairing") }
    }

    private func itemQuery(adding: Bool = false) throws -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        #if os(macOS)
        // The unentitled Mac release uses the standard login keychain explicitly.
        // Legacy keychains do not implement iOS accessibility/migration classes:
        // access here follows the login keychain's lock state, with no iCloud sync.
        var keychain: SecKeychain?
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Keychains/login.keychain-db").path
        try check(SecKeychainOpen(path, &keychain), operation: "Open login keychain")
        guard let keychain else { throw StoreError.keychainUnavailable }
        query[kSecUseDataProtectionKeychain as String] = false
        if adding {
            query[kSecUseKeychain as String] = keychain
        } else {
            query[kSecMatchSearchList as String] = [keychain]
        }
        #endif
        return query
    }

    private func check(_ status: OSStatus, operation: String) throws {
        guard status == errSecSuccess else { throw StoreError.status(operation, status) }
    }

    private enum StoreError: LocalizedError {
        case invalidValue
        case keychainUnavailable
        case status(String, OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalidValue: return "The saved pairing value is not a valid UUID."
            case .keychainUnavailable: return "The login keychain is unavailable."
            case .status(let operation, let status): return "\(operation) failed (Keychain status \(status))."
            }
        }
    }
}
