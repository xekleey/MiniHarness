import Foundation
import MiniRuntimeSPI
import SQLite3

/// Independent SQLite WAL tree-backed store dedicated exclusively to pure conversational chats (`pure_chats.sqlite`).
///
/// Completely decoupled from Agent `SessionStore`, workspaces, plans, approvals, and Linux runtimes.
public actor PureChatStore {
    private final class ConnectionBox: @unchecked Sendable {
        var handle: OpaquePointer?

        init(_ handle: OpaquePointer) {
            self.handle = handle
        }

        deinit {
            if let handle {
                sqlite3_close_v2(handle)
            }
        }
    }

    public let databaseURL: URL
    public let redactor: Redactor?

    private let connection: ConnectionBox
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let chatsBroadcaster: StateBroadcaster<[PureChatSummary]>

    public init(
        databaseURL: URL,
        redactor: Redactor? = nil
    ) throws {
        self.databaseURL = databaseURL.standardizedFileURL
        self.redactor = redactor

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        self.decoder = JSONDecoder()

        let parentDir = self.databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var rawHandle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(self.databaseURL.path, &rawHandle, flags, nil)
        guard rc == SQLITE_OK, let handle = rawHandle else {
            let msg = rawHandle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
            if let rawHandle { sqlite3_close_v2(rawHandle) }
            throw PureChatError.sqliteError(operation: "open", code: rc, message: msg)
        }

        let initialChats: [PureChatSummary]
        do {
            try Self.configureConnection(handle)
            try Self.createSchemaIfNeeded(handle)
            initialChats = try Self.fetchAllChats(handle)
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }

        self.connection = ConnectionBox(handle)
        self.chatsBroadcaster = StateBroadcaster(initialState: initialChats)
    }

    /// Synchronous snapshot of all persisted pure chats ordered by `updatedAt DESC, createdAt DESC`.
    /// Hydrated during `init` from SQLite and atomically refreshed after every committed transaction.
    public nonisolated var currentChats: [PureChatSummary] {
        chatsBroadcaster.currentState
    }

    public nonisolated func subscribeChats(
        bufferingPolicy: AsyncStream<[PureChatSummary]>.Continuation.BufferingPolicy = .bufferingNewest(32)
    ) -> AsyncStream<[PureChatSummary]> {
        chatsBroadcaster.subscribe(bufferingPolicy: bufferingPolicy)
    }

    public func close() throws {
        guard let handle = connection.handle else { return }
        _ = sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        let rc = sqlite3_close_v2(handle)
        guard rc == SQLITE_OK else {
            throw Self.makeSQLiteError(handle, operation: "close", code: rc)
        }
        connection.handle = nil
    }

    public func checkpointWAL() throws {
        let handle = try requireHandle()
        let rc = sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
        guard rc == SQLITE_OK else {
            throw Self.makeSQLiteError(handle, operation: "checkpointWAL", code: rc)
        }
    }

    public func journalMode() throws -> String {
        let handle = try requireHandle()
        return try Self.querySingleString(handle, sql: "PRAGMA journal_mode;")
    }

    // MARK: - Chat Lifecycle

    @discardableResult
    public func createChat(
        id: PureChatID = PureChatID(),
        title: String = "",
        titleSource: SessionTitleSource? = nil,
        systemPrompt: String? = nil,
        createdAt: Date = Date()
    ) throws -> PureChatSummary {
        let handle = try requireHandle()
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = titleSource ?? (trimmed.isEmpty ? .untitled : .user)
        let effectiveTitle = resolvedSource == .untitled ? "" : (redactor?.redact(trimmed) ?? trimmed)
        let effectivePrompt = systemPrompt.map { redactor?.redact($0) ?? $0 }

        let summary = PureChatSummary(
            id: id,
            title: effectiveTitle,
            titleSource: resolvedSource,
            createdAt: createdAt,
            updatedAt: createdAt,
            status: .idle,
            latestSequence: 0,
            activeLeafID: nil,
            turnCount: 0,
            lastMessagePreview: "",
            totalInputTokens: 0,
            totalOutputTokens: 0,
            totalCachedInputTokens: 0,
            systemPrompt: effectivePrompt
        )

        try withImmediateTransaction(handle) {
            if try chatExists(handle, id: id) {
                throw PureChatError.chatAlreadyExists(id)
            }
            try insertChatRow(handle, summary: summary)
        }

        return summary
    }

    public func summary(for chatID: PureChatID) throws -> PureChatSummary? {
        let handle = try requireHandle()
        return try fetchChatRow(handle, id: chatID)
    }

    public func listChats() throws -> [PureChatSummary] {
        let handle = try requireHandle()
        let results = try Self.fetchAllChats(handle)
        chatsBroadcaster.send(results)
        return results
    }

    @discardableResult
    public func renameChat(
        _ chatID: PureChatID,
        title: String,
        updatedAt: Date = Date()
    ) throws -> PureChatSummary {
        let handle = try requireHandle()
        let effectiveTitle = redactor?.redact(title) ?? title

        return try withImmediateTransaction(handle) {
            guard let existing = try fetchChatRow(handle, id: chatID) else {
                throw PureChatError.chatNotFound(chatID)
            }
            let updated = PureChatSummary(
                id: existing.id,
                title: effectiveTitle,
                titleSource: .user,
                createdAt: existing.createdAt,
                updatedAt: max(existing.updatedAt, updatedAt),
                status: existing.status,
                latestSequence: existing.latestSequence,
                activeLeafID: existing.activeLeafID,
                turnCount: existing.turnCount,
                lastMessagePreview: existing.lastMessagePreview,
                totalInputTokens: existing.totalInputTokens,
                totalOutputTokens: existing.totalOutputTokens,
                totalCachedInputTokens: existing.totalCachedInputTokens,
                systemPrompt: existing.systemPrompt
            )
            try updateChatRow(handle, summary: updated)
            return updated
        }
    }

    /// Atomically applies an automatically generated title if the chat has not been locked by a user rename.
    /// Preserves `updatedAt` so background title completion does not perturb list ordering.
    @discardableResult
    public func applyAutoTitle(
        _ chatID: PureChatID,
        title: String,
        allowUpdatingAuto: Bool = false
    ) throws -> PureChatSummary? {
        let handle = try requireHandle()
        guard let normalized = SessionTitleGenerator.normalizeTitle(title) else {
            return nil
        }
        let effectiveTitle = redactor?.redact(normalized) ?? normalized
        guard !effectiveTitle.isEmpty else { return nil }

        return try withImmediateTransaction(handle) {
            guard let existing = try fetchChatRow(handle, id: chatID) else {
                return nil
            }
            switch existing.titleSource {
            case .user:
                return nil
            case .auto where !allowUpdatingAuto:
                return nil
            case .untitled, .auto:
                break
            }
            let updated = PureChatSummary(
                id: existing.id,
                title: effectiveTitle,
                titleSource: .auto,
                createdAt: existing.createdAt,
                updatedAt: existing.updatedAt,
                status: existing.status,
                latestSequence: existing.latestSequence,
                activeLeafID: existing.activeLeafID,
                turnCount: existing.turnCount,
                lastMessagePreview: existing.lastMessagePreview,
                totalInputTokens: existing.totalInputTokens,
                totalOutputTokens: existing.totalOutputTokens,
                totalCachedInputTokens: existing.totalCachedInputTokens,
                systemPrompt: existing.systemPrompt
            )
            try updateChatRow(handle, summary: updated)
            return updated
        }
    }

    @discardableResult
    public func updateStatus(
        _ status: PureChatStatus,
        for chatID: PureChatID,
        updatedAt: Date = Date()
    ) throws -> PureChatSummary {
        let handle = try requireHandle()

        return try withImmediateTransaction(handle) {
            guard let existing = try fetchChatRow(handle, id: chatID) else {
                throw PureChatError.chatNotFound(chatID)
            }
            let updated = PureChatSummary(
                id: existing.id,
                title: existing.title,
                titleSource: existing.titleSource,
                createdAt: existing.createdAt,
                updatedAt: max(existing.updatedAt, updatedAt),
                status: status,
                latestSequence: existing.latestSequence,
                activeLeafID: existing.activeLeafID,
                turnCount: existing.turnCount,
                lastMessagePreview: existing.lastMessagePreview,
                totalInputTokens: existing.totalInputTokens,
                totalOutputTokens: existing.totalOutputTokens,
                totalCachedInputTokens: existing.totalCachedInputTokens,
                systemPrompt: existing.systemPrompt
            )
            try updateChatRow(handle, summary: updated)
            return updated
        }
    }

    public func deleteChat(_ chatID: PureChatID) throws {
        let handle = try requireHandle()
        try withImmediateTransaction(handle) {
            guard try chatExists(handle, id: chatID) else {
                throw PureChatError.chatNotFound(chatID)
            }
            let stmt = try Self.prepare(handle, sql: "DELETE FROM pure_chats WHERE chat_id = ?;")
            defer { sqlite3_finalize(stmt) }
            try Self.bindText(handle, stmt: stmt, index: 1, value: chatID.uuidString)
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw Self.makeSQLiteError(handle, operation: "deleteChat", code: rc)
            }
        }
    }

    /// Resets any chats left in `.running` status after an abrupt process kill/Jetsam termination.
    @discardableResult
    public func reconcileInterruptedChatsOnBoot() throws -> Int {
        let handle = try requireHandle()
        return try withImmediateTransaction(handle) {
            let stmt = try Self.prepare(
                handle,
                sql: "UPDATE pure_chats SET status = ? WHERE status = ?;"
            )
            defer { sqlite3_finalize(stmt) }
            try Self.bindText(handle, stmt: stmt, index: 1, value: PureChatStatus.cancelled.rawValue)
            try Self.bindText(handle, stmt: stmt, index: 2, value: PureChatStatus.running.rawValue)
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw Self.makeSQLiteError(handle, operation: "reconcileInterruptedChatsOnBoot", code: rc)
            }
            return Int(sqlite3_changes(handle))
        }
    }

    // MARK: - Tree Messages, Branch Switching & Fork

    @discardableResult
    public func appendTurnStatus(
        _ status: PureChatTurnStatus,
        to chatID: PureChatID,
        parentID: TreeParentTarget = .activeLeaf,
        messageID: UUID = UUID(),
        timestamp: Date = Date()
    ) throws -> (message: PureChatMessage, summary: PureChatSummary) {
        let scrubbedStatus: PureChatTurnStatus
        switch status {
        case .failed(let event):
            let cleanMessage = redactor?.redact(event.message) ?? event.message
            scrubbedStatus = .failed(
                TurnFailedEvent(
                    domain: event.domain,
                    category: event.category,
                    code: event.code,
                    message: cleanMessage,
                    httpStatusCode: event.httpStatusCode,
                    isRetryable: event.isRetryable,
                    remotePromptDispatched: event.remotePromptDispatched
                )
            )
        case .cancelled(let event):
            let cleanReason = redactor?.redact(event.reason) ?? event.reason
            scrubbedStatus = .cancelled(
                TurnCancelledEvent(
                    reason: cleanReason,
                    remotePromptDispatched: event.remotePromptDispatched
                )
            )
        }
        return try appendMessage(
            role: .turnStatus,
            text: "",
            turnStatus: scrubbedStatus,
            to: chatID,
            parentID: parentID,
            messageID: messageID,
            timestamp: timestamp
        )
    }

    @discardableResult
    public func appendMessage(
        role: PureChatRole,
        text: String,
        attachments: [AttachmentDescriptor] = [],
        reasoningBlocks: [LLMReasoningBlock] = [],
        toolCalls: [ToolCallRecord] = [],
        toolResults: [ToolResultRecord] = [],
        usage: TokenUsage? = nil,
        modelID: String? = nil,
        finishReason: AssistantFinishReason? = nil,
        turnStatus: PureChatTurnStatus? = nil,
        to chatID: PureChatID,
        parentID: TreeParentTarget = .activeLeaf,
        messageID: UUID = UUID(),
        timestamp: Date = Date()
    ) throws -> (message: PureChatMessage, summary: PureChatSummary) {
        let handle = try requireHandle()
        let scrubbedText = redactor?.redact(text) ?? text
        let scrubbedReasoningBlocks = reasoningBlocks.map { block -> LLMReasoningBlock in
            guard block.kind == .thought else { return block }
            let redactedText = redactor?.redact(block.text) ?? block.text
            // If redaction altered thought text, drop any cryptographic opaqueToken so we never
            // replay a mutated thought block with an invalidated signature.
            let preservedToken = (redactedText == block.text) ? block.opaqueToken : nil
            return LLMReasoningBlock(
                origin: block.origin,
                kind: .thought,
                text: redactedText,
                opaqueToken: preservedToken,
                itemID: block.itemID
            )
        }
        let scrubbedCalls = toolCalls.map { call in
            ToolCallRecord(
                callID: call.callID,
                toolName: call.toolName,
                argumentsJSON: redactor?.redact(call.argumentsJSON) ?? call.argumentsJSON,
                wireMetadata: call.wireMetadata
            )
        }
        let scrubbedResults = toolResults.map { res in
            ToolResultRecord(
                callID: res.callID,
                toolName: res.toolName,
                output: redactor?.redact(res.output) ?? res.output,
                isError: res.isError,
                errorCode: res.errorCode,
                offloadedPath: res.offloadedPath,
                durationMilliseconds: res.durationMilliseconds,
                metadata: res.metadata,
                attachments: res.attachments
            )
        }

        return try withImmediateTransaction(handle) {
            guard let existing = try fetchChatRow(handle, id: chatID) else {
                throw PureChatError.chatNotFound(chatID)
            }

            let resolvedParentID: UUID?
            switch parentID {
            case .activeLeaf:
                resolvedParentID = existing.activeLeafID
            case .explicit(let explicitParent):
                if let explicitParent {
                    guard try messageExistsInChat(handle, chatID: chatID, messageID: explicitParent) else {
                        throw PureChatError.invalidParentMessage(explicitParent)
                    }
                }
                resolvedParentID = explicitParent
            }

            let nextSeq = existing.latestSequence + 1
            let message = PureChatMessage(
                id: messageID,
                parentID: resolvedParentID,
                chatID: chatID,
                sequence: nextSeq,
                role: role,
                text: scrubbedText,
                attachments: attachments,
                reasoningBlocks: scrubbedReasoningBlocks,
                toolCalls: scrubbedCalls,
                toolResults: scrubbedResults,
                usage: usage,
                modelID: modelID,
                finishReason: finishReason,
                turnStatus: turnStatus,
                timestamp: timestamp
            )
            try insertMessageRow(handle, message: message)
            try upsertBranchSelection(handle, chatID: chatID, parentID: resolvedParentID, childID: messageID)

            let updated: PureChatSummary
            if resolvedParentID == existing.activeLeafID {
                let preview = (role == .tool || role == .turnStatus)
                    ? ""
                    : PureChatSummary.makePreview(scrubbedText, attachments: attachments)
                let nextStatus: PureChatStatus = switch role {
                case .user, .tool:
                    .running
                case .assistant:
                    switch finishReason {
                    case .toolCalls: .running
                    case .cancelled: .cancelled
                    case .error: .failed
                    default: .idle
                    }
                case .turnStatus:
                    switch turnStatus {
                    case .failed: .failed
                    case .cancelled: .cancelled
                    case nil: .idle
                    }
                }
                updated = PureChatSummary(
                    id: existing.id,
                    title: existing.title,
                    titleSource: existing.titleSource,
                    createdAt: existing.createdAt,
                    updatedAt: max(existing.updatedAt, timestamp),
                    status: nextStatus,
                    latestSequence: nextSeq,
                    activeLeafID: messageID,
                    turnCount: existing.turnCount + (role == .user ? 1 : 0),
                    lastMessagePreview: preview.isEmpty ? existing.lastMessagePreview : preview,
                    totalInputTokens: existing.totalInputTokens + max(0, usage?.inputTokens ?? 0),
                    totalOutputTokens: existing.totalOutputTokens + max(0, usage?.outputTokens ?? 0),
                    totalCachedInputTokens: existing.totalCachedInputTokens + max(0, usage?.cachedInputTokens ?? 0),
                    systemPrompt: existing.systemPrompt
                )
            } else {
                let allMessages = try fetchAllMessages(handle, chatID: chatID)
                let selections = try fetchBranchSelections(handle, chatID: chatID)
                let tree = ConversationTree(nodes: allMessages, activeLeafID: messageID, preferredChildByParentID: selections)
                if let plan = tree.switchPlan(to: messageID) {
                    for update in plan.selectionUpdates {
                        try upsertBranchSelection(
                            handle,
                            chatID: chatID,
                            parentID: update.parentID,
                            childID: update.childID
                        )
                    }
                }
                updated = Self.rebuildSummary(
                    from: existing,
                    activePath: tree.activePath,
                    latestSequence: nextSeq,
                    activeLeafID: messageID,
                    updatedAt: timestamp,
                    settleInFlightStatus: false
                )
            }

            try updateChatRow(handle, summary: updated)
            return (message, updated)
        }
    }

    /// Loads the complete indexed conversation tree (all messages + sticky branch selections) for `chatID`.
    public func loadTree(for chatID: PureChatID) throws -> ConversationTree<PureChatMessage> {
        let handle = try requireHandle()
        guard let summary = try fetchChatRow(handle, id: chatID) else {
            throw PureChatError.chatNotFound(chatID)
        }
        let allMessages = try fetchAllMessages(handle, chatID: chatID)
        let selections = try fetchBranchSelections(handle, chatID: chatID)
        return ConversationTree(
            nodes: allMessages,
            activeLeafID: summary.activeLeafID,
            preferredChildByParentID: selections
        )
    }

    /// Returns ONLY messages along the active root-to-leaf path (or root-to-`throughMessageID` when specified).
    public func activePathMessages(
        for chatID: PureChatID,
        throughMessageID: UUID? = nil
    ) throws -> [PureChatMessage] {
        let tree = try loadTree(for: chatID)
        if let throughMessageID {
            guard tree.node(id: throughMessageID) != nil else {
                throw PureChatError.messageNotFound(throughMessageID)
            }
            return tree.pathToNode(throughMessageID)
        }
        return tree.activePath
    }

    /// Atomic result returned by `PureChatStore.prepareRecoveryFrontier`.
    public struct PureChatRecoveryFrontier: Sendable, Equatable {
        public let frontierMessageID: UUID?
        public let prunedMessageIDs: [UUID]
        public let summary: PureChatSummary

        public init(
            frontierMessageID: UUID?,
            prunedMessageIDs: [UUID],
            summary: PureChatSummary
        ) {
            self.frontierMessageID = frontierMessageID
            self.prunedMessageIDs = prunedMessageIDs
            self.summary = summary
        }
    }

    /// Atomically prunes a terminal `.turnStatus` leaf (and optionally its single-child incomplete
    /// text-only `.assistant` parent) and repositions `active_leaf_id` onto the exact preceding
    /// healthy frontier while preserving monotonic `latest_sequence` and cleaning up branch selections.
    @discardableResult
    public func prepareRecoveryFrontier(
        for chatID: PureChatID,
        fromStatusMessageID: UUID,
        mode: TurnRecoveryPruneMode
    ) throws -> PureChatRecoveryFrontier {
        let handle = try requireHandle()
        return try withImmediateTransaction(handle) {
            guard let existing = try fetchChatRow(handle, id: chatID) else {
                throw PureChatError.chatNotFound(chatID)
            }
            let allMessages = try fetchAllMessages(handle, chatID: chatID)
            var selections = try fetchBranchSelections(handle, chatID: chatID)
            let tree = ConversationTree(
                nodes: allMessages,
                activeLeafID: existing.activeLeafID,
                preferredChildByParentID: selections
            )
            guard let statusNode = tree.node(id: fromStatusMessageID) else {
                throw PureChatError.messageNotFound(fromStatusMessageID)
            }
            guard statusNode.role == .turnStatus else {
                throw PureChatError.invalidOperationTarget(
                    reason: "Only terminal turnStatus messages can be recovered in place."
                )
            }
            guard tree.siblings(ofParent: statusNode.id).isEmpty else {
                throw PureChatError.invalidOperationTarget(
                    reason: "Only a leaf turnStatus message with zero child messages can be pruned for recovery."
                )
            }

            var toPrune: [PureChatMessage] = [statusNode]
            var frontierID: UUID? = statusNode.parentID.flatMap { tree.nodesByID[$0] != nil ? $0 : nil }

            if mode == .terminalStatusAndIncompleteAssistant,
               let candidateParentID = frontierID,
               let parentNode = tree.node(id: candidateParentID),
               tree.siblings(ofParent: candidateParentID) == [statusNode.id],
               parentNode.role == .assistant,
               parentNode.toolCalls.isEmpty,
               (parentNode.finishReason == .error || parentNode.finishReason == .cancelled) {
                toPrune.append(parentNode)
                frontierID = parentNode.parentID.flatMap { tree.nodesByID[$0] != nil ? $0 : nil }
            }

            let prunedIDs = toPrune.map(\.id)
            let prunedIDSet = Set(prunedIDs)

            for node in toPrune {
                try deleteMessageRow(handle, chatID: chatID, messageID: node.id)
                try deleteBranchSelection(handle, chatID: chatID, parentID: node.id)
                selections.removeValue(forKey: node.id)
            }

            for node in toPrune {
                let normalizedParent = node.parentID.flatMap { tree.nodesByID[$0] != nil ? $0 : nil }
                if let p = normalizedParent, prunedIDSet.contains(p) {
                    continue
                }
                if selections[normalizedParent] == node.id {
                    let remainingSiblings = tree.siblings(ofParent: normalizedParent).filter { !prunedIDSet.contains($0) }
                    if let replacement = remainingSiblings.last {
                        try upsertBranchSelection(handle, chatID: chatID, parentID: normalizedParent, childID: replacement)
                        selections[normalizedParent] = replacement
                    } else {
                        try deleteBranchSelection(handle, chatID: chatID, parentID: normalizedParent)
                        selections.removeValue(forKey: normalizedParent)
                    }
                }
            }

            let remainingMessages = allMessages.filter { !prunedIDSet.contains($0.id) }
            let remainingTree = ConversationTree(
                nodes: remainingMessages,
                activeLeafID: frontierID,
                preferredChildByParentID: selections
            )
            let updatedSummary = Self.rebuildSummary(
                from: existing,
                activePath: remainingTree.activePath,
                latestSequence: existing.latestSequence,
                activeLeafID: frontierID,
                settleInFlightStatus: true
            )
            try updateChatRow(handle, summary: updatedSummary)
            return PureChatRecoveryFrontier(
                frontierMessageID: frontierID,
                prunedMessageIDs: prunedIDs,
                summary: updatedSummary
            )
        }
    }

    /// Switches the active branch to `messageID`, descending via sticky selections to the target leaf,
    /// persisting the updated selections and rebuilding the materialized summary atomically.
    @discardableResult
    public func switchBranch(
        to messageID: UUID,
        in chatID: PureChatID
    ) throws -> (summary: PureChatSummary, tree: ConversationTree<PureChatMessage>) {
        let handle = try requireHandle()
        return try withImmediateTransaction(handle) {
            guard let existing = try fetchChatRow(handle, id: chatID) else {
                throw PureChatError.chatNotFound(chatID)
            }
            let allMessages = try fetchAllMessages(handle, chatID: chatID)
            var selections = try fetchBranchSelections(handle, chatID: chatID)
            let currentTree = ConversationTree(
                nodes: allMessages,
                activeLeafID: existing.activeLeafID,
                preferredChildByParentID: selections
            )
            guard let plan = currentTree.switchPlan(to: messageID) else {
                throw PureChatError.messageNotFound(messageID)
            }

            for update in plan.selectionUpdates {
                try upsertBranchSelection(
                    handle,
                    chatID: chatID,
                    parentID: update.parentID,
                    childID: update.childID
                )
                selections[update.parentID] = update.childID
            }

            let updatedTree = ConversationTree(
                nodes: allMessages,
                activeLeafID: plan.resolvedLeafID,
                preferredChildByParentID: selections
            )
            let updatedSummary = Self.rebuildSummary(
                from: existing,
                activePath: updatedTree.activePath,
                latestSequence: existing.latestSequence,
                activeLeafID: plan.resolvedLeafID,
                settleInFlightStatus: true
            )
            try updateChatRow(handle, summary: updatedSummary)
            return (updatedSummary, updatedTree)
        }
    }

    /// Creates a brand-new standalone Pure Chat cloned linearly from `[root ... throughMessageID]`.
    @discardableResult
    public func forkChat(
        from sourceChatID: PureChatID,
        throughMessageID: UUID,
        newChatID: PureChatID = PureChatID(),
        title: String? = nil,
        createdAt: Date = Date()
    ) throws -> PureChatSummary {
        let handle = try requireHandle()
        return try withImmediateTransaction(handle) {
            guard let source = try fetchChatRow(handle, id: sourceChatID) else {
                throw PureChatError.chatNotFound(sourceChatID)
            }
            if try chatExists(handle, id: newChatID) {
                throw PureChatError.chatAlreadyExists(newChatID)
            }

            let sourceMessages = try fetchAllMessages(handle, chatID: sourceChatID)
            let sourceSelections = try fetchBranchSelections(handle, chatID: sourceChatID)
            let sourceTree = ConversationTree(
                nodes: sourceMessages,
                activeLeafID: source.activeLeafID,
                preferredChildByParentID: sourceSelections
            )
            guard sourceTree.node(id: throughMessageID) != nil else {
                throw PureChatError.messageNotFound(throughMessageID)
            }

            let prefix = sourceTree.forkPrefix(through: throughMessageID)
            guard !prefix.isEmpty else {
                throw PureChatError.invalidOperationTarget(reason: "Fork prefix is empty.")
            }

            let forkTitleSource: SessionTitleSource
            let effectiveTitle: String
            if let explicit = title?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                effectiveTitle = redactor?.redact(explicit) ?? explicit
                forkTitleSource = .user
            } else if source.hasTitle {
                let rawTitle = "\(source.title) (Fork)"
                effectiveTitle = redactor?.redact(rawTitle) ?? rawTitle
                forkTitleSource = source.titleSource == .user ? .user : .auto
            } else {
                effectiveTitle = ""
                forkTitleSource = .untitled
            }

            func rewriteAttachment(_ att: AttachmentDescriptor) -> AttachmentDescriptor {
                if let rewritten = WorkspaceStorageLayout.rewritePureChatAttachmentURI(
                    att.path,
                    from: sourceChatID.rawValue,
                    to: newChatID.rawValue
                ) {
                    return att.withRewrittenPath(rewritten)
                }
                return att
            }

            var clonedMessages: [PureChatMessage] = []
            clonedMessages.reserveCapacity(prefix.count)
            var previousID: UUID?
            for (idx, old) in prefix.enumerated() {
                let newID = UUID()
                let rewrittenToolResults = old.toolResults.map { res in
                    ToolResultRecord(
                        callID: res.callID,
                        toolName: res.toolName,
                        output: res.output,
                        isError: res.isError,
                        errorCode: res.errorCode,
                        offloadedPath: res.offloadedPath,
                        durationMilliseconds: res.durationMilliseconds,
                        metadata: res.metadata,
                        attachments: res.attachments.map(rewriteAttachment)
                    )
                }
                let cloned = PureChatMessage(
                    id: newID,
                    parentID: previousID,
                    chatID: newChatID,
                    sequence: Int64(idx + 1),
                    role: old.role,
                    text: old.text,
                    attachments: old.attachments.map(rewriteAttachment),
                    reasoningBlocks: old.reasoningBlocks,
                    toolCalls: old.toolCalls,
                    toolResults: rewrittenToolResults,
                    usage: old.usage,
                    modelID: old.modelID,
                    finishReason: old.finishReason,
                    turnStatus: old.turnStatus,
                    timestamp: old.timestamp
                )
                clonedMessages.append(cloned)
                previousID = newID
            }

            let baseSummary = PureChatSummary(
                id: newChatID,
                title: effectiveTitle,
                titleSource: forkTitleSource,
                createdAt: createdAt,
                updatedAt: createdAt,
                status: .idle,
                latestSequence: Int64(clonedMessages.count),
                activeLeafID: previousID,
                systemPrompt: source.systemPrompt
            )
            let finalSummary = Self.rebuildSummary(
                from: baseSummary,
                activePath: clonedMessages,
                latestSequence: Int64(clonedMessages.count),
                activeLeafID: previousID,
                updatedAt: createdAt,
                settleInFlightStatus: true
            )

            try insertChatRow(handle, summary: finalSummary)
            for msg in clonedMessages {
                try insertMessageRow(handle, message: msg)
                try upsertBranchSelection(handle, chatID: newChatID, parentID: msg.parentID, childID: msg.id)
            }
            return finalSummary
        }
    }

    // MARK: - Summary Rebuilder

    private static func rebuildSummary(
        from base: PureChatSummary,
        activePath: [PureChatMessage],
        latestSequence: Int64,
        activeLeafID: UUID?,
        updatedAt: Date? = nil,
        settleInFlightStatus: Bool
    ) -> PureChatSummary {
        var turnCount = 0
        var preview = ""
        var totalIn = 0
        var totalOut = 0
        var totalCached = 0
        var status: PureChatStatus = .idle
        var latestTS = updatedAt ?? base.updatedAt

        for msg in activePath {
            latestTS = max(latestTS, msg.timestamp)
            if msg.role != .tool && msg.role != .turnStatus {
                let p = PureChatSummary.makePreview(msg.text, attachments: msg.attachments)
                if !p.isEmpty { preview = p }
            }
            switch msg.role {
            case .user:
                turnCount += 1
                status = .running
            case .tool:
                status = .running
            case .assistant:
                if let usage = msg.usage {
                    totalIn += max(0, usage.inputTokens)
                    totalOut += max(0, usage.outputTokens)
                    totalCached += max(0, usage.cachedInputTokens)
                }
                switch msg.finishReason {
                case .toolCalls: status = .running
                case .cancelled: status = .cancelled
                case .error: status = .failed
                default: status = .idle
                }
            case .turnStatus:
                switch msg.turnStatus {
                case .failed: status = .failed
                case .cancelled: status = .cancelled
                case nil: status = .idle
                }
            }
        }

        if settleInFlightStatus && status == .running {
            status = .idle
        }

        return PureChatSummary(
            id: base.id,
            title: base.title,
            titleSource: base.titleSource,
            createdAt: base.createdAt,
            updatedAt: max(base.updatedAt, latestTS),
            status: status,
            latestSequence: latestSequence,
            activeLeafID: activeLeafID,
            turnCount: turnCount,
            lastMessagePreview: preview,
            totalInputTokens: totalIn,
            totalOutputTokens: totalOut,
            totalCachedInputTokens: totalCached,
            systemPrompt: base.systemPrompt
        )
    }

    // MARK: - Internal SQLite Helpers

    private func requireHandle() throws -> OpaquePointer {
        guard let handle = connection.handle else {
            throw PureChatError.storeClosed
        }
        return handle
    }

    private static func configureConnection(_ handle: OpaquePointer) throws {
        let mode = try querySingleString(handle, sql: "PRAGMA journal_mode = WAL;")
        guard mode.lowercased() == "wal" else {
            throw PureChatError.walModeNotEnabled(actualMode: mode)
        }
        try exec(handle, sql: "PRAGMA synchronous = NORMAL;")
        try exec(handle, sql: "PRAGMA foreign_keys = ON;")
        try exec(handle, sql: "PRAGMA busy_timeout = 5000;")
        try exec(handle, sql: "PRAGMA temp_store = MEMORY;")
    }

    private static func createSchemaIfNeeded(_ handle: OpaquePointer) throws {
        try exec(
            handle,
            sql: """
                CREATE TABLE IF NOT EXISTS pure_chats (
                    chat_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    title_source TEXT NOT NULL DEFAULT 'untitled',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    status TEXT NOT NULL DEFAULT 'idle',
                    latest_sequence INTEGER NOT NULL DEFAULT 0,
                    active_leaf_id TEXT,
                    turn_count INTEGER NOT NULL DEFAULT 0,
                    last_message_preview TEXT NOT NULL DEFAULT '',
                    total_input_tokens INTEGER NOT NULL DEFAULT 0,
                    total_output_tokens INTEGER NOT NULL DEFAULT 0,
                    total_cached_input_tokens INTEGER NOT NULL DEFAULT 0,
                    system_prompt TEXT
                );
                """
        )
        try exec(
            handle,
            sql: """
                CREATE INDEX IF NOT EXISTS idx_pure_chats_updated_at
                ON pure_chats(updated_at DESC, created_at DESC);
                """
        )
        try exec(
            handle,
            sql: """
                CREATE TABLE IF NOT EXISTS pure_chat_messages (
                    chat_id TEXT NOT NULL,
                    sequence INTEGER NOT NULL,
                    message_id TEXT NOT NULL UNIQUE,
                    parent_id TEXT,
                    role TEXT NOT NULL,
                    text TEXT NOT NULL,
                    attachments_json TEXT,
                    reasoning TEXT,
                    reasoning_signature TEXT,
                    reasoning_blocks_json TEXT,
                    tool_calls_json TEXT,
                    tool_results_json TEXT,
                    usage_json TEXT,
                    model_id TEXT,
                    finish_reason TEXT,
                    turn_status_json TEXT,
                    timestamp REAL NOT NULL,
                    PRIMARY KEY (chat_id, sequence),
                    FOREIGN KEY (chat_id) REFERENCES pure_chats(chat_id) ON DELETE CASCADE
                );
                """
        )
        try exec(
            handle,
            sql: """
                CREATE INDEX IF NOT EXISTS idx_pure_chat_messages_chat_parent
                ON pure_chat_messages(chat_id, parent_id, sequence ASC);
                """
        )
        try exec(
            handle,
            sql: """
                CREATE TABLE IF NOT EXISTS pure_chat_branch_selections (
                    chat_id TEXT NOT NULL,
                    parent_key TEXT NOT NULL,
                    selected_child_id TEXT NOT NULL,
                    PRIMARY KEY (chat_id, parent_key),
                    FOREIGN KEY (chat_id) REFERENCES pure_chats(chat_id) ON DELETE CASCADE
                );
                """
        )

        // Idempotent schema migrations for older local databases.
        if try !columnExists(handle, table: "pure_chats", column: "title_source") {
            try exec(handle, sql: "ALTER TABLE pure_chats ADD COLUMN title_source TEXT NOT NULL DEFAULT 'untitled';")
            try exec(
                handle,
                sql: """
                    UPDATE pure_chats
                    SET title = '', title_source = 'untitled'
                    WHERE TRIM(title) = ''
                       OR (turn_count = 0 AND TRIM(title) IN ('New Chat', '新对话'));
                    """
            )
            try exec(
                handle,
                sql: """
                    UPDATE pure_chats
                    SET title_source = 'user'
                    WHERE TRIM(title) != ''
                      AND title_source = 'untitled';
                    """
            )
        }
        if try !columnExists(handle, table: "pure_chat_messages", column: "attachments_json") {
            try exec(handle, sql: "ALTER TABLE pure_chat_messages ADD COLUMN attachments_json TEXT;")
        }
        if try !columnExists(handle, table: "pure_chat_messages", column: "turn_status_json") {
            try exec(handle, sql: "ALTER TABLE pure_chat_messages ADD COLUMN turn_status_json TEXT;")
        }
        if try !columnExists(handle, table: "pure_chat_messages", column: "reasoning_blocks_json") {
            try exec(handle, sql: "ALTER TABLE pure_chat_messages ADD COLUMN reasoning_blocks_json TEXT;")
        }
    }

    private static func columnExists(_ handle: OpaquePointer, table: String, column: String) throws -> Bool {
        let stmt = try prepare(handle, sql: "PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                if let name = columnOptionalText(stmt, index: 1), name == column {
                    return true
                }
            } else if rc == SQLITE_DONE {
                return false
            } else {
                throw makeSQLiteError(handle, operation: "columnExists", code: rc)
            }
        }
    }

    private func withImmediateTransaction<T>(_ handle: OpaquePointer, _ body: () throws -> T) throws -> T {
        try Self.exec(handle, sql: "BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try Self.exec(handle, sql: "COMMIT;")
            if let refreshed = try? Self.fetchAllChats(handle) {
                chatsBroadcaster.send(refreshed)
            }
            return result
        } catch {
            _ = try? Self.exec(handle, sql: "ROLLBACK;")
            throw error
        }
    }

    private static func fetchAllChats(_ handle: OpaquePointer) throws -> [PureChatSummary] {
        let sql = """
            SELECT chat_id, title, created_at, updated_at, status, latest_sequence,
                   active_leaf_id, turn_count, last_message_preview, total_input_tokens,
                   total_output_tokens, total_cached_input_tokens, system_prompt, title_source
            FROM pure_chats
            ORDER BY updated_at DESC, created_at DESC;
            """
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }

        var results: [PureChatSummary] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(try decodeChatRow(stmt))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw makeSQLiteError(handle, operation: "listChats", code: rc)
            }
        }
        return results
    }

    private func chatExists(_ handle: OpaquePointer, id: PureChatID) throws -> Bool {
        let stmt = try Self.prepare(handle, sql: "SELECT 1 FROM pure_chats WHERE chat_id = ? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: id.uuidString)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        throw Self.makeSQLiteError(handle, operation: "chatExists", code: rc)
    }

    private func messageExistsInChat(_ handle: OpaquePointer, chatID: PureChatID, messageID: UUID) throws -> Bool {
        let stmt = try Self.prepare(
            handle,
            sql: "SELECT 1 FROM pure_chat_messages WHERE chat_id = ? AND message_id = ? LIMIT 1;"
        )
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: chatID.uuidString)
        try Self.bindText(handle, stmt: stmt, index: 2, value: messageID.uuidString.lowercased())
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        throw Self.makeSQLiteError(handle, operation: "messageExistsInChat", code: rc)
    }

    private func fetchChatRow(_ handle: OpaquePointer, id: PureChatID) throws -> PureChatSummary? {
        let sql = """
            SELECT chat_id, title, created_at, updated_at, status, latest_sequence,
                   active_leaf_id, turn_count, last_message_preview, total_input_tokens,
                   total_output_tokens, total_cached_input_tokens, system_prompt, title_source
            FROM pure_chats
            WHERE chat_id = ?
            LIMIT 1;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: id.uuidString)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return try Self.decodeChatRow(stmt) }
        if rc == SQLITE_DONE { return nil }
        throw Self.makeSQLiteError(handle, operation: "fetchChatRow", code: rc)
    }

    private func insertChatRow(_ handle: OpaquePointer, summary: PureChatSummary) throws {
        let sql = """
            INSERT INTO pure_chats (
                chat_id, title, created_at, updated_at, status, latest_sequence,
                active_leaf_id, turn_count, last_message_preview, total_input_tokens,
                total_output_tokens, total_cached_input_tokens, system_prompt, title_source
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: summary.id.uuidString)
        try Self.bindText(handle, stmt: stmt, index: 2, value: summary.title)
        try Self.bindDouble(handle, stmt: stmt, index: 3, value: summary.createdAt.timeIntervalSinceReferenceDate)
        try Self.bindDouble(handle, stmt: stmt, index: 4, value: summary.updatedAt.timeIntervalSinceReferenceDate)
        try Self.bindText(handle, stmt: stmt, index: 5, value: summary.status.rawValue)
        try Self.bindInt64(handle, stmt: stmt, index: 6, value: summary.latestSequence)
        try Self.bindOptionalText(handle, stmt: stmt, index: 7, value: summary.activeLeafID?.uuidString.lowercased())
        try Self.bindInt64(handle, stmt: stmt, index: 8, value: Int64(summary.turnCount))
        try Self.bindText(handle, stmt: stmt, index: 9, value: summary.lastMessagePreview)
        try Self.bindInt64(handle, stmt: stmt, index: 10, value: Int64(summary.totalInputTokens))
        try Self.bindInt64(handle, stmt: stmt, index: 11, value: Int64(summary.totalOutputTokens))
        try Self.bindInt64(handle, stmt: stmt, index: 12, value: Int64(summary.totalCachedInputTokens))
        try Self.bindOptionalText(handle, stmt: stmt, index: 13, value: summary.systemPrompt)
        try Self.bindText(handle, stmt: stmt, index: 14, value: summary.titleSource.rawValue)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "insertChatRow", code: rc)
        }
    }

    private func updateChatRow(_ handle: OpaquePointer, summary: PureChatSummary) throws {
        let sql = """
            UPDATE pure_chats
            SET title = ?,
                updated_at = ?,
                status = ?,
                latest_sequence = ?,
                active_leaf_id = ?,
                turn_count = ?,
                last_message_preview = ?,
                total_input_tokens = ?,
                total_output_tokens = ?,
                total_cached_input_tokens = ?,
                system_prompt = ?,
                title_source = ?
            WHERE chat_id = ?;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: summary.title)
        try Self.bindDouble(handle, stmt: stmt, index: 2, value: summary.updatedAt.timeIntervalSinceReferenceDate)
        try Self.bindText(handle, stmt: stmt, index: 3, value: summary.status.rawValue)
        try Self.bindInt64(handle, stmt: stmt, index: 4, value: summary.latestSequence)
        try Self.bindOptionalText(handle, stmt: stmt, index: 5, value: summary.activeLeafID?.uuidString.lowercased())
        try Self.bindInt64(handle, stmt: stmt, index: 6, value: Int64(summary.turnCount))
        try Self.bindText(handle, stmt: stmt, index: 7, value: summary.lastMessagePreview)
        try Self.bindInt64(handle, stmt: stmt, index: 8, value: Int64(summary.totalInputTokens))
        try Self.bindInt64(handle, stmt: stmt, index: 9, value: Int64(summary.totalOutputTokens))
        try Self.bindInt64(handle, stmt: stmt, index: 10, value: Int64(summary.totalCachedInputTokens))
        try Self.bindOptionalText(handle, stmt: stmt, index: 11, value: summary.systemPrompt)
        try Self.bindText(handle, stmt: stmt, index: 12, value: summary.titleSource.rawValue)
        try Self.bindText(handle, stmt: stmt, index: 13, value: summary.id.uuidString)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "updateChatRow", code: rc)
        }
    }

    private func upsertBranchSelection(
        _ handle: OpaquePointer,
        chatID: PureChatID,
        parentID: UUID?,
        childID: UUID
    ) throws {
        let sql = """
            INSERT INTO pure_chat_branch_selections (chat_id, parent_key, selected_child_id)
            VALUES (?, ?, ?)
            ON CONFLICT(chat_id, parent_key)
            DO UPDATE SET selected_child_id = excluded.selected_child_id;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: chatID.uuidString)
        try Self.bindText(handle, stmt: stmt, index: 2, value: ConversationTree<PureChatMessage>.selectionKey(for: parentID))
        try Self.bindText(handle, stmt: stmt, index: 3, value: childID.uuidString.lowercased())
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "upsertBranchSelection", code: rc)
        }
    }

    private func deleteMessageRow(
        _ handle: OpaquePointer,
        chatID: PureChatID,
        messageID: UUID
    ) throws {
        let sql = "DELETE FROM pure_chat_messages WHERE chat_id = ? AND message_id = ?;"
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: chatID.uuidString)
        try Self.bindText(handle, stmt: stmt, index: 2, value: messageID.uuidString.lowercased())
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "deleteMessageRow", code: rc)
        }
    }

    private func deleteBranchSelection(
        _ handle: OpaquePointer,
        chatID: PureChatID,
        parentID: UUID?
    ) throws {
        let sql = "DELETE FROM pure_chat_branch_selections WHERE chat_id = ? AND parent_key = ?;"
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: chatID.uuidString)
        try Self.bindText(handle, stmt: stmt, index: 2, value: ConversationTree<PureChatMessage>.selectionKey(for: parentID))
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "deleteBranchSelection", code: rc)
        }
    }

    private func fetchBranchSelections(
        _ handle: OpaquePointer,
        chatID: PureChatID
    ) throws -> [UUID?: UUID] {
        let sql = """
            SELECT parent_key, selected_child_id
            FROM pure_chat_branch_selections
            WHERE chat_id = ?;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: chatID.uuidString)

        var map: [UUID?: UUID] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                let parentKey = try Self.columnText(stmt, index: 0)
                let childRaw = try Self.columnText(stmt, index: 1)
                guard let childID = UUID(uuidString: childRaw) else {
                    throw PureChatError.sqliteError(operation: "fetchBranchSelections", code: -1, message: "Invalid child UUID '\(childRaw)'")
                }
                map[ConversationTree<PureChatMessage>.parentID(fromSelectionKey: parentKey)] = childID
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw Self.makeSQLiteError(handle, operation: "fetchBranchSelections", code: rc)
            }
        }
        return map
    }

    private func insertMessageRow(_ handle: OpaquePointer, message: PureChatMessage) throws {
        let sql = """
            INSERT INTO pure_chat_messages (
                chat_id, sequence, message_id, parent_id, role, text, attachments_json, reasoning,
                reasoning_signature, reasoning_blocks_json, tool_calls_json, tool_results_json,
                usage_json, model_id, finish_reason, turn_status_json, timestamp
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }

        let attachmentsJSON: String?
        if !message.attachments.isEmpty {
            let data = try encoder.encode(message.attachments)
            attachmentsJSON = String(decoding: data, as: UTF8.self)
        } else {
            attachmentsJSON = nil
        }

        let reasoningBlocksJSON: String?
        if !message.reasoningBlocks.isEmpty {
            let data = try encoder.encode(message.reasoningBlocks)
            reasoningBlocksJSON = String(decoding: data, as: UTF8.self)
        } else {
            reasoningBlocksJSON = nil
        }

        let toolCallsJSON: String?
        if !message.toolCalls.isEmpty {
            let data = try encoder.encode(message.toolCalls)
            toolCallsJSON = String(decoding: data, as: UTF8.self)
        } else {
            toolCallsJSON = nil
        }

        let toolResultsJSON: String?
        if !message.toolResults.isEmpty {
            let data = try encoder.encode(message.toolResults)
            toolResultsJSON = String(decoding: data, as: UTF8.self)
        } else {
            toolResultsJSON = nil
        }

        let usageJSON: String?
        if let usage = message.usage {
            let data = try encoder.encode(usage)
            usageJSON = String(decoding: data, as: UTF8.self)
        } else {
            usageJSON = nil
        }

        let turnStatusJSON: String?
        if let turnStatus = message.turnStatus {
            let data = try encoder.encode(turnStatus)
            turnStatusJSON = String(decoding: data, as: UTF8.self)
        } else {
            turnStatusJSON = nil
        }

        try Self.bindText(handle, stmt: stmt, index: 1, value: message.chatID.uuidString)
        try Self.bindInt64(handle, stmt: stmt, index: 2, value: message.sequence)
        try Self.bindText(handle, stmt: stmt, index: 3, value: message.id.uuidString.lowercased())
        try Self.bindOptionalText(handle, stmt: stmt, index: 4, value: message.parentID?.uuidString.lowercased())
        try Self.bindText(handle, stmt: stmt, index: 5, value: message.role.rawValue)
        try Self.bindText(handle, stmt: stmt, index: 6, value: message.text)
        try Self.bindOptionalText(handle, stmt: stmt, index: 7, value: attachmentsJSON)
        try Self.bindOptionalText(handle, stmt: stmt, index: 8, value: message.reasoning)
        try Self.bindOptionalText(handle, stmt: stmt, index: 9, value: nil)
        try Self.bindOptionalText(handle, stmt: stmt, index: 10, value: reasoningBlocksJSON)
        try Self.bindOptionalText(handle, stmt: stmt, index: 11, value: toolCallsJSON)
        try Self.bindOptionalText(handle, stmt: stmt, index: 12, value: toolResultsJSON)
        try Self.bindOptionalText(handle, stmt: stmt, index: 13, value: usageJSON)
        try Self.bindOptionalText(handle, stmt: stmt, index: 14, value: message.modelID)
        try Self.bindOptionalText(handle, stmt: stmt, index: 15, value: message.finishReason?.rawValue)
        try Self.bindOptionalText(handle, stmt: stmt, index: 16, value: turnStatusJSON)
        try Self.bindDouble(handle, stmt: stmt, index: 17, value: message.timestamp.timeIntervalSinceReferenceDate)

        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw Self.makeSQLiteError(handle, operation: "insertMessageRow", code: rc)
        }
    }

    private func fetchAllMessages(
        _ handle: OpaquePointer,
        chatID: PureChatID
    ) throws -> [PureChatMessage] {
        let sql = """
            SELECT message_id, parent_id, chat_id, sequence, role, text, attachments_json, reasoning,
                   reasoning_signature, reasoning_blocks_json, tool_calls_json, tool_results_json,
                   usage_json, model_id, finish_reason, turn_status_json, timestamp
            FROM pure_chat_messages
            WHERE chat_id = ?
            ORDER BY sequence ASC;
            """
        let stmt = try Self.prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        try Self.bindText(handle, stmt: stmt, index: 1, value: chatID.uuidString)

        var results: [PureChatMessage] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(try decodeMessageRow(stmt))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw Self.makeSQLiteError(handle, operation: "fetchAllMessages", code: rc)
            }
        }
        return results
    }

    private static func decodeChatRow(_ stmt: OpaquePointer) throws -> PureChatSummary {
        let idRaw = try Self.columnText(stmt, index: 0)
        guard let id = PureChatID(uuidString: idRaw) else {
            throw PureChatError.sqliteError(operation: "decodeChatRow", code: -1, message: "Invalid UUID '\(idRaw)'")
        }
        let title = try Self.columnText(stmt, index: 1)
        let createdAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 2))
        let updatedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 3))
        let statusRaw = try Self.columnText(stmt, index: 4)
        let status = PureChatStatus(rawValue: statusRaw) ?? .idle
        let latestSequence = sqlite3_column_int64(stmt, 5)
        let activeLeafID = Self.columnOptionalText(stmt, index: 6).flatMap(UUID.init(uuidString:))
        let turnCount = Int(sqlite3_column_int64(stmt, 7))
        let preview = try Self.columnText(stmt, index: 8)
        let totalIn = Int(sqlite3_column_int64(stmt, 9))
        let totalOut = Int(sqlite3_column_int64(stmt, 10))
        let totalCached = Int(sqlite3_column_int64(stmt, 11))
        let systemPrompt = Self.columnOptionalText(stmt, index: 12)
        let titleSourceRaw = Self.columnOptionalText(stmt, index: 13)
        let titleSource = titleSourceRaw.flatMap(SessionTitleSource.init(rawValue:))
            ?? (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .untitled : .user)

        return PureChatSummary(
            id: id,
            title: title,
            titleSource: titleSource,
            createdAt: createdAt,
            updatedAt: updatedAt,
            status: status,
            latestSequence: latestSequence,
            activeLeafID: activeLeafID,
            turnCount: turnCount,
            lastMessagePreview: preview,
            totalInputTokens: totalIn,
            totalOutputTokens: totalOut,
            totalCachedInputTokens: totalCached,
            systemPrompt: systemPrompt
        )
    }

    private func decodeMessageRow(_ stmt: OpaquePointer) throws -> PureChatMessage {
        let msgIDRaw = try Self.columnText(stmt, index: 0)
        let parentID = Self.columnOptionalText(stmt, index: 1).flatMap(UUID.init(uuidString:))
        let chatIDRaw = try Self.columnText(stmt, index: 2)
        guard let msgID = UUID(uuidString: msgIDRaw), let chatID = PureChatID(uuidString: chatIDRaw) else {
            throw PureChatError.sqliteError(operation: "decodeMessageRow", code: -1, message: "Invalid message UUID")
        }
        let sequence = sqlite3_column_int64(stmt, 3)
        let roleRaw = try Self.columnText(stmt, index: 4)
        let role = PureChatRole(rawValue: roleRaw) ?? .user
        let text = try Self.columnText(stmt, index: 5)
        let attachments = AttachmentDescriptorCoding.decodeJSONString(Self.columnOptionalText(stmt, index: 6))
        let legacyReasoning = Self.columnOptionalText(stmt, index: 7)
        let legacyReasoningSignature = Self.columnOptionalText(stmt, index: 8)
        let reasoningBlocks: [LLMReasoningBlock]
        if let blocksJSON = Self.columnOptionalText(stmt, index: 9),
           let data = blocksJSON.data(using: .utf8),
           let decoded = try? decoder.decode([LLMReasoningBlock].self, from: data) {
            reasoningBlocks = decoded
        } else if let legacyReasoning, !legacyReasoning.isEmpty {
            let origin: LLMProtocolKind? = (legacyReasoningSignature?.isEmpty == false) ? .anthropicMessages : nil
            reasoningBlocks = [
                LLMReasoningBlock(
                    origin: origin,
                    kind: .thought,
                    text: legacyReasoning,
                    opaqueToken: legacyReasoningSignature
                )
            ]
        } else {
            reasoningBlocks = []
        }
        let toolCalls: [ToolCallRecord]
        if let callsJSON = Self.columnOptionalText(stmt, index: 10),
           let data = callsJSON.data(using: .utf8),
           let decoded = try? decoder.decode([ToolCallRecord].self, from: data) {
            toolCalls = decoded
        } else {
            toolCalls = []
        }
        let toolResults: [ToolResultRecord]
        if let resultsJSON = Self.columnOptionalText(stmt, index: 11),
           let data = resultsJSON.data(using: .utf8),
           let decoded = try? decoder.decode([ToolResultRecord].self, from: data) {
            toolResults = decoded
        } else {
            toolResults = []
        }
        let usage: TokenUsage?
        if let usageJSON = Self.columnOptionalText(stmt, index: 12),
           let data = usageJSON.data(using: .utf8) {
            usage = try? decoder.decode(TokenUsage.self, from: data)
        } else {
            usage = nil
        }
        let modelID = Self.columnOptionalText(stmt, index: 13)
        let finishReason = Self.columnOptionalText(stmt, index: 14).flatMap(AssistantFinishReason.init(rawValue:))
        let turnStatus: PureChatTurnStatus?
        if let statusJSON = Self.columnOptionalText(stmt, index: 15),
           let data = statusJSON.data(using: .utf8) {
            turnStatus = try? decoder.decode(PureChatTurnStatus.self, from: data)
        } else {
            turnStatus = nil
        }
        let timestamp = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 16))

        return PureChatMessage(
            id: msgID,
            parentID: parentID,
            chatID: chatID,
            sequence: sequence,
            role: role,
            text: text,
            attachments: attachments,
            reasoningBlocks: reasoningBlocks,
            toolCalls: toolCalls,
            toolResults: toolResults,
            usage: usage,
            modelID: modelID,
            finishReason: finishReason,
            turnStatus: turnStatus,
            timestamp: timestamp
        )
    }

    // MARK: - Low-Level SQLite Bindings

    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func exec(_ handle: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            if let errMsg { sqlite3_free(errMsg) }
            throw PureChatError.sqliteError(operation: "exec", code: rc, message: message)
        }
    }

    private static func prepare(_ handle: OpaquePointer, sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            throw makeSQLiteError(handle, operation: "prepare", code: rc)
        }
        return prepared
    }

    private static func querySingleString(_ handle: OpaquePointer, sql: String) throws -> String {
        let stmt = try prepare(handle, sql: sql)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            throw makeSQLiteError(handle, operation: "querySingleString", code: rc)
        }
        return try columnText(stmt, index: 0)
    }

    private static func bindText(_ handle: OpaquePointer, stmt: OpaquePointer, index: Int32, value: String) throws {
        let rc = sqlite3_bind_text(stmt, index, value, -1, transientDestructor)
        guard rc == SQLITE_OK else { throw makeSQLiteError(handle, operation: "bindText", code: rc) }
    }

    private static func bindOptionalText(_ handle: OpaquePointer, stmt: OpaquePointer, index: Int32, value: String?) throws {
        if let value {
            try bindText(handle, stmt: stmt, index: index, value: value)
        } else {
            let rc = sqlite3_bind_null(stmt, index)
            guard rc == SQLITE_OK else { throw makeSQLiteError(handle, operation: "bindNull", code: rc) }
        }
    }

    private static func bindInt64(_ handle: OpaquePointer, stmt: OpaquePointer, index: Int32, value: Int64) throws {
        let rc = sqlite3_bind_int64(stmt, index, value)
        guard rc == SQLITE_OK else { throw makeSQLiteError(handle, operation: "bindInt64", code: rc) }
    }

    private static func bindDouble(_ handle: OpaquePointer, stmt: OpaquePointer, index: Int32, value: Double) throws {
        let rc = sqlite3_bind_double(stmt, index, value)
        guard rc == SQLITE_OK else { throw makeSQLiteError(handle, operation: "bindDouble", code: rc) }
    }

    private static func columnText(_ stmt: OpaquePointer, index: Int32) throws -> String {
        guard let ptr = sqlite3_column_text(stmt, index) else {
            return ""
        }
        return String(cString: ptr)
    }

    private static func columnOptionalText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: ptr)
    }

    private static func makeSQLiteError(_ handle: OpaquePointer, operation: String, code: Int32) -> PureChatError {
        PureChatError.sqliteError(operation: operation, code: code, message: String(cString: sqlite3_errmsg(handle)))
    }
}
