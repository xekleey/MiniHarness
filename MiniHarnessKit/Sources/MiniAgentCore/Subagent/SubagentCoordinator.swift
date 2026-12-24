import Foundation
import MiniRuntimeSPI
import os

// MARK: - Subagent Coordinator Configuration

public struct SubagentCoordinatorConfiguration: Sendable, Equatable {
    public static let minConcurrentSubagents = 1
    public static let maxConcurrentSubagentsCeiling = 6

    public let maxConcurrentSubagents: Int
    public let retryPolicy: LLMRetryPolicy
    public let maxRetainedSnapshots: Int

    public init(
        maxConcurrentSubagents: Int = 3,
        retryPolicy: LLMRetryPolicy = .standard,
        maxRetainedSnapshots: Int = 200
    ) {
        self.maxConcurrentSubagents = min(
            max(Self.minConcurrentSubagents, maxConcurrentSubagents),
            Self.maxConcurrentSubagentsCeiling
        )
        self.retryPolicy = retryPolicy
        self.maxRetainedSnapshots = max(16, maxRetainedSnapshots)
    }

    public static let standard = SubagentCoordinatorConfiguration()
}

// MARK: - Cancellation-Safe Concurrency Limiter

private final class SlotPermitGate: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<Void, Error>?
        var result: Result<Void, Error>?
        var isResumed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func install(_ continuation: CheckedContinuation<Void, Error>) {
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

    @discardableResult
    func finish(with result: Result<Void, Error>) -> Bool {
        enum Action {
            case alreadyFinished
            case storedForInstall
            case resumeNow(CheckedContinuation<Void, Error>)
        }

        let action: Action = lock.withLock { state in
            if state.isResumed || state.result != nil {
                return .alreadyFinished
            }
            if let stored = state.continuation {
                state.continuation = nil
                state.isResumed = true
                return .resumeNow(stored)
            }
            state.result = result
            return .storedForInstall
        }

        switch action {
        case .alreadyFinished:
            return false
        case .storedForInstall:
            return true
        case .resumeNow(let cont):
            cont.resume(with: result)
            return true
        }
    }
}

private actor SubagentConcurrencyLimiter {
    private struct Waiter {
        let id: UUID
        let gate: SlotPermitGate
    }

    private var limit: Int
    private var activeCount: Int = 0
    private var waiters: [Waiter] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func setLimit(_ newLimit: Int) {
        self.limit = min(
            max(SubagentCoordinatorConfiguration.minConcurrentSubagents, newLimit),
            SubagentCoordinatorConfiguration.maxConcurrentSubagentsCeiling
        )
        drainWaiters()
    }

    func currentLimit() -> Int {
        limit
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if activeCount < limit && waiters.isEmpty {
            activeCount += 1
            return
        }

        let waiterID = UUID()
        let gate = SlotPermitGate()
        waiters.append(Waiter(id: waiterID, gate: gate))

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
            }
        } onCancel: {
            gate.finish(with: .failure(CancellationError()))
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }
    }

    func release() {
        activeCount = max(0, activeCount - 1)
        drainWaiters()
    }

    private func cancelWaiter(id: UUID) {
        waiters.removeAll { $0.id == id }
        drainWaiters()
    }

    private func drainWaiters() {
        while activeCount < limit, !waiters.isEmpty {
            let next = waiters.removeFirst()
            if next.gate.finish(with: .success(())) {
                activeCount += 1
            }
        }
    }
}

// MARK: - SubagentCoordinator

/// Unified coordinator executing subagents as first-class child sessions on `AgentOrchestrator`.
///
/// Guarantees:
/// 1. **Zero Duplicate Loop**: Reuses `AgentOrchestrator` + `ContextEngine` (Prompt Caching, Epoch Compaction,
///    retry policy, reasoning parameters, event-sourced persistence, and resumability via `resume_id`).
/// 2. **Strict Isolation**: Each subagent owns a `childSessionID` with `parent_session_id` FK in `SessionStore`,
///    isolated `FileEditGuard` snapshots, isolated `ToolLoopDetector`, and isolated `BackgroundProcessRegistry`.
/// 3. **No Recursive Nesting (`maxDepth = 1`)**: Excludes `subagent` and `plan_update` from every child registry;
///    read-only roles (`explore`, `plan`) additionally enforce `concurrencyTrait == .readOnly`.
/// 4. **Bulkhead Fault Isolation**: All non-cancellation child errors (step limit, loop circuit breaker,
///    model/network errors) converge cleanly to structured results without crashing the parent turn.
/// 5. **Deadlock-Free Cross-Agent File Locking**: Shares `SharedPathLockCoordinator` with the parent engine while
///    keeping per-session `.exclusive` barriers isolated by `childSessionID`.
public actor SubagentCoordinator {
    public typealias SummarizerFactory = @Sendable (SubagentModelRoute) -> any CompactionSummarizer

    public let parentRegistry: ToolRegistry
    public let modelResolver: any SubagentModelResolver
    public let policyEngine: PolicyEngine
    public let hookPipeline: AgentHookPipeline
    public let sessionStore: SessionStore
    public let fileEditGuard: FileEditGuard
    public let planStore: PlanStore
    public let processRegistry: BackgroundProcessRegistry
    public let pathLockCoordinator: SharedPathLockCoordinator
    public let redactor: Redactor?
    public let profileCatalog: SubagentProfileCatalog
    public let configuration: SubagentCoordinatorConfiguration
    public let toolExecutionConfiguration: ToolExecutionEngineConfiguration
    public let mediaCache: ContentAddressedMediaCache

    private let summarizerFactory: SummarizerFactory
    private let retrySleep: LLMRetryingProvider.SleepFunction
    private let retryRandomUnit: LLMRetryingProvider.RandomUnitFunction
    private let concurrencyLimiter: SubagentConcurrencyLimiter
    private nonisolated let snapshotsBroadcaster: StateBroadcaster<[String: SubagentRunSnapshot]>

    private var snapshotsByCallID: [String: SubagentRunSnapshot] = [:]
    private var snapshotOrder: [String] = []
    private var activeChildSessionIDs: Set<SessionID> = []
    private var activeOrchestrators: [SessionID: AgentOrchestrator] = [:]
    private var activeParentByChild: [SessionID: SessionID] = [:]

    public init(
        parentRegistry: ToolRegistry,
        modelResolver: any SubagentModelResolver,
        policyEngine: PolicyEngine,
        hookPipeline: AgentHookPipeline,
        sessionStore: SessionStore,
        fileEditGuard: FileEditGuard,
        planStore: PlanStore,
        processRegistry: BackgroundProcessRegistry,
        pathLockCoordinator: SharedPathLockCoordinator = SharedPathLockCoordinator(),
        redactor: Redactor? = nil,
        profileCatalog: SubagentProfileCatalog = .standard,
        configuration: SubagentCoordinatorConfiguration = .standard,
        toolExecutionConfiguration: ToolExecutionEngineConfiguration = .standard,
        mediaCache: ContentAddressedMediaCache = ContentAddressedMediaCache(),
        summarizerFactory: SummarizerFactory? = nil,
        retrySleep: @escaping LLMRetryingProvider.SleepFunction = { duration in
            if duration > .zero {
                try await Task.sleep(for: duration)
            }
        },
        retryRandomUnit: @escaping LLMRetryingProvider.RandomUnitFunction = { Double.random(in: 0.0...1.0) }
    ) {
        self.parentRegistry = parentRegistry
        self.modelResolver = modelResolver
        self.policyEngine = policyEngine
        self.hookPipeline = hookPipeline
        self.sessionStore = sessionStore
        self.fileEditGuard = fileEditGuard
        self.planStore = planStore
        self.processRegistry = processRegistry
        self.pathLockCoordinator = pathLockCoordinator
        self.redactor = redactor
        self.profileCatalog = profileCatalog
        self.configuration = configuration
        self.toolExecutionConfiguration = toolExecutionConfiguration
        self.mediaCache = mediaCache
        self.summarizerFactory = summarizerFactory ?? { route in
            LLMCompactionSummarizer(provider: route.provider, modelID: route.modelID)
        }
        self.retrySleep = retrySleep
        self.retryRandomUnit = retryRandomUnit
        self.concurrencyLimiter = SubagentConcurrencyLimiter(limit: configuration.maxConcurrentSubagents)
        self.snapshotsBroadcaster = StateBroadcaster(initialState: [:])
    }

    // MARK: - Live Observability & Runtime Control

    public nonisolated var currentSnapshots: [String: SubagentRunSnapshot] {
        snapshotsBroadcaster.currentState
    }

    public nonisolated func subscribeSnapshots(
        bufferingPolicy: AsyncStream<[String: SubagentRunSnapshot]>.Continuation.BufferingPolicy = .bufferingNewest(64)
    ) -> AsyncStream<[String: SubagentRunSnapshot]> {
        snapshotsBroadcaster.subscribe(bufferingPolicy: bufferingPolicy)
    }

    public func setMaxConcurrentSubagents(_ limit: Int) async {
        await concurrencyLimiter.setLimit(limit)
    }

    public func currentMaxConcurrentSubagents() async -> Int {
        await concurrencyLimiter.currentLimit()
    }

    /// Returns the live `AgentOrchestrator` for an actively executing child session so UI drill-down
    /// can stream its reasoning and tool execution in real time.
    public func activeOrchestrator(for childSessionID: SessionID) -> AgentOrchestrator? {
        activeOrchestrators[childSessionID]
    }

    /// Cancels all active subagents belonging to `parentSessionID` (e.g. before deleting a parent session).
    public func hasActiveSubagents(for parentSessionID: SessionID) -> Bool {
        activeParentByChild.values.contains(parentSessionID)
    }

    public func cancelSubagents(for parentSessionID: SessionID, reason: String) async {
        let matchingChildren = activeParentByChild.compactMap { childID, parentID in
            parentID == parentSessionID ? childID : nil
        }
        for childID in matchingChildren {
            if let orchestrator = activeOrchestrators[childID] {
                await orchestrator.cancelCurrentTurn(reason: reason, clearQueue: true)
            }
            await processRegistry.terminateAll(for: childID)
        }
    }

    // MARK: - Unified Subagent Execution

    public func run(
        role: SubagentRole,
        description: String,
        prompt: String,
        resumeID: String? = nil,
        workingDirectoryOverride: String? = nil,
        maxSteps: Int? = nil,
        parentCallID: String,
        parentTurnID: UUID?,
        runtimeContext: RuntimeSessionContext,
        runtime: any ExecutionRuntime,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void = { _ in }
    ) async throws -> SubagentRunResult {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            throw ModelRecoverableError(
                code: "invalid_subagent_prompt",
                message: "Subagent prompt must not be empty.",
                recoveryHint: "Provide a clear, self-contained task prompt for the subagent."
            )
        }

        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = trimmedDescription.isEmpty ? "\(role.displayName) Task" : trimmedDescription
        let profile = profileCatalog.profile(for: role)
        let effectiveMaxSteps = min(
            max(1, maxSteps ?? profile.defaultMaxSteps),
            profile.hardMaxSteps
        )

        let parentSessionID = runtimeContext.sessionID
        let resolvedWorkingDirectory = Self.resolveWorkingDirectory(
            override: workingDirectoryOverride,
            base: runtimeContext.workingDirectory,
            homeDirectory: runtime.descriptor.homeDirectory
        )

        // 1. Resolve or create child session with strict ownership + actor-reentrancy busy guard.
        let childSessionID: SessionID
        let wasResumed: Bool
        let effectiveChildWorkingDir: String
        let priorInputTokens: Int
        let priorOutputTokens: Int
        let priorCachedTokens: Int
        let currentResumedCount: Int

        if let rawResume = resumeID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawResume.isEmpty {
            guard let targetID = SessionID(uuidString: rawResume) else {
                throw ModelRecoverableError(
                    code: "invalid_resume_id",
                    message: "Invalid subagent resume_id '\(rawResume)'. Expected a valid UUID.",
                    recoveryHint: "Pass the exact subagent_id returned by a previous subagent call in this session."
                )
            }
            guard let existing = try await sessionStore.projection(for: targetID) else {
                throw ModelRecoverableError(
                    code: "subagent_not_found",
                    message: "Subagent session '\(rawResume)' does not exist.",
                    recoveryHint: "Omit resume_id to start a new subagent, or pass a valid subagent_id from this session."
                )
            }
            guard existing.parentSessionID == parentSessionID else {
                throw ModelRecoverableError(
                    code: "subagent_not_owned",
                    message: "Subagent '\(rawResume)' does not belong to the current session.",
                    recoveryHint: "Only subagents spawned within the current session may be resumed; omit resume_id to launch a fresh subagent."
                )
            }
            if let storedRole = existing.subagentRole, storedRole != role.rawValue {
                throw ModelRecoverableError(
                    code: "subagent_role_mismatch",
                    message: "Subagent '\(rawResume)' has role '\(storedRole)' and cannot be resumed as '\(role.rawValue)'.",
                    recoveryHint: "Pass role='\(storedRole)' when resuming this subagent, or omit resume_id to spawn a new '\(role.rawValue)' subagent."
                )
            }
            if let existingRuntime = existing.activeRuntimeID, existingRuntime != runtime.descriptor.id {
                throw ModelRecoverableError(
                    code: "subagent_runtime_mismatch",
                    message: "Subagent '\(rawResume)' belongs to runtime '\(existingRuntime.rawValue)' and cannot be resumed on '\(runtime.descriptor.id.rawValue)'.",
                    recoveryHint: "Omit resume_id to spawn a new subagent on the active runtime."
                )
            }
            // Re-check atomically AFTER suspension point to prevent parallel same-resume_id races.
            guard activeChildSessionIDs.insert(targetID).inserted else {
                throw ModelRecoverableError(
                    code: "subagent_busy",
                    message: "Subagent '\(rawResume)' is already running in parallel.",
                    recoveryHint: "Wait for the active invocation to finish before resuming the same subagent_id."
                )
            }

            childSessionID = targetID
            wasResumed = true
            effectiveChildWorkingDir = workingDirectoryOverride != nil ? resolvedWorkingDirectory : existing.workingDirectory
            priorInputTokens = existing.totalInputTokens
            priorOutputTokens = existing.totalOutputTokens
            priorCachedTokens = existing.totalCachedInputTokens
            currentResumedCount = max(1, existing.turnCount)

            if workingDirectoryOverride != nil && effectiveChildWorkingDir != existing.workingDirectory {
                do {
                    _ = try await sessionStore.updateWorkingDirectory(
                        effectiveChildWorkingDir,
                        for: childSessionID,
                        appendEvent: true
                    )
                } catch {
                    activeChildSessionIDs.remove(targetID)
                    throw error
                }
            }
        } else {
            let newID = SessionID()
            activeChildSessionIDs.insert(newID)
            do {
                guard let parentProjection = try await sessionStore.projection(for: parentSessionID) else {
                    throw SessionStoreError.sessionNotFound(parentSessionID)
                }
                _ = try await sessionStore.createSession(
                    id: newID,
                    title: effectiveTitle,
                    activeRuntimeID: runtime.descriptor.id,
                    workingDirectory: resolvedWorkingDirectory,
                    workspaceBinding: parentProjection.workspaceBinding,
                    parentSessionID: parentSessionID,
                    subagentRole: role.rawValue
                )
                if !runtime.descriptor.locality.isRemote {
                    try? fileEditGuard.layout.ensureSessionAuxiliaryDirectoriesExist(for: newID)
                }
            } catch {
                activeChildSessionIDs.remove(newID)
                throw error
            }
            childSessionID = newID
            wasResumed = false
            effectiveChildWorkingDir = resolvedWorkingDirectory
            priorInputTokens = 0
            priorOutputTokens = 0
            priorCachedTokens = 0
            currentResumedCount = 0
        }

        activeParentByChild[childSessionID] = parentSessionID

        let startedAt = Date()
        let route = await modelResolver.resolveModelRoute(for: role, parentSessionID: parentSessionID)

        // Publish initial `.queued` snapshot before acquiring concurrency slot.
        var currentSnapshot = SubagentRunSnapshot(
            childSessionID: childSessionID,
            parentSessionID: parentSessionID,
            parentTurnID: parentTurnID,
            parentCallID: parentCallID,
            role: role,
            title: effectiveTitle,
            modelID: route.modelID,
            status: .queued,
            stepsCompleted: 0,
            maxSteps: effectiveMaxSteps,
            startedAt: startedAt,
            resumedCount: currentResumedCount
        )
        recordSnapshot(currentSnapshot)
        await emitProgress(.statusMessage(callID: parentCallID, message: "Queued \(role.displayName): \(effectiveTitle)"))

        var acquiredSlot = false
        var didCleanup = false
        func performCleanup() async {
            guard !didCleanup else { return }
            didCleanup = true
            activeOrchestrators.removeValue(forKey: childSessionID)
            activeParentByChild.removeValue(forKey: childSessionID)
            await processRegistry.terminateAll(for: childSessionID)
            await runtime.releaseSession(childSessionID)
            if acquiredSlot {
                await concurrencyLimiter.release()
            }
            // Remove busy lock strictly AFTER process cleanup so an immediate resume_id never races with terminateAll.
            activeChildSessionIDs.remove(childSessionID)
        }
        defer {
            if !didCleanup {
                activeOrchestrators.removeValue(forKey: childSessionID)
                activeParentByChild.removeValue(forKey: childSessionID)
                activeChildSessionIDs.remove(childSessionID)
                let procReg = self.processRegistry
                let limiter = self.concurrencyLimiter
                let shouldRelease = acquiredSlot
                Task {
                    await procReg.terminateAll(for: childSessionID)
                    await runtime.releaseSession(childSessionID)
                    if shouldRelease {
                        await limiter.release()
                    }
                }
            }
        }

        // 2. Acquire bounded concurrency slot (cancellation-safe).
        do {
            try await concurrencyLimiter.acquire()
            acquiredSlot = true
        } catch is CancellationError {
            currentSnapshot = Self.updating(currentSnapshot, status: .cancelled, finishedAt: Date())
            recordSnapshot(currentSnapshot)
            await performCleanup()
            throw CancellationError()
        }

        // 3. Build strictly filtered child ToolRegistry & dedicated AgentOrchestrator.
        let filteredTools = await resolveAllowedTools(for: profile)
        let childRegistry = ToolRegistry()
        try await childRegistry.register(filteredTools)
        let allowedToolNames = await childRegistry.allDefinitions().map(\.name)

        let childToolEngine = ToolExecutionEngine(
            registry: childRegistry,
            policyEngine: policyEngine,
            loopDetector: ToolLoopDetector(),
            hookPipeline: hookPipeline,
            sessionStore: sessionStore,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            redactor: redactor,
            configuration: toolExecutionConfiguration,
            pathLockCoordinator: pathLockCoordinator
        )

        let childContextEngine = ContextEngine(
            sessionStore: sessionStore,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            redactor: redactor,
            summarizer: summarizerFactory(route),
            mediaCache: mediaCache,
            configuration: ContextEngineConfiguration(
                contextWindowTokens: route.contextWindowTokens,
                autoCompactionEnabled: route.autoCompactionEnabled,
                compactionHighWatermarkRatio: route.compactionHighWatermarkRatio,
                reservedOutputTokens: route.maxOutputTokens ?? 4_096,
                enablePromptCaching: route.enablePromptCaching
            )
        )

        let childConfig = AgentOrchestratorConfiguration(
            maxStepsPerTurn: effectiveMaxSteps,
            maxQueuedPrompts: 4,
            baseSystemPrompt: profile.systemPrompt,
            modelID: route.modelID,
            maxOutputTokens: route.maxOutputTokens,
            temperature: route.temperature,
            reasoning: route.reasoning,
            defaultWorkingDirectory: effectiveChildWorkingDir
        )

        let childOrchestrator = AgentOrchestrator(
            sessionID: childSessionID,
            runtime: runtime,
            llmProvider: route.provider,
            retryPolicy: configuration.retryPolicy,
            contextEngine: childContextEngine,
            toolExecutionEngine: childToolEngine,
            sessionStore: sessionStore,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            redactor: redactor,
            configuration: childConfig,
            retrySleep: retrySleep,
            retryRandomUnit: retryRandomUnit
        )
        _ = try await childOrchestrator.syncFromStore()
        activeOrchestrators[childSessionID] = childOrchestrator

        currentSnapshot = Self.updating(currentSnapshot, status: .running, stepsCompleted: 1)
        recordSnapshot(currentSnapshot)
        await emitProgress(.statusMessage(callID: parentCallID, message: "Running \(role.displayName): \(effectiveTitle)"))

        // 4. Observe child AgentOrchestrator live state and forward throttled updates.
        let childStateStream = childOrchestrator.subscribeState()
        let observerTask = Task { [weak self] in
            var lastKnownToolName: String?
            var lastKnownToolSummary: String?
            var lastBroadcastTime = ContinuousClock.now
            var lastBroadcastKey = ""

            for await orchSnapshot in childStateStream {
                if Task.isCancelled { break }
                guard let self else { break }

                var nextStatus: SubagentExecutionStatus = .running
                var nextStep = 1
                switch orchSnapshot.phase {
                case .running(_, let step):
                    nextStatus = .running
                    nextStep = step
                    if let call = orchSnapshot.streaming?.activeToolCalls.last {
                        lastKnownToolName = call.toolName
                        lastKnownToolSummary = Self.extractToolSummary(call)
                    } else if orchSnapshot.streaming != nil {
                        lastKnownToolName = nil
                        lastKnownToolSummary = nil
                    }
                case .retrying(_, let step, _):
                    nextStatus = .running
                    nextStep = step
                case .executingTools(_, let step):
                    nextStatus = .running
                    nextStep = step
                case .idle, .stopping, .paused, .failed, .cancelled:
                    continue
                }

                let proj = orchSnapshot.projection
                let deltaIn = max(0, (proj?.totalInputTokens ?? priorInputTokens) - priorInputTokens)
                let deltaOut = max(0, (proj?.totalOutputTokens ?? priorOutputTokens) - priorOutputTokens)
                let deltaCached = max(0, (proj?.totalCachedInputTokens ?? priorCachedTokens) - priorCachedTokens)

                let semanticKey = "\(nextStatus.rawValue)|\(nextStep)|\(lastKnownToolName ?? "")|\(lastKnownToolSummary ?? "")"
                let now = ContinuousClock.now
                let elapsed = now - lastBroadcastTime
                guard semanticKey != lastBroadcastKey || elapsed >= .milliseconds(200) else {
                    continue
                }
                lastBroadcastKey = semanticKey
                lastBroadcastTime = now

                let updated = SubagentRunSnapshot(
                    childSessionID: childSessionID,
                    parentSessionID: parentSessionID,
                    parentTurnID: parentTurnID,
                    parentCallID: parentCallID,
                    role: role,
                    title: effectiveTitle,
                    modelID: route.modelID,
                    status: nextStatus,
                    stepsCompleted: nextStep,
                    maxSteps: effectiveMaxSteps,
                    activeToolName: lastKnownToolName,
                    activeToolSummary: lastKnownToolSummary,
                    totalInputTokens: deltaIn,
                    totalOutputTokens: deltaOut,
                    totalCachedInputTokens: deltaCached,
                    startedAt: startedAt,
                    finishedAt: nil,
                    resumedCount: currentResumedCount
                )
                await self.recordSnapshot(updated)

                if let toolName = lastKnownToolName {
                    let detail = lastKnownToolSummary.map { " \($0)" } ?? ""
                    await emitProgress(.statusMessage(callID: parentCallID, message: "Step \(nextStep)/\(effectiveMaxSteps) · \(toolName)\(detail)"))
                } else {
                    await emitProgress(.statusMessage(callID: parentCallID, message: "Step \(nextStep)/\(effectiveMaxSteps) · Thinking…"))
                }
            }
        }

        // 5. Execute turn with structured cancellation forwarding + bulkhead fault isolation.
        do {
            let summary = try await withTaskCancellationHandler {
                try await childOrchestrator.runPrompt(trimmedPrompt)
            } onCancel: {
                Task {
                    await childOrchestrator.cancelCurrentTurn(reason: "Parent turn cancelled", clearQueue: true)
                }
            }
            observerTask.cancel()

            let bounded = boundAndRedact(
                summary.finalText.isEmpty ? "Subagent completed with no output." : summary.finalText,
                maxCharacters: profile.maxOutputCharacters
            )
            let terminal = SubagentRunSnapshot(
                childSessionID: childSessionID,
                parentSessionID: parentSessionID,
                parentTurnID: parentTurnID,
                parentCallID: parentCallID,
                role: role,
                title: effectiveTitle,
                modelID: route.modelID,
                status: .completed,
                stepsCompleted: summary.stepsExecuted,
                maxSteps: effectiveMaxSteps,
                activeToolName: nil,
                activeToolSummary: nil,
                totalInputTokens: summary.totalUsage.inputTokens,
                totalOutputTokens: summary.totalUsage.outputTokens,
                totalCachedInputTokens: summary.totalUsage.cachedInputTokens,
                startedAt: startedAt,
                finishedAt: Date(),
                resumedCount: currentResumedCount
            )
            recordSnapshot(terminal)
            await performCleanup()

            return SubagentRunResult(
                childSessionID: childSessionID,
                role: role,
                modelID: route.modelID,
                summary: bounded,
                stepsUsed: summary.stepsExecuted,
                usage: summary.totalUsage,
                status: .completed,
                allowedTools: allowedToolNames,
                isError: false,
                errorCode: nil,
                wasResumed: wasResumed
            )
        } catch is CancellationError {
            observerTask.cancel()
            await childOrchestrator.cancelCurrentTurn(reason: "Parent turn cancelled", clearQueue: true)
            let delta = await computeUsageDelta(
                childSessionID: childSessionID,
                priorIn: priorInputTokens,
                priorOut: priorOutputTokens,
                priorCached: priorCachedTokens
            )
            let cancelledSnapshot = SubagentRunSnapshot(
                childSessionID: childSessionID,
                parentSessionID: parentSessionID,
                parentTurnID: parentTurnID,
                parentCallID: parentCallID,
                role: role,
                title: effectiveTitle,
                modelID: route.modelID,
                status: .cancelled,
                stepsCompleted: snapshotsByCallID[parentCallID]?.stepsCompleted ?? 0,
                maxSteps: effectiveMaxSteps,
                totalInputTokens: delta.inputTokens,
                totalOutputTokens: delta.outputTokens,
                totalCachedInputTokens: delta.cachedInputTokens,
                startedAt: startedAt,
                finishedAt: Date(),
                resumedCount: currentResumedCount
            )
            recordSnapshot(cancelledSnapshot)
            await performCleanup()
            throw CancellationError()
        } catch let fatal as FatalTurnError where fatal.code == "max_steps_exceeded" || fatal.code == "loop_circuit_breaker" {
            // Bulkhead: contain step-cap and loop circuit breakers cleanly and return partial findings.
            observerTask.cancel()
            let stopStatus: SubagentExecutionStatus = (fatal.code == "max_steps_exceeded") ? .maxStepsReached : .loopCircuitBreaker
            let partial = await extractLastAssistantText(for: childSessionID)
            let reasonLabel = (fatal.code == "max_steps_exceeded")
                ? "step limit (\(effectiveMaxSteps) steps)"
                : "subagent loop circuit breaker (\(fatal.message))"
            let rawText: String
            if let partial, !partial.isEmpty {
                rawText = "[Subagent stopped: reached \(reasonLabel). Partial findings:]\n\(partial)"
            } else {
                rawText = "[Subagent stopped: reached \(reasonLabel) before producing a final answer. You may inspect or resume this subagent with resume_id='\(childSessionID.uuidString)'.]"
            }
            let bounded = boundAndRedact(rawText, maxCharacters: profile.maxOutputCharacters)
            let delta = await computeUsageDelta(
                childSessionID: childSessionID,
                priorIn: priorInputTokens,
                priorOut: priorOutputTokens,
                priorCached: priorCachedTokens
            )
            let stepsUsed = (fatal.code == "max_steps_exceeded")
                ? effectiveMaxSteps
                : max(1, snapshotsByCallID[parentCallID]?.stepsCompleted ?? 1)

            let terminal = SubagentRunSnapshot(
                childSessionID: childSessionID,
                parentSessionID: parentSessionID,
                parentTurnID: parentTurnID,
                parentCallID: parentCallID,
                role: role,
                title: effectiveTitle,
                modelID: route.modelID,
                status: stopStatus,
                stepsCompleted: stepsUsed,
                maxSteps: effectiveMaxSteps,
                totalInputTokens: delta.inputTokens,
                totalOutputTokens: delta.outputTokens,
                totalCachedInputTokens: delta.cachedInputTokens,
                startedAt: startedAt,
                finishedAt: Date(),
                resumedCount: currentResumedCount
            )
            recordSnapshot(terminal)
            await performCleanup()

            return SubagentRunResult(
                childSessionID: childSessionID,
                role: role,
                modelID: route.modelID,
                summary: bounded,
                stepsUsed: stepsUsed,
                usage: delta,
                status: stopStatus,
                allowedTools: allowedToolNames,
                isError: false,
                errorCode: nil,
                wasResumed: wasResumed
            )
        } catch {
            // Bulkhead: contain any model/provider/network failure inside this subagent so sibling subagents
            // and the parent orchestrator turn never crash.
            observerTask.cancel()
            let (errCode, errMessage): (String, String) = {
                if let fatal = error as? FatalTurnError {
                    return (fatal.code, fatal.message)
                }
                if let transient = error as? TransientInfraError {
                    return (transient.code, transient.message)
                }
                if let recoverable = error as? ModelRecoverableError {
                    return (recoverable.code, recoverable.message)
                }
                return ("subagent_failed", error.localizedDescription)
            }()

            let redactedMessage = redactor?.redact(errMessage) ?? errMessage
            let delta = await computeUsageDelta(
                childSessionID: childSessionID,
                priorIn: priorInputTokens,
                priorOut: priorOutputTokens,
                priorCached: priorCachedTokens
            )
            let stepsUsed = snapshotsByCallID[parentCallID]?.stepsCompleted ?? 0

            let failedSnapshot = SubagentRunSnapshot(
                childSessionID: childSessionID,
                parentSessionID: parentSessionID,
                parentTurnID: parentTurnID,
                parentCallID: parentCallID,
                role: role,
                title: effectiveTitle,
                modelID: route.modelID,
                status: .failed,
                stepsCompleted: stepsUsed,
                maxSteps: effectiveMaxSteps,
                totalInputTokens: delta.inputTokens,
                totalOutputTokens: delta.outputTokens,
                totalCachedInputTokens: delta.cachedInputTokens,
                startedAt: startedAt,
                finishedAt: Date(),
                resumedCount: currentResumedCount,
                errorMessage: redactedMessage
            )
            recordSnapshot(failedSnapshot)
            await performCleanup()

            return SubagentRunResult(
                childSessionID: childSessionID,
                role: role,
                modelID: route.modelID,
                summary: "Subagent failed [\(errCode)]: \(redactedMessage)",
                stepsUsed: stepsUsed,
                usage: delta,
                status: .failed,
                allowedTools: allowedToolNames,
                isError: true,
                errorCode: errCode,
                wasResumed: wasResumed
            )
        }
    }

    // MARK: - Internal Helpers

    private func resolveAllowedTools(for profile: SubagentProfile) async -> [any AgentTool] {
        let excludedNames: Set<String> = [
            SubagentTool.toolName,
            "plan_update",
        ]
        let allDefs = await parentRegistry.allDefinitions()
        var selected: [any AgentTool] = []
        selected.reserveCapacity(allDefs.count)

        for def in allDefs {
            guard !excludedNames.contains(def.name) else { continue }
            switch profile.toolAccess {
            case .readOnlyOnly:
                guard def.concurrencyTrait == .readOnly else { continue }
            case .allNonSubagent:
                break
            }
            if let tool = await parentRegistry.tool(named: def.name) {
                selected.append(tool)
            }
        }
        return selected
    }

    private func recordSnapshot(_ snapshot: SubagentRunSnapshot) {
        if snapshotsByCallID[snapshot.parentCallID] == nil {
            snapshotOrder.append(snapshot.parentCallID)
        }
        snapshotsByCallID[snapshot.parentCallID] = snapshot

        // Evict oldest completed snapshots beyond retention cap so long sessions remain bounded in memory.
        while snapshotOrder.count > configuration.maxRetainedSnapshots {
            if let evictIdx = snapshotOrder.firstIndex(where: { key in
                guard let s = snapshotsByCallID[key] else { return true }
                return !s.status.isActive
            }) {
                let key = snapshotOrder.remove(at: evictIdx)
                snapshotsByCallID.removeValue(forKey: key)
            } else {
                break
            }
        }

        snapshotsBroadcaster.send(snapshotsByCallID)
    }

    private func computeUsageDelta(
        childSessionID: SessionID,
        priorIn: Int,
        priorOut: Int,
        priorCached: Int
    ) async -> TokenUsage {
        guard let proj = try? await sessionStore.projection(for: childSessionID) else {
            return TokenUsage(inputTokens: 0, outputTokens: 0, cachedInputTokens: 0)
        }
        return TokenUsage(
            inputTokens: max(0, proj.totalInputTokens - priorIn),
            outputTokens: max(0, proj.totalOutputTokens - priorOut),
            cachedInputTokens: max(0, proj.totalCachedInputTokens - priorCached)
        )
    }

    private func extractLastAssistantText(for childSessionID: SessionID) async -> String? {
        guard let events = try? await sessionStore.activePathEvents(for: childSessionID, types: [.assistantTurn]) else {
            return nil
        }
        for envelope in events.reversed() {
            if case .assistantTurn(let turn) = envelope.payload {
                let trimmed = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    private func boundAndRedact(_ raw: String, maxCharacters: Int) -> String {
        let scrubbed = (redactor?.redact(raw) ?? raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard scrubbed.count > maxCharacters else {
            return scrubbed
        }
        let idx = scrubbed.index(scrubbed.startIndex, offsetBy: maxCharacters)
        return String(scrubbed[..<idx]) + "\n[Subagent summary truncated to \(maxCharacters) characters]"
    }

    private static func resolveWorkingDirectory(
        override: String?,
        base: String,
        homeDirectory: String = "/root"
    ) -> String {
        guard let raw = override?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return GuestPathResolver.normalizeLexicalAbsolutePath(base)
        }
        return PolicyEngine.resolveLexicalPath(raw, workingDirectory: base, homeDirectory: homeDirectory)
    }

    private static func updating(
        _ snapshot: SubagentRunSnapshot,
        status: SubagentExecutionStatus,
        stepsCompleted: Int? = nil,
        finishedAt: Date? = nil
    ) -> SubagentRunSnapshot {
        SubagentRunSnapshot(
            childSessionID: snapshot.childSessionID,
            parentSessionID: snapshot.parentSessionID,
            parentTurnID: snapshot.parentTurnID,
            parentCallID: snapshot.parentCallID,
            role: snapshot.role,
            title: snapshot.title,
            modelID: snapshot.modelID,
            status: status,
            stepsCompleted: stepsCompleted ?? snapshot.stepsCompleted,
            maxSteps: snapshot.maxSteps,
            activeToolName: snapshot.activeToolName,
            activeToolSummary: snapshot.activeToolSummary,
            totalInputTokens: snapshot.totalInputTokens,
            totalOutputTokens: snapshot.totalOutputTokens,
            totalCachedInputTokens: snapshot.totalCachedInputTokens,
            startedAt: snapshot.startedAt,
            finishedAt: finishedAt ?? snapshot.finishedAt,
            resumedCount: snapshot.resumedCount,
            errorMessage: snapshot.errorMessage
        )
    }

    private static func extractToolSummary(_ call: ToolCallRecord) -> String? {
        guard let data = call.argumentsJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let candidateKeys = ["path", "pattern", "command", "query", "url", "description"]
        for key in candidateKeys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed.count > 64 ? String(trimmed.prefix(64)) + "…" : trimmed
                }
            }
        }
        return nil
    }
}
