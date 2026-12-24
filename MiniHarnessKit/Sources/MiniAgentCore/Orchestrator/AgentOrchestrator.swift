import Foundation
import MiniRuntimeSPI
import os

// MARK: - Pause / Resume Gate

private final class PauseResumeGate: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<Void, Error>?
        var result: Result<Void, Error>?
        var isResumed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<Void, Error>? = lock.withLock { state in
                    if let existing = state.result, !state.isResumed {
                        state.isResumed = true
                        return existing
                    }
                    state.continuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.finish(with: .failure(CancellationError()))
        }
    }

    func finish(with result: Result<Void, Error>) {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock { state in
            guard !state.isResumed, state.result == nil else { return nil }
            if let existing = state.continuation {
                state.continuation = nil
                state.isResumed = true
                return existing
            }
            state.result = result
            return nil
        }
        cont?.resume(with: result)
    }
}

// MARK: - AgentOrchestrator Actor

/// Core event-sourced Agent orchestration state machine (ARCHITECTURE §5.1 & §5.5).
///
/// Guarantees:
/// - FIFO `PromptQueue` serialized per session with multicast immutable snapshots (`StateBroadcaster`).
/// - Strict KV-Cache-friendly request assembly via `ContextEngine` (constant static prefix + volatile tail + discrete Epoch Compaction).
/// - Strict three-tier error closure (`ModelRecoverableError` self-repair / `TransientInfraError` retry / `FatalTurnError` & `CancellationError` deterministic cleanup + persistence).
/// - Step-boundary pause/resume ready for iOS background lifecycle governance.
public actor AgentOrchestrator: AgentSessionDriver {
    public nonisolated let driverID: AgentDriverID = .builtIn
    public nonisolated let capabilities: AgentDriverCapabilities = .builtInAll
    public nonisolated var runtimeID: RuntimeID { runtime.descriptor.id }
    private enum TurnStartMode {
        case appendUser(QueuedPrompt)
        case editUser(QueuedPrompt, parentID: UUID?)
        case regenerate(anchorUserID: UUID, promptText: String, previousLeafID: UUID?)
        case retryFromFrontier(frontierID: UUID, promptText: String)
        case compactAndRetry(frontierID: UUID, promptText: String)
        case continueFrom(leafID: UUID, promptText: String, restoreLeafOnEarlyCancel: Bool)
    }

    public nonisolated let sessionID: SessionID
    public let runtime: any ExecutionRuntime
    public let llmProvider: any LLMProvider
    public let retryPolicy: LLMRetryPolicy
    public let contextEngine: ContextEngine
    public let toolExecutionEngine: ToolExecutionEngine
    public let sessionStore: SessionStore
    public let planStore: PlanStore
    public let processRegistry: BackgroundProcessRegistry
    public let hookPipeline: AgentHookPipeline
    public let redactor: Redactor?
    public let configuration: AgentOrchestratorConfiguration
    public let titleGenerator: (any SessionTitleGenerating)?

    private let broadcaster: StateBroadcaster<OrchestratorSnapshot>
    private let retryingProvider: any LLMProvider

    private var phase: OrchestratorPhase = .idle
    private var workingDirectory: String
    private var epochIndex: Int = 0
    private var lastStaticPrefixFingerprint: String?
    private var streamingState: StreamingTurnState?
    private var activePlan: SessionPlan?
    private var latestProjection: SessionProjection?
    private var cacheMetrics: SessionCacheMetrics = .zero
    private var liveToolStates: [String: ToolExecutionState] = [:]

    private var promptQueue = PromptQueueStorage<TurnRunSummary>()
    private var isQueueHeld: Bool = false
    private var drainTask: Task<Void, Never>?
    private var activeTurnTask: Task<Void, Never>?
    private var activeLLMStreamTask: Task<LLMResponse, Error>?
    private var titleGenerationTask: Task<Void, Never>?
    private var isSteerPreemptingLLMStream: Bool = false
    private var activeStreamPartialText: String = ""
    private var activeStreamPartialReasoning: String = ""
    private var activeStreamPartialReasoningDurationMS: Int64?
    private var activeStreamPartialUsage: TokenUsage?
    private var latestSteerPersistedEvents: Bool = false
    private var activeMutationOperation: String?
    private var pendingCancelReason: String?
    private var pauseReason: String?
    private var pauseGate: PauseResumeGate?
    /// Last `RuntimeTerminationRecord.sequence` acknowledged by an LLM step for this session.
    /// `nil` until baselined on the session's first turn.
    private var lastObservedRuntimeTerminationSequence: UInt64?

    public init(
        sessionID: SessionID,
        runtime: any ExecutionRuntime,
        llmProvider: any LLMProvider,
        retryPolicy: LLMRetryPolicy = .standard,
        contextEngine: ContextEngine,
        toolExecutionEngine: ToolExecutionEngine,
        sessionStore: SessionStore,
        planStore: PlanStore,
        processRegistry: BackgroundProcessRegistry,
        hookPipeline: AgentHookPipeline,
        redactor: Redactor? = nil,
        configuration: AgentOrchestratorConfiguration = AgentOrchestratorConfiguration(),
        titleGenerator: (any SessionTitleGenerating)? = nil,
        retrySleep: @escaping LLMRetryingProvider.SleepFunction = { duration in
            if duration > .zero {
                try await Task.sleep(for: duration)
            }
        },
        retryRandomUnit: @escaping LLMRetryingProvider.RandomUnitFunction = { Double.random(in: 0.0...1.0) }
    ) {
        self.sessionID = sessionID
        self.runtime = runtime
        self.llmProvider = llmProvider
        self.retryPolicy = retryPolicy
        self.retryingProvider = LLMRetryingProvider(
            wrapping: llmProvider,
            policy: retryPolicy,
            sleep: retrySleep,
            randomUnit: retryRandomUnit
        )
        self.contextEngine = contextEngine
        self.toolExecutionEngine = toolExecutionEngine
        self.sessionStore = sessionStore
        self.planStore = planStore
        self.processRegistry = processRegistry
        self.hookPipeline = hookPipeline
        self.redactor = redactor
        self.configuration = configuration
        self.titleGenerator = titleGenerator
        self.workingDirectory = configuration.defaultWorkingDirectory
        self.broadcaster = StateBroadcaster(
            initialState: OrchestratorSnapshot(
                sessionID: sessionID,
                phase: .idle,
                workingDirectory: configuration.defaultWorkingDirectory
            )
        )
    }

    public func disconnect() async {
        // Built-in orchestrator shares the session's ExecutionRuntime and has no separate subprocess to tear down.
    }

    // MARK: - Multicast State Subscription

    public nonisolated var currentSnapshot: OrchestratorSnapshot {
        broadcaster.currentState
    }

    public nonisolated func subscribeState(
        bufferingPolicy: AsyncStream<OrchestratorSnapshot>.Continuation.BufferingPolicy = .bufferingNewest(64)
    ) -> AsyncStream<OrchestratorSnapshot> {
        broadcaster.subscribe(bufferingPolicy: bufferingPolicy)
    }

    /// Awaits any in-flight asynchronous session title generation task (primarily for deterministic testing).
    public func waitForTitleGeneration() async {
        await titleGenerationTask?.value
    }

    /// Synchronizes projection, working directory, active plan, and compaction epoch from `SessionStore` on startup or reopen.
    @discardableResult
    public func syncFromStore() async throws -> OrchestratorSnapshot {
        guard let projection = try await sessionStore.projection(for: sessionID) else {
            throw OrchestratorError.sessionNotFound(sessionID)
        }
        self.latestProjection = projection
        self.workingDirectory = projection.workingDirectory
        self.epochIndex = projection.latestCompactionEpoch
        self.activePlan = try await planStore.currentPlan(for: sessionID)
        return publishSnapshot()
    }

    /// Updates this orchestrator's active bound working directory (must be idle).
    @discardableResult
    public func setWorkingDirectory(_ newDirectory: String) async throws -> OrchestratorSnapshot {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil else {
            throw OrchestratorError.notIdleForMutation(operation: "setWorkingDirectory", currentPhase: phase)
        }
        let updated = try await sessionStore.updateWorkingDirectory(newDirectory, for: sessionID, appendEvent: true)
        self.latestProjection = updated
        self.workingDirectory = updated.workingDirectory
        return publishSnapshot()
    }

    // MARK: - Prompt Queue, Steering & Execution Entry Points

    /// Enqueues a user prompt with explicit dispatch priority (`.followUp` FIFO or `.steer` mid-turn preemption).
    @discardableResult
    public func enqueuePrompt(
        _ text: String,
        attachments: [AttachmentDescriptor] = [],
        mode: PromptDispatchMode = .followUp
    ) async throws -> UUID {
        let prompt = try validatePrompt(text: text, attachments: attachments, mode: mode)
        guard activeMutationOperation == nil else {
            throw OrchestratorError.notIdleForMutation(operation: "enqueuePrompt", currentPhase: phase)
        }
        guard (try await sessionStore.projection(for: sessionID)) != nil else {
            throw OrchestratorError.sessionNotFound(sessionID)
        }
        // Re-check mutation & queue bounds AFTER suspension point to prevent actor-reentrancy races.
        guard activeMutationOperation == nil else {
            throw OrchestratorError.notIdleForMutation(operation: "enqueuePrompt", currentPhase: phase)
        }
        guard promptQueue.count < configuration.maxQueuedPrompts else {
            throw OrchestratorError.promptQueueFull(limit: configuration.maxQueuedPrompts)
        }

        promptQueue.enqueue(prompt, gate: nil)
        if mode == .steer {
            isQueueHeld = false
            triggerMidTurnSteerIfApplicable()
        }
        if !startDrainLoopIfReady() {
            publishSnapshot()
        }
        return prompt.id
    }

    /// Enqueues a user prompt and awaits the completed `TurnRunSummary` (throwing on fatal error or cancellation).
    @discardableResult
    public func runPrompt(
        _ text: String,
        attachments: [AttachmentDescriptor] = [],
        mode: PromptDispatchMode = .followUp
    ) async throws -> TurnRunSummary {
        let prompt = try validatePrompt(text: text, attachments: attachments, mode: mode)
        guard activeMutationOperation == nil else {
            throw OrchestratorError.notIdleForMutation(operation: "runPrompt", currentPhase: phase)
        }
        guard (try await sessionStore.projection(for: sessionID)) != nil else {
            throw OrchestratorError.sessionNotFound(sessionID)
        }
        guard activeMutationOperation == nil else {
            throw OrchestratorError.notIdleForMutation(operation: "runPrompt", currentPhase: phase)
        }
        guard promptQueue.count < configuration.maxQueuedPrompts else {
            throw OrchestratorError.promptQueueFull(limit: configuration.maxQueuedPrompts)
        }

        let gate = PromptCompletionGate<TurnRunSummary>()
        promptQueue.enqueue(prompt, gate: gate)
        if mode == .steer {
            isQueueHeld = false
            triggerMidTurnSteerIfApplicable()
        }
        if !startDrainLoopIfReady() {
            publishSnapshot()
        }
        let promptID = prompt.id
        return try await gate.wait {
            Task { [weak self] in
                await self?.removeQueuedPromptIfPending(id: promptID)
            }
        }
    }

    /// Promotes an existing pending `.followUp` prompt to `.steer` priority and triggers mid-turn preemption if applicable.
    @discardableResult
    public func promoteQueuedPromptToSteer(id: UUID) async -> Bool {
        guard promptQueue.promoteToSteer(id: id) != nil else {
            return false
        }
        isQueueHeld = false
        triggerMidTurnSteerIfApplicable()
        if !startDrainLoopIfReady() {
            publishSnapshot()
        }
        return true
    }

    /// Removes a single pending prompt from the queue without disturbing the active turn or other queued items.
    @discardableResult
    public func removeQueuedPrompt(id: UUID) async -> QueuedPrompt? {
        guard let removed = promptQueue.remove(id: id) else {
            return nil
        }
        removed.gate?.finish(with: .failure(CancellationError()))
        if promptQueue.isEmpty {
            isQueueHeld = false
        }
        publishSnapshot()
        return removed.prompt
    }

    /// Resumes draining queued prompts after a failure or user-stop hold.
    public func resumeQueuedPrompts() async {
        guard !promptQueue.isEmpty else {
            if isQueueHeld {
                isQueueHeld = false
                publishSnapshot()
            }
            return
        }
        isQueueHeld = false
        if !startDrainLoopIfReady() {
            publishSnapshot()
        }
    }

    /// Drops all pending prompts without cancelling the active turn.
    @discardableResult
    public func clearQueuedPrompts() async -> [QueuedPrompt] {
        let dropped = promptQueue.removeAll()
        for entry in dropped {
            entry.gate?.finish(with: .failure(CancellationError()))
        }
        if isQueueHeld || !dropped.isEmpty {
            isQueueHeld = false
            publishSnapshot()
        }
        return dropped.map(\.prompt)
    }

    /// Switches the active conversation branch to `eventID` (descending via sticky branch memory).
    /// Must be called while idle with an empty prompt queue.
    @discardableResult
    public func switchBranch(to eventID: UUID) async throws -> OrchestratorSnapshot {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw OrchestratorError.notIdleForMutation(operation: "switchBranch", currentPhase: phase)
        }
        activeMutationOperation = "switchBranch"
        defer { activeMutationOperation = nil }

        let (updatedProjection, _) = try await sessionStore.switchBranch(to: eventID, in: sessionID)
        await toolExecutionEngine.fileEditGuard.clearTrackedSnapshots(for: sessionID)

        self.latestProjection = updatedProjection
        self.workingDirectory = updatedProjection.workingDirectory
        self.epochIndex = updatedProjection.latestCompactionEpoch
        self.activePlan = try await planStore.currentPlan(for: sessionID)
        self.streamingState = nil
        self.phase = .idle
        return publishSnapshot()
    }

    /// Non-destructively edits an existing `.userTurn` by creating a sibling branch under its parent
    /// and running a fresh assistant turn on the new branch.
    @discardableResult
    public func editMessage(
        targetEventID: UUID,
        newText: String,
        attachments: [AttachmentDescriptor]? = nil
    ) async throws -> TurnRunSummary {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw OrchestratorError.notIdleForMutation(operation: "editMessage", currentPhase: phase)
        }
        activeMutationOperation = "editMessage"
        let gate: PromptCompletionGate<TurnRunSummary>
        do {
            let tree = try await sessionStore.loadTree(for: sessionID)
            guard let target = tree.node(id: targetEventID) else {
                throw OrchestratorError.eventNotFound(targetEventID)
            }
            guard case .userTurn(let existingUser) = target.payload else {
                throw OrchestratorError.invalidOperationTarget(reason: "Only user messages can be edited.")
            }

            let effectiveAttachments = attachments ?? existingUser.attachments
            let prompt = try validatePrompt(text: newText, attachments: effectiveAttachments, mode: .followUp)

            await toolExecutionEngine.fileEditGuard.clearTrackedSnapshots(for: sessionID)

            gate = PromptCompletionGate<TurnRunSummary>()
            isQueueHeld = false
            let turnTask = Task {
                await self.executeTurn(mode: .editUser(prompt, parentID: target.parentID), primaryGate: gate)
                self.finishDirectTurnTask()
            }
            activeTurnTask = turnTask
            publishSnapshot()
            activeMutationOperation = nil
        } catch {
            activeMutationOperation = nil
            throw error
        }
        return try await gate.wait()
    }

    /// Non-destructively regenerates an assistant response by branching off the owning `.userTurn`
    /// ancestor of `fromEventID` and running a fresh turn.
    @discardableResult
    public func regenerateResponse(fromEventID: UUID) async throws -> TurnRunSummary {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw OrchestratorError.notIdleForMutation(operation: "regenerateResponse", currentPhase: phase)
        }
        activeMutationOperation = "regenerateResponse"
        let gate: PromptCompletionGate<TurnRunSummary>
        do {
            let tree = try await sessionStore.loadTree(for: sessionID)
            guard tree.node(id: fromEventID) != nil else {
                throw OrchestratorError.eventNotFound(fromEventID)
            }
            let pathToTarget = tree.pathToNode(fromEventID)
            guard let anchorUser = pathToTarget.last(where: { $0.payload.eventType == .userTurn }),
                  case .userTurn(let anchorPayload) = anchorUser.payload else {
                throw OrchestratorError.invalidOperationTarget(reason: "No owning user message found to regenerate from.")
            }

            await toolExecutionEngine.fileEditGuard.clearTrackedSnapshots(for: sessionID)

            gate = PromptCompletionGate<TurnRunSummary>()
            isQueueHeld = false
            let mode = TurnStartMode.regenerate(
                anchorUserID: anchorUser.id,
                promptText: anchorPayload.text,
                previousLeafID: tree.activeLeafID
            )
            let turnTask = Task {
                await self.executeTurn(mode: mode, primaryGate: gate)
                self.finishDirectTurnTask()
            }
            activeTurnTask = turnTask
            publishSnapshot()
            activeMutationOperation = nil
        } catch {
            activeMutationOperation = nil
            throw error
        }
        return try await gate.wait()
    }

    /// Recovers a failed or cancelled turn in place by atomically pruning its terminal status leaf
    /// (and any incomplete text-only assistant leaf from that failed step) and resuming directly
    /// from the preceding healthy frontier (`.userTurn`, last `.toolResultBatch`, or `.compactionEpoch`).
    /// Never duplicates `.userTurn`, never discards completed tool steps, and never creates error branches.
    @discardableResult
    public func retryTurn(fromStatusEventID: UUID) async throws -> TurnRunSummary {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw OrchestratorError.notIdleForMutation(operation: "retryTurn", currentPhase: phase)
        }
        activeMutationOperation = "retryTurn"
        let gate: PromptCompletionGate<TurnRunSummary>
        do {
            let tree = try await sessionStore.loadTree(for: sessionID)
            guard tree.node(id: fromStatusEventID) != nil else {
                throw OrchestratorError.eventNotFound(fromStatusEventID)
            }
            let pathToStatus = tree.pathToNode(fromStatusEventID)
            let promptText: String = {
                if let anchor = pathToStatus.last(where: { $0.payload.eventType == .userTurn }),
                   case .userTurn(let payload) = anchor.payload {
                    return payload.text
                }
                return ""
            }()

            let recovery = try await sessionStore.prepareRecoveryFrontier(
                for: sessionID,
                fromStatusEventID: fromStatusEventID,
                mode: .terminalStatusAndIncompleteAssistant
            )
            guard let frontierID = recovery.frontierEventID else {
                throw OrchestratorError.invalidOperationTarget(reason: "No preceding turn frontier found to retry from.")
            }

            latestProjection = recovery.projection
            activePlan = try await planStore.currentPlan(for: sessionID)

            gate = PromptCompletionGate<TurnRunSummary>()
            isQueueHeld = false
            let mode = TurnStartMode.retryFromFrontier(frontierID: frontierID, promptText: promptText)
            let turnTask = Task {
                await self.executeTurn(mode: mode, primaryGate: gate)
                self.finishDirectTurnTask()
            }
            activeTurnTask = turnTask
            publishSnapshot()
            activeMutationOperation = nil
        } catch {
            activeMutationOperation = nil
            throw error
        }
        return try await gate.wait()
    }

    /// Validates compactable history before mutating the store, atomically prunes the failed status
    /// leaf, compacts earlier turns into a new `.compactionEpoch` attached at the healthy frontier,
    /// and immediately retries from that compacted path so the retry always sees the new epoch.
    @discardableResult
    public func compactAndRetry(fromStatusEventID: UUID) async throws -> TurnRunSummary {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw OrchestratorError.notIdleForMutation(operation: "compactAndRetry", currentPhase: phase)
        }
        activeMutationOperation = "compactAndRetry"
        let gate: PromptCompletionGate<TurnRunSummary>
        do {
            let tree = try await sessionStore.loadTree(for: sessionID)
            guard let statusNode = tree.node(id: fromStatusEventID) else {
                throw OrchestratorError.eventNotFound(fromStatusEventID)
            }
            switch statusNode.payload {
            case .turnFailed, .turnCancelled:
                break
            default:
                throw OrchestratorError.invalidOperationTarget(reason: "compactAndRetry requires a terminal turnFailed or turnCancelled event.")
            }
            guard tree.siblings(ofParent: statusNode.id).isEmpty else {
                throw OrchestratorError.invalidOperationTarget(reason: "Only a leaf status event can be compacted and retried.")
            }

            // Compute post-prune frontier in memory to run a pure read-only compaction pre-check
            // before mutating SQLite (zero rollback glue required).
            var expectedFrontierID = statusNode.parentID.flatMap { tree.nodesByID[$0] != nil ? $0 : nil }
            if let candidateParentID = expectedFrontierID,
               let parentNode = tree.node(id: candidateParentID),
               tree.siblings(ofParent: candidateParentID) == [statusNode.id],
               case .assistantTurn(let assistant) = parentNode.payload,
               assistant.toolCalls.isEmpty,
               (assistant.finishReason == .error || assistant.finishReason == .cancelled) {
                expectedFrontierID = parentNode.parentID.flatMap { tree.nodesByID[$0] != nil ? $0 : nil }
            }
            guard let precheckFrontierID = expectedFrontierID else {
                throw OrchestratorError.invalidOperationTarget(reason: "No preceding turn frontier found to compact and retry.")
            }
            let canCompact = try await contextEngine.hasCompactableHistory(
                for: sessionID,
                throughEventID: precheckFrontierID,
                preserveLatestUserTurn: true
            )
            guard canCompact else {
                throw OrchestratorError.invalidOperationTarget(
                    reason: "No earlier conversation history is available to compact before this turn."
                )
            }

            let pathToStatus = tree.pathToNode(fromStatusEventID)
            let promptText: String = {
                if let anchor = pathToStatus.last(where: { $0.payload.eventType == .userTurn }),
                   case .userTurn(let payload) = anchor.payload {
                    return payload.text
                }
                return ""
            }()

            let recovery = try await sessionStore.prepareRecoveryFrontier(
                for: sessionID,
                fromStatusEventID: fromStatusEventID,
                mode: .terminalStatusAndIncompleteAssistant
            )
            guard let frontierID = recovery.frontierEventID else {
                throw OrchestratorError.invalidOperationTarget(reason: "No preceding turn frontier found to compact and retry.")
            }

            latestProjection = recovery.projection
            activePlan = try await planStore.currentPlan(for: sessionID)

            gate = PromptCompletionGate<TurnRunSummary>()
            isQueueHeld = false
            let mode = TurnStartMode.compactAndRetry(frontierID: frontierID, promptText: promptText)
            let turnTask = Task {
                await self.executeTurn(mode: mode, primaryGate: gate)
                self.finishDirectTurnTask()
            }
            activeTurnTask = turnTask
            publishSnapshot()
            activeMutationOperation = nil
        } catch {
            activeMutationOperation = nil
            throw error
        }
        return try await gate.wait()
    }

    /// Continues generation directly from an interrupted, cancelled, or `maxTokens`-truncated turn
    /// without injecting a synthetic user bubble or leaving a stuck status notice in the transcript.
    @discardableResult
    public func continueTurn(fromEventID: UUID) async throws -> TurnRunSummary {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw OrchestratorError.notIdleForMutation(operation: "continueTurn", currentPhase: phase)
        }
        activeMutationOperation = "continueTurn"
        let gate: PromptCompletionGate<TurnRunSummary>
        do {
            let tree = try await sessionStore.loadTree(for: sessionID)
            guard let targetNode = tree.node(id: fromEventID) else {
                throw OrchestratorError.eventNotFound(fromEventID)
            }
            let pathToTarget = tree.pathToNode(fromEventID)
            let promptText: String = {
                if let anchor = pathToTarget.last(where: { $0.payload.eventType == .userTurn }),
                   case .userTurn(let payload) = anchor.payload {
                    return payload.text
                }
                return "Continue"
            }()

            let effectiveLeafID: UUID
            let restoreOnEarlyCancel: Bool
            switch targetNode.payload {
            case .turnFailed, .turnCancelled:
                let recovery = try await sessionStore.prepareRecoveryFrontier(
                    for: sessionID,
                    fromStatusEventID: fromEventID,
                    mode: .terminalStatusOnly
                )
                guard let frontierID = recovery.frontierEventID else {
                    throw OrchestratorError.invalidOperationTarget(reason: "No preceding turn frontier found to continue from.")
                }
                latestProjection = recovery.projection
                activePlan = try await planStore.currentPlan(for: sessionID)
                effectiveLeafID = frontierID
                restoreOnEarlyCancel = false
            case .assistantTurn:
                effectiveLeafID = fromEventID
                restoreOnEarlyCancel = true
            default:
                throw OrchestratorError.invalidOperationTarget(
                    reason: "continueTurn requires a terminal status event or a truncated assistant message."
                )
            }

            gate = PromptCompletionGate<TurnRunSummary>()
            isQueueHeld = false
            let mode = TurnStartMode.continueFrom(
                leafID: effectiveLeafID,
                promptText: promptText,
                restoreLeafOnEarlyCancel: restoreOnEarlyCancel
            )
            let turnTask = Task {
                await self.executeTurn(mode: mode, primaryGate: gate)
                self.finishDirectTurnTask()
            }
            activeTurnTask = turnTask
            publishSnapshot()
            activeMutationOperation = nil
        } catch {
            activeMutationOperation = nil
            throw error
        }
        return try await gate.wait()
    }

    private func finishDirectTurnTask() {
        activeTurnTask = nil
        startDrainLoopIfReady()
    }

    private func removeQueuedPromptIfPending(id: UUID) {
        if promptQueue.remove(id: id) != nil {
            if promptQueue.isEmpty {
                isQueueHeld = false
            }
            publishSnapshot()
        }
    }

    /// Cancels the currently running turn and awaits deterministic convergence to `.cancelled`
    /// (preserving any partial streamed output and pairing any in-flight tool batch atomically).
    /// Does NOT terminate unrelated session background processes.
    /// When `clearQueue == false`, any pending queued prompts are preserved in held state (`isQueueHeld = true`).
    public func cancelCurrentTurn(reason: String = "User cancelled", clearQueue: Bool = false) async {
        pendingCancelReason = reason
        pauseReason = nil
        isSteerPreemptingLLMStream = false
        if let gate = pauseGate {
            pauseGate = nil
            gate.finish(with: .failure(CancellationError()))
        }

        if clearQueue {
            let dropped = promptQueue.removeAll()
            for entry in dropped {
                entry.gate?.finish(with: .failure(CancellationError()))
            }
            isQueueHeld = false
        } else if !promptQueue.isEmpty {
            isQueueHeld = true
        }

        let active = activeTurnTask
        if active != nil {
            phase = .stopping(turnID: phase.activeTurnID)
            publishSnapshot()
        }
        activeLLMStreamTask?.cancel()
        active?.cancel()

        if let active {
            await active.value
        } else {
            if case .paused = phase {
                phase = .cancelled(turnID: nil, reason: reason)
                streamingState = nil
            }
        }

        pendingCancelReason = nil
        publishSnapshot()
    }

    /// Requests a graceful pause at the next safe step boundary (after current LLM response or tool batch persists).
    public func pauseAtStepBoundary(reason: String = "Paused at step boundary") {
        pauseReason = reason
        if !phase.isExecuting && activeTurnTask == nil {
            phase = .paused(turnID: nil, reason: reason)
            publishSnapshot()
        }
    }

    /// Resumes from a step-boundary pause and restarts draining any queued prompts.
    public func resume() {
        pauseReason = nil
        if let gate = pauseGate {
            pauseGate = nil
            gate.finish(with: .success(()))
            startDrainLoopIfReady()
        } else if !startDrainLoopIfReady(), case .paused = phase {
            phase = .idle
            publishSnapshot()
        }
    }

    /// Flushes SQLite WAL frames to disk so persisted session events survive suspension or termination.
    public func flushDurabilityCheckpoint() async throws {
        try await sessionStore.checkpointWAL()
    }

    /// Waits until the orchestrator is no longer executing (`.paused`, `.idle`, `.failed`, or `.cancelled`),
    /// returning `true` if reached within `timeout` and `false` if still executing when `timeout` elapses.
    public func waitUntilPausedOrIdle(timeout: Duration) async -> Bool {
        if !phase.isExecuting {
            return true
        }
        guard timeout > .zero else {
            return !phase.isExecuting
        }

        let stream = subscribeState()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await snapshot in stream {
                    if !snapshot.phase.isExecuting {
                        return true
                    }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Manually compacts all completed events in the active epoch into a fresh Epoch Checkpoint.
    /// Rejects explicitly if the orchestrator is actively executing a turn or mutating the session.
    @discardableResult
    public func compactSessionNow() async throws -> CompactionEpochEvent? {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil else {
            throw OrchestratorError.notIdleForMutation(operation: "compact", currentPhase: phase)
        }
        guard promptQueue.isEmpty else {
            throw OrchestratorError.notIdleForMutation(operation: "compact", currentPhase: phase)
        }

        activeMutationOperation = "compact"
        defer { activeMutationOperation = nil }

        let toolDefinitions = await toolExecutionEngine.registry.allDefinitions()
        if latestProjection == nil {
            latestProjection = try await sessionStore.projection(for: sessionID)
        }
        let activeBinding = latestProjection?.workspaceBinding ?? .shared(workspaceID: nil)
        let compacted = try await contextEngine.compactNow(
            sessionID: sessionID,
            turnID: nil,
            baseSystemPrompt: configuration.baseSystemPrompt,
            runtimeDescriptor: runtime.descriptor,
            tools: toolDefinitions,
            workingDirectory: workingDirectory,
            workspaceBinding: activeBinding,
            preserveLatestUserTurn: false
        )

        if let compacted {
            epochIndex = compacted.epochIndex
            cacheMetrics = SessionCacheMetrics(
                totalSteps: cacheMetrics.totalSteps,
                prefixStableSteps: cacheMetrics.prefixStableSteps,
                prefixInvalidations: cacheMetrics.prefixInvalidations,
                totalInputTokens: cacheMetrics.totalInputTokens,
                totalCachedInputTokens: cacheMetrics.totalCachedInputTokens,
                totalOutputTokens: cacheMetrics.totalOutputTokens,
                compactionCount: cacheMetrics.compactionCount + 1
            )
            latestProjection = try await sessionStore.projection(for: sessionID)
            activePlan = try await planStore.currentPlan(for: sessionID)
            publishSnapshot()
        }
        return compacted
    }

    // MARK: - Prompt Queue Drain Loop & Steering Triggers

    private func hasSteeringPrompts() -> Bool {
        promptQueue.hasSteering
    }

    private func triggerMidTurnSteerIfApplicable() {
        guard promptQueue.hasSteering else { return }
        switch phase {
        case .running, .retrying:
            if let streamTask = activeLLMStreamTask {
                isSteerPreemptingLLMStream = true
                streamTask.cancel()
            }
        default:
            break
        }
    }

    /// Pops the next pending prompt and launches its turn synchronously when idle,
    /// ensuring idle sends transition straight to `.running` with zero phantom queued-prompt flash.
    private func launchNextQueuedTurnIfReady() -> Task<Void, Never>? {
        guard activeTurnTask == nil else { return nil }
        guard pauseReason == nil else { return nil }
        guard !isQueueHeld else { return nil }
        guard let entry = promptQueue.popNext() else { return nil }

        let turnID = UUID()
        pendingCancelReason = nil
        phase = .running(turnID: turnID, stepIndex: 1)
        streamingState = nil
        publishSnapshot()

        let turnTask = Task { [weak self] in
            guard let self else { return }
            await self.executeTurn(turnID: turnID, mode: .appendUser(entry.prompt), primaryGate: entry.gate)
        }
        activeTurnTask = turnTask
        return turnTask
    }

    @discardableResult
    private func startDrainLoopIfReady() -> Bool {
        guard drainTask == nil, let firstTurnTask = launchNextQueuedTurnIfReady() else {
            return false
        }
        drainTask = Task { [weak self] in
            await self?.drainQueueLoop(initialTurnTask: firstTurnTask)
        }
        return true
    }

    private func drainQueueLoop(initialTurnTask: Task<Void, Never>) async {
        defer {
            drainTask = nil
        }

        var currentTask: Task<Void, Never>? = initialTurnTask
        while let turnTask = currentTask {
            await turnTask.value
            if activeTurnTask == turnTask {
                activeTurnTask = nil
            }
            if let reason = pauseReason {
                phase = .paused(turnID: nil, reason: reason)
                publishSnapshot()
                return
            }
            currentTask = launchNextQueuedTurnIfReady()
        }
    }

    // MARK: - Main Bounded Turn Execution Loop

    private func executeTurn(
        turnID: UUID = UUID(),
        mode: TurnStartMode,
        primaryGate: PromptCompletionGate<TurnRunSummary>?
    ) async {
        var attachedGates: [PromptCompletionGate<TurnRunSummary>] = primaryGate.map { [$0] } ?? []
        var totalInput = 0
        var totalOutput = 0
        var totalCached = 0
        var fingerprints: [String] = []
        var compactionEvents: [CompactionEpochEvent] = []
        var stepsExecuted = 0
        var finalText = ""
        var finalReasoning: String?
        var finalFinishReason: AssistantFinishReason = .stop
        var persistedAnyEventInTurn = false
        var restoreLeafOnEarlyCancel: UUID?
        var shouldRestoreLeafOnEarlyCancel = false
        var deferredRuntimeSwitch: SessionEventPayload?

        func makeRuntimeSwitchIfNeeded() -> SessionEventPayload? {
            guard let previousID = latestProjection?.activeRuntimeID,
                  previousID != runtime.descriptor.id,
                  !previousID.isRemoteSSH,
                  !runtime.descriptor.id.isRemoteSSH else {
                return nil
            }
            return .runtimeSwitched(
                RuntimeSwitchedEvent(
                    previousRuntimeID: previousID,
                    descriptor: runtime.descriptor
                )
            )
        }

        do {
            try Task.checkCancellation()

            // Reset per-turn loop detector so prior completed user tasks never falsely freeze new user prompts.
            await toolExecutionEngine.loopDetector.reset(sessionID: sessionID)
            if latestProjection == nil {
                latestProjection = try await sessionStore.projection(for: sessionID)
            }
            if lastObservedRuntimeTerminationSequence == nil {
                let priorTurnCount = latestProjection?.turnCount ?? 0
                if priorTurnCount == 0,
                   let lifecycleRuntime = runtime as? any RuntimeInstanceLifecycleReporting {
                    // Brand-new session: baseline past any terminations from earlier unrelated sessions.
                    lastObservedRuntimeTerminationSequence = await lifecycleRuntime.lastUnexpectedTermination?.sequence ?? 0
                } else {
                    lastObservedRuntimeTerminationSequence = 0
                }
            }

            // 1. Anchor or persist `.userTurn` atomically according to turn start mode.
            let effectiveUserInput: String
            var effectiveAttachmentNames: [String] = []
            var isContinuationFirstStep = false
            switch mode {
            case .appendUser(let prompt):
                let userPayload: SessionEventPayload = .userTurn(
                    UserTurnEvent(text: prompt.text, attachments: prompt.attachments)
                )
                if let switchPayload = makeRuntimeSwitchIfNeeded() {
                    let (_, userProjection) = try await sessionStore.appendBatch(
                        [switchPayload, userPayload],
                        to: sessionID,
                        parentID: .activeLeaf,
                        turnID: turnID
                    )
                    latestProjection = userProjection
                } else {
                    let (_, userProjection) = try await sessionStore.append(
                        userPayload,
                        to: sessionID,
                        parentID: .activeLeaf,
                        turnID: turnID
                    )
                    latestProjection = userProjection
                }
                persistedAnyEventInTurn = true
                effectiveUserInput = prompt.text
                effectiveAttachmentNames = prompt.attachments.map(\.filename)

            case .editUser(let prompt, let parentID):
                let userPayload: SessionEventPayload = .userTurn(
                    UserTurnEvent(text: prompt.text, attachments: prompt.attachments)
                )
                if let switchPayload = makeRuntimeSwitchIfNeeded() {
                    let (_, userProjection) = try await sessionStore.appendBatch(
                        [switchPayload, userPayload],
                        to: sessionID,
                        parentID: .explicit(parentID),
                        turnID: turnID
                    )
                    latestProjection = userProjection
                } else {
                    let (_, userProjection) = try await sessionStore.append(
                        userPayload,
                        to: sessionID,
                        parentID: .explicit(parentID),
                        turnID: turnID
                    )
                    latestProjection = userProjection
                }
                persistedAnyEventInTurn = true
                activePlan = try await planStore.currentPlan(for: sessionID)
                effectiveUserInput = prompt.text
                effectiveAttachmentNames = prompt.attachments.map(\.filename)

            case .regenerate(let anchorUserID, let promptText, let previousLeafID):
                shouldRestoreLeafOnEarlyCancel = true
                restoreLeafOnEarlyCancel = previousLeafID
                let anchoredProjection = try await sessionStore.setActiveLeaf(anchorUserID, for: sessionID)
                latestProjection = anchoredProjection
                deferredRuntimeSwitch = makeRuntimeSwitchIfNeeded()
                activePlan = try await planStore.currentPlan(for: sessionID)
                effectiveUserInput = promptText

            case .retryFromFrontier(let frontierID, let promptText):
                shouldRestoreLeafOnEarlyCancel = false
                if latestProjection?.activeLeafID != frontierID {
                    let anchoredProjection = try await sessionStore.setActiveLeaf(frontierID, for: sessionID)
                    latestProjection = anchoredProjection
                }
                deferredRuntimeSwitch = makeRuntimeSwitchIfNeeded()
                activePlan = try await planStore.currentPlan(for: sessionID)
                effectiveUserInput = promptText

            case .compactAndRetry(let frontierID, let promptText):
                shouldRestoreLeafOnEarlyCancel = false
                if latestProjection?.activeLeafID != frontierID {
                    let anchoredProjection = try await sessionStore.setActiveLeaf(frontierID, for: sessionID)
                    latestProjection = anchoredProjection
                }
                if let switchPayload = makeRuntimeSwitchIfNeeded() {
                    let (_, switchedProj) = try await sessionStore.append(
                        switchPayload,
                        to: sessionID,
                        parentID: .activeLeaf,
                        turnID: turnID
                    )
                    latestProjection = switchedProj
                }
                phase = .running(turnID: turnID, stepIndex: 1)
                streamingState = nil
                publishSnapshot()

                let preCompactTools = await toolExecutionEngine.registry.allDefinitions()
                let compacted = try await contextEngine.compactNow(
                    sessionID: sessionID,
                    turnID: turnID,
                    baseSystemPrompt: configuration.baseSystemPrompt,
                    runtimeDescriptor: runtime.descriptor,
                    tools: preCompactTools,
                    workingDirectory: workingDirectory,
                    workspaceBinding: latestProjection?.workspaceBinding ?? .shared(workspaceID: nil),
                    preserveLatestUserTurn: true
                )
                guard let compacted else {
                    throw FatalTurnError(
                        category: .contextOverflow,
                        code: "nothing_to_compact",
                        message: "No earlier conversation history could be compacted before this turn."
                    )
                }
                persistedAnyEventInTurn = true
                compactionEvents.append(compacted)
                epochIndex = compacted.epochIndex
                cacheMetrics = SessionCacheMetrics(
                    totalSteps: cacheMetrics.totalSteps,
                    prefixStableSteps: cacheMetrics.prefixStableSteps,
                    prefixInvalidations: cacheMetrics.prefixInvalidations,
                    totalInputTokens: cacheMetrics.totalInputTokens,
                    totalCachedInputTokens: cacheMetrics.totalCachedInputTokens,
                    totalOutputTokens: cacheMetrics.totalOutputTokens,
                    compactionCount: cacheMetrics.compactionCount + 1
                )
                latestProjection = try await sessionStore.projection(for: sessionID)
                activePlan = try await planStore.currentPlan(for: sessionID)
                effectiveUserInput = promptText

            case .continueFrom(let leafID, let promptText, let restoreOnEarlyCancel):
                shouldRestoreLeafOnEarlyCancel = restoreOnEarlyCancel
                restoreLeafOnEarlyCancel = restoreOnEarlyCancel ? leafID : nil
                if latestProjection?.activeLeafID != leafID {
                    let anchoredProjection = try await sessionStore.setActiveLeaf(leafID, for: sessionID)
                    latestProjection = anchoredProjection
                }
                deferredRuntimeSwitch = makeRuntimeSwitchIfNeeded()
                activePlan = try await planStore.currentPlan(for: sessionID)
                effectiveUserInput = promptText
                isContinuationFirstStep = true
            }

            phase = .running(turnID: turnID, stepIndex: 1)
            streamingState = nil
            publishSnapshot()

            let effectiveModelID = configuration.modelID ?? llmProvider.defaultModelID
            if let proj = latestProjection, proj.titleSource == .untitled, !proj.isSubagent {
                scheduleAutoTitleIfNeeded(
                    userMessage: effectiveUserInput,
                    attachmentNames: effectiveAttachmentNames,
                    assistantMessage: "",
                    modelID: effectiveModelID
                )
            }

            // 2. Run `beforeTurn` lifecycle hooks.
            let turnHookContext = TurnHookContext(
                sessionID: sessionID,
                turnID: turnID,
                userInput: effectiveUserInput,
                runtimeDescriptor: runtime.descriptor
            )
            try await hookPipeline.runBeforeTurn(turnHookContext)

            // 3. Agent step loop (unbounded by default for interactive turns; bounded when `maxStepsPerTurn` is configured, e.g. subagents).
            // Snapshot sorted tool definitions once at turn start so dynamic MCP `tools/list_changed`
            // notifications never invalidate KV-Cache prefix mid-turn (next turn picks them up cleanly).
            let toolDefinitions = await toolExecutionEngine.registry.allDefinitions()
            var completedNaturally = false

            var stepIndex = 0
            while configuration.maxStepsPerTurn.map({ stepIndex < $0 }) ?? true {
                stepIndex += 1
                try Task.checkCancellation()
                try await suspendIfPauseRequested(turnID: turnID)

                // Inject any steering messages queued before this step starts.
                let preStepSteerGates = try await injectSteeringPromptsIfAvailable(turnID: turnID)
                if latestSteerPersistedEvents {
                    persistedAnyEventInTurn = true
                    latestSteerPersistedEvents = false
                    attachedGates.append(contentsOf: preStepSteerGates)
                    await toolExecutionEngine.loopDetector.reset(sessionID: sessionID)
                }

                stepsExecuted = stepIndex
                phase = .running(turnID: turnID, stepIndex: stepIndex)
                streamingState = nil
                publishSnapshot()

                // 3a. Assemble KV-Cache-friendly request (StaticPrefix + VolatileTail + discrete Epoch Compaction).
                let stepRuntimeContext = RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDirectory)
                let stepFileSystem = runtime.fileSystem(for: stepRuntimeContext)
                let providerCapabilities = llmProvider.capabilities
                var stepEphemeralNotices: [String] = []
                if isContinuationFirstStep {
                    stepEphemeralNotices.append(
                        "The previous assistant response was interrupted or reached the output limit. Continue directly from where it stopped without repeating already-written text."
                    )
                    isContinuationFirstStep = false
                }
                var stepObservedTerminationSequence: UInt64?
                if let lifecycleRuntime = runtime as? any RuntimeInstanceLifecycleReporting,
                   let termination = await lifecycleRuntime.lastUnexpectedTermination,
                   termination.sequence > (lastObservedRuntimeTerminationSequence ?? 0) {
                    stepObservedTerminationSequence = termination.sequence
                    let currentRuntimeState = await runtime.currentState
                    let statusPhrase = currentRuntimeState == .ready
                        ? "and restarted"
                        : "(current state: \(currentRuntimeState))"
                    stepEphemeralNotices.append(
                        "The runtime '\(runtime.descriptor.displayName)' was unexpectedly terminated (reason: \(termination.stopReason.rawValue) — \(termination.detail)) \(statusPhrase). State lost: \(termination.lostState)."
                    )
                }
                var assembly = try await contextEngine.assembleRequest(
                    sessionID: sessionID,
                    turnID: turnID,
                    modelID: effectiveModelID,
                    baseSystemPrompt: configuration.baseSystemPrompt,
                    runtimeDescriptor: runtime.descriptor,
                    tools: toolDefinitions,
                    workingDirectory: workingDirectory,
                    workspaceBinding: latestProjection?.workspaceBinding ?? .shared(workspaceID: nil),
                    fileSystem: stepFileSystem,
                    providerCapabilities: providerCapabilities,
                    ephemeralNotices: stepEphemeralNotices,
                    maxOutputTokens: configuration.maxOutputTokens,
                    temperature: configuration.temperature,
                    reasoning: configuration.reasoning
                )

                try await applyAssemblyTelemetry(
                    assembly,
                    fingerprints: &fingerprints,
                    compactionEvents: &compactionEvents
                )
                if assembly.compactionPerformed != nil {
                    persistedAnyEventInTurn = true
                }

                // Re-check steering right before opening an LLM stream in case steer arrived during context assembly.
                let preStreamSteerGates = try await injectSteeringPromptsIfAvailable(turnID: turnID)
                if latestSteerPersistedEvents {
                    persistedAnyEventInTurn = true
                    latestSteerPersistedEvents = false
                    attachedGates.append(contentsOf: preStreamSteerGates)
                    await toolExecutionEngine.loopDetector.reset(sessionID: sessionID)
                    continue
                }

                // 3b. Stream LLM completion (with single-shot emergency compaction recovery on context overflow
                //     and mid-stream steering preemption).
                let response: LLMResponse
                do {
                    do {
                        response = try await streamAssistantStep(
                            request: assembly.request,
                            turnID: turnID,
                            stepIndex: stepIndex
                        )
                    } catch let fatal as FatalTurnError where fatal.category == .contextOverflow {
                        if let emergencyCompaction = try await contextEngine.compactNow(
                            sessionID: sessionID,
                            turnID: turnID,
                            baseSystemPrompt: configuration.baseSystemPrompt,
                            runtimeDescriptor: runtime.descriptor,
                            tools: toolDefinitions,
                            workingDirectory: workingDirectory,
                            workspaceBinding: latestProjection?.workspaceBinding ?? .shared(workspaceID: nil),
                            preserveLatestUserTurn: true
                        ) {
                            compactionEvents.append(emergencyCompaction)
                            epochIndex = emergencyCompaction.epochIndex
                            cacheMetrics = SessionCacheMetrics(
                                totalSteps: cacheMetrics.totalSteps,
                                prefixStableSteps: cacheMetrics.prefixStableSteps,
                                prefixInvalidations: cacheMetrics.prefixInvalidations,
                                totalInputTokens: cacheMetrics.totalInputTokens,
                                totalCachedInputTokens: cacheMetrics.totalCachedInputTokens,
                                totalOutputTokens: cacheMetrics.totalOutputTokens,
                                compactionCount: cacheMetrics.compactionCount + 1
                            )
                            streamingState = nil
                            publishSnapshot()

                            assembly = try await contextEngine.assembleRequest(
                                sessionID: sessionID,
                                turnID: turnID,
                                modelID: effectiveModelID,
                                baseSystemPrompt: configuration.baseSystemPrompt,
                                runtimeDescriptor: runtime.descriptor,
                                tools: toolDefinitions,
                                workingDirectory: workingDirectory,
                                workspaceBinding: latestProjection?.workspaceBinding ?? .shared(workspaceID: nil),
                                fileSystem: stepFileSystem,
                                providerCapabilities: providerCapabilities,
                                ephemeralNotices: stepEphemeralNotices,
                                maxOutputTokens: configuration.maxOutputTokens,
                                temperature: configuration.temperature,
                                reasoning: configuration.reasoning
                            )
                            try await applyAssemblyTelemetry(
                                assembly,
                                fingerprints: &fingerprints,
                                compactionEvents: &compactionEvents
                            )
                            response = try await streamAssistantStep(
                                request: assembly.request,
                                turnID: turnID,
                                stepIndex: stepIndex
                            )
                        } else {
                            throw fatal
                        }
                    }
                } catch is CancellationError where isSteerPreemptingLLMStream && !Task.isCancelled {
                    isSteerPreemptingLLMStream = false
                    streamingState = nil
                    if await persistPartialAssistantOutputIfPresent(
                        turnID: turnID,
                        modelID: effectiveModelID,
                        finishReason: .cancelled
                    ) {
                        persistedAnyEventInTurn = true
                    }

                    let streamSteerGates = try await injectSteeringPromptsIfAvailable(turnID: turnID)
                    if latestSteerPersistedEvents {
                        persistedAnyEventInTurn = true
                        latestSteerPersistedEvents = false
                        attachedGates.append(contentsOf: streamSteerGates)
                        await toolExecutionEngine.loopDetector.reset(sessionID: sessionID)
                    }
                    publishSnapshot()
                    continue
                }

                if let seq = stepObservedTerminationSequence {
                    lastObservedRuntimeTerminationSequence = max(lastObservedRuntimeTerminationSequence ?? 0, seq)
                }

                totalInput += response.usage.inputTokens
                totalOutput += response.usage.outputTokens
                totalCached += response.usage.cachedInputTokens
                cacheMetrics = SessionCacheMetrics(
                    totalSteps: cacheMetrics.totalSteps,
                    prefixStableSteps: cacheMetrics.prefixStableSteps,
                    prefixInvalidations: cacheMetrics.prefixInvalidations,
                    totalInputTokens: cacheMetrics.totalInputTokens + response.usage.inputTokens,
                    totalCachedInputTokens: cacheMetrics.totalCachedInputTokens + response.usage.cachedInputTokens,
                    totalOutputTokens: cacheMetrics.totalOutputTokens + response.usage.outputTokens,
                    compactionCount: cacheMetrics.compactionCount
                )
                finalText = response.text
                finalReasoning = response.reasoning
                finalFinishReason = response.finishReason

                // If a steering message arrived right as the LLM emitted tool calls, skip launching new tools,
                // persist any visible assistant text cleanly without dangling tool calls, and steer immediately.
                if !response.toolCalls.isEmpty && promptQueue.hasSteering {
                    let hasVisible = !response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || !(response.reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if hasVisible {
                        let assistantPayload: SessionEventPayload = .assistantTurn(
                            AssistantTurnEvent(
                                text: response.text,
                                reasoningBlocks: response.reasoningBlocks,
                                reasoningDurationMilliseconds: response.reasoningDurationMilliseconds,
                                toolCalls: [],
                                usage: response.usage,
                                modelID: response.modelID,
                                finishReason: .cancelled
                            )
                        )
                        if let switchPayload = deferredRuntimeSwitch {
                            deferredRuntimeSwitch = nil
                            let (_, assistantProjection) = try await sessionStore.appendBatch(
                                [switchPayload, assistantPayload],
                                to: sessionID,
                                turnID: turnID
                            )
                            latestProjection = assistantProjection
                        } else {
                            let (_, assistantProjection) = try await sessionStore.append(
                                assistantPayload,
                                to: sessionID,
                                turnID: turnID
                            )
                            latestProjection = assistantProjection
                        }
                        persistedAnyEventInTurn = true
                    }
                    streamingState = nil
                    let postToolCallSteerGates = try await injectSteeringPromptsIfAvailable(turnID: turnID)
                    if latestSteerPersistedEvents {
                        persistedAnyEventInTurn = true
                        latestSteerPersistedEvents = false
                        attachedGates.append(contentsOf: postToolCallSteerGates)
                        await toolExecutionEngine.loopDetector.reset(sessionID: sessionID)
                    }
                    publishSnapshot()
                    continue
                }

                // 3c. Persist `.assistantTurn` atomically (avoid empty assistant record on pure content-filter error).
                let hasVisibleResponse = !response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !response.reasoningBlocks.isEmpty
                    || !response.toolCalls.isEmpty
                if response.finishReason != .error || hasVisibleResponse {
                    let assistantPayload: SessionEventPayload = .assistantTurn(
                        AssistantTurnEvent(
                            text: response.text,
                            reasoningBlocks: response.reasoningBlocks,
                            reasoningDurationMilliseconds: response.reasoningDurationMilliseconds,
                            toolCalls: response.toolCalls,
                            usage: response.usage,
                            modelID: response.modelID,
                            finishReason: response.finishReason
                        )
                    )
                    if let switchPayload = deferredRuntimeSwitch {
                        deferredRuntimeSwitch = nil
                        let (_, assistantProjection) = try await sessionStore.appendBatch(
                            [switchPayload, assistantPayload],
                            to: sessionID,
                            turnID: turnID
                        )
                        latestProjection = assistantProjection
                    } else {
                        let (_, assistantProjection) = try await sessionStore.append(
                            assistantPayload,
                            to: sessionID,
                            turnID: turnID
                        )
                        latestProjection = assistantProjection
                    }
                    persistedAnyEventInTurn = true
                }
                activeStreamPartialText = ""
                activeStreamPartialReasoning = ""
                activeStreamPartialReasoningDurationMS = nil
                activeStreamPartialUsage = nil
                streamingState = nil
                publishSnapshot()

                // 3d. Check step convergence (no tool calls => turn finished, or content-filter error finishReason).
                if response.toolCalls.isEmpty {
                    if response.finishReason == .error {
                        let detailMessage = hasVisibleResponse
                            ? "The model stopped generating due to a safety filter or refusal."
                            : "Model terminated turn with an error finish reason."
                        throw FatalTurnError(
                            category: .contentFiltered,
                            code: "content_filtered",
                            message: detailMessage
                        )
                    }
                    // If a steering prompt arrived just as the final text finished, absorb it into this turn.
                    let finalSteerGates = try await injectSteeringPromptsIfAvailable(turnID: turnID)
                    if latestSteerPersistedEvents {
                        persistedAnyEventInTurn = true
                        latestSteerPersistedEvents = false
                        attachedGates.append(contentsOf: finalSteerGates)
                        await toolExecutionEngine.loopDetector.reset(sessionID: sessionID)
                        continue
                    }
                    completedNaturally = true
                    break
                }

                // 3e. Pause cleanly before executing tools if pause was requested during LLM streaming.
                try await suspendIfPauseRequested(turnID: turnID)

                // 3f. Persist `.toolCallBatch`, enter `.executingTools`, and run tools with atomic 1-to-1 closure.
                let (_, callBatchProjection) = try await sessionStore.append(
                    .toolCallBatch(ToolCallBatchEvent(calls: response.toolCalls)),
                    to: sessionID,
                    turnID: turnID
                )
                latestProjection = callBatchProjection
                liveToolStates = Dictionary(
                    uniqueKeysWithValues: response.toolCalls.map { ($0.callID, ToolExecutionState.queued) }
                )
                phase = .executingTools(turnID: turnID, stepIndex: stepIndex)
                publishSnapshot()

                let batchResult = await executeToolBatchWithApprovalTracking(
                    calls: response.toolCalls,
                    turnID: turnID,
                    stepIndex: stepIndex
                )

                // 3g. ALWAYS persist `.toolResultBatch` atomically (even on cancel/fatal error)
                //     so every tool call is paired 1-to-1 and UI capsules never hang spinning.
                liveToolStates = [:]
                if !batchResult.outcomes.isEmpty {
                    let resultRecords = batchResult.outcomes.map(\.result)
                    if let (_, resultProjection) = try? await sessionStore.append(
                        .toolResultBatch(ToolResultBatchEvent(results: resultRecords)),
                        to: sessionID,
                        turnID: turnID
                    ) {
                        latestProjection = resultProjection
                    }
                    activePlan = try? await planStore.currentPlan(for: sessionID)
                    publishSnapshot()
                }

                switch batchResult.termination {
                case .completed:
                    break
                case .cancelled:
                    throw CancellationError()
                case .failed(let batchError):
                    throw batchError
                }
            }

            guard completedNaturally else {
                let budget = configuration.maxStepsPerTurn ?? stepsExecuted
                throw FatalTurnError(
                    category: .maxStepsExceeded,
                    code: "max_steps_exceeded",
                    message: "Turn exceeded maximum step budget (\(budget)) without converging."
                )
            }

            // 4. Run `afterTurn` hooks and converge to `.idle`.
            try await hookPipeline.runAfterTurn(turnHookContext)
            activePlan = try await planStore.currentPlan(for: sessionID)
            streamingState = nil
            liveToolStates = [:]
            phase = .idle
            publishSnapshot()

            let latestSeq = latestProjection?.latestSequence ?? 0
            let summary = TurnRunSummary(
                turnID: turnID,
                stepsExecuted: stepsExecuted,
                finalText: finalText,
                finalReasoning: finalReasoning,
                finalFinishReason: finalFinishReason,
                staticPrefixFingerprints: fingerprints,
                compactionEvents: compactionEvents,
                totalUsage: TokenUsage(
                    inputTokens: totalInput,
                    outputTokens: totalOutput,
                    cachedInputTokens: totalCached
                ),
                latestSequence: latestSeq
            )
            activeTurnTask = nil
            Self.finishGates(attachedGates, with: .success(summary))
        } catch is CancellationError {
            isSteerPreemptingLLMStream = false
            activeLLMStreamTask = nil
            liveToolStates = [:]
            let reason = pendingCancelReason ?? "Turn cancelled"
            let modelID = configuration.modelID ?? llmProvider.defaultModelID
            if await persistPartialAssistantOutputIfPresent(
                turnID: turnID,
                modelID: modelID,
                finishReason: .cancelled,
                leadingPayload: deferredRuntimeSwitch
            ) {
                deferredRuntimeSwitch = nil
                persistedAnyEventInTurn = true
            }
            if !promptQueue.isEmpty {
                isQueueHeld = true
            }
            if shouldRestoreLeafOnEarlyCancel && !persistedAnyEventInTurn {
                if let restored = try? await sessionStore.setActiveLeaf(restoreLeafOnEarlyCancel, for: sessionID) {
                    latestProjection = restored
                    activePlan = try? await planStore.currentPlan(for: sessionID)
                }
                streamingState = nil
                phase = .idle
            } else {
                if let (_, cancelledProj) = try? await sessionStore.append(
                    .turnCancelled(TurnCancelledEvent(reason: reason)),
                    to: sessionID,
                    turnID: turnID
                ) {
                    latestProjection = cancelledProj
                }
                streamingState = nil
                phase = .cancelled(turnID: turnID, reason: reason)
            }
            publishSnapshot()
            activeTurnTask = nil
            Self.finishGates(attachedGates, with: .failure(CancellationError()))
        } catch let fatal as FatalTurnError {
            await handleTurnFailure(
                turnID: turnID,
                domain: .fatalTurn,
                category: fatal.category,
                code: fatal.code,
                message: fatal.message,
                httpStatusCode: fatal.httpStatusCode,
                error: fatal,
                gates: attachedGates
            )
        } catch let transient as TransientInfraError {
            // All retries in `LLMRetryingProvider` were exhausted (or mid-stream threshold preserved partial output).
            await handleTurnFailure(
                turnID: turnID,
                domain: .transientInfra,
                category: transient.category,
                code: transient.code,
                message: transient.message,
                httpStatusCode: transient.httpStatusCode,
                error: transient,
                gates: attachedGates
            )
        } catch let recoverable as ModelRecoverableError {
            await handleTurnFailure(
                turnID: turnID,
                domain: .modelRecoverable,
                category: .invalidRequest,
                code: recoverable.code,
                message: recoverable.message,
                httpStatusCode: nil,
                error: recoverable,
                gates: attachedGates
            )
        } catch {
            let fatal = FatalTurnError(
                category: .unknown,
                code: "unexpected_turn_error",
                message: error.localizedDescription
            )
            await handleTurnFailure(
                turnID: turnID,
                domain: .fatalTurn,
                category: fatal.category,
                code: fatal.code,
                message: fatal.message,
                httpStatusCode: nil,
                error: fatal,
                gates: attachedGates
            )
        }
    }

    // MARK: - Step Helpers

    private static func finishGates(
        _ gates: [PromptCompletionGate<TurnRunSummary>],
        with result: Result<TurnRunSummary, Error>
    ) {
        for gate in gates {
            gate.finish(with: result)
        }
    }

    private func injectSteeringPromptsIfAvailable(
        turnID: UUID
    ) async throws -> [PromptCompletionGate<TurnRunSummary>] {
        let steered = promptQueue.popAllSteering()
        guard !steered.isEmpty else {
            latestSteerPersistedEvents = false
            return []
        }

        var gates: [PromptCompletionGate<TurnRunSummary>] = []
        for entry in steered {
            let (_, userProjection) = try await sessionStore.append(
                .userTurn(UserTurnEvent(text: entry.prompt.text, attachments: entry.prompt.attachments)),
                to: sessionID,
                parentID: .activeLeaf,
                turnID: turnID
            )
            latestProjection = userProjection
            if let gate = entry.gate {
                gates.append(gate)
            }
        }
        latestSteerPersistedEvents = true
        publishSnapshot()
        return gates
    }

    private func applyAssemblyTelemetry(
        _ assembled: ContextAssemblyResult,
        fingerprints: inout [String],
        compactionEvents: inout [CompactionEpochEvent]
    ) async throws {
        epochIndex = assembled.epochIndex
        let previousFingerprint = lastStaticPrefixFingerprint
        let nextFingerprint = assembled.staticPrefix.sha256Fingerprint
        lastStaticPrefixFingerprint = nextFingerprint
        fingerprints.append(nextFingerprint)
        let didCompact = assembled.compactionPerformed != nil
        if let compaction = assembled.compactionPerformed {
            compactionEvents.append(compaction)
        }
        let isPrefixStable = (previousFingerprint == nil || previousFingerprint == nextFingerprint)
        cacheMetrics = SessionCacheMetrics(
            totalSteps: cacheMetrics.totalSteps + 1,
            prefixStableSteps: cacheMetrics.prefixStableSteps + (isPrefixStable ? 1 : 0),
            prefixInvalidations: cacheMetrics.prefixInvalidations + (isPrefixStable ? 0 : 1),
            totalInputTokens: cacheMetrics.totalInputTokens,
            totalCachedInputTokens: cacheMetrics.totalCachedInputTokens,
            totalOutputTokens: cacheMetrics.totalOutputTokens,
            compactionCount: cacheMetrics.compactionCount + (didCompact ? 1 : 0)
        )
        activePlan = try await planStore.currentPlan(for: sessionID)
        publishSnapshot()
    }

    private func streamAssistantStep(
        request: LLMRequest,
        turnID: UUID,
        stepIndex: Int
    ) async throws -> LLMResponse {
        activeStreamPartialText = ""
        activeStreamPartialReasoning = ""
        activeStreamPartialReasoningDurationMS = nil
        activeStreamPartialUsage = nil
        isSteerPreemptingLLMStream = false

        let streamTask = Task<LLMResponse, Error> { [self] in
            var accumulator = LLMStreamAccumulator()
            let stream = self.retryingProvider.stream(request)

            for try await event in stream {
                try Task.checkCancellation()
                if case .retrying(let retryStatus) = event {
                    self.updateRetryStatus(turnID: turnID, stepIndex: stepIndex, status: retryStatus)
                    continue
                }
                accumulator.apply(event)

                let scrubbedText = self.redactor?.redact(accumulator.text) ?? accumulator.text
                let scrubbedReasoning = self.redactor?.redact(accumulator.reasoning) ?? accumulator.reasoning
                let currentUsage: TokenUsage? = (accumulator.usage.inputTokens > 0 || accumulator.usage.outputTokens > 0)
                    ? accumulator.usage
                    : nil
                self.updateStreamingProgress(
                    turnID: turnID,
                    stepIndex: stepIndex,
                    text: scrubbedText,
                    reasoning: scrubbedReasoning,
                    reasoningStartedAt: accumulator.reasoningStartedAt,
                    reasoningDurationMilliseconds: accumulator.reasoningDurationMilliseconds,
                    toolCalls: accumulator.currentToolCallsSnapshot(),
                    toolStates: accumulator.currentToolStatesSnapshot(),
                    usage: currentUsage
                )
            }

            try Task.checkCancellation()
            return try accumulator.finalize(modelID: request.modelID)
        }

        activeLLMStreamTask = streamTask
        defer {
            if activeLLMStreamTask == streamTask {
                activeLLMStreamTask = nil
            }
        }

        return try await withTaskCancellationHandler {
            try await streamTask.value
        } onCancel: {
            streamTask.cancel()
        }
    }

    private func updateRetryStatus(turnID: UUID, stepIndex: Int, status: RetryStatus) {
        activeStreamPartialText = ""
        activeStreamPartialReasoning = ""
        activeStreamPartialReasoningDurationMS = nil
        activeStreamPartialUsage = nil
        streamingState = nil
        phase = .retrying(turnID: turnID, stepIndex: stepIndex, retry: status)
        publishSnapshot()
    }

    private func updateStreamingProgress(
        turnID: UUID,
        stepIndex: Int,
        text: String,
        reasoning: String,
        reasoningStartedAt: Date?,
        reasoningDurationMilliseconds: Int64?,
        toolCalls: [ToolCallRecord],
        toolStates: [String: ToolExecutionState],
        usage: TokenUsage?
    ) {
        if case .retrying = phase {
            phase = .running(turnID: turnID, stepIndex: stepIndex)
        }
        activeStreamPartialText = text
        activeStreamPartialReasoning = reasoning
        activeStreamPartialReasoningDurationMS = reasoningDurationMilliseconds
        activeStreamPartialUsage = usage
        streamingState = StreamingTurnState(
            turnID: turnID,
            stepIndex: stepIndex,
            accumulatedText: text,
            accumulatedReasoning: reasoning,
            reasoningStartedAt: reasoningStartedAt,
            reasoningDurationMilliseconds: reasoningDurationMilliseconds,
            activeToolCalls: toolCalls,
            toolStates: toolStates,
            latestUsage: usage
        )
        publishSnapshot()
    }

    @discardableResult
    private func persistPartialAssistantOutputIfPresent(
        turnID: UUID,
        modelID: String,
        finishReason: AssistantFinishReason,
        leadingPayload: SessionEventPayload? = nil
    ) async -> Bool {
        let partialText = activeStreamPartialText
        let partialReasoning = activeStreamPartialReasoning
        let partialReasoningDurationMS = activeStreamPartialReasoningDurationMS
        let partialUsage = activeStreamPartialUsage
        activeStreamPartialText = ""
        activeStreamPartialReasoning = ""
        activeStreamPartialReasoningDurationMS = nil
        activeStreamPartialUsage = nil

        let hasVisible = !partialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !partialReasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasVisible else { return false }

        let assistantPayload: SessionEventPayload = .assistantTurn(
            AssistantTurnEvent(
                text: partialText,
                reasoning: partialReasoning.isEmpty ? nil : partialReasoning,
                reasoningDurationMilliseconds: partialReasoningDurationMS,
                toolCalls: [],
                usage: partialUsage,
                modelID: modelID,
                finishReason: finishReason
            )
        )
        if let leadingPayload {
            if let (_, partialProjection) = try? await sessionStore.appendBatch(
                [leadingPayload, assistantPayload],
                to: sessionID,
                turnID: turnID
            ) {
                latestProjection = partialProjection
                return true
            }
            return false
        }
        if let (_, partialProjection) = try? await sessionStore.append(
            assistantPayload,
            to: sessionID,
            turnID: turnID
        ) {
            latestProjection = partialProjection
            return true
        }
        return false
    }

    private func executeToolBatchWithApprovalTracking(
        calls: [ToolCallRecord],
        turnID: UUID,
        stepIndex _: Int
    ) async -> ToolBatchExecutionResult {
        let runtimeContext = RuntimeSessionContext(
            sessionID: sessionID,
            workingDirectory: workingDirectory
        )

        return await toolExecutionEngine.executeBatchWithClosure(
            calls,
            runtimeContext: runtimeContext,
            workspaceBinding: latestProjection?.workspaceBinding ?? .shared(workspaceID: nil),
            runtime: runtime,
            turnID: turnID,
            shouldYieldBeforeNextWave: { [weak self] in
                guard let self else { return false }
                return await self.hasSteeringPrompts()
            },
            onToolStateChanged: { [weak self] callID, state in
                await self?.updateLiveToolState(callID: callID, state: state)
            }
        )
    }

    private func updateLiveToolState(callID: String, state: ToolExecutionState) {
        guard liveToolStates[callID] != state else { return }
        liveToolStates[callID] = state
        publishSnapshot()
    }

    private func suspendIfPauseRequested(turnID: UUID) async throws {
        guard let reason = pauseReason else { return }
        let gate = PauseResumeGate()
        pauseGate = gate
        phase = .paused(turnID: turnID, reason: reason)
        publishSnapshot()
        try await gate.wait()
        try Task.checkCancellation()
    }

    private func handleTurnFailure(
        turnID: UUID,
        domain: ErrorDomain,
        category: TurnFailureCategory,
        code: String,
        message: String,
        httpStatusCode: Int?,
        error: Error,
        gates: [PromptCompletionGate<TurnRunSummary>]
    ) async {
        isSteerPreemptingLLMStream = false
        activeLLMStreamTask = nil
        let modelID = configuration.modelID ?? llmProvider.defaultModelID
        _ = await persistPartialAssistantOutputIfPresent(
            turnID: turnID,
            modelID: modelID,
            finishReason: .error
        )
        let redactedMessage = redactor?.redact(message) ?? message
        await hookPipeline.runOnError(
            ErrorHookContext(
                sessionID: sessionID,
                turnID: turnID,
                domain: domain,
                code: code,
                message: redactedMessage
            )
        )
        let failureEvent = TurnFailedEvent(
            domain: domain,
            category: category,
            code: code,
            message: redactedMessage,
            httpStatusCode: httpStatusCode
        )
        if let (_, failedProjection) = try? await sessionStore.append(
            .turnFailed(failureEvent),
            to: sessionID,
            turnID: turnID
        ) {
            latestProjection = failedProjection
        }
        if !promptQueue.isEmpty {
            isQueueHeld = true
        }
        streamingState = nil
        liveToolStates = [:]
        phase = .failed(turnID: turnID, failure: failureEvent)
        activeTurnTask = nil
        publishSnapshot()
        for gate in gates {
            gate.finish(with: .failure(error))
        }
    }

    private func validatePrompt(
        text: String,
        attachments: [AttachmentDescriptor],
        mode: PromptDispatchMode
    ) throws -> QueuedPrompt {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else {
            throw OrchestratorError.emptyPrompt
        }
        return QueuedPrompt(text: trimmed, attachments: attachments, mode: mode)
    }

    private func scheduleAutoTitleIfNeeded(
        userMessage: String,
        attachmentNames: [String],
        assistantMessage: String,
        modelID: String
    ) {
        guard let generator = titleGenerator, titleGenerationTask == nil else { return }
        guard let proj = latestProjection, proj.titleSource == .untitled, !proj.isSubagent else { return }

        let context = SessionTitleContext(
            sessionID: sessionID,
            userMessage: userMessage,
            assistantMessage: assistantMessage,
            attachmentNames: attachmentNames
        )
        let provider = llmProvider
        let store = sessionStore
        let sid = sessionID

        titleGenerationTask = Task { [weak self] in
            defer {
                Task { [weak self] in
                    await self?.clearTitleGenerationTask()
                }
            }
            guard let generated = await generator.generateTitle(
                context: context,
                defaultProvider: provider,
                defaultModelID: modelID
            ) else {
                return
            }
            if let updated = try? await store.applyAutoTitle(sid, title: generated, allowUpdatingAuto: false) {
                await self?.applyUpdatedTitleProjection(updated)
            }
        }
    }

    private func applyUpdatedTitleProjection(_ updated: SessionProjection) {
        if let current = latestProjection, updated.latestSequence < current.latestSequence {
            latestProjection = SessionProjection(
                sessionID: current.sessionID,
                title: updated.title,
                titleSource: updated.titleSource,
                createdAt: current.createdAt,
                updatedAt: current.updatedAt,
                status: current.status,
                activeRuntimeID: current.activeRuntimeID,
                workingDirectory: current.workingDirectory,
                workspaceBinding: current.workspaceBinding,
                agentDriverID: current.agentDriverID,
                externalSessionID: current.externalSessionID,
                latestSequence: current.latestSequence,
                activeLeafID: current.activeLeafID,
                turnCount: current.turnCount,
                lastMessagePreview: current.lastMessagePreview,
                latestCompactionEpoch: current.latestCompactionEpoch,
                totalInputTokens: current.totalInputTokens,
                totalOutputTokens: current.totalOutputTokens,
                totalCachedInputTokens: current.totalCachedInputTokens,
                parentSessionID: current.parentSessionID,
                subagentRole: current.subagentRole
            )
        } else {
            latestProjection = updated
        }
        publishSnapshot()
    }

    private func clearTitleGenerationTask() {
        titleGenerationTask = nil
    }

    @discardableResult
    private func publishSnapshot() -> OrchestratorSnapshot {
        let snapshot = OrchestratorSnapshot(
            sessionID: sessionID,
            phase: phase,
            workingDirectory: workingDirectory,
            queuedPrompts: promptQueue.snapshot,
            isQueueHeld: isQueueHeld,
            epochIndex: epochIndex,
            lastStaticPrefixFingerprint: lastStaticPrefixFingerprint,
            streaming: streamingState,
            activePlan: activePlan,
            projection: latestProjection,
            cacheMetrics: cacheMetrics,
            liveToolStates: liveToolStates
        )
        broadcaster.send(snapshot)
        return snapshot
    }
}
