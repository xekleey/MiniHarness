import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - Model-Native Reasoning Level & Per-Model Reasoning Configuration

/// Model-native reasoning effort levels (display labels intentionally stay as native API terminology).
enum ReasoningEffortLevel: String, CaseIterable, Codable, Identifiable, Sendable, Equatable, Hashable {
    case off
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max

    var id: String { rawValue }

    /// All selectable active levels excluding `.off`, in ascending intensity order.
    static let nonOffLevels: [ReasoningEffortLevel] = [.minimal, .low, .medium, .high, .xhigh, .max]

    /// Model-native unlocalized label rendered verbatim in UI (`Text(verbatim:)`).
    var nativeLabel: String {
        switch self {
        case .off: return "Off"
        case .minimal: return "Minimal"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "XHigh"
        case .max: return "Max"
        }
    }

    var llmReasoningEffort: LLMReasoningEffort? {
        switch self {
        case .off: return nil
        case .minimal: return .minimal
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        case .xhigh: return .xhigh
        case .max: return .max
        }
    }
}

/// Explicit, user-configurable reasoning capability & active effort level owned per model.
struct ModelReasoningConfig: Codable, Sendable, Equatable, Hashable {
    var isSupported: Bool
    /// Enabled non-`.off` levels in canonical order (`.off` is always selectable when `isSupported`).
    var supportedLevels: [ReasoningEffortLevel]
    /// Active level for this model (`.off` when `!isSupported`).
    var activeLevel: ReasoningEffortLevel

    static let unsupported = ModelReasoningConfig(
        isSupported: false,
        supportedLevels: [],
        activeLevel: .off
    )

    init(
        isSupported: Bool,
        supportedLevels: [ReasoningEffortLevel] = [.low, .medium, .high],
        activeLevel: ReasoningEffortLevel = .off
    ) {
        self.isSupported = isSupported
        let normalizedLevels = Self.normalizeLevels(supportedLevels, isSupported: isSupported)
        self.supportedLevels = normalizedLevels
        if !isSupported {
            self.activeLevel = .off
        } else if activeLevel == .off || normalizedLevels.contains(activeLevel) {
            self.activeLevel = activeLevel
        } else {
            self.activeLevel = normalizedLevels.first ?? .off
        }
    }

    private enum CodingKeys: String, CodingKey {
        case isSupported, supportedLevels, activeLevel
        // Decode-only key for schema migration of previously saved profiles.
        case mode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let supported: Bool
        if let explicit = try container.decodeIfPresent(Bool.self, forKey: .isSupported) {
            supported = explicit
        } else if let legacyMode = try container.decodeIfPresent(String.self, forKey: .mode) {
            supported = (legacyMode != "unsupported")
        } else {
            supported = false
        }
        let levels = try container.decodeIfPresent([ReasoningEffortLevel].self, forKey: .supportedLevels) ?? [.low, .medium, .high]
        let active = try container.decodeIfPresent(ReasoningEffortLevel.self, forKey: .activeLevel) ?? .off
        self.init(isSupported: supported, supportedLevels: levels, activeLevel: active)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isSupported, forKey: .isSupported)
        try container.encode(supportedLevels, forKey: .supportedLevels)
        try container.encode(activeLevel, forKey: .activeLevel)
    }

    var selectableLevels: [ReasoningEffortLevel] {
        guard isSupported else { return [] }
        return [.off] + supportedLevels
    }

    var wireDirective: LLMReasoningDirective {
        guard isSupported, let effort = activeLevel.llmReasoningEffort else {
            return .disabled
        }
        return .effort(effort)
    }

    static func normalizeLevels(_ raw: [ReasoningEffortLevel], isSupported: Bool) -> [ReasoningEffortLevel] {
        guard isSupported else { return [] }
        let wanted = Set(raw.filter { $0 != .off })
        let ordered = ReasoningEffortLevel.nonOffLevels.filter { wanted.contains($0) }
        return ordered.isEmpty ? [.low, .medium, .high] : ordered
    }
}

// MARK: - Discovered Model Metadata & Per-Model Configuration

/// Metadata parsed from `GET /v1/models` (preserving context window & max output when reported by gateways).
struct DiscoveredModelMetadata: Codable, Identifiable, Sendable, Equatable, Hashable {
    let id: String
    var displayName: String?
    var contextWindowTokens: Int?
    var maxOutputTokens: Int?

    init(
        id: String,
        displayName: String? = nil,
        contextWindowTokens: Int? = nil,
        maxOutputTokens: Int? = nil
    ) {
        self.id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = (trimmedName?.isEmpty == false && trimmedName != self.id) ? trimmedName : nil
        self.contextWindowTokens = contextWindowTokens.flatMap { $0 >= 1_024 ? $0 : nil }
        self.maxOutputTokens = maxOutputTokens.flatMap { $0 >= 256 ? $0 : nil }
    }
}

/// Origin of a model entry inside a provider profile.
enum ModelOrigin: String, Codable, Sendable, Equatable, Hashable {
    /// Discovered from the provider's `GET /models` endpoint.
    case discovered
    /// Added manually by the user.
    case custom
}

/// First-class per-model configuration owned inside a provider profile.
struct LLMModelConfig: Codable, Identifiable, Sendable, Equatable, Hashable {
    static let contextWindowPresets: [Int] = [
        32_000,
        64_000,
        128_000,
        200_000,
        256_000,
        400_000,
        1_000_000,
    ]

    static let maxOutputPresets: [Int] = [
        4_096,
        8_192,
        16_384,
        32_768,
        65_536,
    ]

    let id: String
    var displayName: String?
    var contextWindowTokens: Int
    var maxOutputTokens: Int
    var temperature: Double?
    var usesMaxCompletionTokens: Bool?
    var reasoning: ModelReasoningConfig
    /// Whether this model accepts image inputs (auto-derived from catalog/heuristics; user-overridable).
    var supportsVision: Bool
    /// Controls visibility in the Chat model switcher (toggling off preserves all configuration).
    var isEnabled: Bool
    /// Whether this model was discovered from `/models` or added manually.
    var source: ModelOrigin
    /// True once the user explicitly saves edits in `ModelConfigEditorView` (protects from catalog auto-refresh).
    var isCustomized: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case contextWindowTokens
        case maxOutputTokens
        case temperature
        case usesMaxCompletionTokens
        case reasoning
        case supportsVision
        case isEnabled
        case source
        case isCustomized
    }

    init(
        id: String,
        displayName: String? = nil,
        contextWindowTokens: Int = 128_000,
        maxOutputTokens: Int = 8_192,
        temperature: Double? = nil,
        usesMaxCompletionTokens: Bool? = nil,
        reasoning: ModelReasoningConfig = .unsupported,
        supportsVision: Bool? = nil,
        isEnabled: Bool = true,
        source: ModelOrigin = .custom,
        isCustomized: Bool = false
    ) {
        self.id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = (trimmedName?.isEmpty == false && trimmedName != self.id) ? trimmedName : nil
        self.contextWindowTokens = max(1_024, contextWindowTokens)
        self.maxOutputTokens = max(64, maxOutputTokens)
        self.temperature = temperature
        self.usesMaxCompletionTokens = usesMaxCompletionTokens
        self.reasoning = reasoning
        self.supportsVision = supportsVision ?? ModelMetadataCatalog.inferDefaultSupportsVision(forModelID: self.id)
        self.isEnabled = isEnabled
        self.source = source
        self.isCustomized = isCustomized
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawID = try container.decode(String.self, forKey: .id)
        let displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        let contextWindowTokens = try container.decodeIfPresent(Int.self, forKey: .contextWindowTokens) ?? 128_000
        let maxOutputTokens = try container.decodeIfPresent(Int.self, forKey: .maxOutputTokens) ?? 8_192
        let temperature = try container.decodeIfPresent(Double.self, forKey: .temperature)
        let usesMaxCompletionTokens = try container.decodeIfPresent(Bool.self, forKey: .usesMaxCompletionTokens)
        let reasoning = try container.decodeIfPresent(ModelReasoningConfig.self, forKey: .reasoning) ?? .unsupported
        let supportsVision = try container.decodeIfPresent(Bool.self, forKey: .supportsVision)
        let isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        let source = try container.decodeIfPresent(ModelOrigin.self, forKey: .source) ?? .custom
        let isCustomized = try container.decodeIfPresent(Bool.self, forKey: .isCustomized) ?? false

        self.init(
            id: rawID,
            displayName: displayName,
            contextWindowTokens: contextWindowTokens,
            maxOutputTokens: maxOutputTokens,
            temperature: temperature,
            usesMaxCompletionTokens: usesMaxCompletionTokens,
            reasoning: reasoning,
            supportsVision: supportsVision,
            isEnabled: isEnabled,
            source: source,
            isCustomized: isCustomized
        )
    }

    var effectiveDisplayName: String {
        if let displayName, !displayName.isEmpty {
            return displayName
        }
        return id
    }
}

/// Default per-model configuration builder backed by LiteLLM's `model_prices_and_context_window.json` catalog.
/// Precedence: API `/models` reported values > LiteLLM metadata catalog > safe protocol defaults.
enum ModelCatalogDefaults {
    static let builtInCatalog: ModelMetadataCatalog = ModelMetadataCatalogStore.loadBuiltInCatalog()

    static func makeDefaultConfig(
        id rawID: String,
        protocolKind: LLMProtocolKind,
        discovered: DiscoveredModelMetadata? = nil,
        catalog: ModelMetadataCatalog? = nil,
        isEnabled: Bool = true,
        source: ModelOrigin = .custom
    ) -> LLMModelConfig {
        let resolvedCatalog = catalog ?? builtInCatalog
        return resolvedCatalog.makeDefaultConfig(
            id: rawID,
            protocolKind: protocolKind,
            discovered: discovered,
            isEnabled: isEnabled,
            source: source
        )
    }
}

// MARK: - Provider Profile, Errors & Relay-First Presets

enum LLMProfileError: Error, Sendable, Equatable, LocalizedError {
    case emptyDisplayName
    case emptyModelID
    case invalidBaseURL(String)
    case invalidSecretKey(String)
    case profileNotFound(UUID)
    case modelNotFound(String)
    case noActiveSelection
    case missingAPIKey(profileName: String, secretKey: String)

    var errorDescription: String? {
        switch self {
        case .emptyDisplayName:
            return String(localized: "Provider name must not be empty.")
        case .emptyModelID:
            return String(localized: "Model identifier must not be empty.")
        case .invalidBaseURL(let raw):
            return String(localized: "Invalid endpoint URL '\(raw)'. Expected an http:// or https:// URL with a valid host.")
        case .invalidSecretKey(let key):
            return String(localized: "Invalid Keychain secret key '\(key)'.")
        case .profileNotFound(let id):
            return String(localized: "LLM provider profile '\(id.uuidString.lowercased())' was not found.")
        case .modelNotFound(let modelID):
            return String(localized: "Model '\(modelID)' is not configured in this provider.")
        case .noActiveSelection:
            return String(localized: "No active LLM model is selected. Add a provider and model in Settings.")
        case .missingAPIKey(let profileName, let secretKey):
            return String(localized: "API key '\(secretKey)' for provider '\(profileName)' is not stored in Keychain. Open Settings to configure it.")
        }
    }
}

/// Quick-fill endpoint templates inside the unified Add Provider form (`Custom` is the default).
enum ProviderQuickFillTemplate: String, CaseIterable, Identifiable, Sendable {
    case custom
    case openRouter
    case deepSeek
    case openAI
    case anthropic
    case gemini

    var id: String { rawValue }

    var localizedName: String {
        switch self {
        case .custom: return String(localized: "Custom")
        case .openRouter: return "OpenRouter"
        case .deepSeek: return "DeepSeek"
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .gemini: return "Gemini"
        }
    }

    var defaultProtocolKind: LLMProtocolKind {
        switch self {
        case .custom, .openRouter, .deepSeek:
            return .openAIChatCompletions
        case .openAI:
            return .openAIResponses
        case .anthropic:
            return .anthropicMessages
        case .gemini:
            return .geminiGenerateContent
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .custom: return ""
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .deepSeek: return "https://api.deepseek.com"
        case .openAI: return "https://api.openai.com"
        case .anthropic: return "https://api.anthropic.com"
        case .gemini: return "https://generativelanguage.googleapis.com"
        }
    }

    var defaultDisplayName: String {
        switch self {
        case .custom: return ""
        case .openRouter: return "OpenRouter"
        case .deepSeek: return "DeepSeek"
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .gemini: return "Gemini"
        }
    }
}

/// Non-secret persisted LLM endpoint connection + per-model configurations.
/// Secret API keys are NEVER stored in this struct or on disk; they live strictly in `SecretVault`.
struct LLMProviderProfile: Identifiable, Codable, Sendable, Equatable, Hashable {
    let id: UUID
    var displayName: String
    var protocolKind: LLMProtocolKind
    var baseURLString: String
    var apiKeySecretKey: String
    /// Unified single model list combining API-discovered and manually added models.
    var models: [LLMModelConfig]
    var requestTimeoutSeconds: TimeInterval

    init(
        id: UUID = UUID(),
        displayName: String,
        protocolKind: LLMProtocolKind,
        baseURLString: String,
        apiKeySecretKey: String? = nil,
        models: [LLMModelConfig] = [],
        requestTimeoutSeconds: TimeInterval = 120
    ) {
        self.id = id
        self.displayName = displayName
        self.protocolKind = protocolKind
        self.baseURLString = baseURLString
        if let provided = apiKeySecretKey?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            self.apiKeySecretKey = provided
        } else {
            let shortID = id.uuidString.prefix(8).lowercased()
            self.apiKeySecretKey = "llm.provider.\(shortID).api_key"
        }
        self.models = Self.deduplicatedModels(models)
        self.requestTimeoutSeconds = max(5, requestTimeoutSeconds)
    }

    var endpointHost: String {
        URLComponents(string: baseURLString.trimmingCharacters(in: .whitespacesAndNewlines))?.host ?? baseURLString
    }

    /// Models enabled for display & selection in the Chat model switcher.
    var enabledModels: [LLMModelConfig] {
        models.filter(\.isEnabled)
    }

    func modelConfig(for modelID: String) -> LLMModelConfig? {
        models.first(where: { $0.id == modelID })
    }

    func validateConnection() throws -> URL {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw LLMProfileError.emptyDisplayName
        }

        let trimmedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmedURL),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            throw LLMProfileError.invalidBaseURL(baseURLString)
        }

        do {
            _ = try SecretKeyValidator.validate(apiKeySecretKey)
        } catch {
            throw LLMProfileError.invalidSecretKey(apiKeySecretKey)
        }
        return url
    }

    static func resolvedChatEndpointURL(
        baseURL: URL,
        protocolKind: LLMProtocolKind,
        modelID: String = "{model}"
    ) -> URL {
        LLMProviderFactory.resolveEndpointURL(
            protocolKind: protocolKind,
            baseURL: baseURL,
            modelID: modelID
        )
    }

    /// Produces a core `LLMEndpointConfiguration` merging this provider's connection with the exact `LLMModelConfig`.
    func makeEndpointConfiguration(for modelID: String) throws -> LLMEndpointConfiguration {
        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw LLMProfileError.emptyModelID
        }
        let url = try validateConnection()
        guard let model = modelConfig(for: trimmedModel) else {
            throw LLMProfileError.modelNotFound(trimmedModel)
        }
        let validSecretKey = try SecretKeyValidator.validate(apiKeySecretKey)

        return LLMEndpointConfiguration(
            providerID: "profile-\(id.uuidString.lowercased())",
            protocolKind: protocolKind,
            baseURL: url,
            modelID: model.id,
            apiKeySecretKey: validSecretKey,
            contextWindowTokens: model.contextWindowTokens,
            maxOutputTokens: model.maxOutputTokens,
            temperature: model.temperature,
            reasoning: model.reasoning.wireDirective,
            enablePromptCaching: true,
            requestTimeoutSeconds: requestTimeoutSeconds,
            usesMaxCompletionTokens: model.usesMaxCompletionTokens,
            supportsStreamUsageOptions: true,
            supportsVision: model.supportsVision
        )
    }

    static func makeTemplate(_ kind: ProviderQuickFillTemplate) -> LLMProviderProfile {
        LLMProviderProfile(
            displayName: kind.defaultDisplayName,
            protocolKind: kind.defaultProtocolKind,
            baseURLString: kind.defaultBaseURL,
            models: []
        )
    }

    static func deduplicatedModels(_ raw: [LLMModelConfig]) -> [LLMModelConfig] {
        var seen: Set<String> = []
        var result: [LLMModelConfig] = []
        for model in raw {
            guard !model.id.isEmpty, seen.insert(model.id).inserted else { continue }
            result.append(model)
        }
        return result
    }

    static func deduplicatedDiscovered(_ raw: [DiscoveredModelMetadata]) -> [DiscoveredModelMetadata] {
        var seen: Set<String> = []
        var result: [DiscoveredModelMetadata] = []
        for item in raw {
            guard !item.id.isEmpty, seen.insert(item.id).inserted else { continue }
            result.append(item)
        }
        return result
    }
}

// MARK: - Active Model Selection & Global Context Management Settings

struct ActiveModelSelection: Codable, Sendable, Equatable, Hashable {
    var profileID: UUID
    var modelID: String
}

struct ContextManagementSettings: Codable, Sendable, Equatable, Hashable {
    static let defaultCompactionHighWatermarkRatio: Double = 0.78
    static let minHighWatermarkRatio: Double = 0.50
    static let maxHighWatermarkRatio: Double = 0.92

    var autoCompactionEnabled: Bool
    var compactionHighWatermarkRatio: Double

    init(
        autoCompactionEnabled: Bool = true,
        compactionHighWatermarkRatio: Double = Self.defaultCompactionHighWatermarkRatio
    ) {
        self.autoCompactionEnabled = autoCompactionEnabled
        self.compactionHighWatermarkRatio = min(
            max(Self.minHighWatermarkRatio, compactionHighWatermarkRatio),
            Self.maxHighWatermarkRatio
        )
    }

    var highWatermarkPercent: Int {
        Int((compactionHighWatermarkRatio * 100.0).rounded())
    }
}

// MARK: - Persisted Profile Store (v3 Clean Schema, Atomic Disk JSON for Non-Secret Metadata Only)

struct LLMProfileStoreSnapshot: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 3

    var schemaVersion: Int
    var profiles: [LLMProviderProfile]
    var activeSelection: ActiveModelSelection?
    var contextSettings: ContextManagementSettings

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        profiles: [LLMProviderProfile] = [],
        activeSelection: ActiveModelSelection? = nil,
        contextSettings: ContextManagementSettings = ContextManagementSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.profiles = profiles
        self.activeSelection = activeSelection
        self.contextSettings = contextSettings
    }

    static let empty = LLMProfileStoreSnapshot()
}

/// Summary returned when merging `GET /models` discovery results into a provider's unified model list.
struct MergeDiscoveredModelsResult: Sendable, Equatable {
    let snapshot: LLMProfileStoreSnapshot
    let totalDiscovered: Int
    let newlyAddedCount: Int
    let autoEnabledCount: Int
    let updatedMetadataCount: Int
}

/// Actor managing non-secret LLM provider & per-model configurations persisted atomically to disk,
/// coordinated with `SecretVault` and `Redactor` for API key security.
actor LLMProfileStore {
    /// Providers returning at most this many chat-compatible models on initial discovery auto-enable them.
    static let defaultAutoEnableChatModelThreshold = 25

    let storageURL: URL
    let secretVault: any SecretVault
    let redactor: Redactor

    private var state: LLMProfileStoreSnapshot {
        didSet {
            snapshotBroadcaster.send(state)
        }
    }
    private let snapshotBroadcaster: StateBroadcaster<LLMProfileStoreSnapshot>
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(
        storageURL: URL,
        secretVault: any SecretVault,
        redactor: Redactor
    ) throws {
        self.storageURL = storageURL.standardizedFileURL
        self.secretVault = secretVault
        self.redactor = redactor

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        self.encoder = encoder
        self.decoder = JSONDecoder()

        let initialState: LLMProfileStoreSnapshot
        if FileManager.default.fileExists(atPath: self.storageURL.path),
           let data = try? Data(contentsOf: self.storageURL),
           let decoded = try? decoder.decode(LLMProfileStoreSnapshot.self, from: data),
           decoded.schemaVersion == LLMProfileStoreSnapshot.currentSchemaVersion {
            initialState = Self.reconcileActiveSelection(decoded)
        } else {
            initialState = .empty
        }
        self.state = initialState
        self.snapshotBroadcaster = StateBroadcaster(initialState: initialState)
    }

    nonisolated var currentSnapshot: LLMProfileStoreSnapshot {
        snapshotBroadcaster.currentState
    }

    nonisolated func currentActiveModelContext() -> (profile: LLMProviderProfile, model: LLMModelConfig)? {
        Self.resolveActiveModelContext(in: snapshotBroadcaster.currentState)
    }

    func snapshot() -> LLMProfileStoreSnapshot {
        state
    }

    func activeModelContext() -> (profile: LLMProviderProfile, model: LLMModelConfig)? {
        Self.resolveActiveModelContext(in: state)
    }

    private static func resolveActiveModelContext(
        in snapshot: LLMProfileStoreSnapshot
    ) -> (profile: LLMProviderProfile, model: LLMModelConfig)? {
        guard let selection = snapshot.activeSelection,
              let profile = snapshot.profiles.first(where: { $0.id == selection.profileID }),
              let model = profile.modelConfig(for: selection.modelID),
              model.isEnabled else {
            return nil
        }
        return (profile, model)
    }

    @discardableResult
    func upsertProfile(
        _ profile: LLMProviderProfile,
        preferredActiveModelID: String? = nil,
        setActive: Bool = false
    ) throws -> LLMProfileStoreSnapshot {
        _ = try profile.validateConnection()
        var nextState = state
        if let index = nextState.profiles.firstIndex(where: { $0.id == profile.id }) {
            nextState.profiles[index] = profile
        } else {
            nextState.profiles.append(profile)
        }

        if setActive || nextState.activeSelection == nil {
            if let preferred = preferredActiveModelID,
               let preferredModel = profile.modelConfig(for: preferred),
               preferredModel.isEnabled {
                nextState.activeSelection = ActiveModelSelection(profileID: profile.id, modelID: preferred)
            } else if let firstEnabled = profile.enabledModels.first {
                nextState.activeSelection = ActiveModelSelection(profileID: profile.id, modelID: firstEnabled.id)
            }
        }

        nextState = Self.reconcileActiveSelection(nextState)
        try persist(nextState)
        state = nextState
        return state
    }

    @discardableResult
    func deleteProfile(_ id: UUID) throws -> LLMProfileStoreSnapshot {
        guard let index = state.profiles.firstIndex(where: { $0.id == id }) else {
            throw LLMProfileError.profileNotFound(id)
        }
        var nextState = state
        nextState.profiles.remove(at: index)
        if nextState.activeSelection?.profileID == id {
            nextState.activeSelection = nil
        }
        nextState = Self.reconcileActiveSelection(nextState)
        try persist(nextState)
        state = nextState
        return state
    }

    @discardableResult
    func selectActiveModel(profileID: UUID, modelID: String) throws -> LLMProfileStoreSnapshot {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LLMProfileError.emptyModelID
        }
        guard let profileIdx = state.profiles.firstIndex(where: { $0.id == profileID }) else {
            throw LLMProfileError.profileNotFound(profileID)
        }
        guard let modelIdx = state.profiles[profileIdx].models.firstIndex(where: { $0.id == trimmed }) else {
            throw LLMProfileError.modelNotFound(trimmed)
        }
        var nextState = state
        // Activating a model ensures it is enabled & visible in the Chat model switcher.
        nextState.profiles[profileIdx].models[modelIdx].isEnabled = true
        nextState.activeSelection = ActiveModelSelection(profileID: profileID, modelID: trimmed)
        try persist(nextState)
        state = nextState
        return state
    }

    @discardableResult
    func upsertModel(
        _ config: LLMModelConfig,
        in profileID: UUID,
        selectNow: Bool = false
    ) throws -> LLMProfileStoreSnapshot {
        guard !config.id.isEmpty else {
            throw LLMProfileError.emptyModelID
        }
        guard let index = state.profiles.firstIndex(where: { $0.id == profileID }) else {
            throw LLMProfileError.profileNotFound(profileID)
        }
        var nextState = state
        var updatedProfile = nextState.profiles[index]
        var normalizedConfig = config
        if selectNow {
            normalizedConfig.isEnabled = true
        }
        if let modelIdx = updatedProfile.models.firstIndex(where: { $0.id == normalizedConfig.id }) {
            updatedProfile.models[modelIdx] = normalizedConfig
        } else {
            updatedProfile.models.append(normalizedConfig)
        }
        nextState.profiles[index] = updatedProfile

        if selectNow || (nextState.activeSelection == nil && normalizedConfig.isEnabled) {
            nextState.activeSelection = ActiveModelSelection(profileID: profileID, modelID: normalizedConfig.id)
        }
        nextState = Self.reconcileActiveSelection(nextState)
        try persist(nextState)
        state = nextState
        return state
    }

    @discardableResult
    func removeModel(_ modelID: String, from profileID: UUID) throws -> LLMProfileStoreSnapshot {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LLMProfileError.emptyModelID
        }
        guard let index = state.profiles.firstIndex(where: { $0.id == profileID }) else {
            throw LLMProfileError.profileNotFound(profileID)
        }
        var nextState = state
        var updatedProfile = nextState.profiles[index]
        updatedProfile.models.removeAll { $0.id == trimmed }
        nextState.profiles[index] = updatedProfile
        nextState = Self.reconcileActiveSelection(nextState)
        try persist(nextState)
        state = nextState
        return state
    }

    /// Non-destructively toggles whether a model is enabled for Chat selection.
    /// Turning a model off preserves all customized context window, max output, and reasoning settings.
    @discardableResult
    func setModelEnabled(
        _ modelID: String,
        enabled: Bool,
        in profileID: UUID
    ) throws -> LLMProfileStoreSnapshot {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LLMProfileError.emptyModelID
        }
        guard let profileIdx = state.profiles.firstIndex(where: { $0.id == profileID }) else {
            throw LLMProfileError.profileNotFound(profileID)
        }
        guard let modelIdx = state.profiles[profileIdx].models.firstIndex(where: { $0.id == trimmed }) else {
            throw LLMProfileError.modelNotFound(trimmed)
        }
        var nextState = state
        nextState.profiles[profileIdx].models[modelIdx].isEnabled = enabled
        if enabled && nextState.activeSelection == nil {
            nextState.activeSelection = ActiveModelSelection(profileID: profileID, modelID: trimmed)
        }
        nextState = Self.reconcileActiveSelection(nextState)
        try persist(nextState)
        state = nextState
        return state
    }

    /// Batch-toggles model enablement inside a provider without destroying any per-model configuration.
    @discardableResult
    func setBulkModelsEnabled(
        _ enabled: Bool,
        chatOnly: Bool,
        in profileID: UUID,
        catalog: ModelMetadataCatalog
    ) throws -> LLMProfileStoreSnapshot {
        guard let profileIdx = state.profiles.firstIndex(where: { $0.id == profileID }) else {
            throw LLMProfileError.profileNotFound(profileID)
        }
        var nextState = state
        for idx in nextState.profiles[profileIdx].models.indices {
            if enabled && chatOnly {
                let modelID = nextState.profiles[profileIdx].models[idx].id
                if catalog.isLikelyNonChatModel(modelID) {
                    continue
                }
            }
            nextState.profiles[profileIdx].models[idx].isEnabled = enabled
        }
        nextState = Self.reconcileActiveSelection(nextState)
        try persist(nextState)
        state = nextState
        return state
    }

    /// Merges models discovered from `GET /models` directly into the provider's single unified model list.
    /// - Existing customized models are untouched.
    /// - Existing uncustomized models refresh metadata from `/models` + LiteLLM catalog while preserving `isEnabled`.
    /// - Newly discovered chat models auto-enable when the provider previously had no enabled models and
    ///   the discovered chat count is within `autoEnableThreshold`.
    @discardableResult
    func mergeDiscoveredModels(
        _ discovered: [DiscoveredModelMetadata],
        for profileID: UUID,
        catalog: ModelMetadataCatalog,
        autoEnableThreshold: Int = defaultAutoEnableChatModelThreshold
    ) throws -> MergeDiscoveredModelsResult {
        guard let profileIdx = state.profiles.firstIndex(where: { $0.id == profileID }) else {
            throw LLMProfileError.profileNotFound(profileID)
        }

        let uniqueDiscovered = LLMProviderProfile.deduplicatedDiscovered(discovered)
        var nextState = state
        var profile = nextState.profiles[profileIdx]

        let hadNoEnabledModels = profile.enabledModels.isEmpty
        let discoveredChatCount = uniqueDiscovered.reduce(into: 0) { count, item in
            if !catalog.isLikelyNonChatModel(item.id) {
                count += 1
            }
        }
        let shouldAutoEnableNewChat = hadNoEnabledModels && discoveredChatCount <= autoEnableThreshold

        var indexByID: [String: Int] = [:]
        indexByID.reserveCapacity(profile.models.count)
        for (idx, model) in profile.models.enumerated() {
            indexByID[model.id] = idx
        }

        var newlyAdded = 0
        var autoEnabled = 0
        var updatedMetadata = 0

        for item in uniqueDiscovered {
            if let existingIdx = indexByID[item.id] {
                let existing = profile.models[existingIdx]
                if !existing.isCustomized {
                    var refreshed = catalog.makeDefaultConfig(
                        id: item.id,
                        protocolKind: profile.protocolKind,
                        discovered: item,
                        isEnabled: existing.isEnabled,
                        source: existing.source
                    )
                    // Preserve any active reasoning level chosen at runtime if still supported.
                    if refreshed.reasoning.isSupported,
                       existing.reasoning.isSupported,
                       refreshed.reasoning.selectableLevels.contains(existing.reasoning.activeLevel) {
                        refreshed.reasoning.activeLevel = existing.reasoning.activeLevel
                    }
                    if refreshed != existing {
                        profile.models[existingIdx] = refreshed
                        updatedMetadata += 1
                    }
                }
            } else {
                let isNonChat = catalog.isLikelyNonChatModel(item.id)
                let enableByDefault = shouldAutoEnableNewChat && !isNonChat
                let created = catalog.makeDefaultConfig(
                    id: item.id,
                    protocolKind: profile.protocolKind,
                    discovered: item,
                    isEnabled: enableByDefault,
                    source: .discovered
                )
                profile.models.append(created)
                indexByID[item.id] = profile.models.count - 1
                newlyAdded += 1
                if enableByDefault {
                    autoEnabled += 1
                }
            }
        }

        nextState.profiles[profileIdx] = profile
        nextState = Self.reconcileActiveSelection(nextState)
        try persist(nextState)
        state = nextState

        return MergeDiscoveredModelsResult(
            snapshot: state,
            totalDiscovered: uniqueDiscovered.count,
            newlyAddedCount: newlyAdded,
            autoEnabledCount: autoEnabled,
            updatedMetadataCount: updatedMetadata
        )
    }

    /// Re-derives default context window, max output, and reasoning metadata for all models that
    /// have not been manually customized by the user (e.g. right after updating LiteLLM catalog).
    @discardableResult
    func refreshUncustomizedModels(
        using catalog: ModelMetadataCatalog
    ) throws -> (snapshot: LLMProfileStoreSnapshot, updatedCount: Int) {
        var nextState = state
        var updatedCount = 0

        for pIdx in nextState.profiles.indices {
            let protocolKind = nextState.profiles[pIdx].protocolKind
            for mIdx in nextState.profiles[pIdx].models.indices {
                let existing = nextState.profiles[pIdx].models[mIdx]
                guard !existing.isCustomized else { continue }

                var refreshed = catalog.makeDefaultConfig(
                    id: existing.id,
                    protocolKind: protocolKind,
                    discovered: DiscoveredModelMetadata(
                        id: existing.id,
                        displayName: existing.displayName
                    ),
                    isEnabled: existing.isEnabled,
                    source: existing.source
                )
                if refreshed.reasoning.isSupported,
                   existing.reasoning.isSupported,
                   refreshed.reasoning.selectableLevels.contains(existing.reasoning.activeLevel) {
                    refreshed.reasoning.activeLevel = existing.reasoning.activeLevel
                }
                if refreshed != existing {
                    nextState.profiles[pIdx].models[mIdx] = refreshed
                    updatedCount += 1
                }
            }
        }

        if updatedCount > 0 {
            try persist(nextState)
            state = nextState
        }
        return (state, updatedCount)
    }

    @discardableResult
    func updateActiveModelReasoningLevel(_ level: ReasoningEffortLevel) throws -> LLMProfileStoreSnapshot {
        guard let selection = state.activeSelection,
              let profileIdx = state.profiles.firstIndex(where: { $0.id == selection.profileID }),
              let modelIdx = state.profiles[profileIdx].models.firstIndex(where: { $0.id == selection.modelID }) else {
            throw LLMProfileError.noActiveSelection
        }
        var nextState = state
        var model = nextState.profiles[profileIdx].models[modelIdx]
        guard model.reasoning.isSupported else {
            return state
        }
        model.reasoning = ModelReasoningConfig(
            isSupported: model.reasoning.isSupported,
            supportedLevels: model.reasoning.supportedLevels,
            activeLevel: level
        )
        nextState.profiles[profileIdx].models[modelIdx] = model
        try persist(nextState)
        state = nextState
        return state
    }

    @discardableResult
    func updateContextSettings(_ settings: ContextManagementSettings) throws -> LLMProfileStoreSnapshot {
        var nextState = state
        nextState.contextSettings = settings
        try persist(nextState)
        state = nextState
        return state
    }

    // MARK: - Keychain Secret Coordination

    func hasAPIKey(for profile: LLMProviderProfile) async throws -> Bool {
        let value = try await secretVault.secret(forKey: profile.apiKeySecretKey)
        return value?.isEmpty == false
    }

    func setAPIKey(_ value: String, for profile: LLMProviderProfile) async throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        try await secretVault.setSecret(trimmed, forKey: profile.apiKeySecretKey)
        try await syncRedactorFromVault()
    }

    func deleteAPIKey(for profile: LLMProviderProfile) async throws {
        try await secretVault.deleteSecret(forKey: profile.apiKeySecretKey)
        try await syncRedactorFromVault()
    }

    /// Synchronizes all stored Keychain secret values into `Redactor` so secrets are always scrubbed.
    func syncRedactorFromVault() async throws {
        try await redactor.sync(from: secretVault)
    }

    private static func reconcileActiveSelection(_ snapshot: LLMProfileStoreSnapshot) -> LLMProfileStoreSnapshot {
        var next = snapshot
        if let sel = next.activeSelection,
           let profile = next.profiles.first(where: { $0.id == sel.profileID }),
           let model = profile.modelConfig(for: sel.modelID),
           model.isEnabled {
            return next
        }
        // If the previous active profile still has enabled models, pick its first enabled model;
        // otherwise pick the first enabled model anywhere.
        if let sel = next.activeSelection,
           let profile = next.profiles.first(where: { $0.id == sel.profileID }),
           let first = profile.enabledModels.first {
            next.activeSelection = ActiveModelSelection(profileID: profile.id, modelID: first.id)
            return next
        }
        for profile in next.profiles {
            if let first = profile.enabledModels.first {
                next.activeSelection = ActiveModelSelection(profileID: profile.id, modelID: first.id)
                return next
            }
        }
        next.activeSelection = nil
        return next
    }

    private func persist(_ snapshot: LLMProfileStoreSnapshot) throws {
        try Self.writeSnapshot(snapshot, to: storageURL, encoder: encoder)
    }

    private static func writeSnapshot(
        _ snapshot: LLMProfileStoreSnapshot,
        to url: URL,
        encoder: JSONEncoder
    ) throws {
        let data = try encoder.encode(snapshot)
        try AtomicFileWriter.write(data, to: url, createIntermediateDirectories: true)
    }
}

// MARK: - Provider Model Discovery (`GET /models` with Context Metadata Parsing)

enum LLMModelDiscoveryError: Error, LocalizedError, Sendable {
    case invalidModelsURL
    case httpError(statusCode: Int, body: String)
    case emptyModelCatalog

    var errorDescription: String? {
        switch self {
        case .invalidModelsURL:
            return String(localized: "Could not construct a valid models endpoint URL.")
        case .httpError(let statusCode, let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return String(localized: "Server returned HTTP \(statusCode) while listing models.")
            }
            return "HTTP \(statusCode): \(String(trimmed.prefix(180)))"
        case .emptyModelCatalog:
            return String(localized: "Endpoint returned no models.")
        }
    }
}

enum LLMModelDiscoveryClient {
    static func modelsEndpointURL(
        for baseURL: URL,
        protocolKind: LLMProtocolKind = .openAIChatCompletions
    ) -> URL {
        let path = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix("models") {
            return baseURL
        }
        if protocolKind == .geminiGenerateContent {
            let lower = path.lowercased()
            if lower.contains(":streamgeneratecontent") || lower.contains(":generatecontent") {
                return baseURL.deletingLastPathComponent()
            }
            if !path.isEmpty {
                return baseURL.appendingPathComponent("models")
            }
            return baseURL.appendingPathComponent("v1beta").appendingPathComponent("models")
        }
        if path.hasSuffix("chat/completions") {
            let trimmed = baseURL.deletingLastPathComponent().deletingLastPathComponent()
            return trimmed.appendingPathComponent("models")
        }
        if path.hasSuffix("responses") || path.hasSuffix("messages") {
            return baseURL.deletingLastPathComponent().appendingPathComponent("models")
        }
        if !path.isEmpty {
            return baseURL.appendingPathComponent("models")
        }
        return baseURL.appendingPathComponent("v1").appendingPathComponent("models")
    }

    static func parseDiscoveredModels(
        from data: Data,
        protocolKind: LLMProtocolKind = .openAIChatCompletions
    ) throws -> [DiscoveredModelMetadata] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        let rawItems: [[String: Any]]
        if let items = object["data"] as? [[String: Any]] {
            rawItems = items
        } else if let items = object["models"] as? [[String: Any]] {
            rawItems = items
        } else {
            return []
        }

        var parsed: [DiscoveredModelMetadata] = []
        parsed.reserveCapacity(rawItems.count)

        for item in rawItems {
            if protocolKind == .geminiGenerateContent,
               let methods = item["supportedGenerationMethods"] as? [String],
               !methods.isEmpty,
               !methods.contains(where: { $0 == "generateContent" || $0 == "streamGenerateContent" }) {
                continue
            }

            guard let rawID = (item["id"] as? String) ?? (item["name"] as? String),
                  !rawID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            let normalizedID = (protocolKind == .geminiGenerateContent)
                ? GeminiProvider.normalizedModelResourceID(rawID)
                : rawID
            let displayName = (item["displayName"] as? String)
                ?? (item["display_name"] as? String)
                ?? (item["name"] as? String)
            let topProvider = item["top_provider"] as? [String: Any]

            let contextWindow = extractPositiveInt(from: item, keys: [
                "inputTokenLimit",
                "context_length",
                "context_window",
                "input_token_limit",
                "max_model_len",
                "max_context_tokens",
            ]) ?? topProvider.flatMap {
                extractPositiveInt(from: $0, keys: ["context_length", "context_window"])
            }

            let maxOutput = extractPositiveInt(from: item, keys: [
                "outputTokenLimit",
                "max_completion_tokens",
                "max_output_tokens",
                "output_token_limit",
            ]) ?? topProvider.flatMap {
                extractPositiveInt(from: $0, keys: ["max_completion_tokens", "max_output_tokens"])
            }

            parsed.append(
                DiscoveredModelMetadata(
                    id: normalizedID,
                    displayName: (displayName == rawID || displayName == normalizedID) ? nil : displayName,
                    contextWindowTokens: contextWindow,
                    maxOutputTokens: maxOutput
                )
            )
        }

        return LLMProviderProfile.deduplicatedDiscovered(parsed).sorted {
            $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
    }

    private static func extractPositiveInt(from dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let value = dict[key] as? Int, value > 0 {
                return value
            }
            if let num = dict[key] as? NSNumber, num.intValue > 0 {
                return num.intValue
            }
        }
        return nil
    }

    static func fetchModels(
        baseURL: URL,
        protocolKind: LLMProtocolKind,
        apiKey: String,
        timeoutSeconds: TimeInterval = 30,
        urlSession: URLSession = .shared
    ) async throws -> [DiscoveredModelMetadata] {
        let url = modelsEndpointURL(for: baseURL, protocolKind: protocolKind)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = min(max(10, timeoutSeconds), 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        switch protocolKind {
        case .openAIChatCompletions, .openAIResponses:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .anthropicMessages:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue(AnthropicProvider.defaultAnthropicVersion, forHTTPHeaderField: "anthropic-version")
        case .geminiGenerateContent:
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        }

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMModelDiscoveryError.invalidModelsURL
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw LLMModelDiscoveryError.httpError(statusCode: http.statusCode, body: body)
        }
        let models = try parseDiscoveredModels(from: data, protocolKind: protocolKind)
        guard !models.isEmpty else {
            throw LLMModelDiscoveryError.emptyModelCatalog
        }
        return models
    }
}
