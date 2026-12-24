import MiniAgentCore
import MiniRuntimeSPI
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Calm, editorial native iOS Agent conversation workspace:
/// - Pure UIKit synchronous block-level transcript (`ChatTranscriptCollectionView`) with background
///   Markdown pre-parsing, exact height caching, isolated `LiveStreamChannel`, and scroll yielding
/// - Unified floating Liquid Glass composer bar (`ChatComposerBar`) owning text/attachment/focus state cleanly
/// - Floating Liquid Glass "Scroll to bottom" button when browsing older history
/// - Native `SFSafariViewController` for web links and `LocalWebPreviewViewController` for HTML/SVG code blocks
struct ChatWorkspaceView: View {
    let detail: SessionDetailProjection
    let globalStatus: AppGlobalStatusProjection
    let resolver: ResourceURLResolver
    let liveStreamChannel: LiveStreamChannel
    var composerDraftBox: ComposerDraftBox? = nil
    var subagentProgressChannel: SubagentProgressChannel? = nil
    var sessionStore: SessionStore? = nil
    var subagentCoordinator: SubagentCoordinator? = nil
    var mediaCache: ContentAddressedMediaCache? = nil
    var audioSpeechService: BackgroundAudioSpeechService? = nil
    var mcpViewModel: MCPSettingsViewModel? = nil
    let isCompactingContext: Bool
    var isDraftSession: Bool = false
    var availableExternalAgents: [ACPAgentProfile] = []
    var onSelectDraftAgentDriver: ((AgentDriverID) -> Void)? = nil
    var onSwitchAgentDriver: ((AgentDriverID) async -> Void)? = nil
    var onSelectExternalConfigOption: ((String, ACPConfigOptionValue) async -> Void)? = nil
    var onReconnectRemoteACPSession: (() async -> Void)? = nil
    var onResetRemoteACPSession: (() async -> Void)? = nil
    var onStageRemoteResource: ((String) async -> ResolvedHarnessResource?)? = nil
    let errorBanner: String?
    let onDismissError: () -> Void
    var onReportError: ((String) -> Void)? = nil
    let onSendPrompt: (String, [StagedComposerAttachment]) async -> Bool
    let onCancelTurn: () async -> Void
    let onPromoteQueuedPromptToSteer: (UUID) async -> Void
    let onRecallQueuedPrompt: (UUID) async -> (text: String, attachments: [StagedComposerAttachment])?
    let onRemoveQueuedPrompt: (UUID) async -> Void
    let onResumeQueuedPrompts: () async -> Void
    let onClearQueuedPrompts: () async -> Void
    let onResumeTurn: () async -> Void
    let onEditMessage: (UUID, String, [AttachmentDescriptor]) async -> Bool
    let onRegenerateMessage: (UUID) async -> Bool
    let onRetryTurn: (UUID) async -> Bool
    let onContinueTurn: (UUID) async -> Bool
    let onCompactAndRetry: (UUID) async -> Bool
    let onForkMessage: (UUID) async -> Void
    let onSwitchBranch: (UUID) async -> Void
    let onSelectReasoningLevel: (ReasoningEffortLevel) async -> Void
    let onUpdateContextSettings: (ContextManagementSettings) async -> Void
    let onCompactContextNow: () async -> Bool
    let onOpenModelPicker: () -> Void
    let onOpenProviders: () -> Void
    var onOpenLiveBrowser: (() -> Void)? = nil
    var browserTabPoolRegistry: BrowserTabPoolRegistry? = nil
    var isLiveBrowserPresented: Bool = false
    let onBootRuntime: () async -> Void

    @State private var previewResource: ResolvedHarnessResource?
    @State private var inspectedToolEntry: ToolExecutionDisplayItem?
    @State private var inspectedSubagentTarget: SubagentInspectionTarget?
    @State private var editingMessageDraft: EditableMessageDraft?
    @State private var isPinnedToBottom: Bool = true
    @State private var scrollToBottomToken: Int = 0
    @State private var topOverlayRestingHeight: CGFloat = 0
    @State private var isPlanOverlayExpanded: Bool = false
    @State private var queueTrayOverlayHeight: CGFloat = 0
    @State private var recalledDraft: RecalledComposerDraft?

    private var hasMessages: Bool {
        !detail.persistedTimelineItems.isEmpty
            || detail.phase.isBusy
            || {
                if case .paused = detail.phase { return true }
                return false
            }()
    }

    private var isRemoteSSH: Bool {
        detail.projection.activeRuntimeID?.isRemoteSSH ?? false
    }

    private var managesLocalLLMConfig: Bool {
        detail.driverCapabilities.contains(.managesLocalLLMConfig)
    }

    private var supportsConversationBranching: Bool {
        detail.driverCapabilities.contains(.supportsConversationBranching)
    }

    private var isMissingExternalAgentProfile: Bool {
        if case .acp(let profileID) = detail.projection.agentDriverID {
            return !availableExternalAgents.contains(where: { $0.id == profileID })
        }
        return false
    }

    private var activeAgentDriverLabel: String {
        switch detail.projection.agentDriverID {
        case .builtIn:
            return String(localized: "Built-in Agent")
        case .acp(let profileID):
            return availableExternalAgents.first(where: { $0.id == profileID })?.displayName
                ?? String(localized: "Missing ACP Agent")
        }
    }

    private var isRuntimeReadyForSubmit: Bool {
        if isMissingExternalAgentProfile {
            return false
        }
        if managesLocalLLMConfig && !globalStatus.isLLMConfigured {
            return false
        }
        if isRemoteSSH {
            return detail.sessionRuntimeUnavailableReason == nil
        }
        return detail.sessionRuntimeDescriptor != nil
    }

    private var workspaceDisplayName: String {
        if isRemoteSSH {
            return detail.workingDirectory
        }
        return WorkspaceStorageLayout.localizedDisplayName(forWorkingDirectory: detail.workingDirectory)
    }

    private var hasRuntimeAlert: Bool {
        if isRemoteSSH {
            if detail.sessionRuntimeUnavailableReason != nil { return true }
            if case .failed = detail.sessionRuntimeState { return true }
            if case .booting = detail.sessionRuntimeState { return true }
            if case .preparing = detail.sessionRuntimeState { return true }
            return false
        }
        return detail.sessionRuntimeDescriptor == nil || !detail.sessionRuntimeState.isReady
    }

    private var hasTopOverlays: Bool {
        let hasProviderAlert = managesLocalLLMConfig && !globalStatus.isLLMConfigured && hasMessages
        return errorBanner != nil
            || hasRuntimeAlert
            || hasProviderAlert
            || isMissingExternalAgentProfile
            || detail.isACPSessionLoadError
            || detail.activePlan != nil
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if !hasMessages {
                ScrollView {
                    emptyConversationView
                        .padding(.horizontal, 24)
                        .padding(.bottom, 32)
                        .frame(maxWidth: .infinity)
                        .containerRelativeFrame(.vertical)
                }
                .scrollDismissesKeyboard(.interactively)
                .contentShape(Rectangle())
                .simultaneousGesture(
                    TapGesture().onEnded {
                        Self.dismissKeyboard()
                    }
                )
            } else {
                ChatTranscriptCollectionView(
                    sessionID: detail.projection.sessionID,
                    workingDirectory: detail.workingDirectory,
                    persistedItems: detail.persistedTimelineItems,
                    phase: detail.phase,
                    resolver: resolver,
                    liveStreamChannel: liveStreamChannel,
                    subagentProgressChannel: subagentProgressChannel,
                    audioSpeechService: audioSpeechService,
                    supportsBranching: supportsConversationBranching,
                    supportsCompaction: managesLocalLLMConfig,
                    supportsLocalLLMConfig: managesLocalLLMConfig,
                    additionalTopContentInset: hasTopOverlays ? topOverlayRestingHeight : 0,
                    additionalBottomContentInset: detail.queuedPrompts.isEmpty ? 0 : queueTrayOverlayHeight,
                    scrollToBottomToken: scrollToBottomToken,
                    onOpenResource: { resource in
                        if resource.isRemote, let onStageRemoteResource {
                            Task {
                                if let staged = await onStageRemoteResource(resource.guestPath) {
                                    previewResource = staged
                                }
                            }
                        } else {
                            previewResource = resource
                        }
                    },
                    onInspectTool: { entry in
                        if let subagentTarget = resolveSubagentInspectionTarget(for: entry) {
                            inspectedSubagentTarget = subagentTarget
                        } else {
                            inspectedToolEntry = entry
                        }
                    },
                    onExecuteRecoveryAction: { action, targetNodeID in
                        handleRecoveryAction(action, targetNodeID: targetNodeID)
                    },
                    onResumeTurn: {
                        Task { await onResumeTurn() }
                    },
                    onEditMessage: { nodeID, text, attachments in
                        editingMessageDraft = EditableMessageDraft(
                            id: nodeID,
                            text: text,
                            attachments: attachments
                        )
                    },
                    onRegenerateMessage: { nodeID in
                        Task {
                            let accepted = await onRegenerateMessage(nodeID)
                            if accepted {
                                scrollToBottomToken &+= 1
                            }
                        }
                    },
                    onForkMessage: { nodeID in
                        Task { await onForkMessage(nodeID) }
                    },
                    onSwitchBranch: { nodeID in
                        Task { await onSwitchBranch(nodeID) }
                    },
                    onPreviewWeb: { WebPresentationRouter.presentLocalPreview($0) },
                    onDismissKeyboard: { Self.dismissKeyboard() },
                    onPinnedToBottomChanged: { pinned in
                        if isPinnedToBottom != pinned {
                            isPinnedToBottom = pinned
                        }
                    }
                )
                .ignoresSafeArea(.container, edges: .top)
            }

            VStack(alignment: .trailing, spacing: 8) {
                if hasMessages && !isPinnedToBottom {
                    scrollToBottomButton
                        .padding(.trailing, 16)
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                }

                if !detail.queuedPrompts.isEmpty {
                    PendingPromptQueueTray(
                        prompts: detail.queuedPrompts,
                        isExecuting: detail.phase.isExecuting,
                        isQueueHeld: detail.isQueueHeld,
                        onSteer: { id in
                            await onPromoteQueuedPromptToSteer(id)
                        },
                        onRecall: { id in
                            if let recalled = await onRecallQueuedPrompt(id) {
                                recalledDraft = RecalledComposerDraft(
                                    text: recalled.text,
                                    attachments: recalled.attachments
                                )
                            }
                        },
                        onRemove: { id in
                            await onRemoveQueuedPrompt(id)
                        },
                        onResumeQueue: {
                            await onResumeQueuedPrompts()
                        },
                        onClearQueue: {
                            await onClearQueuedPrompts()
                        }
                    )
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height + 8
                    } action: { newHeight in
                        queueTrayOverlayHeight = newHeight
                    }
                }
            }
            .padding(.bottom, detail.queuedPrompts.isEmpty ? 12 : 4)
            .animation(.easeInOut(duration: 0.16), value: isPinnedToBottom)

            if let pool = browserTabPoolRegistry?.observablePool(for: detail.projection.sessionID),
               let onOpenLiveBrowser {
                AgentBrowserPiPOverlayView(
                    pool: pool,
                    isFullscreenPresented: isLiveBrowserPresented,
                    onExpandFullscreen: onOpenLiveBrowser
                )
            }
        }
        .background(ChatTheme.background)
        .safeAreaInset(edge: .top, spacing: 0) {
            if hasTopOverlays {
                VStack(spacing: 0) {
                    if let error = errorBanner {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                            Text(error)
                                .font(.caption)
                                .lineLimit(3)
                            Spacer()
                            Button(action: onDismissError) {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(0.10))
                    }

                    topStatusOverlays

                    if let plan = detail.activePlan {
                        PlanProgressCardView(plan: plan) { expanded in
                            isPlanOverlayExpanded = expanded
                        }
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                    }
                }
                .padding(.bottom, 4)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newHeight in
                    if !isPlanOverlayExpanded {
                        topOverlayRestingHeight = newHeight
                    }
                }
            }
        }
        .onChange(of: hasTopOverlays) { _, active in
            if !active {
                topOverlayRestingHeight = 0
                isPlanOverlayExpanded = false
            }
        }
        .onChange(of: detail.queuedPrompts.isEmpty) { _, isEmpty in
            if isEmpty {
                queueTrayOverlayHeight = 0
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ChatComposerBar(
                phase: detail.phase,
                isRuntimeReadyForSubmit: isRuntimeReadyForSubmit,
                isLLMConfigured: globalStatus.isLLMConfigured,
                managesLocalLLMConfig: managesLocalLLMConfig,
                workingDirectory: detail.workingDirectory,
                currentDriverID: detail.projection.agentDriverID,
                externalSessionState: detail.externalSessionState,
                externalAgentLabel: managesLocalLLMConfig ? nil : activeAgentDriverLabel,
                isMissingExternalAgent: isMissingExternalAgentProfile,
                availableExternalAgents: availableExternalAgents,
                onSwitchExternalDriver: onSwitchAgentDriver,
                onSelectExternalConfigOption: onSelectExternalConfigOption,
                onReconnectRemoteACPSession: onReconnectRemoteACPSession,
                onResetRemoteACPSession: onResetRemoteACPSession,
                forPureChatMCP: false,
                mcpViewModel: managesLocalLLMConfig ? mcpViewModel : nil,
                mediaCache: mediaCache,
                activeModelDisplayName: globalStatus.activeModelDisplayName,
                activeModelSupportsVision: globalStatus.activeModelSupportsVision,
                reasoningConfig: managesLocalLLMConfig ? globalStatus.activeReasoningConfig : nil,
                contextSettings: globalStatus.contextSettings,
                contextUsage: detail.contextUsage(
                    windowTokens: globalStatus.activeContextWindowTokens,
                    settings: globalStatus.contextSettings
                ),
                cacheMetrics: detail.effectiveCacheMetrics,
                hasCompactableHistory: !detail.persistedTimelineItems.isEmpty,
                isCompactingContext: isCompactingContext,
                draftBox: composerDraftBox,
                onSendPrompt: { prompt, attachments in
                    let accepted = await onSendPrompt(prompt, attachments)
                    if accepted {
                        scrollToBottomToken &+= 1
                    }
                    return accepted
                },
                onStagingError: { message in
                    onReportError?(message)
                },
                onCancelTurn: onCancelTurn,
                recalledDraft: recalledDraft,
                onConsumeRecalledDraft: {
                    recalledDraft = nil
                },
                onSelectReasoningLevel: onSelectReasoningLevel,
                onUpdateContextSettings: onUpdateContextSettings,
                onCompactContextNow: onCompactContextNow,
                onOpenModelPicker: onOpenModelPicker
            )
        }
        .sheet(item: $editingMessageDraft) { draft in
            MessageEditSheet(
                draft: draft,
                allowsAttachments: true,
                onSubmit: { nodeID, newText, attachments in
                    let accepted = await onEditMessage(nodeID, newText, attachments)
                    if accepted {
                        scrollToBottomToken &+= 1
                    }
                    return accepted
                }
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $previewResource) { resource in
            ResourcePreviewSheet(resource: resource)
        }
        .sheet(item: $inspectedSubagentTarget) { target in
            if let sessionStore, let subagentCoordinator {
                SubagentTranscriptView(
                    target: target,
                    sessionStore: sessionStore,
                    subagentCoordinator: subagentCoordinator,
                    resolver: resolver
                )
                .presentationDetents([.large])
            }
        }
        .sheet(item: $inspectedToolEntry) { entry in
            ToolExecutionDetailSheet(
                entry: entry,
                onOpenOffload: { offloadPath in
                    if isRemoteSSH, let onStageRemoteResource {
                        Task {
                            if let staged = await onStageRemoteResource(offloadPath) {
                                previewResource = staged
                            }
                        }
                    } else {
                        let ctx = RuntimeSessionContext(
                            sessionID: detail.projection.sessionID,
                            workingDirectory: detail.workingDirectory
                        )
                        if let resolved = try? resolver.resolve(path: offloadPath, in: ctx) {
                            previewResource = resolved
                        }
                    }
                },
                onOpenLiveBrowser: onOpenLiveBrowser
            )
            .presentationDetents([.medium, .large])
        }
    }

    private func resolveSubagentInspectionTarget(for entry: ToolExecutionDisplayItem) -> SubagentInspectionTarget? {
        guard entry.toolName == SubagentTool.toolName,
              sessionStore != nil,
              subagentCoordinator != nil else {
            return nil
        }

        let liveSnap = subagentProgressChannel?.current[entry.callID]
        let meta = entry.result?.metadata ?? [:]
        let args = ToolGroupBlockCell.extractTopLevelArguments(from: entry.argumentsJSON)

        let childID: SessionID? = {
            if let snap = liveSnap {
                return snap.childSessionID
            }
            if let raw = meta[SubagentMetadataKey.subagentID], let parsed = SessionID(uuidString: raw) {
                return parsed
            }
            if let rawResume = args["resume_id"] as? String, let parsed = SessionID(uuidString: rawResume) {
                return parsed
            }
            return nil
        }()

        guard let childID else { return nil }

        let role = liveSnap?.role
            ?? meta[SubagentMetadataKey.role].flatMap { SubagentRole(rawValue: $0) }
            ?? (args["role"] as? String).flatMap { SubagentRole(rawValue: $0.lowercased()) }
        let title = liveSnap?.title
            ?? (args["description"] as? String)
            ?? role?.displayName
            ?? String(localized: "Subagent")
        let modelID = liveSnap?.modelID ?? meta[SubagentMetadataKey.modelID]

        return SubagentInspectionTarget(
            childSessionID: childID,
            callID: entry.callID,
            role: role,
            title: title,
            modelID: modelID
        )
    }

    private static func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    // MARK: - Floating Scroll-to-Bottom Button (Authentic Standalone Liquid Glass Control)

    private var scrollToBottomButton: some View {
        Button {
            scrollToBottomToken &+= 1
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(ChatTheme.primaryText)
                    .frame(width: 36, height: 36)
                    .modifier(LiquidGlassCircleButtonModifier())

                if detail.phase.isExecuting {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 8, height: 8)
                        .offset(x: 1, y: -1)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Scroll to bottom")
    }

    // MARK: - Minimal Top Status Overlays (Zero Clutter When Healthy)

    @ViewBuilder
    private var topStatusOverlays: some View {
        let hasProviderAlert = managesLocalLLMConfig && !globalStatus.isLLMConfigured && hasMessages

        if hasRuntimeAlert || hasProviderAlert || isMissingExternalAgentProfile || detail.isACPSessionLoadError {
            VStack(spacing: 6) {
                if isRemoteSSH {
                    if let unavailable = detail.sessionRuntimeUnavailableReason {
                        compactStatusStrip(
                            icon: "server.rack",
                            tint: .orange,
                            text: unavailable
                        )
                    } else if case .failed(let reason) = detail.sessionRuntimeState {
                        compactStatusStrip(icon: "exclamationmark.triangle.fill", tint: .red, text: String(localized: "SSH error: \(reason)")) {
                            Button("Retry") {
                                Task { await onBootRuntime() }
                            }
                            .font(.caption.weight(.semibold))
                        }
                    } else if case .booting = detail.sessionRuntimeState {
                        runtimeProgressRow
                    } else if case .preparing = detail.sessionRuntimeState {
                        runtimeProgressRow
                    }
                } else {
                    if detail.sessionRuntimeDescriptor == nil {
                        compactStatusStrip(
                            icon: "cpu",
                            tint: .orange,
                            text: detail.sessionRuntimeUnavailableReason ?? String(localized: "Local Linux runtime unavailable")
                        )
                    } else if case .failed(let reason) = detail.sessionRuntimeState {
                        compactStatusStrip(icon: "exclamationmark.triangle.fill", tint: .red, text: String(localized: "Runtime: \(reason)")) {
                            Button("Retry") {
                                Task { await onBootRuntime() }
                            }
                            .font(.caption.weight(.semibold))
                        }
                    } else if !detail.sessionRuntimeState.isReady {
                        runtimeProgressRow
                    }
                }

                if isMissingExternalAgentProfile {
                    compactStatusStrip(
                        icon: "cpu",
                        tint: .orange,
                        text: String(localized: "External ACP agent profile was removed.")
                    ) {
                        if let onSwitchAgentDriver {
                            Menu("Switch Agent") {
                                Button("Built-in Agent") {
                                    Task { await onSwitchAgentDriver(.builtIn) }
                                }
                                ForEach(availableExternalAgents) { profile in
                                    Button(profile.displayName) {
                                        Task { await onSwitchAgentDriver(.acp(profileID: profile.id)) }
                                    }
                                }
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }

                if detail.isACPSessionLoadError, let onResetRemoteACPSession {
                    compactStatusStrip(
                        icon: "arrow.counterclockwise.circle.fill",
                        tint: .orange,
                        text: String(localized: "Remote ACP session could not be resumed.")
                    ) {
                        Button("Reset Remote Session") {
                            Task { await onResetRemoteACPSession() }
                        }
                        .font(.caption.weight(.semibold))
                    }
                }

                if hasProviderAlert {
                    compactStatusStrip(
                        icon: "key.fill",
                        tint: .indigo,
                        text: String(localized: "No API key configured for active provider")
                    ) {
                        Button("Configure") {
                            onOpenProviders()
                        }
                        .font(.caption.weight(.semibold))
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
        }
    }

    private var runtimeProgressRow: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini)
            Text(runtimeStateTitle)
                .font(.system(size: 12.5))
                .foregroundStyle(ChatTheme.secondaryText)
            Spacer()
            if case .uninitialized = detail.sessionRuntimeState, !isRemoteSSH {
                Button("Start") {
                    Task { await onBootRuntime() }
                }
                .font(.caption.weight(.semibold))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ChatTheme.toolCapsuleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ChatTheme.toolCapsuleBorder, lineWidth: 0.5)
        )
    }

    private var runtimeStateTitle: String {
        if isRemoteSSH {
            switch detail.sessionRuntimeState {
            case .booting, .preparing: return String(localized: "Connecting via SSH…")
            case .ready: return String(localized: "SSH connected")
            case .failed(let msg): return String(localized: "SSH error: \(msg)")
            default: return String(localized: "SSH ready to connect")
            }
        }
        switch detail.sessionRuntimeState {
        case .uninitialized: return String(localized: "Starting local Linux kernel…")
        case .preparing(let progress):
            if let progress {
                let pct = Int(progress * 100).formatted(.percent)
                return String(localized: "Preparing Linux rootfs (\(pct))…")
            }
            return String(localized: "Preparing Linux rootfs…")
        case .booting: return String(localized: "Booting Linux kernel…")
        case .ready: return String(localized: "Runtime ready")
        case .suspended: return String(localized: "Runtime suspended")
        case .shuttingDown: return String(localized: "Shutting down…")
        case .stopped: return String(localized: "Runtime stopped")
        case .failed(let msg): return String(localized: "Runtime error: \(msg)")
        }
    }

    private func compactStatusStrip<Action: View>(
        icon: String,
        tint: Color,
        text: String,
        @ViewBuilder action: () -> Action = { EmptyView() }
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(ChatTheme.primaryText)
                .lineLimit(2)
            Spacer(minLength: 4)
            action()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(tint.opacity(0.20), lineWidth: 0.5)
        )
    }

    // MARK: - Editorial Empty Conversation State

    private var emptyConversationView: some View {
        VStack(spacing: 28) {
            VStack(spacing: 14) {
                LiquidGlassHeroEmblem(
                    systemName: "terminal.fill",
                    size: 72
                )

                VStack(spacing: 8) {
                    Text("MiniHarness")
                        .font(.system(size: 24, weight: .semibold))
                        .tracking(-0.35)
                        .foregroundStyle(ChatTheme.primaryText)

                    HStack(spacing: 5) {
                        Image(systemName: isRemoteSSH ? "server.rack" : "folder")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(workspaceDisplayName)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundStyle(ChatTheme.secondaryText)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(ChatTheme.composerControlFill, in: Capsule())

                    if isRemoteSSH && isDraftSession, let onSelectDraftAgentDriver {
                        Menu {
                            Button {
                                onSelectDraftAgentDriver(.builtIn)
                            } label: {
                                Label(
                                    "Built-in Agent",
                                    systemImage: detail.projection.agentDriverID == .builtIn ? "checkmark" : "sparkles"
                                )
                            }

                            if !availableExternalAgents.isEmpty {
                                Divider()
                                ForEach(availableExternalAgents) { profile in
                                    let driverID = AgentDriverID.acp(profileID: profile.id)
                                    Button {
                                        onSelectDraftAgentDriver(driverID)
                                    } label: {
                                        Label(
                                            profile.displayName,
                                            systemImage: detail.projection.agentDriverID == driverID ? "checkmark" : "cpu"
                                        )
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: managesLocalLLMConfig ? "sparkles" : "cpu")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text(activeAgentDriverLabel)
                                    .font(.system(size: 12, weight: .medium))
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(Color.accentColor.opacity(0.10), in: Capsule())
                        }
                    } else if !managesLocalLLMConfig {
                        HStack(spacing: 5) {
                            Image(systemName: "cpu")
                                .font(.system(size: 10.5, weight: .medium))
                            Text(activeAgentDriverLabel)
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Color.purple.opacity(0.10), in: Capsule())
                    }
                }
            }

            if managesLocalLLMConfig && !globalStatus.isLLMConfigured {
                VStack(spacing: 14) {
                    Text("Connect an API Provider to Start")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(ChatTheme.secondaryText)

                    LiquidGlassGroupContainer(spacing: 10) {
                        Button {
                            onOpenProviders()
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "key.fill")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                                Text("Configure API Provider")
                                    .font(.system(size: 15.5, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                            }
                            .padding(.horizontal, 14)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Recovery Action Routing

    private func handleRecoveryAction(_ action: TurnRecoveryAction, targetNodeID: UUID?) {
        switch action {
        case .retry:
            guard let statusNodeID = targetNodeID else { return }
            Task {
                if await onRetryTurn(statusNodeID) {
                    scrollToBottomToken &+= 1
                }
            }
        case .continueGeneration:
            guard let leafID = targetNodeID else { return }
            Task {
                if await onContinueTurn(leafID) {
                    scrollToBottomToken &+= 1
                }
            }
        case .openProviderSettings:
            onOpenProviders()
        case .switchModel:
            onOpenModelPicker()
        case .compactAndRetry:
            guard let statusNodeID = targetNodeID else { return }
            Task {
                if await onCompactAndRetry(statusNodeID) {
                    scrollToBottomToken &+= 1
                }
            }
        case .resetACPSession:
            Task {
                await onResetRemoteACPSession?()
            }
        }
    }
}

// MARK: - Unified Floating Liquid Glass Composer Bar

struct RecalledComposerDraft: Identifiable {
    let id = UUID()
    let text: String
    let attachments: [StagedComposerAttachment]
}

struct ChatComposerBar: View {
    let phase: OrchestratorPhase
    let isRuntimeReadyForSubmit: Bool
    let isLLMConfigured: Bool
    var managesLocalLLMConfig: Bool = true
    var workingDirectory: String = ""
    var currentDriverID: AgentDriverID = .builtIn
    var externalSessionState: ACPSessionState? = nil
    var externalAgentLabel: String? = nil
    var isMissingExternalAgent: Bool = false
    var availableExternalAgents: [ACPAgentProfile] = []
    var onSwitchExternalDriver: ((AgentDriverID) async -> Void)? = nil
    var onSelectExternalConfigOption: ((String, ACPConfigOptionValue) async -> Void)? = nil
    var onReconnectRemoteACPSession: (() async -> Void)? = nil
    var onResetRemoteACPSession: (() async -> Void)? = nil
    var allowsAttachments: Bool = true
    var showsCompactionControls: Bool = true
    var forPureChatMCP: Bool = false
    var mcpViewModel: MCPSettingsViewModel? = nil
    var mediaCache: ContentAddressedMediaCache? = nil
    var inputPlaceholder: String = String(localized: "Message MiniHarness…")
    let activeModelDisplayName: String?
    var activeModelSupportsVision: Bool = true
    let reasoningConfig: ModelReasoningConfig?
    let contextSettings: ContextManagementSettings
    let contextUsage: ContextUsageSnapshot
    let cacheMetrics: SessionCacheMetrics
    let hasCompactableHistory: Bool
    let isCompactingContext: Bool
    var draftBox: ComposerDraftBox? = nil
    let onSendPrompt: (String, [StagedComposerAttachment]) async -> Bool
    var onStagingError: ((String) -> Void)? = nil
    let onCancelTurn: () async -> Void
    var recalledDraft: RecalledComposerDraft? = nil
    var onConsumeRecalledDraft: (() -> Void)? = nil
    let onSelectReasoningLevel: (ReasoningEffortLevel) async -> Void
    let onUpdateContextSettings: (ContextManagementSettings) async -> Void
    let onCompactContextNow: () async -> Bool
    let onOpenModelPicker: () -> Void

    @State private var localDraft = ComposerDraft()
    @State private var localIsSubmitting = false
    @State private var isImportingFile = false
    @State private var isPhotoPickerPresented = false
    @State private var isCameraPresented = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isStagingAttachments = false
    @State private var showContextSheet = false
    @State private var showACPConfigSheet = false
    @State private var showACPInspectorSheet = false
    @State private var showMCPMenuSheet = false
    @FocusState private var isComposerFocused: Bool

    private var composerText: String {
        get { draftBox?.draft.text ?? localDraft.text }
        nonmutating set {
            if let draftBox {
                draftBox.draft.text = newValue
            } else {
                localDraft.text = newValue
            }
        }
    }

    private var stagedAttachments: [StagedComposerAttachment] {
        get { draftBox?.draft.attachments ?? localDraft.attachments }
        nonmutating set {
            if let draftBox {
                draftBox.draft.attachments = newValue
            } else {
                localDraft.attachments = newValue
            }
        }
    }

    private var stagedMCPResources: [StagedMCPResource] {
        get { draftBox?.draft.mcpResources ?? localDraft.mcpResources }
        nonmutating set {
            if let draftBox {
                draftBox.draft.mcpResources = newValue
            } else {
                localDraft.mcpResources = newValue
            }
        }
    }

    private var isSubmittingPrompt: Bool {
        get { draftBox?.isSubmitting ?? localIsSubmitting }
        nonmutating set {
            if let draftBox {
                draftBox.isSubmitting = newValue
            } else {
                localIsSubmitting = newValue
            }
        }
    }

    private var composerTextBinding: Binding<String> {
        if let draftBox {
            return Binding(
                get: { draftBox.draft.text },
                set: { draftBox.draft.text = $0 }
            )
        }
        return $localDraft.text
    }

    private var matchingACPSlashCommands: [ACPAvailableCommand] {
        guard !managesLocalLLMConfig,
              let commands = externalSessionState?.availableCommands,
              !commands.isEmpty else {
            return []
        }
        let trimmed = composerText.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/") else { return [] }
        let queryPart = trimmed.dropFirst()
        guard !queryPart.contains(" "), !queryPart.contains("\n") else { return [] }
        let lowerQuery = queryPart.lowercased()
        if lowerQuery.isEmpty {
            return commands
        }
        return commands.filter { $0.name.lowercased().hasPrefix(lowerQuery) || $0.name.lowercased().contains(lowerQuery) }
    }

    private var hasConnectedMCPServers: Bool {
        guard let mcpViewModel else { return false }
        return !mcpViewModel.connectedServers(forPureChat: forPureChatMCP).isEmpty
    }

    private var trimmedComposerText: String {
        composerText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasStagedImages: Bool {
        stagedAttachments.contains(where: \.isImage)
    }

    private var showsVisionUnsupportedNotice: Bool {
        managesLocalLLMConfig && !activeModelSupportsVision && hasStagedImages
    }

    private var hasComposerPayload: Bool {
        !trimmedComposerText.isEmpty || !stagedAttachments.isEmpty || !stagedMCPResources.isEmpty
    }

    private var canSubmitPrompt: Bool {
        hasComposerPayload
            && isRuntimeReadyForSubmit
            && !isStagingAttachments
            && !isSubmittingPrompt
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if !matchingACPSlashCommands.isEmpty {
                    ACPSlashCommandSuggestionStrip(commands: matchingACPSlashCommands) { command in
                        handleSelectACPSlashCommand(command)
                    }
                    Rectangle()
                        .fill(ChatTheme.toolCapsuleBorder)
                        .frame(height: 0.5)
                        .padding(.horizontal, 12)
                }

                if showsVisionUnsupportedNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "eye.slash")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.orange)
                        Text("Active model does not support images; attached photos will be omitted.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(ChatTheme.secondaryText)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button("Switch") {
                            onOpenModelPicker()
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)

                    Rectangle()
                        .fill(ChatTheme.toolCapsuleBorder)
                        .frame(height: 0.5)
                        .padding(.horizontal, 12)
                }

                if !stagedAttachments.isEmpty || !stagedMCPResources.isEmpty || isStagingAttachments {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if isStagingAttachments {
                                HStack(spacing: 5) {
                                    ProgressView()
                                        .controlSize(.mini)
                                    Text("Preparing…")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(ChatTheme.secondaryText)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(ChatTheme.composerControlFill, in: Capsule())
                            }

                            ForEach(stagedAttachments) { attachment in
                                if attachment.isImage {
                                    ComposerStagedThumbnailView(attachment: attachment) {
                                        removeStagedAttachment(attachment)
                                    }
                                } else {
                                    HStack(spacing: 5) {
                                        Image(systemName: attachment.kind == .pdf ? "doc.richtext" : "paperclip")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(ChatTheme.secondaryText)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(attachment.filename)
                                                .font(.system(size: 11.5, design: .monospaced))
                                                .foregroundStyle(ChatTheme.primaryText)
                                                .lineLimit(1)
                                            Text(attachment.formattedSize)
                                                .font(.system(size: 9.5))
                                                .foregroundStyle(ChatTheme.tertiaryText)
                                        }
                                        Button {
                                            removeStagedAttachment(attachment)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.system(size: 13))
                                                .foregroundStyle(ChatTheme.tertiaryText)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("Remove attachment")
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(ChatTheme.composerControlFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                }
                            }

                            ForEach(stagedMCPResources) { resource in
                                HStack(spacing: 5) {
                                    Image(systemName: "puzzlepiece.extension")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.indigo)
                                    Text(resource.title)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(ChatTheme.primaryText)
                                        .lineLimit(1)
                                    Button {
                                        stagedMCPResources.removeAll { $0.id == resource.id }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 12))
                                            .foregroundStyle(ChatTheme.tertiaryText)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(ChatTheme.composerControlFill, in: Capsule())
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .padding(.bottom, 6)
                    }

                    Rectangle()
                        .fill(ChatTheme.toolCapsuleBorder)
                        .frame(height: 0.5)
                        .padding(.horizontal, 12)
                }

                // Input-first multi-line field with Send/Stop vertically centered on the right
                HStack(alignment: .center, spacing: 8) {
                    TextField(inputPlaceholder, text: composerTextBinding, axis: .vertical)
                        .font(.system(size: 16))
                        .lineLimit(2...6)
                        .focused($isComposerFocused)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .topLeading)

                    composerPrimaryActionButton
                }
                .padding(.leading, 16)
                .padding(.trailing, 10)
                .padding(.top, 13)
                .padding(.bottom, 4)

                // Compact Liquid Glass utility bar: 28pt left controls (+, MCP, Reasoning, Context) · 24pt slim Model/ACP capsule
                LiquidGlassGroupContainer(spacing: ToolbarMetrics.visualSpacing) {
                    HStack(spacing: ToolbarMetrics.layoutSpacing) {
                        if allowsAttachments {
                            attachFileButton
                        }

                        if managesLocalLLMConfig {
                            if hasConnectedMCPServers {
                                mcpQuickMenuButton
                            }

                            if let reasoningConfig, reasoningConfig.isSupported {
                                reasoningEffortMenuButton(reasoningConfig)
                                    .fixedSize(horizontal: true, vertical: false)
                            }

                            contextUsageRingButton
                        } else {
                            if let thoughtOption = externalSessionState?.thoughtLevelOption {
                                acpQuickSelectMenuButton(
                                    option: thoughtOption,
                                    iconName: "brain"
                                )
                            }

                            if let modeOption = externalSessionState?.modeOption {
                                acpQuickSelectMenuButton(
                                    option: modeOption,
                                    iconName: "slider.horizontal.3"
                                )
                            }

                            acpContextUsageRingButton
                        }

                        Spacer(minLength: ToolbarMetrics.layoutSpacing)

                        if managesLocalLLMConfig {
                            modelSwitcherCapsuleButton
                        } else {
                            externalAgentBadgeView
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.bottom, 6)
            }
            .modifier(ComposerSurfaceModifier())
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 8)
        }
        .background(
            LinearGradient(
                stops: [
                    .init(color: ChatTheme.background.opacity(0), location: 0.0),
                    .init(color: ChatTheme.background.opacity(0.65), location: 0.45),
                    .init(color: ChatTheme.background, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
        .onChange(of: recalledDraft?.id) { _, _ in
            guard let draft = recalledDraft else { return }
            applyRecalledDraft(draft)
            onConsumeRecalledDraft?()
        }
        .fileImporter(
            isPresented: $isImportingFile,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                Task { await stageImportedFiles(urls) }
            }
        }
        .photosPicker(
            isPresented: $isPhotoPickerPresented,
            selection: $selectedPhotoItems,
            maxSelectionCount: 10,
            matching: .images,
            photoLibrary: .shared()
        )
        .onChange(of: selectedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            let picked = newItems
            selectedPhotoItems = []
            Task { await stagePickedPhotos(picked) }
        }
        .sheet(isPresented: $isCameraPresented) {
            CameraPickerSheet { image in
                Task { await stageCameraPhoto(image) }
            }
            .ignoresSafeArea()
        }
        .onDisappear {
            // When backed by an in-memory `ComposerDraftBox`, keep staged attachments intact across
            // navigation pops; cleanup runs on send success, explicit removal, or session deletion.
            guard draftBox == nil else { return }
            if !isSubmittingPrompt && !stagedAttachments.isEmpty {
                let toClean = stagedAttachments
                stagedAttachments = []
                Task.detached(priority: .utility) {
                    ComposerAttachmentStager.cleanupAll(toClean)
                }
            }
        }
        .sheet(isPresented: $showMCPMenuSheet) {
            if let mcpViewModel {
                MCPComposerMenuSheet(
                    forPureChat: forPureChatMCP,
                    mcpViewModel: mcpViewModel,
                    onInsertPromptText: { expanded in
                        if composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            composerText = expanded
                        } else {
                            composerText += "\n\n\(expanded)"
                        }
                    },
                    onAttachResource: { resource in
                        if !stagedMCPResources.contains(where: { $0.id == resource.id }) {
                            stagedMCPResources.append(resource)
                        }
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
    }

    private enum ToolbarMetrics {
        // Left-side utility controls: balanced 28pt Liquid Glass buttons (34pt vertical hit target).
        static let controlHeight: CGFloat = 28
        static let controlVerticalHitPadding: CGFloat = 3
        static let controlCapsuleContentSpacing: CGFloat = 4
        static let controlCapsuleHorizontalPadding: CGFloat = 9
        static let controlLabelFontSize: CGFloat = 12
        static let controlIconFontSize: CGFloat = 11.5
        static let ringDiameter: CGFloat = 15
        static let ringLineWidth: CGFloat = 2.0

        // Right-side model / ACP selector: slimmer 24pt capsule to keep long model names unobtrusive (34pt vertical hit target).
        static let modelCapsuleHeight: CGFloat = 24
        static let modelVerticalHitPadding: CGFloat = 5
        static let modelContentSpacing: CGFloat = 3.5
        static let modelHorizontalPadding: CGFloat = 8.5
        static let modelLabelFontSize: CGFloat = 11.5
        static let modelIconFontSize: CGFloat = 10.5
        static let chevronFontSize: CGFloat = 7.5

        static let horizontalHitPadding: CGFloat = 2
        static let visualSpacing: CGFloat = 6
        /// Combined with `horizontalHitPadding` on both sides of each control, produces `visualSpacing` (6pt).
        static let layoutSpacing: CGFloat = 2
    }

    private var mcpQuickMenuButton: some View {
        Button {
            showMCPMenuSheet = true
        } label: {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.indigo)
                .frame(width: ToolbarMetrics.controlHeight, height: ToolbarMetrics.controlHeight)
                .modifier(LiquidGlassCircleButtonModifier())
                .padding(.vertical, ToolbarMetrics.controlVerticalHitPadding)
                .padding(.horizontal, ToolbarMetrics.horizontalHitPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("MCP Prompts and Resources")
    }

    // MARK: - Bottom Left 1: Multimodal Attach Menu (Photos / Camera / Files)

    private var attachFileButton: some View {
        Menu {
            Button {
                isPhotoPickerPresented = true
            } label: {
                Label("Photo Library", systemImage: "photo.on.rectangle")
            }

            if CameraPickerSheet.isCameraAvailable {
                Button {
                    isCameraPresented = true
                } label: {
                    Label("Take Photo", systemImage: "camera")
                }
            }

            Button {
                isImportingFile = true
            } label: {
                Label("Choose Files", systemImage: "doc")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(ChatTheme.primaryText)
                .frame(width: ToolbarMetrics.controlHeight, height: ToolbarMetrics.controlHeight)
                .modifier(LiquidGlassCircleButtonModifier())
                .padding(.vertical, ToolbarMetrics.controlVerticalHitPadding)
                .padding(.horizontal, ToolbarMetrics.horizontalHitPadding)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Attach file or photo")
    }

    private func removeStagedAttachment(_ attachment: StagedComposerAttachment) {
        stagedAttachments.removeAll { $0.id == attachment.id }
        Task.detached(priority: .utility) {
            ComposerAttachmentStager.cleanup(attachment)
        }
    }

    private func stageImportedFiles(_ urls: [URL]) async {
        isStagingAttachments = true
        defer { isStagingAttachments = false }
        let cache = mediaCache
        for url in urls {
            do {
                let staged = try await ComposerAttachmentStager.stageSecurityScopedFile(
                    from: url,
                    mediaCache: cache
                )
                if !stagedAttachments.contains(where: { $0.draftDescriptor.sha256 != nil && $0.draftDescriptor.sha256 == staged.draftDescriptor.sha256 && $0.filename == staged.filename }) {
                    stagedAttachments.append(staged)
                } else {
                    ComposerAttachmentStager.cleanup(staged)
                }
            } catch {
                onStagingError?(error.localizedDescription)
            }
        }
    }

    private func stagePickedPhotos(_ items: [PhotosPickerItem]) async {
        isStagingAttachments = true
        defer { isStagingAttachments = false }
        let cache = mediaCache
        for item in items {
            do {
                if let picked = try await item.loadTransferable(type: StagedPickedPhotoFile.self) {
                    let staged = try await ComposerAttachmentStager.stagePickedPhotoFile(
                        picked,
                        mediaCache: cache
                    )
                    stagedAttachments.append(staged)
                }
            } catch {
                onStagingError?(error.localizedDescription)
            }
        }
    }

    private func stageCameraPhoto(_ image: UIImage) async {
        isStagingAttachments = true
        defer { isStagingAttachments = false }
        do {
            let staged = try await ComposerAttachmentStager.stageCapturedImage(
                image,
                mediaCache: mediaCache
            )
            stagedAttachments.append(staged)
        } catch {
            onStagingError?(error.localizedDescription)
        }
    }

    // MARK: - Bottom Left 2: Pure Per-Model Reasoning Effort Switcher

    private func reasoningEffortMenuButton(_ config: ModelReasoningConfig) -> some View {
        let activeLevel = config.activeLevel
        let isActive = activeLevel != .off
        let selectable = config.selectableLevels

        return Menu {
            ForEach(selectable) { level in
                Button {
                    Task { await onSelectReasoningLevel(level) }
                } label: {
                    if level == activeLevel {
                        Label(level.nativeLabel, systemImage: "checkmark")
                    } else {
                        Text(verbatim: level.nativeLabel)
                    }
                }
            }
        } label: {
            HStack(spacing: ToolbarMetrics.controlCapsuleContentSpacing) {
                Image(systemName: "brain")
                    .font(.system(size: ToolbarMetrics.controlIconFontSize, weight: .medium))
                Text(verbatim: activeLevel.nativeLabel)
                    .font(.system(size: ToolbarMetrics.controlLabelFontSize, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isActive ? ChatTheme.primaryText : ChatTheme.secondaryText)
            .padding(.horizontal, ToolbarMetrics.controlCapsuleHorizontalPadding)
            .frame(height: ToolbarMetrics.controlHeight)
            .modifier(LiquidGlassCapsuleButtonModifier())
            .padding(.vertical, ToolbarMetrics.controlVerticalHitPadding)
            .padding(.horizontal, ToolbarMetrics.horizontalHitPadding)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Reasoning effort: \(activeLevel.nativeLabel)")
    }

    // MARK: - Bottom Left 3: Context Usage Ring Button (Ring Only)

    private var contextRingColor: Color {
        if contextUsage.autoCompactionEnabled && contextUsage.usageRatio >= contextUsage.compactionHighWatermarkRatio {
            return .red
        }
        if contextUsage.usageRatio >= 0.60 {
            return .orange
        }
        return ChatTheme.primaryText
    }

    private var contextUsageRingButton: some View {
        Button {
            showContextSheet = true
        } label: {
            ZStack {
                Circle()
                    .stroke(ChatTheme.tertiaryText.opacity(0.34), lineWidth: ToolbarMetrics.ringLineWidth)

                Circle()
                    .trim(from: 0, to: max(contextUsage.usedTokens > 0 ? 0.06 : 0, contextUsage.usageRatio))
                    .stroke(
                        contextRingColor,
                        style: StrokeStyle(lineWidth: ToolbarMetrics.ringLineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: ToolbarMetrics.ringDiameter, height: ToolbarMetrics.ringDiameter)
            .frame(width: ToolbarMetrics.controlHeight, height: ToolbarMetrics.controlHeight)
            .modifier(LiquidGlassCircleButtonModifier())
            .padding(.vertical, ToolbarMetrics.controlVerticalHitPadding)
            .padding(.horizontal, ToolbarMetrics.horizontalHitPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Context usage: \(contextUsage.percent.formatted(.percent))")
        .sheet(isPresented: $showContextSheet) {
            ContextInspectorSheet(
                activeModelDisplayName: activeModelDisplayName,
                contextUsage: contextUsage,
                contextSettings: contextSettings,
                cacheMetrics: cacheMetrics,
                isExecuting: phase.isExecuting,
                showsCompactionControls: showsCompactionControls,
                hasCompactableHistory: hasCompactableHistory,
                isCompactingContext: isCompactingContext,
                onUpdateContextSettings: onUpdateContextSettings,
                onCompactContextNow: onCompactContextNow
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Bottom Right: Model Switcher Capsule

    private var modelSwitcherCapsuleButton: some View {
        let label = activeModelDisplayName ?? String(localized: "Select Model")
        return Button {
            onOpenModelPicker()
        } label: {
            HStack(spacing: ToolbarMetrics.modelContentSpacing) {
                if !isLLMConfigured {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 5, height: 5)
                }
                Text(label)
                    .font(.system(size: ToolbarMetrics.modelLabelFontSize, weight: .medium))
                    .foregroundStyle(isLLMConfigured ? ChatTheme.primaryText.opacity(0.85) : ChatTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: ToolbarMetrics.chevronFontSize, weight: .semibold))
                    .foregroundStyle(ChatTheme.tertiaryText)
            }
            .padding(.horizontal, ToolbarMetrics.modelHorizontalPadding)
            .frame(height: ToolbarMetrics.modelCapsuleHeight)
            .fitMaxWidth(180)
            .modifier(LiquidGlassCapsuleButtonModifier())
            .padding(.vertical, ToolbarMetrics.modelVerticalHitPadding)
            .padding(.horizontal, ToolbarMetrics.horizontalHitPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Switch model: \(label)")
    }

    private var acpContextRingColor: Color {
        guard let usage = externalSessionState?.contextUsage, usage.windowTokens > 0 else {
            return ChatTheme.tertiaryText
        }
        if usage.usageRatio >= 0.85 {
            return .red
        }
        if usage.usageRatio >= 0.60 {
            return .orange
        }
        return ChatTheme.primaryText
    }

    private var acpContextUsageRingButton: some View {
        let usage = externalSessionState?.contextUsage
        let isConnecting = externalSessionState?.connectionState.isConnecting ?? false
        let ratio = (usage?.windowTokens ?? 0) > 0 ? (usage?.usageRatio ?? 0) : 0
        let usedTokens = usage?.usedTokens ?? 0

        return Button {
            showACPInspectorSheet = true
        } label: {
            ZStack {
                if isConnecting && usage == nil {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.85)
                } else {
                    Circle()
                        .stroke(ChatTheme.tertiaryText.opacity(0.34), lineWidth: ToolbarMetrics.ringLineWidth)

                    if let usage, usage.windowTokens > 0 {
                        Circle()
                            .trim(from: 0, to: max(usedTokens > 0 ? 0.06 : 0, ratio))
                            .stroke(
                                acpContextRingColor,
                                style: StrokeStyle(lineWidth: ToolbarMetrics.ringLineWidth, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                    } else {
                        Circle()
                            .fill(ChatTheme.tertiaryText.opacity(0.45))
                            .frame(width: 3.5, height: 3.5)
                    }
                }
            }
            .frame(width: ToolbarMetrics.ringDiameter, height: ToolbarMetrics.ringDiameter)
            .frame(width: ToolbarMetrics.controlHeight, height: ToolbarMetrics.controlHeight)
            .modifier(LiquidGlassCircleButtonModifier())
            .padding(.vertical, ToolbarMetrics.controlVerticalHitPadding)
            .padding(.horizontal, ToolbarMetrics.horizontalHitPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            usage.map { "ACP context usage: \($0.percent.formatted(.percent))" }
                ?? String(localized: "Inspect ACP context and session")
        )
        .sheet(isPresented: $showACPInspectorSheet) {
            ACPSessionInspectorSheet(
                agentDisplayName: externalAgentLabel ?? String(localized: "External ACP Agent"),
                workingDirectory: workingDirectory,
                externalState: externalSessionState,
                cacheMetrics: cacheMetrics,
                isExecuting: phase.isExecuting,
                onRunSlashCommand: { command in
                    handleSelectACPSlashCommand(command)
                },
                onReconnect: {
                    if let onReconnectRemoteACPSession {
                        await onReconnectRemoteACPSession()
                    }
                },
                onResetRemoteSession: {
                    if let onResetRemoteACPSession {
                        await onResetRemoteACPSession()
                    }
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private func acpQuickSelectMenuButton(
        option: ACPSessionConfigOption,
        iconName: String
    ) -> some View {
        if case .select(let currentValue, let groups) = option.kind {
            let activeLabel = option.currentDisplayValue ?? option.name
            Menu {
                ForEach(groups) { group in
                    if let groupName = group.name, !groupName.isEmpty, groups.count > 1 {
                        Section(groupName) {
                            ForEach(group.options) { choice in
                                Button {
                                    guard choice.value != currentValue else { return }
                                    Task {
                                        await onSelectExternalConfigOption?(option.id, .string(choice.value))
                                    }
                                } label: {
                                    if choice.value == currentValue {
                                        Label(choice.name, systemImage: "checkmark")
                                    } else {
                                        Text(choice.name)
                                    }
                                }
                            }
                        }
                    } else {
                        ForEach(group.options) { choice in
                            Button {
                                guard choice.value != currentValue else { return }
                                Task {
                                    await onSelectExternalConfigOption?(option.id, .string(choice.value))
                                }
                            } label: {
                                if choice.value == currentValue {
                                    Label(choice.name, systemImage: "checkmark")
                                } else {
                                    Text(choice.name)
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: ToolbarMetrics.controlCapsuleContentSpacing) {
                    Image(systemName: iconName)
                        .font(.system(size: ToolbarMetrics.controlIconFontSize, weight: .medium))
                    Text(activeLabel)
                        .font(.system(size: ToolbarMetrics.controlLabelFontSize, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(ChatTheme.primaryText)
                .padding(.horizontal, ToolbarMetrics.controlCapsuleHorizontalPadding)
                .frame(height: ToolbarMetrics.controlHeight)
                .fitMaxWidth(120)
                .modifier(LiquidGlassCapsuleButtonModifier())
                .padding(.vertical, ToolbarMetrics.controlVerticalHitPadding)
                .padding(.horizontal, ToolbarMetrics.horizontalHitPadding)
                .contentShape(Rectangle())
            }
            .disabled(phase.isExecuting)
            .accessibilityLabel(Text(verbatim: "\(option.name): \(activeLabel)"))
        }
    }

    private func handleSelectACPSlashCommand(_ command: ACPAvailableCommand) {
        let invocation = "/\(command.name)"
        if let hint = command.inputHint, !hint.isEmpty {
            composerText = "\(invocation) "
            isComposerFocused = true
        } else {
            composerText = ""
            isComposerFocused = false
            Task {
                _ = await onSendPrompt(invocation, [])
            }
        }
    }

    @ViewBuilder
    private var externalAgentBadgeView: some View {
        let fallbackAgentLabel = externalAgentLabel ?? String(localized: "External ACP Agent")
        let displayLabel = externalSessionState?.activeModelDisplayName ?? fallbackAgentLabel
        let connectionState = externalSessionState?.connectionState ?? .disconnected

        Button {
            showACPConfigSheet = true
        } label: {
            HStack(spacing: ToolbarMetrics.modelContentSpacing) {
                if isMissingExternalAgent {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 5, height: 5)
                } else if connectionState.isConnecting {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                } else if case .failed = connectionState {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 5, height: 5)
                } else {
                    Image(systemName: "cpu")
                        .font(.system(size: ToolbarMetrics.modelIconFontSize, weight: .medium))
                        .foregroundStyle(connectionState.isConnected ? Color.purple : ChatTheme.secondaryText)
                }

                Text(displayLabel)
                    .font(.system(size: ToolbarMetrics.modelLabelFontSize, weight: .medium))
                    .foregroundStyle(isMissingExternalAgent ? .orange : ChatTheme.primaryText.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: ToolbarMetrics.chevronFontSize, weight: .semibold))
                    .foregroundStyle(ChatTheme.tertiaryText)
            }
            .padding(.horizontal, ToolbarMetrics.modelHorizontalPadding)
            .frame(height: ToolbarMetrics.modelCapsuleHeight)
            .fitMaxWidth(195)
            .modifier(LiquidGlassCapsuleButtonModifier())
            .padding(.vertical, ToolbarMetrics.modelVerticalHitPadding)
            .padding(.horizontal, ToolbarMetrics.horizontalHitPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("ACP agent and model: \(displayLabel)")
        .sheet(isPresented: $showACPConfigSheet) {
            ACPSessionConfigSheet(
                agentDisplayName: fallbackAgentLabel,
                externalState: externalSessionState,
                isExecuting: phase.isExecuting,
                isMissingExternalAgent: isMissingExternalAgent,
                availableExternalAgents: availableExternalAgents,
                currentDriverID: currentDriverID,
                onSelectConfigOption: { id, value in
                    await onSelectExternalConfigOption?(id, value)
                },
                onReconnect: {
                    if let onReconnectRemoteACPSession {
                        await onReconnectRemoteACPSession()
                    }
                },
                onResetRemoteSession: {
                    if let onResetRemoteACPSession {
                        await onResetRemoteACPSession()
                    }
                },
                onSwitchDriver: onSwitchExternalDriver
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Top Right (Centered Alongside 2-Line Input): Send / Queue / Stop

    @ViewBuilder
    private var composerPrimaryActionButton: some View {
        if phase.isStopping {
            stoppingIndicatorButton(size: 36)
        } else if phase.isExecuting && !hasComposerPayload {
            stopGenerationButton(size: 36, emphasized: true)
        } else if phase.isExecuting {
            LiquidGlassGroupContainer(spacing: 6) {
                HStack(spacing: 6) {
                    stopGenerationButton(size: 34, emphasized: false)
                    submitPromptButton
                }
            }
        } else {
            submitPromptButton
        }
    }

    private func stoppingIndicatorButton(size: CGFloat) -> some View {
        ProgressView()
            .controlSize(.small)
            .tint(ChatTheme.secondaryText)
            .frame(width: size, height: size)
            .modifier(LiquidGlassCircleButtonModifier())
            .accessibilityLabel(String(localized: "Stopping generation"))
    }

    private func stopGenerationButton(size: CGFloat, emphasized: Bool) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            Task { await onCancelTurn() }
        } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: emphasized ? 12.5 : 11.5, weight: .bold))
                .foregroundStyle(emphasized ? ChatTheme.sendButtonForeground : Color.red)
                .frame(width: size, height: size)
                .modifier(
                    LiquidGlassCircleButtonModifier(
                        tint: emphasized ? ChatTheme.sendButtonActive : nil
                    )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Stop generation"))
    }

    private var submitPromptButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            isComposerFocused = false
            let rawPrompt = composerText
            let attachments = stagedAttachments
            let resources = stagedMCPResources
            let composedPrompt: String
            if resources.isEmpty {
                composedPrompt = rawPrompt
            } else {
                let resourceBlocks = resources.map { res in
                    "[MCP Resource · \(res.serverName) · \(res.uri)]\n\(res.formattedContent)"
                }.joined(separator: "\n\n")
                composedPrompt = "\(resourceBlocks)\n\n\(rawPrompt)"
            }
            let activeBox = draftBox
            composerText = ""
            stagedAttachments = []
            stagedMCPResources = []
            isSubmittingPrompt = true
            Task {
                let accepted = await onSendPrompt(composedPrompt, attachments)
                if let activeBox {
                    activeBox.isSubmitting = false
                } else {
                    isSubmittingPrompt = false
                }
                if accepted {
                    Task.detached(priority: .utility) {
                        ComposerAttachmentStager.cleanupAll(attachments)
                    }
                } else if let activeBox {
                    if activeBox.draft.text.isEmpty {
                        activeBox.draft.text = rawPrompt
                    }
                    activeBox.draft.attachments.insert(contentsOf: attachments, at: 0)
                    activeBox.draft.mcpResources.insert(contentsOf: resources, at: 0)
                } else {
                    if composerText.isEmpty {
                        composerText = rawPrompt
                    }
                    stagedAttachments.insert(contentsOf: attachments, at: 0)
                    stagedMCPResources.insert(contentsOf: resources, at: 0)
                }
            }
        } label: {
            Group {
                if isSubmittingPrompt {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ChatTheme.sendButtonForeground)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(canSubmitPrompt ? ChatTheme.sendButtonForeground : ChatTheme.tertiaryText)
                }
            }
            .frame(width: 36, height: 36)
            .modifier(
                LiquidGlassCircleButtonModifier(
                    tint: (canSubmitPrompt || isSubmittingPrompt) ? ChatTheme.sendButtonActive : nil
                )
            )
        }
        .buttonStyle(.plain)
        .disabled(!canSubmitPrompt)
        .accessibilityLabel(phase.isExecuting ? String(localized: "Queue prompt") : String(localized: "Send prompt"))
    }

    private func applyRecalledDraft(_ recalled: RecalledComposerDraft) {
        if !recalled.text.isEmpty {
            if composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                composerText = recalled.text
            } else {
                composerText = "\(recalled.text)\n\n\(composerText)"
            }
        }
        if !recalled.attachments.isEmpty {
            stagedAttachments.append(contentsOf: recalled.attachments)
        }
        isComposerFocused = true
    }
}

// MARK: - Interactive Context Inspector Sheet (Occupancy, Compaction & Cache)

private struct ContextInspectorSheet: View {
    let activeModelDisplayName: String?
    let contextUsage: ContextUsageSnapshot
    let contextSettings: ContextManagementSettings
    let cacheMetrics: SessionCacheMetrics
    let isExecuting: Bool
    var showsCompactionControls: Bool = true
    let hasCompactableHistory: Bool
    let isCompactingContext: Bool
    let onUpdateContextSettings: (ContextManagementSettings) async -> Void
    let onCompactContextNow: () async -> Bool

    @Environment(\.dismiss) private var dismiss

    private var occupancyTint: Color {
        if contextUsage.autoCompactionEnabled && contextUsage.usageRatio >= contextUsage.compactionHighWatermarkRatio {
            return .red
        }
        if contextUsage.usageRatio >= 0.60 {
            return .orange
        }
        return .accentColor
    }

    private var cacheHitRate: Double? {
        guard cacheMetrics.totalInputTokens > 0 else { return nil }
        return min(1.0, max(0.0, Double(cacheMetrics.totalCachedInputTokens) / Double(cacheMetrics.totalInputTokens)))
    }

    var body: some View {
        NavigationStack {
            List {
                occupancySection
                distributionSection
                if showsCompactionControls {
                    compactionControlsSection
                }
                cacheSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Context & Cache")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // MARK: - Occupancy Overview

    private var occupancySection: some View {
        Section {
            HStack(spacing: 16) {
                ZStack {
                    Circle()
                        .stroke(Color.secondary.opacity(0.18), lineWidth: 6)
                    Circle()
                        .trim(from: 0, to: max(contextUsage.usedTokens > 0 ? 0.03 : 0, contextUsage.usageRatio))
                        .stroke(
                            occupancyTint,
                            style: StrokeStyle(lineWidth: 6, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    Text(contextUsage.percent, format: .percent)
                        .font(.system(size: 14, weight: .bold, design: .rounded).monospacedDigit())
                }
                .frame(width: 58, height: 58)

                VStack(alignment: .leading, spacing: 4) {
                    Text("\(ContextUsageSnapshot.formatCompactTokens(contextUsage.usedTokens)) / \(ContextUsageSnapshot.formatCompactTokens(contextUsage.contextWindowTokens)) tokens")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                    Text("\(ContextUsageSnapshot.formatCompactTokens(contextUsage.remainingTokens)) tokens remaining")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if contextUsage.autoCompactionEnabled {
                        Text("Auto-compacts at \(contextUsage.compactionHighWatermarkPercent.formatted(.percent)) (\(ContextUsageSnapshot.formatCompactTokens(contextUsage.tokensUntilCompaction)) left)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        Text("Auto-compaction disabled")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.vertical, 4)

            if let modelName = activeModelDisplayName {
                LabeledContent("Active Model") {
                    Text(modelName)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } header: {
            Text("Context Window")
        }
    }

    // MARK: - Context Usage Distribution

    private var distributionSection: some View {
        Section("Context Distribution") {
            VStack(alignment: .leading, spacing: 12) {
                GeometryReader { geo in
                    let spacing: CGFloat = 1.5
                    let activeSegmentCount = contextUsage.segments.filter { $0.tokens > 0 }.count
                        + (contextUsage.remainingTokens > 0 ? 1 : 0)
                    let availableWidth = max(1, geo.size.width - CGFloat(max(0, activeSegmentCount - 1)) * spacing)
                    HStack(spacing: spacing) {
                        ForEach(contextUsage.segments) { segment in
                            if segment.tokens > 0 {
                                let width = max(3, availableWidth * segment.shareOfWindow)
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(color(for: segment.kind))
                                    .frame(width: width)
                            }
                        }
                        if contextUsage.remainingTokens > 0 {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(Color.secondary.opacity(0.14))
                        }
                    }
                }
                .frame(height: 12)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(spacing: 8) {
                    ForEach(contextUsage.segments) { segment in
                        distributionRow(
                            color: color(for: segment.kind),
                            title: title(for: segment.kind),
                            tokens: segment.tokens,
                            percent: segment.percentOfWindow
                        )
                    }
                    distributionRow(
                        color: Color.secondary.opacity(0.35),
                        title: String(localized: "Free Space"),
                        tokens: contextUsage.remainingTokens,
                        percent: max(0, (1.0 - contextUsage.usageRatio) * 100.0)
                    )
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Compaction Controls

    private var compactionControlsSection: some View {
        Section {
            Toggle(
                "Auto-Compact Context",
                isOn: Binding(
                    get: { contextSettings.autoCompactionEnabled },
                    set: { newValue in
                        var updated = contextSettings
                        updated.autoCompactionEnabled = newValue
                        Task { await onUpdateContextSettings(updated) }
                    }
                )
            )

            if contextSettings.autoCompactionEnabled {
                Picker(
                    "Compaction Threshold",
                    selection: Binding(
                        get: { contextSettings.highWatermarkPercent },
                        set: { pct in
                            var updated = contextSettings
                            updated.compactionHighWatermarkRatio = Double(pct) / 100.0
                            Task { await onUpdateContextSettings(updated) }
                        }
                    )
                ) {
                    ForEach([55, 60, 65, 70, 75, 78, 80, 85, 90], id: \.self) { pct in
                        Text(pct, format: .percent).tag(pct)
                    }
                }
            }

            Button {
                Task {
                    _ = await onCompactContextNow()
                }
            } label: {
                HStack {
                    if isCompactingContext {
                        ProgressView().controlSize(.small)
                        Text("Compacting context…")
                            .foregroundStyle(.secondary)
                    } else {
                        Label("Compact Context Now", systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                }
            }
            .disabled(isExecuting || isCompactingContext || !hasCompactableHistory)
        } header: {
            Text("Compaction")
        }
    }

    private func distributionRow(color: Color, title: String, tokens: Int, percent: Double) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
            Text(ContextUsageSnapshot.formatCompactTokens(tokens))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(String(format: "%.1f%%", percent))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 46, alignment: .trailing)
        }
    }

    private func color(for kind: ContextUsageSegment.Kind) -> Color {
        switch kind {
        case .systemAndTools: return .indigo
        case .userMessages: return .blue
        case .assistantReplies: return .teal
        case .toolActivity: return .orange
        }
    }

    private func title(for kind: ContextUsageSegment.Kind) -> String {
        switch kind {
        case .systemAndTools: return String(localized: "System & Tool Definitions")
        case .userMessages: return String(localized: "User Messages")
        case .assistantReplies: return String(localized: "Assistant Replies")
        case .toolActivity: return String(localized: "Tool Calls & Output")
        }
    }

    // MARK: - Prompt Cache Hit Rate & Totals

    private var cacheSection: some View {
        Section("Prompt Cache & Totals") {
            HStack {
                Text("Cache Hit Rate")
                Spacer()
                if let rate = cacheHitRate {
                    Text(Int((rate * 100).rounded()), format: .percent)
                        .font(.body.weight(.semibold).monospacedDigit())
                        .foregroundStyle(rate >= 0.5 ? .green : .secondary)
                } else {
                    Text("—")
                        .foregroundStyle(.tertiary)
                }
            }

            if cacheMetrics.totalSteps > 0 {
                HStack {
                    Text("KV Prefix Stability")
                    Spacer()
                    Text(verbatim: "\(Int((cacheMetrics.prefixStabilityRatio * 100).rounded()).formatted(.percent)) (\(cacheMetrics.prefixStableSteps)/\(cacheMetrics.totalSteps))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Text("Cached Input")
                Spacer()
                Text(ContextUsageSnapshot.formatCompactTokens(cacheMetrics.totalCachedInputTokens))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("Session Input")
                Spacer()
                Text(ContextUsageSnapshot.formatCompactTokens(cacheMetrics.totalInputTokens))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("Session Output")
                Spacer()
                Text(ContextUsageSnapshot.formatCompactTokens(cacheMetrics.totalOutputTokens))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("Compactions")
                Spacer()
                Text("\(cacheMetrics.compactionCount)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }
}
