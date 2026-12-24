import CoreText
import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import UIKit

// MARK: - Live Status State

enum ChatLiveStatusState: Equatable, Sendable {
    case typing
    case retrying(RetryStatus)
    case stopping
    case paused(reason: String)
}

// MARK: - Flattened Transcript Display Block (1-to-1 with Pure UIKit Cells)

struct ChatDisplayBlock: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case userBubble(
            nodeID: UUID,
            text: String,
            attachments: [AttachmentDescriptor],
            branchInfo: BranchSiblingInfo?,
            isUnansweredLeaf: Bool,
            isInteractive: Bool,
            supportsBranching: Bool
        )
        case reasoningFold(
            messageID: String,
            text: String,
            durationMilliseconds: Int64?,
            isStreaming: Bool,
            isExpanded: Bool
        )
        case workRunHeader(runID: String, presentation: WorkRunPresentation)
        case workRunSummary(runID: String, presentation: WorkRunPresentation)
        case markdownRichText(text: ImmutableAttributedText, style: RichTextBlockStyle)
        case markdownCodeBlock(
            language: String?,
            code: String,
            highlightedCode: ImmutableAttributedText,
            previewKind: CodeBlockPreviewDetector.Kind?,
            baseDirectoryURL: URL?,
            isStreaming: Bool
        )
        case markdownTable(model: CompiledTableModel)
        case markdownMathBlock(latex: String, size: CGSize)
        case markdownThematicBreak
        case assistantFooter(
            messageID: String,
            nodeID: UUID?,
            fullText: String,
            modelID: String?,
            usage: TokenUsage?,
            finishReason: AssistantFinishReason?,
            isLatestOnActivePath: Bool,
            isStreaming: Bool,
            isInteractive: Bool,
            supportsBranching: Bool,
            embeddedResources: [String],
            branchInfo: BranchSiblingInfo?
        )
        case toolGroup(entries: [ToolExecutionDisplayItem])
        case centeredNotice(icon: String, tint: NoticeTint, text: String)
        case turnStatusNotice(
            noticeID: String,
            nodeID: UUID?,
            presentation: TurnNoticePresentation,
            isExpanded: Bool,
            branchInfo: BranchSiblingInfo?,
            isInteractive: Bool
        )
        case liveStatus(state: ChatLiveStatusState)
    }

    enum NoticeTint: Equatable, Sendable {
        case orange
        case secondary

        var uiColor: UIColor {
            switch self {
            case .orange: return .systemOrange
            case .secondary: return ChatTranscriptTheme.secondaryText
            }
        }
    }

    let id: String
    let messageID: String
    let topSpacing: CGFloat
    let kind: Kind

    var reuseIdentifier: String {
        switch kind {
        case .userBubble: return "UserBubbleBlockCell"
        case .reasoningFold: return "ReasoningFoldBlockCell"
        case .workRunHeader: return "WorkRunHeaderBlockCell"
        case .workRunSummary: return "WorkRunSummaryBlockCell"
        case .markdownRichText: return "MarkdownTextBlockCell"
        case .markdownCodeBlock: return "CodeBlockCell"
        case .markdownTable: return "TableBlockCell"
        case .markdownMathBlock: return "MathBlockCell"
        case .markdownThematicBreak: return "ThematicBreakBlockCell"
        case .assistantFooter: return "AssistantFooterBlockCell"
        case .toolGroup: return "ToolGroupBlockCell"
        case .centeredNotice: return "CenteredNoticeBlockCell"
        case .turnStatusNotice: return "TurnStatusNoticeBlockCell"
        case .liveStatus: return "LiveStatusBlockCell"
        }
    }
}

// MARK: - Context-Aware Spacing Grammar

enum TranscriptBlockRole: Equatable, Sendable {
    case none
    case userBubble
    case assistantProse
    case assistantFooter
    case reasoningFold
    case toolGroup
    case workRunHeader
    case workRunSummary
    case notice
    case liveStatus
}

struct TranscriptSpacingContext: Equatable, Sendable {
    var previousTurnID: UUID?
    var previousRole: TranscriptBlockRole

    static let start = TranscriptSpacingContext(previousTurnID: nil, previousRole: .none)

    func spacingBefore(role: TranscriptBlockRole, turnID: UUID?) -> CGFloat {
        guard previousRole != .none else { return 0 }
        let sameTurn: Bool = if let prev = previousTurnID, let next = turnID {
            prev == next
        } else {
            false
        }
        guard sameTurn else { return ChatTranscriptTheme.turnSpacing }

        switch (previousRole, role) {
        case (.workRunHeader, .reasoningFold),
             (.workRunHeader, .toolGroup):
            return ChatTranscriptTheme.workRunHeaderToStepSpacing
        case (.reasoningFold, .toolGroup):
            return ChatTranscriptTheme.reasoningToToolSpacing
        case (.toolGroup, .toolGroup):
            return ChatTranscriptTheme.consecutiveToolGroupSpacing
        case (.toolGroup, .reasoningFold),
             (.reasoningFold, .reasoningFold):
            return ChatTranscriptTheme.workRunStepSpacing
        case (.reasoningFold, .liveStatus),
             (.toolGroup, .liveStatus),
             (.workRunHeader, .liveStatus):
            return ChatTranscriptTheme.intraTurnLiveStatusSpacing
        case (.assistantProse, .reasoningFold),
             (.assistantProse, .toolGroup),
             (.assistantProse, .workRunHeader),
             (.assistantProse, .workRunSummary),
             (.toolGroup, .assistantProse),
             (.reasoningFold, .assistantProse),
             (.workRunSummary, .assistantProse),
             (.workRunSummary, .liveStatus),
             (.assistantFooter, .workRunHeader),
             (.assistantFooter, .workRunSummary),
             (.assistantFooter, .toolGroup),
             (.assistantFooter, .reasoningFold):
            return ChatTranscriptTheme.intraTurnPhaseSpacing
        default:
            return ChatTranscriptTheme.turnSpacing
        }
    }
}

// MARK: - Flattened Block Builder

enum ChatTimelineBlockBuilder {
    /// Sequence-aware builder enforcing the Gestalt asymmetric spacing grammar across an entire
    /// transcript and returning trailing context for seamless streaming/live-status parity.
    static func buildSequence(
        items: [ConversationTimelineItem],
        compiledMarkdownByID: [String: [CompiledMarkdownBlock]],
        baseDirectoryURL: URL?,
        canRetry: Bool,
        supportsBranching: Bool = true,
        supportsCompaction: Bool = true,
        supportsLocalLLMConfig: Bool = true,
        expandedReasoningIDs: Set<String> = [],
        expandedErrorNoticeIDs: Set<String> = [],
        workRunExpansionOverrides: [String: Bool] = [:],
        activeTurnID: UUID? = nil,
        streamingToolStates: [String: ToolExecutionState] = [:]
    ) -> (
        blocks: [ChatDisplayBlock],
        trailingContext: TranscriptSpacingContext,
        isTrailingActiveRunCollapsed: Bool
    ) {
        var result: [ChatDisplayBlock] = []
        result.reserveCapacity(items.count * 2)
        var ctx = TranscriptSpacingContext.start
        var isTrailingActiveRunCollapsed = false

        for (index, item) in items.enumerated() {
            let isLast = (index == items.count - 1)
            var itemTrailingRunCollapsed = false
            let itemBlocks = blocks(
                for: item,
                compiledMarkdown: compiledMarkdownByID[item.id] ?? [],
                baseDirectoryURL: baseDirectoryURL,
                canRetry: canRetry,
                supportsBranching: supportsBranching,
                supportsCompaction: supportsCompaction,
                supportsLocalLLMConfig: supportsLocalLLMConfig,
                isReasoningExpanded: expandedReasoningIDs.contains(item.id),
                expandedReasoningIDs: expandedReasoningIDs,
                isErrorDetailExpanded: expandedErrorNoticeIDs.contains(item.id),
                workRunExpansionOverrides: workRunExpansionOverrides,
                activeTurnID: activeTurnID,
                isFirstInTranscript: index == 0,
                isLastInTranscript: isLast,
                streamingToolStates: streamingToolStates,
                spacingContext: &ctx,
                isActiveRunCollapsed: &itemTrailingRunCollapsed
            )
            result.append(contentsOf: itemBlocks)
            if isLast {
                isTrailingActiveRunCollapsed = itemTrailingRunCollapsed
            }
        }
        return (result, ctx, isTrailingActiveRunCollapsed)
    }

    static func blocks(
        for item: ConversationTimelineItem,
        compiledMarkdown: [CompiledMarkdownBlock],
        baseDirectoryURL: URL?,
        canRetry: Bool,
        supportsBranching: Bool = true,
        supportsCompaction: Bool = true,
        supportsLocalLLMConfig: Bool = true,
        isReasoningExpanded: Bool,
        expandedReasoningIDs: Set<String> = [],
        isErrorDetailExpanded: Bool = false,
        workRunExpansionOverrides: [String: Bool] = [:],
        activeTurnID: UUID? = nil,
        isFirstInTranscript: Bool,
        isLastInTranscript: Bool = false,
        streamingToolStates: [String: ToolExecutionState] = [:],
        previousContext: TranscriptSpacingContext = .start
    ) -> [ChatDisplayBlock] {
        var ctx = isFirstInTranscript ? .start : previousContext
        var ignoredCollapsed = false
        return blocks(
            for: item,
            compiledMarkdown: compiledMarkdown,
            baseDirectoryURL: baseDirectoryURL,
            canRetry: canRetry,
            supportsBranching: supportsBranching,
            supportsCompaction: supportsCompaction,
            supportsLocalLLMConfig: supportsLocalLLMConfig,
            isReasoningExpanded: isReasoningExpanded,
            expandedReasoningIDs: expandedReasoningIDs,
            isErrorDetailExpanded: isErrorDetailExpanded,
            workRunExpansionOverrides: workRunExpansionOverrides,
            activeTurnID: activeTurnID,
            isFirstInTranscript: isFirstInTranscript,
            isLastInTranscript: isLastInTranscript,
            streamingToolStates: streamingToolStates,
            spacingContext: &ctx,
            isActiveRunCollapsed: &ignoredCollapsed
        )
    }

    private static func blocks(
        for item: ConversationTimelineItem,
        compiledMarkdown: [CompiledMarkdownBlock],
        baseDirectoryURL: URL?,
        canRetry: Bool,
        supportsBranching: Bool,
        supportsCompaction: Bool,
        supportsLocalLLMConfig: Bool,
        isReasoningExpanded: Bool,
        expandedReasoningIDs: Set<String>,
        isErrorDetailExpanded: Bool,
        workRunExpansionOverrides: [String: Bool],
        activeTurnID: UUID?,
        isFirstInTranscript: Bool,
        isLastInTranscript: Bool,
        streamingToolStates: [String: ToolExecutionState],
        spacingContext: inout TranscriptSpacingContext,
        isActiveRunCollapsed: inout Bool
    ) -> [ChatDisplayBlock] {
        let turnGap: CGFloat = isFirstInTranscript ? 0 : ChatTranscriptTheme.turnSpacing
        let itemID = item.id

        switch item {
        case .userMessage(let nodeID, _, let turnID, _, let text, let attachments, let branchInfo, let isUnansweredLeaf):
            let gap = isFirstInTranscript ? 0 : spacingContext.spacingBefore(role: .userBubble, turnID: turnID)
            spacingContext = TranscriptSpacingContext(previousTurnID: turnID, previousRole: .userBubble)
            return [
                ChatDisplayBlock(
                    id: "\(itemID)-user",
                    messageID: itemID,
                    topSpacing: gap,
                    kind: .userBubble(
                        nodeID: nodeID,
                        text: text,
                        attachments: attachments,
                        branchInfo: supportsBranching ? branchInfo : nil,
                        isUnansweredLeaf: isUnansweredLeaf,
                        isInteractive: canRetry,
                        supportsBranching: supportsBranching
                    )
                )
            ]

        case .assistantMessage(
            let id,
            let nodeID,
            _,
            let turnID,
            _,
            let text,
            let reasoning,
            let reasoningDurationMS,
            let toolCalls,
            let usage,
            let modelID,
            let finishReason,
            let isStreaming,
            let embeddedResources,
            let branchInfo,
            let isIntermediateTurnStep
        ):
            var result: [ChatDisplayBlock] = []
            var isFirstBlockOfItem = true

            func nextSpacing(for role: TranscriptBlockRole, intraSpacing: CGFloat) -> CGFloat {
                if isFirstBlockOfItem {
                    isFirstBlockOfItem = false
                    if isFirstInTranscript { return 0 }
                    return spacingContext.spacingBefore(role: role, turnID: turnID)
                }
                return intraSpacing
            }

            if let reasoning, !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let isActivelyReasoning = isStreaming && text.isEmpty && toolCalls.isEmpty
                result.append(
                    ChatDisplayBlock(
                        id: "\(id)-reasoning",
                        messageID: id,
                        topSpacing: nextSpacing(for: .reasoningFold, intraSpacing: 0),
                        kind: .reasoningFold(
                            messageID: id,
                            text: reasoning,
                            durationMilliseconds: reasoningDurationMS,
                            isStreaming: isActivelyReasoning,
                            isExpanded: isReasoningExpanded
                        )
                    )
                )
                spacingContext = TranscriptSpacingContext(previousTurnID: turnID, previousRole: .reasoningFold)
            }

            for mdBlock in compiledMarkdown {
                let intra: CGFloat
                switch mdBlock {
                case .richText(_, _, let style):
                    switch style {
                    case .heading(let level):
                        intra = level <= 2
                            ? ChatTranscriptTheme.intraHeadingTopSpacing
                            : ChatTranscriptTheme.intraSubheadingTopSpacing
                    case .listItem:
                        intra = ChatTranscriptTheme.intraListSpacing
                    case .paragraph, .blockQuote:
                        intra = ChatTranscriptTheme.intraParagraphSpacing
                    }
                case .codeBlock, .table, .mathBlock:
                    intra = ChatTranscriptTheme.intraCardSpacing
                case .thematicBreak:
                    intra = 12
                }

                let gap = nextSpacing(for: .assistantProse, intraSpacing: intra)
                switch mdBlock {
                case .richText(let blockID, let attr, let style):
                    result.append(
                        ChatDisplayBlock(
                            id: blockID,
                            messageID: id,
                            topSpacing: gap,
                            kind: .markdownRichText(text: attr, style: style)
                        )
                    )
                case .codeBlock(let blockID, let language, let code, let highlighted, let previewKind):
                    result.append(
                        ChatDisplayBlock(
                            id: blockID,
                            messageID: id,
                            topSpacing: gap,
                            kind: .markdownCodeBlock(
                                language: language,
                                code: code,
                                highlightedCode: highlighted,
                                previewKind: isStreaming ? nil : previewKind,
                                baseDirectoryURL: baseDirectoryURL,
                                isStreaming: isStreaming
                            )
                        )
                    )
                case .table(let blockID, let model):
                    result.append(
                        ChatDisplayBlock(
                            id: blockID,
                            messageID: id,
                            topSpacing: gap,
                            kind: .markdownTable(model: model)
                        )
                    )
                case .mathBlock(let blockID, let latex, let size):
                    result.append(
                        ChatDisplayBlock(
                            id: blockID,
                            messageID: id,
                            topSpacing: gap,
                            kind: .markdownMathBlock(latex: latex, size: size)
                        )
                    )
                case .thematicBreak(let blockID):
                    result.append(
                        ChatDisplayBlock(
                            id: blockID,
                            messageID: id,
                            topSpacing: gap,
                            kind: .markdownThematicBreak
                        )
                    )
                }
                spacingContext = TranscriptSpacingContext(previousTurnID: turnID, previousRole: .assistantProse)
            }

            if isStreaming && !toolCalls.isEmpty {
                let streamingEntries = toolCalls.map { call in
                    ToolExecutionDisplayItem(
                        callID: call.callID,
                        toolName: call.toolName,
                        argumentsJSON: call.argumentsJSON,
                        state: streamingToolStates[call.callID] ?? .queued
                    )
                }
                let intraGap: CGFloat = spacingContext.previousRole == .reasoningFold
                    ? ChatTranscriptTheme.reasoningToToolSpacing
                    : ChatTranscriptTheme.intraCardSpacing
                result.append(
                    ChatDisplayBlock(
                        id: "\(id)-tools",
                        messageID: id,
                        topSpacing: nextSpacing(for: .toolGroup, intraSpacing: intraGap),
                        kind: .toolGroup(entries: streamingEntries)
                    )
                )
                spacingContext = TranscriptSpacingContext(previousTurnID: turnID, previousRole: .toolGroup)
            }

            let effectiveBranchInfo = supportsBranching ? branchInfo : nil
            let showPulseDot = isStreaming && toolCalls.isEmpty && (!text.isEmpty || (reasoning ?? "").isEmpty)
            let showCompletedFooter: Bool = if isStreaming {
                false
            } else if isIntermediateTurnStep {
                effectiveBranchInfo != nil
            } else {
                !text.isEmpty || effectiveBranchInfo != nil
            }
            let showEmbedded = !embeddedResources.isEmpty

            if showPulseDot || showCompletedFooter || showEmbedded {
                result.append(
                    ChatDisplayBlock(
                        id: "\(id)-footer",
                        messageID: id,
                        topSpacing: nextSpacing(for: .assistantFooter, intraSpacing: ChatTranscriptTheme.intraFooterSpacing),
                        kind: .assistantFooter(
                            messageID: id,
                            nodeID: nodeID,
                            fullText: text,
                            modelID: modelID,
                            usage: usage,
                            finishReason: finishReason,
                            isLatestOnActivePath: isLastInTranscript,
                            isStreaming: isStreaming,
                            isInteractive: canRetry,
                            supportsBranching: supportsBranching,
                            embeddedResources: embeddedResources,
                            branchInfo: effectiveBranchInfo
                        )
                    )
                )
                spacingContext = TranscriptSpacingContext(previousTurnID: turnID, previousRole: .assistantFooter)
            }

            return result

        case .agentWorkRun(let runID, let turnID, _, _, let steps, let hasFollowingAssistantText):
            guard !steps.isEmpty else { return [] }
            let hasRunningTool = steps.contains { $0.toolEntries.contains(where: \.isRunning) }
            let isActive = (activeTurnID != nil && turnID == activeTurnID) || hasRunningTool
            let resolved = WorkRunPresentation.resolve(
                runID: runID,
                steps: steps,
                hasFollowingAssistantText: hasFollowingAssistantText,
                isActive: isActive,
                overrides: workRunExpansionOverrides
            )
            let collapsible = resolved.isCollapsible
            let isExpanded = resolved.isExpanded
            let presentation = resolved.presentation
            if isActive && collapsible && !isExpanded {
                isActiveRunCollapsed = true
            }

            if collapsible && !isExpanded {
                let gap = isFirstInTranscript ? 0 : spacingContext.spacingBefore(role: .workRunSummary, turnID: turnID)
                spacingContext = TranscriptSpacingContext(previousTurnID: turnID, previousRole: .workRunSummary)
                return [
                    ChatDisplayBlock(
                        id: "\(runID)-summary",
                        messageID: runID,
                        topSpacing: gap,
                        kind: .workRunSummary(runID: runID, presentation: presentation)
                    )
                ]
            }

            var result: [ChatDisplayBlock] = []
            if collapsible {
                let headerGap = isFirstInTranscript ? 0 : spacingContext.spacingBefore(role: .workRunHeader, turnID: turnID)
                result.append(
                    ChatDisplayBlock(
                        id: "\(runID)-header",
                        messageID: runID,
                        topSpacing: headerGap,
                        kind: .workRunHeader(runID: runID, presentation: presentation)
                    )
                )
                spacingContext = TranscriptSpacingContext(previousTurnID: turnID, previousRole: .workRunHeader)
            }

            for step in steps {
                let trimmedReasoning = (step.reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let reasoning = step.reasoning, !trimmedReasoning.isEmpty {
                    let gap = (result.isEmpty && isFirstInTranscript)
                        ? 0
                        : spacingContext.spacingBefore(role: .reasoningFold, turnID: turnID)
                    result.append(
                        ChatDisplayBlock(
                            id: "\(step.id)-reasoning",
                            messageID: step.id,
                            topSpacing: gap,
                            kind: .reasoningFold(
                                messageID: step.id,
                                text: reasoning,
                                durationMilliseconds: step.reasoningDurationMilliseconds,
                                isStreaming: false,
                                isExpanded: expandedReasoningIDs.contains(step.id)
                            )
                        )
                    )
                    spacingContext = TranscriptSpacingContext(previousTurnID: turnID, previousRole: .reasoningFold)
                }

                if !step.toolEntries.isEmpty {
                    let gap = (result.isEmpty && isFirstInTranscript)
                        ? 0
                        : spacingContext.spacingBefore(role: .toolGroup, turnID: turnID)
                    result.append(
                        ChatDisplayBlock(
                            id: "\(step.id)-tools",
                            messageID: step.id,
                            topSpacing: gap,
                            kind: .toolGroup(entries: step.toolEntries)
                        )
                    )
                    spacingContext = TranscriptSpacingContext(previousTurnID: turnID, previousRole: .toolGroup)
                }
            }

            return result

        case .compactionMarker(_, _, let event):
            spacingContext = TranscriptSpacingContext(previousTurnID: nil, previousRole: .notice)
            return [
                ChatDisplayBlock(
                    id: "\(itemID)-compaction",
                    messageID: itemID,
                    topSpacing: turnGap,
                    kind: .centeredNotice(
                        icon: "arrow.down.right.and.arrow.up.left",
                        tint: .secondary,
                        text: String(localized: "Context compacted · \(event.estimatedTokensBefore) → \(event.estimatedTokensAfter) tokens")
                    )
                )
            ]

        case .runtimeSwitchMarker(_, _, let event):
            spacingContext = TranscriptSpacingContext(previousTurnID: nil, previousRole: .notice)
            return [
                ChatDisplayBlock(
                    id: "\(itemID)-runtime",
                    messageID: itemID,
                    topSpacing: turnGap,
                    kind: .centeredNotice(
                        icon: "cpu",
                        tint: .secondary,
                        text: String(localized: "Switched runtime to \(event.descriptor.displayName)")
                    )
                )
            ]

        case .turnStatusNotice(
            let nodeID,
            _,
            _,
            let kind,
            let isLatestOnActivePath,
            let hasPartialAssistantOutput,
            let branchInfo
        ):
            let presentation = TurnNoticePresentation.build(
                kind: kind,
                isLatestOnActivePath: isLatestOnActivePath,
                hasPartialAssistantOutput: hasPartialAssistantOutput,
                isInteractive: canRetry,
                supportsCompaction: supportsCompaction,
                supportsLocalLLMConfig: supportsLocalLLMConfig
            )
            let noticeTopGap: CGFloat = (presentation.style == .cancelled && hasPartialAssistantOutput)
                ? 10
                : turnGap
            spacingContext = TranscriptSpacingContext(previousTurnID: nil, previousRole: .notice)
            return [
                ChatDisplayBlock(
                    id: "\(itemID)-status",
                    messageID: itemID,
                    topSpacing: noticeTopGap,
                    kind: .turnStatusNotice(
                        noticeID: itemID,
                        nodeID: nodeID,
                        presentation: presentation,
                        isExpanded: isErrorDetailExpanded,
                        branchInfo: supportsBranching ? branchInfo : nil,
                        isInteractive: canRetry
                    )
                )
            ]
        }
    }
}

// MARK: - Deterministic Synchronous Block Height Calculator & Cache

enum ChatBlockMetrics {
    // User Bubble
    static let userBubbleMinLeading: CGFloat = 52
    static let userBubbleHPad: CGFloat = 16
    static let userBubbleVPad: CGFloat = 11
    static let attachmentStripHeight: CGFloat = 68
    static let attachmentStripSpacing: CGFloat = 8
    static let branchStepperHeight: CGFloat = 28
    static let branchStepperTopSpacing: CGFloat = 6

    // List & Quote Insets
    static let quoteBarWidth: CGFloat = 3.0
    static let quoteTextLeading: CGFloat = 14
    static let listIndentStep: CGFloat = 20
    static let listMarkerWidth: CGFloat = 24

    // Code Block
    static let codeHeaderHeight: CGFloat = 38
    static let codeDividerHeight: CGFloat = 0.5
    static let codeContentPadding: CGFloat = 16

    // Math Block
    static let mathVerticalPadding: CGFloat = 18
    static let mathHorizontalPadding: CGFloat = 18

    // Reasoning Fold (Borderless Editorial Disclosure)
    static let reasoningHeaderHeight: CGFloat = 28
    static let reasoningPreviewHeight: CGFloat = 19
    static let reasoningBodyLeadingInset: CGFloat = 0

    // Work Run Header & Collapsed Liquid Glass Summary Capsule
    static let workRunHeaderHeight: CGFloat = 28
    static let workRunSummaryHeight: CGFloat = 40

    // Tool Capsules (Full-Width Liquid Glass Pills matching message column width)
    static let toolCapsuleHeight: CGFloat = 40
    static let subagentCapsuleHeight: CGFloat = 54
    static let toolCapsuleSpacing: CGFloat = 8

    static func rowHeight(for entry: ToolExecutionDisplayItem) -> CGFloat {
        entry.toolName == SubagentTool.toolName ? subagentCapsuleHeight : toolCapsuleHeight
    }

    // Centered Notice
    static let centeredNoticeHeight: CGFloat = 28

    // Assistant Footer
    static let footerActionRowHeight: CGFloat = 36
    static let footerRowSpacing: CGFloat = 4
    static let footerSingleRowMinWidth: CGFloat = 560
    static let footerCompletedHeight: CGFloat = footerActionRowHeight
    static let footerPulseHeight: CGFloat = 18

    static func hasAssistantTelemetry(modelID: String?, usage: TokenUsage?) -> Bool {
        if let modelID, !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if let usage, usage.inputTokens > 0 || usage.outputTokens > 0 {
            return true
        }
        return false
    }

    // Live Status
    static let liveTypingHeight: CGFloat = 28
    static let livePausedHeight: CGFloat = 52
}

enum ChatBlockHeightCalculator {
    @MainActor
    static func height(
        for block: ChatDisplayBlock,
        contentWidth: CGFloat,
        tableLayoutCache: ChatBlockLayoutCache? = nil
    ) -> CGFloat {
        let width = max(120, contentWidth)

        switch block.kind {
        case .userBubble(_, let text, let attachments, let branchInfo, _, _, _):
            var total: CGFloat = 0
            if !attachments.isEmpty {
                total += ChatBlockMetrics.attachmentStripHeight
                if !text.isEmpty {
                    total += ChatBlockMetrics.attachmentStripSpacing
                }
            }
            if !text.isEmpty {
                let maxBubbleWidth = max(80, width - ChatBlockMetrics.userBubbleMinLeading)
                let maxTextWidth = max(40, maxBubbleWidth - ChatBlockMetrics.userBubbleHPad * 2)
                let attr = userBubbleAttributedText(text)
                let textHeight = CoreTextMeasure.height(for: attr, width: maxTextWidth)
                total += ceil(textHeight) + ChatBlockMetrics.userBubbleVPad * 2 + 2
            }
            if branchInfo != nil {
                total += ChatBlockMetrics.branchStepperTopSpacing + ChatBlockMetrics.branchStepperHeight
            }
            return max(24, ceil(total))

        case .reasoningFold(_, let text, _, let isStreaming, let isExpanded):
            var h = ChatBlockMetrics.reasoningHeaderHeight
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isStreaming && !isExpanded && !trimmed.isEmpty {
                h += 4 + ChatBlockMetrics.reasoningPreviewHeight + 2
            } else if isExpanded && !trimmed.isEmpty {
                let innerWidth = max(60, width - ChatBlockMetrics.reasoningBodyLeadingInset)
                let attr = reasoningBodyAttributedText(text)
                let bodyH = CoreTextMeasure.height(for: attr, width: innerWidth)
                h += 8 + ceil(bodyH) + 6
            }
            return ceil(h)

        case .workRunHeader:
            return ChatBlockMetrics.workRunHeaderHeight

        case .workRunSummary:
            return ChatBlockMetrics.workRunSummaryHeight

        case .markdownRichText(let text, let style):
            let leadingInset = richTextLeadingInset(for: style)
            let verticalPad: CGFloat = {
                if case .blockQuote = style { return 4 }
                return 0
            }()
            let textWidth = max(60, width - leadingInset)
            let textHeight = CoreTextMeasure.height(for: text.storage, width: textWidth)
            return max(18, ceil(textHeight) + verticalPad + 2)

        case .markdownCodeBlock(_, _, let highlightedCode, _, _, _):
            let codeHeight = CoreTextMeasure.height(for: highlightedCode.storage, width: 100_000)
            let bodyHeight = max(20, ceil(codeHeight)) + ChatBlockMetrics.codeContentPadding * 2 + 2
            return ceil(ChatBlockMetrics.codeHeaderHeight + ChatBlockMetrics.codeDividerHeight + bodyHeight)

        case .markdownTable(let model):
            let planned = tableLayoutCache?.tableLayout(for: block.id, model: model, containerWidth: width)
                ?? TableColumnPlanner.plan(for: model, containerWidth: width)
            return planned.totalHeight

        case .markdownMathBlock(_, let size):
            return max(44, ceil(size.height) + ChatBlockMetrics.mathVerticalPadding * 2)

        case .markdownThematicBreak:
            return 22

        case .assistantFooter(_, _, let fullText, let modelID, let usage, let finishReason, let isLatestOnActivePath, let isStreaming, let isInteractive, _, let embeddedResources, let branchInfo):
            var total: CGFloat = 0
            if isStreaming {
                total += ChatBlockMetrics.footerPulseHeight
            }
            if !embeddedResources.isEmpty {
                if total > 0 { total += 8 }
                total += ChatBlockMetrics.attachmentStripHeight
            }
            if !isStreaming && finishReason == .maxTokens && isLatestOnActivePath && isInteractive {
                if total > 0 { total += 8 }
                total += 34
            }
            if !isStreaming && (!fullText.isEmpty || branchInfo != nil) {
                if total > 0 { total += 8 }
                total += footerCompletedHeight(modelID: modelID, usage: usage, contentWidth: width)
            }
            return max(14, ceil(total))

        case .toolGroup(let entries):
            if entries.isEmpty {
                return ChatBlockMetrics.toolCapsuleHeight
            }
            let rowsHeight = entries.reduce(CGFloat(0)) { partial, entry in
                partial + ChatBlockMetrics.rowHeight(for: entry)
            }
            let gapsHeight = CGFloat(max(0, entries.count - 1)) * ChatBlockMetrics.toolCapsuleSpacing
            return ceil(rowsHeight + gapsHeight)

        case .centeredNotice:
            return ChatBlockMetrics.centeredNoticeHeight

        case .turnStatusNotice(_, _, let presentation, let isExpanded, let branchInfo, _):
            let stepperExtra: CGFloat = (branchInfo != nil)
                ? (ChatBlockMetrics.branchStepperTopSpacing + ChatBlockMetrics.branchStepperHeight)
                : 0
            if presentation.style == .cancelled {
                return ceil(40 + stepperExtra)
            }
            let textWidth = max(80, width - 41 - 14)
            let titleH = CoreTextMeasure.height(
                for: NSAttributedString(
                    string: presentation.title,
                    attributes: [.font: UIFont.systemFont(ofSize: 14, weight: .semibold)]
                ),
                width: textWidth
            )
            var h: CGFloat = 14 + max(18, ceil(titleH))
            if !presentation.summary.isEmpty {
                let summaryH = CoreTextMeasure.height(
                    for: NSAttributedString(
                        string: presentation.summary,
                        attributes: [.font: UIFont.systemFont(ofSize: 13)]
                    ),
                    width: textWidth
                )
                h += 4 + max(16, ceil(summaryH))
            }
            if isExpanded, let diag = presentation.diagnosticDetail, !diag.isEmpty {
                let diagWidth = max(60, width - 28 - 36)
                let diagH = CoreTextMeasure.height(
                    for: NSAttributedString(
                        string: diag,
                        attributes: [.font: UIFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)]
                    ),
                    width: diagWidth
                )
                h += 10 + ceil(diagH) + 18
            }
            let hasActionRow = presentation.primaryAction != nil
                || presentation.secondaryAction != nil
                || presentation.diagnosticDetail != nil
            if hasActionRow {
                h += 12 + 28
            }
            h += 14
            return max(54, ceil(h + stepperExtra))

        case .liveStatus(let state):
            switch state {
            case .typing, .retrying, .stopping: return ChatBlockMetrics.liveTypingHeight
            case .paused: return ChatBlockMetrics.livePausedHeight
            }
        }
    }

    static func richTextLeadingInset(for style: RichTextBlockStyle) -> CGFloat {
        switch style {
        case .paragraph, .heading:
            return 0
        case .listItem(let indentLevel, _):
            return CGFloat(indentLevel) * ChatBlockMetrics.listIndentStep + ChatBlockMetrics.listMarkerWidth
        case .blockQuote(let depth):
            let clamped = max(1, min(depth, 4))
            return CGFloat(clamped) * (ChatBlockMetrics.quoteBarWidth + ChatBlockMetrics.quoteTextLeading)
        }
    }

    static func userBubbleAttributedText(_ text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3.0
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: text,
            attributes: [
                .font: UIFont.systemFont(ofSize: ChatTranscriptTheme.bodyFontSize, weight: .regular),
                .foregroundColor: ChatTranscriptTheme.userBubbleText,
                .paragraphStyle: paragraph,
            ]
        )
    }

    static func reasoningBodyAttributedText(_ text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4.0
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: text,
            attributes: [
                .font: UIFont.systemFont(ofSize: 13.8, weight: .regular),
                .foregroundColor: ChatTranscriptTheme.secondaryText,
                .paragraphStyle: paragraph,
            ]
        )
    }

    static func compactModelName(for rawModelID: String) -> String {
        let trimmed = rawModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slash = trimmed.lastIndex(of: "/") {
            let tail = String(trimmed[trimmed.index(after: slash)...])
            if !tail.isEmpty {
                return tail
            }
        }
        return trimmed
    }

    static func assistantTelemetryAttributedText(
        modelID: String?,
        usage: TokenUsage?,
        alignment: NSTextAlignment = .natural
    ) -> NSAttributedString? {
        let trimmedModel = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validModel = (trimmedModel?.isEmpty == false) ? trimmedModel : nil
        let validUsage: TokenUsage? = {
            guard let usage, usage.inputTokens > 0 || usage.outputTokens > 0 else { return nil }
            return usage
        }()
        guard validModel != nil || validUsage != nil else { return nil }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.5
        paragraph.alignment = alignment
        paragraph.lineBreakMode = alignment == .right ? .byTruncatingMiddle : .byWordWrapping

        let result = NSMutableAttributedString()
        let modelAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 13.0, weight: .medium),
            .foregroundColor: ChatTranscriptTheme.footerMetaPrimaryText,
            .paragraphStyle: paragraph,
        ]
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 13.0, weight: .regular),
            .foregroundColor: ChatTranscriptTheme.footerMetaSeparator,
            .paragraphStyle: paragraph,
        ]
        let arrowAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: ChatTranscriptTheme.tertiaryText,
            .paragraphStyle: paragraph,
        ]
        let metricAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: ChatTranscriptTheme.footerMetaSecondaryText,
            .paragraphStyle: paragraph,
        ]

        if let validModel {
            result.append(NSAttributedString(string: compactModelName(for: validModel), attributes: modelAttrs))
        }

        if let validUsage {
            if result.length > 0 {
                result.append(NSAttributedString(string: " · ", attributes: sepAttrs))
            }
            let inStr = ContextUsageSnapshot.formatCompactTokens(validUsage.inputTokens)
            let outStr = ContextUsageSnapshot.formatCompactTokens(validUsage.outputTokens)
            result.append(NSAttributedString(string: "↑", attributes: arrowAttrs))
            result.append(NSAttributedString(string: inStr, attributes: metricAttrs))
            result.append(NSAttributedString(string: "  ", attributes: metricAttrs))
            result.append(NSAttributedString(string: "↓", attributes: arrowAttrs))
            result.append(NSAttributedString(string: outStr, attributes: metricAttrs))

            if validUsage.cachedInputTokens > 0 && validUsage.inputTokens > 0 {
                let ratio = Double(min(validUsage.cachedInputTokens, validUsage.inputTokens)) / Double(validUsage.inputTokens)
                let pct = Int((ratio * 100).rounded())
                if pct > 0 {
                    let pctText = "\(pct)%"
                    result.append(NSAttributedString(string: " · ", attributes: sepAttrs))
                    result.append(NSAttributedString(string: String(localized: "\(pctText) cached"), attributes: metricAttrs))
                }
            }
        }

        return result
    }

    static func footerCompletedHeight(
        modelID: String?,
        usage: TokenUsage?,
        contentWidth: CGFloat
    ) -> CGFloat {
        guard let attr = assistantTelemetryAttributedText(modelID: modelID, usage: usage) else {
            return ChatBlockMetrics.footerActionRowHeight
        }
        if contentWidth >= ChatBlockMetrics.footerSingleRowMinWidth {
            return ChatBlockMetrics.footerActionRowHeight
        }
        let textHeight = ceil(CoreTextMeasure.height(for: attr, width: max(80, contentWidth)))
        return ChatBlockMetrics.footerActionRowHeight + ChatBlockMetrics.footerRowSpacing + max(18, textHeight)
    }
}

// MARK: - Width-Scoped Layout & Table Height Cache

@MainActor
final class ChatBlockLayoutCache {
    private var cachedWidth: CGFloat = 0
    private var heightsByBlockID: [String: (fingerprint: Int, height: CGFloat)] = [:]
    private var tableLayoutsByBlockID: [String: (fingerprint: Int, layout: PlannedTableLayout)] = [:]

    func invalidateIfWidthChanged(_ width: CGFloat) {
        let rounded = width.rounded(.toNearestOrAwayFromZero)
        guard abs(rounded - cachedWidth) >= 0.5 else { return }
        cachedWidth = rounded
        heightsByBlockID.removeAll(keepingCapacity: true)
        tableLayoutsByBlockID.removeAll(keepingCapacity: true)
    }

    func invalidateBlock(_ blockID: String) {
        heightsByBlockID.removeValue(forKey: blockID)
        tableLayoutsByBlockID.removeValue(forKey: blockID)
    }

    func invalidateAll() {
        heightsByBlockID.removeAll(keepingCapacity: true)
        tableLayoutsByBlockID.removeAll(keepingCapacity: true)
    }

    func height(for block: ChatDisplayBlock, contentWidth: CGFloat) -> CGFloat {
        invalidateIfWidthChanged(contentWidth)
        let fp = fingerprint(for: block)
        if let entry = heightsByBlockID[block.id], entry.fingerprint == fp {
            return entry.height
        }
        let computed = ChatBlockHeightCalculator.height(
            for: block,
            contentWidth: contentWidth,
            tableLayoutCache: self
        )
        heightsByBlockID[block.id] = (fp, computed)
        return computed
    }

    func tableLayout(
        for blockID: String,
        model: CompiledTableModel,
        containerWidth: CGFloat
    ) -> PlannedTableLayout {
        invalidateIfWidthChanged(containerWidth)
        var hasher = Hasher()
        hasher.combine(model.columnCount)
        hasher.combine(model.rowCount)
        for cell in model.headerCells {
            hasher.combine(cell.string)
        }
        for row in model.bodyRows {
            for cell in row {
                hasher.combine(cell.string)
            }
        }
        let fp = hasher.finalize()
        if let cached = tableLayoutsByBlockID[blockID], cached.fingerprint == fp {
            return cached.layout
        }
        let planned = TableColumnPlanner.plan(for: model, containerWidth: containerWidth)
        tableLayoutsByBlockID[blockID] = (fp, planned)
        return planned
    }

    private func fingerprint(for block: ChatDisplayBlock) -> Int {
        var hasher = Hasher()
        switch block.kind {
        case .userBubble(_, let text, let attachments, let branchInfo, _, _, _):
            hasher.combine(0)
            hasher.combine(text)
            hasher.combine(attachments)
            hasher.combine(branchInfo != nil)
        case .reasoningFold(_, let text, let durationMS, let isStreaming, let isExpanded):
            hasher.combine(1)
            hasher.combine(text.count)
            hasher.combine(durationMS)
            hasher.combine(isStreaming)
            hasher.combine(isExpanded)
        case .workRunHeader(_, let presentation):
            hasher.combine(13)
            hasher.combine(presentation.title)
            hasher.combine(presentation.durationText)
            hasher.combine(presentation.isActive)
            hasher.combine(presentation.isExpanded)
        case .workRunSummary(_, let presentation):
            hasher.combine(14)
            hasher.combine(presentation.title)
            hasher.combine(presentation.breakdown)
            hasher.combine(presentation.durationText)
            hasher.combine(presentation.errorCount)
            hasher.combine(presentation.isActive)
        case .markdownRichText(let text, let style):
            hasher.combine(2)
            hasher.combine(text.length)
            hasher.combine(text.string)
            switch style {
            case .paragraph: hasher.combine(0)
            case .heading(let l): hasher.combine(1); hasher.combine(l)
            case .listItem(let d, let m): hasher.combine(2); hasher.combine(d); hasher.combine(m)
            case .blockQuote(let d): hasher.combine(3); hasher.combine(d)
            }
        case .markdownCodeBlock(let lang, let code, _, let previewKind, _, let isStreaming):
            hasher.combine(3)
            hasher.combine(lang)
            hasher.combine(code.count)
            hasher.combine(previewKind?.rawValue)
            hasher.combine(isStreaming)
        case .markdownTable(let model):
            hasher.combine(4)
            hasher.combine(model.columnCount)
            hasher.combine(model.rowCount)
            hasher.combine(model.headerCells.map(\.string))
            hasher.combine(model.bodyRows.last?.map(\.string))
        case .markdownMathBlock(let latex, let size):
            hasher.combine(5)
            hasher.combine(latex)
            hasher.combine(Int(size.height.rounded()))
        case .markdownThematicBreak:
            hasher.combine(6)
        case .assistantFooter(_, _, let fullText, let modelID, let usage, let finishReason, let isLatestOnActivePath, let isStreaming, let isInteractive, _, let embeddedResources, let branchInfo):
            hasher.combine(7)
            hasher.combine(fullText.isEmpty)
            hasher.combine(modelID)
            hasher.combine(usage)
            hasher.combine(finishReason?.rawValue)
            hasher.combine(isLatestOnActivePath)
            hasher.combine(isStreaming)
            hasher.combine(isInteractive)
            hasher.combine(embeddedResources.count)
            hasher.combine(branchInfo != nil)
        case .toolGroup(let entries):
            hasher.combine(8)
            hasher.combine(entries.count)
            for entry in entries {
                hasher.combine(entry.toolName == SubagentTool.toolName)
            }
        case .centeredNotice(_, _, let text):
            hasher.combine(10)
            hasher.combine(text)
        case .turnStatusNotice(_, _, let presentation, let isExpanded, let branchInfo, _):
            hasher.combine(11)
            hasher.combine(presentation.title)
            hasher.combine(presentation.summary)
            hasher.combine(presentation.diagnosticDetail)
            hasher.combine(presentation.primaryAction?.rawValue)
            hasher.combine(presentation.secondaryAction?.rawValue)
            hasher.combine(isExpanded)
            hasher.combine(branchInfo != nil)
        case .liveStatus(let state):
            hasher.combine(12)
            switch state {
            case .typing: hasher.combine(0)
            case .retrying(let r): hasher.combine(1); hasher.combine(r.attempt); hasher.combine(r.category.rawValue)
            case .stopping: hasher.combine(2)
            case .paused(let r): hasher.combine(3); hasher.combine(r)
            }
        }
        return hasher.finalize()
    }
}
