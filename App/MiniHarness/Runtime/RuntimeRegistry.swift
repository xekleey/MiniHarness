import Foundation
import MiniRuntimeSPI
import os

// MARK: - Local Runtime Catalog & Slot State Machine

/// Honest availability classification for a local Linux runtime engine.
enum LocalRuntimeAvailability: Sendable, Equatable {
    case unsupportedOS(minimumVersion: String)
    case assetsMissing(path: String)
    case assetsInvalid(reason: String)
    /// OS and asset prerequisites are met; runtime has not yet completed a verified Wasm boot.
    case eligible
    /// Runtime has been verified in-process on this host.
    case verified
    /// Runtime failed compatibility verification on this host.
    case incompatible(String)

    var isSelectable: Bool {
        switch self {
        case .eligible, .verified:
            return true
        case .unsupportedOS, .assetsMissing, .assetsInvalid, .incompatible:
            return false
        }
    }

    var unavailableReason: String? {
        switch self {
        case .eligible, .verified:
            return nil
        case .unsupportedOS(let minVersion):
            return String(localized: "Requires \(minVersion)+.")
        case .assetsMissing(let path):
            return String(localized: "Required asset bundle missing: \(path)")
        case .assetsInvalid(let reason):
            return String(localized: "Runtime assets invalid: \(reason)")
        case .incompatible(let reason):
            return reason
        }
    }
}

/// Immutable UI/telemetry descriptor for a registered local Linux runtime backend.
struct LocalRuntimeCatalogDescriptor: Identifiable, Sendable, Equatable {
    let id: RuntimeID
    let displayName: String
    let subtitle: String
    let availability: LocalRuntimeAvailability
    let shutdownCapability: RuntimeShutdownCapability
}

/// Registration entry combining catalog metadata with a lazy factory (unselected engines are never instantiated).
struct LocalRuntimeCatalogEntry: Sendable {
    let descriptor: LocalRuntimeCatalogDescriptor
    let factory: (@Sendable () throws -> any ExecutionRuntime)?

    init(
        id: RuntimeID,
        displayName: String,
        subtitle: String,
        availability: LocalRuntimeAvailability,
        shutdownCapability: RuntimeShutdownCapability,
        factory: (@Sendable () throws -> any ExecutionRuntime)?
    ) {
        self.descriptor = LocalRuntimeCatalogDescriptor(
            id: id,
            displayName: displayName,
            subtitle: subtitle,
            availability: availability,
            shutdownCapability: shutdownCapability
        )
        self.factory = factory
    }
}

/// Explicit admission phase of the single active local runtime slot.
enum LocalSlotPhase: Sendable, Equatable {
    case unavailable(String)
    case selected
    case booting
    case ready
    case stopped
    case failed(String)

    /// Only states outside `.unavailable` permit new local work admission.
    var allowsLocalAdmission: Bool {
        switch self {
        case .selected, .booting, .ready, .stopped, .failed:
            return true
        case .unavailable:
            return false
        }
    }
}

/// Single-source-of-truth immutable snapshot of the active local Linux slot, published via `StateBroadcaster`.
struct ActiveLocalRuntimeSnapshot: Sendable {
    let preferredRuntimeID: RuntimeID?
    let effectiveRuntimeID: RuntimeID?
    let fallbackReason: String?
    let generation: UInt64
    let phase: LocalSlotPhase
    let state: RuntimeState
    let descriptor: RuntimeDescriptor?
    let runtime: (any ExecutionRuntime)?
    let unavailableReason: String?
    let catalog: [LocalRuntimeCatalogDescriptor]
}

enum RuntimeRegistryError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedRuntimeID(RuntimeID)
    case localRuntimeNotFound(RuntimeID)
    case localRuntimeUnavailable(RuntimeID, reason: String)

    var errorDescription: String? {
        switch self {
        case .unsupportedRuntimeID(let id):
            return String(localized: "Unsupported or malformed runtime identifier '\(id.rawValue)'.")
        case .localRuntimeNotFound(let id):
            return String(localized: "Local runtime '\(id.rawValue)' is not registered.")
        case .localRuntimeUnavailable(_, let reason):
            return reason
        }
    }
}

// MARK: - RuntimeRegistry

/// Central registry and sole strong owner resolving every runtime in MiniHarness:
/// - **Single active local slot (`LocalSlot`)**: manages the local Linux engine (`microterm-wasm`)
///   with explicit admission phase, generation counters, and zero silent fallback masking.
/// - **Multiplexed remote SSH pool**: lazily creates and caches one `SSHRuntimeAdapter` per `SSHHostID`.
/// - **Positive allowlist routing (`RuntimeRoute`)**: malformed or unknown runtime IDs fail closed instead of falling back to local.
actor RuntimeRegistry {
    static let preferredLocalRuntimeDefaultsKey = "dev.miniharness.runtime.preferredLocalKernelID"

    private let sshConfigStore: SSHConfigStore
    private let tailscaleService: TailscaleService?
    private let platformCoordinator: PlatformCoordinator?
    private let userDefaults: UserDefaults

    // MARK: - Local Slot State (Single Source of Truth)

    private var catalogEntries: [RuntimeID: LocalRuntimeCatalogEntry] = [:]
    private var catalogOrder: [RuntimeID] = []
    private var allowedLocalIDs: Set<RuntimeID> = []

    private var preferredLocalRuntimeID: RuntimeID?
    private var effectiveLocalRuntimeID: RuntimeID?
    private var fallbackReason: String?
    private var localGeneration: UInt64 = 1
    private var localPhase: LocalSlotPhase = .unavailable("No local Linux execution runtime is attached.")
    private var activeLocalInstance: (any ExecutionRuntime)?
    private var activeLocalRuntimeState: RuntimeState = .uninitialized
    private var localUnavailableReason: String?
    private var localStateRelayTask: Task<Void, Never>?
    private var localRelayStarted: Bool = false

    private nonisolated let localBroadcaster: StateBroadcaster<ActiveLocalRuntimeSnapshot>

    // MARK: - Remote SSH Pool State

    private var sshRuntimes: [SSHHostID: SSHRuntimeAdapter] = [:]
    private var stateRelayTasks: [SSHHostID: Task<Void, Never>] = [:]
    private var hostGenerations: [SSHHostID: UInt64] = [:]
    private nonisolated let hostStateBroadcaster = StateBroadcaster<[SSHHostID: RuntimeState]>(initialState: [:])

    /// Local catalog initializer (production composition root & routing tests).
    init(
        localCatalog: [LocalRuntimeCatalogEntry],
        localUnavailableReason: String? = nil,
        sshConfigStore: SSHConfigStore,
        tailscaleService: TailscaleService? = nil,
        platformCoordinator: PlatformCoordinator? = nil,
        userDefaultsSuiteName: String? = nil
    ) {
        self.sshConfigStore = sshConfigStore
        self.tailscaleService = tailscaleService
        self.platformCoordinator = platformCoordinator
        let resolvedDefaults = userDefaultsSuiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        self.userDefaults = resolvedDefaults

        var entriesMap: [RuntimeID: LocalRuntimeCatalogEntry] = [:]
        var order: [RuntimeID] = []
        var allowed: Set<RuntimeID> = []
        for entry in localCatalog {
            let id = entry.descriptor.id
            entriesMap[id] = entry
            order.append(id)
            allowed.insert(id)
        }
        self.catalogEntries = entriesMap
        self.catalogOrder = order
        self.allowedLocalIDs = allowed

        let persistedRaw = resolvedDefaults.string(forKey: Self.preferredLocalRuntimeDefaultsKey)
        let persistedID: RuntimeID?
        if let raw = persistedRaw {
            let migrated = RuntimeID(raw).canonicalizedForLocalMigration
            if migrated.rawValue != raw {
                resolvedDefaults.set(migrated.rawValue, forKey: Self.preferredLocalRuntimeDefaultsKey)
            }
            persistedID = migrated
        } else {
            persistedID = nil
        }

        let resolution = Self.resolveInitialLocalSelection(
            persistedPreference: persistedID,
            catalogEntries: entriesMap,
            catalogOrder: order,
            fallbackUnavailableReason: localUnavailableReason
        )
        self.preferredLocalRuntimeID = resolution.preferredID
        self.effectiveLocalRuntimeID = resolution.effectiveID
        self.fallbackReason = resolution.fallbackReason
        self.activeLocalInstance = resolution.instance
        self.localUnavailableReason = resolution.unavailableReason
        self.activeLocalRuntimeState = resolution.instance == nil
            ? .failed(resolution.unavailableReason ?? "No local Linux execution runtime is attached.")
            : .uninitialized
        self.localPhase = resolution.instance == nil
            ? .unavailable(resolution.unavailableReason ?? "No local Linux execution runtime is attached.")
            : .selected

        let initialSnapshot = ActiveLocalRuntimeSnapshot(
            preferredRuntimeID: resolution.preferredID,
            effectiveRuntimeID: resolution.effectiveID,
            fallbackReason: resolution.fallbackReason,
            generation: 1,
            phase: self.localPhase,
            state: self.activeLocalRuntimeState,
            descriptor: resolution.instance?.descriptor,
            runtime: resolution.instance,
            unavailableReason: resolution.unavailableReason,
            catalog: order.compactMap { entriesMap[$0]?.descriptor }
        )
        self.localBroadcaster = StateBroadcaster(initialState: initialSnapshot)
    }

    /// Single-runtime convenience initializer (used by isolated tests injecting one `ExecutionRuntime`).
    init(
        localRuntime: (any ExecutionRuntime)?,
        localUnavailableReason: String? = nil,
        sshConfigStore: SSHConfigStore,
        platformCoordinator: PlatformCoordinator? = nil,
        userDefaultsSuiteName: String? = "dev.miniharness.test.\(UUID().uuidString)"
    ) {
        let catalog: [LocalRuntimeCatalogEntry]
        if let localRuntime {
            let desc = localRuntime.descriptor
            let shutdownCap: RuntimeShutdownCapability = (localRuntime as? any RuntimeEnvironmentManageable)?.shutdownCapability
                ?? .cleanProcessTeardown
            catalog = [
                LocalRuntimeCatalogEntry(
                    id: desc.id,
                    displayName: desc.displayName,
                    subtitle: desc.osSummary,
                    availability: .verified,
                    shutdownCapability: shutdownCap,
                    factory: { localRuntime }
                ),
            ]
        } else {
            catalog = []
        }
        self.init(
            localCatalog: catalog,
            localUnavailableReason: localUnavailableReason,
            sshConfigStore: sshConfigStore,
            platformCoordinator: platformCoordinator,
            userDefaultsSuiteName: userDefaultsSuiteName
        )
    }

    deinit {
        localStateRelayTask?.cancel()
        for task in stateRelayTasks.values {
            task.cancel()
        }
    }

    // MARK: - Synchronous Single-Source-of-Truth Local Read Surface

    nonisolated var activeLocalSnapshot: ActiveLocalRuntimeSnapshot {
        localBroadcaster.currentState
    }

    nonisolated var activeLocalRuntime: (any ExecutionRuntime)? {
        localBroadcaster.currentState.runtime
    }

    nonisolated var activeLocalRuntimeID: RuntimeID? {
        localBroadcaster.currentState.effectiveRuntimeID
    }

    nonisolated var localCatalog: [LocalRuntimeCatalogDescriptor] {
        localBroadcaster.currentState.catalog
    }

    nonisolated var currentLocalGeneration: UInt64 {
        localBroadcaster.currentState.generation
    }

    nonisolated var activeLocalUnavailableReason: String? {
        localBroadcaster.currentState.unavailableReason
    }

    nonisolated func subscribeActiveLocalRuntime() -> AsyncStream<ActiveLocalRuntimeSnapshot> {
        localBroadcaster.subscribe()
    }

    /// Starts observing the active local runtime's state stream (idempotent) and immediately
    /// synchronizes the broadcaster snapshot with the active runtime's current state.
    func startLocalStateRelayIfNeeded() async {
        guard !localRelayStarted else { return }
        localRelayStarted = true
        let gen = localGeneration
        let instance = activeLocalInstance
        installLocalStateRelay(for: instance, generation: gen)
        if let instance {
            let current = await instance.currentState
            recordLocalState(current, forGeneration: gen)
        }
    }

    // MARK: - SSH State Subscriptions

    nonisolated var currentHostStates: [SSHHostID: RuntimeState] {
        hostStateBroadcaster.currentState
    }

    nonisolated func subscribeHostStates() -> AsyncStream<[SSHHostID: RuntimeState]> {
        hostStateBroadcaster.subscribe()
    }

    nonisolated func state(for hostID: SSHHostID) -> RuntimeState {
        hostStateBroadcaster.currentState[hostID] ?? .uninitialized
    }

    // MARK: - Routing (Positive Allowlist + Exact vs Session Resolution)

    nonisolated func route(for runtimeID: RuntimeID) -> RuntimeRoute {
        let extraIDs = Set(localBroadcaster.currentState.catalog.map(\.id))
        return runtimeID.route(additionalLocalIDs: extraIDs)
    }

    /// Strict exact-ID lookup that NEVER redirects a stale local runtime ID to a different active engine.
    /// Use for cleanup, `releaseSession`, process termination, and explicit teardown.
    func existingRuntime(exactID runtimeID: RuntimeID) -> (any ExecutionRuntime)? {
        let canonical = runtimeID.canonicalizedForLocalMigration
        switch canonical.route(additionalLocalIDs: allowedLocalIDs) {
        case .ssh(let hostID):
            return sshRuntimes[hostID]
        case .local:
            guard effectiveLocalRuntimeID == canonical else { return nil }
            return activeLocalInstance
        case .unsupported:
            return nil
        }
    }

    /// Backwards-compatible alias delegating to exact-ID lookup for cleanup safety.
    func existingRuntime(for runtimeID: RuntimeID) -> (any ExecutionRuntime)? {
        existingRuntime(exactID: runtimeID)
    }

    /// Resolves the runtime for executing a session bound to `runtimeID`, enforcing the local admission barrier
    /// and positive allowlist routing (malformed/unknown IDs throw `RuntimeRegistryError.unsupportedRuntimeID`).
    func resolveSessionRuntime(for runtimeID: RuntimeID) async throws -> (runtime: any ExecutionRuntime, localGeneration: UInt64?) {
        await startLocalStateRelayIfNeeded()
        switch runtimeID.route(additionalLocalIDs: allowedLocalIDs) {
        case .ssh(let hostID):
            let adapter = try await sshRuntime(for: hostID)
            return (adapter, nil)
        case .local:
            guard localPhase.allowsLocalAdmission else {
                if case .unavailable(let reason) = localPhase {
                    throw AppContainerError.runtimeUnavailable(reason)
                }
                throw AppContainerError.runtimeUnavailable(
                    localUnavailableReason ?? "Local Linux runtime is currently unavailable."
                )
            }
            guard let instance = activeLocalInstance else {
                throw AppContainerError.runtimeUnavailable(
                    localUnavailableReason ?? "No local Linux execution runtime is attached."
                )
            }
            return (instance, localGeneration)
        case .unsupported:
            throw RuntimeRegistryError.unsupportedRuntimeID(runtimeID)
        }
    }

    func runtime(for runtimeID: RuntimeID) async throws -> any ExecutionRuntime {
        try await resolveSessionRuntime(for: runtimeID).runtime
    }

    /// Marks the currently active local runtime as `.verified` in the catalog after a successful boot.
    func markLocalRuntimeVerified(_ runtimeID: RuntimeID, generation: UInt64) {
        guard generation == localGeneration,
              let entry = catalogEntries[runtimeID],
              entry.descriptor.availability == .eligible else {
            return
        }
        catalogEntries[runtimeID] = LocalRuntimeCatalogEntry(
            id: entry.descriptor.id,
            displayName: entry.descriptor.displayName,
            subtitle: entry.descriptor.subtitle,
            availability: .verified,
            shutdownCapability: entry.descriptor.shutdownCapability,
            factory: entry.factory
        )
        publishLocalSnapshot()
    }

    // MARK: - Remote SSH Pool

    func sshRuntime(for hostID: SSHHostID) async throws -> SSHRuntimeAdapter {
        if let existing = sshRuntimes[hostID] {
            return existing
        }
        guard let profile = sshConfigStore.host(id: hostID) else {
            throw RuntimeError.notReady(currentState: .failed("SSH host profile not found."))
        }

        let generation = (hostGenerations[hostID] ?? 0) &+ 1
        hostGenerations[hostID] = generation

        let adapter = SSHRuntimeAdapter(
            profile: profile,
            configStore: sshConfigStore,
            tailscaleService: tailscaleService
        )
        sshRuntimes[hostID] = adapter

        let stream = adapter.subscribeState()
        stateRelayTasks[hostID]?.cancel()
        stateRelayTasks[hostID] = Task { [weak self] in
            for await state in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                await self.recordHostState(hostID: hostID, generation: generation, state: state)
            }
        }
        recordHostState(hostID: hostID, generation: generation, state: .uninitialized)

        await platformCoordinator?.registerSecondaryRuntime(adapter)

        guard hostGenerations[hostID] == generation, sshRuntimes[hostID] === adapter else {
            throw RuntimeError.connectionLost(reason: "SSH host '\(profile.displayName)' was invalidated during initialization.")
        }

        return adapter
    }

    func invalidateSSHRuntime(for hostID: SSHHostID) async {
        let nextGeneration = (hostGenerations[hostID] ?? 0) &+ 1
        hostGenerations[hostID] = nextGeneration

        stateRelayTasks.removeValue(forKey: hostID)?.cancel()
        let removedAdapter = sshRuntimes.removeValue(forKey: hostID)

        var states = hostStateBroadcaster.currentState
        if states.removeValue(forKey: hostID) != nil {
            hostStateBroadcaster.send(states)
        }

        if let adapter = removedAdapter {
            await platformCoordinator?.detachRuntime(adapter.descriptor.id, fallbackPrimary: activeLocalInstance)
            await adapter.shutdown()
        }
    }

    func shutdownAllSSH() async {
        let ids = Array(sshRuntimes.keys)
        for id in ids {
            await invalidateSSHRuntime(for: id)
        }
    }

    func shutdownAll() async {
        await shutdownAllSSH()
        localStateRelayTask?.cancel()
        localStateRelayTask = nil
        if let activeLocalInstance {
            if let trackable = activeLocalInstance as? any RuntimeStopReasonTrackable {
                await trackable.shutdown(reason: .userRequested)
            } else {
                await activeLocalInstance.shutdown()
            }
        }
    }

    // MARK: - Internal Helpers

    private func installLocalStateRelay(for runtime: (any ExecutionRuntime)?, generation: UInt64) {
        localStateRelayTask?.cancel()
        localStateRelayTask = nil
        guard let runtime else { return }

        let stream = runtime.subscribeState()
        localStateRelayTask = Task { [weak self] in
            for await state in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                await self.recordLocalState(state, forGeneration: generation)
            }
        }
    }

    private func recordLocalState(_ state: RuntimeState, forGeneration generation: UInt64) {
        guard generation == localGeneration else { return }
        let nextPhase = Self.slotPhase(for: state)
        if activeLocalRuntimeState == state && localPhase == nextPhase {
            return
        }
        activeLocalRuntimeState = state
        localPhase = nextPhase
        if case .ready = state, let id = effectiveLocalRuntimeID,
           let entry = catalogEntries[id],
           entry.descriptor.availability == .eligible {
            catalogEntries[id] = LocalRuntimeCatalogEntry(
                id: entry.descriptor.id,
                displayName: entry.descriptor.displayName,
                subtitle: entry.descriptor.subtitle,
                availability: .verified,
                shutdownCapability: entry.descriptor.shutdownCapability,
                factory: entry.factory
            )
        }
        publishLocalSnapshot()
    }

    private func publishLocalSnapshot() {
        let snapshot = ActiveLocalRuntimeSnapshot(
            preferredRuntimeID: preferredLocalRuntimeID,
            effectiveRuntimeID: effectiveLocalRuntimeID,
            fallbackReason: fallbackReason,
            generation: localGeneration,
            phase: localPhase,
            state: activeLocalRuntimeState,
            descriptor: activeLocalInstance?.descriptor,
            runtime: activeLocalInstance,
            unavailableReason: localUnavailableReason,
            catalog: catalogOrder.compactMap { catalogEntries[$0]?.descriptor }
        )
        localBroadcaster.send(snapshot)
    }

    private func recordHostState(hostID: SSHHostID, generation: UInt64, state: RuntimeState) {
        guard hostGenerations[hostID] == generation else { return }
        var states = hostStateBroadcaster.currentState
        if states[hostID] == state { return }
        states[hostID] = state
        hostStateBroadcaster.send(states)
    }

    private static func slotPhase(for state: RuntimeState) -> LocalSlotPhase {
        switch state {
        case .uninitialized: return .selected
        case .preparing, .booting: return .booting
        case .ready, .suspended: return .ready
        case .shuttingDown, .stopped: return .stopped
        case .failed(let msg): return .failed(msg)
        }
    }

    private struct InitialLocalSelection {
        let preferredID: RuntimeID?
        let effectiveID: RuntimeID?
        let fallbackReason: String?
        let instance: (any ExecutionRuntime)?
        let unavailableReason: String?
    }

    private static func resolveInitialLocalSelection(
        persistedPreference: RuntimeID?,
        catalogEntries: [RuntimeID: LocalRuntimeCatalogEntry],
        catalogOrder: [RuntimeID],
        fallbackUnavailableReason: String?
    ) -> InitialLocalSelection {
        // 1. Honor persisted preference if it is registered and selectable (never silently overwrite preference).
        if let preferred = persistedPreference,
           let entry = catalogEntries[preferred] {
            if entry.descriptor.availability.isSelectable, let factory = entry.factory {
                do {
                    let instance = try factory()
                    return InitialLocalSelection(
                        preferredID: preferred,
                        effectiveID: preferred,
                        fallbackReason: nil,
                        instance: instance,
                        unavailableReason: nil
                    )
                } catch {
                    let reason = error.localizedDescription
                    return resolveFallback(
                        preferredID: preferred,
                        reason: reason,
                        catalogEntries: catalogEntries,
                        catalogOrder: catalogOrder,
                        defaultUnavailable: fallbackUnavailableReason
                    )
                }
            } else {
                let reason = entry.descriptor.availability.unavailableReason
                    ?? "Preferred runtime '\(entry.descriptor.displayName)' is unavailable on this device."
                return resolveFallback(
                    preferredID: preferred,
                    reason: reason,
                    catalogEntries: catalogEntries,
                    catalogOrder: catalogOrder,
                    defaultUnavailable: fallbackUnavailableReason
                )
            }
        }

        // 2. No persisted preference (or unrecognized stale key): pick first selectable local engine.
        for id in catalogOrder {
            guard let entry = catalogEntries[id],
                  entry.descriptor.availability.isSelectable,
                  let factory = entry.factory else {
                continue
            }
            if let instance = try? factory() {
                return InitialLocalSelection(
                    preferredID: persistedPreference ?? id,
                    effectiveID: id,
                    fallbackReason: nil,
                    instance: instance,
                    unavailableReason: nil
                )
            }
        }

        let firstUnavailable = catalogOrder
            .compactMap { catalogEntries[$0]?.descriptor.availability.unavailableReason }
            .first
        return InitialLocalSelection(
            preferredID: persistedPreference,
            effectiveID: nil,
            fallbackReason: nil,
            instance: nil,
            unavailableReason: fallbackUnavailableReason ?? firstUnavailable ?? "No local Linux execution runtime is attached."
        )
    }

    private static func resolveFallback(
        preferredID: RuntimeID,
        reason: String,
        catalogEntries: [RuntimeID: LocalRuntimeCatalogEntry],
        catalogOrder: [RuntimeID],
        defaultUnavailable: String?
    ) -> InitialLocalSelection {
        for id in catalogOrder where id != preferredID {
            guard let entry = catalogEntries[id],
                  entry.descriptor.availability.isSelectable,
                  let factory = entry.factory,
                  let instance = try? factory() else {
                continue
            }
            return InitialLocalSelection(
                preferredID: preferredID,
                effectiveID: id,
                fallbackReason: reason,
                instance: instance,
                unavailableReason: nil
            )
        }
        return InitialLocalSelection(
            preferredID: preferredID,
            effectiveID: nil,
            fallbackReason: reason,
            instance: nil,
            unavailableReason: defaultUnavailable ?? reason
        )
    }
}
