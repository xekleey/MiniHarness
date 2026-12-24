import Foundation
import MiniRuntimeSPI

// MARK: - Orchestrator State & Snapshots

public enum OrchestratorPhase: Sendable, Equatable, Hashable {
    case idle
    case running(turnID: UUID, stepIndex: Int)
    case retrying(turnID: UUID, stepIndex: Int, retry: RetryStatus)
    case executingTools(turnID: UUID, stepIndex: Int)
    case stopping(turnID: UUID?)
    case paused(turnID: UUID?, reason: String)
    case failed(turnID: UUID?, failure: TurnFailedEvent)
    case cancelled(turnID: UUID?, reason: String)

    public var isExecuting: Bool {
        switch self {
        case .running, .retrying, .executingTools:
            return true
        case .idle, .stopping, .paused, .failed, .cancelled:
            return false
        }
    }

    public var isStopping: Bool {
        if case .stopping = self { return true }
        return false
    }

    public var isBusy: Bool {
        isExecuting || isStopping
    }

    public var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    public var activeTurnID: UUID? {
        switch self {
        case .running(let turnID, _),
             .retrying(let turnID, _, _),
             .executingTools(let turnID, _):
            return turnID
        case .stopping(let turnID),
             .paused(let turnID, _),
             .failed(let turnID, _),
             .cancelled(let turnID, _):
            return turnID
        case .idle:
            return nil
        }
    }
}

/// Single source of truth for a tool call's live or persisted execution lifecycle.
public enum ToolExecutionState: Sendable, Equatable, Hashable {
    /// Queued in a batch or stream and waiting for execution to start.
    case queued
    /// Actively streaming arguments or executing right now.
    case running
    /// Finished executing with a terminal result record.
    case completed(ToolResultRecord)
}

/// Immutable live LLM streaming snapshot for UI projection layers.
/// Exists strictly while the model is streaming tokens or tool-call arguments for a step.
public struct StreamingTurnState: Sendable, Equatable, Hashable {
    public let turnID: UUID
    public let stepIndex: Int
    public let accumulatedText: String
    public let accumulatedReasoning: String
    public let reasoningStartedAt: Date?
    public let reasoningDurationMilliseconds: Int64?
    public let activeToolCalls: [ToolCallRecord]
    public let toolStates: [String: ToolExecutionState]
    public let latestUsage: TokenUsage?

    public init(
        turnID: UUID,
        stepIndex: Int,
        accumulatedText: String = "",
        accumulatedReasoning: String = "",
        reasoningStartedAt: Date? = nil,
        reasoningDurationMilliseconds: Int64? = nil,
        activeToolCalls: [ToolCallRecord] = [],
        toolStates: [String: ToolExecutionState] = [:],
        latestUsage: TokenUsage? = nil
    ) {
        self.turnID = turnID
        self.stepIndex = stepIndex
        self.accumulatedText = accumulatedText
        self.accumulatedReasoning = accumulatedReasoning
        self.reasoningStartedAt = reasoningStartedAt
        self.reasoningDurationMilliseconds = reasoningDurationMilliseconds
        self.activeToolCalls = activeToolCalls
        self.toolStates = toolStates
        self.latestUsage = latestUsage
    }
}

/// Cumulative KV-Cache prefix stability and token hit-rate telemetry for a session.
public struct SessionCacheMetrics: Sendable, Equatable, Hashable, Codable {
    public let totalSteps: Int
    public let prefixStableSteps: Int
    public let prefixInvalidations: Int
    public let totalInputTokens: Int
    public let totalCachedInputTokens: Int
    public let totalOutputTokens: Int
    public let compactionCount: Int

    public static let zero = SessionCacheMetrics()

    public init(
        totalSteps: Int = 0,
        prefixStableSteps: Int = 0,
        prefixInvalidations: Int = 0,
        totalInputTokens: Int = 0,
        totalCachedInputTokens: Int = 0,
        totalOutputTokens: Int = 0,
        compactionCount: Int = 0
    ) {
        self.totalSteps = max(0, totalSteps)
        self.prefixStableSteps = max(0, prefixStableSteps)
        self.prefixInvalidations = max(0, prefixInvalidations)
        self.totalInputTokens = max(0, totalInputTokens)
        self.totalCachedInputTokens = max(0, totalCachedInputTokens)
        self.totalOutputTokens = max(0, totalOutputTokens)
        self.compactionCount = max(0, compactionCount)
    }

    /// Fraction of assembled steps whose static prefix SHA-256 matched the preceding step.
    public var prefixStabilityRatio: Double {
        guard totalSteps > 0 else { return 1.0 }
        return Double(prefixStableSteps) / Double(totalSteps)
    }

    /// Fraction of total input tokens served from provider KV cache (`cachedInputTokens / inputTokens`).
    public var tokenCacheHitRate: Double {
        guard totalInputTokens > 0 else { return 0.0 }
        return min(1.0, Double(totalCachedInputTokens) / Double(totalInputTokens))
    }
}

/// Immutable state snapshot broadcast via `StateBroadcaster` to all subscribers.
public struct OrchestratorSnapshot: Sendable, Equatable {
    public let sessionID: SessionID
    public let phase: OrchestratorPhase
    public let workingDirectory: String
    public let queuedPrompts: [QueuedPrompt]
    public let isQueueHeld: Bool
    public let epochIndex: Int
    public let lastStaticPrefixFingerprint: String?
    public let streaming: StreamingTurnState?
    public let activePlan: SessionPlan?
    public let projection: SessionProjection?
    public let cacheMetrics: SessionCacheMetrics
    public let externalSessionState: ACPSessionState?
    public let liveToolStates: [String: ToolExecutionState]

    public var queuedPromptCount: Int {
        queuedPrompts.count
    }

    /// True while a turn is executing or pending prompts are actively scheduled to drain next.
    /// False when pending prompts are held after a failure, user stop, or step-boundary pause.
    public var hasActiveExecutionOrDrain: Bool {
        phase.isBusy || (!queuedPrompts.isEmpty && !isQueueHeld && !phase.isPaused)
    }

    public init(
        sessionID: SessionID,
        phase: OrchestratorPhase = .idle,
        workingDirectory: String = RuntimeSessionContext.defaultWorkingDirectory,
        queuedPrompts: [QueuedPrompt] = [],
        isQueueHeld: Bool = false,
        epochIndex: Int = 0,
        lastStaticPrefixFingerprint: String? = nil,
        streaming: StreamingTurnState? = nil,
        activePlan: SessionPlan? = nil,
        projection: SessionProjection? = nil,
        cacheMetrics: SessionCacheMetrics = .zero,
        externalSessionState: ACPSessionState? = nil,
        liveToolStates: [String: ToolExecutionState] = [:]
    ) {
        self.sessionID = sessionID
        self.phase = phase
        self.workingDirectory = workingDirectory
        self.queuedPrompts = queuedPrompts
        self.isQueueHeld = isQueueHeld
        self.epochIndex = epochIndex
        self.lastStaticPrefixFingerprint = lastStaticPrefixFingerprint
        self.streaming = streaming
        self.activePlan = activePlan
        self.projection = projection
        self.cacheMetrics = cacheMetrics
        self.externalSessionState = externalSessionState
        self.liveToolStates = liveToolStates
    }
}

// MARK: - Turn Summary

public struct TurnRunSummary: Sendable, Equatable {
    public let turnID: UUID
    public let stepsExecuted: Int
    public let finalText: String
    public let finalReasoning: String?
    public let finalFinishReason: AssistantFinishReason
    public let staticPrefixFingerprints: [String]
    public let compactionEvents: [CompactionEpochEvent]
    public let totalUsage: TokenUsage
    public let latestSequence: Int64

    public init(
        turnID: UUID,
        stepsExecuted: Int,
        finalText: String,
        finalReasoning: String?,
        finalFinishReason: AssistantFinishReason,
        staticPrefixFingerprints: [String],
        compactionEvents: [CompactionEpochEvent],
        totalUsage: TokenUsage,
        latestSequence: Int64
    ) {
        self.turnID = turnID
        self.stepsExecuted = stepsExecuted
        self.finalText = finalText
        self.finalReasoning = finalReasoning
        self.finalFinishReason = finalFinishReason
        self.staticPrefixFingerprints = staticPrefixFingerprints
        self.compactionEvents = compactionEvents
        self.totalUsage = totalUsage
        self.latestSequence = latestSequence
    }
}

// MARK: - Configuration & Errors

public struct AgentOrchestratorConfiguration: Sendable, Equatable {
    /// Optional hard cap on LLM/tool steps per turn. `nil` (default) allows interactive turns to run
    /// without an arbitrary step cap, relying on `ToolLoopDetector` and user cancellation instead.
    public let maxStepsPerTurn: Int?
    public let maxQueuedPrompts: Int
    public let baseSystemPrompt: String
    public let modelID: String?
    public let maxOutputTokens: Int?
    public let temperature: Double?
    public let reasoning: LLMReasoningDirective
    public let defaultWorkingDirectory: String

    public init(
        maxStepsPerTurn: Int? = nil,
        maxQueuedPrompts: Int = 32,
        baseSystemPrompt: String = AgentOrchestratorConfiguration.defaultSystemPrompt,
        modelID: String? = nil,
        maxOutputTokens: Int? = nil,
        temperature: Double? = nil,
        reasoning: LLMReasoningDirective = .disabled,
        defaultWorkingDirectory: String = RuntimeSessionContext.defaultWorkingDirectory
    ) {
        self.maxStepsPerTurn = maxStepsPerTurn.map { max(1, $0) }
        self.maxQueuedPrompts = max(1, maxQueuedPrompts)
        self.baseSystemPrompt = baseSystemPrompt
        self.modelID = modelID
        self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature
        self.reasoning = reasoning
        self.defaultWorkingDirectory = defaultWorkingDirectory
    }

    public static let defaultSystemPrompt = """
    You are MiniHarness, an engineering AI agent operating inside the active session workspace.
    Use the registered tools to inspect files, modify workspace artifacts safely, run commands, and maintain structured task plans.
    When beneficial for multi-part research, planning, or self-contained implementation tasks, delegate to `subagent` (`explore` for read-only search, `plan` for read-only architecture design, `general` for file/shell work). You may emit multiple `subagent` calls in parallel in a single turn and pass `resume_id` to continue an existing subagent.
    Always read existing files before editing them, respect safety guardrails, and report concise verified results.
    """
}

public enum OrchestratorError: Error, Sendable, Equatable, LocalizedError {
    case emptyPrompt
    case promptQueueFull(limit: Int)
    case sessionNotFound(SessionID)
    case eventNotFound(UUID)
    case invalidOperationTarget(reason: String)
    case notIdleForMutation(operation: String, currentPhase: OrchestratorPhase)

    public var errorDescription: String? {
        switch self {
        case .emptyPrompt:
            return "User prompt text must not be empty."
        case .promptQueueFull(let limit):
            return "Prompt queue has reached its capacity limit (\(limit))."
        case .sessionNotFound(let id):
            return "Session '\(id)' does not exist in SessionStore."
        case .eventNotFound(let id):
            return "Event '\(id.uuidString.lowercased())' does not exist in this session."
        case .invalidOperationTarget(let reason):
            return reason
        case .notIdleForMutation(let operation, let phase):
            return "Cannot perform '\(operation)' while orchestrator is active (phase: \(phase)). Cancel or wait for idle first."
        }
    }
}
