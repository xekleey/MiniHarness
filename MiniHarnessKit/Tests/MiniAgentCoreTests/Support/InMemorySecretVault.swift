import Foundation
import MiniAgentCore

/// Isolated in-memory `SecretVault` strictly for unit tests in `MiniAgentCoreTests`.
/// Never compiled into production `MiniAgentCore` or `MiniHarness` binaries.
actor InMemorySecretVault: SecretVault {
    private var storage: [String: String] = [:]

    func setSecret(_ value: String, forKey key: String) async throws {
        let validKey = try SecretKeyValidator.validate(key)
        guard !value.isEmpty else {
            throw SecretVaultError.emptyValue
        }
        storage[validKey] = value
    }

    func secret(forKey key: String) async throws -> String? {
        let validKey = try SecretKeyValidator.validate(key)
        return storage[validKey]
    }

    func deleteSecret(forKey key: String) async throws {
        let validKey = try SecretKeyValidator.validate(key)
        storage.removeValue(forKey: validKey)
    }

    func allKeys() async throws -> [String] {
        storage.keys.sorted()
    }

    func allSecretValues() async throws -> [String] {
        storage.values.sorted()
    }
}
