import CryptoKit
import Foundation
import MiniRuntimeSPI

/// Lightweight, self-contained conversational engine for Pure Chat sessions.
///
/// Architecture invariant:
/// - Zero dependency on `ExecutionRuntime`, `FileEditGuard`, `PlanStore`, or `BackgroundProcessRegistry`.
/// - Optionally accepts a pure-Swift `PureChatToolExecutor` (remote MCP only) for multi-step remote tool calling;
///   when `toolExecutor == nil` or no remote tools are connected, sends `tools: []` in a single conversational pass.
public actor PureChatEngine {
    private enum TurnMode {
        case sendNew(promptText: String, attachments: [AttachmentDescriptor])
        case editUser(parentID: UUID?, promptText: String, attachments: [AttachmentDescriptor])
        case regenerate(anchorUserID: UUID)
        case retryFromFrontier(frontierMessageID: UUID)
        case continueFrom(leafMessageID: UUID, restoreWithoutCommitOnEarlyCancel: Bool)
    }

    public nonisolated let chatID: PureChatID
    public let llmProvider: any LLMProvider
    public let store: PureChatStore
    public let redactor: Redactor?
    public let configuration: PureChatEngineConfiguration
    public let toolExecutor: (any PureChatToolExecutor)?
    public let storageLayout: WorkspaceStorageLayout?
    public let mediaCache: ContentAddressedMediaCache
    public let multimodalPipeline: MultimodalContextPipeline
    public let titleGenerator: (any SessionTitleGenerating)?

    private let retryingProvider: any LLMProvider
    private let broadcaster: StateBroadcaster<PureChatSnapshot>

    private var phase: PureChatPhase = .idle
    private var streamingState: PureChatStreamingState?
    private var latestSummary: PureChatSummary?
    private var cacheMetrics: SessionCacheMetrics = .zero
    private var liveToolStates: [String: ToolExecutionState] = [:]
    private var lastPrefixFingerprint: String?
    private var promptQueue = PromptQueueStorage<PureChatTurnSummary>()
    private var isQueueHeld: Bool = false
    private var drainTask: Task<Void, Never>?
    private var activeTurnTask: Task<Void, Never>?
    private var activeLLMStreamTask: Task<LLMResponse, Error>?
    private var titleGenerationTask: Task<Void, Never>?
    private var isSteerPreemptingLLMStream: Bool = false
    private var activeStreamPartialText: String = ""
    private var activeStreamPartialReasoning: String = ""
    private var activeStreamPartialUsage: TokenUsage?
    private var activeMutationOperation: String?
    private var pendingCancelReason: String?

    public init(
        chatID: PureChatID,
        llmProvider: any LLMProvider,
        store: PureChatStore,
        redactor: Redactor? = nil,
        toolExecutor: (any PureChatToolExecutor)? = nil,
        storageLayout: WorkspaceStorageLayout? = nil,
        mediaCache: ContentAddressedMediaCache = ContentAddressedMediaCache(),
        retryPolicy: LLMRetryPolicy = .standard,
        configuration: PureChatEngineConfiguration = PureChatEngineConfiguration(),
        titleGenerator: (any SessionTitleGenerating)? = nil,
        retrySleep: @escaping LLMRetryingProvider.SleepFunction = { duration in
            if duration > .zero {
                try await Task.sleep(for: duration)
            }
        },
        retryRandomUnit: @escaping LLMRetryingProvider.RandomUnitFunction = { Double.random(in: 0.0...1.0) }
    ) {
        self.chatID = chatID
        self.llmProvider = llmProvider
        self.store = store
        self.redactor = redactor
        self.toolExecutor = toolExecutor
        self.storageLayout = storageLayout
        self.mediaCache = mediaCache
        self.multimodalPipeline = MultimodalContextPipeline(mediaCache: mediaCache)
        self.configuration = configuration
        self.titleGenerator = titleGenerator
        self.retryingProvider = LLMRetryingProvider(
            wrapping: llmProvider,
            policy: retryPolicy,
            sleep: retrySleep,
            randomUnit: retryRandomUnit
        )
        self.broadcaster = StateBroadcaster(initialState: PureChatSnapshot(chatID: chatID))
    }

    public nonisolated var currentSnapshot: PureChatSnapshot {
        broadcaster.currentState
    }

    public nonisolated func subscribeState(
        bufferingPolicy: AsyncStream<PureChatSnapshot>.Continuation.BufferingPolicy = .bufferingNewest(64)
    ) -> AsyncStream<PureChatSnapshot> {
        broadcaster.subscribe(bufferingPolicy: bufferingPolicy)
    }

    /// Awaits any in-flight asynchronous session title generation task (primarily for deterministic testing).
    public func waitForTitleGeneration() async {
        await titleGenerationTask?.value
    }

    @discardableResult
    public func syncFromStore() async throws -> PureChatSnapshot {
        guard let summary = try await store.summary(for: chatID) else {
            throw PureChatError.chatNotFound(chatID)
        }
        latestSummary = summary
        return publishSnapshot()
    }

    /// Enqueues a user message with explicit dispatch priority (`.followUp` FIFO or `.steer` preemption).
    @discardableResult
    public func enqueuePrompt(
        _ text: String,
        attachments: [AttachmentDescriptor] = [],
        mode: PromptDispatchMode = .followUp
    ) async throws -> UUID {
        let prompt = try validatePrompt(text: text, attachments: attachments, mode: mode)
        guard activeMutationOperation == nil else {
            throw PureChatError.notIdleForMutation(operation: "enqueuePrompt")
        }
        guard let existingSummary = try await store.summary(for: chatID) else {
            throw PureChatError.chatNotFound(chatID)
        }
        guard activeMutationOperation == nil else {
            throw PureChatError.notIdleForMutation(operation: "enqueuePrompt")
        }
        guard promptQueue.count < configuration.maxQueuedPrompts else {
            throw PureChatError.promptQueueFull(limit: configuration.maxQueuedPrompts)
        }
        latestSummary = existingSummary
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

    /// Sends a user message (with optional multimodal attachments) onto the active branch and awaits completion.
    @discardableResult
    public func sendPrompt(
        _ text: String,
        attachments: [AttachmentDescriptor] = [],
        mode: PromptDispatchMode = .followUp
    ) async throws -> PureChatTurnSummary {
        let prompt = try validatePrompt(text: text, attachments: attachments, mode: mode)
        guard activeMutationOperation == nil else {
            throw PureChatError.notIdleForMutation(operation: "sendPrompt")
        }
        guard let existingSummary = try await store.summary(for: chatID) else {
            throw PureChatError.chatNotFound(chatID)
        }
        guard activeMutationOperation == nil else {
            throw PureChatError.notIdleForMutation(operation: "sendPrompt")
        }
        guard promptQueue.count < configuration.maxQueuedPrompts else {
            throw PureChatError.promptQueueFull(limit: configuration.maxQueuedPrompts)
        }
        latestSummary = existingSummary
        let gate = PromptCompletionGate<PureChatTurnSummary>()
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

    /// Switches the active branch to `messageID`, descending via sticky branch selections.
    @discardableResult
    public func switchBranch(to messageID: UUID) async throws -> PureChatSnapshot {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw PureChatError.notIdleForMutation(operation: "switchBranch")
        }
        activeMutationOperation = "switchBranch"
        defer { activeMutationOperation = nil }
        let (summary, _) = try await store.switchBranch(to: messageID, in: chatID)
        latestSummary = summary
        streamingState = nil
        phase = .idle
        return publishSnapshot()
    }

    /// Non-destructively edits an existing `.user` message by creating a sibling node under its parent
    /// and streaming a fresh assistant reply on the new branch.
    @discardableResult
    public func editMessage(
        targetMessageID: UUID,
        newText: String,
        attachments: [AttachmentDescriptor]? = nil
    ) async throws -> PureChatTurnSummary {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw PureChatError.notIdleForMutation(operation: "editMessage")
        }
        activeMutationOperation = "editMessage"
        let gate = PromptCompletionGate<PureChatTurnSummary>()
        do {
            let tree = try await store.loadTree(for: chatID)
            guard let target = tree.node(id: targetMessageID) else {
                throw PureChatError.messageNotFound(targetMessageID)
            }
            guard target.role == .user else {
                throw PureChatError.invalidOperationTarget(reason: "Only user messages can be edited.")
            }
            let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveAttachments = attachments ?? target.attachments
            guard !trimmed.isEmpty || !effectiveAttachments.isEmpty else {
                throw PureChatError.emptyPrompt
            }
            if let summary = try await store.summary(for: chatID) {
                latestSummary = summary
            }
            isQueueHeld = false
            let turnTask = Task {
                await self.executeTurn(
                    mode: .editUser(parentID: target.parentID, promptText: trimmed, attachments: effectiveAttachments),
                    primaryGate: gate
                )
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

    /// Non-destructively regenerates an assistant reply anchored to the owning `.user` message of `fromMessageID`.
    /// Cancelling or failing before completion leaves SQLite untouched (zero orphan nodes).
    @discardableResult
    public func regenerateResponse(fromMessageID: UUID) async throws -> PureChatTurnSummary {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw PureChatError.notIdleForMutation(operation: "regenerateResponse")
        }
        activeMutationOperation = "regenerateResponse"
        let gate = PromptCompletionGate<PureChatTurnSummary>()
        do {
            let tree = try await store.loadTree(for: chatID)
            guard tree.node(id: fromMessageID) != nil else {
                throw PureChatError.messageNotFound(fromMessageID)
            }
            let pathToTarget = tree.pathToNode(fromMessageID)
            guard let anchorUser = pathToTarget.last(where: { $0.role == .user }) else {
                throw PureChatError.invalidOperationTarget(reason: "No owning user message found to regenerate from.")
            }
            if let summary = try await store.summary(for: chatID) {
                latestSummary = summary
            }
            isQueueHeld = false
            let turnTask = Task {
                await self.executeTurn(mode: .regenerate(anchorUserID: anchorUser.id), primaryGate: gate)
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

    /// Recovers a failed or cancelled PureChat turn in place by atomically pruning its terminal
    /// `.turnStatus` leaf (and any incomplete text-only `.assistant` leaf from that failed step)
    /// and resuming directly from the preceding healthy frontier (`.user` or last `.tool` message).
    /// Never duplicates `.user`, never discards completed MCP tool steps, and never creates error branches.
    @discardableResult
    public func retryTurn(fromStatusMessageID: UUID) async throws -> PureChatTurnSummary {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw PureChatError.notIdleForMutation(operation: "retryTurn")
        }
        activeMutationOperation = "retryTurn"
        let gate = PromptCompletionGate<PureChatTurnSummary>()
        do {
            let recovery = try await store.prepareRecoveryFrontier(
                for: chatID,
                fromStatusMessageID: fromStatusMessageID,
                mode: .terminalStatusAndIncompleteAssistant
            )
            guard let frontierID = recovery.frontierMessageID else {
                throw PureChatError.invalidOperationTarget(reason: "No preceding message frontier found to retry from.")
            }
            latestSummary = recovery.summary
            isQueueHeld = false
            let turnTask = Task {
                await self.executeTurn(mode: .retryFromFrontier(frontierMessageID: frontierID), primaryGate: gate)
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

    /// Continues generation from an interrupted, cancelled, or `maxTokens`-truncated leaf message
    /// without persisting a synthetic user prompt bubble or leaving a stuck status card behind.
    @discardableResult
    public func continueResponse(fromMessageID: UUID) async throws -> PureChatTurnSummary {
        guard activeMutationOperation == nil, !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw PureChatError.notIdleForMutation(operation: "continueResponse")
        }
        activeMutationOperation = "continueResponse"
        let gate = PromptCompletionGate<PureChatTurnSummary>()
        do {
            let tree = try await store.loadTree(for: chatID)
            guard let targetNode = tree.node(id: fromMessageID) else {
                throw PureChatError.messageNotFound(fromMessageID)
            }

            let effectiveLeafID: UUID
            let restoreWithoutCommit: Bool
            switch targetNode.role {
            case .turnStatus:
                let recovery = try await store.prepareRecoveryFrontier(
                    for: chatID,
                    fromStatusMessageID: fromMessageID,
                    mode: .terminalStatusOnly
                )
                guard let frontierID = recovery.frontierMessageID else {
                    throw PureChatError.invalidOperationTarget(reason: "No preceding message frontier found to continue from.")
                }
                latestSummary = recovery.summary
                effectiveLeafID = frontierID
                restoreWithoutCommit = false
            case .assistant:
                if let summary = try await store.summary(for: chatID) {
                    latestSummary = summary
                }
                effectiveLeafID = fromMessageID
                restoreWithoutCommit = true
            default:
                throw PureChatError.invalidOperationTarget(
                    reason: "continueResponse requires a terminal turnStatus message or a truncated assistant message."
                )
            }

            isQueueHeld = false
            let turnTask = Task {
                await self.executeTurn(
                    mode: .continueFrom(
                        leafMessageID: effectiveLeafID,
                        restoreWithoutCommitOnEarlyCancel: restoreWithoutCommit
                    ),
                    primaryGate: gate
                )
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

    public func cancelCurrentTurn(reason: String = "Cancelled by user", clearQueue: Bool = false) async {
        pendingCancelReason = reason
        isSteerPreemptingLLMStream = false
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
            let activeID: UUID? = {
                switch phase {
                case .running(let id), .retrying(let id, _), .executingTools(let id, _, _): return id
                case .stopping(let id), .failed(let id, _), .cancelled(let id, _): return id
                case .idle: return nil
                }
            }()
            phase = .stopping(turnID: activeID)
            publishSnapshot()
        }
        activeLLMStreamTask?.cancel()
        active?.cancel()
        if let active {
            await active.value
        }
        pendingCancelReason = nil
        publishSnapshot()
    }

    public func flushDurabilityCheckpoint() async throws {
        try await store.checkpointWAL()
    }

    // MARK: - Drain Loop & Turn Execution

    private func removeQueuedPromptIfPending(id: UUID) {
        if promptQueue.remove(id: id) != nil {
            if promptQueue.isEmpty {
                isQueueHeld = false
            }
            publishSnapshot()
        }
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

    private func finishDirectTurnTask() {
        activeTurnTask = nil
        startDrainLoopIfReady()
    }

    private func launchNextQueuedTurnIfReady() -> Task<Void, Never>? {
        guard activeTurnTask == nil else { return nil }
        guard !isQueueHeld else { return nil }
        guard let entry = promptQueue.popNext() else { return nil }

        let turnID = UUID()
        pendingCancelReason = nil
        phase = .running(turnID: turnID)
        streamingState = nil
        publishSnapshot()

        let turnTask = Task { [weak self] in
            guard let self else { return }
            await self.executeTurn(
                turnID: turnID,
                mode: .sendNew(promptText: entry.prompt.text, attachments: entry.prompt.attachments),
                primaryGate: entry.gate
            )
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
            currentTask = launchNextQueuedTurnIfReady()
        }
    }

    private func executeTurn(
        turnID: UUID = UUID(),
        mode: TurnMode,
        primaryGate: PromptCompletionGate<PureChatTurnSummary>?
    ) async {
        var attachedGates: [PromptCompletionGate<PureChatTurnSummary>] = primaryGate.map { [$0] } ?? []
        var isRegeneratingWithoutCommit = false
        var currentParentID: UUID?
        var effectiveModelID = configuration.modelID ?? llmProvider.defaultModelID

        do {
            try Task.checkCancellation()

            let anchorID: UUID
            let baseSummary: PureChatSummary
            var turnUserPrompt = ""
            var turnAttachmentNames: [String] = []
            var isContinuationFirstStep = false
            switch mode {
            case .sendNew(let promptText, let attachments):
                let (userMsg, userSummary) = try await store.appendMessage(
                    role: .user,
                    text: promptText,
                    attachments: attachments,
                    to: chatID,
                    parentID: .activeLeaf
                )
                anchorID = userMsg.id
                baseSummary = userSummary
                latestSummary = userSummary
                turnUserPrompt = promptText
                turnAttachmentNames = attachments.map(\.filename)

            case .editUser(let parentID, let promptText, let attachments):
                let (userMsg, userSummary) = try await store.appendMessage(
                    role: .user,
                    text: promptText,
                    attachments: attachments,
                    to: chatID,
                    parentID: .explicit(parentID)
                )
                anchorID = userMsg.id
                baseSummary = userSummary
                latestSummary = userSummary
                turnUserPrompt = promptText
                turnAttachmentNames = attachments.map(\.filename)

            case .regenerate(let existingUserID):
                isRegeneratingWithoutCommit = true
                anchorID = existingUserID
                guard let current = try await store.summary(for: chatID) else {
                    throw PureChatError.chatNotFound(chatID)
                }
                baseSummary = current
                latestSummary = current

            case .retryFromFrontier(let frontierMessageID):
                isRegeneratingWithoutCommit = false
                anchorID = frontierMessageID
                guard let current = try await store.summary(for: chatID) else {
                    throw PureChatError.chatNotFound(chatID)
                }
                baseSummary = current
                latestSummary = current

            case .continueFrom(let leafMessageID, let restoreWithoutCommit):
                isRegeneratingWithoutCommit = restoreWithoutCommit
                isContinuationFirstStep = true
                anchorID = leafMessageID
                guard let current = try await store.summary(for: chatID) else {
                    throw PureChatError.chatNotFound(chatID)
                }
                baseSummary = current
                latestSummary = current
            }

            if baseSummary.titleSource == .untitled, titleGenerationTask == nil {
                if turnUserPrompt.isEmpty, turnAttachmentNames.isEmpty,
                   let tree = try? await store.loadTree(for: chatID),
                   let firstUser = tree.activePath.first(where: { $0.role == .user }) {
                    turnUserPrompt = firstUser.text
                    turnAttachmentNames = firstUser.attachments.map(\.filename)
                }
                scheduleAutoTitleIfNeeded(
                    userMessage: turnUserPrompt,
                    attachmentNames: turnAttachmentNames,
                    assistantMessage: "",
                    modelID: effectiveModelID
                )
            }

            let effectiveSystemPrompt = (baseSummary.systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? baseSummary.systemPrompt!.trimmingCharacters(in: .whitespacesAndNewlines)
                : configuration.baseSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

            // Snapshot remote MCP tool definitions once per turn for KV-Cache prefix stability.
            let turnTools = (await toolExecutor?.availableToolDefinitions() ?? []).sorted { $0.name < $1.name }

            currentParentID = anchorID
            var totalUsage = TokenUsage(inputTokens: 0, outputTokens: 0, cachedInputTokens: 0)
            var finalText = ""
            var finalReasoning: String?
            var finalFinishReason: AssistantFinishReason = .stop
            var finalSummary = baseSummary

            let configuredMaxSteps: Int? = (toolExecutor != nil && !turnTools.isEmpty) ? configuration.maxToolSteps : nil
            effectiveModelID = configuration.modelID ?? llmProvider.defaultModelID

            var stepIndex = 0
            while configuredMaxSteps.map({ stepIndex < $0 }) ?? true {
                stepIndex += 1
                try Task.checkCancellation()

                if let parent = currentParentID, let steeredAnchor = try await injectSteeringMessagesIfAvailable(parentID: parent) {
                    isRegeneratingWithoutCommit = false
                    currentParentID = steeredAnchor.messageID
                    finalSummary = steeredAnchor.summary
                    attachedGates.append(contentsOf: steeredAnchor.gates)
                }

                let stepParentID = currentParentID ?? anchorID
                phase = .running(turnID: turnID)
                streamingState = PureChatStreamingState(
                    turnID: turnID,
                    parentMessageID: stepParentID
                )
                publishSnapshot()

                let history = try await store.activePathMessages(for: chatID, throughMessageID: stepParentID)
                let (request, fingerprint) = await buildRequest(
                    systemPrompt: effectiveSystemPrompt,
                    history: history,
                    tools: turnTools,
                    modelID: effectiveModelID,
                    appendContinuationCue: isContinuationFirstStep
                )
                isContinuationFirstStep = false

                let isPrefixStable = (lastPrefixFingerprint == nil || lastPrefixFingerprint == fingerprint)
                lastPrefixFingerprint = fingerprint

                if let steeredAnchor = try await injectSteeringMessagesIfAvailable(parentID: stepParentID) {
                    isRegeneratingWithoutCommit = false
                    currentParentID = steeredAnchor.messageID
                    finalSummary = steeredAnchor.summary
                    attachedGates.append(contentsOf: steeredAnchor.gates)
                    continue
                }

                let response: LLMResponse
                do {
                    response = try await streamPureChatStep(
                        request: request,
                        turnID: turnID,
                        parentMessageID: stepParentID
                    )
                } catch is CancellationError where isSteerPreemptingLLMStream && !Task.isCancelled {
                    isSteerPreemptingLLMStream = false
                    streamingState = nil
                    if let partial = await persistPartialAssistantIfPresent(
                        parentID: stepParentID,
                        modelID: effectiveModelID,
                        finishReason: .cancelled
                    ) {
                        isRegeneratingWithoutCommit = false
                        currentParentID = partial.message.id
                        finalSummary = partial.summary
                    }

                    if let parent = currentParentID, let steeredAnchor = try await injectSteeringMessagesIfAvailable(parentID: parent) {
                        isRegeneratingWithoutCommit = false
                        currentParentID = steeredAnchor.messageID
                        finalSummary = steeredAnchor.summary
                        attachedGates.append(contentsOf: steeredAnchor.gates)
                    }
                    publishSnapshot()
                    continue
                }

                let hasVisibleResponse = !response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !(response.reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !response.toolCalls.isEmpty

                if response.finishReason == .error {
                    activeStreamPartialText = ""
                    activeStreamPartialReasoning = ""
                    activeStreamPartialUsage = nil
                    if hasVisibleResponse {
                        let (assistantMsg, assistantSummary) = try await store.appendMessage(
                            role: .assistant,
                            text: response.text,
                            reasoningBlocks: response.reasoningBlocks,
                            toolCalls: [],
                            usage: response.usage,
                            modelID: response.modelID,
                            finishReason: .error,
                            to: chatID,
                            parentID: .explicit(stepParentID)
                        )
                        isRegeneratingWithoutCommit = false
                        currentParentID = assistantMsg.id
                        latestSummary = assistantSummary
                        finalSummary = assistantSummary
                    }
                    let msg = hasVisibleResponse
                        ? "The model stopped generating due to a safety filter or refusal."
                        : "Model terminated response with an error finish reason."
                    throw FatalTurnError(category: .contentFiltered, code: "content_filtered", message: msg)
                }

                totalUsage = TokenUsage(
                    inputTokens: totalUsage.inputTokens + response.usage.inputTokens,
                    outputTokens: totalUsage.outputTokens + response.usage.outputTokens,
                    cachedInputTokens: totalUsage.cachedInputTokens + response.usage.cachedInputTokens
                )
                cacheMetrics = SessionCacheMetrics(
                    totalSteps: cacheMetrics.totalSteps + 1,
                    prefixStableSteps: cacheMetrics.prefixStableSteps + (isPrefixStable ? 1 : 0),
                    prefixInvalidations: cacheMetrics.prefixInvalidations + (isPrefixStable ? 0 : 1),
                    totalInputTokens: cacheMetrics.totalInputTokens + response.usage.inputTokens,
                    totalCachedInputTokens: cacheMetrics.totalCachedInputTokens + response.usage.cachedInputTokens,
                    totalOutputTokens: cacheMetrics.totalOutputTokens + response.usage.outputTokens,
                    compactionCount: 0
                )

                // If steering arrived right as the LLM emitted tool calls, skip tools and steer immediately.
                if !response.toolCalls.isEmpty && promptQueue.hasSteering {
                    activeStreamPartialText = ""
                    activeStreamPartialReasoning = ""
                    activeStreamPartialUsage = nil
                    let hasVisible = !response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || !(response.reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if hasVisible {
                        let (assistantMsg, assistantSummary) = try await store.appendMessage(
                            role: .assistant,
                            text: response.text,
                            reasoningBlocks: response.reasoningBlocks,
                            toolCalls: [],
                            usage: response.usage,
                            modelID: response.modelID,
                            finishReason: .cancelled,
                            to: chatID,
                            parentID: .explicit(stepParentID)
                        )
                        isRegeneratingWithoutCommit = false
                        currentParentID = assistantMsg.id
                        latestSummary = assistantSummary
                        finalSummary = assistantSummary
                    }
                    streamingState = nil
                    if let parent = currentParentID, let steeredAnchor = try await injectSteeringMessagesIfAvailable(parentID: parent) {
                        isRegeneratingWithoutCommit = false
                        currentParentID = steeredAnchor.messageID
                        finalSummary = steeredAnchor.summary
                        attachedGates.append(contentsOf: steeredAnchor.gates)
                    }
                    publishSnapshot()
                    continue
                }

                let hasRemainingBudget = configuredMaxSteps.map { stepIndex < $0 } ?? true
                let shouldExecuteTools = !response.toolCalls.isEmpty && toolExecutor != nil && !turnTools.isEmpty && hasRemainingBudget
                let effectiveFinishReason: AssistantFinishReason = shouldExecuteTools
                    ? .toolCalls
                    : (response.finishReason == .toolCalls ? .stop : response.finishReason)

                activeStreamPartialText = ""
                activeStreamPartialReasoning = ""
                activeStreamPartialUsage = nil

                let (assistantMsg, assistantSummary) = try await store.appendMessage(
                    role: .assistant,
                    text: response.text,
                    reasoningBlocks: response.reasoningBlocks,
                    toolCalls: shouldExecuteTools ? response.toolCalls : [],
                    usage: response.usage,
                    modelID: response.modelID,
                    finishReason: effectiveFinishReason,
                    to: chatID,
                    parentID: .explicit(stepParentID)
                )
                isRegeneratingWithoutCommit = false
                currentParentID = assistantMsg.id
                latestSummary = assistantSummary
                finalSummary = assistantSummary
                finalText = response.text
                finalReasoning = response.reasoning
                finalFinishReason = effectiveFinishReason

                if shouldExecuteTools, let executor = toolExecutor {
                    streamingState = nil
                    liveToolStates = Dictionary(
                        uniqueKeysWithValues: response.toolCalls.map { ($0.callID, ToolExecutionState.queued) }
                    )
                    phase = .executingTools(turnID: turnID, stepIndex: stepIndex, activeToolCalls: response.toolCalls)
                    publishSnapshot()

                    let batchResult = await executor.executeWithClosure(
                        calls: response.toolCalls,
                        chatID: chatID,
                        turnID: turnID,
                        emitProgress: { _ in },
                        onToolStateChanged: { [weak self] callID, state in
                            await self?.updateLiveToolState(callID: callID, state: state)
                        }
                    )

                    liveToolStates = [:]
                    if !batchResult.outcomes.isEmpty {
                        if let (toolMsg, toolSummary) = try? await store.appendMessage(
                            role: .tool,
                            text: "",
                            toolResults: batchResult.outcomes.map(\.result),
                            to: chatID,
                            parentID: .explicit(assistantMsg.id)
                        ) {
                            currentParentID = toolMsg.id
                            latestSummary = toolSummary
                            finalSummary = toolSummary
                        }
                    }

                    switch batchResult.termination {
                    case .completed:
                        continue
                    case .cancelled:
                        throw CancellationError()
                    case .failed(let toolError):
                        throw toolError
                    }
                }

                if let parent = currentParentID, let steeredAnchor = try await injectSteeringMessagesIfAvailable(parentID: parent) {
                    currentParentID = steeredAnchor.messageID
                    finalSummary = steeredAnchor.summary
                    attachedGates.append(contentsOf: steeredAnchor.gates)
                    continue
                }

                break
            }

            streamingState = nil
            liveToolStates = [:]
            phase = .idle
            publishSnapshot()

            let summary = PureChatTurnSummary(
                turnID: turnID,
                finalText: finalText,
                finalReasoning: finalReasoning,
                finishReason: finalFinishReason,
                usage: totalUsage,
                latestSequence: finalSummary.latestSequence
            )
            activeTurnTask = nil
            Self.finishGates(attachedGates, with: .success(summary))
        } catch is CancellationError {
            isSteerPreemptingLLMStream = false
            activeLLMStreamTask = nil
            let reason = pendingCancelReason ?? "Cancelled by user"
            if !promptQueue.isEmpty {
                isQueueHeld = true
            }
            if let parentID = currentParentID,
               let partial = await persistPartialAssistantIfPresent(
                parentID: parentID,
                modelID: effectiveModelID,
                finishReason: .cancelled
               ) {
                isRegeneratingWithoutCommit = false
                currentParentID = partial.message.id
            }

            if isRegeneratingWithoutCommit {
                // Regenerate / continue cancelled before emitting any content: leave SQLite untouched.
                streamingState = nil
                liveToolStates = [:]
                phase = .idle
            } else {
                let targetParent: TreeParentTarget = currentParentID.map { .explicit($0) } ?? .activeLeaf
                if let (_, summary) = try? await store.appendTurnStatus(
                    .cancelled(TurnCancelledEvent(reason: reason)),
                    to: chatID,
                    parentID: targetParent
                ) {
                    latestSummary = summary
                }
                streamingState = nil
                liveToolStates = [:]
                phase = .cancelled(turnID: turnID, reason: reason)
            }
            publishSnapshot()
            activeTurnTask = nil
            Self.finishGates(attachedGates, with: .failure(CancellationError()))
        } catch let fatal as FatalTurnError {
            let failure = TurnFailedEvent(
                domain: .fatalTurn,
                category: fatal.category,
                code: fatal.code,
                message: redactor?.redact(fatal.message) ?? fatal.message,
                httpStatusCode: fatal.httpStatusCode
            )
            await recordFailure(
                turnID: turnID,
                failure: failure,
                parentID: currentParentID,
                modelID: effectiveModelID
            )
            Self.finishGates(attachedGates, with: .failure(fatal))
        } catch let transient as TransientInfraError {
            let failure = TurnFailedEvent(
                domain: .transientInfra,
                category: transient.category,
                code: transient.code,
                message: redactor?.redact(transient.message) ?? transient.message,
                httpStatusCode: transient.httpStatusCode
            )
            await recordFailure(
                turnID: turnID,
                failure: failure,
                parentID: currentParentID,
                modelID: effectiveModelID
            )
            Self.finishGates(attachedGates, with: .failure(transient))
        } catch {
            let scrubbed = redactor?.redact(error.localizedDescription) ?? error.localizedDescription
            let fatal = FatalTurnError(category: .unknown, code: "chat_turn_error", message: scrubbed)
            let failure = TurnFailedEvent(
                domain: .fatalTurn,
                category: .unknown,
                code: fatal.code,
                message: scrubbed
            )
            await recordFailure(
                turnID: turnID,
                failure: failure,
                parentID: currentParentID,
                modelID: effectiveModelID
            )
            Self.finishGates(attachedGates, with: .failure(fatal))
        }
    }

    private static func finishGates(
        _ gates: [PromptCompletionGate<PureChatTurnSummary>],
        with result: Result<PureChatTurnSummary, Error>
    ) {
        for gate in gates {
            gate.finish(with: result)
        }
    }

    private func injectSteeringMessagesIfAvailable(
        parentID: UUID
    ) async throws -> (messageID: UUID, summary: PureChatSummary, gates: [PromptCompletionGate<PureChatTurnSummary>])? {
        let steered = promptQueue.popAllSteering()
        guard !steered.isEmpty else { return nil }

        var currentParentID = parentID
        var updatedSummary: PureChatSummary?
        var gates: [PromptCompletionGate<PureChatTurnSummary>] = []
        for entry in steered {
            let (userMsg, userSummary) = try await store.appendMessage(
                role: .user,
                text: entry.prompt.text,
                attachments: entry.prompt.attachments,
                to: chatID,
                parentID: .explicit(currentParentID)
            )
            currentParentID = userMsg.id
            latestSummary = userSummary
            updatedSummary = userSummary
            if let gate = entry.gate {
                gates.append(gate)
            }
        }
        publishSnapshot()
        guard let updatedSummary else { return nil }
        return (currentParentID, updatedSummary, gates)
    }

    private func streamPureChatStep(
        request: LLMRequest,
        turnID: UUID,
        parentMessageID: UUID
    ) async throws -> LLMResponse {
        activeStreamPartialText = ""
        activeStreamPartialReasoning = ""
        activeStreamPartialUsage = nil
        isSteerPreemptingLLMStream = false

        let streamTask = Task<LLMResponse, Error> { [self] in
            var accumulator = LLMStreamAccumulator()
            let stream = self.retryingProvider.stream(request)
            for try await event in stream {
                try Task.checkCancellation()
                if case .retrying(let retryStatus) = event {
                    self.updateRetryStatus(turnID: turnID, status: retryStatus)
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
                    parentMessageID: parentMessageID,
                    text: scrubbedText,
                    reasoning: scrubbedReasoning,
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

    private func updateRetryStatus(turnID: UUID, status: RetryStatus) {
        activeStreamPartialText = ""
        activeStreamPartialReasoning = ""
        activeStreamPartialUsage = nil
        streamingState = nil
        phase = .retrying(turnID: turnID, retry: status)
        publishSnapshot()
    }

    private func updateStreamingProgress(
        turnID: UUID,
        parentMessageID: UUID,
        text: String,
        reasoning: String,
        toolCalls: [ToolCallRecord],
        toolStates: [String: ToolExecutionState],
        usage: TokenUsage?
    ) {
        if case .retrying = phase {
            phase = .running(turnID: turnID)
        }
        activeStreamPartialText = text
        activeStreamPartialReasoning = reasoning
        activeStreamPartialUsage = usage
        streamingState = PureChatStreamingState(
            turnID: turnID,
            parentMessageID: parentMessageID,
            accumulatedText: text,
            accumulatedReasoning: reasoning,
            accumulatedToolCalls: toolCalls,
            toolStates: toolStates,
            latestUsage: usage
        )
        publishSnapshot()
    }

    private func persistPartialAssistantIfPresent(
        parentID: UUID,
        modelID: String,
        finishReason: AssistantFinishReason
    ) async -> (message: PureChatMessage, summary: PureChatSummary)? {
        let partialText = activeStreamPartialText
        let partialReasoning = activeStreamPartialReasoning
        let partialUsage = activeStreamPartialUsage
        activeStreamPartialText = ""
        activeStreamPartialReasoning = ""
        activeStreamPartialUsage = nil

        let hasVisible = !partialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !partialReasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasVisible else { return nil }

        let partialReasoningBlocks: [LLMReasoningBlock] = partialReasoning.isEmpty
            ? []
            : [LLMReasoningBlock(origin: nil, kind: .thought, text: partialReasoning)]
        if let persisted = try? await store.appendMessage(
            role: .assistant,
            text: partialText,
            reasoningBlocks: partialReasoningBlocks,
            toolCalls: [],
            usage: partialUsage,
            modelID: modelID,
            finishReason: finishReason,
            to: chatID,
            parentID: .explicit(parentID)
        ) {
            latestSummary = persisted.summary
            return persisted
        }
        return nil
    }

    private func validatePrompt(
        text: String,
        attachments: [AttachmentDescriptor],
        mode: PromptDispatchMode
    ) throws -> QueuedPrompt {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else {
            throw PureChatError.emptyPrompt
        }
        return QueuedPrompt(text: trimmed, attachments: attachments, mode: mode)
    }

    private func recordFailure(
        turnID: UUID,
        failure: TurnFailedEvent,
        parentID: UUID?,
        modelID: String
    ) async {
        isSteerPreemptingLLMStream = false
        activeLLMStreamTask = nil
        var targetParentID = parentID
        if let parentID,
           let partial = await persistPartialAssistantIfPresent(
            parentID: parentID,
            modelID: modelID,
            finishReason: .error
           ) {
            targetParentID = partial.message.id
        }
        let targetParent: TreeParentTarget = targetParentID.map { .explicit($0) } ?? .activeLeaf
        if let (_, summary) = try? await store.appendTurnStatus(
            .failed(failure),
            to: chatID,
            parentID: targetParent
        ) {
            latestSummary = summary
        }
        if !promptQueue.isEmpty {
            isQueueHeld = true
        }
        streamingState = nil
        liveToolStates = [:]
        phase = .failed(turnID: turnID, failure: failure)
        activeTurnTask = nil
        publishSnapshot()
    }

    private func buildRequest(
        systemPrompt: String,
        history: [PureChatMessage],
        tools: [ToolDefinition],
        modelID: String,
        appendContinuationCue: Bool = false
    ) async -> (request: LLMRequest, fingerprint: String) {
        let cacheControl: LLMCacheControl? = configuration.enablePromptCaching ? .ephemeral : nil
        let systemBlocks: [LLMSystemBlock] = systemPrompt.isEmpty
            ? []
            : [LLMSystemBlock(text: systemPrompt, cacheControl: cacheControl)]

        let sortedTools = tools.sorted { $0.name < $1.name }
        let toolCacheControl: LLMCacheControl? = (!sortedTools.isEmpty && configuration.enablePromptCaching) ? .ephemeral : nil

        var fingerprintMaterial = Data(systemPrompt.utf8)
        if !sortedTools.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if let toolBytes = try? encoder.encode(sortedTools) {
                fingerprintMaterial.append(0x00)
                fingerprintMaterial.append(toolBytes)
            }
        }
        let digest = SHA256.hash(data: fingerprintMaterial)
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined()

        let entries: [MultimodalConversationEntry] = history.compactMap { msg in
            switch msg.role {
            case .user:
                return .userTurn(text: msg.text, attachments: msg.attachments)
            case .assistant:
                return .rawMessage(
                    .assistant(
                        text: msg.text,
                        reasoningBlocks: msg.reasoningBlocks,
                        toolCalls: msg.toolCalls
                    )
                )
            case .tool:
                return .toolResults(msg.toolResults)
            case .turnStatus:
                return nil
            }
        }

        let byteSource: (any AttachmentByteSource)? = storageLayout.map(PureChatAttachmentByteSource.init)
        var llmMessages = await multimodalPipeline.materialize(
            entries: entries,
            mode: .pureChat(),
            policy: MultimodalPolicy(capabilities: llmProvider.capabilities),
            byteSource: byteSource
        )

        if appendContinuationCue, llmMessages.last?.role == .assistant {
            llmMessages.append(
                .user("Continue directly from where your previous response stopped without repeating already-written text.")
            )
        }

        // Rolling prompt cache breakpoint on the latest settled history message before the new prompt.
        if configuration.enablePromptCaching, llmMessages.count >= 2 {
            let pinIndex = llmMessages.count - 2
            let pinned = llmMessages[pinIndex]
            llmMessages[pinIndex] = LLMMessage(
                role: pinned.role,
                blocks: pinned.blocks,
                cacheControl: .ephemeral
            )
        }

        let request = LLMRequest(
            sessionID: SessionID(chatID.rawValue),
            epochIndex: 0,
            modelID: modelID,
            systemBlocks: systemBlocks,
            tools: sortedTools,
            toolCacheControl: toolCacheControl,
            messages: llmMessages,
            staticPrefixFingerprint: fingerprint,
            maxOutputTokens: configuration.maxOutputTokens ?? 4_096,
            temperature: configuration.temperature,
            reasoning: configuration.reasoning
        )
        return (request, fingerprint)
    }

    private func scheduleAutoTitleIfNeeded(
        userMessage: String,
        attachmentNames: [String],
        assistantMessage: String,
        modelID: String
    ) {
        guard let generator = titleGenerator, titleGenerationTask == nil else { return }
        guard latestSummary?.titleSource == .untitled else { return }

        let context = SessionTitleContext(
            sessionID: SessionID(chatID.rawValue),
            userMessage: userMessage,
            assistantMessage: assistantMessage,
            attachmentNames: attachmentNames
        )
        let provider = llmProvider
        let store = self.store
        let chatID = self.chatID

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
            if let updated = try? await store.applyAutoTitle(chatID, title: generated, allowUpdatingAuto: false) {
                await self?.applyUpdatedTitleSummary(updated)
            }
        }
    }

    private func applyUpdatedTitleSummary(_ updated: PureChatSummary) {
        if let current = latestSummary, updated.latestSequence < current.latestSequence {
            latestSummary = PureChatSummary(
                id: current.id,
                title: updated.title,
                titleSource: updated.titleSource,
                createdAt: current.createdAt,
                updatedAt: current.updatedAt,
                status: current.status,
                latestSequence: current.latestSequence,
                activeLeafID: current.activeLeafID,
                turnCount: current.turnCount,
                lastMessagePreview: current.lastMessagePreview,
                totalInputTokens: current.totalInputTokens,
                totalOutputTokens: current.totalOutputTokens,
                totalCachedInputTokens: current.totalCachedInputTokens,
                systemPrompt: current.systemPrompt
            )
        } else {
            latestSummary = updated
        }
        publishSnapshot()
    }

    private func clearTitleGenerationTask() {
        titleGenerationTask = nil
    }

    private func updateLiveToolState(callID: String, state: ToolExecutionState) {
        guard liveToolStates[callID] != state else { return }
        liveToolStates[callID] = state
        publishSnapshot()
    }

    @discardableResult
    private func publishSnapshot() -> PureChatSnapshot {
        let snapshot = PureChatSnapshot(
            chatID: chatID,
            phase: phase,
            queuedPrompts: promptQueue.snapshot,
            isQueueHeld: isQueueHeld,
            streaming: streamingState,
            summary: latestSummary,
            cacheMetrics: cacheMetrics,
            liveToolStates: liveToolStates
        )
        broadcaster.send(snapshot)
        return snapshot
    }
}
