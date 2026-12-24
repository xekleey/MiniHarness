import Foundation
import Testing
@testable import MiniHarness
import MiniAgentCore
import MiniRuntimeSPI

private actor MCPTestSecretVault: SecretVault {
    private var storage: [String: String] = [:]

    func setSecret(_ value: String, forKey key: String) async throws {
        let valid = try SecretKeyValidator.validate(key)
        guard !value.isEmpty else { throw SecretVaultError.emptyValue }
        storage[valid] = value
    }

    func secret(forKey key: String) async throws -> String? {
        storage[try SecretKeyValidator.validate(key)]
    }

    func deleteSecret(forKey key: String) async throws {
        storage.removeValue(forKey: try SecretKeyValidator.validate(key))
    }

    func allKeys() async throws -> [String] {
        storage.keys.sorted()
    }

    func allSecretValues() async throws -> [String] {
        Array(storage.values)
    }
}

@Suite("MCP App Store, JSON Importer & UI Presentation")
struct MCPAppIntegrationTests {
    @Test("MCPServerStore hydrates synchronously on Frame 0, deduplicates slugs, and cleans up Keychain secrets on delete")
    func serverStorePersistenceAndCleanup() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-mcp-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let url = tempDir.appendingPathComponent("mcp_servers.json")
        let vault = MCPTestSecretVault()
        let redactor = try Redactor()

        let store = try MCPServerStore(storageURL: url, secretVault: vault, redactor: redactor)
        #expect(store.currentServers.isEmpty)

        let s1ID = MCPServerID()
        let bearerKey = MCPServerStore.bearerSecretKey(for: s1ID)
        try await store.saveSecret("tok-super-secret-bearer-999", forKey: bearerKey)

        let s1 = MCPServerConfiguration(
            id: s1ID,
            displayName: "GitHub",
            transport: .streamableHTTP(url: URL(string: "https://mcp.github.example.com")!, auth: .bearer(secretKey: bearerKey))
        )
        let s2 = MCPServerConfiguration(
            displayName: "GitHub",
            transport: .legacySSE(url: URL(string: "https://legacy.github.example.com/sse")!, auth: .none)
        )

        let saved1 = try await store.upsert(s1)
        let saved2 = try await store.upsert(s2)
        #expect(saved1.slug == "github")
        #expect(saved2.slug == "github_2")
        #expect(store.currentServers.count == 2)
        #expect(redactor.redact("bearer=tok-super-secret-bearer-999") == "bearer=[REDACTED]")

        // Reopen store synchronously -> Frame-0 `currentServers` is hydrated immediately!
        let reopened = try MCPServerStore(storageURL: url, secretVault: vault, redactor: redactor)
        #expect(reopened.currentServers.map(\.id) == [saved1.id, saved2.id])

        // Deleting s1 removes its Keychain bearer token cleanly.
        try await reopened.delete(serverID: saved1.id)
        #expect(try await vault.secret(forKey: bearerKey) == nil)
        #expect(reopened.currentServers.count == 1)
    }

    @Test("MCPConfigJSONImporter imports HTTP Bearer, Legacy SSE, and local stdio with automatic Keychain secret extraction")
    func jsonImporterValidationAndSecretExtraction() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-mcp-import-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let vault = MCPTestSecretVault()
        let redactor = try Redactor()
        let store = try MCPServerStore(
            storageURL: tempDir.appendingPathComponent("mcp_servers.json"),
            secretVault: vault,
            redactor: redactor
        )

        let json = """
        {
          "mcpServers": {
            "docs": {
              "url": "https://docs.example.com/mcp",
              "headers": {
                "Authorization": "Bearer docs-token-abcdef1234"
              }
            },
            "legacy": {
              "type": "sse",
              "url": "https://legacy.example.com/sse"
            },
            "local_py": {
              "command": "python3",
              "args": ["-m", "my_mcp"],
              "env": {
                "LOG_LEVEL": "debug",
                "OPENAI_API_KEY": "sk-secret-local-env-987654"
              }
            }
          }
        }
        """

        let imported = try await store.importFromJSON(json)
        #expect(imported.count == 3)

        let docs = imported.first(where: { $0.displayName == "docs" })
        if case .streamableHTTP(_, .bearer(let key), _) = docs?.transport {
            #expect(try await vault.secret(forKey: key) == "docs-token-abcdef1234")
        } else {
            Issue.record("Expected docs server to import as Streamable HTTP with Keychain Bearer auth")
        }

        let legacy = imported.first(where: { $0.displayName == "legacy" })
        if case .legacySSE(let u, _, _) = legacy?.transport {
            #expect(u.absoluteString == "https://legacy.example.com/sse")
        } else {
            Issue.record("Expected legacy server to import as Legacy SSE")
        }

        let local = imported.first(where: { $0.displayName == "local_py" })
        #expect(local?.effectiveScope == .workspaceOnly)
        if case .stdio(let cmd, let args, _, let env, let secretEnv, _) = local?.transport {
            #expect(cmd == "python3")
            #expect(args == ["-m", "my_mcp"])
            #expect(env["LOG_LEVEL"] == "debug")
            #expect(env["OPENAI_API_KEY"] == nil)
            let vaultKey = try #require(secretEnv["OPENAI_API_KEY"])
            #expect(try await vault.secret(forKey: vaultKey) == "sk-secret-local-env-987654")
        } else {
            Issue.record("Expected local_py to import as stdio with secret env separated into Keychain")
        }
    }

    @Test("ToolGroupBlockCell formats MCP wire tool names and resource meta-tools cleanly")
    @MainActor
    func mcpToolCardTitleFormatting() {
        #expect(ToolGroupBlockCell.displayTitle(for: "mcp__github__search_issues") == "github · search_issues")
        #expect(!ToolGroupBlockCell.displayTitle(for: "mcp_list_resources").isEmpty)
        #expect(!ToolGroupBlockCell.displayTitle(for: "mcp_read_resource").isEmpty)
    }
}
