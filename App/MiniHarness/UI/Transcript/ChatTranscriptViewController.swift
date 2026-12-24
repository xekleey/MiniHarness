import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit

// MARK: - SwiftUI Bridge (Thin Pass-Through for Persisted State & Callbacks Only)

/// Thin `UIViewControllerRepresentable` hosting the pure UIKit `ChatTranscriptViewController`.
///
/// Streaming deltas bypass SwiftUI completely via `liveStreamChannel` so token generation
/// triggers zero SwiftUI `body` or `updateUIViewController` work.
struct ChatTranscriptCollectionView: UIViewControllerRepresentable {
    let sessionID: SessionID
    let workingDirectory: String
    let persistedItems: [ConversationTimelineItem]
    let phase: OrchestratorPhase
    let resolver: ResourceURLResolver
    let liveStreamChannel: LiveStreamChannel
    var subagentProgressChannel: SubagentProgressChannel? = nil
    var audioSpeechService: BackgroundAudioSpeechService? = nil
    var isReadOnly: Bool = false
    var supportsBranching: Bool = true
    var supportsCompaction: Bool = true
    var supportsLocalLLMConfig: Bool = true
    var additionalTopContentInset: CGFloat = 0
    var additionalBottomContentInset: CGFloat = 0
    let scrollToBottomToken: Int
    let onOpenResource: (ResolvedHarnessResource) -> Void
    let onInspectTool: (ToolExecutionDisplayItem) -> Void
    let onExecuteRecoveryAction: (TurnRecoveryAction, UUID?) -> Void
    let onResumeTurn: () -> Void
    let onEditMessage: (UUID, String, [AttachmentDescriptor]) -> Void
    let onRegenerateMessage: (UUID) -> Void
    let onForkMessage: (UUID) -> Void
    let onSwitchBranch: (UUID) -> Void
    let onPreviewWeb: (LocalWebPreviewTarget) -> Void
    let onDismissKeyboard: () -> Void
    let onPinnedToBottomChanged: (Bool) -> Void

    func makeUIViewController(context: Context) -> ChatTranscriptViewController {
        let controller = ChatTranscriptViewController()
        apply(to: controller)
        return controller
    }

    func updateUIViewController(_ uiViewController: ChatTranscriptViewController, context: Context) {
        apply(to: uiViewController)
    }

    private func apply(to controller: ChatTranscriptViewController) {
        controller.callbacks = ChatTranscriptViewController.Callbacks(
            onOpenResource: onOpenResource,
            onInspectTool: onInspectTool,
            onExecuteRecoveryAction: onExecuteRecoveryAction,
            onResumeTurn: onResumeTurn,
            onEditMessage: onEditMessage,
            onRegenerateMessage: onRegenerateMessage,
            onForkMessage: onForkMessage,
            onSwitchBranch: onSwitchBranch,
            onPreviewWeb: onPreviewWeb,
            onDismissKeyboard: onDismissKeyboard,
            onPinnedToBottomChanged: onPinnedToBottomChanged
        )
        controller.bindStreamChannel(liveStreamChannel)
        controller.bindSubagentProgressChannel(subagentProgressChannel)
        controller.bindAudioSpeechService(audioSpeechService)
        controller.applyAdditionalTopContentInset(additionalTopContentInset)
        controller.applyAdditionalBottomContentInset(additionalBottomContentInset)
        controller.applyPersistedState(
            sessionID: sessionID,
            workingDirectory: workingDirectory,
            persistedItems: persistedItems,
            phase: phase,
            resolver: resolver,
            isReadOnly: isReadOnly,
            supportsBranching: supportsBranching,
            supportsCompaction: supportsCompaction,
            supportsLocalLLMConfig: supportsLocalLLMConfig,
            scrollToBottomToken: scrollToBottomToken
        )
    }
}

// MARK: - Pure UIKit Synchronous Block Transcript Controller

/// `UICollectionView` subclass that always cancels touches on embedded `UIControl`s (buttons, disclosure headers)
/// once the user drags, ensuring vertical scrolling works smoothly regardless of where the gesture starts.
private final class ChatTranscriptCollectionViewImpl: UICollectionView {
    override func touchesShouldCancel(in view: UIView) -> Bool {
        if view is UIControl {
            return true
        }
        return super.touchesShouldCancel(in: view)
    }
}

@MainActor
final class ChatTranscriptViewController: UIViewController,
    UICollectionViewDataSource,
    UICollectionViewDelegate,
    ChatTranscriptLayoutDelegate,
    UIGestureRecognizerDelegate
{
    struct Callbacks {
        var onOpenResource: (ResolvedHarnessResource) -> Void = { _ in }
        var onInspectTool: (ToolExecutionDisplayItem) -> Void = { _ in }
        var onExecuteRecoveryAction: (TurnRecoveryAction, UUID?) -> Void = { _, _ in }
        var onResumeTurn: () -> Void = {}
        var onEditMessage: (UUID, String, [AttachmentDescriptor]) -> Void = { _, _, _ in }
        var onRegenerateMessage: (UUID) -> Void = { _ in }
        var onForkMessage: (UUID) -> Void = { _ in }
        var onSwitchBranch: (UUID) -> Void = { _ in }
        var onPreviewWeb: (LocalWebPreviewTarget) -> Void = { _ in }
        var onDismissKeyboard: () -> Void = {}
        var onPinnedToBottomChanged: (Bool) -> Void = { _ in }
    }

    var callbacks = Callbacks()

    private weak var boundAudioSpeechService: BackgroundAudioSpeechService?
    private var speechObserverTask: Task<Void, Never>?
    private var activeSpeakingMessageID: UUID?

    func bindAudioSpeechService(_ service: BackgroundAudioSpeechService?) {
        guard boundAudioSpeechService !== service else { return }
        speechObserverTask?.cancel()
        speechObserverTask = nil
        boundAudioSpeechService = service
        activeSpeakingMessageID = service?.currentSnapshot.speakingMessageID
        refreshVisibleFooterSpeakingStates()

        guard let service else { return }
        let stream = service.subscribe()
        speechObserverTask = Task { [weak self] in
            for await snapshot in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                self.activeSpeakingMessageID = snapshot.speakingMessageID
                self.refreshVisibleFooterSpeakingStates()
            }
        }
    }

    private func refreshVisibleFooterSpeakingStates() {
        guard isViewLoaded else { return }
        for cell in collectionView.visibleCells {
            if let footer = cell as? AssistantFooterBlockCell {
                footer.updateSpeakingState(speakingMessageID: activeSpeakingMessageID)
            }
        }
    }

    // MARK: - Collection View & Exact Layout

    private let layout = ChatTranscriptLayout()
    private lazy var collectionView = ChatTranscriptCollectionViewImpl(frame: .zero, collectionViewLayout: layout)
    private let layoutCache = ChatBlockLayoutCache()

    // MARK: - Session & Persisted State

    private var currentSessionID: SessionID?
    private var currentWorkingDirectory: String = ""
    private var currentBaseDirectoryURL: URL?
    private var currentResolver: ResourceURLResolver?
    private var persistedItems: [ConversationTimelineItem] = []
    private var phase: OrchestratorPhase = .idle
    private var isReadOnly: Bool = false
    private var supportsBranching: Bool = true
    private var supportsCompaction: Bool = true
    private var supportsLocalLLMConfig: Bool = true
    private var additionalTopContentInset: CGFloat = 0
    private var additionalBottomContentInset: CGFloat = 0
    private var lastScrollToBottomToken: Int = 0

    private var expandedReasoningIDs: Set<String> = []
    private var expandedErrorNoticeIDs: Set<String> = []
    private var workRunExpansionOverrides: [String: Bool] = [:]
    private var trailingSpacingContext: TranscriptSpacingContext = .start
    private var isTrailingActiveRunCollapsed: Bool = false
    private var compiledPersistedMarkdown: [String: (text: String, blocks: [CompiledMarkdownBlock])] = [:]
    private var persistedBlocks: [ChatDisplayBlock] = []
    private var prewarmTask: Task<Void, Never>?

    // MARK: - Isolated Streaming State & Incremental Cache

    private weak var boundStreamChannel: LiveStreamChannel?
    private var streamObserverToken: UUID?
    private weak var boundSubagentProgressChannel: SubagentProgressChannel?
    private var subagentProgressObserverToken: UUID?
    private var activeSubagentSnapshots: [String: SubagentRunSnapshot] = [:]
    private var activeStreamingSnapshot: LiveStreamChannel.Snapshot?
    private var pendingStreamingSnapshot: LiveStreamChannel.Snapshot?
    private var hasPendingStreamingUpdate: Bool = false
    private var lastStreamingMessageID: String?

    private struct CommittedStreamChunk {
        let raw: String
        let blocks: [CompiledMarkdownBlock]
    }
    private var streamingCommittedCache: [CommittedStreamChunk] = []
    private var streamingBlocks: [ChatDisplayBlock] = []
    private var liveStatusBlock: ChatDisplayBlock?

    // MARK: - Combined Flattened Data Source

    private var blocks: [ChatDisplayBlock] = []

    // MARK: - Scroll & Pinning Discipline

    private var isUserActivelyScrolling: Bool = false
    private var isPinnedToBottom: Bool = true
    private var hasCompletedInitialBottomScroll: Bool = false
    private var lastLayoutSize: CGSize = .zero
    private var lastAdjustedTopInset: CGFloat = 0
    private var lastAdjustedBottomInset: CGFloat = 0
    private weak var registeredNavigationHostVC: UIViewController?

    private static let detachThreshold: CGFloat = 72
    private static let reattachThreshold: CGFloat = 32

    // MARK: - Lifecycle

    deinit {
        prewarmTask?.cancel()
        speechObserverTask?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = ChatTranscriptTheme.background

        layout.delegate = self

        collectionView.backgroundColor = ChatTranscriptTheme.background
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .interactive
        collectionView.contentInsetAdjustmentBehavior = .automatic
        collectionView.contentInset.top = additionalTopContentInset
        collectionView.verticalScrollIndicatorInsets.top = additionalTopContentInset
        collectionView.contentInset.bottom = additionalBottomContentInset
        collectionView.verticalScrollIndicatorInsets.bottom = additionalBottomContentInset
        collectionView.delaysContentTouches = true
        collectionView.canCancelContentTouches = true
        collectionView.dataSource = self
        collectionView.delegate = self

        registerCells()

        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        setContentScrollView(collectionView, for: .top)
        setContentScrollView(collectionView, for: .bottom)

        let dismissTap = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap))
        dismissTap.cancelsTouchesInView = false
        dismissTap.delegate = self
        collectionView.addGestureRecognizer(dismissTap)
    }

    override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        if parent == nil, let host = registeredNavigationHostVC {
            if host.contentScrollView(for: .top) === collectionView {
                host.setContentScrollView(nil, for: .top)
            }
            registeredNavigationHostVC = nil
        }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        attachTopContentScrollViewIfNeeded()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        attachTopContentScrollViewIfNeeded()
    }

    private func attachTopContentScrollViewIfNeeded() {
        var cursor = parent
        while let vc = cursor {
            if vc.parent is UINavigationController {
                if vc.contentScrollView(for: .top) !== collectionView {
                    vc.setContentScrollView(collectionView, for: .top)
                }
                registeredNavigationHostVC = vc
                return
            }
            cursor = vc.parent
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = collectionView.bounds.size
        let topInset = collectionView.adjustedContentInset.top
        let bottomInset = collectionView.adjustedContentInset.bottom

        let widthChanged = abs(size.width - lastLayoutSize.width) >= 0.5
        let heightOrInsetChanged = abs(size.height - lastLayoutSize.height) >= 0.5
            || abs(topInset - lastAdjustedTopInset) >= 0.5
            || abs(bottomInset - lastAdjustedBottomInset) >= 0.5

        if widthChanged {
            layoutCache.invalidateIfWidthChanged(layout.contentWidth)
            layout.invalidateLayout()
        }

        if (widthChanged || heightOrInsetChanged) && size.height > 0 {
            lastLayoutSize = size
            lastAdjustedTopInset = topInset
            lastAdjustedBottomInset = bottomInset

            if !hasCompletedInitialBottomScroll && !blocks.isEmpty {
                hasCompletedInitialBottomScroll = true
                collectionView.layoutIfNeeded()
                scrollToBottom(animated: false)
            } else if isPinnedToBottom && !isUserActivelyScrolling && !blocks.isEmpty {
                collectionView.layoutIfNeeded()
                scrollToBottom(animated: false)
            }
        }
    }

    private func registerCells() {
        collectionView.register(MarkdownTextBlockCell.self, forCellWithReuseIdentifier: MarkdownTextBlockCell.reuseID)
        collectionView.register(CodeBlockCell.self, forCellWithReuseIdentifier: CodeBlockCell.reuseID)
        collectionView.register(TableBlockCell.self, forCellWithReuseIdentifier: TableBlockCell.reuseID)
        collectionView.register(MathBlockCell.self, forCellWithReuseIdentifier: MathBlockCell.reuseID)
        collectionView.register(ThematicBreakBlockCell.self, forCellWithReuseIdentifier: ThematicBreakBlockCell.reuseID)
        collectionView.register(UserBubbleBlockCell.self, forCellWithReuseIdentifier: UserBubbleBlockCell.reuseID)
        collectionView.register(ReasoningFoldBlockCell.self, forCellWithReuseIdentifier: ReasoningFoldBlockCell.reuseID)
        collectionView.register(AssistantFooterBlockCell.self, forCellWithReuseIdentifier: AssistantFooterBlockCell.reuseID)
        collectionView.register(ToolGroupBlockCell.self, forCellWithReuseIdentifier: ToolGroupBlockCell.reuseID)
        collectionView.register(WorkRunHeaderBlockCell.self, forCellWithReuseIdentifier: WorkRunHeaderBlockCell.reuseID)
        collectionView.register(WorkRunSummaryBlockCell.self, forCellWithReuseIdentifier: WorkRunSummaryBlockCell.reuseID)
        collectionView.register(CenteredNoticeBlockCell.self, forCellWithReuseIdentifier: CenteredNoticeBlockCell.reuseID)
        collectionView.register(TurnStatusNoticeBlockCell.self, forCellWithReuseIdentifier: TurnStatusNoticeBlockCell.reuseID)
        collectionView.register(LiveStatusBlockCell.self, forCellWithReuseIdentifier: LiveStatusBlockCell.reuseID)
    }

    // MARK: - Isolated LiveStreamChannel Binding

    func bindStreamChannel(_ channel: LiveStreamChannel) {
        guard boundStreamChannel !== channel else { return }
        if let old = boundStreamChannel, let token = streamObserverToken {
            old.removeObserver(token)
        }
        boundStreamChannel = channel
        streamObserverToken = channel.observe { [weak self] snapshot in
            self?.receiveStreamingSnapshot(snapshot)
        }
        if let initial = channel.current, initial.sessionID == currentSessionID {
            receiveStreamingSnapshot(initial)
        }
    }

    func bindSubagentProgressChannel(_ channel: SubagentProgressChannel?) {
        guard boundSubagentProgressChannel !== channel else { return }
        if let old = boundSubagentProgressChannel, let token = subagentProgressObserverToken {
            old.removeObserver(token)
        }
        boundSubagentProgressChannel = channel
        subagentProgressObserverToken = nil

        guard let channel else {
            activeSubagentSnapshots = [:]
            return
        }

        activeSubagentSnapshots = channel.current
        refreshVisibleSubagentCells()
        subagentProgressObserverToken = channel.observe { [weak self] snapshots in
            guard let self else { return }
            self.activeSubagentSnapshots = snapshots
            self.refreshVisibleSubagentCells()
        }
    }

    private func refreshVisibleSubagentCells() {
        guard isViewLoaded else { return }
        for cell in collectionView.visibleCells {
            if let toolCell = cell as? ToolGroupBlockCell {
                toolCell.updateSubagentSnapshots(activeSubagentSnapshots)
            }
        }
    }

    func applyAdditionalTopContentInset(_ inset: CGFloat) {
        let clamped = max(0, ceil(inset))
        guard abs(additionalTopContentInset - clamped) >= 0.5 else { return }
        let oldInset = additionalTopContentInset
        additionalTopContentInset = clamped
        guard isViewLoaded else { return }

        let wasAtTop = collectionView.contentOffset.y <= -collectionView.adjustedContentInset.top + 2
        collectionView.contentInset.top = clamped
        collectionView.verticalScrollIndicatorInsets.top = clamped

        if wasAtTop && !isUserActivelyScrolling {
            let delta = clamped - oldInset
            collectionView.setContentOffset(
                CGPoint(x: 0, y: collectionView.contentOffset.y - delta),
                animated: false
            )
        }
    }

    func applyAdditionalBottomContentInset(_ inset: CGFloat) {
        let clamped = max(0, ceil(inset))
        guard abs(additionalBottomContentInset - clamped) >= 0.5 else { return }
        additionalBottomContentInset = clamped
        guard isViewLoaded else { return }

        collectionView.contentInset.bottom = clamped
        collectionView.verticalScrollIndicatorInsets.bottom = clamped

        if isPinnedToBottom && !isUserActivelyScrolling && !blocks.isEmpty {
            scrollToBottom(animated: false)
        }
    }

    // MARK: - Persisted State Ingestion (Discrete Updates Only)

    func applyPersistedState(
        sessionID: SessionID,
        workingDirectory: String,
        persistedItems: [ConversationTimelineItem],
        phase: OrchestratorPhase,
        resolver: ResourceURLResolver,
        isReadOnly: Bool = false,
        supportsBranching: Bool = true,
        supportsCompaction: Bool = true,
        supportsLocalLLMConfig: Bool = true,
        scrollToBottomToken: Int
    ) {
        let isSessionSwitch = (currentSessionID != sessionID)
        let scrollRequested = (scrollToBottomToken != lastScrollToBottomToken)
        lastScrollToBottomToken = scrollToBottomToken

        let itemsChanged = (self.persistedItems != persistedItems)
        let phaseChanged = (self.phase != phase)
        let workingDirChanged = (self.currentWorkingDirectory != workingDirectory)
        let readOnlyChanged = (self.isReadOnly != isReadOnly)
        let branchingChanged = (self.supportsBranching != supportsBranching)
        let capabilitiesChanged = (self.supportsCompaction != supportsCompaction)
            || (self.supportsLocalLLMConfig != supportsLocalLLMConfig)

        self.isReadOnly = isReadOnly
        self.supportsBranching = supportsBranching
        self.supportsCompaction = supportsCompaction
        self.supportsLocalLLMConfig = supportsLocalLLMConfig

        self.currentResolver = resolver
        self.currentWorkingDirectory = workingDirectory
        self.currentBaseDirectoryURL = Self.resolveBaseDirectoryURL(
            sessionID: sessionID,
            workingDirectory: workingDirectory,
            resolver: resolver
        )

        if isSessionSwitch {
            prewarmTask?.cancel()
            prewarmTask = nil
            currentSessionID = sessionID
            self.persistedItems = persistedItems
            self.phase = phase

            expandedReasoningIDs.removeAll()
            expandedErrorNoticeIDs.removeAll()
            workRunExpansionOverrides.removeAll()
            trailingSpacingContext = .start
            isTrailingActiveRunCollapsed = false
            compiledPersistedMarkdown.removeAll(keepingCapacity: true)
            streamingCommittedCache.removeAll(keepingCapacity: true)
            streamingBlocks.removeAll(keepingCapacity: true)
            activeStreamingSnapshot = nil
            pendingStreamingSnapshot = nil
            hasPendingStreamingUpdate = false
            lastStreamingMessageID = nil
            layoutCache.invalidateAll()
            hasCompletedInitialBottomScroll = false
            setPinned(true)

            // Sync with channel if active session already has a live stream.
            if let live = boundStreamChannel?.current, live.sessionID == sessionID {
                activeStreamingSnapshot = live
            }

            preparePersistedMarkdown(for: persistedItems, baseURL: currentBaseDirectoryURL)
            rebuildPersistedBlocks()
            if let live = activeStreamingSnapshot {
                rebuildStreamingBlocks(from: live)
            }
            rebuildLiveStatusBlock()
            commitFullReload(scrollToBottomIfPinned: true)
            return
        }

        if itemsChanged || phaseChanged || workingDirChanged || readOnlyChanged || branchingChanged || capabilitiesChanged {
            // Carry over expanded reasoning state seamlessly when a live streaming block lands in persistence.
            // (`.assistantTurn` -> `AgentWorkStep` keeps the exact same canonical ID, so no remapping is needed.)
            let oldLast = self.persistedItems.last
            self.persistedItems = persistedItems
            self.phase = phase

            if let newLast = persistedItems.last, let prevStreamID = lastStreamingMessageID {
                if let targetID = Self.persistedReasoningTargetID(oldLast: oldLast, newLast: newLast) {
                    if expandedReasoningIDs.remove(prevStreamID) != nil {
                        expandedReasoningIDs.insert(targetID)
                    }
                    lastStreamingMessageID = nil
                } else if newLast.id != oldLast?.id, case .assistantMessage = newLast {
                    lastStreamingMessageID = nil
                }
            }

            // LLM streaming is strictly only active during `.running`. Clearing stale snapshots here
            // avoids a 1-frame duplicate flash while `WorkspaceStore` hands off `.running` -> `.executingTools`.
            let isStreamingPhase: Bool = {
                if case .running = phase { return true }
                return false
            }()
            if !isStreamingPhase && activeStreamingSnapshot != nil {
                activeStreamingSnapshot = nil
                pendingStreamingSnapshot = nil
                hasPendingStreamingUpdate = false
                streamingCommittedCache.removeAll(keepingCapacity: true)
                streamingBlocks.removeAll(keepingCapacity: true)
            }

            preparePersistedMarkdown(for: persistedItems, baseURL: currentBaseDirectoryURL)
            rebuildPersistedBlocks()
            if let live = activeStreamingSnapshot {
                rebuildStreamingBlocks(from: live)
            }
            rebuildLiveStatusBlock()
            commitFullReload(scrollToBottomIfPinned: itemsChanged || phaseChanged)
        }

        if scrollRequested {
            setPinned(true)
            flushPendingStreamingSnapshotIfNeeded()
            scrollToBottom(animated: true)
        }
    }

    // MARK: - Background Pre-Parsing & Warm Cache Hydration

    private func preparePersistedMarkdown(
        for items: [ConversationTimelineItem],
        baseURL: URL?
    ) {
        let compiler = MarkdownBlockCompiler.shared
        var uncachedOlder: [(id: String, text: String)] = []
        let tailStartIndex = max(0, items.count - 8)

        for (index, item) in items.enumerated() {
            guard case .assistantMessage(let id, _, _, _, _, let text, _, _, _, _, _, _, _, _, _, _) = item,
                  !text.isEmpty else {
                continue
            }
            if let existing = compiledPersistedMarkdown[id], existing.text == text {
                continue
            }
            if let cached = compiler.cachedBlocks(for: text, baseURL: baseURL) {
                compiledPersistedMarkdown[id] = (text, rekey(cached, idPrefix: id))
            } else if index >= tailStartIndex {
                // Compile visible bottom turns synchronously so Frame 1 is 100% populated.
                let compiled = compiler.compileSync(raw: text, idPrefix: id, baseURL: baseURL, cacheResult: true)
                compiledPersistedMarkdown[id] = (text, compiled)
            } else {
                uncachedOlder.append((id, text))
            }
        }

        // If older uncached history is modest, compile synchronously; otherwise prewarm off main thread.
        let uncachedCharCount = uncachedOlder.reduce(0) { $0 + $1.text.count }
        if !uncachedOlder.isEmpty && uncachedCharCount <= 16_000 {
            for entry in uncachedOlder {
                let compiled = compiler.compileSync(raw: entry.text, idPrefix: entry.id, baseURL: baseURL, cacheResult: true)
                compiledPersistedMarkdown[entry.id] = (entry.text, compiled)
            }
        } else if !uncachedOlder.isEmpty {
            let targetSession = currentSessionID
            prewarmTask?.cancel()
            prewarmTask = Task { [weak self] in
                var compiledBatch: [(id: String, text: String, blocks: [CompiledMarkdownBlock])] = []
                for entry in uncachedOlder {
                    if Task.isCancelled { return }
                    let compiled = await compiler.compile(
                        raw: entry.text,
                        idPrefix: entry.id,
                        baseURL: baseURL,
                        cacheResult: true
                    )
                    compiledBatch.append((entry.id, entry.text, compiled))
                }
                guard let self, !Task.isCancelled, self.currentSessionID == targetSession else { return }
                for entry in compiledBatch {
                    self.compiledPersistedMarkdown[entry.id] = (entry.text, entry.blocks)
                }
                self.rebuildPersistedBlocks()
                self.commitBackgroundHydrationPreservingViewport()
            }
        }
    }

    private func rekey(_ blocks: [CompiledMarkdownBlock], idPrefix: String) -> [CompiledMarkdownBlock] {
        blocks.enumerated().map { idx, block in
            let newID = "\(idPrefix)-b\(idx)"
            switch block {
            case .richText(_, let text, let style):
                return .richText(id: newID, text: text, style: style)
            case .codeBlock(_, let lang, let code, let highlighted, let previewKind):
                return .codeBlock(id: newID, language: lang, code: code, highlightedCode: highlighted, previewKind: previewKind)
            case .table(_, let model):
                return .table(id: newID, model: model)
            case .mathBlock(_, let latex, let size):
                return .mathBlock(id: newID, latex: latex, size: size)
            case .thematicBreak:
                return .thematicBreak(id: newID)
            }
        }
    }

    // MARK: - Streaming Ingestion & Scroll-Yielding Gate

    private func receiveStreamingSnapshot(_ snapshot: LiveStreamChannel.Snapshot?) {
        if let snapshot, snapshot.sessionID != currentSessionID {
            return
        }

        // Scroll-Yielding Gate: NEVER mutate collectionView layout or contentSize while the user's
        // finger is dragging or the scroll view is decelerating!
        if isUserActivelyScrolling {
            pendingStreamingSnapshot = snapshot
            hasPendingStreamingUpdate = true
            return
        }

        applyStreamingSnapshotNow(snapshot)
    }

    private func flushPendingStreamingSnapshotIfNeeded() {
        guard hasPendingStreamingUpdate else { return }
        let pending = pendingStreamingSnapshot
        pendingStreamingSnapshot = nil
        hasPendingStreamingUpdate = false
        applyStreamingSnapshotNow(pending)
    }

    private func applyStreamingSnapshotNow(_ snapshot: LiveStreamChannel.Snapshot?) {
        activeStreamingSnapshot = snapshot

        if let snapshot {
            lastStreamingMessageID = snapshot.item.id
        }

        let oldBlocks = blocks
        rebuildStreamingBlocks(from: snapshot)
        rebuildLiveStatusBlock()
        let newBlocks = combinedBlocks()

        guard newBlocks != oldBlocks else { return }

        // Fast Path 1: Same block count & identical block IDs (95% of streaming ticks — tail growing!).
        if oldBlocks.count == newBlocks.count,
           zip(oldBlocks, newBlocks).allSatisfy({ $0.id == $1.id }) {
            blocks = newBlocks
            var totalHeightDelta: CGFloat = 0
            let contentW = layout.contentWidth

            for idx in 0..<newBlocks.count where oldBlocks[idx] != newBlocks[idx] {
                let block = newBlocks[idx]
                layoutCache.invalidateBlock(block.id)
                let newH = layoutCache.height(for: block, contentWidth: contentW)
                totalHeightDelta += layout.updateItemHeightInPlace(at: idx, newHeight: newH)

                if let visibleCell = collectionView.cellForItem(at: IndexPath(item: idx, section: 0)) {
                    updateVisibleCellInPlace(visibleCell, with: block)
                }
            }

            if isPinnedToBottom && !isUserActivelyScrolling && abs(totalHeightDelta) >= 0.5 {
                let targetY = bottomContentOffsetY()
                if abs(collectionView.contentOffset.y - targetY) >= 0.5 {
                    collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
                }
            }
            return
        }

        // Fast Path 2: Pure append at the end (e.g., new committed block closed during streaming).
        if newBlocks.count > oldBlocks.count,
           zip(oldBlocks, newBlocks.prefix(oldBlocks.count)).allSatisfy({ $0.id == $1.id }) {
            let oldCount = oldBlocks.count
            blocks = newBlocks
            let insertedPaths = (oldCount..<newBlocks.count).map { IndexPath(item: $0, section: 0) }
            let changedExisting = (0..<oldCount).filter { oldBlocks[$0] != newBlocks[$0] }

            UIView.performWithoutAnimation {
                for idx in changedExisting {
                    layoutCache.invalidateBlock(newBlocks[idx].id)
                }
                collectionView.performBatchUpdates {
                    collectionView.insertItems(at: insertedPaths)
                }
                for idx in changedExisting {
                    if let cell = collectionView.cellForItem(at: IndexPath(item: idx, section: 0)) {
                        configureCell(cell, with: newBlocks[idx])
                    }
                }
                collectionView.layoutIfNeeded()
                if isPinnedToBottom && !isUserActivelyScrolling {
                    scrollToBottom(animated: false)
                }
            }
            return
        }

        // Structural transition (e.g., streaming started replacing typing dots, or streaming ended).
        blocks = newBlocks
        UIView.performWithoutAnimation {
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            if isPinnedToBottom && !isUserActivelyScrolling {
                scrollToBottom(animated: false)
            }
        }
    }

    private func rebuildStreamingBlocks(from snapshot: LiveStreamChannel.Snapshot?) {
        guard let snapshot else {
            streamingCommittedCache.removeAll(keepingCapacity: true)
            streamingBlocks.removeAll(keepingCapacity: true)
            return
        }

        let item = snapshot.item
        guard case .assistantMessage(let id, _, _, let turnID, _, let text, _, _, _, _, _, _, _, _, _, _) = item else {
            streamingBlocks = []
            return
        }

        // If user manually collapsed the active work run and this step has no user-facing prose yet,
        // keep the collapsed Liquid Glass summary capsule clean without appending stray blocks.
        if isTrailingActiveRunCollapsed,
           turnID == phase.activeTurnID,
           text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            streamingBlocks = []
            return
        }

        // Incremental block splitting: freeze closed prefix chunks so they NEVER re-parse!
        let split = StreamingMarkdownSplitter.split(text)
        let compiler = MarkdownBlockCompiler.shared
        var compiledAll: [CompiledMarkdownBlock] = []

        var nextCommittedCache: [CommittedStreamChunk] = []
        nextCommittedCache.reserveCapacity(split.committedChunks.count)

        for (chunkIdx, rawChunk) in split.committedChunks.enumerated() {
            if chunkIdx < streamingCommittedCache.count && streamingCommittedCache[chunkIdx].raw == rawChunk {
                let reused = streamingCommittedCache[chunkIdx]
                nextCommittedCache.append(reused)
                compiledAll.append(contentsOf: reused.blocks)
            } else {
                let compiled = compiler.compileSync(
                    raw: rawChunk,
                    idPrefix: "\(id)-c\(chunkIdx)",
                    baseURL: currentBaseDirectoryURL,
                    cacheResult: true
                )
                let entry = CommittedStreamChunk(raw: rawChunk, blocks: compiled)
                nextCommittedCache.append(entry)
                compiledAll.append(contentsOf: compiled)
            }
        }
        streamingCommittedCache = nextCommittedCache

        if !split.activeTailChunk.isEmpty {
            let tailCompiled = compiler.compileSync(
                raw: split.activeTailChunk,
                idPrefix: "\(id)-tail-\(split.committedChunks.count)",
                baseURL: currentBaseDirectoryURL,
                cacheResult: false
            )
            compiledAll.append(contentsOf: tailCompiled)
        }

        streamingBlocks = ChatTimelineBlockBuilder.blocks(
            for: item,
            compiledMarkdown: compiledAll,
            baseDirectoryURL: currentBaseDirectoryURL,
            canRetry: false,
            supportsBranching: supportsBranching,
            supportsCompaction: supportsCompaction,
            supportsLocalLLMConfig: supportsLocalLLMConfig,
            isReasoningExpanded: expandedReasoningIDs.contains(id),
            expandedReasoningIDs: expandedReasoningIDs,
            workRunExpansionOverrides: workRunExpansionOverrides,
            activeTurnID: phase.activeTurnID,
            isFirstInTranscript: persistedBlocks.isEmpty,
            isLastInTranscript: true,
            streamingToolStates: snapshot.toolStates,
            previousContext: trailingSpacingContext
        )
    }

    // MARK: - Persisted & Live Status Block Assembly

    private func rebuildPersistedBlocks() {
        let canRetry = !isReadOnly && !phase.isBusy
        var compiledByID: [String: [CompiledMarkdownBlock]] = [:]
        compiledByID.reserveCapacity(compiledPersistedMarkdown.count)
        for (id, entry) in compiledPersistedMarkdown {
            compiledByID[id] = entry.blocks
        }
        let built = ChatTimelineBlockBuilder.buildSequence(
            items: persistedItems,
            compiledMarkdownByID: compiledByID,
            baseDirectoryURL: currentBaseDirectoryURL,
            canRetry: canRetry,
            supportsBranching: supportsBranching,
            supportsCompaction: supportsCompaction,
            supportsLocalLLMConfig: supportsLocalLLMConfig,
            expandedReasoningIDs: expandedReasoningIDs,
            expandedErrorNoticeIDs: expandedErrorNoticeIDs,
            workRunExpansionOverrides: workRunExpansionOverrides,
            activeTurnID: phase.isExecuting ? phase.activeTurnID : nil
        )
        persistedBlocks = built.blocks
        trailingSpacingContext = built.trailingContext
        isTrailingActiveRunCollapsed = built.isTrailingActiveRunCollapsed
    }

    private func rebuildLiveStatusBlock() {
        let state: ChatLiveStatusState?
        switch phase {
        case .running where activeStreamingSnapshot == nil && !isTrailingActiveRunCollapsed:
            state = .typing
        case .retrying(_, _, let retry):
            state = .retrying(retry)
        case .stopping:
            state = .stopping
        case .paused(_, let reason):
            state = .paused(reason: reason)
        case .idle, .running, .executingTools, .failed, .cancelled:
            state = nil
        }

        if let state {
            let isFirst = persistedBlocks.isEmpty && streamingBlocks.isEmpty
            let spacing: CGFloat
            if isFirst {
                spacing = 0
            } else if streamingBlocks.isEmpty {
                spacing = trailingSpacingContext.spacingBefore(role: .liveStatus, turnID: phase.activeTurnID)
            } else {
                spacing = ChatTranscriptTheme.intraTurnLiveStatusSpacing
            }
            liveStatusBlock = ChatDisplayBlock(
                id: "live-status-row",
                messageID: "live-status",
                topSpacing: spacing,
                kind: .liveStatus(state: state)
            )
        } else {
            liveStatusBlock = nil
        }
    }

    private func combinedBlocks() -> [ChatDisplayBlock] {
        var result = persistedBlocks
        if !streamingBlocks.isEmpty {
            result.append(contentsOf: streamingBlocks)
        }
        if let liveStatusBlock {
            result.append(liveStatusBlock)
        }
        return result
    }

    private func commitFullReload(scrollToBottomIfPinned: Bool) {
        blocks = combinedBlocks()
        UIView.performWithoutAnimation {
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            if scrollToBottomIfPinned && isPinnedToBottom && !isUserActivelyScrolling && !blocks.isEmpty {
                hasCompletedInitialBottomScroll = true
                scrollToBottom(animated: false)
            }
        }
    }

    /// Applies background-hydrated older history blocks without jumping the user's current viewport.
    private func commitBackgroundHydrationPreservingViewport() {
        let oldContentHeight = collectionView.contentSize.height
        let oldOffsetY = collectionView.contentOffset.y
        blocks = combinedBlocks()

        UIView.performWithoutAnimation {
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            if isPinnedToBottom && !isUserActivelyScrolling {
                scrollToBottom(animated: false)
            } else {
                let delta = collectionView.contentSize.height - oldContentHeight
                let adjustedY = max(-collectionView.adjustedContentInset.top, oldOffsetY + delta)
                collectionView.setContentOffset(CGPoint(x: 0, y: adjustedY), animated: false)
            }
        }
    }

    // MARK: - Reasoning Toggle

    /// Resolves the persisted reasoning-bearing block ID that supersedes a live streaming block
    /// or a standalone `.assistantTurn` folded into a newly appended `AgentWorkStep`.
    static func persistedReasoningTargetID(
        oldLast: ConversationTimelineItem?,
        newLast: ConversationTimelineItem
    ) -> String? {
        switch newLast {
        case .assistantMessage(let newID, _, _, _, _, _, let reasoning, _, _, _, _, _, _, _, _, _):
            guard newID != oldLast?.id else { return nil }
            let hasReasoning = !(reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasReasoning ? newID : nil
        case .agentWorkRun(_, _, _, _, let steps, _):
            let oldStepID: String? = {
                if case .agentWorkRun(_, _, _, _, let oldSteps, _) = oldLast {
                    return oldSteps.last?.id
                }
                return nil
            }()
            guard let newStep = steps.last, newStep.id != oldStepID else { return nil }
            let hasReasoning = !(newStep.reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasReasoning ? newStep.id : nil
        default:
            return nil
        }
    }

    private func toggleReasoning(for messageID: String) {
        if expandedReasoningIDs.contains(messageID) {
            expandedReasoningIDs.remove(messageID)
        } else {
            expandedReasoningIDs.insert(messageID)
        }
        layoutCache.invalidateBlock("\(messageID)-reasoning")

        if let snap = activeStreamingSnapshot, snap.item.id == messageID {
            rebuildStreamingBlocks(from: snap)
        } else {
            rebuildPersistedBlocks()
        }
        blocks = combinedBlocks()

        UIView.performWithoutAnimation {
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
        }
    }

    private func toggleWorkRun(for runID: String) {
        let currentExpanded: Bool = {
            if let existing = workRunExpansionOverrides[runID] {
                return existing
            }
            if let match = persistedItems.first(where: { $0.id == runID }),
               case .agentWorkRun(_, let runTurnID, _, _, let steps, let hasFollowingAssistantText) = match {
                let isActive = phase.isExecuting && runTurnID == phase.activeTurnID
                return WorkRunPresentation.resolve(
                    runID: runID,
                    steps: steps,
                    hasFollowingAssistantText: hasFollowingAssistantText,
                    isActive: isActive,
                    overrides: workRunExpansionOverrides
                ).isExpanded
            }
            return true
        }()
        workRunExpansionOverrides[runID] = !currentExpanded
        rebuildPersistedBlocks()
        if let live = activeStreamingSnapshot {
            rebuildStreamingBlocks(from: live)
        }
        rebuildLiveStatusBlock()
        blocks = combinedBlocks()

        UIView.performWithoutAnimation {
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
        }
    }

    private func toggleErrorDetail(for noticeID: String) {
        if expandedErrorNoticeIDs.contains(noticeID) {
            expandedErrorNoticeIDs.remove(noticeID)
        } else {
            expandedErrorNoticeIDs.insert(noticeID)
        }
        layoutCache.invalidateBlock("\(noticeID)-status")
        rebuildPersistedBlocks()
        blocks = combinedBlocks()

        UIView.performWithoutAnimation {
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
        }
    }

    // MARK: - Scrolling Helpers

    private func bottomContentOffsetY() -> CGFloat {
        let insets = collectionView.adjustedContentInset
        let maxOffset = collectionView.contentSize.height + insets.bottom - collectionView.bounds.height
        return max(-insets.top, maxOffset)
    }

    private func distanceFromBottom() -> CGFloat {
        max(0, bottomContentOffsetY() - collectionView.contentOffset.y)
    }

    private func scrollToBottom(animated: Bool) {
        guard !blocks.isEmpty, collectionView.bounds.height > 0 else { return }
        collectionView.layoutIfNeeded()
        let targetY = bottomContentOffsetY()
        collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
    }

    private func setPinned(_ pinned: Bool) {
        guard isPinnedToBottom != pinned else { return }
        isPinnedToBottom = pinned
        callbacks.onPinnedToBottomChanged(pinned)
    }

    // MARK: - UIScrollViewDelegate (Scroll-Yielding + Hysteresis Pinning)

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        isUserActivelyScrolling = true
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard isUserActivelyScrolling else { return }
        let dist = distanceFromBottom()
        if dist > Self.detachThreshold {
            setPinned(false)
        } else if dist <= Self.reattachThreshold {
            setPinned(true)
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            handleScrollSettled()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        handleScrollSettled()
    }

    private func handleScrollSettled() {
        isUserActivelyScrolling = false
        let dist = distanceFromBottom()
        if dist <= Self.reattachThreshold {
            setPinned(true)
        } else if dist > Self.detachThreshold {
            setPinned(false)
        }
        flushPendingStreamingSnapshotIfNeeded()
    }

    // MARK: - Native Tap-to-Dismiss Keyboard Gesture

    @objc private func handleBackgroundTap() {
        callbacks.onDismissKeyboard()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var current = touch.view
        while let view = current {
            if view is UIControl
                || view is ToolGroupBlockCell
                || view is WorkRunSummaryBlockCell
                || view is WorkRunHeaderBlockCell {
                return false
            }
            if let reasoningCell = view as? ReasoningFoldBlockCell {
                let loc = touch.location(in: reasoningCell.contentView)
                if loc.y <= ChatBlockMetrics.reasoningHeaderHeight {
                    return false
                }
            }
            if let tv = view as? ChatSelectableTextView {
                let loc = touch.location(in: tv)
                if tv.isLink(at: loc) {
                    return false
                }
            }
            current = view.superview
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    // MARK: - ChatTranscriptLayoutDelegate

    func transcriptLayout(
        _ layout: ChatTranscriptLayout,
        metricsForItemAt index: Int,
        contentWidth: CGFloat
    ) -> (topSpacing: CGFloat, height: CGFloat) {
        guard index >= 0 && index < blocks.count else { return (0, 1) }
        let block = blocks[index]
        let height = layoutCache.height(for: block, contentWidth: contentWidth)
        return (block.topSpacing, height)
    }

    // MARK: - UICollectionViewDataSource

    func numberOfSections(in collectionView: UICollectionView) -> Int {
        1
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        blocks.count
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let block = blocks[indexPath.item]
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: block.reuseIdentifier, for: indexPath)
        configureCell(cell, with: block)
        return cell
    }

    // MARK: - Cell Configuration & Zero-Flicker In-Place Updates

    private func configureCell(_ cell: UICollectionViewCell, with block: ChatDisplayBlock) {
        switch block.kind {
        case .userBubble(let nodeID, let text, let attachments, let branchInfo, let isUnansweredLeaf, let isInteractive, let supportsBranching):
            guard let c = cell as? UserBubbleBlockCell,
                  let resolver = currentResolver,
                  let sessionID = currentSessionID else { return }
            c.configure(
                nodeID: nodeID,
                text: text,
                attachments: attachments,
                branchInfo: branchInfo,
                isUnansweredLeaf: isUnansweredLeaf,
                isInteractive: isInteractive,
                supportsBranching: supportsBranching,
                resolver: resolver,
                sessionID: sessionID,
                workingDirectory: currentWorkingDirectory,
                onOpenResource: callbacks.onOpenResource,
                onEdit: callbacks.onEditMessage,
                onRegenerate: callbacks.onRegenerateMessage,
                onFork: callbacks.onForkMessage,
                onSwitchBranch: callbacks.onSwitchBranch
            )

        case .reasoningFold(let messageID, let text, let durationMS, let isStreaming, let isExpanded):
            guard let c = cell as? ReasoningFoldBlockCell else { return }
            c.configure(
                text: text,
                durationMilliseconds: durationMS,
                isStreaming: isStreaming,
                isExpanded: isExpanded,
                onToggle: { [weak self] in
                    self?.toggleReasoning(for: messageID)
                }
            )

        case .workRunHeader(let runID, let presentation):
            guard let c = cell as? WorkRunHeaderBlockCell else { return }
            c.configure(presentation: presentation) { [weak self] in
                self?.toggleWorkRun(for: runID)
            }

        case .workRunSummary(let runID, let presentation):
            guard let c = cell as? WorkRunSummaryBlockCell else { return }
            c.configure(presentation: presentation) { [weak self] in
                self?.toggleWorkRun(for: runID)
            }

        case .markdownRichText(let text, let style):
            guard let c = cell as? MarkdownTextBlockCell else { return }
            c.configure(text: text, style: style) { [weak self] url in
                self?.handleLinkTap(url)
            }

        case .markdownCodeBlock(let language, let code, let highlightedCode, let previewKind, let baseDirectoryURL, let isStreaming):
            guard let c = cell as? CodeBlockCell else { return }
            c.configure(
                language: language,
                code: code,
                highlightedCode: highlightedCode,
                previewKind: previewKind,
                baseDirectoryURL: baseDirectoryURL,
                isStreaming: isStreaming,
                onPreviewWeb: callbacks.onPreviewWeb
            )

        case .markdownTable(let model):
            guard let c = cell as? TableBlockCell else { return }
            let planned = layoutCache.tableLayout(
                for: block.id,
                model: model,
                containerWidth: max(120, layout.contentWidth)
            )
            c.configure(model: model, plannedLayout: planned) { [weak self] url in
                self?.handleLinkTap(url)
            }

        case .markdownMathBlock(let latex, let size):
            guard let c = cell as? MathBlockCell else { return }
            c.configure(latex: latex, size: size)

        case .markdownThematicBreak:
            break

        case .assistantFooter(_, let nodeID, let fullText, let modelID, let usage, let finishReason, let isLatestOnActivePath, let isStreaming, let isInteractive, let supportsBranching, let embeddedResources, let branchInfo):
            guard let c = cell as? AssistantFooterBlockCell,
                  let resolver = currentResolver,
                  let sessionID = currentSessionID else { return }
            let speechService = boundAudioSpeechService
            c.configure(
                nodeID: nodeID,
                fullText: fullText,
                modelID: modelID,
                usage: usage,
                finishReason: finishReason,
                isLatestOnActivePath: isLatestOnActivePath,
                isStreaming: isStreaming,
                isInteractive: isInteractive,
                supportsBranching: supportsBranching,
                isSpeaking: nodeID != nil && nodeID == activeSpeakingMessageID,
                embeddedResources: embeddedResources,
                branchInfo: branchInfo,
                resolver: resolver,
                sessionID: sessionID,
                workingDirectory: currentWorkingDirectory,
                onOpenResource: callbacks.onOpenResource,
                onToggleSpeak: speechService.map { service in
                    { messageID, text in
                        Task {
                            await service.toggleSpeak(messageID: messageID, rawText: text)
                        }
                    }
                },
                onShare: { [weak self] text, sourceView in
                    self?.presentShareSheet(text: text, sourceView: sourceView)
                },
                onRegenerate: callbacks.onRegenerateMessage,
                onContinue: { [weak self] targetNodeID in
                    self?.callbacks.onExecuteRecoveryAction(.continueGeneration, targetNodeID)
                },
                onFork: callbacks.onForkMessage,
                onSwitchBranch: callbacks.onSwitchBranch
            )

        case .toolGroup(let entries):
            guard let c = cell as? ToolGroupBlockCell else { return }
            c.configure(
                entries: entries,
                subagentSnapshots: activeSubagentSnapshots,
                onInspect: callbacks.onInspectTool
            )

        case .centeredNotice(let icon, let tint, let text):
            guard let c = cell as? CenteredNoticeBlockCell else { return }
            c.configure(icon: icon, tint: tint.uiColor, text: text)

        case .turnStatusNotice(let noticeID, let nodeID, let presentation, let isExpanded, let branchInfo, let isInteractive):
            guard let c = cell as? TurnStatusNoticeBlockCell else { return }
            c.configure(
                presentation: presentation,
                isExpanded: isExpanded,
                branchInfo: branchInfo,
                isInteractive: isInteractive,
                onAction: { [weak self] action in
                    self?.callbacks.onExecuteRecoveryAction(action, nodeID)
                },
                onToggleDetails: { [weak self] in
                    self?.toggleErrorDetail(for: noticeID)
                },
                onSwitchBranch: callbacks.onSwitchBranch
            )

        case .liveStatus(let state):
            guard let c = cell as? LiveStatusBlockCell else { return }
            c.configure(state: state, onResume: callbacks.onResumeTurn)
        }
    }

    private func updateVisibleCellInPlace(_ cell: UICollectionViewCell, with block: ChatDisplayBlock) {
        switch block.kind {
        case .markdownRichText(let text, _):
            if let c = cell as? MarkdownTextBlockCell {
                c.updateInPlace(text: text)
                return
            }
        case .markdownCodeBlock(_, let code, let highlighted, _, _, _):
            if let c = cell as? CodeBlockCell {
                c.updateInPlace(code: code, highlightedCode: highlighted)
                return
            }
        default:
            break
        }
        configureCell(cell, with: block)
    }

    // MARK: - Link, Share & Base URL Helpers

    private func presentShareSheet(text: String, sourceView: UIView) {
        let controller = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = sourceView
            popover.sourceRect = sourceView.bounds
        }
        present(controller, animated: true)
    }

    private func handleLinkTap(_ url: URL) {
        if url.isFileURL,
           let resolver = currentResolver,
           let sessionID = currentSessionID {
            let ctx = RuntimeSessionContext(sessionID: sessionID, workingDirectory: currentWorkingDirectory)
            if let resolved = try? resolver.resolve(path: url.path, in: ctx) {
                callbacks.onOpenResource(resolved)
                return
            }
        }
        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            WebPresentationRouter.openURL(url, from: self)
            return
        }
        UIApplication.shared.open(url)
    }

    private static func resolveBaseDirectoryURL(
        sessionID: SessionID,
        workingDirectory: String,
        resolver: ResourceURLResolver
    ) -> URL? {
        let ctx = RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDirectory)
        guard let resolved = try? resolver.resolver.resolve(workingDirectory, in: ctx),
              case .hostMounted(_, let hostURL, _) = resolved else {
            return nil
        }
        return hostURL
    }
}
