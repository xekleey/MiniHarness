import Foundation

/// Production streaming Google Gemini native REST API provider
/// (`POST /v1beta/models/{model}:streamGenerateContent?alt=sse`).
///
/// Guarantees:
/// - Authenticates strictly via the official `x-goog-api-key` HTTP header (never leaking keys into URL query strings).
/// - Encodes request JSON with `[.sortedKeys, .withoutEscapingSlashes]` for deterministic prefix caching.
/// - Native multimodal `inlineData` for user images/PDFs AND `functionResponse.parts` for tool visual outputs.
/// - Uses standard JSON Schema via `functionDeclarations[].parametersJsonSchema` (zero lossy schema translation).
/// - Full `thinkingConfig` (`thinkingLevel` + `includeThoughts: true`) and lossless
///   `thoughtSignature` round-tripping on both thought parts and `functionCall` parts, scoped strictly to
///   `origin == .geminiGenerateContent`.
public final class GeminiProvider: LLMProvider, LLMProtocolCodec, Sendable {
    public static let protocolKind: LLMProtocolKind = .geminiGenerateContent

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

    // MARK: - Endpoint Resolution

    /// Strips any leading `models/` resource prefix so bare model IDs and resource names normalize identically.
    public static func normalizedModelResourceID(_ rawModelID: String) -> String {
        let trimmed = rawModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("models/") {
            return String(trimmed.dropFirst("models/".count))
        }
        return trimmed
    }

    public static func resolveEndpointURL(baseURL: URL, modelID: String) -> URL {
        let cleanModel = normalizedModelResourceID(modelID)
        let effectiveModel = cleanModel.isEmpty ? "{model}" : cleanModel
        let rawPath = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        var targetURL = baseURL
        if rawPath.lowercased().hasSuffix(":streamgeneratecontent") {
            // Preserve caller's full streaming endpoint URL.
        } else if rawPath.isEmpty {
            targetURL = baseURL
                .appendingPathComponent("v1beta")
                .appendingPathComponent("models")
                .appendingPathComponent("\(effectiveModel):streamGenerateContent")
        } else if rawPath.lowercased().hasSuffix("/models") || rawPath.lowercased() == "models" {
            targetURL = baseURL.appendingPathComponent("\(effectiveModel):streamGenerateContent")
        } else {
            targetURL = baseURL
                .appendingPathComponent("models")
                .appendingPathComponent("\(effectiveModel):streamGenerateContent")
        }

        guard var components = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) else {
            return targetURL
        }
        var items = components.queryItems ?? []
        if let existingIdx = items.firstIndex(where: { $0.name.lowercased() == "alt" }) {
            items[existingIdx] = URLQueryItem(name: "alt", value: "sse")
        } else {
            items.append(URLQueryItem(name: "alt", value: "sse"))
        }
        components.queryItems = items
        return components.url ?? targetURL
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

        // Pre-scan wire call IDs originated by Gemini so `functionCall.id` and `functionResponse.id`
        // stay 100% symmetrical (echoing `id` if and only if Gemini issued one on the wire).
        var geminiWireCallIDs: Set<String> = []
        for message in request.messages where message.role == .assistant {
            for block in message.blocks {
                if case .toolCall(let call) = block,
                   let meta = call.wireMetadata,
                   meta.origin == .geminiGenerateContent,
                   meta.hasWireCallID {
                    geminiWireCallIDs.insert(call.callID)
                }
            }
        }

        struct WireContentTurn {
            let role: String
            var parts: [JSONValue]
        }

        var turns: [WireContentTurn] = []

        func appendTurn(role: String, parts: [JSONValue]) {
            guard !parts.isEmpty else { return }
            if let last = turns.last, last.role == role {
                turns[turns.count - 1].parts.append(contentsOf: parts)
            } else {
                turns.append(WireContentTurn(role: role, parts: parts))
            }
        }

        for message in request.messages {
            switch message.role {
            case .user:
                let parts: [JSONValue] = message.blocks.compactMap { block in
                    switch block {
                    case .text(let s): return Self.encodeUserPart(.text(s))
                    case .image(let img): return Self.encodeUserPart(.image(img))
                    case .document(let doc): return Self.encodeUserPart(.document(doc))
                    default: return nil
                    }
                }
                appendTurn(role: "user", parts: parts)

            case .assistant:
                var parts: [JSONValue] = []
                var trailingRedactedTokens: [String] = []

                for block in message.blocks {
                    switch block {
                    case .reasoning(let r):
                        guard r.origin == .geminiGenerateContent else { continue }
                        switch r.kind {
                        case .thought:
                            guard !r.text.isEmpty || r.opaqueToken != nil else { continue }
                            var partObj: [String: JSONValue] = [
                                "thought": .bool(true),
                                "text": .string(r.text),
                            ]
                            if let sig = r.opaqueToken, !sig.isEmpty {
                                partObj["thoughtSignature"] = .string(sig)
                            }
                            parts.append(.object(partObj))
                        case .redacted:
                            if let sig = r.opaqueToken, !sig.isEmpty {
                                trailingRedactedTokens.append(sig)
                            }
                        }

                    case .text(let s) where !s.isEmpty:
                        parts.append(.object(["text": .string(s)]))

                    case .toolCall(let call):
                        var fcObj: [String: JSONValue] = [
                            "name": .string(call.toolName),
                            "args": Self.parseToolInputObject(call.argumentsJSON),
                        ]
                        if geminiWireCallIDs.contains(call.callID) {
                            fcObj["id"] = .string(call.callID)
                        }
                        var partObj: [String: JSONValue] = [
                            "functionCall": .object(fcObj),
                        ]
                        if let meta = call.wireMetadata,
                           meta.origin == .geminiGenerateContent,
                           let sig = meta.thoughtSignature,
                           !sig.isEmpty {
                            partObj["thoughtSignature"] = .string(sig)
                        }
                        parts.append(.object(partObj))

                    default:
                        break
                    }
                }

                // Attach any trailing non-thought `thoughtSignature` back onto the final text part
                // (exact Gemini 3 wire layout), or emit a dedicated signature-bearing part if none exists.
                for sig in trailingRedactedTokens {
                    if let lastTextIdx = parts.lastIndex(where: { part in
                        guard case .object(let dict) = part,
                              dict["text"] != nil,
                              dict["thought"] == nil,
                              dict["thoughtSignature"] == nil else {
                            return false
                        }
                        return true
                    }), case .object(var dict) = parts[lastTextIdx] {
                        dict["thoughtSignature"] = .string(sig)
                        parts[lastTextIdx] = .object(dict)
                    } else {
                        parts.append(.object([
                            "thought": .bool(true),
                            "text": .string(""),
                            "thoughtSignature": .string(sig),
                        ]))
                    }
                }

                appendTurn(role: "model", parts: parts)

            case .tool:
                // Official Gemini REST spec uses `role: "user"` for `functionResponse` turns.
                var parts: [JSONValue] = []
                for block in message.blocks {
                    switch block {
                    case .toolResult(let result):
                        var responseObj: [String: JSONValue] = [
                            "output": .string(result.combinedTextOutput),
                        ]
                        if result.isError {
                            responseObj["is_error"] = .bool(true)
                            if let code = result.errorCode, !code.isEmpty {
                                responseObj["error"] = .string(code)
                            }
                        }

                        var frObj: [String: JSONValue] = [
                            "name": .string(result.toolName),
                            "response": .object(responseObj),
                        ]
                        if geminiWireCallIDs.contains(result.callID) {
                            frObj["id"] = .string(result.callID)
                        }

                        // Native multimodal tool outputs (`functionResponse.parts` with `inlineData`).
                        let mediaParts = result.mediaParts.compactMap(Self.encodeMediaPart)
                        if !mediaParts.isEmpty {
                            frObj["parts"] = .array(mediaParts)
                        }

                        parts.append(.object(["functionResponse": .object(frObj)]))

                    case .text(let s) where !s.isEmpty:
                        parts.append(.object(["text": .string(s)]))

                    case .image(let img):
                        if let encoded = Self.encodeUserPart(.image(img)) {
                            parts.append(encoded)
                        }

                    case .document(let doc):
                        if let encoded = Self.encodeUserPart(.document(doc)) {
                            parts.append(encoded)
                        }

                    default:
                        break
                    }
                }
                appendTurn(role: "user", parts: parts)
            }
        }

        let wireContents: [JSONValue] = turns.map { turn in
            .object([
                "role": .string(turn.role),
                "parts": .array(turn.parts),
            ])
        }

        var generationConfig: [String: JSONValue] = [
            "maxOutputTokens": .integer(Int64(request.maxOutputTokens)),
        ]
        if let temperature = request.temperature {
            generationConfig["temperature"] = .number(temperature)
        }

        switch request.reasoning {
        case .disabled:
            break
        case .effort(let level):
            generationConfig["thinkingConfig"] = .object([
                "thinkingLevel": .string(Self.mapThinkingLevel(level)),
                "includeThoughts": .bool(true),
            ])
        }

        var payload: [String: JSONValue] = [
            "contents": .array(wireContents),
            "generationConfig": .object(generationConfig),
        ]

        if !combinedSystem.isEmpty {
            payload["systemInstruction"] = .object([
                "parts": .array([
                    .object(["text": .string(combinedSystem)]),
                ]),
            ])
        }

        if !request.tools.isEmpty {
            let sortedTools = request.tools.sorted { $0.name < $1.name }
            let declarations: [JSONValue] = sortedTools.map { def in
                .object([
                    "name": .string(def.name),
                    "description": .string(def.description),
                    "parametersJsonSchema": def.parametersSchema,
                ])
            }
            payload["tools"] = .array([
                .object([
                    "functionDeclarations": .array(declarations),
                ]),
            ])
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(JSONValue.object(payload))
    }

    public static func buildURLRequest(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration,
        apiKey: String
    ) throws -> URLRequest {
        let effectiveModelID = request.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? configuration.modelID
            : request.modelID
        let endpointURL = Self.resolveEndpointURL(baseURL: configuration.baseURL, modelID: effectiveModelID)
        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = configuration.requestTimeoutSeconds
        for (header, value) in configuration.additionalHeaders.sorted(by: { $0.key < $1.key }) {
            urlRequest.setValue(value, forHTTPHeaderField: header)
        }
        // Apply protocol and SecretVault credential headers LAST so additionalHeaders can never hijack auth.
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        urlRequest.httpBody = try buildRequestBodyData(request: request, configuration: configuration)
        return urlRequest
    }

    public static func makeStreamDecoder(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration
    ) -> any LLMProtocolStreamDecoder {
        GeminiStreamDecoder()
    }

    // MARK: - Helpers

    private static func mapThinkingLevel(_ effort: LLMReasoningEffort) -> String {
        switch effort {
        case .minimal: return "MINIMAL"
        case .low: return "LOW"
        case .medium: return "MEDIUM"
        case .high: return "HIGH"
        case .xhigh, .max: return "XHIGH"
        }
    }

    private static func encodeUserPart(_ part: LLMContentPart) -> JSONValue? {
        switch part {
        case .text(let s):
            guard !s.isEmpty else { return nil }
            return .object(["text": .string(s)])
        case .image, .document:
            return encodeMediaPart(part)
        }
    }

    private static func encodeMediaPart(_ part: LLMContentPart) -> JSONValue? {
        switch part {
        case .text:
            return nil
        case .image(let img):
            return .object([
                "inlineData": .object([
                    "mimeType": .string(img.mimeType),
                    "data": .string(img.dataBase64),
                ]),
            ])
        case .document(let doc):
            return .object([
                "inlineData": .object([
                    "mimeType": .string(doc.mimeType),
                    "data": .string(doc.dataBase64),
                ]),
            ])
        }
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

// MARK: - Gemini SSE Stream Decoder

private struct GeminiStreamDecoder: LLMProtocolStreamDecoder {
    private var activeThoughtIndex: Int?
    private var activeThoughtText: String = ""
    private var activeThoughtSignature: String?
    private var nextReasoningIndex: Int = 0
    private var nextToolIndex: Int = 0
    private var sawAnyFunctionCall: Bool = false
    private var sawTerminalFinishReason: Bool = false

    mutating func process(_ frame: SSEEvent) throws -> [LLMStreamEvent] {
        let raw = frame.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw != "[DONE]" else { return [] }

        guard let data = raw.data(using: .utf8) else {
            throw FatalTurnError(
                category: .protocolMismatch,
                code: "sse_invalid_utf8",
                message: "Non-UTF8 Gemini SSE frame."
            )
        }

        let chunk: GeminiStreamResponse
        do {
            chunk = try JSONDecoder().decode(GeminiStreamResponse.self, from: data)
        } catch {
            throw FatalTurnError(
                category: .protocolMismatch,
                code: "sse_json_decode_failed",
                message: "Failed to decode Gemini SSE chunk: \(error.localizedDescription)"
            )
        }

        if let errorObj = chunk.error {
            throw LLMErrorClassifier.classifyStreamError(
                protocolKind: .geminiGenerateContent,
                type: errorObj.status,
                code: errorObj.status ?? errorObj.code.map(String.init),
                message: errorObj.message
            )
        }

        var events: [LLMStreamEvent] = []

        if let candidate = chunk.candidates?.first {
            if let parts = candidate.content?.parts {
                for part in parts {
                    if part.thought == true {
                        let rIdx: Int
                        if let existing = activeThoughtIndex {
                            rIdx = existing
                        } else {
                            rIdx = nextReasoningIndex
                            nextReasoningIndex += 1
                            activeThoughtIndex = rIdx
                            activeThoughtText = ""
                            activeThoughtSignature = nil
                        }
                        if let text = part.text, !text.isEmpty {
                            activeThoughtText.append(text)
                            events.append(.reasoningDelta(index: rIdx, origin: .geminiGenerateContent, text: text))
                        }
                        if let sig = part.thoughtSignature, !sig.isEmpty {
                            activeThoughtSignature = sig
                            events.append(
                                .reasoningBlockCompleted(
                                    index: rIdx,
                                    block: LLMReasoningBlock(
                                        origin: .geminiGenerateContent,
                                        kind: .thought,
                                        text: activeThoughtText,
                                        opaqueToken: sig
                                    )
                                )
                            )
                        }
                    } else if let fc = part.functionCall {
                        flushActiveThought(into: &events)
                        sawAnyFunctionCall = true
                        let toolIndex = nextToolIndex
                        nextToolIndex += 1
                        let hasWireID = (fc.id?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        let effectiveCallID = hasWireID
                            ? fc.id!.trimmingCharacters(in: .whitespacesAndNewlines)
                            : "gemini_fc_\(toolIndex)_\(fc.name)"
                        let argsJSON: String
                        if let args = fc.args, let canonical = try? args.canonicalJSONString() {
                            argsJSON = canonical
                        } else {
                            argsJSON = "{}"
                        }
                        events.append(
                            .toolCallDelta(
                                LLMToolCallDelta(
                                    index: toolIndex,
                                    callID: effectiveCallID,
                                    toolName: fc.name,
                                    argumentsDelta: argsJSON,
                                    wireMetadata: LLMToolCallWireMetadata(
                                        origin: .geminiGenerateContent,
                                        thoughtSignature: part.thoughtSignature,
                                        hasWireCallID: hasWireID
                                    )
                                )
                            )
                        )
                    } else {
                        flushActiveThought(into: &events)
                        if let text = part.text, !text.isEmpty {
                            events.append(.textDelta(text))
                        }
                        if let sig = part.thoughtSignature, !sig.isEmpty {
                            let rIdx = nextReasoningIndex
                            nextReasoningIndex += 1
                            events.append(
                                .reasoningBlockCompleted(
                                    index: rIdx,
                                    block: LLMReasoningBlock(
                                        origin: .geminiGenerateContent,
                                        kind: .redacted,
                                        text: "",
                                        opaqueToken: sig
                                    )
                                )
                            )
                        }
                    }
                }
            }

            if let finish = candidate.finishReason, !finish.isEmpty {
                flushActiveThought(into: &events)
                sawTerminalFinishReason = true
                events.append(.finishReason(Self.mapFinishReason(finish, sawAnyFunctionCall: sawAnyFunctionCall)))
            }
        } else if let blockReason = chunk.promptFeedback?.blockReason, !blockReason.isEmpty {
            flushActiveThought(into: &events)
            sawTerminalFinishReason = true
            events.append(.finishReason(.error))
        }

        if let usage = chunk.usageMetadata {
            let inputTokens = usage.promptTokenCount ?? 0
            let outputTokens = (usage.candidatesTokenCount ?? 0) + (usage.thoughtsTokenCount ?? 0)
            let cachedTokens = usage.cachedContentTokenCount ?? 0
            events.append(
                .usage(
                    TokenUsage(
                        inputTokens: inputTokens,
                        outputTokens: outputTokens,
                        cachedInputTokens: cachedTokens
                    )
                )
            )
        }

        return events
    }

    mutating func finish() throws -> [LLMStreamEvent] {
        var events: [LLMStreamEvent] = []
        flushActiveThought(into: &events)
        guard sawTerminalFinishReason else {
            throw TransientInfraError(
                category: .streamInterrupted,
                code: "sse_stream_truncated",
                message: "Gemini SSE stream closed before receiving a terminal finishReason."
            )
        }
        return events
    }

    private mutating func flushActiveThought(into events: inout [LLMStreamEvent]) {
        guard let rIdx = activeThoughtIndex else { return }
        if !activeThoughtText.isEmpty || activeThoughtSignature != nil {
            events.append(
                .reasoningBlockCompleted(
                    index: rIdx,
                    block: LLMReasoningBlock(
                        origin: .geminiGenerateContent,
                        kind: .thought,
                        text: activeThoughtText,
                        opaqueToken: activeThoughtSignature
                    )
                )
            )
        }
        activeThoughtIndex = nil
        activeThoughtText = ""
        activeThoughtSignature = nil
    }

    private static func mapFinishReason(_ raw: String, sawAnyFunctionCall: Bool) -> AssistantFinishReason {
        switch raw.uppercased() {
        case "STOP":
            return sawAnyFunctionCall ? .toolCalls : .stop
        case "MAX_TOKENS":
            return .maxTokens
        case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII",
             "MALFORMED_FUNCTION_CALL", "UNEXPECTED_TOOL_CALL", "IMAGE_SAFETY":
            return .error
        default:
            return sawAnyFunctionCall ? .toolCalls : .stop
        }
    }
}

// MARK: - Gemini Wire Decoding Models

private struct GeminiStreamResponse: Decodable {
    let candidates: [GeminiCandidate]?
    let usageMetadata: GeminiUsageMetadata?
    let promptFeedback: GeminiPromptFeedback?
    let error: GeminiErrorDetail?
}

private struct GeminiErrorDetail: Decodable {
    let code: Int?
    let message: String?
    let status: String?
}

private struct GeminiPromptFeedback: Decodable {
    let blockReason: String?
}

private struct GeminiCandidate: Decodable {
    let content: GeminiContent?
    let finishReason: String?
}

private struct GeminiContent: Decodable {
    let role: String?
    let parts: [GeminiPart]?
}

private struct GeminiPart: Decodable {
    let text: String?
    let thought: Bool?
    let thoughtSignature: String?
    let functionCall: GeminiFunctionCall?

    enum CodingKeys: String, CodingKey {
        case text
        case thought
        case thoughtSignature
        case thoughtSignatureSnake = "thought_signature"
        case functionCall
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decodeIfPresent(String.self, forKey: .text)
        self.thought = try container.decodeIfPresent(Bool.self, forKey: .thought)
        self.thoughtSignature = try container.decodeIfPresent(String.self, forKey: .thoughtSignature)
            ?? container.decodeIfPresent(String.self, forKey: .thoughtSignatureSnake)
        self.functionCall = try container.decodeIfPresent(GeminiFunctionCall.self, forKey: .functionCall)
    }
}

private struct GeminiFunctionCall: Decodable {
    let id: String?
    let name: String
    let args: JSONValue?
}

private struct GeminiUsageMetadata: Decodable {
    let promptTokenCount: Int?
    let candidatesTokenCount: Int?
    let thoughtsTokenCount: Int?
    let cachedContentTokenCount: Int?
}
