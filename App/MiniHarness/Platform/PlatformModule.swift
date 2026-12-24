import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import os
#if canImport(UIKit)
import UIKit
#endif

/// Composition root coordinating iOS platform high-availability infrastructure and observability:
/// - `DiagnosticsCenter` (`CrashBreadcrumbs`, `PerfTrace`, `HangDetector`, kernel fatal callback)
/// - Passive OS memory warning cache reclamation (`UIApplication.didReceiveMemoryWarningNotification`)
/// - `BackgroundLifecycleManager` (`beginBackgroundTask` grace window, checkpoint pause, runtime suspend/resume)
/// - `NetworkObserver` (`NWPathMonitor` debounced/throttled DNS sync)
/// - `#if DEBUG` `DebugRPCServer` (loopback Bearer-authenticated JSON-RPC 2.0 introspection)
final class PlatformCoordinator: Sendable {
    private final class WeakRuntimeBox: @unchecked Sendable {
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

    private struct WeakRegistryState: Sendable {
        var runtimes: [RuntimeID: WeakRuntimeBox] = [:]
        var primaryLocalRuntimeID: RuntimeID?
        var primaryRuntimeID: RuntimeID?
        var drivers: [SessionID: WeakCoordinatorDriverBox] = [:]
        var onMemoryWarning: (@Sendable () async -> Void)?

        var primaryRuntime: (any ExecutionRuntime)? {
            if let localID = primaryLocalRuntimeID, let match = runtimes[localID]?.value {
                return match
            }
            if let id = primaryRuntimeID, let match = runtimes[id]?.value {
                return match
            }
            return runtimes.values.compactMap(\.value).first
        }

        mutating func pruneRuntimes() {
            runtimes = runtimes.filter { $0.value.value != nil }
        }
    }

    private struct NotificationObserverBox: @unchecked Sendable {
        let token: NSObjectProtocol
    }

    private struct LifecycleState: Sendable {
        var started: Bool = false
        var callbacksWired: Bool = false
        var memoryWarningObserver: NotificationObserverBox?
    }

    private final class WeakCoordinatorDriverBox: @unchecked Sendable {
        weak var value: (any AgentSessionDriver)?
        init(_ driver: any AgentSessionDriver) {
            self.value = driver
        }
    }

    let diagnostics: DiagnosticsCenter
    let backgroundPreferences: BackgroundSpeechPreferences
    let audioSessionCoordinator: AudioSessionCoordinator
    let audioSpeechService: BackgroundAudioSpeechService
    let continuedProcessing: ContinuedProcessingCoordinator
    let activityTracker: ExecutionActivityTracker
    let notificationScheduler: (any UserNotificationScheduler)?
    let backgroundLifecycle: BackgroundLifecycleManager
    let networkObserver: NetworkObserver

    #if DEBUG
    let debugRPCServer: DebugRPCServer?
    #endif

    private let telemetryProvider: any MemoryTelemetryProvider
    private let idleTimerLease: IdleTimerLease?
    private let registryLock = OSAllocatedUnfairLock(initialState: WeakRegistryState())
    private let lifecycleLock = OSAllocatedUnfairLock(initialState: LifecycleState())

    private struct ContinuedBackgroundProtectionProvider: BackgroundProtectionProviding {
        let continuedCoordinator: ContinuedProcessingCoordinator

        var isContinuedProcessingRunning: Bool {
            continuedCoordinator.isRunning
        }

        func handleDidReturnToForeground() async {}

        func stopBackgroundProtectionAfterIdle(reason: String) async {
            await continuedCoordinator.finishActiveTask(success: true, reason: reason)
        }

        func stopBackgroundProtectionOnSuspension(reason: String) async {
            await continuedCoordinator.finishActiveTask(success: false, reason: reason)
        }
    }

    init(
        redactor: Redactor,
        diagnosticsDirectory: URL? = DiagnosticsCenter.defaultDiagnosticsDirectory(),
        telemetryProvider: any MemoryTelemetryProvider = IOSMemoryTelemetryProvider(),
        backgroundTaskController: any BackgroundTaskController = UIKitBackgroundTaskController(),
        notificationScheduler: (any UserNotificationScheduler)? = UNUserNotificationScheduler(),
        networkDriver: any NetworkPathMonitorDriver = NWPathMonitorDriver(),
        backgroundPreferences: BackgroundSpeechPreferences = BackgroundSpeechPreferences(),
        idleTimerLease: IdleTimerLease? = nil,
        lifecycleConfiguration: BackgroundLifecycleConfiguration = .default,
        networkConfiguration: NetworkObserverConfiguration = .default,
        attachFatalSignalRecorder: Bool = true,
        debugRPCToken: String? = nil
    ) {
        let diag = DiagnosticsCenter(
            redactor: redactor,
            storageDirectory: diagnosticsDirectory,
            attachFatalSignalRecorder: attachFatalSignalRecorder
        )
        let resolvedIdleLease: IdleTimerLease? = idleTimerLease ?? {
            #if canImport(UIKit)
            if Thread.isMainThread {
                return MainActor.assumeIsolated { IdleTimerLease() }
            }
            return nil
            #else
            return nil
            #endif
        }()
        let audioCoord = AudioSessionCoordinator(breadcrumbs: diag.breadcrumbs)
        let audioSvc = BackgroundAudioSpeechService(
            preferences: backgroundPreferences,
            sessionCoordinator: audioCoord,
            idleTimerLease: resolvedIdleLease,
            breadcrumbs: diag.breadcrumbs
        )
        let continued = ContinuedProcessingCoordinator(
            preferences: backgroundPreferences,
            breadcrumbs: diag.breadcrumbs
        )
        let tracker = ExecutionActivityTracker(
            preferences: backgroundPreferences,
            idleTimerLease: resolvedIdleLease,
            audioSpeechService: audioSvc,
            continuedCoordinator: continued,
            notificationScheduler: notificationScheduler,
            breadcrumbs: diag.breadcrumbs
        )
        let protectionProvider = ContinuedBackgroundProtectionProvider(
            continuedCoordinator: continued
        )
        let lifecycle = BackgroundLifecycleManager(
            configuration: lifecycleConfiguration,
            taskController: backgroundTaskController,
            notificationScheduler: notificationScheduler,
            protectionProvider: protectionProvider,
            hangDetector: diag.hangDetector,
            breadcrumbs: diag.breadcrumbs,
            perfTrace: diag.perfTrace
        )
        let network = NetworkObserver(
            configuration: networkConfiguration,
            driver: networkDriver,
            breadcrumbs: diag.breadcrumbs,
            perfTrace: diag.perfTrace
        )

        self.diagnostics = diag
        self.backgroundPreferences = backgroundPreferences
        self.audioSessionCoordinator = audioCoord
        self.audioSpeechService = audioSvc
        self.continuedProcessing = continued
        self.activityTracker = tracker
        self.notificationScheduler = notificationScheduler
        self.telemetryProvider = telemetryProvider
        self.idleTimerLease = resolvedIdleLease
        self.backgroundLifecycle = lifecycle
        self.networkObserver = network

        #if DEBUG
        let adapter = CoordinatorDebugRPCDataSource(
            diagnostics: diag,
            telemetryProvider: telemetryProvider,
            backgroundLifecycle: lifecycle,
            networkObserver: network,
            registryLock: registryLock
        )
        self.debugRPCServer = try? DebugRPCServer(
            authToken: debugRPCToken,
            redactor: redactor,
            dataSource: adapter,
            perfTrace: diag.perfTrace,
            breadcrumbs: diag.breadcrumbs
        )
        #endif
    }

    private func ensurePlatformCallbacksWired() async {
        let shouldWire = lifecycleLock.withLock { state -> Bool in
            guard !state.callbacksWired else { return false }
            state.callbacksWired = true
            return true
        }
        guard shouldWire else { return }

        let lifecycle = self.backgroundLifecycle
        await continuedProcessing.setOnExpiredMidRun { [weak lifecycle] in
            guard let lifecycle else { return }
            Task {
                _ = await lifecycle.handleBackgroundProtectionLost(
                    reason: "iOS continued processing task expired"
                )
            }
        }
        await activityTracker.setOnActivityChanged { [weak lifecycle] hasActive in
            guard !hasActive, let lifecycle else { return }
            Task {
                await lifecycle.handleProtectedBackgroundTasksBecameIdle()
            }
        }
    }

    /// Starts platform monitoring services. Idempotent.
    func start(
        installFatalSignalHandlers: Bool = true,
        startDebugRPCOnPort debugPort: UInt16? = nil
    ) async {
        await ensurePlatformCallbacksWired()

        let shouldStart = lifecycleLock.withLock { state -> Bool in
            guard !state.started else { return false }
            state.started = true
            return true
        }
        guard shouldStart else { return }

        diagnostics.startMonitoring(installFatalSignalHandlers: installFatalSignalHandlers)
        installMemoryWarningObserver()
        await networkObserver.start()

        #if DEBUG
        if let port = debugPort, let server = debugRPCServer {
            do {
                _ = try server.start(port: port)
            } catch {
                diagnostics.breadcrumbs.record(
                    category: .diagnostics,
                    severity: .warning,
                    message: "DebugRPCServer failed to bind port \(port): \(error.localizedDescription)"
                )
            }
        }
        #endif
    }

    func stop() async {
        let observerToRemove = lifecycleLock.withLock { state -> NotificationObserverBox? in
            guard state.started else { return nil }
            state.started = false
            let obs = state.memoryWarningObserver
            state.memoryWarningObserver = nil
            return obs
        }
        if let observerToRemove {
            NotificationCenter.default.removeObserver(observerToRemove.token)
        }

        #if DEBUG
        debugRPCServer?.stop()
        #endif
        await networkObserver.stop()
        diagnostics.stopMonitoring()
    }

    // MARK: - On-Demand Memory Telemetry & Kernel Bridge Sync

    /// Samples current process footprint, Jetsam headroom, and thermal state on demand.
    nonisolated func sampleMemoryTelemetry() -> MemoryTelemetrySample {
        telemetryProvider.sample()
    }

    /// Reads current read-only kernel metrics from the primary local runtime, if booted.
    func readPrimaryKernelMetrics() async -> RuntimeKernelMetrics? {
        let runtime = registryLock.withLock { $0.primaryRuntime }
        guard let bridge = runtime as? any RuntimeKernelMemoryBridge else { return nil }
        return await bridge.readKernelMetrics()
    }

    nonisolated func setOnMemoryWarning(_ handler: (@Sendable () async -> Void)?) {
        registryLock.withLock { $0.onMemoryWarning = handler }
    }

    /// Synchronously refreshes the kernel Footprint Mode timestamp on all attached local runtimes.
    /// Invoked on `sceneWillEnterForeground` so guest allocations after a >2s background suspension
    /// never hit iSH's stale-sampler fail-closed gate.
    nonisolated func refreshKernelMemoryStatusSynchronously() {
        let runtimes = registryLock.withLock { state -> [any ExecutionRuntime] in
            state.pruneRuntimes()
            return state.runtimes.values.compactMap(\.value)
        }
        for runtime in runtimes {
            if let bridge = runtime as? any RuntimeKernelMemoryBridge {
                bridge.refreshKernelMemoryStatusSynchronously()
            }
        }
    }

    /// Passively responds to iOS `didReceiveMemoryWarningNotification` by reclaiming rebuildable
    /// runtime caches (e.g. Asbestos translation blocks + host malloc zones) and evicting idle
    /// session drivers without killing active turns or showing disruptive UI alerts.
    func handleOSMemoryWarning() async {
        let sample = telemetryProvider.sample()
        var meta: [String: String] = [
            "footprint_mb": String(format: "%.1f", Double(sample.physicalFootprintBytes) / (1024.0 * 1024.0)),
            "thermal": sample.thermalState.rawValue,
        ]
        if let avail = sample.availableBytes {
            meta["available_mb"] = String(format: "%.1f", Double(avail) / (1024.0 * 1024.0))
        }
        diagnostics.breadcrumbs.record(
            category: .memory,
            severity: .info,
            message: "Received iOS memory warning; reclaiming rebuildable runtime caches",
            metadata: meta
        )

        let (targets, memoryHook) = registryLock.withLock { state -> ([any ExecutionRuntime], (@Sendable () async -> Void)?) in
            state.pruneRuntimes()
            return (state.runtimes.values.compactMap(\.value), state.onMemoryWarning)
        }
        for runtime in targets where !runtime.descriptor.locality.isRemote {
            let state = await runtime.currentState
            guard state == .ready || state == .suspended else { continue }
            let token = diagnostics.perfTrace.beginSpan(category: .memoryReclaim, name: "reclaim_os_warning")
            await runtime.reclaimMemory(urgency: .critical)
            diagnostics.perfTrace.endSpan(token, outcome: .ok)
        }
        if let memoryHook {
            await memoryHook()
        }
    }

    // MARK: - Runtime & Component Attachment

    /// Replaces the single active local runtime slot (unregistering ONLY the previous `primaryLocalRuntimeID`
    /// while leaving all secondary SSH runtimes completely undisturbed).
    func attachLocalRuntime(_ runtime: (any ExecutionRuntime)?) async {
        let removedLocalID: RuntimeID? = registryLock.withLock { state in
            state.pruneRuntimes()
            let previous = state.primaryLocalRuntimeID
            if let runtime {
                let newID = runtime.descriptor.id
                if let previous, previous != newID {
                    state.runtimes.removeValue(forKey: previous)
                }
                state.runtimes[newID] = WeakRuntimeBox(runtime)
                state.primaryLocalRuntimeID = newID
                state.primaryRuntimeID = newID
                return (previous != newID) ? previous : nil
            } else {
                if let previous {
                    state.runtimes.removeValue(forKey: previous)
                    if state.primaryRuntimeID == previous {
                        state.primaryRuntimeID = state.runtimes.keys.first
                    }
                }
                state.primaryLocalRuntimeID = nil
                return previous
            }
        }

        if let removedLocalID {
            await backgroundLifecycle.unregisterRuntime(removedLocalID)
            await networkObserver.unregisterRuntime(removedLocalID)
        }

        if let runtime {
            await backgroundLifecycle.registerRuntime(runtime)
            await networkObserver.registerRuntime(runtime)
            diagnostics.breadcrumbs.record(
                category: .runtime,
                severity: .info,
                message: "Attached local runtime \(runtime.descriptor.id)"
            )
        } else {
            diagnostics.breadcrumbs.record(
                category: .runtime,
                severity: .info,
                message: "Detached local runtime"
            )
        }
    }

    func attachRuntime(_ runtime: (any ExecutionRuntime)?) async {
        if let runtime {
            let id = runtime.descriptor.id
            registryLock.withLock { state in
                state.pruneRuntimes()
                state.runtimes[id] = WeakRuntimeBox(runtime)
                state.primaryRuntimeID = id
                if !runtime.descriptor.locality.isRemote && !id.isRemoteSSH {
                    state.primaryLocalRuntimeID = id
                }
            }
            await backgroundLifecycle.registerRuntime(runtime)
            await networkObserver.registerRuntime(runtime)
            diagnostics.breadcrumbs.record(
                category: .runtime,
                severity: .info,
                message: "Attached runtime \(id)"
            )
        } else {
            await attachLocalRuntime(nil)
        }
    }

    func registerSecondaryRuntime(_ runtime: any ExecutionRuntime) async {
        let id = runtime.descriptor.id
        registryLock.withLock { state in
            state.pruneRuntimes()
            state.runtimes[id] = WeakRuntimeBox(runtime)
            if state.primaryRuntimeID == nil {
                state.primaryRuntimeID = id
            }
        }
        await backgroundLifecycle.registerRuntime(runtime)
        await networkObserver.registerRuntime(runtime)
        diagnostics.breadcrumbs.record(
            category: .runtime,
            severity: .info,
            message: "Registered secondary runtime \(id)"
        )
    }

    func detachRuntime(_ runtimeID: RuntimeID, fallbackPrimary: (any ExecutionRuntime)? = nil) async {
        registryLock.withLock { state in
            state.runtimes.removeValue(forKey: runtimeID)
            state.pruneRuntimes()
            if state.primaryLocalRuntimeID == runtimeID {
                if let fallbackPrimary, !fallbackPrimary.descriptor.locality.isRemote {
                    state.primaryLocalRuntimeID = fallbackPrimary.descriptor.id
                } else {
                    state.primaryLocalRuntimeID = nil
                }
            }
            if state.primaryRuntimeID == runtimeID {
                state.primaryRuntimeID = fallbackPrimary?.descriptor.id ?? state.runtimes.keys.first
            }
        }
        await backgroundLifecycle.unregisterRuntime(runtimeID)
        await networkObserver.unregisterRuntime(runtimeID)

        diagnostics.breadcrumbs.record(
            category: .runtime,
            severity: .info,
            message: "Detached runtime \(runtimeID)"
        )
    }

    func attachSessionStore(_ store: SessionStore?) async {
        await backgroundLifecycle.setSessionStore(store)
    }

    func registerDriver(_ driver: any AgentSessionDriver) async {
        let sessionID = driver.sessionID
        registryLock.withLock { state in
            state.drivers = state.drivers.filter { $0.value.value != nil }
            state.drivers[sessionID] = WeakCoordinatorDriverBox(driver)
        }
        if let orchestrator = driver as? AgentOrchestrator {
            await backgroundLifecycle.registerOrchestrator(orchestrator)
            await activityTracker.registerOrchestrator(orchestrator)
            return
        }
        await backgroundLifecycle.registerDriver(driver)
        await activityTracker.registerDriver(driver)
    }

    func unregisterDriver(sessionID: SessionID) async {
        registryLock.withLock { state in
            _ = state.drivers.removeValue(forKey: sessionID)
        }
        await backgroundLifecycle.unregisterDriver(sessionID: sessionID)
        await activityTracker.unregisterDriver(sessionID: sessionID)
    }

    func registerOrchestrator(_ orchestrator: AgentOrchestrator) async {
        await registerDriver(orchestrator)
    }

    func unregisterOrchestrator(sessionID: SessionID) async {
        await unregisterDriver(sessionID: sessionID)
    }

    func registerPureChatEngine(_ engine: PureChatEngine) async {
        await backgroundLifecycle.registerPureChatEngine(engine)
        await activityTracker.registerPureChatEngine(engine)
    }

    func unregisterPureChatEngine(chatID: PureChatID) async {
        await backgroundLifecycle.unregisterPureChatEngine(chatID: chatID)
        await activityTracker.unregisterPureChatEngine(chatID: chatID)
    }

    // MARK: - Scene Phase Hooks

    func handleSceneDidEnterBackground() async {
        await activityTracker.setAppInBackground(true)
        _ = await backgroundLifecycle.handleDidEnterBackground()
    }

    /// Phase 1 (`sceneWillEnterForeground`): refreshes kernel telemetry, cancels pending background
    /// suspension, and prepares for activation-phase runtime resumption.
    func handleSceneWillEnterForeground(deferRuntimeResumeUntilActivation: Bool = false) async {
        refreshKernelMemoryStatusSynchronously()
        if let lease = idleTimerLease {
            await MainActor.run { lease.reapply() }
        }
        await activityTracker.setAppInBackground(false)
        let wasBackgrounded = backgroundLifecycle.currentSnapshot.state != .foreground
        if deferRuntimeResumeUntilActivation {
            _ = await backgroundLifecycle.prepareForForegroundReturn()
            return
        }
        _ = await backgroundLifecycle.handleWillEnterForeground()
        guard wasBackgrounded else { return }
        _ = await networkObserver.forceSyncDNS()
    }

    /// Phase 2 (`sceneDidBecomeActive`): executes runtime resumption & orchestrator continuation
    /// once the active `UIWindow` and hosted `WKWebView` are attached.
    func handleSceneDidBecomeActive() async {
        let wasPendingOrBackgrounded = backgroundLifecycle.currentSnapshot.state != .foreground
        _ = await backgroundLifecycle.handleDidBecomeActive()
        guard wasPendingOrBackgrounded else { return }
        _ = await networkObserver.forceSyncDNS()
    }

    func handleAppWillTerminate() async {
        await audioSpeechService.prepareForTermination()
        await continuedProcessing.finishActiveTask(success: false, reason: "app_termination")
        if let lease = idleTimerLease {
            await MainActor.run { lease.releaseAll() }
        }
    }

    // MARK: - Private OS Observer Wiring

    private func installMemoryWarningObserver() {
        #if canImport(UIKit)
        let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task {
                await self.handleOSMemoryWarning()
            }
        }
        let boxedObserver = NotificationObserverBox(token: observer)
        lifecycleLock.withLock { state in
            state.memoryWarningObserver = boxedObserver
        }
        #endif
    }

    // MARK: - Debug RPC Data Source Adapter

    #if DEBUG
    private final class CoordinatorDebugRPCDataSource: DebugRPCDataSource {
        let diagnostics: DiagnosticsCenter
        let telemetryProvider: any MemoryTelemetryProvider
        let backgroundLifecycle: BackgroundLifecycleManager
        let networkObserver: NetworkObserver
        let registryLock: OSAllocatedUnfairLock<WeakRegistryState>

        init(
            diagnostics: DiagnosticsCenter,
            telemetryProvider: any MemoryTelemetryProvider,
            backgroundLifecycle: BackgroundLifecycleManager,
            networkObserver: NetworkObserver,
            registryLock: OSAllocatedUnfairLock<WeakRegistryState>
        ) {
            self.diagnostics = diagnostics
            self.telemetryProvider = telemetryProvider
            self.backgroundLifecycle = backgroundLifecycle
            self.networkObserver = networkObserver
            self.registryLock = registryLock
        }

        func runtimeStatus() async -> DebugRuntimeStatusView {
            let runtime = registryLock.withLock { $0.primaryRuntime }
            guard let runtime else {
                return DebugRuntimeStatusView(
                    available: false,
                    id: nil,
                    displayName: nil,
                    architecture: nil,
                    osSummary: nil,
                    state: "unattached",
                    kernelMetrics: nil
                )
            }
            let state = await runtime.currentState
            let kernelMetrics: RuntimeKernelMetrics?
            if let bridge = runtime as? any RuntimeKernelMemoryBridge {
                kernelMetrics = await bridge.readKernelMetrics()
            } else {
                kernelMetrics = nil
            }
            return DebugRuntimeStatusView(
                available: true,
                id: runtime.descriptor.id.rawValue,
                displayName: runtime.descriptor.displayName,
                architecture: runtime.descriptor.architecture,
                osSummary: runtime.descriptor.osSummary,
                state: String(describing: state),
                kernelMetrics: kernelMetrics
            )
        }

        func memoryTelemetry() async -> MemoryTelemetrySample {
            telemetryProvider.sample()
        }

        func networkStatus() async -> NetworkStatusSnapshot {
            networkObserver.currentSnapshot
        }

        func lifecycleStatus() async -> BackgroundLifecycleSnapshot {
            backgroundLifecycle.currentSnapshot
        }

        func orchestratorSnapshots() async -> [DebugOrchestratorView] {
            let active = registryLock.withLock { state -> [any AgentSessionDriver] in
                state.drivers = state.drivers.filter { $0.value.value != nil }
                return state.drivers.values.compactMap(\.value)
            }
            return active
                .map { DebugOrchestratorView(snapshot: $0.currentSnapshot) }
                .sorted { $0.sessionID < $1.sessionID }
        }

        func breadcrumbs(limit: Int?) async -> [BreadcrumbEntry] {
            diagnostics.breadcrumbs.snapshot(limit: limit)
        }

        func hangSnapshot() async -> HangDetectorSnapshot {
            diagnostics.hangDetector.currentSnapshot
        }

        func perfSnapshot() async -> PerfTraceSnapshot {
            diagnostics.perfTrace.snapshot()
        }
    }
    #endif
}
