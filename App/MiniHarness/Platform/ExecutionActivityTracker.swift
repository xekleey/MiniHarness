import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import os

// MARK: - Execution Activity Models

enum TrackedTaskKey: Hashable, Sendable {
    case agent(SessionID)
    case pureChat(PureChatID)

    var stableIdentifier: String {
        switch self {
        case .agent(let id):
            return "agent.\(id.uuidString)"
        case .pureChat(let id):
            return "pure.\(id.uuidString)"
        }
    }
}

struct ActiveTaskSnapshot: Sendable, Equatable {
    let key: TrackedTaskKey
    let title: String
    let statusLabel: String
    let startedAt: Date
    let lastUpdatedAt: Date
}

struct ExecutionActivitySummary: Sendable, Equatable {
    let activeTasks: [ActiveTaskSnapshot]
    let completedCountInRun: Int

    var activeCount: Int { activeTasks.count }
    var hasActiveTasks: Bool { !activeTasks.isEmpty }

    static let empty = ExecutionActivitySummary(activeTasks: [], completedCountInRun: 0)
}

// MARK: - ExecutionActivityTracker

/// Single source of truth aggregating execution state across all registered
/// `AgentOrchestrator` (Workspaces) and `PureChatEngine` (Chats) instances.
///
/// Drives:
/// - `IdleTimerLease` (foreground awake lock)
/// - `BackgroundAudioSpeechService` (user-facing TTS narration & background completion announcements)
/// - `ContinuedProcessingCoordinator` (iOS 26+ native `BGContinuedProcessingTask` background progress & Dynamic Island)
/// - `UserNotificationScheduler` (completion / failure / approval notifications when backgrounded)
actor ExecutionActivityTracker {
    let preferences: BackgroundSpeechPreferences
    private let idleTimerLease: IdleTimerLease?
    private let audioSpeechService: BackgroundAudioSpeechService?
    private let continuedCoordinator: ContinuedProcessingCoordinator?
    private let notificationScheduler: (any UserNotificationScheduler)?
    private let breadcrumbs: CrashBreadcrumbs?
    private nonisolated let broadcaster: StateBroadcaster<ExecutionActivitySummary>

    private var activeTasks: [TrackedTaskKey: ActiveTaskSnapshot] = [:]
    private var lastObservedExecuting: Set<TrackedTaskKey> = []
    private var lastAccumulatedAssistantText: [TrackedTaskKey: String] = [:]
    private var observerTasks: [TrackedTaskKey: Task<Void, Never>] = [:]
    private var completedCountInRun: Int = 0
    private var isAppInBackground: Bool = false
    private var onActivityChangedHandler: (@Sendable (Bool) -> Void)?
    private var preferencesObserverTask: Task<Void, Never>?

    init(
        preferences: BackgroundSpeechPreferences,
        idleTimerLease: IdleTimerLease? = nil,
        audioSpeechService: BackgroundAudioSpeechService? = nil,
        continuedCoordinator: ContinuedProcessingCoordinator? = nil,
        notificationScheduler: (any UserNotificationScheduler)? = nil,
        breadcrumbs: CrashBreadcrumbs? = nil
    ) {
        self.preferences = preferences
        self.idleTimerLease = idleTimerLease
        self.audioSpeechService = audioSpeechService
        self.continuedCoordinator = continuedCoordinator
        self.notificationScheduler = notificationScheduler
        self.breadcrumbs = breadcrumbs
        self.broadcaster = StateBroadcaster(initialState: .empty)

        Task {
            await self.startObservingPreferences()
        }
    }

    private func startObservingPreferences() {
        let stream = preferences.subscribe()
        preferencesObserverTask = Task { [weak self] in
            for await _ in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                await self.reapplyDerivedState()
            }
        }
    }

    deinit {
        preferencesObserverTask?.cancel()
        for task in observerTasks.values {
            task.cancel()
        }
    }

    nonisolated var currentSummary: ExecutionActivitySummary {
        broadcaster.currentState
    }

    nonisolated func subscribe() -> AsyncStream<ExecutionActivitySummary> {
        broadcaster.subscribe()
    }

    func setOnActivityChanged(_ handler: (@Sendable (Bool) -> Void)?) {
        onActivityChangedHandler = handler
    }

    // MARK: - Scene Visibility

    func setAppInBackground(_ inBackground: Bool) async {
        guard isAppInBackground != inBackground else { return }
        isAppInBackground = inBackground
        await audioSpeechService?.setAppInBackground(inBackground)
        await reapplyDerivedState()
    }

    // MARK: - Registration

    func registerDriver(_ driver: any AgentSessionDriver) async {
        let key = TrackedTaskKey.agent(driver.sessionID)
        observerTasks[key]?.cancel()

        await ingestOrchestratorSnapshot(driver.currentSnapshot)

        let stream = driver.subscribeState()
        observerTasks[key] = Task { [weak self] in
            for await snapshot in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                await self.ingestOrchestratorSnapshot(snapshot)
            }
        }
    }

    func unregisterDriver(sessionID: SessionID) async {
        let key = TrackedTaskKey.agent(sessionID)
        observerTasks.removeValue(forKey: key)?.cancel()
        await removeTask(for: key)
    }

    func registerOrchestrator(_ orchestrator: AgentOrchestrator) async {
        await registerDriver(orchestrator)
    }

    func unregisterOrchestrator(sessionID: SessionID) async {
        await unregisterDriver(sessionID: sessionID)
    }

    func registerPureChatEngine(_ engine: PureChatEngine) async {
        let key = TrackedTaskKey.pureChat(engine.chatID)
        observerTasks[key]?.cancel()

        await ingestPureChatSnapshot(engine.currentSnapshot)

        let stream = engine.subscribeState()
        observerTasks[key] = Task { [weak self] in
            for await snapshot in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                await self.ingestPureChatSnapshot(snapshot)
            }
        }
    }

    func unregisterPureChatEngine(chatID: PureChatID) async {
        let key = TrackedTaskKey.pureChat(chatID)
        observerTasks.removeValue(forKey: key)?.cancel()
        await removeTask(for: key)
    }

    // MARK: - Snapshot Ingestion (Internal for deterministic tests)

    func ingestOrchestratorSnapshot(_ snapshot: OrchestratorSnapshot) async {
        let key = TrackedTaskKey.agent(snapshot.sessionID)
        let title = Self.cleanTitle(snapshot.projection?.title, fallback: String(localized: "Agent Workspace"))
        if let streamed = snapshot.streaming?.accumulatedText, !streamed.isEmpty {
            lastAccumulatedAssistantText[key] = streamed
        }

        let wasExecuting = lastObservedExecuting.contains(key)
        let isExecutingNow = snapshot.hasActiveExecutionOrDrain

        switch snapshot.phase {
        case .running(_, let stepIndex):
            let status: String
            if let streaming = snapshot.streaming {
                if !streaming.accumulatedText.isEmpty {
                    status = String(localized: "Responding")
                } else if !streaming.accumulatedReasoning.isEmpty {
                    status = String(localized: "Thinking")
                } else {
                    status = stepIndex > 0
                        ? String(localized: "Step \(stepIndex + 1)")
                        : String(localized: "Thinking")
                }
            } else {
                status = String(localized: "Thinking")
            }
            upsertActive(key: key, title: title, status: status)
            lastObservedExecuting.insert(key)

        case .retrying(_, _, let retry):
            upsertActive(
                key: key,
                title: title,
                status: String(localized: "Retrying (\(retry.attempt)/\(retry.maxAttempts))…")
            )
            lastObservedExecuting.insert(key)

        case .executingTools:
            let toolName = snapshot.streaming?.activeToolCalls.last?.toolName
            let status = Self.toolStatusLabel(toolName)
            upsertActive(key: key, title: title, status: status)
            lastObservedExecuting.insert(key)

        case .stopping:
            upsertActive(key: key, title: title, status: String(localized: "Stopping…"))
            lastObservedExecuting.insert(key)

        case .idle:
            if isExecutingNow {
                upsertActive(key: key, title: title, status: String(localized: "Queued"))
                lastObservedExecuting.insert(key)
            } else if wasExecuting {
                lastObservedExecuting.remove(key)
                activeTasks.removeValue(forKey: key)
                completedCountInRun += 1
                let finalText = lastAccumulatedAssistantText.removeValue(forKey: key)
                    ?? snapshot.projection?.lastMessagePreview
                let messageID = snapshot.projection?.activeLeafID ?? UUID()
                await handleTerminalCompletion(
                    kind: .completed,
                    taskKey: key,
                    title: title,
                    messageID: messageID,
                    replyText: finalText
                )
            }

        case .failed(_, let failure):
            lastObservedExecuting.remove(key)
            activeTasks.removeValue(forKey: key)
            lastAccumulatedAssistantText.removeValue(forKey: key)
            if wasExecuting {
                await handleTerminalCompletion(
                    kind: .failed,
                    taskKey: key,
                    title: title,
                    messageID: nil,
                    replyText: failure.message
                )
            }
            await syncAfterMutation(completionSuccess: false)
            return

        case .paused:
            lastObservedExecuting.remove(key)
            activeTasks.removeValue(forKey: key)
            await syncAfterMutation(completionSuccess: false)
            return

        case .cancelled:
            lastObservedExecuting.remove(key)
            activeTasks.removeValue(forKey: key)
            lastAccumulatedAssistantText.removeValue(forKey: key)
            await syncAfterMutation(completionSuccess: false)
            return
        }

        await syncAfterMutation(completionSuccess: true)
    }

    func ingestPureChatSnapshot(_ snapshot: PureChatSnapshot) async {
        let key = TrackedTaskKey.pureChat(snapshot.chatID)
        let title = Self.cleanTitle(snapshot.summary?.title, fallback: String(localized: "Chat"))
        if let streamed = snapshot.streaming?.accumulatedText, !streamed.isEmpty {
            lastAccumulatedAssistantText[key] = streamed
        }

        let wasExecuting = lastObservedExecuting.contains(key)
        let isExecutingNow = snapshot.hasActiveExecutionOrDrain

        switch snapshot.phase {
        case .running:
            let status: String
            if let streaming = snapshot.streaming {
                if !streaming.accumulatedText.isEmpty {
                    status = String(localized: "Responding")
                } else if !streaming.accumulatedReasoning.isEmpty {
                    status = String(localized: "Thinking")
                } else {
                    status = String(localized: "Thinking")
                }
            } else {
                status = String(localized: "Thinking")
            }
            upsertActive(key: key, title: title, status: status)
            lastObservedExecuting.insert(key)

        case .retrying(_, let retry):
            upsertActive(
                key: key,
                title: title,
                status: String(localized: "Retrying (\(retry.attempt)/\(retry.maxAttempts))…")
            )
            lastObservedExecuting.insert(key)

        case .executingTools(_, _, let activeToolCalls):
            let toolName = activeToolCalls.last?.toolName
            upsertActive(
                key: key,
                title: title,
                status: Self.toolStatusLabel(toolName)
            )
            lastObservedExecuting.insert(key)

        case .stopping:
            upsertActive(key: key, title: title, status: String(localized: "Stopping…"))
            lastObservedExecuting.insert(key)

        case .idle:
            if isExecutingNow {
                upsertActive(key: key, title: title, status: String(localized: "Queued"))
                lastObservedExecuting.insert(key)
            } else if wasExecuting {
                lastObservedExecuting.remove(key)
                activeTasks.removeValue(forKey: key)
                completedCountInRun += 1
                let finalText = lastAccumulatedAssistantText.removeValue(forKey: key)
                    ?? snapshot.summary?.lastMessagePreview
                let messageID = snapshot.summary?.activeLeafID ?? UUID()
                await handleTerminalCompletion(
                    kind: .completed,
                    taskKey: key,
                    title: title,
                    messageID: messageID,
                    replyText: finalText
                )
            }

        case .failed(_, let failure):
            lastObservedExecuting.remove(key)
            activeTasks.removeValue(forKey: key)
            lastAccumulatedAssistantText.removeValue(forKey: key)
            if wasExecuting {
                await handleTerminalCompletion(
                    kind: .failed,
                    taskKey: key,
                    title: title,
                    messageID: nil,
                    replyText: failure.message
                )
            }
            await syncAfterMutation(completionSuccess: false)
            return

        case .cancelled:
            lastObservedExecuting.remove(key)
            activeTasks.removeValue(forKey: key)
            lastAccumulatedAssistantText.removeValue(forKey: key)
            await syncAfterMutation(completionSuccess: false)
            return
        }

        await syncAfterMutation(completionSuccess: true)
    }

    // MARK: - Coordination & Derived Outputs

    private func removeTask(for key: TrackedTaskKey) async {
        activeTasks.removeValue(forKey: key)
        lastObservedExecuting.remove(key)
        lastAccumulatedAssistantText.removeValue(forKey: key)
        await syncAfterMutation()
    }

    private func upsertActive(
        key: TrackedTaskKey,
        title: String,
        status: String
    ) {
        let now = Date()
        if activeTasks.isEmpty {
            completedCountInRun = 0
        }
        let started = activeTasks[key]?.startedAt ?? now
        activeTasks[key] = ActiveTaskSnapshot(
            key: key,
            title: title,
            statusLabel: status,
            startedAt: started,
            lastUpdatedAt: now
        )
    }

    private func handleTerminalCompletion(
        kind: TaskNotificationKind,
        taskKey: TrackedTaskKey,
        title: String,
        messageID: UUID?,
        replyText: String?
    ) async {
        // Auto-speak new completed replies regardless of foreground/background when user enabled it.
        if kind == .completed, let messageID, let replyText, !replyText.isEmpty {
            await audioSpeechService?.speakReplyIfAutoEnabled(messageID: messageID, rawText: replyText)
        }

        if isAppInBackground {
            await emitBackgroundEvent(
                kind: kind,
                taskKey: taskKey,
                title: title,
                messageID: messageID,
                replyText: replyText
            )
        }
    }

    private func emitBackgroundEvent(
        kind: TaskNotificationKind,
        taskKey: TrackedTaskKey,
        title: String,
        messageID: UUID?,
        replyText: String?
    ) async {
        let settings = preferences.current
        let privacy = settings.privacyModeEnabled

        let notifTitle: String
        let notifBody: String
        let speechAnnouncement: String

        switch kind {
        case .completed:
            notifTitle = privacy
                ? String(localized: "MiniHarness Task Completed")
                : String(localized: "\(title) Completed")
            if privacy {
                notifBody = String(localized: "Your task finished in the background. Open MiniHarness to review.")
                speechAnnouncement = String(localized: "MiniHarness task completed.")
            } else {
                let preview = SpeechTextSanitizer.sanitize(replyText ?? "", maxCharacters: 120)
                notifBody = preview.isEmpty
                    ? String(localized: "Your task finished in the background.")
                    : preview
                speechAnnouncement = String(localized: "\(title) completed.")
            }

        case .failed:
            notifTitle = privacy
                ? String(localized: "MiniHarness Task Failed")
                : String(localized: "\(title) Failed")
            notifBody = privacy
                ? String(localized: "Open MiniHarness to inspect the error.")
                : (replyText?.isEmpty == false ? replyText! : String(localized: "Open MiniHarness to inspect the error."))
            speechAnnouncement = privacy
                ? String(localized: "A MiniHarness task failed.")
                : String(localized: "\(title) failed.")

        case .paused:
            notifTitle = String(localized: "MiniHarness Task Paused Safely")
            notifBody = String(localized: "Your task paused cleanly at a checkpoint while in the background. Open MiniHarness to resume.")
            speechAnnouncement = String(localized: "MiniHarness task paused safely.")
        }

        if settings.taskNotificationsEnabled, let scheduler = notificationScheduler {
            _ = await scheduler.scheduleTaskNotification(
                kind: kind,
                title: notifTitle,
                body: notifBody,
                identifier: "dev.miniharness.task.\(kind.rawValue).\(taskKey.stableIdentifier).\(Int(Date().timeIntervalSince1970))"
            )
        }

        // Only play short event announcement when auto-speak did not already start reading the reply.
        if !(kind == .completed && settings.autoSpeakReplies && messageID != nil && (replyText?.isEmpty == false)) {
            await audioSpeechService?.announceBackgroundEventIfEnabled(speechAnnouncement)
        }
    }

    private func reapplyDerivedState() async {
        await syncAfterMutation()
    }

    private func syncAfterMutation(completionSuccess: Bool = true) async {
        let sortedTasks = activeTasks.values.sorted { lhs, rhs in
            lhs.lastUpdatedAt > rhs.lastUpdatedAt
        }
        let summary = ExecutionActivitySummary(
            activeTasks: sortedTasks,
            completedCountInRun: completedCountInRun
        )
        broadcaster.send(summary)

        let settings = preferences.current
        let hasActive = summary.hasActiveTasks

        // 1. Foreground IdleTimer lease
        if let lease = idleTimerLease {
            let shouldHold = hasActive && settings.keepScreenAwake && !isAppInBackground
            await MainActor.run {
                lease.set(.activeExecution, held: shouldHold)
            }
        }

        // 2. iOS 26+ BGContinuedProcessingTask (single native Lock Screen / Dynamic Island surface)
        let continuedCard = buildContinuedCard(from: summary, settings: settings)
        await continuedCoordinator?.updateExecutionState(
            hasActiveTasks: hasActive,
            isAppForeground: !isAppInBackground,
            card: continuedCard,
            completionSuccess: completionSuccess
        )

        if !hasActive {
            completedCountInRun = 0
        }

        // 3. Notify lifecycle manager & Focus Audio coordinator about busy/idle transitions
        onActivityChangedHandler?(hasActive)
    }

    private func buildContinuedCard(
        from summary: ExecutionActivitySummary,
        settings: BackgroundSpeechSettingsSnapshot
    ) -> ContinuedTaskCardText {
        guard let primary = summary.activeTasks.first else {
            return ContinuedTaskCardText(
                title: String(localized: "MiniHarness"),
                subtitle: String(localized: "Completed")
            )
        }
        if settings.privacyModeEnabled {
            let title = summary.activeCount > 1
                ? String(localized: "MiniHarness (\(summary.activeCount) tasks)")
                : String(localized: "MiniHarness Running")
            return ContinuedTaskCardText(
                title: title,
                subtitle: String(localized: "Working in background")
            )
        }
        let subtitle = summary.activeCount > 1
            ? String(localized: "\(summary.activeCount) active · \(primary.statusLabel)")
            : primary.statusLabel
        return ContinuedTaskCardText(title: primary.title, subtitle: subtitle)
    }

    // MARK: - Formatting Helpers

    private static func cleanTitle(_ raw: String?, fallback: String) -> String {
        let collapsed = (raw ?? "")
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? fallback : collapsed
    }

    private static func toolStatusLabel(_ toolName: String?) -> String {
        guard let raw = toolName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return String(localized: "Running Tool")
        }
        let lowered = raw.lowercased()
        if lowered.contains("shell") || lowered.contains("exec") || lowered.contains("process") {
            return String(localized: "Running Shell")
        }
        if lowered.contains("read") {
            return String(localized: "Reading Files")
        }
        if lowered.contains("write") || lowered.contains("edit") || lowered.contains("patch") {
            return String(localized: "Editing Files")
        }
        if lowered.contains("search") || lowered.contains("grep") || lowered.contains("find") {
            return String(localized: "Searching Code")
        }
        if lowered.contains("subagent") {
            return String(localized: "Running Subagent")
        }
        if lowered.contains("plan") {
            return String(localized: "Updating Plan")
        }
        return String(localized: "Running \(raw)")
    }
}
