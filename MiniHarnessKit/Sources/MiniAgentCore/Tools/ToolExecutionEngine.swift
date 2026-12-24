import CryptoKit
import Foundation
import MiniRuntimeSPI
import os

// MARK: - Engine Configuration & Outcome

public struct ToolExecutionEngineConfiguration: Sendable, Equatable {
    /// Maximum concurrent `.readOnly` tools per session.
    public let maxConcurrentReadOnly: Int
    /// Outputs strictly exceeding this UTF-8 byte count are offloaded to the session's offload directory.
    public let offloadThresholdBytes: Int
    /// Maximum head bytes kept inline in an offloaded tool result summary.
    public let offloadSummaryHeadBytes: Int
    /// Maximum tail bytes kept inline in an offloaded tool result summary.
    public let offloadSummaryTailBytes: Int

    public init(
        maxConcurrentReadOnly: Int = 4,
        offloadThresholdBytes: Int = 16_384,
        offloadSummaryHeadBytes: Int = 4_096,
        offloadSummaryTailBytes: Int = 4_096
    ) {
        let threshold = max(1_024, offloadThresholdBytes)
        let maxSummarySide = max(256, threshold / 4)
        self.maxConcurrentReadOnly = max(1, maxConcurrentReadOnly)
        self.offloadThresholdBytes = threshold
        self.offloadSummaryHeadBytes = min(max(256, offloadSummaryHeadBytes), maxSummarySide)
        self.offloadSummaryTailBytes = min(max(256, offloadSummaryTailBytes), maxSummarySide)
    }

    public static let standard = ToolExecutionEngineConfiguration()
}

public struct ToolExecutionOutcome: Sendable, Equatable {
    public let result: ToolResultRecord
    public let artifactPaths: [String]

    public init(
        result: ToolResultRecord,
        artifactPaths: [String] = []
    ) {
        self.result = result
        self.artifactPaths = artifactPaths
    }
}

/// Terminal disposition of a tool batch execution.
public enum ToolBatchTermination: Sendable {
    case completed
    case cancelled
    case failed(Error)
}

/// Complete 1-to-1 paired outcome for every call in a tool batch, including synthesized
/// cancellation/abort records for interrupted calls so event logs and UI never leave dangling calls.
public struct ToolBatchExecutionResult: Sendable {
    public let outcomes: [ToolExecutionOutcome]
    public let termination: ToolBatchTermination

    public init(outcomes: [ToolExecutionOutcome], termination: ToolBatchTermination) {
        self.outcomes = outcomes
        self.termination = termination
    }
}

// MARK: - Per-Session Concurrency Coordinator (Trait + Canonical Path Locking)

private final class PermitGate: Sendable {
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

    /// Atomically claims the gate and resumes any installed continuation.
    /// Returns `true` if THIS call won the transition, or `false` if already finished/cancelled.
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

/// Starvation-free, deadlock-free scheduler enforcing:
/// - `.readOnly`: parallel up to `maxConcurrentReadOnly`, sharing path reader locks.
/// - `.workspaceMutating`: exclusive writer lock per sorted canonical host path.
/// - `.exclusive`: session-wide barrier waiting for all active non-exclusive operations to drain.
internal actor SessionConcurrencyCoordinator {
    struct Lease: Sendable {
        let sessionID: SessionID
        let trait: ToolConcurrencyTrait
        let canonicalPaths: [String]
    }

    private struct Waiter {
        let id: UUID
        let trait: ToolConcurrencyTrait
        let canonicalPaths: [String]
        let gate: PermitGate
    }

    private struct SessionState {
        var activeExclusive: Bool = false
        var activeReadOnly: Int = 0
        var activeMutating: Int = 0
        var pathReaders: [String: Int] = [:]
        var pathWriters: [String: Int] = [:]
        var queue: [Waiter] = []

        var activeNonExclusive: Int { activeReadOnly + activeMutating }
    }

    private var maxConcurrentReadOnly: Int
    private var sessions: [SessionID: SessionState] = [:]

    init(maxConcurrentReadOnly: Int) {
        self.maxConcurrentReadOnly = max(1, maxConcurrentReadOnly)
    }

    func setMaxConcurrentReadOnly(_ limit: Int) {
        self.maxConcurrentReadOnly = max(1, limit)
        for sessionID in Array(sessions.keys) {
            drainQueue(for: sessionID)
        }
    }

    func currentMaxConcurrentReadOnly() -> Int {
        maxConcurrentReadOnly
    }

    func acquire(
        sessionID: SessionID,
        trait: ToolConcurrencyTrait,
        canonicalPaths: [String]
    ) async throws -> Lease {
        try Task.checkCancellation()
        let normalizedPaths = Array(Set(canonicalPaths)).sorted()
        var state = sessions[sessionID] ?? SessionState()

        if canGrantImmediately(trait: trait, paths: normalizedPaths, in: state, earlierWaiters: state.queue) {
            grant(trait: trait, paths: normalizedPaths, in: &state)
            sessions[sessionID] = state
            return Lease(sessionID: sessionID, trait: trait, canonicalPaths: normalizedPaths)
        }

        let waiterID = UUID()
        let gate = PermitGate()
        state.queue.append(Waiter(id: waiterID, trait: trait, canonicalPaths: normalizedPaths, gate: gate))
        sessions[sessionID] = state

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
            }
        } onCancel: {
            gate.finish(with: .failure(CancellationError()))
            Task {
                await self.cancelWaiter(sessionID: sessionID, waiterID: waiterID)
            }
        }

        return Lease(sessionID: sessionID, trait: trait, canonicalPaths: normalizedPaths)
    }

    func release(_ lease: Lease) {
        guard var state = sessions[lease.sessionID] else { return }
        switch lease.trait {
        case .exclusive:
            state.activeExclusive = false
        case .readOnly:
            state.activeReadOnly = max(0, state.activeReadOnly - 1)
            for path in lease.canonicalPaths {
                let next = max(0, (state.pathReaders[path] ?? 0) - 1)
                if next == 0 {
                    state.pathReaders.removeValue(forKey: path)
                } else {
                    state.pathReaders[path] = next
                }
            }
        case .workspaceMutating:
            state.activeMutating = max(0, state.activeMutating - 1)
            for path in lease.canonicalPaths {
                let next = max(0, (state.pathWriters[path] ?? 0) - 1)
                if next == 0 {
                    state.pathWriters.removeValue(forKey: path)
                } else {
                    state.pathWriters[path] = next
                }
            }
        }
        sessions[lease.sessionID] = state
        drainQueue(for: lease.sessionID)
    }

    private func cancelWaiter(sessionID: SessionID, waiterID: UUID) {
        guard var state = sessions[sessionID] else { return }
        state.queue.removeAll { $0.id == waiterID }
        sessions[sessionID] = state
        drainQueue(for: sessionID)
    }

    private func drainQueue(for sessionID: SessionID) {
        guard var state = sessions[sessionID] else { return }

        var idx = 0
        while idx < state.queue.count {
            let candidate = state.queue[idx]
            let earlier = Array(state.queue[..<idx])
            if canGrantImmediately(
                trait: candidate.trait,
                paths: candidate.canonicalPaths,
                in: state,
                earlierWaiters: earlier
            ) {
                state.queue.remove(at: idx)
                // Only grant the lease if THIS drain wins the gate; if the waiter was already cancelled
                // concurrently by `onCancel`, discard it without incrementing active counts (zero lease leak!).
                if candidate.gate.finish(with: .success(())) {
                    grant(trait: candidate.trait, paths: candidate.canonicalPaths, in: &state)
                }
                continue
            }
            idx += 1
        }

        if state.activeExclusive == false && state.activeNonExclusive == 0 && state.queue.isEmpty {
            sessions.removeValue(forKey: sessionID)
        } else {
            sessions[sessionID] = state
        }
    }

    private func canGrantImmediately(
        trait: ToolConcurrencyTrait,
        paths: [String],
        in state: SessionState,
        earlierWaiters: [Waiter]
    ) -> Bool {
        if state.activeExclusive {
            return false
        }

        switch trait {
        case .exclusive:
            // Must drain all active work and respect FIFO order ahead of it.
            return state.activeNonExclusive == 0 && earlierWaiters.isEmpty

        case .readOnly:
            if state.activeReadOnly >= maxConcurrentReadOnly {
                return false
            }
            // Do not jump ahead of a waiting `.exclusive` barrier.
            if earlierWaiters.contains(where: { $0.trait == .exclusive }) {
                return false
            }
            for path in paths {
                if (state.pathWriters[path] ?? 0) > 0 {
                    return false
                }
                // Do not starve an earlier writer on the exact same path.
                if earlierWaiters.contains(where: { $0.trait == .workspaceMutating && $0.canonicalPaths.contains(path) }) {
                    return false
                }
            }
            return true

        case .workspaceMutating:
            // Do not jump ahead of a waiting `.exclusive` barrier.
            if earlierWaiters.contains(where: { $0.trait == .exclusive }) {
                return false
            }
            for path in paths {
                if (state.pathWriters[path] ?? 0) > 0 || (state.pathReaders[path] ?? 0) > 0 {
                    return false
                }
                // Respect FIFO order for any earlier reader or writer touching the same path.
                if earlierWaiters.contains(where: { $0.canonicalPaths.contains(path) }) {
                    return false
                }
            }
            return true
        }
    }

    private func grant(trait: ToolConcurrencyTrait, paths: [String], in state: inout SessionState) {
        switch trait {
        case .exclusive:
            state.activeExclusive = true
        case .readOnly:
            state.activeReadOnly += 1
            for path in paths {
                state.pathReaders[path, default: 0] += 1
            }
        case .workspaceMutating:
            state.activeMutating += 1
            for path in paths {
                state.pathWriters[path, default: 0] += 1
            }
        }
    }
}

// MARK: - ToolExecutionEngine

/// Unified governance and execution pipeline for ALL built-in tools, plugins, and MCP adapters.
///
/// Pipeline order (zero bypasses):
/// `Registry Lookup` → `LoopDetector (pre)` → `BeforeToolHooks (ShellDialect / Plugins)`
/// → `PolicyEngine (Deterministic Hard Guardrail)` → `Concurrency Trait Scheduler`
/// → `Tool.execute` → `Optional Redactor` → `>16KB Offload`
/// → `AfterToolHooks` → `LoopDetector (post)`.
public actor ToolExecutionEngine {
    public let registry: ToolRegistry
    public let policyEngine: PolicyEngine
    public let loopDetector: ToolLoopDetector
    public let hookPipeline: AgentHookPipeline
    public let sessionStore: SessionStore
    public let fileEditGuard: FileEditGuard
    public let planStore: PlanStore
    public let processRegistry: BackgroundProcessRegistry
    public let redactor: Redactor?
    public let configuration: ToolExecutionEngineConfiguration
    public let pathLockCoordinator: SharedPathLockCoordinator

    private let concurrencyCoordinator: SessionConcurrencyCoordinator

    public init(
        registry: ToolRegistry,
        policyEngine: PolicyEngine,
        loopDetector: ToolLoopDetector,
        hookPipeline: AgentHookPipeline,
        sessionStore: SessionStore,
        fileEditGuard: FileEditGuard,
        planStore: PlanStore,
        processRegistry: BackgroundProcessRegistry,
        redactor: Redactor? = nil,
        configuration: ToolExecutionEngineConfiguration = .standard,
        pathLockCoordinator: SharedPathLockCoordinator = SharedPathLockCoordinator()
    ) {
        self.registry = registry
        self.policyEngine = policyEngine
        self.loopDetector = loopDetector
        self.hookPipeline = hookPipeline
        self.sessionStore = sessionStore
        self.fileEditGuard = fileEditGuard
        self.planStore = planStore
        self.processRegistry = processRegistry
        self.redactor = redactor
        self.configuration = configuration
        self.pathLockCoordinator = pathLockCoordinator
        self.concurrencyCoordinator = SessionConcurrencyCoordinator(
            maxConcurrentReadOnly: configuration.maxConcurrentReadOnly
        )
    }

    /// Dynamically updates the maximum concurrent `.readOnly` quota.
    public func setMaxConcurrentReadOnly(_ limit: Int) async {
        await concurrencyCoordinator.setMaxConcurrentReadOnly(limit)
    }

    public func currentMaxConcurrentReadOnly() async -> Int {
        await concurrencyCoordinator.currentMaxConcurrentReadOnly()
    }

    // MARK: - Batch Execution with Trait-Aware Scheduling

    /// Executes a batch of tool calls using concurrency trait scheduling while preserving original batch ordering.
    ///
    /// Scheduling rules:
    /// - Consecutive `.readOnly` calls run concurrently (bounded by `maxConcurrentReadOnly`).
    /// - Consecutive `.workspaceMutating` calls run concurrently across distinct canonical paths,
    ///   while calls targeting the exact same canonical path are strictly serialized in batch order.
    /// - `.exclusive` calls form strict session barriers and run sequentially in batch order.
    public func executeBatch(
        _ calls: [ToolCallRecord],
        runtimeContext: RuntimeSessionContext,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        runtime: any ExecutionRuntime,
        turnID: UUID? = nil,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void = { _ in },
        shouldYieldBeforeNextWave: (@Sendable () async -> Bool)? = nil
    ) async throws -> [ToolExecutionOutcome] {
        let batchResult = await executeBatchWithClosure(
            calls,
            runtimeContext: runtimeContext,
            workspaceBinding: workspaceBinding,
            runtime: runtime,
            turnID: turnID,
            emitProgress: emitProgress,
            shouldYieldBeforeNextWave: shouldYieldBeforeNextWave
        )
        switch batchResult.termination {
        case .completed:
            return batchResult.outcomes
        case .cancelled:
            throw CancellationError()
        case .failed(let error):
            throw error
        }
    }

    /// Executes a tool batch and ALWAYS returns a complete 1-to-1 paired `outcomes` array matching
    /// `calls`, preserving completed outcomes and synthesizing explicit `tool_cancelled` / `tool_aborted`
    /// records for any calls interrupted by cancellation or a fatal turn error.
    public func executeBatchWithClosure(
        _ calls: [ToolCallRecord],
        runtimeContext: RuntimeSessionContext,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        runtime: any ExecutionRuntime,
        turnID: UUID? = nil,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void = { _ in },
        shouldYieldBeforeNextWave: (@Sendable () async -> Bool)? = nil,
        onToolStateChanged: (@Sendable (String, ToolExecutionState) async -> Void)? = nil
    ) async -> ToolBatchExecutionResult {
        guard !calls.isEmpty else {
            return ToolBatchExecutionResult(outcomes: [], termination: .completed)
        }

        var results = Array<ToolExecutionOutcome?>(repeating: nil, count: calls.count)
        let effectiveContext = runtimeContext
        var termination: ToolBatchTermination = .completed

        // Partition batch into deterministic execution waves by trait compatibility.
        var index = 0
        var executedAnyWave = false
        while index < calls.count {
            if Task.isCancelled {
                termination = .cancelled
                break
            }
            if executedAnyWave, let shouldYieldBeforeNextWave, await shouldYieldBeforeNextWave() {
                for skippedIndex in index..<calls.count {
                    let skippedCall = calls[skippedIndex]
                    results[skippedIndex] = ToolExecutionOutcome(
                        result: ToolResultRecord(
                            callID: skippedCall.callID,
                            toolName: skippedCall.toolName,
                            output: "[Skipped because user sent a steering message]",
                            isError: false,
                            errorCode: "steered_by_user",
                            offloadedPath: nil,
                            durationMilliseconds: 0
                        )
                    )
                }
                break
            }
            executedAnyWave = true

            let firstCall = calls[index]
            let firstTrait = await traitForCall(firstCall)

            if firstTrait == .exclusive {
                do {
                    await onToolStateChanged?(firstCall.callID, .running)
                    let outcome = try await executeSingle(
                        firstCall,
                        runtimeContext: effectiveContext,
                        workspaceBinding: workspaceBinding,
                        runtime: runtime,
                        turnID: turnID,
                        emitProgress: emitProgress
                    )
                    results[index] = outcome
                    await onToolStateChanged?(firstCall.callID, .completed(outcome.result))
                    index += 1
                    continue
                } catch is CancellationError {
                    termination = .cancelled
                    break
                } catch {
                    termination = .failed(error)
                    break
                }
            }

            // Collect contiguous non-exclusive wave (`.readOnly` and/or `.workspaceMutating`).
            var waveIndices: [Int] = []
            while index < calls.count {
                let trait = await traitForCall(calls[index])
                if trait == .exclusive { break }
                waveIndices.append(index)
                index += 1
            }

            let waveResult = await executeNonExclusiveWave(
                indices: waveIndices,
                calls: calls,
                runtimeContext: effectiveContext,
                workspaceBinding: workspaceBinding,
                runtime: runtime,
                turnID: turnID,
                emitProgress: emitProgress,
                onToolStateChanged: onToolStateChanged
            )
            for (callIndex, outcome) in waveResult.completed {
                results[callIndex] = outcome
            }
            switch waveResult.termination {
            case .completed:
                continue
            case .cancelled:
                termination = .cancelled
            case .failed(let error):
                termination = .failed(error)
            }
            break
        }

        // Pair every unfinished call with an explicit terminal result record.
        let isCancelled: Bool
        if case .cancelled = termination {
            isCancelled = true
        } else {
            isCancelled = false
        }
        let finalizedOutcomes: [ToolExecutionOutcome] = calls.enumerated().map { idx, call in
            if let existing = results[idx] {
                return existing
            }
            return ToolExecutionOutcome(
                result: ToolResultRecord(
                    callID: call.callID,
                    toolName: call.toolName,
                    output: isCancelled ? "[Cancelled by user]" : "[Aborted due to turn error]",
                    isError: !isCancelled,
                    errorCode: isCancelled ? "tool_cancelled" : "tool_aborted",
                    offloadedPath: nil,
                    durationMilliseconds: 0
                )
            )
        }

        return ToolBatchExecutionResult(outcomes: finalizedOutcomes, termination: termination)
    }

    /// Executes a single tool call through the complete governance pipeline.
    public func execute(
        _ call: ToolCallRecord,
        runtimeContext: RuntimeSessionContext,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        runtime: any ExecutionRuntime,
        turnID: UUID? = nil,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void = { _ in }
    ) async throws -> ToolExecutionOutcome {
        try await executeSingle(
            call,
            runtimeContext: runtimeContext,
            workspaceBinding: workspaceBinding,
            runtime: runtime,
            turnID: turnID,
            emitProgress: emitProgress
        )
    }

    // MARK: - Wave Execution (Deterministic Path-Chain Ordering)

    private func executeNonExclusiveWave(
        indices: [Int],
        calls: [ToolCallRecord],
        runtimeContext: RuntimeSessionContext,
        workspaceBinding: SessionWorkspaceBinding,
        runtime: any ExecutionRuntime,
        turnID: UUID?,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void,
        onToolStateChanged: (@Sendable (String, ToolExecutionState) async -> Void)? = nil
    ) async -> (completed: [(Int, ToolExecutionOutcome)], termination: ToolBatchTermination) {
        let fileSystem = runtime.fileSystem(for: runtimeContext)

        // Pre-resolve canonical target paths per call in exact batch order so calls touching the same
        // canonical path (e.g., two `fs_write`s or `fs_read` followed by `fs_write` on the same file)
        // preserve exact deterministic batch order while unrelated paths run concurrently!
        struct WaveItem {
            let batchIndex: Int
            let call: ToolCallRecord
            let trait: ToolConcurrencyTrait
            let canonicalPaths: Set<String>
        }

        var items: [WaveItem] = []
        items.reserveCapacity(indices.count)
        for batchIndex in indices {
            let call = calls[batchIndex]
            let tool = await registry.tool(named: call.toolName)
            let trait = tool?.definition.concurrencyTrait ?? .readOnly
            let context = makeInvocationContext(
                call: call,
                runtimeContext: runtimeContext,
                workspaceBinding: workspaceBinding,
                runtime: runtime,
                fileSystem: fileSystem,
                turnID: turnID,
                emitProgress: emitProgress
            )
            let paths = resolveCanonicalTargetPaths(for: tool, call: call, context: context)
            items.append(
                WaveItem(
                    batchIndex: batchIndex,
                    call: call,
                    trait: trait,
                    canonicalPaths: Set(paths)
                )
            )
        }

        // Build per-item prerequisite indices for conflicting paths in exact batch order:
        // - `readOnly` conflicts with earlier `workspaceMutating` on the same path.
        // - `workspaceMutating` conflicts with any earlier `readOnly` or `workspaceMutating` on the same path.
        var dependencies: [Int: [Int]] = [:]
        for i in 0..<items.count {
            var deps: [Int] = []
            for j in 0..<i {
                let sharedPaths = !items[i].canonicalPaths.isDisjoint(with: items[j].canonicalPaths)
                guard sharedPaths else { continue }
                if items[i].trait == .workspaceMutating || items[j].trait == .workspaceMutating {
                    deps.append(j)
                }
            }
            dependencies[i] = deps
        }

        // Spawn one child Task per item, awaiting only its conflicting predecessors before executing.
        var tasksByWavePos: [Int: Task<ToolExecutionOutcome, Error>] = [:]
        var orderedResults: [(Int, ToolExecutionOutcome)] = []
        orderedResults.reserveCapacity(items.count)

        for pos in 0..<items.count {
            let item = items[pos]
            let predecessorTasks = (dependencies[pos] ?? []).compactMap { tasksByWavePos[$0] }
            let task = Task<ToolExecutionOutcome, Error> {
                for pred in predecessorTasks {
                    _ = try await pred.value
                }
                try Task.checkCancellation()
                await onToolStateChanged?(item.call.callID, .running)
                let outcome = try await self.executeSingle(
                    item.call,
                    runtimeContext: runtimeContext,
                    workspaceBinding: workspaceBinding,
                    runtime: runtime,
                    turnID: turnID,
                    emitProgress: emitProgress
                )
                await onToolStateChanged?(item.call.callID, .completed(outcome.result))
                return outcome
            }
            tasksByWavePos[pos] = task
        }

        let spawnedTasks = Array(tasksByWavePos.values)
        var termination: ToolBatchTermination = .completed

        await withTaskCancellationHandler {
            for pos in 0..<items.count {
                guard let task = tasksByWavePos[pos] else { continue }
                do {
                    let outcome = try await task.value
                    orderedResults.append((items[pos].batchIndex, outcome))
                } catch is CancellationError {
                    if case .completed = termination {
                        termination = .cancelled
                    }
                    for other in spawnedTasks {
                        other.cancel()
                    }
                } catch {
                    if case .completed = termination {
                        termination = .failed(error)
                    }
                    for other in spawnedTasks {
                        other.cancel()
                    }
                }
            }
        } onCancel: {
            for task in spawnedTasks {
                task.cancel()
            }
        }

        if case .completed = termination, Task.isCancelled {
            termination = .cancelled
        }

        return (orderedResults, termination)
    }

    // MARK: - Single Tool Execution Pipeline

    private func executeSingle(
        _ call: ToolCallRecord,
        runtimeContext: RuntimeSessionContext,
        workspaceBinding: SessionWorkspaceBinding,
        runtime: any ExecutionRuntime,
        turnID: UUID?,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void
    ) async throws -> ToolExecutionOutcome {
        let clock = ContinuousClock()
        let startInstant = clock.now
        let sessionID = runtimeContext.sessionID
        let fileSystem = runtime.fileSystem(for: runtimeContext)

        await emitProgress(.started(callID: call.callID, toolName: call.toolName))

        // 1. Lookup tool in registry.
        guard let tool = await registry.tool(named: call.toolName) else {
            let preUnknown = await loopDetector.evaluateBeforeCall(
                sessionID: sessionID,
                toolName: call.toolName,
                argumentsJSON: call.argumentsJSON,
                isUnknownTool: true
            )
            if case .circuitBreaker(let msg) = preUnknown {
                await emitFatalErrorHook(sessionID: sessionID, turnID: turnID, code: "loop_circuit_breaker", message: msg, toolName: call.toolName)
                throw FatalTurnError(code: "loop_circuit_breaker", message: msg)
            }

            let err = ModelRecoverableError(
                code: "unknown_tool",
                message: "Tool '\(call.toolName)' is not registered.",
                recoveryHint: "Call only tools declared in the active tool schema list."
            )
            let rawText = redactIfNeeded(err.formatForModel())
            let postUnknown = await loopDetector.recordAfterCall(
                sessionID: sessionID,
                toolName: call.toolName,
                argumentsJSON: call.argumentsJSON,
                output: rawText,
                isError: true,
                errorCode: err.code,
                isUnknownTool: true
            )
            if case .circuitBreaker(let msg) = postUnknown {
                await emitFatalErrorHook(sessionID: sessionID, turnID: turnID, code: "loop_circuit_breaker", message: msg, toolName: call.toolName)
                throw FatalTurnError(code: "loop_circuit_breaker", message: msg)
            }

            let durationMs = elapsedMilliseconds(since: startInstant, clock: clock)
            let record = ToolResultRecord(
                callID: call.callID,
                toolName: call.toolName,
                output: rawText,
                isError: true,
                errorCode: err.code,
                offloadedPath: nil,
                durationMilliseconds: durationMs
            )
            await emitProgress(.finished(callID: call.callID, toolName: call.toolName, isError: true))
            return ToolExecutionOutcome(result: record)
        }

        let baseContext = makeInvocationContext(
            call: call,
            runtimeContext: runtimeContext,
            workspaceBinding: workspaceBinding,
            runtime: runtime,
            fileSystem: fileSystem,
            turnID: turnID,
            emitProgress: emitProgress
        )

        // 2. Pre-call ToolLoopDetector evaluation.
        var preLoopWarning: String?
        let preLoopVerdict = await loopDetector.evaluateBeforeCall(
            sessionID: sessionID,
            toolName: call.toolName,
            argumentsJSON: call.argumentsJSON,
            isUnknownTool: false
        )
        switch preLoopVerdict {
        case .allow:
            break
        case .warning(let msg, _):
            preLoopWarning = msg
        case .critical(let msg, _):
            let err = ModelRecoverableError(
                code: "loop_signature_frozen",
                message: msg,
                recoveryHint: "Change tool or parameters instead of repeating the same invocation."
            )
            return try await finalizeErrorOutcome(
                err,
                call: call,
                tool: tool,
                context: baseContext,
                startInstant: startInstant,
                clock: clock,
                preLoopWarning: nil
            )
        case .circuitBreaker(let msg):
            await emitFatalErrorHook(sessionID: sessionID, turnID: turnID, code: "loop_circuit_breaker", message: msg, toolName: call.toolName)
            throw FatalTurnError(code: "loop_circuit_breaker", message: msg)
        }

        // 3. Build policy subject and target paths.
        let policySubject: PolicySubject
        let canonicalPaths: [String]
        do {
            policySubject = try tool.policySubject(argumentsJSON: call.argumentsJSON, context: baseContext)
            let rawPaths = try tool.targetPaths(argumentsJSON: call.argumentsJSON, context: baseContext)
            canonicalPaths = canonicalizePaths(rawPaths, fileSystem: fileSystem)
        } catch let recoverable as ModelRecoverableError {
            return try await finalizeErrorOutcome(
                recoverable,
                call: call,
                tool: tool,
                context: baseContext,
                startInstant: startInstant,
                clock: clock,
                preLoopWarning: preLoopWarning
            )
        } catch {
            let mapped = mapThrowableToRecoverable(error)
            return try await finalizeErrorOutcome(
                mapped,
                call: call,
                tool: tool,
                context: baseContext,
                startInstant: startInstant,
                clock: clock,
                preLoopWarning: preLoopWarning
            )
        }

        // 4. BeforeToolExecution Hook Pipeline (ShellDialectHook, plugin hooks).
        var beforeHookContext = BeforeToolHookContext(
            sessionID: sessionID,
            turnID: turnID,
            call: call,
            toolDefinition: tool.definition,
            runtimeDescriptor: runtime.descriptor,
            policySubject: policySubject,
            redactor: redactor
        )
        let beforeDecision = try await hookPipeline.runBeforeToolExecution(&beforeHookContext)
        switch beforeDecision {
        case .proceed:
            break
        case .block(let err):
            return try await finalizeErrorOutcome(
                err,
                call: call,
                tool: tool,
                context: baseContext,
                startInstant: startInstant,
                clock: clock,
                preLoopWarning: preLoopWarning
            )
        case .abortTurn(let fatal):
            await emitFatalErrorHook(sessionID: sessionID, turnID: turnID, code: fatal.code, message: fatal.message, toolName: call.toolName)
            throw fatal
        }

        // 5. PolicyEngine deterministic hard guardrail.
        let policyDecision = await policyEngine.evaluate(
            policySubject,
            sessionID: sessionID,
            workspaceBinding: workspaceBinding
        )
        switch policyDecision {
        case .allow:
            break

        case .deny(_, let reason, _):
            let err = ModelRecoverableError(
                code: "policy_denied",
                message: "Blocked by safety guardrail: \(reason)",
                recoveryHint: "Use a safer alternative within the session workspace."
            )
            return try await finalizeErrorOutcome(
                err,
                call: call,
                tool: tool,
                context: baseContext,
                startInstant: startInstant,
                clock: clock,
                preLoopWarning: preLoopWarning
            )
        }

        // 6. Acquire per-session concurrency trait lease, then cross-agent canonical file path lease.
        let lease = try await concurrencyCoordinator.acquire(
            sessionID: sessionID,
            trait: tool.definition.concurrencyTrait,
            canonicalPaths: canonicalPaths
        )
        let pathMode: SharedPathLockCoordinator.AccessMode = (tool.definition.concurrencyTrait == .readOnly) ? .read : .write
        let pathLease: SharedPathLockCoordinator.Lease
        do {
            pathLease = try await pathLockCoordinator.acquire(mode: pathMode, canonicalPaths: canonicalPaths)
        } catch {
            await concurrencyCoordinator.release(lease)
            throw error
        }

        let rawPayload: ToolOutputPayload
        do {
            rawPayload = try await tool.execute(argumentsJSON: call.argumentsJSON, context: baseContext)
            await pathLockCoordinator.release(pathLease)
            await concurrencyCoordinator.release(lease)
        } catch {
            await pathLockCoordinator.release(pathLease)
            await concurrencyCoordinator.release(lease)

            if error is CancellationError {
                throw CancellationError()
            }
            if let fatal = error as? FatalTurnError {
                await emitFatalErrorHook(sessionID: sessionID, turnID: turnID, code: fatal.code, message: fatal.message, toolName: call.toolName)
                throw fatal
            }
            if let transient = error as? TransientInfraError {
                await hookPipeline.runOnError(
                    ErrorHookContext(
                        sessionID: sessionID,
                        turnID: turnID,
                        domain: .transientInfra,
                        code: transient.code,
                        message: redactIfNeeded(transient.message),
                        toolName: call.toolName
                    )
                )
                throw transient
            }
            if let runtimeErr = error as? RuntimeError {
                switch runtimeErr {
                case .cancelled:
                    throw CancellationError()
                case .hostKeyMismatch, .authenticationFailed:
                    let code: String
                    switch runtimeErr {
                    case .hostKeyMismatch: code = "ssh_host_key_mismatch"
                    case .authenticationFailed: code = "ssh_authentication_failed"
                    default: code = "ssh_auth_error"
                    }
                    let fatal = FatalTurnError(code: code, message: runtimeErr.localizedDescription)
                    await emitFatalErrorHook(
                        sessionID: sessionID,
                        turnID: turnID,
                        code: fatal.code,
                        message: fatal.message,
                        toolName: call.toolName
                    )
                    throw fatal
                default:
                    break
                }
            }

            let recoverable = mapThrowableToRecoverable(error)
            return try await finalizeErrorOutcome(
                recoverable,
                call: call,
                tool: tool,
                context: baseContext,
                startInstant: startInstant,
                clock: clock,
                preLoopWarning: preLoopWarning
            )
        }

        // 7. Unified Post-Processing: Redact -> >16KB Offload -> AfterHooks -> Final Redact -> LoopDetector(post).
        return try await finalizePayloadOutcome(
            rawPayload,
            call: call,
            tool: tool,
            context: baseContext,
            startInstant: startInstant,
            clock: clock,
            preLoopWarning: preLoopWarning
        )
    }

    // MARK: - Unified Post-Processing (Redaction + >16KB Offload + AfterHooks + Post-LoopGuard)

    private func finalizeErrorOutcome(
        _ error: ModelRecoverableError,
        call: ToolCallRecord,
        tool: any AgentTool,
        context: ToolInvocationContext,
        startInstant: ContinuousClock.Instant,
        clock: ContinuousClock,
        preLoopWarning: String?
    ) async throws -> ToolExecutionOutcome {
        await hookPipeline.runOnError(
            ErrorHookContext(
                sessionID: context.sessionID,
                turnID: context.turnID,
                domain: .modelRecoverable,
                code: error.code,
                message: redactIfNeeded(error.message),
                toolName: call.toolName
            )
        )
        let payload = ToolOutputPayload(
            text: error.formatForModel(),
            isError: true,
            errorCode: error.code
        )
        return try await finalizePayloadOutcome(
            payload,
            call: call,
            tool: tool,
            context: context,
            startInstant: startInstant,
            clock: clock,
            preLoopWarning: preLoopWarning
        )
    }

    private func finalizePayloadOutcome(
        _ payload: ToolOutputPayload,
        call: ToolCallRecord,
        tool: any AgentTool,
        context: ToolInvocationContext,
        startInstant: ContinuousClock.Instant,
        clock: ContinuousClock,
        preLoopWarning: String?
    ) async throws -> ToolExecutionOutcome {
        // Step A: Optional redaction BEFORE offload or hook inspection.
        let redactedFullText = redactIfNeeded(payload.text)

        // Step B: Mandatory >16KB offload to `/var/harness/offloads/<sessionID>/<call_id>.log`.
        let finalInlineText: String
        let offloadedPath: String?
        var artifacts = payload.artifactPaths
        for att in payload.attachments where !artifacts.contains(att.path) {
            artifacts.append(att.path)
        }

        if redactedFullText.utf8.count > configuration.offloadThresholdBytes {
            let offloadFilename = Self.makeSafeOffloadFilename(callID: call.callID)
            let storagePaths = await context.runtime.sessionStoragePaths(for: context.sessionID)
            let guestOffloadPath = storagePaths.offloadPath(filename: offloadFilename)
            do {
                try await context.fileSystem.writeFile(
                    Data(redactedFullText.utf8),
                    at: guestOffloadPath,
                    createIntermediateDirectories: true
                )
                finalInlineText = Self.makeOffloadSummary(
                    fullRedactedText: redactedFullText,
                    offloadPath: guestOffloadPath,
                    headBytes: configuration.offloadSummaryHeadBytes,
                    tailBytes: configuration.offloadSummaryTailBytes
                )
                offloadedPath = guestOffloadPath
                if !artifacts.contains(guestOffloadPath) {
                    artifacts.append(guestOffloadPath)
                }
            } catch {
                // Tool execution itself succeeded; keep an explicit head/tail excerpt and report
                // the offload storage failure transparently rather than discarding the command output.
                let excerpt = Self.makeOffloadSummary(
                    fullRedactedText: redactedFullText,
                    offloadPath: "(offload unavailable: \(redactIfNeeded(error.localizedDescription)))",
                    headBytes: configuration.offloadSummaryHeadBytes,
                    tailBytes: configuration.offloadSummaryTailBytes
                )
                finalInlineText = excerpt
                offloadedPath = nil
            }
        } else {
            finalInlineText = redactedFullText
            offloadedPath = nil
        }

        // Attach pre-call loop warning if present.
        var outputWithNotices = finalInlineText
        if let preLoopWarning, !preLoopWarning.isEmpty {
            outputWithNotices = appendNotice(preLoopWarning, to: outputWithNotices)
        }

        let durationMs = elapsedMilliseconds(since: startInstant, clock: clock)
        let initialMetadata: [String: String]? = payload.metadata.isEmpty
            ? nil
            : payload.metadata.mapValues { redactIfNeeded($0) }
        let initialRecord = ToolResultRecord(
            callID: call.callID,
            toolName: call.toolName,
            output: outputWithNotices,
            isError: payload.isError,
            errorCode: payload.errorCode,
            offloadedPath: offloadedPath,
            durationMilliseconds: durationMs,
            metadata: initialMetadata,
            attachments: payload.attachments
        )

        // Step C: Run AfterToolExecution hooks.
        var afterContext = AfterToolHookContext(
            sessionID: context.sessionID,
            turnID: context.turnID,
            call: call,
            toolDefinition: tool.definition,
            runtimeDescriptor: context.runtime.descriptor,
            result: initialRecord,
            artifactPaths: artifacts
        )
        try await hookPipeline.runAfterToolExecution(&afterContext)

        // Step D: Optional re-redaction after plugin hooks.
        var postRedactedOutput = redactIfNeeded(afterContext.result.output)

        // Step E: Post-call ToolLoopDetector recording & escalation.
        let postVerdict = await loopDetector.recordAfterCall(
            sessionID: context.sessionID,
            toolName: call.toolName,
            argumentsJSON: call.argumentsJSON,
            output: postRedactedOutput,
            isError: afterContext.result.isError,
            errorCode: afterContext.result.errorCode,
            isUnknownTool: false
        )
        switch postVerdict {
        case .allow, .critical:
            break
        case .warning(let msg, _):
            if preLoopWarning == nil {
                postRedactedOutput = appendNotice(msg, to: postRedactedOutput)
            }
        case .circuitBreaker(let msg):
            await emitFatalErrorHook(
                sessionID: context.sessionID,
                turnID: context.turnID,
                code: "loop_circuit_breaker",
                message: msg,
                toolName: call.toolName
            )
            throw FatalTurnError(code: "loop_circuit_breaker", message: msg)
        }

        let finalMetadata = afterContext.result.metadata?.mapValues { redactIfNeeded($0) }
        let finalRecord = ToolResultRecord(
            callID: afterContext.result.callID,
            toolName: afterContext.result.toolName,
            output: postRedactedOutput,
            isError: afterContext.result.isError,
            errorCode: afterContext.result.errorCode,
            offloadedPath: afterContext.result.offloadedPath,
            durationMilliseconds: afterContext.result.durationMilliseconds,
            metadata: finalMetadata,
            attachments: afterContext.result.attachments
        )

        await context.emitProgress(.finished(callID: call.callID, toolName: call.toolName, isError: finalRecord.isError))

        return ToolExecutionOutcome(
            result: finalRecord,
            artifactPaths: afterContext.artifactPaths
        )
    }

    // MARK: - Helpers

    private func traitForCall(_ call: ToolCallRecord) async -> ToolConcurrencyTrait {
        guard let tool = await registry.tool(named: call.toolName) else {
            return .readOnly
        }
        return tool.definition.concurrencyTrait
    }

    private func makeInvocationContext(
        call: ToolCallRecord,
        runtimeContext: RuntimeSessionContext,
        workspaceBinding: SessionWorkspaceBinding,
        runtime: any ExecutionRuntime,
        fileSystem: any SessionFileSystem,
        turnID: UUID?,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void
    ) -> ToolInvocationContext {
        let workspaceRoot: String? = runtime.descriptor.locality.isRemote
            ? runtimeContext.workingDirectory
            : nil
        return ToolInvocationContext(
            sessionID: runtimeContext.sessionID,
            turnID: turnID,
            callID: call.callID,
            runtimeContext: runtimeContext,
            workspaceBinding: workspaceBinding,
            workspaceRoot: workspaceRoot,
            runtime: runtime,
            fileSystem: fileSystem,
            sessionStore: sessionStore,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            redactor: redactor,
            emitProgress: emitProgress
        )
    }

    private func resolveCanonicalTargetPaths(
        for tool: (any AgentTool)?,
        call: ToolCallRecord,
        context: ToolInvocationContext
    ) -> [String] {
        guard let tool,
              let rawPaths = try? tool.targetPaths(argumentsJSON: call.argumentsJSON, context: context) else {
            return []
        }
        return canonicalizePaths(rawPaths, fileSystem: context.fileSystem)
    }

    private func canonicalizePaths(_ rawPaths: [String], fileSystem: any SessionFileSystem) -> [String] {
        var resolved: [String] = []
        resolved.reserveCapacity(rawPaths.count)
        let namespace = fileSystem.runtimeID.rawValue
        for path in rawPaths {
            if let hostURL = try? fileSystem.resolveHostURL(for: path) {
                resolved.append("\(namespace)::\(hostURL.standardizedFileURL.path)")
            } else if let canonical = try? fileSystem.canonicalGuestPath(for: path) {
                resolved.append("\(namespace)::\(canonical)")
            } else {
                resolved.append("\(namespace)::\(path)")
            }
        }
        return Array(Set(resolved)).sorted()
    }

    private func mapThrowableToRecoverable(_ error: Error) -> ModelRecoverableError {
        if let recoverable = error as? ModelRecoverableError {
            return recoverable
        }
        if let guardErr = error as? FileEditGuardError {
            switch guardErr {
            case .readBeforeEditRequired:
                return ModelRecoverableError(
                    code: "read_before_edit_required",
                    message: guardErr.localizedDescription,
                    recoveryHint: "Call fs_read on the file first to obtain the latest version before editing or overwriting it."
                )
            case .staleFileConflict:
                return ModelRecoverableError(
                    code: "stale_file_conflict",
                    message: guardErr.localizedDescription,
                    recoveryHint: "Re-read the file with fs_read to inspect external changes, then reapply your edit."
                )
            case .unsupportedFileKind:
                return ModelRecoverableError(
                    code: "unsupported_file_kind",
                    message: guardErr.localizedDescription
                )
            }
        }
        if let rtErr = error as? RuntimeError {
            switch rtErr {
            case .fileNotFound:
                return ModelRecoverableError(
                    code: "file_not_found",
                    message: rtErr.localizedDescription,
                    recoveryHint: "Check the exact path with fs_list."
                )
            case .pathEscapeDenied:
                return ModelRecoverableError(
                    code: "path_access_denied",
                    message: rtErr.localizedDescription,
                    recoveryHint: "Use a valid POSIX path accessible to the active runtime; symlinks escaping host mount boundaries are denied."
                )
            case .isDirectory:
                return ModelRecoverableError(
                    code: "is_directory",
                    message: rtErr.localizedDescription,
                    recoveryHint: "Use fs_list to inspect directories instead of file read/write tools."
                )
            case .notDirectory:
                return ModelRecoverableError(
                    code: "not_directory",
                    message: rtErr.localizedDescription
                )
            case .timedOut:
                return ModelRecoverableError(
                    code: "execution_timed_out",
                    message: rtErr.localizedDescription,
                    recoveryHint: "Reduce command scope, increase timeoutSeconds, or use process_spawn for long-running jobs."
                )
            case .connectionLost:
                return ModelRecoverableError(
                    code: "runtime_connection_lost",
                    message: rtErr.localizedDescription,
                    recoveryHint: "The execution runtime was interrupted or restarted (for example due to memory pressure/OOM or a dropped connection). Previous in-memory processes and /tmp state were lost. Reduce memory usage if a command triggered OOM, verify state, and retry."
                )
            case .notReady:
                return ModelRecoverableError(
                    code: "runtime_not_ready",
                    message: rtErr.localizedDescription,
                    recoveryHint: "The execution runtime is restarting or not ready yet. Wait briefly or check runtime status, then retry the command."
                )
            case .unsupportedCapability:
                return ModelRecoverableError(
                    code: "unsupported_capability",
                    message: rtErr.localizedDescription
                )
            default:
                return ModelRecoverableError(
                    code: "runtime_error",
                    message: rtErr.localizedDescription
                )
            }
        }
        if let planErr = error as? PlanError {
            return ModelRecoverableError(
                code: "invalid_plan_update",
                message: planErr.localizedDescription,
                recoveryHint: "Verify goal, step IDs, and step statuses."
            )
        }
        if let procErr = error as? BackgroundProcessError {
            return ModelRecoverableError(
                code: "process_error",
                message: procErr.localizedDescription
            )
        }
        return ModelRecoverableError(
            code: "tool_execution_error",
            message: error.localizedDescription
        )
    }

    private func emitFatalErrorHook(
        sessionID: SessionID,
        turnID: UUID?,
        code: String,
        message: String,
        toolName: String
    ) async {
        await hookPipeline.runOnError(
            ErrorHookContext(
                sessionID: sessionID,
                turnID: turnID,
                domain: .fatalTurn,
                code: code,
                message: redactIfNeeded(message),
                toolName: toolName
            )
        )
    }

    private func redactIfNeeded(_ text: String) -> String {
        redactor?.redact(text) ?? text
    }

    private func appendNotice(_ notice: String, to output: String) -> String {
        if output.isEmpty {
            return "[Notice] \(notice)"
        }
        return "\(output)\n\n[Notice] \(notice)"
    }

    private func elapsedMilliseconds(
        since start: ContinuousClock.Instant,
        clock: ContinuousClock
    ) -> Int64 {
        let elapsed = start.duration(to: clock.now)
        let (seconds, attoseconds) = elapsed.components
        return max(0, seconds * 1_000 + attoseconds / 1_000_000_000_000_000)
    }

    // MARK: - Offload Naming & UTF-8 Safe Head/Tail Slicing

    internal static func makeSafeOffloadFilename(callID: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        var sanitized = ""
        sanitized.reserveCapacity(min(callID.count, 64))
        for scalar in callID.unicodeScalars {
            if allowed.contains(scalar) {
                sanitized.unicodeScalars.append(scalar)
            } else {
                sanitized.append("_")
            }
            if sanitized.count >= 64 { break }
        }
        if sanitized.isEmpty {
            sanitized = "call"
        }
        if sanitized == callID {
            return "\(sanitized).log"
        }
        // Append deterministic short hash so distinct unsanitized IDs never collide.
        let digest = SHA256.hash(data: Data(callID.utf8))
        let shortHash = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(sanitized)_\(shortHash).log"
    }

    internal static func makeOffloadSummary(
        fullRedactedText: String,
        offloadPath: String,
        headBytes: Int,
        tailBytes: Int
    ) -> String {
        let totalBytes = fullRedactedText.utf8.count
        let head = prefixUTF8Safe(fullRedactedText, maxBytes: headBytes)
        let tail = suffixUTF8Safe(fullRedactedText, maxBytes: tailBytes)
        let omittedBytes = max(0, totalBytes - head.utf8.count - tail.utf8.count)

        return """
        \(head)

        ... [OUTPUT OFFLOADED: total \(totalBytes) bytes (\(omittedBytes) middle bytes omitted). Full redacted output saved to \(offloadPath). Use fs_read with path="\(offloadPath)" and offsetLine/limitLines to inspect.] ...

        \(tail)
        """
    }

    private static func prefixUTF8Safe(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var endIndex = text.startIndex
        for idx in text.indices {
            let charBytes = text[idx].utf8.count
            if bytes + charBytes > maxBytes { break }
            bytes += charBytes
            endIndex = text.index(after: idx)
        }
        return String(text[..<endIndex])
    }

    private static func suffixUTF8Safe(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var startIndex = text.endIndex
        var cursor = text.endIndex
        while cursor > text.startIndex {
            let prev = text.index(before: cursor)
            let charBytes = text[prev].utf8.count
            if bytes + charBytes > maxBytes { break }
            bytes += charBytes
            startIndex = prev
            cursor = prev
        }
        return String(text[startIndex...])
    }
}
