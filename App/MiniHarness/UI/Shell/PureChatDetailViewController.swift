import MiniAgentCore
import Observation
import SwiftUI
import UIKit

/// Dedicated UIKit hosting controller for an individual Pure Chat conversation.
///
/// Owns its own `hidesBottomBarWhenPushed = true`, synchronous pre-push `navigationItem`
/// (`ChatNavigationTitleView` + native `UIMenu` trailing bar item), and reactive observation
/// of `PureChatViewModel` so `RootTabBarController` has zero Pure Chat business coupling.
@MainActor
final class PureChatDetailViewController: UIViewController {
    struct Actions {
        var onOpenModelPicker: () -> Void
        var onOpenProviders: () -> Void
        var onOpenSettings: () -> Void
        var onOpenForkedChat: (PureChatID) -> Void
    }

    private struct NavBarState: Equatable {
        let title: String
        let subtitle: String
        let isExecuting: Bool
    }

    let chatID: PureChatID
    private let coordinator: AppSessionCoordinator
    private let actions: Actions
    private let hostingController: UIHostingController<PureChatDetailScreen>

    private let titleView = ChatNavigationTitleView()
    private var moreItem: UIBarButtonItem!
    private var lastNavBarState: NavBarState?
    private var isObserving = true

    init(
        chatID: PureChatID,
        coordinator: AppSessionCoordinator,
        actions: Actions
    ) {
        self.chatID = chatID
        self.coordinator = coordinator
        self.actions = actions

        let screen = PureChatDetailScreen(
            chatID: chatID,
            coordinator: coordinator,
            onOpenModelPicker: actions.onOpenModelPicker,
            onOpenProviders: actions.onOpenProviders,
            onOpenForkedChat: actions.onOpenForkedChat
        )
        self.hostingController = UIHostingController(rootView: screen)
        super.init(nibName: nil, bundle: nil)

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
            coordinator.pureChatViewModel.composerDraftStore.removeIfEmpty(for: chatID)
        }
    }

    private func configureNavigationItemSynchronously() {
        navigationItem.titleView = titleView
        moreItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: makeOptionsMenu()
        )
        moreItem.accessibilityLabel = String(localized: "Chat options")
        navigationItem.rightBarButtonItems = [moreItem]
        updateNavigationBarIfNeeded()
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
        let vm = coordinator.pureChatViewModel
        let subtitle = coordinator.workspaceStore.globalStatus.activeModelDisplayName ?? String(localized: "Pure Chat")

        if let detail = vm.activeDetail, detail.summary.id == chatID {
            return NavBarState(
                title: detail.summary.displayTitle,
                subtitle: subtitle,
                isExecuting: detail.phase.isExecuting
            )
        }

        let fallbackTitle = vm.chats.first(where: { $0.id == chatID })?.displayTitle
            ?? (vm.draftChat?.id == chatID && !(vm.draftChat?.title.isEmpty ?? true) ? vm.draftChat?.title : nil)
            ?? String(localized: "New Chat")

        return NavBarState(
            title: fallbackTitle,
            subtitle: subtitle,
            isExecuting: false
        )
    }

    private func updateNavigationBarIfNeeded() {
        let state = computeNavBarState()
        guard state != lastNavBarState else { return }
        lastNavBarState = state

        titleView.update(
            title: state.title,
            subtitle: state.subtitle,
            indicator: state.isExecuting ? .executingDot : .none
        )
    }

    private func makeOptionsMenu() -> UIMenu {
        let webBrowserAction = UIAction(
            title: String(localized: "Web Browser"),
            image: UIImage(systemName: "globe")
        ) { [weak self] _ in
            WebPresentationRouter.presentAddressLauncher(from: self)
        }

        let providersAction = UIAction(
            title: String(localized: "Providers & API Keys"),
            image: UIImage(systemName: "key.fill")
        ) { [weak self] _ in
            self?.actions.onOpenProviders()
        }

        let settingsAction = UIAction(
            title: String(localized: "Settings"),
            image: UIImage(systemName: "gearshape")
        ) { [weak self] _ in
            self?.actions.onOpenSettings()
        }

        return UIMenu(children: [
            UIMenu(options: .displayInline, children: [webBrowserAction]),
            UIMenu(options: .displayInline, children: [providersAction, settingsAction]),
        ])
    }
}

struct PureChatDetailScreen: View {
    let chatID: PureChatID
    let coordinator: AppSessionCoordinator
    let onOpenModelPicker: () -> Void
    let onOpenProviders: () -> Void
    let onOpenForkedChat: (PureChatID) -> Void

    var body: some View {
        let vm = coordinator.pureChatViewModel
        let store = coordinator.workspaceStore

        Group {
            if let detail = vm.activeDetail, detail.summary.id == chatID {
                PureChatDetailView(
                    detail: detail,
                    globalStatus: store.globalStatus,
                    resolver: store.resourceResolver,
                    liveStreamChannel: vm.liveStreamChannel,
                    composerDraftBox: vm.composerDraftStore.box(for: chatID),
                    audioSpeechService: coordinator.container.platformCoordinator.audioSpeechService,
                    mcpViewModel: coordinator.mcpSettingsViewModel,
                    mediaCache: coordinator.container.mediaCache,
                    errorBanner: vm.activeErrorBanner,
                    onDismissError: {
                        vm.activeErrorBanner = nil
                    },
                    onReportError: { message in
                        vm.activeErrorBanner = message
                    },
                    onSendPrompt: { text, stagedAttachments in
                        await vm.sendPrompt(text, stagedAttachments: stagedAttachments)
                    },
                    onCancelTurn: {
                        await vm.cancelCurrentTurn()
                    },
                    onPromoteQueuedPromptToSteer: { id in
                        await vm.promoteQueuedPromptToSteer(id: id)
                    },
                    onRecallQueuedPrompt: { id in
                        await vm.recallQueuedPrompt(id: id)
                    },
                    onRemoveQueuedPrompt: { id in
                        await vm.removeQueuedPrompt(id: id)
                    },
                    onResumeQueuedPrompts: {
                        await vm.resumeQueuedPrompts()
                    },
                    onClearQueuedPrompts: {
                        await vm.clearQueuedPrompts()
                    },
                    onEditMessage: { messageID, newText, attachments in
                        await vm.editMessage(targetMessageID: messageID, newText: newText, attachments: attachments)
                    },
                    onRegenerateMessage: { messageID in
                        await vm.regenerateMessage(fromMessageID: messageID)
                    },
                    onRetryTurn: { statusMessageID in
                        await vm.retryTurn(fromStatusMessageID: statusMessageID)
                    },
                    onContinueMessage: { messageID in
                        await vm.continueMessage(fromMessageID: messageID)
                    },
                    onForkMessage: { messageID in
                        if let forkedID = await vm.forkMessage(throughMessageID: messageID) {
                            onOpenForkedChat(forkedID)
                        }
                    },
                    onSwitchBranch: { messageID in
                        await vm.switchBranch(to: messageID)
                    },
                    onSelectReasoningLevel: { level in
                        await store.setActiveReasoningLevel(level)
                        vm.syncEngineObserverAfterLLMRefresh()
                    },
                    onUpdateContextSettings: { settings in
                        await store.updateContextSettings(settings)
                    },
                    onOpenModelPicker: onOpenModelPicker,
                    onOpenProviders: onOpenProviders
                )
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ChatTheme.background)
            }
        }
        .task(id: chatID) {
            if vm.selectedChatID != chatID || vm.activeDetail?.summary.id != chatID {
                await vm.selectChat(chatID)
            }
        }
    }
}
