import Foundation
import MiniRuntimeSPI

// MARK: - Subagent Execution Status & Live Snapshot

public enum SubagentExecutionStatus: String, Sendable, Codable, Equatable, Hashable {
    case queued
    case running
    case completed
    case maxStepsReached
    case loopCircuitBreaker
    case failed
    case cancelled

    public var isActive: Bool {
        switch self {
        case .queued, .running:
            return true
        case .completed, .maxStepsReached, .loopCircuitBreaker, .failed, .cancelled:
            return false
        }
    }

    public var isTerminalError: Bool {
        self == .failed
    }
}

/// Immutable live & completed telemetry snapshot for a single subagent tool invocation.
/// Broadcast via `SubagentCoordinator` and consumed directly by UI live progress channels.
public struct SubagentRunSnapshot: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { parentCallID }

    public let childSessionID: SessionID
    public let parentSessionID: SessionID
    public let parentTurnID: UUID?
    public let parentCallID: String
    public let role: SubagentRole
    public let title: String
    public let modelID: String
    public let status: SubagentExecutionStatus
    public let stepsCompleted: Int
    public let maxSteps: Int
    public let activeToolName: String?
    public let activeToolSummary: String?
    public let totalInputTokens: Int
    public let totalOutputTokens: Int
    public let totalCachedInputTokens: Int
    public let startedAt: Date
    public let finishedAt: Date?
    public let resumedCount: Int
    public let errorMessage: String?

    public var totalTokens: Int {
        totalInputTokens + totalOutputTokens
    }

    public init(
        childSessionID: SessionID,
        parentSessionID: SessionID,
        parentTurnID: UUID?,
        parentCallID: String,
        role: SubagentRole,
        title: String,
        modelID: String,
        status: SubagentExecutionStatus,
        stepsCompleted: Int = 0,
        maxSteps: Int,
        activeToolName: String? = nil,
        activeToolSummary: String? = nil,
        totalInputTokens: Int = 0,
        totalOutputTokens: Int = 0,
        totalCachedInputTokens: Int = 0,
        startedAt: Date = Date(),
        finishedAt: Date? = nil,
        resumedCount: Int = 0,
        errorMessage: String? = nil
    ) {
        self.childSessionID = childSessionID
        self.parentSessionID = parentSessionID
        self.parentTurnID = parentTurnID
        self.parentCallID = parentCallID
        self.role = role
        self.title = title
        self.modelID = modelID
        self.status = status
        self.stepsCompleted = max(0, stepsCompleted)
        self.maxSteps = max(1, maxSteps)
        self.activeToolName = activeToolName
        self.activeToolSummary = activeToolSummary
        self.totalInputTokens = max(0, totalInputTokens)
        self.totalOutputTokens = max(0, totalOutputTokens)
        self.totalCachedInputTokens = max(0, totalCachedInputTokens)
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.resumedCount = max(0, resumedCount)
        self.errorMessage = errorMessage
    }
}

/// Structured result returned by `SubagentCoordinator.run(...)` to `SubagentTool`.
public struct SubagentRunResult: Sendable, Equatable, Hashable {
    public let childSessionID: SessionID
    public let role: SubagentRole
    public let modelID: String
    public let summary: String
    public let stepsUsed: Int
    public let usage: TokenUsage
    public let status: SubagentExecutionStatus
    public let allowedTools: [String]
    public let isError: Bool
    public let errorCode: String?
    public let wasResumed: Bool

    public var totalTokens: Int {
        usage.inputTokens + usage.outputTokens
    }

    public init(
        childSessionID: SessionID,
        role: SubagentRole,
        modelID: String,
        summary: String,
        stepsUsed: Int,
        usage: TokenUsage,
        status: SubagentExecutionStatus,
        allowedTools: [String],
        isError: Bool = false,
        errorCode: String? = nil,
        wasResumed: Bool = false
    ) {
        self.childSessionID = childSessionID
        self.role = role
        self.modelID = modelID
        self.summary = summary
        self.stepsUsed = stepsUsed
        self.usage = usage
        self.status = status
        self.allowedTools = allowedTools
        self.isError = isError
        self.errorCode = errorCode
        self.wasResumed = wasResumed
    }
}

// MARK: - Durable ToolResultRecord Metadata Keys

public enum SubagentMetadataKey {
    public static let subagentID = "subagent_id"
    public static let role = "role"
    public static let modelID = "model_id"
    public static let status = "status"
    public static let stepsUsed = "steps_used"
    public static let inputTokens = "input_tokens"
    public static let outputTokens = "output_tokens"
    public static let cachedInputTokens = "cached_input_tokens"
    public static let resumed = "resumed"
}
