import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import os
import Testing

@Suite("LLMProvider SPI, SSEParser, OpenAI & Anthropic Streaming")
struct LLMProviderTests {
    private func sampleTools() -> [ToolDefinition] {
        [
            ToolDefinition(
                name: "zeta_tool",
                description: "Second alphabetically",
                parametersSchema: JSONValue.objectSchema(
                    properties: ["b": .object(["type": .string("string")])],
                    required: ["b"]
                ),
                concurrencyTrait: .readOnly,
                defaultRiskLevel: .low
            ),
            ToolDefinition(
                name: "alpha_tool",
                description: "First alphabetically",
                parametersSchema: JSONValue.objectSchema(
                    properties: ["a": .object(["type": .string("string")])],
                    required: ["a"]
                ),
                concurrencyTrait: .readOnly,
                defaultRiskLevel: .low
            ),
        ]
    }

    private func sampleRequest() -> LLMRequest {
        LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "test-model",
            systemBlocks: [
                LLMSystemBlock(text: "You are MiniHarness.", cacheControl: .ephemeral),
            ],
            tools: sampleTools(),
            toolCacheControl: .ephemeral,
            messages: [
                .user("Inspect workspace"),
                .assistant(
                    text: "Checking files",
                    toolCalls: [
                        ToolCallRecord(callID: "call_1", toolName: "alpha_tool", argumentsJSON: #"{"a":"1"}"#),
                    ]
                ),
                .toolResults([
                    ToolResultRecord(callID: "call_1", toolName: "alpha_tool", output: "ok", isError: false),
                ]),
                .user("Now summarize", cacheControl: .ephemeral),
            ],
            staticPrefixFingerprint: "fp-static",
            maxOutputTokens: 1024,
            temperature: 0.2
        )
    }

    // MARK: - SSEParser Tests

    @Test("SSEParser handles split multi-byte UTF-8, split CRLF, BOM, comments, and multi-line data")
    func sseParserChunkBoundaries() throws {
        var parser = SSEParser()
        let rawText = "\u{FEFF}:keep-alive\r\nevent: delta\r\ndata: 你好\r\ndata: 🚀世界\r\n\r\ndata: second\n\n"
        let fullData = Data(rawText.utf8)

        // Feed strictly 1 byte at a time to stress-test UTF-8 & CRLF split boundaries.
        var parsed: [SSEEvent] = []
        for idx in 0..<fullData.count {
            let singleByte = fullData.subdata(in: idx..<(idx + 1))
            parsed.append(contentsOf: try parser.feed(singleByte))
        }
        parsed.append(contentsOf: try parser.finish())

        #expect(parsed.count == 2)
        #expect(parsed[0].event == "delta")
        #expect(parsed[0].data == "你好\n🚀世界")
        #expect(parsed[1].event == nil)
        #expect(parsed[1].data == "second")
    }

    @Test("SSEParser enforces bounded line limit")
    func sseParserBoundedLimits() throws {
        var parser = SSEParser(maxLineBytes: 1_024, maxEventBytes: 4_096)
        let oversized = Data(("data: " + String(repeating: "a", count: 1_500) + "\n\n").utf8)
        #expect(throws: SSEParserError.self) {
            _ = try parser.feed(oversized)
        }
    }

    // MARK: - OpenAICompatibleProvider Tests

    @Test("OpenAICompatibleProvider streams reasoning, text, fragmented tool calls, and cached usage")
    func openAIFragmentedToolCallAndReasoningStreaming() async throws {
        let vault = InMemorySecretVault()
        try await vault.setSecret("sk-test-openai-secret-99999", forKey: "openai_api_key")
        let redactor = try Redactor()

        let ssePayload = """
        data: {"choices":[{"delta":{"reasoning_content":"Think "}}]}

        data: {"choices":[{"delta":{"reasoning_content":"step 1."}}]}

        data: {"choices":[{"delta":{"content":"Running "}}]}

        data: {"choices":[{"delta":{"content":"tool."}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_abc","type":"function","function":{"name":"fs_read","arguments":"{\\"pa"}}]}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"th\\":\\"README.md\\"}"}}]}}]}

        data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}

        data: {"choices":[],"usage":{"prompt_tokens":1200,"completion_tokens":85,"prompt_tokens_details":{"cached_tokens":960}}}

        data: [DONE]

        """

        // Slice SSE payload into awkward 17-byte chunks across JSON and line boundaries.
        let rawBytes = Data(ssePayload.utf8)
        var chunks: [Data] = []
        var offset = 0
        while offset < rawBytes.count {
            let end = min(rawBytes.count, offset + 17)
            chunks.append(rawBytes.subdata(in: offset..<end))
            offset = end
        }

        let immutableChunks = chunks
        let transport = MockHTTPTransport(handlers: [
            { _, _ in MockHTTPTransport.makeChunkedResponse(chunks: immutableChunks) },
        ])
        let config = LLMEndpointConfiguration(
            providerID: "openai-test",
            protocolKind: .openAIChatCompletions,
            baseURL: URL(string: "https://api.example.com")!,
            modelID: "gpt-test",
            apiKeySecretKey: "openai_api_key"
        )
        let provider = OpenAICompatibleProvider(
            configuration: config,
            secretVault: vault,
            transport: transport,
            redactor: redactor
        )

        var accumulator = LLMStreamAccumulator()
        for try await event in provider.stream(sampleRequest()) {
            accumulator.apply(event)
        }
        let response = try accumulator.finalize(modelID: "gpt-test")

        #expect(response.reasoning == "Think step 1.")
        #expect(response.text == "Running tool.")
        #expect(response.finishReason == .toolCalls)
        #expect(response.toolCalls.count == 1)
        #expect(response.toolCalls[0].callID == "call_abc")
        #expect(response.toolCalls[0].toolName == "fs_read")
        #expect(response.toolCalls[0].argumentsJSON == #"{"path":"README.md"}"#)
        #expect(response.usage == TokenUsage(inputTokens: 1200, outputTokens: 85, cachedInputTokens: 960))

        // Verify Authorization header, endpoint resolution, deterministic tool sorting, and redactor registration.
        let sentRequest = try #require(transport.recordedRequests.first)
        #expect(sentRequest.url?.absoluteString == "https://api.example.com/v1/chat/completions")
        #expect(sentRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-openai-secret-99999")
        #expect(redactor.redact("leaked sk-test-openai-secret-99999") == "leaked [REDACTED]")

        let bodyJSON = try #require(sentRequest.httpBody.flatMap { String(data: $0, encoding: .utf8) })
        let alphaPos = try #require(bodyJSON.range(of: "\"alpha_tool\"")?.lowerBound)
        let zetaPos = try #require(bodyJSON.range(of: "\"zeta_tool\"")?.lowerBound)
        #expect(alphaPos < zetaPos)
    }

    @Test("OpenAICompatibleProvider retries HTTP 429 and mid-stream SSE truncation with streamReset")
    func openAIRetryOn429AndMidStreamTruncation() async throws {
        let vault = InMemorySecretVault()
        try await vault.setSecret("sk-test-retry-secret-12345", forKey: "openai_api_key")

        let transport = MockHTTPTransport(handlers: [
            // Attempt 1: HTTP 429 with Retry-After header.
            { _, _ in
                MockHTTPTransport.makeChunkedResponse(
                    statusCode: 429,
                    headers: ["Retry-After": "1"],
                    chunks: [Data(#"{"error":{"message":"rate limit exceeded"}}"#.utf8)]
                )
            },
            // Attempt 2: Mid-stream drop after partial text (no finish_reason, no [DONE]).
            { _, _ in
                MockHTTPTransport.makeChunkedResponse(
                    statusCode: 200,
                    chunks: [Data("data: {\"choices\":[{\"delta\":{\"content\":\"PARTIAL_CORRUPT_\"}}]}\n\n".utf8)]
                )
            },
            // Attempt 3: Clean complete stream.
            { _, _ in
                let ok = """
                data: {"choices":[{"delta":{"content":"Clean final answer"}}]}

                data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

                data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":20,"prompt_tokens_details":{"cached_tokens":50}}}

                data: [DONE]

                """
                return MockHTTPTransport.makeChunkedResponse(statusCode: 200, chunks: [Data(ok.utf8)])
            },
        ])

        let config = LLMEndpointConfiguration(
            providerID: "openai-retry",
            protocolKind: .openAIChatCompletions,
            baseURL: URL(string: "https://api.example.com/v1")!,
            modelID: "gpt-test",
            apiKeySecretKey: "openai_api_key"
        )
        let baseProvider = OpenAICompatibleProvider(
            configuration: config,
            secretVault: vault,
            transport: transport
        )

        let recordedDelays = OSAllocatedUnfairLock(initialState: [Duration]())
        let retrying = LLMRetryingProvider(
            wrapping: baseProvider,
            policy: LLMRetryPolicy(maxAttempts: 4, baseDelayMilliseconds: 200, maxDelayMilliseconds: 2_000, jitterFraction: 0.2),
            sleep: { duration in
                recordedDelays.withLock { $0.append(duration) }
            },
            randomUnit: { 0.5 }
        )

        var accumulator = LLMStreamAccumulator()
        for try await event in retrying.stream(sampleRequest()) {
            accumulator.apply(event)
        }
        let response = try accumulator.finalize(modelID: "gpt-test")

        #expect(transport.recordedRequests.count == 3)
        #expect(accumulator.resetCount == 1)
        // Partial text from dropped attempt 2 MUST be discarded cleanly via `.streamReset`.
        #expect(response.text == "Clean final answer")
        #expect(response.finishReason == .stop)
        #expect(recordedDelays.withLock { $0.count } == 2)
    }

    @Test("OpenAICompatibleProvider fails fast on HTTP 401 and missing API key without retrying")
    func openAIFatalAuthDoesNotRetry() async throws {
        let emptyVault = InMemorySecretVault()
        let transport = MockHTTPTransport(handlers: [
            { _, _ in
                MockHTTPTransport.makeChunkedResponse(
                    statusCode: 401,
                    chunks: [Data(#"{"error":{"message":"invalid api key"}}"#.utf8)]
                )
            },
        ])
        let config = LLMEndpointConfiguration(
            providerID: "openai-auth",
            protocolKind: .openAIChatCompletions,
            baseURL: URL(string: "https://api.example.com")!,
            modelID: "gpt-test",
            apiKeySecretKey: "missing_key"
        )

        // Missing key -> FatalTurnError before transport is even called.
        let providerMissing = OpenAICompatibleProvider(
            configuration: config,
            secretVault: emptyVault,
            transport: transport
        )
        let retryingMissing = LLMRetryingProvider(
            wrapping: providerMissing,
            policy: LLMRetryPolicy(maxAttempts: 3, baseDelayMilliseconds: 10, maxDelayMilliseconds: 100),
            sleep: { _ in }
        )
        do {
            for try await _ in retryingMissing.stream(sampleRequest()) {}
            Issue.record("Expected FatalTurnError for missing API key")
        } catch let fatal as FatalTurnError {
            #expect(fatal.code == "missing_api_key")
        }
        #expect(transport.recordedRequests.isEmpty)

        // Present key but HTTP 401 -> FatalTurnError, strictly 1 attempt (zero retries).
        try await emptyVault.setSecret("sk-invalid-key-value", forKey: "missing_key")
        do {
            for try await _ in retryingMissing.stream(sampleRequest()) {}
            Issue.record("Expected FatalTurnError for HTTP 401")
        } catch let fatal as FatalTurnError {
            #expect(fatal.code == "invalid_credentials")
        }
        #expect(transport.recordedRequests.count == 1)
    }

    // MARK: - AnthropicProvider Tests

    @Test("AnthropicProvider emits native Prompt Cache breakpoints and parses thinking + tool_use SSE")
    func anthropicPromptCacheAndStreaming() async throws {
        let vault = InMemorySecretVault()
        try await vault.setSecret("sk-ant-test-secret-88888", forKey: "anthropic_api_key")

        let ssePayload = """
        event: message_start
        data: {"type":"message_start","message":{"usage":{"input_tokens":200,"cache_creation_input_tokens":50,"cache_read_input_tokens":750,"output_tokens":1}}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Analyzing..."}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: content_block_start
        data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Let me check."}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":1}

        event: content_block_start
        data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_01","name":"alpha_tool","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\\"a\\":"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\\"hello\\"}"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":2}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":64}}

        event: message_stop
        data: {"type":"message_stop"}

        """

        let transport = MockHTTPTransport(handlers: [
            { _, _ in MockHTTPTransport.makeChunkedResponse(chunks: [Data(ssePayload.utf8)]) },
        ])
        let config = LLMEndpointConfiguration(
            providerID: "anthropic-test",
            protocolKind: .anthropicMessages,
            baseURL: URL(string: "https://api.anthropic.com")!,
            modelID: "claude-sonnet-test",
            apiKeySecretKey: "anthropic_api_key",
            enablePromptCaching: true
        )
        let provider = AnthropicProvider(
            configuration: config,
            secretVault: vault,
            transport: transport
        )

        var accumulator = LLMStreamAccumulator()
        for try await event in provider.stream(sampleRequest()) {
            accumulator.apply(event)
        }
        let response = try accumulator.finalize(modelID: "claude-sonnet-test")

        #expect(response.reasoning == "Analyzing...")
        #expect(response.text == "Let me check.")
        #expect(response.finishReason == .toolCalls)
        #expect(response.toolCalls.count == 1)
        #expect(response.toolCalls[0].callID == "toolu_01")
        #expect(response.toolCalls[0].toolName == "alpha_tool")
        #expect(response.toolCalls[0].argumentsJSON == #"{"a":"hello"}"#)
        // Total input tokens = 200 + 50 + 750 = 1000; cachedInputTokens = 750.
        #expect(response.usage == TokenUsage(inputTokens: 1000, outputTokens: 64, cachedInputTokens: 750))

        // Verify native cache_control breakpoints in wire JSON and strict user/assistant merging.
        let sentRequest = try #require(transport.recordedRequests.first)
        #expect(sentRequest.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(sentRequest.value(forHTTPHeaderField: "x-api-key") == "sk-ant-test-secret-88888")

        let bodyData = try #require(sentRequest.httpBody)
        let bodyObj = try JSONDecoder().decode(JSONValue.self, from: bodyData)
        guard case .object(let root) = bodyObj else {
            Issue.record("Expected JSON object payload")
            return
        }

        // System block has cache_control: ephemeral.
        if case .array(let sysArr) = root["system"],
           case .object(let sysBlock) = sysArr.first {
            #expect(sysBlock["cache_control"] == .object(["type": .string("ephemeral")]))
        } else {
            Issue.record("Missing system cache_control breakpoint")
        }

        // Tools sorted alphabetically and ONLY last tool carries cache_control: ephemeral.
        if case .array(let toolsArr) = root["tools"], toolsArr.count == 2,
           case .object(let firstTool) = toolsArr[0],
           case .object(let lastTool) = toolsArr[1] {
            #expect(firstTool["name"] == .string("alpha_tool"))
            #expect(firstTool["cache_control"] == nil)
            #expect(lastTool["name"] == .string("zeta_tool"))
            #expect(lastTool["cache_control"] == .object(["type": .string("ephemeral")]))
        } else {
            Issue.record("Expected 2 sorted tools with tail cache_control")
        }

        // Consecutive .tool + .user messages merged into a single alternating user turn.
        if case .array(let msgArr) = root["messages"] {
            #expect(msgArr.count == 3) // user -> assistant -> merged user (tool_result + text)
        } else {
            Issue.record("Missing messages array")
        }
    }

    @Test("Audit regressions: Retry-After NaN/inf safety, credential header protection, pinned Anthropic cache_control, and missing finish_reason retry")
    func auditRegressions() async throws {
        // 1. Non-finite Retry-After values must never trap Int64 conversion.
        let infResp = LLMHTTPStreamResponse(
            statusCode: 429,
            headers: ["Retry-After": "inf"],
            bodyChunks: AsyncThrowingStream { $0.finish() }
        )
        #expect(infResp.retryAfterDuration() == nil)
        let nanResp = LLMHTTPStreamResponse(
            statusCode: 429,
            headers: ["Retry-After": "NaN"],
            bodyChunks: AsyncThrowingStream { $0.finish() }
        )
        #expect(nanResp.retryAfterDuration() == nil)

        // 2. additionalHeaders cannot hijack Authorization / x-api-key.
        let openAIConfig = LLMEndpointConfiguration(
            providerID: "oai-hdr",
            protocolKind: .openAIChatCompletions,
            baseURL: URL(string: "https://api.example.com")!,
            modelID: "gpt-test",
            apiKeySecretKey: "k",
            additionalHeaders: ["Authorization": "Bearer HIJACKED", "X-Custom": "ok"]
        )
        let openAIReq = try OpenAICompatibleProvider.buildURLRequest(
            request: sampleRequest(),
            configuration: openAIConfig,
            apiKey: "REAL_KEY"
        )
        #expect(openAIReq.value(forHTTPHeaderField: "Authorization") == "Bearer REAL_KEY")
        #expect(openAIReq.value(forHTTPHeaderField: "X-Custom") == "ok")

        let antConfig = LLMEndpointConfiguration(
            providerID: "ant-hdr",
            protocolKind: .anthropicMessages,
            baseURL: URL(string: "https://api.anthropic.com")!,
            modelID: "claude-test",
            apiKeySecretKey: "k",
            enablePromptCaching: true,
            additionalHeaders: ["x-api-key": "HIJACKED", "X-Trace": "123"]
        )
        let antReq = try AnthropicProvider.buildURLRequest(
            request: LLMRequest(
                sessionID: SessionID(),
                epochIndex: 1,
                modelID: "claude-test",
                systemBlocks: [LLMSystemBlock(text: "System", cacheControl: .ephemeral)],
                tools: [],
                messages: [
                    // Pinned immutable Epoch Handoff followed by volatile user tail.
                    .user("IMMUTABLE_EPOCH_HANDOFF", cacheControl: .ephemeral),
                    .user("VOLATILE_TAIL", cacheControl: nil),
                ],
                staticPrefixFingerprint: "fp"
            ),
            configuration: antConfig,
            apiKey: "REAL_ANT_KEY"
        )
        #expect(antReq.value(forHTTPHeaderField: "x-api-key") == "REAL_ANT_KEY")
        #expect(antReq.value(forHTTPHeaderField: "X-Trace") == "123")

        // 3. Anthropic cache_control MUST remain pinned on IMMUTABLE_EPOCH_HANDOFF, NOT slide onto VOLATILE_TAIL!
        let antBody = try JSONDecoder().decode(JSONValue.self, from: try #require(antReq.httpBody))
        if case .object(let root) = antBody,
           case .array(let msgs) = root["messages"],
           msgs.count == 1,
           case .object(let mergedUser) = msgs[0],
           case .array(let contentBlocks) = mergedUser["content"],
           contentBlocks.count == 2,
           case .object(let handoffBlock) = contentBlocks[0],
           case .object(let volatileBlock) = contentBlocks[1] {
            #expect(handoffBlock["text"] == .string("IMMUTABLE_EPOCH_HANDOFF"))
            #expect(handoffBlock["cache_control"] == .object(["type": .string("ephemeral")]))
            #expect(volatileBlock["text"] == .string("VOLATILE_TAIL"))
            #expect(volatileBlock["cache_control"] == nil)
        } else {
            Issue.record("Expected merged user message with cache_control pinned strictly on handoff block")
        }

        // 4. OpenAI stream sending [DONE] without finish_reason triggers retry with streamReset.
        let vault = InMemorySecretVault()
        try await vault.setSecret("sk-valid-key-123456", forKey: "k")
        let transport = MockHTTPTransport(handlers: [
            { _, _ in
                MockHTTPTransport.makeChunkedResponse(
                    chunks: [Data("data: {\"choices\":[{\"delta\":{\"content\":\"TRUNCATED\"}}]}\n\ndata: [DONE]\n\n".utf8)]
                )
            },
            { _, _ in
                MockHTTPTransport.makeChunkedResponse(
                    chunks: [Data("data: {\"choices\":[{\"delta\":{\"content\":\"COMPLETE\"}}]}\n\ndata: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8)]
                )
            },
        ])
        let base = OpenAICompatibleProvider(configuration: openAIConfig, secretVault: vault, transport: transport)
        let retrying = LLMRetryingProvider(
            wrapping: base,
            policy: LLMRetryPolicy(maxAttempts: 2, baseDelayMilliseconds: 0, maxDelayMilliseconds: 0),
            sleep: { _ in }
        )
        var acc = LLMStreamAccumulator()
        for try await event in retrying.stream(sampleRequest()) {
            acc.apply(event)
        }
        let finalResp = try acc.finalize(modelID: "gpt-test")
        #expect(transport.recordedRequests.count == 2)
        #expect(acc.resetCount == 1)
        #expect(finalResp.text == "COMPLETE")
    }

    @Test("OpenAI reasoning model parameter compatibility and Anthropic thinking signature_delta parsing")
    func reasoningModelAndSignatureDeltaRegressions() async throws {
        // 1. OpenAI reasoning model (o3 / gpt-5) uses max_completion_tokens, omits temperature, honors reasoning_effort & stream_options toggle.
        let reasoningConfig = LLMEndpointConfiguration(
            providerID: "oai-reasoning",
            protocolKind: .openAIChatCompletions,
            baseURL: URL(string: "https://api.openai.com")!,
            modelID: "o3-mini",
            apiKeySecretKey: "k",
            temperature: 0.7,
            reasoning: .effort(.medium),
            supportsStreamUsageOptions: false
        )
        let reasoningReq = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "o3-mini",
            systemBlocks: [LLMSystemBlock(text: "System")],
            tools: [],
            messages: [.user("Solve 2+2")],
            staticPrefixFingerprint: "fp",
            maxOutputTokens: 2048,
            temperature: 0.7,
            reasoning: .effort(.medium)
        )
        let bodyData = try OpenAICompatibleProvider.buildRequestBodyData(request: reasoningReq, configuration: reasoningConfig)
        let bodyJSON = try JSONDecoder().decode(JSONValue.self, from: bodyData)
        guard case .object(let root) = bodyJSON else {
            Issue.record("Expected JSON object")
            return
        }
        #expect(root["max_completion_tokens"] == .integer(2048))
        #expect(root["max_tokens"] == nil)
        #expect(root["temperature"] == nil)
        #expect(root["stream_options"] == nil)
        #expect(root["reasoning_effort"] == .string("medium"))

        // 1b. Requests with `.disabled` reasoning (e.g. compaction/probes) must NEVER inherit configuration defaults.
        let compactionReq = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "o3-mini",
            systemBlocks: [LLMSystemBlock(text: "Summarize")],
            tools: [],
            messages: [.user("Compact")],
            staticPrefixFingerprint: "compaction-1",
            maxOutputTokens: 512,
            temperature: nil,
            reasoning: .disabled
        )
        let compactionData = try OpenAICompatibleProvider.buildRequestBodyData(request: compactionReq, configuration: reasoningConfig)
        let compactionJSON = try JSONDecoder().decode(JSONValue.self, from: compactionData)
        if case .object(let compRoot) = compactionJSON {
            #expect(compRoot["reasoning_effort"] == nil)
            #expect(compRoot["temperature"] == nil)
        } else {
            Issue.record("Expected compaction JSON object")
        }

        let anthropicWithDefaultEffort = LLMEndpointConfiguration(
            providerID: "ant-effort",
            protocolKind: .anthropicMessages,
            baseURL: URL(string: "https://relay.example.com/anthropic/v1")!,
            modelID: "claude-sonnet-4-6",
            apiKeySecretKey: "k",
            reasoning: .effort(.high)
        )
        let antCompactionData = try AnthropicProvider.buildRequestBodyData(request: compactionReq, configuration: anthropicWithDefaultEffort)
        let antCompactionJSON = try JSONDecoder().decode(JSONValue.self, from: antCompactionData)
        if case .object(let antRoot) = antCompactionJSON {
            #expect(antRoot["thinking"] == nil)
            #expect(antRoot["output_config"] == nil)
        } else {
            Issue.record("Expected Anthropic JSON object")
        }

        // 1c. Relay and custom path endpoint URL resolution.
        #expect(
            OpenAICompatibleProvider.resolveEndpointURL(baseURL: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")!).absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
        )
        #expect(
            OpenAICompatibleProvider.resolveEndpointURL(baseURL: URL(string: "https://ark.cn-beijing.volces.com/api/v3")!).absoluteString
                == "https://ark.cn-beijing.volces.com/api/v3/chat/completions"
        )
        #expect(
            AnthropicProvider.resolveEndpointURL(baseURL: URL(string: "https://relay.example.com/claude")!).absoluteString
                == "https://relay.example.com/claude/messages"
        )

        // 2. Anthropic SSE signature_delta is parsed, accumulated into LLMResponse, and replayed cleanly.
        let vault = InMemorySecretVault()
        try await vault.setSecret("sk-ant-valid-key-1234", forKey: "k")
        let ssePayload = """
            event: message_start
            data: {"type":"message_start","message":{"usage":{"input_tokens":100}}}

            event: content_block_start
            data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Step 1"}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_part1_"}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"part2"}}

            event: content_block_start
            data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Answer is 4"}}

            event: message_delta
            data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":20}}

            event: message_stop
            data: {"type":"message_stop"}

            """
        let transport = MockHTTPTransport(handlers: [
            { _, _ in MockHTTPTransport.makeChunkedResponse(chunks: [Data(ssePayload.utf8)]) },
        ])
        let antConfig = LLMEndpointConfiguration(
            providerID: "ant-sig",
            protocolKind: .anthropicMessages,
            baseURL: URL(string: "https://api.anthropic.com")!,
            modelID: "claude-sonnet-4-20250514",
            apiKeySecretKey: "k"
        )
        let provider = AnthropicProvider(configuration: antConfig, secretVault: vault, transport: transport)
        var acc = LLMStreamAccumulator()
        for try await event in provider.stream(sampleRequest()) {
            acc.apply(event)
        }
        let resp = try acc.finalize(modelID: antConfig.modelID)
        #expect(resp.reasoning == "Step 1")
        #expect(resp.reasoningBlocks.count == 1)
        #expect(resp.reasoningBlocks[0].origin == .anthropicMessages)
        #expect(resp.reasoningBlocks[0].opaqueToken == "sig_part1_part2")
        #expect(resp.text == "Answer is 4")
    }

    @Test("OpenAIResponsesProvider builds canonical /v1/responses requests and streams text, reasoning, tool calls, and cached usage")
    func openAIResponsesStreamingAndSerialization() async throws {
        let vault = InMemorySecretVault()
        try await vault.setSecret("sk-resp-secret-9999", forKey: "resp.key")

        let config = LLMEndpointConfiguration(
            providerID: "openai-responses",
            protocolKind: .openAIResponses,
            baseURL: URL(string: "https://api.openai.com")!,
            modelID: "gpt-5",
            apiKeySecretKey: "resp.key",
            reasoning: .effort(.high)
        )

        #expect(
            OpenAIResponsesProvider.resolveEndpointURL(baseURL: URL(string: "https://api.openai.com")!).absoluteString
                == "https://api.openai.com/v1/responses"
        )
        #expect(
            OpenAIResponsesProvider.resolveEndpointURL(baseURL: URL(string: "https://proxy.example.com/v1")!).absoluteString
                == "https://proxy.example.com/v1/responses"
        )

        let req = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "gpt-5",
            systemBlocks: [LLMSystemBlock(text: "System rules")],
            tools: [
                ToolDefinition(
                    name: "read_file",
                    description: "Read a file",
                    parametersSchema: .object(["type": .string("object")]),
                    concurrencyTrait: .readOnly,
                    defaultRiskLevel: .low
                ),
            ],
            messages: [.user("Inspect main.swift")],
            staticPrefixFingerprint: "fp-resp",
            maxOutputTokens: 4_096,
            temperature: 0.7,
            reasoning: .effort(.xhigh)
        )

        let bodyData = try OpenAIResponsesProvider.buildRequestBodyData(request: req, configuration: config)
        let bodyJSON = try JSONDecoder().decode(JSONValue.self, from: bodyData)
        guard case .object(let root) = bodyJSON else {
            Issue.record("Expected JSON object")
            return
        }
        #expect(root["instructions"] == .string("System rules"))
        #expect(root["max_output_tokens"] == .integer(4_096))
        #expect(root["store"] == .bool(false))
        #expect(root["prompt_cache_key"] == .string("mh-\(req.sessionID.rawValue.uuidString.lowercased())"))
        #expect(root["include"] == .array([.string("reasoning.encrypted_content")]))
        #expect(root["temperature"] == nil)
        #expect(root["reasoning"] == .object(["effort": .string("xhigh"), "summary": .string("auto")]))

        // Compaction / probe request with `.disabled` reasoning must NOT inherit configuration.reasoning.
        let compactReq = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "gpt-5",
            systemBlocks: [LLMSystemBlock(text: "Summarize")],
            tools: [],
            messages: [.user("Compact")],
            staticPrefixFingerprint: "comp",
            maxOutputTokens: 512,
            reasoning: .disabled
        )
        let compactBody = try JSONDecoder().decode(
            JSONValue.self,
            from: try OpenAIResponsesProvider.buildRequestBodyData(request: compactReq, configuration: config)
        )
        if case .object(let cRoot) = compactBody {
            #expect(cRoot["reasoning"] == nil)
            #expect(cRoot["include"] == nil)
        } else {
            Issue.record("Expected compact JSON object")
        }

        let ssePayload = """
            event: response.reasoning_summary_text.delta
            data: {"type":"response.reasoning_summary_text.delta","delta":"Checking file."}

            event: response.output_text.delta
            data: {"type":"response.output_text.delta","delta":"Reading "}

            event: response.output_text.delta
            data: {"type":"response.output_text.delta","delta":"main.swift."}

            event: response.output_item.added
            data: {"type":"response.output_item.added","output_index":1,"item":{"id":"fc_1","type":"function_call","call_id":"call_abc","name":"read_file","arguments":""}}

            event: response.function_call_arguments.delta
            data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":1,"delta":"{\\"path\\":\\"main.swift\\"}"}

            event: response.completed
            data: {"type":"response.completed","response":{"usage":{"input_tokens":500,"output_tokens":40,"input_tokens_details":{"cached_tokens":350}}}}

            """

        let transport = MockHTTPTransport(handlers: [
            { _, req in
                #expect(req.url?.absoluteString == "https://api.openai.com/v1/responses")
                return MockHTTPTransport.makeChunkedResponse(chunks: [Data(ssePayload.utf8)])
            },
        ])

        let provider = OpenAIResponsesProvider(configuration: config, secretVault: vault, transport: transport)
        var acc = LLMStreamAccumulator()
        for try await event in provider.stream(req) {
            acc.apply(event)
        }
        let resp = try acc.finalize(modelID: "gpt-5")
        #expect(resp.reasoning == "Checking file.")
        #expect(resp.text == "Reading main.swift.")
        #expect(resp.toolCalls.count == 1)
        #expect(resp.toolCalls[0].callID == "call_abc")
        #expect(resp.toolCalls[0].toolName == "read_file")
        #expect(resp.toolCalls[0].argumentsJSON == #"{"path":"main.swift"}"#)
        #expect(resp.usage == TokenUsage(inputTokens: 500, outputTokens: 40, cachedInputTokens: 350))
        #expect(resp.finishReason == .toolCalls)
    }

    // MARK: - Unified Error Classification, Mid-Stream Retry Guard & Accumulator Tests

    @Test("LLMErrorClassifier classifies HTTP matrix, false-positive context 400, HTML gateway bodies, and URLError transport")
    func errorClassifierMatrix() {
        // 401 & 403 -> fail-fast authentication
        for code in [401, 403] {
            let err = LLMErrorClassifier.classifyHTTPError(
                protocolKind: .openAIChatCompletions,
                statusCode: code,
                body: #"{"error":{"type":"authentication_error","message":"Invalid API key"}}"#,
                retryAfter: nil
            )
            let fatal = err as? FatalTurnError
            #expect(fatal?.category == .authentication)
            #expect(fatal?.httpStatusCode == code)
        }

        // 402 -> fail-fast quotaExhausted
        do {
            let err = LLMErrorClassifier.classifyHTTPError(
                protocolKind: .openAIChatCompletions,
                statusCode: 402,
                body: #"{"error":{"message":"Insufficient credits"}}"#,
                retryAfter: nil
            )
            let fatal = err as? FatalTurnError
            #expect(fatal?.category == .quotaExhausted)
            #expect(fatal?.httpStatusCode == 402)
        }

        // 429 with insufficient_quota -> fail-fast quotaExhausted (NOT retried)
        do {
            let err = LLMErrorClassifier.classifyHTTPError(
                protocolKind: .openAIChatCompletions,
                statusCode: 429,
                body: #"{"error":{"code":"insufficient_quota","type":"insufficient_quota","message":"You exceeded your current quota"}}"#,
                retryAfter: .seconds(5)
            )
            let fatal = err as? FatalTurnError
            #expect(fatal?.category == .quotaExhausted)
            #expect(fatal?.httpStatusCode == 429)
        }

        // 429 standard rate limit -> retryable TransientInfraError with retryAfter
        do {
            let err = LLMErrorClassifier.classifyHTTPError(
                protocolKind: .anthropicMessages,
                statusCode: 429,
                body: #"{"error":{"type":"rate_limit_error","message":"Rate limit exceeded"}}"#,
                retryAfter: .seconds(3)
            )
            let transient = err as? TransientInfraError
            #expect(transient?.category == .rateLimited)
            #expect(transient?.httpStatusCode == 429)
            #expect(transient?.suggestedDelay == .seconds(3))
        }

        // 404 -> modelNotFound
        do {
            let err = LLMErrorClassifier.classifyHTTPError(
                protocolKind: .openAIChatCompletions,
                statusCode: 404,
                body: #"{"error":{"code":"model_not_found","message":"The model foo does not exist"}}"#,
                retryAfter: nil
            )
            #expect((err as? FatalTurnError)?.category == .modelNotFound)
        }

        // 400 containing generic word "context" must NOT misclassify as contextOverflow
        do {
            let err = LLMErrorClassifier.classifyHTTPError(
                protocolKind: .openAIChatCompletions,
                statusCode: 400,
                body: #"{"error":{"type":"invalid_request_error","message":"Missing context field in tool schema"}}"#,
                retryAfter: nil
            )
            #expect((err as? FatalTurnError)?.category == .invalidRequest)
        }

        // 400 with real overflow phrase & 413 -> contextOverflow
        do {
            let err400 = LLMErrorClassifier.classifyHTTPError(
                protocolKind: .openAIChatCompletions,
                statusCode: 400,
                body: #"{"error":{"message":"This model's maximum context length is 128000 tokens."}}"#,
                retryAfter: nil
            )
            #expect((err400 as? FatalTurnError)?.category == .contextOverflow)

            let err413 = LLMErrorClassifier.classifyHTTPError(
                protocolKind: .anthropicMessages,
                statusCode: 413,
                body: #"{"error":{"message":"Request too large"}}"#,
                retryAfter: nil
            )
            #expect((err413 as? FatalTurnError)?.category == .contextOverflow)
        }

        // 408 / 504 -> retryable timeout
        for code in [408, 504] {
            let err = LLMErrorClassifier.classifyHTTPError(
                protocolKind: .openAIChatCompletions,
                statusCode: code,
                body: "Gateway timeout",
                retryAfter: nil
            )
            #expect((err as? TransientInfraError)?.category == .timeout)
            #expect((err as? TransientInfraError)?.httpStatusCode == code)
        }

        // 500 / 503 / 529 -> retryable upstreamServer; HTML gateway body stripped cleanly
        for code in [500, 503, 529] {
            let err = LLMErrorClassifier.classifyHTTPError(
                protocolKind: .anthropicMessages,
                statusCode: code,
                body: "<html><head><title>502 Bad Gateway</title></head><body><h1>502 Bad Gateway</h1><p>cloudflare</p></body></html>",
                retryAfter: nil
            )
            let transient = err as? TransientInfraError
            #expect(transient?.category == .upstreamServer)
            #expect(transient?.httpStatusCode == code)
            #expect(transient?.message.contains("<html") == false)
            #expect(transient?.message.contains("502 Bad Gateway") == true)
        }

        // Transport errors: offline / DNS / TLS fail-fast; timeout / connectionLost retryable
        #expect((LLMErrorClassifier.classifyTransportError(URLError(.notConnectedToInternet)) as? FatalTurnError)?.category == .networkOffline)
        #expect((LLMErrorClassifier.classifyTransportError(URLError(.cannotFindHost)) as? FatalTurnError)?.category == .dnsOrTLS)
        #expect((LLMErrorClassifier.classifyTransportError(URLError(.serverCertificateUntrusted)) as? FatalTurnError)?.category == .dnsOrTLS)
        #expect((LLMErrorClassifier.classifyTransportError(URLError(.timedOut)) as? TransientInfraError)?.category == .timeout)
        #expect((LLMErrorClassifier.classifyTransportError(URLError(.networkConnectionLost)) as? TransientInfraError)?.category == .connectionLost)
        #expect(LLMErrorClassifier.classifyTransportError(URLError(.cancelled)) is CancellationError)
    }

    @Test("OpenAICompatibleProvider classifies malformed SSE JSON as fail-fast protocolMismatch")
    func malformedSSEJSONIsFailFastProtocolMismatch() async throws {
        let vault = InMemorySecretVault()
        try await vault.setSecret("sk-test-key", forKey: "openai_api_key")

        let transport = MockHTTPTransport(handlers: [
            { _, _ in
                MockHTTPTransport.makeChunkedResponse(
                    chunks: [Data("data: {not-valid-json\n\n".utf8)]
                )
            },
        ])
        let config = LLMEndpointConfiguration(
            providerID: "openai-test",
            protocolKind: .openAIChatCompletions,
            baseURL: URL(string: "https://api.example.com")!,
            modelID: "gpt-test",
            apiKeySecretKey: "openai_api_key"
        )
        let retrying = LLMRetryingProvider(
            wrapping: OpenAICompatibleProvider(configuration: config, secretVault: vault, transport: transport),
            policy: LLMRetryPolicy(maxAttempts: 3, baseDelayMilliseconds: 1, maxDelayMilliseconds: 5, jitterFraction: 0)
        )

        var caughtError: Error?
        do {
            for try await _ in retrying.stream(sampleRequest()) {}
        } catch {
            caughtError = error
        }

        let fatal = try #require(caughtError as? FatalTurnError)
        #expect(fatal.category == .protocolMismatch)
        #expect(transport.recordedRequests.count == 1) // Never retried!
    }

    @Test("LLMRetryingProvider emits .retrying, resets short partial streams (< 256 chars), and preserves long streams (>= 256 chars)")
    func retryingProviderMidStreamGuardAndStatusEvents() async throws {
        let policy = LLMRetryPolicy(
            maxAttempts: 3,
            baseDelayMilliseconds: 1,
            maxDelayMilliseconds: 5,
            jitterFraction: 0,
            maxMidStreamRetryCharacters: 256
        )

        // 1. Short partial (< 256 chars) followed by transient disconnect -> emits .retrying + .streamReset and recovers.
        do {
            let mock = MockLLMProvider()
            mock.enqueueStreaming { _, _, yield in
                yield(.textDelta("Short flicker"))
                throw TransientInfraError(category: .connectionLost, code: "conn_lost", message: "Dropped early")
            }
            mock.enqueueText("Clean final answer")

            let provider = LLMRetryingProvider(wrapping: mock, policy: policy)
            var sawRetrying: RetryStatus?
            var sawReset = false
            var accumulator = LLMStreamAccumulator()

            for try await event in provider.stream(sampleRequest()) {
                if case .retrying(let status) = event {
                    sawRetrying = status
                }
                if case .streamReset = event {
                    sawReset = true
                }
                accumulator.apply(event)
            }

            let response = try accumulator.finalize(modelID: "mock")
            #expect(sawRetrying?.attempt == 2)
            #expect(sawRetrying?.maxAttempts == 3)
            #expect(sawRetrying?.category == .connectionLost)
            #expect(sawReset == true)
            #expect(response.text == "Clean final answer")
            #expect(mock.callCount == 2)
        }

        // 2. Substantial partial (>= 256 chars) followed by transient disconnect -> throws .streamInterrupted without wiping.
        do {
            let mock = MockLLMProvider()
            let longChunk = String(repeating: "A", count: 300)
            mock.enqueueStreaming { _, _, yield in
                yield(.textDelta(longChunk))
                throw TransientInfraError(category: .connectionLost, code: "conn_lost", message: "Dropped mid-stream")
            }
            mock.enqueueText("Should never be invoked")

            let provider = LLMRetryingProvider(wrapping: mock, policy: policy)
            var sawRetrying = false
            var accumulator = LLMStreamAccumulator()
            var caughtError: Error?

            do {
                for try await event in provider.stream(sampleRequest()) {
                    if case .retrying = event { sawRetrying = true }
                    accumulator.apply(event)
                }
            } catch {
                caughtError = error
            }

            let interrupted = try #require(caughtError as? TransientInfraError)
            #expect(interrupted.category == .streamInterrupted)
            #expect(sawRetrying == false)
            #expect(mock.callCount == 1) // Never wiped and retried!
            #expect(accumulator.visibleOutputCharacterCount == 300)
        }

        // 3. Cancellation during retry backoff exits promptly.
        do {
            let mock = MockLLMProvider()
            mock.enqueueError(TransientInfraError(category: .rateLimited, code: "rate_limited", message: "429", suggestedDelay: .seconds(15)))
            let provider = LLMRetryingProvider(
                wrapping: mock,
                policy: LLMRetryPolicy(maxAttempts: 3, baseDelayMilliseconds: 10_000, maxDelayMilliseconds: 15_000, jitterFraction: 0)
            )

            let sawRetrying = OSAllocatedUnfairLock(initialState: false)
            let streamTask = Task {
                for try await event in provider.stream(sampleRequest()) {
                    if case .retrying = event {
                        sawRetrying.withLock { $0 = true }
                    }
                }
                try Task.checkCancellation()
            }
            while !sawRetrying.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(5))
            }

            let start = ContinuousClock.now
            streamTask.cancel()
            let result = await streamTask.result
            let elapsed = ContinuousClock.now - start

            if case .failure(let err) = result {
                #expect(err is CancellationError)
            } else {
                Issue.record("Expected CancellationError when cancelled during retry backoff")
            }
            #expect(elapsed < .seconds(1))
        }
    }

    @Test("LLMStreamAccumulator omits truncated invalid-JSON tool call when finishReason is maxTokens")
    func accumulatorHandlesMaxTokensTruncatedToolCall() throws {
        var accumulator = LLMStreamAccumulator()
        accumulator.apply(.textDelta("Let me write this file."))
        accumulator.apply(.toolCallDelta(LLMToolCallDelta(index: 0, callID: "call_trunc", toolName: "write_file", argumentsDelta: #"{"path":"/a.txt","content":"unterminated"#)))
        accumulator.apply(.finishReason(.maxTokens))

        let response = try accumulator.finalize(modelID: "test-model")
        #expect(response.finishReason == .maxTokens)
        #expect(response.text == "Let me write this file.")
        #expect(response.toolCalls.isEmpty)
    }

    // MARK: - Gemini Native Protocol Tests

    @Test("GeminiProvider resolves native REST endpoints, uses x-goog-api-key header, and encodes thinkingConfig, parametersJsonSchema, multimodal functionResponse, and thoughtSignature")
    func geminiNativeRequestEncodingAndEndpointResolution() throws {
        // 1. Endpoint URL resolution across bare host, versioned proxy, models/ prefix, and pre-resolved URLs.
        #expect(
            GeminiProvider.resolveEndpointURL(
                baseURL: URL(string: "https://generativelanguage.googleapis.com")!,
                modelID: "gemini-2.5-pro"
            ).absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse"
        )
        #expect(
            GeminiProvider.resolveEndpointURL(
                baseURL: URL(string: "https://proxy.example.com/v1")!,
                modelID: "models/gemini-3-pro"
            ).absoluteString == "https://proxy.example.com/v1/models/gemini-3-pro:streamGenerateContent?alt=sse"
        )
        #expect(
            GeminiProvider.resolveEndpointURL(
                baseURL: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent")!,
                modelID: "ignored"
            ).absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse"
        )

        // 2. Native capabilities include vision, native PDF, and tool-result images.
        let geminiConfig = LLMEndpointConfiguration(
            providerID: "gemini-native",
            protocolKind: .geminiGenerateContent,
            baseURL: URL(string: "https://generativelanguage.googleapis.com")!,
            modelID: "gemini-3-pro",
            apiKeySecretKey: "gemini.key"
        )
        #expect(geminiConfig.effectiveCapabilities.supportsVision == true)
        #expect(geminiConfig.effectiveCapabilities.supportsNativePDF == true)
        #expect(geminiConfig.effectiveCapabilities.supportsToolResultImages == true)

        // 3. Build request with effort thinkingLevel, thoughtSignature on functionCall, and multimodal functionResponse.
        let pdfDoc = LLMDocumentContent(filename: "spec.pdf", mimeType: "application/pdf", dataBase64: "JVBERi0xLjQK")
        let toolImg = LLMImageContent(mimeType: "image/png", dataBase64: "iVBORw0KGgo=")
        let toolCall = ToolCallRecord(
            callID: "call_gem_1",
            toolName: "alpha_tool",
            argumentsJSON: #"{"a":"hello"}"#,
            wireMetadata: LLMToolCallWireMetadata(
                origin: .geminiGenerateContent,
                thoughtSignature: "sig_gem_fc_001",
                hasWireCallID: true
            )
        )
        let toolResultBlock = LLMToolResultBlock(
            callID: "call_gem_1",
            toolName: "alpha_tool",
            isError: false,
            parts: [.text("Captured screenshot"), .image(toolImg)]
        )

        let req = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "gemini-3-pro",
            systemBlocks: [LLMSystemBlock(text: "You are a precise assistant.")],
            tools: sampleTools(),
            messages: [
                .user(parts: [.text("Inspect PDF"), .document(pdfDoc)]),
                .assistant(
                    text: "",
                    reasoningBlocks: [
                        LLMReasoningBlock(
                            origin: .geminiGenerateContent,
                            kind: .thought,
                            text: "Plan tool call",
                            opaqueToken: "sig_gem_thought_000"
                        )
                    ],
                    toolCalls: [toolCall]
                ),
                .toolResultBlocks([toolResultBlock]),
            ],
            staticPrefixFingerprint: "fp-gem",
            maxOutputTokens: 8_192,
            temperature: 0.3,
            reasoning: .effort(.high)
        )

        let urlRequest = try GeminiProvider.buildURLRequest(
            request: req,
            configuration: geminiConfig,
            apiKey: "AIzaSyTestSecretKey12345"
        )
        // API key MUST be in `x-goog-api-key` header and NEVER in URL query string.
        #expect(urlRequest.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaSyTestSecretKey12345")
        #expect(!(urlRequest.url?.absoluteString.contains("AIzaSyTestSecretKey12345") ?? true))

        let rootVal = try JSONDecoder().decode(JSONValue.self, from: try #require(urlRequest.httpBody))
        guard case .object(let root) = rootVal else {
            Issue.record("Expected JSON object")
            return
        }

        // System instruction
        #expect(root["systemInstruction"] == .object(["parts": .array([.object(["text": .string("You are a precise assistant.")])])]))

        // generationConfig + thinkingLevel
        if case .object(let genCfg)? = root["generationConfig"] {
            #expect(genCfg["maxOutputTokens"] == .integer(8_192))
            #expect(genCfg["thinkingConfig"] == .object([
                "includeThoughts": .bool(true),
                "thinkingLevel": .string("HIGH"),
            ]))
        } else {
            Issue.record("Expected generationConfig")
        }

        // tools -> functionDeclarations with standard parametersJsonSchema sorted deterministically
        if case .array(let toolsArr)? = root["tools"],
           case .object(let toolWrapper)? = toolsArr.first,
           case .array(let decls)? = toolWrapper["functionDeclarations"],
           case .object(let firstDecl)? = decls.first {
            #expect(decls.count == 2)
            #expect(firstDecl["name"] == .string("alpha_tool"))
            #expect(firstDecl["parametersJsonSchema"] != nil)
            #expect(firstDecl["parameters"] == nil)
        } else {
            Issue.record("Expected Gemini functionDeclarations")
        }

        // contents -> user(PDF inlineData), model(thought + functionCall w/ thoughtSignature + id), user(functionResponse w/ id + multimodal parts)
        if case .array(let contents)? = root["contents"] {
            #expect(contents.count == 3)
            if case .object(let modelTurn) = contents[1],
               case .array(let parts)? = modelTurn["parts"] {
                #expect(modelTurn["role"] == .string("model"))
                #expect(parts.count == 2)
                if case .object(let thoughtPart) = parts[0] {
                    #expect(thoughtPart["thought"] == .bool(true))
                    #expect(thoughtPart["thoughtSignature"] == .string("sig_gem_thought_000"))
                }
                if case .object(let fcPart) = parts[1],
                   case .object(let fcObj)? = fcPart["functionCall"] {
                    #expect(fcPart["thoughtSignature"] == .string("sig_gem_fc_001"))
                    #expect(fcObj["id"] == .string("call_gem_1"))
                    #expect(fcObj["name"] == .string("alpha_tool"))
                } else {
                    Issue.record("Expected functionCall part with thoughtSignature")
                }
            }
            if case .object(let toolTurn) = contents[2],
               case .array(let parts)? = toolTurn["parts"],
               case .object(let frPart)? = parts.first,
               case .object(let frObj)? = frPart["functionResponse"] {
                #expect(toolTurn["role"] == .string("user"))
                #expect(frObj["id"] == .string("call_gem_1"))
                #expect(frObj["name"] == .string("alpha_tool"))
                if case .array(let mediaParts)? = frObj["parts"] {
                    #expect(mediaParts.count == 1)
                } else {
                    Issue.record("Expected multimodal inlineData parts inside functionResponse")
                }
            } else {
                Issue.record("Expected user functionResponse turn")
            }
        } else {
            Issue.record("Expected contents array")
        }

        // 4. High / XHigh effort emits official Gemini thinkingLevel (`XHIGH`).
        let xhighReq = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "gemini-4-neon",
            systemBlocks: [],
            tools: [],
            messages: [.user("Hello")],
            staticPrefixFingerprint: "fp-gem-xhigh",
            maxOutputTokens: 4_096,
            reasoning: .effort(.xhigh)
        )
        let xhighJSON = try JSONDecoder().decode(
            JSONValue.self,
            from: try GeminiProvider.buildRequestBodyData(request: xhighReq, configuration: geminiConfig)
        )
        if case .object(let xRoot) = xhighJSON,
           case .object(let xGen)? = xRoot["generationConfig"] {
            #expect(xGen["thinkingConfig"] == .object([
                "includeThoughts": .bool(true),
                "thinkingLevel": .string("XHIGH"),
            ]))
        } else {
            Issue.record("Expected Gemini thinkingLevel XHIGH payload")
        }
    }

    @Test("GeminiProvider streams thoughts, functionCall thoughtSignature, cached/thoughts usageMetadata, and classifies array-wrapped errors")
    func geminiNativeStreamingAndErrorClassification() async throws {
        let vault = InMemorySecretVault()
        try await vault.setSecret("AIzaSyStreamSecret9999", forKey: "gem.key")

        let ssePayload = """
        data: {"candidates":[{"content":{"role":"model","parts":[{"thought":true,"text":"Analyzing query..."}]}}]}

        data: {"candidates":[{"content":{"role":"model","parts":[{"thought":true,"text":" calling tool.","thoughtSignature":"sig_thought_1"}]}}]}

        data: {"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"id":"gem_id_7","name":"fs_read","args":{"path":"README.md"}},"thoughtSignature":"sig_fc_7"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":1500,"candidatesTokenCount":40,"thoughtsTokenCount":120,"cachedContentTokenCount":1000}}

        """

        let transport = MockHTTPTransport(handlers: [
            { _, _ in MockHTTPTransport.makeChunkedResponse(chunks: [Data(ssePayload.utf8)]) },
            { _, _ in
                MockHTTPTransport.makeChunkedResponse(
                    statusCode: 429,
                    chunks: [Data(#"[{"error":{"code":429,"message":"Rate limit hit","status":"RESOURCE_EXHAUSTED"}}]"#.utf8)]
                )
            },
        ])

        let config = LLMEndpointConfiguration(
            providerID: "gemini-stream",
            protocolKind: .geminiGenerateContent,
            baseURL: URL(string: "https://generativelanguage.googleapis.com")!,
            modelID: "gemini-3-pro",
            apiKeySecretKey: "gem.key"
        )
        let provider = LLMProviderFactory.makeProvider(
            configuration: config,
            secretVault: vault,
            transport: transport
        )

        var acc = LLMStreamAccumulator()
        for try await event in provider.stream(sampleRequest()) {
            acc.apply(event)
        }
        let response = try acc.finalize(modelID: "gemini-3-pro")
        #expect(response.finishReason == .toolCalls)
        #expect(response.reasoning == "Analyzing query... calling tool.")
        #expect(response.reasoningBlocks.count == 1)
        #expect(response.reasoningBlocks[0].origin == .geminiGenerateContent)
        #expect(response.reasoningBlocks[0].opaqueToken == "sig_thought_1")
        #expect(response.toolCalls.count == 1)
        #expect(response.toolCalls[0].callID == "gem_id_7")
        #expect(response.toolCalls[0].toolName == "fs_read")
        #expect(response.toolCalls[0].argumentsJSON == #"{"path":"README.md"}"#)
        #expect(response.toolCalls[0].wireMetadata?.origin == .geminiGenerateContent)
        #expect(response.toolCalls[0].wireMetadata?.thoughtSignature == "sig_fc_7")
        #expect(response.toolCalls[0].wireMetadata?.hasWireCallID == true)
        #expect(response.usage == TokenUsage(inputTokens: 1_500, outputTokens: 160, cachedInputTokens: 1_000))

        // Second call verifies array-wrapped Gemini 429 RESOURCE_EXHAUSTED maps cleanly to TransientInfraError(.rateLimited).
        do {
            for try await _ in provider.stream(sampleRequest()) {}
            Issue.record("Expected rateLimited TransientInfraError")
        } catch let transient as TransientInfraError {
            #expect(transient.category == .rateLimited)
            #expect(transient.message == "Rate limit hit")
        }
    }

    // MARK: - Anthropic Adaptive Thinking, Redacted Thinking, Multi-Block Isolation & 4-Breakpoint Cap

    @Test("AnthropicProvider supports adaptive thinking, isolates multiple thinking signatures, preserves redacted_thinking, and caps cache_control at 4 breakpoints")
    func anthropicAdaptiveThinkingRedactedAndBreakpointCap() async throws {
        let vault = InMemorySecretVault()
        try await vault.setSecret("sk-ant-adaptive-1234", forKey: "ant.key")

        let ssePayload = """
        event: message_start
        data: {"type":"message_start","message":{"usage":{"input_tokens":200}}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Block A"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_A"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: content_block_start
        data: {"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"enc_redacted_blob"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":1}

        event: content_block_start
        data: {"type":"content_block_start","index":2,"content_block":{"type":"thinking","thinking":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":2,"delta":{"type":"thinking_delta","thinking":"Block B"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":2,"delta":{"type":"signature_delta","signature":"sig_B"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":2}

        event: content_block_start
        data: {"type":"content_block_start","index":3,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":3,"delta":{"type":"text_delta","text":"Done."}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":3}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":50}}

        event: message_stop
        data: {"type":"message_stop"}

        """

        let transport = MockHTTPTransport(handlers: [
            { _, _ in MockHTTPTransport.makeChunkedResponse(chunks: [Data(ssePayload.utf8)]) },
        ])
        let antConfig = LLMEndpointConfiguration(
            providerID: "ant-adaptive",
            protocolKind: .anthropicMessages,
            baseURL: URL(string: "https://api.anthropic.com")!,
            modelID: "claude-sonnet-4-6",
            apiKeySecretKey: "ant.key"
        )
        let provider = AnthropicProvider(configuration: antConfig, secretVault: vault, transport: transport)
        var acc = LLMStreamAccumulator()
        for try await event in provider.stream(sampleRequest()) {
            acc.apply(event)
        }
        let response = try acc.finalize(modelID: "claude-sonnet-4-6")

        // Isolated multi-block thinking + redacted_thinking preservation (signatures MUST NOT concatenate).
        #expect(response.reasoningBlocks.count == 3)
        #expect(response.reasoningBlocks[0] == LLMReasoningBlock(origin: .anthropicMessages, kind: .thought, text: "Block A", opaqueToken: "sig_A"))
        #expect(response.reasoningBlocks[1] == LLMReasoningBlock(origin: .anthropicMessages, kind: .redacted, text: "", opaqueToken: "enc_redacted_blob"))
        #expect(response.reasoningBlocks[2] == LLMReasoningBlock(origin: .anthropicMessages, kind: .thought, text: "Block B", opaqueToken: "sig_B"))
        #expect(response.reasoning == "Block A\n\nBlock B")

        // Build next-turn Adaptive Thinking request with 6 candidate ephemeral breakpoints -> must cap at <= 4.
        let nextTurnReq = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "claude-sonnet-4-6",
            systemBlocks: [
                LLMSystemBlock(text: "Sys 1", cacheControl: .ephemeral),
                LLMSystemBlock(text: "Sys 2", cacheControl: .ephemeral),
            ],
            tools: sampleTools(),
            toolCacheControl: .ephemeral,
            messages: [
                .user("Turn 1", cacheControl: .ephemeral),
                .assistant(text: "Done.", reasoningBlocks: response.reasoningBlocks, cacheControl: .ephemeral),
                .user("Turn 2", cacheControl: .ephemeral),
                .assistant(text: "Reply 2", cacheControl: .ephemeral),
                .user("Turn 3"),
            ],
            staticPrefixFingerprint: "fp-adaptive",
            maxOutputTokens: 16_000,
            temperature: 0.7,
            reasoning: .effort(.high)
        )
        let bodyData = try AnthropicProvider.buildRequestBodyData(request: nextTurnReq, configuration: antConfig)
        let bodyText = String(decoding: bodyData, as: UTF8.self)
        let breakpointCount = bodyText.components(separatedBy: #""cache_control""#).count - 1
        #expect(breakpointCount == 4)

        let bodyJSON = try JSONDecoder().decode(JSONValue.self, from: bodyData)
        guard case .object(let root) = bodyJSON else {
            Issue.record("Expected JSON object")
            return
        }
        #expect(root["thinking"] == .object(["type": .string("adaptive")]))
        #expect(root["output_config"] == .object(["effort": .string("high")]))
        #expect(root["temperature"] == nil)

        // Verify replayed assistant turn preserves thinking A, redacted_thinking, and thinking B verbatim.
        if case .array(let msgs)? = root["messages"],
           case .object(let assistantTurn) = msgs[1],
           case .array(let blocks)? = assistantTurn["content"] {
            #expect(blocks.count == 4)
            #expect(blocks[0] == .object(["type": .string("thinking"), "thinking": .string("Block A"), "signature": .string("sig_A")]))
            #expect(blocks[1] == .object(["type": .string("redacted_thinking"), "data": .string("enc_redacted_blob")]))
            #expect(blocks[2] == .object(["type": .string("thinking"), "thinking": .string("Block B"), "signature": .string("sig_B")]))
        } else {
            Issue.record("Expected replayed Anthropic reasoning blocks")
        }
    }

    // MARK: - OpenAI Responses Encrypted Reasoning Round-Trip & *.done Fallback + Cross-Protocol Isolation

    @Test("OpenAIResponsesProvider round-trips encrypted reasoning items and handles function_call_arguments.done without duplication")
    func openAIResponsesEncryptedReasoningAndDoneFallback() async throws {
        let vault = InMemorySecretVault()
        try await vault.setSecret("sk-resp-roundtrip-999", forKey: "resp.rt")

        let ssePayload = """
        event: response.output_item.added
        data: {"type":"response.output_item.added","output_index":0,"item":{"id":"rs_001","type":"reasoning"}}

        event: response.reasoning_summary_text.delta
        data: {"type":"response.reasoning_summary_text.delta","item_id":"rs_001","output_index":0,"delta":"Inspecting repo"}

        event: response.output_item.done
        data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_001","type":"reasoning","encrypted_content":"enc_oai_blob_xyz","summary":[{"type":"summary_text","text":"Inspecting repo"}]}}

        event: response.output_item.added
        data: {"type":"response.output_item.added","output_index":1,"item":{"id":"fc_1","type":"function_call","call_id":"call_oai_1","name":"alpha_tool","arguments":""}}

        event: response.function_call_arguments.done
        data: {"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":1,"arguments":"{\\"a\\":\\"via_done\\"}"}

        event: response.completed
        data: {"type":"response.completed","response":{"usage":{"input_tokens":300,"output_tokens":45,"input_tokens_details":{"cached_tokens":100}}}}

        """

        let transport = MockHTTPTransport(handlers: [
            { _, _ in MockHTTPTransport.makeChunkedResponse(chunks: [Data(ssePayload.utf8)]) },
        ])
        let config = LLMEndpointConfiguration(
            providerID: "oai-resp",
            protocolKind: .openAIResponses,
            baseURL: URL(string: "https://api.openai.com")!,
            modelID: "gpt-5",
            apiKeySecretKey: "resp.rt"
        )
        let provider = OpenAIResponsesProvider(configuration: config, secretVault: vault, transport: transport)
        var acc = LLMStreamAccumulator()
        for try await event in provider.stream(sampleRequest()) {
            acc.apply(event)
        }
        let resp = try acc.finalize(modelID: "gpt-5")
        #expect(resp.reasoningBlocks.count == 1)
        #expect(resp.reasoningBlocks[0].origin == .openAIResponses)
        #expect(resp.reasoningBlocks[0].itemID == "rs_001")
        #expect(resp.reasoningBlocks[0].opaqueToken == "enc_oai_blob_xyz")
        #expect(resp.toolCalls.count == 1)
        #expect(resp.toolCalls[0].argumentsJSON == #"{"a":"via_done"}"#)

        // Replay in next turn must emit the `reasoning` item with `id` and `encrypted_content`.
        let nextReq = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "gpt-5",
            systemBlocks: [],
            tools: [],
            messages: [
                .user("Start"),
                .assistant(text: "", reasoningBlocks: resp.reasoningBlocks, toolCalls: resp.toolCalls),
                .toolResults([ToolResultRecord(callID: "call_oai_1", toolName: "alpha_tool", output: "ok", isError: false)]),
            ],
            staticPrefixFingerprint: "fp-next",
            maxOutputTokens: 2_048,
            reasoning: .effort(.high)
        )
        let encoded = try JSONDecoder().decode(
            JSONValue.self,
            from: try OpenAIResponsesProvider.buildRequestBodyData(request: nextReq, configuration: config)
        )
        if case .object(let root) = encoded, case .array(let input)? = root["input"] {
            #expect(input[1] == .object([
                "type": .string("reasoning"),
                "id": .string("rs_001"),
                "encrypted_content": .string("enc_oai_blob_xyz"),
                "summary": .array([.object(["type": .string("summary_text"), "text": .string("Inspecting repo")])]),
            ]))
        } else {
            Issue.record("Expected replayed OpenAI reasoning item in input array")
        }
    }

    @Test("Cross-protocol isolation prevents opaque reasoning tokens from leaking across providers and OpenAI Chat replays reasoning_content on tool turns")
    func crossProtocolReasoningIsolationAndLegacyDecode() throws {
        let mixedBlocks: [LLMReasoningBlock] = [
            LLMReasoningBlock(origin: .anthropicMessages, kind: .thought, text: "Claude thought", opaqueToken: "sig_claude_only"),
            LLMReasoningBlock(origin: .anthropicMessages, kind: .redacted, text: "", opaqueToken: "redacted_claude_only"),
            LLMReasoningBlock(origin: .openAIResponses, kind: .thought, text: "OpenAI thought", opaqueToken: "enc_openai_only", itemID: "rs_only"),
            LLMReasoningBlock(origin: .geminiGenerateContent, kind: .thought, text: "Gemini thought", opaqueToken: "sig_gemini_only"),
            LLMReasoningBlock(origin: .openAIChatCompletions, kind: .thought, text: "DeepSeek thought"),
        ]
        let mixedTool = ToolCallRecord(
            callID: "c1",
            toolName: "alpha_tool",
            argumentsJSON: #"{"a":"1"}"#,
            wireMetadata: LLMToolCallWireMetadata(
                origin: .geminiGenerateContent,
                thoughtSignature: "sig_gemini_fc_only",
                hasWireCallID: true
            )
        )
        let req = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "test-model",
            systemBlocks: [],
            tools: [],
            messages: [
                .user("Hi"),
                .assistant(text: "Working", reasoningBlocks: mixedBlocks, toolCalls: [mixedTool]),
                .toolResults([ToolResultRecord(callID: "c1", toolName: "alpha_tool", output: "ok", isError: false)]),
            ],
            staticPrefixFingerprint: "fp-iso"
        )

        // 1. Anthropic must ONLY see Claude opaque tokens.
        let antBody = String(
            decoding: try AnthropicProvider.buildRequestBodyData(
                request: req,
                configuration: LLMEndpointConfiguration(providerID: "a", protocolKind: .anthropicMessages, baseURL: URL(string: "https://api.anthropic.com")!, modelID: "claude", apiKeySecretKey: "k")
            ),
            as: UTF8.self
        )
        #expect(antBody.contains("sig_claude_only"))
        #expect(antBody.contains("redacted_claude_only"))
        #expect(!antBody.contains("enc_openai_only"))
        #expect(!antBody.contains("sig_gemini_only"))
        #expect(!antBody.contains("sig_gemini_fc_only"))

        // 2. OpenAI Responses must ONLY see OpenAI encrypted_content.
        let oaiRespBody = String(
            decoding: try OpenAIResponsesProvider.buildRequestBodyData(
                request: req,
                configuration: LLMEndpointConfiguration(providerID: "r", protocolKind: .openAIResponses, baseURL: URL(string: "https://api.openai.com")!, modelID: "gpt-5", apiKeySecretKey: "k")
            ),
            as: UTF8.self
        )
        #expect(oaiRespBody.contains("enc_openai_only"))
        #expect(!oaiRespBody.contains("sig_claude_only"))
        #expect(!oaiRespBody.contains("redacted_claude_only"))
        #expect(!oaiRespBody.contains("sig_gemini_only"))

        // 3. Gemini must ONLY see Gemini thoughtSignature tokens.
        let gemBody = String(
            decoding: try GeminiProvider.buildRequestBodyData(
                request: req,
                configuration: LLMEndpointConfiguration(providerID: "g", protocolKind: .geminiGenerateContent, baseURL: URL(string: "https://generativelanguage.googleapis.com")!, modelID: "gemini-3-pro", apiKeySecretKey: "k")
            ),
            as: UTF8.self
        )
        #expect(gemBody.contains("sig_gemini_only"))
        #expect(gemBody.contains("sig_gemini_fc_only"))
        #expect(!gemBody.contains("sig_claude_only"))
        #expect(!gemBody.contains("enc_openai_only"))

        // 4. OpenAI Chat Completions replays `reasoning_content` ONLY for `.openAIChatCompletions` origin on tool turns.
        let chatBody = String(
            decoding: try OpenAICompatibleProvider.buildRequestBodyData(
                request: req,
                configuration: LLMEndpointConfiguration(providerID: "c", protocolKind: .openAIChatCompletions, baseURL: URL(string: "https://api.deepseek.com")!, modelID: "deepseek-reasoner", apiKeySecretKey: "k")
            ),
            as: UTF8.self
        )
        #expect(chatBody.contains(#""reasoning_content":"DeepSeek thought""#))
        #expect(!chatBody.contains("sig_claude_only"))
        #expect(!chatBody.contains("enc_openai_only"))
        #expect(!chatBody.contains("sig_gemini_only"))

        // 5. Legacy AssistantTurnEvent JSON upgrades losslessly to `reasoningBlocks`.
        let legacyJSON = Data(#"{"text":"Hello","reasoning":"Old thought","reasoningSignature":"old_sig_1","toolCalls":[],"modelID":"claude-sonnet-4","finishReason":"stop"}"#.utf8)
        let upgraded = try JSONDecoder().decode(AssistantTurnEvent.self, from: legacyJSON)
        #expect(upgraded.reasoning == "Old thought")
        #expect(upgraded.reasoningBlocks.count == 1)
        #expect(upgraded.reasoningBlocks[0].origin == .anthropicMessages)
        #expect(upgraded.reasoningBlocks[0].opaqueToken == "old_sig_1")
        #expect(upgraded.reasoningDurationMilliseconds == nil)
    }

    @Test("LLMStreamAccumulator tracks reasoning duration, resets cleanly on streamReset, and AssistantTurnEvent round-trips duration")
    func accumulatorReasoningTimingAndPersistenceRoundTrip() async throws {
        var acc = LLMStreamAccumulator()
        #expect(acc.reasoningStartedAt == nil)
        #expect(acc.reasoningDurationMilliseconds == nil)

        acc.apply(.reasoningDelta(index: 0, origin: .openAIChatCompletions, text: "First thought"))
        let firstStart = try #require(acc.reasoningStartedAt)
        #expect(acc.reasoningEndedAt == nil)

        try await Task.sleep(for: .milliseconds(25))
        acc.apply(.textDelta("Answer"))
        let firstEnd = try #require(acc.reasoningEndedAt)
        #expect(firstEnd >= firstStart)
        let frozenMS = try #require(acc.reasoningDurationMilliseconds)
        #expect(frozenMS >= 15)

        // Subsequent delays must NOT alter frozen duration once prose/tool output began.
        try await Task.sleep(for: .milliseconds(20))
        acc.apply(.finishReason(.stop))
        let response = try acc.finalize(modelID: "deepseek-r1")
        #expect(response.reasoningDurationMilliseconds == frozenMS)

        // Reset clears timing state completely.
        acc.apply(.streamReset(attempt: 2, reason: "retry"))
        #expect(acc.reasoningStartedAt == nil)
        #expect(acc.reasoningEndedAt == nil)
        #expect(acc.reasoningDurationMilliseconds == nil)

        // Codable round-trip preserves reasoningDurationMilliseconds when present.
        let event = AssistantTurnEvent(
            text: "Done",
            reasoning: "Check headers",
            reasoningDurationMilliseconds: 3_420,
            toolCalls: [],
            usage: nil,
            modelID: "deepseek-r1",
            finishReason: .stop
        )
        let encoded = try JSONEncoder().encode(event)
        let decoded = try JSONDecoder().decode(AssistantTurnEvent.self, from: encoded)
        #expect(decoded.reasoningDurationMilliseconds == 3_420)
    }
}
