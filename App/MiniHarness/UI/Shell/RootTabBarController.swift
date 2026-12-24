import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit

enum RootAppTab: String, Hashable {
    case pureChats
    case workspaces
    case settings
    case search
}

/// Pure UIKit root application shell (`UIWindow.rootViewController`) built directly on iOS 26
/// `UITabBarController` (`UITab` / `UISearchTab`) + per-tab `UINavigationController`.
///
/// `UINavigationController` itself is the single source of truth for chat/workspace navigation
/// (zero SwiftUI path mirroring, zero `AnyView` re-wrapping, zero `pendingPopID` guards).
@MainActor
final class RootTabBarController: UITabBarController,
    UITabBarControllerDelegate,
    UINavigationControllerDelegate,
    UISearchResultsUpdating
{
    let coordinator: AppSessionCoordinator

    private let autoBootstrapOnAppear: Bool
    private let debugRPCPort: UInt16?

    private var pureChatsRootVC: UIHostingController<PureChatsRootScreen>!
    private var workspacesRootVC: UIHostingController<WorkspacesRootScreen>!
    private var settingsRootVC: UIHostingController<SettingsRootScreen>!
    private var searchRootVC: UIHostingController<SearchRootScreen>!

    private var pureChatsNav: UINavigationController!
    private var workspacesNav: UINavigationController!
    private var searchNav: UINavigationController!
    private let searchController = UISearchController(searchResultsController: nil)

    private var pureChatsTab: UITab!
    private var workspacesTab: UITab!
    private var settingsTab: UITab!
    private var searchTab: UISearchTab!

    private var pendingSettingsSubpageAfterModelPicker: SettingsSubpage?

    init(
        container: AppContainer,
        autoBootstrapOnAppear: Bool = false,
        debugRPCPort: UInt16? = nil
    ) {
        self.coordinator = AppSessionCoordinator(container: container)
        self.autoBootstrapOnAppear = autoBootstrapOnAppear
        self.debugRPCPort = debugRPCPort
        super.init(nibName: nil, bundle: nil)

        configureRootControllers()
        configureTabs()
        wireCoordinatorCallbacks()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let deferBoot = (selectedTab === pureChatsTab)
        Task { [weak self] in
            guard let self else { return }
            await self.coordinator.start(
                autoBootstrapOnAppear: self.autoBootstrapOnAppear,
                debugRPCPort: self.debugRPCPort,
                deferRuntimeBootUntilWorkspaceAccess: deferBoot
            )
        }
    }

    func stop() {
        coordinator.stop()
    }

    // MARK: - Tab & Navigation Setup

    private func configureRootControllers() {
        pureChatsRootVC = UIHostingController(
            rootView: PureChatsRootScreen(
                coordinator: coordinator,
                onSelectChat: { [weak self] chatID in
                    self?.openPureChat(chatID)
                },
                onCreateChat: { [weak self] in
                    self?.createAndOpenPureChat()
                },
                onOpenProviders: { [weak self] in
                    self?.openSettings(subpage: .providers)
                }
            )
        )

        workspacesRootVC = UIHostingController(
            rootView: WorkspacesRootScreen(
                coordinator: coordinator,
                onSelectSession: { [weak self] sessionID in
                    self?.openWorkspaceSession(sessionID)
                },
                onCreateIsolatedSession: { [weak self] in
                    await self?.createAndOpenIsolatedSession()
                },
                onCreateSession: { [weak self] runtimeID, workingDirectory, workspaceBinding, driverID in
                    await self?.createAndOpenWorkspaceSession(
                        runtimeID: runtimeID,
                        workingDirectory: workingDirectory,
                        workspaceBinding: workspaceBinding,
                        agentDriverID: driverID
                    )
                },
                onPromoteIsolatedSession: { [weak self] sessionID, name in
                    guard let self else { return false }
                    return await self.promoteIsolatedSession(sessionID, toWorkspaceNamed: name)
                },
                onBrowseIsolatedSessionFiles: { [weak self] session in
                    self?.presentIsolatedSessionFileBrowserSheet(for: session)
                },
                onAddSSHWorkspace: { [weak self] in
                    self?.presentAddSSHWorkspaceSheet()
                },
                onEditSSHWorkspace: { [weak self] workspace in
                    self?.presentEditSSHWorkspaceSheet(workspace)
                },
                onBrowseWorkspaceFiles: { [weak self] runtimeID, guestPath in
                    self?.presentFileBrowserSheet(runtimeID: runtimeID, initialDirectory: guestPath)
                },
                onOpenPortForwarding: { [weak self] hostID, hostName in
                    self?.presentPortForwardSheet(hostID: hostID, hostDisplayName: hostName)
                }
            )
        )

        settingsRootVC = UIHostingController(
            rootView: SettingsRootScreen(coordinator: coordinator)
        )

        searchRootVC = UIHostingController(
            rootView: SearchRootScreen(
                coordinator: coordinator,
                onOpenPureChat: { [weak self] chatID in
                    self?.openPureChat(chatID)
                },
                onOpenSession: { [weak self] sessionID in
                    self?.openWorkspaceSessionFromSearch(sessionID)
                }
            )
        )

        pureChatsNav = UINavigationController(rootViewController: pureChatsRootVC)
        pureChatsNav.navigationBar.prefersLargeTitles = true
        pureChatsNav.delegate = self
        pureChatsRootVC.navigationItem.largeTitleDisplayMode = .always

        workspacesNav = UINavigationController(rootViewController: workspacesRootVC)
        workspacesNav.navigationBar.prefersLargeTitles = false
        workspacesNav.delegate = self
        workspacesRootVC.navigationItem.largeTitleDisplayMode = .never

        searchNav = UINavigationController(rootViewController: searchRootVC)
        searchNav.navigationBar.prefersLargeTitles = true
        searchRootVC.navigationItem.title = String(localized: "Search")
        searchRootVC.navigationItem.largeTitleDisplayMode = .always
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = String(localized: "Search chats or workspaces")
        searchController.searchResultsUpdater = self
        searchRootVC.navigationItem.searchController = searchController
        searchRootVC.navigationItem.hidesSearchBarWhenScrolling = false
        searchRootVC.definesPresentationContext = true
    }

    private func configureTabs() {
        pureChatsTab = UITab(
            title: "Chat",
            image: UIImage(systemName: "bubble.left.and.bubble.right"),
            identifier: RootAppTab.pureChats.rawValue
        ) { [weak self] _ in
            self?.pureChatsNav ?? UIViewController()
        }

        workspacesTab = UITab(
            title: "Agent",
            image: UIImage(systemName: "folder"),
            identifier: RootAppTab.workspaces.rawValue
        ) { [weak self] _ in
            self?.workspacesNav ?? UIViewController()
        }

        settingsTab = UITab(
            title: String(localized: "Settings"),
            image: UIImage(systemName: "gearshape"),
            identifier: RootAppTab.settings.rawValue
        ) { [weak self] _ in
            self?.settingsRootVC ?? UIViewController()
        }

        searchTab = UISearchTab { [weak self] _ in
            self?.searchNav ?? UIViewController()
        }
        searchTab.automaticallyActivatesSearch = true

        delegate = self
        tabs = [pureChatsTab, workspacesTab, settingsTab, searchTab]
        selectedTab = pureChatsTab
    }

    private func wireCoordinatorCallbacks() {
        coordinator.onValidPureChatIDsChanged = { [weak self] validIDs in
            guard let self,
                  let detailVC = self.pureChatsNav.topViewController as? PureChatDetailViewController,
                  !validIDs.contains(detailVC.chatID) else {
                return
            }
            self.pureChatsNav.popToRootViewController(animated: self.selectedTab === self.pureChatsTab)
        }

        coordinator.onValidSessionIDsChanged = { [weak self] validIDs in
            guard let self,
                  let detailVC = self.workspacesNav.topViewController as? WorkspaceDetailViewController,
                  !validIDs.contains(detailVC.sessionID) else {
                return
            }
            self.workspacesNav.popToRootViewController(animated: self.selectedTab === self.workspacesTab)
        }
    }

    // MARK: - Imperative Navigation (Single Source of Truth)

    func selectAppTab(_ tab: RootAppTab) {
        let target = uiTab(for: tab)
        if selectedTab !== target {
            if selectedTab === searchTab && searchController.isActive {
                searchController.isActive = false
            }
            selectedTab = target
            restoreTabBarAlphaIfVisible()
            handleTabActivated(tab)
        }
    }

    func openPureChat(_ chatID: PureChatID, animated: Bool = true) {
        selectAppTab(.pureChats)

        let vm = coordinator.pureChatViewModel
        if vm.selectedChatID != chatID || vm.activeDetail?.summary.id != chatID {
            Task { await vm.selectChat(chatID) }
        }

        if let existing = pureChatsNav.topViewController as? PureChatDetailViewController,
           existing.chatID == chatID {
            return
        }

        let detailVC = PureChatDetailViewController(
            chatID: chatID,
            coordinator: coordinator,
            actions: PureChatDetailViewController.Actions(
                onOpenModelPicker: { [weak self] in self?.presentModelPickerSheet() },
                onOpenProviders: { [weak self] in self?.openSettings(subpage: .providers) },
                onOpenSettings: { [weak self] in self?.openSettings(subpage: nil) },
                onOpenForkedChat: { [weak self] newChatID in self?.openPureChat(newChatID) }
            )
        )

        if pureChatsNav.viewControllers.count > 1 {
            pureChatsNav.setViewControllers([pureChatsRootVC, detailVC], animated: animated)
        } else {
            pureChatsNav.pushViewController(detailVC, animated: animated)
        }
    }

    func createAndOpenPureChat() {
        let draftID = coordinator.pureChatViewModel.beginDraftChat()
        openPureChat(draftID)
    }

    func openWorkspaceSession(_ sessionID: SessionID, animated: Bool = true) {
        selectAppTab(.workspaces)

        let store = coordinator.workspaceStore
        if store.selectedSessionID != sessionID || store.activeSessionDetail?.projection.sessionID != sessionID {
            store.selectedSessionID = sessionID
            Task { await store.selectSession(sessionID) }
        }

        if let existing = workspacesNav.topViewController as? WorkspaceDetailViewController,
           existing.sessionID == sessionID {
            return
        }

        let detailVC = WorkspaceDetailViewController(
            sessionID: sessionID,
            coordinator: coordinator,
            actions: WorkspaceDetailViewController.Actions(
                onOpenModelPicker: { [weak self] in self?.presentModelPickerSheet() },
                onOpenFiles: { [weak self] in self?.presentActiveSessionFileBrowserSheet() },
                onOpenPortForwarding: { [weak self] hostID, hostName in
                    self?.presentPortForwardSheet(hostID: hostID, hostDisplayName: hostName)
                },
                onPromoteToWorkspace: { [weak self] sessionID, name in
                    guard let self else { return false }
                    return await self.promoteIsolatedSession(sessionID, toWorkspaceNamed: name)
                },
                onOpenProviders: { [weak self] in self?.openSettings(subpage: .providers) },
                onOpenSettings: { [weak self] in self?.openSettings(subpage: nil) },
                onOpenForkedSession: { [weak self] newSessionID in self?.openWorkspaceSession(newSessionID) }
            )
        )

        if workspacesNav.viewControllers.count > 1 {
            workspacesNav.setViewControllers([workspacesRootVC, detailVC], animated: animated)
        } else {
            workspacesNav.pushViewController(detailVC, animated: animated)
        }
    }

    private func openWorkspaceSessionFromSearch(_ sessionID: SessionID) {
        openWorkspaceSession(sessionID)
    }

    func createAndOpenIsolatedSession() async {
        let draftID = await coordinator.workspaceStore.beginDraftIsolatedSession()
        openWorkspaceSession(draftID)
    }

    func createAndOpenWorkspaceSession(
        runtimeID: RuntimeID? = nil,
        workingDirectory: String,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        agentDriverID: AgentDriverID = .builtIn
    ) async {
        let draftID = await coordinator.workspaceStore.beginDraftSession(
            runtimeID: runtimeID,
            workingDirectory: workingDirectory,
            workspaceBinding: workspaceBinding,
            agentDriverID: agentDriverID
        )
        openWorkspaceSession(draftID)
    }

    @discardableResult
    func promoteIsolatedSession(_ sessionID: SessionID, toWorkspaceNamed name: String) async -> Bool {
        guard (await coordinator.workspaceStore.promoteIsolatedSession(sessionID, toWorkspaceNamed: name)) != nil else {
            return false
        }
        coordinator.workspaceStore.homeMode = .workspaces
        return true
    }

    func openSettings(subpage: SettingsSubpage?) {
        coordinator.settingsNavPath = subpage.map { [$0] } ?? []
        selectAppTab(.settings)
    }

    private func handleTabActivated(_ tab: RootAppTab) {
        switch tab {
        case .settings:
            Task { [weak self] in
                await self?.coordinator.settingsViewModel.reloadAll()
            }
        case .workspaces:
            coordinator.workspaceStore.ensureWorkspaceRuntimeBootIfNeeded()
        case .pureChats, .search:
            break
        }
    }

    // MARK: - Modal Sheet Presentation

    private func topmostPresenter() -> UIViewController {
        var presenter: UIViewController = self
        while let next = presenter.presentedViewController, !next.isBeingDismissed {
            presenter = next
        }
        return presenter
    }

    private func presentSheet<Content: View>(
        _ content: Content,
        detents: [UISheetPresentationController.Detent]? = nil,
        onDidDismiss: (() -> Void)? = nil
    ) -> UIViewController {
        let vc = DismissObservingHostingController(rootView: content, onDidDismiss: onDidDismiss)
        if let detents, let sheet = vc.sheetPresentationController {
            sheet.detents = detents
        }
        topmostPresenter().present(vc, animated: true)
        return vc
    }

    private func presentModelPickerSheet() {
        let sheet = ModelPickerSheetContainer(
            coordinator: coordinator,
            onOpenManageProviders: { [weak self] in
                self?.pendingSettingsSubpageAfterModelPicker = .providers
            }
        )
        _ = presentSheet(sheet, detents: [.medium(), .large()]) { [weak self] in
            guard let self, let subpage = self.pendingSettingsSubpageAfterModelPicker else { return }
            self.pendingSettingsSubpageAfterModelPicker = nil
            self.openSettings(subpage: subpage)
        }
    }

    private func presentActiveSessionFileBrowserSheet() {
        guard let viewModel = coordinator.makeActiveSessionFileBrowserViewModel() else { return }
        presentFileBrowserSheet(viewModel: viewModel)
    }

    private func presentFileBrowserSheet(runtimeID: RuntimeID? = nil, initialDirectory: String) {
        let viewModel = coordinator.makeFileBrowserViewModel(
            runtimeID: runtimeID ?? coordinator.container.activeLocalRuntimeID ?? .defaultLocal,
            initialDirectory: initialDirectory
        )
        presentFileBrowserSheet(viewModel: viewModel)
    }

    private func presentIsolatedSessionFileBrowserSheet(for session: SessionProjection) {
        if let ownerID = session.isolatedOwnerSessionID {
            _ = try? coordinator.container.storageLayout.ensureIsolatedChatDirectoryExists(for: ownerID)
        }
        let viewModel = coordinator.makeFileBrowserViewModel(
            runtimeID: session.activeRuntimeID ?? coordinator.container.activeLocalRuntimeID ?? .defaultLocal,
            initialDirectory: session.workingDirectory,
            sessionID: session.sessionID,
            workspaceBinding: session.workspaceBinding,
            isolatedRootDisplayName: WorkspacePathFormatter.isolatedFolderLocalizedTitle
        )
        presentFileBrowserSheet(viewModel: viewModel)
    }

    private func presentAddSSHWorkspaceSheet() {
        let sheet = SSHWorkspaceEditorSheet(
            container: coordinator.container,
            existingEntry: nil,
            onSaved: { [weak self] workspace, startChat in
                guard let self else { return }
                self.coordinator.workspaceStore.refreshWorkspaces()
                if startChat {
                    Task { @MainActor in
                        await self.createAndOpenWorkspaceSession(
                            runtimeID: workspace.runtimeID,
                            workingDirectory: workspace.rootPath,
                            workspaceBinding: .shared(workspaceID: workspace.id),
                            agentDriverID: workspace.defaultDriverID
                        )
                    }
                }
            }
        )
        _ = presentSheet(sheet)
    }

    private func presentEditSSHWorkspaceSheet(_ workspace: Workspace) {
        guard let entryID = workspace.sshWorkspaceEntryID,
              let entry = coordinator.container.sshConfigStore.currentSnapshot.workspaces.first(where: { $0.id == entryID }) else {
            return
        }
        let sheet = SSHWorkspaceEditorSheet(
            container: coordinator.container,
            existingEntry: entry,
            onSaved: { [weak self] _, _ in
                self?.coordinator.workspaceStore.refreshWorkspaces()
            }
        )
        _ = presentSheet(sheet)
    }

    private func presentPortForwardSheet(hostID: SSHHostID, hostDisplayName: String) {
        let sheet = PortForwardSheet(
            container: coordinator.container,
            hostID: hostID,
            hostDisplayName: hostDisplayName
        )
        _ = presentSheet(sheet, detents: [.medium(), .large()])
    }

    private func presentFileBrowserSheet(viewModel: FileBrowserViewModel) {
        _ = presentSheet(FileBrowserSheet(viewModel: viewModel)) { [weak self] in
            self?.coordinator.workspaceStore.refreshWorkspaces()
        }
    }

    // MARK: - Tab Helpers & iOS 26 Tab Bar Fade Workaround

    private func uiTab(for appTab: RootAppTab) -> UITab {
        switch appTab {
        case .pureChats: return pureChatsTab
        case .workspaces: return workspacesTab
        case .settings: return settingsTab
        case .search: return searchTab
        }
    }

    private func appTab(for uiTab: UITab) -> RootAppTab? {
        if uiTab === searchTab {
            return .search
        }
        return RootAppTab(rawValue: uiTab.identifier)
    }

    private func primeIOS26TabBarFadeIfNeeded(
        navigationController: UINavigationController,
        willShow viewController: UIViewController,
        animated: Bool
    ) {
        // iOS 26 floating Liquid Glass UITabBar resets `tabBar.alpha = 1` upon completing
        // a `hidesBottomBarWhenPushed` push (leaving `isHidden = true, alpha = 1`). Priming
        // `alpha = 0` right before UIKit begins its show-bar animation restores the native
        // interactive fade-in on the first swipe-back or animated pop.
        if animated,
           navigationController === selectedTab?.viewController,
           !viewController.hidesBottomBarWhenPushed,
           !isTabBarHidden,
           tabBar.isHidden,
           tabBar.alpha > 0
        {
            UIView.performWithoutAnimation {
                tabBar.alpha = 0
            }
        }
    }

    private func restoreTabBarAlphaIfVisible() {
        if !tabBar.isHidden, !isTabBarHidden, tabBar.alpha < 1 {
            tabBar.alpha = 1
        }
    }

    // MARK: - UITabBarControllerDelegate

    func tabBarController(
        _ tabBarController: UITabBarController,
        didSelectTab selectedTab: UITab,
        previousTab: UITab?
    ) {
        restoreTabBarAlphaIfVisible()
        if let mapped = appTab(for: selectedTab) {
            handleTabActivated(mapped)
        }
    }

    // MARK: - UINavigationControllerDelegate

    func navigationController(
        _ navigationController: UINavigationController,
        willShow viewController: UIViewController,
        animated: Bool
    ) {
        primeIOS26TabBarFadeIfNeeded(
            navigationController: navigationController,
            willShow: viewController,
            animated: animated
        )
    }

    func navigationController(
        _ navigationController: UINavigationController,
        didShow viewController: UIViewController,
        animated: Bool
    ) {
        if navigationController === selectedTab?.viewController,
           !viewController.hidesBottomBarWhenPushed
        {
            restoreTabBarAlphaIfVisible()
        }

        if navigationController === pureChatsNav && viewController === pureChatsRootVC {
            coordinator.pureChatViewModel.discardDraftChat()
        } else if navigationController === workspacesNav && viewController === workspacesRootVC {
            coordinator.workspaceStore.discardDraftSession()
        }
    }

    // MARK: - UISearchResultsUpdating

    func updateSearchResults(for searchController: UISearchController) {
        let query = searchController.searchBar.text ?? ""
        if coordinator.searchText != query {
            coordinator.searchText = query
        }
    }
}

// MARK: - Concrete Root Tab Screens (Zero AnyView, Direct @Observable Reads)

private struct PureChatsRootScreen: View {
    let coordinator: AppSessionCoordinator
    let onSelectChat: (PureChatID) -> Void
    let onCreateChat: () -> Void
    let onOpenProviders: () -> Void

    var body: some View {
        let vm = coordinator.pureChatViewModel
        PureChatListView(
            chats: vm.chats,
            isLLMConfigured: coordinator.workspaceStore.globalStatus.isLLMConfigured,
            errorBanner: vm.activeErrorBanner,
            onDismissError: { vm.activeErrorBanner = nil },
            onSelectChat: onSelectChat,
            onCreateChat: onCreateChat,
            onRenameChat: { chatID, title in
                await vm.renameChat(chatID, title: title)
            },
            onDeleteChat: { chatID in
                await vm.deleteChat(chatID)
            },
            onOpenProviders: onOpenProviders
        )
    }
}

private struct WorkspacesRootScreen: View {
    @Bindable var coordinator: AppSessionCoordinator
    let onSelectSession: (SessionID) -> Void
    let onCreateIsolatedSession: () async -> Void
    let onCreateSession: (RuntimeID, String, SessionWorkspaceBinding, AgentDriverID) async -> Void
    let onPromoteIsolatedSession: (SessionID, String) async -> Bool
    let onBrowseIsolatedSessionFiles: (SessionProjection) -> Void
    let onAddSSHWorkspace: () -> Void
    let onEditSSHWorkspace: (Workspace) -> Void
    let onBrowseWorkspaceFiles: (RuntimeID, String) -> Void
    let onOpenPortForwarding: (SSHHostID, String) -> Void

    var body: some View {
        let store = coordinator.workspaceStore
        SessionSidebarView(
            homeMode: Binding(
                get: { store.homeMode },
                set: { store.homeMode = $0 }
            ),
            sessions: store.sessions,
            workspaces: store.workspaces,
            localFoldersByPath: store.localFoldersByGuestPath,
            sshHosts: store.sshHosts,
            sshHostStates: store.sshHostStates,
            globalStatus: store.globalStatus,
            errorBanner: store.activeErrorBanner,
            onDismissError: { store.activeErrorBanner = nil },
            onSelectSession: onSelectSession,
            onCreateIsolatedSession: onCreateIsolatedSession,
            onCreateSession: onCreateSession,
            onPromoteIsolatedSession: onPromoteIsolatedSession,
            onBrowseIsolatedSessionFiles: onBrowseIsolatedSessionFiles,
            onCreateWorkspace: { name in
                store.createWorkspace(named: name)
            },
            onAddSSHWorkspace: onAddSSHWorkspace,
            onEditSSHWorkspace: onEditSSHWorkspace,
            onRenameWorkspace: { oldName, newName in
                _ = await store.renameWorkspace(named: oldName, to: newName)
            },
            onDeleteWorkspace: { name in
                _ = await store.deleteWorkspace(named: name)
            },
            onDeleteSSHWorkspace: { entryID in
                _ = await store.deleteSSHWorkspace(entryID: entryID)
            },
            onBrowseWorkspaceFiles: onBrowseWorkspaceFiles,
            onOpenPortForwarding: onOpenPortForwarding,
            onRenameSession: { sessionID, title in
                await store.renameSession(sessionID, title: title)
            },
            onDeleteSession: { sessionID in
                await store.deleteSession(sessionID)
            }
        )
    }
}

private struct SettingsRootScreen: View {
    @Bindable var coordinator: AppSessionCoordinator

    var body: some View {
        SettingsAndDiagnosticsView(
            viewModel: coordinator.settingsViewModel,
            globalStatus: coordinator.workspaceStore.globalStatus,
            navPath: $coordinator.settingsNavPath
        )
    }
}

private struct SearchRootScreen: View {
    @Bindable var coordinator: AppSessionCoordinator
    let onOpenPureChat: (PureChatID) -> Void
    let onOpenSession: (SessionID) -> Void

    var body: some View {
        let pureVM = coordinator.pureChatViewModel
        let store = coordinator.workspaceStore
        SessionSearchView(
            pureChats: pureVM.chats,
            sessions: store.sessions,
            workspaces: store.workspaces,
            sshHosts: store.sshHosts,
            searchText: $coordinator.searchText,
            errorBanner: store.activeErrorBanner ?? pureVM.activeErrorBanner,
            onDismissError: {
                store.activeErrorBanner = nil
                pureVM.activeErrorBanner = nil
            },
            onOpenPureChat: onOpenPureChat,
            onRenamePureChat: { chatID, title in
                await pureVM.renameChat(chatID, title: title)
            },
            onDeletePureChat: { chatID in
                await pureVM.deleteChat(chatID)
            },
            onOpenSession: onOpenSession,
            onRenameSession: { sessionID, title in
                await store.renameSession(sessionID, title: title)
            },
            onDeleteSession: { sessionID in
                await store.deleteSession(sessionID)
            }
        )
    }
}

// MARK: - Modal Sheet Wrappers

private final class DismissObservingHostingController<Content: View>: UIHostingController<Content> {
    private var onDidDismiss: (() -> Void)?

    init(rootView: Content, onDidDismiss: (() -> Void)?) {
        self.onDidDismiss = onDidDismiss
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed {
            let callback = onDidDismiss
            onDidDismiss = nil
            callback?()
        }
    }
}

private struct ModelPickerSheetContainer: View {
    let coordinator: AppSessionCoordinator
    let onOpenManageProviders: () -> Void

    var body: some View {
        let store = coordinator.workspaceStore
        ModelPickerSheet(
            profiles: store.availableLLMProfiles,
            activeSelection: store.activeSelection,
            hasKeyByProfileID: store.llmProfileHasKeyByID,
            onSelectModel: { profileID, modelID in
                await store.selectActiveLLMModel(profileID: profileID, modelID: modelID)
                coordinator.pureChatViewModel.syncEngineObserverAfterLLMRefresh()
            },
            onOpenManageProviders: onOpenManageProviders
        )
    }
}
