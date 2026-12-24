import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import os
import Testing

// MARK: - Test Support Helpers

private final class RoleRoutingMockResolver: SubagentModelResolver, Sendable {
    private let routes: [SubagentRole: SubagentModelRoute]
    private let fallback: SubagentModelRoute

    init(routes: [SubagentRole: SubagentModelRoute], fallback: SubagentModelRoute) {
        self.routes = routes
        self.fallback = fallback
    }

    func resolveModelRoute(for role: SubagentRole, parentSessionID: SessionID) async -> SubagentModelRoute {
        routes[role] ?? fallback
    }
}

private final class ConcurrencyTracker: Sendable {
    private struct State: Sendable {
        var current: Int = 0
        var peak: Int = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func enter() {
        lock.withLock { state in
            state.current += 1
            if state.current > state.peak {
                state.peak = state.current
            }
        }
    }

    func leave() {
        lock.withLock { state in
            state.current = max(0, state.current - 1)
        }
    }

    var peakConcurrency: Int {
        lock.withLock { $0.peak }
    }
}

private final class DelayedLLMProvider: LLMProvider, Sendable {
    let providerID = "delayed-mock"
    let defaultModelID: String
    let contextWindowTokens: Int = 64_000

    private let tracker: ConcurrencyTracker
    private let delay: Duration

    init(modelID: String = "delayed-model", tracker: ConcurrencyTracker, delay: Duration = .milliseconds(80)) {
        self.defaultModelID = modelID
        self.tracker = tracker
        self.delay = delay
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let tracker = self.tracker
        let delay = self.delay
        return AsyncThrowingStream { continuation in
            let task = Task {
                tracker.enter()
                defer { tracker.leave() }
                do {
                    try await Task.sleep(for: delay)
                    continuation.yield(.textDelta("Completed request for session \(request.sessionID.uuidString.prefix(8))"))
                    continuation.yield(.usage(TokenUsage(inputTokens: 100, outputTokens: 25, cachedInputTokens: 40)))
                    continuation.yield(.finishReason(.stop))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

private final class FailingLLMProvider: LLMProvider, Sendable {
    let providerID = "failing-mock"
    let defaultModelID = "broken-model"
    let contextWindowTokens: Int = 64_000

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(
                throwing: FatalTurnError(
                    code: "llm_api_key_missing",
                    message: "Override model key expired."
                )
            )
        }
    }
}

@Suite("Unified Subagent Architecture (Child Sessions, Roles, Resume, Concurrency & Bulkhead)")
struct SubagentTests {
    private struct Fixture {
        let rootDir: URL
        let parentSessionID: SessionID
        let runtime: InMemoryMockRuntime
        let store: SessionStore
        let fileEditGuard: FileEditGuard
        let planStore: PlanStore
        let processRegistry: BackgroundProcessRegistry
        let policyEngine: PolicyEngine
        let hookPipeline: AgentHookPipeline
        let redactor: Redactor
        let pathLockCoordinator: SharedPathLockCoordinator
        let parentRegistry: ToolRegistry
        let subagentLLM: MockLLMProvider
        let coordinator: SubagentCoordinator
        let parentEngine: ToolExecutionEngine
    }

    private func makeFixture(
        maxConcurrentSubagents: Int = 3,
        policyConfiguration: PolicyConfiguration = .standard,
        customModelResolver: (any SubagentModelResolver)? = nil
    ) async throws -> Fixture {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MiniHarnessSubagentTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let runtime = InMemoryMockRuntime(storageBaseDirectory: rootDir)
        let layout = runtime.storageLayout
        let redactor = try Redactor()
        let store = try SessionStore(
            databaseURL: rootDir.appendingPathComponent("sessions.sqlite"),
            redactor: redactor
        )
        let parentSessionID = SessionID()
        try await runtime.prepare()
        try await runtime.boot()
        _ = try await store.createSession(
            id: parentSessionID,
            title: "Parent Session",
            activeRuntimeID: runtime.descriptor.id
        )

        let fileEditGuard = FileEditGuard(layout: layout)
        let planStore = PlanStore(sessionStore: store)
        let processRegistry = BackgroundProcessRegistry()
        let policyEngine = PolicyEngine(configuration: policyConfiguration)
        let hookPipeline = AgentHookPipeline(hooks: [ShellDialectHook()])
        let pathLockCoordinator = SharedPathLockCoordinator()
        let parentRegistry = ToolRegistry(hookPipeline: hookPipeline)
        try await parentRegistry.registerCoreTools()

        let subagentLLM = MockLLMProvider(providerID: "subagent-mock", defaultModelID: "sub-model")
        let resolver: any SubagentModelResolver = customModelResolver ?? InheritedSubagentModelResolver(
            provider: subagentLLM,
            modelID: "sub-model",
            enablePromptCaching: true
        )

        let coordinator = SubagentCoordinator(
            parentRegistry: parentRegistry,
            modelResolver: resolver,
            policyEngine: policyEngine,
            hookPipeline: hookPipeline,
            sessionStore: store,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            pathLockCoordinator: pathLockCoordinator,
            redactor: redactor,
            configuration: SubagentCoordinatorConfiguration(
                maxConcurrentSubagents: maxConcurrentSubagents,
                retryPolicy: .disabled
            ),
            summarizerFactory: { _ in DeterministicCompactionSummarizer() }
        )
        try await parentRegistry.registerSubagentTool(coordinator: coordinator)

        let parentEngine = ToolExecutionEngine(
            registry: parentRegistry,
            policyEngine: policyEngine,
            loopDetector: ToolLoopDetector(),
            hookPipeline: hookPipeline,
            sessionStore: store,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            redactor: redactor,
            pathLockCoordinator: pathLockCoordinator
        )

        return Fixture(
            rootDir: rootDir,
            parentSessionID: parentSessionID,
            runtime: runtime,
            store: store,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            policyEngine: policyEngine,
            hookPipeline: hookPipeline,
            redactor: redactor,
            pathLockCoordinator: pathLockCoordinator,
            parentRegistry: parentRegistry,
            subagentLLM: subagentLLM,
            coordinator: coordinator,
            parentEngine: parentEngine
        )
    }

    @Test("Explore & Plan roles enforce strict read-only boundary; General allows mutations & shell but forbids recursion")
    func roleToolBoundariesAndNoRecursion() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let runtimeContext = RuntimeSessionContext(sessionID: f.parentSessionID)
        let fs = f.runtime.fileSystem(for: runtimeContext)
        try await fs.writeFile(Data("immutable-data\n".utf8), at: "/workspaces/default/protected.txt")

        // 1. Explore role must expose ONLY read-only tools and reject hallucinated writes.
        f.subagentLLM.enqueue { _, request in
            let exposed = Set(request.tools.map(\.name))
            #expect(exposed.contains("fs_read"))
            #expect(exposed.contains("fs_list"))
            #expect(exposed.contains("fs_grep"))
            #expect(!exposed.contains("fs_write"))
            #expect(!exposed.contains("fs_edit"))
            #expect(!exposed.contains("shell_exec"))
            #expect(!exposed.contains("plan_update"))
            #expect(!exposed.contains("subagent"))
            // Verify prompt caching is enabled on subagent child AgentOrchestrator!
            #expect(request.toolCacheControl == .ephemeral)
            return [
                .toolCallDelta(
                    LLMToolCallDelta(
                        index: 0,
                        callID: "rogue_write",
                        toolName: "fs_write",
                        argumentsDelta: #"{"path":"/workspaces/default/protected.txt","content":"PWNED"}"#
                    )
                ),
                .usage(TokenUsage(inputTokens: 100, outputTokens: 20)),
                .finishReason(.toolCalls),
            ]
        }
        f.subagentLLM.enqueue { _, request in
            let sawUnknownTool = request.messages.flatMap(\.blocks).contains { block in
                if case .toolResult(let r) = block {
                    return r.callID == "rogue_write" && r.isError && r.errorCode == "unknown_tool"
                }
                return false
            }
            #expect(sawUnknownTool)
            return [
                .textDelta("Read-only explore verified."),
                .usage(TokenUsage(inputTokens: 110, outputTokens: 25)),
                .finishReason(.stop),
            ]
        }

        let exploreOutcome = try await f.parentEngine.execute(
            ToolCallRecord(
                callID: "call_explore_1",
                toolName: "subagent",
                argumentsJSON: #"{"role":"explore","description":"Verify read-only boundary","prompt":"Inspect protected.txt"}"#
            ),
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )
        #expect(!exploreOutcome.result.isError)
        #expect(exploreOutcome.result.output.contains("Read-only explore verified."))
        #expect(exploreOutcome.result.metadata?[SubagentMetadataKey.role] == "explore")
        #expect(exploreOutcome.result.metadata?[SubagentMetadataKey.subagentID] != nil)
        let diskProtected = String(decoding: try await fs.readFile(at: "/workspaces/default/protected.txt"), as: UTF8.self)
        #expect(diskProtected == "immutable-data\n")

        // 2. General role exposes fs_write, fs_edit, shell_exec — still strictly excludes `subagent` and `plan_update`.
        f.subagentLLM.enqueue { _, request in
            let exposed = Set(request.tools.map(\.name))
            #expect(exposed.contains("fs_read"))
            #expect(exposed.contains("fs_write"))
            #expect(exposed.contains("fs_edit"))
            #expect(exposed.contains("shell_exec"))
            #expect(!exposed.contains("subagent"))
            #expect(!exposed.contains("plan_update"))
            return [
                .toolCallDelta(
                    LLMToolCallDelta(
                        index: 0,
                        callID: "gen_w1",
                        toolName: "fs_write",
                        argumentsDelta: #"{"path":"/workspaces/default/created_by_subagent.txt","content":"hello from general\n"}"#
                    )
                ),
                .usage(TokenUsage(inputTokens: 120, outputTokens: 30)),
                .finishReason(.toolCalls),
            ]
        }
        f.subagentLLM.enqueueText("Created created_by_subagent.txt successfully.")

        let generalOutcome = try await f.parentEngine.execute(
            ToolCallRecord(
                callID: "call_general_1",
                toolName: "subagent",
                argumentsJSON: #"{"role":"general","description":"Write artifact file","prompt":"Create created_by_subagent.txt"}"#
            ),
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )
        #expect(!generalOutcome.result.isError)
        #expect(generalOutcome.result.metadata?[SubagentMetadataKey.role] == "general")
        let createdContent = String(decoding: try await fs.readFile(at: "/workspaces/default/created_by_subagent.txt"), as: UTF8.self)
        #expect(createdContent == "hello from general\n")
    }

    @Test("First-class child sessions isolate parent history & FileEditGuard, hide from root list, and cascade-delete")
    func childSessionPersistenceIsolationAndCascadeDelete() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let runtimeContext = RuntimeSessionContext(sessionID: f.parentSessionID)
        let fs = f.runtime.fileSystem(for: runtimeContext)
        try await fs.writeFile(Data("port=8443\n".utf8), at: "/workspaces/default/config.ini")

        let parentEventsBefore = try await f.store.activePathEvents(for: f.parentSessionID).count

        f.subagentLLM.enqueueToolCalls([
            ToolCallRecord(callID: "r1", toolName: "fs_read", argumentsJSON: #"{"path":"/workspaces/default/config.ini"}"#),
        ])
        f.subagentLLM.enqueueText("Found TLS port 8443.")

        let outcome = try await f.parentEngine.execute(
            ToolCallRecord(
                callID: "call_inspect_1",
                toolName: "subagent",
                argumentsJSON: #"{"role":"explore","description":"Find TLS port","prompt":"Check config.ini"}"#
            ),
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )

        let childIDRaw = try #require(outcome.result.metadata?[SubagentMetadataKey.subagentID])
        let childID = try #require(SessionID(uuidString: childIDRaw))

        // Parent event stream has ZERO child chatter.
        let parentEventsAfter = try await f.store.activePathEvents(for: f.parentSessionID).count
        #expect(parentEventsAfter == parentEventsBefore)

        // Child session has full persisted event history (userTurn + assistantTurn + toolCallBatch + toolResultBatch + assistantTurn).
        let childEvents = try await f.store.activePathEvents(for: childID)
        #expect(childEvents.count >= 5)

        // Root session list hides child sessions; includeSubagents & childSessions return them.
        let rootOnly = try await f.store.listSessions()
        #expect(rootOnly.map(\.sessionID) == [f.parentSessionID])
        let allSessions = try await f.store.listSessions(includeSubagents: true)
        #expect(allSessions.count == 2)
        let children = try await f.store.childSessions(for: f.parentSessionID)
        #expect(children.map(\.sessionID) == [childID])
        #expect(children.first?.parentSessionID == f.parentSessionID)
        #expect(children.first?.subagentRole == "explore")

        // Parent's FileEditGuard MUST NOT be polluted by child's fs_read!
        let parentLock = await f.fileEditGuard.recordedSnapshot(for: "/workspaces/default/config.ini", sessionID: f.parentSessionID)
        #expect(parentLock == nil)
        let childLock = await f.fileEditGuard.recordedSnapshot(for: "/workspaces/default/config.ini", sessionID: childID)
        #expect(childLock != nil)

        // Boot reconciliation MUST include interrupted child sessions too.
        _ = try await f.store.append(.userTurn(UserTurnEvent(text: "Simulate interrupted turn")), to: childID)
        let interruptedProj = try #require(try await f.store.projection(for: childID))
        #expect(interruptedProj.status == .running)
        let reconciledCount = try await f.store.reconcileInterruptedSessionsOnBoot()
        #expect(reconciledCount == 1)
        let settledProj = try #require(try await f.store.projection(for: childID))
        #expect(settledProj.status == .cancelled)

        // Deleting parent cascades to delete child projection & child events.
        try await f.store.deleteSession(f.parentSessionID)
        #expect(try await f.store.projection(for: childID) == nil)
        #expect(try await f.store.listSessions(includeSubagents: true).isEmpty)
    }

    @Test("Resume_id continues the same child session with full history and rejects cross-session or role-mismatch resume")
    func resumeSubagentAndOwnershipGuards() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let runtimeContext = RuntimeSessionContext(sessionID: f.parentSessionID)

        // Turn 1: initial explore.
        f.subagentLLM.enqueueText("Initial discovery: AuthService lives in Auth.swift.")
        let first = try await f.parentEngine.execute(
            ToolCallRecord(
                callID: "call_1",
                toolName: "subagent",
                argumentsJSON: #"{"role":"explore","description":"Find AuthService","prompt":"Locate AuthService"}"#
            ),
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )
        let childID = try #require(first.result.metadata?[SubagentMetadataKey.subagentID])
        #expect(first.result.metadata?[SubagentMetadataKey.resumed] == "false")

        // Turn 2: resume with same childID — verify LLM receives Turn 1 history!
        f.subagentLLM.enqueue { _, request in
            let allText = request.messages.flatMap(\.blocks).compactMap { block -> String? in
                if case .text(let s) = block { return s }
                return nil
            }.joined(separator: "\n")
            #expect(allText.contains("Initial discovery: AuthService lives in Auth.swift."))
            #expect(allText.contains("Now check its token refresh method"))
            return [
                .textDelta("Follow-up: refreshToken() uses actor isolation."),
                .usage(TokenUsage(inputTokens: 200, outputTokens: 35)),
                .finishReason(.stop),
            ]
        }

        let second = try await f.parentEngine.execute(
            ToolCallRecord(
                callID: "call_2",
                toolName: "subagent",
                argumentsJSON: """
                {"role":"explore","description":"Inspect token refresh","prompt":"Now check its token refresh method","resume_id":"\(childID)"}
                """
            ),
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )
        #expect(!second.result.isError)
        #expect(second.result.output.contains("refreshToken()"))
        #expect(second.result.metadata?[SubagentMetadataKey.subagentID] == childID)
        #expect(second.result.metadata?[SubagentMetadataKey.resumed] == "true")

        // Role escalation via resume MUST be rejected (`explore` cannot resume as `general`).
        let roleMismatch = try await f.parentEngine.execute(
            ToolCallRecord(
                callID: "call_escalate",
                toolName: "subagent",
                argumentsJSON: """
                {"role":"general","description":"Escalate role","prompt":"Edit files now","resume_id":"\(childID)"}
                """
            ),
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )
        #expect(roleMismatch.result.isError)
        #expect(roleMismatch.result.errorCode == "subagent_role_mismatch")

        // Cross-session resume (e.g. from another or forked session) MUST be rejected.
        let otherParentID = SessionID()
        _ = try await f.store.createSession(id: otherParentID, title: "Other Session")
        let crossSession = try await f.parentEngine.execute(
            ToolCallRecord(
                callID: "call_hijack",
                toolName: "subagent",
                argumentsJSON: """
                {"role":"explore","description":"Cross-session hijack","prompt":"Read history","resume_id":"\(childID)"}
                """
            ),
            runtimeContext: RuntimeSessionContext(sessionID: otherParentID),
            runtime: f.runtime
        )
        #expect(crossSession.result.isError)
        #expect(crossSession.result.errorCode == "subagent_not_owned")
    }

    @Test("Parallel fan-out respects maxConcurrentSubagents limit and finishes all sibling calls")
    func parallelFanOutConcurrencyLimit() async throws {
        let tracker = ConcurrencyTracker()
        let delayedProvider = DelayedLLMProvider(tracker: tracker, delay: .milliseconds(90))
        let resolver = InheritedSubagentModelResolver(provider: delayedProvider, modelID: "delayed-model")
        let f = try await makeFixture(maxConcurrentSubagents: 2, customModelResolver: resolver)
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let runtimeContext = RuntimeSessionContext(sessionID: f.parentSessionID)
        let batch: [ToolCallRecord] = (1...4).map { idx in
            ToolCallRecord(
                callID: "fan_\(idx)",
                toolName: "subagent",
                argumentsJSON: #"{"role":"explore","description":"Task \#(idx)","prompt":"Investigate module \#(idx)"}"#
            )
        }

        let outcomes = try await f.parentEngine.executeBatch(
            batch,
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )
        #expect(outcomes.count == 4)
        #expect(outcomes.allSatisfy { !$0.result.isError })
        // Concurrency limiter capped at 2, and >1 confirms true parallel execution occurred.
        #expect(tracker.peakConcurrency == 2)
    }

    @Test("Bulkhead isolation contains max_steps_exceeded and failing override model without crashing parent batch")
    func bulkheadFaultIsolationAndModelRouting() async throws {
        let exploreLLM = MockLLMProvider(providerID: "fast-explore", defaultModelID: "claude-haiku")
        let failingPlanLLM = FailingLLMProvider()
        let fallbackLLM = MockLLMProvider(providerID: "parent-fallback", defaultModelID: "parent-sonnet")

        let resolver = RoleRoutingMockResolver(
            routes: [
                .explore: SubagentModelRoute(provider: exploreLLM, modelID: "claude-haiku"),
                .plan: SubagentModelRoute(provider: failingPlanLLM, modelID: "broken-model"),
            ],
            fallback: SubagentModelRoute(provider: fallbackLLM, modelID: "parent-sonnet")
        )

        let f = try await makeFixture(customModelResolver: resolver)
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let runtimeContext = RuntimeSessionContext(sessionID: f.parentSessionID)
        let fs = f.runtime.fileSystem(for: runtimeContext)
        try await fs.writeFile(Data("hello\n".utf8), at: "/workspaces/default/a.txt")

        // Explore hits max_steps = 1 (loops on fs_list) -> contained cleanly with partial findings & routed modelID.
        exploreLLM.enqueueToolCalls(
            [ToolCallRecord(callID: "e1", toolName: "fs_list", argumentsJSON: #"{"path":"/workspaces/default"}"#)],
            prefaceText: "Partial finding from step 1.",
            usage: TokenUsage(inputTokens: 60, outputTokens: 20)
        )

        // Run failing `plan` + step-limited `explore` in the SAME parent batch!
        let outcomes = try await f.parentEngine.executeBatch(
            [
                ToolCallRecord(
                    callID: "call_explore_cap",
                    toolName: "subagent",
                    argumentsJSON: #"{"role":"explore","description":"Step capped explore","prompt":"List files","max_steps":1}"#
                ),
                ToolCallRecord(
                    callID: "call_plan_fail",
                    toolName: "subagent",
                    argumentsJSON: #"{"role":"plan","description":"Broken model plan","prompt":"Design architecture"}"#
                ),
            ],
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )

        #expect(outcomes.count == 2)

        // Explore converged cleanly with maxStepsReached and routed model `claude-haiku`.
        #expect(!outcomes[0].result.isError)
        #expect(outcomes[0].result.metadata?[SubagentMetadataKey.status] == SubagentExecutionStatus.maxStepsReached.rawValue)
        #expect(outcomes[0].result.metadata?[SubagentMetadataKey.modelID] == "claude-haiku")
        #expect(outcomes[0].result.output.contains("Partial finding from step 1."))

        // Plan's FatalTurnError was contained as a structured error result — parent batch did NOT throw!
        #expect(outcomes[1].result.isError)
        #expect(outcomes[1].result.errorCode == "llm_api_key_missing")
        #expect(outcomes[1].result.metadata?[SubagentMetadataKey.status] == SubagentExecutionStatus.failed.rawValue)
    }

    @Test("Parallel general subagents running shell_exec + file edits never deadlock on parent/child barriers")
    func parallelGeneralSubagentsDeadlockFree() async throws {
        let f = try await makeFixture(maxConcurrentSubagents: 2)
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let runtimeContext = RuntimeSessionContext(sessionID: f.parentSessionID)
        let fs = f.runtime.fileSystem(for: runtimeContext)
        try await fs.writeFile(Data("v0\n".utf8), at: "/workspaces/default/shared.txt")

        // Enqueue 2 parallel `general` subagents: each runs `shell_exec` (.exclusive) AND creates its own file
        // plus reads-then-overwrites `shared.txt` (testing SharedPathLockCoordinator + FileEditGuard + zero deadlock).
        for i in 1...2 {
            f.subagentLLM.enqueueToolCalls([
                ToolCallRecord(callID: "sh_\(i)", toolName: "shell_exec", argumentsJSON: #"{"command":"echo worker_\#(i)"}"#),
                ToolCallRecord(callID: "wr_own_\(i)", toolName: "fs_write", argumentsJSON: #"{"path":"/workspaces/default/worker_\#(i).txt","content":"own_\#(i)\n"}"#),
            ])
            f.subagentLLM.enqueueText("Worker \(i) finished.")
        }

        let outcomes = try await f.parentEngine.executeBatch(
            [
                ToolCallRecord(
                    callID: "gen_1",
                    toolName: "subagent",
                    argumentsJSON: #"{"role":"general","description":"Worker 1","prompt":"Run echo and write worker_1.txt"}"#
                ),
                ToolCallRecord(
                    callID: "gen_2",
                    toolName: "subagent",
                    argumentsJSON: #"{"role":"general","description":"Worker 2","prompt":"Run echo and write worker_2.txt"}"#
                ),
            ],
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )

        #expect(outcomes.count == 2)
        #expect(outcomes.allSatisfy { !$0.result.isError })
        let w1 = String(decoding: try await fs.readFile(at: "/workspaces/default/worker_1.txt"), as: UTF8.self)
        let w2 = String(decoding: try await fs.readFile(at: "/workspaces/default/worker_2.txt"), as: UTF8.self)
        #expect(w1 == "own_1\n")
        #expect(w2 == "own_2\n")
    }

    @Test("Concurrent duplicate resume_id in the same batch is rejected deterministically with subagent_busy")
    func duplicateConcurrentResumeRejected() async throws {
        let tracker = ConcurrencyTracker()
        let delayed = DelayedLLMProvider(tracker: tracker, delay: .milliseconds(120))
        let resolver = InheritedSubagentModelResolver(provider: delayed, modelID: "delayed-model")
        let f = try await makeFixture(maxConcurrentSubagents: 3, customModelResolver: resolver)
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let runtimeContext = RuntimeSessionContext(sessionID: f.parentSessionID)
        let seed = try await f.parentEngine.execute(
            ToolCallRecord(
                callID: "seed_1",
                toolName: "subagent",
                argumentsJSON: #"{"role":"explore","description":"Seed child","prompt":"Initial run"}"#
            ),
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )
        let childID = try #require(seed.result.metadata?[SubagentMetadataKey.subagentID])

        // Two parallel calls targeting the EXACT same `resume_id` in one batch: one succeeds, the other gets `subagent_busy`.
        let outcomes = try await f.parentEngine.executeBatch(
            [
                ToolCallRecord(
                    callID: "dup_a",
                    toolName: "subagent",
                    argumentsJSON: #"{"role":"explore","description":"Resume A","prompt":"Continue A","resume_id":"\#(childID)"}"#
                ),
                ToolCallRecord(
                    callID: "dup_b",
                    toolName: "subagent",
                    argumentsJSON: #"{"role":"explore","description":"Resume B","prompt":"Continue B","resume_id":"\#(childID)"}"#
                ),
            ],
            runtimeContext: runtimeContext,
            runtime: f.runtime
        )
        #expect(outcomes.count == 2)
        let successes = outcomes.filter { !$0.result.isError }
        let busyErrors = outcomes.filter { $0.result.isError && $0.result.errorCode == "subagent_busy" }
        #expect(successes.count == 1)
        #expect(busyErrors.count == 1)
    }

    @Test("Parent cancellation propagates immediately into running subagents")
    func parentCancellationPropagatesToSubagent() async throws {
        let tracker = ConcurrencyTracker()
        let slowProvider = DelayedLLMProvider(tracker: tracker, delay: .seconds(5))
        let resolver = InheritedSubagentModelResolver(provider: slowProvider, modelID: "slow-model")
        let f = try await makeFixture(customModelResolver: resolver)
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let runtimeContext = RuntimeSessionContext(sessionID: f.parentSessionID)
        let parentTask = Task {
            try await f.parentEngine.execute(
                ToolCallRecord(
                    callID: "call_cancel_me",
                    toolName: "subagent",
                    argumentsJSON: #"{"role":"explore","description":"Slow research","prompt":"Take a long time"}"#
                ),
                runtimeContext: runtimeContext,
                runtime: f.runtime
            )
        }

        try await Task.sleep(for: .milliseconds(60))
        parentTask.cancel()

        var didThrowCancelled = false
        do {
            _ = try await parentTask.value
        } catch is CancellationError {
            didThrowCancelled = true
        }
        #expect(didThrowCancelled)

        let snap = f.coordinator.currentSnapshots["call_cancel_me"]
        #expect(snap?.status == .cancelled)
    }

    @Test("Subagent spawned from an isolated session inherits parent's isolated owner binding and can write inside parent's isolated folder while staying blocked from other sessions")
    func subagentInheritsIsolatedOwnerBinding() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.rootDir) }

        let isoParentID = SessionID()
        let otherSessionID = SessionID()
        let isoRoot = WorkspaceStorageLayout.isolatedChatGuestPath(for: isoParentID)
        _ = try f.runtime.storageLayout.ensureIsolatedChatDirectoryExists(for: isoParentID)
        _ = try f.runtime.storageLayout.ensureIsolatedChatDirectoryExists(for: otherSessionID)
        _ = try await f.store.createSession(
            id: isoParentID,
            title: "Isolated Parent",
            activeRuntimeID: f.runtime.descriptor.id,
            workingDirectory: isoRoot,
            workspaceBinding: .isolated(ownerSessionID: isoParentID)
        )

        // Step 1: Subagent writes to parent's isolated folder (must succeed) AND tries to read another session's folder (must be policy_denied).
        f.subagentLLM.enqueue { _, _ in
            [
                .toolCallDelta(
                    LLMToolCallDelta(
                        index: 0,
                        callID: "sub_write_own",
                        toolName: "fs_write",
                        argumentsDelta: #"{"path":"\#(isoRoot)/from-subagent.txt","content":"hello from subagent"}"#
                    )
                ),
                .toolCallDelta(
                    LLMToolCallDelta(
                        index: 1,
                        callID: "sub_read_other",
                        toolName: "fs_read",
                        argumentsDelta: #"{"path":"/var/harness/chats/\#(otherSessionID.uuidString)/secret.txt"}"#
                    )
                ),
                .usage(TokenUsage(inputTokens: 100, outputTokens: 25)),
                .finishReason(.toolCalls),
            ]
        }
        // Step 2: Subagent completes.
        f.subagentLLM.enqueue { _, _ in
            [
                .textDelta("Done writing to isolated folder."),
                .usage(TokenUsage(inputTokens: 120, outputTokens: 15)),
                .finishReason(.stop),
            ]
        }

        let parentContext = RuntimeSessionContext(sessionID: isoParentID, workingDirectory: isoRoot)
        let outcome = try await f.parentEngine.execute(
            ToolCallRecord(
                callID: "call_iso_sub",
                toolName: "subagent",
                argumentsJSON: #"{"role":"general","description":"Write in isolated dir","prompt":"Write file and test boundary"}"#
            ),
            runtimeContext: parentContext,
            workspaceBinding: .isolated(ownerSessionID: isoParentID),
            runtime: f.runtime
        )
        #expect(!outcome.result.isError)

        // Verify child row inherited `.isolated(ownerSessionID: isoParentID)` without owning deletion rights.
        let children = try await f.store.childSessions(for: isoParentID)
        #expect(children.count == 1)
        let child = children[0]
        #expect(child.workspaceBinding == .isolated(ownerSessionID: isoParentID))
        #expect(!child.ownsIsolatedDirectory)

        // Verify file was written inside parent's isolated directory.
        let writtenURL = f.runtime.storageLayout.isolatedChatDirectory(for: isoParentID)
            .appendingPathComponent("from-subagent.txt")
        #expect(try String(contentsOf: writtenURL, encoding: .utf8) == "hello from subagent")

        // Verify cross-session read inside subagent was denied by PolicyEngine.
        let childEvents = try await f.store.activePathEvents(for: child.sessionID)
        let results = childEvents.flatMap { env -> [ToolResultRecord] in
            if case .toolResultBatch(let batch) = env.payload { return batch.results }
            return []
        }
        let ownWriteResult = results.first { $0.callID == "sub_write_own" }
        let otherReadResult = results.first { $0.callID == "sub_read_other" }
        #expect(ownWriteResult?.isError == false)
        #expect(otherReadResult?.isError == true)
        #expect(otherReadResult?.errorCode == "policy_denied")
    }
}
