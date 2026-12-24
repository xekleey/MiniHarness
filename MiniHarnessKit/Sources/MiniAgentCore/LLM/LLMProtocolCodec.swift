import Foundation

// MARK: - Protocol Stream Decoder & Codec SPI

/// Per-request stateful SSE decoder owned by a single `LLMProtocolCodec` streaming attempt.
public protocol LLMProtocolStreamDecoder: Sendable {
    /// Decodes a single parsed SSE frame into zero or more canonical `LLMStreamEvent` values.
    mutating func process(_ frame: SSEEvent) throws -> [LLMStreamEvent]

    /// Called once after EOF and any trailing SSE frames have been processed.
    /// Emits any final buffered events and validates that the stream reached a valid terminal state,
    /// throwing `TransientInfraError(.streamInterrupted)` on premature truncation.
    mutating func finish() throws -> [LLMStreamEvent]
}

/// Pure wire-protocol codec encapsulating request encoding, endpoint resolution, and SSE decoding
/// for a single official LLM REST API protocol.
public protocol LLMProtocolCodec: Sendable {
    static var protocolKind: LLMProtocolKind { get }

    static func resolveEndpointURL(baseURL: URL, modelID: String) -> URL

    static func buildRequestBodyData(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration
    ) throws -> Data

    static func buildURLRequest(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration,
        apiKey: String
    ) throws -> URLRequest

    static func makeStreamDecoder(
        request: LLMRequest,
        configuration: LLMEndpointConfiguration
    ) -> any LLMProtocolStreamDecoder
}

// MARK: - Unified Streaming Execution Engine

/// Single shared HTTP/SSE streaming execution engine used by all built-in official protocol providers.
///
/// Guarantees:
/// - Resolves API keys exclusively from `SecretVault` and registers them in `Redactor`.
/// - Collects and scrubs non-2xx HTTP response bodies before delegating to `LLMErrorClassifier`.
/// - Streams chunks incrementally through WHATWG `SSEParser` with strict cancellation propagation.
/// - Delegates EOF terminal verification to `Codec`'s stream decoder so truncated streams always fail explicitly.
public enum LLMStreamingExecutor {
    public static func stream<Codec: LLMProtocolCodec>(
        codec _: Codec.Type,
        request: LLMRequest,
        configuration: LLMEndpointConfiguration,
        secretVault: any SecretVault,
        transport: any LLMHTTPTransport,
        redactor: Redactor?,
        buildURLRequest overrideBuilder: (@Sendable (LLMRequest, LLMEndpointConfiguration, String) throws -> URLRequest)? = nil
    ) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let worker = Task {
                do {
                    try Task.checkCancellation()

                    let apiKey = try await LLMErrorClassifier.resolveAPIKey(
                        secretKey: configuration.apiKeySecretKey,
                        vault: secretVault,
                        redactor: redactor
                    )
                    let urlRequest: URLRequest
                    if let overrideBuilder {
                        urlRequest = try overrideBuilder(request, configuration, apiKey)
                    } else {
                        urlRequest = try Codec.buildURLRequest(
                            request: request,
                            configuration: configuration,
                            apiKey: apiKey
                        )
                    }

                    let httpResponse = try await transport.stream(for: urlRequest)
                    guard (200..<300).contains(httpResponse.statusCode) else {
                        let rawBody = await httpResponse.collectBodyText()
                        let scrubbedBody = redactor?.redact(rawBody) ?? rawBody
                        throw LLMErrorClassifier.classifyHTTPError(
                            protocolKind: Codec.protocolKind,
                            statusCode: httpResponse.statusCode,
                            body: scrubbedBody,
                            retryAfter: httpResponse.retryAfterDuration()
                        )
                    }

                    var parser = SSEParser()
                    var decoder = Codec.makeStreamDecoder(
                        request: request,
                        configuration: configuration
                    )

                    for try await chunk in httpResponse.bodyChunks {
                        try Task.checkCancellation()
                        let frames: [SSEEvent]
                        do {
                            frames = try parser.feed(chunk)
                        } catch {
                            throw FatalTurnError(
                                category: .protocolMismatch,
                                code: "sse_parse_error",
                                message: error.localizedDescription
                            )
                        }
                        for frame in frames {
                            let events = try decoder.process(frame)
                            for event in events {
                                continuation.yield(event)
                            }
                        }
                    }

                    let trailingFrames: [SSEEvent]
                    do {
                        trailingFrames = try parser.finish()
                    } catch {
                        throw FatalTurnError(
                            category: .protocolMismatch,
                            code: "sse_parse_error",
                            message: error.localizedDescription
                        )
                    }
                    for frame in trailingFrames {
                        let events = try decoder.process(frame)
                        for event in events {
                            continuation.yield(event)
                        }
                    }

                    let terminalEvents = try decoder.finish()
                    for event in terminalEvents {
                        continuation.yield(event)
                    }

                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                worker.cancel()
            }
        }
    }
}

// MARK: - Single Source of Truth Provider Factory

/// Single canonical factory instantiating built-in official protocol providers and resolving endpoints.
public enum LLMProviderFactory {
    public static func makeProvider(
        configuration: LLMEndpointConfiguration,
        secretVault: any SecretVault,
        transport: any LLMHTTPTransport = URLSessionHTTPTransport(),
        redactor: Redactor? = nil
    ) -> any LLMProvider {
        switch configuration.protocolKind {
        case .openAIChatCompletions:
            return OpenAICompatibleProvider(
                configuration: configuration,
                secretVault: secretVault,
                transport: transport,
                redactor: redactor
            )
        case .openAIResponses:
            return OpenAIResponsesProvider(
                configuration: configuration,
                secretVault: secretVault,
                transport: transport,
                redactor: redactor
            )
        case .anthropicMessages:
            return AnthropicProvider(
                configuration: configuration,
                secretVault: secretVault,
                transport: transport,
                redactor: redactor
            )
        case .geminiGenerateContent:
            return GeminiProvider(
                configuration: configuration,
                secretVault: secretVault,
                transport: transport,
                redactor: redactor
            )
        }
    }

    public static func resolveEndpointURL(
        protocolKind: LLMProtocolKind,
        baseURL: URL,
        modelID: String = "{model}"
    ) -> URL {
        switch protocolKind {
        case .openAIChatCompletions:
            return OpenAICompatibleProvider.resolveEndpointURL(baseURL: baseURL)
        case .openAIResponses:
            return OpenAIResponsesProvider.resolveEndpointURL(baseURL: baseURL)
        case .anthropicMessages:
            return AnthropicProvider.resolveEndpointURL(baseURL: baseURL)
        case .geminiGenerateContent:
            return GeminiProvider.resolveEndpointURL(baseURL: baseURL, modelID: modelID)
        }
    }
}
