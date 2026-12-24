import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - Shared Conversation Time Bucketing

enum ConversationTimeBucket: String, Sendable, Equatable, Hashable, CaseIterable {
    case today
    case yesterday
    case previous7Days
    case previous30Days
    case earlier

    var localizedTitle: String {
        switch self {
        case .today: return String(localized: "Today")
        case .yesterday: return String(localized: "Yesterday")
        case .previous7Days: return String(localized: "Previous 7 Days")
        case .previous30Days: return String(localized: "Previous 30 Days")
        case .earlier: return String(localized: "Earlier")
        }
    }

    static func bucket(
        for date: Date,
        relativeTo now: Date = Date(),
        calendar: Calendar = .current
    ) -> ConversationTimeBucket {
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let startOf7Days = calendar.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday
        let startOf30Days = calendar.date(byAdding: .day, value: -30, to: startOfToday) ?? startOfToday

        if date >= startOfToday {
            return .today
        } else if date >= startOfYesterday {
            return .yesterday
        } else if date >= startOf7Days {
            return .previous7Days
        } else if date >= startOf30Days {
            return .previous30Days
        } else {
            return .earlier
        }
    }
}

typealias PureChatTimeBucket = ConversationTimeBucket

// MARK: - Time-Grouped Pure Chat Projection

struct PureChatTimeGroup: Identifiable, Sendable, Equatable {
    let bucket: ConversationTimeBucket
    let chats: [PureChatSummary]

    var id: String { bucket.rawValue }
    var title: String { bucket.localizedTitle }

    static func buildGroups(
        chats: [PureChatSummary],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [PureChatTimeGroup] {
        let sorted = chats.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.createdAt > rhs.createdAt
        }
        guard !sorted.isEmpty else { return [] }

        var grouped: [ConversationTimeBucket: [PureChatSummary]] = [:]
        for chat in sorted {
            let bucket = ConversationTimeBucket.bucket(for: chat.updatedAt, relativeTo: now, calendar: calendar)
            grouped[bucket, default: []].append(chat)
        }

        return ConversationTimeBucket.allCases.compactMap { bucket in
            guard let items = grouped[bucket], !items.isEmpty else { return nil }
            return PureChatTimeGroup(bucket: bucket, chats: items)
        }
    }
}

// MARK: - Pure Chat Detail Projection

struct PureChatDetailProjection: Sendable, Equatable {
    let summary: PureChatSummary
    let messages: [PureChatMessage]
    let timelineItems: [ConversationTimelineItem]
    let phase: PureChatPhase
    let queuedPrompts: [QueuedPrompt]
    let isQueueHeld: Bool
    let cacheMetrics: SessionCacheMetrics

    init(
        summary: PureChatSummary,
        messages: [PureChatMessage],
        timelineItems: [ConversationTimelineItem],
        phase: PureChatPhase,
        queuedPrompts: [QueuedPrompt] = [],
        isQueueHeld: Bool = false,
        cacheMetrics: SessionCacheMetrics
    ) {
        self.summary = summary
        self.messages = messages
        self.timelineItems = timelineItems
        self.phase = phase
        self.queuedPrompts = queuedPrompts
        self.isQueueHeld = isQueueHeld
        self.cacheMetrics = cacheMetrics
    }

    var orchestratorPhaseBridge: OrchestratorPhase {
        switch phase {
        case .idle:
            return .idle
        case .running(let turnID):
            return .running(turnID: turnID, stepIndex: 1)
        case .retrying(let turnID, let retry):
            return .retrying(turnID: turnID, stepIndex: 1, retry: retry)
        case .executingTools(let turnID, let stepIndex, _):
            return .executingTools(turnID: turnID, stepIndex: stepIndex)
        case .stopping(let turnID):
            return .stopping(turnID: turnID)
        case .failed(let turnID, let failure):
            return .failed(turnID: turnID, failure: failure)
        case .cancelled(let turnID, let reason):
            return .cancelled(turnID: turnID, reason: reason)
        }
    }

    var currentContextTokens: Int {
        for message in messages.reversed() {
            if let usage = message.usage, usage.inputTokens > 0 {
                return usage.inputTokens + usage.outputTokens
            }
        }
        return 0
    }

    func contextUsage(
        windowTokens: Int,
        settings: ContextManagementSettings = ContextManagementSettings()
    ) -> ContextUsageSnapshot {
        let clampedWindow = max(1_024, windowTokens)
        let used = currentContextTokens
        func estimate(_ text: String) -> Int {
            guard !text.isEmpty else { return 0 }
            return max(1, (text.utf8.count + 3) / 4)
        }

        var rawUser = 0
        var rawAssistant = 0
        var rawTools = 0
        for msg in messages {
            switch msg.role {
            case .user:
                rawUser += estimate(msg.text)
                for att in msg.attachments {
                    rawUser += estimate(att.filename)
                    if att.kind == .image {
                        rawUser += 1_200
                    }
                }
            case .assistant:
                rawAssistant += estimate(msg.text)
                if let reasoning = msg.reasoning {
                    rawAssistant += estimate(reasoning)
                }
                for call in msg.toolCalls {
                    rawTools += estimate(call.toolName) + estimate(call.argumentsJSON)
                }
            case .tool:
                for res in msg.toolResults {
                    rawTools += estimate(res.output)
                }
            case .turnStatus:
                break
            }
        }

        let measured = rawUser + rawAssistant
        let finalSystem: Int
        let finalUser: Int
        let finalAssistant: Int
        if used > 0 {
            if used >= measured {
                finalSystem = used - measured
                finalUser = rawUser
                finalAssistant = rawAssistant
            } else if measured > 0 {
                let scale = Double(used) / Double(measured)
                finalUser = Int((Double(rawUser) * scale).rounded())
                finalAssistant = max(0, used - finalUser)
                finalSystem = 0
            } else {
                finalSystem = used
                finalUser = 0
                finalAssistant = 0
            }
        } else {
            finalSystem = 0
            finalUser = 0
            finalAssistant = 0
        }

        return ContextUsageSnapshot(
            usedTokens: used,
            contextWindowTokens: clampedWindow,
            autoCompactionEnabled: false,
            compactionHighWatermarkRatio: settings.compactionHighWatermarkRatio,
            segments: [
                ContextUsageSegment(kind: .systemAndTools, tokens: finalSystem, contextWindowTokens: clampedWindow),
                ContextUsageSegment(kind: .userMessages, tokens: finalUser, contextWindowTokens: clampedWindow),
                ContextUsageSegment(kind: .assistantReplies, tokens: finalAssistant, contextWindowTokens: clampedWindow),
                ContextUsageSegment(kind: .toolActivity, tokens: rawTools, contextWindowTokens: clampedWindow),
            ]
        )
    }

    var effectiveCacheMetrics: SessionCacheMetrics {
        SessionCacheMetrics(
            totalSteps: cacheMetrics.totalSteps,
            prefixStableSteps: cacheMetrics.prefixStableSteps,
            prefixInvalidations: cacheMetrics.prefixInvalidations,
            totalInputTokens: max(cacheMetrics.totalInputTokens, summary.totalInputTokens),
            totalCachedInputTokens: max(cacheMetrics.totalCachedInputTokens, summary.totalCachedInputTokens),
            totalOutputTokens: max(cacheMetrics.totalOutputTokens, summary.totalOutputTokens),
            compactionCount: 0
        )
    }

    static func buildTimelineItems(
        from tree: ConversationTree<PureChatMessage>,
        truncateThroughMessageID: UUID? = nil,
        liveToolStates: [String: ToolExecutionState] = [:]
    ) -> [ConversationTimelineItem] {
        let path: [PureChatMessage]
        if let cutoffID = truncateThroughMessageID, tree.node(id: cutoffID) != nil {
            path = tree.pathToNode(cutoffID)
        } else {
            path = tree.activePath
        }
        var items: [ConversationTimelineItem] = []
        items.reserveCapacity(path.count)
        var callsByID: [String: ToolCallRecord] = [:]
        var hasVisibleAssistantInTurn = false
        var currentTurnID: UUID?
        var workRun = WorkRunTimelineAccumulator()

        for (idx, msg) in path.enumerated() {
            let isLastNode = (idx == path.count - 1)
            let rawBranch = tree.siblingInfo(for: msg.id)
            let branchInfo = (rawBranch?.totalCount ?? 0) > 1 ? rawBranch : nil
            switch msg.role {
            case .user:
                workRun.flush(hasFollowingAssistantText: false, standaloneIDPrefix: "pure-assistant-", into: &items)
                hasVisibleAssistantInTurn = false
                currentTurnID = msg.id
                let isUnansweredLeaf = (truncateThroughMessageID == nil) && isLastNode
                items.append(
                    .userMessage(
                        nodeID: msg.id,
                        sequence: msg.sequence,
                        turnID: currentTurnID,
                        timestamp: msg.timestamp,
                        text: msg.text,
                        attachments: msg.attachments,
                        branchInfo: branchInfo,
                        isUnansweredLeaf: isUnansweredLeaf
                    )
                )
            case .assistant:
                for call in msg.toolCalls {
                    callsByID[call.callID] = call
                }
                let hasVisibleText = !msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let hasReasoning = !(msg.reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if hasVisibleText || hasReasoning {
                    hasVisibleAssistantInTurn = true
                }

                if !hasVisibleText && !msg.toolCalls.isEmpty && branchInfo == nil {
                    if let reasoning = msg.reasoning, hasReasoning {
                        workRun.storePendingReasoning(
                            WorkRunTimelineAccumulator.PendingReasoning(
                                stepID: "pure-assistant-\(msg.id.uuidString)",
                                envelopeID: msg.id,
                                sequence: msg.sequence,
                                turnID: currentTurnID,
                                timestamp: msg.timestamp,
                                reasoning: reasoning,
                                reasoningDurationMilliseconds: nil,
                                toolCalls: msg.toolCalls,
                                usage: msg.usage,
                                modelID: msg.modelID ?? "",
                                finishReason: msg.finishReason ?? .toolCalls
                            ),
                            into: &items
                        )
                    }
                    continue
                }

                if hasVisibleText || hasReasoning || msg.toolCalls.isEmpty {
                    workRun.flush(hasFollowingAssistantText: hasVisibleText, standaloneIDPrefix: "pure-assistant-", into: &items)
                    items.append(
                        .assistantMessage(
                            id: "pure-assistant-\(msg.id.uuidString)",
                            nodeID: msg.id,
                            sequence: msg.sequence,
                            turnID: currentTurnID,
                            timestamp: msg.timestamp,
                            text: msg.text,
                            reasoning: msg.reasoning,
                            reasoningDurationMilliseconds: nil,
                            toolCalls: msg.toolCalls,
                            usage: msg.usage,
                            modelID: msg.modelID,
                            finishReason: msg.finishReason,
                            isStreaming: false,
                            embeddedResources: [],
                            branchInfo: branchInfo,
                            isIntermediateTurnStep: msg.finishReason == .toolCalls || !msg.toolCalls.isEmpty
                        )
                    )
                }
            case .tool:
                let entries = msg.toolResults.map { result in
                    let matched = callsByID.removeValue(forKey: result.callID)
                    return ToolExecutionDisplayItem(
                        callID: result.callID,
                        toolName: result.toolName,
                        argumentsJSON: matched?.argumentsJSON ?? "{}",
                        result: result
                    )
                }
                workRun.appendToolEntries(
                    entries,
                    fallbackStepID: "pure-step-\(msg.sequence)",
                    turnID: currentTurnID,
                    sequence: msg.sequence,
                    timestamp: msg.timestamp,
                    into: &items
                )
            case .turnStatus:
                workRun.flush(hasFollowingAssistantText: false, standaloneIDPrefix: "pure-assistant-", into: &items)
                guard let status = msg.turnStatus else { continue }
                let noticeKind: TurnStatusNoticeKind = switch status {
                case .failed(let failure):
                    .failed(failure)
                case .cancelled(let cancelled):
                    .cancelled(cancelled)
                }
                items.append(
                    .turnStatusNotice(
                        nodeID: msg.id,
                        sequence: msg.sequence,
                        timestamp: msg.timestamp,
                        kind: noticeKind,
                        isLatestOnActivePath: (truncateThroughMessageID == nil) && isLastNode,
                        hasPartialAssistantOutput: hasVisibleAssistantInTurn,
                        branchInfo: branchInfo
                    )
                )
            }
        }

        // If the latest assistant message requested tools whose results are still in-flight,
        // project them inside the active agentWorkRun immediately (zero blank spinner gap).
        if let lastAssistant = path.last, lastAssistant.role == .assistant, !lastAssistant.toolCalls.isEmpty {
            let pendingEntries = lastAssistant.toolCalls.compactMap { call -> ToolExecutionDisplayItem? in
                guard callsByID[call.callID] != nil else { return nil }
                return ToolExecutionDisplayItem(
                    callID: call.callID,
                    toolName: call.toolName,
                    argumentsJSON: call.argumentsJSON,
                    state: liveToolStates[call.callID] ?? .queued
                )
            }
            let seq = lastAssistant.sequence + 1
            workRun.appendToolEntries(
                pendingEntries,
                fallbackStepID: "pure-step-\(seq)",
                turnID: currentTurnID,
                sequence: seq,
                timestamp: lastAssistant.timestamp,
                into: &items
            )
        }
        workRun.flush(hasFollowingAssistantText: false, standaloneIDPrefix: "pure-assistant-", into: &items)
        return items
    }
}

// MARK: - Unpersisted Pure Chat Draft

struct PureChatDraft: Sendable, Equatable {
    let id: PureChatID
    let title: String
    let createdAt: Date
}

// MARK: - Independent PureChatViewModel (@MainActor @Observable)

/// Completely independent presentation store for the `Chats` tab.
/// Owns its own selection, streaming channel, and SQLite-backed `PureChatEngine` subscriptions
/// with zero coupling to `WorkspaceStore`, workspaces, or Linux runtimes.
@MainActor
@Observable
final class PureChatViewModel {
    let container: AppContainer
    @ObservationIgnored let liveStreamChannel = LiveStreamChannel()
    @ObservationIgnored let composerDraftStore = ComposerDraftStore<PureChatID>()

    private(set) var chats: [PureChatSummary] = []
    private(set) var draftChat: PureChatDraft?
    var selectedChatID: PureChatID?
    private(set) var activeDetail: PureChatDetailProjection?
    var activeErrorBanner: String?

    private var engineObserverTask: Task<Void, Never>?
    private var chatsStoreObserverTask: Task<Void, Never>?
    private var observedEngineID: ObjectIdentifier?
    private var cachedTree: ConversationTree<PureChatMessage>?
    private var cachedMessagesChatID: PureChatID?
    private var cachedMessagesLatestSequence: Int64 = -1
    private var cachedMessagesActiveLeafID: UUID?
    private var cachedStreamingAnchorParentID: UUID?
    private var cachedLiveToolStates: [String: ToolExecutionState] = [:]
    private var cachedMessages: [PureChatMessage] = []
    private var streamingStartedAtByTurnID: [UUID: Date] = [:]
    private var isMaterializingDraft = false
    private var hasStarted = false

    init(container: AppContainer) {
        self.container = container
        self.chats = container.pureChatStore.currentChats
    }

    func start() async {
        guard !hasStarted else { return }
        hasStarted = true
        await container.waitUntilBootstrapped()
        startChatsStoreObserver()
        await reloadChats()
    }

    func stop() {
        chatsStoreObserverTask?.cancel()
        chatsStoreObserverTask = nil
        engineObserverTask?.cancel()
        engineObserverTask = nil
        observedEngineID = nil
        hasStarted = false
    }

    private func startChatsStoreObserver() {
        chatsStoreObserverTask?.cancel()
        let stream = container.pureChatStore.subscribeChats()
        chatsStoreObserverTask = Task { [weak self] in
            for await latest in stream {
                guard let self, !Task.isCancelled else { return }
                if self.chats != latest {
                    self.chats = latest
                }
                if let current = self.activeDetail,
                   let updatedSummary = latest.first(where: { $0.id == current.summary.id }),
                   (updatedSummary.title != current.summary.title || updatedSummary.titleSource != current.summary.titleSource) {
                    self.activeDetail = PureChatDetailProjection(
                        summary: updatedSummary,
                        messages: current.messages,
                        timelineItems: current.timelineItems,
                        phase: current.phase,
                        queuedPrompts: current.queuedPrompts,
                        isQueueHeld: current.isQueueHeld,
                        cacheMetrics: current.cacheMetrics
                    )
                }
            }
        }
    }

    func reloadChats() async {
        do {
            let latest = try await container.pureChatStore.listChats()
            if chats != latest {
                chats = latest
            }
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    func isDraftChat(_ chatID: PureChatID) -> Bool {
        draftChat?.id == chatID
    }

    /// Opens an in-memory draft conversation without writing anything to SQLite.
    /// The chat is only created once the user actually sends the first message.
    @discardableResult
    func beginDraftChat(title: String = "") -> PureChatID {
        engineObserverTask?.cancel()
        engineObserverTask = nil
        observedEngineID = nil
        cachedTree = nil
        cachedMessages = []
        cachedMessagesChatID = nil
        cachedMessagesLatestSequence = -1
        cachedMessagesActiveLeafID = nil
        cachedStreamingAnchorParentID = nil
        cachedLiveToolStates = [:]
        streamingStartedAtByTurnID.removeAll(keepingCapacity: true)
        liveStreamChannel.publish(nil)

        let draft = PureChatDraft(id: PureChatID(), title: title, createdAt: Date())
        draftChat = draft
        selectedChatID = draft.id
        activeDetail = Self.makeDraftDetailProjection(for: draft)
        activeErrorBanner = nil
        return draft.id
    }

    func discardDraftChat() {
        guard let draft = draftChat else { return }
        draftChat = nil
        composerDraftStore.remove(for: draft.id)
        if selectedChatID == draft.id {
            selectedChatID = nil
            liveStreamChannel.publish(nil)
            activeDetail = nil
            activeErrorBanner = nil
        }
    }

    func selectChat(_ chatID: PureChatID?) async {
        selectedChatID = chatID
        activeErrorBanner = nil
        guard let chatID else {
            if let existingDraft = draftChat {
                draftChat = nil
                composerDraftStore.remove(for: existingDraft.id)
            }
            engineObserverTask?.cancel()
            engineObserverTask = nil
            observedEngineID = nil
            liveStreamChannel.publish(nil)
            activeDetail = nil
            return
        }
        if let draft = draftChat, draft.id == chatID {
            activeDetail = Self.makeDraftDetailProjection(for: draft)
            liveStreamChannel.publish(nil)
            return
        }
        if let existingDraft = draftChat {
            draftChat = nil
            composerDraftStore.remove(for: existingDraft.id)
        }
        await bindChat(chatID)
    }

    @discardableResult
    func createChat(title: String = "") async -> PureChatSummary? {
        do {
            if let existingDraft = draftChat {
                draftChat = nil
                composerDraftStore.remove(for: existingDraft.id)
            }
            let created = try await container.createPureChat(title: title)
            await reloadChats()
            await selectChat(created.id)
            activeErrorBanner = nil
            return created
        } catch {
            activeErrorBanner = error.localizedDescription
            return nil
        }
    }

    func renameChat(_ chatID: PureChatID, title: String) async {
        do {
            _ = try await container.renamePureChat(chatID, title: title)
            await reloadChats()
            if selectedChatID == chatID {
                await refreshDetailFromStore(
                    chatID: chatID,
                    snapshot: container.existingPureChatEngine(for: chatID)?.currentSnapshot,
                    forceReloadMessages: false
                )
            }
            activeErrorBanner = nil
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    func deleteChat(_ chatID: PureChatID) async {
        do {
            try await container.deletePureChat(chatID)
            composerDraftStore.remove(for: chatID)
            if selectedChatID == chatID {
                engineObserverTask?.cancel()
                engineObserverTask = nil
                observedEngineID = nil
                selectedChatID = nil
                liveStreamChannel.publish(nil)
                activeDetail = nil
            }
            await reloadChats()
            activeErrorBanner = nil
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    // MARK: - Prompt, Queue & Generation Control

    func sendPrompt(
        _ text: String,
        stagedAttachments: [StagedComposerAttachment] = [],
        mode: PromptDispatchMode? = nil
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !stagedAttachments.isEmpty else { return false }
        guard !isMaterializingDraft else { return false }
        guard let chatID = selectedChatID else {
            activeErrorBanner = "Create or select a chat first."
            return false
        }

        let effectiveMode: PromptDispatchMode = {
            if let mode { return mode }
            if let detail = activeDetail, !detail.phase.isExecuting, detail.isQueueHeld {
                return .steer
            }
            return .followUp
        }()

        let activeDraft: PureChatDraft? = (draftChat?.id == chatID) ? draftChat : nil
        if activeDraft != nil {
            isMaterializingDraft = true
        }
        defer {
            if activeDraft != nil {
                isMaterializingDraft = false
            }
        }

        await container.refreshActiveLLMProviderConfiguration()
        guard container.llmProvider.isReadyForRequests else {
            activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
            return false
        }

        if let activeDraft {
            guard selectedChatID == activeDraft.id, draftChat?.id == activeDraft.id else {
                return false
            }
        }

        var didCreateDraftChat = false
        var committedAttachments: [AttachmentDescriptor] = []
        do {
            committedAttachments = try await commitStagedAttachments(stagedAttachments, for: chatID)

            if let activeDraft {
                let created = try await container.createPureChat(
                    id: activeDraft.id,
                    title: activeDraft.title,
                    titleSource: activeDraft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .untitled : .user
                )
                didCreateDraftChat = true
                // Reload (or insert) into `chats` BEFORE clearing `draftChat` so SwiftUI observers
                // never see a transient frame where the active chat ID is absent from both `chats` and `draftChat`.
                await reloadChats()
                if !chats.contains(where: { $0.id == created.id }) {
                    chats.insert(created, at: 0)
                }
                draftChat = nil
            }

            let engine = try await container.pureChatEngine(for: chatID)
            attachEngineObserver(engine, for: chatID)

            if let activeDraft {
                await refreshDetailFromStore(
                    chatID: activeDraft.id,
                    snapshot: engine.currentSnapshot,
                    forceReloadMessages: true
                )
            }

            _ = try await engine.enqueuePrompt(trimmed, attachments: committedAttachments, mode: effectiveMode)
            activeErrorBanner = nil
            return true
        } catch {
            if didCreateDraftChat, let activeDraft {
                draftChat = activeDraft
                try? await container.deletePureChat(activeDraft.id)
                await reloadChats()
                if selectedChatID == activeDraft.id {
                    activeDetail = Self.makeDraftDetailProjection(for: activeDraft)
                }
            } else if activeDraft != nil {
                container.storageLayout.removePureChatAttachments(for: chatID.rawValue)
            } else if !committedAttachments.isEmpty {
                for att in committedAttachments {
                    if let url = try? container.storageLayout.resolvePureChatAttachmentHostURL(for: att.path) {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    private func commitStagedAttachments(
        _ staged: [StagedComposerAttachment],
        for chatID: PureChatID
    ) async throws -> [AttachmentDescriptor] {
        guard !staged.isEmpty else { return [] }
        let storageLayout = container.storageLayout
        return try await Task.detached(priority: .userInitiated) {
            let dir = try storageLayout.ensurePureChatAttachmentsDirectoryExists(for: chatID.rawValue)
            let fm = FileManager.default
            var committed: [AttachmentDescriptor] = []
            committed.reserveCapacity(staged.count)

            for item in staged {
                let safeBase = ComposerAttachmentStager.sanitizeFilename(item.filename)
                var filename = safeBase
                var destURL = dir.appendingPathComponent(filename, isDirectory: false)
                if fm.fileExists(atPath: destURL.path) {
                    let ext = (safeBase as NSString).pathExtension
                    let stem = (safeBase as NSString).deletingPathExtension
                    let suffix = UUID().uuidString.prefix(6).lowercased()
                    filename = ext.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
                    destURL = dir.appendingPathComponent(filename, isDirectory: false)
                }
                try fm.copyItem(at: item.tempFileURL, to: destURL)
                let uri = storageLayout.pureChatAttachmentURI(for: chatID.rawValue, filename: filename)
                committed.append(item.draftDescriptor.withRewrittenPath(uri))
            }
            return committed
        }.value
    }

    func cancelCurrentTurn() async {
        guard let chatID = selectedChatID,
              let engine = container.existingPureChatEngine(for: chatID) else {
            return
        }
        await engine.cancelCurrentTurn(reason: "Cancelled by user", clearQueue: false)
    }

    func promoteQueuedPromptToSteer(id: UUID) async {
        guard let chatID = selectedChatID,
              let engine = container.existingPureChatEngine(for: chatID) else {
            return
        }
        _ = await engine.promoteQueuedPromptToSteer(id: id)
    }

    func removeQueuedPrompt(id: UUID) async {
        guard let chatID = selectedChatID,
              let engine = container.existingPureChatEngine(for: chatID) else {
            return
        }
        if let removed = await engine.removeQueuedPrompt(id: id), !removed.attachments.isEmpty {
            cleanupCommittedAttachments(removed.attachments)
        }
    }

    func recallQueuedPrompt(id: UUID) async -> (text: String, attachments: [StagedComposerAttachment])? {
        guard let chatID = selectedChatID,
              let engine = container.existingPureChatEngine(for: chatID),
              let removed = await engine.removeQueuedPrompt(id: id) else {
            return nil
        }

        var restaged: [StagedComposerAttachment] = []
        if !removed.attachments.isEmpty {
            let mediaCache = container.mediaCache
            for att in removed.attachments {
                if let url = try? container.storageLayout.resolvePureChatAttachmentHostURL(for: att.path),
                   let staged = try? await ComposerAttachmentStager.restageLocalFile(
                    from: url,
                    descriptor: att,
                    mediaCache: mediaCache
                   ) {
                    restaged.append(staged)
                }
            }
            cleanupCommittedAttachments(removed.attachments)
        }
        return (removed.text, restaged)
    }

    func resumeQueuedPrompts() async {
        guard let chatID = selectedChatID,
              let engine = container.existingPureChatEngine(for: chatID) else {
            return
        }
        await engine.resumeQueuedPrompts()
    }

    func clearQueuedPrompts() async {
        guard let chatID = selectedChatID,
              let engine = container.existingPureChatEngine(for: chatID) else {
            return
        }
        let dropped = await engine.clearQueuedPrompts()
        let allAttachments = dropped.flatMap(\.attachments)
        if !allAttachments.isEmpty {
            cleanupCommittedAttachments(allAttachments)
        }
    }

    private func cleanupCommittedAttachments(_ attachments: [AttachmentDescriptor]) {
        for att in attachments {
            if let url = try? container.storageLayout.resolvePureChatAttachmentHostURL(for: att.path) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: - Conversation Tree Operations (Edit, Regenerate, Switch Branch, Fork)

    func switchBranch(to messageID: UUID) async {
        guard let chatID = selectedChatID, !isDraftChat(chatID) else { return }
        do {
            let engine = try await container.pureChatEngine(for: chatID)
            attachEngineObserver(engine, for: chatID)
            let snap = try await engine.switchBranch(to: messageID)
            await refreshDetailFromStore(chatID: chatID, snapshot: snap, forceReloadMessages: true)
            await reloadChats()
            activeErrorBanner = nil
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    @discardableResult
    func editMessage(
        targetMessageID: UUID,
        newText: String,
        attachments: [AttachmentDescriptor]? = nil
    ) async -> Bool {
        guard let chatID = selectedChatID, !isDraftChat(chatID) else { return false }
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !(attachments ?? []).isEmpty else { return false }

        await container.refreshActiveLLMProviderConfiguration()
        guard container.llmProvider.isReadyForRequests else {
            activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
            return false
        }

        do {
            let engine = try await container.pureChatEngine(for: chatID)
            attachEngineObserver(engine, for: chatID)
            activeErrorBanner = nil

            Task { [weak self] in
                do {
                    _ = try await engine.editMessage(
                        targetMessageID: targetMessageID,
                        newText: trimmed,
                        attachments: attachments
                    )
                } catch is CancellationError {
                    // Expected on user stop.
                } catch is PureChatError {
                    self?.activeErrorBanner = "Could not edit message right now."
                } catch {
                    // Turn failures are persisted as first-class `.turnStatus` nodes in the transcript.
                }
                await self?.reloadChats()
            }
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func regenerateMessage(fromMessageID: UUID) async -> Bool {
        guard let chatID = selectedChatID, !isDraftChat(chatID) else { return false }

        await container.refreshActiveLLMProviderConfiguration()
        guard container.llmProvider.isReadyForRequests else {
            activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
            return false
        }

        do {
            let engine = try await container.pureChatEngine(for: chatID)
            attachEngineObserver(engine, for: chatID)
            activeErrorBanner = nil

            Task { [weak self] in
                do {
                    _ = try await engine.regenerateResponse(fromMessageID: fromMessageID)
                } catch is CancellationError {
                    // Expected on user stop.
                } catch is PureChatError {
                    self?.activeErrorBanner = "Could not regenerate response right now."
                } catch {
                    // Turn failures are persisted as first-class `.turnStatus` nodes in the transcript.
                }
                await self?.reloadChats()
            }
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func retryTurn(fromStatusMessageID: UUID) async -> Bool {
        guard let chatID = selectedChatID, !isDraftChat(chatID) else { return false }

        await container.refreshActiveLLMProviderConfiguration()
        guard container.llmProvider.isReadyForRequests else {
            activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
            return false
        }

        do {
            let engine = try await container.pureChatEngine(for: chatID)
            attachEngineObserver(engine, for: chatID)
            activeErrorBanner = nil

            Task { [weak self] in
                do {
                    _ = try await engine.retryTurn(fromStatusMessageID: fromStatusMessageID)
                } catch is CancellationError {
                    // Expected on user stop.
                } catch let pureError as PureChatError {
                    self?.activeErrorBanner = pureError.localizedDescription
                } catch {
                    // Turn failures are persisted as first-class `.turnStatus` nodes in the transcript.
                }
                await self?.reloadChats()
            }
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func continueMessage(fromMessageID: UUID) async -> Bool {
        guard let chatID = selectedChatID, !isDraftChat(chatID) else { return false }

        await container.refreshActiveLLMProviderConfiguration()
        guard container.llmProvider.isReadyForRequests else {
            activeErrorBanner = "LLM provider or Keychain API key is not configured. Open Settings to configure a model provider."
            return false
        }

        do {
            let engine = try await container.pureChatEngine(for: chatID)
            attachEngineObserver(engine, for: chatID)
            activeErrorBanner = nil

            Task { [weak self] in
                do {
                    _ = try await engine.continueResponse(fromMessageID: fromMessageID)
                } catch is CancellationError {
                    // Expected on user stop.
                } catch is PureChatError {
                    self?.activeErrorBanner = "Could not continue response right now."
                } catch {
                    // Turn failures are persisted as first-class `.turnStatus` nodes in the transcript.
                }
                await self?.reloadChats()
            }
            return true
        } catch {
            activeErrorBanner = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func forkMessage(throughMessageID: UUID) async -> PureChatID? {
        guard let chatID = selectedChatID, !isDraftChat(chatID) else { return nil }
        do {
            let forked = try await container.forkPureChat(
                from: chatID,
                throughMessageID: throughMessageID
            )
            await reloadChats()
            activeErrorBanner = nil
            return forked.id
        } catch {
            activeErrorBanner = error.localizedDescription
            return nil
        }
    }

    func syncEngineObserverAfterLLMRefresh() {
        guard let chatID = selectedChatID else { return }
        if let existing = container.existingPureChatEngine(for: chatID) {
            attachEngineObserver(existing, for: chatID)
        } else if observedEngineID != nil {
            engineObserverTask?.cancel()
            engineObserverTask = nil
            observedEngineID = nil
        }
    }

    // MARK: - Draft Helpers

    private static func makeDraftDetailProjection(for draft: PureChatDraft) -> PureChatDetailProjection {
        let trimmed = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = PureChatSummary(
            id: draft.id,
            title: trimmed,
            titleSource: trimmed.isEmpty ? .untitled : .user,
            createdAt: draft.createdAt,
            updatedAt: draft.createdAt
        )
        return PureChatDetailProjection(
            summary: summary,
            messages: [],
            timelineItems: [],
            phase: .idle,
            cacheMetrics: .zero
        )
    }

    // MARK: - Private Observation

    private func bindChat(_ chatID: PureChatID) async {
        engineObserverTask?.cancel()
        engineObserverTask = nil
        observedEngineID = nil
        cachedTree = nil
        cachedMessages = []
        cachedMessagesChatID = chatID
        cachedMessagesLatestSequence = -1
        cachedMessagesActiveLeafID = nil
        cachedStreamingAnchorParentID = nil
        cachedLiveToolStates = [:]
        streamingStartedAtByTurnID.removeAll(keepingCapacity: true)

        await refreshDetailFromStore(
            chatID: chatID,
            snapshot: container.existingPureChatEngine(for: chatID)?.currentSnapshot,
            forceReloadMessages: true
        )

        do {
            let engine = try await container.pureChatEngine(for: chatID)
            attachEngineObserver(engine, for: chatID)
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }

    private func attachEngineObserver(_ engine: PureChatEngine, for chatID: PureChatID) {
        let targetID = ObjectIdentifier(engine)
        guard observedEngineID != targetID || engineObserverTask == nil else { return }

        engineObserverTask?.cancel()
        observedEngineID = targetID

        let throttled = ThrottledStreamCoalescer.coalesce(
            engine.subscribeState(),
            window: .milliseconds(50),
            shouldEmitImmediately: { next, prev in
                guard let prev else { return true }
                return next.phase != prev.phase
                    || next.queuedPrompts != prev.queuedPrompts
                    || next.isQueueHeld != prev.isQueueHeld
                    || next.summary?.latestSequence != prev.summary?.latestSequence
                    || next.summary?.activeLeafID != prev.summary?.activeLeafID
                    || next.summary?.title != prev.summary?.title
                    || next.summary?.titleSource != prev.summary?.titleSource
                    || next.streaming?.parentMessageID != prev.streaming?.parentMessageID
                    || next.liveToolStates != prev.liveToolStates
            }
        )

        engineObserverTask = Task { [weak self] in
            for await snapshot in throttled {
                guard let self, !Task.isCancelled, self.selectedChatID == chatID else { return }
                await self.applySnapshot(snapshot)
            }
        }
    }

    private func publishStreaming(from snapshot: PureChatSnapshot?, chatID: PureChatID) {
        if let streaming = snapshot?.streaming,
           (!streaming.accumulatedText.isEmpty || !streaming.accumulatedReasoning.isEmpty || !streaming.accumulatedToolCalls.isEmpty) {
            let startedAt = streamingStartedAtByTurnID[streaming.turnID] ?? {
                let now = Date()
                streamingStartedAtByTurnID[streaming.turnID] = now
                return now
            }()
            let item = ConversationTimelineItem.assistantMessage(
                id: "pure-streaming-\(streaming.turnID.uuidString)",
                nodeID: nil,
                sequence: nil,
                turnID: streaming.turnID,
                timestamp: startedAt,
                text: streaming.accumulatedText,
                reasoning: streaming.accumulatedReasoning.isEmpty ? nil : streaming.accumulatedReasoning,
                reasoningDurationMilliseconds: nil,
                toolCalls: streaming.accumulatedToolCalls,
                usage: streaming.latestUsage,
                modelID: nil,
                finishReason: nil,
                isStreaming: true,
                embeddedResources: [],
                branchInfo: nil,
                isIntermediateTurnStep: !streaming.accumulatedToolCalls.isEmpty
            )
            liveStreamChannel.publish(
                LiveStreamChannel.Snapshot(
                    sessionID: SessionID(chatID.rawValue),
                    turnID: streaming.turnID,
                    stepIndex: 1,
                    startedAt: startedAt,
                    item: item,
                    latestUsage: streaming.latestUsage,
                    toolStates: streaming.toolStates
                )
            )
        } else {
            streamingStartedAtByTurnID.removeAll(keepingCapacity: true)
            liveStreamChannel.publish(nil)
        }
    }

    private func applySnapshot(_ snapshot: PureChatSnapshot) async {
        if snapshot.streaming != nil {
            publishStreaming(from: snapshot, chatID: snapshot.chatID)
        }

        let latestSeq = snapshot.summary?.latestSequence ?? -1
        let activeLeafID = snapshot.summary?.activeLeafID
        let streamingParentID = snapshot.streaming?.parentMessageID
        let needsMessageReload = cachedMessagesChatID != snapshot.chatID
            || latestSeq != cachedMessagesLatestSequence
            || activeLeafID != cachedMessagesActiveLeafID
            || streamingParentID != cachedStreamingAnchorParentID
        let liveToolsChanged = snapshot.liveToolStates != cachedLiveToolStates

        if !needsMessageReload,
           !liveToolsChanged,
           let current = activeDetail,
           current.summary.id == snapshot.chatID,
           current.phase == snapshot.phase,
           current.queuedPrompts == snapshot.queuedPrompts,
           current.isQueueHeld == snapshot.isQueueHeld,
           current.cacheMetrics == snapshot.cacheMetrics,
           snapshot.summary == nil || current.summary == snapshot.summary {
            if snapshot.streaming == nil {
                publishStreaming(from: snapshot, chatID: snapshot.chatID)
            }
            return
        }

        await refreshDetailFromStore(
            chatID: snapshot.chatID,
            snapshot: snapshot,
            forceReloadMessages: needsMessageReload
        )

        if let updated = snapshot.summary,
           let idx = chats.firstIndex(where: { $0.id == updated.id }) {
            chats[idx] = updated
            chats.sort { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.createdAt > rhs.createdAt
            }
        }
    }

    private func refreshDetailFromStore(
        chatID: PureChatID,
        snapshot: PureChatSnapshot?,
        forceReloadMessages: Bool
    ) async {
        do {
            guard let summary = try await container.pureChatStore.summary(for: chatID) else {
                activeDetail = nil
                liveStreamChannel.publish(nil)
                return
            }

            let streamingAnchorID = snapshot?.streaming?.parentMessageID
            let treeStale = forceReloadMessages
                || cachedTree == nil
                || cachedMessagesChatID != chatID
                || summary.latestSequence != cachedMessagesLatestSequence
                || summary.activeLeafID != cachedMessagesActiveLeafID

            if treeStale {
                let loadedTree = try await container.pureChatStore.loadTree(for: chatID)
                cachedTree = loadedTree
                cachedMessages = loadedTree.activePath
                cachedMessagesChatID = chatID
                cachedMessagesLatestSequence = summary.latestSequence
                cachedMessagesActiveLeafID = loadedTree.activeLeafID
            }
            cachedStreamingAnchorParentID = streamingAnchorID
            let liveToolStates = snapshot?.liveToolStates ?? [:]
            cachedLiveToolStates = liveToolStates

            let truncateID: UUID? = {
                guard let anchor = streamingAnchorID, anchor != summary.activeLeafID else { return nil }
                return anchor
            }()
            let items = cachedTree.map {
                PureChatDetailProjection.buildTimelineItems(
                    from: $0,
                    truncateThroughMessageID: truncateID,
                    liveToolStates: liveToolStates
                )
            } ?? []
            let phase = snapshot?.phase ?? .idle
            let queuedPrompts = snapshot?.queuedPrompts ?? []
            let isQueueHeld = snapshot?.isQueueHeld ?? false
            let metrics = snapshot?.cacheMetrics ?? .zero

            activeDetail = PureChatDetailProjection(
                summary: summary,
                messages: cachedMessages,
                timelineItems: items,
                phase: phase,
                queuedPrompts: queuedPrompts,
                isQueueHeld: isQueueHeld,
                cacheMetrics: metrics
            )
            publishStreaming(from: snapshot, chatID: chatID)
        } catch {
            activeErrorBanner = error.localizedDescription
        }
    }
}
