import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - Subagent Settings Snapshot

struct SubagentSettingsSnapshot: Codable, Sendable, Equatable, Hashable {
    var maxConcurrentSubagents: Int
    /// Optional per-role model override keyed by `SubagentRole.rawValue`.
    /// When absent (or pointing to a deleted/keyless profile), the role inherits the parent session's active model.
    var modelOverrides: [String: ActiveModelSelection]

    init(
        maxConcurrentSubagents: Int = SubagentCoordinatorConfiguration.standard.maxConcurrentSubagents,
        modelOverrides: [String: ActiveModelSelection] = [:]
    ) {
        self.maxConcurrentSubagents = min(
            max(SubagentCoordinatorConfiguration.minConcurrentSubagents, maxConcurrentSubagents),
            SubagentCoordinatorConfiguration.maxConcurrentSubagentsCeiling
        )
        self.modelOverrides = modelOverrides
    }

    func modelOverride(for role: SubagentRole) -> ActiveModelSelection? {
        modelOverrides[role.rawValue]
    }
}

// MARK: - SubagentSettingsStore

/// Persistent store for subagent concurrency cap & per-role model routing overrides.
/// Uses `AtomicFileWriter` + `StateBroadcaster` for Frame-0 hydration and live Settings updates.
actor SubagentSettingsStore {
    nonisolated let storageURL: URL

    private var state: SubagentSettingsSnapshot
    private nonisolated let broadcaster: StateBroadcaster<SubagentSettingsSnapshot>

    init(storageURL: URL) {
        self.storageURL = storageURL.standardizedFileURL
        let loaded = Self.loadFromDisk(url: self.storageURL) ?? SubagentSettingsSnapshot()
        self.state = loaded
        self.broadcaster = StateBroadcaster(initialState: loaded)
    }

    nonisolated var currentSnapshot: SubagentSettingsSnapshot {
        broadcaster.currentState
    }

    nonisolated func subscribe() -> AsyncStream<SubagentSettingsSnapshot> {
        broadcaster.subscribe()
    }

    func snapshot() -> SubagentSettingsSnapshot {
        state
    }

    @discardableResult
    func setMaxConcurrentSubagents(_ limit: Int) throws -> SubagentSettingsSnapshot {
        let clamped = min(
            max(SubagentCoordinatorConfiguration.minConcurrentSubagents, limit),
            SubagentCoordinatorConfiguration.maxConcurrentSubagentsCeiling
        )
        guard state.maxConcurrentSubagents != clamped else { return state }
        state.maxConcurrentSubagents = clamped
        try persist()
        broadcaster.send(state)
        return state
    }

    @discardableResult
    func setModelOverride(
        _ selection: ActiveModelSelection?,
        for role: SubagentRole
    ) throws -> SubagentSettingsSnapshot {
        if let selection {
            state.modelOverrides[role.rawValue] = selection
        } else {
            state.modelOverrides.removeValue(forKey: role.rawValue)
        }
        try persist()
        broadcaster.send(state)
        return state
    }

    @discardableResult
    func clearAllOverrides() throws -> SubagentSettingsSnapshot {
        guard !state.modelOverrides.isEmpty else { return state }
        state.modelOverrides.removeAll()
        try persist()
        broadcaster.send(state)
        return state
    }

    private func persist() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try AtomicFileWriter.write(data, to: storageURL)
    }

    private static func loadFromDisk(url: URL) -> SubagentSettingsSnapshot? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(SubagentSettingsSnapshot.self, from: data) else {
            return nil
        }
        return SubagentSettingsSnapshot(
            maxConcurrentSubagents: decoded.maxConcurrentSubagents,
            modelOverrides: decoded.modelOverrides
        )
    }
}

// MARK: - Production Subagent Model Resolver

/// Resolves each subagent role's `SubagentModelRoute` from `SubagentSettingsStore` + `LLMProfileStore`,
/// falling back cleanly to the parent session's active `ConfigurableLLMProvider` when no override is configured
/// or when a bound profile/key is unavailable.
struct AppSubagentModelResolver: SubagentModelResolver, Sendable {
    let settingsStore: SubagentSettingsStore
    let profileStore: LLMProfileStore
    let defaultProvider: ConfigurableLLMProvider

    func resolveModelRoute(
        for role: SubagentRole,
        parentSessionID _: SessionID
    ) async -> SubagentModelRoute {
        let profileSnapshot = await profileStore.snapshot()
        let contextSettings = profileSnapshot.contextSettings

        // 1. Check per-role model override if configured and valid.
        let settings = await settingsStore.snapshot()
        if let selection = settings.modelOverride(for: role),
           let profile = profileSnapshot.profiles.first(where: { $0.id == selection.profileID }),
           let hasKey = try? await profileStore.hasAPIKey(for: profile),
           hasKey,
           let endpoint = try? profile.makeEndpointConfiguration(for: selection.modelID) {
            let concreteProvider = defaultProvider.makeProvider(for: endpoint)
            return SubagentModelRoute(
                provider: concreteProvider,
                modelID: endpoint.modelID,
                contextWindowTokens: endpoint.contextWindowTokens,
                maxOutputTokens: endpoint.maxOutputTokens,
                temperature: endpoint.temperature,
                reasoning: endpoint.reasoning,
                enablePromptCaching: endpoint.enablePromptCaching,
                autoCompactionEnabled: contextSettings.autoCompactionEnabled,
                compactionHighWatermarkRatio: contextSettings.compactionHighWatermarkRatio
            )
        }

        // 2. Inherit parent session's active model & context parameters.
        if let activeEndpoint = defaultProvider.activeEndpoint {
            return SubagentModelRoute(
                provider: defaultProvider,
                modelID: activeEndpoint.modelID,
                contextWindowTokens: activeEndpoint.contextWindowTokens,
                maxOutputTokens: activeEndpoint.maxOutputTokens,
                temperature: activeEndpoint.temperature,
                reasoning: activeEndpoint.reasoning,
                enablePromptCaching: activeEndpoint.enablePromptCaching,
                autoCompactionEnabled: contextSettings.autoCompactionEnabled,
                compactionHighWatermarkRatio: contextSettings.compactionHighWatermarkRatio
            )
        }

        return SubagentModelRoute(
            provider: defaultProvider,
            modelID: defaultProvider.defaultModelID,
            contextWindowTokens: defaultProvider.contextWindowTokens,
            autoCompactionEnabled: contextSettings.autoCompactionEnabled,
            compactionHighWatermarkRatio: contextSettings.compactionHighWatermarkRatio
        )
    }
}
