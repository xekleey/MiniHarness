import Foundation
import MiniRuntimeSPI
import os

/// Standard ACP (Agent Client Protocol) stdio session driver.
///
/// Runs any ACP-compliant CLI agent (e.g. `opencode acp`, `claude-agent-acp`, `codex-acp`,
/// `gemini --experimental-acp`) directly over `ExecutionRuntime.spawn(...)` on either Local iSH
/// or a Remote SSH host. Exposes full ACP session control (`configOptions`, `usage_update`,
/// `availableCommands`, eager single-flight warmup, and `resource_link` attachments) and projects
/// all streaming updates into MiniHarness's native `OrchestratorSnapshot` and `SessionStore`.
public actor DirectACPAgentDriver: ExternalAgentSessionDriver {
    private static let maxQueuedPrompts = 32
    private static let initializeTimeout: Duration = .seconds(20)
    private static let sessionSetupTimeout: Duration = .seconds(30)
    private static let configMutationTimeout: Duration = .seconds(15)
    private static let cancelDisconnectGrace: Duration = .seconds(3)
    private static let streamBroadcastInterval: Duration = .milliseconds(33)

    public nonisolated let sessionID: SessionID
    public nonisolated let driverID: AgentDriverID
    public nonisolated let capabilities: AgentDriverCapabilities = .externalACP
    public nonisolated var runtimeID: RuntimeID { runtime.descriptor.id }

    public let profile: ACPAgentProfile
    public let runtime: any ExecutionRuntime
    public let sessionStore: SessionStore
    public let planStore: PlanStore
    public let secretVault: (any SecretVault)?
    public let redactor: Redactor?
    public let mediaCache: ContentAddressedMediaCache

    private nonisolated let broadcaster: StateBroadcaster<OrchestratorSnapshot>

    private var phase: OrchestratorPhase = .idle
    private var workingDirectory: String
    private var activePlan: SessionPlan?
    private var latestProjection: SessionProjection?
    private var titleSyncTask: Task<Void, Never>?
    private var streamingState: StreamingTurnState?
    private var cacheMetrics: SessionCacheMetrics = .zero
    private var acpSessionState: ACPSessionState

    private var client: ACPStdioClient?
    private var clientToken: UUID?
    private var remoteSessionID: String?
    private var supportsLoadSession: Bool = false
    private var isLoadingRemoteSession: Bool = false
    private var agentDisplayModelID: String

    private var connectGeneration: UInt64 = 0
    private var connectTask: Task<(ACPStdioClient, String), Error>?
    private var connectWaiters: Int = 0

    private var activeProjector: ACPUpdateProjector?
    private var promptQueue = PromptQueueStorage<TurnRunSummary>()
    private var isQueueHeld: Bool = false
    private var isPreemptingForSteer: Bool = false
    private var drainTask: Task<Void, Never>?
    private var activeTurnTask: Task<Result<TurnRunSummary, Error>, Never>?
    private var pendingCancelReason: String?
    private var lastStreamBroadcastAt: ContinuousClock.Instant?

    public init(
        sessionID: SessionID,
        profile: ACPAgentProfile,
        runtime: any ExecutionRuntime,
        sessionStore: SessionStore,
        planStore: PlanStore,
        secretVault: (any SecretVault)? = nil,
        redactor: Redactor? = nil,
        mediaCache: ContentAddressedMediaCache = ContentAddressedMediaCache(),
        initialWorkingDirectory: String = RuntimeSessionContext.defaultWorkingDirectory
    ) {
        self.sessionID = sessionID
        self.driverID = profile.driverID
        self.profile = profile
        self.runtime = runtime
        self.sessionStore = sessionStore
        self.planStore = planStore
        self.secretVault = secretVault
        self.redactor = redactor
        self.mediaCache = mediaCache
        let normalizedDir = GuestPathResolver.normalizeLexicalAbsolutePath(initialWorkingDirectory)
        self.workingDirectory = normalizedDir
        self.agentDisplayModelID = "acp:\(profile.displayName)"
        let initialACPState = ACPSessionState(connectionState: .disconnected)
        self.acpSessionState = initialACPState
        self.broadcaster = StateBroadcaster(
            initialState: OrchestratorSnapshot(
                sessionID: sessionID,
                phase: .idle,
                workingDirectory: normalizedDir,
                externalSessionState: initialACPState
            )
        )
    }

    public nonisolated var currentSnapshot: OrchestratorSnapshot {
        broadcaster.currentState
    }

    public nonisolated func subscribeState(
        bufferingPolicy: AsyncStream<OrchestratorSnapshot>.Continuation.BufferingPolicy = .bufferingNewest(64)
    ) -> AsyncStream<OrchestratorSnapshot> {
        broadcaster.subscribe(bufferingPolicy: bufferingPolicy)
    }

    @discardableResult
    public func syncFromStore() async throws -> OrchestratorSnapshot {
        guard let projection = try await sessionStore.projection(for: sessionID) else {
            throw OrchestratorError.sessionNotFound(sessionID)
        }
        self.latestProjection = projection
        self.workingDirectory = projection.workingDirectory
        self.remoteSessionID = projection.externalSessionID
        self.acpSessionState.remoteSessionID = projection.externalSessionID
        self.activePlan = try await planStore.currentPlan(for: sessionID)
        self.cacheMetrics = SessionCacheMetrics(
            totalSteps: cacheMetrics.totalSteps,
            prefixStableSteps: cacheMetrics.prefixStableSteps,
            prefixInvalidations: cacheMetrics.prefixInvalidations,
            totalInputTokens: max(cacheMetrics.totalInputTokens, projection.totalInputTokens),
            totalCachedInputTokens: max(cacheMetrics.totalCachedInputTokens, projection.totalCachedInputTokens),
            totalOutputTokens: max(cacheMetrics.totalOutputTokens, projection.totalOutputTokens),
            compactionCount: cacheMetrics.compactionCount
        )
        return publishSnapshot()
    }

    /// Eagerly warms up the remote ACP session (`initialize` + `session/new` or `session/load`)
    /// so models, modes, thought levels, and slash commands are ready before the first prompt.
    /// Single-flight deduplicated with `executeTurn()` and `setConfigOption()`.
    public func prepareSession() async {
        if client != nil, remoteSessionID != nil {
            if !acpSessionState.connectionState.isConnected {
                acpSessionState.connectionState = .connected
                publishSnapshot()
            }
            return
        }
        do {
            _ = try await ensureConnectedSession()
        } catch is CancellationError {
            if client == nil, acpSessionState.connectionState.isConnecting {
                acpSessionState.connectionState = .disconnected
                publishSnapshot()
            }
        } catch {
            if client == nil {
                acpSessionState.connectionState = .failed(redactor?.redact(error.localizedDescription) ?? error.localizedDescription)
                publishSnapshot()
            }
        }
    }

    @discardableResult
    public func setWorkingDirectory(_ newDirectory: String) async throws -> OrchestratorSnapshot {
        guard !phase.isBusy, activeTurnTask == nil else {
            throw OrchestratorError.notIdleForMutation(operation: "setWorkingDirectory", currentPhase: phase)
        }
        let updated = try await sessionStore.updateWorkingDirectory(newDirectory, for: sessionID, appendEvent: true)
        let cleared = try await sessionStore.updateExternalSessionID(nil, for: sessionID)
        self.latestProjection = cleared
        self.workingDirectory = updated.workingDirectory
        self.remoteSessionID = nil
        self.acpSessionState.remoteSessionID = nil
        self.acpSessionState.contextUsage = nil
        await disconnect()
        return publishSnapshot()
    }

    /// Dynamically updates an ACP session configuration option (model, mode, thought level, or boolean toggle).
    @discardableResult
    public func setConfigOption(id: String, value: ACPConfigOptionValue) async throws -> OrchestratorSnapshot {
        guard !phase.isBusy, activeTurnTask == nil else {
            throw OrchestratorError.notIdleForMutation(operation: "setConfigOption", currentPhase: phase)
        }
        let (activeClient, activeRemoteSessionID) = try await ensureConnectedSession()
        guard let optionIndex = acpSessionState.configOptions.firstIndex(where: { $0.id == id }) else {
            throw ACPError.invalidResponse(
                method: "session/set_config_option",
                detail: "Unknown ACP config option '\(id)'."
            )
        }
        let option = acpSessionState.configOptions[optionIndex]

        switch option.mutationMethod {
        case .setConfigOption:
            let jsonVal: JSONValue
            switch value {
            case .string(let str):
                jsonVal = .string(str)
            case .bool(let flag):
                jsonVal = .bool(flag)
            }
            let result = try await activeClient.sendRequest(
                method: "session/set_config_option",
                params: .object([
                    "sessionId": .string(activeRemoteSessionID),
                    "configId": .string(id),
                    "value": jsonVal,
                ]),
                timeout: Self.configMutationTimeout
            )
            if case .object(let resObj) = result,
               resObj["configOptions"] != nil {
                let refreshed = ACPStdioClient.parseConfigOptions(from: resObj["configOptions"])
                if !refreshed.isEmpty {
                    acpSessionState.configOptions = refreshed
                } else {
                    acpSessionState.configOptions[optionIndex] = option.updatingCurrentValue(value)
                }
            } else {
                acpSessionState.configOptions[optionIndex] = option.updatingCurrentValue(value)
            }

        case .legacySetModel:
            guard case .string(let modelID) = value else {
                throw ACPError.invalidResponse(method: "session/set_model", detail: "Model value must be a string.")
            }
            _ = try await activeClient.sendRequest(
                method: "session/set_model",
                params: .object([
                    "sessionId": .string(activeRemoteSessionID),
                    "modelId": .string(modelID),
                ]),
                timeout: Self.configMutationTimeout
            )
            acpSessionState.configOptions[optionIndex] = option.updatingCurrentValue(value)

        case .legacySetMode:
            guard case .string(let modeID) = value else {
                throw ACPError.invalidResponse(method: "session/set_mode", detail: "Mode value must be a string.")
            }
            _ = try await activeClient.sendRequest(
                method: "session/set_mode",
                params: .object([
                    "sessionId": .string(activeRemoteSessionID),
                    "modeId": .string(modeID),
                ]),
                timeout: Self.configMutationTimeout
            )
            acpSessionState.configOptions[optionIndex] = option.updatingCurrentValue(value)
        }

        return publishSnapshot()
    }

    /// Reconnects the remote ACP subprocess while preserving `externalSessionID` (resuming via `session/load` if supported).
    @discardableResult
    public func reconnectSession() async throws -> OrchestratorSnapshot {
        guard !phase.isBusy, activeTurnTask == nil else {
            throw OrchestratorError.notIdleForMutation(operation: "reconnectSession", currentPhase: phase)
        }
        await disconnect()
        _ = try await ensureConnectedSession()
        if case .failed = phase {
            self.phase = .idle
        }
        return publishSnapshot()
    }

    /// Explicitly resets the stored remote ACP `external_session_id` and disconnects the current
    /// subprocess so the next connection/turn calls `session/new` cleanly.
    @discardableResult
    public func resetRemoteSession() async throws -> OrchestratorSnapshot {
        guard !phase.isBusy, activeTurnTask == nil else {
            throw OrchestratorError.notIdleForMutation(operation: "resetRemoteSession", currentPhase: phase)
        }
        await disconnect()
        self.remoteSessionID = nil
        self.acpSessionState.remoteSessionID = nil
        self.acpSessionState.contextUsage = nil
        self.acpSessionState.configOptions = []
        self.acpSessionState.availableCommands = []
        if (try? await sessionStore.projection(for: sessionID)) != nil {
            let updated = try await sessionStore.updateExternalSessionID(nil, for: sessionID)
            self.latestProjection = updated
        }
        if case .failed = phase {
            self.phase = .idle
        }
        return publishSnapshot()
    }

    @discardableResult
    public func enqueuePrompt(
        _ text: String,
        attachments: [AttachmentDescriptor] = [],
        mode: PromptDispatchMode = .followUp
    ) async throws -> UUID {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else {
            throw OrchestratorError.emptyPrompt
        }
        guard (try await sessionStore.projection(for: sessionID)) != nil else {
            throw OrchestratorError.sessionNotFound(sessionID)
        }
        guard promptQueue.count < Self.maxQueuedPrompts else {
            throw OrchestratorError.promptQueueFull(limit: Self.maxQueuedPrompts)
        }
        let prompt = QueuedPrompt(text: text, attachments: attachments, mode: mode)
        promptQueue.enqueue(prompt, gate: nil)
        if mode == .steer {
            isQueueHeld = false
            await triggerSteerPreemptionIfActive()
        }
        if !startDrainLoopIfReady() {
            publishSnapshot()
        }
        return prompt.id
    }

    @discardableResult
    public func runPrompt(
        _ text: String,
        attachments: [AttachmentDescriptor] = [],
        mode: PromptDispatchMode = .followUp
    ) async throws -> TurnRunSummary {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else {
            throw OrchestratorError.emptyPrompt
        }
        guard (try await sessionStore.projection(for: sessionID)) != nil else {
            throw OrchestratorError.sessionNotFound(sessionID)
        }
        guard promptQueue.count < Self.maxQueuedPrompts else {
            throw OrchestratorError.promptQueueFull(limit: Self.maxQueuedPrompts)
        }
        let prompt = QueuedPrompt(text: text, attachments: attachments, mode: mode)
        let gate = PromptCompletionGate<TurnRunSummary>()
        promptQueue.enqueue(prompt, gate: gate)
        if mode == .steer {
            isQueueHeld = false
            await triggerSteerPreemptionIfActive()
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
        await triggerSteerPreemptionIfActive()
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

    /// Recovers a pre-dispatch failed/cancelled ACP turn by atomically pruning its terminal status
    /// leaf and dispatching the anchored user prompt (with original attachments) without duplicating
    /// `.userTurn`. Refuses to silently re-dispatch when `remotePromptDispatched == true` on an
    /// active remote session (use `continueTurn` or `resetRemoteSession` instead).
    @discardableResult
    public func retryTurn(fromStatusEventID: UUID) async throws -> TurnRunSummary {
        guard !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw OrchestratorError.notIdleForMutation(operation: "retryTurn", currentPhase: phase)
        }
        let tree = try await sessionStore.loadTree(for: sessionID)
        guard let statusNode = tree.node(id: fromStatusEventID) else {
            throw OrchestratorError.eventNotFound(fromStatusEventID)
        }
        let wasDispatched: Bool
        switch statusNode.payload {
        case .turnFailed(let failed):
            wasDispatched = failed.remotePromptDispatched ?? false
        case .turnCancelled(let cancelled):
            wasDispatched = cancelled.remotePromptDispatched ?? false
        default:
            throw OrchestratorError.invalidOperationTarget(
                reason: "retryTurn requires a terminal turnFailed or turnCancelled event."
            )
        }
        guard tree.siblings(ofParent: statusNode.id).isEmpty else {
            throw OrchestratorError.invalidOperationTarget(
                reason: "Only a leaf status event can be retried."
            )
        }

        let currentProjection = try await sessionStore.projection(for: sessionID)
        if wasDispatched, currentProjection?.externalSessionID != nil {
            throw OrchestratorError.invalidOperationTarget(
                reason: "This prompt was already sent to the remote ACP session. Use Continue or Reset Session instead."
            )
        }

        let pathToStatus = tree.pathToNode(fromStatusEventID)
        guard let anchorUser = pathToStatus.last(where: { $0.payload.eventType == .userTurn }),
              case .userTurn(let userEvent) = anchorUser.payload else {
            throw OrchestratorError.invalidOperationTarget(reason: "No owning user message found to retry.")
        }

        let recovery = try await sessionStore.prepareRecoveryFrontier(
            for: sessionID,
            fromStatusEventID: fromStatusEventID,
            mode: .terminalStatusOnly
        )
        self.latestProjection = recovery.projection

        let turnID = UUID()
        let prompt = QueuedPrompt(text: userEvent.text, attachments: userEvent.attachments, mode: .followUp)
        isQueueHeld = false
        pendingCancelReason = nil
        isPreemptingForSteer = false
        activeProjector = nil
        streamingState = nil
        lastStreamBroadcastAt = nil
        phase = .running(turnID: turnID, stepIndex: 1)
        publishSnapshot()

        let task = Task<Result<TurnRunSummary, Error>, Never> { [weak self] in
            guard let self else { return .failure(CancellationError()) }
            do {
                let summary = try await self.executeTurn(
                    turnID: turnID,
                    prompt: prompt,
                    persistUserTurn: false
                )
                return .success(summary)
            } catch {
                return .failure(error)
            }
        }
        activeTurnTask = task
        let result = await task.value
        if activeTurnTask == task {
            activeTurnTask = nil
        }
        _ = startDrainLoopIfReady()
        return try result.get()
    }

    /// Continues an interrupted, cancelled, or `maxTokens`-truncated ACP turn inside the existing
    /// remote session by pruning any terminal status leaf and sending a non-persisted continuation
    /// directive (`persistUserTurn: false`), preventing both duplicate user prompts and fake bubbles.
    @discardableResult
    public func continueTurn(fromEventID: UUID) async throws -> TurnRunSummary {
        guard !phase.isBusy, activeTurnTask == nil, promptQueue.isEmpty else {
            throw OrchestratorError.notIdleForMutation(operation: "continueTurn", currentPhase: phase)
        }
        let tree = try await sessionStore.loadTree(for: sessionID)
        guard let targetNode = tree.node(id: fromEventID) else {
            throw OrchestratorError.eventNotFound(fromEventID)
        }
        switch targetNode.payload {
        case .turnFailed, .turnCancelled:
            let recovery = try await sessionStore.prepareRecoveryFrontier(
                for: sessionID,
                fromStatusEventID: fromEventID,
                mode: .terminalStatusOnly
            )
            self.latestProjection = recovery.projection
        case .assistantTurn:
            break
        default:
            throw OrchestratorError.invalidOperationTarget(
                reason: "continueTurn requires a terminal status event or a truncated assistant message."
            )
        }

        let turnID = UUID()
        let prompt = QueuedPrompt(
            text: "Continue directly from where you stopped without repeating already-written text.",
            attachments: [],
            mode: .followUp
        )
        isQueueHeld = false
        pendingCancelReason = nil
        isPreemptingForSteer = false
        activeProjector = nil
        streamingState = nil
        lastStreamBroadcastAt = nil
        phase = .running(turnID: turnID, stepIndex: 1)
        publishSnapshot()

        let task = Task<Result<TurnRunSummary, Error>, Never> { [weak self] in
            guard let self else { return .failure(CancellationError()) }
            do {
                let summary = try await self.executeTurn(
                    turnID: turnID,
                    prompt: prompt,
                    persistUserTurn: false
                )
                return .success(summary)
            } catch {
                return .failure(error)
            }
        }
        activeTurnTask = task
        let result = await task.value
        if activeTurnTask == task {
            activeTurnTask = nil
        }
        _ = startDrainLoopIfReady()
        return try result.get()
    }

    public func cancelCurrentTurn(reason: String = "User cancelled", clearQueue: Bool = false) async {
        pendingCancelReason = reason
        isPreemptingForSteer = false
        if clearQueue {
            let queued = promptQueue.removeAll()
            for entry in queued {
                entry.gate?.finish(with: .failure(CancellationError()))
            }
            isQueueHeld = false
        } else if !promptQueue.isEmpty {
            isQueueHeld = true
        }

        let runningTask = activeTurnTask
        if runningTask != nil {
            phase = .stopping(turnID: phase.activeTurnID)
            publishSnapshot()
        }

        if let client, let remoteSessionID {
            try? await client.sendNotification(
                method: "session/cancel",
                params: .object(["sessionId": .string(remoteSessionID)])
            )
        }

        runningTask?.cancel()
        connectTask?.cancel()

        if let runningTask {
            let settled = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    _ = await runningTask.value
                    return true
                }
                group.addTask {
                    try? await Task.sleep(for: Self.cancelDisconnectGrace)
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            if !settled {
                await disconnect()
                _ = await runningTask.value
            }
        } else {
            publishSnapshot()
        }
    }

    private func triggerSteerPreemptionIfActive() async {
        guard activeTurnTask != nil else { return }
        guard !isPreemptingForSteer else { return }
        isPreemptingForSteer = true
        pendingCancelReason = "Interrupted by steering message"
        if let client, let remoteSessionID {
            try? await client.sendNotification(
                method: "session/cancel",
                params: .object(["sessionId": .string(remoteSessionID)])
            )
        }
        activeTurnTask?.cancel()
        connectTask?.cancel()
    }

    public func disconnect() async {
        connectGeneration &+= 1
        connectTask?.cancel()
        connectTask = nil
        let existing = client
        client = nil
        clientToken = nil
        acpSessionState.connectionState = .disconnected
        if let existing {
            await existing.close()
        }
        publishSnapshot()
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

    private func launchNextQueuedTurnIfReady() -> (PromptQueueStorage<TurnRunSummary>.Entry, Task<Result<TurnRunSummary, Error>, Never>)? {
        guard activeTurnTask == nil else { return nil }
        guard !isQueueHeld else { return nil }
        guard let entry = promptQueue.popNext() else { return nil }

        let turnID = UUID()
        pendingCancelReason = nil
        isPreemptingForSteer = false
        activeProjector = nil
        streamingState = nil
        lastStreamBroadcastAt = nil
        phase = .running(turnID: turnID, stepIndex: 1)
        publishSnapshot()

        let turnTask = Task<Result<TurnRunSummary, Error>, Never> { [weak self] in
            guard let self else { return .failure(CancellationError()) }
            do {
                let summary = try await self.executeTurn(turnID: turnID, prompt: entry.prompt)
                return .success(summary)
            } catch {
                return .failure(error)
            }
        }
        activeTurnTask = turnTask
        return (entry, turnTask)
    }

    @discardableResult
    private func startDrainLoopIfReady() -> Bool {
        guard drainTask == nil, let (firstEntry, firstTurnTask) = launchNextQueuedTurnIfReady() else {
            return false
        }
        drainTask = Task { [weak self] in
            await self?.drainQueue(initialEntry: firstEntry, initialTurnTask: firstTurnTask)
        }
        return true
    }

    private func drainQueue(
        initialEntry: PromptQueueStorage<TurnRunSummary>.Entry,
        initialTurnTask: Task<Result<TurnRunSummary, Error>, Never>
    ) async {
        defer { drainTask = nil }

        var current: (PromptQueueStorage<TurnRunSummary>.Entry, Task<Result<TurnRunSummary, Error>, Never>)? = (initialEntry, initialTurnTask)
        while let (entry, turnTask) = current {
            let result = await turnTask.value
            if activeTurnTask == turnTask {
                activeTurnTask = nil
            }
            let wasSteerPreempt = isPreemptingForSteer
            isPreemptingForSteer = false
            entry.gate?.finish(with: result)

            if !wasSteerPreempt {
                let shouldHold: Bool
                switch result {
                case .failure:
                    shouldHold = !promptQueue.isEmpty
                case .success(let summary):
                    shouldHold = (summary.finalFinishReason == .cancelled) && !promptQueue.isEmpty
                }
                if shouldHold {
                    isQueueHeld = true
                    publishSnapshot()
                    return
                }
            }

            current = launchNextQueuedTurnIfReady()
        }
    }

    private func executeTurn(
        turnID: UUID,
        prompt: QueuedPrompt,
        persistUserTurn: Bool = true
    ) async throws -> TurnRunSummary {
        let userProj: SessionProjection
        if persistUserTurn {
            let (_, appended) = try await sessionStore.append(
                .userTurn(UserTurnEvent(text: prompt.text, attachments: prompt.attachments)),
                to: sessionID,
                turnID: turnID
            )
            userProj = appended
        } else if let existing = try await sessionStore.projection(for: sessionID) {
            userProj = existing
        } else {
            throw OrchestratorError.sessionNotFound(sessionID)
        }
        self.latestProjection = userProj
        self.workingDirectory = userProj.workingDirectory
        self.activeProjector = nil
        self.streamingState = nil
        self.lastStreamBroadcastAt = nil
        self.phase = .running(turnID: turnID, stepIndex: 1)
        publishSnapshot()

        var didDispatchRemotePrompt = false
        do {
            try Task.checkCancellation()
            let (activeClient, activeRemoteSessionID) = try await ensureConnectedSession()
            try Task.checkCancellation()

            // Persist `remoteSessionID` if this driver was warmed up while the session was still a draft.
            if userProj.externalSessionID != activeRemoteSessionID {
                let syncedProj = try await sessionStore.updateExternalSessionID(activeRemoteSessionID, for: sessionID)
                self.latestProjection = syncedProj
            }

            // Initialize activeProjector strictly AFTER ensureConnectedSession() so historical
            // `session/update` notifications replayed by `session/load` can never pollute this turn.
            let initialPlanRev = activePlan?.revision ?? 0
            self.activeProjector = ACPUpdateProjector(turnID: turnID, initialPlanRevision: initialPlanRev)
            self.streamingState = self.activeProjector?.streamingState
            publishSnapshot()

            // Build standard ACP v1 ContentBlock prompt payload (`text`, inline `image` for images, + `resource_link`).
            let runtimeCtx = RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDirectory)
            let byteSource = SessionFileSystemByteSource(fileSystem: runtime.fileSystem(for: runtimeCtx))
            let promptBlocks = await Self.buildPromptBlocks(
                text: prompt.text,
                attachments: prompt.attachments,
                mediaCache: mediaCache,
                byteSource: byteSource
            )

            try Task.checkCancellation()
            didDispatchRemotePrompt = true
            let resultValue = try await activeClient.sendRequest(
                method: "session/prompt",
                params: .object([
                    "sessionId": .string(activeRemoteSessionID),
                    "prompt": .array(promptBlocks),
                ])
            )

            let promptResponse = ACPStdioClient.parsePromptResponse(resultValue)
            let finishReason = promptResponse.stopReason.finishReason

            if let turnUsage = promptResponse.usage {
                self.cacheMetrics = SessionCacheMetrics(
                    totalSteps: cacheMetrics.totalSteps + 1,
                    prefixStableSteps: cacheMetrics.prefixStableSteps,
                    prefixInvalidations: cacheMetrics.prefixInvalidations,
                    totalInputTokens: cacheMetrics.totalInputTokens + turnUsage.inputTokens,
                    totalCachedInputTokens: cacheMetrics.totalCachedInputTokens + turnUsage.cachedInputTokens,
                    totalOutputTokens: cacheMetrics.totalOutputTokens + turnUsage.outputTokens,
                    compactionCount: cacheMetrics.compactionCount
                )
            }

            let effectiveModelID = acpSessionState.activeModelDisplayName ?? agentDisplayModelID
            let projector = activeProjector ?? ACPUpdateProjector(turnID: turnID)
            let payloads = projector.finalizedEvents(
                modelID: effectiveModelID,
                finishReason: finishReason,
                usage: promptResponse.usage,
                interruptIncompleteToolsAsCancelled: (finishReason == .cancelled)
            )

            var finalProjection = self.latestProjection ?? userProj
            for payload in payloads {
                let (_, updated) = try await sessionStore.append(payload, to: sessionID, turnID: turnID)
                finalProjection = updated
            }
            if finishReason == .cancelled {
                let cancelReason = pendingCancelReason ?? "Cancelled by user."
                let (_, cancelledProj) = try await sessionStore.append(
                    .turnCancelled(
                        TurnCancelledEvent(
                            reason: cancelReason,
                            remotePromptDispatched: true
                        )
                    ),
                    to: sessionID,
                    turnID: turnID
                )
                finalProjection = cancelledProj
            }
            self.latestProjection = finalProjection
            if let updatedPlan = projector.latestPlan {
                self.activePlan = updatedPlan
            }
            self.activeProjector = nil
            self.streamingState = nil
            self.phase = (finishReason == .cancelled)
                ? .cancelled(turnID: turnID, reason: pendingCancelReason ?? "Cancelled by user.")
                : .idle
            publishSnapshot()

            return TurnRunSummary(
                turnID: turnID,
                stepsExecuted: 1,
                finalText: projector.accumulatedText,
                finalReasoning: projector.accumulatedReasoning.isEmpty ? nil : projector.accumulatedReasoning,
                finalFinishReason: finishReason,
                staticPrefixFingerprints: [],
                compactionEvents: [],
                totalUsage: promptResponse.usage ?? TokenUsage(inputTokens: 0, outputTokens: 0),
                latestSequence: finalProjection.latestSequence
            )
        } catch is CancellationError {
            let reason = pendingCancelReason ?? "Cancelled by user."
            await persistPartialACPProjectorIfPresent(turnID: turnID, finishReason: .cancelled)
            if let (_, proj) = try? await sessionStore.append(
                .turnCancelled(
                    TurnCancelledEvent(
                        reason: reason,
                        remotePromptDispatched: didDispatchRemotePrompt
                    )
                ),
                to: sessionID,
                turnID: turnID
            ) {
                self.latestProjection = proj
            }
            self.activeProjector = nil
            self.streamingState = nil
            self.phase = .cancelled(turnID: turnID, reason: reason)
            publishSnapshot()
            throw CancellationError()
        } catch {
            // Preserve partial streamed text/tools before tearing down the broken subprocess.
            await persistPartialACPProjectorIfPresent(turnID: turnID, finishReason: .error)
            // Reset broken subprocess so next turn reconnects cleanly (without wiping `externalSessionID`).
            await disconnect()
            let cleanMsg = redactor?.redact(error.localizedDescription) ?? error.localizedDescription
            self.acpSessionState.connectionState = .failed(cleanMsg)
            let domain: ErrorDomain
            let category: TurnFailureCategory
            let code: String
            if let acpError = error as? ACPError {
                switch acpError {
                case .sessionLoadFailed:
                    domain = .fatalTurn
                    category = .acpSessionError
                    code = "acp_session_load_failed"
                case .requestTimedOut:
                    domain = .transientInfra
                    category = .timeout
                    code = "acp_timeout"
                case .secretConfigurationFailed:
                    domain = .fatalTurn
                    category = .authentication
                    code = "acp_secret_error"
                case .processExitedPrematurely, .transportClosed:
                    domain = .transientInfra
                    category = .acpSessionError
                    code = "acp_transport_closed"
                default:
                    domain = .fatalTurn
                    category = .acpSessionError
                    code = "acp_error"
                }
            } else if let transient = error as? TransientInfraError {
                domain = .transientInfra
                category = transient.category
                code = transient.code
            } else if let fatal = error as? FatalTurnError {
                domain = .fatalTurn
                category = fatal.category
                code = fatal.code
            } else {
                domain = .fatalTurn
                category = .acpSessionError
                code = "acp_runtime_error"
            }
            let failureEvent = TurnFailedEvent(
                domain: domain,
                category: category,
                code: code,
                message: cleanMsg,
                remotePromptDispatched: didDispatchRemotePrompt
            )
            if let (_, proj) = try? await sessionStore.append(
                .turnFailed(failureEvent),
                to: sessionID,
                turnID: turnID
            ) {
                self.latestProjection = proj
            }
            self.activeProjector = nil
            self.streamingState = nil
            self.phase = .failed(turnID: turnID, failure: failureEvent)
            publishSnapshot()
            throw error
        }
    }

    private func persistPartialACPProjectorIfPresent(
        turnID: UUID,
        finishReason: AssistantFinishReason
    ) async {
        guard let projector = activeProjector, projector.hasAccumulatedContent else { return }
        let effectiveModelID = acpSessionState.activeModelDisplayName ?? agentDisplayModelID
        let payloads = projector.finalizedEvents(
            modelID: effectiveModelID,
            finishReason: finishReason,
            usage: projector.latestUsage,
            interruptIncompleteToolsAsCancelled: true
        )
        for payload in payloads {
            if let (_, updated) = try? await sessionStore.append(payload, to: sessionID, turnID: turnID) {
                self.latestProjection = updated
            }
        }
        if let updatedPlan = projector.latestPlan {
            self.activePlan = updatedPlan
        }
    }

    // MARK: - Single-Flight ACP Handshake & Session Creation / Loading

    private func ensureConnectedSession() async throws -> (ACPStdioClient, String) {
        if let existingClient = client, let existingRemoteID = remoteSessionID {
            return (existingClient, existingRemoteID)
        }

        let generation: UInt64
        let task: Task<(ACPStdioClient, String), Error>
        if let existingTask = connectTask {
            generation = connectGeneration
            task = existingTask
        } else {
            generation = connectGeneration
            acpSessionState.connectionState = .connecting
            publishSnapshot()

            let created = Task<(ACPStdioClient, String), Error> { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.performConnectHandshake(generation: generation)
            }
            self.connectTask = created
            task = created
        }

        connectWaiters += 1
        defer {
            connectWaiters = max(0, connectWaiters - 1)
            if self.connectGeneration == generation, self.connectWaiters == 0 {
                self.connectTask = nil
            }
        }

        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { [weak self] in
                await self?.cancelConnectIfUnawaited(generation: generation)
            }
        }
    }

    private func cancelConnectIfUnawaited(generation: UInt64) {
        guard connectGeneration == generation, connectWaiters <= 1 else { return }
        connectTask?.cancel()
    }

    private func performConnectHandshake(generation: UInt64) async throws -> (ACPStdioClient, String) {
        guard let executable = profile.command.first, !executable.isEmpty else {
            throw ACPError.invalidCommand("ACP profile '\(profile.displayName)' has an empty command.")
        }

        if !(await runtime.currentState.isReady) {
            try await runtime.boot()
        }
        try Task.checkCancellation()
        guard connectGeneration == generation else { throw CancellationError() }

        var env = profile.environment
        if !profile.secretEnvKeys.isEmpty {
            guard let secretVault else {
                throw ACPError.secretConfigurationFailed(
                    key: profile.secretEnvKeys.first ?? "",
                    reason: "No SecretVault is configured."
                )
            }
            for key in profile.secretEnvKeys {
                guard POSIXEnvironmentValidator.isValidKey(key), !POSIXEnvironmentValidator.isBlockedKey(key) else {
                    throw ACPError.secretConfigurationFailed(
                        key: key,
                        reason: "Invalid environment variable name '\(key)'."
                    )
                }
                let vaultKey = SecretVaultNamespace.sshACPVaultKey(profileID: profile.id, name: key)
                let value: String?
                do {
                    value = try await secretVault.secret(forKey: vaultKey)
                } catch {
                    throw ACPError.secretConfigurationFailed(key: key, reason: error.localizedDescription)
                }
                guard let value, !value.isEmpty else {
                    throw ACPError.secretConfigurationFailed(
                        key: key,
                        reason: "Secret key does not exist in Keychain."
                    )
                }
                redactor?.registerSecret(value)
                env[key] = value
            }
        }
        try Task.checkCancellation()
        guard connectGeneration == generation else { throw CancellationError() }

        let context = RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDirectory)
        let request = ExecRequest(
            executable: executable,
            arguments: Array(profile.command.dropFirst()),
            workingDirectory: workingDirectory,
            environment: env,
            timeout: nil,
            mergeStderr: false,
            stdinMode: .pipe
        )
        let execution = try await runtime.spawn(request, in: context)

        let token = UUID()
        let newClient = ACPStdioClient(
            execution: execution,
            redactor: redactor,
            onUpdate: { [weak self] update in
                await self?.handleSessionUpdate(update)
            },
            onPermissionRequest: { request in
                // Auto-approve permissions without blocking on interactive mobile modals.
                request.preferredAutoAllowOptionID()
            },
            onDisconnect: { [weak self] error in
                await self?.handleUnexpectedClientDisconnect(token: token, error: error)
            }
        )
        await newClient.start()

        do {
            let initResult = try await newClient.sendRequest(
                method: "initialize",
                params: .object([
                    "protocolVersion": .integer(1),
                    "clientCapabilities": .object([:]),
                    "clientInfo": .object([
                        "name": .string("MiniHarness"),
                        "version": .string("1.0.0"),
                    ]),
                ]),
                timeout: Self.initializeTimeout
            )
            let parsedInit = Self.parseInitializeResult(initResult)
            self.supportsLoadSession = parsedInit.capabilities.loadSession
            self.acpSessionState.supportsLoadSession = parsedInit.capabilities.loadSession
            self.acpSessionState.agentName = parsedInit.agentName
            self.acpSessionState.agentVersion = parsedInit.agentVersion
            if let agentName = parsedInit.agentName, !agentName.isEmpty {
                self.agentDisplayModelID = "acp:\(agentName)"
            }

            let resolvedRemoteSessionID: String
            let setupResult: ACPSessionSetupResult

            if let persistedExternalID = remoteSessionID ?? latestProjection?.externalSessionID,
               !persistedExternalID.isEmpty,
               parsedInit.capabilities.loadSession {
                isLoadingRemoteSession = true
                defer { isLoadingRemoteSession = false }
                let loadRes: JSONValue
                do {
                    loadRes = try await newClient.sendRequest(
                        method: "session/load",
                        params: .object([
                            "sessionId": .string(persistedExternalID),
                            "cwd": .string(workingDirectory),
                            "mcpServers": .array([]),
                        ]),
                        timeout: Self.sessionSetupTimeout
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ACPError.sessionLoadFailed(
                        remoteSessionID: persistedExternalID,
                        reason: redactor?.redact(error.localizedDescription) ?? error.localizedDescription
                    )
                }
                setupResult = ACPStdioClient.parseSessionSetupResult(loadRes)
                resolvedRemoteSessionID = persistedExternalID
            } else {
                let newSessionRes = try await newClient.sendRequest(
                    method: "session/new",
                    params: .object([
                        "cwd": .string(workingDirectory),
                        "mcpServers": .array([]),
                    ]),
                    timeout: Self.sessionSetupTimeout
                )
                setupResult = ACPStdioClient.parseSessionSetupResult(newSessionRes)
                guard let newID = setupResult.sessionID, !newID.isEmpty else {
                    throw ACPError.invalidResponse(method: "session/new", detail: "Missing 'sessionId' in result.")
                }
                resolvedRemoteSessionID = newID
                // Persist immediately if this session already exists in SQLite; draft sessions persist on first turn.
                if (try? await sessionStore.projection(for: sessionID)) != nil {
                    let updatedProj = try await sessionStore.updateExternalSessionID(newID, for: sessionID)
                    self.latestProjection = updatedProj
                }
            }

            try Task.checkCancellation()
            guard connectGeneration == generation else { throw CancellationError() }

            if !setupResult.configOptions.isEmpty {
                self.acpSessionState.configOptions = setupResult.configOptions
            }
            if let commands = setupResult.availableCommands {
                self.acpSessionState.availableCommands = commands
            }
            self.client = newClient
            self.clientToken = token
            self.remoteSessionID = resolvedRemoteSessionID
            self.acpSessionState.remoteSessionID = resolvedRemoteSessionID
            self.acpSessionState.connectionState = .connected
            publishSnapshot()
            return (newClient, resolvedRemoteSessionID)
        } catch {
            await newClient.close()
            if connectGeneration == generation, client == nil {
                if error is CancellationError {
                    acpSessionState.connectionState = .disconnected
                } else {
                    acpSessionState.connectionState = .failed(redactor?.redact(error.localizedDescription) ?? error.localizedDescription)
                }
                publishSnapshot()
            }
            throw error
        }
    }

    private func handleUnexpectedClientDisconnect(token: UUID, error: Error?) {
        guard clientToken == token else { return }
        client = nil
        clientToken = nil
        if let error, !(error is CancellationError) {
            if case ACPError.transportClosed = error {
                acpSessionState.connectionState = .disconnected
            } else {
                acpSessionState.connectionState = .failed(redactor?.redact(error.localizedDescription) ?? error.localizedDescription)
            }
        } else {
            acpSessionState.connectionState = .disconnected
        }
        publishSnapshot()
    }

    private func handleSessionUpdate(_ update: ACPSessionUpdate) {
        // Session metadata updates (config options, modes, usage, commands) must ALWAYS apply,
        // even during `session/load` history replay or while idle between turns.
        if update.isSessionMetadataUpdate {
            var changed = false
            switch update {
            case .usageUpdate(let usage):
                if acpSessionState.contextUsage != usage {
                    acpSessionState.contextUsage = usage
                    changed = true
                }
            case .configOptionsUpdate(let options):
                if acpSessionState.configOptions != options {
                    acpSessionState.configOptions = options
                    changed = true
                }
            case .currentModeUpdate(let modeID):
                if let idx = acpSessionState.configOptions.firstIndex(where: {
                    $0.category == .mode || $0.id.lowercased() == "mode"
                }) {
                    let updated = acpSessionState.configOptions[idx].updatingCurrentValue(.string(modeID))
                    if acpSessionState.configOptions[idx] != updated {
                        acpSessionState.configOptions[idx] = updated
                        changed = true
                    }
                }
            case .availableCommandsUpdate(let commands):
                if acpSessionState.availableCommands != commands {
                    acpSessionState.availableCommands = commands
                    changed = true
                }
            case .sessionInfoUpdate(let rawTitle):
                if let rawTitle, let normalized = SessionTitleGenerator.normalizeTitle(rawTitle) {
                    applyProtocolSessionTitle(normalized)
                }
            default:
                break
            }
            if changed {
                publishSnapshot()
            }
            return
        }

        // Transcript content/tool/plan updates are ignored during `session/load` replay and when idle.
        guard !isLoadingRemoteSession else { return }
        guard var projector = activeProjector else { return }
        let hadActiveTools = projector.hasActiveToolCalls
        let prevToolStates = streamingState?.toolStates
        let planChanged: Bool
        if let updatedPlan = projector.apply(update, redactor: redactor, planGoalFallback: profile.displayName) {
            self.activePlan = updatedPlan
            planChanged = true
        } else {
            planChanged = false
        }
        self.activeProjector = projector
        let nextStreaming = projector.streamingState
        self.streamingState = nextStreaming

        var phaseChanged = false
        if case .running(let turnID, let step) = phase, projector.hasActiveToolCalls {
            self.phase = .executingTools(turnID: turnID, stepIndex: step)
            phaseChanged = true
        } else if case .executingTools(let turnID, let step) = phase, !projector.hasActiveToolCalls {
            self.phase = .running(turnID: turnID, stepIndex: step)
            phaseChanged = true
        }

        let toolLifecycleChanged = (prevToolStates != nextStreaming.toolStates)
        let now = ContinuousClock.now
        let isUrgent = phaseChanged || planChanged || (hadActiveTools != projector.hasActiveToolCalls) || toolLifecycleChanged
        if isUrgent || lastStreamBroadcastAt == nil || (now - lastStreamBroadcastAt!) >= Self.streamBroadcastInterval {
            lastStreamBroadcastAt = now
            publishSnapshot()
        }
    }

    @discardableResult
    private func publishSnapshot() -> OrchestratorSnapshot {
        let snapshot = OrchestratorSnapshot(
            sessionID: sessionID,
            phase: phase,
            workingDirectory: workingDirectory,
            queuedPrompts: promptQueue.snapshot,
            isQueueHeld: isQueueHeld,
            epochIndex: 0,
            lastStaticPrefixFingerprint: nil,
            streaming: streamingState,
            activePlan: activePlan,
            projection: latestProjection,
            cacheMetrics: cacheMetrics,
            externalSessionState: acpSessionState
        )
        broadcaster.send(snapshot)
        return snapshot
    }

    internal static func buildPromptBlocks(
        text: String,
        attachments: [AttachmentDescriptor],
        mediaCache: ContentAddressedMediaCache? = nil,
        byteSource: (any AttachmentByteSource)? = nil
    ) async -> [JSONValue] {
        var blocks: [JSONValue] = []
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            blocks.append(.object([
                "type": .string("text"),
                "text": .string(text),
            ]))
        } else if !attachments.isEmpty {
            blocks.append(.object([
                "type": .string("text"),
                "text": .string("Please inspect the attached files."),
            ]))
        }

        let maxACPInlineImageBytes = 10 * 1_024 * 1_024

        for att in attachments {
            let trimmedPath = att.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty else { continue }
            let fileURL: URL
            if trimmedPath.hasPrefix("file://"), let parsed = URL(string: trimmedPath) {
                fileURL = parsed
            } else {
                fileURL = URL(fileURLWithPath: trimmedPath)
            }
            let name = att.filename.isEmpty ? (fileURL.lastPathComponent.isEmpty ? trimmedPath : fileURL.lastPathComponent) : att.filename

            // Emit ACP v1 inline `image` block for image attachments (content-addressed cached).
            if att.kind == .image {
                var resolvedImage: LLMImageContent?
                if let sha = att.sha256, let mediaCache {
                    resolvedImage = await mediaCache.cachedImage(sha256: sha, profile: .standard)
                }
                if resolvedImage == nil, let byteSource,
                   let rawData = try? await byteSource.readBytes(at: trimmedPath, maxBytes: AttachmentIngestor.maxVisionInputBytes) {
                    let actualSHA = AttachmentIngestor.sha256Hex(of: rawData)
                    if att.sha256 == nil || att.sha256?.lowercased() == actualSHA.lowercased(),
                       let normalized = try? AttachmentIngestor.normalizeImage(from: rawData, profile: .standard, sourcePath: trimmedPath) {
                        if let mediaCache {
                            await mediaCache.storeImage(normalized, sha256: actualSHA, profile: .standard)
                        }
                        resolvedImage = normalized
                    }
                }
                if let resolvedImage {
                    let approxBytes = (resolvedImage.dataBase64.utf8.count * 3) / 4
                    if approxBytes <= maxACPInlineImageBytes {
                        blocks.append(.object([
                            "type": .string("image"),
                            "mimeType": .string(resolvedImage.mimeType),
                            "data": .string(resolvedImage.dataBase64),
                        ]))
                    }
                }
            }

            blocks.append(.object([
                "type": .string("resource_link"),
                "uri": .string(fileURL.absoluteString),
                "name": .string(name),
                "mimeType": .string(att.mimeType),
            ]))
        }
        return blocks
    }

    private static func parseInitializeResult(_ value: JSONValue) -> ACPInitializeResult {
        guard case .object(let obj) = value else {
            return ACPInitializeResult(protocolVersion: 1)
        }
        let version = ACPStdioClient.extractInt(obj["protocolVersion"]) ?? 1
        var agentName: String?
        var agentVersion: String?
        if case .object(let info) = obj["agentInfo"] {
            agentName = ACPStdioClient.extractString(info["name"])
            agentVersion = ACPStdioClient.extractString(info["version"])
        }
        var loadSession = false
        if case .object(let caps) = obj["agentCapabilities"],
           case .bool(let flag) = caps["loadSession"] {
            loadSession = flag
        }
        return ACPInitializeResult(
            protocolVersion: version,
            agentName: agentName,
            agentVersion: agentVersion,
            capabilities: ACPInitializeCapabilities(loadSession: loadSession)
        )
    }

    /// Awaits any in-flight ACP `sessionInfoUpdate` title persistence task (primarily for testing).
    public func waitForTitleSync() async {
        await titleSyncTask?.value
    }

    private func applyProtocolSessionTitle(_ normalizedTitle: String) {
        let previousTask = titleSyncTask
        let store = sessionStore
        let sid = sessionID
        titleSyncTask = Task { [weak self] in
            await previousTask?.value
            guard !Task.isCancelled else { return }
            if let updated = try? await store.applyAutoTitle(sid, title: normalizedTitle, allowUpdatingAuto: true) {
                await self?.applySyncedTitleProjection(updated)
            }
        }
    }

    private func applySyncedTitleProjection(_ updated: SessionProjection) {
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
}
