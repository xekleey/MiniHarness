import AVFoundation
import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import os
import Testing
@testable import MiniHarness

// MARK: - Deterministic Test Doubles

@MainActor
private final class SpyIdleTimerApplier: IdleTimerApplying {
    var isIdleTimerDisabled: Bool = false
    private(set) var writeHistory: [Bool] = []

    var trackedDisabled: Bool {
        get { isIdleTimerDisabled }
        set {
            isIdleTimerDisabled = newValue
            writeHistory.append(newValue)
        }
    }
}

@MainActor
private final class RecordingIdleTimerApplier: IdleTimerApplying {
    private var value: Bool = false
    private(set) var setCount: Int = 0

    var isIdleTimerDisabled: Bool {
        get { value }
        set {
            value = newValue
            setCount += 1
        }
    }

    func simulateOSResetToFalse() {
        value = false
    }
}

private final class SpyAudioSessionBackend: AudioSessionBackend, @unchecked Sendable {
    struct State: Sendable {
        var configuredProfiles: [AudioSessionProfile] = []
        var activeCalls: [(active: Bool, notifyOthers: Bool)] = []
        var remainingFailures: Int = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func failNextActivations(_ count: Int) {
        lock.withLock { $0.remainingFailures = count }
    }

    var configuredProfiles: [AudioSessionProfile] {
        lock.withLock { $0.configuredProfiles }
    }

    var activeCalls: [(active: Bool, notifyOthers: Bool)] {
        lock.withLock { $0.activeCalls }
    }

    func configure(profile: AudioSessionProfile) throws {
        lock.withLock { $0.configuredProfiles.append(profile) }
    }

    func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws {
        try lock.withLock { state in
            if active && state.remainingFailures > 0 {
                state.remainingFailures -= 1
                throw NSError(domain: "SpyAudioSession", code: -1)
            }
            state.activeCalls.append((active, notifyOthersOnDeactivation))
        }
    }
}

private final class SpySpeechSynthesizer: SpeechSynthesizing, @unchecked Sendable {
    private let lock = NSLock()
    private var _isSpeaking = false
    private var _spokenTexts: [String] = []
    private var _stopCount = 0
    private var _onFinished: (@Sendable () -> Void)?

    var onFinished: (@Sendable () -> Void)? {
        get { lock.withLock { _onFinished } }
        set { lock.withLock { _onFinished = newValue } }
    }

    var isSpeaking: Bool { lock.withLock { _isSpeaking } }
    var spokenTexts: [String] { lock.withLock { _spokenTexts } }
    var stopCount: Int { lock.withLock { _stopCount } }

    func speak(text: String, voiceIdentifier: String?, rate: Float) {
        lock.withLock {
            _spokenTexts.append(text)
            _isSpeaking = true
        }
    }

    func stopImmediate() {
        lock.withLock {
            _stopCount += 1
            _isSpeaking = false
        }
    }

    func simulateFinish() {
        let cb: (@Sendable () -> Void)? = lock.withLock {
            _isSpeaking = false
            return _onFinished
        }
        cb?()
    }
}

private final class SpyContinuedTaskHandle: ContinuedTaskHandle, @unchecked Sendable {
    let identifier: String
    private let lock = NSLock()
    private var _updates: [(title: String, subtitle: String)] = []
    private var _completedResult: Bool?

    init(identifier: String) {
        self.identifier = identifier
    }

    var updates: [(title: String, subtitle: String)] { lock.withLock { _updates } }
    var completedResult: Bool? { lock.withLock { _completedResult } }

    func advanceProgress(title: String, subtitle: String) {
        lock.withLock { _updates.append((title, subtitle)) }
    }

    func complete(success: Bool) {
        lock.withLock { _completedResult = success }
    }
}

private final class SpyContinuedSchedulerBackend: ContinuedTaskSchedulerBackend, @unchecked Sendable {
    let isSupportedOnCurrentOS: Bool
    private let lock = NSLock()
    private var _submittedIDs: [String] = []
    private var _latestHandle: SpyContinuedTaskHandle?
    private var _latestOnExpired: (@Sendable (String) -> Void)?

    init(supported: Bool = true) {
        self.isSupportedOnCurrentOS = supported
    }

    var submittedIDs: [String] { lock.withLock { _submittedIDs } }
    var latestHandle: SpyContinuedTaskHandle? { lock.withLock { _latestHandle } }

    func submit(
        identifier: String,
        initialCard: ContinuedTaskCardText,
        onStarted: @escaping @Sendable (any ContinuedTaskHandle) -> Void,
        onExpired: @escaping @Sendable (String) -> Void
    ) -> Bool {
        let handle = SpyContinuedTaskHandle(identifier: identifier)
        lock.withLock {
            _submittedIDs.append(identifier)
            _latestHandle = handle
            _latestOnExpired = onExpired
        }
        onStarted(handle)
        return true
    }

    func simulateExpiration() {
        let (id, cb) = lock.withLock { (_latestHandle?.identifier, _latestOnExpired) }
        if let id {
            cb?(id)
        }
    }
}

private actor RecordingTaskNotificationScheduler: UserNotificationScheduler {
    struct Entry: Sendable, Equatable {
        let kind: TaskNotificationKind
        let title: String
        let body: String
        let identifier: String
    }

    private(set) var entries: [Entry] = []

    func scheduleTaskNotification(
        kind: TaskNotificationKind,
        title: String,
        body: String,
        identifier: String
    ) async -> NotificationDeliveryOutcome {
        entries.append(Entry(kind: kind, title: title, body: body, identifier: identifier))
        return .scheduled
    }

    func scheduleBackgroundPauseNotification(
        title: String,
        body: String,
        identifier: String
    ) async -> NotificationDeliveryOutcome {
        await scheduleTaskNotification(kind: .paused, title: title, body: body, identifier: identifier)
    }
}

private final class StubProtectionProvider: BackgroundProtectionProviding, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (continued: false, returnCount: 0, stopCount: 0))

    func setContinuedProtection(_ continued: Bool) {
        lock.withLock {
            $0.continued = continued
        }
    }

    var isContinuedProcessingRunning: Bool { lock.withLock { $0.continued } }
    var foregroundReturnCount: Int { lock.withLock { $0.returnCount } }
    var stopAfterIdleCount: Int { lock.withLock { $0.stopCount } }

    func handleDidReturnToForeground() async {
        lock.withLock { $0.returnCount += 1 }
    }

    func stopBackgroundProtectionAfterIdle(reason: String) async {
        lock.withLock {
            $0.continued = false
            $0.stopCount += 1
        }
    }
}

private final class StubBGTaskController: BackgroundTaskController, @unchecked Sendable {
    private struct State: Sendable {
        var nextID = 1
        var active: Set<Int> = []
        var totalBegan = 0
        var totalEnded = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var activeCount: Int { lock.withLock { $0.active.count } }
    var totalBegan: Int { lock.withLock { $0.totalBegan } }
    var totalEnded: Int { lock.withLock { $0.totalEnded } }

    func beginTask(name: String, expirationHandler: @escaping @Sendable () -> Void) async -> BackgroundTaskHandle? {
        lock.withLock { state in
            let id = state.nextID
            state.nextID += 1
            state.active.insert(id)
            state.totalBegan += 1
            return BackgroundTaskHandle(rawValue: id)
        }
    }

    func endTask(_ handle: BackgroundTaskHandle) async {
        lock.withLock { state in
            if state.active.remove(handle.rawValue) != nil {
                state.totalEnded += 1
            }
        }
    }

    func remainingBackgroundTimeSeconds() async -> TimeInterval? {
        30.0
    }
}

private final class HangingLLMProvider: LLMProvider, @unchecked Sendable {
    var providerID: String { "test.hanging" }
    var defaultModelID: String { "test-model" }
    var contextWindowTokens: Int { 128_000 }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                try? await Task.sleep(for: .seconds(60))
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

private func makeIsolatedPreferences() -> BackgroundSpeechPreferences {
    let suite = "dev.miniharness.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return BackgroundSpeechPreferences(defaults: defaults)
}

// MARK: - Test Suite

@Suite("Background Keep-Alive, Speech & Live Activity")
struct BackgroundKeepAliveAndSpeechTests {

    @Test("IdleTimerLease supports multiple independent owners and corrects OS resets on reapply")
    @MainActor
    func idleTimerLeaseMultiOwnerAndReapply() {
        let applier = RecordingIdleTimerApplier()
        let lease = IdleTimerLease(applier: applier)

        lease.set(.activeExecution, held: true)
        #expect(applier.isIdleTimerDisabled == true)
        #expect(applier.setCount == 1)

        // Second owner acquires — flag is already true, no redundant OS write.
        lease.set(.manualSpeech, held: true)
        #expect(applier.isIdleTimerDisabled == true)
        #expect(applier.setCount == 1)

        // Releasing one owner keeps the screen awake for the other.
        lease.set(.activeExecution, held: false)
        #expect(applier.isIdleTimerDisabled == true)

        // Simulate iOS resetting the flag in background; reapply restores it.
        applier.simulateOSResetToFalse()
        lease.reapply()
        #expect(applier.isIdleTimerDisabled == true)

        // Releasing the final owner turns it off.
        lease.set(.manualSpeech, held: false)
        #expect(applier.isIdleTimerDisabled == false)
    }

    @Test("AudioSessionCoordinator activates replyTTS and notifies others on deactivation")
    func audioSessionCoordinatorPriorityAndDeactivation() async {
        let backend = SpyAudioSessionBackend()
        let coordinator = AudioSessionCoordinator(backend: backend)

        #expect(await coordinator.begin(.replyTTS))
        #expect(backend.configuredProfiles.last == .replyTTS)
        #expect(coordinator.isSessionActive == true)

        // Ending replyTTS deactivates session with notifyOthersOnDeactivation.
        #expect(await coordinator.end(.replyTTS))
        #expect(coordinator.isSessionActive == false)
        #expect(backend.activeCalls.last?.active == false)
        #expect(backend.activeCalls.last?.notifyOthers == true)
    }

    @Test("SpeechTextSanitizer strips Markdown formatting, fenced code blocks, and raw URLs")
    func speechTextSanitizerCleansMarkdown() {
        let raw = """
        ## Summary
        - Check [the docs](https://example.com/docs) for **details**.
        ```swift
        let hidden = 42
        ```
        Visit https://example.com/raw for `inline` info.
        """
        let cleaned = SpeechTextSanitizer.sanitize(raw)
        #expect(cleaned.contains("Summary"))
        #expect(cleaned.contains("the docs"))
        #expect(cleaned.contains("details"))
        #expect(cleaned.contains("inline"))
        #expect(!cleaned.contains("```"))
        #expect(!cleaned.contains("hidden = 42"))
        #expect(!cleaned.contains("https://"))
        #expect(!cleaned.contains("**"))
    }

    @Test("BackgroundAudioSpeechService handles manual TTS, background announcements, and audio interruptions without silent keep-alive")
    func audioSpeechServiceNarrationAndInterruption() async throws {
        let prefs = makeIsolatedPreferences()
        let sessionBackend = SpyAudioSessionBackend()
        let coordinator = AudioSessionCoordinator(backend: sessionBackend)
        let synth = SpySpeechSynthesizer()

        let service = BackgroundAudioSpeechService(
            preferences: prefs,
            sessionCoordinator: coordinator,
            speechSynthesizer: synth,
            installSystemObservers: false
        )

        // Manual TTS toggles cleanly on and off.
        let msgID = UUID()
        await service.toggleSpeak(messageID: msgID, rawText: "**Hello** world")
        #expect(service.currentSnapshot.speakingMessageID == msgID)
        #expect(service.currentSnapshot.isSpeaking == true)
        #expect(synth.spokenTexts.last == "Hello world")
        await service.toggleSpeak(messageID: msgID, rawText: "**Hello** world")
        #expect(service.currentSnapshot.speakingMessageID == nil)
        #expect(service.currentSnapshot.isSpeaking == false)
        #expect(coordinator.isSessionActive == false)

        // Audio interruption cleanly stops active TTS and releases the audio session.
        await service.toggleSpeak(messageID: msgID, rawText: "Interruptible reply")
        #expect(service.currentSnapshot.isSpeaking == true)
        await service.handleAudioInterruption(type: .began, options: [])
        #expect(service.currentSnapshot.isSpeaking == false)
        #expect(coordinator.isSessionActive == false)

        // Background announcements speak only when app is backgrounded.
        await service.setAppInBackground(false)
        await service.announceBackgroundEventIfEnabled("Foreground ignored.")
        #expect(synth.spokenTexts.last != "Foreground ignored.")

        await service.setAppInBackground(true)
        await service.announceBackgroundEventIfEnabled("Task finished.")
        #expect(synth.spokenTexts.last == "Task finished.")
    }

    @Test("ContinuedProcessingCoordinator submits unique wildcard IDs in foreground and signals mid-run expiry")
    func continuedProcessingLifecycle() async throws {
        let prefs = makeIsolatedPreferences()
        #expect(prefs.current.backgroundExecutionEnabled == true)

        let backend = SpyContinuedSchedulerBackend(supported: true)
        let coordinator = ContinuedProcessingCoordinator(
            preferences: prefs,
            backend: backend,
            tickInterval: .milliseconds(40)
        )

        let expiredFlag = OSAllocatedUnfairLock(initialState: false)
        await coordinator.setOnExpiredMidRun {
            expiredFlag.withLock { $0 = true }
        }

        // Background submission must be ignored (iOS requires foreground submission).
        await coordinator.updateExecutionState(
            hasActiveTasks: true,
            isAppForeground: false,
            card: ContinuedTaskCardText(title: "Chat", subtitle: "Thinking")
        )
        #expect(backend.submittedIDs.isEmpty)

        // Foreground submission succeeds with unique prefix ID.
        await coordinator.updateExecutionState(
            hasActiveTasks: true,
            isAppForeground: true,
            card: ContinuedTaskCardText(title: "Chat", subtitle: "Thinking")
        )
        try await Task.sleep(for: .milliseconds(90))
        #expect(backend.submittedIDs.count == 1)
        #expect(backend.submittedIDs[0].hasPrefix(ContinuedProcessingCoordinator.identifierPrefix))
        #expect(coordinator.isRunning == true)
        #expect((backend.latestHandle?.updates.count ?? 0) >= 1)

        // Mid-run expiry invokes callback and clears running state.
        backend.simulateExpiration()
        try await Task.sleep(for: .milliseconds(40))
        #expect(coordinator.isRunning == false)
        #expect(expiredFlag.withLock { $0 } == true)
    }

    @Test("ExecutionActivityTracker aggregates Agent + PureChat tasks and honors Privacy Mode for notifications")
    func executionActivityTrackerAggregationAndPrivacy() async {
        let prefs = makeIsolatedPreferences()
        prefs.update {
            $0.privacyModeEnabled = true
            $0.taskNotificationsEnabled = true
        }
        let notifier = RecordingTaskNotificationScheduler()
        let tracker = ExecutionActivityTracker(
            preferences: prefs,
            notificationScheduler: notifier
        )

        let sessionID = SessionID()
        let chatID = PureChatID()
        let turnID = UUID()

        let agentProjection = SessionProjection(
            sessionID: sessionID,
            title: "Secret Project Alpha",
            createdAt: Date(),
            updatedAt: Date()
        )
        await tracker.ingestOrchestratorSnapshot(
            OrchestratorSnapshot(
                sessionID: sessionID,
                phase: .running(turnID: turnID, stepIndex: 0),
                projection: agentProjection
            )
        )
        await tracker.ingestPureChatSnapshot(
            PureChatSnapshot(
                chatID: chatID,
                phase: .running(turnID: UUID()),
                summary: PureChatSummary(
                    id: chatID,
                    title: "Private Note",
                    createdAt: Date(),
                    updatedAt: Date()
                )
            )
        )
        #expect(tracker.currentSummary.activeCount == 2)

        await tracker.setAppInBackground(true)

        // Completion in background triggers deduplicated notification without leaking title.
        await tracker.ingestOrchestratorSnapshot(
            OrchestratorSnapshot(
                sessionID: sessionID,
                phase: .idle,
                projection: agentProjection
            )
        )
        await tracker.ingestOrchestratorSnapshot(
            OrchestratorSnapshot(
                sessionID: sessionID,
                phase: .idle,
                projection: agentProjection
            )
        )

        let entries = await notifier.entries
        #expect(entries.count == 1)
        #expect(entries[0].kind == .completed)
        #expect(!entries[0].title.contains("Secret Project Alpha"))
        #expect(!entries[0].body.contains("Secret Project Alpha"))

        // A cancelled turn with a HELD queue (`isQueueHeld == true`) must NOT report as active execution.
        await tracker.ingestOrchestratorSnapshot(
            OrchestratorSnapshot(
                sessionID: sessionID,
                phase: .cancelled(turnID: turnID, reason: "User stopped"),
                queuedPrompts: [QueuedPrompt(text: "Held follow-up")],
                isQueueHeld: true,
                projection: agentProjection
            )
        )
        #expect(tracker.currentSummary.activeCount == 1) // Only the still-running pure chat remains active.
    }

    @Test("BackgroundLifecycleManager keeps active external ACP drivers alive during grace window and calls runtime.resume() on foreground")
    func lifecycleManagerProtectsExternalDriversAndResumesRuntimes() async throws {
        actor FakeExternalDriver: AgentSessionDriver {
            nonisolated let sessionID = SessionID()
            nonisolated let runtimeID = RuntimeID.defaultLocal
            nonisolated let driverID = AgentDriverID.acp(profileID: UUID())
            nonisolated let capabilities = AgentDriverCapabilities.externalACP
            private nonisolated let broadcaster: StateBroadcaster<OrchestratorSnapshot>
            private(set) var cancelCount = 0

            init(executing: Bool) {
                let sid = SessionID()
                let phase: OrchestratorPhase = executing
                    ? .running(turnID: UUID(), stepIndex: 1)
                    : .idle
                self.broadcaster = StateBroadcaster(
                    initialState: OrchestratorSnapshot(sessionID: sid, phase: phase)
                )
            }

            nonisolated var currentSnapshot: OrchestratorSnapshot { broadcaster.currentState }
            nonisolated func subscribeState(
                bufferingPolicy: AsyncStream<OrchestratorSnapshot>.Continuation.BufferingPolicy
            ) -> AsyncStream<OrchestratorSnapshot> {
                broadcaster.subscribe(bufferingPolicy: bufferingPolicy)
            }
            func syncFromStore() async throws -> OrchestratorSnapshot { currentSnapshot }
            func enqueuePrompt(_ text: String, attachments: [AttachmentDescriptor], mode: PromptDispatchMode) async throws -> UUID { UUID() }
            func runPrompt(_ text: String, attachments: [AttachmentDescriptor], mode: PromptDispatchMode) async throws -> TurnRunSummary {
                TurnRunSummary(
                    turnID: UUID(),
                    stepsExecuted: 0,
                    finalText: "",
                    finalReasoning: nil,
                    finalFinishReason: .stop,
                    staticPrefixFingerprints: [],
                    compactionEvents: [],
                    totalUsage: TokenUsage(inputTokens: 0, outputTokens: 0),
                    latestSequence: 0
                )
            }
            func promoteQueuedPromptToSteer(id: UUID) async -> Bool { false }
            func removeQueuedPrompt(id: UUID) async -> QueuedPrompt? { nil }
            func resumeQueuedPrompts() async {}
            func clearQueuedPrompts() async -> [QueuedPrompt] { [] }
            func cancelCurrentTurn(reason: String, clearQueue: Bool) async {
                cancelCount += 1
                broadcaster.send(OrchestratorSnapshot(sessionID: sessionID, phase: .cancelled(turnID: nil, reason: reason)))
            }
            func retryTurn(fromStatusEventID: UUID) async throws -> TurnRunSummary {
                try await runPrompt("", attachments: [], mode: .followUp)
            }
            func continueTurn(fromEventID: UUID) async throws -> TurnRunSummary {
                try await runPrompt("", attachments: [], mode: .followUp)
            }
            func disconnect() async {}
            func setWorkingDirectory(_ newDirectory: String) async throws -> OrchestratorSnapshot { currentSnapshot }
        }

        actor ResumeCountingRuntime: ExecutionRuntime {
            let inner = InMemoryMockRuntime()
            private(set) var resumeCount = 0
            private(set) var suspendCount = 0

            nonisolated var descriptor: RuntimeDescriptor { inner.descriptor }
            var currentState: RuntimeState { get async { await inner.currentState } }
            nonisolated func subscribeState() -> AsyncStream<RuntimeState> { inner.subscribeState() }
            func prepare() async throws { try await inner.prepare() }
            func boot() async throws { try await inner.boot() }
            func suspend() async {
                suspendCount += 1
                await inner.suspend()
            }
            func resume() async throws {
                resumeCount += 1
                try await inner.resume()
            }
            func shutdown() async { await inner.shutdown() }
            func reclaimMemory(urgency: MemoryUrgency) async { await inner.reclaimMemory(urgency: urgency) }
            func releaseSession(_ sessionID: SessionID) async { await inner.releaseSession(sessionID) }
            func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
                await inner.sessionStoragePaths(for: sessionID)
            }
            nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
                inner.fileSystem(for: context)
            }
            func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
                try await inner.spawn(request, in: context)
            }
        }

        let runtime = ResumeCountingRuntime()
        try await runtime.boot()
        let externalDriver = FakeExternalDriver(executing: true)

        let taskController = StubBGTaskController()
        let notifier = RecordingTaskNotificationScheduler()
        let manager = BackgroundLifecycleManager(
            configuration: BackgroundLifecycleConfiguration(
                graceBufferBeforeExpiry: .seconds(1),
                maxGraceWaitDuration: .seconds(5),
                pollInterval: .milliseconds(25)
            ),
            taskController: taskController,
            notificationScheduler: notifier,
            protectionProvider: nil
        )
        await manager.setRuntime(runtime)
        await manager.registerDriver(externalDriver)

        _ = await manager.handleDidEnterBackground()
        // Wait briefly: external driver must NOT be cancelled at 0ms while inside grace window.
        try await Task.sleep(for: .milliseconds(80))
        #expect(await externalDriver.cancelCount == 0)
        #expect(await runtime.suspendCount == 0)

        // Return to foreground: runtime.resume() must be called even when runtime was ready before backgrounding.
        _ = await manager.handleWillEnterForeground()
        #expect(await runtime.resumeCount >= 1)
    }

    @Test("BackgroundLifecycleManager keeps finite beginBackgroundTask mutually exclusive with protected background execution")
    func lifecycleManagerMutuallyExclusiveProtection() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-bg-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pureStore = try PureChatStore(databaseURL: tempDir.appendingPathComponent("pure.sqlite"))
        let chat = try await pureStore.createChat(title: "Long Chat")
        let pureEngine = PureChatEngine(
            chatID: chat.id,
            llmProvider: HangingLLMProvider(),
            store: pureStore,
            redactor: try Redactor()
        )
        _ = try await pureEngine.syncFromStore()

        let taskController = StubBGTaskController()
        let notifier = RecordingTaskNotificationScheduler()
        let protection = StubProtectionProvider()
        protection.setContinuedProtection(true)

        let runtime = InMemoryMockRuntime()
        try await runtime.prepare()
        try await runtime.boot()

        let lifecycle = BackgroundLifecycleManager(
            configuration: BackgroundLifecycleConfiguration(
                graceBufferBeforeExpiry: .milliseconds(50),
                maxGraceWaitDuration: .milliseconds(200),
                stepBoundaryWaitTimeout: .milliseconds(100),
                pollInterval: .milliseconds(20),
                notifyOnBackgroundPause: true
            ),
            taskController: taskController,
            notificationScheduler: notifier,
            protectionProvider: protection
        )
        await lifecycle.registerRuntime(runtime)
        await lifecycle.registerPureChatEngine(pureEngine)

        // Start a long-running PureChat turn.
        let turnTask = Task {
            try? await pureEngine.sendPrompt("Analyze this long text")
        }
        defer {
            turnTask.cancel()
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(pureEngine.currentSnapshot.phase.isExecuting == true)

        // 1. Enter background while protected -> transition task is ended immediately, runtime stays ready.
        let bgSnap = await lifecycle.handleDidEnterBackground()
        #expect(bgSnap.state == .runningInBackgroundProtected)
        #expect(taskController.activeCount == 0)
        #expect(await runtime.currentState == .ready)

        // 2. While continued processing is still active, a spurious loss signal keeps protection intact.
        let stillProtected = await lifecycle.handleBackgroundProtectionLost(reason: "Transient signal")
        #expect(stillProtected.state == .runningInBackgroundProtected)

        // 3. Continued processing expires -> cleanly suspend at checkpoint and notify.
        protection.setContinuedProtection(false)
        let suspended = await lifecycle.handleBackgroundProtectionLost(reason: "Continued processing expired")
        #expect(suspended.state == .suspendedInBackground)
        #expect(taskController.activeCount == 0)
        let notifs = await notifier.entries
        #expect(notifs.count == 1)
        #expect(notifs[0].kind == .paused)

        // 4. Foreground return resumes cleanly.
        let resumed = await lifecycle.handleWillEnterForeground()
        #expect(resumed.state == .foreground)
        #expect(protection.foregroundReturnCount == 1)
        await pureEngine.cancelCurrentTurn()
        turnTask.cancel()
        _ = await turnTask.value
    }

    @Test("AudioSessionCoordinator handles replyTTS interruption began/ended reactivation accurately")
    func audioSessionCoordinatorInterruptionLifecycle() async {
        let backend = SpyAudioSessionBackend()
        let coordinator = AudioSessionCoordinator(backend: backend, installSystemObservers: false)

        #expect(await coordinator.begin(.replyTTS))
        #expect(backend.configuredProfiles.last == .replyTTS)
        #expect(coordinator.isSessionActive == true)

        // Interruption began marks session inactive and emits .interruptionBegan.
        let eventStream = coordinator.subscribeSystemEvents()
        let collectTask = Task<[AudioSessionSystemEvent], Never> {
            var events: [AudioSessionSystemEvent] = []
            for await ev in eventStream {
                events.append(ev)
                if events.count == 2 { break }
            }
            return events
        }
        try? await Task.sleep(for: .milliseconds(20))

        await coordinator.handleSystemInterruption(type: .began, options: [])
        #expect(coordinator.isSessionActive == false)

        let priorActiveCalls = backend.activeCalls.count
        await coordinator.handleSystemInterruption(type: .ended, options: [.shouldResume])
        let events = await collectTask.value
        #expect(events == [.interruptionBegan, .interruptionEnded(shouldResume: true)])
        #expect(backend.activeCalls.count == priorActiveCalls + 1)
        #expect(backend.activeCalls.last?.active == true)
        #expect(coordinator.isSessionActive == true)

        #expect(await coordinator.end(.replyTTS))
        #expect(coordinator.isSessionActive == false)
        #expect(backend.activeCalls.last?.active == false)
        #expect(backend.activeCalls.last?.notifyOthers == true)
    }

    @Test("BackgroundLifecycleManager manages protected background execution leases and two-phase foreground resume")
    func lifecycleManagerProtectedExecutionLeaseAndTwoPhaseResume() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-bg-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let redactor = try Redactor()
        let sessionStore = try SessionStore(
            databaseURL: tempDir.appendingPathComponent("sessions.sqlite"),
            redactor: redactor
        )
        let microtermRuntime = StubBackgroundCapableRuntime()
        try await microtermRuntime.boot()
        await microtermRuntime.setCanContinueInBackground(false)

        let sessionID = SessionID()
        let session = try await sessionStore.createSession(
            id: sessionID,
            title: "Microterm Agent",
            activeRuntimeID: microtermRuntime.descriptor.id,
            workingDirectory: "/workspaces"
        )
        let layout = WorkspaceStorageLayout(baseDirectory: tempDir)
        let fileEditGuard = FileEditGuard(layout: layout)
        let planStore = PlanStore(sessionStore: sessionStore)
        let processRegistry = BackgroundProcessRegistry()
        let hookPipeline = AgentHookPipeline()
        let toolRegistry = ToolRegistry(hookPipeline: hookPipeline)
        let toolEngine = ToolExecutionEngine(
            registry: toolRegistry,
            policyEngine: PolicyEngine(),
            loopDetector: ToolLoopDetector(),
            hookPipeline: hookPipeline,
            sessionStore: sessionStore,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            redactor: redactor
        )
        let contextEngine = ContextEngine(
            sessionStore: sessionStore,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            redactor: redactor
        )
        let orchestrator = AgentOrchestrator(
            sessionID: session.id,
            runtime: microtermRuntime,
            llmProvider: HangingLLMProvider(),
            retryPolicy: LLMRetryPolicy(maxAttempts: 1, baseDelayMilliseconds: 10, maxDelayMilliseconds: 10, jitterFraction: 0),
            contextEngine: contextEngine,
            toolExecutionEngine: toolEngine,
            sessionStore: sessionStore,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            redactor: redactor
        )
        _ = try await orchestrator.syncFromStore()

        let taskController = StubBGTaskController()
        let notifier = RecordingTaskNotificationScheduler()
        let protection = StubProtectionProvider()
        protection.setContinuedProtection(true)

        let lifecycle = BackgroundLifecycleManager(
            configuration: BackgroundLifecycleConfiguration(
                graceBufferBeforeExpiry: .milliseconds(50),
                maxGraceWaitDuration: .milliseconds(200),
                stepBoundaryWaitTimeout: .milliseconds(80),
                pollInterval: .milliseconds(20),
                notifyOnBackgroundPause: true
            ),
            taskController: taskController,
            notificationScheduler: notifier,
            protectionProvider: protection
        )
        await lifecycle.registerRuntime(microtermRuntime)
        await lifecycle.registerOrchestrator(orchestrator)
        #expect(await microtermRuntime.isHostForegroundActive == true)

        let turnTask = Task {
            _ = try? await orchestrator.runPrompt("Run a long Microterm task")
        }
        defer { turnTask.cancel() }
        try await Task.sleep(for: .milliseconds(50))

        // 1. When runtime reports incapable of background continuation -> early flush & clean pause.
        let bgSnap = await lifecycle.handleDidEnterBackground()
        #expect(await microtermRuntime.isHostForegroundActive == false)
        #expect(await microtermRuntime.earlyFlushCount >= 1)
        #expect(await microtermRuntime.protectedLeaseBeginCount == 0)
        #expect(bgSnap.state == .suspendedInBackground)
        #expect(bgSnap.pausedSessionIDs.contains(session.id))

        // 2. Two-phase foreground return: Phase 1 prepares without resuming runtime yet;
        //    Phase 2 (didBecomeActive) flips host foreground active BEFORE calling resume().
        let phase1 = await lifecycle.prepareForForegroundReturn()
        #expect(phase1.state == .resuming)
        #expect(await microtermRuntime.isHostForegroundActive == false)
        #expect(await microtermRuntime.resumeCallCount == 0)

        let phase2 = await lifecycle.handleDidBecomeActive()
        #expect(phase2.state == .foreground)
        #expect(await microtermRuntime.isHostForegroundActive == true)
        #expect(await microtermRuntime.sawForegroundActiveDuringResume == true)
        #expect(await microtermRuntime.resumeCallCount == 1)
        #expect(phase2.lastResumeError == nil)

        // 3. With runtime background-capable (Microterm WebKit ProcessThrottler lease) + BGContinuedProcessingTask ->
        //    enters .runningInBackgroundProtected and starts the protected execution lease.
        protection.setContinuedProtection(true)
        await microtermRuntime.setCanContinueInBackground(true)
        try await Task.sleep(for: .milliseconds(40))
        let bgProtected = await lifecycle.handleDidEnterBackground()
        #expect(bgProtected.state == .runningInBackgroundProtected)
        #expect(await microtermRuntime.protectedLeaseBeginCount == 1)
        #expect(await microtermRuntime.isProtectedLeaseActive == true)

        // 4. When tasks become idle in background -> releases the protected execution lease immediately.
        await lifecycle.handleProtectedBackgroundTasksBecameIdle()
        #expect(await microtermRuntime.protectedLeaseEndCount >= 1)
        #expect(await microtermRuntime.isProtectedLeaseActive == false)

        // 5. Foreground return restores .foreground cleanly.
        let fgReturn = await lifecycle.handleWillEnterForeground()
        #expect(fgReturn.state == .foreground)

        await orchestrator.cancelCurrentTurn()
        turnTask.cancel()
        _ = await turnTask.value
    }
}

// MARK: - Background Capability Test Double

private actor StubBackgroundCapableRuntime: BackgroundExecutionCapabilityReporting {
    nonisolated let descriptor = RuntimeDescriptor(
        id: .localMicroterm,
        displayName: "Stub Microterm",
        architecture: "aarch64",
        osSummary: "Debian 13",
        shellDialect: .bash,
        capabilities: [.interactivePTY, .backgroundProcesses]
    )

    private nonisolated let broadcaster = StateBroadcaster<RuntimeState>(initialState: .uninitialized)
    private var continuable = true
    private(set) var earlyFlushCount = 0
    private(set) var resumeCallCount = 0
    private(set) var protectedLeaseBeginCount = 0
    private(set) var protectedLeaseEndCount = 0
    private(set) var isProtectedLeaseActive = false
    private(set) var isHostForegroundActive = false
    private(set) var sawForegroundActiveDuringResume = false

    var currentState: RuntimeState { broadcaster.currentState }
    nonisolated func subscribeState() -> AsyncStream<RuntimeState> { broadcaster.subscribe() }

    func setCanContinueInBackground(_ value: Bool) {
        continuable = value
    }

    var canContinueExecutingInBackground: Bool {
        broadcaster.currentState == .ready && continuable
    }

    func flushDurabilityForBackgroundEntry() async {
        earlyFlushCount += 1
    }

    func beginProtectedBackgroundExecution() async {
        protectedLeaseBeginCount += 1
        isProtectedLeaseActive = true
    }

    func endProtectedBackgroundExecution() async {
        if isProtectedLeaseActive {
            protectedLeaseEndCount += 1
            isProtectedLeaseActive = false
        }
    }

    func hostActivityDidChange(isForegroundActive: Bool) async {
        isHostForegroundActive = isForegroundActive
    }

    func prepare() async throws { broadcaster.send(.preparing(progress: 1.0)) }
    func boot() async throws { broadcaster.send(.ready) }
    func suspend() async {
        await endProtectedBackgroundExecution()
        broadcaster.send(.suspended)
    }
    func resume() async throws {
        await endProtectedBackgroundExecution()
        sawForegroundActiveDuringResume = isHostForegroundActive
        resumeCallCount += 1
        broadcaster.send(.ready)
    }
    func shutdown() async {
        await endProtectedBackgroundExecution()
        broadcaster.send(.stopped)
    }
    func reclaimMemory(urgency: MemoryUrgency) async {}

    func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
        throw RuntimeError.notReady(currentState: broadcaster.currentState)
    }

    nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
        InMemoryMockRuntime().fileSystem(for: context)
    }

    func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
        SessionStoragePaths.localDefault(for: sessionID)
    }

    func releaseSession(_ sessionID: SessionID) async {}
}
