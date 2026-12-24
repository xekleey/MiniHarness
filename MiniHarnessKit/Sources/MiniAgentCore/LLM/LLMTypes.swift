import Foundation
import MiniRuntimeSPI

// MARK: - Protocol, Reasoning & Endpoint Configuration

public enum LLMProtocolKind: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case openAIChatCompletions
    case openAIResponses
    case anthropicMessages
    case geminiGenerateContent
}

public enum LLMReasoningEffort: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max
}

/// Unified official reasoning directive carried across `LLMEndpointConfiguration`,
/// `LLMRequest`, orchestrators, and subagent routes.
public enum LLMReasoningDirective: Sendable, Codable, Equatable, Hashable {
    /// Reasoning parameters omitted / disabled.
    case disabled
    /// Official effort-tier reasoning across all supported protocols:
    /// - OpenAI Responses: `reasoning: { effort, summary: "auto" }` + `include: ["reasoning.encrypted_content"]`
    /// - OpenAI Chat Completions: `reasoning_effort`
    /// - Anthropic Messages (Adaptive Thinking): `thinking: { type: "adaptive" }` + `output_config: { effort }`
    /// - Google Gemini: `thinkingConfig: { thinkingLevel, includeThoughts: true }`
    case effort(LLMReasoningEffort)

    public var isEnabled: Bool {
        if case .disabled = self { return false }
        return true
    }

    private enum CodingKeys: String, CodingKey {
        case kind, effort
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "effort":
            let level = try container.decode(LLMReasoningEffort.self, forKey: .effort)
            self = .effort(level)
        default:
            self = .disabled
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .disabled:
            try container.encode("disabled", forKey: .kind)
        case .effort(let level):
            try container.encode("effort", forKey: .kind)
            try container.encode(level, forKey: .effort)
        }
    }
}

/// Protocol-attributed reasoning block preserving exact round-trip fidelity across all official protocols
/// while preventing cross-provider opaque token contamination when switching models mid-session.
public struct LLMReasoningBlock: Sendable, Codable, Equatable, Hashable {
    public enum Kind: String, Sendable, Codable, Equatable, Hashable {
        /// Displayable chain-of-thought or summary (Anthropic `thinking`, OpenAI Responses `reasoning` summary,
        /// Gemini `part{thought: true}`, OpenAI Chat `reasoning_content`, or display-only ACP thought).
        case thought
        /// Opaque encrypted/redacted reasoning item with no displayable text (Anthropic `redacted_thinking`,
        /// OpenAI Responses encrypted-only `reasoning`, or Gemini trailing `thoughtSignature`).
        case redacted
    }

    /// Protocol that produced this block (`nil` for external/display-only thoughts such as ACP).
    /// Providers ONLY replay opaque wire state when `origin == Self.protocolKind`.
    public let origin: LLMProtocolKind?
    public let kind: Kind
    /// Displayable thought or summary text (empty for `.redacted`).
    public let text: String
    /// Provider-native opaque replay token:
    /// - Anthropic `thinking`: `signature`
    /// - Anthropic `redacted_thinking`: `data`
    /// - OpenAI Responses `reasoning`: `encrypted_content`
    /// - Gemini `thought` / trailing part: `thoughtSignature`
    public let opaqueToken: String?
    /// Optional provider item identifier (e.g., OpenAI Responses `rs_...` reasoning item `id`).
    public let itemID: String?

    public init(
        origin: LLMProtocolKind?,
        kind: Kind = .thought,
        text: String = "",
        opaqueToken: String? = nil,
        itemID: String? = nil
    ) {
        self.origin = origin
        self.kind = kind
        self.text = text
        self.opaqueToken = (opaqueToken?.isEmpty == false) ? opaqueToken : nil
        self.itemID = (itemID?.isEmpty == false) ? itemID : nil
    }

    /// Joins all displayable `.thought` blocks for UI rendering or diagnostics.
    public static func joinedVisibleText(from blocks: [LLMReasoningBlock]) -> String? {
        let visible = blocks.compactMap { block -> String? in
            guard block.kind == .thought, !block.text.isEmpty else { return nil }
            return block.text
        }
        guard !visible.isEmpty else { return nil }
        return visible.joined(separator: "\n\n")
    }
}

/// Optional protocol-originated metadata attached to a `ToolCallRecord` so native round-trips
/// preserve exact wire state (such as Gemini `thoughtSignature` and wire-issued `functionCall.id`).
public struct LLMToolCallWireMetadata: Sendable, Codable, Equatable, Hashable {
    public let origin: LLMProtocolKind
    public let thoughtSignature: String?
    public let hasWireCallID: Bool

    public init(
        origin: LLMProtocolKind,
        thoughtSignature: String? = nil,
        hasWireCallID: Bool = true
    ) {
        self.origin = origin
        self.thoughtSignature = (thoughtSignature?.isEmpty == false) ? thoughtSignature : nil
        self.hasWireCallID = hasWireCallID
    }
}

public enum LLMCacheControl: String, Sendable, Codable, Equatable, Hashable {
    /// Marks a stable prompt prefix boundary for provider-native prompt caching.
    case ephemeral
}

public struct LLMEndpointConfiguration: Sendable, Codable, Equatable, Hashable {
    public let providerID: String
    public let protocolKind: LLMProtocolKind
    public let baseURL: URL
    public let modelID: String
    /// Key name inside `SecretVault` (never raw API key material).
    public let apiKeySecretKey: String
    public let contextWindowTokens: Int
    public let maxOutputTokens: Int
    public let temperature: Double?
    /// Explicit reasoning directive (`disabled` / `effort`).
    public let reasoning: LLMReasoningDirective
    public let enablePromptCaching: Bool
    public let requestTimeoutSeconds: TimeInterval
    public let additionalHeaders: [String: String]
    /// When `true`, sends `max_completion_tokens` instead of `max_tokens` (OpenAI reasoning models).
    /// When `nil`, automatically inferred from `modelID` (`o1`/`o3`/`o4`/`gpt-5`).
    public let usesMaxCompletionTokens: Bool?
    /// Whether to include `stream_options.include_usage` on OpenAI-compatible streaming requests.
    public let supportsStreamUsageOptions: Bool
    /// Whether this model/endpoint supports visual image inputs (default `true`).
    public let supportsVision: Bool
    /// Explicit override for native base64 PDF inputs (`nil` = protocol default: `true` for Anthropic, OpenAI Responses & Gemini; `false` for OpenAI Chat Completions).
    public let supportsNativePDF: Bool?

    public init(
        providerID: String,
        protocolKind: LLMProtocolKind,
        baseURL: URL,
        modelID: String,
        apiKeySecretKey: String,
        contextWindowTokens: Int = 128_000,
        maxOutputTokens: Int = 4_096,
        temperature: Double? = nil,
        reasoning: LLMReasoningDirective = .disabled,
        enablePromptCaching: Bool = true,
        requestTimeoutSeconds: TimeInterval = 120,
        additionalHeaders: [String: String] = [:],
        usesMaxCompletionTokens: Bool? = nil,
        supportsStreamUsageOptions: Bool = true,
        supportsVision: Bool = true,
        supportsNativePDF: Bool? = nil
    ) {
        self.providerID = providerID
        self.protocolKind = protocolKind
        self.baseURL = baseURL
        self.modelID = modelID
        self.apiKeySecretKey = apiKeySecretKey
        self.contextWindowTokens = max(1_024, contextWindowTokens)
        self.maxOutputTokens = max(64, maxOutputTokens)
        self.temperature = temperature
        self.reasoning = reasoning
        self.enablePromptCaching = enablePromptCaching
        self.requestTimeoutSeconds = max(5, requestTimeoutSeconds)
        self.additionalHeaders = additionalHeaders
        self.usesMaxCompletionTokens = usesMaxCompletionTokens
        self.supportsStreamUsageOptions = supportsStreamUsageOptions
        self.supportsVision = supportsVision
        self.supportsNativePDF = supportsNativePDF
    }

    public var effectiveCapabilities: LLMProviderCapabilities {
        let defaultNativePDF: Bool
        let supportsToolImages: Bool
        switch protocolKind {
        case .anthropicMessages, .openAIResponses, .geminiGenerateContent:
            defaultNativePDF = true
            supportsToolImages = true
        case .openAIChatCompletions:
            defaultNativePDF = false
            supportsToolImages = false
        }
        return LLMProviderCapabilities(
            supportsVision: supportsVision,
            supportsNativePDF: supportsNativePDF ?? defaultNativePDF,
            supportsToolResultImages: supportsToolImages
        )
    }

    private enum CodingKeys: String, CodingKey {
        case providerID, protocolKind, baseURL, modelID, apiKeySecretKey
        case contextWindowTokens, maxOutputTokens, temperature, reasoning
        case enablePromptCaching, requestTimeoutSeconds, additionalHeaders
        case usesMaxCompletionTokens, supportsStreamUsageOptions
        case supportsVision, supportsNativePDF
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.providerID = try container.decode(String.self, forKey: .providerID)
        self.protocolKind = try container.decode(LLMProtocolKind.self, forKey: .protocolKind)
        self.baseURL = try container.decode(URL.self, forKey: .baseURL)
        self.modelID = try container.decode(String.self, forKey: .modelID)
        self.apiKeySecretKey = try container.decode(String.self, forKey: .apiKeySecretKey)
        self.contextWindowTokens = max(1_024, try container.decodeIfPresent(Int.self, forKey: .contextWindowTokens) ?? 128_000)
        self.maxOutputTokens = max(64, try container.decodeIfPresent(Int.self, forKey: .maxOutputTokens) ?? 4_096)
        self.temperature = try container.decodeIfPresent(Double.self, forKey: .temperature)
        self.reasoning = try container.decodeIfPresent(LLMReasoningDirective.self, forKey: .reasoning) ?? .disabled
        self.enablePromptCaching = try container.decodeIfPresent(Bool.self, forKey: .enablePromptCaching) ?? true
        self.requestTimeoutSeconds = max(5, try container.decodeIfPresent(TimeInterval.self, forKey: .requestTimeoutSeconds) ?? 120)
        self.additionalHeaders = try container.decodeIfPresent([String: String].self, forKey: .additionalHeaders) ?? [:]
        self.usesMaxCompletionTokens = try container.decodeIfPresent(Bool.self, forKey: .usesMaxCompletionTokens)
        self.supportsStreamUsageOptions = try container.decodeIfPresent(Bool.self, forKey: .supportsStreamUsageOptions) ?? true
        self.supportsVision = try container.decodeIfPresent(Bool.self, forKey: .supportsVision) ?? true
        self.supportsNativePDF = try container.decodeIfPresent(Bool.self, forKey: .supportsNativePDF)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(providerID, forKey: .providerID)
        try container.encode(protocolKind, forKey: .protocolKind)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(modelID, forKey: .modelID)
        try container.encode(apiKeySecretKey, forKey: .apiKeySecretKey)
        try container.encode(contextWindowTokens, forKey: .contextWindowTokens)
        try container.encode(maxOutputTokens, forKey: .maxOutputTokens)
        try container.encodeIfPresent(temperature, forKey: .temperature)
        try container.encode(reasoning, forKey: .reasoning)
        try container.encode(enablePromptCaching, forKey: .enablePromptCaching)
        try container.encode(requestTimeoutSeconds, forKey: .requestTimeoutSeconds)
        try container.encode(additionalHeaders, forKey: .additionalHeaders)
        try container.encodeIfPresent(usesMaxCompletionTokens, forKey: .usesMaxCompletionTokens)
        try container.encode(supportsStreamUsageOptions, forKey: .supportsStreamUsageOptions)
        try container.encode(supportsVision, forKey: .supportsVision)
        try container.encodeIfPresent(supportsNativePDF, forKey: .supportsNativePDF)
    }
}

// MARK: - Provider Multimodal Capabilities (Single Source of Truth)

public struct LLMProviderCapabilities: Sendable, Codable, Equatable, Hashable {
    public let supportsVision: Bool
    public let supportsNativePDF: Bool
    public let supportsToolResultImages: Bool
    public let maxImageDimension: Int
    public let maxInlineImageBytes: Int
    public let maxInlinePDFBytes: Int

    public init(
        supportsVision: Bool = true,
        supportsNativePDF: Bool = true,
        supportsToolResultImages: Bool = true,
        maxImageDimension: Int = 1_568,
        maxInlineImageBytes: Int = 3_500_000,
        maxInlinePDFBytes: Int = 10 * 1_024 * 1_024
    ) {
        self.supportsVision = supportsVision
        self.supportsNativePDF = supportsNativePDF
        self.supportsToolResultImages = supportsToolResultImages
        self.maxImageDimension = max(256, maxImageDimension)
        self.maxInlineImageBytes = max(64_000, maxInlineImageBytes)
        self.maxInlinePDFBytes = max(256_000, maxInlinePDFBytes)
    }

    public static let standardMultimodal = LLMProviderCapabilities()
    public static let textOnly = LLMProviderCapabilities(
        supportsVision: false,
        supportsNativePDF: false,
        supportsToolResultImages: false
    )
}

// MARK: - Canonical Request & Message Schema

public struct LLMSystemBlock: Sendable, Codable, Equatable, Hashable {
    public let text: String
    public let cacheControl: LLMCacheControl?

    public init(text: String, cacheControl: LLMCacheControl? = nil) {
        self.text = text
        self.cacheControl = cacheControl
    }
}

public enum LLMMessageRole: String, Sendable, Codable, Equatable, Hashable {
    case user
    case assistant
    case tool
}

public struct LLMImageContent: Sendable, Codable, Equatable, Hashable {
    /// Standard image MIME type (`image/jpeg`, `image/png`, `image/webp`, `image/gif`).
    public let mimeType: String
    /// Raw base64 payload (no `data:` URI prefix).
    public let dataBase64: String
    public let width: Int?
    public let height: Int?
    /// Optional logical path for diagnostics/tool-proxy labeling (never emitted directly as a wire field).
    public let sourcePath: String?

    public init(
        mimeType: String,
        dataBase64: String,
        width: Int? = nil,
        height: Int? = nil,
        sourcePath: String? = nil
    ) {
        self.mimeType = mimeType
        self.dataBase64 = dataBase64
        self.width = width
        self.height = height
        self.sourcePath = sourcePath
    }

    public var dataURI: String {
        "data:\(mimeType);base64,\(dataBase64)"
    }

    public func withSourcePath(_ path: String?) -> LLMImageContent {
        LLMImageContent(
            mimeType: mimeType,
            dataBase64: dataBase64,
            width: width,
            height: height,
            sourcePath: path
        )
    }
}

public struct LLMDocumentContent: Sendable, Codable, Equatable, Hashable {
    public let filename: String
    /// Standard document MIME type (typically `application/pdf`).
    public let mimeType: String
    /// Raw base64 payload (no `data:` URI prefix).
    public let dataBase64: String
    /// Optional pre-extracted text fallback for providers/gateways that reject native PDF blocks.
    public let extractedTextFallback: String?
    public let sourcePath: String?

    public init(
        filename: String,
        mimeType: String = "application/pdf",
        dataBase64: String,
        extractedTextFallback: String? = nil,
        sourcePath: String? = nil
    ) {
        self.filename = filename
        self.mimeType = mimeType
        self.dataBase64 = dataBase64
        self.extractedTextFallback = extractedTextFallback
        self.sourcePath = sourcePath
    }

    public var dataURI: String {
        "data:\(mimeType);base64,\(dataBase64)"
    }
}

/// Composable multimodal content part shared by user messages and tool result blocks.
public enum LLMContentPart: Sendable, Codable, Equatable, Hashable {
    case text(String)
    case image(LLMImageContent)
    case document(LLMDocumentContent)
}

/// Wire-level tool result block decoupling LLM wire serialization from persistence-only fields
/// (`durationMilliseconds`, `offloadedPath`, `metadata`).
public struct LLMToolResultBlock: Sendable, Codable, Equatable, Hashable {
    public let callID: String
    public let toolName: String
    public let isError: Bool
    public let errorCode: String?
    public let parts: [LLMContentPart]

    public init(
        callID: String,
        toolName: String,
        isError: Bool = false,
        errorCode: String? = nil,
        parts: [LLMContentPart]
    ) {
        self.callID = callID
        self.toolName = toolName
        self.isError = isError
        self.errorCode = errorCode
        self.parts = parts
    }

    public init(record: ToolResultRecord, extraParts: [LLMContentPart] = []) {
        self.callID = record.callID
        self.toolName = record.toolName
        self.isError = record.isError
        self.errorCode = record.errorCode
        var combined: [LLMContentPart] = [.text(record.output)]
        combined.append(contentsOf: extraParts)
        self.parts = combined
    }

    /// Concatenated text content across all `.text` parts (used by text-only `role: "tool"` schemas).
    public var combinedTextOutput: String {
        parts.compactMap { part -> String? in
            if case .text(let s) = part { return s }
            return nil
        }.joined(separator: "\n")
    }

    /// Non-text media parts (`.image` / `.document`) attached to this tool result.
    public var mediaParts: [LLMContentPart] {
        parts.filter { part in
            if case .text = part { return false }
            return true
        }
    }
}

public enum LLMContentBlock: Sendable, Codable, Equatable, Hashable {
    case text(String)
    case image(LLMImageContent)
    case document(LLMDocumentContent)
    case reasoning(LLMReasoningBlock)
    case toolCall(ToolCallRecord)
    case toolResult(LLMToolResultBlock)
}

public struct LLMMessage: Sendable, Codable, Equatable, Hashable {
    public let role: LLMMessageRole
    public let blocks: [LLMContentBlock]
    public let cacheControl: LLMCacheControl?

    public init(
        role: LLMMessageRole,
        blocks: [LLMContentBlock],
        cacheControl: LLMCacheControl? = nil
    ) {
        self.role = role
        self.blocks = blocks
        self.cacheControl = cacheControl
    }

    public static func user(_ text: String, cacheControl: LLMCacheControl? = nil) -> LLMMessage {
        LLMMessage(role: .user, blocks: [.text(text)], cacheControl: cacheControl)
    }

    public static func user(parts: [LLMContentPart], cacheControl: LLMCacheControl? = nil) -> LLMMessage {
        let mapped: [LLMContentBlock] = parts.map { part in
            switch part {
            case .text(let s): return .text(s)
            case .image(let img): return .image(img)
            case .document(let doc): return .document(doc)
            }
        }
        return LLMMessage(role: .user, blocks: mapped, cacheControl: cacheControl)
    }

    public static func assistant(
        text: String = "",
        reasoningBlocks: [LLMReasoningBlock] = [],
        toolCalls: [ToolCallRecord] = [],
        cacheControl: LLMCacheControl? = nil
    ) -> LLMMessage {
        var blocks: [LLMContentBlock] = []
        for reasoningBlock in reasoningBlocks {
            blocks.append(.reasoning(reasoningBlock))
        }
        if !text.isEmpty {
            blocks.append(.text(text))
        }
        for call in toolCalls {
            blocks.append(.toolCall(call))
        }
        return LLMMessage(role: .assistant, blocks: blocks, cacheControl: cacheControl)
    }

    public static func toolResults(
        _ results: [ToolResultRecord],
        cacheControl: LLMCacheControl? = nil
    ) -> LLMMessage {
        LLMMessage(
            role: .tool,
            blocks: results.map { .toolResult(LLMToolResultBlock(record: $0)) },
            cacheControl: cacheControl
        )
    }

    public static func toolResultBlocks(
        _ blocks: [LLMToolResultBlock],
        cacheControl: LLMCacheControl? = nil
    ) -> LLMMessage {
        LLMMessage(
            role: .tool,
            blocks: blocks.map { .toolResult($0) },
            cacheControl: cacheControl
        )
    }
}

/// Provider-agnostic, KV-Cache-aware LLM request assembled by `ContextEngine`.
public struct LLMRequest: Sendable, Codable, Equatable, Hashable {
    public let sessionID: SessionID
    public let epochIndex: Int
    public let modelID: String
    /// Byte-stable static prefix system blocks (System Prompt + RuntimeDescriptor).
    public let systemBlocks: [LLMSystemBlock]
    /// Deterministically sorted tool definitions (never reordered within an epoch).
    public let tools: [ToolDefinition]
    /// Optional provider-native prompt cache breakpoint placed at the end of `tools`.
    public let toolCacheControl: LLMCacheControl?
    /// Conversation history for the current epoch plus volatile tail injection at the end.
    public let messages: [LLMMessage]
    /// SHA-256 hex digest of the canonical static prefix (`systemBlocks` + `tools`).
    public let staticPrefixFingerprint: String
    public let maxOutputTokens: Int
    public let temperature: Double?
    public let reasoning: LLMReasoningDirective

    public init(
        sessionID: SessionID,
        epochIndex: Int,
        modelID: String,
        systemBlocks: [LLMSystemBlock],
        tools: [ToolDefinition],
        toolCacheControl: LLMCacheControl? = nil,
        messages: [LLMMessage],
        staticPrefixFingerprint: String,
        maxOutputTokens: Int = 4_096,
        temperature: Double? = nil,
        reasoning: LLMReasoningDirective = .disabled
    ) {
        self.sessionID = sessionID
        self.epochIndex = epochIndex
        self.modelID = modelID
        self.systemBlocks = systemBlocks
        self.tools = tools
        self.toolCacheControl = toolCacheControl
        self.messages = messages
        self.staticPrefixFingerprint = staticPrefixFingerprint
        self.maxOutputTokens = max(64, maxOutputTokens)
        self.temperature = temperature
        self.reasoning = reasoning
    }
}

// MARK: - Streaming Events & Final Response

public struct LLMToolCallDelta: Sendable, Equatable, Hashable {
    public let index: Int
    public let callID: String?
    public let toolName: String?
    public let argumentsDelta: String
    public let wireMetadata: LLMToolCallWireMetadata?

    public init(
        index: Int,
        callID: String? = nil,
        toolName: String? = nil,
        argumentsDelta: String = "",
        wireMetadata: LLMToolCallWireMetadata? = nil
    ) {
        self.index = index
        self.callID = callID
        self.toolName = toolName
        self.argumentsDelta = argumentsDelta
        self.wireMetadata = wireMetadata
    }
}

public enum LLMStreamEvent: Sendable, Equatable {
    /// Emitted by retry wrappers before re-streaming after a mid-stream transient disconnect so
    /// downstream accumulators and UI projections cleanly discard partial state from the dropped attempt.
    case streamReset(attempt: Int, reason: String)
    /// Emitted by retry wrappers right before entering backoff sleep so UI and Live Activity
    /// immediately surface transparent retry progress and countdowns.
    case retrying(RetryStatus)
    case textDelta(String)
    /// Incremental visible thought text for reasoning block `index` attributed to `origin`.
    case reasoningDelta(index: Int, origin: LLMProtocolKind, text: String)
    /// Finalized fidelity-preserving reasoning block (carrying opaque signature/encrypted content or redacted data).
    case reasoningBlockCompleted(index: Int, block: LLMReasoningBlock)
    case toolCallDelta(LLMToolCallDelta)
    case usage(TokenUsage)
    case finishReason(AssistantFinishReason)
}

public struct LLMResponse: Sendable, Equatable, Hashable {
    public let text: String
    public let reasoningBlocks: [LLMReasoningBlock]
    public let reasoningDurationMilliseconds: Int64?
    public let toolCalls: [ToolCallRecord]
    public let usage: TokenUsage
    public let modelID: String
    public let finishReason: AssistantFinishReason

    /// Joined visible thought text across all `.thought` blocks (convenience for UI/diagnostics).
    public var reasoning: String? {
        LLMReasoningBlock.joinedVisibleText(from: reasoningBlocks)
    }

    public init(
        text: String,
        reasoningBlocks: [LLMReasoningBlock] = [],
        reasoningDurationMilliseconds: Int64? = nil,
        toolCalls: [ToolCallRecord] = [],
        usage: TokenUsage = TokenUsage(inputTokens: 0, outputTokens: 0, cachedInputTokens: 0),
        modelID: String,
        finishReason: AssistantFinishReason
    ) {
        self.text = text
        self.reasoningBlocks = reasoningBlocks
        self.reasoningDurationMilliseconds = reasoningDurationMilliseconds
        self.toolCalls = toolCalls
        self.usage = usage
        self.modelID = modelID
        self.finishReason = finishReason
    }
}

// MARK: - LLMProvider SPI

/// Core provider abstraction for streaming LLM completions with reasoning, tool calling,
/// and prompt cache telemetry.
public protocol LLMProvider: Sendable {
    var providerID: String { get }
    var defaultModelID: String { get }
    var contextWindowTokens: Int { get }
    var capabilities: LLMProviderCapabilities { get }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>
}

public extension LLMProvider {
    var capabilities: LLMProviderCapabilities {
        .standardMultimodal
    }
}
