import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import Observation

/// Central `@MainActor @Observable` session & presentation state coordinator owned by `RootTabBarController`.
///
/// Consolidates the presentation stores (`PureChatViewModel`, `WorkspaceStore`,
/// `SettingsAndDiagnosticsViewModel`), pending approval queue tracking, and reactive store observers.
@MainActor
@Observable
final class AppSessionCoordinator {
    let container: AppContainer
    let pureChatViewModel: PureChatViewModel
    let workspaceStore: WorkspaceStore
    let settingsViewModel: SettingsAndDiagnosticsViewModel
    let mcpSettingsViewModel: MCPSettingsViewModel

    var settingsNavPath: [SettingsSubpage] = []
    var searchText: String = ""

    // Reactive tracking snapshots
    @ObservationIgnored private var isObserving = false
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var lastActivePureChatIDs: Set<PureChatID> = []
    @ObservationIgnored private var lastActiveSessionIDs: Set<SessionID> = []

    // Shell callbacks wired by `RootTabBarController`
    @ObservationIgnored var onValidPureChatIDsChanged: ((Set<PureChatID>) -> Void)?
    @ObservationIgnored var onValidSessionIDsChanged: ((Set<SessionID>) -> Void)?

    init(container: AppContainer) {
        self.container = container
        let store = WorkspaceStore(container: container)
        let mcpVM = MCPSettingsViewModel(container: container)
        self.pureChatViewModel = PureChatViewModel(container: container)
        self.workspaceStore = store
        self.mcpSettingsViewModel = mcpVM
        self.settingsViewModel = SettingsAndDiagnosticsViewModel(
            container: container,
            workspaceStore: store,
            mcpViewModel: mcpVM
        )
        self.lastActivePureChatIDs = activePureChatIDs
        self.lastActiveSessionIDs = activeSessionIDs
    }

    var activePureChatIDs: Set<PureChatID> {
        var ids = Set(pureChatViewModel.chats.map(\.id))
        if let draftID = pureChatViewModel.draftChat?.id {
            ids.insert(draftID)
        }
        return ids
    }

    var activeSessionIDs: Set<SessionID> {
        var ids = Set(workspaceStore.sessions.map(\.sessionID))
        if let draftID = workspaceStore.draftSession?.sessionID {
            ids.insert(draftID)
        }
        return ids
    }

    func start(
        autoBootstrapOnAppear: Bool,
        debugRPCPort: UInt16?,
        deferRuntimeBootUntilWorkspaceAccess: Bool
    ) async {
        guard !hasStarted else { return }
        hasStarted = true

        startObservingStores()

        if autoBootstrapOnAppear {
            await container.bootstrap(
                startPlatformServices: true,
                installFatalSignalHandlers: true,
                debugRPCPort: debugRPCPort
            )
        }
        await pureChatViewModel.start()
        await workspaceStore.start(
            autoBootRuntime: autoBootstrapOnAppear,
            deferRuntimeBootUntilWorkspaceAccess: deferRuntimeBootUntilWorkspaceAccess
        )
        evaluateObservedChanges()
    }

    func stop() {
        isObserving = false
        pureChatViewModel.stop()
        workspaceStore.stop()
        mcpSettingsViewModel.stopObserving()
    }

    // MARK: - File Browser ViewModel Helpers

    func makeFileBrowserViewModel(
        runtimeID: RuntimeID? = nil,
        initialDirectory: String,
        sessionID: SessionID? = nil,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        isolatedRootDisplayName: String? = nil
    ) -> FileBrowserViewModel {
        FileBrowserViewModel(
            container: container,
            runtimeID: runtimeID ?? container.activeLocalRuntimeID ?? .defaultLocal,
            initialDirectory: initialDirectory,
            sessionID: sessionID,
            workspaceBinding: workspaceBinding,
            isolatedRootDisplayName: isolatedRootDisplayName
        )
    }

    func makeActiveSessionFileBrowserViewModel() -> FileBrowserViewModel? {
        guard let sessionID = workspaceStore.selectedSessionID else { return nil }

        if let draft = workspaceStore.draftSession, draft.sessionID == sessionID {
            if !draft.runtimeID.isRemoteSSH,
               draft.workspaceBinding.ownsIsolatedDirectory(for: draft.sessionID) {
                _ = try? container.storageLayout.ensureIsolatedChatDirectoryExists(for: draft.sessionID)
            }
            return makeFileBrowserViewModel(
                runtimeID: draft.runtimeID,
                initialDirectory: draft.workingDirectory,
                sessionID: draft.isIsolatedSession ? draft.sessionID : nil,
                workspaceBinding: draft.workspaceBinding,
                isolatedRootDisplayName: draft.isIsolatedSession ? WorkspacePathFormatter.isolatedFolderLocalizedTitle : nil
            )
        }

        let sessionSummary = workspaceStore.sessions.first(where: { $0.sessionID == sessionID })
        let projection = workspaceStore.activeSessionDetail?.projection ?? sessionSummary
        let runtimeID = projection?.activeRuntimeID ?? container.activeLocalRuntimeID ?? .defaultLocal
        let directory = workspaceStore.activeSessionDetail?.workingDirectory
            ?? projection?.workingDirectory
            ?? WorkspaceStorageLayout.workspacesGuestRoot
        let binding = projection?.workspaceBinding ?? .shared(workspaceID: nil)
        if !runtimeID.isRemoteSSH, let ownerID = binding.isolatedOwnerSessionID {
            _ = try? container.storageLayout.ensureIsolatedChatDirectoryExists(for: ownerID)
        }
        let isolatedTitle: String? = binding.isIsolated
            ? WorkspacePathFormatter.isolatedFolderLocalizedTitle
            : nil

        return makeFileBrowserViewModel(
            runtimeID: runtimeID,
            initialDirectory: directory,
            sessionID: sessionID,
            workspaceBinding: binding,
            isolatedRootDisplayName: isolatedTitle
        )
    }

    // MARK: - Store Observation Loop

    private func startObservingStores() {
        guard !isObserving else { return }
        isObserving = true
        registerObservationPass()
    }

    private func registerObservationPass() {
        guard isObserving else { return }
        withObservationTracking {
            _ = workspaceStore.selectedSessionID
            _ = workspaceStore.draftSession?.sessionID
            _ = workspaceStore.sessions
            _ = pureChatViewModel.chats
            _ = pureChatViewModel.draftChat?.id
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.evaluateObservedChanges()
                self.registerObservationPass()
            }
        }
    }

    private func evaluateObservedChanges() {
        let validPureIDs = activePureChatIDs
        if validPureIDs != lastActivePureChatIDs {
            lastActivePureChatIDs = validPureIDs
            onValidPureChatIDsChanged?(validPureIDs)
        }

        let validSessionIDs = activeSessionIDs
        if validSessionIDs != lastActiveSessionIDs {
            lastActiveSessionIDs = validSessionIDs
            onValidSessionIDsChanged?(validSessionIDs)
        }
    }
}
