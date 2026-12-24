import Foundation

/// Deterministic aggregator converting a stream of `LLMStreamEvent`s into a finalized `LLMResponse`.
///
/// Guarantees:
/// - Cleanly discards partial state on `.streamReset` (when `LLMRetryingProvider` retries a mid-stream drop).
/// - Assembles fragmented tool call deltas by index in deterministic ascending order.
/// - Normalizes empty argument buffers for parameterless tools to `"{}"`.
/// - Explicitly throws `TransientInfraError` if a stream ends without a valid `finishReason` or tool call identity.
public struct LLMStreamAccumulator: Sendable {
    private struct PartialToolCall: Sendable {
        var callID: String = ""
        var toolName: String = ""
        var argumentsBuffer: String = ""
        var wireMetadata: LLMToolCallWireMetadata?
    }

    private struct PartialReasoningBlock: Sendable {
        var origin: LLMProtocolKind?
        var textBuffer: String = ""
        var completed: LLMReasoningBlock?
    }

    public private(set) var text: String = ""
    public private(set) var usage: TokenUsage = TokenUsage(inputTokens: 0, outputTokens: 0, cachedInputTokens: 0)
    public private(set) var finishReason: AssistantFinishReason?
    public private(set) var resetCount: Int = 0
    public private(set) var reasoningStartedAt: Date?
    public private(set) var reasoningEndedAt: Date?

    private var reasoningBlocksByIndex: [Int: PartialReasoningBlock] = [:]
    private var toolCallsByIndex: [Int: PartialToolCall] = [:]
    private var activeToolCallIndex: Int?

    /// Elapsed or frozen reasoning duration in milliseconds (`nil` if no visible reasoning occurred).
    public var reasoningDurationMilliseconds: Int64? {
        reasoningDurationMilliseconds(now: Date())
    }

    public func reasoningDurationMilliseconds(now: Date) -> Int64? {
        guard let start = reasoningStartedAt else { return nil }
        let end = reasoningEndedAt ?? now
        return max(0, Int64((end.timeIntervalSince(start) * 1000.0).rounded()))
    }

    /// Joined visible reasoning text across all accumulated thought blocks (for UI streaming previews).
    public var reasoning: String {
        LLMReasoningBlock.joinedVisibleText(from: currentReasoningBlocksSnapshot()) ?? ""
    }

    /// Total visible text + reasoning characters accumulated in the current attempt.
    public var visibleOutputCharacterCount: Int {
        text.count + reasoning.count
    }

    public init() {}

    public mutating func apply(_ event: LLMStreamEvent) {
        switch event {
        case .streamReset:
            resetCount += 1
            text = ""
            reasoningBlocksByIndex.removeAll(keepingCapacity: true)
            reasoningStartedAt = nil
            reasoningEndedAt = nil
            usage = TokenUsage(inputTokens: 0, outputTokens: 0, cachedInputTokens: 0)
            finishReason = nil
            toolCallsByIndex.removeAll(keepingCapacity: true)
            activeToolCallIndex = nil

        case .retrying:
            break

        case .textDelta(let delta):
            if !delta.isEmpty, reasoningStartedAt != nil, reasoningEndedAt == nil {
                reasoningEndedAt = Date()
            }
            text.append(delta)

        case .reasoningDelta(let index, let origin, let delta):
            guard !delta.isEmpty else { return }
            if reasoningStartedAt == nil {
                reasoningStartedAt = Date()
            }
            var partial = reasoningBlocksByIndex[index] ?? PartialReasoningBlock(origin: origin)
            partial.origin = partial.origin ?? origin
            partial.textBuffer.append(delta)
            reasoningBlocksByIndex[index] = partial

        case .reasoningBlockCompleted(let index, let block):
            var partial = reasoningBlocksByIndex[index] ?? PartialReasoningBlock(origin: block.origin)
            partial.origin = block.origin
            if block.text.isEmpty && !partial.textBuffer.isEmpty {
                partial.completed = LLMReasoningBlock(
                    origin: block.origin,
                    kind: .thought,
                    text: partial.textBuffer,
                    opaqueToken: block.opaqueToken,
                    itemID: block.itemID
                )
            } else {
                partial.completed = block
                if block.kind == .thought && !block.text.isEmpty {
                    partial.textBuffer = block.text
                }
            }
            if reasoningStartedAt == nil, partial.completed?.kind == .thought, !partial.textBuffer.isEmpty {
                reasoningStartedAt = Date()
            }
            reasoningBlocksByIndex[index] = partial

        case .toolCallDelta(let delta):
            if reasoningStartedAt != nil, reasoningEndedAt == nil {
                reasoningEndedAt = Date()
            }
            activeToolCallIndex = delta.index
            var partial = toolCallsByIndex[delta.index] ?? PartialToolCall()
            if let callID = delta.callID, !callID.isEmpty {
                partial.callID = callID
            }
            if let toolName = delta.toolName, !toolName.isEmpty {
                partial.toolName = toolName
            }
            if !delta.argumentsDelta.isEmpty {
                partial.argumentsBuffer.append(delta.argumentsDelta)
            }
            if let meta = delta.wireMetadata {
                if let existing = partial.wireMetadata {
                    partial.wireMetadata = LLMToolCallWireMetadata(
                        origin: meta.origin,
                        thoughtSignature: meta.thoughtSignature ?? existing.thoughtSignature,
                        hasWireCallID: existing.hasWireCallID || meta.hasWireCallID
                    )
                } else {
                    partial.wireMetadata = meta
                }
            }
            toolCallsByIndex[delta.index] = partial

        case .usage(let nextUsage):
            usage = TokenUsage(
                inputTokens: max(usage.inputTokens, nextUsage.inputTokens),
                outputTokens: max(usage.outputTokens, nextUsage.outputTokens),
                cachedInputTokens: max(usage.cachedInputTokens, nextUsage.cachedInputTokens)
            )

        case .finishReason(let reason):
            finishReason = reason
        }
    }

    /// Snapshots currently accumulated reasoning blocks in deterministic index order.
    public func currentReasoningBlocksSnapshot() -> [LLMReasoningBlock] {
        reasoningBlocksByIndex.keys.sorted().compactMap { index in
            guard let partial = reasoningBlocksByIndex[index] else { return nil }
            if let completed = partial.completed {
                return completed
            }
            guard !partial.textBuffer.isEmpty else { return nil }
            return LLMReasoningBlock(
                origin: partial.origin,
                kind: .thought,
                text: partial.textBuffer
            )
        }
    }

    /// Snapshots currently assembled tool calls in deterministic index order (for live UI projection).
    public func currentToolCallsSnapshot() -> [ToolCallRecord] {
        toolCallsByIndex.keys.sorted().compactMap { index in
            guard let partial = toolCallsByIndex[index], !partial.toolName.isEmpty else {
                return nil
            }
            let effectiveID = partial.callID.isEmpty ? "pending-\(index)" : partial.callID
            return ToolCallRecord(
                callID: effectiveID,
                toolName: partial.toolName,
                argumentsJSON: partial.argumentsBuffer,
                wireMetadata: partial.wireMetadata
            )
        }
    }

    /// Snapshots per-call streaming lifecycle states: only the tool call actively receiving
    /// deltas is `.running`; earlier calls awaiting stream completion are `.queued`.
    public func currentToolStatesSnapshot() -> [String: ToolExecutionState] {
        var states: [String: ToolExecutionState] = [:]
        states.reserveCapacity(toolCallsByIndex.count)
        for (index, partial) in toolCallsByIndex where !partial.toolName.isEmpty {
            let effectiveID = partial.callID.isEmpty ? "pending-\(index)" : partial.callID
            states[effectiveID] = (index == activeToolCallIndex) ? .running : .queued
        }
        return states
    }

    /// Finalizes the accumulated stream into an immutable `LLMResponse`.
    public func finalize(modelID: String) throws -> LLMResponse {
        let sortedIndices = toolCallsByIndex.keys.sorted()
        var finalizedCalls: [ToolCallRecord] = []
        finalizedCalls.reserveCapacity(sortedIndices.count)

        for index in sortedIndices {
            guard let partial = toolCallsByIndex[index] else { continue }
            let callID = partial.callID.trimmingCharacters(in: .whitespacesAndNewlines)
            let toolName = partial.toolName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !callID.isEmpty, !toolName.isEmpty else {
                if finishReason == .maxTokens {
                    // Tool call header was truncated right at max_tokens; drop truncated tail so the
                    // response surfaces cleanly as `.maxTokens` instead of crashing or retrying forever.
                    continue
                }
                throw TransientInfraError(
                    category: .streamInterrupted,
                    code: "incomplete_tool_call_stream",
                    message: "Streamed tool call at index \(index) was missing callID or toolName."
                )
            }
            let trimmedArgs = partial.argumentsBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveArgs = trimmedArgs.isEmpty ? "{}" : trimmedArgs
            if finishReason == .maxTokens, !Self.isValidJSONObject(effectiveArgs) {
                // Arguments JSON was cut off mid-token due to max_tokens; omit broken call so the
                // user receives the partial text + maxTokens continuation affordance cleanly.
                continue
            }
            finalizedCalls.append(
                ToolCallRecord(
                    callID: callID,
                    toolName: toolName,
                    argumentsJSON: effectiveArgs,
                    wireMetadata: partial.wireMetadata
                )
            )
        }

        let resolvedFinishReason: AssistantFinishReason
        if let finishReason {
            if finishReason == .stop && !finalizedCalls.isEmpty {
                resolvedFinishReason = .toolCalls
            } else {
                resolvedFinishReason = finishReason
            }
        } else {
            throw TransientInfraError(
                category: .streamInterrupted,
                code: "missing_finish_reason",
                message: "LLM stream closed without emitting a terminal finish reason."
            )
        }

        return LLMResponse(
            text: text,
            reasoningBlocks: currentReasoningBlocksSnapshot(),
            reasoningDurationMilliseconds: reasoningDurationMilliseconds(now: Date()),
            toolCalls: finalizedCalls,
            usage: usage,
            modelID: modelID,
            finishReason: resolvedFinishReason
        )
    }

    private static func isValidJSONObject(_ raw: String) -> Bool {
        guard let data = raw.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []),
              parsed is [String: Any] else {
            return false
        }
        return true
    }
}
