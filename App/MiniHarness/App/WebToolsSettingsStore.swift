import Foundation
import MiniAgentCore
import MiniRuntimeSPI

/// Persistent store for built-in Web & Browser tool switches, search provider configuration,
/// and Keychain-backed search API keys (automatically synced with `Redactor`).
actor WebToolsSettingsStore: WebToolsSettingsProviding {
    nonisolated let storageURL: URL

    private let secretVault: any SecretVault
    private let redactor: Redactor
    private var state: WebToolsRuntimeSettings
    private nonisolated let broadcaster: StateBroadcaster<WebToolsRuntimeSettings>

    init(
        storageURL: URL,
        secretVault: any SecretVault,
        redactor: Redactor
    ) {
        self.storageURL = storageURL.standardizedFileURL
        self.secretVault = secretVault
        self.redactor = redactor
        var loaded = Self.loadFromDisk(url: self.storageURL) ?? .default
        // App Store / loopback policy: external web tools never target host loopback.
        loaded.allowLoopbackAccess = false
        self.state = loaded
        self.broadcaster = StateBroadcaster(initialState: loaded)
    }

    nonisolated var currentSnapshot: WebToolsRuntimeSettings {
        broadcaster.currentState
    }

    nonisolated func currentWebToolsSettings() -> WebToolsRuntimeSettings {
        broadcaster.currentState
    }

    nonisolated func subscribe() -> AsyncStream<WebToolsRuntimeSettings> {
        broadcaster.subscribe()
    }

    func snapshot() -> WebToolsRuntimeSettings {
        state
    }

    @discardableResult
    func update(_ mutate: @Sendable (inout WebToolsRuntimeSettings) -> Void) throws -> WebToolsRuntimeSettings {
        var next = state
        mutate(&next)
        next.searXNGBaseURL = next.searXNGBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        next.customUserAgent = String(next.customUserAgent.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1024))
        next.allowLoopbackAccess = false
        guard next != state else { return state }
        state = next
        try persist()
        broadcaster.send(state)
        return state
    }

    // MARK: - Search Provider API Key Management (Keychain + Redactor)

    func apiKeyStatusByProvider() async -> [WebSearchProviderKind: Bool] {
        var map: [WebSearchProviderKind: Bool] = [:]
        for provider in WebSearchProviderKind.allCases {
            guard let keyName = provider.secretKeyName else {
                map[provider] = false
                continue
            }
            let value = try? await secretVault.secret(forKey: keyName)
            map[provider] = (value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        }
        return map
    }

    func saveAPIKey(_ rawValue: String, for provider: WebSearchProviderKind) async throws {
        guard let keyName = provider.secretKeyName else { return }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let prior = try? await secretVault.secret(forKey: keyName)
        if trimmed.isEmpty {
            try await secretVault.deleteSecret(forKey: keyName)
            if let prior, !prior.isEmpty {
                redactor.unregisterSecret(prior)
            }
        } else {
            try await secretVault.setSecret(trimmed, forKey: keyName)
            if let prior, prior != trimmed, !prior.isEmpty {
                redactor.unregisterSecret(prior)
            }
            redactor.registerSecret(trimmed)
        }
    }

    func deleteAPIKey(for provider: WebSearchProviderKind) async throws {
        guard let keyName = provider.secretKeyName else { return }
        let prior = try? await secretVault.secret(forKey: keyName)
        try await secretVault.deleteSecret(forKey: keyName)
        if let prior, !prior.isEmpty {
            redactor.unregisterSecret(prior)
        }
    }

    func syncRedactorFromVault() async {
        for provider in WebSearchProviderKind.allCases {
            guard let keyName = provider.secretKeyName else { continue }
            if let value = try? await secretVault.secret(forKey: keyName), !value.isEmpty {
                redactor.registerSecret(value)
            }
        }
    }

    // MARK: - Atomic Disk Persistence

    private func persist() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try AtomicFileWriter.write(data, to: storageURL)
    }

    private static func loadFromDisk(url: URL) -> WebToolsRuntimeSettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WebToolsRuntimeSettings.self, from: data)
    }
}
