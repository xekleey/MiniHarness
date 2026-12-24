import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - LiteLLM Model Metadata Schema (`model_prices_and_context_window.json`)

/// Structured subset of LiteLLM's `model_prices_and_context_window.json` entry fields
/// relevant to context limits, reasoning capabilities, and chat-mode classification.
struct ModelCatalogMetadataEntry: Codable, Sendable, Equatable, Hashable {
    var maxInputTokens: Int?
    var maxOutputTokens: Int?
    var maxTokens: Int?
    var mode: String?
    var litellmProvider: String?
    var supportsReasoning: Bool?
    var reasoningEffortLevels: [String]?
    var defaultReasoningEffort: String?
    var supportsMinimalReasoningEffort: Bool?
    var supportsLowReasoningEffort: Bool?
    var supportsXHighReasoningEffort: Bool?
    var supportsMaxReasoningEffort: Bool?
    var supportsNoneReasoningEffort: Bool?
    var supportsAdaptiveThinking: Bool?
    var supportsAnthropicThinkingPayload: Bool?
    var supportsPromptCaching: Bool?
    var supportsVision: Bool?
    var supportsPDFInput: Bool?
    var thinkingAlwaysOn: Bool?
    var thinkingOnByDefault: Bool?

    enum CodingKeys: String, CodingKey {
        case maxInputTokens = "max_input_tokens"
        case maxOutputTokens = "max_output_tokens"
        case maxTokens = "max_tokens"
        case mode
        case litellmProvider = "litellm_provider"
        case supportsReasoning = "supports_reasoning"
        case reasoningEffortLevels = "reasoning_effort_levels"
        case defaultReasoningEffort = "default_reasoning_effort"
        case supportsMinimalReasoningEffort = "supports_minimal_reasoning_effort"
        case supportsLowReasoningEffort = "supports_low_reasoning_effort"
        case supportsXHighReasoningEffort = "supports_xhigh_reasoning_effort"
        case supportsMaxReasoningEffort = "supports_max_reasoning_effort"
        case supportsNoneReasoningEffort = "supports_none_reasoning_effort"
        case supportsAdaptiveThinking = "supports_adaptive_thinking"
        case supportsAnthropicThinkingPayload = "supports_anthropic_thinking_payload"
        case supportsPromptCaching = "supports_prompt_caching"
        case supportsVision = "supports_vision"
        case supportsPDFInput = "supports_pdf_input"
        case thinkingAlwaysOn = "thinking_always_on"
        case thinkingOnByDefault = "thinking_on_by_default"
    }

    var effectiveContextWindowTokens: Int? {
        let candidate = maxInputTokens ?? maxTokens
        guard let candidate, candidate >= 1_024 else { return nil }
        return candidate
    }

    var effectiveMaxOutputTokens: Int? {
        let candidate = maxOutputTokens ?? maxTokens
        guard let candidate, candidate >= 64 else { return nil }
        return candidate
    }

    var isChatCompatibleMode: Bool {
        guard let mode = mode?.lowercased() else { return true }
        return mode == "chat" || mode == "responses" || mode == "completion"
    }

    var isExplicitNonChatMode: Bool {
        !isChatCompatibleMode
    }
}

struct ModelCatalogMatch: Sendable, Equatable, Hashable {
    let matchedKey: String
    let entry: ModelCatalogMetadataEntry
}

// MARK: - Immutable Multi-Tier Lookup Catalog

/// Fast, immutable in-memory index over LiteLLM's `model_prices_and_context_window.json`.
/// Supports exact keys, provider-prefixed IDs (e.g. `anthropic/claude-sonnet-4-5`, `deepseek/deepseek-reasoner`),
/// bare model IDs, OpenRouter suffixes (`:free`, `:beta`), Bedrock IDs, and date-stamped variants.
struct ModelMetadataCatalog: Sendable {
    static let empty = ModelMetadataCatalog(entries: [:])

    let entries: [String: ModelCatalogMetadataEntry]
    private let canonicalByLeaf: [String: ModelCatalogMatch]
    private let canonicalByNormalizedLeaf: [String: ModelCatalogMatch]

    var entryCount: Int {
        entries.count
    }

    var isEmpty: Bool {
        entries.isEmpty
    }

    init(entries rawEntries: [String: ModelCatalogMetadataEntry]) {
        var lowerEntries: [String: ModelCatalogMetadataEntry] = [:]
        lowerEntries.reserveCapacity(rawEntries.count)
        for (key, value) in rawEntries {
            let cleaned = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !cleaned.isEmpty, cleaned != "sample_spec" else { continue }
            lowerEntries[cleaned] = value
        }
        self.entries = lowerEntries

        var byLeaf: [String: (score: Int, match: ModelCatalogMatch)] = [:]
        var byNormalized: [String: (score: Int, match: ModelCatalogMatch)] = [:]
        byLeaf.reserveCapacity(lowerEntries.count / 2)
        byNormalized.reserveCapacity(lowerEntries.count / 2)

        for (key, entry) in lowerEntries {
            let match = ModelCatalogMatch(matchedKey: key, entry: entry)
            let score = Self.canonicalScore(for: key, entry: entry)

            let leaf = Self.extractLeaf(from: key)
            if !leaf.isEmpty {
                if let existing = byLeaf[leaf] {
                    if score > existing.score || (score == existing.score && key < existing.match.matchedKey) {
                        byLeaf[leaf] = (score, match)
                    }
                } else {
                    byLeaf[leaf] = (score, match)
                }
            }

            let normalized = Self.normalizeBedrockAndVersion(leaf)
            if !normalized.isEmpty {
                Self.insertCandidate(match, score: score, key: normalized, into: &byNormalized)
                let dateStripped = Self.stripTrailingDateStamp(normalized)
                if dateStripped != normalized && !dateStripped.isEmpty {
                    // Slight penalty so exact-dated entry wins over date-stripped fallback.
                    Self.insertCandidate(match, score: score - 5, key: dateStripped, into: &byNormalized)
                }
            }
        }

        self.canonicalByLeaf = byLeaf.mapValues(\.match)
        self.canonicalByNormalizedLeaf = byNormalized.mapValues(\.match)
    }

    // MARK: - Lookup

    func lookup(modelID rawID: String, protocolKind: LLMProtocolKind? = nil) -> ModelCatalogMatch? {
        let lower = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }

        // Tier 1: Exact match.
        if let exact = entries[lower] {
            return ModelCatalogMatch(matchedKey: lower, entry: exact)
        }

        // Tier 2: Strip OpenRouter tag suffix (`:free`, `:beta`, `:extended`, `:thinking`, etc.).
        let strippedTag = Self.stripColonTag(lower)
        if strippedTag != lower, let exact = entries[strippedTag] {
            return ModelCatalogMatch(matchedKey: strippedTag, entry: exact)
        }

        // Tier 3: Protocol-hinted or OpenRouter-prefixed match when vendor prefix is present.
        if strippedTag.contains("/") {
            let openRouterKey = "openrouter/\(strippedTag)"
            if let hit = entries[openRouterKey] {
                return ModelCatalogMatch(matchedKey: openRouterKey, entry: hit)
            }
        } else if let protocolKind {
            // Try preferred provider prefix for bare model IDs.
            let prefixes: [String] = switch protocolKind {
            case .anthropicMessages:
                ["anthropic/"]
            case .geminiGenerateContent:
                ["gemini/", "vertex_ai/"]
            case .openAIResponses, .openAIChatCompletions:
                ["openai/", "deepseek/", "gemini/", "xai/"]
            }
            for prefix in prefixes {
                let candidate = prefix + strippedTag
                if let hit = entries[candidate] {
                    return ModelCatalogMatch(matchedKey: candidate, entry: hit)
                }
            }
        }

        // Tier 4: Leaf exact match & canonical leaf index.
        let leaf = Self.extractLeaf(from: strippedTag)
        if !leaf.isEmpty {
            if let exactLeaf = entries[leaf] {
                return ModelCatalogMatch(matchedKey: leaf, entry: exactLeaf)
            }
            if let hit = canonicalByLeaf[leaf] {
                return hit
            }
        }

        // Tier 5: Bedrock/version normalized leaf index.
        let normalizedLeaf = Self.normalizeBedrockAndVersion(leaf)
        if !normalizedLeaf.isEmpty {
            if let exactNorm = entries[normalizedLeaf] {
                return ModelCatalogMatch(matchedKey: normalizedLeaf, entry: exactNorm)
            }
            if let hit = canonicalByNormalizedLeaf[normalizedLeaf] {
                return hit
            }
        }

        // Tier 6: Date-stripped fallback (e.g. `claude-sonnet-4-5-20250929` -> `claude-sonnet-4-5`).
        let dateStripped = Self.stripTrailingDateStamp(normalizedLeaf)
        if !dateStripped.isEmpty && dateStripped != normalizedLeaf {
            if let exact = entries[dateStripped] {
                return ModelCatalogMatch(matchedKey: dateStripped, entry: exact)
            }
            if let hit = canonicalByLeaf[dateStripped] {
                return hit
            }
            if let hit = canonicalByNormalizedLeaf[dateStripped] {
                return hit
            }
        }

        return nil
    }

    /// Classifies obvious non-chat models (embeddings, audio/TTS/STT, image/video gen, rerankers)
    /// using LiteLLM's `mode` field first, with a lightweight name guard for uncataloged IDs.
    func isLikelyNonChatModel(_ rawID: String) -> Bool {
        if let match = lookup(modelID: rawID) {
            return match.entry.isExplicitNonChatMode
        }
        let leaf = Self.extractLeaf(from: rawID.lowercased())
        let nonChatMarkers = [
            "embedding",
            "embed-",
            "whisper",
            "tts-",
            "dall-e",
            "moderation",
            "rerank",
            "transcribe",
            "babbage-002",
            "davinci-002",
            "text-search-",
            "text-similarity-",
            "audio-preview",
            "realtime-preview",
            "imagen-",
            "veo-",
            "sora",
        ]
        return nonChatMarkers.contains { leaf.contains($0) }
    }

    // MARK: - Default Model Config Derivation

    /// Builds default `LLMModelConfig` strictly following precedence:
    /// `discovered (/v1/models)` > `LiteLLM catalog` > `safe protocol fallback`.
    func makeDefaultConfig(
        id rawID: String,
        protocolKind: LLMProtocolKind,
        discovered: DiscoveredModelMetadata? = nil,
        isEnabled: Bool = true,
        source: ModelOrigin = .custom
    ) -> LLMModelConfig {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        let match = lookup(modelID: id, protocolKind: protocolKind)
        let entry = match?.entry

        let contextWindow = discovered?.contextWindowTokens
            ?? entry?.effectiveContextWindowTokens
            ?? 128_000

        let maxOutput = discovered?.maxOutputTokens
            ?? entry?.effectiveMaxOutputTokens
            ?? 8_192

        let reasoning = deriveReasoningConfig(
            modelID: id,
            protocolKind: protocolKind,
            entry: entry
        )

        let supportsVision = entry?.supportsVision
            ?? Self.inferDefaultSupportsVision(forModelID: id)

        return LLMModelConfig(
            id: id,
            displayName: discovered?.displayName,
            contextWindowTokens: contextWindow,
            maxOutputTokens: maxOutput,
            temperature: nil,
            usesMaxCompletionTokens: nil,
            reasoning: reasoning,
            supportsVision: supportsVision,
            isEnabled: isEnabled,
            source: source,
            isCustomized: false
        )
    }

    /// Infers default vision capability when the catalog entry omits `supports_vision`.
    /// Defaults to `true` for unknown/custom proxy models so new multimodal endpoints are never blocked,
    /// returning `false` only for well-known text-only model families.
    static func inferDefaultSupportsVision(forModelID rawID: String) -> Bool {
        let leaf = Self.extractLeaf(from: rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        guard !leaf.isEmpty else { return true }
        // Explicit vision markers always win.
        if leaf.contains("vl") || leaf.contains("vision") || leaf.contains("omni") || leaf.contains("multimodal") {
            return true
        }
        let knownTextOnlyMarkers = [
            "deepseek-chat",
            "deepseek-reasoner",
            "deepseek-r1",
            "deepseek-v3",
            "deepseek-coder",
            "qwen2.5-coder",
            "qwen-coder",
            "codestral",
            "o1-mini",
            "o1-preview",
            "o3-mini",
            "gpt-3.5",
        ]
        for marker in knownTextOnlyMarkers {
            if leaf.contains(marker) {
                return false
            }
        }
        return true
    }

    private func deriveReasoningConfig(
        modelID: String,
        protocolKind: LLMProtocolKind,
        entry: ModelCatalogMetadataEntry?
    ) -> ModelReasoningConfig {
        guard let entry, entry.supportsReasoning == true else {
            return .unsupported
        }

        var levels: [ReasoningEffortLevel] = []
        if let rawLevels = entry.reasoningEffortLevels, !rawLevels.isEmpty {
            for raw in rawLevels {
                if let parsed = ReasoningEffortLevel(rawValue: raw.lowercased()), parsed != .off {
                    levels.append(parsed)
                }
            }
        }

        if levels.isEmpty {
            levels = [.low, .medium, .high]
            if entry.supportsMinimalReasoningEffort == true {
                levels.append(.minimal)
            }
            if entry.supportsXHighReasoningEffort == true {
                levels.append(.xhigh)
            }
            if entry.supportsMaxReasoningEffort == true {
                levels.append(.max)
            }
        }

        let normalizedLevels = ModelReasoningConfig.normalizeLevels(levels, isSupported: true)

        let defaultActive: ReasoningEffortLevel
        if let rawDefault = entry.defaultReasoningEffort?.lowercased(),
           let parsedDefault = ReasoningEffortLevel(rawValue: rawDefault),
           parsedDefault == .off || normalizedLevels.contains(parsedDefault) {
            defaultActive = parsedDefault
        } else if entry.thinkingOnByDefault == true || entry.thinkingAlwaysOn == true {
            defaultActive = normalizedLevels.contains(.medium) ? .medium : (normalizedLevels.first ?? .off)
        } else {
            defaultActive = .off
        }

        return ModelReasoningConfig(
            isSupported: true,
            supportedLevels: normalizedLevels,
            activeLevel: defaultActive
        )
    }

    // MARK: - Tolerant LiteLLM JSON Parsing & Compaction

    static func parse(data: Data) throws -> ModelMetadataCatalog {
        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw ModelCatalogError.invalidJSON(error.localizedDescription)
        }

        guard let root = jsonObject as? [String: Any] else {
            throw ModelCatalogError.invalidJSON("Top-level JSON must be an object mapping model IDs to metadata.")
        }

        var parsed: [String: ModelCatalogMetadataEntry] = [:]
        parsed.reserveCapacity(root.count)

        for (rawKey, rawValue) in root {
            guard rawKey != "sample_spec", let dict = rawValue as? [String: Any] else {
                continue
            }
            let entry = ModelCatalogMetadataEntry(
                maxInputTokens: extractPositiveInt(dict["max_input_tokens"]),
                maxOutputTokens: extractPositiveInt(dict["max_output_tokens"]),
                maxTokens: extractPositiveInt(dict["max_tokens"]),
                mode: extractNonEmptyString(dict["mode"]),
                litellmProvider: extractNonEmptyString(dict["litellm_provider"]),
                supportsReasoning: extractBool(dict["supports_reasoning"]),
                reasoningEffortLevels: extractStringArray(dict["reasoning_effort_levels"]),
                defaultReasoningEffort: extractNonEmptyString(dict["default_reasoning_effort"]),
                supportsMinimalReasoningEffort: extractBool(dict["supports_minimal_reasoning_effort"]),
                supportsLowReasoningEffort: extractBool(dict["supports_low_reasoning_effort"]),
                supportsXHighReasoningEffort: extractBool(dict["supports_xhigh_reasoning_effort"]),
                supportsMaxReasoningEffort: extractBool(dict["supports_max_reasoning_effort"]),
                supportsNoneReasoningEffort: extractBool(dict["supports_none_reasoning_effort"]),
                supportsAdaptiveThinking: extractBool(dict["supports_adaptive_thinking"]),
                supportsAnthropicThinkingPayload: extractBool(dict["supports_anthropic_thinking_payload"]),
                supportsPromptCaching: extractBool(dict["supports_prompt_caching"]),
                supportsVision: extractBool(dict["supports_vision"]),
                supportsPDFInput: extractBool(dict["supports_pdf_input"]),
                thinkingAlwaysOn: extractBool(dict["thinking_always_on"]),
                thinkingOnByDefault: extractBool(dict["thinking_on_by_default"])
            )
            // Retain only entries that carry at least one meaningful capability/limit field.
            if entry.maxInputTokens != nil
                || entry.maxOutputTokens != nil
                || entry.maxTokens != nil
                || entry.mode != nil
                || entry.supportsReasoning != nil
                || entry.reasoningEffortLevels != nil {
                parsed[rawKey.lowercased()] = entry
            }
        }

        guard !parsed.isEmpty else {
            throw ModelCatalogError.emptyCatalog
        }
        return ModelMetadataCatalog(entries: parsed)
    }

    func compactJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(entries)
    }

    // MARK: - Normalization Helpers

    private static func insertCandidate(
        _ match: ModelCatalogMatch,
        score: Int,
        key: String,
        into dict: inout [String: (score: Int, match: ModelCatalogMatch)]
    ) {
        if let existing = dict[key] {
            if score > existing.score || (score == existing.score && match.matchedKey < existing.match.matchedKey) {
                dict[key] = (score, match)
            }
        } else {
            dict[key] = (score, match)
        }
    }

    private static func canonicalScore(for key: String, entry: ModelCatalogMetadataEntry) -> Int {
        var score = 0
        if entry.isChatCompatibleMode {
            score += 200
        }
        let provider = entry.litellmProvider?.lowercased() ?? ""
        switch provider {
        case "openai", "anthropic", "deepseek", "gemini", "xai", "mistral", "moonshot", "zhipu", "dashscope", "qwen", "groq", "cohere", "perplexity":
            score += 100
        case "openrouter":
            score += 85
        case "vertex_ai", "vertex_ai-language-models", "azure", "azure_ai":
            score += 60
        case "bedrock", "bedrock_converse":
            score += 40
        default:
            score += 20
        }
        if !key.contains("/") && !key.contains(".") {
            score += 15
        }
        if entry.maxInputTokens != nil {
            score += 10
        }
        if entry.supportsReasoning != nil {
            score += 5
        }
        if entry.reasoningEffortLevels != nil {
            score += 5
        }
        return score
    }

    private static func stripColonTag(_ raw: String) -> String {
        // Only strip OpenRouter-style tag suffixes like `:free`, `:beta`, `:extended`, `:thinking`
        // (preserve Bedrock `-v1:0` which ends in digits).
        guard let colonIdx = raw.lastIndex(of: ":") else { return raw }
        let suffix = raw[raw.index(after: colonIdx)...]
        guard !suffix.isEmpty, suffix.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "_" }) else {
            return raw
        }
        return String(raw[..<colonIdx])
    }

    static func extractLeaf(from lower: String) -> String {
        let withoutTag = stripColonTag(lower)
        if let slash = withoutTag.lastIndex(of: "/") {
            return String(withoutTag[withoutTag.index(after: slash)...])
        }
        return withoutTag
    }

    private static func normalizeBedrockAndVersion(_ leaf: String) -> String {
        var current = leaf
        let bedrockPrefixes = [
            "global.anthropic.",
            "us.anthropic.",
            "eu.anthropic.",
            "apac.anthropic.",
            "au.anthropic.",
            "jp.anthropic.",
            "anthropic.",
            "global.meta.",
            "us.meta.",
            "eu.meta.",
            "meta.",
            "global.amazon.",
            "us.amazon.",
            "amazon.",
            "mistral.",
            "deepseek.",
            "cohere.",
        ]
        for prefix in bedrockPrefixes where current.hasPrefix(prefix) {
            current.removeFirst(prefix.count)
            break
        }
        // Strip Bedrock version suffix like `-v1:0`, `-v2:0`, `-v1`.
        for suffix in ["-v1:0", "-v2:0", "-v3:0", "-v1", "-v2"] where current.hasSuffix(suffix) {
            current.removeLast(suffix.count)
            break
        }
        return current
    }

    private static func stripTrailingDateStamp(_ raw: String) -> String {
        // Matches `-YYYYMMDD` or `-YYYY-MM-DD` at the end of a model ID.
        if let range = raw.range(of: #"-(?:20\d{6}|20\d{2}-\d{2}-\d{2})$"#, options: .regularExpression) {
            return String(raw[..<range.lowerBound])
        }
        return raw
    }

    private static func extractPositiveInt(_ raw: Any?) -> Int? {
        if let value = raw as? Int {
            return value > 0 ? value : nil
        }
        if let num = raw as? NSNumber {
            // Avoid treating JSON booleans as integers (CFBoolean bridges to NSNumber).
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return nil
            }
            let intVal = num.intValue
            return intVal > 0 ? intVal : nil
        }
        if let str = raw as? String, let parsed = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return parsed > 0 ? parsed : nil
        }
        return nil
    }

    private static func extractBool(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool {
            return b
        }
        if let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return num.boolValue
        }
        return nil
    }

    private static func extractNonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func extractStringArray(_ raw: Any?) -> [String]? {
        guard let array = raw as? [Any] else { return nil }
        let strings = array.compactMap { extractNonEmptyString($0) }
        return strings.isEmpty ? nil : strings
    }
}

// MARK: - User-Updatable Catalog Store

enum ModelCatalogSourcePreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case githubRaw
    case jsDelivrCDN
    case custom

    var id: String { rawValue }

    var defaultURLString: String {
        switch self {
        case .githubRaw:
            return "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
        case .jsDelivrCDN:
            return "https://cdn.jsdelivr.net/gh/BerriAI/litellm@main/model_prices_and_context_window.json"
        case .custom:
            return ""
        }
    }

    var localizedTitle: String {
        switch self {
        case .githubRaw:
            return String(localized: "GitHub Raw (Official)")
        case .jsDelivrCDN:
            return String(localized: "jsDelivr CDN (Mirror)")
        case .custom:
            return String(localized: "Custom URL")
        }
    }
}

enum ModelCatalogError: Error, LocalizedError, Sendable {
    case invalidURL(String)
    case httpError(statusCode: Int)
    case invalidJSON(String)
    case emptyCatalog

    var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return String(localized: "Invalid catalog URL '\(raw)'. Expected an http:// or https:// URL.")
        case .httpError(let statusCode):
            return String(localized: "Catalog download failed with HTTP \(statusCode).")
        case .invalidJSON(let reason):
            return String(localized: "Invalid LiteLLM catalog JSON: \(reason)")
        case .emptyCatalog:
            return String(localized: "Catalog JSON contained no valid model entries.")
        }
    }
}

struct ModelCatalogStatus: Codable, Sendable, Equatable {
    var sourcePreset: ModelCatalogSourcePreset
    var customURLString: String
    var isUsingUserOverride: Bool
    var lastUpdatedAt: Date?
    var lastSourceLabel: String?
    var etag: String?
    var entryCount: Int

    var activeDownloadURLString: String {
        switch sourcePreset {
        case .githubRaw, .jsDelivrCDN:
            return sourcePreset.defaultURLString
        case .custom:
            return customURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

/// Manages the bundled LiteLLM `model_prices_and_context_window.json` snapshot and optional
/// user-updated override persisted atomically under `<baseDirectory>/Config/`.
actor ModelMetadataCatalogStore {
    static let resourceFilename = "model_prices_and_context_window"
    static let resourceExtension = "json"
    private static let metadataFilename = "model_catalog_meta.json"

    let configDirectory: URL
    let overrideFileURL: URL
    let metadataFileURL: URL
    private let bundle: Bundle

    private var catalog: ModelMetadataCatalog
    private var statusState: ModelCatalogStatus

    init(configDirectory: URL, bundle: Bundle = .main) {
        self.configDirectory = configDirectory.standardizedFileURL
        self.overrideFileURL = self.configDirectory.appendingPathComponent(
            "\(Self.resourceFilename).\(Self.resourceExtension)",
            isDirectory: false
        )
        self.metadataFileURL = self.configDirectory.appendingPathComponent(
            Self.metadataFilename,
            isDirectory: false
        )
        self.bundle = bundle

        let savedMeta = Self.loadMetadata(from: self.metadataFileURL)

        if FileManager.default.fileExists(atPath: self.overrideFileURL.path),
           let data = try? Data(contentsOf: self.overrideFileURL),
           let parsed = try? ModelMetadataCatalog.parse(data: data) {
            self.catalog = parsed
            self.statusState = ModelCatalogStatus(
                sourcePreset: savedMeta?.sourcePreset ?? .githubRaw,
                customURLString: savedMeta?.customURLString ?? "",
                isUsingUserOverride: true,
                lastUpdatedAt: savedMeta?.lastUpdatedAt,
                lastSourceLabel: savedMeta?.lastSourceLabel,
                etag: savedMeta?.etag,
                entryCount: parsed.entryCount
            )
        } else {
            let builtIn = Self.loadBuiltInCatalog(bundle: bundle)
            self.catalog = builtIn
            self.statusState = ModelCatalogStatus(
                sourcePreset: savedMeta?.sourcePreset ?? .githubRaw,
                customURLString: savedMeta?.customURLString ?? "",
                isUsingUserOverride: false,
                lastUpdatedAt: nil,
                lastSourceLabel: nil,
                etag: nil,
                entryCount: builtIn.entryCount
            )
        }
    }

    static func loadBuiltInCatalog(bundle: Bundle = .main) -> ModelMetadataCatalog {
        if let url = bundle.url(forResource: resourceFilename, withExtension: resourceExtension),
           let data = try? Data(contentsOf: url),
           let parsed = try? ModelMetadataCatalog.parse(data: data) {
            return parsed
        }
        return .empty
    }

    func currentCatalog() -> ModelMetadataCatalog {
        catalog
    }

    func status() -> ModelCatalogStatus {
        statusState
    }

    @discardableResult
    func updateSourcePreference(
        preset: ModelCatalogSourcePreset,
        customURLString: String
    ) throws -> ModelCatalogStatus {
        var next = statusState
        next.sourcePreset = preset
        next.customURLString = customURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        try persistMetadata(next)
        statusState = next
        return statusState
    }

    /// Downloads a fresh `model_prices_and_context_window.json`, validates and compacts it,
    /// and atomically replaces the on-disk user override.
    @discardableResult
    func updateFromRemote(
        preset: ModelCatalogSourcePreset,
        customURLString: String = "",
        urlSession: URLSession = .shared
    ) async throws -> ModelCatalogStatus {
        let rawURLString: String = switch preset {
        case .githubRaw, .jsDelivrCDN:
            preset.defaultURLString
        case .custom:
            customURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let comps = URLComponents(string: rawURLString),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = comps.host, !host.isEmpty,
              let url = comps.url else {
            throw ModelCatalogError.invalidURL(rawURLString)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if statusState.isUsingUserOverride,
           statusState.activeDownloadURLString == rawURLString,
           let etag = statusState.etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ModelCatalogError.invalidURL(rawURLString)
        }

        if http.statusCode == 304, statusState.isUsingUserOverride {
            var next = statusState
            next.sourcePreset = preset
            next.customURLString = customURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            next.lastUpdatedAt = Date()
            try persistMetadata(next)
            statusState = next
            return statusState
        }

        guard (200..<300).contains(http.statusCode) else {
            throw ModelCatalogError.httpError(statusCode: http.statusCode)
        }

        let parsed = try ModelMetadataCatalog.parse(data: data)
        let compacted = try parsed.compactJSONData()
        try AtomicFileWriter.write(compacted, to: overrideFileURL, createIntermediateDirectories: true)

        let next = ModelCatalogStatus(
            sourcePreset: preset,
            customURLString: customURLString.trimmingCharacters(in: .whitespacesAndNewlines),
            isUsingUserOverride: true,
            lastUpdatedAt: Date(),
            lastSourceLabel: host,
            etag: http.value(forHTTPHeaderField: "ETag"),
            entryCount: parsed.entryCount
        )
        try persistMetadata(next)
        catalog = parsed
        statusState = next
        return statusState
    }

    /// Imports a local `model_prices_and_context_window.json` file provided by the user.
    @discardableResult
    func importFromLocalData(_ data: Data, sourceLabel: String) throws -> ModelCatalogStatus {
        let parsed = try ModelMetadataCatalog.parse(data: data)
        let compacted = try parsed.compactJSONData()
        try AtomicFileWriter.write(compacted, to: overrideFileURL, createIntermediateDirectories: true)

        let next = ModelCatalogStatus(
            sourcePreset: statusState.sourcePreset,
            customURLString: statusState.customURLString,
            isUsingUserOverride: true,
            lastUpdatedAt: Date(),
            lastSourceLabel: sourceLabel,
            etag: nil,
            entryCount: parsed.entryCount
        )
        try persistMetadata(next)
        catalog = parsed
        statusState = next
        return statusState
    }

    /// Deletes the user override file and reverts immediately to the bundled snapshot.
    @discardableResult
    func restoreBuiltInSnapshot() throws -> ModelCatalogStatus {
        if FileManager.default.fileExists(atPath: overrideFileURL.path) {
            try FileManager.default.removeItem(at: overrideFileURL)
        }
        let builtIn = Self.loadBuiltInCatalog(bundle: bundle)
        let next = ModelCatalogStatus(
            sourcePreset: statusState.sourcePreset,
            customURLString: statusState.customURLString,
            isUsingUserOverride: false,
            lastUpdatedAt: nil,
            lastSourceLabel: nil,
            etag: nil,
            entryCount: builtIn.entryCount
        )
        try persistMetadata(next)
        catalog = builtIn
        statusState = next
        return statusState
    }

    // MARK: - Persistence Helpers

    private static func loadMetadata(from url: URL) -> ModelCatalogStatus? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ModelCatalogStatus.self, from: data)
    }

    private func persistMetadata(_ meta: ModelCatalogStatus) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(meta)
        try AtomicFileWriter.write(data, to: metadataFileURL, createIntermediateDirectories: true)
    }
}
