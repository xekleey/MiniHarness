import Foundation

/// Production streaming OpenAI-compatible Chat Completions provider (`/v1/chat/completions`).
///
/// Guarantees:
/// - Resolves API credentials exclusively from `SecretVault` and registers them in `Redactor`.
/// - Encodes request JSON with `[.sortedKeys, .withoutEscapingSlashes]` for byte-identical KV-Cache prefixes.
/// - Streams text deltas, reasoning deltas (`reasoning_content`/`reasoning`), fragmented tool calls,
///   and prompt cache usage telemetry (`prompt_tokens_details.cached_tokens`).
/// - Replays OpenAI-Chat-originated `reasoning_content` on assistant turns with `tool_calls` (required by
///   DeepSeek Thinking / multi-step tool calling).
/// - Explicitly classifies HTTP 429/5xx and mid-stream SSE truncation as `TransientInfraError`,
///   and auth/schema errors as `FatalTurnError` (zero silent fallbacks).
public final class OpenAICompatibleProvider: LLMProvider, LLMProtocolCodec, Sendable {
    public static let protocolKind: LLMProtocolKind = .openAIChatCompletions

    public let configuration: LLMEndpointConfiguration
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
        redactor: Redactor? = nil
    ) {
        self.configuration = configuration
        self.secretVault = secretVault
        self.transport = transport
        self.redactor = redactor
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        LLMStreamingExecutor.stream(
            codec: Self.self,
            request: request,
            configuration: configuration,
            secretVault: secretVault,
            transport: transport,
            redactor: redactor
        )
    }

    // MARK: - Request Construction (Deterministic Canonical Serialization)

    public static func buildRequestBodyData(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration
    ) throws -> Data {
        var wireMessages: [JSONValue] = []

        // 1. Static system prefix blocks (concatenated deterministically; never mutates across epoch).
        let combinedSystem = request.systemBlocks
            .map(\.text)
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        if !combinedSystem.isEmpty {
            wireMessages.append(
                .object([
                    "role": .string("system"),
                    "content": .string(combinedSystem),
                ])
            )
        }

        // Helper that appends a `role: "user"` turn while coalescing any immediately preceding
        // `role: "user"` turn (e.g. tool-image User-Injection Proxy + trailing VolatileTailInjector)
        // so strict OpenAI-compatible gateways never receive two consecutive `user` messages.
        func appendUserWireMessage(plainTextIfUnmerged: String?, parts: [JSONValue]) {
            if let last = wireMessages.last,
               case .object(var lastObj) = last,
               case .string("user") = lastObj["role"] {
                var merged: [JSONValue] = []
                if case .string(let prevText) = lastObj["content"], !prevText.isEmpty {
                    merged.append(.object([
                        "type": .string("text"),
                        "text": .string(prevText),
                    ]))
                } else if case .array(let prevArr) = lastObj["content"] {
                    merged.append(contentsOf: prevArr)
                }
                if !parts.isEmpty {
                    merged.append(contentsOf: parts)
                } else if let plainTextIfUnmerged, !plainTextIfUnmerged.isEmpty {
                    merged.append(.object([
                        "type": .string("text"),
                        "text": .string(plainTextIfUnmerged),
                    ]))
                }
                lastObj["content"] = .array(merged)
                wireMessages[wireMessages.count - 1] = .object(lastObj)
                return
            }

            if let plainTextIfUnmerged {
                wireMessages.append(
                    .object([
                        "role": .string("user"),
                        "content": .string(plainTextIfUnmerged),
                    ])
                )
            } else if !parts.isEmpty {
                wireMessages.append(
                    .object([
                        "role": .string("user"),
                        "content": .array(parts),
                    ])
                )
            }
        }

        // 2. Conversation messages.
        for message in request.messages {
            switch message.role {
            case .user:
                let hasMedia = message.blocks.contains { block in
                    switch block {
                    case .image, .document: return true
                    default: return false
                    }
                }
                if !hasMedia {
                    let text = message.blocks.compactMap { block -> String? in
                        if case .text(let s) = block { return s }
                        return nil
                    }.joined(separator: "\n\n")
                    appendUserWireMessage(plainTextIfUnmerged: text, parts: [])
                } else {
                    let parts: [JSONValue] = message.blocks.compactMap { block in
                        switch block {
                        case .text(let s): return Self.encodeUserPart(.text(s))
                        case .image(let img): return Self.encodeUserPart(.image(img))
                        case .document(let doc): return Self.encodeUserPart(.document(doc))
                        default: return nil
                        }
                    }
                    appendUserWireMessage(plainTextIfUnmerged: nil, parts: parts)
                }

            case .assistant:
                let text = message.blocks.compactMap { block -> String? in
                    if case .text(let s) = block { return s }
                    return nil
                }.joined()
                let toolCalls: [JSONValue] = message.blocks.compactMap { block in
                    guard case .toolCall(let call) = block else { return nil }
                    return .object([
                        "id": .string(call.callID),
                        "type": .string("function"),
                        "function": .object([
                            "name": .string(call.toolName),
                            "arguments": .string(call.argumentsJSON),
                        ]),
                    ])
                }

                var obj: [String: JSONValue] = [
                    "role": .string("assistant"),
                    "content": text.isEmpty && !toolCalls.isEmpty ? .null : .string(text),
                ]
                if !toolCalls.isEmpty {
                    obj["tool_calls"] = .array(toolCalls)
                    // Replay `reasoning_content` strictly for OpenAI-Chat-originated thought blocks
                    // on tool-calling turns (required by DeepSeek Thinking multi-step tool chains).
                    let chatReasoning = message.blocks.compactMap { block -> String? in
                        guard case .reasoning(let r) = block,
                              r.origin == .openAIChatCompletions,
                              r.kind == .thought,
                              !r.text.isEmpty else {
                            return nil
                        }
                        return r.text
                    }.joined(separator: "\n\n")
                    if !chatReasoning.isEmpty {
                        obj["reasoning_content"] = .string(chatReasoning)
                    }
                }
                wireMessages.append(.object(obj))

            case .tool:
                var injectedMediaParts: [JSONValue] = []
                var trailingTextSegments: [String] = []

                for block in message.blocks {
                    if case .toolResult(let result) = block {
                        let baseOutput = result.combinedTextOutput
                        let media = result.mediaParts
                        let toolText: String
                        if media.isEmpty {
                            toolText = baseOutput
                        } else {
                            let note = "[Visual attachment(s) returned by \(result.toolName) are provided in the following user message.]"
                            toolText = baseOutput.isEmpty ? note : "\(baseOutput)\n\(note)"
                            for part in media {
                                if case .image(let img) = part {
                                    let label = img.sourcePath.map { "[Tool visual output: \(result.toolName) (\($0))]" }
                                        ?? "[Tool visual output: \(result.toolName)]"
                                    injectedMediaParts.append(.object([
                                        "type": .string("text"),
                                        "text": .string(label),
                                    ]))
                                }
                                if let encoded = Self.encodeUserPart(part) {
                                    injectedMediaParts.append(encoded)
                                }
                            }
                        }
                        wireMessages.append(
                            .object([
                                "role": .string("tool"),
                                "tool_call_id": .string(result.callID),
                                "content": .string(toolText),
                            ])
                        )
                    } else if case .text(let tailText) = block, !tailText.isEmpty {
                        trailingTextSegments.append(tailText)
                    }
                }

                // User-Injection Proxy Pattern: emit tool visual media + any trailing volatile text
                // as a single coalesced `role: "user"` message strictly AFTER all `role: "tool"` messages.
                if !injectedMediaParts.isEmpty {
                    for seg in trailingTextSegments {
                        injectedMediaParts.append(.object([
                            "type": .string("text"),
                            "text": .string(seg),
                        ]))
                    }
                    appendUserWireMessage(plainTextIfUnmerged: nil, parts: injectedMediaParts)
                } else if !trailingTextSegments.isEmpty {
                    appendUserWireMessage(
                        plainTextIfUnmerged: trailingTextSegments.joined(separator: "\n\n"),
                        parts: []
                    )
                }
            }
        }

        let isReasoningModel = Self.isReasoningModelID(request.modelID)
        let useMaxCompletionTokens = configuration.usesMaxCompletionTokens ?? isReasoningModel

        var payload: [String: JSONValue] = [
            "model": .string(request.modelID),
            "messages": .array(wireMessages),
            "stream": .bool(true),
        ]

        if configuration.supportsStreamUsageOptions {
            payload["stream_options"] = .object([
                "include_usage": .bool(true),
            ])
        }

        if useMaxCompletionTokens {
            payload["max_completion_tokens"] = .integer(Int64(request.maxOutputTokens))
        } else {
            payload["max_tokens"] = .integer(Int64(request.maxOutputTokens))
        }

        if case .effort(let level) = request.reasoning {
            payload["reasoning_effort"] = .string(level.rawValue)
        }

        // OpenAI reasoning models (o1/o3/o4/gpt-5) reject custom `temperature` values.
        if !isReasoningModel, let temperature = request.temperature {
            payload["temperature"] = .number(temperature)
        }

        if !request.tools.isEmpty {
            let sortedTools = request.tools.sorted { $0.name < $1.name }
            payload["tools"] = .array(
                sortedTools.map { def in
                    .object([
                        "type": .string("function"),
                        "function": .object([
                            "name": .string(def.name),
                            "description": .string(def.description),
                            "parameters": def.parametersSchema,
                        ]),
                    ])
                }
            )
            payload["tool_choice"] = .string("auto")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(JSONValue.object(payload))
    }

    private static func encodeUserPart(_ part: LLMContentPart) -> JSONValue? {
        switch part {
        case .text(let s):
            guard !s.isEmpty else { return nil }
            return .object([
                "type": .string("text"),
                "text": .string(s),
            ])
        case .image(let img):
            return .object([
                "type": .string("image_url"),
                "image_url": .object([
                    "url": .string(img.dataURI),
                    "detail": .string("auto"),
                ]),
            ])
        case .document(let doc):
            if let fallback = doc.extractedTextFallback, !fallback.isEmpty {
                return .object([
                    "type": .string("text"),
                    "text": .string("<attached_pdf name=\"\(doc.filename)\">\n\(fallback)\n</attached_pdf>"),
                ])
            }
            return .object([
                "type": .string("file"),
                "file": .object([
                    "filename": .string(doc.filename),
                    "file_data": .string(doc.dataURI),
                ]),
            ])
        }
    }

    /// Heuristic matching OpenAI reasoning model families (`o1`, `o3`, `o4`, `gpt-5`),
    /// including provider-prefixed names such as `openai/o3` or `openai/gpt-5-mini`.
    public static func isReasoningModelID(_ modelID: String) -> Bool {
        let normalized = modelID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: "/")
            .last
            .map(String.init) ?? ""
        return normalized.hasPrefix("o1")
            || normalized.hasPrefix("o3")
            || normalized.hasPrefix("o4")
            || normalized.hasPrefix("gpt-5")
    }

    public static func buildURLRequest(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration,
        apiKey: String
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
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.httpBody = try buildRequestBodyData(request: request, configuration: configuration)
        return urlRequest
    }

    public static func resolveEndpointURL(baseURL: URL, modelID: String = "") -> URL {
        let path = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix("chat/completions") {
            return baseURL
        }
        if !path.isEmpty {
            return baseURL.appendingPathComponent("chat/completions")
        }
        return baseURL
            .appendingPathComponent("v1")
            .appendingPathComponent("chat/completions")
    }

    public static func makeStreamDecoder(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration
    ) -> any LLMProtocolStreamDecoder {
        OpenAIChatStreamDecoder()
    }
}

// MARK: - OpenAI Chat Completions SSE Decoder

private struct OpenAIChatStreamDecoder: LLMProtocolStreamDecoder {
    private var sawDone = false
    private var sawFinishReason = false

    mutating func process(_ frame: SSEEvent) throws -> [LLMStreamEvent] {
        let raw = frame.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }
        if raw == "[DONE]" {
            sawDone = true
            return []
        }

        guard let data = raw.data(using: .utf8) else {
            throw FatalTurnError(
                category: .protocolMismatch,
                code: "sse_invalid_utf8",
                message: "Non-UTF8 OpenAI SSE frame."
            )
        }

        let chunk: OpenAIStreamChunk
        do {
            chunk = try JSONDecoder().decode(OpenAIStreamChunk.self, from: data)
        } catch {
            throw FatalTurnError(
                category: .protocolMismatch,
                code: "sse_json_decode_failed",
                message: "Failed to decode OpenAI SSE chunk: \(error.localizedDescription)"
            )
        }

        if let errorObj = chunk.error {
            throw LLMErrorClassifier.classifyStreamError(
                protocolKind: .openAIChatCompletions,
                type: errorObj.type,
                code: errorObj.code,
                message: errorObj.message
            )
        }

        var events: [LLMStreamEvent] = []

        if let choice = chunk.choices?.first {
            if let delta = choice.delta {
                if let reasoning = delta.reasoningContent ?? delta.reasoning, !reasoning.isEmpty {
                    events.append(.reasoningDelta(index: 0, origin: .openAIChatCompletions, text: reasoning))
                }
                if let content = delta.content, !content.isEmpty {
                    events.append(.textDelta(content))
                }
                if let toolCalls = delta.toolCalls {
                    for tc in toolCalls {
                        events.append(
                            .toolCallDelta(
                                LLMToolCallDelta(
                                    index: tc.index ?? 0,
                                    callID: tc.id,
                                    toolName: tc.function?.name,
                                    argumentsDelta: tc.function?.arguments ?? ""
                                )
                            )
                        )
                    }
                }
            }

            if let finish = choice.finishReason, !finish.isEmpty {
                sawFinishReason = true
                events.append(.finishReason(Self.mapFinishReason(finish)))
            }
        }

        if let usage = chunk.usage {
            let cached = usage.promptTokensDetails?.cachedTokens ?? usage.promptCacheHitTokens ?? 0
            events.append(
                .usage(
                    TokenUsage(
                        inputTokens: usage.promptTokens ?? 0,
                        outputTokens: usage.completionTokens ?? 0,
                        cachedInputTokens: cached
                    )
                )
            )
        }

        return events
    }

    mutating func finish() throws -> [LLMStreamEvent] {
        guard sawFinishReason else {
            throw TransientInfraError(
                category: .streamInterrupted,
                code: "sse_stream_truncated",
                message: sawDone
                    ? "OpenAI-compatible SSE stream ended with [DONE] without emitting a finish_reason."
                    : "OpenAI-compatible SSE stream closed before [DONE] or finish_reason."
            )
        }
        return []
    }

    private static func mapFinishReason(_ raw: String) -> AssistantFinishReason {
        switch raw {
        case "stop":
            return .stop
        case "tool_calls", "function_call":
            return .toolCalls
        case "length":
            return .maxTokens
        case "content_filter":
            return .error
        default:
            return .stop
        }
    }
}

// MARK: - OpenAI Wire Decoding Models

private struct OpenAIStreamError: Decodable {
    let message: String?
    let type: String?
    let code: String?
}

private struct OpenAIStreamChunk: Decodable {
    let choices: [OpenAIStreamChoice]?
    let usage: OpenAIUsage?
    let error: OpenAIStreamError?
}

private struct OpenAIStreamChoice: Decodable {
    let delta: OpenAIStreamDelta?
    let finishReason: String?

    enum CodingKeys: String, CodingKey {
        case delta
        case finishReason = "finish_reason"
    }
}

private struct OpenAIStreamDelta: Decodable {
    let content: String?
    let reasoningContent: String?
    let reasoning: String?
    let toolCalls: [OpenAIStreamToolCall]?

    enum CodingKeys: String, CodingKey {
        case content
        case reasoningContent = "reasoning_content"
        case reasoning
        case toolCalls = "tool_calls"
    }
}

private struct OpenAIStreamToolCall: Decodable {
    let index: Int?
    let id: String?
    let function: OpenAIStreamFunctionDelta?
}

private struct OpenAIStreamFunctionDelta: Decodable {
    let name: String?
    let arguments: String?
}

private struct OpenAIUsage: Decodable {
    let promptTokens: Int?
    let completionTokens: Int?
    let promptCacheHitTokens: Int?
    let promptTokensDetails: OpenAIPromptTokensDetails?

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case promptCacheHitTokens = "prompt_cache_hit_tokens"
        case promptTokensDetails = "prompt_tokens_details"
    }
}

private struct OpenAIPromptTokensDetails: Decodable {
    let cachedTokens: Int?

    enum CodingKeys: String, CodingKey {
        case cachedTokens = "cached_tokens"
    }
}
