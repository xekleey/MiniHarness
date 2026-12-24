import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import Testing

private struct TestTreeNode: ConversationTreeNode, Equatable {
    let id: UUID
    let parentID: UUID?
    let sequence: Int64
    let label: String
}

@Suite("ConversationTree & Tree-Backed Edit / Regenerate / Fork")
struct ConversationTreeTests {
    private func makeTempDir(_ prefix: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. Pure ConversationTree Invariants

    @Test("Supports root-level siblings, 3-level nested branching, sticky memory round-trips, and fork prefixes")
    func pureTreeStickyMemoryAndFork() {
        let u1 = TestTreeNode(id: UUID(), parentID: nil, sequence: 1, label: "U1")
        let a1 = TestTreeNode(id: UUID(), parentID: u1.id, sequence: 2, label: "A1")
        let u2 = TestTreeNode(id: UUID(), parentID: a1.id, sequence: 3, label: "U2")
        let a1b = TestTreeNode(id: UUID(), parentID: u1.id, sequence: 4, label: "A1'")
        let u2b = TestTreeNode(id: UUID(), parentID: a1b.id, sequence: 5, label: "U2'")
        let a2b = TestTreeNode(id: UUID(), parentID: u2b.id, sequence: 6, label: "A2'")
        let u1b = TestTreeNode(id: UUID(), parentID: nil, sequence: 7, label: "U1'")
        let a1r = TestTreeNode(id: UUID(), parentID: u1b.id, sequence: 8, label: "A1''")

        // Feed out-of-order to verify automatic sequence sorting.
        let unsorted = [a1r, u1b, a2b, u2b, a1b, u2, a1, u1]
        var prefs: [UUID?: UUID] = [
            nil: u1.id,
            u1.id: a1b.id,
            a1b.id: u2b.id,
            u2b.id: a2b.id,
        ]
        let tree1 = ConversationTree(nodes: unsorted, activeLeafID: a2b.id, preferredChildByParentID: prefs)
        #expect(tree1.activePath.map(\.label) == ["U1", "A1'", "U2'", "A2'"])
        #expect(tree1.siblingInfo(for: u1.id)?.displayIndex == 1)
        #expect(tree1.siblingInfo(for: u1.id)?.totalCount == 2)
        #expect(tree1.siblingInfo(for: u1.id)?.nextSiblingID == u1b.id)
        #expect(tree1.siblingInfo(for: a1b.id)?.displayIndex == 2)
        #expect(tree1.siblingInfo(for: a1b.id)?.previousSiblingID == a1.id)

        // Switch root U1 -> U1'.
        let planToRust = tree1.switchPlan(to: u1b.id)!
        #expect(planToRust.resolvedLeafID == a1r.id)
        for upd in planToRust.selectionUpdates {
            prefs[upd.parentID] = upd.childID
        }
        let tree2 = ConversationTree(nodes: unsorted, activeLeafID: planToRust.resolvedLeafID, preferredChildByParentID: prefs)
        #expect(tree2.activePath.map(\.label) == ["U1'", "A1''"])

        // Switch root U1' -> U1: sticky memory MUST restore U1 -> A1' -> U2' -> A2' (NOT A1!).
        let planBackToSwift = tree2.switchPlan(to: u1.id)!
        #expect(planBackToSwift.resolvedLeafID == a2b.id)
        for upd in planBackToSwift.selectionUpdates {
            prefs[upd.parentID] = upd.childID
        }
        let tree3 = ConversationTree(nodes: unsorted, activeLeafID: planBackToSwift.resolvedLeafID, preferredChildByParentID: prefs)
        #expect(tree3.activePath.map(\.label) == ["U1", "A1'", "U2'", "A2'"])

        // Fork prefix through U2' produces exact linear chain [U1, A1', U2'].
        #expect(tree3.forkPrefix(through: u2b.id).map(\.label) == ["U1", "A1'", "U2'"])
    }

    // MARK: - 2. SessionStore Tree, Compaction UUID Remapping on Fork & Tool-Call Balancing

    @Test("SessionStore switches branches preserving runtime/workspace bindings, isolates Plan/Compaction, and forks with balanced tool calls + remapped compaction anchor")
    func sessionStoreBranchingForkAndCompactionRemap() async throws {
        let dir = makeTempDir("session-tree")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        defer { Task { try? await store.close() } }
        let planStore = PlanStore(sessionStore: store)

        let sid = SessionID()
        _ = try await store.createSession(
            id: sid,
            title: "Main Engineering",
            activeRuntimeID: "ish-arm64",
            workingDirectory: "/workspaces/my-app"
        )

        // Linear Turn 1 on Branch A: U1 -> A1(tool) -> CallBatch -> ResultBatch -> Plan(rev 1) -> A1_final
        let (u1, _) = try await store.append(.userTurn(UserTurnEvent(text: "Inspect app", attachmentPaths: ["/var/harness/attachments/\(sid.uuidString)/spec.png"])), to: sid)
        let call = ToolCallRecord(callID: "c1", toolName: "fs_read", argumentsJSON: #"{"path":"a.swift"}"#)
        let (a1Tool, _) = try await store.append(.assistantTurn(AssistantTurnEvent(text: "", toolCalls: [call], modelID: "m1", finishReason: .toolCalls)), to: sid)
        let (_, _) = try await store.append(.toolCallBatch(ToolCallBatchEvent(calls: [call])), to: sid)
        let (_, _) = try await store.append(.toolResultBatch(ToolResultBatchEvent(results: [
            ToolResultRecord(callID: "c1", toolName: "fs_read", output: "ok", isError: false, offloadedPath: "/var/harness/offloads/\(sid.uuidString)/c1.log"),
        ])), to: sid)
        let (planA, _) = try await planStore.setPlan(for: sid, goal: "Branch A Plan", steps: [PlanStep(id: "s1", title: "Do A", status: .completed)])
        #expect(planA.goal == "Branch A Plan")
        let (a1Final, _) = try await store.append(.assistantTurn(AssistantTurnEvent(text: "Answer A", usage: TokenUsage(inputTokens: 100, outputTokens: 20), modelID: "m1", finishReason: .stop)), to: sid)

        // Switch runtime as a session-level binding — must NOT revert when switching branches later!
        _ = try await store.append(.runtimeSwitched(RuntimeSwitchedEvent(
            previousRuntimeID: "ish-arm64",
            descriptor: RuntimeDescriptor(id: "microterm-wasm", displayName: "Microterm", architecture: "arm64", osSummary: "Linux", shellDialect: .bash, capabilities: [])
        )), to: sid)

        // Branch B: Edit U1 -> creates root sibling U1' (parentID = nil)
        _ = try await store.append(.userTurn(UserTurnEvent(text: "Alternative goal")), to: sid, parentID: .explicit(nil))
        let (planB, _) = try await planStore.setPlan(for: sid, goal: "Branch B Plan", steps: [PlanStep(id: "b1", title: "Do B", status: .inProgress)])
        #expect(planB.goal == "Branch B Plan")
        let (a1b, _) = try await store.append(.assistantTurn(AssistantTurnEvent(text: "Answer B", usage: TokenUsage(inputTokens: 50, outputTokens: 10), modelID: "m1", finishReason: .stop)), to: sid)
        let (compB, _) = try await store.append(.compactionEpoch(CompactionEpochEvent(
            epochIndex: 1,
            coveredThroughEventID: a1b.id,
            summaryText: "Compacted B",
            preservedPlan: planB,
            artifactPaths: [],
            estimatedTokensBefore: 5000,
            estimatedTokensAfter: 400
        )), to: sid)
        let (u2b, _) = try await store.append(.userTurn(UserTurnEvent(text: "Follow-up on B")), to: sid)

        // Active path is Branch B: Plan is Branch B, runtime stays "microterm-wasm".
        #expect(try await planStore.currentPlan(for: sid)?.goal == "Branch B Plan")
        #expect(try await store.projection(for: sid)?.activeRuntimeID == "microterm-wasm")
        #expect(try await store.projection(for: sid)?.latestCompactionEpoch == 1)

        // Switch back to Branch A (u1): Plan restores to Branch A, CompactionEpoch is 0 (isolated!), runtime STILL "microterm-wasm"!
        let (projA, treeA) = try await store.switchBranch(to: u1.id, in: sid)
        #expect(projA.activeRuntimeID == "microterm-wasm")
        #expect(projA.workingDirectory == "/workspaces/my-app")
        #expect(projA.latestCompactionEpoch == 0)
        #expect(projA.totalInputTokens == 100)
        #expect(try await planStore.currentPlan(for: sid)?.goal == "Branch A Plan")
        #expect(treeA.activePath.contains(where: { $0.id == a1Final.id }))
        #expect(!treeA.activePath.contains(where: { $0.id == compB.id }))

        // Fork Branch B at u2b: non-contiguous sequences get renumbered 1...5, AND CompactionEpochEvent.coveredThroughEventID MUST remap to the new cloned ID of a1b!
        let forkBID = SessionID()
        let forkedB = try await store.forkSession(from: sid, throughEventID: u2b.id, newSessionID: forkBID, title: "Fork B")
        #expect(forkedB.workingDirectory == "/workspaces/my-app")
        #expect(forkedB.activeRuntimeID == "microterm-wasm")
        #expect(forkedB.status == .idle) // Settled even though leaf is a userTurn!
        let forkedBEvents = try await store.activePathEvents(for: forkBID)
        #expect(forkedBEvents.map(\.sequence) == [1, 2, 3, 4, 5])
        let clonedA1b = forkedBEvents[2]
        let clonedComp = forkedBEvents[3]
        if case .compactionEpoch(let compPayload) = clonedComp.payload {
            #expect(compPayload.coveredThroughEventID == clonedA1b.id)
        } else {
            Issue.record("Expected cloned compactionEpoch at index 3")
        }

        // Fork Branch A right on the intermediate tool-calling assistantTurn (a1Tool): MUST auto-extend to include toolResultBatch & rewrite attachment/offload paths!
        let forkAID = SessionID()
        let pathRewrites = [
            (from: "/var/harness/attachments/\(sid.uuidString)", to: "/var/harness/attachments/\(forkAID.uuidString)"),
            (from: "/var/harness/offloads/\(sid.uuidString)", to: "/var/harness/offloads/\(forkAID.uuidString)"),
        ]
        _ = try await store.forkSession(from: sid, throughEventID: a1Tool.id, newSessionID: forkAID, pathRewrites: pathRewrites)
        let forkedAEvents = try await store.activePathEvents(for: forkAID)
        #expect(forkedAEvents.map(\.payload.eventType) == [.userTurn, .assistantTurn, .toolCallBatch, .toolResultBatch])
        if case .userTurn(let u) = forkedAEvents[0].payload {
            #expect(u.attachmentPaths == ["/var/harness/attachments/\(forkAID.uuidString)/spec.png"])
        }
        if case .toolResultBatch(let batch) = forkedAEvents[3].payload {
            #expect(batch.results[0].offloadedPath == "/var/harness/offloads/\(forkAID.uuidString)/c1.log")
        }
    }

    // MARK: - 3. PureChatEngine Edit, Regenerate (incl. clean cancel), Sticky Switch & Fork

    @Test("PureChatEngine supports non-destructive edit, regenerate with zero-dirty-write cancel, sticky branch switching, and fork")
    func pureChatTreeLifecycle() async throws {
        let dir = makeTempDir("pure-chat-tree")
        defer { try? FileManager.default.removeItem(at: dir) }

        let redactor = try Redactor()
        let store = try PureChatStore(databaseURL: dir.appendingPathComponent("pure_chats.sqlite"), redactor: redactor)
        defer { Task { try? await store.close() } }

        let chat = try await store.createChat(title: "Tree Pure Chat")
        let mockLLM = MockLLMProvider()
        let engine = PureChatEngine(chatID: chat.id, llmProvider: mockLLM, store: store, redactor: redactor)
        _ = try await engine.syncFromStore()

        // Turn 1: U1 -> A1
        mockLLM.enqueueText("Reply v1", usage: TokenUsage(inputTokens: 10, outputTokens: 5))
        _ = try await engine.sendPrompt("Question 1")

        // Turn 2: U2 -> A2
        mockLLM.enqueueText("Follow-up v1", usage: TokenUsage(inputTokens: 20, outputTokens: 8))
        _ = try await engine.sendPrompt("Question 2")

        let initialPath = try await store.activePathMessages(for: chat.id)
        #expect(initialPath.map(\.text) == ["Question 1", "Reply v1", "Question 2", "Follow-up v1"])
        let u1 = initialPath[0]
        let a1 = initialPath[1]
        let u2 = initialPath[2]

        // Regenerate A1 -> creates sibling A1' under U1, sending ONLY [U1] to LLM!
        mockLLM.enqueueText("Reply v2", usage: TokenUsage(inputTokens: 11, outputTokens: 6))
        let regenSummary = try await engine.regenerateResponse(fromMessageID: a1.id)
        #expect(regenSummary.finalText == "Reply v2")
        #expect(mockLLM.recordedRequests.last?.messages.count == 1)

        let afterRegen = try await store.activePathMessages(for: chat.id)
        #expect(afterRegen.map(\.text) == ["Question 1", "Reply v2"])
        let a1v2 = afterRegen[1]

        // Cancelled regenerate must NOT write orphan rows or change activeLeafID!
        mockLLM.enqueue { _, _ in
            throw CancellationError()
        }
        await #expect(throws: CancellationError.self) {
            _ = try await engine.regenerateResponse(fromMessageID: a1v2.id)
        }
        #expect(try await store.activePathMessages(for: chat.id).map(\.id) == [u1.id, a1v2.id])

        // Edit U1 -> creates root sibling U1' -> A1''
        mockLLM.enqueueText("Edited reply", usage: TokenUsage(inputTokens: 12, outputTokens: 7))
        _ = try await engine.editMessage(targetMessageID: u1.id, newText: "Question 1 Edited")
        let editedPath = try await store.activePathMessages(for: chat.id)
        #expect(editedPath.map(\.text) == ["Question 1 Edited", "Edited reply"])

        // Switch root back to U1 -> sticky memory restores [U1, A1']!
        _ = try await engine.switchBranch(to: u1.id)
        #expect(try await store.activePathMessages(for: chat.id).map(\.text) == ["Question 1", "Reply v2"])

        // Switch A1' -> A1 -> sticky memory restores [U1, A1, U2, A2]!
        _ = try await engine.switchBranch(to: a1.id)
        #expect(try await store.activePathMessages(for: chat.id).map(\.text) == ["Question 1", "Reply v1", "Question 2", "Follow-up v1"])

        // Fork at U2 -> brand-new standalone chat with [U1, A1, U2] settled to `.idle`.
        let forked = try await store.forkChat(from: chat.id, throughMessageID: u2.id)
        #expect(forked.status == .idle)
        #expect(forked.turnCount == 2)
        #expect(try await store.activePathMessages(for: forked.id).map(\.text) == ["Question 1", "Reply v1", "Question 2"])
    }

    // MARK: - 4. AgentOrchestrator Edit, Regenerate (with 0-event cancel rollback), Branch Switch & FileEditGuard Reset

    @Test("AgentOrchestrator supports editMessage, regenerateResponse with 0-event cancel restore, switchBranch, and resets FileEditGuard")
    func agentOrchestratorTreeOperations() async throws {
        let dir = makeTempDir("orch-tree")
        defer { try? FileManager.default.removeItem(at: dir) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: dir)
        try await runtime.boot()
        let layout = runtime.storageLayout
        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        defer { Task { try? await store.close() } }
        let planStore = PlanStore(sessionStore: store)
        let processRegistry = BackgroundProcessRegistry()
        let policyEngine = PolicyEngine()
        let fileEditGuard = FileEditGuard(layout: layout)
        let hookPipeline = AgentHookPipeline()
        let redactor = try Redactor()
        let toolRegistry = ToolRegistry()
        let toolEngine = ToolExecutionEngine(
            registry: toolRegistry,
            policyEngine: policyEngine,
            loopDetector: ToolLoopDetector(),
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
        let sid = SessionID()
        _ = try await store.createSession(id: sid, title: "Agent Tree", activeRuntimeID: runtime.descriptor.id)

        let orchestrator = AgentOrchestrator(
            sessionID: sid,
            runtime: runtime,
            llmProvider: mockLLM,
            contextEngine: contextEngine,
            toolExecutionEngine: toolEngine,
            sessionStore: store,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            redactor: redactor
        )
        _ = try await orchestrator.syncFromStore()

        // Turn 1
        mockLLM.enqueueText("Agent A1")
        _ = try await orchestrator.runPrompt("Agent U1")
        let path1 = try await store.activePathEvents(for: sid)
        let u1 = path1[0]
        let a1 = path1[1]

        // Record a read snapshot to verify branch switching clears FileEditGuard for this session.
        let ctx = RuntimeSessionContext(sessionID: sid, workingDirectory: "/workspaces/default")
        try await runtime.fileSystem(for: ctx).writeFile(Data("hello".utf8), at: "demo.txt")
        _ = try await fileEditGuard.readAndTrack(at: "demo.txt", in: ctx, fileSystem: runtime.fileSystem(for: ctx))
        #expect(await fileEditGuard.recordedSnapshot(for: "/workspaces/default/demo.txt", sessionID: sid) != nil)

        // Regenerate A1 -> A1'
        mockLLM.enqueueText("Agent A1 v2")
        let regen = try await orchestrator.regenerateResponse(fromEventID: a1.id)
        #expect(regen.finalText == "Agent A1 v2")
        #expect(await fileEditGuard.recordedSnapshot(for: "/workspaces/default/demo.txt", sessionID: sid) == nil)
        let pathAfterRegen = try await store.activePathEvents(for: sid)
        #expect(pathAfterRegen.count == 2)
        let a1v2 = pathAfterRegen[1]

        // Early cancel on regenerate (0 events persisted) restores previous activeLeafID (`a1v2`) cleanly!
        mockLLM.enqueue { _, _ in
            throw CancellationError()
        }
        do {
            _ = try await orchestrator.regenerateResponse(fromEventID: a1v2.id)
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        #expect(try await store.projection(for: sid)?.activeLeafID == a1v2.id)
        #expect(orchestrator.currentSnapshot.phase == OrchestratorPhase.idle)

        // Edit U1 -> U1' + A1''
        mockLLM.enqueueText("Agent Edited Reply")
        let edited = try await orchestrator.editMessage(targetEventID: u1.id, newText: "Agent U1 Edited")
        #expect(edited.finalText == "Agent Edited Reply")
        let editedEvents = try await store.activePathEvents(for: sid)
        #expect(editedEvents.count == 2)
        if case .userTurn(let payload) = editedEvents[0].payload {
            #expect(payload.text == "Agent U1 Edited")
        } else {
            Issue.record("Expected edited userTurn at root")
        }

        // Switch back to U1 -> restores A1' via sticky memory!
        _ = try await orchestrator.switchBranch(to: u1.id)
        let restoredEvents = try await store.activePathEvents(for: sid)
        #expect(restoredEvents.map(\.id) == [u1.id, a1v2.id])
    }
}
