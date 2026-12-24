import MiniAgentCore
import MiniRuntimeSPI
import Observation
import SwiftUI
import UIKit

/// Dedicated UIKit hosting controller for an Agent Workspace session.
///
/// Owns its own `hidesBottomBarWhenPushed = true` and synchronous pre-push `navigationItem`
/// (`ChatNavigationTitleView` + native `UIMenu` / approval bar items).
@MainActor
final class WorkspaceDetailViewController: UIViewController {
    struct Actions {
        var onOpenModelPicker: () -> Void
        var onOpenFiles: () -> Void
        var onOpenPortForwarding: (SSHHostID, String) -> Void
        var onPromoteToWorkspace: (SessionID, String) async -> Bool
        var onOpenProviders: () -> Void
        var onOpenSettings: () -> Void
        var onOpenForkedSession: (SessionID) -> Void
    }

    private struct NavBarState: Equatable {
        let title: String
        let subtitle: String
        let runtimeID: RuntimeID
        let workingDirectory: String
        let workspaceBinding: SessionWorkspaceBinding
        let isExecuting: Bool
        let sshHostDisplayName: String?
        let canResetRemoteACPSession: Bool
        let canPromoteToWorkspace: Bool
    }

    let sessionID: SessionID
    private let coordinator: AppSessionCoordinator
    private let actions: Actions
    private let hostingController: UIHostingController<WorkspaceDetailScreen>

    private let titleView = ChatNavigationTitleView()
    private var moreItem: UIBarButtonItem!
    private var lastNavBarState: NavBarState?
    private var isObserving = true
    private let browserPresentationState = LiveBrowserPresentationState()

    init(
        sessionID: SessionID,
        coordinator: AppSessionCoordinator,
        actions: Actions
    ) {
        self.sessionID = sessionID
        self.coordinator = coordinator
        self.actions = actions

        let onOpenBrowserBox = LiveBrowserTriggerBox()
        let screen = WorkspaceDetailScreen(
            sessionID: sessionID,
            coordinator: coordinator,
            browserPresentationState: browserPresentationState,
            onOpenModelPicker: actions.onOpenModelPicker,
            onOpenProviders: actions.onOpenProviders,
            onOpenLiveBrowser: {
                onOpenBrowserBox.handler?()
            },
            onOpenForkedSession: actions.onOpenForkedSession
        )
        self.hostingController = UIHostingController(rootView: screen)
        super.init(nibName: nil, bundle: nil)
        onOpenBrowserBox.handler = { [weak self] in
            self?.presentLiveBrowser()
        }

        hidesBottomBarWhenPushed = true
        navigationItem.largeTitleDisplayMode = .never
        configureNavigationItemSynchronously()
        startObservingNavigationBarState()
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        // Let UIKit's hardware-synced `keyboardLayoutGuide` own keyboard avoidance instead of
        // SwiftUI's `.keyboard` safeArea region, eliminating bottom composer bounce on dismissal.
        hostingController.safeAreaRegions = [.container]
        view.keyboardLayoutGuide.usesBottomSafeArea = false

        addChild(hostingController)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hostingController.view)
        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        hostingController.didMove(toParent: self)
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil {
            isObserving = false
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || isBeingDismissed {
            isObserving = false
            coordinator.workspaceStore.composerDraftStore.removeIfEmpty(for: sessionID)
        }
    }

    private func configureNavigationItemSynchronously() {
        navigationItem.titleView = titleView

        let initialState = computeNavBarState()

        moreItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: makeOptionsMenu(state: initialState)
        )
        moreItem.accessibilityLabel = String(localized: "Workspace options")
        navigationItem.rightBarButtonItems = [moreItem]

        applyNavBarState(initialState)
    }

    private func startObservingNavigationBarState() {
        guard isObserving else { return }
        withObservationTracking {
            _ = computeNavBarState()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.updateNavigationBarIfNeeded()
                self.startObservingNavigationBarState()
            }
        }
    }

    private func computeNavBarState() -> NavBarState {
        let store = coordinator.workspaceStore

        if let detail = store.activeSessionDetail, detail.projection.sessionID == sessionID {
            let runtimeID = detail.projection.activeRuntimeID ?? .defaultLocal
            let hostName = runtimeID.sshHostID.flatMap { id in
                store.sshHosts.first(where: { $0.id == id })?.displayName
            }
            let isDraft = store.isDraftSession(sessionID)
            let subtitle = formatSubtitle(
                runtimeID: runtimeID,
                sshHostDisplayName: hostName,
                workingDirectory: detail.workingDirectory,
                workspaceBinding: detail.projection.workspaceBinding,
                driverID: detail.projection.agentDriverID
            )
            return NavBarState(
                title: detail.projection.displayTitle,
                subtitle: subtitle,
                runtimeID: runtimeID,
                workingDirectory: detail.workingDirectory,
                workspaceBinding: detail.projection.workspaceBinding,
                isExecuting: detail.phase.isExecuting,
                sshHostDisplayName: hostName,
                canResetRemoteACPSession: detail.canResetRemoteACPSession,
                canPromoteToWorkspace: !isDraft
                    && !detail.phase.isExecuting
                    && !runtimeID.isRemoteSSH
                    && !detail.projection.isSubagent
                    && detail.projection.ownsIsolatedDirectory
            )
        }

        if let summary = store.sessions.first(where: { $0.sessionID == sessionID }) {
            let runtimeID = summary.activeRuntimeID ?? .defaultLocal
            let hostName = runtimeID.sshHostID.flatMap { id in
                store.sshHosts.first(where: { $0.id == id })?.displayName
            }
            let subtitle = formatSubtitle(
                runtimeID: runtimeID,
                sshHostDisplayName: hostName,
                workingDirectory: summary.workingDirectory,
                workspaceBinding: summary.workspaceBinding,
                driverID: summary.agentDriverID
            )
            return NavBarState(
                title: summary.displayTitle,
                subtitle: subtitle,
                runtimeID: runtimeID,
                workingDirectory: summary.workingDirectory,
                workspaceBinding: summary.workspaceBinding,
                isExecuting: false,
                sshHostDisplayName: hostName,
                canResetRemoteACPSession: !summary.agentDriverID.isBuiltIn && summary.externalSessionID != nil,
                canPromoteToWorkspace: !runtimeID.isRemoteSSH
                    && !summary.isSubagent
                    && summary.ownsIsolatedDirectory
            )
        }

        if let draft = store.draftSession, draft.sessionID == sessionID {
            let hostName = draft.runtimeID.sshHostID.flatMap { id in
                store.sshHosts.first(where: { $0.id == id })?.displayName
            }
            let subtitle = formatSubtitle(
                runtimeID: draft.runtimeID,
                sshHostDisplayName: hostName,
                workingDirectory: draft.workingDirectory,
                workspaceBinding: draft.workspaceBinding,
                driverID: draft.agentDriverID
            )
            let draftTitle = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedDraftTitle = draftTitle.isEmpty
                ? (draft.workspaceBinding.isIsolated ? String(localized: "New Session") : String(localized: "New Chat"))
                : draftTitle
            return NavBarState(
                title: resolvedDraftTitle,
                subtitle: subtitle,
                runtimeID: draft.runtimeID,
                workingDirectory: draft.workingDirectory,
                workspaceBinding: draft.workspaceBinding,
                isExecuting: false,
                sshHostDisplayName: hostName,
                canResetRemoteACPSession: false,
                canPromoteToWorkspace: false
            )
        }

        return NavBarState(
            title: String(localized: "New Chat"),
            subtitle: WorkspaceStorageLayout.localizedDisplayName(
                forWorkingDirectory: WorkspaceStorageLayout.workspacesGuestRoot
            ),
            runtimeID: coordinator.container.activeLocalRuntimeID ?? .defaultLocal,
            workingDirectory: WorkspaceStorageLayout.workspacesGuestRoot,
            workspaceBinding: .shared(workspaceID: nil),
            isExecuting: false,
            sshHostDisplayName: nil,
            canResetRemoteACPSession: false,
            canPromoteToWorkspace: false
        )
    }

    private func formatSubtitle(
        runtimeID: RuntimeID,
        sshHostDisplayName: String?,
        workingDirectory: String,
        workspaceBinding: SessionWorkspaceBinding,
        driverID: AgentDriverID
    ) -> String {
        let agentName: String? = (driverID != .builtIn)
            ? coordinator.workspaceStore.agentDriverDisplayName(for: driverID)
            : nil

        // Isolated Sessions hide the redundant "Session Folder" subtitle at the session root;
        // only show a meaningful subpath or non-built-in agent label if present.
        if !runtimeID.isRemoteSSH, case .isolated(let ownerSessionID) = workspaceBinding {
            let root = WorkspaceStorageLayout.isolatedChatGuestPath(for: ownerSessionID)
            let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(workingDirectory)
            let prefix = root + "/"
            let subpath: String?
            if normalized == root {
                subpath = nil
            } else if normalized.hasPrefix(prefix) {
                let tail = String(normalized.dropFirst(prefix.count))
                subpath = tail.isEmpty ? nil : tail
            } else {
                subpath = WorkspacePathFormatter.localizedDisplayName(forWorkingDirectory: normalized)
            }
            return [subpath, agentName].compactMap { $0 }.joined(separator: " · ")
        }

        let hostTitle: String? = runtimeID.isRemoteSSH
            ? (sshHostDisplayName ?? String(localized: "Removed SSH Host"))
            : nil
        let location = WorkspacePathFormatter.displayLabel(
            for: workingDirectory,
            binding: workspaceBinding,
            runtimeID: runtimeID,
            sshHostLabel: hostTitle
        )
        if let agentName {
            return "\(location) · \(agentName)"
        }
        return location
    }

    private func updateNavigationBarIfNeeded() {
        let state = computeNavBarState()
        guard state != lastNavBarState else { return }
        applyNavBarState(state)
    }

    private func applyNavBarState(_ state: NavBarState) {
        lastNavBarState = state

        let indicator: ChatNavigationTitleView.SubtitleIndicator = state.isExecuting ? .executingDot : .none
        titleView.update(title: state.title, subtitle: state.subtitle, indicator: indicator)

        moreItem.menu = makeOptionsMenu(state: state)
    }

    private func makeOptionsMenu(state: NavBarState) -> UIMenu {
        var primaryChildren: [UIMenuElement] = [
            UIAction(
                title: String(localized: "Files"),
                image: UIImage(systemName: "folder")
            ) { [weak self] _ in
                self?.actions.onOpenFiles()
            },
            UIAction(
                title: String(localized: "Live Browser"),
                image: UIImage(systemName: "safari")
            ) { [weak self] _ in
                self?.presentLiveBrowser()
            },
        ]

        if state.canPromoteToWorkspace {
            primaryChildren.append(
                UIAction(
                    title: String(localized: "Save as Workspace…"),
                    image: UIImage(systemName: "folder.badge.plus")
                ) { [weak self] _ in
                    self?.presentPromoteToWorkspaceAlert(currentTitle: state.title)
                }
            )
        }

        if let hostID = state.runtimeID.sshHostID, let hostLabel = state.sshHostDisplayName {
            primaryChildren.append(
                UIAction(
                    title: String(localized: "Port Forwarding…"),
                    image: UIImage(systemName: "arrow.left.arrow.right")
                ) { [weak self] _ in
                    self?.actions.onOpenPortForwarding(hostID, hostLabel)
                }
            )
        }

        if state.canResetRemoteACPSession {
            primaryChildren.append(
                UIAction(
                    title: String(localized: "Reset Remote Session"),
                    image: UIImage(systemName: "arrow.counterclockwise")
                ) { [weak self] _ in
                    guard let store = self?.coordinator.workspaceStore else { return }
                    Task { await store.resetActiveRemoteACPSession() }
                }
            )
        }

        let sections: [UIMenuElement] = [
            UIMenu(options: .displayInline, children: primaryChildren),
            UIMenu(
                options: .displayInline,
                children: [
                    UIAction(
                        title: String(localized: "Providers & API Keys"),
                        image: UIImage(systemName: "key.fill")
                    ) { [weak self] _ in
                        self?.actions.onOpenProviders()
                    },
                    UIAction(
                        title: String(localized: "Settings"),
                        image: UIImage(systemName: "gearshape")
                    ) { [weak self] _ in
                        self?.actions.onOpenSettings()
                    },
                ]
            ),
        ]

        return UIMenu(children: sections)
    }

    private func presentPromoteToWorkspaceAlert(currentTitle: String) {
        let existingNames = Set(coordinator.workspaceStore.localFolders.map(\.name))
        let suggested = WorkspacePathFormatter.suggestedWorkspaceName(
            fromSessionTitle: currentTitle,
            existingNames: existingNames
        )
        let alert = UIAlertController(
            title: String(localized: "Save as Workspace"),
            message: String(localized: "Move this session's files into a shared workspace folder under /workspaces/."),
            preferredStyle: .alert
        )
        alert.addTextField { textField in
            textField.placeholder = String(localized: "Folder name")
            textField.text = suggested
            textField.autocapitalizationType = .none
            textField.autocorrectionType = .no
            textField.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Save"), style: .default) { [weak self, weak alert] _ in
            guard let self,
                  let name = alert?.textFields?.first?.text else { return }
            let sid = self.sessionID
            Task { @MainActor in
                _ = await self.actions.onPromoteToWorkspace(sid, name)
            }
        })
        present(alert, animated: true)
    }

    private func presentLiveBrowser() {
        guard !browserPresentationState.isPresented else {
            return
        }
        let presentFullscreen: () -> Void = { [weak self] in
            guard let self, !self.browserPresentationState.isPresented else { return }
            let pool = self.coordinator.container.browserTabPoolRegistry.pool(
                for: self.sessionID,
                settingsProvider: self.coordinator.container.webToolsSettingsStore
            )
            let sessionID = self.sessionID
            let container = self.coordinator.container
            let presentationState = self.browserPresentationState
            presentationState.isPresented = true

            let sheet = AgentBrowserSheetView(
                pool: pool,
                onTakeOver: {
                    Task {
                        if let orchestrator = container.existingOrchestrator(for: sessionID) {
                            await orchestrator.pauseAtStepBoundary(reason: "User took over browser")
                        }
                    }
                },
                onHandBack: {
                    Task {
                        if let orchestrator = container.existingOrchestrator(for: sessionID) {
                            await orchestrator.resume()
                        }
                    }
                },
                onDismiss: {
                    presentationState.isPresented = false
                }
            )
            let host = UIHostingController(rootView: sheet)
            host.modalPresentationStyle = .fullScreen
            self.present(host, animated: true)
        }

        if let existing = presentedViewController {
            if existing.isBeingDismissed {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    presentFullscreen()
                }
            } else {
                dismiss(animated: true) {
                    presentFullscreen()
                }
            }
        } else {
            presentFullscreen()
        }
    }
}

@MainActor
private final class LiveBrowserTriggerBox {
    var handler: (() -> Void)?
}

@MainActor
@Observable
final class LiveBrowserPresentationState {
    var isPresented: Bool = false
}

struct WorkspaceDetailScreen: View {
    let sessionID: SessionID
    let coordinator: AppSessionCoordinator
    let browserPresentationState: LiveBrowserPresentationState
    let onOpenModelPicker: () -> Void
    let onOpenProviders: () -> Void
    let onOpenLiveBrowser: () -> Void
    let onOpenForkedSession: (SessionID) -> Void

    var body: some View {
        let store = coordinator.workspaceStore

        Group {
            if let detail = store.activeSessionDetail, detail.projection.sessionID == sessionID {
                ChatWorkspaceView(
                    detail: detail,
                    globalStatus: store.globalStatus,
                    resolver: store.resourceResolver,
                    liveStreamChannel: store.liveStreamChannel,
                    composerDraftBox: store.composerDraftStore.box(for: sessionID),
                    subagentProgressChannel: store.subagentProgressChannel,
                    sessionStore: coordinator.container.sessionStore,
                    subagentCoordinator: coordinator.container.subagentCoordinator,
                    mediaCache: coordinator.container.mediaCache,
                    audioSpeechService: coordinator.container.platformCoordinator.audioSpeechService,
                    mcpViewModel: coordinator.mcpSettingsViewModel,
                    isCompactingContext: store.isCompactingContext,
                    isDraftSession: store.isDraftSession(sessionID),
                    availableExternalAgents: detail.projection.activeRuntimeID?.sshHostID.map { store.acpAgents(for: $0) } ?? [],
                    onSelectDraftAgentDriver: { driverID in
                        store.setDraftAgentDriver(driverID)
                    },
                    onSwitchAgentDriver: { driverID in
                        await store.switchActiveSessionDriver(driverID)
                    },
                    onSelectExternalConfigOption: { id, value in
                        await store.setExternalConfigOption(id: id, value: value)
                    },
                    onReconnectRemoteACPSession: {
                        await store.reconnectActiveExternalSession()
                    },
                    onResetRemoteACPSession: {
                        await store.resetActiveRemoteACPSession()
                    },
                    onStageRemoteResource: { guestPath in
                        await store.stageRemoteResourceForPreview(guestPath: guestPath)
                    },
                    errorBanner: store.activeErrorBanner,
                    onDismissError: {
                        store.activeErrorBanner = nil
                    },
                    onReportError: { message in
                        store.activeErrorBanner = message
                    },
                    onSendPrompt: { text, stagedAttachments in
                        await store.sendPrompt(text, stagedAttachments: stagedAttachments)
                    },
                    onCancelTurn: {
                        await store.cancelCurrentTurn()
                    },
                    onPromoteQueuedPromptToSteer: { id in
                        await store.promoteQueuedPromptToSteer(id: id)
                    },
                    onRecallQueuedPrompt: { id in
                        await store.recallQueuedPrompt(id: id)
                    },
                    onRemoveQueuedPrompt: { id in
                        await store.removeQueuedPrompt(id: id)
                    },
                    onResumeQueuedPrompts: {
                        await store.resumeQueuedPrompts()
                    },
                    onClearQueuedPrompts: {
                        await store.clearQueuedPrompts()
                    },
                    onResumeTurn: {
                        await store.resumePausedTurn()
                    },
                    onEditMessage: { eventID, newText, attachments in
                        await store.editMessage(targetEventID: eventID, newText: newText, attachments: attachments)
                    },
                    onRegenerateMessage: { eventID in
                        await store.regenerateMessage(fromEventID: eventID)
                    },
                    onRetryTurn: { statusEventID in
                        await store.retryTurn(fromStatusEventID: statusEventID)
                    },
                    onContinueTurn: { eventID in
                        await store.continueMessage(fromEventID: eventID)
                    },
                    onCompactAndRetry: { statusEventID in
                        await store.compactAndRetry(fromStatusEventID: statusEventID)
                    },
                    onForkMessage: { eventID in
                        if let forkedID = await store.forkMessage(throughEventID: eventID) {
                            onOpenForkedSession(forkedID)
                        }
                    },
                    onSwitchBranch: { eventID in
                        await store.switchBranch(to: eventID)
                    },
                    onSelectReasoningLevel: { level in
                        await store.setActiveReasoningLevel(level)
                    },
                    onUpdateContextSettings: { settings in
                        await store.updateContextSettings(settings)
                    },
                    onCompactContextNow: {
                        await store.compactActiveSessionContext()
                    },
                    onOpenModelPicker: onOpenModelPicker,
                    onOpenProviders: onOpenProviders,
                    onOpenLiveBrowser: onOpenLiveBrowser,
                    browserTabPoolRegistry: coordinator.container.browserTabPoolRegistry,
                    isLiveBrowserPresented: browserPresentationState.isPresented,
                    onBootRuntime: {
                        do {
                            try await store.bootRuntime()
                        } catch {
                            store.activeErrorBanner = error.localizedDescription
                        }
                    }
                )
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ChatTheme.background)
            }
        }
        .task(id: sessionID) {
            if store.selectedSessionID != sessionID {
                await store.selectSession(sessionID)
            }
        }
    }
}
