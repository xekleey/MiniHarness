import Dispatch
import Foundation
import MiniRuntimeSPI
import Network
import os

// MARK: - Network Observation Types

enum NetworkConnectivityStatus: String, Sendable, Codable, Equatable, Hashable {
    case unknown
    case satisfied
    case unsatisfied
    case requiresConnection = "requires_connection"

    init(nwStatus: NWPath.Status) {
        switch nwStatus {
        case .satisfied: self = .satisfied
        case .unsatisfied: self = .unsatisfied
        case .requiresConnection: self = .requiresConnection
        @unknown default: self = .unknown
        }
    }
}

enum NetworkInterfaceKind: String, Sendable, Codable, Equatable, Hashable {
    case wifi
    case cellular
    case wiredEthernet = "wired_ethernet"
    case loopback
    case other
}

struct NetworkPathObservation: Sendable, Codable, Equatable {
    let status: NetworkConnectivityStatus
    let interfaceKinds: [NetworkInterfaceKind]
    let isExpensive: Bool
    let isConstrained: Bool
    let supportsIPv4: Bool
    let supportsIPv6: Bool
    let supportsDNS: Bool
    let gatewayFingerprints: [String]
    let observedAt: Date

    init(
        status: NetworkConnectivityStatus,
        interfaceKinds: [NetworkInterfaceKind] = [],
        isExpensive: Bool = false,
        isConstrained: Bool = false,
        supportsIPv4: Bool = true,
        supportsIPv6: Bool = false,
        supportsDNS: Bool = true,
        gatewayFingerprints: [String] = [],
        observedAt: Date = Date()
    ) {
        self.status = status
        self.interfaceKinds = interfaceKinds
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
        self.supportsDNS = supportsDNS
        self.gatewayFingerprints = gatewayFingerprints.sorted()
        self.observedAt = observedAt
    }

    /// Deterministic fingerprint used to deduplicate unchanged `NWPath` callbacks.
    var fingerprint: String {
        let ifacePart = interfaceKinds.map(\.rawValue).sorted().joined(separator: ",")
        let gwPart = gatewayFingerprints.sorted().joined(separator: ",")
        return "\(status.rawValue)|\(ifacePart)|exp=\(isExpensive)|con=\(isConstrained)|v4=\(supportsIPv4)|v6=\(supportsIPv6)|dns=\(supportsDNS)|gw=\(gwPart)"
    }
}

struct NetworkStatusSnapshot: Sendable, Codable, Equatable {
    let isMonitoring: Bool
    let status: NetworkConnectivityStatus
    let interfaceKinds: [NetworkInterfaceKind]
    let isExpensive: Bool
    let isConstrained: Bool
    let pathFingerprint: String?
    let lastPathUpdateAt: Date?
    let lastDNSSyncAt: Date?
    let dnsSyncSuccessCount: Int
    let dnsSyncFailureCount: Int
    let lastDNSSyncError: String?
}

// MARK: - NWPathMonitor Driver Abstraction

protocol NetworkPathMonitorDriver: Sendable {
    func start(onUpdate: @escaping @Sendable (NetworkPathObservation) -> Void)
    func stop()
}

/// Production `Network.NWPathMonitor` driver running on a dedicated serial queue.
final class NWPathMonitorDriver: NetworkPathMonitorDriver {
    private let queue = DispatchQueue(label: "dev.miniharness.platform.network-monitor", qos: .utility)
    private let lock = OSAllocatedUnfairLock<NWPathMonitor?>(initialState: nil)

    func start(onUpdate: @escaping @Sendable (NetworkPathObservation) -> Void) {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            var kinds: [NetworkInterfaceKind] = []
            if path.usesInterfaceType(.wifi) { kinds.append(.wifi) }
            if path.usesInterfaceType(.cellular) { kinds.append(.cellular) }
            if path.usesInterfaceType(.wiredEthernet) { kinds.append(.wiredEthernet) }
            if path.usesInterfaceType(.loopback) { kinds.append(.loopback) }
            if path.usesInterfaceType(.other) { kinds.append(.other) }

            let gateways = path.gateways.map { $0.debugDescription }.sorted()
            let observation = NetworkPathObservation(
                status: NetworkConnectivityStatus(nwStatus: path.status),
                interfaceKinds: kinds,
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained,
                supportsIPv4: path.supportsIPv4,
                supportsIPv6: path.supportsIPv6,
                supportsDNS: path.supportsDNS,
                gatewayFingerprints: gateways,
                observedAt: Date()
            )
            onUpdate(observation)
        }

        let previous = lock.withLock { current -> NWPathMonitor? in
            let old = current
            current = monitor
            return old
        }
        previous?.cancel()
        monitor.start(queue: queue)
    }

    func stop() {
        let existing = lock.withLock { current -> NWPathMonitor? in
            let old = current
            current = nil
            return old
        }
        existing?.cancel()
    }
}

// MARK: - NetworkObserver

struct NetworkObserverConfiguration: Sendable, Equatable {
    /// Debounce window coalescing rapid `NWPathMonitor` handoff bursts.
    let debounceInterval: Duration
    /// Minimum spacing between successive DNS sync invocations (trailing change still executes once window ends).
    let minimumSyncInterval: Duration

    static let `default` = NetworkObserverConfiguration()

    init(
        debounceInterval: Duration = .milliseconds(350),
        minimumSyncInterval: Duration = .seconds(1)
    ) {
        self.debounceInterval = max(.zero, debounceInterval)
        self.minimumSyncInterval = max(.zero, minimumSyncInterval)
    }
}

/// Observes iOS network path transitions via `NWPathMonitor` and triggers debounced, throttled
/// runtime DNS configuration sync for registered `RuntimeNetworkSyncCapable` backends.
actor NetworkObserver {
    typealias DNSSyncHandler = @Sendable () async -> Result<Void, Error>

    let configuration: NetworkObserverConfiguration

    private let driver: any NetworkPathMonitorDriver
    private let breadcrumbs: CrashBreadcrumbs?
    private let perfTrace: PerfTrace?
    private nonisolated let broadcaster: StateBroadcaster<NetworkStatusSnapshot>

    private final class WeakNetworkRuntimeBox: @unchecked Sendable {
        private weak var weakObject: AnyObject?
        private let strongFallback: (any RuntimeNetworkSyncCapable)?

        init(_ runtime: any RuntimeNetworkSyncCapable) {
            if type(of: runtime) is AnyClass {
                self.weakObject = runtime as AnyObject
                self.strongFallback = nil
            } else {
                self.weakObject = nil
                self.strongFallback = runtime
            }
        }

        var value: (any RuntimeNetworkSyncCapable)? {
            if let strongFallback { return strongFallback }
            return weakObject as? any RuntimeNetworkSyncCapable
        }
    }

    private var networkRuntimes: [RuntimeID: WeakNetworkRuntimeBox] = [:]
    private var persistentSyncTargets: [String: WeakNetworkRuntimeBox] = [:]
    private var syncHandler: DNSSyncHandler?
    private var isMonitoring: Bool = false
    private var latestObservation: NetworkPathObservation?
    private var lastSyncedFingerprint: String?
    private var lastSyncAttemptInstant: ContinuousClock.Instant?
    private var lastDNSSyncAt: Date?
    private var dnsSyncSuccessCount: Int = 0
    private var dnsSyncFailureCount: Int = 0
    private var lastDNSSyncError: String?

    private var pendingSyncTask: Task<Void, Never>?

    init(
        configuration: NetworkObserverConfiguration = .default,
        driver: any NetworkPathMonitorDriver = NWPathMonitorDriver(),
        breadcrumbs: CrashBreadcrumbs? = nil,
        perfTrace: PerfTrace? = nil,
        syncHandler: DNSSyncHandler? = nil
    ) {
        self.configuration = configuration
        self.driver = driver
        self.breadcrumbs = breadcrumbs
        self.perfTrace = perfTrace
        self.syncHandler = syncHandler
        self.broadcaster = StateBroadcaster(
            initialState: NetworkStatusSnapshot(
                isMonitoring: false,
                status: .unknown,
                interfaceKinds: [],
                isExpensive: false,
                isConstrained: false,
                pathFingerprint: nil,
                lastPathUpdateAt: nil,
                lastDNSSyncAt: nil,
                dnsSyncSuccessCount: 0,
                dnsSyncFailureCount: 0,
                lastDNSSyncError: nil
            )
        )
    }

    nonisolated var currentSnapshot: NetworkStatusSnapshot {
        broadcaster.currentState
    }

    nonisolated func subscribe() -> AsyncStream<NetworkStatusSnapshot> {
        broadcaster.subscribe()
    }

    func setRuntime(_ runtime: (any ExecutionRuntime)?) {
        networkRuntimes.removeAll()
        if let runtime, let networkCapable = runtime as? any RuntimeNetworkSyncCapable {
            networkRuntimes[runtime.descriptor.id] = WeakNetworkRuntimeBox(networkCapable)
        }
        syncHandler = nil
    }

    func registerRuntime(_ runtime: any ExecutionRuntime) {
        networkRuntimes = networkRuntimes.filter { $0.value.value != nil }
        if let networkCapable = runtime as? any RuntimeNetworkSyncCapable {
            networkRuntimes[runtime.descriptor.id] = WeakNetworkRuntimeBox(networkCapable)
        }
    }

    func unregisterRuntime(_ runtimeID: RuntimeID) {
        networkRuntimes.removeValue(forKey: runtimeID)
    }

    func registerPersistentSyncTarget(_ target: any RuntimeNetworkSyncCapable, id: String) {
        persistentSyncTargets = persistentSyncTargets.filter { $0.value.value != nil }
        persistentSyncTargets[id] = WeakNetworkRuntimeBox(target)
    }

    func setSyncHandler(_ handler: DNSSyncHandler?) {
        self.syncHandler = handler
    }

    private func resolvedSyncHandler() -> DNSSyncHandler? {
        if let syncHandler {
            return syncHandler
        }
        networkRuntimes = networkRuntimes.filter { $0.value.value != nil }
        persistentSyncTargets = persistentSyncTargets.filter { $0.value.value != nil }
        let targets = persistentSyncTargets.values.compactMap(\.value) + networkRuntimes.values.compactMap(\.value)
        guard !targets.isEmpty else { return nil }
        return {
            var firstError: Error?
            for target in targets {
                if case .failure(let error) = await target.syncNetworkConfiguration(), firstError == nil {
                    firstError = error
                }
            }
            if let firstError {
                return .failure(firstError)
            }
            return .success(())
        }
    }

    func start() {
        guard !isMonitoring else { return }
        isMonitoring = true
        publishSnapshot()

        driver.start { [weak self] observation in
            guard let self else { return }
            Task {
                await self.handlePathUpdate(observation)
            }
        }
    }

    func stop() {
        guard isMonitoring else { return }
        isMonitoring = false
        pendingSyncTask?.cancel()
        pendingSyncTask = nil
        driver.stop()
        publishSnapshot()
    }

    /// Processes a network path observation (also callable directly in deterministic unit tests).
    func handlePathUpdate(_ observation: NetworkPathObservation) async {
        let previousFingerprint = latestObservation?.fingerprint
        latestObservation = observation
        publishSnapshot()

        let fingerprint = observation.fingerprint
        if previousFingerprint != fingerprint {
            breadcrumbs?.record(
                category: .network,
                severity: .info,
                message: "Network path updated: \(observation.status.rawValue)",
                metadata: [
                    "interfaces": observation.interfaceKinds.map(\.rawValue).joined(separator: ","),
                    "expensive": observation.isExpensive ? "true" : "false",
                    "constrained": observation.isConstrained ? "true" : "false",
                ]
            )
        }

        guard observation.status == .satisfied else {
            pendingSyncTask?.cancel()
            pendingSyncTask = nil
            // Clear synced fingerprint so reconnecting after an offline drop always refreshes `/etc/resolv.conf`.
            lastSyncedFingerprint = nil
            return
        }

        // Skip redundant sync if the exact same satisfied network configuration already synced cleanly.
        if lastSyncedFingerprint == fingerprint && lastDNSSyncError == nil {
            return
        }

        scheduleDebouncedThrottledSync(targetFingerprint: fingerprint)
    }

    /// Forces an immediate DNS sync bypassing debounce/throttle deduplication (e.g. after runtime boot).
    @discardableResult
    func forceSyncDNS() async -> Result<Void, Error>? {
        pendingSyncTask?.cancel()
        pendingSyncTask = nil
        guard let handler = resolvedSyncHandler() else { return nil }
        return await executeSync(handler: handler, fingerprint: latestObservation?.fingerprint)
    }

    /// Awaits any scheduled debounced/throttled sync task (useful in deterministic tests).
    func waitForPendingSync() async {
        if let task = pendingSyncTask {
            await task.value
        }
    }

    // MARK: - Debounce & Throttle Engine

    private func scheduleDebouncedThrottledSync(targetFingerprint: String) {
        pendingSyncTask?.cancel()

        let debounce = configuration.debounceInterval
        let throttle = configuration.minimumSyncInterval
        let lastAttempt = lastSyncAttemptInstant

        var waitDuration = debounce
        if let lastAttempt, throttle > .zero {
            let elapsed = lastAttempt.duration(to: ContinuousClock.now)
            if elapsed < throttle {
                let remainingThrottle = throttle - elapsed
                if remainingThrottle > waitDuration {
                    waitDuration = remainingThrottle
                }
            }
        }

        pendingSyncTask = Task { [weak self] in
            if waitDuration > .zero {
                do {
                    try await Task.sleep(for: waitDuration)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            await self.performScheduledSync(expectedFingerprint: targetFingerprint)
        }
    }

    private func performScheduledSync(expectedFingerprint: String) async {
        guard let current = latestObservation,
              current.status == .satisfied,
              current.fingerprint == expectedFingerprint else {
            return
        }
        guard let handler = resolvedSyncHandler() else { return }
        _ = await executeSync(handler: handler, fingerprint: expectedFingerprint)
    }

    private func executeSync(
        handler: DNSSyncHandler,
        fingerprint: String?
    ) async -> Result<Void, Error> {
        lastSyncAttemptInstant = ContinuousClock.now
        let perfToken = perfTrace?.beginSpan(category: .dnsSync, name: "sync_dns")
        let result = await handler()

        switch result {
        case .success:
            dnsSyncSuccessCount += 1
            lastDNSSyncAt = Date()
            lastDNSSyncError = nil
            lastSyncedFingerprint = fingerprint
            if let perfToken { perfTrace?.endSpan(perfToken, outcome: .ok) }
            breadcrumbs?.record(
                category: .network,
                severity: .info,
                message: "Guest DNS configuration synchronized"
            )

        case .failure(let error):
            dnsSyncFailureCount += 1
            lastDNSSyncError = error.localizedDescription
            if let perfToken { perfTrace?.endSpan(perfToken, outcome: .error) }
            breadcrumbs?.record(
                category: .network,
                severity: .warning,
                message: "Guest DNS sync failed: \(error.localizedDescription)"
            )
        }

        publishSnapshot()
        return result
    }

    @discardableResult
    private func publishSnapshot() -> NetworkStatusSnapshot {
        let snapshot = NetworkStatusSnapshot(
            isMonitoring: isMonitoring,
            status: latestObservation?.status ?? .unknown,
            interfaceKinds: latestObservation?.interfaceKinds ?? [],
            isExpensive: latestObservation?.isExpensive ?? false,
            isConstrained: latestObservation?.isConstrained ?? false,
            pathFingerprint: latestObservation?.fingerprint,
            lastPathUpdateAt: latestObservation?.observedAt,
            lastDNSSyncAt: lastDNSSyncAt,
            dnsSyncSuccessCount: dnsSyncSuccessCount,
            dnsSyncFailureCount: dnsSyncFailureCount,
            lastDNSSyncError: lastDNSSyncError
        )
        broadcaster.send(snapshot)
        return snapshot
    }
}
