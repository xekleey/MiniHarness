import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - Background Lifecycle Types

enum BackgroundLifecycleState: String, Sendable, Codable, Equatable, Hashable {
    case foreground
    case runningInBackgroundProtected = "running_in_background_protected"
    case finishingInBackground = "finishing_in_background"
    case suspending
    case suspendedInBackground = "suspended_in_background"
    case resuming
}

/// Abstracts long-lived background execution protection (iOS 26+ `BGContinuedProcessingTask`)
/// so `BackgroundLifecycleManager` keeps finite `beginBackgroundTask` strictly mutually exclusive
/// from long-lived background assertions.
protocol BackgroundProtectionProviding: Sendable {
    var isContinuedProcessingRunning: Bool { get }
    func handleDidReturnToForeground() async
    func stopBackgroundProtectionAfterIdle(reason: String) async
    func stopBackgroundProtectionOnSuspension(reason: String) async
}

extension BackgroundProtectionProviding {
    func stopBackgroundProtectionOnSuspension(reason: String) async {
        await stopBackgroundProtectionAfterIdle(reason: reason)
    }
}

struct BackgroundLifecycleConfiguration: Sendable, Equatable {
    /// Safety margin before iOS terminates the background task at which we trigger graceful pause & suspend.
    let graceBufferBeforeExpiry: Duration
    /// Upper bound on waiting in the background grace window when OS reports unbounded time (e.g. Simulator).
    let maxGraceWaitDuration: Duration
    /// Maximum time to wait for active orchestrators to settle at a step boundary before finalizing suspension.
    let stepBoundaryWaitTimeout: Duration
    /// Polling cadence for checking orchestrator completion and remaining background time.
    let pollInterval: Duration
    /// Whether to schedule a local notification when an active turn is paused at a background checkpoint.
    let notifyOnBackgroundPause: Bool

    static let `default` = BackgroundLifecycleConfiguration()

    init(
        graceBufferBeforeExpiry: Duration = .seconds(5),
        maxGraceWaitDuration: Duration = .seconds(25),
        stepBoundaryWaitTimeout: Duration = .seconds(3),
        pollInterval: Duration = .milliseconds(250),
        notifyOnBackgroundPause: Bool = true
    ) {
        self.graceBufferBeforeExpiry = max(.milliseconds(50), graceBufferBeforeExpiry)
        self.maxGraceWaitDuration = max(.milliseconds(100), maxGraceWaitDuration)
        self.stepBoundaryWaitTimeout = max(.milliseconds(50), stepBoundaryWaitTimeout)
        self.pollInterval = max(.milliseconds(20), pollInterval)
        self.notifyOnBackgroundPause = notifyOnBackgroundPause
    }
}

struct BackgroundLifecycleSnapshot: Sendable, Codable, Equatable {
    let state: BackgroundLifecycleState
    let pausedSessionIDs: [SessionID]
    let runtimeSuspended: Bool
    let lastBackgroundEnteredAt: Date?
    let lastSuspendedAt: Date?
    let lastResumedAt: Date?
    let lastSuspensionReason: String?
    let lastResumeError: String?
    let lastNotificationOutcome: NotificationDeliveryOutcome?
    let suspensionCount: Int
    let resumeCount: Int
}

private final class WeakLifecycleOrchestratorBox: @unchecked Sendable {
    weak var value: AgentOrchestrator?
    let sessionID: SessionID

    init(_ orchestrator: AgentOrchestrator) {
        self.value = orchestrator
        self.sessionID = orchestrator.sessionID
    }
}

private final class WeakLifecycleDriverBox: @unchecked Sendable {
    weak var value: (any AgentSessionDriver)?
    let sessionID: SessionID

    init(_ driver: any AgentSessionDriver) {
        self.value = driver
        self.sessionID = driver.sessionID
    }
}

private final class WeakLifecyclePureChatBox: @unchecked Sendable {
    weak var value: PureChatEngine?
    let chatID: PureChatID

    init(_ engine: PureChatEngine) {
        self.value = engine
        self.chatID = engine.chatID
    }
}

// MARK: - BackgroundLifecycleManager

/// Manages iOS foreground/background scene transitions (`ARCHITECTURE.md` §7.2):
/// 1. Requests a UIKit background task grace window when entering background during active turns.
/// 2. If active turns finish naturally within the grace window, flushes durability checkpoints and suspends cleanly.
/// 3. When remaining background time approaches expiry (or OS expiration fires), pauses active
///    `AgentOrchestrator` instances at a safe step boundary, persists SQLite WAL checkpoints,
///    suspends the underlying runtime, and schedules an optional local notification.
/// 4. On returning to foreground, resumes the runtime and seamlessly continues paused orchestrators.
actor BackgroundLifecycleManager {
    let configuration: BackgroundLifecycleConfiguration

    private let taskController: any BackgroundTaskController
    private let notificationScheduler: (any UserNotificationScheduler)?
    private let protectionProvider: (any BackgroundProtectionProviding)?
    private let hangDetector: HangDetector?
    private let breadcrumbs: CrashBreadcrumbs?
    private let perfTrace: PerfTrace?
    private nonisolated let broadcaster: StateBroadcaster<BackgroundLifecycleSnapshot>

    private final class WeakLifecycleRuntimeBox: @unchecked Sendable {
        private weak var weakObject: AnyObject?
        private let strongFallback: (any ExecutionRuntime)?

        init(_ runtime: any ExecutionRuntime) {
            if type(of: runtime) is AnyClass {
                self.weakObject = runtime as AnyObject
                self.strongFallback = nil
            } else {
                self.weakObject = nil
                self.strongFallback = runtime
            }
        }

        var value: (any ExecutionRuntime)? {
            if let strongFallback { return strongFallback }
            return weakObject as? any ExecutionRuntime
        }
    }

    private var runtimes: [RuntimeID: WeakLifecycleRuntimeBox] = [:]
    private var suspendedRuntimeIDs: Set<RuntimeID> = []
    private var backgroundedReadyRuntimeIDs: Set<RuntimeID> = []
    private var sessionStore: SessionStore?
    private var orchestrators: [SessionID: WeakLifecycleOrchestratorBox] = [:]
    private var externalDrivers: [SessionID: WeakLifecycleDriverBox] = [:]
    private var pureChatEngines: [PureChatID: WeakLifecyclePureChatBox] = [:]

    private var state: BackgroundLifecycleState = .foreground
    private var transitionEpoch: UInt64 = 0
    private var activeTaskHandle: BackgroundTaskHandle?
    private var graceMonitorTask: Task<Void, Never>?
    private var suspendedInEpoch: UInt64?
    private var pendingActivationResume: Bool = false

    private var pausedSessionIDs: [SessionID] = []
    private var runtimeSuspended: Bool = false
    private var lastBackgroundEnteredAt: Date?
    private var lastSuspendedAt: Date?
    private var lastResumedAt: Date?
    private var lastSuspensionReason: String?
    private var lastResumeError: String?
    private var lastNotificationOutcome: NotificationDeliveryOutcome?
    private var suspensionCount: Int = 0
    private var resumeCount: Int = 0

    init(
        configuration: BackgroundLifecycleConfiguration = .default,
        taskController: any BackgroundTaskController,
        notificationScheduler: (any UserNotificationScheduler)? = nil,
        protectionProvider: (any BackgroundProtectionProviding)? = nil,
        hangDetector: HangDetector? = nil,
        breadcrumbs: CrashBreadcrumbs? = nil,
        perfTrace: PerfTrace? = nil
    ) {
        self.configuration = configuration
        self.taskController = taskController
        self.notificationScheduler = notificationScheduler
        self.protectionProvider = protectionProvider
        self.hangDetector = hangDetector
        self.breadcrumbs = breadcrumbs
        self.perfTrace = perfTrace
        self.broadcaster = StateBroadcaster(
            initialState: BackgroundLifecycleSnapshot(
                state: .foreground,
                pausedSessionIDs: [],
                runtimeSuspended: false,
                lastBackgroundEnteredAt: nil,
                lastSuspendedAt: nil,
                lastResumedAt: nil,
                lastSuspensionReason: nil,
                lastResumeError: nil,
                lastNotificationOutcome: nil,
                suspensionCount: 0,
                resumeCount: 0
            )
        )
    }

    nonisolated var currentSnapshot: BackgroundLifecycleSnapshot {
        broadcaster.currentState
    }

    nonisolated func subscribe() -> AsyncStream<BackgroundLifecycleSnapshot> {
        broadcaster.subscribe()
    }

    // MARK: - Participant Registration

    func setRuntime(_ runtime: (any ExecutionRuntime)?) async {
        runtimes.removeAll()
        suspendedRuntimeIDs.removeAll()
        backgroundedReadyRuntimeIDs.removeAll()
        if let runtime {
            runtimes[runtime.descriptor.id] = WeakLifecycleRuntimeBox(runtime)
            if let reporter = runtime as? any BackgroundExecutionCapabilityReporting {
                await reporter.hostActivityDidChange(isForegroundActive: state == .foreground)
            }
        }
    }

    func registerRuntime(_ runtime: any ExecutionRuntime) async {
        runtimes = runtimes.filter { $0.value.value != nil }
        runtimes[runtime.descriptor.id] = WeakLifecycleRuntimeBox(runtime)
        if let reporter = runtime as? any BackgroundExecutionCapabilityReporting {
            await reporter.hostActivityDidChange(isForegroundActive: state == .foreground)
        }
    }

    func unregisterRuntime(_ runtimeID: RuntimeID) {
        runtimes.removeValue(forKey: runtimeID)
        suspendedRuntimeIDs.remove(runtimeID)
        backgroundedReadyRuntimeIDs.remove(runtimeID)
    }

    func setSessionStore(_ sessionStore: SessionStore?) {
        self.sessionStore = sessionStore
    }

    func registerDriver(_ driver: any AgentSessionDriver) {
        if let orchestrator = driver as? AgentOrchestrator {
            registerOrchestrator(orchestrator)
            return
        }
        pruneWeakParticipants()
        externalDrivers[driver.sessionID] = WeakLifecycleDriverBox(driver)
    }

    func unregisterDriver(sessionID: SessionID) {
        orchestrators.removeValue(forKey: sessionID)
        externalDrivers.removeValue(forKey: sessionID)
    }

    func registerOrchestrator(_ orchestrator: AgentOrchestrator) {
        pruneWeakParticipants()
        orchestrators[orchestrator.sessionID] = WeakLifecycleOrchestratorBox(orchestrator)
    }

    func unregisterOrchestrator(sessionID: SessionID) {
        orchestrators.removeValue(forKey: sessionID)
        externalDrivers.removeValue(forKey: sessionID)
    }

    func registerPureChatEngine(_ engine: PureChatEngine) {
        pruneWeakParticipants()
        pureChatEngines[engine.chatID] = WeakLifecyclePureChatBox(engine)
    }

    func unregisterPureChatEngine(chatID: PureChatID) {
        pureChatEngines.removeValue(forKey: chatID)
    }

    // MARK: - Scene Transition Handlers

    /// Called when the iOS scene enters `.background`.
    @discardableResult
    func handleDidEnterBackground() async -> BackgroundLifecycleSnapshot {
        guard state == .foreground || state == .resuming else {
            return publishSnapshot()
        }

        transitionEpoch &+= 1
        let epoch = transitionEpoch
        lastBackgroundEnteredAt = Date()
        lastResumeError = nil
        pausedSessionIDs.removeAll()
        runtimeSuspended = false
        hangDetector?.setMonitoringPaused(true)
        await notifyHostActivityChanged(isForegroundActive: false)

        breadcrumbs?.record(
            category: .lifecycle,
            severity: .info,
            message: "App entered background",
            metadata: ["epoch": "\(epoch)"]
        )

        let taskHandle = await taskController.beginTask(
            name: "dev.miniharness.background-grace"
        ) { [weak self] in
            guard let self else { return }
            Task {
                await self.handleBackgroundTaskExpiration(epoch: epoch)
            }
        }
        // Abort cleanly if foreground returned while `beginTask` was awaiting the MainActor.
        guard transitionEpoch == epoch else {
            if let taskHandle {
                await taskController.endTask(taskHandle)
            }
            return currentSnapshot
        }
        activeTaskHandle = taskHandle

        pruneWeakParticipants()
        backgroundedReadyRuntimeIDs.removeAll()
        for (runtimeID, box) in runtimes {
            guard let runtime = box.value else { continue }
            if await runtime.currentState.isReady {
                backgroundedReadyRuntimeIDs.insert(runtimeID)
            }
        }
        // Phase 0: Immediately flush durability (e.g., Microterm ext4 sync + metadata) during the
        // initial background entry window BEFORE WebContent throttling/suspension begins.
        await flushEarlyRuntimeDurabilityForBackground()
        guard transitionEpoch == epoch else {
            if let handle = activeTaskHandle {
                activeTaskHandle = nil
                await taskController.endTask(handle)
            }
            return currentSnapshot
        }
        let activeExecs = activeExecutingOrchestrators()
        let activeExternal = activeExecutingExternalDrivers()
        let activePureChats = activeExecutingPureChats()
        let hasActiveWork = !activeExecs.isEmpty || !activeExternal.isEmpty || !activePureChats.isEmpty

        if !hasActiveWork {
            // No running turns: persist checkpoints and suspend runtime immediately.
            await performSafeSuspension(
                reason: "Idle background transition",
                epoch: epoch,
                notifyUser: false
            )
            return publishSnapshot()
        }

        // Check long-lived background protection (iOS 26+ BGContinuedProcessingTask).
        // Partition active sessions by each driver's actual bound `runtimeID` capability so
        // Microterm sessions without Focus Audio pause cleanly instead of hanging in a frozen WebView,
        // while capable sessions (iSH, SSH, Pure Chat, or Microterm with Focus Audio) continue running.
        if let protectionProvider, protectionProvider.isContinuedProcessingRunning {
            var continuableExecs: [AgentOrchestrator] = []
            var unsupportedExecs: [AgentOrchestrator] = []
            for orchestrator in activeExecs {
                if await canRuntimeContinueInBackground(orchestrator.runtimeID) {
                    continuableExecs.append(orchestrator)
                } else {
                    unsupportedExecs.append(orchestrator)
                }
            }

            var continuableExternal: [any AgentSessionDriver] = []
            var unsupportedExternal: [any AgentSessionDriver] = []
            for driver in activeExternal {
                if await canRuntimeContinueInBackground(driver.runtimeID) {
                    continuableExternal.append(driver)
                } else {
                    unsupportedExternal.append(driver)
                }
            }

            let hasContinuableWork = !continuableExecs.isEmpty
                || !continuableExternal.isEmpty
                || !activePureChats.isEmpty

            if !hasContinuableWork {
                await performSafeSuspension(
                    reason: "Active runtime paused cleanly before background suspension",
                    epoch: epoch,
                    notifyUser: true
                )
                return publishSnapshot()
            }

            // Pause only the sessions bound to non-continuable runtimes (e.g., Microterm without Focus Audio).
            if !unsupportedExecs.isEmpty || !unsupportedExternal.isEmpty {
                var pausedAny = false
                for orchestrator in unsupportedExecs {
                    await orchestrator.pauseAtStepBoundary(
                        reason: "Paused cleanly at checkpoint before iOS background suspension"
                    )
                    let sid = orchestrator.sessionID
                    if !pausedSessionIDs.contains(sid) {
                        pausedSessionIDs.append(sid)
                    }
                    pausedAny = true
                }
                for driver in unsupportedExternal {
                    await driver.cancelCurrentTurn(
                        reason: "Stopped cleanly before iOS background suspension",
                        clearQueue: false
                    )
                    pausedAny = true
                }
                if !unsupportedExecs.isEmpty {
                    let timeout = configuration.stepBoundaryWaitTimeout
                    for orchestrator in unsupportedExecs {
                        _ = await orchestrator.waitUntilPausedOrIdle(timeout: timeout)
                    }
                }
                await flushAllDurabilityCheckpoints()
                if pausedAny && configuration.notifyOnBackgroundPause,
                   let scheduler = notificationScheduler {
                    lastNotificationOutcome = await scheduler.scheduleBackgroundPauseNotification(
                        title: String(localized: "MiniHarness Task Paused Safely"),
                        body: String(localized: "Your agent paused cleanly at a checkpoint while in the background. Open MiniHarness to resume."),
                        identifier: "dev.miniharness.background-pause.\(epoch)"
                    )
                }
            }

            guard transitionEpoch == epoch else {
                if let handle = activeTaskHandle {
                    activeTaskHandle = nil
                    await taskController.endTask(handle)
                }
                return currentSnapshot
            }
            if let handle = activeTaskHandle {
                activeTaskHandle = nil
                await taskController.endTask(handle)
            }
            state = .runningInBackgroundProtected
            await beginProtectedBackgroundExecutionForContinuableRuntimes()
            // Best-effort cache reclaim for continuable local runtimes (non-blocking relative to durability).
            Task { [weak self] in
                await self?.reclaimMemoryForBackgroundExecution(expectedEpoch: epoch)
            }
            breadcrumbs?.record(
                category: .lifecycle,
                severity: .info,
                message: "Continuing execution in background (continued=true, paused_unsupported=\(unsupportedExecs.count + unsupportedExternal.count))"
            )
            return publishSnapshot()
        }

        // No long-lived protection active: allow the finite grace window to finish or pause cleanly.
        state = .finishingInBackground
        publishSnapshot()

        let graceTask = Task { [weak self] in
            guard let self else { return }
            await self.runBackgroundGraceWindow(epoch: epoch)
        }
        graceMonitorTask = graceTask
        return currentSnapshot
    }

    /// Invoked when the active iOS 26+ continued processing task expires mid-run.
    /// Acquires a single finite background task and transitions smoothly into checkpoint-safe suspension.
    @discardableResult
    func handleBackgroundProtectionLost(reason: String = "Background execution protection lost") async -> BackgroundLifecycleSnapshot {
        guard state == .runningInBackgroundProtected else {
            return currentSnapshot
        }
        if let protectionProvider, protectionProvider.isContinuedProcessingRunning {
            breadcrumbs?.record(
                category: .lifecycle,
                severity: .info,
                message: "Background protection still active (\(reason))"
            )
            return currentSnapshot
        }

        let epoch = transitionEpoch
        pruneWeakParticipants()
        let hasActiveWork = !activeExecutingOrchestrators().isEmpty
            || !activeExecutingExternalDrivers().isEmpty
            || !activeExecutingPureChats().isEmpty

        if activeTaskHandle == nil {
            activeTaskHandle = await taskController.beginTask(
                name: "dev.miniharness.background-protection-fallback"
            ) { [weak self] in
                guard let self else { return }
                Task { await self.handleBackgroundTaskExpiration(epoch: epoch) }
            }
        }
        guard transitionEpoch == epoch else {
            if let handle = activeTaskHandle {
                activeTaskHandle = nil
                await taskController.endTask(handle)
            }
            return currentSnapshot
        }

        await performSafeSuspension(
            reason: reason,
            epoch: epoch,
            notifyUser: hasActiveWork
        )
        return publishSnapshot()
    }

    /// Called by `ExecutionActivityTracker` when all tasks finish while running in `.runningInBackgroundProtected`.
    /// Persists WAL durability checkpoints and releases any auxiliary background execution leases immediately.
    func handleProtectedBackgroundTasksBecameIdle() async {
        guard state == .runningInBackgroundProtected else { return }
        await endProtectedBackgroundExecutionForAllRuntimes()
        await flushAllDurabilityCheckpoints()
    }

    /// Phase 1 of two-phase foreground recovery (`sceneWillEnterForeground`):
    /// Cancels pending background grace/suspension work and releases any finite background task
    /// before the active `UIWindow` and `WKWebView` are re-attached in `sceneDidBecomeActive`.
    @discardableResult
    func prepareForForegroundReturn() async -> BackgroundLifecycleSnapshot {
        guard state != .foreground else {
            return currentSnapshot
        }

        transitionEpoch &+= 1
        graceMonitorTask?.cancel()
        graceMonitorTask = nil
        await endProtectedBackgroundExecutionForAllRuntimes()

        if let handle = activeTaskHandle {
            activeTaskHandle = nil
            await taskController.endTask(handle)
        }

        await protectionProvider?.handleDidReturnToForeground()
        pendingActivationResume = true
        state = .resuming
        return publishSnapshot()
    }

    /// Phase 2 of two-phase foreground recovery (`sceneDidBecomeActive`):
    /// Resumes backgrounded/suspended runtimes after the `UIWindow` is active and only resumes
    /// paused orchestrators whose bound runtime confirmed `.ready` without resume errors.
    @discardableResult
    func handleDidBecomeActive() async -> BackgroundLifecycleSnapshot {
        guard pendingActivationResume || state != .foreground else {
            return currentSnapshot
        }
        pendingActivationResume = false
        return await performForegroundResume()
    }

    /// Combined single-phase foreground entry (used by deterministic tests and single-hook callers).
    /// No-op if already `.foreground` (e.g. `.inactive` -> `.active` from Control Center / FaceID).
    @discardableResult
    func handleWillEnterForeground() async -> BackgroundLifecycleSnapshot {
        guard state != .foreground || pendingActivationResume else {
            return currentSnapshot
        }
        _ = await prepareForForegroundReturn()
        return await handleDidBecomeActive()
    }

    private func performForegroundResume() async -> BackgroundLifecycleSnapshot {
        let runtimeCurrentlySuspended = await isAnyRuntimeSuspended()
        let previouslySuspendedIDs = suspendedRuntimeIDs
        let previouslyBackgroundedIDs = backgroundedReadyRuntimeIDs
        let shouldResumeRuntime = runtimeSuspended
            || runtimeCurrentlySuspended
            || !previouslySuspendedIDs.isEmpty
            || !previouslyBackgroundedIDs.isEmpty
        let sessionsToResume = pausedSessionIDs
        pausedSessionIDs.removeAll()
        suspendedRuntimeIDs.removeAll()
        backgroundedReadyRuntimeIDs.removeAll()
        runtimeSuspended = false

        state = .resuming
        publishSnapshot()
        await notifyHostActivityChanged(isForegroundActive: true)

        lastResumeError = nil
        var failedRuntimeIDs: Set<RuntimeID> = []
        if shouldResumeRuntime {
            var errors: [String] = []
            runtimes = runtimes.filter { $0.value.value != nil }
            for (runtimeID, box) in runtimes {
                guard let runtime = box.value else { continue }
                if let trackable = runtime as? any RuntimeStopReasonTrackable,
                   let stopReason = await trackable.lastStopReason,
                   stopReason == .userRequested || stopReason == .switching || stopReason == .reset {
                    // Never resurrect a runtime that was explicitly stopped by the user, switched out, or reset.
                    continue
                }
                let isSuspendedNow = await runtime.currentState == .suspended
                guard previouslySuspendedIDs.contains(runtimeID)
                    || previouslyBackgroundedIDs.contains(runtimeID)
                    || isSuspendedNow else {
                    continue
                }
                do {
                    try await runtime.resume()
                    let postState = await runtime.currentState
                    if !postState.isReady {
                        failedRuntimeIDs.insert(runtimeID)
                        errors.append("\(runtimeID.rawValue): runtime state is \(postState) after resume")
                    }
                } catch {
                    failedRuntimeIDs.insert(runtimeID)
                    errors.append("\(runtimeID.rawValue): \(error.localizedDescription)")
                    breadcrumbs?.record(
                        category: .lifecycle,
                        severity: .error,
                        message: "Runtime '\(runtimeID.rawValue)' failed to resume on foreground return: \(error.localizedDescription)"
                    )
                }
            }
            if !errors.isEmpty {
                // Never swallow runtime resume failure silently: surface explicitly in snapshot & breadcrumbs.
                lastResumeError = errors.joined(separator: "; ")
            }
        }

        pruneWeakParticipants()
        var resumedCount = 0
        for sessionID in sessionsToResume {
            guard let orchestrator = orchestrators[sessionID]?.value else { continue }
            let boundRuntimeID = orchestrator.runtimeID
            if failedRuntimeIDs.contains(boundRuntimeID) {
                continue
            }
            if let boundRuntime = runtimes[boundRuntimeID]?.value,
               !(await boundRuntime.currentState.isReady) {
                continue
            }
            await orchestrator.resume()
            resumedCount += 1
        }

        lastResumedAt = Date()
        resumeCount += 1
        state = .foreground
        hangDetector?.setMonitoringPaused(false)

        breadcrumbs?.record(
            category: .lifecycle,
            severity: lastResumeError == nil ? .info : .warning,
            message: "App returned to foreground",
            metadata: [
                "resumed_sessions": "\(resumedCount)",
                "runtime_resumed": shouldResumeRuntime ? "true" : "false",
            ]
        )

        return publishSnapshot()
    }

    /// Awaits completion of any active background grace monitor task (useful in deterministic tests).
    func waitForBackgroundGraceCompletion() async {
        if let task = graceMonitorTask {
            await task.value
        }
    }

    // MARK: - Grace Window & Safe Suspension

    private func runBackgroundGraceWindow(epoch: UInt64) async {
        let startInstant = ContinuousClock.now
        let bufferSeconds = Self.durationToSeconds(configuration.graceBufferBeforeExpiry)

        while !Task.isCancelled && transitionEpoch == epoch && suspendedInEpoch != epoch {
            pruneWeakParticipants()
            if activeExecutingOrchestrators().isEmpty
                && activeExecutingExternalDrivers().isEmpty
                && activeExecutingPureChats().isEmpty {
                await performSafeSuspension(
                    reason: "Active turn finished within background grace window",
                    epoch: epoch,
                    notifyUser: false
                )
                return
            }

            let elapsed = startInstant.duration(to: ContinuousClock.now)
            if elapsed >= configuration.maxGraceWaitDuration {
                await performSafeSuspension(
                    reason: "Background grace window elapsed",
                    epoch: epoch,
                    notifyUser: true
                )
                return
            }

            if let remainingSeconds = await taskController.remainingBackgroundTimeSeconds(),
               remainingSeconds <= bufferSeconds {
                await performSafeSuspension(
                    reason: String(format: "Background time remaining low (%.1fs)", remainingSeconds),
                    epoch: epoch,
                    notifyUser: true
                )
                return
            }

            do {
                try await Task.sleep(for: configuration.pollInterval)
            } catch {
                return
            }
        }
    }

    private func handleBackgroundTaskExpiration(epoch: UInt64) async {
        guard transitionEpoch == epoch, suspendedInEpoch != epoch else { return }
        graceMonitorTask?.cancel()
        graceMonitorTask = nil
        await performSafeSuspension(
            reason: "iOS background task expiration handler triggered",
            epoch: epoch,
            notifyUser: true
        )
    }

    private func performSafeSuspension(
        reason: String,
        epoch: UInt64,
        notifyUser: Bool
    ) async {
        guard transitionEpoch == epoch, suspendedInEpoch != epoch else { return }
        suspendedInEpoch = epoch
        state = .suspending
        lastSuspensionReason = reason
        publishSnapshot()

        let perfToken = perfTrace?.beginSpan(category: .backgroundSuspend, name: "safe_suspend")

        pruneWeakParticipants()
        let executing = activeExecutingOrchestrators()
        let executingExternal = activeExecutingExternalDrivers()
        let executingPureChats = activeExecutingPureChats()
        var newlyPaused: [SessionID] = []

        // 1. Request step-boundary pause on every executing orchestrator and record IDs immediately
        //    so a concurrent foreground return during `waitUntilPausedOrIdle` always resumes them.
        for orchestrator in executing {
            await orchestrator.pauseAtStepBoundary(
                reason: "Paused cleanly at checkpoint before iOS background suspension"
            )
            let sid = orchestrator.sessionID
            newlyPaused.append(sid)
            if !pausedSessionIDs.contains(sid) {
                pausedSessionIDs.append(sid)
            }
        }
        for driver in executingExternal {
            await driver.cancelCurrentTurn(
                reason: "Stopped cleanly before iOS background suspension",
                clearQueue: false
            )
        }

        // 2. Give executing orchestrators a bounded window to reach a clean step boundary.
        if !executing.isEmpty {
            let timeout = configuration.stepBoundaryWaitTimeout
            for orchestrator in executing {
                _ = await orchestrator.waitUntilPausedOrIdle(timeout: timeout)
            }
        }

        // Abort if foreground returned while we were waiting at step boundaries.
        guard transitionEpoch == epoch else {
            if let perfToken { perfTrace?.endSpan(perfToken, outcome: .cancelled) }
            return
        }

        // 3. Flush SQLite WAL durability checkpoints (Agent sessions + Pure Chats) and release auxiliary leases.
        await endProtectedBackgroundExecutionForAllRuntimes()
        await flushAllDurabilityCheckpoints()

        // Ensure any remaining continued processing assertion is cleanly released on suspension.
        let hadInterruptedWork = !newlyPaused.isEmpty || !executingExternal.isEmpty || !executingPureChats.isEmpty
        if hadInterruptedWork {
            await protectionProvider?.stopBackgroundProtectionOnSuspension(reason: reason)
        } else {
            await protectionProvider?.stopBackgroundProtectionAfterIdle(reason: reason)
        }

        // 4. Suspend every ready runtime and record it so foreground return always invokes `resume()`.
        suspendedRuntimeIDs.removeAll()
        backgroundedReadyRuntimeIDs.removeAll()
        runtimes = runtimes.filter { $0.value.value != nil }
        for (runtimeID, box) in runtimes {
            guard let runtime = box.value else { continue }
            let currentRuntimeState = await runtime.currentState
            if currentRuntimeState == .ready {
                await runtime.suspend()
                backgroundedReadyRuntimeIDs.insert(runtimeID)
                if await runtime.currentState == .suspended {
                    suspendedRuntimeIDs.insert(runtimeID)
                }
            }
        }
        runtimeSuspended = !suspendedRuntimeIDs.isEmpty

        pausedSessionIDs = newlyPaused
        lastSuspendedAt = Date()
        suspensionCount += 1

        // 5. Optionally schedule a local notification when an active task was paused/stopped mid-run.
        let hadActiveWorkToPause = !newlyPaused.isEmpty || !executingExternal.isEmpty || !executingPureChats.isEmpty
        if notifyUser && configuration.notifyOnBackgroundPause && hadActiveWorkToPause,
           let scheduler = notificationScheduler {
            lastNotificationOutcome = await scheduler.scheduleBackgroundPauseNotification(
                title: String(localized: "MiniHarness Task Paused Safely"),
                body: String(localized: "Your agent paused cleanly at a checkpoint while in the background. Open MiniHarness to resume."),
                identifier: "dev.miniharness.background-pause.\(epoch)"
            )
        } else {
            lastNotificationOutcome = nil
        }

        // 6. Release the UIKit background task handle cleanly before iOS expiration.
        if let handle = activeTaskHandle {
            activeTaskHandle = nil
            await taskController.endTask(handle)
        }

        state = .suspendedInBackground
        if let perfToken { perfTrace?.endSpan(perfToken, outcome: .ok) }

        breadcrumbs?.record(
            category: .lifecycle,
            severity: .info,
            message: "Background suspension complete: \(reason)",
            metadata: [
                "paused_sessions": "\(newlyPaused.count)",
                "runtime_suspended": runtimeSuspended ? "true" : "false",
            ]
        )

        publishSnapshot()
    }

    // MARK: - Helpers

    private func pruneWeakParticipants() {
        orchestrators = orchestrators.filter { $0.value.value != nil }
        externalDrivers = externalDrivers.filter { $0.value.value != nil }
        pureChatEngines = pureChatEngines.filter { $0.value.value != nil }
    }

    private func activeExecutingOrchestrators() -> [AgentOrchestrator] {
        orchestrators.values.compactMap { box -> AgentOrchestrator? in
            guard let orchestrator = box.value else { return nil }
            return orchestrator.currentSnapshot.hasActiveExecutionOrDrain ? orchestrator : nil
        }
    }

    private func activeExecutingExternalDrivers() -> [any AgentSessionDriver] {
        externalDrivers.values.compactMap { box -> (any AgentSessionDriver)? in
            guard let driver = box.value else { return nil }
            return driver.currentSnapshot.hasActiveExecutionOrDrain ? driver : nil
        }
    }

    private func activeExecutingPureChats() -> [PureChatEngine] {
        pureChatEngines.values.compactMap { box -> PureChatEngine? in
            guard let engine = box.value else { return nil }
            return engine.currentSnapshot.hasActiveExecutionOrDrain ? engine : nil
        }
    }

    private func flushAllDurabilityCheckpoints() async {
        pruneWeakParticipants()
        for box in orchestrators.values {
            if let orchestrator = box.value {
                do {
                    try await orchestrator.flushDurabilityCheckpoint()
                } catch {
                    breadcrumbs?.record(
                        category: .lifecycle,
                        severity: .error,
                        message: "Failed to flush orchestrator checkpoint: \(error.localizedDescription)",
                        metadata: ["session_id": orchestrator.sessionID.uuidString]
                    )
                }
            }
        }
        for box in pureChatEngines.values {
            if let engine = box.value {
                do {
                    try await engine.flushDurabilityCheckpoint()
                } catch {
                    breadcrumbs?.record(
                        category: .lifecycle,
                        severity: .error,
                        message: "Failed to flush PureChat checkpoint: \(error.localizedDescription)",
                        metadata: ["chat_id": engine.chatID.uuidString]
                    )
                }
            }
        }
        if let sessionStore {
            do {
                try await sessionStore.checkpointWAL()
            } catch {
                breadcrumbs?.record(
                    category: .lifecycle,
                    severity: .error,
                    message: "Failed to flush SessionStore WAL checkpoint: \(error.localizedDescription)"
                )
            }
        }
    }

    private func canRuntimeContinueInBackground(_ runtimeID: RuntimeID) async -> Bool {
        guard let runtime = runtimes[runtimeID]?.value else {
            return true
        }
        if let reporter = runtime as? any BackgroundExecutionCapabilityReporting {
            return await reporter.canContinueExecutingInBackground
        }
        return true
    }

    private func flushEarlyRuntimeDurabilityForBackground() async {
        runtimes = runtimes.filter { $0.value.value != nil }
        for box in runtimes.values {
            guard let runtime = box.value,
                  let reporter = runtime as? any BackgroundExecutionCapabilityReporting else {
                continue
            }
            if await runtime.currentState == .ready {
                await reporter.flushDurabilityForBackgroundEntry()
            }
        }
    }

    private func beginProtectedBackgroundExecutionForContinuableRuntimes() async {
        runtimes = runtimes.filter { $0.value.value != nil }
        for box in runtimes.values {
            guard let runtime = box.value,
                  let reporter = runtime as? any BackgroundExecutionCapabilityReporting else {
                continue
            }
            if await runtime.currentState == .ready,
               await reporter.canContinueExecutingInBackground {
                await reporter.beginProtectedBackgroundExecution()
            }
        }
    }

    private func endProtectedBackgroundExecutionForAllRuntimes() async {
        runtimes = runtimes.filter { $0.value.value != nil }
        for box in runtimes.values {
            guard let runtime = box.value,
                  let reporter = runtime as? any BackgroundExecutionCapabilityReporting else {
                continue
            }
            await reporter.endProtectedBackgroundExecution()
        }
    }

    private func notifyHostActivityChanged(isForegroundActive: Bool) async {
        runtimes = runtimes.filter { $0.value.value != nil }
        for box in runtimes.values {
            guard let runtime = box.value,
                  let reporter = runtime as? any BackgroundExecutionCapabilityReporting else {
                continue
            }
            await reporter.hostActivityDidChange(isForegroundActive: isForegroundActive)
        }
    }

    private func reclaimMemoryForBackgroundExecution(expectedEpoch: UInt64? = nil) async {
        if let expectedEpoch, transitionEpoch != expectedEpoch || state != .runningInBackgroundProtected {
            return
        }
        runtimes = runtimes.filter { $0.value.value != nil }
        for box in runtimes.values {
            if let expectedEpoch, transitionEpoch != expectedEpoch || state != .runningInBackgroundProtected {
                return
            }
            guard let runtime = box.value, !runtime.descriptor.locality.isRemote else { continue }
            if let reporter = runtime as? any BackgroundExecutionCapabilityReporting,
               !(await reporter.canContinueExecutingInBackground) {
                continue
            }
            if await runtime.currentState == .ready {
                await runtime.reclaimMemory(urgency: .elevated)
            }
        }
    }

    private func isAnyRuntimeSuspended() async -> Bool {
        runtimes = runtimes.filter { $0.value.value != nil }
        for box in runtimes.values {
            guard let runtime = box.value else { continue }
            if await runtime.currentState == .suspended {
                return true
            }
        }
        return false
    }

    private static func durationToSeconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    @discardableResult
    private func publishSnapshot() -> BackgroundLifecycleSnapshot {
        let snapshot = BackgroundLifecycleSnapshot(
            state: state,
            pausedSessionIDs: pausedSessionIDs,
            runtimeSuspended: runtimeSuspended,
            lastBackgroundEnteredAt: lastBackgroundEnteredAt,
            lastSuspendedAt: lastSuspendedAt,
            lastResumedAt: lastResumedAt,
            lastSuspensionReason: lastSuspensionReason,
            lastResumeError: lastResumeError,
            lastNotificationOutcome: lastNotificationOutcome,
            suspensionCount: suspensionCount,
            resumeCount: resumeCount
        )
        broadcaster.send(snapshot)
        return snapshot
    }
}
