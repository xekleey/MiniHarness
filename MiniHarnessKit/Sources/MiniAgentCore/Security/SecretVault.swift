import Foundation
#if canImport(Security)
import Security
#endif

public enum SecretVaultError: Error, Sendable, Equatable, LocalizedError {
    case invalidKey(String)
    case emptyValue
    case encodingFailure
    case keychainFailure(status: Int32, operation: String)

    public var errorDescription: String? {
        switch self {
        case .invalidKey(let key):
            return "Invalid secret key '\(key)'. Keys must be non-empty and contain no control characters."
        case .emptyValue:
            return "Secret value must not be empty."
        case .encodingFailure:
            return "Unable to encode or decode secret value as UTF-8."
        case .keychainFailure(let status, let operation):
            return "Keychain operation '\(operation)' failed with OSStatus \(status)."
        }
    }
}

/// Abstract secret storage protocol.
/// Production iOS/macOS binaries bind `KeychainSecretVault`; test targets supply an isolated test double.
public protocol SecretVault: Sendable {
    func setSecret(_ value: String, forKey key: String) async throws
    func secret(forKey key: String) async throws -> String?
    func deleteSecret(forKey key: String) async throws
    func allKeys() async throws -> [String]
    func allSecretValues() async throws -> [String]
}

public enum SecretVaultNamespace {
    public static let sshACPSecretPrefix = "miniharness.ssh.acp."

    /// Canonical Keychain key for an SSH ACP agent profile's secret environment entry.
    public static func sshACPVaultKey(profileID: UUID, name: String) -> String {
        "\(sshACPSecretPrefix)\(profileID.uuidString.lowercased()).\(name)"
    }
}

public enum SecretKeyValidator {
    public static func validate(_ key: String) throws -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == key else {
            throw SecretVaultError.invalidKey(key)
        }
        guard !key.contains("\0"), !key.contains("\n"), !key.contains("\r") else {
            throw SecretVaultError.invalidKey(key)
        }
        return key
    }
}

#if canImport(Security)
/// Apple Keychain-backed `SecretVault` using `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
///
/// Actor isolation eliminates TOCTOU races between `SecItemAdd` and `SecItemUpdate`.
/// Never swallows Keychain errors or falls back to plaintext storage.
public actor KeychainSecretVault: SecretVault {
    public static let defaultService = "dev.miniharness.secrets"

    public let service: String
    public let accessGroup: String?

    public init(service: String = KeychainSecretVault.defaultService, accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func setSecret(_ value: String, forKey key: String) async throws {
        let validKey = try SecretKeyValidator.validate(key)
        guard !value.isEmpty else {
            throw SecretVaultError.emptyValue
        }
        guard let valueData = value.data(using: .utf8) else {
            throw SecretVaultError.encodingFailure
        }

        var addQuery = baseQuery(account: validKey)
        addQuery[kSecValueData as String] = valueData
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }
        if addStatus == errSecDuplicateItem {
            let matchQuery = baseQuery(account: validKey)
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: valueData,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(matchQuery as CFDictionary, attributesToUpdate as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw SecretVaultError.keychainFailure(status: updateStatus, operation: "SecItemUpdate")
            }
            return
        }
        throw SecretVaultError.keychainFailure(status: addStatus, operation: "SecItemAdd")
    }

    public func secret(forKey key: String) async throws -> String? {
        let validKey = try SecretKeyValidator.validate(key)
        var query = baseQuery(account: validKey)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw SecretVaultError.keychainFailure(status: status, operation: "SecItemCopyMatching")
        }
        guard let data = result as? Data, let decoded = String(data: data, encoding: .utf8) else {
            throw SecretVaultError.encodingFailure
        }
        return decoded
    }

    public func deleteSecret(forKey key: String) async throws {
        let validKey = try SecretKeyValidator.validate(key)
        let query = baseQuery(account: validKey)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretVaultError.keychainFailure(status: status, operation: "SecItemDelete")
        }
    }

    public func allKeys() async throws -> [String] {
        var query = baseQuery(account: nil)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw SecretVaultError.keychainFailure(status: status, operation: "SecItemCopyMatching(allKeys)")
        }
        guard let items = result as? [[String: Any]] else {
            throw SecretVaultError.encodingFailure
        }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    public func allSecretValues() async throws -> [String] {
        var query = baseQuery(account: nil)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw SecretVaultError.keychainFailure(status: status, operation: "SecItemCopyMatching(allSecretValues)")
        }
        guard let items = result as? [Data] else {
            throw SecretVaultError.encodingFailure
        }
        var values: [String] = []
        values.reserveCapacity(items.count)
        for data in items {
            guard let string = String(data: data, encoding: .utf8) else {
                throw SecretVaultError.encodingFailure
            }
            if !string.isEmpty {
                values.append(string)
            }
        }
        return values
    }

    private func baseQuery(account: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}
#endif
