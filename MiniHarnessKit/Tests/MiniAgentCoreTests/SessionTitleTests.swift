import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import SQLite3
import Testing

private struct FixedTitleModelResolver: SessionTitleModelResolver {
    let provider: any LLMProvider
    let modelID: String

    func resolveModelRoute(
        defaultProvider: any LLMProvider,
        defaultModelID: String
    ) async -> SessionTitleModelRoute {
        SessionTitleModelRoute(provider: provider, modelID: modelID)
    }
}

private actor AsyncSignal {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isSignaled = false

    func wait() async {
        if isSignaled { return }
        await withCheckedContinuation { cont in
            continuation = cont
        }
    }

    func signal() {
        isSignaled = true
        let cont = continuation
        continuation = nil
        cont?.resume()
    }
}

private actor BarrierTitleGenerator: SessionTitleGenerating {
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var didStart = false
    private var isReleased = false
    private let resultTitle: String?

    init(resultTitle: String?) {
        self.resultTitle = resultTitle
    }

    func waitUntilStarted() async {
        if didStart { return }
        await withCheckedContinuation { cont in
            startedContinuation = cont
        }
    }

    func release() {
        isReleased = true
        let cont = releaseContinuation
        releaseContinuation = nil
        cont?.resume()
    }

    func generateTitle(
        context: SessionTitleContext,
        defaultProvider: any LLMProvider,
        defaultModelID: String
    ) async -> String? {
        didStart = true
        let startCont = startedContinuation
        startedContinuation = nil
        startCont?.resume()

        if !isReleased {
            await withCheckedContinuation { cont in
                releaseContinuation = cont
            }
        }
        return resultTitle
    }
}

@Suite("Session Title Architecture (SessionTitleSource, Generator, Stores, Engines & ACP)")
struct SessionTitleTests {
    private func makeTempDir(_ name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-title-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("SessionTitleGenerator.normalizeTitle cleans quotes, headings, multiline text, and empty input")
    func normalizeTitleHandlesFormatting() {
        #expect(SessionTitleGenerator.normalizeTitle("  \"Swift 6 Concurrency Fix\"  \nExtra line") == "Swift 6 Concurrency Fix")
        #expect(SessionTitleGenerator.normalizeTitle("「优化 iOS 包体积」。") == "优化 iOS 包体积")
        #expect(SessionTitleGenerator.normalizeTitle("### Refactor Session Titles.") == "Refactor Session Titles")
        #expect(SessionTitleGenerator.normalizeTitle("   \n  \"\"  ") == nil)
        #expect(SessionTitleGenerator.normalizeTitle(String(repeating: "A", count: 80), maxLength: 20)?.count == 20)
    }

    @Test("PureChatStore & SessionStore enforce atomic titleSource transitions and user-rename locking")
    func storesEnforceTitleSourceStateMachine() async throws {
        let dir = makeTempDir("store-state-machine")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pureStore = try PureChatStore(databaseURL: dir.appendingPathComponent("pure.sqlite"))
        let sessionStore = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        defer {
            Task {
                try? await pureStore.close()
                try? await sessionStore.close()
            }
        }

        // 1. PureChatStore: untitled -> auto -> locked by user rename.
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let chat = try await pureStore.createChat(title: "", titleSource: .untitled, createdAt: baseDate)
        #expect(chat.title == "")
        #expect(chat.titleSource == .untitled)
        #expect(!chat.hasTitle)

        let autoChat = try #require(try await pureStore.applyAutoTitle(chat.id, title: "「SQLite 架构优化」"))
        #expect(autoChat.title == "SQLite 架构优化")
        #expect(autoChat.titleSource == .auto)
        #expect(autoChat.hasTitle)
        #expect(autoChat.updatedAt == baseDate)

        // Second auto-title with allowUpdatingAuto=false is ignored.
        let ignoredAuto = try await pureStore.applyAutoTitle(chat.id, title: "Should Not Replace", allowUpdatingAuto: false)
        #expect(ignoredAuto == nil)

        // Manual user rename locks titleSource to .user.
        let renamedChat = try await pureStore.renameChat(chat.id, title: "My Custom Title")
        #expect(renamedChat.title == "My Custom Title")
        #expect(renamedChat.titleSource == .user)

        // Even allowUpdatingAuto=true cannot overwrite a user-locked title.
        let blockedAfterRename = try await pureStore.applyAutoTitle(chat.id, title: "Late Auto Title", allowUpdatingAuto: true)
        #expect(blockedAfterRename == nil)
        #expect(try await pureStore.summary(for: chat.id)?.title == "My Custom Title")

        // Forking an untitled chat stays untitled instead of producing " (Fork)".
        let untitledChat = try await pureStore.createChat(title: "", titleSource: .untitled)
        let (msg, _) = try await pureStore.appendMessage(role: .user, text: "Hello", to: untitledChat.id)
        let forkedUntitled = try await pureStore.forkChat(from: untitledChat.id, throughMessageID: msg.id)
        #expect(forkedUntitled.title == "")
        #expect(forkedUntitled.titleSource == .untitled)

        // 2. SessionStore: untitled -> auto -> allowUpdatingAuto -> locked by user rename.
        let session = try await sessionStore.createSession(title: "", titleSource: .untitled, createdAt: baseDate)
        #expect(session.title == "")
        #expect(session.titleSource == .untitled)
        #expect(!session.hasTitle)

        let auto1 = try #require(try await sessionStore.applyAutoTitle(session.sessionID, title: "Initial ACP Title", allowUpdatingAuto: true))
        #expect(auto1.title == "Initial ACP Title")
        #expect(auto1.titleSource == .auto)
        #expect(auto1.updatedAt == baseDate)

        let auto2 = try #require(try await sessionStore.applyAutoTitle(session.sessionID, title: "Refined ACP Title", allowUpdatingAuto: true))
        #expect(auto2.title == "Refined ACP Title")
        #expect(auto2.titleSource == .auto)

        _ = try await sessionStore.renameSession(session.sessionID, title: "User Locked Session")
        let blockedSession = try await sessionStore.applyAutoTitle(session.sessionID, title: "ACP Override Attempt", allowUpdatingAuto: true)
        #expect(blockedSession == nil)
        #expect(try await sessionStore.projection(for: session.sessionID)?.title == "User Locked Session")
    }

    @Test("PureChatEngine generates title in parallel on Turn 1 start without tools/reasoning and respects user-rename race")
    func pureChatEngineGeneratesTitleAndRespectsRace() async throws {
        let dir = makeTempDir("pure-chat-auto-title")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try PureChatStore(databaseURL: dir.appendingPathComponent("pure.sqlite"))
        defer { Task { try? await store.close() } }

        // Part A: Turn 1 triggers title generation IMMEDIATELY in parallel while main response is still streaming.
        let chat = try await store.createChat(title: "", titleSource: .untitled)
        let mainLLM = MockLLMProvider()
        let titleLLM = MockLLMProvider()
        let generator = SessionTitleGenerator(
            modelResolver: FixedTitleModelResolver(provider: titleLLM, modelID: "fast-title-model")
        )
        let engine = PureChatEngine(
            chatID: chat.id,
            llmProvider: mainLLM,
            store: store,
            titleGenerator: generator
        )
        _ = try await engine.syncFromStore()

        let mainStreamStarted = AsyncSignal()
        let releaseMainStream = AsyncSignal()
        mainLLM.enqueueStreaming { _, _, yield in
            await mainStreamStarted.signal()
            yield(.textDelta("你可以把 "))
            await releaseMainStream.wait()
            yield(.textDelta("title_source 状态机放进 MiniAgentCore。"))
            yield(.usage(TokenUsage(inputTokens: 120, outputTokens: 40, cachedInputTokens: 80)))
            yield(.finishReason(.stop))
        }
        titleLLM.enqueueText("“会话标题状态机重构”")

        let turn1Task = Task {
            try await engine.sendPrompt("帮我分析一下会话标题架构怎么改最合理")
        }
        await mainStreamStarted.wait()
        // Title generation MUST start and complete while Turn 1 main stream is still in-flight.
        await engine.waitForTitleGeneration()

        let midTurn = try #require(try await store.summary(for: chat.id))
        #expect(midTurn.title == "会话标题状态机重构")
        #expect(midTurn.titleSource == .auto)

        await releaseMainStream.signal()
        _ = try await turn1Task.value

        let afterTurn1 = try #require(try await store.summary(for: chat.id))
        #expect(afterTurn1.title == "会话标题状态机重构")
        #expect(afterTurn1.titleSource == .auto)
        #expect(engine.currentSnapshot.summary?.title == "会话标题状态机重构")

        // Verify the title LLM request disabled reasoning/tools/caching and allocated headroom for default-thinking models.
        #expect(titleLLM.recordedRequests.count == 1)
        let titleReq = try #require(titleLLM.recordedRequests.first)
        #expect(titleReq.modelID == "fast-title-model")
        #expect(titleReq.tools.isEmpty)
        #expect(titleReq.reasoning == .disabled)
        #expect(titleReq.toolCacheControl == nil)
        #expect(titleReq.maxOutputTokens == 1024)

        // Turn 2 must NOT invoke title generation again.
        mainLLM.enqueueText("好的，开始实现。")
        _ = try await engine.sendPrompt("直接落地吧")
        await engine.waitForTitleGeneration()
        #expect(titleLLM.recordedRequests.count == 1)

        // Part B: Race condition — user renames while title generation is in-flight; user title MUST win.
        let raceChat = try await store.createChat(title: "", titleSource: .untitled)
        let raceLLM = MockLLMProvider()
        let barrier = BarrierTitleGenerator(resultTitle: "Stale Auto Title")
        let raceEngine = PureChatEngine(
            chatID: raceChat.id,
            llmProvider: raceLLM,
            store: store,
            titleGenerator: barrier
        )
        _ = try await raceEngine.syncFromStore()

        raceLLM.enqueueText("Assistant answer")
        _ = try await raceEngine.sendPrompt("First question")
        await barrier.waitUntilStarted()
        _ = try await store.renameChat(raceChat.id, title: "User Manual Title")
        await barrier.release()
        await raceEngine.waitForTitleGeneration()

        let finalRace = try #require(try await store.summary(for: raceChat.id))
        #expect(finalRace.title == "User Manual Title")
        #expect(finalRace.titleSource == .user)

        // Part C: Failed title generation leaves chat cleanly untitled (zero fake truncated-prompt fallback).
        let failChat = try await store.createChat(title: "", titleSource: .untitled)
        let failMainLLM = MockLLMProvider()
        let failTitleLLM = MockLLMProvider()
        let failEngine = PureChatEngine(
            chatID: failChat.id,
            llmProvider: failMainLLM,
            store: store,
            titleGenerator: SessionTitleGenerator(
                modelResolver: FixedTitleModelResolver(provider: failTitleLLM, modelID: "fast-model")
            )
        )
        _ = try await failEngine.syncFromStore()
        failMainLLM.enqueueText("Reply ok")
        failTitleLLM.enqueueError(TransientInfraError(category: .rateLimited, code: "429", message: "Rate limited"))
        _ = try await failEngine.sendPrompt("This prompt must never be persisted as a fallback title")
        await failEngine.waitForTitleGeneration()

        let afterFail = try #require(try await store.summary(for: failChat.id))
        #expect(afterFail.title == "")
        #expect(afterFail.titleSource == .untitled)
    }

    @Test("AgentOrchestrator auto-titles untitled top-level sessions and skips subagent child sessions")
    func agentOrchestratorAutoTitlesTopLevelOnly() async throws {
        let dir = makeTempDir("orchestrator-auto-title")
        defer { try? FileManager.default.removeItem(at: dir) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: dir)
        try await runtime.prepare()
        try await runtime.boot()
        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        defer { Task { try? await store.close() } }

        let fileEditGuard = FileEditGuard(layout: runtime.storageLayout)
        let planStore = PlanStore(sessionStore: store)
        let processRegistry = BackgroundProcessRegistry()
        let hookPipeline = AgentHookPipeline()
        let registry = ToolRegistry(hookPipeline: hookPipeline)
        let toolEngine = ToolExecutionEngine(
            registry: registry,
            policyEngine: PolicyEngine(),
            loopDetector: ToolLoopDetector(),
            hookPipeline: hookPipeline,
            sessionStore: store,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry
        )
        let contextEngine = ContextEngine(
            sessionStore: store,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline
        )

        // Top-level untitled session -> gets auto title in parallel while Turn 1 is still running.
        let topSession = try await store.createSession(title: "", titleSource: .untitled, activeRuntimeID: runtime.descriptor.id)
        let mainLLM = MockLLMProvider()
        let titleLLM = MockLLMProvider()
        let orchestrator = AgentOrchestrator(
            sessionID: topSession.sessionID,
            runtime: runtime,
            llmProvider: mainLLM,
            contextEngine: contextEngine,
            toolExecutionEngine: toolEngine,
            sessionStore: store,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            titleGenerator: SessionTitleGenerator(
                modelResolver: FixedTitleModelResolver(provider: titleLLM, modelID: "title-fast")
            )
        )
        _ = try await orchestrator.syncFromStore()
        let orchMainStarted = AsyncSignal()
        let releaseOrchMain = AsyncSignal()
        mainLLM.enqueueStreaming { _, _, yield in
            await orchMainStarted.signal()
            await releaseOrchMain.wait()
            yield(.textDelta("I audited the bundle and pruned AOT images."))
            yield(.usage(TokenUsage(inputTokens: 120, outputTokens: 40, cachedInputTokens: 80)))
            yield(.finishReason(.stop))
        }
        titleLLM.enqueueText("iOS Bundle Size Optimization")

        let orchTurnTask = Task {
            try await orchestrator.runPrompt("Optimize the iOS archive size")
        }
        await orchMainStarted.wait()
        await orchestrator.waitForTitleGeneration()

        let midOrch = try #require(try await store.projection(for: topSession.sessionID))
        #expect(midOrch.title == "iOS Bundle Size Optimization")
        #expect(midOrch.titleSource == .auto)

        await releaseOrchMain.signal()
        _ = try await orchTurnTask.value

        let updatedTop = try #require(try await store.projection(for: topSession.sessionID))
        #expect(updatedTop.title == "iOS Bundle Size Optimization")
        #expect(updatedTop.titleSource == .auto)
        #expect(titleLLM.recordedRequests.count == 1)

        // Subagent child session -> must never trigger title generation even if untitled.
        let childSession = try await store.createSession(
            title: "",
            titleSource: .untitled,
            activeRuntimeID: runtime.descriptor.id,
            parentSessionID: topSession.sessionID,
            subagentRole: "explore"
        )
        let childMainLLM = MockLLMProvider()
        let childTitleLLM = MockLLMProvider()
        let childOrch = AgentOrchestrator(
            sessionID: childSession.sessionID,
            runtime: runtime,
            llmProvider: childMainLLM,
            contextEngine: contextEngine,
            toolExecutionEngine: toolEngine,
            sessionStore: store,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            titleGenerator: SessionTitleGenerator(
                modelResolver: FixedTitleModelResolver(provider: childTitleLLM, modelID: "title-fast")
            )
        )
        _ = try await childOrch.syncFromStore()
        childMainLLM.enqueueText("Found 3 matching files.")
        _ = try await childOrch.runPrompt("Find files")
        await childOrch.waitForTitleGeneration()

        #expect(childTitleLLM.recordedRequests.isEmpty)
        #expect(try await store.projection(for: childSession.sessionID)?.titleSource == .untitled)
    }

    @Test("DirectACPAgentDriver persists protocol sessionInfoUpdate titles and never overwrites user renames")
    func directACPPersistsProtocolTitle() async throws {
        let dir = makeTempDir("acp-session-info-title")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        defer { Task { try? await store.close() } }
        let planStore = PlanStore(sessionStore: store)

        let runtime = InMemoryMockRuntime(storageBaseDirectory: dir)
        try await runtime.boot()
        await runtime.setHandler { _, _, _, yield, stdinStream in
            var buffer = Data()
            func sendJSON(_ obj: [String: Any]) {
                guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
                data.append(0x0A)
                yield(.output(stream: .stdout, data: data))
            }
            for await chunk in stdinStream {
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = Data(buffer[..<nl])
                    buffer.removeSubrange(...nl)
                    guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                          let method = obj["method"] as? String else { continue }
                    let reqID = obj["id"] as? Int ?? 0
                    switch method {
                    case "initialize":
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": [
                                "protocolVersion": 1,
                                "agentInfo": ["name": "TitleACP", "version": "1.0"],
                                "agentCapabilities": ["loadSession": true],
                            ],
                        ])
                    case "session/new":
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": ["sessionId": "acp-title-1"],
                        ])
                    case "session/prompt":
                        let promptBlocks = ((obj["params"] as? [String: Any])?["prompt"] as? [[String: Any]]) ?? []
                        let firstText = promptBlocks.first?["text"] as? String ?? ""
                        let pushedTitle = firstText.contains("second") ? "Second ACP Title" : "ACP Generated Title"
                        sendJSON([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": "acp-title-1",
                                "update": [
                                    "sessionUpdate": "session_info_update",
                                    "title": pushedTitle,
                                ],
                            ],
                        ])
                        sendJSON([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": "acp-title-1",
                                "update": [
                                    "sessionUpdate": "agent_message_chunk",
                                    "content": ["type": "text", "text": "Done"],
                                ],
                            ],
                        ])
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": ["stopReason": "end_turn"],
                        ])
                    default:
                        break
                    }
                }
            }
            return (0, nil)
        }

        let profile = ACPAgentProfile(displayName: "Title ACP", command: ["mock-acp-title"])
        let session = try await store.createSession(
            title: "",
            titleSource: .untitled,
            activeRuntimeID: runtime.descriptor.id,
            agentDriverID: profile.driverID
        )
        let driver = DirectACPAgentDriver(
            sessionID: session.sessionID,
            profile: profile,
            runtime: runtime,
            sessionStore: store,
            planStore: planStore,
            initialWorkingDirectory: "/workspaces"
        )
        defer { Task { await driver.disconnect() } }

        _ = try await driver.runPrompt("first prompt")
        await driver.waitForTitleSync()

        let afterFirst = try #require(try await store.projection(for: session.sessionID))
        #expect(afterFirst.title == "ACP Generated Title")
        #expect(afterFirst.titleSource == .auto)

        // User renames session -> subsequent ACP session_info_update must NOT clobber it.
        _ = try await store.renameSession(session.sessionID, title: "User Custom ACP Title")
        _ = try await driver.runPrompt("second prompt")
        await driver.waitForTitleSync()

        let afterSecond = try #require(try await store.projection(for: session.sessionID))
        #expect(afterSecond.title == "User Custom ACP Title")
        #expect(afterSecond.titleSource == .user)
    }

    @Test("PureChatStore and SessionStore migrate legacy databases without title_source and handle idempotent v2->v3 upgrades")
    func legacyDatabasesMigrateTitleSourceCleanly() async throws {
        let dir = makeTempDir("legacy-title-source-migration")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Legacy PureChatStore database (no `title_source` column).
        let pureURL = dir.appendingPathComponent("legacy_pure.sqlite")
        let emptyChatID = PureChatID()
        let placeholderChatID = PureChatID()
        let existingChatID = PureChatID()
        do {
            var db: OpaquePointer?
            #expect(sqlite3_open(pureURL.path, &db) == SQLITE_OK)
            let sql = """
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
                INSERT INTO pure_chats (chat_id, title, created_at, updated_at, turn_count) VALUES
                    ('\(emptyChatID.uuidString)', '', 100.0, 100.0, 0),
                    ('\(placeholderChatID.uuidString)', 'New Chat', 101.0, 101.0, 0),
                    ('\(existingChatID.uuidString)', 'Legacy Conversation', 102.0, 102.0, 2);
                """
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)
        }

        let pureStore = try PureChatStore(databaseURL: pureURL)
        defer { Task { try? await pureStore.close() } }
        let emptyChat = try #require(try await pureStore.summary(for: emptyChatID))
        #expect(emptyChat.title == "")
        #expect(emptyChat.titleSource == .untitled)
        let placeholderChat = try #require(try await pureStore.summary(for: placeholderChatID))
        #expect(placeholderChat.title == "")
        #expect(placeholderChat.titleSource == .untitled)
        let existingChat = try #require(try await pureStore.summary(for: existingChatID))
        #expect(existingChat.title == "Legacy Conversation")
        #expect(existingChat.titleSource == .user)

        // 2. Legacy SessionStore v2 database (no `title_source` column).
        let sessionV2URL = dir.appendingPathComponent("legacy_sessions_v2.sqlite")
        let placeholderSessionID = SessionID()
        let existingSessionID = SessionID()
        let idleStatusJSON = String(decoding: try JSONEncoder().encode(SessionStatus.idle), as: UTF8.self)
        do {
            var db: OpaquePointer?
            #expect(sqlite3_open(sessionV2URL.path, &db) == SQLITE_OK)
            let sql = """
                CREATE TABLE schema_migrations (
                    version INTEGER PRIMARY KEY,
                    name TEXT NOT NULL,
                    applied_at REAL NOT NULL
                );
                INSERT INTO schema_migrations (version, name, applied_at) VALUES
                    (1, 'initial_schema', 100.0),
                    (2, 'add_session_workspace_binding', 100.0);
                CREATE TABLE session_projections (
                    session_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    status_json TEXT NOT NULL,
                    initial_runtime_id TEXT,
                    active_runtime_id TEXT,
                    working_directory TEXT NOT NULL DEFAULT '/workspaces',
                    latest_sequence INTEGER NOT NULL DEFAULT 0,
                    active_leaf_id TEXT,
                    turn_count INTEGER NOT NULL DEFAULT 0,
                    last_message_preview TEXT NOT NULL DEFAULT '',
                    latest_compaction_epoch INTEGER NOT NULL DEFAULT 0,
                    total_input_tokens INTEGER NOT NULL DEFAULT 0,
                    total_output_tokens INTEGER NOT NULL DEFAULT 0,
                    total_cached_input_tokens INTEGER NOT NULL DEFAULT 0,
                    parent_session_id TEXT,
                    subagent_role TEXT,
                    workspace_id TEXT,
                    agent_driver_id TEXT NOT NULL DEFAULT 'builtin',
                    external_session_id TEXT,
                    workspace_kind TEXT NOT NULL DEFAULT 'shared',
                    isolated_owner_session_id TEXT
                );
                INSERT INTO session_projections (session_id, title, created_at, updated_at, status_json, turn_count) VALUES
                    ('\(placeholderSessionID.uuidString)', 'New Session', 100.0, 100.0, '\(idleStatusJSON)', 0),
                    ('\(existingSessionID.uuidString)', 'Existing User Session', 101.0, 101.0, '\(idleStatusJSON)', 3);
                """
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)
        }

        let migratedSessionStore = try SessionStore(databaseURL: sessionV2URL)
        defer { Task { try? await migratedSessionStore.close() } }
        #expect(try await migratedSessionStore.currentSchemaVersion() == 3)
        let migratedPlaceholder = try #require(try await migratedSessionStore.projection(for: placeholderSessionID))
        #expect(migratedPlaceholder.title == "")
        #expect(migratedPlaceholder.titleSource == .untitled)
        let migratedExisting = try #require(try await migratedSessionStore.projection(for: existingSessionID))
        #expect(migratedExisting.title == "Existing User Session")
        #expect(migratedExisting.titleSource == .user)

        // 3. Intermediate dev v2 database that already has `title_source` column upgrades to v3 idempotently.
        let devV2URL = dir.appendingPathComponent("dev_sessions_v2_with_col.sqlite")
        let autoSessionID = SessionID()
        do {
            var db: OpaquePointer?
            #expect(sqlite3_open(devV2URL.path, &db) == SQLITE_OK)
            let sql = """
                CREATE TABLE schema_migrations (
                    version INTEGER PRIMARY KEY,
                    name TEXT NOT NULL,
                    applied_at REAL NOT NULL
                );
                INSERT INTO schema_migrations (version, name, applied_at) VALUES
                    (1, 'initial_schema', 100.0),
                    (2, 'add_session_workspace_binding', 100.0);
                CREATE TABLE session_projections (
                    session_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    title_source TEXT NOT NULL DEFAULT 'untitled',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    status_json TEXT NOT NULL,
                    initial_runtime_id TEXT,
                    active_runtime_id TEXT,
                    working_directory TEXT NOT NULL DEFAULT '/workspaces',
                    latest_sequence INTEGER NOT NULL DEFAULT 0,
                    active_leaf_id TEXT,
                    turn_count INTEGER NOT NULL DEFAULT 0,
                    last_message_preview TEXT NOT NULL DEFAULT '',
                    latest_compaction_epoch INTEGER NOT NULL DEFAULT 0,
                    total_input_tokens INTEGER NOT NULL DEFAULT 0,
                    total_output_tokens INTEGER NOT NULL DEFAULT 0,
                    total_cached_input_tokens INTEGER NOT NULL DEFAULT 0,
                    parent_session_id TEXT,
                    subagent_role TEXT,
                    workspace_id TEXT,
                    agent_driver_id TEXT NOT NULL DEFAULT 'builtin',
                    external_session_id TEXT,
                    workspace_kind TEXT NOT NULL DEFAULT 'shared',
                    isolated_owner_session_id TEXT
                );
                INSERT INTO session_projections (session_id, title, title_source, created_at, updated_at, status_json, turn_count) VALUES
                    ('\(autoSessionID.uuidString)', 'Auto Generated Title', 'auto', 100.0, 100.0, '\(idleStatusJSON)', 1);
                """
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)
        }

        let idempotentStore = try SessionStore(databaseURL: devV2URL)
        defer { Task { try? await idempotentStore.close() } }
        #expect(try await idempotentStore.currentSchemaVersion() == 3)
        let preservedAuto = try #require(try await idempotentStore.projection(for: autoSessionID))
        #expect(preservedAuto.title == "Auto Generated Title")
        #expect(preservedAuto.titleSource == .auto)
    }
}
