import Foundation
import MiniAgentCore
import os

// MARK: - Deterministic Scripted MockLLMProvider (Test-Only)

internal final class MockLLMProvider: LLMProvider, Sendable {
    typealias StepHandler = @Sendable (Int, LLMRequest) async throws -> [LLMStreamEvent]
    typealias StreamingStepHandler = @Sendable (Int, LLMRequest, @escaping @Sendable (LLMStreamEvent) -> Void) async throws -> Void

    private struct State: Sendable {
        var recordedRequests: [LLMRequest] = []
        var callCount: Int = 0
        var queuedHandlers: [StreamingStepHandler] = []
        var fallbackHandler: StreamingStepHandler?
    }

    let providerID: String
    let defaultModelID: String
    let contextWindowTokens: Int

    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(
        providerID: String = "mock-llm",
        defaultModelID: String = "mock-model-v1",
        contextWindowTokens: Int = 128_000,
        handlers: [StepHandler] = [],
        fallbackHandler: StepHandler? = nil
    ) {
        self.providerID = providerID
        self.defaultModelID = defaultModelID
        self.contextWindowTokens = contextWindowTokens
        self.lock.withLock { state in
            state.queuedHandlers = handlers.map(Self.wrap)
            state.fallbackHandler = fallbackHandler.map(Self.wrap)
        }
    }

    private static func wrap(_ handler: @escaping StepHandler) -> StreamingStepHandler {
        { attempt, request, yield in
            let events = try await handler(attempt, request)
            for event in events {
                try Task.checkCancellation()
                yield(event)
            }
        }
    }

    func enqueue(_ handler: @escaping StepHandler) {
        enqueueStreaming(Self.wrap(handler))
    }

    func enqueueStreaming(_ handler: @escaping StreamingStepHandler) {
        lock.withLock { state in
            state.queuedHandlers.append(handler)
        }
    }

    func enqueueText(
        _ text: String,
        reasoning: String? = nil,
        usage: TokenUsage = TokenUsage(inputTokens: 120, outputTokens: 40, cachedInputTokens: 80)
    ) {
        enqueue { _, _ in
            var events: [LLMStreamEvent] = []
            if let reasoning, !reasoning.isEmpty {
                events.append(.reasoningDelta(index: 0, origin: .openAIChatCompletions, text: reasoning))
            }
            if !text.isEmpty {
                events.append(.textDelta(text))
            }
            events.append(.usage(usage))
            events.append(.finishReason(.stop))
            return events
        }
    }

    func enqueueToolCalls(
        _ calls: [ToolCallRecord],
        prefaceText: String = "",
        usage: TokenUsage = TokenUsage(inputTokens: 140, outputTokens: 50, cachedInputTokens: 90)
    ) {
        enqueue { _, _ in
            var events: [LLMStreamEvent] = []
            if !prefaceText.isEmpty {
                events.append(.textDelta(prefaceText))
            }
            for (index, call) in calls.enumerated() {
                events.append(
                    .toolCallDelta(
                        LLMToolCallDelta(
                            index: index,
                            callID: call.callID,
                            toolName: call.toolName,
                            argumentsDelta: call.argumentsJSON
                        )
                    )
                )
            }
            events.append(.usage(usage))
            events.append(.finishReason(.toolCalls))
            return events
        }
    }

    func enqueueError(_ error: Error) {
        enqueue { _, _ in
            throw error
        }
    }

    var recordedRequests: [LLMRequest] {
        lock.withLock { $0.recordedRequests }
    }

    var callCount: Int {
        lock.withLock { $0.callCount }
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let (attemptIndex, handler): (Int, StreamingStepHandler?) = lock.withLock { state in
            state.callCount += 1
            state.recordedRequests.append(request)
            let next: StreamingStepHandler?
            if !state.queuedHandlers.isEmpty {
                next = state.queuedHandlers.removeFirst()
            } else {
                next = state.fallbackHandler
            }
            return (state.callCount, next)
        }

        return AsyncThrowingStream { continuation in
            let worker = Task {
                do {
                    guard let handler else {
                        throw FatalTurnError(
                            code: "mock_llm_exhausted",
                            message: "MockLLMProvider had no scripted response for call #\(attemptIndex)."
                        )
                    }
                    try await handler(attemptIndex, request) { event in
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

// MARK: - Deterministic Scripted MockHTTPTransport (Test-Only)

internal final class MockHTTPTransport: LLMHTTPTransport, Sendable {
    typealias RequestHandler = @Sendable (Int, URLRequest) async throws -> LLMHTTPStreamResponse

    private struct State: Sendable {
        var recordedRequests: [URLRequest] = []
        var handlers: [RequestHandler] = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(handlers: [RequestHandler] = []) {
        self.lock.withLock { $0.handlers = handlers }
    }

    func enqueue(_ handler: @escaping RequestHandler) {
        lock.withLock { $0.handlers.append(handler) }
    }

    var recordedRequests: [URLRequest] {
        lock.withLock { $0.recordedRequests }
    }

    func stream(for request: URLRequest) async throws -> LLMHTTPStreamResponse {
        let (index, handler): (Int, RequestHandler?) = lock.withLock { state in
            state.recordedRequests.append(request)
            let next = state.handlers.isEmpty ? nil : state.handlers.removeFirst()
            return (state.recordedRequests.count, next)
        }
        guard let handler else {
            throw FatalTurnError(
                code: "mock_http_exhausted",
                message: "MockHTTPTransport had no scripted response for request #\(index)."
            )
        }
        return try await handler(index, request)
    }

    static func makeChunkedResponse(
        statusCode: Int = 200,
        headers: [String: String] = ["Content-Type": "text/event-stream"],
        chunks: [Data],
        trailingError: Error? = nil
    ) -> LLMHTTPStreamResponse {
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            if let trailingError {
                continuation.finish(throwing: trailingError)
            } else {
                continuation.finish()
            }
        }
        return LLMHTTPStreamResponse(
            statusCode: statusCode,
            headers: headers,
            bodyChunks: stream
        )
    }
}
