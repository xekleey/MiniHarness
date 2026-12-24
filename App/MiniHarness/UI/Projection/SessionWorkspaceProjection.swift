import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - Immutable Conversation Timeline Projections

/// Paired tool call & lifecycle state rendered inside a transcript tool capsule.
struct ToolExecutionDisplayItem: Identifiable, Sendable, Equatable, Hashable {
    let callID: String
    let toolName: String
    let argumentsJSON: String
    let state: ToolExecutionState

    init(
        callID: String,
        toolName: String,
        argumentsJSON: String,
        state: ToolExecutionState
    ) {
        self.callID = callID
        self.toolName = toolName
        self.argumentsJSON = argumentsJSON
        self.state = state
    }

    init(
        callID: String,
        toolName: String,
        argumentsJSON: String,
        result: ToolResultRecord?
    ) {
        self.init(
            callID: callID,
            toolName: toolName,
            argumentsJSON: argumentsJSON,
            state: result.map(ToolExecutionState.completed) ?? .queued
        )
    }

    var id: String { callID }
    var result: ToolResultRecord? {
        if case .completed(let record) = state { return record }
        return nil
    }
    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }
    var isPending: Bool { result == nil }
    var isError: Bool { result?.isError ?? false }
}

/// Strongly-typed notice rendered inline in the conversation transcript.
enum TurnStatusNoticeKind: Sendable, Equatable {
    case failed(TurnFailedEvent)
    case cancelled(TurnCancelledEvent)
    case workspaceChanged(newDirectory: String)

    var isError: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Atomic reasoning + tool-call step within an `agentWorkRun` timeline item.
struct AgentWorkStep: Identifiable, Sendable, Equatable {
    let id: String
    let reasoning: String?
    let reasoningDurationMilliseconds: Int64?
    let toolEntries: [ToolExecutionDisplayItem]
    let usage: TokenUsage?

    init(
        id: String,
        reasoning: String? = nil,
        reasoningDurationMilliseconds: Int64? = nil,
        toolEntries: [ToolExecutionDisplayItem] = [],
        usage: TokenUsage? = nil
    ) {
        self.id = id
        self.reasoning = reasoning
        self.reasoningDurationMilliseconds = reasoningDurationMilliseconds
        self.toolEntries = toolEntries
        self.usage = usage
    }
}

/// Immutable, pure-value conversation timeline element projected from `ConversationTree` + live streaming state.
enum ConversationTimelineItem: Identifiable, Sendable, Equatable {
    case userMessage(
        nodeID: UUID,
        sequence: Int64,
        turnID: UUID?,
        timestamp: Date,
        text: String,
        attachments: [AttachmentDescriptor],
        branchInfo: BranchSiblingInfo?,
        isUnansweredLeaf: Bool
    )
    case assistantMessage(
        id: String,
        nodeID: UUID?,
        sequence: Int64?,
        turnID: UUID?,
        timestamp: Date,
        text: String,
        reasoning: String?,
        reasoningDurationMilliseconds: Int64? = nil,
        toolCalls: [ToolCallRecord],
        usage: TokenUsage?,
        modelID: String?,
        finishReason: AssistantFinishReason?,
        isStreaming: Bool,
        embeddedResources: [String],
        branchInfo: BranchSiblingInfo?,
        isIntermediateTurnStep: Bool = false
    )
    case agentWorkRun(
        id: String,
        turnID: UUID?,
        sequence: Int64?,
        timestamp: Date,
        steps: [AgentWorkStep],
        hasFollowingAssistantText: Bool
    )
    case compactionMarker(
        sequence: Int64,
        timestamp: Date,
        event: CompactionEpochEvent
    )
    case runtimeSwitchMarker(
        sequence: Int64,
        timestamp: Date,
        event: RuntimeSwitchedEvent
    )
    case turnStatusNotice(
        nodeID: UUID?,
        sequence: Int64,
        timestamp: Date,
        kind: TurnStatusNoticeKind,
        isLatestOnActivePath: Bool,
        hasPartialAssistantOutput: Bool,
        branchInfo: BranchSiblingInfo?
    )

    var id: String {
        switch self {
        case .userMessage(let nodeID, _, _, _, _, _, _, _):
            return "user-\(nodeID.uuidString)"
        case .assistantMessage(let id, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            return id
        case .agentWorkRun(let id, _, _, _, _, _):
            return id
        case .compactionMarker(let seq, _, let ev):
            return "compaction-\(seq)-\(ev.epochIndex)"
        case .runtimeSwitchMarker(let seq, _, _):
            return "runtime-\(seq)"
        case .turnStatusNotice(_, let seq, _, _, _, _, _):
            return "notice-\(seq)"
        }
    }

    var turnID: UUID? {
        switch self {
        case .userMessage(_, _, let turnID, _, _, _, _, _): return turnID
        case .assistantMessage(_, _, _, let turnID, _, _, _, _, _, _, _, _, _, _, _, _): return turnID
        case .agentWorkRun(_, let turnID, _, _, _, _): return turnID
        case .compactionMarker, .runtimeSwitchMarker, .turnStatusNotice: return nil
        }
    }
}

// MARK: - Shared Work-Run Timeline Accumulator

/// Shared pure state machine used by both `SessionTimelineProjector` and `PureChatDetailProjection`
/// so multi-step interleaved reasoning + tool waves group identically with zero duplicated logic.
struct WorkRunTimelineAccumulator {
    struct PendingReasoning {
        let stepID: String
        let envelopeID: UUID
        let sequence: Int64
        let turnID: UUID?
        let timestamp: Date
        let reasoning: String?
        let reasoningDurationMilliseconds: Int64?
        let toolCalls: [ToolCallRecord]
        let usage: TokenUsage?
        let modelID: String
        let finishReason: AssistantFinishReason
    }

    private struct OpenRun {
        var id: String
        var turnID: UUID?
        var sequence: Int64?
        var timestamp: Date
        var steps: [AgentWorkStep]
    }

    private(set) var pendingReasoning: PendingReasoning?
    private var openRun: OpenRun?

    mutating func storePendingReasoning(_ next: PendingReasoning, into items: inout [ConversationTimelineItem]) {
        if let prev = pendingReasoning {
            pendingReasoning = nil
            appendStep(
                AgentWorkStep(
                    id: prev.stepID,
                    reasoning: prev.reasoning,
                    reasoningDurationMilliseconds: prev.reasoningDurationMilliseconds,
                    toolEntries: [],
                    usage: prev.usage
                ),
                turnID: prev.turnID,
                sequence: prev.sequence,
                timestamp: prev.timestamp,
                into: &items
            )
        }
        pendingReasoning = next
    }

    mutating func consumePendingReasoning() -> PendingReasoning? {
        defer { pendingReasoning = nil }
        return pendingReasoning
    }

    mutating func appendStep(
        _ step: AgentWorkStep,
        turnID: UUID?,
        sequence: Int64?,
        timestamp: Date,
        into items: inout [ConversationTimelineItem]
    ) {
        if var run = openRun {
            if run.turnID == turnID {
                run.steps.append(step)
                openRun = run
                return
            }
            openRun = nil
            items.append(
                .agentWorkRun(
                    id: run.id,
                    turnID: run.turnID,
                    sequence: run.sequence,
                    timestamp: run.timestamp,
                    steps: run.steps,
                    hasFollowingAssistantText: false
                )
            )
        }
        openRun = OpenRun(
            id: "work-\(step.id)",
            turnID: turnID,
            sequence: sequence,
            timestamp: timestamp,
            steps: [step]
        )
    }

    mutating func appendToolEntries(
        _ entries: [ToolExecutionDisplayItem],
        fallbackStepID: String,
        turnID: UUID?,
        sequence: Int64,
        timestamp: Date,
        into items: inout [ConversationTimelineItem]
    ) {
        guard !entries.isEmpty else { return }
        let paired = consumePendingReasoning()
        appendStep(
            AgentWorkStep(
                id: paired?.stepID ?? fallbackStepID,
                reasoning: paired?.reasoning,
                reasoningDurationMilliseconds: paired?.reasoningDurationMilliseconds,
                toolEntries: entries,
                usage: paired?.usage
            ),
            turnID: paired?.turnID ?? turnID,
            sequence: paired?.sequence ?? sequence,
            timestamp: paired?.timestamp ?? timestamp,
            into: &items
        )
    }

    /// Flushes any buffered reasoning and open work run.
    /// Returns the index of an appended standalone `.assistantMessage` (when a lone reasoning-only
    /// turn had no paired tools in the same run), so callers can update branch-fallback tracking.
    @discardableResult
    mutating func flush(
        hasFollowingAssistantText: Bool,
        standaloneIDPrefix: String,
        into items: inout [ConversationTimelineItem]
    ) -> Int? {
        var emittedAssistantIndex: Int?
        if let pr = pendingReasoning {
            pendingReasoning = nil
            if let run = openRun, run.turnID == pr.turnID {
                appendStep(
                    AgentWorkStep(
                        id: pr.stepID,
                        reasoning: pr.reasoning,
                        reasoningDurationMilliseconds: pr.reasoningDurationMilliseconds,
                        toolEntries: [],
                        usage: pr.usage
                    ),
                    turnID: pr.turnID,
                    sequence: pr.sequence,
                    timestamp: pr.timestamp,
                    into: &items
                )
            } else {
                if let run = openRun {
                    openRun = nil
                    items.append(
                        .agentWorkRun(
                            id: run.id,
                            turnID: run.turnID,
                            sequence: run.sequence,
                            timestamp: run.timestamp,
                            steps: run.steps,
                            hasFollowingAssistantText: false
                        )
                    )
                }
                let hasVisibleReasoning = !(pr.reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if hasVisibleReasoning || !hasFollowingAssistantText {
                    items.append(
                        .assistantMessage(
                            id: "\(standaloneIDPrefix)\(pr.envelopeID.uuidString)",
                            nodeID: pr.envelopeID,
                            sequence: pr.sequence,
                            turnID: pr.turnID,
                            timestamp: pr.timestamp,
                            text: "",
                            reasoning: pr.reasoning,
                            reasoningDurationMilliseconds: pr.reasoningDurationMilliseconds,
                            toolCalls: pr.toolCalls,
                            usage: pr.usage,
                            modelID: pr.modelID,
                            finishReason: pr.finishReason,
                            isStreaming: false,
                            embeddedResources: [],
                            branchInfo: nil,
                            isIntermediateTurnStep: pr.finishReason == .toolCalls
                        )
                    )
                    emittedAssistantIndex = items.count - 1
                }
            }
        }

        guard let run = openRun else { return emittedAssistantIndex }
        openRun = nil
        items.append(
            .agentWorkRun(
                id: run.id,
                turnID: run.turnID,
                sequence: run.sequence,
                timestamp: run.timestamp,
                steps: run.steps,
                hasFollowingAssistantText: hasFollowingAssistantText
            )
        )
        return emittedAssistantIndex
    }
}

// MARK: - Pure Projection Builder

enum SessionTimelineProjector {
    /// Projects the active branch of a `ConversationTree<SessionEventEnvelope>` into an immutable
    /// UI timeline with paired tool calls/results and turn-level `BranchSiblingInfo` navigation metadata.
    static func buildPersistedConversationItems(
        tree: ConversationTree<SessionEventEnvelope>,
        resolver: ResourceURLResolver? = nil,
        context: RuntimeSessionContext? = nil,
        liveToolStates: [String: ToolExecutionState] = [:]
    ) -> [ConversationTimelineItem] {
        buildPersistedConversationItems(
            events: tree.activePath,
            tree: tree,
            resolver: resolver,
            context: context,
            liveToolStates: liveToolStates
        )
    }

    /// Projects an explicit event list (optionally backed by `tree` for branch sibling metadata).
    static func buildPersistedConversationItems(
        events: [SessionEventEnvelope],
        tree: ConversationTree<SessionEventEnvelope>? = nil,
        resolver: ResourceURLResolver? = nil,
        context: RuntimeSessionContext? = nil,
        liveToolStates: [String: ToolExecutionState] = [:]
    ) -> [ConversationTimelineItem] {
        var items: [ConversationTimelineItem] = []
        items.reserveCapacity(events.count)

        // Pre-index persisted tool results so each call renders cleanly in place.
        var toolResultByCallID: [String: ToolResultRecord] = [:]

        for envelope in events {
            if case .toolResultBatch(let batch) = envelope.payload {
                for res in batch.results {
                    toolResultByCallID[res.callID] = res
                }
            }
        }

        var consumedResultCallIDs = Set<String>()
        var workRun = WorkRunTimelineAccumulator()
        var inUserTurn = false
        var currentUserItemIndex: Int?
        var currentTurnHasResponseEvent = false
        var currentAttemptRootID: UUID?
        var lastVisibleAssistantIndexInTurn: Int?
        var lastAnyAssistantIndexInTurn: Int?
        var lastTurnNoticeIndexInTurn: Int?

        func flushPendingWorkRun(hasFollowingAssistantText: Bool) {
            if let idx = workRun.flush(
                hasFollowingAssistantText: hasFollowingAssistantText,
                standaloneIDPrefix: "assistant-",
                into: &items
            ) {
                lastAnyAssistantIndexInTurn = idx
            }
        }

        func attachBranchInfo(_ info: BranchSiblingInfo, toIndex index: Int) {
            switch items[index] {
            case .assistantMessage(
                let id, let nodeID, let seq, let turnID, let ts, let text, let reasoning,
                let reasoningDurationMS, let toolCalls, let usage, let modelID, let finishReason,
                let isStreaming, let embeddedResources, _, let isIntermediateTurnStep
            ):
                items[index] = .assistantMessage(
                    id: id,
                    nodeID: nodeID,
                    sequence: seq,
                    turnID: turnID,
                    timestamp: ts,
                    text: text,
                    reasoning: reasoning,
                    reasoningDurationMilliseconds: reasoningDurationMS,
                    toolCalls: toolCalls,
                    usage: usage,
                    modelID: modelID,
                    finishReason: finishReason,
                    isStreaming: isStreaming,
                    embeddedResources: embeddedResources,
                    branchInfo: info,
                    isIntermediateTurnStep: isIntermediateTurnStep
                )
            case .turnStatusNotice(
                let nodeID, let seq, let ts, let kind,
                let isLatestOnActivePath, let hasPartialAssistantOutput, _
            ):
                items[index] = .turnStatusNotice(
                    nodeID: nodeID,
                    sequence: seq,
                    timestamp: ts,
                    kind: kind,
                    isLatestOnActivePath: isLatestOnActivePath,
                    hasPartialAssistantOutput: hasPartialAssistantOutput,
                    branchInfo: info
                )
            default:
                break
            }
        }

        func flushCurrentTurnBranchInfo(isEndOfPath: Bool) {
            flushPendingWorkRun(hasFollowingAssistantText: false)
            if isEndOfPath,
               let noticeIdx = lastTurnNoticeIndexInTurn,
               case .turnStatusNotice(
                let nodeID, let seq, let ts, let kind,
                _, let hasPartialAssistantOutput, let branchInfo
               ) = items[noticeIdx] {
                items[noticeIdx] = .turnStatusNotice(
                    nodeID: nodeID,
                    sequence: seq,
                    timestamp: ts,
                    kind: kind,
                    isLatestOnActivePath: true,
                    hasPartialAssistantOutput: hasPartialAssistantOutput,
                    branchInfo: branchInfo
                )
            }
            if let rootID = currentAttemptRootID,
               let info = tree?.siblingInfo(for: rootID),
               info.totalCount > 1 {
                if let assistantIdx = lastVisibleAssistantIndexInTurn {
                    attachBranchInfo(info, toIndex: assistantIdx)
                } else if let noticeIdx = lastTurnNoticeIndexInTurn {
                    attachBranchInfo(info, toIndex: noticeIdx)
                } else if let fallbackAssistantIdx = lastAnyAssistantIndexInTurn {
                    attachBranchInfo(info, toIndex: fallbackAssistantIdx)
                }
            }
            if isEndOfPath,
               let userIdx = currentUserItemIndex,
               !currentTurnHasResponseEvent,
               case .userMessage(let nodeID, let seq, let turnID, let ts, let text, let attachments, let branchInfo, _) = items[userIdx] {
                items[userIdx] = .userMessage(
                    nodeID: nodeID,
                    sequence: seq,
                    turnID: turnID,
                    timestamp: ts,
                    text: text,
                    attachments: attachments,
                    branchInfo: branchInfo,
                    isUnansweredLeaf: true
                )
            }
        }

        for envelope in events {
            switch envelope.payload {
            case .userTurn(let user):
                flushCurrentTurnBranchInfo(isEndOfPath: false)
                let rawBranch = tree?.siblingInfo(for: envelope.id)
                let branchInfo = (rawBranch?.totalCount ?? 0) > 1 ? rawBranch : nil
                items.append(
                    .userMessage(
                        nodeID: envelope.id,
                        sequence: envelope.sequence,
                        turnID: envelope.turnID,
                        timestamp: envelope.timestamp,
                        text: user.text,
                        attachments: user.attachments,
                        branchInfo: branchInfo,
                        isUnansweredLeaf: false
                    )
                )
                inUserTurn = true
                currentUserItemIndex = items.count - 1
                currentTurnHasResponseEvent = false
                currentAttemptRootID = nil
                lastVisibleAssistantIndexInTurn = nil
                lastAnyAssistantIndexInTurn = nil
                lastTurnNoticeIndexInTurn = nil

            case .assistantTurn(let assistant):
                if inUserTurn {
                    currentTurnHasResponseEvent = true
                    if currentAttemptRootID == nil {
                        currentAttemptRootID = envelope.id
                    }
                }
                let resources: [String]
                if let resolver, let context {
                    resources = resolver.extractPreviewableFilePaths(from: assistant.text, in: context)
                } else {
                    resources = ResourceURLResolver.extractResourcePaths(from: assistant.text)
                }
                let hasVisibleText = !assistant.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let hasReasoning = !(assistant.reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let hasTools = !assistant.toolCalls.isEmpty

                if !hasVisibleText && resources.isEmpty && (hasReasoning || hasTools) {
                    // Use the exact same canonical ID as standalone `.assistantMessage` so folding an
                    // `.assistantTurn` into an `AgentWorkStep` never changes its reasoning expansion key.
                    workRun.storePendingReasoning(
                        WorkRunTimelineAccumulator.PendingReasoning(
                            stepID: "assistant-\(envelope.id.uuidString)",
                            envelopeID: envelope.id,
                            sequence: envelope.sequence,
                            turnID: envelope.turnID,
                            timestamp: envelope.timestamp,
                            reasoning: assistant.reasoning,
                            reasoningDurationMilliseconds: assistant.reasoningDurationMilliseconds,
                            toolCalls: assistant.toolCalls,
                            usage: assistant.usage,
                            modelID: assistant.modelID,
                            finishReason: assistant.finishReason
                        ),
                        into: &items
                    )
                } else {
                    flushPendingWorkRun(hasFollowingAssistantText: hasVisibleText || !resources.isEmpty)
                    let isIntermediate = (assistant.finishReason == .toolCalls || hasTools)
                    items.append(
                        .assistantMessage(
                            id: "assistant-\(envelope.id.uuidString)",
                            nodeID: envelope.id,
                            sequence: envelope.sequence,
                            turnID: envelope.turnID,
                            timestamp: envelope.timestamp,
                            text: assistant.text,
                            reasoning: assistant.reasoning,
                            reasoningDurationMilliseconds: assistant.reasoningDurationMilliseconds,
                            toolCalls: assistant.toolCalls,
                            usage: assistant.usage,
                            modelID: assistant.modelID,
                            finishReason: assistant.finishReason,
                            isStreaming: false,
                            embeddedResources: resources,
                            branchInfo: nil,
                            isIntermediateTurnStep: isIntermediate
                        )
                    )
                    lastAnyAssistantIndexInTurn = items.count - 1
                    if !assistant.text.isEmpty || !resources.isEmpty {
                        lastVisibleAssistantIndexInTurn = items.count - 1
                    }
                }

            case .toolCallBatch(let batch):
                if inUserTurn {
                    currentTurnHasResponseEvent = true
                    if currentAttemptRootID == nil {
                        currentAttemptRootID = envelope.id
                    }
                }
                let entries = batch.calls.map { call -> ToolExecutionDisplayItem in
                    let state: ToolExecutionState
                    if let persisted = toolResultByCallID[call.callID] {
                        consumedResultCallIDs.insert(call.callID)
                        state = .completed(persisted)
                    } else {
                        state = liveToolStates[call.callID] ?? .queued
                    }
                    return ToolExecutionDisplayItem(
                        callID: call.callID,
                        toolName: call.toolName,
                        argumentsJSON: call.argumentsJSON,
                        state: state
                    )
                }
                workRun.appendToolEntries(
                    entries,
                    fallbackStepID: "tool-\(envelope.id.uuidString)",
                    turnID: envelope.turnID,
                    sequence: envelope.sequence,
                    timestamp: envelope.timestamp,
                    into: &items
                )

            case .toolResultBatch(let batch):
                if inUserTurn {
                    currentTurnHasResponseEvent = true
                    if currentAttemptRootID == nil {
                        currentAttemptRootID = envelope.id
                    }
                }
                // ACP drivers emit `.assistantTurn(toolCalls:)` followed directly by `.toolResultBatch`
                // without an intermediate `.toolCallBatch`; pair them seamlessly into one atomic step.
                if let paired = workRun.pendingReasoning, !paired.toolCalls.isEmpty {
                    let pairedCallIDs = Set(paired.toolCalls.map(\.callID))
                    let matchesBatch = batch.results.contains { pairedCallIDs.contains($0.callID) }
                    if matchesBatch {
                        let entries = paired.toolCalls.map { call -> ToolExecutionDisplayItem in
                            let state: ToolExecutionState
                            if let persisted = toolResultByCallID[call.callID] {
                                consumedResultCallIDs.insert(call.callID)
                                state = .completed(persisted)
                            } else {
                                state = liveToolStates[call.callID] ?? .queued
                            }
                            return ToolExecutionDisplayItem(
                                callID: call.callID,
                                toolName: call.toolName,
                                argumentsJSON: call.argumentsJSON,
                                state: state
                            )
                        }
                        workRun.appendToolEntries(
                            entries,
                            fallbackStepID: paired.stepID,
                            turnID: envelope.turnID,
                            sequence: envelope.sequence,
                            timestamp: envelope.timestamp,
                            into: &items
                        )
                    }
                }
                let orphanResults = batch.results.filter { !consumedResultCallIDs.contains($0.callID) }
                if !orphanResults.isEmpty {
                    let entries = orphanResults.map { res in
                        ToolExecutionDisplayItem(
                            callID: res.callID,
                            toolName: res.toolName,
                            argumentsJSON: "{}",
                            result: res
                        )
                    }
                    workRun.appendToolEntries(
                        entries,
                        fallbackStepID: "tool-\(envelope.id.uuidString)",
                        turnID: envelope.turnID,
                        sequence: envelope.sequence,
                        timestamp: envelope.timestamp,
                        into: &items
                    )
                }

            case .planUpdated:
                if inUserTurn, currentAttemptRootID == nil {
                    currentAttemptRootID = envelope.id
                }

            case .compactionEpoch(let epoch):
                flushPendingWorkRun(hasFollowingAssistantText: false)
                if inUserTurn, currentAttemptRootID == nil {
                    currentAttemptRootID = envelope.id
                }
                items.append(
                    .compactionMarker(
                        sequence: envelope.sequence,
                        timestamp: envelope.timestamp,
                        event: epoch
                    )
                )

            case .runtimeSwitched(let switched):
                flushPendingWorkRun(hasFollowingAssistantText: false)
                items.append(
                    .runtimeSwitchMarker(
                        sequence: envelope.sequence,
                        timestamp: envelope.timestamp,
                        event: switched
                    )
                )

            case .workspaceChanged(let changed):
                flushPendingWorkRun(hasFollowingAssistantText: false)
                items.append(
                    .turnStatusNotice(
                        nodeID: nil,
                        sequence: envelope.sequence,
                        timestamp: envelope.timestamp,
                        kind: .workspaceChanged(newDirectory: changed.newDirectory),
                        isLatestOnActivePath: false,
                        hasPartialAssistantOutput: false,
                        branchInfo: nil
                    )
                )

            case .turnFailed(let failed):
                flushPendingWorkRun(hasFollowingAssistantText: false)
                if inUserTurn {
                    currentTurnHasResponseEvent = true
                    if currentAttemptRootID == nil {
                        currentAttemptRootID = envelope.id
                    }
                }
                items.append(
                    .turnStatusNotice(
                        nodeID: envelope.id,
                        sequence: envelope.sequence,
                        timestamp: envelope.timestamp,
                        kind: .failed(failed),
                        isLatestOnActivePath: false,
                        hasPartialAssistantOutput: lastVisibleAssistantIndexInTurn != nil,
                        branchInfo: nil
                    )
                )
                lastTurnNoticeIndexInTurn = items.count - 1

            case .turnCancelled(let cancelled):
                flushPendingWorkRun(hasFollowingAssistantText: false)
                if inUserTurn {
                    currentTurnHasResponseEvent = true
                    if currentAttemptRootID == nil {
                        currentAttemptRootID = envelope.id
                    }
                }
                items.append(
                    .turnStatusNotice(
                        nodeID: envelope.id,
                        sequence: envelope.sequence,
                        timestamp: envelope.timestamp,
                        kind: .cancelled(cancelled),
                        isLatestOnActivePath: false,
                        hasPartialAssistantOutput: lastVisibleAssistantIndexInTurn != nil,
                        branchInfo: nil
                    )
                )
                lastTurnNoticeIndexInTurn = items.count - 1
            }
        }

        flushCurrentTurnBranchInfo(isEndOfPath: true)
        return items
    }

    /// Builds the single live streaming assistant timeline item in O(1) without touching persisted history.
    static func buildStreamingItem(
        from streaming: StreamingTurnState,
        timestamp: Date = Date(),
        resolver: ResourceURLResolver? = nil,
        context: RuntimeSessionContext? = nil
    ) -> ConversationTimelineItem? {
        let hasContent = !streaming.accumulatedText.isEmpty
            || !streaming.accumulatedReasoning.isEmpty
            || !streaming.activeToolCalls.isEmpty
        guard hasContent else { return nil }

        let resources: [String]
        if let resolver, let context {
            resources = resolver.extractPreviewableFilePaths(from: streaming.accumulatedText, in: context)
        } else {
            resources = ResourceURLResolver.extractResourcePaths(from: streaming.accumulatedText)
        }
        return .assistantMessage(
            id: "streaming-\(streaming.turnID.uuidString)-\(streaming.stepIndex)",
            nodeID: nil,
            sequence: nil,
            turnID: streaming.turnID,
            timestamp: timestamp,
            text: streaming.accumulatedText,
            reasoning: streaming.accumulatedReasoning.isEmpty ? nil : streaming.accumulatedReasoning,
            reasoningDurationMilliseconds: streaming.reasoningDurationMilliseconds,
            toolCalls: streaming.activeToolCalls,
            usage: streaming.latestUsage,
            modelID: nil,
            finishReason: nil,
            isStreaming: true,
            embeddedResources: resources,
            branchInfo: nil,
            isIntermediateTurnStep: !streaming.activeToolCalls.isEmpty
        )
    }
}

// MARK: - Immutable Session & Global UI Projections

struct ContextUsageSegment: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable, Equatable {
        case systemAndTools
        case userMessages
        case assistantReplies
        case toolActivity
    }

    let kind: Kind
    let tokens: Int
    let contextWindowTokens: Int

    var id: String { kind.rawValue }

    var shareOfWindow: Double {
        guard contextWindowTokens > 0 else { return 0 }
        return min(1.0, max(0.0, Double(tokens) / Double(contextWindowTokens)))
    }

    var percentOfWindow: Double {
        shareOfWindow * 100.0
    }
}

struct ContextUsageSnapshot: Sendable, Equatable {
    let usedTokens: Int
    let contextWindowTokens: Int
    let autoCompactionEnabled: Bool
    let compactionHighWatermarkRatio: Double
    let segments: [ContextUsageSegment]

    init(
        usedTokens: Int,
        contextWindowTokens: Int,
        autoCompactionEnabled: Bool = true,
        compactionHighWatermarkRatio: Double = ContextManagementSettings.defaultCompactionHighWatermarkRatio,
        segments: [ContextUsageSegment] = []
    ) {
        self.usedTokens = max(0, usedTokens)
        self.contextWindowTokens = max(1_024, contextWindowTokens)
        self.autoCompactionEnabled = autoCompactionEnabled
        self.compactionHighWatermarkRatio = min(
            max(ContextManagementSettings.minHighWatermarkRatio, compactionHighWatermarkRatio),
            ContextManagementSettings.maxHighWatermarkRatio
        )
        self.segments = segments
    }

    var remainingTokens: Int {
        max(0, contextWindowTokens - usedTokens)
    }

    var compactionHighWatermarkPercent: Int {
        Int((compactionHighWatermarkRatio * 100.0).rounded())
    }

    var tokensUntilCompaction: Int {
        let threshold = Int((Double(contextWindowTokens) * compactionHighWatermarkRatio).rounded(.down))
        return max(0, threshold - usedTokens)
    }

    var usageRatio: Double {
        guard contextWindowTokens > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedTokens) / Double(contextWindowTokens)))
    }

    var percent: Int {
        Int((usageRatio * 100).rounded())
    }

    static func formatCompactTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            let m = Double(count) / 1_000_000.0
            return count % 1_000_000 == 0 ? "\(count / 1_000_000)M" : String(format: "%.1fM", m)
        }
        if count >= 1_000 {
            let k = Double(count) / 1_000.0
            if count % 1_000 == 0 {
                return "\(count / 1_000)K"
            }
            return k >= 100 ? String(format: "%.0fK", k) : String(format: "%.1fK", k)
        }
        return "\(max(0, count))"
    }

    static func formatPresetBadge(_ count: Int) -> String {
        if count >= 1_000_000 {
            let m = Double(count) / 1_000_000.0
            return count % 1_000_000 == 0 ? "\(count / 1_000_000)M" : String(format: "%.1fM", m)
        }
        if count >= 1_024 && count % 1_024 == 0 {
            return "\(count / 1_024)K"
        }
        if count >= 1_000 {
            return "\(Int((Double(count) / 1_000.0).rounded()))K"
        }
        return "\(count)"
    }
}

struct SessionDetailProjection: Sendable, Equatable {
    let projection: SessionProjection
    let persistedTimelineItems: [ConversationTimelineItem]
    let activePlan: SessionPlan?
    let phase: OrchestratorPhase
    let queuedPrompts: [QueuedPrompt]
    let isQueueHeld: Bool
    let workingDirectory: String
    let epochIndex: Int
    let cacheMetrics: SessionCacheMetrics
    let sessionRuntimeState: RuntimeState
    let sessionRuntimeDescriptor: RuntimeDescriptor?
    let sessionRuntimeUnavailableReason: String?
    let driverCapabilities: AgentDriverCapabilities
    let externalSessionState: ACPSessionState?

    var queuedPromptCount: Int {
        queuedPrompts.count
    }

    init(
        projection: SessionProjection,
        persistedTimelineItems: [ConversationTimelineItem],
        activePlan: SessionPlan?,
        phase: OrchestratorPhase,
        queuedPrompts: [QueuedPrompt] = [],
        isQueueHeld: Bool = false,
        workingDirectory: String,
        epochIndex: Int,
        cacheMetrics: SessionCacheMetrics,
        sessionRuntimeState: RuntimeState = .ready,
        sessionRuntimeDescriptor: RuntimeDescriptor? = nil,
        sessionRuntimeUnavailableReason: String? = nil,
        driverCapabilities: AgentDriverCapabilities? = nil,
        externalSessionState: ACPSessionState? = nil
    ) {
        self.projection = projection
        self.persistedTimelineItems = persistedTimelineItems
        self.activePlan = activePlan
        self.phase = phase
        self.queuedPrompts = queuedPrompts
        self.isQueueHeld = isQueueHeld
        self.workingDirectory = workingDirectory
        self.epochIndex = epochIndex
        self.cacheMetrics = cacheMetrics
        self.sessionRuntimeState = sessionRuntimeState
        self.sessionRuntimeDescriptor = sessionRuntimeDescriptor
        self.sessionRuntimeUnavailableReason = sessionRuntimeUnavailableReason
        self.driverCapabilities = driverCapabilities ?? (projection.agentDriverID.isBuiltIn ? .builtInAll : .externalACP)
        self.externalSessionState = externalSessionState
    }

    var isACPSessionLoadError: Bool {
        if case .failed(_, let failure) = phase {
            return failure.code == "acp_session_load_failed"
        }
        return false
    }

    var canResetRemoteACPSession: Bool {
        !driverCapabilities.contains(.managesLocalLLMConfig)
            && (projection.externalSessionID != nil || isACPSessionLoadError)
    }

    /// Settled timeline items for callers inspecting persisted conversation history.
    var timelineItems: [ConversationTimelineItem] {
        persistedTimelineItems
    }

    /// Current active context window occupancy (latest settled turn prompt + output, or post-compaction estimate).
    var currentContextTokens: Int {
        for item in persistedTimelineItems.reversed() {
            switch item {
            case .compactionMarker(_, _, let event):
                return max(0, event.estimatedTokensAfter)
            case .assistantMessage(_, _, _, _, _, _, _, _, _, let usage, _, _, _, _, _, _):
                if let usage, usage.inputTokens > 0 {
                    return usage.inputTokens + usage.outputTokens
                }
            case .agentWorkRun(_, _, _, _, let steps, _):
                for step in steps.reversed() {
                    if let usage = step.usage, usage.inputTokens > 0 {
                        return usage.inputTokens + usage.outputTokens
                    }
                }
            default:
                continue
            }
        }
        return 0
    }

    func contextUsage(
        windowTokens: Int,
        settings: ContextManagementSettings = ContextManagementSettings()
    ) -> ContextUsageSnapshot {
        let clampedWindow = max(1_024, windowTokens)
        let used = currentContextTokens

        // Inspect items in the current active epoch (everything after the last compaction marker).
        let epochStartIndex: Int
        if let lastCompactionIdx = persistedTimelineItems.lastIndex(where: {
            if case .compactionMarker = $0 { return true }
            return false
        }) {
            epochStartIndex = lastCompactionIdx + 1
        } else {
            epochStartIndex = 0
        }

        var rawUser = 0
        var rawAssistant = 0
        var rawTools = 0

        func estimate(_ text: String) -> Int {
            guard !text.isEmpty else { return 0 }
            return max(1, (text.utf8.count + 3) / 4)
        }

        let activeItems = persistedTimelineItems[epochStartIndex...]

        for item in activeItems {
            switch item {
            case .userMessage(_, _, _, _, let text, let attachments, _, _):
                rawUser += estimate(text)
                for att in attachments {
                    rawUser += estimate(att.path)
                    if att.kind == .image {
                        rawUser += 1_200
                    }
                }
            case .assistantMessage(_, _, _, _, _, let text, let reasoning, _, _, _, _, _, _, _, _, _):
                rawAssistant += estimate(text)
                if let reasoning {
                    rawAssistant += estimate(reasoning)
                }
            case .agentWorkRun(_, _, _, _, let steps, _):
                for step in steps {
                    if let reasoning = step.reasoning {
                        rawAssistant += estimate(reasoning)
                    }
                    for entry in step.toolEntries {
                        rawTools += estimate(entry.toolName)
                        rawTools += estimate(entry.argumentsJSON)
                        if let result = entry.result {
                            rawTools += estimate(result.output)
                        }
                    }
                }
            default:
                break
            }
        }

        let measuredConversation = rawUser + rawAssistant + rawTools
        let finalSystem: Int
        let finalUser: Int
        let finalAssistant: Int
        let finalTools: Int

        if used > 0 {
            if used >= measuredConversation {
                finalSystem = used - measuredConversation
                finalUser = rawUser
                finalAssistant = rawAssistant
                finalTools = rawTools
            } else if measuredConversation > 0 {
                let scale = Double(used) / Double(measuredConversation)
                finalUser = Int((Double(rawUser) * scale).rounded())
                finalAssistant = Int((Double(rawAssistant) * scale).rounded())
                finalTools = max(0, used - finalUser - finalAssistant)
                finalSystem = 0
            } else {
                finalSystem = used
                finalUser = 0
                finalAssistant = 0
                finalTools = 0
            }
        } else {
            finalSystem = 0
            finalUser = 0
            finalAssistant = 0
            finalTools = 0
        }

        let segments: [ContextUsageSegment] = [
            ContextUsageSegment(kind: .systemAndTools, tokens: finalSystem, contextWindowTokens: clampedWindow),
            ContextUsageSegment(kind: .userMessages, tokens: finalUser, contextWindowTokens: clampedWindow),
            ContextUsageSegment(kind: .assistantReplies, tokens: finalAssistant, contextWindowTokens: clampedWindow),
            ContextUsageSegment(kind: .toolActivity, tokens: finalTools, contextWindowTokens: clampedWindow),
        ]

        return ContextUsageSnapshot(
            usedTokens: used,
            contextWindowTokens: clampedWindow,
            autoCompactionEnabled: settings.autoCompactionEnabled,
            compactionHighWatermarkRatio: settings.compactionHighWatermarkRatio,
            segments: segments
        )
    }

    /// Merges live orchestrator cache metrics with SQLite-persisted session token totals so
    /// reopened historical chats display accurate cache hit rate and totals before the next turn runs.
    var effectiveCacheMetrics: SessionCacheMetrics {
        let persistedCompactions = persistedTimelineItems.reduce(into: 0) { count, item in
            if case .compactionMarker = item {
                count += 1
            }
        }
        return SessionCacheMetrics(
            totalSteps: cacheMetrics.totalSteps,
            prefixStableSteps: cacheMetrics.prefixStableSteps,
            prefixInvalidations: cacheMetrics.prefixInvalidations,
            totalInputTokens: max(cacheMetrics.totalInputTokens, projection.totalInputTokens),
            totalCachedInputTokens: max(cacheMetrics.totalCachedInputTokens, projection.totalCachedInputTokens),
            totalOutputTokens: max(cacheMetrics.totalOutputTokens, projection.totalOutputTokens),
            compactionCount: max(cacheMetrics.compactionCount, persistedCompactions)
        )
    }
}

struct AppGlobalStatusProjection: Sendable, Equatable {
    var runtimeState: RuntimeState
    var runtimeDescriptor: RuntimeDescriptor?
    var runtimeUnavailableReason: String?
    var backgroundLifecycle: BackgroundLifecycleSnapshot
    var networkStatus: NetworkStatusSnapshot
    var hangDetector: HangDetectorSnapshot
    var activeProfileName: String?
    var activeModelID: String?
    var activeModelDisplayName: String?
    var activeContextWindowTokens: Int
    var activeReasoningConfig: ModelReasoningConfig?
    var activeModelSupportsVision: Bool = true
    var contextSettings: ContextManagementSettings
    var isLLMConfigured: Bool
}

// MARK: - Workspaces Home Mode & Path Display Formatting

/// Principal segmented mode inside the Workspaces tab:
/// - `.sessions`: OpenMinis-style single-session isolated folders (`/var/harness/chats/<sid>`).
/// - `.workspaces`: Multi-session shared folders (`/workspaces/*` and remote SSH directories).
enum WorkspaceHomeMode: String, CaseIterable, Identifiable, Sendable {
    case sessions
    case workspaces

    static let defaultsKey = "dev.miniharness.workspaceHomeMode"

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .sessions:
            return "Sessions"
        case .workspaces:
            return "Workspaces"
        }
    }
}

/// Single source of truth for user-facing path formatting across navigation bars, session rows,
/// search results, file browsers, and `Save as Workspace…` name suggestions.
/// Guarantees raw isolated-session UUID paths never leak into user-facing UI.
enum WorkspacePathFormatter {
    static var isolatedFolderLocalizedTitle: String {
        String(localized: "Session Folder")
    }

    static func localizedDisplayName(forWorkingDirectory path: String) -> String {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(path)
        if let isolated = WorkspaceStorageLayout.parseIsolatedChatPath(normalized) {
            if let subpath = isolated.relativeSubpath, !subpath.isEmpty {
                return "\(isolatedFolderLocalizedTitle)/\(subpath)"
            }
            return isolatedFolderLocalizedTitle
        }
        return WorkspaceStorageLayout.displayName(forWorkingDirectory: normalized)
    }

    static func displayLabel(
        for workingDirectory: String,
        binding: SessionWorkspaceBinding,
        runtimeID: RuntimeID,
        sshHostLabel: String? = nil
    ) -> String {
        if runtimeID.isRemoteSSH {
            if let sshHostLabel, !sshHostLabel.isEmpty {
                return "\(sshHostLabel) · \(workingDirectory)"
            }
            return workingDirectory
        }
        switch binding {
        case .isolated(let ownerSessionID):
            let root = WorkspaceStorageLayout.isolatedChatGuestPath(for: ownerSessionID)
            let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(workingDirectory)
            if normalized == root {
                return isolatedFolderLocalizedTitle
            }
            let prefix = root + "/"
            if normalized.hasPrefix(prefix) {
                let tail = String(normalized.dropFirst(prefix.count))
                return tail.isEmpty ? isolatedFolderLocalizedTitle : "\(isolatedFolderLocalizedTitle)/\(tail)"
            }
            return localizedDisplayName(forWorkingDirectory: normalized)
        case .shared:
            return localizedDisplayName(forWorkingDirectory: workingDirectory)
        }
    }

    /// Generates a filesystem-safe, collision-free default workspace folder name for `Save as Workspace…`.
    static func suggestedWorkspaceName(
        fromSessionTitle rawTitle: String,
        existingNames: Set<String>
    ) -> String {
        let lowerExisting = Set(existingNames.map { $0.lowercased() })
        let forbidden = CharacterSet(charactersIn: "/\\\0:*?\"<>|")
        let replaced = rawTitle
            .components(separatedBy: forbidden)
            .joined(separator: "-")
            .replacingOccurrences(of: "\\s+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".- "))
            .prefix(40)
        var base = String(replaced).trimmingCharacters(in: CharacterSet(charactersIn: ".- "))
        if base.isEmpty || base == "." || base == ".." {
            base = "session-workspace"
        }
        guard let sanitizedBase = WorkspaceStorageLayout.sanitizeWorkspaceFolderName(base) else {
            return uniqueName(base: "session-workspace", lowerExisting: lowerExisting)
        }
        return uniqueName(base: sanitizedBase, lowerExisting: lowerExisting)
    }

    private static func uniqueName(base: String, lowerExisting: Set<String>) -> String {
        if !lowerExisting.contains(base.lowercased()) {
            return base
        }
        var suffix = 2
        while lowerExisting.contains("\(base)-\(suffix)".lowercased()) {
            suffix += 1
        }
        return "\(base)-\(suffix)"
    }
}

extension WorkspaceStorageLayout {
    /// Localized concise label for a working directory (never leaks isolated-session UUIDs).
    static func localizedDisplayName(forWorkingDirectory path: String) -> String {
        WorkspacePathFormatter.localizedDisplayName(forWorkingDirectory: path)
    }
}

// MARK: - Time-Grouped Isolated Session Projection (OpenMinis Paradigm)

struct IsolatedSessionTimeGroup: Identifiable, Sendable, Equatable {
    let bucket: ConversationTimeBucket
    let sessions: [SessionProjection]

    var id: String { bucket.rawValue }
    var title: String { bucket.localizedTitle }

    static func buildGroups(
        sessions: [SessionProjection],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [IsolatedSessionTimeGroup] {
        let isolated = sessions
            .filter(\.isIsolatedSession)
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.createdAt > rhs.createdAt
            }
        guard !isolated.isEmpty else { return [] }

        var grouped: [ConversationTimeBucket: [SessionProjection]] = [:]
        for session in isolated {
            let bucket = ConversationTimeBucket.bucket(for: session.updatedAt, relativeTo: now, calendar: calendar)
            grouped[bucket, default: []].append(session)
        }

        return ConversationTimeBucket.allCases.compactMap { bucket in
            guard let items = grouped[bucket], !items.isEmpty else { return nil }
            return IsolatedSessionTimeGroup(bucket: bucket, sessions: items)
        }
    }
}

// MARK: - Workspace-Grouped Session Projection (Codex App Paradigm)

/// Groups workspace sessions under their owning workspace (local `/workspaces/*`, remote SSH directory,
/// or custom path), ensuring empty workspaces remain visible and zero chats become orphaned.
struct WorkspaceSessionGroup: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let guestPath: String
    let runtimeID: RuntimeID
    /// Unified workspace model when backed by a known local or SSH workspace; `nil` for custom paths.
    let workspace: Workspace?
    /// Legacy local folder metadata (non-nil only for local `/workspaces/*` folders).
    let folder: WorkspaceFolder?
    let sessions: [SessionProjection]
    let latestActivityAt: Date?
    let hasActiveExecution: Bool

    var isCustomPath: Bool { workspace == nil && folder == nil }
    var isSSH: Bool { runtimeID.isRemoteSSH }
    var sshHostID: SSHHostID? { runtimeID.sshHostID }
    var sshHostLabel: String? { workspace?.sshHostLabel }
    var defaultDriverID: AgentDriverID { workspace?.defaultDriverID ?? .builtIn }

    static func buildGroups(
        workspaces: [Workspace],
        sessions: [SessionProjection],
        localFoldersByPath: [String: WorkspaceFolder] = [:]
    ) -> [WorkspaceSessionGroup] {
        let workspacesByID = Dictionary(uniqueKeysWithValues: workspaces.map { ($0.id, $0) })
        let workspacesByLongestPrefix = workspaces.sorted { lhs, rhs in
            if lhs.rootPath.count != rhs.rootPath.count {
                return lhs.rootPath.count > rhs.rootPath.count
            }
            return lhs.rootPath < rhs.rootPath
        }

        var sessionsByWorkspaceID: [String: [SessionProjection]] = [:]
        var customSessionsByKey: [String: (runtimeID: RuntimeID, path: String, sessions: [SessionProjection])] = [:]

        for session in sessions where !session.isIsolatedSession {
            let sessionRuntimeID = session.activeRuntimeID ?? .defaultLocal
            let normalizedCwd = GuestPathResolver.normalizeLexicalAbsolutePath(session.workingDirectory)

            if let explicitID = session.sharedWorkspaceID, let matched = workspacesByID[explicitID] {
                sessionsByWorkspaceID[matched.id, default: []].append(session)
                continue
            }

            if let matched = workspacesByLongestPrefix.first(where: { ws in
                let runtimeMatches: Bool
                if ws.isLocal {
                    runtimeMatches = !sessionRuntimeID.isRemoteSSH
                } else {
                    runtimeMatches = ws.runtimeID == sessionRuntimeID
                }
                guard runtimeMatches else { return false }
                let prefix = ws.rootPath.hasSuffix("/") ? ws.rootPath : "\(ws.rootPath)/"
                return normalizedCwd == ws.rootPath || normalizedCwd.hasPrefix(prefix)
            }) {
                sessionsByWorkspaceID[matched.id, default: []].append(session)
            } else {
                let key = sessionRuntimeID.isRemoteSSH
                    ? "\(sessionRuntimeID.rawValue)::\(normalizedCwd)"
                    : normalizedCwd
                var bucket = customSessionsByKey[key] ?? (sessionRuntimeID, normalizedCwd, [])
                bucket.sessions.append(session)
                customSessionsByKey[key] = bucket
            }
        }

        var groups: [WorkspaceSessionGroup] = []
        groups.reserveCapacity(workspaces.count + customSessionsByKey.count)

        for workspace in workspaces {
            let groupSessions = (sessionsByWorkspaceID[workspace.id] ?? []).sorted {
                if $0.updatedAt != $1.updatedAt {
                    return $0.updatedAt > $1.updatedAt
                }
                return $0.createdAt > $1.createdAt
            }
            let latest = groupSessions.map(\.updatedAt).max()
            let active = groupSessions.contains { isSessionActive($0.status) }
            let legacyFolder: WorkspaceFolder?
            if workspace.isLocal {
                legacyFolder = localFoldersByPath[workspace.rootPath]
            } else {
                legacyFolder = nil
            }
            groups.append(
                WorkspaceSessionGroup(
                    id: workspace.id,
                    title: workspace.name,
                    guestPath: workspace.rootPath,
                    runtimeID: workspace.runtimeID,
                    workspace: workspace,
                    folder: legacyFolder,
                    sessions: groupSessions,
                    latestActivityAt: latest,
                    hasActiveExecution: active
                )
            )
        }

        for (key, bucket) in customSessionsByKey {
            let groupSessions = bucket.sessions.sorted {
                if $0.updatedAt != $1.updatedAt {
                    return $0.updatedAt > $1.updatedAt
                }
                return $0.createdAt > $1.createdAt
            }
            let latest = groupSessions.map(\.updatedAt).max()
            let active = groupSessions.contains { isSessionActive($0.status) }
            groups.append(
                WorkspaceSessionGroup(
                    id: key,
                    title: bucket.path,
                    guestPath: bucket.path,
                    runtimeID: bucket.runtimeID,
                    workspace: nil,
                    folder: nil,
                    sessions: groupSessions,
                    latestActivityAt: latest,
                    hasActiveExecution: active
                )
            )
        }

        return groups.sorted { lhs, rhs in
            if lhs.hasActiveExecution != rhs.hasActiveExecution {
                return lhs.hasActiveExecution
            }
            let lhsHasSessions = !lhs.sessions.isEmpty
            let rhsHasSessions = !rhs.sessions.isEmpty
            if lhsHasSessions != rhsHasSessions {
                return lhsHasSessions
            }
            if let lDate = lhs.latestActivityAt, let rDate = rhs.latestActivityAt, lDate != rDate {
                return lDate > rDate
            }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    static func buildGroups(
        workspaces: [WorkspaceFolder],
        sessions: [SessionProjection]
    ) -> [WorkspaceSessionGroup] {
        let converted = workspaces.map { folder in
            Workspace(
                id: Workspace.localWorkspaceID(folderName: folder.name),
                name: folder.name,
                target: .local(folderName: folder.name),
                defaultDriverID: .builtIn,
                modifiedAt: folder.modifiedAt
            )
        }
        let map = Dictionary(uniqueKeysWithValues: workspaces.map { ($0.guestPath, $0) })
        return buildGroups(workspaces: converted, sessions: sessions, localFoldersByPath: map)
    }

    private static func isSessionActive(_ status: SessionStatus) -> Bool {
        switch status {
        case .running, .paused:
            return true
        case .idle, .failed, .cancelled:
            return false
        }
    }
}

extension SessionProjection {
    /// Returns the relative subpath when a session is bound to a nested directory
    /// inside `workspaceGuestPath` (e.g. `/workspaces/proj-a/backend` under `/workspaces/proj-a` -> `"backend"`).
    func nestedSubpath(under workspaceGuestPath: String) -> String? {
        let normalizedCwd = GuestPathResolver.normalizeLexicalAbsolutePath(workingDirectory)
        let normalizedRoot = GuestPathResolver.normalizeLexicalAbsolutePath(workspaceGuestPath)
        guard normalizedCwd != normalizedRoot else { return nil }
        let prefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : "\(normalizedRoot)/"
        guard normalizedCwd.hasPrefix(prefix) else { return nil }
        let tail = String(normalizedCwd.dropFirst(prefix.count))
        return tail.isEmpty ? nil : tail
    }
}
