import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import MiniTerminalUI
import os
import Testing
@testable import MiniHarness

// MARK: - Deterministic Test Doubles (Test Target Only)

private final class StubMemoryTelemetryProvider: MemoryTelemetryProvider {
    private let lock = OSAllocatedUnfairLock<MemoryTelemetrySample>(
        initialState: MemoryTelemetrySample(
            availableBytes: 800 * 1024 * 1024,
            physicalFootprintBytes: 200 * 1024 * 1024,
            thermalState: .nominal
        )
    )

    func setSample(_ sample: MemoryTelemetrySample) {
        lock.withLock { $0 = sample }
    }

    func sample() -> MemoryTelemetrySample {
        let base = lock.withLock { $0 }
        return MemoryTelemetrySample(
            availableBytes: base.availableBytes,
            physicalFootprintBytes: base.physicalFootprintBytes,
            jetsamLimitBytes: base.jetsamLimitBytes,
            thermalState: base.thermalState,
            sampledAt: Date()
        )
    }
}

private final class BridgeSpyRuntime: ExecutionRuntime, RuntimeKernelMemoryBridge, @unchecked Sendable {
    let wrapped: InMemoryMockRuntime
    private let refreshCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)
    private let metricsLock = OSAllocatedUnfairLock<RuntimeKernelMetrics?>(
        initialState: RuntimeKernelMetrics(
            liveProcessCount: 3,
            guestSyscallCount: 4200,
            isMemoryBrakeActive: false
        )
    )

    init(wrapping runtime: InMemoryMockRuntime) {
        self.wrapped = runtime
    }

    var syncRefreshCount: Int {
        refreshCountLock.withLock { $0 }
    }

    nonisolated var descriptor: RuntimeDescriptor { wrapped.descriptor }
    var currentState: RuntimeState { get async { await wrapped.currentState } }
    nonisolated func subscribeState() -> AsyncStream<RuntimeState> { wrapped.subscribeState() }
    func prepare() async throws { try await wrapped.prepare() }
    func boot() async throws { try await wrapped.boot() }
    func suspend() async { await wrapped.suspend() }
    func resume() async throws { try await wrapped.resume() }
    func shutdown() async { await wrapped.shutdown() }
    func reclaimMemory(urgency: MemoryUrgency) async { await wrapped.reclaimMemory(urgency: urgency) }
    func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
        try await wrapped.spawn(request, in: context)
    }
    nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
        wrapped.fileSystem(for: context)
    }
    func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
        await wrapped.sessionStoragePaths(for: sessionID)
    }
    func releaseSession(_ sessionID: SessionID) async { await wrapped.releaseSession(sessionID) }

    nonisolated func refreshKernelMemoryStatusSynchronously() {
        refreshCountLock.withLock { $0 += 1 }
    }

    func readKernelMetrics() async -> RuntimeKernelMetrics? {
        metricsLock.withLock { $0 }
    }
}

private final class StubBackgroundTaskController: BackgroundTaskController {
    private struct State: Sendable {
        var nextID: Int = 1
        var activeHandles: Set<Int> = []
        var endedHandles: [Int] = []
        var remainingSeconds: TimeInterval? = 30.0
        var expirationHandler: (@Sendable () -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func setRemainingSeconds(_ seconds: TimeInterval?) {
        lock.withLock { $0.remainingSeconds = seconds }
    }

    func triggerExpiration() {
        let handler = lock.withLock { $0.expirationHandler }
        handler?()
    }

    var activeTaskCount: Int {
        lock.withLock { $0.activeHandles.count }
    }

    var endedTaskCount: Int {
        lock.withLock { $0.endedHandles.count }
    }

    func beginTask(name: String, expirationHandler: @escaping @Sendable () -> Void) async -> BackgroundTaskHandle? {
        lock.withLock { state in
            let id = state.nextID
            state.nextID += 1
            state.activeHandles.insert(id)
            state.expirationHandler = expirationHandler
            return BackgroundTaskHandle(rawValue: id)
        }
    }

    func endTask(_ handle: BackgroundTaskHandle) async {
        lock.withLock { state in
            if state.activeHandles.remove(handle.rawValue) != nil {
                state.endedHandles.append(handle.rawValue)
            }
        }
    }

    func remainingBackgroundTimeSeconds() async -> TimeInterval? {
        lock.withLock { $0.remainingSeconds }
    }
}

private actor RecordingNotificationScheduler: UserNotificationScheduler {
    struct SentNotification: Sendable, Equatable {
        let title: String
        let body: String
        let identifier: String
    }

    private(set) var sent: [SentNotification] = []
    var outcome: NotificationDeliveryOutcome = .scheduled

    func scheduleBackgroundPauseNotification(
        title: String,
        body: String,
        identifier: String
    ) async -> NotificationDeliveryOutcome {
        sent.append(SentNotification(title: title, body: body, identifier: identifier))
        return outcome
    }
}

private final class StubNetworkPathDriver: NetworkPathMonitorDriver {
    private let lock = OSAllocatedUnfairLock<(@Sendable (NetworkPathObservation) -> Void)?>(initialState: nil)

    func start(onUpdate: @escaping @Sendable (NetworkPathObservation) -> Void) {
        lock.withLock { $0 = onUpdate }
    }

    func stop() {
        lock.withLock { $0 = nil }
    }

    func emit(_ observation: NetworkPathObservation) {
        let handler = lock.withLock { $0 }
        handler?(observation)
    }
}

private final class ScriptedTestLLMProvider: LLMProvider, Sendable {
    let providerID = "stub-llm"
    let defaultModelID = "stub-model"
    let contextWindowTokens = 128_000

    private let lock = OSAllocatedUnfairLock<[@Sendable (LLMRequest) async throws -> [LLMStreamEvent]]>(initialState: [])

    func enqueue(_ handler: @escaping @Sendable (LLMRequest) async throws -> [LLMStreamEvent]) {
        lock.withLock { $0.append(handler) }
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let handler: (@Sendable (LLMRequest) async throws -> [LLMStreamEvent])? = lock.withLock { queue in
            guard !queue.isEmpty else { return nil }
            return queue.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let handler else {
                        continuation.finish(throwing: FatalTurnError(code: "no_scripted_response", message: "No scripted LLM response."))
                        return
                    }
                    let events = try await handler(request)
                    for event in events {
                        try Task.checkCancellation()
                        continuation.yield(event)
                    }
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

private actor ResumeFailingRuntime: ExecutionRuntime {
    let inner: InMemoryMockRuntime
    var failResume = false

    nonisolated var descriptor: RuntimeDescriptor { inner.descriptor }
    var currentState: RuntimeState { get async { await inner.currentState } }

    init() {
        self.inner = InMemoryMockRuntime()
    }

    func setFailResume(_ fail: Bool) {
        self.failResume = fail
    }

    nonisolated func subscribeState() -> AsyncStream<RuntimeState> {
        inner.subscribeState()
    }

    func prepare() async throws { try await inner.prepare() }
    func boot() async throws { try await inner.boot() }
    func suspend() async { await inner.suspend() }
    func shutdown() async { await inner.shutdown() }
    func reclaimMemory(urgency: MemoryUrgency) async { await inner.reclaimMemory(urgency: urgency) }
    func releaseSession(_ sessionID: SessionID) async { await inner.releaseSession(sessionID) }
    nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
        inner.fileSystem(for: context)
    }
    func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
        await inner.sessionStoragePaths(for: sessionID)
    }
    func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
        try await inner.spawn(request, in: context)
    }

    func resume() async throws {
        if failResume {
            throw RuntimeError.bootFailed(reason: "Simulated resume kernel failure")
        }
        try await inner.resume()
    }
}

private struct OrchestratorFixture {
    let tempDir: URL
    let sessionID: SessionID
    let runtime: InMemoryMockRuntime
    let store: SessionStore
    let processRegistry: BackgroundProcessRegistry
    let redactor: Redactor
    let llm: ScriptedTestLLMProvider
    let orchestrator: AgentOrchestrator

    func cleanup() async {
        try? await store.close()
        try? FileManager.default.removeItem(at: tempDir)
    }
}

private func makeOrchestratorFixture(
    exactSecrets: [String] = []
) async throws -> OrchestratorFixture {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("miniharness-stage6-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

    let runtime = InMemoryMockRuntime(storageBaseDirectory: tempDir.appendingPathComponent("runtime", isDirectory: true))
    try await runtime.boot()

    let redactor = try Redactor(exactSecrets: exactSecrets)
    let store = try SessionStore(databaseURL: tempDir.appendingPathComponent("sessions.sqlite"), redactor: redactor)
    let sessionID = SessionID()
    _ = try await store.createSession(id: sessionID, title: "Stage 6 Test", activeRuntimeID: runtime.descriptor.id)

    let fileEditGuard = FileEditGuard(layout: runtime.storageLayout)
    let planStore = PlanStore(sessionStore: store)
    let processRegistry = BackgroundProcessRegistry()
    let policyEngine = PolicyEngine()
    let loopDetector = ToolLoopDetector()
    let hookPipeline = AgentHookPipeline()
    let toolRegistry = ToolRegistry(hookPipeline: hookPipeline)
    try await toolRegistry.registerCoreTools()

    let toolEngine = ToolExecutionEngine(
        registry: toolRegistry,
        policyEngine: policyEngine,
        loopDetector: loopDetector,
        hookPipeline: hookPipeline,
        sessionStore: store,
        fileEditGuard: fileEditGuard,
        planStore: planStore,
        processRegistry: processRegistry,
        redactor: redactor,
        configuration: ToolExecutionEngineConfiguration(maxConcurrentReadOnly: 4)
    )
    let contextEngine = ContextEngine(
        sessionStore: store,
        planStore: planStore,
        processRegistry: processRegistry,
        hookPipeline: hookPipeline,
        redactor: redactor
    )
    let llm = ScriptedTestLLMProvider()
    let orchestrator = AgentOrchestrator(
        sessionID: sessionID,
        runtime: runtime,
        llmProvider: llm,
        retryPolicy: LLMRetryPolicy(maxAttempts: 1, baseDelayMilliseconds: 10, maxDelayMilliseconds: 10, jitterFraction: 0),
        contextEngine: contextEngine,
        toolExecutionEngine: toolEngine,
        sessionStore: store,
        planStore: planStore,
        processRegistry: processRegistry,
        hookPipeline: hookPipeline,
        redactor: redactor
    )
    _ = try await orchestrator.syncFromStore()

    return OrchestratorFixture(
        tempDir: tempDir,
        sessionID: sessionID,
        runtime: runtime,
        store: store,
        processRegistry: processRegistry,
        redactor: redactor,
        llm: llm,
        orchestrator: orchestrator
    )
}

// MARK: - Stage 6 Verification Suite

@Suite("Stage 6 iOS Platform High-Availability & Diagnostics")
struct PlatformGovernanceAndDiagnosticsTests {
    @Test("PlatformCoordinator handles OS memory warnings passively (cache reclaim only) and refreshes kernel timestamp on foreground")
    func platformMemoryWarningReclaimsPassivelyAndForegroundRefreshesKernelBridge() async throws {
        let fixture = try await makeOrchestratorFixture()
        var cleanedUp = false
        defer { if !cleanedUp { try? FileManager.default.removeItem(at: fixture.tempDir) } }

        let telemetry = StubMemoryTelemetryProvider()
        let spyRuntime = BridgeSpyRuntime(wrapping: fixture.runtime)
        let coordinator = PlatformCoordinator(
            redactor: fixture.redactor,
            diagnosticsDirectory: fixture.tempDir.appendingPathComponent("diag", isDirectory: true),
            telemetryProvider: telemetry,
            backgroundTaskController: StubBackgroundTaskController(),
            notificationScheduler: RecordingNotificationScheduler(),
            networkDriver: StubNetworkPathDriver(),
            attachFatalSignalRecorder: false
        )
        await coordinator.attachRuntime(spyRuntime)
        await coordinator.registerOrchestrator(fixture.orchestrator)

        // 1. Honest Simulator unavailable telemetry (`availableBytes == nil`) reports `.unavailableOnHost` and nil ratio.
        telemetry.setSample(MemoryTelemetrySample(availableBytes: nil, physicalFootprintBytes: 120 * 1024 * 1024, thermalState: .nominal))
        let simSample = coordinator.sampleMemoryTelemetry()
        #expect(simSample.availability == .unavailableOnHost)
        #expect(simSample.headroomRatio == nil)

        // 2. Live telemetry computes headroom ratio cleanly.
        telemetry.setSample(MemoryTelemetrySample(availableBytes: 800 * 1024 * 1024, physicalFootprintBytes: 200 * 1024 * 1024, thermalState: .fair))
        let liveSample = coordinator.sampleMemoryTelemetry()
        #expect(liveSample.availability == .live)
        #expect(abs((liveSample.headroomRatio ?? 0) - 0.8) < 0.0001)

        // 3. Start a background process and an in-flight tool-executing turn, then deliver an OS memory warning.
        //    PlatformCoordinator MUST only reclaim rebuildable runtime caches — never kill processes or abort turns.
        await fixture.runtime.setHandler { _, _, _, _, _ in
            try await Task.sleep(for: .seconds(10))
            return (0, nil)
        }
        let bg = try await fixture.processRegistry.spawn(
            request: ExecRequest(executable: "/bin/sleep", arguments: ["10"]),
            commandSummary: "sleep 10",
            in: RuntimeSessionContext(sessionID: fixture.sessionID),
            runtime: fixture.runtime,
            redactor: fixture.redactor
        )
        #expect(bg.status.isRunning)

        fixture.llm.enqueue { _ in
            [
                .toolCallDelta(LLMToolCallDelta(index: 0, callID: "sleep_call", toolName: "shell_exec", argumentsDelta: #"{"command":"sleep 10"}"#)),
                .finishReason(.toolCalls),
            ]
        }
        let activeTurnTask = Task {
            try await fixture.orchestrator.runPrompt("Sleep briefly")
        }
        for await snap in fixture.orchestrator.subscribeState() {
            if case .executingTools = snap.phase { break }
        }

        await coordinator.handleOSMemoryWarning()

        #expect(await fixture.runtime.recordedMemoryReclaims().contains(.critical))
        #expect(await fixture.processRegistry.listAllProcesses(activeOnly: true).count == 1)
        if case .executingTools = fixture.orchestrator.currentSnapshot.phase {
            // Expected: active turn stays intact.
        } else {
            Issue.record("Expected active turn to remain executingTools after passive OS memory warning, got \(fixture.orchestrator.currentSnapshot.phase)")
        }
        #expect(coordinator.diagnostics.breadcrumbs.snapshot().contains { $0.category == .memory })

        // 4. Synchronous kernel timestamp refresh + foreground resume both trigger the bridge without stale-sampler lag.
        coordinator.refreshKernelMemoryStatusSynchronously()
        #expect(spyRuntime.syncRefreshCount == 1)
        await coordinator.handleSceneDidEnterBackground()
        await coordinator.handleSceneWillEnterForeground()
        #expect(spyRuntime.syncRefreshCount == 2)

        let metrics = await coordinator.readPrimaryKernelMetrics()
        #expect(metrics?.liveProcessCount == 3)
        #expect(metrics?.isMemoryBrakeActive == false)

        await fixture.orchestrator.cancelCurrentTurn(reason: "Test cleanup")
        _ = try? await activeTurnTask.value
        await fixture.processRegistry.terminateAll(gracePeriod: .milliseconds(50))

        cleanedUp = true
        await fixture.cleanup()
    }

    @Test("BackgroundLifecycleManager pauses active turn at step boundary, suspends runtime, and resumes seamlessly on foreground")
    func backgroundLifecyclePauseSuspendAndResume() async throws {
        let fixture = try await makeOrchestratorFixture()
        var cleanedUp = false
        defer { if !cleanedUp { try? FileManager.default.removeItem(at: fixture.tempDir) } }

        let taskController = StubBackgroundTaskController()
        let notifications = RecordingNotificationScheduler()
        let breadcrumbs = CrashBreadcrumbs(redactor: fixture.redactor)
        let lifecycle = BackgroundLifecycleManager(
            configuration: BackgroundLifecycleConfiguration(
                graceBufferBeforeExpiry: .seconds(5),
                maxGraceWaitDuration: .seconds(5),
                stepBoundaryWaitTimeout: .seconds(2),
                pollInterval: .milliseconds(20),
                notifyOnBackgroundPause: true
            ),
            taskController: taskController,
            notificationScheduler: notifications,
            breadcrumbs: breadcrumbs
        )
        await lifecycle.setRuntime(fixture.runtime)
        await lifecycle.setSessionStore(fixture.store)
        await lifecycle.registerOrchestrator(fixture.orchestrator)

        // Step 1 streams slowly enough that background entry triggers pause before Step 2 tool execution.
        let step1Gate = AsyncStream<Void>.makeStream()
        fixture.llm.enqueue { _ in
            for await _ in step1Gate.stream { break }
            return [
                .toolCallDelta(LLMToolCallDelta(index: 0, callID: "c_list", toolName: "fs_list", argumentsDelta: #"{"path":"/var/harness/workspace"}"#)),
                .finishReason(.toolCalls),
            ]
        }
        fixture.llm.enqueue { _ in
            [
                .textDelta("Resumed cleanly after background pause!"),
                .finishReason(.stop),
            ]
        }

        let turnTask = Task {
            try await fixture.orchestrator.runPrompt("Multi-step job")
        }

        for await snap in fixture.orchestrator.subscribeState() {
            if case .running = snap.phase { break }
        }

        // Enter background while Step 1 is executing, then simulate OS remaining time dropping below buffer.
        let entered = await lifecycle.handleDidEnterBackground()
        #expect(entered.state == .finishingInBackground)
        #expect(taskController.activeTaskCount == 1)

        // Release Step 1 response slightly after lowering remaining background time so orchestrator hits step boundary.
        taskController.setRemainingSeconds(2.0)
        Task {
            try? await Task.sleep(for: .milliseconds(30))
            step1Gate.continuation.yield(())
            step1Gate.continuation.finish()
        }

        await lifecycle.waitForBackgroundGraceCompletion()

        let suspendedSnap = lifecycle.currentSnapshot
        #expect(suspendedSnap.state == .suspendedInBackground)
        #expect(suspendedSnap.runtimeSuspended == true)
        #expect(suspendedSnap.pausedSessionIDs == [fixture.sessionID])
        #expect(await fixture.runtime.currentState == .suspended)
        #expect(taskController.activeTaskCount == 0)
        #expect(taskController.endedTaskCount == 1)
        #expect(await notifications.sent.count == 1)

        if case .paused = fixture.orchestrator.currentSnapshot.phase {
            // Expected paused at step boundary before tool batch execution.
        } else {
            Issue.record("Expected orchestrator paused at step boundary, got \(fixture.orchestrator.currentSnapshot.phase)")
        }

        // Return to foreground: runtime resumes, paused orchestrator resumes, turn converges naturally!
        let foregroundSnap = await lifecycle.handleWillEnterForeground()
        #expect(foregroundSnap.state == .foreground)
        #expect(foregroundSnap.lastResumeError == nil)
        #expect(await fixture.runtime.currentState == .ready)

        let summary = try await turnTask.value
        #expect(summary.finalText == "Resumed cleanly after background pause!")
        #expect(summary.stepsExecuted == 2)

        cleanedUp = true
        await fixture.cleanup()
    }

    @Test("BackgroundLifecycleManager surfaces runtime resume errors explicitly without swallowing")
    func backgroundLifecycleSurfacesResumeFailureExplicitly() async throws {
        let runtime = ResumeFailingRuntime()
        try await runtime.boot()

        let taskController = StubBackgroundTaskController()
        let redactor = try Redactor()
        let breadcrumbs = CrashBreadcrumbs(redactor: redactor)
        let lifecycle = BackgroundLifecycleManager(
            taskController: taskController,
            breadcrumbs: breadcrumbs
        )
        await lifecycle.setRuntime(runtime)

        let bgSnap = await lifecycle.handleDidEnterBackground()
        #expect(bgSnap.state == .suspendedInBackground)
        #expect(await runtime.currentState == .suspended)

        await runtime.setFailResume(true)
        let fgSnap = await lifecycle.handleWillEnterForeground()
        #expect(fgSnap.state == .foreground)
        #expect(fgSnap.lastResumeError?.contains("Simulated resume kernel failure") == true)
        #expect(breadcrumbs.snapshot().contains { $0.category == .lifecycle && $0.severity == .error })

        // Calling foreground again while already `.foreground` (e.g. `.inactive` -> `.active`) is a clean no-op.
        let resumeCountBefore = fgSnap.resumeCount
        let noopSnap = await lifecycle.handleWillEnterForeground()
        #expect(noopSnap.resumeCount == resumeCountBefore)
    }

    @Test("NetworkObserver debounces bursts, deduplicates unchanged paths, throttles with trailing delivery, and records errors")
    func networkObserverDebounceThrottleAndErrorHandling() async throws {
        let redactor = try Redactor()
        let breadcrumbs = CrashBreadcrumbs(redactor: redactor)
        let driver = StubNetworkPathDriver()
        let syncCounter = OSAllocatedUnfairLock<(count: Int, shouldFail: Bool)>(initialState: (0, false))

        let observer = NetworkObserver(
            configuration: NetworkObserverConfiguration(
                debounceInterval: .milliseconds(40),
                minimumSyncInterval: .milliseconds(120)
            ),
            driver: driver,
            breadcrumbs: breadcrumbs
        ) {
            let fail = syncCounter.withLock { state -> Bool in
                state.count += 1
                return state.shouldFail
            }
            if fail {
                return .failure(RuntimeError.ioFailure(operation: "sync_dns", path: "/etc/resolv.conf", reason: "mock errno -5"))
            }
            return .success(())
        }

        await observer.start()

        // 1. Burst of 3 rapid transitions within 40ms debounce window -> coalesces to 1 sync.
        await observer.handlePathUpdate(NetworkPathObservation(status: .satisfied, interfaceKinds: [.wifi], gatewayFingerprints: ["192.168.1.1"]))
        await observer.handlePathUpdate(NetworkPathObservation(status: .satisfied, interfaceKinds: [.wifi], gatewayFingerprints: ["192.168.1.2"]))
        await observer.handlePathUpdate(NetworkPathObservation(status: .satisfied, interfaceKinds: [.cellular], isExpensive: true, gatewayFingerprints: ["10.0.0.1"]))
        await observer.waitForPendingSync()

        #expect(syncCounter.withLock { $0.count } == 1)
        #expect(observer.currentSnapshot.dnsSyncSuccessCount == 1)
        #expect(observer.currentSnapshot.interfaceKinds == [.cellular])

        // 2. Identical fingerprint again -> deduplicated, zero extra sync.
        await observer.handlePathUpdate(NetworkPathObservation(status: .satisfied, interfaceKinds: [.cellular], isExpensive: true, gatewayFingerprints: ["10.0.0.1"]))
        await observer.waitForPendingSync()
        #expect(syncCounter.withLock { $0.count } == 1)

        // 3. Unsatisfied (offline) -> cancels pending work, does not trigger sync.
        await observer.handlePathUpdate(NetworkPathObservation(status: .unsatisfied, interfaceKinds: []))
        await observer.waitForPendingSync()
        #expect(syncCounter.withLock { $0.count } == 1)

        // 4. Reconnecting to the SAME cellular path after going offline still triggers DNS sync.
        await observer.handlePathUpdate(NetworkPathObservation(status: .satisfied, interfaceKinds: [.cellular], isExpensive: true, gatewayFingerprints: ["10.0.0.1"]))
        await observer.waitForPendingSync()
        #expect(syncCounter.withLock { $0.count } == 2)

        // 5. Distinct satisfied path within throttle window still delivers trailing sync after throttle elapses.
        await observer.handlePathUpdate(NetworkPathObservation(status: .satisfied, interfaceKinds: [.wifi], gatewayFingerprints: ["172.16.0.1"]))
        await observer.waitForPendingSync()
        #expect(syncCounter.withLock { $0.count } == 3)
        #expect(observer.currentSnapshot.dnsSyncSuccessCount == 3)

        // 5. Explicit error reporting (no silent swallowing).
        syncCounter.withLock { $0.shouldFail = true }
        _ = await observer.forceSyncDNS()
        #expect(observer.currentSnapshot.dnsSyncFailureCount == 1)
        #expect(observer.currentSnapshot.lastDNSSyncError?.contains("mock errno -5") == true)

        await observer.stop()
    }

    @Test("CrashBreadcrumbs redacts secrets, enforces ring bounds, persists JSONL, and rotates previous crash trail")
    func crashBreadcrumbsRedactionRingAndPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-crumbs-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let secret = "super_secret_token_987654321"
        let redactor = try Redactor(exactSecrets: [secret])

        do {
            let crumbs = CrashBreadcrumbs(
                capacity: 8,
                redactor: redactor,
                storageDirectory: tempDir
            )
            for i in 1...12 {
                crumbs.record(
                    category: .tool,
                    severity: .info,
                    message: "step \(i) token=\(secret) key=sk-1234567890abcdefghijklmnop",
                    metadata: ["auth": "Bearer \(secret)"]
                )
            }
            crumbs.recordKernelFatal("kernel panic near \(secret)")
            crumbs.flushJournal()

            let snap = crumbs.snapshot()
            #expect(snap.count == 8)
            #expect(snap.first?.sequence == 6)
            #expect(snap.last?.category == .kernelFatal)
            #expect(snap.last?.severity == .fatal)
            for entry in snap {
                #expect(!entry.message.contains(secret))
                #expect(!entry.message.contains("sk-1234567890abcdefghijklmnop"))
                #expect(entry.message.contains(Redactor.defaultPlaceholder))
                for val in entry.metadata.values {
                    #expect(!val.contains(secret))
                }
            }
        }

        // Re-opening rotates `breadcrumbs.jsonl` -> `breadcrumbs.previous.jsonl` and exposes redacted previous trail.
        let reloaded = CrashBreadcrumbs(
            capacity: 8,
            redactor: redactor,
            storageDirectory: tempDir
        )
        let previousTrail = try #require(reloaded.previousSessionTrail())
        #expect(previousTrail.contains("kernel_fatal"))
        #expect(!previousTrail.contains(secret))
        #expect(previousTrail.contains(Redactor.defaultPlaceholder))
    }

    @Test("HangDetector detects simulated main-thread hang on dedicated watchdog thread and records recovery")
    func hangDetectorDetectsAndResolvesHang() async throws {
        let redactor = try Redactor()
        let breadcrumbs = CrashBreadcrumbs(redactor: redactor)
        let perfTrace = PerfTrace()

        let probeControl = OSAllocatedUnfairLock<(blocked: Bool, pendingAcks: [@Sendable () -> Void])>(
            initialState: (false, [])
        )

        let detector = HangDetector(
            thresholdSeconds: 0.05,
            pollIntervalSeconds: 0.015,
            breadcrumbs: breadcrumbs,
            perfTrace: perfTrace,
            probe: { ack in
                let shouldBlock = probeControl.withLock { state -> Bool in
                    if state.blocked {
                        state.pendingAcks.append(ack)
                        return true
                    }
                    return false
                }
                if !shouldBlock {
                    ack()
                }
            },
            stackSampler: {
                ["#0 0x0000000100001000 MiniHarness`simulatedBlockedMain + 16"]
            }
        )

        detector.start()
        defer { detector.stop() }

        // Block main thread probe and wait until HangDetector flags an ongoing hang.
        probeControl.withLock { $0.blocked = true }

        var sawActiveHang = false
        for await snap in detector.subscribe() {
            if let active = snap.activeHang, active.isOngoing {
                #expect(active.sampledFrames.first?.contains("simulatedBlockedMain") == true)
                sawActiveHang = true
                break
            }
        }
        #expect(sawActiveHang)

        // Release blocked probe and verify hang resolves cleanly into `recentHangs`.
        let acksToRelease = probeControl.withLock { state -> [@Sendable () -> Void] in
            state.blocked = false
            let pending = state.pendingAcks
            state.pendingAcks.removeAll()
            return pending
        }
        for ack in acksToRelease {
            ack()
        }

        var sawResolvedHang = false
        for await snap in detector.subscribe() {
            if snap.activeHang == nil && snap.recentHangs.count == 1 {
                #expect(snap.totalHangCount == 1)
                #expect(snap.recentHangs[0].isOngoing == false)
                #expect(snap.recentHangs[0].resolvedAt != nil)
                sawResolvedHang = true
                break
            }
        }
        #expect(sawResolvedHang)
        #expect(breadcrumbs.snapshot().contains { $0.category == .hang && $0.severity == .warning })
        #expect(perfTrace.snapshot().summaries.contains { $0.category == .hangDetection && $0.count == 1 })
    }

    #if DEBUG
    @Test("DebugRPCServer enforces loopback Bearer auth, exposes KV-Cache/memory/breadcrumbs snapshots, and redacts secrets")
    func debugRPCServerAuthIntrospectionAndRedaction() async throws {
        let secret = "debug_rpc_secret_value_abc12345"
        let fixture = try await makeOrchestratorFixture(exactSecrets: [secret])
        var cleanedUp = false
        defer { if !cleanedUp { try? FileManager.default.removeItem(at: fixture.tempDir) } }

        // Run a turn with cached tokens so `orchestrator.snapshots` carries real KV-Cache hit telemetry.
        fixture.llm.enqueue { _ in
            [
                .textDelta("Hello from session"),
                .usage(TokenUsage(inputTokens: 1000, outputTokens: 40, cachedInputTokens: 750)),
                .finishReason(.stop),
            ]
        }
        _ = try await fixture.orchestrator.runPrompt("Ping")

        let coordinator = PlatformCoordinator(
            redactor: fixture.redactor,
            diagnosticsDirectory: fixture.tempDir.appendingPathComponent("diag", isDirectory: true),
            telemetryProvider: StubMemoryTelemetryProvider(),
            backgroundTaskController: StubBackgroundTaskController(),
            notificationScheduler: RecordingNotificationScheduler(),
            networkDriver: StubNetworkPathDriver(),
            attachFatalSignalRecorder: false,
            debugRPCToken: "test-debug-token-0123456789abcdef"
        )
        await coordinator.attachRuntime(fixture.runtime)
        await coordinator.registerOrchestrator(fixture.orchestrator)
        coordinator.diagnostics.breadcrumbs.record(
            category: .diagnostics,
            severity: .info,
            message: "Leak test \(secret)"
        )

        let server = try #require(coordinator.debugRPCServer)
        let port = try server.start(port: 0)
        defer { server.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/rpc"))

        func sendRPC(token: String?, method: String, path: String = "/rpc", httpMethod: String = "POST") async throws -> (Int, Data) {
            let targetURL = try #require(URL(string: "http://127.0.0.1:\(port)\(path)"))
            var request = URLRequest(url: targetURL)
            request.httpMethod = httpMethod
            if let token {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            if httpMethod == "POST" {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"\(method)\"}".utf8)
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            return (http.statusCode, data)
        }

        // 1. Missing/invalid Bearer token -> HTTP 401 + JSON-RPC -32001.
        let (unauthStatus, unauthData) = try await sendRPC(token: nil, method: "health.ping")
        #expect(unauthStatus == 401)
        #expect(String(decoding: unauthData, as: UTF8.self).contains("-32001"))

        let (wrongStatus, _) = try await sendRPC(token: "wrong-token-value-0000000000", method: "health.ping")
        #expect(wrongStatus == 401)

        // 2. Wrong method -> 405; wrong path -> 404.
        let (getStatus, _) = try await sendRPC(token: server.authToken, method: "health.ping", httpMethod: "GET")
        #expect(getStatus == 405)
        let (notFoundStatus, _) = try await sendRPC(token: server.authToken, method: "health.ping", path: "/other")
        #expect(notFoundStatus == 404)

        // 3. Authenticated `diagnostics.snapshot` returns orchestrator KV-Cache metrics & redacted breadcrumbs.
        let (okStatus, snapData) = try await sendRPC(token: server.authToken, method: "diagnostics.snapshot")
        #expect(okStatus == 200)
        let rawText = String(decoding: snapData, as: UTF8.self)
        #expect(!rawText.contains(secret))
        #expect(rawText.contains(Redactor.defaultPlaceholder))

        let decoded = try JSONDecoder().decode(JSONValue.self, from: snapData)
        func doubleValue(_ value: JSONValue?) -> Double? {
            switch value {
            case .number(let n): return n
            case .integer(let i): return Double(i)
            default: return nil
            }
        }
        guard case .object(let root) = decoded,
              case .object(let result) = root["result"],
              case .array(let orchestrators) = result["orchestrators"],
              case .object(let firstOrch) = orchestrators.first,
              let hitRate = doubleValue(firstOrch["tokenCacheHitRate"]),
              let stability = doubleValue(firstOrch["prefixStabilityRatio"]) else {
            Issue.record("Unexpected diagnostics.snapshot JSON shape: \(rawText)")
            cleanedUp = true
            await fixture.cleanup()
            return
        }
        #expect(abs(hitRate - 0.75) < 0.001)
        #expect(abs(stability - 1.0) < 0.001)

        // 4. Unknown method -> JSON-RPC -32601.
        let (unknownStatus, unknownData) = try await sendRPC(token: server.authToken, method: "nonexistent.method")
        #expect(unknownStatus == 200)
        #expect(String(decoding: unknownData, as: UTF8.self).contains("-32601"))
        _ = url

        cleanedUp = true
        await fixture.cleanup()
    }
    #endif
}
