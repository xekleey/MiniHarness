import Foundation
import Testing
import MiniAgentCore
import MiniRuntimeSPI

@Suite("SecretVault & Dual-Track Redactor")
struct SecurityTests {
    @Test("SecretVault enforces key/value validation and CRUD semantics")
    func secretVaultContract() async throws {
        let vault = InMemorySecretVault()

        await #expect(throws: SecretVaultError.invalidKey("")) {
            try await vault.setSecret("value", forKey: "")
        }
        await #expect(throws: SecretVaultError.invalidKey(" leading")) {
            try await vault.setSecret("value", forKey: " leading")
        }
        await #expect(throws: SecretVaultError.invalidKey("bad\nkey")) {
            try await vault.setSecret("value", forKey: "bad\nkey")
        }
        await #expect(throws: SecretVaultError.emptyValue) {
            try await vault.setSecret("", forKey: "openai.api_key")
        }

        #expect(try await vault.secret(forKey: "openai.api_key") == nil)

        try await vault.setSecret("sk-first-secret-value", forKey: "openai.api_key")
        try await vault.setSecret("ghp-second-secret-value", forKey: "github.token")
        #expect(try await vault.secret(forKey: "openai.api_key") == "sk-first-secret-value")
        #expect(try await vault.allKeys() == ["github.token", "openai.api_key"])

        // Overwrite existing key.
        try await vault.setSecret("sk-rotated-secret-value", forKey: "openai.api_key")
        #expect(try await vault.secret(forKey: "openai.api_key") == "sk-rotated-secret-value")

        // Delete existing & non-existing key (idempotent).
        try await vault.deleteSecret(forKey: "github.token")
        try await vault.deleteSecret(forKey: "nonexistent")
        #expect(try await vault.secret(forKey: "github.token") == nil)
        #expect(try await vault.allKeys() == ["openai.api_key"])
    }

    @Test("Redactor scrubs exact secrets (longest-first) and vault-synced secrets")
    func exactSecretRedaction() async throws {
        let vault = InMemorySecretVault()
        let shortPrefix = "my-secret-value"
        let longerToken = "my-secret-value-with-extended-suffix"
        try await vault.setSecret(shortPrefix, forKey: "k1")
        try await vault.setSecret(longerToken, forKey: "k2")
        try await vault.setSecret("abc", forKey: "too_short") // below 6-byte min length

        let redactor = try Redactor()
        try await redactor.sync(from: vault)

        let input = "token=\(longerToken) and short=\(shortPrefix) and word=abc"
        let output = redactor.redact(input)
        #expect(output == "token=[REDACTED] and short=[REDACTED] and word=abc")
        #expect(!output.contains(shortPrefix))
        #expect(!output.contains(longerToken))

        // Unregister removes exact redaction cleanly.
        redactor.unregisterSecret(longerToken)
        redactor.unregisterSecret(shortPrefix)
        #expect(redactor.redact("plain=\(shortPrefix)") == "plain=\(shortPrefix)")
    }

    @Test("Redactor scrubs mainstream API keys, Bearer headers, JWTs, PEM private keys, and KV assignments")
    func regexSignatureRedaction() throws {
        let redactor = try Redactor()

        let samples: [(label: String, raw: String, leakedSubstring: String)] = [
            ("OpenAI", "export KEY=sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ1234", "sk-proj-"),
            ("Anthropic", "key is sk-ant-api03-1234567890abcdefghijklmnop", "sk-ant-api03"),
            ("GitHub Classic", "ghp_1234567890abcdefghij1234567890abcd", "ghp_12345"),
            ("GitHub Fine-Grained", "github_pat_11AAAAAA00000000000000_BBBBBBBBBBBBBB", "github_pat_"),
            ("Google API", "AIzaSyD1234567890abcdefghijklmnopqrstuv", "AIzaSyD"),
            ("Google API Trailing Hyphen", "key=AIzaSyD1234567890abcdefghijklmnopqrst-- ", "AIzaSyD"),
            ("OpenAI Trailing Hyphen", "key=sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ1234- ", "sk-proj-"),
            ("AWS Key", "AKIAIOSFODNN7EXAMPLE", "AKIAIOSFODNN7EXAMPLE"),
            ("Slack", "xoxb-123456789012-123456789012-abcdef123456", "xoxb-1234"),
            ("Stripe", "sk_live_51H7xYz1234567890abcdef", "sk_live_51"),
            ("Auth Header", "Authorization: Bearer myTopSecretTokenValue999", "myTopSecretTokenValue999"),
            ("Basic Auth", "Authorization: Basic dXNlcjpwYXNzd29yZA==", "dXNlcjpwYXNzd29yZA=="),
            ("JWT", "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U", "dozjgNryP4J3"),
            (
                "PEM Key",
                """
                -----BEGIN RSA PRIVATE KEY-----
                MIIEowIBAAKCAQEAnFakeKeyMaterialLine1234567890
                -----END RSA PRIVATE KEY-----
                """,
                "MIIEowIBAAKCAQEA"
            ),
            ("KV Secret", #"{"password": "MyComplexPassword!2026"}"#, "MyComplexPassword!2026"),
        ]

        for sample in samples {
            let redacted = redactor.redact(sample.raw)
            #expect(!redacted.contains(sample.leakedSubstring), "Failed to redact \(sample.label)")
            #expect(redacted.contains(Redactor.defaultPlaceholder), "Missing placeholder for \(sample.label)")
            // Idempotency check: redacting an already-redacted string produces identical output.
            #expect(redactor.redact(redacted) == redacted, "Non-idempotent redaction for \(sample.label)")
        }

        // Preserve Authorization header key name while scrubbing token value.
        let authRedacted = redactor.redact("Authorization: Bearer secretToken12345678")
        #expect(authRedacted == "Authorization: Bearer [REDACTED]")

        // Non-sensitive prose passes through untouched.
        let benign = "Building Swift 6 package with 4 targets in /var/harness/workspace."
        #expect(redactor.redact(benign) == benign)

        // Binary data (invalid UTF-8) passes through untouched.
        let binary = Data([0xFF, 0xFE, 0x00, 0x80])
        #expect(redactor.redactUTF8Data(binary) == binary)

        // Invalid custom regex fails fast.
        #expect(throws: RedactorError.self) {
            _ = try RedactionRule(name: "broken", pattern: "[unclosed", replacementTemplate: "[X]")
        }
    }

    @Test("POSIXEnvironmentValidator enforces strict POSIX identifiers and blocks loader/shell injection keys")
    func posixEnvironmentValidatorContracts() throws {
        #expect(POSIXEnvironmentValidator.isValidKey("HTTP_PROXY"))
        #expect(POSIXEnvironmentValidator.isValidKey("_PRIVATE_2"))
        #expect(!POSIXEnvironmentValidator.isValidKey(""))
        #expect(!POSIXEnvironmentValidator.isValidKey("1INVALID"))
        #expect(!POSIXEnvironmentValidator.isValidKey("llm.provider.api_key"))
        #expect(!POSIXEnvironmentValidator.isValidKey("BAD-KEY"))
        #expect(!POSIXEnvironmentValidator.isValidKey("SPACE KEY"))

        try POSIXEnvironmentValidator.validate(name: "NODE_ENV", value: "production")
        try POSIXEnvironmentValidator.validate(name: "EMPTY_ALLOWED", value: "")

        #expect(throws: POSIXEnvironmentError.blockedName("LD_PRELOAD")) {
            try POSIXEnvironmentValidator.validate(name: "LD_PRELOAD", value: "/tmp/a.so")
        }
        #expect(throws: POSIXEnvironmentError.blockedName("DYLD_INSERT_LIBRARIES")) {
            try POSIXEnvironmentValidator.validate(name: "DYLD_INSERT_LIBRARIES", value: "/tmp/a.dylib")
        }
        #expect(throws: POSIXEnvironmentError.nulByteInValue(name: "FOO")) {
            try POSIXEnvironmentValidator.validate(name: "FOO", value: "abc\0def")
        }

        let id = UUID()
        let acpKey = SecretVaultNamespace.sshACPVaultKey(profileID: id, name: "ANTHROPIC_API_KEY")
        #expect(acpKey == "miniharness.ssh.acp.\(id.uuidString.lowercased()).ANTHROPIC_API_KEY")
    }
}
