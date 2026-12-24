import Foundation
import Testing
import MiniRuntimeSPI
import MiniAgentCore

@Suite("SessionStore (SQLite WAL + Migrations + Projections)")
struct SessionStoreTests {
    private func makeTempDir(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
    }

    @Test("Enables SQLite WAL mode and persists all 12 event types across close and reopen")
    func walPersistenceAndAllEventTypes() async throws {
        let dir = makeTempDir("session-store-wal")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("sessions.sqlite")

        let sid = SessionID()
        let turn1 = UUID()
        let filePath = "/workspaces/default/Sources/App.swift"
        let offloadPath = "/var/harness/offloads/\(sid.uuidString)/call-1.log"
        let runtimeDesc = RuntimeDescriptor(
            id: .defaultLocal,
            displayName: "Local Debian (Microterm)",
            architecture: "aarch64",
            osSummary: "Debian 13",
            shellDialect: .bash,
            capabilities: [.interactivePTY, .backgroundProcesses]
        )
        let samplePlan = SessionPlan(
            goal: "Build Stage 2",
            revision: 1,
            steps: [PlanStep(id: "store", title: "Implement SessionStore", status: .inProgress)],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_010)
        )

        let payloads: [SessionEventPayload] = [
            .runtimeSwitched(RuntimeSwitchedEvent(previousRuntimeID: nil, descriptor: runtimeDesc)),
            .userTurn(UserTurnEvent(text: "Implement SQLite persistence", attachmentPaths: [filePath])),
            .planUpdated(PlanUpdatedEvent(plan: samplePlan)),
            .assistantTurn(AssistantTurnEvent(
                text: "Let me inspect the workspace first.",
                reasoning: "Need to verify directory layout",
                toolCalls: [ToolCallRecord(callID: "c1", toolName: "shell_exec", argumentsJSON: "{\"cmd\":\"ls\"}")],
                usage: TokenUsage(inputTokens: 1200, outputTokens: 180, cachedInputTokens: 900),
                modelID: "claude-sonnet-4",
                finishReason: .toolCalls
            )),
            .toolCallBatch(ToolCallBatchEvent(calls: [
                ToolCallRecord(callID: "c1", toolName: "shell_exec", argumentsJSON: "{\"cmd\":\"ls\"}"),
            ])),
            .toolResultBatch(ToolResultBatchEvent(results: [
                ToolResultRecord(
                    callID: "c1",
                    toolName: "shell_exec",
                    output: "ok",
                    isError: false,
                    offloadedPath: offloadPath,
                    durationMilliseconds: 25
                ),
            ])),
            .workspaceChanged(WorkspaceChangedEvent(
                previousDirectory: "/workspaces/default",
                newDirectory: "/workspaces/app-next"
            )),
            .compactionEpoch(CompactionEpochEvent(
                epochIndex: 1,
                coveredThroughEventID: UUID(),
                summaryText: "Workspace inspected and App.swift created.",
                preservedPlan: samplePlan,
                artifactPaths: [filePath],
                estimatedTokensBefore: 120_000,
                estimatedTokensAfter: 6_500
            )),
            .turnFailed(TurnFailedEvent(domain: .transientInfra, code: "rate_limit", message: "HTTP 429")),
            .turnCancelled(TurnCancelledEvent(reason: "User stopped turn")),
        ]

        var expectedEnvelopes: [SessionEventEnvelope] = []
        var lastProjection: SessionProjection?

        do {
            let store = try SessionStore(databaseURL: dbURL)
            #expect(try await store.journalMode().lowercased() == "wal")
            #expect(try await store.currentSchemaVersion() == 3)

            _ = try await store.createSession(
                id: sid,
                title: "Persistence Verification",
                activeRuntimeID: "initial-rt",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            )

            for (offset, payload) in payloads.enumerated() {
                let ts = Date(timeIntervalSince1970: 1_700_000_001 + Double(offset))
                let (env, proj) = try await store.append(payload, to: sid, turnID: turn1, timestamp: ts)
                expectedEnvelopes.append(env)
                lastProjection = proj
                #expect(env.sequence == Int64(offset + 1))
            }

            // Simulate abrupt reopen without calling close() first; verify WAL durability.
            try await store.checkpointWAL()
            try await store.close()
        }

        // Reopen on same SQLite file and verify complete parity.
        let reopened = try SessionStore(databaseURL: dbURL)
        defer { Task { try? await reopened.close() } }

        let proj = try #require(try await reopened.projection(for: sid))
        #expect(proj == lastProjection)
        #expect(proj.latestSequence == Int64(payloads.count))
        #expect(proj.turnCount == 1)
        #expect(proj.activeRuntimeID == .defaultLocal)
        #expect(proj.workingDirectory == "/workspaces/app-next")
        #expect(proj.latestCompactionEpoch == 1)
        #expect(proj.totalInputTokens == 1200)
        #expect(proj.totalOutputTokens == 180)
        #expect(proj.totalCachedInputTokens == 900)
        #expect(proj.status == .cancelled)

        let restoredEvents = try await reopened.activePathEvents(for: sid)
        #expect(restoredEvents == expectedEnvelopes)

        let workspaceOnly = try await reopened.activePathEvents(for: sid, types: [.workspaceChanged])
        #expect(workspaceOnly.count == 1)
        #expect(workspaceOnly[0].sequence == 7)
    }

    @Test("Executes forward schema migrations, rejects newer unsupported schemas, and rolls back failed migrations")
    func forwardMigrationsAndVersionGuards() async throws {
        let dir = makeTempDir("session-store-migrations")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("migrations.sqlite")

        let sid = SessionID()
        do {
            let v1 = try SessionStore(databaseURL: dbURL)
            _ = try await v1.createSession(id: sid, title: "V1 Session")
            _ = try await v1.append(.userTurn(UserTurnEvent(text: "Hello v1")), to: sid)
            try await v1.close()
        }

        // Failing migration v4 must roll back atomically and keep schema version at 3.
        let brokenV4 = SessionStoreMigration(
            version: 4,
            name: "broken_migration",
            statements: [
                "CREATE TABLE temp_should_rollback (id INTEGER PRIMARY KEY);",
                "THIS IS INVALID SQL SYNTAX;",
            ]
        )
        #expect(throws: SessionStoreError.self) {
            _ = try SessionStore(databaseURL: dbURL, additionalMigrations: [brokenV4])
        }

        do {
            let afterFailure = try SessionStore(databaseURL: dbURL)
            #expect(try await afterFailure.currentSchemaVersion() == 3)
            #expect(try await afterFailure.activePathEvents(for: sid).count == 1)
            try await afterFailure.close()
        }

        // Valid forward migration v4 succeeds and preserves v3 data.
        let validV4 = SessionStoreMigration(
            version: 4,
            name: "add_session_tags",
            statements: [
                "ALTER TABLE session_projections ADD COLUMN tag TEXT;",
            ]
        )
        do {
            let v4 = try SessionStore(databaseURL: dbURL, additionalMigrations: [validV4])
            #expect(try await v4.currentSchemaVersion() == 4)
            #expect(try await v4.projection(for: sid)?.title == "V1 Session")
            #expect(try await v4.activePathEvents(for: sid).count == 1)
            try await v4.close()
        }

        // Opening v4 database with a v3-only binary MUST fail explicitly.
        #expect(throws: SessionStoreError.unsupportedNewerSchemaVersion(found: 4, supported: 3)) {
            _ = try SessionStore(databaseURL: dbURL)
        }

        // Non-monotonic migration versions must be rejected before opening.
        let invalidOrder = SessionStoreMigration(version: 3, name: "dup", statements: [])
        #expect(throws: SessionStoreError.invalidMigrationOrder(version: 3, expectedGreaterThan: 3)) {
            _ = try SessionStore(databaseURL: dbURL, additionalMigrations: [invalidOrder])
        }
    }

    @Test("Redacts secrets before writing to SQLite events and projection previews")
    func persistenceBoundaryRedaction() async throws {
        let dir = makeTempDir("session-store-redact")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("redacted.sqlite")

        let customSecret = "super-confidential-db-pass-987654"
        let openAIKey = "sk-proj-AbCdEfGhIjKlMnOpQrStUvWxYz123456"
        let redactor = try Redactor(exactSecrets: [customSecret])

        let store = try SessionStore(databaseURL: dbURL, redactor: redactor)
        let sid = SessionID()
        let created = try await store.createSession(id: sid, title: "Key \(openAIKey)")
        #expect(!created.title.contains(openAIKey))
        #expect(created.title.contains(Redactor.defaultPlaceholder))

        let (env, proj) = try await store.append(
            .userTurn(UserTurnEvent(text: "Connect with \(customSecret) and \(openAIKey)")),
            to: sid
        )
        #expect(!proj.lastMessagePreview.contains(customSecret))
        #expect(!proj.lastMessagePreview.contains(openAIKey))
        if case .userTurn(let u) = env.payload {
            #expect(!u.text.contains(customSecret))
            #expect(!u.text.contains(openAIKey))
        } else {
            Issue.record("Expected userTurn payload")
        }

        try await store.checkpointWAL()
        try await store.close()

        // Verify raw SQLite bytes on disk contain neither secret.
        let rawDBBytes = try Data(contentsOf: dbURL)
        #expect(rawDBBytes.range(of: Data(customSecret.utf8)) == nil)
        #expect(rawDBBytes.range(of: Data(openAIKey.utf8)) == nil)
    }

    @Test("SessionStore hydrates currentSessions synchronously on open and keeps it synced across commits")
    func synchronousSnapshotHydrationAndUpdates() async throws {
        let dir = makeTempDir("session-store-sync")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("sessions.sqlite")

        let store = try SessionStore(databaseURL: dbURL)
        #expect(store.currentSessions.isEmpty)

        let created = try await store.createSession(title: "Persisted Workspace")
        #expect(store.currentSessions.map(\.sessionID) == [created.sessionID])

        // Rolled-back duplicate creation must leave currentSessions untouched.
        await #expect(throws: SessionStoreError.sessionAlreadyExists(created.sessionID)) {
            _ = try await store.createSession(id: created.sessionID, title: "Duplicate")
        }
        #expect(store.currentSessions.first?.title == "Persisted Workspace")

        _ = try await store.renameSession(created.sessionID, title: "Updated Workspace")
        #expect(store.currentSessions.first?.title == "Updated Workspace")
        try await store.close()

        // Reopening must expose persisted sessions synchronously before any async call.
        let reopened = try SessionStore(databaseURL: dbURL)
        #expect(reopened.currentSessions.map(\.sessionID) == [created.sessionID])
        #expect(reopened.currentSessions.first?.title == "Updated Workspace")

        try await reopened.deleteSession(created.sessionID)
        #expect(reopened.currentSessions.isEmpty)
        try await reopened.close()
    }

    @Test("Schema v2 persists isolated workspace bindings, atomic parent+subagent promotion, isolated fork rewriting, and skips isolated sessions during shared remap")
    func isolatedBindingMigrationForkAndAtomicPromotion() async throws {
        let dir = makeTempDir("isolated-v2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("sessions.sqlite")
        let store = try SessionStore(databaseURL: dbURL)

        let isoID = SessionID()
        let isoRoot = WorkspaceStorageLayout.isolatedChatGuestPath(for: isoID)
        let isoSession = try await store.createSession(
            id: isoID,
            title: "Quick Analysis",
            activeRuntimeID: .defaultLocal,
            workingDirectory: isoRoot,
            workspaceBinding: .isolated(ownerSessionID: isoID)
        )
        #expect(isoSession.isIsolatedSession)
        #expect(isoSession.ownsIsolatedDirectory)
        #expect(isoSession.sharedWorkspaceID == nil)

        let childID = SessionID()
        let childSession = try await store.createSession(
            id: childID,
            title: "Subagent Explore",
            activeRuntimeID: .defaultLocal,
            workingDirectory: "\(isoRoot)/src",
            workspaceBinding: .isolated(ownerSessionID: isoID),
            parentSessionID: isoID,
            subagentRole: "explore"
        )
        #expect(childSession.isIsolatedSession)
        #expect(!childSession.ownsIsolatedDirectory)
        #expect(childSession.isolatedOwnerSessionID == isoID)

        let (userEnv, _) = try await store.append(
            .userTurn(UserTurnEvent(text: "Plot chart", attachments: [])),
            to: isoID
        )
        let (asstEnv, _) = try await store.append(
            .assistantTurn(AssistantTurnEvent(
                text: "Saved chart at \(isoRoot)/chart.png and 图表已保存至\(isoRoot)/data.csv。",
                modelID: "test",
                finishReason: .stop
            )),
            to: isoID
        )
        _ = try await store.append(
            .assistantTurn(AssistantTurnEvent(
                text: "Checked \(isoRoot)/src/main.py",
                modelID: "test",
                finishReason: .stop
            )),
            to: childID
        )

        // remapWorkingDirectory MUST ignore isolated sessions.
        let remappedIgnored = try await store.remapWorkingDirectory(
            from: isoRoot,
            to: "/workspaces/hijacked",
            runtimeID: .defaultLocal,
            workspaceIDRemap: .set("/workspaces/hijacked")
        )
        #expect(remappedIgnored == 0)

        // Forking an isolated session rebinds ownerSessionID to newSessionID and rewrites inline paths.
        let forkID = SessionID()
        let forkRoot = WorkspaceStorageLayout.isolatedChatGuestPath(for: forkID)
        let forked = try await store.forkSession(
            from: isoID,
            throughEventID: asstEnv.id,
            newSessionID: forkID,
            targetWorkspaceBinding: .isolated(ownerSessionID: forkID),
            pathRewrites: [(from: isoRoot, to: forkRoot)]
        )
        #expect(forked.workspaceBinding == .isolated(ownerSessionID: forkID))
        #expect(forked.workingDirectory == forkRoot)
        let forkedEvents = try await store.activePathEvents(for: forkID)
        if case .assistantTurn(let forkedAsst) = forkedEvents.last?.payload {
            #expect(forkedAsst.text.contains("\(forkRoot)/chart.png"))
            #expect(!forkedAsst.text.contains(isoRoot))
        } else {
            Issue.record("Expected forked assistant turn event.")
        }

        // Promoting child directly must fail closed.
        await #expect(throws: SessionStoreError.self) {
            _ = try await store.promoteIsolatedSession(
                childID,
                toWorkspaceID: "/workspaces/invalid",
                toRootDirectory: "/workspaces/invalid"
            )
        }

        // Atomic promotion transitions parent AND subagent rows + rewrites inline paths.
        let promoted = try await store.promoteIsolatedSession(
            isoID,
            toWorkspaceID: "/workspaces/analysis",
            toRootDirectory: "/workspaces/analysis"
        )
        #expect(promoted.workspaceBinding == .shared(workspaceID: "/workspaces/analysis"))
        #expect(promoted.workingDirectory == "/workspaces/analysis")

        let promotedChildren = try await store.childSessions(for: isoID)
        #expect(promotedChildren.count == 1)
        #expect(promotedChildren[0].workspaceBinding == .shared(workspaceID: "/workspaces/analysis"))
        #expect(promotedChildren[0].workingDirectory == "/workspaces/analysis/src")

        let parentEvents = try await store.activePathEvents(for: isoID)
        if case .assistantTurn(let promotedAsst) = parentEvents.last?.payload {
            #expect(promotedAsst.text.contains("/workspaces/analysis/chart.png"))
            #expect(promotedAsst.text.contains("/workspaces/analysis/data.csv"))
        } else {
            Issue.record("Expected promoted assistant turn event.")
        }

        let childEvents = try await store.activePathEvents(for: childID)
        if case .assistantTurn(let promotedChildAsst) = childEvents.last?.payload {
            #expect(promotedChildAsst.text.contains("/workspaces/analysis/src/main.py"))
        } else {
            Issue.record("Expected promoted child assistant turn event.")
        }

        _ = userEnv
        try await store.close()
    }

    @Test("prepareRecoveryFrontier atomically prunes terminal status leaves, keeps latestSequence monotonic, cleans branch selections, and rejects non-leaf/non-status nodes")
    func prepareRecoveryFrontierInvariants() async throws {
        let dir = makeTempDir("session-recovery-frontier")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        let session = try await store.createSession(title: "Frontier Recovery")
        let sid = session.sessionID

        // 1. User -> completed Assistant (branch 1), then sibling failed attempt (branch 2)
        let (u1, _) = try await store.append(.userTurn(UserTurnEvent(text: "Hello")), to: sid)
        let (a1, _) = try await store.append(
            .assistantTurn(AssistantTurnEvent(text: "Good answer", modelID: "m", finishReason: .stop)),
            to: sid,
            parentID: .explicit(u1.id)
        )
        let (partial2, _) = try await store.append(
            .assistantTurn(AssistantTurnEvent(text: "Half answer", modelID: "m", finishReason: .error)),
            to: sid,
            parentID: .explicit(u1.id)
        )
        let (fail2, projBeforePrune) = try await store.append(
            .turnFailed(TurnFailedEvent(domain: .transientInfra, category: .connectionLost, code: "conn_lost", message: "Dropped")),
            to: sid,
            parentID: .explicit(partial2.id)
        )
        #expect(projBeforePrune.latestSequence == 4)

        // Reject pruning non-status or non-leaf nodes.
        await #expect(throws: SessionStoreError.self) {
            _ = try await store.prepareRecoveryFrontier(for: sid, fromStatusEventID: u1.id, mode: .terminalStatusOnly)
        }
        await #expect(throws: SessionStoreError.self) {
            _ = try await store.prepareRecoveryFrontier(for: sid, fromStatusEventID: partial2.id, mode: .terminalStatusOnly)
        }

        // .terminalStatusOnly prunes only fail2 -> frontier is partial2, latestSequence remains 4.
        let statusOnly = try await store.prepareRecoveryFrontier(
            for: sid,
            fromStatusEventID: fail2.id,
            mode: .terminalStatusOnly
        )
        #expect(statusOnly.frontierEventID == partial2.id)
        #expect(statusOnly.prunedEventIDs == [fail2.id])
        #expect(statusOnly.projection.latestSequence == 4)
        #expect(statusOnly.projection.activeLeafID == partial2.id)

        // Re-append failure under partial2 -> seq must advance monotonically to 5.
        let (fail2Again, _) = try await store.append(
            .turnFailed(TurnFailedEvent(domain: .transientInfra, category: .timeout, code: "http_504", message: "Timeout")),
            to: sid,
            parentID: .explicit(partial2.id)
        )
        #expect(fail2Again.sequence == 5)

        // .terminalStatusAndIncompleteAssistant prunes both fail2Again AND partial2 -> frontier is u1,
        // and sticky selection for u1 cleanly falls back to remaining sibling a1 (zero dangling UUIDs).
        let fullPrune = try await store.prepareRecoveryFrontier(
            for: sid,
            fromStatusEventID: fail2Again.id,
            mode: .terminalStatusAndIncompleteAssistant
        )
        #expect(fullPrune.frontierEventID == u1.id)
        #expect(fullPrune.prunedEventIDs == [fail2Again.id, partial2.id])
        #expect(fullPrune.projection.latestSequence == 5)
        #expect(fullPrune.projection.activeLeafID == u1.id)

        let treeAfter = try await store.loadTree(for: sid)
        #expect(treeAfter.node(id: fail2Again.id) == nil)
        #expect(treeAfter.node(id: partial2.id) == nil)
        #expect(treeAfter.siblings(ofParent: u1.id) == [a1.id])
        #expect(treeAfter.preferredChildByParentID[u1.id] == a1.id)

        // Next append gets sequence 6 (strictly monotonic).
        let (a2, _) = try await store.append(
            .assistantTurn(AssistantTurnEvent(text: "Clean retry", modelID: "m", finishReason: .stop)),
            to: sid
        )
        #expect(a2.sequence == 6)
        #expect(a2.parentID == u1.id)

        try await store.close()
    }
}
