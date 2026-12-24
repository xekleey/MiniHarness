import Foundation
import MiniRuntimeSPI
import Observation

/// Single source of truth owning all interactive terminal ViewModels across the app:
/// - Persistent per-session terminals (`.session(SessionID)`) with deterministic LRU caching (max 3),
///   synchronously resolved on demand so opening a session terminal sheet can never stall on `nil`.
/// - Ephemeral terminals (`makeEphemeralTerminal(workingDirectory:)`) for Workspace folders and `/root`,
///   cleanly torn down when their presenting sheet dismisses.
@MainActor
@Observable
final class TerminalSessionManager {
    private let container: AppContainer
    private let maxCachedSessionTerminals: Int

    private(set) var sessionTerminals: [SessionID: InteractiveTerminalViewModel] = [:]
    @ObservationIgnored private var lruOrder: [SessionID] = []
    @ObservationIgnored private var hostStateObserverTask: Task<Void, Never>?
    @ObservationIgnored private var hostConfigObserverTask: Task<Void, Never>?
    @ObservationIgnored private var localRuntimeObserverTask: Task<Void, Never>?
    @ObservationIgnored private var lastHostStates: [SSHHostID: RuntimeState] = [:]
    @ObservationIgnored private var lastLocalGeneration: UInt64 = 0
    @ObservationIgnored private var lastLocalState: RuntimeState = .uninitialized

    init(container: AppContainer, maxCachedSessionTerminals: Int = 3) {
        self.container = container
        self.maxCachedSessionTerminals = max(1, maxCachedSessionTerminals)
        self.lastHostStates = container.runtimeRegistry.currentHostStates
        let localSnap = container.runtimeRegistry.activeLocalSnapshot
        self.lastLocalGeneration = localSnap.generation
        self.lastLocalState = localSnap.state
        startObservingSSHHostLifecycle()
        startObservingLocalRuntimeLifecycle()
    }

    deinit {
        hostStateObserverTask?.cancel()
        hostConfigObserverTask?.cancel()
        localRuntimeObserverTask?.cancel()
    }

    /// Synchronously returns the cached terminal for `sessionID` or creates a new one immediately.
    /// Never returns `nil`.
    func sessionTerminal(
        for sessionID: SessionID,
        runtimeID: RuntimeID? = nil,
        workingDirectory: String
    ) -> InteractiveTerminalViewModel {
        let resolvedRuntimeID = runtimeID ?? container.activeLocalRuntimeID ?? .defaultLocal
        let normalizedDir = resolvedRuntimeID.isRemoteSSH
            ? SSHWorkspaceEntry.normalizeRemotePath(workingDirectory)
            : GuestPathResolver.normalizeLexicalAbsolutePath(workingDirectory)
        if let existing = sessionTerminals[sessionID],
           existing.runtimeID == resolvedRuntimeID,
           existing.workingDirectory == normalizedDir {
            touchLRU(sessionID)
            return existing
        }
        if let stale = sessionTerminals.removeValue(forKey: sessionID) {
            Task { await stale.cleanup() }
        }

        let created = InteractiveTerminalViewModel(
            container: container,
            runtimeID: resolvedRuntimeID,
            sessionID: sessionID,
            workingDirectory: normalizedDir
        )
        sessionTerminals[sessionID] = created
        touchLRU(sessionID)
        return created
    }

    /// Creates a fresh ephemeral terminal (for Workspace folder menu, SSH workspace, or Linux Runtime `/root` shell).
    /// Call `cleanup()` when the presenting sheet dismisses.
    func makeEphemeralTerminal(
        runtimeID: RuntimeID? = nil,
        workingDirectory: String
    ) -> InteractiveTerminalViewModel {
        let resolvedRuntimeID = runtimeID ?? container.activeLocalRuntimeID ?? .defaultLocal
        let normalizedDir = resolvedRuntimeID.isRemoteSSH
            ? SSHWorkspaceEntry.normalizeRemotePath(workingDirectory)
            : GuestPathResolver.normalizeLexicalAbsolutePath(workingDirectory)
        return InteractiveTerminalViewModel(
            container: container,
            runtimeID: resolvedRuntimeID,
            sessionID: nil,
            workingDirectory: normalizedDir
        )
    }

    /// Explicitly awaits teardown of every local (non-SSH) cached terminal and its in-flight connect task.
    /// Called directly by `AppContainer.switchLocalRuntime(to:)` as a deterministic barrier.
    func closeLocalTerminalsAndAwait() async {
        let localIDs = sessionTerminals
            .filter { !$0.value.runtimeID.isRemoteSSH }
            .map(\.key)
        var removedVMs: [InteractiveTerminalViewModel] = []
        for id in localIDs {
            lruOrder.removeAll { $0 == id }
            if let vm = sessionTerminals.removeValue(forKey: id) {
                removedVMs.append(vm)
            }
        }
        for vm in removedVMs {
            await vm.cleanup()
        }
    }

    func closeLocalTerminals() {
        let localIDs = sessionTerminals
            .filter { !$0.value.runtimeID.isRemoteSSH }
            .map(\.key)
        for id in localIDs {
            closeSessionTerminal(id)
        }
    }

    /// Tears down and removes all cached session terminals attached to `hostID`.
    func closeTerminals(forHost hostID: SSHHostID) {
        let targetRuntimeID = RuntimeID.ssh(hostID: hostID)
        let matchingIDs = sessionTerminals
            .filter { $0.value.runtimeID == targetRuntimeID }
            .map(\.key)
        for sessionID in matchingIDs {
            closeSessionTerminal(sessionID)
        }
    }

    /// Tears down and removes the cached terminal for `sessionID`, if any.
    func closeSessionTerminal(_ sessionID: SessionID) {
        lruOrder.removeAll { $0 == sessionID }
        if let removed = sessionTerminals.removeValue(forKey: sessionID) {
            Task { await removed.cleanup() }
        }
    }

    /// Removes cached terminals whose sessions no longer exist.
    func pruneDeletedSessions(keeping validSessionIDs: Set<SessionID>) {
        let staleIDs = sessionTerminals.keys.filter { !validSessionIDs.contains($0) }
        for id in staleIDs {
            closeSessionTerminal(id)
        }
    }

    /// Closes all cached session terminals (e.g. rootfs reset or app shutdown).
    func closeAll() {
        hostStateObserverTask?.cancel()
        hostStateObserverTask = nil
        hostConfigObserverTask?.cancel()
        hostConfigObserverTask = nil
        localRuntimeObserverTask?.cancel()
        localRuntimeObserverTask = nil
        let all = Array(sessionTerminals.values)
        sessionTerminals.removeAll()
        lruOrder.removeAll()
        for vm in all {
            Task { await vm.cleanup() }
        }
    }

    private func startObservingLocalRuntimeLifecycle() {
        let localStream = container.runtimeRegistry.subscribeActiveLocalRuntime()
        localRuntimeObserverTask = Task { @MainActor [weak self] in
            for await snap in localStream {
                guard let self, !Task.isCancelled else { return }
                let prevGen = self.lastLocalGeneration
                let prevState = self.lastLocalState
                self.lastLocalGeneration = snap.generation
                self.lastLocalState = snap.state

                let switchedEngine = snap.generation != prevGen
                let didDrop: Bool
                switch snap.state {
                case .stopped, .failed, .shuttingDown:
                    didDrop = prevState.isReady
                default:
                    didDrop = false
                }
                if switchedEngine || didDrop {
                    self.closeLocalTerminals()
                }
            }
        }
    }

    // MARK: - Unidirectional SSH Host Disconnect Observation

    private func startObservingSSHHostLifecycle() {
        let stateStream = container.runtimeRegistry.subscribeHostStates()
        hostStateObserverTask = Task { @MainActor [weak self] in
            for await states in stateStream {
                guard let self, !Task.isCancelled else { return }
                // Evict cached terminals for hosts that were invalidated or dropped out of ready state.
                let previous = self.lastHostStates
                self.lastHostStates = states

                for (hostID, oldState) in previous {
                    let newState = states[hostID]
                    let didDrop: Bool
                    switch newState {
                    case nil, .stopped, .failed, .shuttingDown:
                        didDrop = oldState.isReady || newState == nil
                    case .uninitialized:
                        didDrop = oldState.isReady
                    default:
                        didDrop = false
                    }
                    if didDrop {
                        self.closeTerminals(forHost: hostID)
                    }
                }
            }
        }

        let configStream = container.sshConfigStore.subscribe()
        hostConfigObserverTask = Task { @MainActor [weak self] in
            for await snap in configStream {
                guard let self, !Task.isCancelled else { return }
                let validHostIDs = Set(snap.hosts.map(\.id))
                let staleSessionIDs = self.sessionTerminals.compactMap { sessionID, vm -> SessionID? in
                    guard let hostID = vm.runtimeID.sshHostID, !validHostIDs.contains(hostID) else {
                        return nil
                    }
                    return sessionID
                }
                for sid in staleSessionIDs {
                    self.closeSessionTerminal(sid)
                }
            }
        }
    }

    // MARK: - Private LRU

    private func touchLRU(_ sessionID: SessionID) {
        lruOrder.removeAll { $0 == sessionID }
        lruOrder.append(sessionID)

        while lruOrder.count > maxCachedSessionTerminals {
            let evictedID = lruOrder.removeFirst()
            if evictedID != sessionID,
               let evicted = sessionTerminals.removeValue(forKey: evictedID) {
                Task { await evicted.cleanup() }
            }
        }
    }
}
