import Foundation
import Testing
@testable import MiniHarness
import MiniRuntimeSPI
import MiniAgentCore
import MiniTerminalUI
import MiniRuntimeTesting

@Suite("MiniHarness iOS Host & Runtime Integration")
struct MiniHarnessAppBaselineTests {
    @Test("iOS App links MiniHarnessKit products cleanly")
    func linksCorePackage() {
        #expect(MiniRuntimeSPIMetadata.moduleName == "MiniRuntimeSPI")
        #expect(MiniAgentCoreMetadata.moduleName == "MiniAgentCore")
        #expect(MiniTerminalUIMetadata.moduleName == "MiniTerminalUI")
        #expect(MiniRuntimeTestingMetadata.moduleName == "MiniRuntimeTesting")
    }

    @Test("Runtime SPI contract suite passes cleanly on InMemoryMockRuntime")
    func verifiesRuntimeContracts() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-rt-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: tempBase)
        }

        // Test target constructs InMemoryMockRuntime explicitly to exercise SPI contracts deterministically.
        let mockRuntime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
        try await RuntimeContractTestSuite.verifyAll(runtime: mockRuntime)
        await mockRuntime.shutdown()
    }

    @Test("KeychainSecretVault persists, updates, lists, syncs to Redactor, and deletes secrets on iOS")
    func verifiesKeychainSecretVaultOnIOS() async throws {
        let testService = "dev.miniharness.tests.\(UUID().uuidString.lowercased())"
        let vault = KeychainSecretVault(service: testService)

        let keyA = "provider.openai.key"
        let keyB = "provider.anthropic.key"
        let secretA1 = "sk-proj-TestKeychainSecretValue111111"
        let secretA2 = "sk-proj-RotatedKeychainSecretValue222222"
        let secretB = "custom-nonpattern-secret-xyz987654"

        defer {
            Task {
                try? await vault.deleteSecret(forKey: keyA)
                try? await vault.deleteSecret(forKey: keyB)
            }
        }

        #expect(try await vault.secret(forKey: keyA) == nil)
        #expect(try await vault.allKeys().isEmpty)

        try await vault.setSecret(secretA1, forKey: keyA)
        try await vault.setSecret(secretB, forKey: keyB)
        #expect(try await vault.secret(forKey: keyA) == secretA1)
        #expect(try await vault.secret(forKey: keyB) == secretB)
        #expect(try await vault.allKeys() == [keyB, keyA])

        // Update existing Keychain item via SecItemUpdate path.
        try await vault.setSecret(secretA2, forKey: keyA)
        #expect(try await vault.secret(forKey: keyA) == secretA2)

        // Sync from real Keychain into Redactor and verify exact scrubbing.
        let redactor = try Redactor()
        try await redactor.sync(from: vault)
        let scrubbed = redactor.redact("leaked: \(secretB) and \(secretA2)")
        #expect(!scrubbed.contains(secretB))
        #expect(!scrubbed.contains(secretA2))

        // Delete & verify removal.
        try await vault.deleteSecret(forKey: keyA)
        try await vault.deleteSecret(forKey: keyB)
        #expect(try await vault.secret(forKey: keyA) == nil)
        #expect(try await vault.secret(forKey: keyB) == nil)
        #expect(try await vault.allKeys().isEmpty)
    }
}
