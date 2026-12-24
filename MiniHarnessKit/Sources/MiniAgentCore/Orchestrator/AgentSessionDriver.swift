import Foundation
import MiniRuntimeSPI

/// Coarse, orthogonal capability flags declared by an `AgentSessionDriver`.
/// UI and view models gate controls directly on these capabilities instead of downcasting
/// to concrete driver implementations.
public struct AgentDriverCapabilities: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Driver uses MiniHarness's built-in LLM provider, context window/compaction, reasoning settings & local MCP.
    public static let managesLocalLLMConfig         = Self(rawValue: 1 << 0)
    /// Driver supports editing, regenerating, branch switching, and forking persisted conversation turns.
    public static let supportsConversationBranching = Self(rawValue: 1 << 1)
    /// Driver supports pausing cleanly at a step boundary and resuming across iOS background suspension.
    public static let supportsStepPauseResume       = Self(rawValue: 1 << 2)
    /// Driver manages session configuration, context usage, and commands via an external agent protocol (e.g. ACP).
    public static let managesExternalSessionConfig  = Self(rawValue: 1 << 3)
    /// Driver supports mid-turn steering injection between tool steps without resetting the active turn.
    public static let supportsMidTurnSteering       = Self(rawValue: 1 << 4)

    public static let builtInAll: Self = [
        .managesLocalLLMConfig,
        .supportsConversationBranching,
        .supportsStepPauseResume,
        .supportsMidTurnSteering,
    ]

    public static let externalACP: Self = [.managesExternalSessionConfig]
}

/// Unified session orchestration driver protocol decoupling presentation and container layers
/// from the concrete Agent execution engine (`AgentOrchestrator` built-in vs. `DirectACPAgentDriver`
/// vs. future remote daemon drivers).
public protocol AgentSessionDriver: AnyObject, Sendable {
    nonisolated var sessionID: SessionID { get }
    nonisolated var driverID: AgentDriverID { get }
    nonisolated var runtimeID: RuntimeID { get }
    nonisolated var capabilities: AgentDriverCapabilities { get }
    nonisolated var currentSnapshot: OrchestratorSnapshot { get }

    nonisolated func subscribeState(
        bufferingPolicy: AsyncStream<OrchestratorSnapshot>.Continuation.BufferingPolicy
    ) -> AsyncStream<OrchestratorSnapshot>

    @discardableResult
    func syncFromStore() async throws -> OrchestratorSnapshot

    @discardableResult
    func enqueuePrompt(
        _ text: String,
        attachments: [AttachmentDescriptor],
        mode: PromptDispatchMode
    ) async throws -> UUID

    @discardableResult
    func runPrompt(
        _ text: String,
        attachments: [AttachmentDescriptor],
        mode: PromptDispatchMode
    ) async throws -> TurnRunSummary

    @discardableResult
    func promoteQueuedPromptToSteer(id: UUID) async -> Bool

    @discardableResult
    func removeQueuedPrompt(id: UUID) async -> QueuedPrompt?

    func resumeQueuedPrompts() async

    @discardableResult
    func clearQueuedPrompts() async -> [QueuedPrompt]

    func cancelCurrentTurn(reason: String, clearQueue: Bool) async

    /// Recovers a failed or cancelled turn from its terminal status event (`fromStatusEventID`).
    /// - Built-in orchestrators atomically prune the terminal status leaf (and any incomplete
    ///   text-only assistant leaf from that failed step) and resume directly from the preceding
    ///   healthy frontier without duplicating `.userTurn`, discarding completed tools, or creating error branches.
    /// - External ACP drivers prune the terminal status leaf and re-dispatch the original prompt
    ///   strictly when the remote prompt had not yet been transmitted (or after session reset).
    @discardableResult
    func retryTurn(fromStatusEventID: UUID) async throws -> TurnRunSummary

    /// Continues generation from an interrupted, cancelled, or `maxTokens`-truncated turn leaf
    /// (`fromEventID` may be either the terminal status leaf or the truncated `.assistantTurn` leaf)
    /// without persisting a fake `.userTurn`.
    @discardableResult
    func continueTurn(fromEventID: UUID) async throws -> TurnRunSummary

    /// Optionally warms up session state (e.g., handshaking with an external ACP subprocess)
    /// so models, modes, and slash commands are available before the user sends a prompt.
    func prepareSession() async

    /// Cleanly disconnects transient client resources (e.g. closing an external stdio subprocess)
    /// without deleting persisted session history.
    func disconnect() async

    @discardableResult
    func setWorkingDirectory(_ newDirectory: String) async throws -> OrchestratorSnapshot
}

public extension AgentSessionDriver {
    nonisolated func subscribeState() -> AsyncStream<OrchestratorSnapshot> {
        subscribeState(bufferingPolicy: .bufferingNewest(64))
    }

    @discardableResult
    func enqueuePrompt(
        _ text: String,
        attachments: [AttachmentDescriptor] = [],
        mode: PromptDispatchMode = .followUp
    ) async throws -> UUID {
        try await enqueuePrompt(text, attachments: attachments, mode: mode)
    }

    @discardableResult
    func runPrompt(
        _ text: String,
        attachments: [AttachmentDescriptor] = [],
        mode: PromptDispatchMode = .followUp
    ) async throws -> TurnRunSummary {
        try await runPrompt(text, attachments: attachments, mode: mode)
    }

    func cancelCurrentTurn(reason: String = "User cancelled", clearQueue: Bool = false) async {
        await cancelCurrentTurn(reason: reason, clearQueue: clearQueue)
    }

    func prepareSession() async {}
}

/// Control-plane extension for external agent session drivers (such as stdio ACP or future remote ACP daemons).
public protocol ExternalAgentSessionDriver: AgentSessionDriver {
    @discardableResult
    func setConfigOption(id: String, value: ACPConfigOptionValue) async throws -> OrchestratorSnapshot

    @discardableResult
    func reconnectSession() async throws -> OrchestratorSnapshot

    @discardableResult
    func resetRemoteSession() async throws -> OrchestratorSnapshot
}
