import Foundation

/// Production streaming Anthropic Messages API provider (`/v1/messages`).
///
/// Guarantees:
/// - Native Prompt Cache breakpoint injection (`cache_control: {"type": "ephemeral"}`) with deterministic
///   4-breakpoint budget enforcement across static system blocks, tool schema tail, and latest message turns.
/// - Deterministic canonical JSON encoding (`[.sortedKeys, .withoutEscapingSlashes]`) for byte-identical prefixes.
/// - Strict alternating `user`/`assistant` role normalization merging consecutive tool results cleanly.
/// - Official Adaptive Thinking driven by `LLMReasoningDirective.effort(level)`:
///   `thinking: { type: "adaptive" }` + `output_config: { effort }`.
/// - Per-block isolated thinking + `signature` accumulation and lossless `redacted_thinking` capture & replay
///   (strictly scoped to `origin == .anthropicMessages`).
public final class AnthropicProvider: LLMProvider, LLMProtocolCodec, Sendable {
    public static let protocolKind: LLMProtocolKind = .anthropicMessages
    public static let defaultAnthropicVersion = "2023-06-01"
    public static let maxPromptCacheBreakpoints = 4

    public let configuration: LLMEndpointConfiguration
    public let anthropicVersion: String
    private let secretVault: any SecretVault
    private let transport: any LLMHTTPTransport
    private let redactor: Redactor?

    public var providerID: String { configuration.providerID }
    public var defaultModelID: String { configuration.modelID }
    public var contextWindowTokens: Int { configuration.contextWindowTokens }
    public var capabilities: LLMProviderCapabilities { configuration.effectiveCapabilities }

    public init(
        configuration: LLMEndpointConfiguration,
        secretVault: any SecretVault,
        transport: any LLMHTTPTransport = URLSessionHTTPTransport(),
        redactor: Redactor? = nil,
        anthropicVersion: String = AnthropicProvider.defaultAnthropicVersion
    ) {
        self.configuration = configuration
        self.secretVault = secretVault
        self.transport = transport
        self.redactor = redactor
        self.anthropicVersion = anthropicVersion
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let anthropicVersion = self.anthropicVersion
        return LLMStreamingExecutor.stream(
            codec: Self.self,
            request: request,
            configuration: configuration,
            secretVault: secretVault,
            transport: transport,
            redactor: redactor,
            buildURLRequest: { req, config, apiKey in
                try Self.buildURLRequest(
                    request: req,
                    configuration: config,
                    apiKey: apiKey,
                    anthropicVersion: anthropicVersion
                )
            }
        )
    }

    // MARK: - Request Construction (Native Prompt Cache Breakpoints + Adaptive/Budget Thinking)

    public static func buildRequestBodyData(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration
    ) throws -> Data {
        let cachingEnabled = configuration.enablePromptCaching
        var remainingCacheBreakpoints = cachingEnabled ? maxPromptCacheBreakpoints : 0

        // 1. System blocks (consume at most 1 cache breakpoint on the last ephemeral system block).
        let nonEmptySystemBlocks = request.systemBlocks.filter { !$0.text.isEmpty }
        let systemCacheIndex: Int?
        if cachingEnabled, remainingCacheBreakpoints > 0,
           let lastEphemeral = nonEmptySystemBlocks.lastIndex(where: { $0.cacheControl == .ephemeral }) {
            systemCacheIndex = lastEphemeral
            remainingCacheBreakpoints -= 1
        } else {
            systemCacheIndex = nil
        }

        let systemArray: [JSONValue] = nonEmptySystemBlocks.enumerated().map { idx, block in
            var obj: [String: JSONValue] = [
                "type": .string("text"),
                "text": .string(block.text),
            ]
            if idx == systemCacheIndex {
                obj["cache_control"] = .object(["type": .string("ephemeral")])
            }
            return .object(obj)
        }

        // 2. Tool cache breakpoint reservation (at most 1 breakpoint on the final sorted tool).
        let shouldCacheToolTail: Bool
        if cachingEnabled,
           remainingCacheBreakpoints > 0,
           !request.tools.isEmpty,
           request.toolCacheControl == .ephemeral {
            shouldCacheToolTail = true
            remainingCacheBreakpoints -= 1
        } else {
            shouldCacheToolTail = false
        }

        // 3. Normalize messages to strict alternating user/assistant turns while tracking each
        //    ephemeral breakpoint candidate on its exact pre-merge final block so we can enforce
        //    the strict 4-breakpoint Anthropic limit keeping the MOST RECENT message breakpoints.
        struct WireTurn {
            let role: String
            var contentBlocks: [JSONValue]
        }

        var turns: [WireTurn] = []
        var messageBreakpointTargets: [(turnIndex: Int, blockIndex: Int)] = []

        func appendTurn(role: String, blocks: [JSONValue], cacheControl: LLMCacheControl?) {
            guard !blocks.isEmpty else { return }
            let targetTurnIndex: Int
            let targetBlockIndex: Int
            if let last = turns.last, last.role == role {
                targetTurnIndex = turns.count - 1
                turns[targetTurnIndex].contentBlocks.append(contentsOf: blocks)
                targetBlockIndex = turns[targetTurnIndex].contentBlocks.count - 1
            } else {
                turns.append(WireTurn(role: role, contentBlocks: blocks))
                targetTurnIndex = turns.count - 1
                targetBlockIndex = blocks.count - 1
            }
            if cachingEnabled, cacheControl == .ephemeral {
                messageBreakpointTargets.append((targetTurnIndex, targetBlockIndex))
            }
        }

        for message in request.messages {
            switch message.role {
            case .user:
                let blocks: [JSONValue] = message.blocks.compactMap { block in
                    switch block {
                    case .text(let s):
                        return Self.encodeContentPart(.text(s))
                    case .image(let img):
                        return Self.encodeContentPart(.image(img))
                    case .document(let doc):
                        return Self.encodeContentPart(.document(doc))
                    default:
                        return nil
                    }
                }
                appendTurn(role: "user", blocks: blocks, cacheControl: message.cacheControl)

            case .tool:
                var blocks: [JSONValue] = []
                for block in message.blocks {
                    switch block {
                    case .toolResult(let result):
                        let contentValue: JSONValue
                        if result.mediaParts.isEmpty {
                            contentValue = .string(result.combinedTextOutput)
                        } else {
                            let encodedParts = result.parts.compactMap(Self.encodeContentPart)
                            contentValue = encodedParts.isEmpty
                                ? .string(result.combinedTextOutput)
                                : .array(encodedParts)
                        }
                        var obj: [String: JSONValue] = [
                            "type": .string("tool_result"),
                            "tool_use_id": .string(result.callID),
                            "content": contentValue,
                        ]
                        if result.isError {
                            obj["is_error"] = .bool(true)
                        }
                        blocks.append(.object(obj))
                    case .text(let s) where !s.isEmpty:
                        blocks.append(
                            .object([
                                "type": .string("text"),
                                "text": .string(s),
                            ])
                        )
                    case .image(let img):
                        if let encoded = Self.encodeContentPart(.image(img)) {
                            blocks.append(encoded)
                        }
                    case .document(let doc):
                        if let encoded = Self.encodeContentPart(.document(doc)) {
                            blocks.append(encoded)
                        }
                    default:
                        break
                    }
                }
                appendTurn(role: "user", blocks: blocks, cacheControl: message.cacheControl)

            case .assistant:
                var blocks: [JSONValue] = []
                for block in message.blocks {
                    switch block {
                    case .reasoning(let reasoningBlock):
                        // Strictly replay Anthropic-originated signed thinking & redacted_thinking blocks.
                        guard reasoningBlock.origin == .anthropicMessages else { continue }
                        switch reasoningBlock.kind {
                        case .thought:
                            if let signature = reasoningBlock.opaqueToken,
                               !signature.isEmpty,
                               !reasoningBlock.text.isEmpty {
                                blocks.append(
                                    .object([
                                        "type": .string("thinking"),
                                        "thinking": .string(reasoningBlock.text),
                                        "signature": .string(signature),
                                    ])
                                )
                            }
                        case .redacted:
                            if let data = reasoningBlock.opaqueToken, !data.isEmpty {
                                blocks.append(
                                    .object([
                                        "type": .string("redacted_thinking"),
                                        "data": .string(data),
                                    ])
                                )
                            }
                        }
                    case .text(let s) where !s.isEmpty:
                        blocks.append(
                            .object([
                                "type": .string("text"),
                                "text": .string(s),
                            ])
                        )
                    case .toolCall(let call):
                        let parsedInput = Self.parseToolInputObject(call.argumentsJSON)
                        blocks.append(
                            .object([
                                "type": .string("tool_use"),
                                "id": .string(call.callID),
                                "name": .string(call.toolName),
                                "input": parsedInput,
                            ])
                        )
                    default:
                        break
                    }
                }
                appendTurn(role: "assistant", blocks: blocks, cacheControl: message.cacheControl)
            }
        }

        // Apply up to `remainingCacheBreakpoints` on the latest message targets (total <= 4).
        if remainingCacheBreakpoints > 0 && !messageBreakpointTargets.isEmpty {
            let selectedTargets = messageBreakpointTargets.suffix(remainingCacheBreakpoints)
            for target in selectedTargets {
                if case .object(var blockObj) = turns[target.turnIndex].contentBlocks[target.blockIndex] {
                    blockObj["cache_control"] = .object(["type": .string("ephemeral")])
                    turns[target.turnIndex].contentBlocks[target.blockIndex] = .object(blockObj)
                }
            }
        }

        let wireMessages: [JSONValue] = turns.map { turn in
            .object([
                "role": .string(turn.role),
                "content": .array(turn.contentBlocks),
            ])
        }

        var payload: [String: JSONValue] = [
            "model": .string(request.modelID),
            "max_tokens": .integer(Int64(request.maxOutputTokens)),
            "stream": .bool(true),
            "messages": .array(wireMessages),
        ]

        if !systemArray.isEmpty {
            payload["system"] = .array(systemArray)
        }

        switch request.reasoning {
        case .effort(let level):
            // Official Anthropic Adaptive Thinking (`thinking.type = "adaptive"` + `output_config.effort`).
            payload["thinking"] = .object([
                "type": .string("adaptive"),
            ])
            payload["output_config"] = .object([
                "effort": .string(Self.mapAdaptiveEffort(level)),
            ])

        case .disabled:
            if let temperature = request.temperature {
                payload["temperature"] = .number(temperature)
            }
        }

        if !request.tools.isEmpty {
            let sortedTools = request.tools.sorted { $0.name < $1.name }
            var wireTools: [JSONValue] = []
            wireTools.reserveCapacity(sortedTools.count)
            for (idx, def) in sortedTools.enumerated() {
                var toolObj: [String: JSONValue] = [
                    "name": .string(def.name),
                    "description": .string(def.description),
                    "input_schema": def.parametersSchema,
                ]
                if shouldCacheToolTail && idx == sortedTools.count - 1 {
                    toolObj["cache_control"] = .object(["type": .string("ephemeral")])
                }
                wireTools.append(.object(toolObj))
            }
            payload["tools"] = .array(wireTools)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(JSONValue.object(payload))
    }

    private static func mapAdaptiveEffort(_ level: LLMReasoningEffort) -> String {
        switch level {
        case .minimal, .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .xhigh: return "xhigh"
        case .max: return "max"
        }
    }

    private static func encodeContentPart(_ part: LLMContentPart) -> JSONValue? {
        switch part {
        case .text(let s):
            guard !s.isEmpty else { return nil }
            return .object([
                "type": .string("text"),
                "text": .string(s),
            ])
        case .image(let img):
            return .object([
                "type": .string("image"),
                "source": .object([
                    "type": .string("base64"),
                    "media_type": .string(img.mimeType),
                    "data": .string(img.dataBase64),
                ]),
            ])
        case .document(let doc):
            return .object([
                "type": .string("document"),
                "source": .object([
                    "type": .string("base64"),
                    "media_type": .string(doc.mimeType),
                    "data": .string(doc.dataBase64),
                ]),
            ])
        }
    }

    public static func buildURLRequest(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration,
        apiKey: String
    ) throws -> URLRequest {
        try buildURLRequest(
            request: request,
            configuration: configuration,
            apiKey: apiKey,
            anthropicVersion: defaultAnthropicVersion
        )
    }

    public static func buildURLRequest(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration,
        apiKey: String,
        anthropicVersion: String
    ) throws -> URLRequest {
        let endpointURL = Self.resolveEndpointURL(baseURL: configuration.baseURL)
        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = configuration.requestTimeoutSeconds
        for (header, value) in configuration.additionalHeaders.sorted(by: { $0.key < $1.key }) {
            urlRequest.setValue(value, forHTTPHeaderField: header)
        }
        // Apply protocol and SecretVault credential headers LAST so additionalHeaders can never hijack auth.
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        urlRequest.httpBody = try buildRequestBodyData(request: request, configuration: configuration)
        return urlRequest
    }

    public static func resolveEndpointURL(baseURL: URL, modelID: String = "") -> URL {
        let path = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix("messages") {
            return baseURL
        }
        if !path.isEmpty {
            return baseURL.appendingPathComponent("messages")
        }
        return baseURL
            .appendingPathComponent("v1")
            .appendingPathComponent("messages")
    }

    public static func makeStreamDecoder(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration
    ) -> any LLMProtocolStreamDecoder {
        AnthropicStreamDecoder()
    }

    private static func parseToolInputObject(_ rawJSON: String) -> JSONValue {
        guard let data = rawJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object = decoded else {
            return .object([:])
        }
        return decoded
    }
}

// MARK: - Anthropic SSE Event State Machine

private struct AnthropicStreamDecoder: LLMProtocolStreamDecoder {
    private struct ActiveThinkingBlock {
        let reasoningIndex: Int
        var text: String
        var signature: String
    }

    private var sawMessageStop = false
    private var baseInputTokens = 0
    private var cacheCreationInputTokens = 0
    private var cacheReadInputTokens = 0
    private var outputTokens = 0
    /// Maps Anthropic content block index -> sequential 0-based `LLMToolCallDelta.index`.
    private var toolCallIndexByBlockIndex: [Int: Int] = [:]
    private var nextToolCallIndex = 0
    /// Maps Anthropic content block index -> isolated thinking block (never concatenating signatures across blocks).
    private var activeThinkingByBlockIndex: [Int: ActiveThinkingBlock] = [:]
    private var nextReasoningIndex = 0

    mutating func process(_ frame: SSEEvent) throws -> [LLMStreamEvent] {
        let raw = frame.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }

        guard let data = raw.data(using: .utf8) else {
            throw FatalTurnError(
                category: .protocolMismatch,
                code: "sse_invalid_utf8",
                message: "Non-UTF8 Anthropic SSE frame."
            )
        }

        let envelope: AnthropicSSEEnvelope
        do {
            envelope = try JSONDecoder().decode(AnthropicSSEEnvelope.self, from: data)
        } catch {
            throw FatalTurnError(
                category: .protocolMismatch,
                code: "sse_json_decode_failed",
                message: "Failed to decode Anthropic SSE event: \(error.localizedDescription)"
            )
        }

        var events: [LLMStreamEvent] = []
        let eventType = envelope.type ?? frame.event ?? ""

        switch eventType {
        case "ping":
            return []

        case "message_start":
            if let usage = envelope.message?.usage {
                baseInputTokens = usage.inputTokens ?? baseInputTokens
                cacheCreationInputTokens = usage.cacheCreationInputTokens ?? cacheCreationInputTokens
                cacheReadInputTokens = usage.cacheReadInputTokens ?? cacheReadInputTokens
                outputTokens = usage.outputTokens ?? outputTokens
                let totalInput = baseInputTokens + cacheCreationInputTokens + cacheReadInputTokens
                events.append(
                    .usage(
                        TokenUsage(
                            inputTokens: totalInput,
                            outputTokens: outputTokens,
                            cachedInputTokens: cacheReadInputTokens
                        )
                    )
                )
            }

        case "content_block_start":
            guard let blockIndex = envelope.index, let block = envelope.contentBlock else { return [] }
            switch block.type {
            case "tool_use":
                let toolIndex = nextToolCallIndex
                nextToolCallIndex += 1
                toolCallIndexByBlockIndex[blockIndex] = toolIndex
                var initialArguments = ""
                if case .object(let dict)? = block.input, !dict.isEmpty,
                   let canonical = try? JSONValue.object(dict).canonicalJSONString() {
                    initialArguments = canonical
                }
                events.append(
                    .toolCallDelta(
                        LLMToolCallDelta(
                            index: toolIndex,
                            callID: block.id,
                            toolName: block.name,
                            argumentsDelta: initialArguments
                        )
                    )
                )
            case "text":
                if let initialText = block.text, !initialText.isEmpty {
                    events.append(.textDelta(initialText))
                }
            case "thinking":
                let rIdx = nextReasoningIndex
                nextReasoningIndex += 1
                let initialThinking = block.thinking ?? ""
                let initialSignature = block.signature ?? ""
                activeThinkingByBlockIndex[blockIndex] = ActiveThinkingBlock(
                    reasoningIndex: rIdx,
                    text: initialThinking,
                    signature: initialSignature
                )
                if !initialThinking.isEmpty {
                    events.append(.reasoningDelta(index: rIdx, origin: .anthropicMessages, text: initialThinking))
                }
            case "redacted_thinking":
                if let encrypted = block.data, !encrypted.isEmpty {
                    let rIdx = nextReasoningIndex
                    nextReasoningIndex += 1
                    events.append(
                        .reasoningBlockCompleted(
                            index: rIdx,
                            block: LLMReasoningBlock(
                                origin: .anthropicMessages,
                                kind: .redacted,
                                text: "",
                                opaqueToken: encrypted
                            )
                        )
                    )
                }
            default:
                break
            }

        case "content_block_delta":
            guard let delta = envelope.delta else { return [] }
            switch delta.type {
            case "text_delta":
                if let text = delta.text, !text.isEmpty {
                    events.append(.textDelta(text))
                }
            case "thinking_delta":
                if let blockIndex = envelope.index,
                   let thinking = delta.thinking,
                   !thinking.isEmpty {
                    if var entry = activeThinkingByBlockIndex[blockIndex] {
                        entry.text.append(thinking)
                        activeThinkingByBlockIndex[blockIndex] = entry
                        events.append(.reasoningDelta(index: entry.reasoningIndex, origin: .anthropicMessages, text: thinking))
                    } else {
                        let rIdx = nextReasoningIndex
                        nextReasoningIndex += 1
                        activeThinkingByBlockIndex[blockIndex] = ActiveThinkingBlock(
                            reasoningIndex: rIdx,
                            text: thinking,
                            signature: ""
                        )
                        events.append(.reasoningDelta(index: rIdx, origin: .anthropicMessages, text: thinking))
                    }
                }
            case "signature_delta":
                if let blockIndex = envelope.index,
                   let signature = delta.signature,
                   !signature.isEmpty {
                    if var entry = activeThinkingByBlockIndex[blockIndex] {
                        entry.signature.append(signature)
                        activeThinkingByBlockIndex[blockIndex] = entry
                    } else {
                        let rIdx = nextReasoningIndex
                        nextReasoningIndex += 1
                        activeThinkingByBlockIndex[blockIndex] = ActiveThinkingBlock(
                            reasoningIndex: rIdx,
                            text: "",
                            signature: signature
                        )
                    }
                }
            case "input_json_delta":
                if let blockIndex = envelope.index,
                   let toolIndex = toolCallIndexByBlockIndex[blockIndex],
                   let partialJSON = delta.partialJSON,
                   !partialJSON.isEmpty {
                    events.append(
                        .toolCallDelta(
                            LLMToolCallDelta(
                                index: toolIndex,
                                callID: nil,
                                toolName: nil,
                                argumentsDelta: partialJSON
                            )
                        )
                    )
                }
            default:
                break
            }

        case "content_block_stop":
            if let blockIndex = envelope.index,
               let entry = activeThinkingByBlockIndex.removeValue(forKey: blockIndex) {
                if !entry.text.isEmpty || !entry.signature.isEmpty {
                    events.append(
                        .reasoningBlockCompleted(
                            index: entry.reasoningIndex,
                            block: LLMReasoningBlock(
                                origin: .anthropicMessages,
                                kind: .thought,
                                text: entry.text,
                                opaqueToken: entry.signature.isEmpty ? nil : entry.signature
                            )
                        )
                    )
                }
            }

        case "message_delta":
            if let usage = envelope.usage {
                if let input = usage.inputTokens {
                    baseInputTokens = max(baseInputTokens, input)
                }
                if let cacheCreate = usage.cacheCreationInputTokens {
                    cacheCreationInputTokens = max(cacheCreationInputTokens, cacheCreate)
                }
                if let cacheRead = usage.cacheReadInputTokens {
                    cacheReadInputTokens = max(cacheReadInputTokens, cacheRead)
                }
                if let output = usage.outputTokens {
                    outputTokens = max(outputTokens, output)
                }
                let totalInput = baseInputTokens + cacheCreationInputTokens + cacheReadInputTokens
                events.append(
                    .usage(
                        TokenUsage(
                            inputTokens: totalInput,
                            outputTokens: outputTokens,
                            cachedInputTokens: cacheReadInputTokens
                        )
                    )
                )
            }
            if let stopReason = envelope.delta?.stopReason, !stopReason.isEmpty {
                events.append(.finishReason(Self.mapStopReason(stopReason)))
            }

        case "message_stop":
            sawMessageStop = true

        case "error":
            throw LLMErrorClassifier.classifyStreamError(
                protocolKind: .anthropicMessages,
                type: envelope.error?.type,
                code: envelope.error?.type,
                message: envelope.error?.message
            )

        default:
            break
        }

        return events
    }

    mutating func finish() throws -> [LLMStreamEvent] {
        var events: [LLMStreamEvent] = []
        // Flush any unclosed thinking blocks defensively in index order.
        for blockIndex in activeThinkingByBlockIndex.keys.sorted() {
            if let entry = activeThinkingByBlockIndex.removeValue(forKey: blockIndex),
               (!entry.text.isEmpty || !entry.signature.isEmpty) {
                events.append(
                    .reasoningBlockCompleted(
                        index: entry.reasoningIndex,
                        block: LLMReasoningBlock(
                            origin: .anthropicMessages,
                            kind: .thought,
                            text: entry.text,
                            opaqueToken: entry.signature.isEmpty ? nil : entry.signature
                        )
                    )
                )
            }
        }
        guard sawMessageStop else {
            throw TransientInfraError(
                category: .streamInterrupted,
                code: "sse_stream_truncated",
                message: "Anthropic SSE stream closed before receiving message_stop."
            )
        }
        return events
    }

    private static func mapStopReason(_ raw: String) -> AssistantFinishReason {
        switch raw {
        case "end_turn", "stop_sequence", "pause_turn":
            return .stop
        case "tool_use":
            return .toolCalls
        case "max_tokens":
            return .maxTokens
        case "refusal":
            return .error
        default:
            return .stop
        }
    }
}

// MARK: - Anthropic Wire Decoding Models

private struct AnthropicErrorDetail: Decodable {
    let type: String?
    let message: String?
}

private struct AnthropicSSEEnvelope: Decodable {
    let type: String?
    let index: Int?
    let message: AnthropicMessageHeader?
    let contentBlock: AnthropicContentBlockStart?
    let delta: AnthropicDeltaPayload?
    let usage: AnthropicUsagePayload?
    let error: AnthropicErrorDetail?

    enum CodingKeys: String, CodingKey {
        case type
        case index
        case message
        case contentBlock = "content_block"
        case delta
        case usage
        case error
    }
}

private struct AnthropicMessageHeader: Decodable {
    let usage: AnthropicUsagePayload?
}

private struct AnthropicContentBlockStart: Decodable {
    let type: String
    let id: String?
    let name: String?
    let text: String?
    let thinking: String?
    let signature: String?
    let data: String?
    let input: JSONValue?
}

private struct AnthropicDeltaPayload: Decodable {
    let type: String?
    let text: String?
    let thinking: String?
    let signature: String?
    let partialJSON: String?
    let stopReason: String?

    enum CodingKeys: String, CodingKey {
        case type
        case text
        case thinking
        case signature
        case partialJSON = "partial_json"
        case stopReason = "stop_reason"
    }
}

private struct AnthropicUsagePayload: Decodable {
    let inputTokens: Int?
    let outputTokens: Int?
    let cacheCreationInputTokens: Int?
    let cacheReadInputTokens: Int?

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case cacheCreationInputTokens = "cache_creation_input_tokens"
        case cacheReadInputTokens = "cache_read_input_tokens"
    }
}
