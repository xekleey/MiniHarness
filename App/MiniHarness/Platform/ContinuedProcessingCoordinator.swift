import BackgroundTasks
import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Continued Task Abstraction (iOS 26+)

struct ContinuedTaskCardText: Sendable, Equatable {
    let title: String
    let subtitle: String
}

protocol ContinuedTaskHandle: AnyObject, Sendable {
    var identifier: String { get }
    func updateCardText(title: String, subtitle: String)
    func advanceProgress(title: String, subtitle: String)
    func complete(success: Bool)
}

extension ContinuedTaskHandle {
    func updateCardText(title: String, subtitle: String) {}
}

protocol ContinuedTaskSchedulerBackend: Sendable {
    var isSupportedOnCurrentOS: Bool { get }
    func submit(
        identifier: String,
        initialCard: ContinuedTaskCardText,
        onStarted: @escaping @Sendable (any ContinuedTaskHandle) -> Void,
        onExpired: @escaping @Sendable (String) -> Void
    ) -> Bool
}

#if canImport(BackgroundTasks)
private final class IOS26ContinuedTaskHandle: ContinuedTaskHandle, @unchecked Sendable {
    let identifier: String
    private let task: BGContinuedProcessingTask
    private let holdSemaphore: DispatchSemaphore
    private let stateLock = NSLock()
    private var completed = false
    private var lastTitle: String
    private var lastSubtitle: String

    init(
        identifier: String,
        task: BGContinuedProcessingTask,
        holdSemaphore: DispatchSemaphore,
        initialCard: ContinuedTaskCardText
    ) {
        self.identifier = identifier
        self.task = task
        self.holdSemaphore = holdSemaphore
        self.lastTitle = initialCard.title
        self.lastSubtitle = initialCard.subtitle
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = 0
    }

    func updateCardText(title: String, subtitle: String) {
        let shouldUpdateText = stateLock.withLock { () -> Bool in
            guard !completed else { return false }
            let changed = (lastTitle != title || lastSubtitle != subtitle)
            if changed {
                lastTitle = title
                lastSubtitle = subtitle
            }
            return changed
        }
        if shouldUpdateText {
            task.updateTitle(title, subtitle: subtitle)
        }
    }

    func advanceProgress(title: String, subtitle: String) {
        updateCardText(title: title, subtitle: subtitle)
        guard !stateLock.withLock({ completed }) else { return }

        let progress = task.progress
        // Unknown total turn duration: advance steadily on the 1.5s ticker only (never per
        // streaming token) and keep totalUnitCount smoothly ahead so the ring never races to 100%
        // before the task actually completes.
        let nextCompleted = progress.completedUnitCount + 1
        let targetTotal = max(progress.totalUnitCount, nextCompleted * 2 + 20)
        if progress.totalUnitCount != targetTotal {
            progress.totalUnitCount = targetTotal
        }
        progress.completedUnitCount = nextCompleted
    }

    func complete(success: Bool) {
        let shouldFinish = stateLock.withLock { () -> Bool in
            guard !completed else { return false }
            completed = true
            return true
        }
        guard shouldFinish else { return }
        task.setTaskCompleted(success: success)
        holdSemaphore.signal()
    }
}

final class SystemContinuedTaskSchedulerBackend: ContinuedTaskSchedulerBackend, @unchecked Sendable {
    var isSupportedOnCurrentOS: Bool {
        true
    }

    func submit(
        identifier: String,
        initialCard: ContinuedTaskCardText,
        onStarted: @escaping @Sendable (any ContinuedTaskHandle) -> Void,
        onExpired: @escaping @Sendable (String) -> Void
    ) -> Bool {
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier,
            using: nil
        ) { task in
            guard let continuedTask = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let hold = DispatchSemaphore(value: 0)
            let handle = IOS26ContinuedTaskHandle(
                identifier: identifier,
                task: continuedTask,
                holdSemaphore: hold,
                initialCard: initialCard
            )
            continuedTask.expirationHandler = {
                onExpired(identifier)
                handle.complete(success: false)
            }
            onStarted(handle)
            // Keep the BGTaskScheduler launch handler alive until `complete` signals.
            hold.wait()
        }
        guard registered else {
            return false
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: initialCard.title,
            subtitle: initialCard.subtitle
        )
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            return false
        }
    }
}
#endif

// MARK: - ContinuedProcessingCoordinator

/// Orthogonal iOS 26+ `BGContinuedProcessingTask` coordinator.
///
/// Responsibilities:
/// 1. Submitted strictly while the app is foregrounded and a user-initiated run starts.
/// 2. Keeps Live Activity rendering fresh in the background on iOS 26+ WITHOUT requiring
///    location permissions, and provides an independent background process assertion if
///    audio is disabled or transiently interrupted by a phone call.
/// 3. Uses unique per-run wildcard identifiers (`online.miniharness.app.continued.<id>`)
///    to prevent duplicate-registration crashes in `BGTaskScheduler`.
actor ContinuedProcessingCoordinator {
    static let identifierPrefix = "online.miniharness.app.continued."

    let preferences: BackgroundSpeechPreferences
    private let backend: any ContinuedTaskSchedulerBackend
    private let tickInterval: Duration
    private let breadcrumbs: CrashBreadcrumbs?
    private let activeFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

    private var pendingIdentifier: String?
    private var activeHandle: (any ContinuedTaskHandle)?
    private var progressTickTask: Task<Void, Never>?
    private var latestCard: ContinuedTaskCardText = ContinuedTaskCardText(
        title: String(localized: "MiniHarness Running"),
        subtitle: String(localized: "Working on active task")
    )
    private var isBusy: Bool = false
    private var onExpiredMidRunHandler: (@Sendable () -> Void)?

    init(
        preferences: BackgroundSpeechPreferences,
        backend: any ContinuedTaskSchedulerBackend = SystemContinuedTaskSchedulerBackend(),
        tickInterval: Duration = .milliseconds(1500),
        breadcrumbs: CrashBreadcrumbs? = nil
    ) {
        self.preferences = preferences
        self.backend = backend
        self.tickInterval = max(.milliseconds(50), tickInterval)
        self.breadcrumbs = breadcrumbs
    }

    deinit {
        progressTickTask?.cancel()
    }

    nonisolated var isSupportedOnCurrentOS: Bool {
        backend.isSupportedOnCurrentOS
    }

    nonisolated var isRunning: Bool {
        activeFlag.withLock { $0 }
    }

    func setOnExpiredMidRun(_ handler: (@Sendable () -> Void)?) {
        onExpiredMidRunHandler = handler
    }

    /// Updates busy state & card metadata. Submits a new continued task only when transitioning
    /// into busy while the app is foregrounded and the feature is enabled on iOS 26+.
    func updateExecutionState(
        hasActiveTasks: Bool,
        isAppForeground: Bool,
        card: ContinuedTaskCardText,
        completionSuccess: Bool = true
    ) async {
        self.latestCard = card
        self.isBusy = hasActiveTasks

        guard backend.isSupportedOnCurrentOS else { return }

        if !hasActiveTasks {
            finishActiveTask(
                success: completionSuccess,
                reason: completionSuccess ? "tasks_completed" : "tasks_stopped_incomplete"
            )
            return
        }

        guard preferences.current.backgroundExecutionEnabled else {
            finishActiveTask(success: false, reason: "setting_disabled")
            return
        }

        // Update active task card text immediately without artificially advancing progress units
        // on every streaming chunk; the periodic ticker owns steady progress advancement.
        if let handle = activeHandle {
            handle.updateCardText(title: card.title, subtitle: card.subtitle)
            return
        }

        // iOS only accepts BGContinuedProcessingTask submissions from the foreground app.
        guard isAppForeground, pendingIdentifier == nil else {
            return
        }

        let id = Self.identifierPrefix + UUID().uuidString.prefix(8).lowercased()
        pendingIdentifier = id

        let submitted = backend.submit(
            identifier: id,
            initialCard: card,
            onStarted: { [weak self] handle in
                guard let self else {
                    handle.complete(success: false)
                    return
                }
                Task { await self.handleTaskStarted(handle) }
            },
            onExpired: { [weak self] expiredID in
                guard let self else { return }
                Task { await self.handleTaskExpired(identifier: expiredID) }
            }
        )

        if submitted {
            breadcrumbs?.record(
                category: .lifecycle,
                severity: .info,
                message: "Submitted BGContinuedProcessingTask \(id)"
            )
        } else {
            pendingIdentifier = nil
            breadcrumbs?.record(
                category: .lifecycle,
                severity: .warning,
                message: "BGContinuedProcessingTask submission rejected (\(id))"
            )
        }
    }

    func finishActiveTask(success: Bool, reason: String) {
        progressTickTask?.cancel()
        progressTickTask = nil
        pendingIdentifier = nil

        if let handle = activeHandle {
            activeHandle = nil
            activeFlag.withLock { $0 = false }
            handle.complete(success: success)
            breadcrumbs?.record(
                category: .lifecycle,
                severity: .info,
                message: "Completed BGContinuedProcessingTask \(handle.identifier) (success=\(success), reason=\(reason))"
            )
        } else {
            activeFlag.withLock { $0 = false }
        }
    }

    // MARK: - Backend Callbacks

    private func handleTaskStarted(_ handle: any ContinuedTaskHandle) async {
        guard pendingIdentifier == handle.identifier, isBusy, preferences.current.backgroundExecutionEnabled else {
            handle.complete(success: true)
            return
        }
        pendingIdentifier = nil
        activeHandle = handle
        activeFlag.withLock { $0 = true }

        breadcrumbs?.record(
            category: .lifecycle,
            severity: .info,
            message: "BGContinuedProcessingTask started (\(handle.identifier))"
        )

        startProgressTicker()
    }

    private func handleTaskExpired(identifier: String) async {
        let wasActive = (activeHandle?.identifier == identifier || pendingIdentifier == identifier)
        guard wasActive else { return }

        progressTickTask?.cancel()
        progressTickTask = nil
        pendingIdentifier = nil
        activeHandle = nil
        activeFlag.withLock { $0 = false }

        breadcrumbs?.record(
            category: .lifecycle,
            severity: .warning,
            message: "BGContinuedProcessingTask expired mid-run (\(identifier))"
        )

        if isBusy {
            onExpiredMidRunHandler?()
        }
    }

    private func startProgressTicker() {
        progressTickTask?.cancel()
        let interval = tickInterval
        progressTickTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                await self?.tickProgress()
            }
        }
    }

    private func tickProgress() {
        guard let handle = activeHandle else { return }
        handle.advanceProgress(title: latestCard.title, subtitle: latestCard.subtitle)
    }
}
