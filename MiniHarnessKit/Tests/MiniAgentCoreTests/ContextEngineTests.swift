import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import os
import Testing

@Suite("ContextEngine KV-Cache Stability & High-Watermark Epoch Compaction")
struct ContextEngineTests {
    private func makeFixture(
        contextWindowTokens: Int = 128_000,
        highWatermarkRatio: Double = 0.78
    ) async throws -> (
        rootDir: URL,
        sessionID: SessionID,
        runtime: InMemoryMockRuntime,
        store: SessionStore,
        fileEditGuard: FileEditGuard,
        planStore: PlanStore,
        processRegistry: BackgroundProcessRegistry,
        hookPipeline: AgentHookPipeline,
        redactor: Redactor,
        registry: ToolRegistry,
        contextEngine: ContextEngine
    ) {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MiniHarnessContextTests-\(UUID().uuidString)", isDirectory: true)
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
        _ = try await store.createSession(id: sessionID, title: "Context Engine Test", activeRuntimeID: runtime.descriptor.id)

        let fileEditGuard = FileEditGuard(layout: layout)
        let planStore = PlanStore(sessionStore: store)
        let processRegistry = BackgroundProcessRegistry()
        let hookPipeline = AgentHookPipeline()
        let registry = ToolRegistry(hookPipeline: hookPipeline)
        try await registry.registerCoreTools()

        let config = ContextEngineConfiguration(
            contextWindowTokens: contextWindowTokens,
            compactionHighWatermarkRatio: highWatermarkRatio,
            reservedOutputTokens: 256,
            maxSummaryCharacters: 2_000,
            enablePromptCaching: true
        )
        let contextEngine = ContextEngine(
            sessionStore: store,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            redactor: redactor,
            configuration: config
        )

        return (rootDir, sessionID, runtime, store, fileEditGuard, planStore, processRegistry, hookPipeline, redactor, registry, contextEngine)
    }

    @Test("Static prefix SHA-256 remains byte-for-byte identical across 15 consecutive turns while volatile state mutates")
    func staticPrefixIdentityAcrossFifteenTurns() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let tools = await f.registry.allDefinitions()
        let mockLLM = MockLLMProvider(
            fallbackHandler: { callIndex, _ in
                [
                    .textDelta("Completed reply for turn \(callIndex)."),
                    .usage(TokenUsage(inputTokens: 400 + callIndex * 20, outputTokens: 25, cachedInputTokens: 350)),
                    .finishReason(.stop),
                ]
            }
        )

        let toolEngine = ToolExecutionEngine(
            registry: f.registry,
            policyEngine: PolicyEngine(),
            loopDetector: ToolLoopDetector(),
            hookPipeline: f.hookPipeline,
            sessionStore: f.store,
            fileEditGuard: f.fileEditGuard,
            planStore: f.planStore,
            processRegistry: f.processRegistry,
            redactor: f.redactor
        )
        let orchestrator = AgentOrchestrator(
            sessionID: f.sessionID,
            runtime: f.runtime,
            llmProvider: mockLLM,
            retryPolicy: .disabled,
            contextEngine: f.contextEngine,
            toolExecutionEngine: toolEngine,
            sessionStore: f.store,
            planStore: f.planStore,
            processRegistry: f.processRegistry,
            hookPipeline: f.hookPipeline,
            redactor: f.redactor
        )

        var fingerprints: [String] = []

        for turn in 1...15 {
            // Continuously mutate PlanStore between turns!
            if turn == 1 {
                _ = try await f.planStore.setPlan(
                    for: f.sessionID,
                    goal: "Complete 15-turn cache stability verification",
                    steps: [
                        PlanStep(id: "s1", title: "Run turns 1-5", status: .inProgress),
                        PlanStep(id: "s2", title: "Run turns 6-15", status: .pending),
                    ]
                )
            } else if turn == 6 {
                _ = try await f.planStore.updateStep(for: f.sessionID, stepID: "s1", status: .completed)
                _ = try await f.planStore.updateStep(for: f.sessionID, stepID: "s2", status: .inProgress, notes: "Turn 6 active")
            } else if turn == 12 {
                _ = try await f.planStore.updateStep(for: f.sessionID, stepID: "s2", status: .inProgress, notes: "Turn 12 active")
            }

            let summary = try await orchestrator.runPrompt("Execute step turn #\(turn)")
            fingerprints.append(contentsOf: summary.staticPrefixFingerprints)
        }

        let requests = mockLLM.recordedRequests
        #expect(requests.count == 15)
        #expect(fingerprints.count == 15)

        // Core KV-Cache Invariant: ALL 15 consecutive turns share the exact same static prefix SHA-256!
        let firstFingerprint = try #require(fingerprints.first)
        #expect(Set(fingerprints).count == 1)
        for req in requests {
            #expect(req.staticPrefixFingerprint == firstFingerprint)
            #expect(req.systemBlocks == requests[0].systemBlocks)
            #expect(req.tools == requests[0].tools)
            #expect(req.systemBlocks.first?.cacheControl == .ephemeral)
            #expect(req.toolCacheControl == .ephemeral)
        }

        // Verify volatile state (PlanStore rev) DID appear in the tail, NOT the static prefix!
        let staticText = requests[0].systemBlocks.map(\.text).joined()
        #expect(!staticText.contains("Active Task Plan"))

        let turn12Tail = requests[11].messages.last?.blocks.compactMap { block -> String? in
            if case .text(let s) = block { return s }
            return nil
        }.joined(separator: "\n") ?? ""
        #expect(turn12Tail.contains("Turn 12 active"))
        #expect(turn12Tail.contains("<runtime_context>"))
        #expect(tools.count >= 10)
    }

    @Test("Discrete high-watermark Epoch Compaction fires at 78% and preserves PlanStore and artifact URIs losslessly")
    func highWatermarkEpochCompactionPreservesPlanAndArtifacts() async throws {
        // Small context window (2,200 tokens -> 78% trigger = 1,716 tokens) so a few verbose turns cross it cleanly.
        let f = try await makeFixture(contextWindowTokens: 2_200, highWatermarkRatio: 0.78)
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        final class CompactionHookSpy: AgentHook, Sendable {
            let hookID = "test.compaction-spy"
            let invocations = OSAllocatedUnfairLock(initialState: [CompactionHookContext]())

            func beforeCompaction(_ context: CompactionHookContext) async throws {
                invocations.withLock { $0.append(context) }
            }
        }
        let hookSpy = CompactionHookSpy()
        await f.hookPipeline.register(hookSpy)

        // Establish an active structured plan and a tracked workspace file artifact.
        let expectedPlan = try await f.planStore.setPlan(
            for: f.sessionID,
            goal: "Ship rock-solid Epoch Compaction",
            steps: [
                PlanStep(id: "p1", title: "Create workspace module", status: .completed),
                PlanStep(id: "p2", title: "Verify lossless plan carryover", status: .inProgress, notes: "Critical invariant"),
            ]
        ).plan

        let runtimeContext = RuntimeSessionContext(sessionID: f.sessionID)
        _ = try await f.store.append(
            .userTurn(UserTurnEvent(text: "Review attached module", attachmentPaths: ["/workspaces/default/module.ts"])),
            to: f.sessionID
        )

        // Append several verbose turns below and then crossing the 78% watermark.
        let fillerParagraph = String(repeating: "Detailed engineering analysis and verification log line. ", count: 28)
        for i in 1...4 {
            _ = try await f.store.append(.userTurn(UserTurnEvent(text: "Turn \(i) request: \(fillerParagraph)")), to: f.sessionID)
            _ = try await f.store.append(
                .assistantTurn(
                    AssistantTurnEvent(
                        text: "Turn \(i) response: \(fillerParagraph)",
                        modelID: "mock-model",
                        finishReason: .stop
                    )
                ),
                to: f.sessionID
            )
        }
        // Append the active user question that should be preserved verbatim after compaction!
        let activePrompt = "ACTIVE_QUESTION: What is the next step on module.ts?"
        _ = try await f.store.append(.userTurn(UserTurnEvent(text: activePrompt)), to: f.sessionID)

        let tools = await f.registry.allDefinitions()
        let assembly = try await f.contextEngine.assembleRequest(
            sessionID: f.sessionID,
            turnID: UUID(),
            modelID: "mock-model",
            baseSystemPrompt: "System prompt.",
            runtimeDescriptor: f.runtime.descriptor,
            tools: tools,
            workingDirectory: runtimeContext.workingDirectory
        )

        // Compaction MUST have fired once discretely.
        let compaction = try #require(assembly.compactionPerformed)
        #expect(compaction.epochIndex == 1)
        #expect(assembly.epochIndex == 1)
        #expect(compaction.estimatedTokensAfter < compaction.estimatedTokensBefore)

        // beforeCompaction hook MUST have been invoked with active plan.
        let hookCalls = hookSpy.invocations.withLock { $0 }
        #expect(hookCalls.count == 1)
        #expect(hookCalls[0].activePlan == expectedPlan)

        // PlanStore MUST remain 100% lossless after compaction!
        let postCompactionPlan = try await f.planStore.currentPlan(for: f.sessionID)
        #expect(postCompactionPlan == expectedPlan)
        #expect(compaction.preservedPlan == expectedPlan)

        // Artifact paths MUST include the modified workspace file.
        #expect(compaction.artifactPaths.contains("/workspaces/default/module.ts"))

        // Epoch handoff carries ephemeral cache breakpoint and active question is preserved verbatim!
        #expect(assembly.request.messages.first?.cacheControl == .ephemeral)
        let assembledText = assembly.request.messages.flatMap(\.blocks).compactMap { block -> String? in
            if case .text(let s) = block { return s }
            return nil
        }.joined(separator: "\n")
        #expect(assembledText.contains(activePrompt))
        #expect(assembledText.contains("/workspaces/default/module.ts"))
        #expect(assembledText.contains("Ship rock-solid Epoch Compaction"))

        // Next assembly in Epoch 1 does NOT immediately re-compact and keeps the exact same static prefix!
        let nextAssembly = try await f.contextEngine.assembleRequest(
            sessionID: f.sessionID,
            turnID: UUID(),
            modelID: "mock-model",
            baseSystemPrompt: "System prompt.",
            runtimeDescriptor: f.runtime.descriptor,
            tools: tools,
            workingDirectory: runtimeContext.workingDirectory
        )
        #expect(nextAssembly.compactionPerformed == nil)
        #expect(nextAssembly.epochIndex == 1)
        #expect(nextAssembly.staticPrefix.sha256Fingerprint == assembly.staticPrefix.sha256Fingerprint)
    }

    @Test("ContextEngine sanitizes dangling interrupted tool calls so resumed sessions remain schema-valid")
    func interruptedToolCallSanitization() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        _ = try await f.store.append(.userTurn(UserTurnEvent(text: "Run build")), to: f.sessionID)
        _ = try await f.store.append(
            .assistantTurn(
                AssistantTurnEvent(
                    text: "Starting build",
                    toolCalls: [ToolCallRecord(callID: "call_interrupted", toolName: "shell_exec", argumentsJSON: #"{"command":"make"}"#)],
                    modelID: "mock-model",
                    finishReason: .toolCalls
                )
            ),
            to: f.sessionID
        )
        // Session cancelled before toolResultBatch was appended.
        _ = try await f.store.append(.turnCancelled(TurnCancelledEvent(reason: "User cancelled")), to: f.sessionID)
        _ = try await f.store.append(.userTurn(UserTurnEvent(text: "Try again")), to: f.sessionID)

        let assembly = try await f.contextEngine.assembleRequest(
            sessionID: f.sessionID,
            turnID: UUID(),
            modelID: "mock-model",
            baseSystemPrompt: "System",
            runtimeDescriptor: f.runtime.descriptor,
            tools: await f.registry.allDefinitions(),
            workingDirectory: RuntimeSessionContext.defaultWorkingDirectory
        )

        // Messages must be: user -> assistant(toolCall) -> tool(synthetic interrupted result) -> user("Try again" + tail)
        #expect(assembly.request.messages.count == 4)
        #expect(assembly.request.messages[2].role == .tool)
        if case .toolResult(let synthetic)? = assembly.request.messages[2].blocks.first {
            #expect(synthetic.callID == "call_interrupted")
            #expect(synthetic.isError)
            #expect(synthetic.errorCode == "turn_interrupted")
        } else {
            Issue.record("Expected synthetic interrupted tool_result")
        }
    }

    @Test("ContextEngine places rolling cache breakpoint on latest stable turn and replays attributed reasoningBlocks")
    func rollingCacheBreakpointAndReasoningSignatureReplay() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        _ = try await f.store.append(.userTurn(UserTurnEvent(text: "First turn")), to: f.sessionID)
        _ = try await f.store.append(
            .assistantTurn(
                AssistantTurnEvent(
                    text: "First answer",
                    reasoningBlocks: [
                        LLMReasoningBlock(
                            origin: .anthropicMessages,
                            kind: .thought,
                            text: "Thought carefully",
                            opaqueToken: "sig_crypto_123"
                        )
                    ],
                    modelID: "claude-sonnet-4-20250514",
                    finishReason: .stop
                )
            ),
            to: f.sessionID
        )
        _ = try await f.store.append(.userTurn(UserTurnEvent(text: "Second turn")), to: f.sessionID)

        let assembly = try await f.contextEngine.assembleRequest(
            sessionID: f.sessionID,
            turnID: UUID(),
            modelID: "claude-sonnet-4-20250514",
            baseSystemPrompt: "System",
            runtimeDescriptor: f.runtime.descriptor,
            tools: await f.registry.allDefinitions(),
            workingDirectory: RuntimeSessionContext.defaultWorkingDirectory
        )

        // Messages: user("First") -> assistant(ephemeral rolling breakpoint + signature) -> user("Second" + volatile tail)
        #expect(assembly.request.messages.count == 3)
        #expect(assembly.request.messages[0].cacheControl == nil)
        #expect(assembly.request.messages[1].cacheControl == .ephemeral)
        #expect(assembly.request.messages[2].cacheControl == nil)

        if case .reasoning(let block)? = assembly.request.messages[1].blocks.first {
            #expect(block.origin == .anthropicMessages)
            #expect(block.text == "Thought carefully")
            #expect(block.opaqueToken == "sig_crypto_123")
        } else {
            Issue.record("Expected replayed reasoning block with cryptographic signature")
        }
    }

    @Test("ContextEngine honors autoCompactionEnabled = false and supports manual compactNow()")
    func manualCompactionAndAutoCompactionToggle() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let manualEngine = ContextEngine(
            sessionStore: f.store,
            planStore: f.planStore,
            processRegistry: f.processRegistry,
            hookPipeline: f.hookPipeline,
            redactor: f.redactor,
            summarizer: DeterministicCompactionSummarizer(),
            configuration: ContextEngineConfiguration(
                contextWindowTokens: 1_200,
                autoCompactionEnabled: false,
                compactionHighWatermarkRatio: 0.40
            )
        )

        for idx in 1...4 {
            _ = try await f.store.append(
                .userTurn(UserTurnEvent(text: "Turn \(idx): " + String(repeating: "context payload ", count: 30))),
                to: f.sessionID
            )
            _ = try await f.store.append(
                .assistantTurn(
                    AssistantTurnEvent(
                        text: "Reply \(idx): " + String(repeating: "result detail ", count: 30),
                        modelID: "mock-model",
                        finishReason: .stop
                    )
                ),
                to: f.sessionID
            )
        }

        let tools = await f.registry.allDefinitions()
        let beforeAssembly = try await manualEngine.assembleRequest(
            sessionID: f.sessionID,
            turnID: UUID(),
            modelID: "mock-model",
            baseSystemPrompt: "System",
            runtimeDescriptor: f.runtime.descriptor,
            tools: tools,
            workingDirectory: RuntimeSessionContext.defaultWorkingDirectory,
            reasoning: .effort(.high)
        )
        #expect(beforeAssembly.compactionPerformed == nil)
        #expect(beforeAssembly.epochIndex == 0)
        #expect(beforeAssembly.request.reasoning == .effort(.high))

        let compacted = try await manualEngine.compactNow(
            sessionID: f.sessionID,
            turnID: nil,
            baseSystemPrompt: "System",
            runtimeDescriptor: f.runtime.descriptor,
            tools: tools,
            workingDirectory: RuntimeSessionContext.defaultWorkingDirectory,
            preserveLatestUserTurn: false
        )
        let event = try #require(compacted)
        #expect(event.epochIndex == 1)
        #expect(event.estimatedTokensAfter < event.estimatedTokensBefore)

        // Second immediate manual compactNow with no new events returns nil.
        let secondCompact = try await manualEngine.compactNow(
            sessionID: f.sessionID,
            turnID: nil,
            baseSystemPrompt: "System",
            runtimeDescriptor: f.runtime.descriptor,
            tools: tools,
            workingDirectory: RuntimeSessionContext.defaultWorkingDirectory,
            preserveLatestUserTurn: false
        )
        #expect(secondCompact == nil)
    }
}
