import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit

/// Standalone Pure Chat conversation screen (zero agent tools, zero Linux shell/runtime).
/// Reuses the shared UIKit `ChatTranscriptCollectionView` and Liquid Glass `ChatComposerBar`.
struct PureChatDetailView: View {
    let detail: PureChatDetailProjection
    let globalStatus: AppGlobalStatusProjection
    let resolver: ResourceURLResolver
    let liveStreamChannel: LiveStreamChannel
    var composerDraftBox: ComposerDraftBox? = nil
    var audioSpeechService: BackgroundAudioSpeechService? = nil
    var mcpViewModel: MCPSettingsViewModel? = nil
    var mediaCache: ContentAddressedMediaCache? = nil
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
    let onEditMessage: (UUID, String, [AttachmentDescriptor]) async -> Bool
    let onRegenerateMessage: (UUID) async -> Bool
    let onRetryTurn: (UUID) async -> Bool
    let onContinueMessage: (UUID) async -> Bool
    let onForkMessage: (UUID) async -> Void
    let onSwitchBranch: (UUID) async -> Void
    let onSelectReasoningLevel: (ReasoningEffortLevel) async -> Void
    let onUpdateContextSettings: (ContextManagementSettings) async -> Void
    let onOpenModelPicker: () -> Void
    let onOpenProviders: () -> Void

    @State private var previewResource: ResolvedHarnessResource?
    @State private var editingMessageDraft: EditableMessageDraft?
    @State private var inspectedToolEntry: ToolExecutionDisplayItem?
    @State private var isPinnedToBottom: Bool = true
    @State private var scrollToBottomToken: Int = 0
    @State private var queueTrayOverlayHeight: CGFloat = 0
    @State private var recalledDraft: RecalledComposerDraft?

    private var hasMessages: Bool {
        !detail.timelineItems.isEmpty || detail.phase.isBusy
    }

    private var hasTopBanner: Bool {
        errorBanner != nil || (!globalStatus.isLLMConfigured && hasMessages)
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if !hasMessages {
                ScrollView {
                    emptyStateView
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
                    sessionID: SessionID(detail.summary.id.rawValue),
                    workingDirectory: "/",
                    persistedItems: detail.timelineItems,
                    phase: detail.orchestratorPhaseBridge,
                    resolver: resolver,
                    liveStreamChannel: liveStreamChannel,
                    audioSpeechService: audioSpeechService,
                    supportsBranching: true,
                    supportsCompaction: false,
                    supportsLocalLLMConfig: true,
                    additionalBottomContentInset: detail.queuedPrompts.isEmpty ? 0 : queueTrayOverlayHeight,
                    scrollToBottomToken: scrollToBottomToken,
                    onOpenResource: { resource in
                        previewResource = resource
                    },
                    onInspectTool: { inspectedToolEntry = $0 },
                    onExecuteRecoveryAction: { action, targetNodeID in
                        handleRecoveryAction(action, targetNodeID: targetNodeID)
                    },
                    onResumeTurn: {},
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
        }
        .background(ChatTheme.background)
        .safeAreaInset(edge: .top, spacing: 0) {
            if hasTopBanner {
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

                    if !globalStatus.isLLMConfigured && hasMessages {
                        HStack(spacing: 8) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.indigo)
                            Text("No API key configured for active provider")
                                .font(.system(size: 12.5))
                                .foregroundStyle(ChatTheme.primaryText)
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            Button("Configure", action: onOpenProviders)
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.indigo.opacity(0.20), lineWidth: 0.5)
                        )
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                        .padding(.bottom, 4)
                    }
                }
            }
        }
        .onChange(of: detail.queuedPrompts.isEmpty) { _, isEmpty in
            if isEmpty {
                queueTrayOverlayHeight = 0
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ChatComposerBar(
                phase: detail.orchestratorPhaseBridge,
                isRuntimeReadyForSubmit: globalStatus.isLLMConfigured,
                isLLMConfigured: globalStatus.isLLMConfigured,
                allowsAttachments: true,
                showsCompactionControls: false,
                forPureChatMCP: true,
                mcpViewModel: mcpViewModel,
                mediaCache: mediaCache,
                inputPlaceholder: String(localized: "Ask anything…"),
                activeModelDisplayName: globalStatus.activeModelDisplayName,
                activeModelSupportsVision: globalStatus.activeModelSupportsVision,
                reasoningConfig: globalStatus.activeReasoningConfig,
                contextSettings: globalStatus.contextSettings,
                contextUsage: detail.contextUsage(
                    windowTokens: globalStatus.activeContextWindowTokens,
                    settings: globalStatus.contextSettings
                ),
                cacheMetrics: detail.effectiveCacheMetrics,
                hasCompactableHistory: false,
                isCompactingContext: false,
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
                onCompactContextNow: { false },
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
        .sheet(item: $inspectedToolEntry) { entry in
            ToolExecutionDetailSheet(
                entry: entry,
                onOpenOffload: { _ in }
            )
            .presentationDetents([.medium, .large])
        }
    }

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

    private var emptyStateView: some View {
        VStack(spacing: 28) {
            VStack(spacing: 14) {
                LiquidGlassHeroEmblem(
                    systemName: "bubble.left.and.bubble.right.fill",
                    size: 72
                )

                VStack(spacing: 8) {
                    Text("Chat")
                        .font(.system(size: 24, weight: .semibold))
                        .tracking(-0.35)
                        .foregroundStyle(ChatTheme.primaryText)

                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10.5, weight: .medium))
                        Text("Pure Chat")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(ChatTheme.secondaryText)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .modifier(LiquidGlassCapsuleButtonModifier())
                }
            }

            if !globalStatus.isLLMConfigured {
                VStack(spacing: 14) {
                    Text("Connect an API Provider to Start")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(ChatTheme.secondaryText)

                    LiquidGlassGroupContainer(spacing: 10) {
                        Button(action: onOpenProviders) {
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
                if await onContinueMessage(leafID) {
                    scrollToBottomToken &+= 1
                }
            }
        case .openProviderSettings:
            onOpenProviders()
        case .switchModel:
            onOpenModelPicker()
        case .compactAndRetry, .resetACPSession:
            break
        }
    }

    private static func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}
