import Foundation

/// Production streaming OpenAI Responses API provider (`/v1/responses`).
///
/// Guarantees:
/// - Runs strictly stateless (`store: false`) with session-scoped `prompt_cache_key` routing.
/// - Requests `include: ["reasoning.encrypted_content"]` when reasoning is enabled and replays
///   OpenAI-originated `type: "reasoning"` items (`id`, `summary`, `encrypted_content`) verbatim.
/// - Encodes request JSON with `[.sortedKeys, .withoutEscapingSlashes]` for byte-identical KV-Cache prefixes.
/// - Handles both incremental `function_call_arguments.delta` and authoritative `*.done` fallback
///   without duplicating streamed arguments.
public final class OpenAIResponsesProvider: LLMProvider, LLMProtocolCodec, Sendable {
    public static let protocolKind: LLMProtocolKind = .openAIResponses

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
        let combinedSystem = request.systemBlocks
            .map(\.text)
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        var inputItems: [JSONValue] = []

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
                        if case .text(let s) = block, !s.isEmpty { return s }
                        return nil
                    }.joined(separator: "\n\n")
                    if !text.isEmpty {
                        inputItems.append(
                            .object([
                                "type": .string("message"),
                                "role": .string("user"),
                                "content": .array([
                                    .object([
                                        "type": .string("input_text"),
                                        "text": .string(text),
                                    ]),
                                ]),
                            ])
                        )
                    }
                } else {
                    let parts: [JSONValue] = message.blocks.compactMap { block in
                        switch block {
                        case .text(let s): return Self.encodeInputPart(.text(s))
                        case .image(let img): return Self.encodeInputPart(.image(img))
                        case .document(let doc): return Self.encodeInputPart(.document(doc))
                        default: return nil
                        }
                    }
                    if !parts.isEmpty {
                        inputItems.append(
                            .object([
                                "type": .string("message"),
                                "role": .string("user"),
                                "content": .array(parts),
                            ])
                        )
                    }
                }

            case .assistant:
                // 1. Replay OpenAI Responses stateless encrypted reasoning items strictly before message/tool calls.
                for block in message.blocks {
                    if case .reasoning(let reasoningBlock) = block,
                       reasoningBlock.origin == .openAIResponses,
                       let encrypted = reasoningBlock.opaqueToken,
                       !encrypted.isEmpty {
                        var reasoningObj: [String: JSONValue] = [
                            "type": .string("reasoning"),
                            "encrypted_content": .string(encrypted),
                            "summary": reasoningBlock.text.isEmpty
                                ? .array([])
                                : .array([
                                    .object([
                                        "type": .string("summary_text"),
                                        "text": .string(reasoningBlock.text),
                                    ]),
                                ]),
                        ]
                        if let itemID = reasoningBlock.itemID, !itemID.isEmpty {
                            reasoningObj["id"] = .string(itemID)
                        }
                        inputItems.append(.object(reasoningObj))
                    }
                }

                // 2. Assistant visible text message item.
                let text = message.blocks.compactMap { block -> String? in
                    if case .text(let s) = block, !s.isEmpty { return s }
                    return nil
                }.joined()
                if !text.isEmpty {
                    inputItems.append(
                        .object([
                            "type": .string("message"),
                            "role": .string("assistant"),
                            "content": .array([
                                .object([
                                    "type": .string("output_text"),
                                    "text": .string(text),
                                ]),
                            ]),
                        ])
                    )
                }

                // 3. Function call items.
                for block in message.blocks {
                    if case .toolCall(let call) = block {
                        inputItems.append(
                            .object([
                                "type": .string("function_call"),
                                "call_id": .string(call.callID),
                                "name": .string(call.toolName),
                                "arguments": .string(call.argumentsJSON),
                            ])
                        )
                    }
                }

            case .tool:
                for block in message.blocks {
                    if case .toolResult(let result) = block {
                        let outputValue: JSONValue
                        if result.mediaParts.isEmpty {
                            outputValue = .string(result.combinedTextOutput)
                        } else {
                            let encoded = result.parts.compactMap(Self.encodeInputPart)
                            outputValue = encoded.isEmpty
                                ? .string(result.combinedTextOutput)
                                : .array(encoded)
                        }
                        inputItems.append(
                            .object([
                                "type": .string("function_call_output"),
                                "call_id": .string(result.callID),
                                "output": outputValue,
                            ])
                        )
                    } else if case .text(let tailText) = block, !tailText.isEmpty {
                        inputItems.append(
                            .object([
                                "type": .string("message"),
                                "role": .string("user"),
                                "content": .array([
                                    .object([
                                        "type": .string("input_text"),
                                        "text": .string(tailText),
                                    ]),
                                ]),
                            ])
                        )
                    }
                }
            }
        }

        var payload: [String: JSONValue] = [
            "model": .string(request.modelID),
            "input": .array(inputItems),
            "stream": .bool(true),
            "store": .bool(false),
            "max_output_tokens": .integer(Int64(request.maxOutputTokens)),
        ]

        if configuration.enablePromptCaching {
            payload["prompt_cache_key"] = .string("mh-\(request.sessionID.rawValue.uuidString.lowercased())")
        }

        if !combinedSystem.isEmpty {
            payload["instructions"] = .string(combinedSystem)
        }

        if case .effort(let level) = request.reasoning {
            payload["reasoning"] = .object([
                "effort": .string(Self.mapReasoningEffort(level)),
                "summary": .string("auto"),
            ])
            payload["include"] = .array([.string("reasoning.encrypted_content")])
        }

        let isReasoningModel = OpenAICompatibleProvider.isReasoningModelID(request.modelID)
        if !isReasoningModel && !request.reasoning.isEnabled, let temperature = request.temperature {
            payload["temperature"] = .number(temperature)
        }

        if !request.tools.isEmpty {
            let sortedTools = request.tools.sorted { $0.name < $1.name }
            payload["tools"] = .array(
                sortedTools.map { def in
                    .object([
                        "type": .string("function"),
                        "name": .string(def.name),
                        "description": .string(def.description),
                        "parameters": def.parametersSchema,
                    ])
                }
            )
            payload["tool_choice"] = .string("auto")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(JSONValue.object(payload))
    }

    private static func mapReasoningEffort(_ effort: LLMReasoningEffort) -> String {
        switch effort {
        case .max: return "xhigh"
        default: return effort.rawValue
        }
    }

    private static func encodeInputPart(_ part: LLMContentPart) -> JSONValue? {
        switch part {
        case .text(let s):
            guard !s.isEmpty else { return nil }
            return .object([
                "type": .string("input_text"),
                "text": .string(s),
            ])
        case .image(let img):
            return .object([
                "type": .string("input_image"),
                "image_url": .string(img.dataURI),
                "detail": .string("auto"),
            ])
        case .document(let doc):
            return .object([
                "type": .string("input_file"),
                "filename": .string(doc.filename),
                "file_data": .string(doc.dataURI),
            ])
        }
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
        if path.hasSuffix("responses") {
            return baseURL
        }
        if !path.isEmpty {
            return baseURL.appendingPathComponent("responses")
        }
        return baseURL
            .appendingPathComponent("v1")
            .appendingPathComponent("responses")
    }

    public static func makeStreamDecoder(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration
    ) -> any LLMProtocolStreamDecoder {
        OpenAIResponsesStreamDecoder()
    }
}

// MARK: - OpenAI Responses SSE Event State Machine

private struct OpenAIResponsesStreamDecoder: LLMProtocolStreamDecoder {
    private var sawTerminalEvent = false
    private var sawAnyFunctionCall = false
    private var toolIndexByItemID: [String: Int] = [:]
    private var toolIndexByOutputIndex: [Int: Int] = [:]
    private var receivedArgumentsForToolIndex: Set<Int> = []
    private var nextToolIndex = 0

    private var reasoningIndexByItemID: [String: Int] = [:]
    private var reasoningIndexByOutputIndex: [Int: Int] = [:]
    private var nextReasoningIndex = 0

    mutating func process(_ frame: SSEEvent) throws -> [LLMStreamEvent] {
        let raw = frame.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw != "[DONE]" else { return [] }

        guard let data = raw.data(using: .utf8) else {
            throw FatalTurnError(
                category: .protocolMismatch,
                code: "sse_invalid_utf8",
                message: "Non-UTF8 OpenAI Responses SSE frame."
            )
        }

        let envelope: ResponsesSSEEnvelope
        do {
            envelope = try JSONDecoder().decode(ResponsesSSEEnvelope.self, from: data)
        } catch {
            throw FatalTurnError(
                category: .protocolMismatch,
                code: "sse_json_decode_failed",
                message: "Failed to decode OpenAI Responses SSE event: \(error.localizedDescription)"
            )
        }

        var events: [LLMStreamEvent] = []
        let eventType = envelope.type ?? frame.event ?? ""

        switch eventType {
        case "response.output_text.delta":
            if let delta = envelope.delta, !delta.isEmpty {
                events.append(.textDelta(delta))
            }

        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            if let delta = envelope.delta, !delta.isEmpty {
                let rIdx = resolveOrCreateReasoningIndex(
                    itemID: envelope.itemID,
                    outputIndex: envelope.outputIndex
                )
                events.append(.reasoningDelta(index: rIdx, origin: .openAIResponses, text: delta))
            }

        case "response.output_item.added":
            guard let item = envelope.item else { return [] }
            if item.type == "function_call" {
                let toolIndex = allocateToolIndex(itemID: item.id, outputIndex: envelope.outputIndex)
                sawAnyFunctionCall = true
                let initialArgs = item.arguments ?? ""
                if !initialArgs.isEmpty {
                    receivedArgumentsForToolIndex.insert(toolIndex)
                }
                events.append(
                    .toolCallDelta(
                        LLMToolCallDelta(
                            index: toolIndex,
                            callID: item.callID ?? item.id,
                            toolName: item.name,
                            argumentsDelta: initialArgs
                        )
                    )
                )
            } else if item.type == "reasoning" {
                _ = resolveOrCreateReasoningIndex(itemID: item.id, outputIndex: envelope.outputIndex)
            }

        case "response.function_call_arguments.delta":
            guard let delta = envelope.delta, !delta.isEmpty else { return [] }
            let resolvedIndex = resolveExistingToolIndex(
                itemID: envelope.itemID,
                outputIndex: envelope.outputIndex
            )
            receivedArgumentsForToolIndex.insert(resolvedIndex)
            events.append(
                .toolCallDelta(
                    LLMToolCallDelta(
                        index: resolvedIndex,
                        callID: nil,
                        toolName: nil,
                        argumentsDelta: delta
                    )
                )
            )

        case "response.function_call_arguments.done":
            guard let fullArgs = envelope.arguments, !fullArgs.isEmpty else { return [] }
            let resolvedIndex = resolveExistingToolIndex(
                itemID: envelope.itemID,
                outputIndex: envelope.outputIndex
            )
            // Only emit final arguments when incremental deltas were not already received for this call.
            if !receivedArgumentsForToolIndex.contains(resolvedIndex) {
                receivedArgumentsForToolIndex.insert(resolvedIndex)
                events.append(
                    .toolCallDelta(
                        LLMToolCallDelta(
                            index: resolvedIndex,
                            callID: nil,
                            toolName: nil,
                            argumentsDelta: fullArgs
                        )
                    )
                )
            }

        case "response.output_item.done":
            guard let item = envelope.item else { return [] }
            if item.type == "reasoning" {
                let rIdx = resolveOrCreateReasoningIndex(itemID: item.id, outputIndex: envelope.outputIndex)
                let summaryText = (item.summary ?? [])
                    .compactMap(\.text)
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n\n")
                let encrypted = item.encryptedContent
                if !summaryText.isEmpty || (encrypted?.isEmpty == false) {
                    let kind: LLMReasoningBlock.Kind = summaryText.isEmpty ? .redacted : .thought
                    events.append(
                        .reasoningBlockCompleted(
                            index: rIdx,
                            block: LLMReasoningBlock(
                                origin: .openAIResponses,
                                kind: kind,
                                text: summaryText,
                                opaqueToken: encrypted,
                                itemID: item.id
                            )
                        )
                    )
                }
            } else if item.type == "function_call" {
                let toolIndex: Int
                if let itemID = item.id, let mapped = toolIndexByItemID[itemID] {
                    toolIndex = mapped
                } else if let outIdx = envelope.outputIndex, let mapped = toolIndexByOutputIndex[outIdx] {
                    toolIndex = mapped
                } else {
                    toolIndex = allocateToolIndex(itemID: item.id, outputIndex: envelope.outputIndex)
                }
                sawAnyFunctionCall = true
                let finalArgs = item.arguments ?? ""
                let shouldEmitArgs = !finalArgs.isEmpty && !receivedArgumentsForToolIndex.contains(toolIndex)
                if shouldEmitArgs {
                    receivedArgumentsForToolIndex.insert(toolIndex)
                }
                if shouldEmitArgs || item.callID != nil || item.name != nil {
                    events.append(
                        .toolCallDelta(
                            LLMToolCallDelta(
                                index: toolIndex,
                                callID: item.callID ?? item.id,
                                toolName: item.name,
                                argumentsDelta: shouldEmitArgs ? finalArgs : ""
                            )
                        )
                    )
                }
            }

        case "response.completed", "response.incomplete":
            sawTerminalEvent = true
            if let usage = envelope.response?.usage {
                let cached = usage.inputTokensDetails?.cachedTokens ?? 0
                events.append(
                    .usage(
                        TokenUsage(
                            inputTokens: usage.inputTokens ?? 0,
                            outputTokens: usage.outputTokens ?? 0,
                            cachedInputTokens: cached
                        )
                    )
                )
            }
            let finishReason: AssistantFinishReason
            if eventType == "response.incomplete"
                && envelope.response?.incompleteDetails?.reason == "max_output_tokens" {
                finishReason = .maxTokens
            } else if sawAnyFunctionCall {
                finishReason = .toolCalls
            } else {
                finishReason = .stop
            }
            events.append(.finishReason(finishReason))

        case "response.failed":
            let errObj = envelope.response?.error ?? envelope.error
            throw LLMErrorClassifier.classifyStreamError(
                protocolKind: .openAIResponses,
                type: errObj?.type,
                code: errObj?.code,
                message: errObj?.message
            )

        case "error":
            throw LLMErrorClassifier.classifyStreamError(
                protocolKind: .openAIResponses,
                type: envelope.error?.type,
                code: envelope.error?.code,
                message: envelope.error?.message
            )

        default:
            break
        }

        return events
    }

    mutating func finish() throws -> [LLMStreamEvent] {
        guard sawTerminalEvent else {
            throw TransientInfraError(
                category: .streamInterrupted,
                code: "sse_stream_truncated",
                message: "OpenAI Responses SSE stream closed before receiving response.completed."
            )
        }
        return []
    }

    private mutating func allocateToolIndex(itemID: String?, outputIndex: Int?) -> Int {
        let idx = nextToolIndex
        nextToolIndex += 1
        if let itemID, !itemID.isEmpty {
            toolIndexByItemID[itemID] = idx
        }
        if let outputIndex {
            toolIndexByOutputIndex[outputIndex] = idx
        }
        return idx
    }

    private func resolveExistingToolIndex(itemID: String?, outputIndex: Int?) -> Int {
        if let itemID, let mapped = toolIndexByItemID[itemID] {
            return mapped
        }
        if let outputIndex, let mapped = toolIndexByOutputIndex[outputIndex] {
            return mapped
        }
        return max(0, nextToolIndex - 1)
    }

    private mutating func resolveOrCreateReasoningIndex(itemID: String?, outputIndex: Int?) -> Int {
        if let itemID, let mapped = reasoningIndexByItemID[itemID] {
            return mapped
        }
        if let outputIndex, let mapped = reasoningIndexByOutputIndex[outputIndex] {
            return mapped
        }
        let idx = nextReasoningIndex
        nextReasoningIndex += 1
        if let itemID, !itemID.isEmpty {
            reasoningIndexByItemID[itemID] = idx
        }
        if let outputIndex {
            reasoningIndexByOutputIndex[outputIndex] = idx
        }
        return idx
    }
}

// MARK: - OpenAI Responses Wire Decoding Models

private struct ResponsesErrorDetail: Decodable {
    let message: String?
    let type: String?
    let code: String?
}

private struct ResponsesSSEEnvelope: Decodable {
    let type: String?
    let delta: String?
    let arguments: String?
    let itemID: String?
    let outputIndex: Int?
    let item: ResponsesOutputItem?
    let response: ResponsesResponseObject?
    let error: ResponsesErrorDetail?

    enum CodingKeys: String, CodingKey {
        case type
        case delta
        case arguments
        case itemID = "item_id"
        case outputIndex = "output_index"
        case item
        case response
        case error
    }
}

private struct ResponsesSummaryPart: Decodable {
    let type: String?
    let text: String?
}

private struct ResponsesOutputItem: Decodable {
    let id: String?
    let type: String?
    let callID: String?
    let name: String?
    let arguments: String?
    let encryptedContent: String?
    let summary: [ResponsesSummaryPart]?

    enum CodingKeys: String, CodingKey {
        case id
        case type
        case callID = "call_id"
        case name
        case arguments
        case encryptedContent = "encrypted_content"
        case summary
    }
}

private struct ResponsesResponseObject: Decodable {
    let usage: ResponsesUsage?
    let incompleteDetails: ResponsesIncompleteDetails?
    let error: ResponsesErrorDetail?

    enum CodingKeys: String, CodingKey {
        case usage
        case incompleteDetails = "incomplete_details"
        case error
    }
}

private struct ResponsesIncompleteDetails: Decodable {
    let reason: String?
}

private struct ResponsesUsage: Decodable {
    let inputTokens: Int?
    let outputTokens: Int?
    let inputTokensDetails: ResponsesInputTokensDetails?

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case inputTokensDetails = "input_tokens_details"
    }
}

private struct ResponsesInputTokensDetails: Decodable {
    let cachedTokens: Int?

    enum CodingKeys: String, CodingKey {
        case cachedTokens = "cached_tokens"
    }
}
