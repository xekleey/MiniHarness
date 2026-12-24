import Foundation
import MiniAgentCore
import MiniRuntimeSPI

/// Dedicated single-flight registry for active `AgentSessionDriver` and `PureChatEngine` instances.
///
/// Guarantees:
/// - **True single-flight deduplication**: registers the in-flight creation `Task` synchronously BEFORE
///   any `await` so concurrent UI/send callers never spawn duplicate drivers or ACP subprocesses.
/// - **Zero resurrection**: cancelling/evicting/invalidating a session bumps its generation so an
///   in-flight creation task finishing later never re-inserts a stale driver.
/// - **Bounded memory**: evicts idle drivers and pure-chat engines on OS memory warnings and recycles
///   stale built-in orchestrators when LLM endpoint/context settings change.
@MainActor
final class SessionDriverRegistry {
    private let platformCoordinator: PlatformCoordinator

    private var drivers: [SessionID: any AgentSessionDriver] = [:]
    private var inFlightDrivers: [SessionID: (token: UUID, localGeneration: UInt64?, task: Task<any AgentSessionDriver, Error>)] = [:]
    private var sessionGenerations: [SessionID: UInt64] = [:]
    private var staleBuiltInSessions: Set<SessionID> = []
    private var activeLocalGeneration: UInt64 = 0

    private var pureChatEngines: [PureChatID: PureChatEngine] = [:]
    private var inFlightPureChats: [PureChatID: (token: UUID, task: Task<PureChatEngine, Error>)] = [:]
    private var pureChatGenerations: [PureChatID: UInt64] = [:]

    init(platformCoordinator: PlatformCoordinator) {
        self.platformCoordinator = platformCoordinator
    }

    // MARK: - Agent Session Drivers

    func existingDriver(for sessionID: SessionID) -> (any AgentSessionDriver)? {
        if staleBuiltInSessions.contains(sessionID),
           let existing = drivers[sessionID],
           existing is AgentOrchestrator,
           !existing.currentSnapshot.phase.isExecuting,
           existing.currentSnapshot.queuedPrompts.isEmpty {
            staleBuiltInSessions.remove(sessionID)
            drivers.removeValue(forKey: sessionID)
            let coord = platformCoordinator
            Task { await coord.unregisterDriver(sessionID: sessionID) }
            return nil
        }
        return drivers[sessionID]
    }

    func existingOrchestrator(for sessionID: SessionID) -> AgentOrchestrator? {
        existingDriver(for: sessionID) as? AgentOrchestrator
    }

    func allDrivers() -> [SessionID: any AgentSessionDriver] {
        drivers
    }

    func driver(
        for sessionID: SessionID,
        syncWithStore: Bool = true,
        localGeneration: UInt64? = nil,
        factory: @escaping @MainActor () async throws -> any AgentSessionDriver
    ) async throws -> any AgentSessionDriver {
        // Recycle previously busy built-in orchestrator if LLM settings changed and it is now idle with no queued prompts.
        if staleBuiltInSessions.contains(sessionID),
           let existing = drivers[sessionID],
           existing is AgentOrchestrator,
           !existing.currentSnapshot.phase.isExecuting,
           existing.currentSnapshot.queuedPrompts.isEmpty {
            staleBuiltInSessions.remove(sessionID)
            drivers.removeValue(forKey: sessionID)
            await platformCoordinator.unregisterDriver(sessionID: sessionID)
        }

        if let existing = drivers[sessionID] {
            return existing
        }
        if let inFlight = inFlightDrivers[sessionID] {
            return try await inFlight.task.value
        }

        // Register in-flight task SYNCHRONOUSLY before any `await` inside `factory`.
        let token = UUID()
        let generation = sessionGenerations[sessionID] ?? 0
        let capturedLocalGen = localGeneration
        if let capturedLocalGen, capturedLocalGen > activeLocalGeneration {
            activeLocalGeneration = capturedLocalGen
        }
        let task = Task<any AgentSessionDriver, Error> { @MainActor [weak self] in
            let created = try await factory()
            if syncWithStore {
                _ = try await created.syncFromStore()
            }

            guard let self else {
                await created.disconnect()
                throw CancellationError()
            }
            let localGenValid = capturedLocalGen == nil || capturedLocalGen == self.activeLocalGeneration
            guard !Task.isCancelled,
                  (self.sessionGenerations[sessionID] ?? 0) == generation,
                  localGenValid else {
                await created.disconnect()
                throw CancellationError()
            }
            self.drivers[sessionID] = created
            await self.platformCoordinator.registerDriver(created)
            return created
        }

        inFlightDrivers[sessionID] = (token, capturedLocalGen, task)
        defer {
            if inFlightDrivers[sessionID]?.token == token {
                inFlightDrivers.removeValue(forKey: sessionID)
            }
        }
        return try await task.value
    }

    /// True if any local (non-SSH) driver is currently executing a turn, holding queued prompts, or mid-construction.
    func hasExecutingOrQueuedLocalDriver() -> Bool {
        for driver in drivers.values where !driver.runtimeID.isRemoteSSH {
            let snap = driver.currentSnapshot
            if snap.phase.isExecuting || !snap.queuedPrompts.isEmpty {
                return true
            }
        }
        return false
    }

    /// Atomically advances the local driver generation barrier, cancels and awaits any in-flight local driver
    /// factories, and disconnects/evicts all local drivers while leaving remote SSH/ACP drivers untouched.
    func evictLocalDrivers(nextLocalGeneration: UInt64? = nil) async {
        if let nextLocalGeneration, nextLocalGeneration > activeLocalGeneration {
            activeLocalGeneration = nextLocalGeneration
        } else {
            activeLocalGeneration &+= 1
        }

        let inFlightLocalEntries = inFlightDrivers.filter { $0.value.localGeneration != nil }
        for (id, entry) in inFlightLocalEntries {
            sessionGenerations[id, default: 0] &+= 1
            inFlightDrivers.removeValue(forKey: id)
            entry.task.cancel()
        }
        for (_, entry) in inFlightLocalEntries {
            _ = try? await entry.task.value
        }

        let localSessionIDs = drivers.compactMap { id, driver -> SessionID? in
            driver.runtimeID.isRemoteSSH ? nil : id
        }
        for id in localSessionIDs {
            try? await evictSession(id, force: true)
        }
    }

    /// Evicts a single session's driver. When `force == false`, throws if a turn is currently executing.
    func evictSession(_ sessionID: SessionID, force: Bool) async throws {
        if !force, let existing = drivers[sessionID], existing.currentSnapshot.phase.isExecuting {
            throw AppContainerError.sessionCannotBeDeletedWhileActive(sessionID)
        }
        sessionGenerations[sessionID, default: 0] &+= 1
        staleBuiltInSessions.remove(sessionID)
        if let inFlight = inFlightDrivers.removeValue(forKey: sessionID) {
            inFlight.task.cancel()
        }
        if let driver = drivers.removeValue(forKey: sessionID) {
            if driver.currentSnapshot.phase.isExecuting || !driver.currentSnapshot.queuedPrompts.isEmpty {
                await driver.cancelCurrentTurn(reason: "Session invalidated", clearQueue: true)
            }
            await driver.disconnect()
            await platformCoordinator.unregisterDriver(sessionID: sessionID)
        }
    }

    /// Cancels in-flight tasks and active turns, disconnects, and evicts every driver targeting `hostID`.
    func invalidateHost(_ hostID: SSHHostID) async {
        let targetRuntimeID = RuntimeID.ssh(hostID: hostID)

        // Cancel any in-flight drivers whose session belongs to this host (or bump generation safely).
        let matchingIDs = drivers.compactMap { id, driver -> SessionID? in
            (driver.runtimeID == targetRuntimeID || driver.currentSnapshot.projection?.activeRuntimeID == targetRuntimeID)
                ? id : nil
        }
        for id in matchingIDs {
            try? await evictSession(id, force: true)
        }
    }

    /// Cancels active turns, disconnects, and evicts every `DirectACPAgentDriver` bound to `profileID`.
    func invalidateExternalAgent(profileID: UUID) async {
        let targetDriverID = AgentDriverID.acp(profileID: profileID)
        let matchingIDs = drivers.compactMap { id, driver -> SessionID? in
            driver.driverID == targetDriverID ? id : nil
        }
        for id in matchingIDs {
            try? await evictSession(id, force: true)
        }
    }

    /// Recycles idle built-in orchestrators and pure-chat engines when LLM config/context settings change,
    /// marking any currently executing or queue-holding built-in orchestrators for deferred recycle once drained.
    func recycleBuiltInAndPureChatsAfterLLMConfigChange() async {
        for (id, driver) in drivers {
            guard driver is AgentOrchestrator else { continue }
            let snap = driver.currentSnapshot
            if snap.phase.isExecuting || !snap.queuedPrompts.isEmpty {
                staleBuiltInSessions.insert(id)
            } else {
                staleBuiltInSessions.remove(id)
                drivers.removeValue(forKey: id)
                await platformCoordinator.unregisterDriver(sessionID: id)
            }
        }

        let idlePureChatIDs = pureChatEngines.compactMap { id, engine -> PureChatID? in
            let snap = engine.currentSnapshot
            return (snap.phase.isExecuting || !snap.queuedPrompts.isEmpty) ? nil : id
        }
        for id in idlePureChatIDs {
            pureChatEngines.removeValue(forKey: id)
            await platformCoordinator.unregisterPureChatEngine(chatID: id)
        }
    }

    /// Evicts idle drivers (disconnecting idle ACP subprocesses) and idle pure-chat engines under memory pressure.
    func evictIdleOnMemoryWarning() async {
        let idleDriverIDs = drivers.compactMap { id, driver -> SessionID? in
            let snap = driver.currentSnapshot
            return (snap.phase.isExecuting || !snap.queuedPrompts.isEmpty) ? nil : id
        }
        for id in idleDriverIDs {
            if let driver = drivers.removeValue(forKey: id) {
                staleBuiltInSessions.remove(id)
                await driver.disconnect()
                await platformCoordinator.unregisterDriver(sessionID: id)
            }
        }

        let idleChatIDs = pureChatEngines.compactMap { id, engine -> PureChatID? in
            let snap = engine.currentSnapshot
            return (snap.phase.isExecuting || !snap.queuedPrompts.isEmpty) ? nil : id
        }
        for id in idleChatIDs {
            pureChatEngines.removeValue(forKey: id)
            await platformCoordinator.unregisterPureChatEngine(chatID: id)
        }
    }

    func activeCacheMetrics() -> [SessionID: SessionCacheMetrics] {
        var result: [SessionID: SessionCacheMetrics] = [:]
        for (id, driver) in drivers {
            result[id] = driver.currentSnapshot.cacheMetrics
        }
        return result
    }

    // MARK: - Pure Chat Engines

    func existingPureChatEngine(for chatID: PureChatID) -> PureChatEngine? {
        pureChatEngines[chatID]
    }

    func pureChatEngine(
        for chatID: PureChatID,
        factory: @escaping @MainActor () async throws -> PureChatEngine
    ) async throws -> PureChatEngine {
        if let existing = pureChatEngines[chatID] {
            return existing
        }
        if let inFlight = inFlightPureChats[chatID] {
            return try await inFlight.task.value
        }

        let token = UUID()
        let generation = pureChatGenerations[chatID] ?? 0
        let task = Task<PureChatEngine, Error> { @MainActor [weak self] in
            let created = try await factory()
            _ = try await created.syncFromStore()

            guard let self, !Task.isCancelled, (self.pureChatGenerations[chatID] ?? 0) == generation else {
                throw CancellationError()
            }
            self.pureChatEngines[chatID] = created
            await self.platformCoordinator.registerPureChatEngine(created)
            return created
        }

        inFlightPureChats[chatID] = (token, task)
        defer {
            if inFlightPureChats[chatID]?.token == token {
                inFlightPureChats.removeValue(forKey: chatID)
            }
        }
        return try await task.value
    }

    func evictPureChat(_ chatID: PureChatID) async throws {
        if let existing = pureChatEngines[chatID], existing.currentSnapshot.phase.isExecuting {
            throw PureChatError.notIdleForMutation(operation: "delete")
        }
        pureChatGenerations[chatID, default: 0] &+= 1
        if let inFlight = inFlightPureChats.removeValue(forKey: chatID) {
            inFlight.task.cancel()
        }
        if let engine = pureChatEngines.removeValue(forKey: chatID) {
            if engine.currentSnapshot.phase.isExecuting || !engine.currentSnapshot.queuedPrompts.isEmpty {
                await engine.cancelCurrentTurn(reason: "Chat deleted", clearQueue: true)
            }
            await platformCoordinator.unregisterPureChatEngine(chatID: chatID)
        }
    }

    // MARK: - Full Shutdown

    func shutdownAll() async {
        for (_, inFlight) in inFlightDrivers {
            inFlight.task.cancel()
        }
        inFlightDrivers.removeAll()
        staleBuiltInSessions.removeAll()

        let currentDrivers = drivers
        drivers.removeAll()
        for (id, driver) in currentDrivers {
            await driver.cancelCurrentTurn(reason: "Application shutting down", clearQueue: true)
            await driver.disconnect()
            await platformCoordinator.unregisterDriver(sessionID: id)
        }

        for (_, inFlight) in inFlightPureChats {
            inFlight.task.cancel()
        }
        inFlightPureChats.removeAll()

        let currentChats = pureChatEngines
        pureChatEngines.removeAll()
        for (id, engine) in currentChats {
            await engine.cancelCurrentTurn(reason: "Application shutting down", clearQueue: true)
            await platformCoordinator.unregisterPureChatEngine(chatID: id)
        }
    }
}
