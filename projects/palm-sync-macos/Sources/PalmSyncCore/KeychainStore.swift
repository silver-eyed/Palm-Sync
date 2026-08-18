import Foundation
#if canImport(Security)
import Security
#endif

#if canImport(Security)
/// Minimal Keychain wrapper for OAuth tokens and service credentials.
/// Tokens must never land in UserDefaults or on disk in plain text.
public struct KeychainStore: Sendable {
    public let service: String

    public init(service: String = "br.com.ferrarezi.palm-sync") {
        self.service = service
    }

    public enum KeychainError: Error, LocalizedError {
        case unexpectedStatus(OSStatus)

        public var errorDescription: String? {
            switch self {
            case let .unexpectedStatus(status): "Keychain error (status \(status))"
            }
        }
    }

    public func set(_ value: Data, for account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [kSecValueData as String: value]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = value
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(addStatus) }
        } else if updateStatus != errSecSuccess {
            throw KeychainError.unexpectedStatus(updateStatus)
        }
    }

    public func get(_ account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw KeychainError.unexpectedStatus(status)
        }
    }

    public func remove(_ account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}
#else
/// Non-Darwin fallback: there is no Keychain outside Apple platforms. Stores
/// credentials in a per-service JSON file under the user's home directory,
/// permissioned 0600. This is NOT hardware-backed like Keychain — it's a
/// functional stand-in so PalmSyncCore compiles and runs on Linux, not a
/// security-equivalent replacement.
public struct KeychainStore: Sendable {
    public let service: String

    public init(service: String = "br.com.ferrarezi.palm-sync") {
        self.service = service
    }

    public enum KeychainError: Error, LocalizedError {
        case unexpectedStatus(Int32)
        case fileAccessFailed(String)

        public var errorDescription: String? {
            switch self {
            case let .unexpectedStatus(status): "Credential store error (status \(status))"
            case let .fileAccessFailed(message): "Credential store file error: \(message)"
            }
        }
    }

    private var storeURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir = home.appendingPathComponent(".palm-sync", isDirectory: true)
        return dir.appendingPathComponent("credentials-\(service).json")
    }

    private func loadStore() throws -> [String: Data] {
        let url = storeURL
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        let encoded = try JSONDecoder().decode([String: String].self, from: data)
        return encoded.reduce(into: [:]) { result, pair in
            result[pair.key] = Data(base64Encoded: pair.value)
        }
    }

    private func saveStore(_ store: [String: Data]) throws {
        let dir = storeURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoded = store.mapValues { $0.base64EncodedString() }
        let data = try JSONEncoder().encode(encoded)
        try data.write(to: storeURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
    }

    public func set(_ value: Data, for account: String) throws {
        var store = try loadStore()
        store[account] = value
        try saveStore(store)
    }

    public func get(_ account: String) throws -> Data? {
        try loadStore()[account]
    }

    public func remove(_ account: String) throws {
        var store = try loadStore()
        store.removeValue(forKey: account)
        try saveStore(store)
    }
}
#endif
