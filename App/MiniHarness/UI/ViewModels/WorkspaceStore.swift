import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - Unpersisted Workspace Session Draft

struct WorkspaceSessionDraft: Equatable, Sendable {
    let sessionID: SessionID
    let title: String
    let runtimeID: RuntimeID
    let workingDirectory: String
    let workspaceBinding: SessionWorkspaceBinding
    var agentDriverID: AgentDriverID
    let createdAt: Date

    init(
        sessionID: SessionID,
        title: String,
        runtimeID: RuntimeID = .defaultLocal,
        workingDirectory: String,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        agentDriverID: AgentDriverID = .builtIn,
        createdAt: Date = Date()
    ) {
        self.sessionID = sessionID
        self.title = title
        self.runtimeID = runtimeID
        self.workingDirectory = workingDirectory
        self.workspaceBinding = workspaceBinding
        self.agentDriverID = agentDriverID
        self.createdAt = createdAt
    }

    var isIsolatedSession: Bool { workspaceBinding.isIsolated }
}

/// Root `@MainActor @Observable` presentation store projecting `AppContainer` state
/// into frame-throttled immutable snapshots (`AppGlobalStatusProjection` & `SessionDetailProjection`).
@MainActor
@Observable
final class WorkspaceStore {
    let container: AppContainer
    let resourceResolver: ResourceURLResolver
    @ObservationIgnored let liveStreamChannel = LiveStreamChannel()
    @ObservationIgnored let subagentProgressChannel = SubagentProgressChannel()
    @ObservationIgnored let composerDraftStore = ComposerDraftStore<SessionID>()

    // MARK: - Projected Immutable UI State

    private(set) var sessions: [SessionProjection] = []
    private(set) var workspaces: [Workspace] = []
    private(set) var localFolders: [WorkspaceFolder] = []
    private(set) var sshHosts: [SSHHostProfile] = []
    private(set) var sshKeys: [SSHKeyProfile] = []
    private(set) var sshHostStates: [SSHHostID: RuntimeState] = [:]
    private(set) var draftSession: WorkspaceSessionDraft?
    var selectedSessionID: SessionID?
    private(set) var activeSessionDetail: SessionDetailProjection?
    private(set) var globalStatus: AppGlobalStatusProjection
    private(set) var availableLLMProfiles: [LLMProviderProfile] = []
    private(set) var activeSelection: ActiveModelSelection?
    private(set) var llmProfileHasKeyByID: [UUID: Bool] = [:]

    var activeErrorBanner: String?
    var isBootingRuntime: Bool = false
    var isCompactingContext: Bool = false
    var homeMode: WorkspaceHomeMode {
        didSet {
            UserDefaults.standard.set(homeMode.rawValue, forKey: WorkspaceHomeMode.defaultsKey)
        }
    }

    // MARK: - Private Observation State

    private static let maxRemotePreviewBytes = 16 * 1024 * 1024

    private var globalObserverTasks: [Task<Void, Never>] = []
    private var localRuntimeObserverTask: Task<Void, Never>?
    private var sessionRuntimeObserverTask: Task<Void, Never>?
    private var autoBootTask: Task<Void, Never>?
    private var autoBootToken: UUID?
    private var lastObservedLocalGeneration: UInt64?
    private var observedSessionRuntimeID: RuntimeID?
    private var observedSessionRuntimeEffectiveID: RuntimeID?
    private var activeSessionRuntimeState: RuntimeState = .uninitialized
    private var activeSessionRuntimeDescriptor: RuntimeDescriptor?
    private var activeSessionRuntimeUnavailableReason: String?
    private var sessionObserverTask: Task<Void, Never>?
    private var sessionWarmupTask: Task<Void, Never>?
    private var observedDriverID: ObjectIdentifier?
    private var cachedTree: ConversationTree<SessionEventEnvelope>?
    private var cachedEventsSessionID: SessionID?
    private var cachedEventsLatestSequence: Int64 = -1
    private var cachedEventsActiveLeafID: UUID?
    private var cachedProjectionSessionID: SessionID?
    private var cachedProjectionLatestSequence: Int64 = -1
    private var cachedProjectionActiveLeafID: UUID?
    private var cachedLiveToolStates: [String: ToolExecutionState] = [:]
    private var cachedPersistedTimelineItems: [ConversationTimelineItem] = []
    private var streamingStartTimeByKey: [String: Date] = [:]
    private let remotePreviewStagingDirectory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("miniharness-remote-preview-\(UUID().uuidString.lowercased())", isDirectory: true)
    private var isMaterializingDraft = false
    private var hasStartedObserving = false
    private var autoBootOnWorkspaceAccess = false

    deinit {
        let dir = remotePreviewStagingDirectory
        if FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    init(container: AppContainer) {
        self.container = container
        self.resourceResolver = ResourceURLResolver(layout: container.storageLayout)
        self.sessions = container.sessionStore.currentSessions
        self.localFolders = (try? container.workspaceDirectoryStore.listWorkspaces()) ?? []
        self.workspaces = (try? container.allWorkspaces()) ?? []
        let sshSnapshot = container.sshConfigStore.currentSnapshot
        self.sshHosts = sshSnapshot.hosts
        self.sshKeys = sshSnapshot.keys
        self.sshHostStates = container.runtimeRegistry.currentHostStates

        let profileSnapshot = container.profileStore.currentSnapshot
        let activeContext = container.profileStore.currentActiveModelContext()
        self.availableLLMProfiles = profileSnapshot.profiles
        self.activeSelection = profileSnapshot.activeSelection
        if let rawMode = UserDefaults.standard.string(forKey: WorkspaceHomeMode.defaultsKey),
           let savedMode = WorkspaceHomeMode(rawValue: rawMode) {
            self.homeMode = savedMode
        } else {
            self.homeMode = .sessions
        }

        let coordinator = container.platformCoordinator
        self.globalStatus = AppGlobalStatusProjection(
            runtimeState: container.runtime == nil ? .failed(container.runtimeUnavailableReason ?? "Unavailable") : .uninitialized,
            runtimeDescriptor: container.runtime?.descriptor,
            runtimeUnavailableReason: container.runtimeUnavailableReason,
            backgroundLifecycle: coordinator.backgroundLifecycle.currentSnapshot,
            networkStatus: coordinator.networkObserver.currentSnapshot,
            hangDetector: coordinator.diagnostics.hangDetector.currentSnapshot,
            activeProfileName: activeContext?.profile.displayName,
            activeModelID: activeContext?.model.id,
            activeModelDisplayName: activeContext?.model.effectiveDisplayName,
            activeContextWindowTokens: activeContext?.model.contextWindowTokens ?? 128_000,
            activeReasoningConfig: activeContext?.model.reasoning,
            activeModelSupportsVision: activeContext?.model.supportsVision ?? true,
            contextSettings: profileSnapshot.contextSettings,
            isLLMConfigured: container.llmProvider.isReadyForRequests
        )
    }

    // MARK: - Lifecycle & Subscriptions

    func start(
        autoBootRuntime: Bool = false,
        deferRuntimeBootUntilWorkspaceAccess: Bool = false
    ) async {
        guard !hasStartedObserving else { return }
        hasStartedObserving = true
        self.autoBootOnWorkspaceAccess = autoBootRuntime

        await container.waitUntilBootstrapped()
        startGlobalObservers()
        await startObservingLocalRuntime()
        await refreshLLMStatus()
        refreshWorkspaces()
        await reloadSessions(selectInitialIfNeeded: !deferRuntimeBootUntilWorkspaceAccess)

        if let selectedSessionID {
            await bindSession(selectedSessionID)
        }

        if autoBootRuntime && !deferRuntimeBootUntilWorkspaceAccess {
            scheduleAutoBootIfNeeded()
        }
    }

    func ensureWorkspaceRuntimeBootIfNeeded() {
        guard autoBootOnWorkspaceAccess else { return }
        scheduleAutoBootIfNeeded()
    }

    func stop() {
        autoBootTask?.cancel()
        autoBootTask = nil
        autoBootToken = nil
        lastObservedLocalGeneration = nil
        for task in globalObserverTasks {
            task.cancel()
        }
        globalObserverTasks.removeAll()
        localRuntimeObserverTask?.cancel()
        localRuntimeObserverTask = nil
        sessionRuntimeObserverTask?.cancel()
        sessionRuntimeObserverTask = nil
        observedSessionRuntimeID = nil
        observedSessionRuntimeEffectiveID = nil
        sessionWarmupTask?.cancel()
        sessionWarmupTask = nil
        sessionObserverTask?.cancel()
        sessionObserverTask = nil
        observedDriverID = nil
        hasStartedObserving = false
    }

    private func scheduleAutoBootIfNeeded() {
        guard autoBootTask == nil else { return }
        let localSnapshot = container.runtimeRegistry.activeLocalSnapshot
        guard localSnapshot.phase.allowsLocalAdmission,
              localSnapshot.runtime != nil else {
            return
        }
        let token = UUID()
        let expectedGeneration = localSnapshot.generation
        autoBootToken = token
        autoBootTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.autoBootToken == token {
                    self.autoBootTask = nil
                    self.autoBootToken = nil
                }
            }
            guard let self else { return }
            let currentSnapshot = self.container.runtimeRegistry.activeLocalSnapshot
            guard currentSnapshot.generation == expectedGeneration,
                  currentSnapshot.phase.allowsLocalAdmission,
                  let target = currentSnapshot.runtime else {
                return
            }
            let state = await target.currentState
            guard !Task.isCancelled,
                  self.autoBootToken == token,
                  self.container.runtimeRegistry.activeLocalSnapshot.generation == expectedGeneration else {
                return
            }
            switch state {
            case .uninitialized, .stopped:
                do {
                    try await self.bootLocalRuntime()
                } catch is CancellationError {
                    break
                } catch {
                    if self.autoBootToken == token,
                       self.container.runtimeRegistry.activeLocalSnapshot.generation == expectedGeneration {
                        self.activeErrorBanner = "Runtime auto-boot failed: \(error.localizedDescription)"
                    }
                }
            default:
                break
            }
        }
    }

    // MARK: - Session Management

    func isDraftSession(_ sessionID: SessionID) -> Bool {
        draftSession?.sessionID == sessionID
    }

    /// Opens an in-memory draft shared-workspace chat without writing to SQLite.
    /// The session is only materialized once the user sends the first message.
    @discardableResult
    func beginDraftSession(
        title: String = "",
        runtimeID: RuntimeID? = nil,
        workingDirectory: String = WorkspaceStorageLayout.workspacesGuestRoot,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        agentDriverID: AgentDriverID = .builtIn
    ) async -> SessionID {
        let resolvedRuntimeID = runtimeID ?? container.activeLocalRuntimeID ?? .defaultLocal
        let normalizedDir = resolvedRuntimeID.isRemoteSSH
            ? SSHWorkspaceEntry.normalizeRemotePath(workingDirectory)
            : GuestPathResolver.normalizeLexicalAbsolutePath(workingDirectory)
        return await startDraftSession(
            sessionID: SessionID(),
            title: title,
            runtimeID: resolvedRuntimeID,
            workingDirectory: normalizedDir,
            workspaceBinding: workspaceBinding,
            agentDriverID: agentDriverID
        )
    }

    /// Opens an in-memory draft single-session isolated folder chat (`/var/harness/chats/<sid>`)
    /// without creating SQLite rows or host directories until first message send or explicit file/terminal access.
    @discardableResult
    func beginDraftIsolatedSession(title: String = "") async -> SessionID {
        let sid = SessionID()
        let localRuntimeID = container.activeLocalRuntimeID ?? .defaultLocal
        return await startDraftSession(
            sessionID: sid,
            title: title,
            runtimeID: localRuntimeID,
            workingDirectory: WorkspaceStorageLayout.isolatedChatGuestPath(for: sid),
            workspaceBinding: .isolated(ownerSessionID: sid),
            agentDriverID: .builtIn
        )
    }

    @discardableResult
    func beginDraftSession(in workspace: Workspace, title: String = "") async -> SessionID {
        await beginDraftSession(
            title: title,
            runtimeID: workspace.resolvedRuntimeID(activeLocalRuntimeID: container.activeLocalRuntimeID),
            workingDirectory: workspace.rootPath,
            workspaceBinding: .shared(workspaceID: workspace.id),
            agentDriverID: workspace.defaultDriverID
        )
    }

    func setDraftAgentDriver(_ driverID: AgentDriverID) {
        guard var draft = draftSession else { return }
        guard draft.agentDriverID != driverID else { return }
        draft.agentDriverID = driverID
        draftSession = draft
        sessionWarmupTask?.cancel()
        sessionWarmupTask = nil
        sessionObserverTask?.cancel()
        sessionObserverTask = nil
        observedDriverID = nil

        if selectedSessionID == draft.sessionID {
            activeSessionDetail = makeDraftDetailProjection(for: draft)
        }
        let draftID = draft.sessionID
        let container = self.container
        if case .acp = driverID {
            bindDraftACPDriverIfNeeded(for: draft, evictExistingFirst: true)
        } else {
            Task { await container.evictSessionDriver(draftID) }
        }
    }

    func discardDraftSession() {
        guard let draft = draftSession else { return }
        sessionWarmupTask?.cancel()
        sessionWarmupTask = nil
        sessionObserverTask?.cancel()
        sessionObserverTask = nil
        observedDriverID = nil
        draftSession = nil
        cleanupDraftArtifacts(for: draft)
        if selectedSessionID == draft.sessionID {
            selectedSessionID = nil
            liveStreamChannel.publish(nil)
            activeSessionDetail = nil
            activeErrorBanner = nil
        }
    }

    private func startDraftSession(
        sessionID: SessionID,
        title: String,
        runtimeID: RuntimeID,
        workingDirectory: String,
        workspaceBinding: SessionWorkspaceBinding,
        agentDriverID: AgentDriverID
    ) async -> SessionID {
        if let existingDraft = draftSession {
            draftSession = nil
            cleanupDraftArtifacts(for: existingDraft)
        }
        sessionWarmupTask?.cancel()
        sessionWarmupTask = nil
        sessionObserverTask?.cancel()
        sessionObserverTask = nil
        observedDriverID = nil
        cachedTree = nil
        cachedEventsSessionID = nil
        cachedEventsLatestSequence = -1
        cachedEventsActiveLeafID = nil
        cachedProjectionSessionID = nil
        cachedProjectionLatestSequence = -1
        cachedProjectionActiveLeafID = nil
        cachedLiveToolStates = [:]
        cachedPersistedTimelineItems = []
        streamingStartTimeByKey.removeAll(keepingCapacity: true)
        liveStreamChannel.publish(nil)

        let draft = WorkspaceSessionDraft(
            sessionID: sessionID,
            title: title,
            runtimeID: runtimeID,
            workingDirectory: workingDirectory,
            workspaceBinding: workspaceBinding,
            agentDriverID: agentDriverID,
            createdAt: Date()
        )
        draftSession = draft
        selectedSessionID = draft.sessionID
        activeErrorBanner = nil

        await observeSessionRuntime(for: runtimeID)
        guard selectedSessionID == draft.sessionID, draftSession?.sessionID == draft.sessionID else {
            return draft.sessionID
        }
        activeSessionDetail = makeDraftDetailProjection(for: draft)
        bindDraftACPDriverIfNeeded(for: draft, evictExistingFirst: false)
        return draft.sessionID
    }

    func reloadSessions(selectInitialIfNeeded: Bool = false) async {
        do {
            var list = try await container.sessionStore.listSessions()
            if list.isEmpty && selectInitialIfNeeded {
                let first = try await container.createSession()
                list = [first]
            }
            if self.sessions != list {
                self.sessions = list
            }

            if let selected = selectedSessionID,
               list.contains(where: { $0.sessionID == selected }) || draftSession?.sessionID == selected {
                return
            }
            if selectInitialIfNeeded {
                self.selectedSessionID = list.first?.sessionID
            } else {
                self.selectedSessionID = nil
            }
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    func selectSession(_ sessionID: SessionID?) async {
        selectedSessionID = sessionID
        activeErrorBanner = nil
        guard let sessionID else {
            if let existingDraft = draftSession {
                draftSession = nil
                cleanupDraftArtifacts(for: existingDraft)
            }
            sessionWarmupTask?.cancel()
            sessionWarmupTask = nil
            sessionObserverTask?.cancel()
            sessionObserverTask = nil
            sessionRuntimeObserverTask?.cancel()
            sessionRuntimeObserverTask = nil
            observedSessionRuntimeID = nil
            liveStreamChannel.publish(nil)
            activeSessionDetail = nil
            return
        }
        if let draft = draftSession, draft.sessionID == sessionID {
            await observeSessionRuntime(for: draft.runtimeID)
            guard selectedSessionID == sessionID, draftSession?.sessionID == sessionID else { return }
            let existingSnap = container.existingDriver(for: draft.sessionID)?.currentSnapshot
            activeSessionDetail = makeDraftDetailProjection(
                for: draft,
                phase: existingSnap?.phase ?? .idle,
                cacheMetrics: existingSnap?.cacheMetrics ?? .zero,
                externalSessionState: existingSnap?.externalSessionState
            )
            liveStreamChannel.publish(nil)
            if sessionObserverTask == nil {
                bindDraftACPDriverIfNeeded(for: draft, evictExistingFirst: false)
            }
            return
        }
        if let existingDraft = draftSession {
            draftSession = nil
            cleanupDraftArtifacts(for: existingDraft)
        }
        await bindSession(sessionID)
    }

    // MARK: - Workspace Management (Local & SSH, Decoupled from Chat Lifecycles)

    func refreshWorkspaces() {
        do {
            let folders = try container.workspaceDirectoryStore.listWorkspaces()
            if self.localFolders != folders {
                self.localFolders = folders
            }
            let latest = try container.allWorkspaces()
            if self.workspaces != latest {
                self.workspaces = latest
            }
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    var localFoldersByGuestPath: [String: WorkspaceFolder] {
        Dictionary(uniqueKeysWithValues: localFolders.map { ($0.guestPath, $0) })
    }

    func acpAgents(for hostID: SSHHostID) -> [ACPAgentProfile] {
        sshHosts.first(where: { $0.id == hostID })?.acpAgents ?? []
    }

    func agentDriverDisplayName(for driverID: AgentDriverID) -> String {
        switch driverID {
        case .builtIn:
            return String(localized: "Built-in Agent")
        case .acp(let profileID):
            for host in sshHosts {
                if let match = host.acpAgents.first(where: { $0.id == profileID }) {
                    return match.displayName
                }
            }
            return String(localized: "External ACP Agent")
        }
    }

    @discardableResult
    func createWorkspace(named name: String) -> WorkspaceFolder? {
        do {
            let folder = try container.workspaceDirectoryStore.createWorkspace(named: name)
            refreshWorkspaces()
            activeErrorBanner = nil
            return folder
        } catch {
            activeErrorBanner = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func createSSHWorkspace(
        hostID: SSHHostID,
        remotePath: String,
        displayName: String,
        defaultDriverID: AgentDriverID = .builtIn
    ) async -> Workspace? {
        let normalizedPath = SSHWorkspaceEntry.normalizeRemotePath(remotePath)
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmedName.isEmpty
            ? (normalizedPath == "~" ? "~" : (URL(fileURLWithPath: normalizedPath).lastPathComponent.isEmpty ? normalizedPath : URL(fileURLWithPath: normalizedPath).lastPathComponent))
            : trimmedName
        let entry = SSHWorkspaceEntry(
            hostID: hostID,
            displayName: effectiveName,
            remotePath: normalizedPath,
            defaultDriverID: defaultDriverID
        )
        do {
            try await container.sshConfigStore.upsertWorkspace(entry)
            refreshWorkspaces()
            activeErrorBanner = nil
            return workspaces.first { $0.id == entry.workspaceID }
        } catch {
            activeErrorBanner = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func deleteSSHWorkspace(entryID: UUID) async -> Bool {
        do {
            try await container.sshConfigStore.deleteWorkspace(id: entryID)
            refreshWorkspaces()
            activeErrorBanner = nil
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func renameWorkspace(named oldName: String, to newName: String) async -> WorkspaceFolder? {
        do {
            let renamed = try await container.renameWorkspaceFolder(named: oldName, to: newName)
            refreshWorkspaces()
            await reloadSessions(selectInitialIfNeeded: false)
            if let sid = selectedSessionID {
                await refreshSessionDetailFromStore(
                    sessionID: sid,
                    snapshot: container.existingDriver(for: sid)?.currentSnapshot,
                    forceReloadEvents: false
                )
            }
            activeErrorBanner = nil
            return renamed
        } catch {
            activeErrorBanner = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func deleteWorkspace(named name: String) async -> Bool {
        do {
            try await container.deleteWorkspaceFolder(named: name)
            refreshWorkspaces()
            await reloadSessions(selectInitialIfNeeded: false)
            if let sid = selectedSessionID {
                await refreshSessionDetailFromStore(
                    sessionID: sid,
                    snapshot: container.existingDriver(for: sid)?.currentSnapshot,
                    forceReloadEvents: false
                )
            }
            activeErrorBanner = nil
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func promoteIsolatedSession(
        _ sessionID: SessionID,
        toWorkspaceNamed name: String
    ) async -> WorkspaceFolder? {
        do {
            let (folder, _) = try await container.promoteIsolatedSession(sessionID, toWorkspaceNamed: name)
            refreshWorkspaces()
            await reloadSessions(selectInitialIfNeeded: false)
            if selectedSessionID == sessionID {
                cachedTree = nil
                cachedEventsSessionID = nil
                cachedEventsLatestSequence = -1
                cachedEventsActiveLeafID = nil
                cachedProjectionSessionID = nil
                cachedProjectionLatestSequence = -1
                cachedProjectionActiveLeafID = nil
                cachedLiveToolStates = [:]
                cachedPersistedTimelineItems = []
                await bindSession(sessionID)
            }
            activeErrorBanner = nil
            return folder
        } catch {
            activeErrorBanner = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func createNewSession(
        title: String = "",
        runtimeID: RuntimeID? = nil,
        workingDirectory: String = WorkspaceStorageLayout.workspacesGuestRoot,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        agentDriverID: AgentDriverID = .builtIn
    ) async -> SessionProjection? {
        do {
            if let existingDraft = draftSession {
                draftSession = nil
                cleanupDraftArtifacts(for: existingDraft)
            }
            let created = try await container.createSession(
                title: title,
                runtimeID: runtimeID,
                workingDirectory: workingDirectory,
                workspaceBinding: workspaceBinding,
                agentDriverID: agentDriverID
            )
            refreshWorkspaces()
            await reloadSessions(selectInitialIfNeeded: false)
            await selectSession(created.sessionID)
            return created
        } catch {
            activeErrorBanner = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func createNewIsolatedSession(title: String = "") async -> SessionProjection? {
        do {
            if let existingDraft = draftSession {
                draftSession = nil
                cleanupDraftArtifacts(for: existingDraft)
            }
            let created = try await container.createIsolatedSession(title: title)
            refreshWorkspaces()
            await reloadSessions(selectInitialIfNeeded: false)
            await selectSession(created.sessionID)
            return created
        } catch {
            activeErrorBanner = error.localizedDescription
            return nil
        }
    }

    func renameSession(_ sessionID: SessionID, title: String) async {
        do {
            _ = try await container.renameSession(sessionID, title: title)
            await reloadSessions(selectInitialIfNeeded: false)
            if selectedSessionID == sessionID {
                await refreshSessionDetailFromStore(
                    sessionID: sessionID,
                    snapshot: container.existingDriver(for: sessionID)?.currentSnapshot
                )
            }
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    func deleteSession(_ sessionID: SessionID) async {
        do {
            // Delete FIRST so rejecting an active session never cancels live streaming observers.
            try await container.deleteSession(sessionID)
            composerDraftStore.remove(for: sessionID)
            if selectedSessionID == sessionID {
                sessionWarmupTask?.cancel()
                sessionWarmupTask = nil
                sessionObserverTask?.cancel()
                sessionObserverTask = nil
            }
            await reloadSessions(selectInitialIfNeeded: false)
            if let nextID = selectedSessionID {
                await bindSession(nextID)
            } else {
                liveStreamChannel.publish(nil)
                activeSessionDetail = nil
                sessionRuntimeObserverTask?.cancel()
                sessionRuntimeObserverTask = nil
                observedSessionRuntimeID = nil
            }
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    // MARK: - Prompt, Queue & Turn Control

    func sendPrompt(
        _ text: String,
        stagedAttachments: [StagedComposerAttachment] = [],
        mode: PromptDispatchMode? = nil
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !stagedAttachments.isEmpty else { return false }
        guard !isMaterializingDraft else { return false }

        guard let sessionID = selectedSessionID else {
            activeErrorBanner = "Create or select a session first."
            return false
        }

        let effectiveMode: PromptDispatchMode = {
            if let mode { return mode }
            if let detail = activeSessionDetail, !detail.phase.isExecuting, detail.isQueueHeld {
                return .steer
            }
            return .followUp
        }()

        let activeDraft: WorkspaceSessionDraft? = (draftSession?.sessionID == sessionID) ? draftSession : nil
        if activeDraft != nil {
            isMaterializingDraft = true
        }
        defer {
            if activeDraft != nil {
                isMaterializingDraft = false
            }
        }

        let targetRuntimeID = activeDraft?.runtimeID
            ?? activeSessionDetail?.projection.activeRuntimeID
            ?? .defaultLocal
        let targetDriverID = activeDraft?.agentDriverID
            ?? activeSessionDetail?.projection.agentDriverID
            ?? .builtIn
        let targetWorkingDirectory = activeDraft?.workingDirectory
            ?? activeSessionDetail?.workingDirectory
            ?? WorkspaceStorageLayout.workspacesGuestRoot

        let resolvedRuntime: any ExecutionRuntime
        do {
            resolvedRuntime = try await container.runtimeRegistry.runtime(for: targetRuntimeID)
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }

        if targetDriverID.isBuiltIn {
            await refreshLLMStatus()
            guard container.llmProvider.isReadyForRequests else {
                activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
                return false
            }
        }

        var didCreateDraftSession = false
        var committedGuestPaths: [String] = []
        do {
            if !targetRuntimeID.isRemoteSSH, let inFlightBoot = autoBootTask {
                await inFlightBoot.value
            }
            if !(await resolvedRuntime.currentState.isReady) {
                isBootingRuntime = true
                defer { isBootingRuntime = false }
                try await resolvedRuntime.boot()
            }
            await observeSessionRuntime(for: targetRuntimeID, resolvedRuntime: resolvedRuntime)

            // Abort cleanly if the user navigated away / discarded the draft while booting the runtime.
            if let activeDraft {
                guard selectedSessionID == activeDraft.sessionID,
                      draftSession?.sessionID == activeDraft.sessionID else {
                    return false
                }
            }

            // Phase 2 Commit: persist staged attachments to local `/var/harness/attachments/<sid>/`
            // or upload over SFTP strictly at send time (zero orphan files on cancel!).
            let committedAttachments = try await commitStagedAttachments(
                stagedAttachments,
                sessionID: sessionID,
                runtimeID: targetRuntimeID,
                runtime: resolvedRuntime,
                workingDirectory: targetWorkingDirectory
            )
            committedGuestPaths = committedAttachments.map(\.path)

            if let activeDraft {
                let draftTitle = activeDraft.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let created = try await container.createSession(
                    id: activeDraft.sessionID,
                    title: draftTitle,
                    titleSource: draftTitle.isEmpty ? .untitled : .user,
                    runtimeID: activeDraft.runtimeID,
                    workingDirectory: activeDraft.workingDirectory,
                    workspaceBinding: activeDraft.workspaceBinding,
                    agentDriverID: activeDraft.agentDriverID
                )
                refreshWorkspaces()
                didCreateDraftSession = true
                // Reload (or insert) into `sessions` BEFORE clearing `draftSession` so SwiftUI observers
                // never see a transient frame where the active session ID is absent from both `sessions` and `draftSession`.
                await reloadSessions(selectInitialIfNeeded: false)
                if !sessions.contains(where: { $0.sessionID == created.sessionID }) {
                    sessions.insert(created, at: 0)
                }
                draftSession = nil
            }

            let driver = try await container.driver(for: sessionID)
            if cachedEventsSessionID != sessionID {
                await bindSession(sessionID)
            } else {
                attachDriverObserver(driver, for: sessionID)
            }
            _ = try await driver.enqueuePrompt(trimmed, attachments: committedAttachments, mode: effectiveMode)
            activeErrorBanner = nil
            return true
        } catch {
            // Roll back any newly committed local or remote files if draft creation or enqueue failed.
            if !committedGuestPaths.isEmpty {
                let pathsToDelete = committedGuestPaths
                if targetRuntimeID.isRemoteSSH {
                    if let fs = try? await container.sessionFileSystem(
                        for: sessionID,
                        runtimeID: targetRuntimeID,
                        workingDirectory: targetWorkingDirectory
                    ) {
                        for path in pathsToDelete {
                            try? await fs.removeItem(at: path)
                        }
                    }
                } else {
                    let fs = container.sessionFileSystem(for: sessionID, workingDirectory: targetWorkingDirectory)
                    for path in pathsToDelete {
                        try? await fs.removeItem(at: path)
                    }
                }
            }
            if didCreateDraftSession, let activeDraft {
                let stillViewingDraft = (selectedSessionID == activeDraft.sessionID)
                try? await container.deleteSession(
                    activeDraft.sessionID,
                    removeAuxiliaryDirectories: true
                )
                await reloadSessions(selectInitialIfNeeded: false)
                if stillViewingDraft {
                    draftSession = activeDraft
                    activeSessionDetail = makeDraftDetailProjection(for: activeDraft)
                } else {
                    cleanupDraftArtifacts(for: activeDraft)
                }
            } else if activeDraft != nil && !targetRuntimeID.isRemoteSSH {
                container.storageLayout.removeSessionAuxiliaryDirectories(for: sessionID)
            }
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    /// Convenience overload for programmatic/test callers without staged files.
    func sendPrompt(_ text: String, attachments: [AttachmentDescriptor]) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return false }
        guard let sessionID = selectedSessionID else {
            activeErrorBanner = "Create or select a session first."
            return false
        }
        if attachments.isEmpty {
            return await sendPrompt(text, stagedAttachments: [])
        }
        do {
            let driver = try await container.driver(for: sessionID)
            if cachedEventsSessionID != sessionID {
                await bindSession(sessionID)
            } else {
                attachDriverObserver(driver, for: sessionID)
            }
            _ = try await driver.enqueuePrompt(trimmed, attachments: attachments)
            activeErrorBanner = nil
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    func cancelCurrentTurn() async {
        guard let sessionID = selectedSessionID,
              let driver = container.existingDriver(for: sessionID) else {
            return
        }
        await driver.cancelCurrentTurn(reason: "Cancelled by user", clearQueue: false)
    }

    func promoteQueuedPromptToSteer(id: UUID) async {
        guard let sessionID = selectedSessionID,
              let driver = container.existingDriver(for: sessionID) else {
            return
        }
        _ = await driver.promoteQueuedPromptToSteer(id: id)
    }

    func removeQueuedPrompt(id: UUID) async {
        guard let sessionID = selectedSessionID,
              let driver = container.existingDriver(for: sessionID) else {
            return
        }
        if let removed = await driver.removeQueuedPrompt(id: id), !removed.attachments.isEmpty {
            await cleanupCommittedAttachments(removed.attachments, for: sessionID)
        }
    }

    func recallQueuedPrompt(id: UUID) async -> (text: String, attachments: [StagedComposerAttachment])? {
        guard let sessionID = selectedSessionID,
              let driver = container.existingDriver(for: sessionID),
              let removed = await driver.removeQueuedPrompt(id: id) else {
            return nil
        }

        var restaged: [StagedComposerAttachment] = []
        if !removed.attachments.isEmpty {
            restaged = await restageCommittedAttachments(removed.attachments, for: sessionID)
            await cleanupCommittedAttachments(removed.attachments, for: sessionID)
        }
        return (removed.text, restaged)
    }

    func resumeQueuedPrompts() async {
        guard let sessionID = selectedSessionID,
              let driver = container.existingDriver(for: sessionID) else {
            return
        }
        await driver.resumeQueuedPrompts()
    }

    func clearQueuedPrompts() async {
        guard let sessionID = selectedSessionID,
              let driver = container.existingDriver(for: sessionID) else {
            return
        }
        let dropped = await driver.clearQueuedPrompts()
        let allAttachments = dropped.flatMap(\.attachments)
        if !allAttachments.isEmpty {
            await cleanupCommittedAttachments(allAttachments, for: sessionID)
        }
    }

    private func cleanupCommittedAttachments(
        _ attachments: [AttachmentDescriptor],
        for sessionID: SessionID
    ) async {
        guard !attachments.isEmpty else { return }
        let targetRuntimeID = activeSessionDetail?.projection.activeRuntimeID ?? .defaultLocal
        let cwd = activeSessionDetail?.workingDirectory ?? WorkspaceStorageLayout.workspacesGuestRoot
        if targetRuntimeID.isRemoteSSH {
            if let fs = try? await container.sessionFileSystem(
                for: sessionID,
                runtimeID: targetRuntimeID,
                workingDirectory: cwd
            ) {
                for att in attachments {
                    try? await fs.removeItem(at: att.path)
                }
            }
        } else {
            let fs = container.sessionFileSystem(for: sessionID, workingDirectory: cwd)
            for att in attachments {
                try? await fs.removeItem(at: att.path)
            }
        }
    }

    private func restageCommittedAttachments(
        _ attachments: [AttachmentDescriptor],
        for sessionID: SessionID
    ) async -> [StagedComposerAttachment] {
        guard !attachments.isEmpty else { return [] }
        let targetRuntimeID = activeSessionDetail?.projection.activeRuntimeID ?? .defaultLocal
        let cwd = activeSessionDetail?.workingDirectory ?? WorkspaceStorageLayout.workspacesGuestRoot
        let mediaCache = container.mediaCache
        var result: [StagedComposerAttachment] = []

        if targetRuntimeID.isRemoteSSH {
            guard let fs = try? await container.sessionFileSystem(
                for: sessionID,
                runtimeID: targetRuntimeID,
                workingDirectory: cwd
            ) else {
                return []
            }
            for att in attachments {
                if let data = try? await fs.readFile(at: att.path),
                   let staged = try? await ComposerAttachmentStager.restageData(
                    data,
                    descriptor: att,
                    mediaCache: mediaCache
                   ) {
                    result.append(staged)
                }
            }
        } else {
            let ctx = RuntimeSessionContext(sessionID: sessionID, workingDirectory: cwd)
            for att in attachments {
                if let resolved = try? resourceResolver.resolve(path: att.path, in: ctx),
                   resolved.exists,
                   let staged = try? await ComposerAttachmentStager.restageLocalFile(
                    from: resolved.hostURL,
                    descriptor: att,
                    mediaCache: mediaCache
                   ) {
                    result.append(staged)
                }
            }
        }
        return result
    }

    func pauseAtStepBoundary() async {
        guard let sessionID = selectedSessionID,
              let orchestrator = container.existingOrchestrator(for: sessionID) else {
            return
        }
        await orchestrator.pauseAtStepBoundary(reason: "Paused by user")
    }

    func resumePausedTurn() async {
        guard let sessionID = selectedSessionID,
              let orchestrator = container.existingOrchestrator(for: sessionID) else {
            return
        }
        await orchestrator.resume()
    }

    // MARK: - Conversation Tree Operations (Edit, Regenerate, Switch Branch, Fork)

    func switchBranch(to eventID: UUID) async {
        guard let sessionID = selectedSessionID, !isDraftSession(sessionID) else { return }
        do {
            let orchestrator = try await container.orchestrator(for: sessionID)
            attachDriverObserver(orchestrator, for: sessionID)
            let snap = try await orchestrator.switchBranch(to: eventID)
            await refreshSessionDetailFromStore(
                sessionID: sessionID,
                snapshot: snap,
                forceReloadEvents: true
            )
            await reloadSessions(selectInitialIfNeeded: false)
            activeErrorBanner = nil
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    @discardableResult
    func editMessage(
        targetEventID: UUID,
        newText: String,
        attachments: [AttachmentDescriptor]? = nil
    ) async -> Bool {
        guard let sessionID = selectedSessionID, !isDraftSession(sessionID) else { return false }
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !(attachments ?? []).isEmpty else { return false }

        await refreshLLMStatus()
        guard container.llmProvider.isReadyForRequests else {
            activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
            return false
        }

        do {
            let targetRuntimeID = activeSessionDetail?.projection.activeRuntimeID ?? container.activeLocalRuntimeID ?? .defaultLocal
            if container.runtimeRegistry.route(for: targetRuntimeID) == .local, let inFlightBoot = autoBootTask {
                await inFlightBoot.value
            }
            let resolvedRuntime = try await container.runtimeRegistry.runtime(for: targetRuntimeID)
            if !(await resolvedRuntime.currentState.isReady) {
                try await resolvedRuntime.boot()
            }

            let orchestrator = try await container.orchestrator(for: sessionID)
            attachDriverObserver(orchestrator, for: sessionID)
            activeErrorBanner = nil

            Task { [weak self] in
                do {
                    _ = try await orchestrator.editMessage(
                        targetEventID: targetEventID,
                        newText: trimmed,
                        attachments: attachments
                    )
                } catch is CancellationError {
                    // Expected on user stop.
                } catch let orchError as OrchestratorError {
                    self?.activeErrorBanner = orchError.localizedDescription
                } catch {
                    // Turn failures are persisted as first-class `.turnFailed` events in the transcript.
                }
                await self?.reloadSessions(selectInitialIfNeeded: false)
            }
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func regenerateMessage(fromEventID: UUID) async -> Bool {
        guard let sessionID = selectedSessionID, !isDraftSession(sessionID) else { return false }

        await refreshLLMStatus()
        guard container.llmProvider.isReadyForRequests else {
            activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
            return false
        }

        do {
            let targetRuntimeID = activeSessionDetail?.projection.activeRuntimeID ?? container.activeLocalRuntimeID ?? .defaultLocal
            if container.runtimeRegistry.route(for: targetRuntimeID) == .local, let inFlightBoot = autoBootTask {
                await inFlightBoot.value
            }
            let resolvedRuntime = try await container.runtimeRegistry.runtime(for: targetRuntimeID)
            if !(await resolvedRuntime.currentState.isReady) {
                try await resolvedRuntime.boot()
            }

            let orchestrator = try await container.orchestrator(for: sessionID)
            attachDriverObserver(orchestrator, for: sessionID)
            activeErrorBanner = nil

            Task { [weak self] in
                do {
                    _ = try await orchestrator.regenerateResponse(fromEventID: fromEventID)
                } catch is CancellationError {
                    // Expected on user stop.
                } catch let orchError as OrchestratorError {
                    self?.activeErrorBanner = orchError.localizedDescription
                } catch {
                    // Turn failures are persisted as first-class `.turnFailed` events in the transcript.
                }
                await self?.reloadSessions(selectInitialIfNeeded: false)
            }
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    /// Recovers a failed or cancelled turn in place from its terminal status event (`fromStatusEventID`),
    /// pruning the status leaf and resuming directly from the preceding healthy frontier without
    /// duplicating `.userTurn`, discarding completed tools, or creating error branches.
    @discardableResult
    func retryTurn(fromStatusEventID: UUID) async -> Bool {
        guard let sessionID = selectedSessionID, !isDraftSession(sessionID) else { return false }
        let targetDriverID = activeSessionDetail?.projection.agentDriverID ?? .builtIn
        if targetDriverID.isBuiltIn {
            await refreshLLMStatus()
            guard container.llmProvider.isReadyForRequests else {
                activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
                return false
            }
        }
        do {
            let targetRuntimeID = activeSessionDetail?.projection.activeRuntimeID ?? container.activeLocalRuntimeID ?? .defaultLocal
            if container.runtimeRegistry.route(for: targetRuntimeID) == .local, let inFlightBoot = autoBootTask {
                await inFlightBoot.value
            }
            let resolvedRuntime = try await container.runtimeRegistry.runtime(for: targetRuntimeID)
            if !(await resolvedRuntime.currentState.isReady) {
                try await resolvedRuntime.boot()
            }

            let driver = try await container.driver(for: sessionID)
            attachDriverObserver(driver, for: sessionID)
            activeErrorBanner = nil

            Task { [weak self] in
                do {
                    _ = try await driver.retryTurn(fromStatusEventID: fromStatusEventID)
                } catch is CancellationError {
                    // Expected on user stop.
                } catch let orchError as OrchestratorError {
                    self?.activeErrorBanner = orchError.localizedDescription
                } catch {
                    // Turn failures are persisted in the transcript.
                }
                await self?.reloadSessions(selectInitialIfNeeded: false)
            }
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    /// Atomically prunes the failed status leaf, compacts earlier turns into a new `.compactionEpoch`
    /// attached at the healthy frontier, and immediately retries along that compacted active path.
    @discardableResult
    func compactAndRetry(fromStatusEventID: UUID) async -> Bool {
        guard let sessionID = selectedSessionID, !isDraftSession(sessionID) else { return false }
        await refreshLLMStatus()
        guard container.llmProvider.isReadyForRequests else {
            activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
            return false
        }
        do {
            let targetRuntimeID = activeSessionDetail?.projection.activeRuntimeID ?? container.activeLocalRuntimeID ?? .defaultLocal
            if container.runtimeRegistry.route(for: targetRuntimeID) == .local, let inFlightBoot = autoBootTask {
                await inFlightBoot.value
            }
            let resolvedRuntime = try await container.runtimeRegistry.runtime(for: targetRuntimeID)
            if !(await resolvedRuntime.currentState.isReady) {
                try await resolvedRuntime.boot()
            }

            let orchestrator = try await container.orchestrator(for: sessionID)
            attachDriverObserver(orchestrator, for: sessionID)
            activeErrorBanner = nil

            Task { [weak self] in
                do {
                    _ = try await orchestrator.compactAndRetry(fromStatusEventID: fromStatusEventID)
                } catch is CancellationError {
                    // Expected on user stop.
                } catch let orchError as OrchestratorError {
                    self?.activeErrorBanner = orchError.localizedDescription
                } catch {
                    // Turn failures are persisted in the transcript.
                }
                await self?.reloadSessions(selectInitialIfNeeded: false)
            }
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    /// Continues generation from an interrupted, cancelled, or max-tokens truncated turn leaf.
    @discardableResult
    func continueMessage(fromEventID: UUID) async -> Bool {
        guard let sessionID = selectedSessionID, !isDraftSession(sessionID) else { return false }
        let targetDriverID = activeSessionDetail?.projection.agentDriverID ?? .builtIn
        if targetDriverID.isBuiltIn {
            await refreshLLMStatus()
            guard container.llmProvider.isReadyForRequests else {
                activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
                return false
            }
        }
        do {
            let targetRuntimeID = activeSessionDetail?.projection.activeRuntimeID ?? container.activeLocalRuntimeID ?? .defaultLocal
            if container.runtimeRegistry.route(for: targetRuntimeID) == .local, let inFlightBoot = autoBootTask {
                await inFlightBoot.value
            }
            let resolvedRuntime = try await container.runtimeRegistry.runtime(for: targetRuntimeID)
            if !(await resolvedRuntime.currentState.isReady) {
                try await resolvedRuntime.boot()
            }

            let driver = try await container.driver(for: sessionID)
            attachDriverObserver(driver, for: sessionID)
            activeErrorBanner = nil

            Task { [weak self] in
                do {
                    _ = try await driver.continueTurn(fromEventID: fromEventID)
                } catch is CancellationError {
                    // Expected on user stop.
                } catch let orchError as OrchestratorError {
                    self?.activeErrorBanner = orchError.localizedDescription
                } catch {
                    // Turn failures are persisted in the transcript.
                }
                await self?.reloadSessions(selectInitialIfNeeded: false)
            }
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func forkMessage(throughEventID: UUID) async -> SessionID? {
        guard let sessionID = selectedSessionID, !isDraftSession(sessionID) else { return nil }
        do {
            let forked = try await container.forkSession(
                from: sessionID,
                throughEventID: throughEventID
            )
            await reloadSessions(selectInitialIfNeeded: false)
            activeErrorBanner = nil
            return forked.sessionID
        } catch {
            activeErrorBanner = error.localizedDescription
            return nil
        }
    }

    // MARK: - ACP Remote Session Control, Recovery & Driver Switching

    /// Updates a dynamic ACP session configuration option (model, mode, thought level, or toggle).
    func setExternalConfigOption(id: String, value: ACPConfigOptionValue) async {
        guard let sessionID = selectedSessionID else { return }
        do {
            guard let extDriver = try await resolveActiveExternalDriver(for: sessionID) else { return }
            let snapshot = try await extDriver.setConfigOption(id: id, value: value)
            await applyOrchestratorSnapshot(snapshot)
            activeErrorBanner = nil
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    /// Reconnects the active external ACP session while preserving its remote `external_session_id`.
    func reconnectActiveExternalSession() async {
        guard let sessionID = selectedSessionID else { return }
        do {
            guard let extDriver = try await resolveActiveExternalDriver(for: sessionID) else { return }
            let snapshot = try await extDriver.reconnectSession()
            await applyOrchestratorSnapshot(snapshot)
            activeErrorBanner = nil
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    /// Explicitly resets the persisted remote ACP session ID and warms up a clean new remote session.
    func resetActiveRemoteACPSession() async {
        guard let sessionID = selectedSessionID else { return }
        do {
            guard let extDriver = try await resolveActiveExternalDriver(for: sessionID) else { return }
            _ = try await extDriver.resetRemoteSession()
            if !isDraftSession(sessionID) {
                await reloadSessions(selectInitialIfNeeded: false)
                await refreshSessionDetailFromStore(
                    sessionID: sessionID,
                    snapshot: extDriver.currentSnapshot,
                    forceReloadEvents: false
                )
            } else {
                await applyOrchestratorSnapshot(extDriver.currentSnapshot)
            }
            activeErrorBanner = nil
            scheduleExternalSessionWarmup(for: extDriver, sessionID: sessionID)
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    private func resolveActiveExternalDriver(for sessionID: SessionID) async throws -> (any ExternalAgentSessionDriver)? {
        let driver: any AgentSessionDriver
        if let existing = container.existingDriver(for: sessionID) {
            driver = existing
        } else if let draft = draftSession, draft.sessionID == sessionID {
            guard case .acp(let profileID) = draft.agentDriverID else { return nil }
            driver = try await container.draftACPDriver(
                sessionID: draft.sessionID,
                profileID: profileID,
                runtimeID: draft.runtimeID,
                workingDirectory: draft.workingDirectory
            )
            attachDriverObserver(driver, for: sessionID)
        } else {
            driver = try await container.driver(for: sessionID)
            attachDriverObserver(driver, for: sessionID)
        }
        return driver as? any ExternalAgentSessionDriver
    }

    /// Switches the active session's Agent Driver (e.g. recovering when an external ACP profile was deleted).
    func switchActiveSessionDriver(_ newDriverID: AgentDriverID) async {
        guard let sessionID = selectedSessionID else { return }
        if isDraftSession(sessionID) {
            setDraftAgentDriver(newDriverID)
            return
        }
        do {
            sessionWarmupTask?.cancel()
            sessionWarmupTask = nil
            _ = try await container.updateSessionDriver(newDriverID, for: sessionID)
            await reloadSessions(selectInitialIfNeeded: false)
            await bindSession(sessionID)
            activeErrorBanner = nil
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    // MARK: - Two-Phase Attachment Commit & On-Demand Remote Resource Staging

    private func commitStagedAttachments(
        _ staged: [StagedComposerAttachment],
        sessionID: SessionID,
        runtimeID: RuntimeID,
        runtime: any ExecutionRuntime,
        workingDirectory: String
    ) async throws -> [AttachmentDescriptor] {
        guard !staged.isEmpty else { return [] }

        var committed: [AttachmentDescriptor] = []
        committed.reserveCapacity(staged.count)

        if !runtimeID.isRemoteSSH {
            let fs = container.sessionFileSystem(for: sessionID, workingDirectory: workingDirectory)
            for item in staged {
                let sanitizedName = Self.sanitizeAttachmentFilename(item.filename)
                var candidatePath = container.storageLayout.attachmentGuestPath(
                    for: sessionID,
                    filename: sanitizedName
                )
                if await fs.exists(at: candidatePath) {
                    let uniqueName = Self.deduplicatedAttachmentFilename(sanitizedName)
                    candidatePath = container.storageLayout.attachmentGuestPath(
                        for: sessionID,
                        filename: uniqueName
                    )
                }
                let tempURL = item.tempFileURL
                let data = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: tempURL, options: [.mappedIfSafe])
                }.value
                try await fs.writeFile(data, at: candidatePath, createIntermediateDirectories: true)
                committed.append(item.draftDescriptor.withRewrittenPath(candidatePath))
            }
        } else {
            let paths = await runtime.sessionStoragePaths(for: sessionID)
            let fs = try await container.sessionFileSystem(
                for: sessionID,
                runtimeID: runtimeID,
                workingDirectory: workingDirectory
            )
            for item in staged {
                let sanitizedName = Self.sanitizeAttachmentFilename(item.filename)
                var candidatePath = paths.attachmentPath(filename: sanitizedName)
                if await fs.exists(at: candidatePath) {
                    let uniqueName = Self.deduplicatedAttachmentFilename(sanitizedName)
                    candidatePath = paths.attachmentPath(filename: uniqueName)
                }
                let tempURL = item.tempFileURL
                let data = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: tempURL, options: [.mappedIfSafe])
                }.value
                try await fs.writeFile(data, at: candidatePath, createIntermediateDirectories: true)
                committed.append(item.draftDescriptor.withRewrittenPath(candidatePath))
            }
        }
        return committed
    }

    /// Downloads a remote SSH attachment or tool offload on demand into a temporary preview file (16 MiB cap).
    func stageRemoteResourceForPreview(guestPath: String) async -> ResolvedHarnessResource? {
        guard let sessionID = selectedSessionID else { return nil }
        let targetRuntimeID = draftSession?.sessionID == sessionID
            ? (draftSession?.runtimeID ?? .defaultLocal)
            : (activeSessionDetail?.projection.activeRuntimeID ?? .defaultLocal)
        let cwd = activeSessionDetail?.workingDirectory
            ?? draftSession?.workingDirectory
            ?? WorkspaceStorageLayout.workspacesGuestRoot

        do {
            let fs = try await container.sessionFileSystem(
                for: sessionID,
                runtimeID: targetRuntimeID,
                workingDirectory: cwd
            )
            if let stat = try? await fs.stat(at: guestPath, followLinks: true),
               stat.size > UInt64(Self.maxRemotePreviewBytes) {
                let limitText = ByteCountFormatter.string(
                    fromByteCount: Int64(Self.maxRemotePreviewBytes),
                    countStyle: .file
                )
                activeErrorBanner = String(localized: "File is larger than the \(limitText) preview limit.")
                return nil
            }
            let data = try await fs.readFile(at: guestPath)
            if data.count > Self.maxRemotePreviewBytes {
                let limitText = ByteCountFormatter.string(
                    fromByteCount: Int64(Self.maxRemotePreviewBytes),
                    countStyle: .file
                )
                activeErrorBanner = String(localized: "File is larger than the \(limitText) preview limit.")
                return nil
            }
            let fm = FileManager.default
            let slotDir = remotePreviewStagingDirectory.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
            try fm.createDirectory(at: slotDir, withIntermediateDirectories: true)
            let rawName = URL(fileURLWithPath: guestPath).lastPathComponent
            let fileName = rawName.isEmpty || rawName == "/" ? "file" : rawName
            let stagedURL = slotDir.appendingPathComponent(fileName, isDirectory: false)
            try data.write(to: stagedURL, options: .atomic)
            activeErrorBanner = nil
            return ResolvedHarnessResource(
                guestPath: guestPath,
                hostURL: stagedURL,
                fileName: fileName,
                kind: ResourceURLResolver.classify(url: stagedURL),
                fileSize: UInt64(data.count),
                exists: true,
                isRemote: false
            )
        } catch {
            activeErrorBanner = error.localizedDescription
            return nil
        }
    }

    // MARK: - Runtime Controls & Status Sync

    /// Boots/reconnects the runtime belonging to the currently active session (SSH or Local).
    func bootRuntime() async throws {
        let targetRuntimeID = draftSession?.runtimeID
            ?? activeSessionDetail?.projection.activeRuntimeID
            ?? .defaultLocal
        if targetRuntimeID.isRemoteSSH {
            let sshRuntime = try await container.runtimeRegistry.runtime(for: targetRuntimeID)
            isBootingRuntime = true
            defer { isBootingRuntime = false }
            try await sshRuntime.boot()
            await observeSessionRuntime(for: targetRuntimeID, resolvedRuntime: sshRuntime)
        } else {
            try await bootLocalRuntime()
        }
    }

    func bootLocalRuntime() async throws {
        let runtimeToBoot = try container.requireRuntime()
        isBootingRuntime = true
        defer { isBootingRuntime = false }
        try await runtimeToBoot.boot()
        await container.connectLocalStdioMCPIfNeeded()
        await startObservingLocalRuntime()
        if let activeRuntimeID = draftSession?.runtimeID ?? activeSessionDetail?.projection.activeRuntimeID,
           container.runtimeRegistry.route(for: activeRuntimeID) == .local {
            await observeSessionRuntime(for: activeRuntimeID, resolvedRuntime: runtimeToBoot)
        }
    }

    func refreshLLMStatus() async {
        await container.refreshActiveLLMProviderConfiguration()
        let snap = await container.profileStore.snapshot()
        self.availableLLMProfiles = snap.profiles
        self.activeSelection = snap.activeSelection

        var keyStatus: [UUID: Bool] = [:]
        for profile in snap.profiles {
            keyStatus[profile.id] = (try? await container.profileStore.hasAPIKey(for: profile)) ?? false
        }
        self.llmProfileHasKeyByID = keyStatus

        let activeContext = await container.profileStore.activeModelContext()
        let isConfigured = container.llmProvider.isReadyForRequests
        updateGlobalStatus { status in
            status.activeProfileName = activeContext?.profile.displayName
            status.activeModelID = activeContext?.model.id
            status.activeModelDisplayName = activeContext?.model.effectiveDisplayName
            status.activeContextWindowTokens = activeContext?.model.contextWindowTokens ?? 128_000
            status.activeReasoningConfig = activeContext?.model.reasoning
            status.activeModelSupportsVision = activeContext?.model.supportsVision ?? true
            status.contextSettings = snap.contextSettings
            status.isLLMConfigured = isConfigured
        }

        // If refreshing LLM config recycled the active session's idle driver,
        // reattach or clear the stale observer so the next turn attaches cleanly to the new instance.
        if let selectedSessionID,
           let existing = container.existingDriver(for: selectedSessionID) {
            attachDriverObserver(existing, for: selectedSessionID)
        } else if observedDriverID != nil {
            sessionObserverTask?.cancel()
            sessionObserverTask = nil
            observedDriverID = nil
        }
    }

    func selectActiveLLMModel(profileID: UUID, modelID: String) async {
        do {
            _ = try await container.profileStore.selectActiveModel(profileID: profileID, modelID: modelID)
            await refreshLLMStatus()
            activeErrorBanner = nil
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    func setActiveReasoningLevel(_ level: ReasoningEffortLevel) async {
        do {
            _ = try await container.profileStore.updateActiveModelReasoningLevel(level)
            await refreshLLMStatus()
            activeErrorBanner = nil
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    func updateContextSettings(_ settings: ContextManagementSettings) async {
        do {
            _ = try await container.profileStore.updateContextSettings(settings)
            await refreshLLMStatus()
            activeErrorBanner = nil
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    /// Manually compacts the active session's current epoch into a clean Epoch Checkpoint.
    @discardableResult
    func compactActiveSessionContext() async -> Bool {
        guard let sessionID = selectedSessionID,
              !isDraftSession(sessionID),
              !isCompactingContext else { return false }
        isCompactingContext = true
        defer { isCompactingContext = false }

        do {
            let orchestrator = try await container.orchestrator(for: sessionID)
            attachDriverObserver(orchestrator, for: sessionID)
            let compacted = try await orchestrator.compactSessionNow()
            if compacted == nil {
                activeErrorBanner = String(localized: "Nothing to compact in the current epoch yet.")
                return false
            }
            await reloadSessions(selectInitialIfNeeded: false)
            await refreshSessionDetailFromStore(
                sessionID: sessionID,
                snapshot: orchestrator.currentSnapshot,
                forceReloadEvents: true
            )
            activeErrorBanner = nil
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    // MARK: - Draft Helpers

    private func makeDraftDetailProjection(
        for draft: WorkspaceSessionDraft,
        phase: OrchestratorPhase = .idle,
        cacheMetrics: SessionCacheMetrics = .zero,
        externalSessionState: ACPSessionState? = nil
    ) -> SessionDetailProjection {
        let trimmedDraftTitle = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let projection = SessionProjection(
            sessionID: draft.sessionID,
            title: trimmedDraftTitle,
            titleSource: trimmedDraftTitle.isEmpty ? .untitled : .user,
            createdAt: draft.createdAt,
            updatedAt: draft.createdAt,
            status: .idle,
            activeRuntimeID: draft.runtimeID,
            workingDirectory: draft.workingDirectory,
            workspaceBinding: draft.workspaceBinding,
            agentDriverID: draft.agentDriverID
        )
        let resolvedExternalState: ACPSessionState? = draft.agentDriverID.isBuiltIn
            ? nil
            : (externalSessionState ?? ACPSessionState(connectionState: .disconnected))
        return SessionDetailProjection(
            projection: projection,
            persistedTimelineItems: [],
            activePlan: nil,
            phase: phase,
            queuedPrompts: [],
            isQueueHeld: false,
            workingDirectory: draft.workingDirectory,
            epochIndex: 0,
            cacheMetrics: cacheMetrics,
            sessionRuntimeState: activeSessionRuntimeState,
            sessionRuntimeDescriptor: activeSessionRuntimeDescriptor,
            sessionRuntimeUnavailableReason: activeSessionRuntimeUnavailableReason,
            driverCapabilities: draft.agentDriverID.isBuiltIn ? .builtInAll : .externalACP,
            externalSessionState: resolvedExternalState
        )
    }

    private func cleanupDraftArtifacts(for draft: WorkspaceSessionDraft) {
        composerDraftStore.remove(for: draft.sessionID)
        if !draft.agentDriverID.isBuiltIn {
            let container = self.container
            let sid = draft.sessionID
            Task { await container.evictSessionDriver(sid) }
        }
        if !draft.runtimeID.isRemoteSSH {
            container.storageLayout.removeSessionAuxiliaryDirectories(for: draft.sessionID)
            if draft.workspaceBinding.ownsIsolatedDirectory(for: draft.sessionID) {
                container.storageLayout.removeIsolatedChatDirectory(for: draft.sessionID)
            }
        }
    }

    // MARK: - Private Stream Subscriptions

    /// Dedicated observer for the active local Linux runtime slot (`RuntimeRegistry.localBroadcaster`) —
    /// populates `globalStatus`, cancels stale auto-boot tasks across engine switches, and rebinds
    /// the active local session runtime observer automatically without ever overwriting SSH sessions.
    private func startObservingLocalRuntime() async {
        localRuntimeObserverTask?.cancel()
        localRuntimeObserverTask = nil

        await container.runtimeRegistry.startLocalStateRelayIfNeeded()
        let initialSnapshot = container.runtimeRegistry.activeLocalSnapshot
        await applyLocalRuntimeSlotSnapshot(initialSnapshot)

        let slotStream = container.runtimeRegistry.subscribeActiveLocalRuntime()
        localRuntimeObserverTask = Task { [weak self] in
            for await snapshot in slotStream {
                guard let self, !Task.isCancelled else { return }
                await self.applyLocalRuntimeSlotSnapshot(snapshot)
            }
        }
    }

    private func applyLocalRuntimeSlotSnapshot(_ snapshot: ActiveLocalRuntimeSnapshot) async {
        let generationChanged = lastObservedLocalGeneration != nil && lastObservedLocalGeneration != snapshot.generation
        lastObservedLocalGeneration = snapshot.generation

        if generationChanged {
            autoBootTask?.cancel()
            autoBootTask = nil
            autoBootToken = nil
        }

        if let localRuntime = snapshot.runtime {
            updateGlobalStatus { status in
                status.runtimeState = snapshot.state
                status.runtimeDescriptor = snapshot.descriptor ?? localRuntime.descriptor
                status.runtimeUnavailableReason = snapshot.unavailableReason
            }
        } else {
            let reason = snapshot.unavailableReason ?? String(localized: "No local Linux runtime is available.")
            updateGlobalStatus { status in
                status.runtimeState = .failed(reason)
                status.runtimeDescriptor = nil
                status.runtimeUnavailableReason = reason
            }
        }

        if generationChanged {
            if let draft = draftSession, container.runtimeRegistry.route(for: draft.runtimeID) == .local {
                let updatedID = snapshot.effectiveRuntimeID ?? draft.runtimeID
                if updatedID != draft.runtimeID {
                    draftSession = WorkspaceSessionDraft(
                        sessionID: draft.sessionID,
                        title: draft.title,
                        runtimeID: updatedID,
                        workingDirectory: draft.workingDirectory,
                        workspaceBinding: draft.workspaceBinding,
                        agentDriverID: draft.agentDriverID,
                        createdAt: draft.createdAt
                    )
                }
                await observeSessionRuntime(for: updatedID, resolvedRuntime: snapshot.runtime)
            } else if let selectedSessionID,
                      let detail = activeSessionDetail,
                      let activeRuntimeID = detail.projection.activeRuntimeID,
                      container.runtimeRegistry.route(for: activeRuntimeID) == .local {
                sessionObserverTask?.cancel()
                sessionObserverTask = nil
                observedDriverID = nil
                await observeSessionRuntime(for: activeRuntimeID, resolvedRuntime: snapshot.runtime)
                if snapshot.phase.allowsLocalAdmission,
                   let driver = try? await container.driver(for: selectedSessionID),
                   self.selectedSessionID == selectedSessionID {
                    attachDriverObserver(driver, for: selectedSessionID)
                }
            }
        }
    }

    /// Observes the runtime belonging to the currently active session and projects it ONLY into `activeSessionDetail`.
    private func observeSessionRuntime(
        for runtimeID: RuntimeID,
        resolvedRuntime: (any ExecutionRuntime)? = nil
    ) async {
        let runtime: (any ExecutionRuntime)?
        let unavailableReason: String?

        switch container.runtimeRegistry.route(for: runtimeID) {
        case .local:
            let localSnapshot = container.runtimeRegistry.activeLocalSnapshot
            runtime = resolvedRuntime ?? localSnapshot.runtime
            unavailableReason = runtime == nil
                ? (localSnapshot.unavailableReason ?? String(localized: "Local Linux runtime unavailable"))
                : nil
        case .ssh(let hostID):
            let hostExists = container.sshConfigStore.host(id: hostID) != nil
            if let resolvedRuntime {
                runtime = resolvedRuntime
                unavailableReason = nil
            } else if let existing = await container.runtimeRegistry.existingRuntime(exactID: runtimeID) {
                runtime = existing
                unavailableReason = nil
            } else if hostExists {
                runtime = nil
                unavailableReason = nil
            } else {
                runtime = nil
                unavailableReason = String(localized: "SSH host profile not found.")
            }
        case .unsupported(let badID):
            runtime = nil
            unavailableReason = RuntimeRegistryError.unsupportedRuntimeID(badID).localizedDescription
        }

        let runtimeEffectiveID = runtime?.descriptor.id
        if observedSessionRuntimeID == runtimeID,
           observedSessionRuntimeEffectiveID == runtimeEffectiveID,
           sessionRuntimeObserverTask != nil,
           let runtime {
            let latestState = await runtime.currentState
            applyActiveSessionRuntime(
                state: latestState,
                descriptor: runtime.descriptor,
                unavailableReason: nil
            )
            return
        }

        sessionRuntimeObserverTask?.cancel()
        sessionRuntimeObserverTask = nil
        observedSessionRuntimeID = runtimeID
        observedSessionRuntimeEffectiveID = runtimeEffectiveID

        guard let runtime else {
            if runtimeID.isRemoteSSH, unavailableReason == nil {
                // Cold SSH session whose host profile exists: idle until first send/connect.
                let hostState = runtimeID.sshHostID.flatMap { sshHostStates[$0] } ?? .uninitialized
                applyActiveSessionRuntime(
                    state: hostState,
                    descriptor: nil,
                    unavailableReason: nil
                )
            } else {
                let reason = unavailableReason ?? String(localized: "Execution runtime unavailable.")
                applyActiveSessionRuntime(
                    state: .failed(reason),
                    descriptor: nil,
                    unavailableReason: reason
                )
            }
            return
        }

        let initialState = await runtime.currentState
        applyActiveSessionRuntime(
            state: initialState,
            descriptor: runtime.descriptor,
            unavailableReason: nil
        )

        let runtimeStream = ThrottledStreamCoalescer.coalesce(
            runtime.subscribeState(),
            window: .milliseconds(24),
            shouldEmitImmediately: { next, prev in next != prev }
        )
        sessionRuntimeObserverTask = Task { [weak self] in
            for await state in runtimeStream {
                guard let self, !Task.isCancelled, self.observedSessionRuntimeID == runtimeID else { return }
                self.applyActiveSessionRuntime(
                    state: state,
                    descriptor: runtime.descriptor,
                    unavailableReason: nil
                )
            }
        }
    }

    private func applyActiveSessionRuntime(
        state: RuntimeState,
        descriptor: RuntimeDescriptor?,
        unavailableReason: String?
    ) {
        activeSessionRuntimeState = state
        activeSessionRuntimeDescriptor = descriptor
        activeSessionRuntimeUnavailableReason = unavailableReason

        guard let detail = activeSessionDetail else { return }
        if detail.sessionRuntimeState == state,
           detail.sessionRuntimeDescriptor == descriptor,
           detail.sessionRuntimeUnavailableReason == unavailableReason {
            return
        }
        activeSessionDetail = SessionDetailProjection(
            projection: detail.projection,
            persistedTimelineItems: detail.persistedTimelineItems,
            activePlan: detail.activePlan,
            phase: detail.phase,
            queuedPrompts: detail.queuedPrompts,
            isQueueHeld: detail.isQueueHeld,
            workingDirectory: detail.workingDirectory,
            epochIndex: detail.epochIndex,
            cacheMetrics: detail.cacheMetrics,
            sessionRuntimeState: state,
            sessionRuntimeDescriptor: descriptor,
            sessionRuntimeUnavailableReason: unavailableReason,
            driverCapabilities: detail.driverCapabilities,
            externalSessionState: detail.externalSessionState
        )
    }

    private func startGlobalObservers() {
        for task in globalObserverTasks { task.cancel() }
        globalObserverTasks.removeAll()

        let coordinator = container.platformCoordinator

        let lifecycleStream = coordinator.backgroundLifecycle.subscribe()
        globalObserverTasks.append(Task { [weak self] in
            for await snapshot in lifecycleStream {
                guard let self, !Task.isCancelled else { return }
                self.updateGlobalStatus { $0.backgroundLifecycle = snapshot }
            }
        })

        let networkStream = ThrottledStreamCoalescer.coalesce(
            coordinator.networkObserver.subscribe(),
            window: .milliseconds(33),
            shouldEmitImmediately: { next, prev in next.status != prev?.status }
        )
        globalObserverTasks.append(Task { [weak self] in
            for await snapshot in networkStream {
                guard let self, !Task.isCancelled else { return }
                self.updateGlobalStatus { $0.networkStatus = snapshot }
            }
        })

        let hangStream = ThrottledStreamCoalescer.coalesce(
            coordinator.diagnostics.hangDetector.subscribe(),
            window: .milliseconds(33),
            shouldEmitImmediately: { next, prev in next.totalHangCount != prev?.totalHangCount }
        )
        globalObserverTasks.append(Task { [weak self] in
            for await snapshot in hangStream {
                guard let self, !Task.isCancelled else { return }
                self.updateGlobalStatus { $0.hangDetector = snapshot }
            }
        })

        let subagentStream = ThrottledStreamCoalescer.coalesce(
            container.subagentCoordinator.subscribeSnapshots(),
            window: .milliseconds(50),
            shouldEmitImmediately: { next, prev in next.count != prev?.count }
        )
        globalObserverTasks.append(Task { [weak self] in
            for await snapshots in subagentStream {
                guard let self, !Task.isCancelled else { return }
                self.subagentProgressChannel.publish(snapshots)
            }
        })

        let sshConfigStream = container.sshConfigStore.subscribe()
        globalObserverTasks.append(Task { [weak self] in
            for await snapshot in sshConfigStream {
                guard let self, !Task.isCancelled else { return }
                self.sshHosts = snapshot.hosts
                self.sshKeys = snapshot.keys
                self.refreshWorkspaces()
                if let activeRuntimeID = self.observedSessionRuntimeID, activeRuntimeID.isRemoteSSH {
                    await self.observeSessionRuntime(for: activeRuntimeID)
                }
            }
        })

        let sshStateStream = container.runtimeRegistry.subscribeHostStates()
        globalObserverTasks.append(Task { [weak self] in
            for await states in sshStateStream {
                guard let self, !Task.isCancelled else { return }
                if self.sshHostStates != states {
                    self.sshHostStates = states
                    if let activeRuntimeID = self.observedSessionRuntimeID,
                       let hostID = activeRuntimeID.sshHostID,
                       let updatedState = states[hostID],
                       self.sessionRuntimeObserverTask == nil {
                        self.applyActiveSessionRuntime(
                            state: updatedState,
                            descriptor: self.activeSessionRuntimeDescriptor,
                            unavailableReason: self.activeSessionRuntimeUnavailableReason
                        )
                    }
                }
            }
        })

        let sessionsStream = container.sessionStore.subscribeSessions()
        globalObserverTasks.append(Task { [weak self] in
            for await latest in sessionsStream {
                guard let self, !Task.isCancelled else { return }
                if self.sessions != latest {
                    self.sessions = latest
                }
                if let current = self.activeSessionDetail,
                   let updatedProjection = latest.first(where: { $0.sessionID == current.projection.sessionID }),
                   (updatedProjection.title != current.projection.title || updatedProjection.titleSource != current.projection.titleSource) {
                    self.activeSessionDetail = SessionDetailProjection(
                        projection: updatedProjection,
                        persistedTimelineItems: current.persistedTimelineItems,
                        activePlan: current.activePlan,
                        phase: current.phase,
                        queuedPrompts: current.queuedPrompts,
                        isQueueHeld: current.isQueueHeld,
                        workingDirectory: current.workingDirectory,
                        epochIndex: current.epochIndex,
                        cacheMetrics: current.cacheMetrics,
                        sessionRuntimeState: current.sessionRuntimeState,
                        sessionRuntimeDescriptor: current.sessionRuntimeDescriptor,
                        sessionRuntimeUnavailableReason: current.sessionRuntimeUnavailableReason,
                        driverCapabilities: current.driverCapabilities,
                        externalSessionState: current.externalSessionState
                    )
                }
            }
        })
    }

    private func bindSession(_ sessionID: SessionID) async {
        sessionWarmupTask?.cancel()
        sessionWarmupTask = nil
        sessionObserverTask?.cancel()
        sessionObserverTask = nil
        observedDriverID = nil
        cachedTree = nil
        cachedEventsSessionID = sessionID
        cachedEventsLatestSequence = -1
        cachedEventsActiveLeafID = nil
        cachedProjectionSessionID = nil
        cachedProjectionLatestSequence = -1
        cachedProjectionActiveLeafID = nil
        cachedLiveToolStates = [:]
        cachedPersistedTimelineItems = []
        streamingStartTimeByKey.removeAll(keepingCapacity: true)

        // Load initial persisted events & projection immediately.
        await refreshSessionDetailFromStore(
            sessionID: sessionID,
            snapshot: container.existingDriver(for: sessionID)?.currentSnapshot,
            forceReloadEvents: true
        )
        guard selectedSessionID == sessionID else { return }

        let targetRuntimeID = activeSessionDetail?.projection.activeRuntimeID ?? .defaultLocal
        if !targetRuntimeID.isRemoteSSH {
            await observeSessionRuntime(for: targetRuntimeID, resolvedRuntime: container.runtime)
            guard container.runtime != nil else { return }
        } else {
            if let sshRuntime = try? await container.runtimeRegistry.runtime(for: targetRuntimeID) {
                guard selectedSessionID == sessionID else { return }
                await observeSessionRuntime(for: targetRuntimeID, resolvedRuntime: sshRuntime)
            } else {
                guard selectedSessionID == sessionID else { return }
                await observeSessionRuntime(for: targetRuntimeID, resolvedRuntime: nil)
                return
            }
        }

        guard selectedSessionID == sessionID else { return }
        do {
            let driver = try await container.driver(for: sessionID)
            guard selectedSessionID == sessionID else { return }
            attachDriverObserver(driver, for: sessionID)
            scheduleExternalSessionWarmup(for: driver, sessionID: sessionID)
        } catch {
            if selectedSessionID == sessionID {
                activeErrorBanner = error.localizedDescription
            }
        }
    }

    private func bindDraftACPDriverIfNeeded(for draft: WorkspaceSessionDraft, evictExistingFirst: Bool) {
        sessionWarmupTask?.cancel()
        sessionWarmupTask = nil
        guard case .acp(let profileID) = draft.agentDriverID else { return }
        guard draft.runtimeID.isRemoteSSH else { return }

        let draftID = draft.sessionID
        let runtimeID = draft.runtimeID
        let workingDirectory = draft.workingDirectory
        let expectedDriverID = draft.agentDriverID

        sessionWarmupTask = Task { [weak self] in
            guard let self else { return }
            if evictExistingFirst {
                await self.container.evictSessionDriver(draftID)
            }
            guard !Task.isCancelled,
                  self.selectedSessionID == draftID,
                  self.draftSession?.sessionID == draftID,
                  self.draftSession?.agentDriverID == expectedDriverID else {
                return
            }
            do {
                let driver = try await self.container.draftACPDriver(
                    sessionID: draftID,
                    profileID: profileID,
                    runtimeID: runtimeID,
                    workingDirectory: workingDirectory
                )
                guard !Task.isCancelled,
                      self.selectedSessionID == draftID,
                      self.draftSession?.sessionID == draftID,
                      self.draftSession?.agentDriverID == expectedDriverID else {
                    return
                }
                self.attachDriverObserver(driver, for: draftID)
                await self.applyOrchestratorSnapshot(driver.currentSnapshot)
                await driver.prepareSession()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      self.selectedSessionID == draftID,
                      let currentDraft = self.draftSession,
                      currentDraft.sessionID == draftID else {
                    return
                }
                self.activeSessionDetail = self.makeDraftDetailProjection(
                    for: currentDraft,
                    externalSessionState: ACPSessionState(connectionState: .failed(error.localizedDescription))
                )
            }
        }
    }

    private func scheduleExternalSessionWarmup(for driver: any AgentSessionDriver, sessionID: SessionID) {
        guard driver.capabilities.contains(.managesExternalSessionConfig) else { return }
        sessionWarmupTask?.cancel()
        sessionWarmupTask = Task { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, self.selectedSessionID == sessionID else { return }
            await driver.prepareSession()
        }
    }

    private func attachDriverObserver(_ driver: any AgentSessionDriver, for sessionID: SessionID) {
        let targetID = ObjectIdentifier(driver)
        guard observedDriverID != targetID || sessionObserverTask == nil else { return }

        sessionObserverTask?.cancel()
        observedDriverID = targetID

        let throttledSnapshots = ThrottledStreamCoalescer.coalesce(
            driver.subscribeState(),
            window: .milliseconds(50),
            shouldEmitImmediately: { next, prev in
                guard let prev else { return true }
                return next.phase != prev.phase
                    || next.queuedPrompts != prev.queuedPrompts
                    || next.isQueueHeld != prev.isQueueHeld
                    || next.activePlan != prev.activePlan
                    || next.projection?.latestSequence != prev.projection?.latestSequence
                    || next.projection?.activeLeafID != prev.projection?.activeLeafID
                    || next.projection?.title != prev.projection?.title
                    || next.projection?.titleSource != prev.projection?.titleSource
                    || next.externalSessionState != prev.externalSessionState
                    || next.liveToolStates != prev.liveToolStates
                    || (next.streaming == nil) != (prev.streaming == nil)
            }
        )

        sessionObserverTask = Task { [weak self] in
            for await snapshot in throttledSnapshots {
                guard let self, !Task.isCancelled, self.selectedSessionID == sessionID else {
                    return
                }
                await self.applyOrchestratorSnapshot(snapshot)
            }
        }
    }

    private func publishStreamingState(from snapshot: OrchestratorSnapshot?, sessionID: SessionID) {
        if let streaming = snapshot?.streaming {
            let key = "\(streaming.turnID.uuidString)-\(streaming.stepIndex)"
            let startedAt: Date
            if let existing = streamingStartTimeByKey[key] {
                startedAt = existing
            } else {
                let now = Date()
                streamingStartTimeByKey[key] = now
                startedAt = now
            }
            let workingDir = snapshot?.workingDirectory
                ?? activeSessionDetail?.workingDirectory
                ?? RuntimeSessionContext.defaultWorkingDirectory
            let runtimeContext = RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDir)
            if let item = SessionTimelineProjector.buildStreamingItem(
                from: streaming,
                timestamp: startedAt,
                resolver: resourceResolver,
                context: runtimeContext
            ) {
                liveStreamChannel.publish(
                    LiveStreamChannel.Snapshot(
                        sessionID: sessionID,
                        turnID: streaming.turnID,
                        stepIndex: streaming.stepIndex,
                        startedAt: startedAt,
                        item: item,
                        latestUsage: streaming.latestUsage,
                        toolStates: streaming.toolStates
                    )
                )
            } else {
                liveStreamChannel.publish(nil)
            }
        } else {
            if !streamingStartTimeByKey.isEmpty {
                streamingStartTimeByKey.removeAll(keepingCapacity: true)
            }
            liveStreamChannel.publish(nil)
        }
    }

    private func applyOrchestratorSnapshot(_ snapshot: OrchestratorSnapshot) async {
        // Draft sessions live in memory until the first prompt is materialized in SQLite.
        if let draft = draftSession, draft.sessionID == snapshot.sessionID {
            let nextDetail = makeDraftDetailProjection(
                for: draft,
                phase: snapshot.phase,
                cacheMetrics: snapshot.cacheMetrics,
                externalSessionState: snapshot.externalSessionState
            )
            if activeSessionDetail != nextDetail {
                activeSessionDetail = nextDetail
            }
            return
        }

        // When streaming tokens are active, route them straight to the UIKit channel without
        // mutating `@Observable` `activeSessionDetail`.
        if snapshot.streaming != nil {
            publishStreamingState(from: snapshot, sessionID: snapshot.sessionID)
        }

        let latestSeq = snapshot.projection?.latestSequence ?? -1
        let activeLeafID = snapshot.projection?.activeLeafID
        let needsEventUpdate = (cachedEventsSessionID != snapshot.sessionID)
            || (latestSeq != cachedEventsLatestSequence)
            || (activeLeafID != cachedEventsActiveLeafID)
            || (snapshot.liveToolStates != cachedLiveToolStates)

        // Fast path: when only streaming tokens changed and all discrete session metadata
        // matches the current detail, skip rebuilding `activeSessionDetail` entirely!
        if !needsEventUpdate,
           let current = activeSessionDetail,
           current.projection.sessionID == snapshot.sessionID,
           (snapshot.projection == nil || snapshot.projection == current.projection),
           current.phase == snapshot.phase,
           current.activePlan == snapshot.activePlan,
           current.queuedPrompts == snapshot.queuedPrompts,
           current.isQueueHeld == snapshot.isQueueHeld,
           current.workingDirectory == snapshot.workingDirectory,
           current.epochIndex == snapshot.epochIndex,
           current.cacheMetrics == snapshot.cacheMetrics,
           current.externalSessionState == snapshot.externalSessionState {
            if snapshot.streaming == nil {
                publishStreamingState(from: snapshot, sessionID: snapshot.sessionID)
            }
            return
        }

        await refreshSessionDetailFromStore(
            sessionID: snapshot.sessionID,
            snapshot: snapshot,
            forceReloadEvents: false
        )
        if needsEventUpdate {
            if let updatedProjection = snapshot.projection,
               let idx = sessions.firstIndex(where: { $0.sessionID == updatedProjection.sessionID }) {
                sessions[idx] = updatedProjection
                sessions.sort { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.createdAt > rhs.createdAt
                }
            } else {
                await reloadSessions(selectInitialIfNeeded: false)
            }
        }
    }

    private func refreshSessionDetailFromStore(
        sessionID: SessionID,
        snapshot: OrchestratorSnapshot?,
        forceReloadEvents: Bool = false
    ) async {
        do {
            let projection: SessionProjection
            if let snapProjection = snapshot?.projection {
                projection = snapProjection
            } else if let stored = try await container.sessionStore.projection(for: sessionID) {
                projection = stored
            } else {
                liveStreamChannel.publish(nil)
                activeSessionDetail = nil
                return
            }

            let isSameSession = (cachedEventsSessionID == sessionID)
            let treeStale = forceReloadEvents
                || !isSameSession
                || cachedTree == nil
                || projection.latestSequence != cachedEventsLatestSequence
                || projection.activeLeafID != cachedEventsActiveLeafID

            let eventsChanged: Bool
            if treeStale {
                let loadedTree = try await container.sessionStore.loadTree(for: sessionID)
                cachedTree = loadedTree
                cachedEventsSessionID = sessionID
                cachedEventsLatestSequence = projection.latestSequence
                cachedEventsActiveLeafID = loadedTree.activeLeafID
                eventsChanged = true
            } else {
                eventsChanged = false
            }

            let liveToolStates = snapshot?.liveToolStates ?? [:]
            let needsProjectionRebuild = eventsChanged
                || cachedProjectionSessionID != sessionID
                || cachedProjectionLatestSequence != cachedEventsLatestSequence
                || cachedProjectionActiveLeafID != cachedEventsActiveLeafID
                || cachedLiveToolStates != liveToolStates

            if needsProjectionRebuild, let tree = cachedTree {
                let workingDir = snapshot?.workingDirectory ?? projection.workingDirectory
                let runtimeContext = RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDir)
                cachedPersistedTimelineItems = SessionTimelineProjector.buildPersistedConversationItems(
                    tree: tree,
                    resolver: resourceResolver,
                    context: runtimeContext,
                    liveToolStates: liveToolStates
                )
                cachedProjectionSessionID = sessionID
                cachedProjectionLatestSequence = cachedEventsLatestSequence
                cachedProjectionActiveLeafID = cachedEventsActiveLeafID
                cachedLiveToolStates = liveToolStates
            }

            let plan: SessionPlan?
            if let snapshot {
                plan = snapshot.activePlan
            } else {
                plan = try await container.planStore.currentPlan(for: sessionID)
            }

            guard selectedSessionID == sessionID else { return }

            let caps: AgentDriverCapabilities = container.existingDriver(for: sessionID)?.capabilities
                ?? (projection.agentDriverID.isBuiltIn ? .builtInAll : .externalACP)
            let resolvedExternalState: ACPSessionState? = projection.agentDriverID.isBuiltIn
                ? nil
                : (
                    snapshot?.externalSessionState
                        ?? container.existingDriver(for: sessionID)?.currentSnapshot.externalSessionState
                        ?? ACPSessionState(
                            connectionState: .disconnected,
                            remoteSessionID: projection.externalSessionID
                        )
                )

            let nextDetail = SessionDetailProjection(
                projection: projection,
                persistedTimelineItems: cachedPersistedTimelineItems,
                activePlan: plan,
                phase: snapshot?.phase ?? .idle,
                queuedPrompts: snapshot?.queuedPrompts ?? [],
                isQueueHeld: snapshot?.isQueueHeld ?? false,
                workingDirectory: snapshot?.workingDirectory ?? projection.workingDirectory,
                epochIndex: snapshot?.epochIndex ?? projection.latestCompactionEpoch,
                cacheMetrics: snapshot?.cacheMetrics ?? .zero,
                sessionRuntimeState: activeSessionRuntimeState,
                sessionRuntimeDescriptor: activeSessionRuntimeDescriptor,
                sessionRuntimeUnavailableReason: activeSessionRuntimeUnavailableReason,
                driverCapabilities: caps,
                externalSessionState: resolvedExternalState
            )
            if activeSessionDetail != nextDetail {
                activeSessionDetail = nextDetail
            }
            // Clear or sync streaming AFTER persisted `activeSessionDetail` is in place so
            // streaming -> persisted handoff has zero 1-frame disappear/reappear flash.
            publishStreamingState(from: snapshot, sessionID: sessionID)
        } catch {
            if selectedSessionID == sessionID {
                activeErrorBanner = error.localizedDescription
            }
        }
    }

    private func updateGlobalStatus(_ mutate: (inout AppGlobalStatusProjection) -> Void) {
        var next = globalStatus
        mutate(&next)
        if next != globalStatus {
            globalStatus = next
        }
    }

    private static func sanitizeAttachmentFilename(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "attachment-\(UUID().uuidString.prefix(8))" : cleaned
    }

    private static func deduplicatedAttachmentFilename(_ filename: String) -> String {
        let suffix = String(UUID().uuidString.lowercased().prefix(8))
        let url = URL(fileURLWithPath: filename)
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        if ext.isEmpty {
            return "\(stem)-\(suffix)"
        }
        return "\(stem)-\(suffix).\(ext)"
    }
}
