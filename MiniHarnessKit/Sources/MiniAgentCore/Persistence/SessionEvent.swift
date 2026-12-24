import Foundation
import MiniRuntimeSPI

// MARK: - Structured Plan Model

public enum PlanStepStatus: String, Sendable, Codable, Hashable, CaseIterable {
    case pending
    case inProgress
    case completed
    case blocked
    case skipped
}

public struct PlanStep: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let title: String
    public let status: PlanStepStatus
    public let notes: String?

    public init(
        id: String,
        title: String,
        status: PlanStepStatus = .pending,
        notes: String? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.notes = notes
    }
}

public struct SessionPlan: Sendable, Codable, Hashable {
    public let goal: String
    public let revision: Int
    public let steps: [PlanStep]
    public let updatedAt: Date

    public init(
        goal: String,
        revision: Int,
        steps: [PlanStep],
        updatedAt: Date = Date()
    ) {
        self.goal = goal
        self.revision = revision
        self.steps = steps
        self.updatedAt = updatedAt
    }

    /// Deterministic Markdown summary for volatile context tail injection and Epoch Compaction.
    public func renderForContextTail() -> String {
        var lines: [String] = [
            "### Active Task Plan (rev \(revision))",
            "Goal: \(goal)",
        ]
        for step in steps {
            let marker: String = switch step.status {
            case .pending: "[ ]"
            case .inProgress: "[~]"
            case .completed: "[x]"
            case .blocked: "[!]"
            case .skipped: "[-]"
            }
            if let notes = step.notes, !notes.isEmpty {
                lines.append("- \(marker) `\(step.id)`: \(step.title) — \(notes)")
            } else {
                lines.append("- \(marker) `\(step.id)`: \(step.title)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Domain Enums Shared Across Core & Persistence

public enum RiskLevel: String, Sendable, Codable, Hashable, Comparable {
    case low
    case medium
    case high
    case critical

    private var rank: Int {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        case .critical: return 3
        }
    }

    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

public enum AssistantFinishReason: String, Sendable, Codable, Hashable {
    case stop
    case toolCalls
    case maxTokens
    case cancelled
    case error
}

public enum ErrorDomain: String, Sendable, Codable, Hashable {
    case modelRecoverable
    case transientInfra
    case fatalTurn
}

public struct TokenUsage: Sendable, Codable, Hashable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let cachedInputTokens: Int

    public init(
        inputTokens: Int,
        outputTokens: Int,
        cachedInputTokens: Int = 0
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
    }
}

public struct ToolCallRecord: Sendable, Codable, Hashable {
    public let callID: String
    public let toolName: String
    public let argumentsJSON: String
    /// Optional provider-originated wire metadata (e.g. Gemini `thoughtSignature` and wire call ID presence).
    public let wireMetadata: LLMToolCallWireMetadata?

    public init(
        callID: String,
        toolName: String,
        argumentsJSON: String,
        wireMetadata: LLMToolCallWireMetadata? = nil
    ) {
        self.callID = callID
        self.toolName = toolName
        self.argumentsJSON = argumentsJSON
        self.wireMetadata = wireMetadata
    }

    private enum CodingKeys: String, CodingKey {
        case callID, toolName, argumentsJSON, wireMetadata
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.callID = try container.decode(String.self, forKey: .callID)
        self.toolName = try container.decode(String.self, forKey: .toolName)
        self.argumentsJSON = try container.decode(String.self, forKey: .argumentsJSON)
        self.wireMetadata = try container.decodeIfPresent(LLMToolCallWireMetadata.self, forKey: .wireMetadata)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(callID, forKey: .callID)
        try container.encode(toolName, forKey: .toolName)
        try container.encode(argumentsJSON, forKey: .argumentsJSON)
        try container.encodeIfPresent(wireMetadata, forKey: .wireMetadata)
    }
}

public struct ToolResultRecord: Sendable, Codable, Hashable {
    public let callID: String
    public let toolName: String
    public let output: String
    public let isError: Bool
    public let errorCode: String?
    public let offloadedPath: String?
    public let durationMilliseconds: Int64
    public let metadata: [String: String]?
    /// Lightweight references to images/documents returned by this tool (never raw base64).
    public let attachments: [AttachmentDescriptor]

    public init(
        callID: String,
        toolName: String,
        output: String,
        isError: Bool,
        errorCode: String? = nil,
        offloadedPath: String? = nil,
        durationMilliseconds: Int64 = 0,
        metadata: [String: String]? = nil,
        attachments: [AttachmentDescriptor] = []
    ) {
        self.callID = callID
        self.toolName = toolName
        self.output = output
        self.isError = isError
        self.errorCode = errorCode
        self.offloadedPath = offloadedPath
        self.durationMilliseconds = durationMilliseconds
        self.metadata = (metadata?.isEmpty == false) ? metadata : nil
        self.attachments = attachments
    }

    private enum CodingKeys: String, CodingKey {
        case callID, toolName, output, isError, errorCode, offloadedPath, durationMilliseconds, metadata, attachments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.callID = try container.decode(String.self, forKey: .callID)
        self.toolName = try container.decode(String.self, forKey: .toolName)
        self.output = try container.decode(String.self, forKey: .output)
        self.isError = try container.decode(Bool.self, forKey: .isError)
        self.errorCode = try container.decodeIfPresent(String.self, forKey: .errorCode)
        self.offloadedPath = try container.decodeIfPresent(String.self, forKey: .offloadedPath)
        self.durationMilliseconds = try container.decodeIfPresent(Int64.self, forKey: .durationMilliseconds) ?? 0
        let decodedMeta = try container.decodeIfPresent([String: String].self, forKey: .metadata)
        self.metadata = (decodedMeta?.isEmpty == false) ? decodedMeta : nil
        self.attachments = try AttachmentDescriptorCoding.decodeArray(from: container, forKey: .attachments)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(callID, forKey: .callID)
        try container.encode(toolName, forKey: .toolName)
        try container.encode(output, forKey: .output)
        try container.encode(isError, forKey: .isError)
        try container.encodeIfPresent(errorCode, forKey: .errorCode)
        try container.encodeIfPresent(offloadedPath, forKey: .offloadedPath)
        try container.encode(durationMilliseconds, forKey: .durationMilliseconds)
        try container.encodeIfPresent(metadata, forKey: .metadata)
        if !attachments.isEmpty {
            try container.encode(attachments, forKey: .attachments)
        }
    }
}

// MARK: - Canonical Session Event Payloads (10 Event Types)

public struct UserTurnEvent: Sendable, Codable, Hashable {
    public let text: String
    public let attachments: [AttachmentDescriptor]

    public var attachmentPaths: [String] {
        attachments.map(\.path)
    }

    public init(text: String, attachments: [AttachmentDescriptor] = []) {
        self.text = text
        self.attachments = attachments
    }

    public init(text: String, attachmentPaths: [String]) {
        self.text = text
        self.attachments = attachmentPaths.map(AttachmentDescriptor.inferredFromLegacyPath)
    }

    private enum CodingKeys: String, CodingKey {
        case text, attachments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decode(String.self, forKey: .text)
        self.attachments = try AttachmentDescriptorCoding.decodeArray(from: container, forKey: .attachments)
    }
}

public struct AssistantTurnEvent: Sendable, Codable, Hashable {
    public let text: String
    public let reasoningBlocks: [LLMReasoningBlock]
    public let reasoningDurationMilliseconds: Int64?
    public let toolCalls: [ToolCallRecord]
    public let usage: TokenUsage?
    public let modelID: String
    public let finishReason: AssistantFinishReason

    /// Joined displayable reasoning text across all `.thought` blocks (UI/diagnostics convenience).
    public var reasoning: String? {
        LLMReasoningBlock.joinedVisibleText(from: reasoningBlocks)
    }

    public init(
        text: String,
        reasoningBlocks: [LLMReasoningBlock] = [],
        reasoningDurationMilliseconds: Int64? = nil,
        toolCalls: [ToolCallRecord] = [],
        usage: TokenUsage? = nil,
        modelID: String,
        finishReason: AssistantFinishReason
    ) {
        self.text = text
        self.reasoningBlocks = reasoningBlocks
        self.reasoningDurationMilliseconds = reasoningDurationMilliseconds
        self.toolCalls = toolCalls
        self.usage = usage
        self.modelID = modelID
        self.finishReason = finishReason
    }

    /// Convenience initializer for display-only reasoning (e.g. external ACP agents or tests).
    public init(
        text: String,
        reasoning: String?,
        reasoningDurationMilliseconds: Int64? = nil,
        toolCalls: [ToolCallRecord] = [],
        usage: TokenUsage? = nil,
        modelID: String,
        finishReason: AssistantFinishReason
    ) {
        let blocks: [LLMReasoningBlock] = if let reasoning, !reasoning.isEmpty {
            [LLMReasoningBlock(origin: nil, kind: .thought, text: reasoning)]
        } else {
            []
        }
        self.init(
            text: text,
            reasoningBlocks: blocks,
            reasoningDurationMilliseconds: reasoningDurationMilliseconds,
            toolCalls: toolCalls,
            usage: usage,
            modelID: modelID,
            finishReason: finishReason
        )
    }

    private enum CodingKeys: String, CodingKey {
        case text, reasoningBlocks, reasoningDurationMilliseconds, toolCalls, usage, modelID, finishReason
        // Legacy decode-only keys for lossless upgrade of persisted SessionStore events.
        case reasoning, reasoningSignature
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decode(String.self, forKey: .text)
        if let blocks = try container.decodeIfPresent([LLMReasoningBlock].self, forKey: .reasoningBlocks) {
            self.reasoningBlocks = blocks
        } else {
            let legacyReasoning = try container.decodeIfPresent(String.self, forKey: .reasoning)
            let legacySignature = try container.decodeIfPresent(String.self, forKey: .reasoningSignature)
            if let legacyReasoning, !legacyReasoning.isEmpty {
                let origin: LLMProtocolKind? = (legacySignature?.isEmpty == false) ? .anthropicMessages : nil
                self.reasoningBlocks = [
                    LLMReasoningBlock(
                        origin: origin,
                        kind: .thought,
                        text: legacyReasoning,
                        opaqueToken: legacySignature
                    )
                ]
            } else {
                self.reasoningBlocks = []
            }
        }
        self.reasoningDurationMilliseconds = try container.decodeIfPresent(Int64.self, forKey: .reasoningDurationMilliseconds)
        self.toolCalls = try container.decodeIfPresent([ToolCallRecord].self, forKey: .toolCalls) ?? []
        self.usage = try container.decodeIfPresent(TokenUsage.self, forKey: .usage)
        self.modelID = try container.decode(String.self, forKey: .modelID)
        self.finishReason = try container.decode(AssistantFinishReason.self, forKey: .finishReason)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        if !reasoningBlocks.isEmpty {
            try container.encode(reasoningBlocks, forKey: .reasoningBlocks)
        }
        try container.encodeIfPresent(reasoningDurationMilliseconds, forKey: .reasoningDurationMilliseconds)
        if !toolCalls.isEmpty {
            try container.encode(toolCalls, forKey: .toolCalls)
        }
        try container.encodeIfPresent(usage, forKey: .usage)
        try container.encode(modelID, forKey: .modelID)
        try container.encode(finishReason, forKey: .finishReason)
    }
}

public struct ToolCallBatchEvent: Sendable, Codable, Hashable {
    public let calls: [ToolCallRecord]

    public init(calls: [ToolCallRecord]) {
        self.calls = calls
    }
}

public struct ToolResultBatchEvent: Sendable, Codable, Hashable {
    public let results: [ToolResultRecord]

    public init(results: [ToolResultRecord]) {
        self.results = results
    }
}

public struct WorkspaceChangedEvent: Sendable, Codable, Hashable {
    public let previousDirectory: String
    public let newDirectory: String

    public init(previousDirectory: String, newDirectory: String) {
        self.previousDirectory = GuestPathResolver.normalizeLexicalAbsolutePath(previousDirectory)
        self.newDirectory = GuestPathResolver.normalizeLexicalAbsolutePath(newDirectory)
    }
}

public struct PlanUpdatedEvent: Sendable, Codable, Hashable {
    public let plan: SessionPlan

    public init(plan: SessionPlan) {
        self.plan = plan
    }
}

public struct RuntimeSwitchedEvent: Sendable, Codable, Hashable {
    public let previousRuntimeID: RuntimeID?
    public let descriptor: RuntimeDescriptor

    public init(previousRuntimeID: RuntimeID?, descriptor: RuntimeDescriptor) {
        self.previousRuntimeID = previousRuntimeID
        self.descriptor = descriptor
    }
}

public struct CompactionEpochEvent: Sendable, Codable, Hashable {
    public let epochIndex: Int
    public let coveredThroughEventID: UUID
    public let summaryText: String
    public let preservedPlan: SessionPlan?
    public let artifactPaths: [String]
    public let estimatedTokensBefore: Int
    public let estimatedTokensAfter: Int

    public init(
        epochIndex: Int,
        coveredThroughEventID: UUID,
        summaryText: String,
        preservedPlan: SessionPlan?,
        artifactPaths: [String] = [],
        estimatedTokensBefore: Int,
        estimatedTokensAfter: Int
    ) {
        self.epochIndex = epochIndex
        self.coveredThroughEventID = coveredThroughEventID
        self.summaryText = summaryText
        self.preservedPlan = preservedPlan
        self.artifactPaths = artifactPaths
        self.estimatedTokensBefore = estimatedTokensBefore
        self.estimatedTokensAfter = estimatedTokensAfter
    }

    private enum CodingKeys: String, CodingKey {
        case epochIndex, coveredThroughEventID, summaryText, preservedPlan
        case artifactPaths, estimatedTokensBefore, estimatedTokensAfter
    }
}

public struct TurnFailedEvent: Sendable, Codable, Hashable {
    public let domain: ErrorDomain
    public let category: TurnFailureCategory
    public let code: String
    public let message: String
    public let httpStatusCode: Int?
    public let isRetryable: Bool
    /// For external stateful drivers (ACP), records whether `session/prompt` was already
    /// transmitted to the remote session before failure (`nil` for stateless built-in/PureChat).
    public let remotePromptDispatched: Bool?

    public init(
        domain: ErrorDomain,
        category: TurnFailureCategory? = nil,
        code: String,
        message: String,
        httpStatusCode: Int? = nil,
        isRetryable: Bool? = nil,
        remotePromptDispatched: Bool? = nil
    ) {
        let resolvedCategory = category ?? TurnFailureCategory.inferred(fromCode: code, domain: domain)
        self.domain = domain
        self.category = resolvedCategory
        self.code = code
        self.message = message
        self.httpStatusCode = httpStatusCode
        self.isRetryable = isRetryable ?? resolvedCategory.isAutoRetryable
        self.remotePromptDispatched = remotePromptDispatched
    }

    private enum CodingKeys: String, CodingKey {
        case domain, category, code, message, httpStatusCode, isRetryable, remotePromptDispatched
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let domain = try container.decode(ErrorDomain.self, forKey: .domain)
        let code = try container.decode(String.self, forKey: .code)
        let message = try container.decode(String.self, forKey: .message)
        let category = try container.decodeIfPresent(TurnFailureCategory.self, forKey: .category)
            ?? TurnFailureCategory.inferred(fromCode: code, domain: domain)
        let httpStatusCode = try container.decodeIfPresent(Int.self, forKey: .httpStatusCode)
        let isRetryable = try container.decodeIfPresent(Bool.self, forKey: .isRetryable)
            ?? category.isAutoRetryable
        let remotePromptDispatched = try container.decodeIfPresent(Bool.self, forKey: .remotePromptDispatched)
        self.domain = domain
        self.category = category
        self.code = code
        self.message = message
        self.httpStatusCode = httpStatusCode
        self.isRetryable = isRetryable
        self.remotePromptDispatched = remotePromptDispatched
    }
}

public struct TurnCancelledEvent: Sendable, Codable, Hashable {
    public let reason: String
    /// For external stateful drivers (ACP), records whether `session/prompt` was already
    /// transmitted to the remote session before cancellation (`nil` for stateless built-in/PureChat).
    public let remotePromptDispatched: Bool?

    public init(reason: String, remotePromptDispatched: Bool? = nil) {
        self.reason = reason
        self.remotePromptDispatched = remotePromptDispatched
    }

    private enum CodingKeys: String, CodingKey {
        case reason, remotePromptDispatched
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.reason = try container.decode(String.self, forKey: .reason)
        self.remotePromptDispatched = try container.decodeIfPresent(Bool.self, forKey: .remotePromptDispatched)
    }
}

// MARK: - Tagged Event Payload & Envelope

public enum SessionEventType: String, Sendable, Codable, Hashable, CaseIterable {
    case userTurn
    case assistantTurn
    case toolCallBatch
    case toolResultBatch
    case planUpdated
    case runtimeSwitched
    case workspaceChanged
    case compactionEpoch
    case turnFailed
    case turnCancelled
}

public enum SessionEventPayload: Sendable, Hashable, Codable {
    case userTurn(UserTurnEvent)
    case assistantTurn(AssistantTurnEvent)
    case toolCallBatch(ToolCallBatchEvent)
    case toolResultBatch(ToolResultBatchEvent)
    case planUpdated(PlanUpdatedEvent)
    case runtimeSwitched(RuntimeSwitchedEvent)
    case workspaceChanged(WorkspaceChangedEvent)
    case compactionEpoch(CompactionEpochEvent)
    case turnFailed(TurnFailedEvent)
    case turnCancelled(TurnCancelledEvent)

    public var eventType: SessionEventType {
        switch self {
        case .userTurn: return .userTurn
        case .assistantTurn: return .assistantTurn
        case .toolCallBatch: return .toolCallBatch
        case .toolResultBatch: return .toolResultBatch
        case .planUpdated: return .planUpdated
        case .runtimeSwitched: return .runtimeSwitched
        case .workspaceChanged: return .workspaceChanged
        case .compactionEpoch: return .compactionEpoch
        case .turnFailed: return .turnFailed
        case .turnCancelled: return .turnCancelled
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case data
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(SessionEventType.self, forKey: .type)
        switch type {
        case .userTurn:
            self = .userTurn(try container.decode(UserTurnEvent.self, forKey: .data))
        case .assistantTurn:
            self = .assistantTurn(try container.decode(AssistantTurnEvent.self, forKey: .data))
        case .toolCallBatch:
            self = .toolCallBatch(try container.decode(ToolCallBatchEvent.self, forKey: .data))
        case .toolResultBatch:
            self = .toolResultBatch(try container.decode(ToolResultBatchEvent.self, forKey: .data))
        case .planUpdated:
            self = .planUpdated(try container.decode(PlanUpdatedEvent.self, forKey: .data))
        case .runtimeSwitched:
            self = .runtimeSwitched(try container.decode(RuntimeSwitchedEvent.self, forKey: .data))
        case .workspaceChanged:
            self = .workspaceChanged(try container.decode(WorkspaceChangedEvent.self, forKey: .data))
        case .compactionEpoch:
            self = .compactionEpoch(try container.decode(CompactionEpochEvent.self, forKey: .data))
        case .turnFailed:
            self = .turnFailed(try container.decode(TurnFailedEvent.self, forKey: .data))
        case .turnCancelled:
            self = .turnCancelled(try container.decode(TurnCancelledEvent.self, forKey: .data))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(eventType, forKey: .type)
        switch self {
        case .userTurn(let value):
            try container.encode(value, forKey: .data)
        case .assistantTurn(let value):
            try container.encode(value, forKey: .data)
        case .toolCallBatch(let value):
            try container.encode(value, forKey: .data)
        case .toolResultBatch(let value):
            try container.encode(value, forKey: .data)
        case .planUpdated(let value):
            try container.encode(value, forKey: .data)
        case .runtimeSwitched(let value):
            try container.encode(value, forKey: .data)
        case .workspaceChanged(let value):
            try container.encode(value, forKey: .data)
        case .compactionEpoch(let value):
            try container.encode(value, forKey: .data)
        case .turnFailed(let value):
            try container.encode(value, forKey: .data)
        case .turnCancelled(let value):
            try container.encode(value, forKey: .data)
        }
    }
}

public struct SessionEventEnvelope: ConversationTreeNode, Sendable, Codable, Hashable, Identifiable {
    public let sequence: Int64
    public let id: UUID
    public let parentID: UUID?
    public let sessionID: SessionID
    public let turnID: UUID?
    public let timestamp: Date
    public let payload: SessionEventPayload

    public init(
        sequence: Int64,
        id: UUID,
        parentID: UUID? = nil,
        sessionID: SessionID,
        turnID: UUID?,
        timestamp: Date,
        payload: SessionEventPayload
    ) {
        self.sequence = sequence
        self.id = id
        self.parentID = parentID
        self.sessionID = sessionID
        self.turnID = turnID
        self.timestamp = timestamp
        self.payload = payload
    }
}

// MARK: - Materialized Session Projection

public enum SessionStatus: Sendable, Codable, Hashable {
    case idle
    case running
    case paused
    case failed
    case cancelled
}

public struct SessionProjection: Sendable, Codable, Hashable, Identifiable {
    public var id: SessionID { sessionID }

    public let sessionID: SessionID
    public let title: String
    public let titleSource: SessionTitleSource
    public let createdAt: Date
    public let updatedAt: Date
    public let status: SessionStatus
    public let activeRuntimeID: RuntimeID?
    /// Bound workspace directory (`cwd`) for this session.
    public let workingDirectory: String
    /// Strongly-typed workspace ownership binding (`.isolated(ownerSessionID:)` or `.shared(workspaceID:)`).
    public let workspaceBinding: SessionWorkspaceBinding
    /// Agent orchestration driver owning this session (`.builtIn` or `.acp(profileID:)`).
    public let agentDriverID: AgentDriverID
    /// External ACP session identifier persisted for `session/load` recovery (`nil` for built-in driver).
    public let externalSessionID: String?
    public let latestSequence: Int64
    public let activeLeafID: UUID?
    public let turnCount: Int
    public let lastMessagePreview: String
    public let latestCompactionEpoch: Int
    public let totalInputTokens: Int
    public let totalOutputTokens: Int
    public let totalCachedInputTokens: Int
    /// Owning parent session ID when this projection represents a first-class subagent child session.
    public let parentSessionID: SessionID?
    /// Subagent role identifier (e.g. `"explore"`, `"general"`, `"plan"`) when `parentSessionID != nil`.
    public let subagentRole: String?

    public var hasTitle: Bool {
        titleSource != .untitled && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    public var isSubagent: Bool { parentSessionID != nil }
    public var isIsolatedSession: Bool { workspaceBinding.isIsolated }
    public var sharedWorkspaceID: String? { workspaceBinding.sharedWorkspaceID }
    public var isolatedOwnerSessionID: SessionID? { workspaceBinding.isolatedOwnerSessionID }
    public var ownsIsolatedDirectory: Bool { workspaceBinding.ownsIsolatedDirectory(for: sessionID) }

    public init(
        sessionID: SessionID,
        title: String,
        titleSource: SessionTitleSource? = nil,
        createdAt: Date,
        updatedAt: Date,
        status: SessionStatus = .idle,
        activeRuntimeID: RuntimeID? = nil,
        workingDirectory: String = WorkspaceStorageLayout.workspacesGuestRoot,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        agentDriverID: AgentDriverID = .builtIn,
        externalSessionID: String? = nil,
        latestSequence: Int64 = 0,
        activeLeafID: UUID? = nil,
        turnCount: Int = 0,
        lastMessagePreview: String = "",
        latestCompactionEpoch: Int = 0,
        totalInputTokens: Int = 0,
        totalOutputTokens: Int = 0,
        totalCachedInputTokens: Int = 0,
        parentSessionID: SessionID? = nil,
        subagentRole: String? = nil
    ) {
        self.sessionID = sessionID
        self.title = title
        self.titleSource = titleSource ?? (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .untitled : .user)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.status = status
        self.activeRuntimeID = activeRuntimeID
        self.workingDirectory = GuestPathResolver.normalizeLexicalAbsolutePath(workingDirectory)
        self.workspaceBinding = workspaceBinding
        self.agentDriverID = agentDriverID
        self.externalSessionID = externalSessionID
        self.latestSequence = latestSequence
        self.activeLeafID = activeLeafID
        self.turnCount = turnCount
        self.lastMessagePreview = lastMessagePreview
        self.latestCompactionEpoch = latestCompactionEpoch
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalCachedInputTokens = totalCachedInputTokens
        self.parentSessionID = parentSessionID
        self.subagentRole = subagentRole
    }

    /// Deterministic pure state-transition function used for incremental linear `append`,
    /// guaranteeing projection/log parity.
    public func applying(_ envelope: SessionEventEnvelope) -> SessionProjection {
        var nextStatus = status
        var nextRuntimeID = activeRuntimeID
        var nextWorkingDirectory = workingDirectory
        var nextTurnCount = turnCount
        var nextPreview = lastMessagePreview
        var nextCompactionEpoch = latestCompactionEpoch
        var nextInputTokens = totalInputTokens
        var nextOutputTokens = totalOutputTokens
        var nextCachedTokens = totalCachedInputTokens

        switch envelope.payload {
        case .userTurn(let event):
            nextTurnCount += 1
            nextStatus = .running
            let preview = Self.makePreview(event.text)
            if !preview.isEmpty {
                nextPreview = preview
            }

        case .assistantTurn(let event):
            if let usage = event.usage {
                nextInputTokens += max(0, usage.inputTokens)
                nextOutputTokens += max(0, usage.outputTokens)
                nextCachedTokens += max(0, usage.cachedInputTokens)
            }
            let preview = Self.makePreview(event.text)
            if !preview.isEmpty {
                nextPreview = preview
            }
            switch event.finishReason {
            case .stop, .maxTokens:
                nextStatus = event.toolCalls.isEmpty ? .idle : .running
            case .toolCalls:
                nextStatus = .running
            case .cancelled:
                nextStatus = .cancelled
            case .error:
                nextStatus = .failed
            }

        case .toolCallBatch:
            nextStatus = .running

        case .toolResultBatch:
            nextStatus = .running

        case .planUpdated:
            break

        case .runtimeSwitched(let event):
            nextRuntimeID = event.descriptor.id

        case .workspaceChanged(let event):
            nextWorkingDirectory = event.newDirectory

        case .compactionEpoch(let event):
            nextCompactionEpoch = max(nextCompactionEpoch, event.epochIndex)

        case .turnFailed:
            nextStatus = .failed

        case .turnCancelled:
            nextStatus = .cancelled
        }

        return SessionProjection(
            sessionID: sessionID,
            title: title,
            titleSource: titleSource,
            createdAt: createdAt,
            updatedAt: max(updatedAt, envelope.timestamp),
            status: nextStatus,
            activeRuntimeID: nextRuntimeID,
            workingDirectory: nextWorkingDirectory,
            workspaceBinding: workspaceBinding,
            agentDriverID: agentDriverID,
            externalSessionID: externalSessionID,
            latestSequence: max(latestSequence, envelope.sequence),
            activeLeafID: envelope.id,
            turnCount: nextTurnCount,
            lastMessagePreview: nextPreview,
            latestCompactionEpoch: nextCompactionEpoch,
            totalInputTokens: nextInputTokens,
            totalOutputTokens: nextOutputTokens,
            totalCachedInputTokens: nextCachedTokens,
            parentSessionID: parentSessionID,
            subagentRole: subagentRole
        )
    }

    /// Deterministically rebuilds branch-scoped projection metrics (`turnCount`, `lastMessagePreview`,
    /// `latestCompactionEpoch`, tokens, status) from the exact active root-to-leaf path while preserving
    /// session-level environment bindings (`activeRuntimeID` and `workingDirectory`).
    public static func rebuilding(
        from base: SessionProjection,
        activePath: [SessionEventEnvelope],
        latestSequence: Int64,
        activeLeafID: UUID?,
        updatedAt: Date? = nil,
        settleInFlightStatus: Bool
    ) -> SessionProjection {
        var nextStatus: SessionStatus = .idle
        var nextTurnCount = 0
        var nextPreview = ""
        var nextCompactionEpoch = 0
        var nextInputTokens = 0
        var nextOutputTokens = 0
        var nextCachedTokens = 0
        var latestTimestamp = updatedAt ?? base.updatedAt

        for envelope in activePath {
            latestTimestamp = max(latestTimestamp, envelope.timestamp)
            switch envelope.payload {
            case .userTurn(let event):
                nextTurnCount += 1
                nextStatus = .running
                let preview = Self.makePreview(event.text)
                if !preview.isEmpty {
                    nextPreview = preview
                }

            case .assistantTurn(let event):
                if let usage = event.usage {
                    nextInputTokens += max(0, usage.inputTokens)
                    nextOutputTokens += max(0, usage.outputTokens)
                    nextCachedTokens += max(0, usage.cachedInputTokens)
                }
                let preview = Self.makePreview(event.text)
                if !preview.isEmpty {
                    nextPreview = preview
                }
                switch event.finishReason {
                case .stop, .maxTokens:
                    nextStatus = event.toolCalls.isEmpty ? .idle : .running
                case .toolCalls:
                    nextStatus = .running
                case .cancelled:
                    nextStatus = .cancelled
                case .error:
                    nextStatus = .failed
                }

            case .toolCallBatch, .toolResultBatch:
                nextStatus = .running

            case .planUpdated, .runtimeSwitched, .workspaceChanged:
                break

            case .compactionEpoch(let event):
                nextCompactionEpoch = max(nextCompactionEpoch, event.epochIndex)

            case .turnFailed:
                nextStatus = .failed

            case .turnCancelled:
                nextStatus = .cancelled
            }
        }

        if settleInFlightStatus, nextStatus == .running {
            nextStatus = .idle
        }

        return SessionProjection(
            sessionID: base.sessionID,
            title: base.title,
            titleSource: base.titleSource,
            createdAt: base.createdAt,
            updatedAt: max(base.updatedAt, latestTimestamp),
            status: nextStatus,
            activeRuntimeID: base.activeRuntimeID,
            workingDirectory: base.workingDirectory,
            workspaceBinding: base.workspaceBinding,
            agentDriverID: base.agentDriverID,
            externalSessionID: base.externalSessionID,
            latestSequence: latestSequence,
            activeLeafID: activeLeafID,
            turnCount: nextTurnCount,
            lastMessagePreview: nextPreview,
            latestCompactionEpoch: nextCompactionEpoch,
            totalInputTokens: nextInputTokens,
            totalOutputTokens: nextOutputTokens,
            totalCachedInputTokens: nextCachedTokens,
            parentSessionID: base.parentSessionID,
            subagentRole: base.subagentRole
        )
    }

    private static func makePreview(_ text: String, limit: Int = 160) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: limit)
        return String(collapsed[..<idx]) + "…"
    }
}
