import Foundation
import MiniRuntimeSPI

// MARK: - Pure Chat Domain Models (Zero Agent / Linux Runtime Dependencies)

public struct PureChatID: Sendable, Hashable, Codable, CustomStringConvertible {
    public let rawValue: UUID

    public init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public init?(uuidString: String) {
        guard let uuid = UUID(uuidString: uuidString) else {
            return nil
        }
        self.rawValue = uuid
    }

    public var uuidString: String { rawValue.uuidString.lowercased() }
    public var description: String { uuidString }
}

public enum PureChatRole: String, Sendable, Codable, Hashable {
    case user
    case assistant
    case tool
    case turnStatus
}

/// First-class persisted turn outcome attached to a PureChat conversation tree node
/// so failures and user cancellations survive reopen and support branch-native retry.
public enum PureChatTurnStatus: Sendable, Codable, Hashable {
    case failed(TurnFailedEvent)
    case cancelled(TurnCancelledEvent)

    private enum CodingKeys: String, CodingKey {
        case kind, failed, cancelled
    }

    private enum Kind: String, Codable {
        case failed
        case cancelled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .failed:
            self = .failed(try container.decode(TurnFailedEvent.self, forKey: .failed))
        case .cancelled:
            self = .cancelled(try container.decode(TurnCancelledEvent.self, forKey: .cancelled))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .failed(let event):
            try container.encode(Kind.failed, forKey: .kind)
            try container.encode(event, forKey: .failed)
        case .cancelled(let event):
            try container.encode(Kind.cancelled, forKey: .kind)
            try container.encode(event, forKey: .cancelled)
        }
    }
}

public enum PureChatStatus: String, Sendable, Codable, Hashable {
    case idle
    case running
    case failed
    case cancelled
}

public struct PureChatSummary: Sendable, Codable, Hashable, Identifiable {
    public let id: PureChatID
    public let title: String
    public let titleSource: SessionTitleSource
    public let createdAt: Date
    public let updatedAt: Date
    public let status: PureChatStatus
    public let latestSequence: Int64
    public let activeLeafID: UUID?
    public let turnCount: Int
    public let lastMessagePreview: String
    public let totalInputTokens: Int
    public let totalOutputTokens: Int
    public let totalCachedInputTokens: Int
    public let systemPrompt: String?

    public var hasTitle: Bool {
        titleSource != .untitled && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public init(
        id: PureChatID,
        title: String,
        titleSource: SessionTitleSource? = nil,
        createdAt: Date,
        updatedAt: Date,
        status: PureChatStatus = .idle,
        latestSequence: Int64 = 0,
        activeLeafID: UUID? = nil,
        turnCount: Int = 0,
        lastMessagePreview: String = "",
        totalInputTokens: Int = 0,
        totalOutputTokens: Int = 0,
        totalCachedInputTokens: Int = 0,
        systemPrompt: String? = nil
    ) {
        self.id = id
        self.title = title
        self.titleSource = titleSource ?? (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .untitled : .user)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.status = status
        self.latestSequence = latestSequence
        self.activeLeafID = activeLeafID
        self.turnCount = turnCount
        self.lastMessagePreview = lastMessagePreview
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalCachedInputTokens = totalCachedInputTokens
        self.systemPrompt = systemPrompt
    }

    public static func makePreview(_ text: String, attachments: [AttachmentDescriptor] = [], limit: Int = 160) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let effective: String
        if !collapsed.isEmpty {
            effective = collapsed
        } else if let first = attachments.first {
            let tag = first.kind == .image ? "[Image]" : "[File]"
            let extra = attachments.count > 1 ? " (+\(attachments.count - 1))" : ""
            effective = "\(tag) \(first.filename)\(extra)"
        } else {
            return ""
        }
        guard effective.count > limit else { return effective }
        let idx = effective.index(effective.startIndex, offsetBy: limit)
        return String(effective[..<idx]) + "…"
    }
}

public struct PureChatMessage: ConversationTreeNode, Sendable, Codable, Hashable, Identifiable {
    public let id: UUID
    public let parentID: UUID?
    public let chatID: PureChatID
    public let sequence: Int64
    public let role: PureChatRole
    public let text: String
    public let attachments: [AttachmentDescriptor]
    public let reasoningBlocks: [LLMReasoningBlock]
    public let toolCalls: [ToolCallRecord]
    public let toolResults: [ToolResultRecord]
    public let usage: TokenUsage?
    public let modelID: String?
    public let finishReason: AssistantFinishReason?
    public let turnStatus: PureChatTurnStatus?
    public let timestamp: Date

    /// Joined visible reasoning text across all `.thought` blocks (for UI display & previews).
    public var reasoning: String? {
        LLMReasoningBlock.joinedVisibleText(from: reasoningBlocks)
    }

    public init(
        id: UUID = UUID(),
        parentID: UUID? = nil,
        chatID: PureChatID,
        sequence: Int64,
        role: PureChatRole,
        text: String,
        attachments: [AttachmentDescriptor] = [],
        reasoningBlocks: [LLMReasoningBlock] = [],
        toolCalls: [ToolCallRecord] = [],
        toolResults: [ToolResultRecord] = [],
        usage: TokenUsage? = nil,
        modelID: String? = nil,
        finishReason: AssistantFinishReason? = nil,
        turnStatus: PureChatTurnStatus? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.parentID = parentID
        self.chatID = chatID
        self.sequence = sequence
        self.role = role
        self.text = text
        self.attachments = attachments
        self.reasoningBlocks = reasoningBlocks
        self.toolCalls = toolCalls
        self.toolResults = toolResults
        self.usage = usage
        self.modelID = modelID
        self.finishReason = finishReason
        self.turnStatus = turnStatus
        self.timestamp = timestamp
    }
}

public enum PureChatPhase: Sendable, Equatable, Hashable {
    case idle
    case running(turnID: UUID)
    case retrying(turnID: UUID, retry: RetryStatus)
    case executingTools(turnID: UUID, stepIndex: Int, activeToolCalls: [ToolCallRecord])
    case stopping(turnID: UUID?)
    case failed(turnID: UUID?, failure: TurnFailedEvent)
    case cancelled(turnID: UUID?, reason: String)

    public var isExecuting: Bool {
        switch self {
        case .running, .retrying, .executingTools: return true
        case .idle, .stopping, .failed, .cancelled: return false
        }
    }

    public var isStopping: Bool {
        if case .stopping = self { return true }
        return false
    }

    public var isBusy: Bool {
        isExecuting || isStopping
    }
}

public struct PureChatStreamingState: Sendable, Equatable, Hashable {
    public let turnID: UUID
    /// Parent message ID that this streaming assistant reply attaches to (`nil` for linear tail).
    public let parentMessageID: UUID?
    public let accumulatedText: String
    public let accumulatedReasoning: String
    public let accumulatedToolCalls: [ToolCallRecord]
    public let toolStates: [String: ToolExecutionState]
    public let latestUsage: TokenUsage?

    public init(
        turnID: UUID,
        parentMessageID: UUID? = nil,
        accumulatedText: String = "",
        accumulatedReasoning: String = "",
        accumulatedToolCalls: [ToolCallRecord] = [],
        toolStates: [String: ToolExecutionState] = [:],
        latestUsage: TokenUsage? = nil
    ) {
        self.turnID = turnID
        self.parentMessageID = parentMessageID
        self.accumulatedText = accumulatedText
        self.accumulatedReasoning = accumulatedReasoning
        self.accumulatedToolCalls = accumulatedToolCalls
        self.toolStates = toolStates
        self.latestUsage = latestUsage
    }
}

public struct PureChatSnapshot: Sendable, Equatable {
    public let chatID: PureChatID
    public let phase: PureChatPhase
    public let queuedPrompts: [QueuedPrompt]
    public let isQueueHeld: Bool
    public let streaming: PureChatStreamingState?
    public let summary: PureChatSummary?
    public let cacheMetrics: SessionCacheMetrics
    public let liveToolStates: [String: ToolExecutionState]

    public var queuedPromptCount: Int {
        queuedPrompts.count
    }

    public var hasActiveExecutionOrDrain: Bool {
        phase.isBusy || (!queuedPrompts.isEmpty && !isQueueHeld)
    }

    public init(
        chatID: PureChatID,
        phase: PureChatPhase = .idle,
        queuedPrompts: [QueuedPrompt] = [],
        isQueueHeld: Bool = false,
        streaming: PureChatStreamingState? = nil,
        summary: PureChatSummary? = nil,
        cacheMetrics: SessionCacheMetrics = .zero,
        liveToolStates: [String: ToolExecutionState] = [:]
    ) {
        self.chatID = chatID
        self.phase = phase
        self.queuedPrompts = queuedPrompts
        self.isQueueHeld = isQueueHeld
        self.streaming = streaming
        self.summary = summary
        self.cacheMetrics = cacheMetrics
        self.liveToolStates = liveToolStates
    }
}

public struct PureChatTurnSummary: Sendable, Equatable {
    public let turnID: UUID
    public let finalText: String
    public let finalReasoning: String?
    public let finishReason: AssistantFinishReason
    public let usage: TokenUsage
    public let latestSequence: Int64

    public init(
        turnID: UUID,
        finalText: String,
        finalReasoning: String?,
        finishReason: AssistantFinishReason,
        usage: TokenUsage,
        latestSequence: Int64
    ) {
        self.turnID = turnID
        self.finalText = finalText
        self.finalReasoning = finalReasoning
        self.finishReason = finishReason
        self.usage = usage
        self.latestSequence = latestSequence
    }
}

public struct PureChatEngineConfiguration: Sendable, Equatable {
    public let baseSystemPrompt: String
    public let modelID: String?
    public let maxOutputTokens: Int?
    public let temperature: Double?
    public let reasoning: LLMReasoningDirective
    public let enablePromptCaching: Bool
    public let contextWindowTokens: Int
    /// Optional cap on tool steps per turn (`nil` = unlimited, bounded by loop detector / cancellation).
    public let maxToolSteps: Int?
    public let maxQueuedPrompts: Int

    public static let defaultSystemPrompt = """
    You are a helpful, accurate, and concise AI assistant.
    """

    public init(
        baseSystemPrompt: String = PureChatEngineConfiguration.defaultSystemPrompt,
        modelID: String? = nil,
        maxOutputTokens: Int? = nil,
        temperature: Double? = nil,
        reasoning: LLMReasoningDirective = .disabled,
        enablePromptCaching: Bool = true,
        contextWindowTokens: Int = 128_000,
        maxToolSteps: Int? = nil,
        maxQueuedPrompts: Int = 32
    ) {
        self.baseSystemPrompt = baseSystemPrompt
        self.modelID = modelID
        self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature
        self.reasoning = reasoning
        self.enablePromptCaching = enablePromptCaching
        self.contextWindowTokens = max(1_024, contextWindowTokens)
        self.maxToolSteps = maxToolSteps.map { max(1, $0) }
        self.maxQueuedPrompts = max(1, maxQueuedPrompts)
    }
}

/// Pure-Swift remote tool execution contract injected into `PureChatEngine`.
/// Keeps `PureChatEngine` 100% decoupled from `ExecutionRuntime`, local filesystems, and stdio processes.
public protocol PureChatToolExecutor: Sendable {
    func availableToolDefinitions() async -> [ToolDefinition]
    func execute(
        calls: [ToolCallRecord],
        chatID: PureChatID,
        turnID: UUID,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void
    ) async throws -> [ToolResultRecord]
    func executeWithClosure(
        calls: [ToolCallRecord],
        chatID: PureChatID,
        turnID: UUID,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void,
        onToolStateChanged: (@Sendable (String, ToolExecutionState) async -> Void)?
    ) async -> ToolBatchExecutionResult
}

public extension PureChatToolExecutor {
    func executeWithClosure(
        calls: [ToolCallRecord],
        chatID: PureChatID,
        turnID: UUID,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void
    ) async -> ToolBatchExecutionResult {
        await executeWithClosure(
            calls: calls,
            chatID: chatID,
            turnID: turnID,
            emitProgress: emitProgress,
            onToolStateChanged: nil
        )
    }

    func executeWithClosure(
        calls: [ToolCallRecord],
        chatID: PureChatID,
        turnID: UUID,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void,
        onToolStateChanged: (@Sendable (String, ToolExecutionState) async -> Void)?
    ) async -> ToolBatchExecutionResult {
        do {
            let records = try await execute(
                calls: calls,
                chatID: chatID,
                turnID: turnID,
                emitProgress: emitProgress
            )
            return ToolBatchExecutionResult(
                outcomes: records.map { ToolExecutionOutcome(result: $0) },
                termination: .completed
            )
        } catch is CancellationError {
            let cancelled = calls.map { call in
                ToolExecutionOutcome(
                    result: ToolResultRecord(
                        callID: call.callID,
                        toolName: call.toolName,
                        output: "[Cancelled by user]",
                        isError: false,
                        errorCode: "tool_cancelled",
                        offloadedPath: nil,
                        durationMilliseconds: 0
                    )
                )
            }
            return ToolBatchExecutionResult(outcomes: cancelled, termination: .cancelled)
        } catch {
            let aborted = calls.map { call in
                ToolExecutionOutcome(
                    result: ToolResultRecord(
                        callID: call.callID,
                        toolName: call.toolName,
                        output: "[Aborted due to turn error]",
                        isError: true,
                        errorCode: "tool_aborted",
                        offloadedPath: nil,
                        durationMilliseconds: 0
                    )
                )
            }
            return ToolBatchExecutionResult(outcomes: aborted, termination: .failed(error))
        }
    }
}

public enum PureChatError: Error, Sendable, Equatable, LocalizedError {
    case emptyPrompt
    case promptQueueFull(limit: Int)
    case chatNotFound(PureChatID)
    case chatAlreadyExists(PureChatID)
    case messageNotFound(UUID)
    case invalidParentMessage(UUID)
    case invalidOperationTarget(reason: String)
    case notIdleForMutation(operation: String)
    case storeClosed
    case sqliteError(operation: String, code: Int32, message: String)
    case walModeNotEnabled(actualMode: String)

    public var errorDescription: String? {
        switch self {
        case .emptyPrompt:
            return "Message text must not be empty."
        case .promptQueueFull(let limit):
            return "Prompt queue has reached its capacity limit (\(limit))."
        case .chatNotFound(let id):
            return "Chat '\(id)' does not exist."
        case .chatAlreadyExists(let id):
            return "Chat '\(id)' already exists."
        case .messageNotFound(let id):
            return "Message '\(id.uuidString.lowercased())' does not exist in this chat."
        case .invalidParentMessage(let id):
            return "Parent message '\(id.uuidString.lowercased())' does not exist in this chat."
        case .invalidOperationTarget(let reason):
            return reason
        case .notIdleForMutation(let operation):
            return "Cannot perform '\(operation)' while a reply is currently generating."
        case .storeClosed:
            return "PureChatStore has already been closed."
        case .sqliteError(let op, let code, let message):
            return "PureChatStore SQLite error during \(op) (code \(code)): \(message)"
        case .walModeNotEnabled(let actualMode):
            return "PureChatStore requires SQLite WAL mode (got '\(actualMode)')."
        }
    }
}
