import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import os
import SQLite3
import Testing

@Suite("PureChat Independent Store & Engine (Zero Runtime, Zero Tools)")
struct PureChatTests {
    private func makeTempDir(_ name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("PureChatStore persists WAL chats/messages across reopen and redacts secrets")
    func storePersistenceAndRedaction() async throws {
        let dir = makeTempDir("pure-chat-store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("pure_chats.sqlite")

        let redactor = try Redactor()
        redactor.registerSecret("sk-purechat-secret-9999")
        let chatID = PureChatID()

        do {
            let store = try PureChatStore(databaseURL: dbURL, redactor: redactor)
            #expect(try await store.journalMode().lowercased() == "wal")

            let created = try await store.createChat(id: chatID, title: "Key sk-purechat-secret-9999")
            #expect(!created.title.contains("sk-purechat-secret-9999"))

            let (u1, _) = try await store.appendMessage(role: .user, text: "First question", to: chatID)
            let (a1, s1) = try await store.appendMessage(
                role: .assistant,
                text: "First answer",
                reasoningBlocks: [LLMReasoningBlock(origin: nil, kind: .thought, text: "Thinking...")],
                usage: TokenUsage(inputTokens: 100, outputTokens: 25, cachedInputTokens: 40),
                modelID: "test-model",
                finishReason: .stop,
                to: chatID
            )
            #expect(u1.sequence == 1)
            #expect(a1.sequence == 2)
            #expect(s1.turnCount == 1)
            #expect(s1.totalInputTokens == 100)
            #expect(s1.totalCachedInputTokens == 40)

            try await store.checkpointWAL()
            try await store.close()
        }

        let reopened = try PureChatStore(databaseURL: dbURL, redactor: redactor)
        defer { Task { try? await reopened.close() } }
        let restored = try #require(try await reopened.summary(for: chatID))
        #expect(restored.latestSequence == 2)
        #expect(restored.totalOutputTokens == 25)
        let msgs = try await reopened.activePathMessages(for: chatID)
        #expect(msgs.map(\.text) == ["First question", "First answer"])

        // Simulate abrupt process kill while a chat was `.running` and verify boot reconciliation clears it.
        _ = try await reopened.updateStatus(.running, for: chatID)
        let reconciled = try await reopened.reconcileInterruptedChatsOnBoot()
        #expect(reconciled == 1)
        #expect(try await reopened.summary(for: chatID)?.status == .cancelled)

        try await reopened.deleteChat(chatID)
        #expect(try await reopened.summary(for: chatID) == nil)
    }

    @Test("PureChatEngine streams multi-turn replies with zero tools, zero runtime context, and stable KV prefix")
    func engineStreamsWithoutToolsOrRuntime() async throws {
        let dir = makeTempDir("pure-chat-engine")
        defer { try? FileManager.default.removeItem(at: dir) }

        let redactor = try Redactor()
        let store = try PureChatStore(databaseURL: dir.appendingPathComponent("pure_chats.sqlite"), redactor: redactor)
        defer { Task { try? await store.close() } }

        let chat = try await store.createChat(title: "Clean Pure Chat")
        let mockLLM = MockLLMProvider()
        let engine = PureChatEngine(
            chatID: chat.id,
            llmProvider: mockLLM,
            store: store,
            redactor: redactor,
            configuration: PureChatEngineConfiguration(
                baseSystemPrompt: PureChatEngineConfiguration.defaultSystemPrompt,
                maxOutputTokens: 2048,
                enablePromptCaching: true
            )
        )
        _ = try await engine.syncFromStore()

        mockLLM.enqueueText("Hello cleanly!", usage: TokenUsage(inputTokens: 90, outputTokens: 12, cachedInputTokens: 0))
        let turn1 = try await engine.sendPrompt("Hi")
        #expect(turn1.finalText == "Hello cleanly!")
        #expect(turn1.finishReason == .stop)

        // Hallucinated tool calls must be ignored completely without executing any tools.
        mockLLM.enqueue { _, _ in
            [
                .textDelta("Pure text reply"),
                .toolCallDelta(
                    LLMToolCallDelta(
                        index: 0,
                        callID: "call_fake",
                        toolName: "shell_exec",
                        argumentsDelta: #"{"command":"ls"}"#
                    )
                ),
                .usage(TokenUsage(inputTokens: 150, outputTokens: 18, cachedInputTokens: 80)),
                .finishReason(.toolCalls),
            ]
        }
        let turn2 = try await engine.sendPrompt("Second turn")
        #expect(turn2.finalText == "Pure text reply")
        #expect(turn2.finishReason == .stop)

        let requests = mockLLM.recordedRequests
        #expect(requests.count == 2)
        for req in requests {
            #expect(req.tools.isEmpty)
            #expect(req.toolCacheControl == nil)
            let systemText = req.systemBlocks.map(\.text).joined(separator: "\n")
            #expect(!systemText.contains("## Runtime Environment"))
            #expect(systemText.contains("AI assistant"))
            for message in req.messages {
                for block in message.blocks {
                    if case .text(let text) = block {
                        #expect(!text.contains("<runtime_context>"))
                    }
                }
            }
        }
        #expect(requests[0].staticPrefixFingerprint == requests[1].staticPrefixFingerprint)
        // Second turn should pin a rolling cache breakpoint on the latest settled history message.
        #expect(requests[1].messages.count == 3)
        #expect(requests[1].messages[1].cacheControl == .ephemeral)
    }

    @Test("PureChatStore hydrates currentChats synchronously on open and keeps it synced across commits")
    func synchronousSnapshotHydrationAndUpdates() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-purechat-sync-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("pure_chats.sqlite")

        let store = try PureChatStore(databaseURL: dbURL)
        #expect(store.currentChats.isEmpty)

        let first = try await store.createChat(title: "First Chat")
        #expect(store.currentChats.map(\.id) == [first.id])

        // Failed duplicate create must roll back and leave currentChats untouched.
        await #expect(throws: PureChatError.chatAlreadyExists(first.id)) {
            _ = try await store.createChat(id: first.id, title: "Duplicate")
        }
        #expect(store.currentChats.map(\.title) == ["First Chat"])

        _ = try await store.renameChat(first.id, title: "Renamed Chat")
        #expect(store.currentChats.first?.title == "Renamed Chat")
        try await store.close()

        // Reopening must expose the persisted chat list synchronously before any async call.
        let reopened = try PureChatStore(databaseURL: dbURL)
        #expect(reopened.currentChats.map(\.id) == [first.id])
        #expect(reopened.currentChats.first?.title == "Renamed Chat")

        try await reopened.deleteChat(first.id)
        #expect(reopened.currentChats.isEmpty)
        try await reopened.close()
    }

    @Test("PureChatEngine supports FIFO queuing, mid-stream steering, and hold-on-stop without dropping queued messages")
    func pureChatQueueAndSteerLifecycle() async throws {
        let dir = makeTempDir("pure-chat-queue-steer")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try PureChatStore(databaseURL: dir.appendingPathComponent("pure_chats.sqlite"))
        defer { Task { try? await store.close() } }

        let chat = try await store.createChat(title: "Queue Pure Chat")
        let mockLLM = MockLLMProvider()
        let engine = PureChatEngine(chatID: chat.id, llmProvider: mockLLM, store: store)
        _ = try await engine.syncFromStore()

        // 1. Mid-stream steering interrupts stream 1, preserves partial text, injects steered prompt, then drains remaining follow-up.
        let streamedFirst = OSAllocatedUnfairLock(initialState: false)
        mockLLM.enqueueStreaming { _, _, yield in
            yield(.textDelta("Partial pure reply..."))
            streamedFirst.withLock { $0 = true }
            try await Task.sleep(for: .seconds(10))
            yield(.finishReason(.stop))
        }
        mockLLM.enqueue { _, request in
            let texts = request.messages.flatMap(\.blocks).compactMap { block -> String? in
                if case .text(let t) = block { return t }
                return nil
            }
            #expect(texts.contains { $0.contains("Partial pure reply...") })
            #expect(texts.contains { $0.contains("Steer immediately") })
            return [
                .textDelta("Steered pure answer."),
                .usage(TokenUsage(inputTokens: 80, outputTokens: 12, cachedInputTokens: 20)),
                .finishReason(.stop),
            ]
        }
        mockLLM.enqueueText("Follow-up pure answer.")

        let turn1Task = Task { try await engine.sendPrompt("Initial prompt") }
        while !streamedFirst.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        while engine.currentSnapshot.streaming?.accumulatedText.isEmpty ?? true {
            try await Task.sleep(for: .milliseconds(5))
        }

        let followUpID = try await engine.enqueuePrompt("Follow-up prompt")
        let steerID = try await engine.enqueuePrompt("Steer immediately")
        #expect(engine.currentSnapshot.queuedPrompts.map(\.id) == [followUpID, steerID])

        let promoted = await engine.promoteQueuedPromptToSteer(id: steerID)
        #expect(promoted)

        let turn1Summary = try await turn1Task.value
        #expect(turn1Summary.finalText == "Steered pure answer.")

        while engine.currentSnapshot.hasActiveExecutionOrDrain {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(engine.currentSnapshot.phase == .idle)
        #expect(engine.currentSnapshot.queuedPrompts.isEmpty)

        // 2. User stop holds remaining queue instead of dropping it, and resume drains it.
        let startedSlow = OSAllocatedUnfairLock(initialState: false)
        mockLLM.enqueueStreaming { _, _, _ in
            startedSlow.withLock { $0 = true }
            try await Task.sleep(for: .seconds(10))
        }
        mockLLM.enqueueText("Resumed pure reply.")

        let slowTask = Task { try await engine.sendPrompt("Slow turn") }
        while !startedSlow.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let heldID = try await engine.enqueuePrompt("Keep me after stop")
        await engine.cancelCurrentTurn(reason: "User stopped", clearQueue: false)
        _ = try? await slowTask.value

        #expect(engine.currentSnapshot.isQueueHeld == true)
        #expect(engine.currentSnapshot.hasActiveExecutionOrDrain == false)
        #expect(engine.currentSnapshot.queuedPrompts.map(\.id) == [heldID])

        await engine.resumeQueuedPrompts()
        while engine.currentSnapshot.hasActiveExecutionOrDrain {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(engine.currentSnapshot.phase == .idle)
        #expect(engine.currentSnapshot.queuedPrompts.isEmpty)
        #expect(engine.currentSnapshot.isQueueHeld == false)
    }

    // MARK: - Error, Stop Preservation, Migration & Continue Parity Tests

    @Test("PureChatStore migrates legacy database lacking turn_status_json and persists .turnStatus across reopen")
    func storeMigratesLegacySchemaAndPersistsTurnStatus() async throws {
        let dir = makeTempDir("pure-chat-migration")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("legacy_pure_chats.sqlite")

        // Create a pre-refactor legacy schema without `turn_status_json`.
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let createLegacySQL = """
            CREATE TABLE pure_chats (
                chat_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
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
            CREATE TABLE pure_chat_messages (
                chat_id TEXT NOT NULL,
                sequence INTEGER NOT NULL,
                message_id TEXT NOT NULL UNIQUE,
                parent_id TEXT,
                role TEXT NOT NULL,
                text TEXT NOT NULL,
                attachments_json TEXT,
                reasoning TEXT,
                reasoning_signature TEXT,
                tool_calls_json TEXT,
                tool_results_json TEXT,
                usage_json TEXT,
                model_id TEXT,
                finish_reason TEXT,
                timestamp REAL NOT NULL,
                PRIMARY KEY (chat_id, sequence)
            );
            """
        #expect(sqlite3_exec(db, createLegacySQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let redactor = try Redactor()
        let chatID = PureChatID()
        let failure = TurnFailedEvent(
            domain: .fatalTurn,
            category: .authentication,
            code: "http_401",
            message: "Invalid key",
            httpStatusCode: 401,
            isRetryable: false
        )

        do {
            let store = try PureChatStore(databaseURL: dbURL, redactor: redactor)
            _ = try await store.createChat(id: chatID, title: "Migrated Chat")
            _ = try await store.appendMessage(role: .user, text: "Hello", to: chatID)
            let (statusMsg, _) = try await store.appendTurnStatus(.failed(failure), to: chatID)
            #expect(statusMsg.role == .turnStatus)
            #expect(statusMsg.turnStatus == .failed(failure))
            try await store.checkpointWAL()
            try await store.close()
        }

        // Reopen cleanly — migration must be idempotent and `.turnStatus` must survive.
        let reopened = try PureChatStore(databaseURL: dbURL, redactor: redactor)
        defer { Task { try? await reopened.close() } }
        let messages = try await reopened.activePathMessages(for: chatID)
        #expect(messages.count == 2)
        #expect(messages[1].role == .turnStatus)
        #expect(messages[1].turnStatus == .failed(failure))
    }

    @Test("PureChatEngine preserves partial text on Stop, persists .turnStatus on error, filters it from LLM requests, and supports continueResponse")
    func engineStopFailureFilteringAndContinueParity() async throws {
        let dir = makeTempDir("pure-chat-error-parity")
        defer { try? FileManager.default.removeItem(at: dir) }

        let redactor = try Redactor()
        let store = try PureChatStore(databaseURL: dir.appendingPathComponent("pure_chats.sqlite"), redactor: redactor)
        defer { Task { try? await store.close() } }

        let chat = try await store.createChat(title: "Parity Chat")
        let mockLLM = MockLLMProvider()
        let engine = PureChatEngine(
            chatID: chat.id,
            llmProvider: mockLLM,
            store: store,
            redactor: redactor,
            retryPolicy: LLMRetryPolicy(maxAttempts: 2, baseDelayMilliseconds: 1, maxDelayMilliseconds: 5, jitterFraction: 0),
            retrySleep: { _ in },
            retryRandomUnit: { 0.5 }
        )

        // 1. User Stop preserves partial assistant output + persists `.turnStatus(.cancelled)`.
        let streamed = OSAllocatedUnfairLock(initialState: false)
        mockLLM.enqueueStreaming { _, _, yield in
            yield(.textDelta("Partial pure chat answer"))
            streamed.withLock { $0 = true }
            try await Task.sleep(for: .seconds(10))
        }

        let stopTask = Task { try await engine.sendPrompt("Tell me a story") }
        while !streamed.withLock({ $0 }) || (engine.currentSnapshot.streaming?.accumulatedText.isEmpty ?? true) {
            try await Task.sleep(for: .milliseconds(5))
        }
        await engine.cancelCurrentTurn(reason: "User pressed stop")
        _ = try? await stopTask.value

        let afterStop = try await store.activePathMessages(for: chat.id)
        let partialAssistant = try #require(afterStop.last { $0.role == .assistant })
        #expect(partialAssistant.text == "Partial pure chat answer")
        #expect(partialAssistant.finishReason == .cancelled)
        let stopStatus = try #require(afterStop.last { $0.role == .turnStatus })
        if case .cancelled = stopStatus.turnStatus {
            // Expected
        } else {
            Issue.record("Expected .cancelled turnStatus, got \(String(describing: stopStatus.turnStatus))")
        }

        // 2. Continue response from stop status leaf prunes .turnStatus and continues linearly without fake .user or branch.
        let userCountBeforeContinue = afterStop.filter { $0.role == .user }.count
        mockLLM.enqueueText("...and the story concluded.")
        let contSummary = try await engine.continueResponse(fromMessageID: stopStatus.id)
        #expect(contSummary.finalText == "...and the story concluded.")

        let treeAfterContinue = try await store.loadTree(for: chat.id)
        #expect(treeAfterContinue.node(id: stopStatus.id) == nil)
        #expect(treeAfterContinue.siblings(ofParent: partialAssistant.id).count == 1)
        let afterContinue = treeAfterContinue.activePath
        #expect(afterContinue.filter { $0.role == .user }.count == userCountBeforeContinue)
        // Verify `.turnStatus` was filtered out of the LLM request!
        let contReq = try #require(mockLLM.recordedRequests.last)
        let allTexts = contReq.messages.flatMap { msg in
            msg.blocks.compactMap { block -> String? in
                if case .text(let s) = block { return s }
                return nil
            }
        }
        #expect(allTexts.allSatisfy { !$0.contains("User pressed stop") })

        // 3. Fatal model error persists `.turnStatus(.failed)` and updates snapshot phase.
        mockLLM.enqueueError(FatalTurnError(category: .quotaExhausted, code: "http_402", message: "Quota exceeded", httpStatusCode: 402))
        do {
            _ = try await engine.sendPrompt("Trigger error")
            Issue.record("Expected quotaExhausted error")
        } catch {
            // Expected
        }

        if case .failed(_, let failure) = engine.currentSnapshot.phase {
            #expect(failure.category == .quotaExhausted)
            #expect(failure.httpStatusCode == 402)
        } else {
            Issue.record("Expected .failed phase with TurnFailedEvent, got \(String(describing: engine.currentSnapshot.phase))")
        }

        let afterFail = try await store.activePathMessages(for: chat.id)
        let failUser = try #require(afterFail.last { $0.role == .user })
        let failNode = try #require(afterFail.last)
        #expect(failNode.role == .turnStatus)
        if case .failed(let persistedFailure) = failNode.turnStatus {
            #expect(persistedFailure.category == .quotaExhausted)
        } else {
            Issue.record("Expected persisted .failed turnStatus")
        }

        // 4. First-class retryTurn prunes failed status leaf in place with zero <2/2> error branches and zero duplicate .user.
        mockLLM.enqueueText("Recovered cleanly in PureChat.")
        let retrySummary = try await engine.retryTurn(fromStatusMessageID: failNode.id)
        #expect(retrySummary.finalText == "Recovered cleanly in PureChat.")

        let treeAfterRetry = try await store.loadTree(for: chat.id)
        #expect(treeAfterRetry.node(id: failNode.id) == nil)
        #expect(treeAfterRetry.siblings(ofParent: failUser.id).count == 1)
        #expect(treeAfterRetry.activePath.filter { $0.role == .user }.count == userCountBeforeContinue + 1)
    }
}
