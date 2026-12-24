import Foundation
import MiniRuntimeSPI

/// Pure, deterministic state accumulator projecting standard ACP `session/update` notifications
/// into MiniHarness's native `StreamingTurnState`, `SessionPlan`, and persisted `SessionEventPayload`s.
///
/// Preserves multi-step chronological ordering across interleaved thought, text, and tool-call
/// phases, and always redacts full accumulated buffers (rather than isolated token chunks) so
/// secrets split across streaming chunk boundaries can never bypass `Redactor`.
public struct ACPUpdateProjector: Sendable, Equatable {
    public static let maxToolOutputBytes = 128 * 1024

    public struct TrackedToolCall: Sendable, Equatable {
        public let callID: String
        public var title: String
        public var kind: String?
        public var status: ACPToolCallStatus
        public var rawInputJSON: String
        public var rawOutputText: String
        internal var unredactedOutputBuffer: String

        public init(
            callID: String,
            title: String,
            kind: String?,
            status: ACPToolCallStatus,
            rawInputJSON: String,
            rawOutputText: String,
            unredactedOutputBuffer: String? = nil
        ) {
            self.callID = callID
            self.title = title
            self.kind = kind
            self.status = status
            self.rawInputJSON = rawInputJSON
            self.rawOutputText = rawOutputText
            self.unredactedOutputBuffer = unredactedOutputBuffer ?? rawOutputText
        }

        public var isTerminal: Bool {
            status == .completed || status == .failed
        }

        public var toolCallRecord: ToolCallRecord {
            ToolCallRecord(
                callID: callID,
                toolName: title.isEmpty ? (kind ?? "acp_tool") : title,
                argumentsJSON: rawInputJSON
            )
        }

        public var toolResultRecord: ToolResultRecord {
            toolResultRecord(interruptAsCancelled: false)
        }

        public func toolResultRecord(interruptAsCancelled: Bool) -> ToolResultRecord {
            if interruptAsCancelled && !isTerminal {
                return ToolResultRecord(
                    callID: callID,
                    toolName: title.isEmpty ? (kind ?? "acp_tool") : title,
                    output: rawOutputText.isEmpty ? "[Cancelled by user]" : rawOutputText,
                    isError: false,
                    errorCode: "tool_cancelled"
                )
            }
            let isError = (status == .failed)
            let output: String
            if !rawOutputText.isEmpty {
                output = rawOutputText
            } else {
                output = isError ? "Tool failed." : "Completed."
            }
            return ToolResultRecord(
                callID: callID,
                toolName: title.isEmpty ? (kind ?? "acp_tool") : title,
                output: output,
                isError: isError,
                errorCode: isError ? "acp_tool_failed" : nil
            )
        }
    }

    private struct StepSegment: Sendable, Equatable {
        var rawText: String = ""
        var text: String = ""
        var rawReasoning: String = ""
        var reasoning: String = ""
        var reasoningStartedAt: Date?
        var reasoningEndedAt: Date?
        var toolCallOrder: [String] = []
        var toolCallsByID: [String: TrackedToolCall] = [:]

        var reasoningDurationMilliseconds: Int64? {
            guard let start = reasoningStartedAt else { return nil }
            let end = reasoningEndedAt ?? Date()
            return max(0, Int64((end.timeIntervalSince(start) * 1000.0).rounded()))
        }

        var hasTools: Bool { !toolCallOrder.isEmpty }

        var allToolsTerminal: Bool {
            hasTools && toolCallsByID.values.allSatisfy(\.isTerminal)
        }

        var hasActiveTools: Bool {
            toolCallsByID.values.contains { !$0.isTerminal }
        }

        var isEmpty: Bool {
            text.isEmpty && reasoning.isEmpty && toolCallOrder.isEmpty
        }
    }

    public let turnID: UUID
    public private(set) var latestPlan: SessionPlan?
    public private(set) var latestUsage: TokenUsage?

    private var completedSegments: [StepSegment] = []
    private var activeSegment = StepSegment()
    private var planRevision: Int = 0

    public init(turnID: UUID, initialPlanRevision: Int = 0) {
        self.turnID = turnID
        self.planRevision = initialPlanRevision
    }

    private var allSegments: [StepSegment] {
        completedSegments + [activeSegment]
    }

    public var accumulatedText: String {
        allSegments
            .map(\.text)
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    public var accumulatedReasoning: String {
        allSegments
            .map(\.reasoning)
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    public var toolCallOrder: [String] {
        allSegments.flatMap(\.toolCallOrder)
    }

    public var toolCallsByID: [String: TrackedToolCall] {
        var merged: [String: TrackedToolCall] = [:]
        for seg in allSegments {
            for (k, v) in seg.toolCallsByID {
                merged[k] = v
            }
        }
        return merged
    }

    public var hasActiveToolCalls: Bool {
        allSegments.contains(where: \.hasActiveTools)
    }

    public var streamingState: StreamingTurnState {
        var records: [ToolCallRecord] = []
        var toolStates: [String: ToolExecutionState] = [:]

        for seg in allSegments {
            for id in seg.toolCallOrder {
                guard let tracked = seg.toolCallsByID[id] else { continue }
                records.append(tracked.toolCallRecord)
                switch tracked.status {
                case .pending:
                    toolStates[id] = .queued
                case .inProgress:
                    toolStates[id] = .running
                case .completed, .failed:
                    toolStates[id] = .completed(tracked.toolResultRecord)
                }
            }
        }
        let reasoningSegment = activeSegment.reasoningStartedAt != nil
            ? activeSegment
            : allSegments.last(where: { $0.reasoningStartedAt != nil })
        return StreamingTurnState(
            turnID: turnID,
            stepIndex: 1,
            accumulatedText: accumulatedText,
            accumulatedReasoning: accumulatedReasoning,
            reasoningStartedAt: reasoningSegment?.reasoningStartedAt,
            reasoningDurationMilliseconds: reasoningSegment?.reasoningDurationMilliseconds,
            activeToolCalls: records,
            toolStates: toolStates,
            latestUsage: latestUsage
        )
    }

    /// Applies one `ACPSessionUpdate` notification and returns an optional updated `SessionPlan` if changed.
    @discardableResult
    public mutating func apply(
        _ update: ACPSessionUpdate,
        redactor: Redactor? = nil,
        planGoalFallback: String = "ACP Task"
    ) -> SessionPlan? {
        switch update {
        case .agentMessageChunk(let text):
            guard !text.isEmpty else { return nil }
            sealActiveSegmentIfToolsSettled()
            if activeSegment.reasoningStartedAt != nil, activeSegment.reasoningEndedAt == nil {
                activeSegment.reasoningEndedAt = Date()
            }
            activeSegment.rawText.append(text)
            activeSegment.text = redactor?.redact(activeSegment.rawText) ?? activeSegment.rawText
            return nil

        case .agentThoughtChunk(let text):
            guard !text.isEmpty else { return nil }
            sealActiveSegmentIfToolsSettled()
            if activeSegment.reasoningStartedAt == nil {
                activeSegment.reasoningStartedAt = Date()
            }
            activeSegment.rawReasoning.append(text)
            activeSegment.reasoning = redactor?.redact(activeSegment.rawReasoning) ?? activeSegment.rawReasoning
            return nil

        case .toolCall(let snapshot):
            if activeSegment.reasoningStartedAt != nil, activeSegment.reasoningEndedAt == nil {
                activeSegment.reasoningEndedAt = Date()
            }
            let cleanTitle = redactor?.redact(snapshot.title) ?? snapshot.title
            let cleanInput = redactor?.redact(snapshot.rawInputJSON ?? "{}") ?? (snapshot.rawInputJSON ?? "{}")
            let rawOut = Self.capBytes(snapshot.rawOutputText ?? "", maxBytes: Self.maxToolOutputBytes)
            let cleanOutput = redactor?.redact(rawOut) ?? rawOut
            if activeSegment.toolCallsByID[snapshot.toolCallId] == nil {
                activeSegment.toolCallOrder.append(snapshot.toolCallId)
            }
            activeSegment.toolCallsByID[snapshot.toolCallId] = TrackedToolCall(
                callID: snapshot.toolCallId,
                title: cleanTitle,
                kind: snapshot.kind,
                status: snapshot.status,
                rawInputJSON: cleanInput,
                rawOutputText: cleanOutput,
                unredactedOutputBuffer: rawOut
            )
            return nil

        case .toolCallUpdate(let id, let title, let status, let rawInputJSON, let rawOutputText):
            if activeSegment.toolCallsByID[id] != nil {
                updateToolCall(
                    id: id,
                    in: &activeSegment,
                    title: title,
                    status: status,
                    rawInputJSON: rawInputJSON,
                    rawOutputText: rawOutputText,
                    redactor: redactor
                )
            } else if let segIdx = completedSegments.lastIndex(where: { $0.toolCallsByID[id] != nil }) {
                updateToolCall(
                    id: id,
                    in: &completedSegments[segIdx],
                    title: title,
                    status: status,
                    rawInputJSON: rawInputJSON,
                    rawOutputText: rawOutputText,
                    redactor: redactor
                )
            } else {
                updateToolCall(
                    id: id,
                    in: &activeSegment,
                    title: title,
                    status: status,
                    rawInputJSON: rawInputJSON,
                    rawOutputText: rawOutputText,
                    redactor: redactor
                )
            }
            return nil

        case .plan(let entries):
            planRevision += 1
            let steps = entries.enumerated().map { idx, entry -> PlanStep in
                let mappedStatus: PlanStepStatus = switch entry.status.lowercased() {
                case "in_progress", "inprogress", "running":
                    .inProgress
                case "completed", "done":
                    .completed
                case "blocked", "failed":
                    .blocked
                case "skipped", "cancelled":
                    .skipped
                default:
                    .pending
                }
                let cleanTitle = redactor?.redact(entry.content) ?? entry.content
                return PlanStep(
                    id: entry.id.isEmpty ? "step-\(idx + 1)" : entry.id,
                    title: cleanTitle,
                    status: mappedStatus
                )
            }
            let plan = SessionPlan(
                goal: redactor?.redact(planGoalFallback) ?? planGoalFallback,
                revision: planRevision,
                steps: steps
            )
            latestPlan = plan
            return plan

        case .usageUpdate, .configOptionsUpdate, .currentModeUpdate, .availableCommandsUpdate, .sessionInfoUpdate, .unknown:
            return nil
        }
    }

    /// True when at least one text chunk, thought chunk, or tool call has been accumulated.
    public var hasAccumulatedContent: Bool {
        allSegments.contains(where: { !$0.isEmpty }) || latestPlan != nil
    }

    /// Produces a valid sequence of `SessionEventPayload`s compatible with `ContextEngine` and
    /// `SessionStore.balancedForkPrefix`, preserving chronological multi-step boundaries.
    public func finalizedEvents(
        modelID: String,
        finishReason: AssistantFinishReason,
        usage: TokenUsage? = nil,
        interruptIncompleteToolsAsCancelled: Bool = false
    ) -> [SessionEventPayload] {
        var payloads: [SessionEventPayload] = []

        if let plan = latestPlan {
            payloads.append(.planUpdated(PlanUpdatedEvent(plan: plan)))
        }

        let nonEmptySegments = allSegments.filter { !$0.isEmpty }
        guard !nonEmptySegments.isEmpty else {
            if interruptIncompleteToolsAsCancelled {
                return payloads
            }
            payloads.append(
                .assistantTurn(
                    AssistantTurnEvent(
                        text: "",
                        reasoning: nil,
                        toolCalls: [],
                        usage: usage,
                        modelID: modelID,
                        finishReason: finishReason
                    )
                )
            )
            return payloads
        }

        var emittedFinalAssistantWithoutTools = false
        for (index, segment) in nonEmptySegments.enumerated() {
            let isLast = (index == nonEmptySegments.count - 1)
            let trimmedReasoning = segment.reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
            let reasoningOrNil = trimmedReasoning.isEmpty ? nil : trimmedReasoning
            let reasoningDuration = reasoningOrNil != nil ? segment.reasoningDurationMilliseconds : nil
            let orderedTools = segment.toolCallOrder.compactMap { segment.toolCallsByID[$0] }

            if !orderedTools.isEmpty {
                payloads.append(
                    .assistantTurn(
                        AssistantTurnEvent(
                            text: segment.text,
                            reasoning: reasoningOrNil,
                            reasoningDurationMilliseconds: reasoningDuration,
                            toolCalls: orderedTools.map(\.toolCallRecord),
                            usage: nil,
                            modelID: modelID,
                            finishReason: .toolCalls
                        )
                    )
                )
                payloads.append(
                    .toolResultBatch(
                        ToolResultBatchEvent(
                            results: orderedTools.map {
                                $0.toolResultRecord(interruptAsCancelled: interruptIncompleteToolsAsCancelled)
                            }
                        )
                    )
                )
            } else {
                payloads.append(
                    .assistantTurn(
                        AssistantTurnEvent(
                            text: segment.text,
                            reasoning: reasoningOrNil,
                            reasoningDurationMilliseconds: reasoningDuration,
                            toolCalls: [],
                            usage: isLast ? usage : nil,
                            modelID: modelID,
                            finishReason: isLast ? finishReason : .stop
                        )
                    )
                )
                if isLast {
                    emittedFinalAssistantWithoutTools = true
                }
            }
        }

        if !emittedFinalAssistantWithoutTools && !interruptIncompleteToolsAsCancelled {
            payloads.append(
                .assistantTurn(
                    AssistantTurnEvent(
                        text: "",
                        reasoning: nil,
                        toolCalls: [],
                        usage: usage,
                        modelID: modelID,
                        finishReason: finishReason
                    )
                )
            )
        }

        return payloads
    }

    private mutating func sealActiveSegmentIfToolsSettled() {
        guard activeSegment.allToolsTerminal else { return }
        completedSegments.append(activeSegment)
        activeSegment = StepSegment()
    }

    private func updateToolCall(
        id: String,
        in segment: inout StepSegment,
        title: String?,
        status: ACPToolCallStatus?,
        rawInputJSON: String?,
        rawOutputText: String?,
        redactor: Redactor?
    ) {
        var existing = segment.toolCallsByID[id] ?? TrackedToolCall(
            callID: id,
            title: title ?? "acp_tool",
            kind: nil,
            status: .inProgress,
            rawInputJSON: "{}",
            rawOutputText: "",
            unredactedOutputBuffer: ""
        )
        if segment.toolCallsByID[id] == nil {
            segment.toolCallOrder.append(id)
        }
        if let title, !title.isEmpty {
            existing.title = redactor?.redact(title) ?? title
        }
        if let status {
            existing.status = status
        }
        if let rawInputJSON, !rawInputJSON.isEmpty {
            existing.rawInputJSON = redactor?.redact(rawInputJSON) ?? rawInputJSON
        }
        if let rawOutputText, !rawOutputText.isEmpty {
            if existing.unredactedOutputBuffer.isEmpty {
                existing.unredactedOutputBuffer = rawOutputText
            } else {
                existing.unredactedOutputBuffer.append("\n")
                existing.unredactedOutputBuffer.append(rawOutputText)
            }
            existing.unredactedOutputBuffer = Self.capBytes(
                existing.unredactedOutputBuffer,
                maxBytes: Self.maxToolOutputBytes
            )
            existing.rawOutputText = redactor?.redact(existing.unredactedOutputBuffer) ?? existing.unredactedOutputBuffer
        }
        segment.toolCallsByID[id] = existing
    }

    private static func capBytes(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let suffixNote = "\n... [truncated to \(maxBytes) bytes]"
        let targetBytes = max(256, maxBytes - suffixNote.utf8.count)
        let utf8 = text.utf8
        var end = utf8.index(utf8.startIndex, offsetBy: targetBytes, limitedBy: utf8.endIndex) ?? utf8.endIndex
        while end > utf8.startIndex && (utf8[end] & 0xC0) == 0x80 {
            end = utf8.index(before: end)
        }
        return String(decoding: utf8[..<end], as: UTF8.self) + suffixNote
    }
}
