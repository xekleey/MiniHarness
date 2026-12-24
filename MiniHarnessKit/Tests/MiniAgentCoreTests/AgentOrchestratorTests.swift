import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import os
import Testing

@Suite("AgentOrchestrator E2E Lifecycle & Three-Tier Error Closure")
struct AgentOrchestratorTests {
    private struct TestHarness {
        let rootDir: URL
        let layout: WorkspaceStorageLayout
        let sessionID: SessionID
        let runtime: InMemoryMockRuntime
        let store: SessionStore
        let fileEditGuard: FileEditGuard
        let planStore: PlanStore
        let processRegistry: BackgroundProcessRegistry
        let hookPipeline: AgentHookPipeline
        let redactor: Redactor
        let registry: ToolRegistry
        let toolEngine: ToolExecutionEngine
        let contextEngine: ContextEngine
        let mockLLM: MockLLMProvider
        let orchestrator: AgentOrchestrator

        func cleanup() {
            try? FileManager.default.removeItem(at: rootDir)
        }
    }

    private func makeHarness(
        retryPolicy: LLMRetryPolicy = LLMRetryPolicy(maxAttempts: 3, baseDelayMilliseconds: 10, maxDelayMilliseconds: 50, jitterFraction: 0),
        maxStepsPerTurn: Int? = nil,
        loopConfig: ToolLoopDetectorConfiguration = .standard
    ) async throws -> TestHarness {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MiniHarnessOrchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let runtime = InMemoryMockRuntime(storageBaseDirectory: rootDir)
        let layout = runtime.storageLayout
        let redactor = try Redactor()
        let store = try SessionStore(
            databaseURL: rootDir.appendingPathComponent("sessions.sqlite"),
            redactor: redactor
        )
        let sessionID = SessionID()
        try await runtime.prepare()
        try await runtime.boot()
        _ = try await store.createSession(id: sessionID, title: "Orchestrator Test", activeRuntimeID: runtime.descriptor.id)

        let fileEditGuard = FileEditGuard(layout: layout)
        let planStore = PlanStore(sessionStore: store)
        let processRegistry = BackgroundProcessRegistry()
        let hookPipeline = AgentHookPipeline(hooks: [ShellDialectHook()])
        let registry = ToolRegistry(hookPipeline: hookPipeline)
        try await registry.registerCoreTools()

        let toolEngine = ToolExecutionEngine(
            registry: registry,
            policyEngine: PolicyEngine(),
            loopDetector: ToolLoopDetector(configuration: loopConfig),
            hookPipeline: hookPipeline,
            sessionStore: store,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            redactor: redactor
        )
        let contextEngine = ContextEngine(
            sessionStore: store,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            redactor: redactor
        )
        let mockLLM = MockLLMProvider()
        let orchestrator = AgentOrchestrator(
            sessionID: sessionID,
            runtime: runtime,
            llmProvider: mockLLM,
            retryPolicy: retryPolicy,
            contextEngine: contextEngine,
            toolExecutionEngine: toolEngine,
            sessionStore: store,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            redactor: redactor,
            configuration: AgentOrchestratorConfiguration(maxStepsPerTurn: maxStepsPerTurn),
            retrySleep: { _ in },
            retryRandomUnit: { 0.5 }
        )

        return TestHarness(
            rootDir: rootDir,
            layout: layout,
            sessionID: sessionID,
            runtime: runtime,
            store: store,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            redactor: redactor,
            registry: registry,
            toolEngine: toolEngine,
            contextEngine: contextEngine,
            mockLLM: mockLLM,
            orchestrator: orchestrator
        )
    }

    // MARK: - Full E2E: Write -> Stale Conflict Self-Repair

    @Test("E2E multi-turn file write and recoverable stale-conflict self-repair")
    func multiTurnSelfRepair() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        let runtimeContext = RuntimeSessionContext(sessionID: h.sessionID)
        let fs = h.runtime.fileSystem(for: runtimeContext)

        // --- Turn 1: Create app.txt (v1), notes.txt (notes-v1), and initialize PlanStore ---
        h.mockLLM.enqueueToolCalls([
            ToolCallRecord(
                callID: "t1_write_app",
                toolName: "fs_write",
                argumentsJSON: #"{"path":"/workspaces/default/app.txt","content":"version=1\nstatus=draft\n"}"#
            ),
            ToolCallRecord(
                callID: "t1_write_notes",
                toolName: "fs_write",
                argumentsJSON: #"{"path":"/workspaces/default/notes.txt","content":"notes-v1\n"}"#
            ),
            ToolCallRecord(
                callID: "t1_plan",
                toolName: "plan_update",
                argumentsJSON: #"{"action":"set","goal":"Upgrade app.txt","steps":[{"id":"s1","title":"Create v1","status":"completed"},{"id":"s2","title":"Update to v2","status":"inProgress"}]}"#
            ),
        ])
        h.mockLLM.enqueueText("Created app.txt v1, notes.txt v1, and recorded plan.")

        let turn1 = try await h.orchestrator.runPrompt("Create app.txt v1, notes.txt v1, and plan the upgrade.")
        #expect(turn1.stepsExecuted == 2)
        #expect(turn1.finalText == "Created app.txt v1, notes.txt v1, and recorded plan.")

        let v1Disk = String(decoding: try await fs.readFile(at: "/workspaces/default/app.txt"), as: UTF8.self)
        #expect(v1Disk == "version=1\nstatus=draft\n")

        // Simulate external terminal modification to app.txt so Turn 2 hits optimistic lock conflict!
        try await fs.writeFile(Data("version=1-external\nstatus=draft\n".utf8), at: "/workspaces/default/app.txt")

        // --- Turn 2: Model attempts fs_edit -> hits stale_file_conflict (ModelRecoverableError) -> re-reads -> edits both files cleanly to v2 ---
        h.mockLLM.enqueueToolCalls([
            ToolCallRecord(
                callID: "t2_edit_stale",
                toolName: "fs_edit",
                argumentsJSON: #"{"path":"/workspaces/default/app.txt","oldText":"version=1","newText":"version=2"}"#
            ),
        ])
        // On step 2 of Turn 2, verify LLM actually received stale_file_conflict and responds by re-reading!
        h.mockLLM.enqueue { _, request in
            let sawConflict = request.messages.flatMap(\.blocks).contains { block in
                if case .toolResult(let r) = block {
                    return r.callID == "t2_edit_stale" && r.isError && r.errorCode == "stale_file_conflict"
                }
                return false
            }
            #expect(sawConflict)
            return [
                .toolCallDelta(
                    LLMToolCallDelta(
                        index: 0,
                        callID: "t2_read",
                        toolName: "fs_read",
                        argumentsDelta: #"{"path":"/workspaces/default/app.txt"}"#
                    )
                ),
                .finishReason(.toolCalls),
            ]
        }
        h.mockLLM.enqueueToolCalls([
            ToolCallRecord(
                callID: "t2_edit_fixed",
                toolName: "fs_edit",
                argumentsJSON: #"{"path":"/workspaces/default/app.txt","oldText":"version=1-external","newText":"version=2"}"#
            ),
            ToolCallRecord(
                callID: "t2_edit_notes",
                toolName: "fs_edit",
                argumentsJSON: #"{"path":"/workspaces/default/notes.txt","oldText":"notes-v1","newText":"notes-v2"}"#
            ),
        ])
        h.mockLLM.enqueueText("Recovered from external edit conflict and upgraded app.txt and notes.txt to v2.")

        let turn2 = try await h.orchestrator.runPrompt("Upgrade app.txt and notes.txt to v2.")
        #expect(turn2.stepsExecuted == 4)
        #expect(h.orchestrator.currentSnapshot.phase == .idle)

        let v2Disk = String(decoding: try await fs.readFile(at: "/workspaces/default/app.txt"), as: UTF8.self)
        #expect(v2Disk == "version=2\nstatus=draft\n")
        let notesV2Disk = String(decoding: try await fs.readFile(at: "/workspaces/default/notes.txt"), as: UTF8.self)
        #expect(notesV2Disk == "notes-v2\n")
        #expect(h.orchestrator.currentSnapshot.activePlan?.goal == "Upgrade app.txt")
    }

    // MARK: - Three-Tier Error State Machine Convergence

    @Test("Tier 2 TransientInfraError retries then succeeds, and converges cleanly to .failed when retries exhaust")
    func transientRetryAndExhaustionConvergence() async throws {
        let h = try await makeHarness(
            retryPolicy: LLMRetryPolicy(maxAttempts: 3, baseDelayMilliseconds: 10, maxDelayMilliseconds: 50, jitterFraction: 0)
        )
        defer { h.cleanup() }

        // 2 transient failures -> 3rd attempt succeeds.
        h.mockLLM.enqueueError(TransientInfraError(code: "http_429", message: "rate limited"))
        h.mockLLM.enqueueError(TransientInfraError(code: "http_503", message: "upstream unavailable"))
        h.mockLLM.enqueueText("Succeeded after transient retries.")

        let summary = try await h.orchestrator.runPrompt("Check health")
        #expect(summary.finalText == "Succeeded after transient retries.")
        #expect(h.mockLLM.callCount == 3)
        #expect(h.orchestrator.currentSnapshot.phase == .idle)

        // Now exhaust all 3 attempts -> deterministic `.failed` + `.turnFailed(domain: .transientInfra)` persisted.
        h.mockLLM.enqueueError(TransientInfraError(code: "http_503", message: "still down 1"))
        h.mockLLM.enqueueError(TransientInfraError(code: "http_503", message: "still down 2"))
        h.mockLLM.enqueueError(TransientInfraError(code: "http_503", message: "still down 3"))

        do {
            _ = try await h.orchestrator.runPrompt("Retry until exhausted")
            Issue.record("Expected TransientInfraError after exhausting retries")
        } catch let err as TransientInfraError {
            #expect(err.code == "http_503")
        }

        if case .failed(_, let failure) = h.orchestrator.currentSnapshot.phase {
            #expect(failure.domain == .transientInfra)
            #expect(failure.code == "http_503")
            #expect(failure.category == .upstreamServer)
        } else {
            Issue.record("Expected orchestrator phase .failed, got \(h.orchestrator.currentSnapshot.phase)")
        }

        let latestFailure = try await h.store.latestActiveEvent(for: h.sessionID, matching: [.turnFailed])
        if case .turnFailed(let failedEvent)? = latestFailure?.payload {
            #expect(failedEvent.domain == .transientInfra)
            #expect(failedEvent.code == "http_503")
            #expect(failedEvent.category == .upstreamServer)
        } else {
            Issue.record("Expected persisted .turnFailed event")
        }
    }

    @Test("Tier 3 FatalTurnError invokes onError hook, preserves unrelated background processes, and persists structured .turnFailed")
    func fatalErrorPreservesBackgroundProcessesAndConvergesToFailed() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        final class ErrorHookSpy: AgentHook, Sendable {
            let hookID = "test.error-spy"
            let errors = OSAllocatedUnfairLock(initialState: [ErrorHookContext]())
            func onError(_ context: ErrorHookContext) async {
                errors.withLock { $0.append(context) }
            }
        }
        let errorSpy = ErrorHookSpy()
        await h.hookPipeline.register(errorSpy)

        // Spawn a long-lived background process in the session to verify LLM failures do NOT kill unrelated services.
        let runtimeContext = RuntimeSessionContext(sessionID: h.sessionID)
        _ = try await h.processRegistry.spawn(
            request: ExecRequest(executable: "/bin/sh", arguments: ["-c", "sleep 60"]),
            commandSummary: "sleep 60",
            in: runtimeContext,
            runtime: h.runtime,
            redactor: h.redactor
        )
        #expect(await h.processRegistry.listProcesses(for: h.sessionID, activeOnly: true).count == 1)

        h.mockLLM.enqueueError(FatalTurnError(category: .authentication, code: "invalid_credentials", message: "API key revoked", httpStatusCode: 401))

        do {
            _ = try await h.orchestrator.runPrompt("Trigger fatal failure")
            Issue.record("Expected FatalTurnError")
        } catch let fatal as FatalTurnError {
            #expect(fatal.code == "invalid_credentials")
            #expect(fatal.category == .authentication)
        }

        // Unrelated background service stays alive; onError hook invoked; `.turnFailed` persisted with structured category.
        #expect(await h.processRegistry.listProcesses(for: h.sessionID, activeOnly: true).count == 1)
        await h.processRegistry.terminateAll(for: h.sessionID)
        let hookErrors = errorSpy.errors.withLock { $0 }
        #expect(hookErrors.count == 1)
        #expect(hookErrors[0].domain == .fatalTurn)
        #expect(hookErrors[0].code == "invalid_credentials")

        if case .failed(_, let failure) = h.orchestrator.currentSnapshot.phase {
            #expect(failure.domain == .fatalTurn)
            #expect(failure.category == .authentication)
            #expect(failure.code == "invalid_credentials")
            #expect(failure.httpStatusCode == 401)
        } else {
            Issue.record("Expected .failed phase")
        }

        let failedEnvelope = try await h.store.latestActiveEvent(for: h.sessionID, matching: [.turnFailed])
        if case .turnFailed(let event)? = failedEnvelope?.payload {
            #expect(event.domain == .fatalTurn)
            #expect(event.category == .authentication)
            #expect(event.code == "invalid_credentials")
            #expect(event.httpStatusCode == 401)
        } else {
            Issue.record("Expected persisted .turnFailed event")
        }
    }

    @Test("Hard cancellation interrupts executing turn and converges cleanly to .cancelled")
    func cancelWhileExecutingToolConvergesCleanly() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        await h.runtime.setHandler { _, _, _, _, _ in
            try await Task.sleep(for: .seconds(10))
            return (0, nil)
        }

        h.mockLLM.enqueueToolCalls([
            ToolCallRecord(
                callID: "call_sleep",
                toolName: "shell_exec",
                argumentsJSON: #"{"command":"sleep 10"}"#
            ),
        ])

        let runTask = Task {
            try await h.orchestrator.runPrompt("Wait briefly")
        }

        let stateStream = h.orchestrator.subscribeState()
        var sawExecutingTools = false
        for await snapshot in stateStream {
            if case .executingTools = snapshot.phase {
                sawExecutingTools = true
                break
            }
        }
        #expect(sawExecutingTools)

        await h.orchestrator.cancelCurrentTurn(reason: "User pressed stop")

        do {
            _ = try await runTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }

        if case .cancelled(_, let reason) = h.orchestrator.currentSnapshot.phase {
            #expect(reason == "User pressed stop")
        } else {
            Issue.record("Expected .cancelled phase, got \(h.orchestrator.currentSnapshot.phase)")
        }

        let cancelEnvelope = try await h.store.latestActiveEvent(for: h.sessionID, matching: [.turnCancelled])
        #expect(cancelEnvelope != nil)
    }

    @Test("PromptQueue drains FIFO and step-boundary pause/resume suspends and resumes seamlessly")
    func promptQueueAndStepBoundaryPauseResume() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        // Pause before enqueueing two prompts; verify neither executes until `resume()`.
        await h.orchestrator.pauseAtStepBoundary(reason: "Background entering")
        if case .paused(_, let reason) = h.orchestrator.currentSnapshot.phase {
            #expect(reason == "Background entering")
        } else {
            Issue.record("Expected .paused phase")
        }

        h.mockLLM.enqueueText("Reply 1")
        h.mockLLM.enqueueText("Reply 2")

        let firstTask = Task { try await h.orchestrator.runPrompt("Prompt 1") }
        let secondTask = Task { try await h.orchestrator.runPrompt("Prompt 2") }

        // Give tasks a brief tick to enqueue while paused.
        while h.orchestrator.currentSnapshot.queuedPromptCount < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(h.mockLLM.callCount == 0)

        await h.orchestrator.resume()

        let r1 = try await firstTask.value
        let r2 = try await secondTask.value
        #expect(r1.finalText == "Reply 1")
        #expect(r2.finalText == "Reply 2")
        #expect(h.orchestrator.currentSnapshot.phase == .idle)
        #expect(h.orchestrator.currentSnapshot.queuedPromptCount == 0)
    }

    @Test("SessionCacheMetrics tracks prefix stability and token cache hit rate across steps")
    func sessionCacheMetricsTracksPrefixAndTokens() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        h.mockLLM.enqueueToolCalls(
            [ToolCallRecord(callID: "c1", toolName: "fs_list", argumentsJSON: #"{"path":"/var/harness/workspace"}"#)],
            usage: TokenUsage(inputTokens: 1000, outputTokens: 80, cachedInputTokens: 600)
        )
        h.mockLLM.enqueueText(
            "Done listing workspace.",
            usage: TokenUsage(inputTokens: 1500, outputTokens: 50, cachedInputTokens: 1200)
        )

        let summary = try await h.orchestrator.runPrompt("Inspect workspace")
        #expect(summary.stepsExecuted == 2)

        let metrics = h.orchestrator.currentSnapshot.cacheMetrics
        #expect(metrics.totalSteps == 2)
        #expect(metrics.prefixStableSteps == 2)
        #expect(metrics.prefixInvalidations == 0)
        #expect(metrics.prefixStabilityRatio == 1.0)
        #expect(metrics.totalInputTokens == 2500)
        #expect(metrics.totalCachedInputTokens == 1800)
        #expect(metrics.totalOutputTokens == 130)
        #expect(abs(metrics.tokenCacheHitRate - 0.72) < 0.0001)
    }

    @Test("Streaming state clears after .assistantTurn persistence and stays nil during tool execution")
    func streamingClearsBeforeToolExecution() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        await h.runtime.setHandler { _, _, _, _, _ in
            try await Task.sleep(for: .milliseconds(30))
            return (0, nil)
        }

        h.mockLLM.enqueueToolCalls([
            ToolCallRecord(
                callID: "call_shell_exec",
                toolName: "shell_exec",
                argumentsJSON: #"{"command":"echo ok"}"#
            )
        ])
        h.mockLLM.enqueueText("Handled safely.")

        let stateStream = h.orchestrator.subscribeState()
        let observerTask = Task { () -> [OrchestratorSnapshot] in
            var seen: [OrchestratorSnapshot] = []
            for await snapshot in stateStream {
                seen.append(snapshot)
                if case .idle = snapshot.phase, (snapshot.projection?.latestSequence ?? 0) >= 5 {
                    break
                }
            }
            return seen
        }

        let summary = try await h.orchestrator.runPrompt("Run echo")
        #expect(summary.stepsExecuted == 2)
        #expect(summary.finalText == "Handled safely.")

        let snapshots = await observerTask.value

        let sawStreamingToolCall = snapshots.contains { snap in
            if case .running(_, 1) = snap.phase {
                return snap.streaming?.activeToolCalls.contains(where: { $0.toolName == "shell_exec" }) == true
            }
            return false
        }
        #expect(sawStreamingToolCall)

        let executingToolSnapshots = snapshots.filter {
            if case .executingTools(_, 1) = $0.phase { return true }
            return false
        }
        #expect(!executingToolSnapshots.isEmpty)
        for snap in executingToolSnapshots {
            #expect(snap.phase.isExecuting)
            #expect(snap.streaming == nil)
        }

        #expect(h.orchestrator.currentSnapshot.streaming == nil)
    }

    @Test("Default orchestrator runs beyond 32 steps without max_steps_exceeded while explicit cap still enforces budget")
    func defaultUnlimitedStepsAndExplicitCap() async throws {
        // 1. Default (`maxStepsPerTurn == nil`) handles 40 tool steps cleanly.
        let hUnlimited = try await makeHarness()
        defer { hUnlimited.cleanup() }
        #expect(AgentOrchestratorConfiguration().maxStepsPerTurn == nil)
        #expect(PureChatEngineConfiguration().maxToolSteps == nil)

        await hUnlimited.runtime.setHandler { _, _, _, _, _ in (0, nil) }
        for i in 1...40 {
            hUnlimited.mockLLM.enqueueToolCalls([
                ToolCallRecord(
                    callID: "call_step_\(i)",
                    toolName: "shell_exec",
                    argumentsJSON: #"{"command":"echo step_\#(i)"}"#
                )
            ])
        }
        hUnlimited.mockLLM.enqueueText("All 40 steps done.")

        let summary = try await hUnlimited.orchestrator.runPrompt("Run 40 steps")
        #expect(summary.stepsExecuted == 41)
        #expect(summary.finalText == "All 40 steps done.")

        // 2. Explicit cap (e.g. Subagent) still enforces `max_steps_exceeded`.
        let hCapped = try await makeHarness(maxStepsPerTurn: 2)
        defer { hCapped.cleanup() }
        await hCapped.runtime.setHandler { _, _, _, _, _ in (0, nil) }
        for i in 1...3 {
            hCapped.mockLLM.enqueueToolCalls([
                ToolCallRecord(
                    callID: "call_cap_\(i)",
                    toolName: "shell_exec",
                    argumentsJSON: #"{"command":"echo cap_\#(i)"}"#
                )
            ])
        }

        do {
            _ = try await hCapped.orchestrator.runPrompt("Should hit cap")
            Issue.record("Expected max_steps_exceeded")
        } catch let fatal as FatalTurnError {
            #expect(fatal.code == "max_steps_exceeded")
        }
    }

    // MARK: - Message Queuing & Mid-Turn Steering

    @Test("Promoting a queued follow-up during multi-wave tool execution yields remaining waves, injects steering mid-turn, and preserves KV-Cache prefix")
    func midTurnSteeringDuringToolExecution() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        let startedFirstTool = OSAllocatedUnfairLock(initialState: false)
        let releaseFirstTool = OSAllocatedUnfairLock(initialState: false)
        let executedCommands = OSAllocatedUnfairLock(initialState: [String]())

        await h.runtime.setHandler { req, _, _, _, _ in
            let cmd = req.arguments.last ?? ""
            executedCommands.withLock { $0.append(cmd) }
            if cmd.contains("wave_1") {
                startedFirstTool.withLock { $0 = true }
                while !releaseFirstTool.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            return (0, nil)
        }

        // Step 1 emits TWO exclusive shell_exec calls -> 2 distinct execution waves.
        h.mockLLM.enqueueToolCalls([
            ToolCallRecord(callID: "c_wave_1", toolName: "shell_exec", argumentsJSON: #"{"command":"echo wave_1"}"#),
            ToolCallRecord(callID: "c_wave_2", toolName: "shell_exec", argumentsJSON: #"{"command":"echo wave_2"}"#),
        ])
        // Step 2 must see tool results (wave 1 ran, wave 2 skipped due to steer) AND the injected steering message.
        h.mockLLM.enqueue { _, request in
            let allTexts = request.messages.flatMap(\.blocks).compactMap { block -> String? in
                if case .text(let t) = block { return t }
                return nil
            }
            let sawSteer = allTexts.contains { $0.contains("Actually stop and summarize") }
            #expect(sawSteer)
            let sawSkippedWave2 = request.messages.flatMap(\.blocks).contains { block in
                if case .toolResult(let r) = block {
                    return r.callID == "c_wave_2" && r.errorCode == "steered_by_user"
                }
                return false
            }
            #expect(sawSkippedWave2)
            return [
                .textDelta("Steered summary done."),
                .usage(TokenUsage(inputTokens: 200, outputTokens: 20, cachedInputTokens: 150)),
                .finishReason(.stop),
            ]
        }
        // Turn 2 (the remaining un-promoted follow-up prompt) runs after Turn 1 completes.
        h.mockLLM.enqueueText("Follow-up completed.")

        let turn1Task = Task { try await h.orchestrator.runPrompt("Run two waves") }

        while !startedFirstTool.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Queue two follow-up prompts while wave 1 is running.
        let followUpID = try await h.orchestrator.enqueuePrompt("Later follow-up")
        let steerCandidateID = try await h.orchestrator.enqueuePrompt("Actually stop and summarize")

        #expect(h.orchestrator.currentSnapshot.queuedPrompts.map(\.id) == [followUpID, steerCandidateID])
        #expect(h.orchestrator.currentSnapshot.queuedPrompts.map(\.mode) == [.followUp, .followUp])

        // Promote the 2nd queued prompt to `.steer` -> moves ahead of followUp in snapshot.
        let promoted = await h.orchestrator.promoteQueuedPromptToSteer(id: steerCandidateID)
        #expect(promoted)
        #expect(h.orchestrator.currentSnapshot.queuedPrompts.map(\.id) == [steerCandidateID, followUpID])
        #expect(h.orchestrator.currentSnapshot.queuedPrompts.map(\.mode) == [.steer, .followUp])

        // Release wave 1; wave 2 must be skipped and steer injected before step 2.
        releaseFirstTool.withLock { $0 = true }

        let turn1Summary = try await turn1Task.value
        #expect(turn1Summary.finalText == "Steered summary done.")

        // Wait for remaining follow-up turn to finish draining.
        while h.orchestrator.currentSnapshot.hasActiveExecutionOrDrain {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(executedCommands.withLock { $0.count } == 1)
        #expect(h.orchestrator.currentSnapshot.phase == .idle)
        #expect(h.orchestrator.currentSnapshot.queuedPrompts.isEmpty)
        #expect(h.orchestrator.currentSnapshot.cacheMetrics.prefixInvalidations == 0)
    }

    @Test("Steering during LLM text streaming interrupts the stream, preserves partial text, and immediately processes steering prompt")
    func midStreamSteeringPreservesPartialText() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        let streamedPartial = OSAllocatedUnfairLock(initialState: false)
        h.mockLLM.enqueueStreaming { _, _, yield in
            yield(.textDelta("Starting long explanation..."))
            streamedPartial.withLock { $0 = true }
            try await Task.sleep(for: .seconds(10))
            yield(.finishReason(.stop))
        }
        h.mockLLM.enqueue { _, request in
            let texts = request.messages.flatMap(\.blocks).compactMap { block -> String? in
                if case .text(let t) = block { return t }
                return nil
            }
            #expect(texts.contains { $0.contains("Starting long explanation...") })
            #expect(texts.contains { $0.contains("Keep it to one sentence") })
            return [
                .textDelta("Short answer."),
                .usage(TokenUsage(inputTokens: 100, outputTokens: 10, cachedInputTokens: 60)),
                .finishReason(.stop),
            ]
        }

        let turnTask = Task { try await h.orchestrator.runPrompt("Explain everything in detail") }

        while !streamedPartial.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Give orchestrator actor one tick to apply the streaming delta.
        while h.orchestrator.currentSnapshot.streaming?.accumulatedText.isEmpty ?? true {
            try await Task.sleep(for: .milliseconds(5))
        }

        _ = try await h.orchestrator.enqueuePrompt("Keep it to one sentence", mode: .steer)

        let summary = try await turnTask.value
        #expect(summary.finalText == "Short answer.")
        #expect(h.orchestrator.currentSnapshot.phase == .idle)

        let events = try await h.store.activePathEvents(for: h.sessionID)
        let cancelledPartials = events.compactMap { env -> AssistantTurnEvent? in
            if case .assistantTurn(let a) = env.payload, a.finishReason == .cancelled { return a }
            return nil
        }
        #expect(cancelledPartials.count == 1)
        #expect(cancelledPartials[0].text == "Starting long explanation...")
    }

    @Test("Turn failure and user stop hold remaining queued prompts instead of draining blindly or dropping them")
    func failureAndUserStopHoldQueueUntilResumedOrCleared() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        let startedTool = OSAllocatedUnfairLock(initialState: false)
        await h.runtime.setHandler { _, _, _, _, _ in
            startedTool.withLock { $0 = true }
            try await Task.sleep(for: .seconds(10))
            return (0, nil)
        }

        // 1. User stop preserves queued items in held state (`isQueueHeld == true`).
        h.mockLLM.enqueueToolCalls([
            ToolCallRecord(callID: "c_hang", toolName: "shell_exec", argumentsJSON: #"{"command":"sleep 10"}"#),
        ])
        let runTask = Task { try await h.orchestrator.runPrompt("First task") }
        while !startedTool.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        let q1 = try await h.orchestrator.enqueuePrompt("Queued A")
        let q2 = try await h.orchestrator.enqueuePrompt("Queued B")
        #expect(h.orchestrator.currentSnapshot.queuedPrompts.map(\.id) == [q1, q2])

        await h.orchestrator.cancelCurrentTurn(reason: "User pressed stop", clearQueue: false)
        _ = try? await runTask.value

        #expect(h.orchestrator.currentSnapshot.isQueueHeld == true)
        #expect(h.orchestrator.currentSnapshot.hasActiveExecutionOrDrain == false)
        #expect(h.orchestrator.currentSnapshot.queuedPrompts.map(\.id) == [q1, q2])

        // Removing a single queued item leaves the other intact.
        let removed = await h.orchestrator.removeQueuedPrompt(id: q1)
        #expect(removed?.text == "Queued A")
        #expect(h.orchestrator.currentSnapshot.queuedPrompts.map(\.id) == [q2])

        // 2. Resuming drains q2; if q2 fails, remaining newly queued q3 is ALSO held (never drained on top of failure).
        let q3 = try await h.orchestrator.enqueuePrompt("Queued C")
        #expect(h.orchestrator.currentSnapshot.isQueueHeld == true)
        #expect(h.orchestrator.currentSnapshot.queuedPrompts.map(\.id) == [q2, q3])

        h.mockLLM.enqueueError(FatalTurnError(code: "bad_request", message: "Simulated failure"))
        await h.orchestrator.resumeQueuedPrompts()

        while h.orchestrator.currentSnapshot.phase.isExecuting || !h.orchestrator.currentSnapshot.isQueueHeld {
            try await Task.sleep(for: .milliseconds(5))
        }
        if case .failed(_, let failure) = h.orchestrator.currentSnapshot.phase {
            #expect(failure.code == "bad_request")
        } else {
            Issue.record("Expected .failed phase, got \(h.orchestrator.currentSnapshot.phase)")
        }
        #expect(h.orchestrator.currentSnapshot.isQueueHeld == true)
        #expect(h.orchestrator.currentSnapshot.queuedPrompts.map(\.id) == [q3])

        // Clearing drops remaining items and clears `isQueueHeld`.
        let dropped = await h.orchestrator.clearQueuedPrompts()
        #expect(dropped.map(\.id) == [q3])
        #expect(h.orchestrator.currentSnapshot.queuedPrompts.isEmpty)
        #expect(h.orchestrator.currentSnapshot.isQueueHeld == false)
    }

    // MARK: - Error Handling, Stop Preservation & Recovery Refactor Tests

    @Test("User Stop during streaming preserves partial assistant text with finishReason .cancelled and keeps background processes alive")
    func userStopPreservesPartialOutputAndKeepsBackgroundProcessesAlive() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        // Start an unrelated background process first.
        await h.runtime.setHandler { request, _, _, yield, _ in
            let cmd = request.arguments.joined(separator: " ")
            if cmd.contains("bg_server") {
                try await Task.sleep(for: .seconds(15))
                return (0, nil)
            }
            yield(.output(stream: .stdout, data: Data("ok".utf8)))
            return (0, nil)
        }
        let runtimeContext = RuntimeSessionContext(sessionID: h.sessionID, workingDirectory: "/workspaces")
        _ = try await h.processRegistry.spawn(
            request: ExecRequest(executable: "/bin/sh", arguments: ["-c", "bg_server"], workingDirectory: "/workspaces"),
            commandSummary: "bg_server",
            in: runtimeContext,
            runtime: h.runtime,
            redactor: h.redactor
        )
        #expect(await h.processRegistry.listProcesses(for: h.sessionID, activeOnly: true).count == 1)

        let streamed = OSAllocatedUnfairLock(initialState: false)
        h.mockLLM.enqueueStreaming { _, _, yield in
            yield(.reasoningDelta(index: 0, origin: .openAIChatCompletions, text: "Thinking carefully..."))
            yield(.textDelta("Partial visible draft before stop."))
            streamed.withLock { $0 = true }
            try await Task.sleep(for: .seconds(10))
        }

        let observedPhases = OSAllocatedUnfairLock(initialState: [OrchestratorPhase]())
        let watcher = Task {
            for await snapshot in h.orchestrator.subscribeState() {
                observedPhases.withLock { $0.append(snapshot.phase) }
            }
        }
        defer { watcher.cancel() }

        let runTask = Task { try await h.orchestrator.runPrompt("Write an essay") }
        while !streamed.withLock({ $0 }) || (h.orchestrator.currentSnapshot.streaming?.accumulatedText.isEmpty ?? true) {
            try await Task.sleep(for: .milliseconds(5))
        }

        await h.orchestrator.cancelCurrentTurn(reason: "User pressed stop")
        _ = try? await runTask.value

        let events = try await h.store.activePathEvents(for: h.sessionID)
        let partialAssistant = events.compactMap { event -> AssistantTurnEvent? in
            if case .assistantTurn(let msg) = event.payload { return msg }
            return nil
        }.last
        #expect(partialAssistant?.text == "Partial visible draft before stop.")
        #expect(partialAssistant?.reasoning == "Thinking carefully...")
        #expect(partialAssistant?.finishReason == .cancelled)

        let sawTurnCancelled = events.contains {
            if case .turnCancelled = $0.payload { return true }
            return false
        }
        #expect(sawTurnCancelled)

        // Unrelated background process must remain alive.
        #expect(await h.processRegistry.listProcesses(for: h.sessionID, activeOnly: true).count == 1)
        await h.processRegistry.terminateAll(for: h.sessionID)
    }

    @Test("User Stop during tool batch persists 1-to-1 paired toolResultBatch preserving completed tools and marking cancelled tools")
    func userStopDuringToolBatchPersistsOneToOnePairedToolResults() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        let startedSlow = OSAllocatedUnfairLock(initialState: false)
        await h.runtime.setHandler { request, _, _, yield, _ in
            let cmd = request.arguments.joined(separator: " ")
            if cmd.contains("hang_tool") {
                startedSlow.withLock { $0 = true }
                try await Task.sleep(for: .seconds(15))
                return (0, nil)
            }
            yield(.output(stream: .stdout, data: Data("fast_output".utf8)))
            return (0, nil)
        }

        h.mockLLM.enqueueToolCalls([
            ToolCallRecord(callID: "c_fast", toolName: "shell_exec", argumentsJSON: #"{"command":"echo fast"}"#),
            ToolCallRecord(callID: "c_hang", toolName: "shell_exec", argumentsJSON: #"{"command":"hang_tool"}"#),
        ])

        let runTask = Task { try await h.orchestrator.runPrompt("Run two tools") }
        while !startedSlow.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        await h.orchestrator.cancelCurrentTurn(reason: "Stopped during tool")
        _ = try? await runTask.value

        let events = try await h.store.activePathEvents(for: h.sessionID)
        let batch = try #require(events.compactMap { event -> ToolResultBatchEvent? in
            if case .toolResultBatch(let b) = event.payload { return b }
            return nil
        }.last)
        #expect(batch.results.count == 2)
        #expect(batch.results[0].callID == "c_fast")
        #expect(batch.results[0].isError == false)
        #expect(batch.results[0].output.contains("fast_output"))
        #expect(batch.results[1].callID == "c_hang")
        #expect(batch.results[1].isError == false)
        #expect(batch.results[1].errorCode == "tool_cancelled")

        // Next turn succeeds with valid 1-to-1 paired tool history sent to LLM.
        h.mockLLM.enqueueText("Recovered cleanly.")
        let followSummary = try await h.orchestrator.runPrompt("Continue with next step")
        #expect(followSummary.finalText == "Recovered cleanly.")
        let nextReq = try #require(h.mockLLM.recordedRequests.last)
        let toolResultCounts = nextReq.messages.map { msg -> Int in
            msg.blocks.filter {
                if case .toolResult = $0 { return true }
                return false
            }.count
        }.filter { $0 > 0 }
        #expect(toolResultCounts.last == 2)
    }

    @Test("Mid-stream disconnect at >= 256 chars preserves partial text with .streamInterrupted without auto-wiping")
    func midStreamDisconnectPreservesPartialOutputAndCategory() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        let longPartial = String(repeating: "X", count: 320)
        h.mockLLM.enqueueStreaming { _, _, yield in
            yield(.textDelta(longPartial))
            throw TransientInfraError(category: .connectionLost, code: "conn_lost", message: "Socket closed mid-response")
        }

        do {
            _ = try await h.orchestrator.runPrompt("Generate long explanation")
            Issue.record("Expected mid-stream disconnect error")
        } catch {
            // Expected failure
        }

        #expect(h.mockLLM.callCount == 1) // Never wiped and retried from zero!
        let events = try await h.store.activePathEvents(for: h.sessionID)
        let partialMsg = events.compactMap { e -> AssistantTurnEvent? in
            if case .assistantTurn(let m) = e.payload { return m }
            return nil
        }.last
        #expect(partialMsg?.text == longPartial)
        #expect(partialMsg?.finishReason == .error)

        let failed = try #require(events.compactMap { e -> TurnFailedEvent? in
            if case .turnFailed(let f) = e.payload { return f }
            return nil
        }.last)
        #expect(failed.category == .streamInterrupted)
    }

    @Test("finishReason == .error does not duplicate refusal text into turnFailed")
    func finishReasonErrorDoesNotDuplicateRefusal() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        h.mockLLM.enqueue { _, _ in
            [
                .textDelta("I cannot assist with that request."),
                .finishReason(.error),
            ]
        }

        do {
            _ = try await h.orchestrator.runPrompt("Refused request")
            Issue.record("Expected contentFiltered failure")
        } catch {
            // Expected
        }

        let events = try await h.store.activePathEvents(for: h.sessionID)
        let assistantMessages = events.compactMap { e -> AssistantTurnEvent? in
            if case .assistantTurn(let m) = e.payload { return m }
            return nil
        }
        let failedEvents = events.compactMap { e -> TurnFailedEvent? in
            if case .turnFailed(let f) = e.payload { return f }
            return nil
        }
        #expect(assistantMessages.count == 1)
        #expect(assistantMessages[0].text == "I cannot assist with that request.")
        #expect(failedEvents.count == 1)
        #expect(failedEvents[0].category == .contentFiltered)
        #expect(failedEvents[0].message.contains("I cannot assist with that request.") == false)
    }

    @Test("retryTurn preserves attachments without duplicating userTurn, continueTurn continues without fake user bubble, and retrying phase broadcasts")
    func retryTurnContinueTurnAndRetryingPhaseBroadcast() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        // 1. Broadcast `.retrying(RetryStatus)` phase on transient error followed by success.
        let sawRetryingPhase = OSAllocatedUnfairLock(initialState: false)
        let observer = Task {
            for await snap in h.orchestrator.subscribeState() {
                if case .retrying(_, _, let status) = snap.phase, status.category == .rateLimited {
                    sawRetryingPhase.withLock { $0 = true }
                }
            }
        }
        defer { observer.cancel() }

        h.mockLLM.enqueueError(TransientInfraError(category: .rateLimited, code: "http_429", message: "Slow down", httpStatusCode: 429))
        h.mockLLM.enqueueText("Recovered after backoff")
        let s1 = try await h.orchestrator.runPrompt("Retry test")
        #expect(s1.finalText == "Recovered after backoff")
        #expect(sawRetryingPhase.withLock { $0 } == true)

        // 2. Zero-progress failure with attachment -> retryTurn prunes failure leaf in place (zero error branches, zero duplicate .userTurn).
        let attachment = AttachmentDescriptor(
            path: "notes.txt",
            filename: "notes.txt",
            mimeType: "text/plain",
            kind: .text,
            byteCount: 12,
            sha256: "abc123"
        )
        h.mockLLM.enqueueError(FatalTurnError(category: .invalidRequest, code: "http_400", message: "Bad param", httpStatusCode: 400))
        _ = try? await h.orchestrator.runPrompt("Analyze attachment", attachments: [attachment])

        let eventsBeforeRetry = try await h.store.activePathEvents(for: h.sessionID)
        let anchorUser = try #require(eventsBeforeRetry.last {
            if case .userTurn(let u) = $0.payload { return u.text == "Analyze attachment" }
            return false
        })
        let failedStatusEvent = try #require(eventsBeforeRetry.last {
            if case .turnFailed = $0.payload { return true }
            return false
        })

        h.mockLLM.enqueueText("Attachment analyzed cleanly.")
        let retrySummary = try await h.orchestrator.retryTurn(fromStatusEventID: failedStatusEvent.id)
        #expect(retrySummary.finalText == "Attachment analyzed cleanly.")

        let treeAfterRetry = try await h.store.loadTree(for: h.sessionID)
        #expect(treeAfterRetry.node(id: failedStatusEvent.id) == nil)
        #expect(treeAfterRetry.siblings(ofParent: anchorUser.id).count == 1) // Zero <2/2> error branch!

        let eventsAfterRetry = treeAfterRetry.activePath
        let matchingUsers = eventsAfterRetry.filter {
            if case .userTurn(let u) = $0.payload { return u.text == "Analyze attachment" }
            return false
        }
        #expect(matchingUsers.count == 1)
        if case .userTurn(let u) = matchingUsers[0].payload {
            #expect(u.attachments.count == 1)
            #expect(u.attachments[0].filename == "notes.txt")
        }

        // 3. Interrupted partial assistant output -> continueTurn from status leaf prunes status leaf and continues linearly without fake .userTurn or error branch.
        let longPartial = String(repeating: "B", count: 300)
        h.mockLLM.enqueueStreaming { _, _, yield in
            yield(.textDelta(longPartial))
            throw TransientInfraError(category: .connectionLost, code: "conn_lost", message: "Disconnected")
        }
        _ = try? await h.orchestrator.runPrompt("Start long story")

        let eventsAfterDrop = try await h.store.activePathEvents(for: h.sessionID)
        let partialAssistantEvent = try #require(eventsAfterDrop.last {
            if case .assistantTurn(let m) = $0.payload { return m.text == longPartial }
            return false
        })
        let dropStatusEvent = try #require(eventsAfterDrop.last {
            if case .turnFailed = $0.payload { return true }
            return false
        })
        let userCountBeforeContinue = eventsAfterDrop.filter {
            if case .userTurn = $0.payload { return true }
            return false
        }.count

        h.mockLLM.enqueueText("...and the story finished cleanly.")
        let contSummary = try await h.orchestrator.continueTurn(fromEventID: dropStatusEvent.id)
        #expect(contSummary.finalText == "...and the story finished cleanly.")

        let treeAfterContinue = try await h.store.loadTree(for: h.sessionID)
        #expect(treeAfterContinue.node(id: dropStatusEvent.id) == nil)
        #expect(treeAfterContinue.siblings(ofParent: partialAssistantEvent.id).count == 1)
        let eventsAfterContinue = treeAfterContinue.activePath
        let userCountAfterContinue = eventsAfterContinue.filter {
            if case .userTurn = $0.payload { return true }
            return false
        }.count
        #expect(userCountAfterContinue == userCountBeforeContinue) // Zero fake user bubbles!
    }

    @Test("Multi-step tool turn failure retries from last toolResultBatch preserving fileEditGuard, and compactAndRetry keeps CompactionEpoch on active path")
    func multiStepToolRetryAndCompactAndRetryPreserveState() async throws {
        let h = try await makeHarness()
        defer { h.cleanup() }

        // Prepare a file in the workspace so Step 1 can read_file (recording a FileEditGuard snapshot)
        // and Step 2 (after retryTurn!) can edit_file directly without re-running read_file.
        let wsContext = RuntimeSessionContext(sessionID: h.sessionID, workingDirectory: "/workspaces")
        let fs = h.runtime.fileSystem(for: wsContext)
        try await fs.writeFile(Data("hello world\n".utf8), at: "/workspaces/app.txt")

        // 0. On Turn 1 with zero prior turns, compactAndRetry must refuse cleanly WITHOUT pruning the failure leaf.
        h.mockLLM.enqueueError(FatalTurnError(category: .contextOverflow, code: "context_length_exceeded", message: "Too big", httpStatusCode: 400))
        _ = try? await h.orchestrator.runPrompt("First huge turn")
        let firstFail = try #require((try await h.store.activePathEvents(for: h.sessionID)).last {
            if case .turnFailed = $0.payload { return true }
            return false
        })
        await #expect(throws: OrchestratorError.self) {
            _ = try await h.orchestrator.compactAndRetry(fromStatusEventID: firstFail.id)
        }
        // Failure node must remain untouched in DB because read-only pre-check rejected before pruning!
        #expect((try await h.store.loadTree(for: h.sessionID)).node(id: firstFail.id) != nil)

        // Recover Turn 1 cleanly so Turn 2+ has earlier history.
        h.mockLLM.enqueueText("Turn 1 complete.")
        _ = try await h.orchestrator.retryTurn(fromStatusEventID: firstFail.id)

        // Turn 2: Step 1 calls fs_read successfully; Step 2 fails with fatal error after partial text.
        h.mockLLM.enqueueToolCalls([
            ToolCallRecord(callID: "call-read-1", toolName: "fs_read", argumentsJSON: #"{"path":"/workspaces/app.txt"}"#)
        ])
        let abortedPartial = String(repeating: "X", count: 300)
        h.mockLLM.enqueueStreaming { _, _, yield in
            yield(.textDelta(abortedPartial))
            throw FatalTurnError(category: .upstreamServer, code: "http_500", message: "Upstream crash", httpStatusCode: 500)
        }
        _ = try? await h.orchestrator.runPrompt("Update app.txt")

        let eventsBeforeRetry = try await h.store.activePathEvents(for: h.sessionID)
        let toolResultEvent = try #require(eventsBeforeRetry.last {
            if case .toolResultBatch = $0.payload { return true }
            return false
        })
        let failEvent = try #require(eventsBeforeRetry.last {
            if case .turnFailed = $0.payload { return true }
            return false
        })

        // Retry prunes failEvent + abortedPartial, stops at toolResultEvent, preserves fileEditGuard,
        // and immediately executes fs_edit in Step 2 without re-running fs_read!
        h.mockLLM.enqueueToolCalls([
            ToolCallRecord(
                callID: "call-edit-2",
                toolName: "fs_edit",
                argumentsJSON: #"{"path":"/workspaces/app.txt","oldText":"hello world","newText":"hello retried"}"#
            )
        ])
        h.mockLLM.enqueueText("Step 2 recovered cleanly.")
        let retrySummary = try await h.orchestrator.retryTurn(fromStatusEventID: failEvent.id)
        #expect(retrySummary.finalText == "Step 2 recovered cleanly.")

        let updatedData = try await fs.readFile(at: "/workspaces/app.txt")
        #expect(String(data: updatedData, encoding: .utf8) == "hello retried\n")

        let treeAfterRetry = try await h.store.loadTree(for: h.sessionID)
        #expect(treeAfterRetry.node(id: failEvent.id) == nil)
        #expect(treeAfterRetry.siblings(ofParent: toolResultEvent.id).count == 1) // Zero error branch!
        let readCallsCount = treeAfterRetry.activePath.reduce(0) { acc, env in
            if case .assistantTurn(let a) = env.payload {
                return acc + a.toolCalls.filter { $0.toolName == "fs_read" }.count
            }
            return acc
        }
        #expect(readCallsCount == 1) // fs_read from Step 1 was NOT re-executed!

        // Turn 3: Context overflow -> compactAndRetry appends .compactionEpoch on the active retry path.
        // Note: runPrompt itself performs 1 emergency compaction then retries once; fail both LLM attempts so Turn 3 ends failed.
        h.mockLLM.enqueueError(FatalTurnError(category: .contextOverflow, code: "context_length_exceeded", message: "Too long", httpStatusCode: 400))
        h.mockLLM.enqueueError(FatalTurnError(category: .contextOverflow, code: "context_length_exceeded", message: "Still too long", httpStatusCode: 400))
        _ = try? await h.orchestrator.runPrompt("Final big prompt")

        // Add one more completed turn then fail Turn 4 cleanly (with a fresh uncompacted epoch) to exercise explicit compactAndRetry.
        let overflowEvents3 = try await h.store.activePathEvents(for: h.sessionID)
        let overflowFail3 = try #require(overflowEvents3.last {
            if case .turnFailed = $0.payload { return true }
            return false
        })
        h.mockLLM.enqueueText("Turn 3 finished.")
        _ = try await h.orchestrator.retryTurn(fromStatusEventID: overflowFail3.id)

        h.mockLLM.enqueueError(FatalTurnError(category: .invalidRequest, code: "http_400", message: "Needs manual compact", httpStatusCode: 400))
        _ = try? await h.orchestrator.runPrompt("Turn 4 needing compact")
        let fail4 = try #require((try await h.store.activePathEvents(for: h.sessionID)).last {
            if case .turnFailed = $0.payload { return true }
            return false
        })

        h.mockLLM.enqueueText("Answered after compactAndRetry.")
        let compactRetrySummary = try await h.orchestrator.compactAndRetry(fromStatusEventID: fail4.id)
        #expect(compactRetrySummary.finalText == "Answered after compactAndRetry.")
        #expect(compactRetrySummary.compactionEvents.count == 1)

        let postCompactTree = try await h.store.loadTree(for: h.sessionID)
        #expect(postCompactTree.node(id: fail4.id) == nil)
        let activeCompactions = postCompactTree.activePath.filter { $0.payload.eventType == .compactionEpoch }
        #expect(activeCompactions.count >= 2) // Explicit compactAndRetry epoch stayed on active path, NOT abandoned!
        // Verify the LLM request after compactAndRetry contained the compacted handoff AND preserved Turn 4 prompt.
        let finalReqTexts = (h.mockLLM.recordedRequests.last?.messages ?? []).flatMap { msg in
            msg.blocks.compactMap { if case .text(let s) = $0 { return s } else { return nil } }
        }.joined(separator: "\n")
        #expect(finalReqTexts.contains("Session Epoch"))
        #expect(finalReqTexts.contains("Turn 4 needing compact"))
    }
}
