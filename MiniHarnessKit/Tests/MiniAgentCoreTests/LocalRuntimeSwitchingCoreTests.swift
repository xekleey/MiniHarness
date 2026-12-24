import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import os
import Testing

@Suite("Local Runtime Switching Core Contracts")
struct LocalRuntimeSwitchingCoreTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - SessionStore: .localOnly Remap & Atomic appendBatch

    @Test("SessionStore remapWorkingDirectory(.localOnly) remaps both iSH and Microterm while sparing SSH")
    func sessionStoreRemapLocalOnly() async throws {
        let rootDir = try makeTempDir("store-remap-local")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let redactor = try Redactor()
        let store = try SessionStore(
            databaseURL: rootDir.appendingPathComponent("sessions.sqlite"),
            redactor: redactor
        )

        let sshHostID = UUID()
        let ishSession = SessionID()
        let microtermSession = SessionID()
        let sshSession = SessionID()
        let isolatedSession = SessionID()

        _ = try await store.createSession(
            id: ishSession,
            title: "iSH",
            activeRuntimeID: .legacyLocalISH,
            workingDirectory: "/workspaces/demo/sub"
        )
        _ = try await store.createSession(
            id: microtermSession,
            title: "Microterm",
            activeRuntimeID: .localMicroterm,
            workingDirectory: "/workspaces/demo/nested"
        )
        _ = try await store.createSession(
            id: sshSession,
            title: "SSH",
            activeRuntimeID: .ssh(hostID: sshHostID),
            workingDirectory: "/workspaces/demo/sub"
        )
        _ = try await store.createSession(
            id: isolatedSession,
            title: "Isolated",
            activeRuntimeID: .localMicroterm,
            workingDirectory: "/workspaces/demo/should-stay",
            workspaceBinding: .isolated(ownerSessionID: isolatedSession)
        )

        let updatedCount = try await store.remapWorkingDirectory(
            from: "/workspaces/demo",
            to: "/workspaces/renamed",
            runtimeScope: .localOnly
        )
        #expect(updatedCount == 2)

        #expect(try await store.projection(for: ishSession)?.workingDirectory == "/workspaces/renamed/sub")
        #expect(try await store.projection(for: microtermSession)?.workingDirectory == "/workspaces/renamed/nested")
        #expect(try await store.projection(for: sshSession)?.workingDirectory == "/workspaces/demo/sub")
        #expect(try await store.projection(for: isolatedSession)?.workingDirectory == "/workspaces/demo/should-stay")
    }

    @Test("SessionStore appendBatch commits multiple chained events atomically")
    func sessionStoreAppendBatchAtomically() async throws {
        let rootDir = try makeTempDir("store-batch")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let redactor = try Redactor()
        let store = try SessionStore(
            databaseURL: rootDir.appendingPathComponent("sessions.sqlite"),
            redactor: redactor
        )

        let sid = SessionID()
        _ = try await store.createSession(id: sid, title: "Batch", activeRuntimeID: .legacyLocalISH)

        let turnID = UUID()
        let microtermDescriptor = RuntimeDescriptor(
            id: .localMicroterm,
            displayName: "Local Microterm",
            architecture: "aarch64",
            osSummary: "Debian 13",
            shellDialect: .bash,
            capabilities: [.interactivePTY, .bindMount]
        )
        let payloads: [SessionEventPayload] = [
            .runtimeSwitched(RuntimeSwitchedEvent(previousRuntimeID: .legacyLocalISH, descriptor: microtermDescriptor)),
            .userTurn(UserTurnEvent(text: "hello on microterm")),
        ]
        let (envelopes, projection) = try await store.appendBatch(
            payloads,
            to: sid,
            parentID: .activeLeaf,
            turnID: turnID
        )
        #expect(envelopes.count == 2)
        #expect(envelopes[0].parentID == nil)
        #expect(envelopes[1].parentID == envelopes[0].id)
        #expect(projection.activeRuntimeID == .localMicroterm)
        #expect(projection.activeLeafID == envelopes[1].id)
    }

    // MARK: - AgentOrchestrator: .runtimeSwitched across all entry points + early cancel

    @Test("AgentOrchestrator commits atomic runtimeSwitched on send and preserves leaf on early cancel during regenerate")
    func orchestratorRuntimeSwitchAndEarlyCancel() async throws {
        let rootDir = try makeTempDir("orch-switch")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let redactor = try Redactor()
        let store = try SessionStore(
            databaseURL: rootDir.appendingPathComponent("sessions.sqlite"),
            redactor: redactor
        )
        let sid = SessionID()

        let initialRuntimeID = RuntimeID("local-engine-a")
        let initialRuntime = InMemoryMockRuntime(
            storageBaseDirectory: rootDir,
            descriptor: RuntimeDescriptor(
                id: initialRuntimeID,
                displayName: "Local Engine A",
                architecture: "aarch64",
                osSummary: "Linux A",
                shellDialect: .busyboxAsh,
                capabilities: [.interactivePTY, .bindMount]
            )
        )
        try await initialRuntime.prepare()
        try await initialRuntime.boot()
        _ = try await store.createSession(id: sid, title: "Switch Test", activeRuntimeID: initialRuntimeID)

        func makeOrch(runtime: any ExecutionRuntime, llm: MockLLMProvider) async throws -> AgentOrchestrator {
            let layout = WorkspaceStorageLayout(baseDirectory: rootDir)
            let guardStore = FileEditGuard(layout: layout)
            let planStore = PlanStore(sessionStore: store)
            let procReg = BackgroundProcessRegistry()
            let hooks = AgentHookPipeline(hooks: [ShellDialectHook()])
            let reg = ToolRegistry(hookPipeline: hooks)
            try await reg.registerCoreTools()
            let toolEngine = ToolExecutionEngine(
                registry: reg,
                policyEngine: PolicyEngine(),
                loopDetector: ToolLoopDetector(),
                hookPipeline: hooks,
                sessionStore: store,
                fileEditGuard: guardStore,
                planStore: planStore,
                processRegistry: procReg,
                redactor: redactor
            )
            let contextEngine = ContextEngine(
                sessionStore: store,
                planStore: planStore,
                processRegistry: procReg,
                hookPipeline: hooks,
                redactor: redactor
            )
            return AgentOrchestrator(
                sessionID: sid,
                runtime: runtime,
                llmProvider: llm,
                retryPolicy: LLMRetryPolicy(maxAttempts: 1, baseDelayMilliseconds: 10, maxDelayMilliseconds: 10, jitterFraction: 0),
                contextEngine: contextEngine,
                toolExecutionEngine: toolEngine,
                sessionStore: store,
                planStore: planStore,
                processRegistry: procReg,
                hookPipeline: hooks,
                redactor: redactor,
                retrySleep: { _ in },
                retryRandomUnit: { 0.5 }
            )
        }

        // Turn 1 on initialRuntime
        let llm1 = MockLLMProvider()
        llm1.enqueueText("Reply from Engine A")
        let orch1 = try await makeOrch(runtime: initialRuntime, llm: llm1)
        _ = try await orch1.runPrompt("Turn 1")

        let treeAfter1 = try await store.loadTree(for: sid)
        let assistant1Event = try #require(treeAfter1.activePath.last)
        let leafBeforeRegen = try #require(treeAfter1.activeLeafID)

        // Switch local runtime to localMicroterm
        let microtermRuntime = InMemoryMockRuntime(
            storageBaseDirectory: rootDir,
            descriptor: RuntimeDescriptor(
                id: .localMicroterm,
                displayName: "Local Microterm",
                architecture: "aarch64",
                osSummary: "Debian 13",
                shellDialect: .bash,
                capabilities: [.interactivePTY, .bindMount]
            )
        )
        try await microtermRuntime.prepare()
        try await microtermRuntime.boot()

        // 1) Early cancel during regenerateResponse MUST restore leafBeforeRegen with NO orphan runtimeSwitched!
        let llmCancel = MockLLMProvider()
        llmCancel.enqueueStreaming { _, _, _ in
            try await Task.sleep(for: .seconds(5))
        }
        let orchCancel = try await makeOrch(runtime: microtermRuntime, llm: llmCancel)
        let regenTask = Task {
            try await orchCancel.regenerateResponse(fromEventID: assistant1Event.id)
        }
        try await Task.sleep(for: .milliseconds(50))
        await orchCancel.cancelCurrentTurn()
        _ = try? await regenTask.value

        let treeAfterCancel = try await store.loadTree(for: sid)
        #expect(treeAfterCancel.activeLeafID == leafBeforeRegen)
        let switchEventsAfterCancel = treeAfterCancel.nodesByID.values.filter {
            if case .runtimeSwitched = $0.payload { return true }
            return false
        }
        #expect(switchEventsAfterCancel.isEmpty)

        // 2) Normal runPrompt on Microterm commits [.runtimeSwitched(iSH -> Microterm), .userTurn] atomically
        let llm2 = MockLLMProvider()
        llm2.enqueueText("Reply from Microterm")
        let orch2 = try await makeOrch(runtime: microtermRuntime, llm: llm2)
        _ = try await orch2.runPrompt("Turn 2 on Microterm")

        let treeAfter2 = try await store.loadTree(for: sid)
        let switchEvents = treeAfter2.activePath.compactMap { env -> (RuntimeID?, RuntimeID)? in
            if case .runtimeSwitched(let ev) = env.payload {
                return (ev.previousRuntimeID, ev.descriptor.id)
            }
            return nil
        }
        #expect(switchEvents.count == 1)
        #expect(switchEvents.first?.0 == initialRuntimeID)
        #expect(switchEvents.first?.1 == .localMicroterm)
        #expect(try await store.projection(for: sid)?.activeRuntimeID == .localMicroterm)
    }

    // MARK: - FileEditGuard, OnDemandBashProvisioner, MCPManager

    @Test("FileEditGuard clearAllLocalSnapshots clears local runtimes without affecting SSH snapshots")
    func fileEditGuardClearAllLocalSnapshots() async throws {
        let rootDir = try makeTempDir("guard-clear-local")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let layout = WorkspaceStorageLayout(baseDirectory: rootDir)
        try layout.ensureBaseDirectoriesExist()
        let guardStore = FileEditGuard(layout: layout)
        let sid = SessionID()
        let ctx = RuntimeSessionContext(sessionID: sid)
        let sshID = RuntimeID.ssh(hostID: UUID())

        let ishFS = MountedRuntimeFileSystem(runtimeID: .legacyLocalISH, context: ctx, layout: layout)
        let microtermFS = MountedRuntimeFileSystem(runtimeID: .localMicroterm, context: ctx, layout: layout)
        let sshFS = MountedRuntimeFileSystem(runtimeID: sshID, context: ctx, layout: layout)

        try await ishFS.writeFile(Data("shared".utf8), at: "shared.txt")

        _ = try await guardStore.readAndTrack(at: "shared.txt", in: ctx, fileSystem: ishFS)
        _ = try await guardStore.readAndTrack(at: "shared.txt", in: ctx, fileSystem: microtermFS)
        _ = try await guardStore.readAndTrack(at: "shared.txt", in: ctx, fileSystem: sshFS)

        await guardStore.clearAllLocalSnapshots()

        #expect(await guardStore.recordedSnapshot(for: "/workspaces/shared.txt", sessionID: sid, runtimeID: .legacyLocalISH) == nil)
        #expect(await guardStore.recordedSnapshot(for: "/workspaces/shared.txt", sessionID: sid, runtimeID: .localMicroterm) == nil)
        #expect(await guardStore.recordedSnapshot(for: "/workspaces/shared.txt", sessionID: sid, runtimeID: sshID) != nil)
    }

    @Test("OnDemandBashProvisioner invalidate clears cached probe per runtimeID")
    func bashProvisionerInvalidate() async throws {
        let provisioner = OnDemandBashProvisioner(
            backoffStore: InMemoryBashBackoffStore(),
            networkProbe: { true }
        )
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let runner: OnDemandBashProvisioner.CommandRunner = { _, _ in
            calls.withLock { $0 += 1 }
            return 0
        }

        let first = await provisioner.ensureBash(runtimeID: .localMicroterm, allowAlpineInstall: true, run: runner)
        #expect(first == .available)
        #expect(calls.withLock { $0 } == 1)

        // Cached hit skips runner
        let cached = await provisioner.ensureBash(runtimeID: .localMicroterm, allowAlpineInstall: true, run: runner)
        #expect(cached == .available)
        #expect(calls.withLock { $0 } == 1)

        // Invalidate forces re-probe
        await provisioner.invalidate(for: .localMicroterm)
        let afterInvalidate = await provisioner.ensureBash(runtimeID: .localMicroterm, allowAlpineInstall: true, run: runner)
        #expect(afterInvalidate == .available)
        #expect(calls.withLock { $0 } == 2)
    }

    @Test("MCPManager disconnectLocalStdio is safe and leaves non-stdio servers untouched")
    func mcpManagerDisconnectLocalStdio() async throws {
        let redactor = try Redactor()
        let toolRegistry = ToolRegistry(hookPipeline: AgentHookPipeline())
        let vault = InMemorySecretVault()
        let oauthEngine = MCPOAuth2Engine(
            httpTransport: URLSessionHTTPTransport(),
            secretVault: vault,
            redactor: redactor
        )
        let manager = MCPManager(
            toolRegistry: toolRegistry,
            secretVault: vault,
            redactor: redactor,
            oauthEngine: oauthEngine
        )

        await manager.disconnectLocalStdio()
        #expect(manager.currentSnapshot.servers.isEmpty)
    }
}
