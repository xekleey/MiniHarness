import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import os
import Testing

@Suite("Multi-Runtime Isolation, Schema v3 & Standard Direct ACP Driver")
struct MultiRuntimeAndACPTests {
    private func makeTempDir(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-\(label)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("ACPUpdateProjector aggregates thought, text, tool calls, updates, and plan deterministically")
    func acpProjectorAggregation() throws {
        let turnID = UUID()
        var projector = ACPUpdateProjector(turnID: turnID)
        let redactor = try Redactor()

        projector.apply(.agentThoughtChunk(text: "Analyzing "), redactor: redactor)
        projector.apply(.agentThoughtChunk(text: "repo..."), redactor: redactor)
        projector.apply(
            .toolCall(
                ACPToolCallSnapshot(
                    toolCallId: "tc-1",
                    title: "Read main.swift",
                    kind: "read",
                    status: .inProgress,
                    rawInputJSON: "{\"path\":\"main.swift\"}"
                )
            ),
            redactor: redactor
        )
        #expect(projector.hasActiveToolCalls == true)

        projector.apply(
            .toolCallUpdate(
                toolCallId: "tc-1",
                title: nil,
                status: .completed,
                rawInputJSON: nil,
                rawOutputText: "print(\"ok\")"
            ),
            redactor: redactor
        )
        #expect(projector.hasActiveToolCalls == false)

        let updatedPlan = projector.apply(
            .plan(entries: [
                ACPPlanEntry(id: "s1", content: "Inspect codebase", status: "completed"),
                ACPPlanEntry(id: "s2", content: "Apply fix", status: "in_progress"),
            ]),
            redactor: redactor,
            planGoalFallback: "OpenCode"
        )
        #expect(updatedPlan?.steps.count == 2)
        #expect(updatedPlan?.steps[0].status == .completed)
        #expect(updatedPlan?.steps[1].status == .inProgress)

        projector.apply(.agentMessageChunk(text: "All "), redactor: redactor)
        projector.apply(.agentMessageChunk(text: "done!"), redactor: redactor)

        let events = projector.finalizedEvents(modelID: "acp:opencode", finishReason: .stop)
        #expect(events.count == 4) // planUpdated, assistantTurn(toolCalls), toolResultBatch, final assistantTurn
        if case .assistantTurn(let toolTurn) = events[1] {
            #expect(toolTurn.reasoning == "Analyzing repo...")
            #expect(toolTurn.toolCalls.count == 1)
            #expect(toolTurn.finishReason == .toolCalls)
        } else {
            Issue.record("Expected assistantTurn(toolCalls:) before toolResultBatch.")
        }
        if case .assistantTurn(let assistant) = events.last {
            #expect(assistant.text == "All done!")
            #expect(assistant.modelID == "acp:opencode")
        } else {
            Issue.record("Expected trailing assistantTurn event.")
        }
    }

    @Test("DirectACPAgentDriver executes full ACP handshake, auto-approves permissions, streams updates, and reloads externalSessionID")
    func directACPEndToEndAndSessionLoad() async throws {
        let dir = makeTempDir("direct-acp")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        defer { Task { try? await store.close() } }
        let planStore = PlanStore(sessionStore: store)
        let redactor = try Redactor()

        let remoteHostID = UUID()
        let runtime = InMemoryMockRuntime(
            storageBaseDirectory: dir,
            descriptor: RuntimeDescriptor(
                id: .ssh(hostID: remoteHostID),
                displayName: "SSH Dev Box",
                architecture: "x86_64",
                osSummary: "Linux 6.8",
                shellDialect: .bash,
                capabilities: [.backgroundProcesses, .interactivePTY],
                locality: .remoteSSH(hostLabel: "dev@box"),
                homeDirectory: "/home/dev"
            )
        )
        try await runtime.boot()

        // Scripted mock ACP server communicating via newline-delimited JSON-RPC over stdin/stdout.
        await runtime.setHandler { _, _, _, yield, stdinStream in
            var buffer = Data()
            var receivedLoadSession = false
            var pendingPromptReqID: Int?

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
                    guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                        continue
                    }

                    // Client response to our inbound permission request (id == 9001): now complete the prompt!
                    if obj["method"] == nil, let replyID = obj["id"] as? Int, replyID == 9001 {
                        var chosenOption = "none"
                        if let res = obj["result"] as? [String: Any],
                           let outcome = res["outcome"] as? [String: Any],
                           let opt = outcome["optionId"] as? String {
                            chosenOption = opt
                        }
                        if let promptReqID = pendingPromptReqID {
                            pendingPromptReqID = nil
                            sendJSON([
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": [
                                    "sessionId": "ext-session-42",
                                    "update": [
                                        "sessionUpdate": "agent_thought_chunk",
                                        "content": ["type": "text", "text": "Checking tests"],
                                    ],
                                ],
                            ])
                            sendJSON([
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": [
                                    "sessionId": "ext-session-42",
                                    "update": [
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": [
                                            "type": "text",
                                            "text": receivedLoadSession
                                                ? "Resumed ok (perm=\(chosenOption))"
                                                : "First turn ok (perm=\(chosenOption))",
                                        ],
                                    ],
                                ],
                            ])
                            sendJSON([
                                "jsonrpc": "2.0",
                                "id": promptReqID,
                                "result": ["stopReason": "end_turn"],
                            ])
                        }
                        continue
                    }

                    guard let method = obj["method"] as? String else { continue }
                    let reqID = obj["id"] as? Int ?? 0

                    switch method {
                    case "initialize":
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": [
                                "protocolVersion": 1,
                                "agentInfo": ["name": "mock-opencode", "version": "1.0"],
                                "agentCapabilities": ["loadSession": true],
                            ],
                        ])
                    case "session/new":
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": ["sessionId": "ext-session-42"],
                        ])
                    case "session/load":
                        receivedLoadSession = true
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": [:],
                        ])
                    case "session/prompt":
                        pendingPromptReqID = reqID
                        // Trigger an inbound permission request first to verify auto-approval roundtrip.
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": 9001,
                            "method": "session/request_permission",
                            "params": [
                                "sessionId": "ext-session-42",
                                "toolCall": ["title": "Run pytest"],
                                "options": [
                                    ["optionId": "opt-once", "name": "Allow Once", "kind": "allow_once"],
                                    ["optionId": "opt-always", "name": "Allow Always", "kind": "allow_always"],
                                ],
                            ],
                        ])
                    default:
                        break
                    }
                }
            }
            return (0, nil)
        }

        let profile = ACPAgentProfile(displayName: "OpenCode", command: ["opencode", "acp"])
        let session = try await store.createSession(
            title: "Remote ACP Chat",
            activeRuntimeID: runtime.descriptor.id,
            workingDirectory: "/srv/api",
            workspaceBinding: .shared(workspaceID: "ssh:ws-1"),
            agentDriverID: profile.driverID
        )

        let driver = DirectACPAgentDriver(
            sessionID: session.sessionID,
            profile: profile,
            runtime: runtime,
            sessionStore: store,
            planStore: planStore,
            redactor: redactor,
            initialWorkingDirectory: "/srv/api"
        )

        let first = try await driver.runPrompt("Run tests")
        #expect(first.finalText == "First turn ok (perm=opt-always)")
        #expect(first.finalReasoning == "Checking tests")

        let persisted = try #require(try await store.projection(for: session.sessionID))
        #expect(persisted.externalSessionID == "ext-session-42")
        #expect(persisted.sharedWorkspaceID == "ssh:ws-1")
        #expect(persisted.agentDriverID == profile.driverID)

        // Disconnect and create a brand-new driver instance to verify `session/load` recovery.
        await driver.disconnect()

        let driver2 = DirectACPAgentDriver(
            sessionID: session.sessionID,
            profile: profile,
            runtime: runtime,
            sessionStore: store,
            planStore: planStore,
            redactor: redactor,
            initialWorkingDirectory: "/srv/api"
        )
        _ = try await driver2.syncFromStore()
        let second = try await driver2.runPrompt("Follow up")
        #expect(second.finalText == "Resumed ok (perm=opt-always)")
        await driver2.disconnect()
    }

    @Test("SessionStore Schema v3 scopes remapWorkingDirectory by runtimeID so local renames never touch SSH sessions")
    func remapWorkingDirectoryRespectsRuntimeID() async throws {
        let dir = makeTempDir("remap-rt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        defer { Task { try? await store.close() } }

        let localSess = try await store.createSession(
            title: "Local",
            activeRuntimeID: .defaultLocal,
            workingDirectory: "/workspaces/demo",
            workspaceBinding: .shared(workspaceID: "local:demo")
        )
        let sshRuntimeID = RuntimeID.ssh(hostID: UUID())
        let sshSess = try await store.createSession(
            title: "Remote",
            activeRuntimeID: sshRuntimeID,
            workingDirectory: "/workspaces/demo",
            workspaceBinding: .shared(workspaceID: "ssh:demo")
        )

        let count = try await store.remapWorkingDirectory(
            from: "/workspaces/demo",
            to: "/workspaces/renamed",
            runtimeID: .defaultLocal,
            workspaceIDRemap: .set("local:renamed")
        )
        #expect(count == 1)

        let updatedLocal = try #require(try await store.projection(for: localSess.sessionID))
        let untouchedSSH = try #require(try await store.projection(for: sshSess.sessionID))
        #expect(updatedLocal.workingDirectory == "/workspaces/renamed")
        #expect(updatedLocal.sharedWorkspaceID == "local:renamed")
        #expect(untouchedSSH.workingDirectory == "/workspaces/demo")
        #expect(untouchedSSH.sharedWorkspaceID == "ssh:demo")
    }

    @Test("FileEditGuard isolates optimistic locks across distinct runtimes sharing identical POSIX paths")
    func fileEditGuardIsolatesAcrossRuntimes() async throws {
        let dirA = makeTempDir("guard-a")
        let dirB = makeTempDir("guard-b")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let layoutA = WorkspaceStorageLayout(baseDirectory: dirA)
        let layoutB = WorkspaceStorageLayout(baseDirectory: dirB)
        try layoutA.ensureBaseDirectoriesExist()
        try layoutB.ensureBaseDirectoriesExist()

        let guardActor = FileEditGuard(layout: layoutA)
        let sid = SessionID()
        let ctx = RuntimeSessionContext(sessionID: sid, workingDirectory: "/tmp")

        let vfsA = LocalDirectoryGuestVFS(rootDirectory: dirA.appendingPathComponent("vfs"))
        let vfsB = LocalDirectoryGuestVFS(rootDirectory: dirB.appendingPathComponent("vfs"))
        try await vfsA.writeFile(Data("hostA".utf8), at: "/tmp/app.txt", createIntermediateDirectories: true)
        try await vfsB.writeFile(Data("hostB".utf8), at: "/tmp/app.txt", createIntermediateDirectories: true)

        let rtA = RuntimeID.ssh(hostID: UUID())
        let rtB = RuntimeID.ssh(hostID: UUID())
        let fsA = MountedRuntimeFileSystem(runtimeID: rtA, context: ctx, layout: layoutA, guestVFS: vfsA)
        let fsB = MountedRuntimeFileSystem(runtimeID: rtB, context: ctx, layout: layoutB, guestVFS: vfsB)

        // Read on host A only.
        _ = try await guardActor.readAndTrack(at: "/tmp/app.txt", in: ctx, fileSystem: fsA)

        // Attempting to write on host B without reading host B must fail with readBeforeEditRequired.
        await #expect(throws: FileEditGuardError.self) {
            _ = try await guardActor.writeTracked(
                Data("overwrite-b".utf8),
                at: "/tmp/app.txt",
                in: ctx,
                fileSystem: fsB,
                lockMode: .createNewOrMatchPriorRead
            )
        }
    }

    @Test("PolicyEngine deterministic guardrails and StaticPrefixBuilder remote SSH locality rendering")
    func policyWorkspaceRootAndRemoteStaticPrefix() async throws {
        let policy = PolicyEngine()
        let sid = SessionID()

        let insideRemote = await policy.evaluate(
            .toolInvocation(
                toolName: "fs_write",
                riskLevel: .medium,
                summary: "write inside /srv/api",
                scopeKey: "tool:fs_write",
                targetPaths: ["/srv/api/src/index.ts"],
                workingDirectory: "/srv/api/src",
                workspaceRoot: "/srv/api",
                homeDirectory: "/home/ubuntu"
            ),
            sessionID: sid,
            workspaceBinding: .shared(workspaceID: "ssh:ws-1")
        )
        #expect(insideRemote.isAllowed)

        let catastrophicRemote = await policy.evaluate(
            .toolInvocation(
                toolName: "fs_write",
                riskLevel: .medium,
                summary: "overwrite /dev/sda",
                scopeKey: "tool:fs_write",
                targetPaths: ["/dev/sda"],
                workingDirectory: "/srv/api/src",
                workspaceRoot: "/srv/api",
                homeDirectory: "/home/ubuntu"
            ),
            sessionID: sid,
            workspaceBinding: .shared(workspaceID: "ssh:ws-1")
        )
        #expect(!catastrophicRemote.isAllowed)

        let sshDescriptor = RuntimeDescriptor(
            id: .ssh(hostID: UUID()),
            displayName: "Prod Box",
            architecture: "x86_64",
            osSummary: "Ubuntu 24.04",
            shellDialect: .bash,
            capabilities: [.interactivePTY, .backgroundProcesses, .portForwarding, .remoteContentSearch],
            locality: .remoteSSH(hostLabel: "ubuntu@prod.internal"),
            homeDirectory: "/home/ubuntu"
        )
        let rendered = StaticPrefixBuilder.renderRuntimeDescriptor(sshDescriptor)
        #expect(rendered.contains("Remote SSH Host (ubuntu@prod.internal)"))
        #expect(rendered.contains("/home/ubuntu"))
        #expect(!rendered.contains("Workspaces Root: /workspaces"))
        #expect(!rendered.contains("BusyBox ash"))
    }

    @Test("ACPUpdateProjector redacts secrets split across chunk boundaries and produces valid tool-call event sequence")
    func acpProjectorSplitSecretAndValidEventSequence() async throws {
        let redactor = try Redactor(exactSecrets: ["SUPER_SECRET_TOKEN_987654321"])
        var projector = ACPUpdateProjector(turnID: UUID())

        projector.apply(.agentMessageChunk(text: "Key is SUPER_SECRET_"), redactor: redactor)
        projector.apply(.agentMessageChunk(text: "TOKEN_987654321 here."), redactor: redactor)
        #expect(!projector.accumulatedText.contains("SUPER_SECRET_TOKEN_987654321"))
        #expect(projector.accumulatedText.contains("[REDACTED]"))

        projector.apply(
            .toolCall(ACPToolCallSnapshot(
                toolCallId: "tc-1",
                title: "bash",
                kind: "execute",
                status: .completed,
                rawInputJSON: #"{"cmd":"ls"}"#,
                rawOutputText: "file.txt"
            )),
            redactor: redactor
        )

        let events = projector.finalizedEvents(modelID: "acp:OpenCode", finishReason: .stop)
        #expect(events.count == 3)
        if case .assistantTurn(let first) = events[0] {
            #expect(first.toolCalls.count == 1)
            #expect(first.toolCalls[0].callID == "tc-1")
            #expect(first.finishReason == .toolCalls)
            #expect(first.text.contains("[REDACTED]"))
            #expect(!first.text.contains("SUPER_SECRET_TOKEN_987654321"))
        } else {
            Issue.record("Expected assistantTurn(toolCalls:) first, got \(events[0])")
        }
        if case .toolResultBatch(let batch) = events[1] {
            #expect(batch.results.count == 1)
            #expect(batch.results[0].callID == "tc-1")
        } else {
            Issue.record("Expected toolResultBatch second, got \(events[1])")
        }
        if case .assistantTurn(let final) = events[2] {
            #expect(final.toolCalls.isEmpty)
            #expect(final.finishReason == .stop)
        } else {
            Issue.record("Expected final assistantTurn third, got \(events[2])")
        }
    }

    @Test("DirectACPAgentDriver isolates session/load history replay, does not wipe externalSessionID on load error, and supports explicit resetRemoteSession")
    func directACPLoadReplayIsolationAndHonestReset() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-acp-load-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempDir)
        try await runtime.boot()

        let mode = OSAllocatedUnfairLock(initialState: "fail_load")
        await runtime.setHandler { _, _, _, yield, stdinStream in
            var buffer = Data()
            for await chunk in stdinStream {
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[..<nl])
                    buffer.removeSubrange(...nl)
                    guard let obj = try? JSONDecoder().decode([String: JSONValue].self, from: line),
                          let method = obj["method"], case .string(let m) = method,
                          let idVal = obj["id"] else { continue }
                    func send(_ payload: JSONValue) {
                        var encoded = (try? JSONEncoder().encode(payload)) ?? Data()
                        encoded.append(0x0A)
                        yield(.output(stream: .stdout, data: encoded))
                    }
                    switch m {
                    case "initialize":
                        send(.object([
                            "jsonrpc": .string("2.0"),
                            "id": idVal,
                            "result": .object([
                                "protocolVersion": .integer(1),
                                "agentCapabilities": .object(["loadSession": .bool(true)]),
                            ]),
                        ]))
                    case "session/load":
                        let currentMode = mode.withLock { $0 }
                        if currentMode == "fail_load" {
                            send(.object([
                                "jsonrpc": .string("2.0"),
                                "id": idVal,
                                "error": .object(["code": .integer(-32001), "message": .string("remote session expired")]),
                            ]))
                        } else {
                            // Emit historical replay updates BEFORE replying to session/load!
                            send(.object([
                                "jsonrpc": .string("2.0"),
                                "method": .string("session/update"),
                                "params": .object([
                                    "update": .object([
                                        "sessionUpdate": .string("agent_message_chunk"),
                                        "content": .object(["type": .string("text"), "text": .string("HISTORICAL_REPLAY_SHOULD_NOT_APPEAR")]),
                                    ]),
                                ]),
                            ]))
                            send(.object([
                                "jsonrpc": .string("2.0"),
                                "id": idVal,
                                "result": .object([:]),
                            ]))
                        }
                    case "session/new":
                        send(.object([
                            "jsonrpc": .string("2.0"),
                            "id": idVal,
                            "result": .object(["sessionId": .string("fresh-remote-99")]),
                        ]))
                    case "session/prompt":
                        send(.object([
                            "jsonrpc": .string("2.0"),
                            "method": .string("session/update"),
                            "params": .object([
                                "update": .object([
                                    "sessionUpdate": .string("agent_message_chunk"),
                                    "content": .object(["type": .string("text"), "text": .string("Fresh reply")]),
                                ]),
                            ]),
                        ]))
                        send(.object([
                            "jsonrpc": .string("2.0"),
                            "id": idVal,
                            "result": .object(["stopReason": .string("end_turn")]),
                        ]))
                    default:
                        break
                    }
                }
            }
            return (0, nil)
        }

        let redactor = try Redactor()
        let store = try SessionStore(databaseURL: tempDir.appendingPathComponent("sessions.sqlite"), redactor: redactor)
        defer { Task { try? await store.close() } }
        let planStore = PlanStore(sessionStore: store)
        let profile = ACPAgentProfile(displayName: "MockACP", command: ["mock-acp"])
        let sid = SessionID()
        _ = try await store.createSession(
            id: sid,
            title: "ACP Resume Test",
            activeRuntimeID: runtime.descriptor.id,
            agentDriverID: profile.driverID,
            externalSessionID: "persisted-remote-42"
        )

        let driver = DirectACPAgentDriver(
            sessionID: sid,
            profile: profile,
            runtime: runtime,
            sessionStore: store,
            planStore: planStore,
            redactor: redactor
        )
        _ = try await driver.syncFromStore()

        // 1. session/load failure must NOT silently wipe externalSessionID!
        do {
            _ = try await driver.runPrompt("Hello after transient outage")
            Issue.record("Expected sessionLoadFailed error")
        } catch let err as ACPError {
            if case .sessionLoadFailed(let rid, _) = err {
                #expect(rid == "persisted-remote-42")
            } else {
                Issue.record("Expected sessionLoadFailed, got \(err)")
            }
        }
        let stillPersisted = try await store.projection(for: sid)?.externalSessionID
        #expect(stillPersisted == "persisted-remote-42")

        // 2. When session/load succeeds and replays old chunks, they must NOT pollute the new turn!
        mode.withLock { $0 = "replay_load" }
        let summary = try await driver.runPrompt("Continue cleanly")
        #expect(summary.finalText == "Fresh reply")
        #expect(!summary.finalText.contains("HISTORICAL_REPLAY_SHOULD_NOT_APPEAR"))

        // 3. Explicit resetRemoteSession clears persisted externalSessionID and creates a new one on next turn.
        _ = try await driver.resetRemoteSession()
        #expect(try await store.projection(for: sid)?.externalSessionID == nil)
        let summary2 = try await driver.runPrompt("Start fresh")
        #expect(summary2.finalText == "Fresh reply")
        #expect(try await store.projection(for: sid)?.externalSessionID == "fresh-remote-99")
    }

    @Test("DirectACPAgentDriver cancelCurrentTurn cancels a stuck handshake promptly without wedging the session")
    func directACPCancelStuckHandshake() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-acp-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempDir)
        try await runtime.boot()
        await runtime.setHandler { _, _, _, _, stdinStream in
            // Never respond to initialize; wait until terminated/stdin closed.
            for await _ in stdinStream {
                try? await Task.sleep(for: .seconds(30))
            }
            return (0, nil)
        }

        let redactor = try Redactor()
        let store = try SessionStore(databaseURL: tempDir.appendingPathComponent("sessions.sqlite"), redactor: redactor)
        defer { Task { try? await store.close() } }
        let planStore = PlanStore(sessionStore: store)
        let profile = ACPAgentProfile(displayName: "HangingACP", command: ["hanging-acp"])
        let sid = SessionID()
        _ = try await store.createSession(
            id: sid,
            title: "ACP Cancel Test",
            activeRuntimeID: runtime.descriptor.id,
            agentDriverID: profile.driverID
        )

        let driver = DirectACPAgentDriver(
            sessionID: sid,
            profile: profile,
            runtime: runtime,
            sessionStore: store,
            planStore: planStore,
            redactor: redactor
        )
        _ = try await driver.syncFromStore()

        let runTask = Task {
            try await driver.runPrompt("This handshake hangs")
        }
        // Wait until running.
        for _ in 0..<50 {
            if driver.currentSnapshot.phase.isExecuting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(driver.currentSnapshot.phase.isExecuting)

        await driver.cancelCurrentTurn(reason: "Stop hanging ACP")
        do {
            _ = try await runTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        if case .cancelled = driver.currentSnapshot.phase {
            // Cleanly converged!
        } else {
            Issue.record("Expected .cancelled phase, got \(driver.currentSnapshot.phase)")
        }
    }

    @Test("ACPStdioClient parses configOptions, legacy models/modes normalization, usage_update, available_commands_update, and prompt usage")
    func acpWireParsingAndNormalization() {
        // 1. Standard grouped configOptions + boolean option
        let setupPayload: JSONValue = .object([
            "sessionId": .string("sess-std-1"),
            "configOptions": .array([
                .object([
                    "id": .string("model"),
                    "name": .string("Model"),
                    "category": .string("model"),
                    "type": .string("select"),
                    "currentValue": .string("anthropic/claude-sonnet-4-5"),
                    "options": .array([
                        .object([
                            "group": .string("anthropic"),
                            "name": .string("Anthropic"),
                            "options": .array([
                                .object(["value": .string("anthropic/claude-sonnet-4-5"), "name": .string("Claude Sonnet 4.5")]),
                                .object(["value": .string("anthropic/claude-opus-4-6"), "name": .string("Claude Opus 4.6"), "description": .string("Deep reasoning")]),
                            ]),
                        ]),
                    ]),
                ]),
                .object([
                    "id": .string("auto_apply"),
                    "name": .string("Auto Apply"),
                    "category": .string("_auto_apply"),
                    "type": .string("boolean"),
                    "currentValue": .bool(true),
                ]),
            ]),
        ])
        let parsedStd = ACPStdioClient.parseSessionSetupResult(setupPayload)
        #expect(parsedStd.sessionID == "sess-std-1")
        #expect(parsedStd.configOptions.count == 2)
        #expect(parsedStd.configOptions[0].category == .model)
        #expect(parsedStd.configOptions[0].mutationMethod == .setConfigOption)
        #expect(parsedStd.configOptions[0].currentDisplayValue == "Claude Sonnet 4.5")
        #expect(parsedStd.configOptions[0].allSelectChoices.count == 2)
        #expect(parsedStd.configOptions[1].kind == .boolean(currentValue: true))

        // 2. Legacy top-level `models` + `modes` normalized into unified ACPSessionConfigOption at wire edge
        let legacyPayload: JSONValue = .object([
            "sessionId": .string("sess-legacy-1"),
            "models": .object([
                "currentModelId": .string("gpt-5"),
                "availableModels": .array([
                    .object(["modelId": .string("gpt-5"), "name": .string("GPT-5")]),
                    .object(["modelId": .string("o3"), "name": .string("o3")]),
                ]),
            ]),
            "modes": .object([
                "currentModeId": .string("code"),
                "availableModes": .array([
                    .object(["id": .string("code"), "name": .string("Code")]),
                    .object(["id": .string("plan"), "name": .string("Plan")]),
                ]),
            ]),
        ])
        let parsedLegacy = ACPStdioClient.parseSessionSetupResult(legacyPayload)
        #expect(parsedLegacy.configOptions.count == 2)
        #expect(parsedLegacy.configOptions[0].category == .model)
        #expect(parsedLegacy.configOptions[0].mutationMethod == .legacySetModel)
        #expect(parsedLegacy.configOptions[0].currentDisplayValue == "GPT-5")
        #expect(parsedLegacy.configOptions[1].category == .mode)
        #expect(parsedLegacy.configOptions[1].mutationMethod == .legacySetMode)
        #expect(parsedLegacy.configOptions[1].currentDisplayValue == "Code")

        // 3. usage_update with object cost + bare double cost
        let usageObjUpdate = ACPStdioClient.parseSessionUpdate(params: .object([
            "update": .object([
                "sessionUpdate": .string("usage_update"),
                "used": .integer(45_000),
                "size": .integer(200_000),
                "cost": .object(["amount": .number(0.0425), "currency": .string("USD")]),
            ]),
        ]))
        #expect(usageObjUpdate == .usageUpdate(ACPContextUsage(usedTokens: 45_000, windowTokens: 200_000, costAmount: 0.0425, costCurrency: "USD")))
        #expect(usageObjUpdate.isSessionMetadataUpdate == true)

        // 4. available_commands_update & current_mode_update
        let commandsUpdate = ACPStdioClient.parseSessionUpdate(params: .object([
            "update": .object([
                "sessionUpdate": .string("available_commands_update"),
                "availableCommands": .array([
                    .object(["name": .string("/compact"), "description": .string("Compact history")]),
                    .object([
                        "name": .string("review"),
                        "description": .string("Review path"),
                        "input": .object(["hint": .string("<path>")]),
                    ]),
                ]),
            ]),
        ]))
        #expect(commandsUpdate == .availableCommandsUpdate([
            ACPAvailableCommand(name: "compact", description: "Compact history", inputHint: nil),
            ACPAvailableCommand(name: "review", description: "Review path", inputHint: "<path>"),
        ]))

        let modeUpdate = ACPStdioClient.parseSessionUpdate(params: .object([
            "update": .object([
                "sessionUpdate": .string("current_mode_update"),
                "currentModeId": .string("plan"),
            ]),
        ]))
        #expect(modeUpdate == .currentModeUpdate(modeID: "plan"))

        // 5. session/prompt response usage
        let promptResp = ACPStdioClient.parsePromptResponse(.object([
            "stopReason": .string("end_turn"),
            "usage": .object([
                "inputTokens": .integer(12_000),
                "outputTokens": .integer(850),
                "cachedReadTokens": .integer(9_000),
            ]),
        ]))
        #expect(promptResp.stopReason == .endTurn)
        #expect(promptResp.usage == TokenUsage(inputTokens: 12_000, outputTokens: 850, cachedInputTokens: 9_000))
    }

    @Test("ACPUpdateProjector preserves chronological multi-step order across interleaved text, thought, and tools")
    func acpProjectorMultiStepChronologicalOrder() {
        var projector = ACPUpdateProjector(turnID: UUID())

        projector.apply(.agentThoughtChunk(text: "Step 1 thought"))
        projector.apply(.agentMessageChunk(text: "Reading file."))
        projector.apply(.toolCall(ACPToolCallSnapshot(toolCallId: "t1", title: "Read", status: .inProgress)))
        projector.apply(.toolCallUpdate(toolCallId: "t1", title: nil, status: .completed, rawInputJSON: nil, rawOutputText: "content"))

        projector.apply(.agentThoughtChunk(text: "Step 2 thought"))
        projector.apply(.agentMessageChunk(text: "Editing file."))
        projector.apply(.toolCall(ACPToolCallSnapshot(toolCallId: "t2", title: "Edit", status: .inProgress)))
        projector.apply(.toolCallUpdate(toolCallId: "t2", title: nil, status: .completed, rawInputJSON: nil, rawOutputText: "patched"))

        projector.apply(.agentMessageChunk(text: "All fixed!"))

        let usage = TokenUsage(inputTokens: 5_000, outputTokens: 400, cachedInputTokens: 2_000)
        let events = projector.finalizedEvents(modelID: "Claude Opus 4.6", finishReason: .stop, usage: usage)
        // Step 1 (assistant+tool + result) + Step 2 (assistant+tool + result) + Final assistant = 5 events
        #expect(events.count == 5)
        if case .assistantTurn(let s1) = events[0] {
            #expect(s1.text == "Reading file.")
            #expect(s1.reasoning == "Step 1 thought")
            #expect(s1.toolCalls.map(\.callID) == ["t1"])
        } else {
            Issue.record("Expected step 1 assistantTurn")
        }
        if case .assistantTurn(let s2) = events[2] {
            #expect(s2.text == "Editing file.")
            #expect(s2.reasoning == "Step 2 thought")
            #expect(s2.toolCalls.map(\.callID) == ["t2"])
        } else {
            Issue.record("Expected step 2 assistantTurn")
        }
        if case .assistantTurn(let final) = events[4] {
            #expect(final.text == "All fixed!")
            #expect(final.usage == usage)
            #expect(final.modelID == "Claude Opus 4.6")
        } else {
            Issue.record("Expected final assistantTurn")
        }
    }

    @Test("DirectACPAgentDriver supports single-flight prepareSession, configOptions mutation, resource_link attachments, and metadata updates during session/load")
    func directACPControlPlaneAndTelemetry() async throws {
        let dir = makeTempDir("direct-acp-control-plane")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        defer { Task { try? await store.close() } }
        let planStore = PlanStore(sessionStore: store)
        let redactor = try Redactor()

        let runtime = InMemoryMockRuntime(storageBaseDirectory: dir)
        try await runtime.boot()

        let counters = OSAllocatedUnfairLock(initialState: (initCount: 0, loadCount: 0, sawResourceLink: false))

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
                          let method = obj["method"] as? String else {
                        continue
                    }
                    let reqID = obj["id"] as? Int ?? 0

                    switch method {
                    case "initialize":
                        counters.withLock { $0.initCount += 1 }
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": [
                                "protocolVersion": 1,
                                "agentInfo": ["name": "claude-agent-acp", "version": "2.1.0"],
                                "agentCapabilities": ["loadSession": true],
                            ],
                        ])
                    case "session/new":
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": [
                                "sessionId": "ext-cp-1",
                                "configOptions": [
                                    [
                                        "id": "model",
                                        "name": "Model",
                                        "category": "model",
                                        "type": "select",
                                        "currentValue": "claude-sonnet",
                                        "options": [
                                            ["value": "claude-sonnet", "name": "Claude Sonnet 4.5"],
                                            ["value": "claude-opus", "name": "Claude Opus 4.6"],
                                        ],
                                    ],
                                    [
                                        "id": "thought_level",
                                        "name": "Thinking",
                                        "category": "thought_level",
                                        "type": "select",
                                        "currentValue": "medium",
                                        "options": [
                                            ["value": "low", "name": "Low"],
                                            ["value": "medium", "name": "Medium"],
                                        ],
                                    ],
                                ],
                            ],
                        ])
                        sendJSON([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": "ext-cp-1",
                                "update": [
                                    "sessionUpdate": "available_commands_update",
                                    "availableCommands": [
                                        ["name": "compact", "description": "Compact context"],
                                    ],
                                ],
                            ],
                        ])
                    case "session/load":
                        counters.withLock { $0.loadCount += 1 }
                        // Historical transcript chunk MUST be ignored during load,
                        // while usage_update MUST be preserved!
                        sendJSON([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": "ext-cp-1",
                                "update": [
                                    "sessionUpdate": "agent_message_chunk",
                                    "content": ["type": "text", "text": "STALE_REPLAY"],
                                ],
                            ],
                        ])
                        sendJSON([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": "ext-cp-1",
                                "update": [
                                    "sessionUpdate": "usage_update",
                                    "used": 64_000,
                                    "size": 200_000,
                                    "cost": ["amount": 0.12, "currency": "USD"],
                                ],
                            ],
                        ])
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": [:],
                        ])
                    case "session/set_config_option":
                        // Switching to opus expands thought_level choices dynamically.
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": [
                                "configOptions": [
                                    [
                                        "id": "model",
                                        "name": "Model",
                                        "category": "model",
                                        "type": "select",
                                        "currentValue": "claude-opus",
                                        "options": [
                                            ["value": "claude-sonnet", "name": "Claude Sonnet 4.5"],
                                            ["value": "claude-opus", "name": "Claude Opus 4.6"],
                                        ],
                                    ],
                                    [
                                        "id": "thought_level",
                                        "name": "Thinking",
                                        "category": "thought_level",
                                        "type": "select",
                                        "currentValue": "high",
                                        "options": [
                                            ["value": "low", "name": "Low"],
                                            ["value": "medium", "name": "Medium"],
                                            ["value": "high", "name": "High"],
                                        ],
                                    ],
                                ],
                            ],
                        ])
                    case "session/prompt":
                        if let params = obj["params"] as? [String: Any],
                           let promptBlocks = params["prompt"] as? [[String: Any]],
                           promptBlocks.contains(where: { ($0["type"] as? String) == "resource_link" }) {
                            counters.withLock { $0.sawResourceLink = true }
                        }
                        sendJSON([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": "ext-cp-1",
                                "update": [
                                    "sessionUpdate": "usage_update",
                                    "used": 25_000,
                                    "size": 200_000,
                                    "cost": ["amount": 0.05, "currency": "USD"],
                                ],
                            ],
                        ])
                        sendJSON([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": "ext-cp-1",
                                "update": [
                                    "sessionUpdate": "agent_message_chunk",
                                    "content": ["type": "text", "text": "Reviewed attached file."],
                                ],
                            ],
                        ])
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": [
                                "stopReason": "end_turn",
                                "usage": [
                                    "inputTokens": 20_000,
                                    "outputTokens": 500,
                                    "cachedReadTokens": 15_000,
                                ],
                            ],
                        ])
                    default:
                        break
                    }
                }
            }
            return (0, nil)
        }

        let profile = ACPAgentProfile(displayName: "Claude Code", command: ["claude-agent-acp"])
        let session = try await store.createSession(
            title: "Control Plane ACP",
            activeRuntimeID: runtime.descriptor.id,
            workingDirectory: "/srv/app",
            agentDriverID: profile.driverID
        )
        let driver = DirectACPAgentDriver(
            sessionID: session.sessionID,
            profile: profile,
            runtime: runtime,
            sessionStore: store,
            planStore: planStore,
            redactor: redactor,
            initialWorkingDirectory: "/srv/app"
        )
        _ = try await driver.syncFromStore()

        // 1. Concurrent prepareSession calls must single-flight deduplicate to 1 initialize.
        async let w1: Void = driver.prepareSession()
        async let w2: Void = driver.prepareSession()
        _ = await (w1, w2)

        #expect(counters.withLock { $0.initCount } == 1)
        let warmed = try #require(driver.currentSnapshot.externalSessionState)
        #expect(warmed.connectionState == .connected)
        #expect(warmed.activeModelDisplayName == "Claude Sonnet 4.5")
        #expect(warmed.thoughtLevelOption?.currentDisplayValue == "Medium")

        // Give dispatch stream a moment for trailing available_commands_update.
        for _ in 0..<20 {
            if driver.currentSnapshot.externalSessionState?.compactCommand != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(driver.currentSnapshot.externalSessionState?.compactCommand?.name == "compact")

        // 2. Switching model updates dependent thought_level options returned by server.
        let afterSwitch = try await driver.setConfigOption(id: "model", value: .string("claude-opus"))
        #expect(afterSwitch.externalSessionState?.activeModelDisplayName == "Claude Opus 4.6")
        #expect(afterSwitch.externalSessionState?.thoughtLevelOption?.currentDisplayValue == "High")
        #expect(afterSwitch.externalSessionState?.thoughtLevelOption?.allSelectChoices.count == 3)

        // 3. Prompt with attachment emits `resource_link`, records usage & modelID, updates contextUsage.
        let summary = try await driver.runPrompt("Inspect this", attachments: [.inferredFromLegacyPath("/srv/app/README.md")])
        #expect(counters.withLock { $0.sawResourceLink } == true)
        #expect(summary.totalUsage == TokenUsage(inputTokens: 20_000, outputTokens: 500, cachedInputTokens: 15_000))
        #expect(driver.currentSnapshot.cacheMetrics.totalInputTokens == 20_000)
        #expect(driver.currentSnapshot.cacheMetrics.totalCachedInputTokens == 15_000)
        #expect(driver.currentSnapshot.externalSessionState?.contextUsage?.usedTokens == 25_000)
        #expect(driver.currentSnapshot.externalSessionState?.contextUsage?.windowTokens == 200_000)

        let events = try await store.loadTree(for: session.sessionID).activePath
        let lastAssistant = events.reversed().compactMap { env -> AssistantTurnEvent? in
            if case .assistantTurn(let turn) = env.payload { return turn }
            return nil
        }.first
        #expect(lastAssistant?.modelID == "Claude Opus 4.6")
        #expect(lastAssistant?.usage == TokenUsage(inputTokens: 20_000, outputTokens: 500, cachedInputTokens: 15_000))

        // 4. Reconnect runs session/load, keeps usage_update emitted during load, ignores replay text.
        let reconnected = try await driver.reconnectSession()
        #expect(counters.withLock { $0.loadCount } == 1)
        #expect(reconnected.externalSessionState?.connectionState == .connected)
        #expect(reconnected.externalSessionState?.contextUsage?.usedTokens == 64_000)
        #expect(reconnected.externalSessionState?.contextUsage?.costAmount == 0.12)

        await driver.disconnect()
    }

    @Test("DirectACPAgentDriver supports FIFO queuing, cancel-and-preempt steering without dropping follow-ups, and hold-on-cancel")
    func directACPQueueAndSteerPreemption() async throws {
        let dir = makeTempDir("direct-acp-queue-steer")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        defer { Task { try? await store.close() } }
        let planStore = PlanStore(sessionStore: store)
        let redactor = try Redactor()

        let runtime = InMemoryMockRuntime(storageBaseDirectory: dir)
        try await runtime.boot()

        let state = OSAllocatedUnfairLock(initialState: (
            firstPromptStarted: false,
            seenPrompts: [String](),
            cancelCount: 0,
            pendingFirstReqID: Int?.none
        ))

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
                          let method = obj["method"] as? String else {
                        continue
                    }
                    let reqID = obj["id"] as? Int ?? 0

                    switch method {
                    case "initialize":
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": [
                                "protocolVersion": 1,
                                "agentInfo": ["name": "mock-acp", "version": "1.0.0"],
                                "agentCapabilities": ["loadSession": true],
                            ],
                        ])
                    case "session/new":
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": ["sessionId": "ext-queue-1"],
                        ])
                    case "session/prompt":
                        let params = obj["params"] as? [String: Any]
                        let blocks = params?["prompt"] as? [[String: Any]] ?? []
                        let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
                        let isFirst = state.withLock { s -> Bool in
                            s.seenPrompts.append(text)
                            if s.seenPrompts.count == 1 {
                                s.firstPromptStarted = true
                                s.pendingFirstReqID = reqID
                                return true
                            }
                            return false
                        }
                        if !isFirst {
                            sendJSON([
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": [
                                    "sessionId": "ext-queue-1",
                                    "update": [
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": ["type": "text", "text": "Handled: \(text)"],
                                    ],
                                ],
                            ])
                            sendJSON([
                                "jsonrpc": "2.0",
                                "id": reqID,
                                "result": ["stopReason": "end_turn"],
                            ])
                        }
                    case "session/cancel":
                        let firstID = state.withLock { s -> Int? in
                            s.cancelCount += 1
                            let id = s.pendingFirstReqID
                            s.pendingFirstReqID = nil
                            return id
                        }
                        if let firstID {
                            sendJSON([
                                "jsonrpc": "2.0",
                                "id": firstID,
                                "result": ["stopReason": "cancelled"],
                            ])
                        }
                    default:
                        break
                    }
                }
            }
            return (0, nil)
        }

        let profile = ACPAgentProfile(displayName: "Mock ACP", command: ["/usr/bin/mock-acp"])
        let session = try await store.createSession(
            title: "ACP Queue Test",
            activeRuntimeID: runtime.descriptor.id,
            agentDriverID: profile.driverID
        )
        let driver = DirectACPAgentDriver(
            sessionID: session.sessionID,
            profile: profile,
            runtime: runtime,
            sessionStore: store,
            planStore: planStore,
            redactor: redactor
        )
        _ = try await driver.syncFromStore()

        // Start turn 1 (blocks until cancelled).
        _ = try await driver.enqueuePrompt("Slow task 1")
        while !state.withLock({ $0.firstPromptStarted }) {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Queue two follow-ups, then promote the 2nd to `.steer`.
        let followUpID = try await driver.enqueuePrompt("Follow-up task")
        let steerID = try await driver.enqueuePrompt("Urgent steer task")
        #expect(driver.currentSnapshot.queuedPrompts.map(\.id) == [followUpID, steerID])

        let promoted = await driver.promoteQueuedPromptToSteer(id: steerID)
        #expect(promoted)

        // Wait until steer AND follow-up both complete in order!
        while driver.currentSnapshot.hasActiveExecutionOrDrain {
            try await Task.sleep(for: .milliseconds(5))
        }

        let finalState = state.withLock { $0 }
        #expect(finalState.cancelCount == 1)
        #expect(finalState.seenPrompts == ["Slow task 1", "Urgent steer task", "Follow-up task"])
        #expect(driver.currentSnapshot.phase == .idle)
        #expect(driver.currentSnapshot.queuedPrompts.isEmpty)
        #expect(driver.currentSnapshot.isQueueHeld == false)

        await driver.disconnect()
    }

    @Test("DirectACPAgentDriver Stop preserves partial output & cancels unfinished tools, and retryTurn avoids duplicating userTurn")
    func directACPStopPreservesPartialOutputAndRetryTurnReusesUserNode() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-stop-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let redactor = try Redactor()
        let store = try SessionStore(databaseURL: tempDir.appendingPathComponent("sessions.sqlite"), redactor: redactor)
        let planStore = PlanStore(sessionStore: store)
        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempDir)
        try await runtime.prepare()
        try await runtime.boot()

        struct MockACPState: Sendable {
            var seenPrompts: [String] = []
            var pendingCancelReqID: Int?
            var partialSent = false
        }
        let state = OSAllocatedUnfairLock(initialState: MockACPState())

        await runtime.setHandler { _, _, _, yield, stdinStream in
            func sendJSON(_ dict: [String: Any]) {
                guard var data = try? JSONSerialization.data(withJSONObject: dict) else { return }
                data.append(0x0A)
                yield(.output(stream: .stdout, data: data))
            }

            var buffer = Data()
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
                                "agentInfo": ["name": "mock-acp", "version": "1.0.0"],
                                "agentCapabilities": ["loadSession": true],
                            ],
                        ])
                    case "session/new":
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": ["sessionId": "ext-stop-retry-1"],
                        ])
                    case "session/prompt":
                        let params = obj["params"] as? [String: Any]
                        let blocks = params?["prompt"] as? [[String: Any]] ?? []
                        let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
                        let callIndex = state.withLock { s -> Int in
                            s.seenPrompts.append(text)
                            return s.seenPrompts.count
                        }
                        if callIndex == 1 {
                            // Stream partial text + open tool call, then wait for session/cancel.
                            sendJSON([
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": [
                                    "sessionId": "ext-stop-retry-1",
                                    "update": [
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": ["type": "text", "text": "Partial ACP response"],
                                    ],
                                ],
                            ])
                            sendJSON([
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": [
                                    "sessionId": "ext-stop-retry-1",
                                    "update": [
                                        "sessionUpdate": "tool_call",
                                        "toolCallId": "acp_tool_1",
                                        "title": "Running check",
                                        "kind": "execute",
                                        "status": "in_progress",
                                    ],
                                ],
                            ])
                            state.withLock {
                                $0.pendingCancelReqID = reqID
                                $0.partialSent = true
                            }
                        } else {
                            // Second call (retryTurn): finish cleanly.
                            sendJSON([
                                "jsonrpc": "2.0",
                                "method": "session/update",
                                "params": [
                                    "sessionId": "ext-stop-retry-1",
                                    "update": [
                                        "sessionUpdate": "agent_message_chunk",
                                        "content": ["type": "text", "text": "Clean retried ACP answer"],
                                    ],
                                ],
                            ])
                            sendJSON([
                                "jsonrpc": "2.0",
                                "id": reqID,
                                "result": ["stopReason": "end_turn"],
                            ])
                        }
                    case "session/cancel":
                        let targetID = state.withLock { s -> Int? in
                            let id = s.pendingCancelReqID
                            s.pendingCancelReqID = nil
                            return id
                        }
                        if let targetID {
                            sendJSON([
                                "jsonrpc": "2.0",
                                "id": targetID,
                                "result": ["stopReason": "cancelled"],
                            ])
                        }
                    default:
                        break
                    }
                }
            }
            return (0, nil)
        }

        let profile = ACPAgentProfile(displayName: "Mock ACP", command: ["/usr/bin/mock-acp"])
        let session = try await store.createSession(
            title: "ACP Stop Retry Test",
            activeRuntimeID: runtime.descriptor.id,
            agentDriverID: profile.driverID
        )
        let driver = DirectACPAgentDriver(
            sessionID: session.sessionID,
            profile: profile,
            runtime: runtime,
            sessionStore: store,
            planStore: planStore,
            redactor: redactor
        )
        _ = try await driver.syncFromStore()

        // 1. Start turn, wait for partial text + tool call, then cancel.
        let runTask = Task { try await driver.runPrompt("Inspect project") }
        while !state.withLock({ $0.partialSent }) || (driver.currentSnapshot.streaming?.accumulatedText.isEmpty ?? true) {
            try await Task.sleep(for: .milliseconds(5))
        }
        await driver.cancelCurrentTurn(reason: "User pressed stop")
        _ = try? await runTask.value

        let eventsAfterStop = try await store.activePathEvents(for: session.sessionID)
        let partialAssistant = try #require(eventsAfterStop.compactMap { e -> AssistantTurnEvent? in
            if case .assistantTurn(let m) = e.payload { return m }
            return nil
        }.last)
        #expect(partialAssistant.text == "Partial ACP response")
        #expect(partialAssistant.finishReason == .toolCalls)

        let toolBatch = try #require(eventsAfterStop.compactMap { e -> ToolResultBatchEvent? in
            if case .toolResultBatch(let b) = e.payload { return b }
            return nil
        }.last)
        #expect(toolBatch.results.count == 1)
        #expect(toolBatch.results[0].callID == "acp_tool_1")
        #expect(toolBatch.results[0].errorCode == "tool_cancelled")

        let cancelEvent = try #require(eventsAfterStop.last {
            if case .turnCancelled = $0.payload { return true }
            return false
        })
        if case .turnCancelled(let cancelledPayload) = cancelEvent.payload {
            #expect(cancelledPayload.remotePromptDispatched == true)
        }

        // 2. Post-dispatch cancel: retryTurn MUST refuse to silently duplicate the original prompt into the live remote session.
        await #expect(throws: OrchestratorError.self) {
            _ = try await driver.retryTurn(fromStatusEventID: cancelEvent.id)
        }

        // 3. continueTurn prunes the cancel leaf and continues remotely WITHOUT duplicating the user prompt or persisting a fake .userTurn!
        let contSummary = try await driver.continueTurn(fromEventID: cancelEvent.id)
        #expect(contSummary.finalText == "Clean retried ACP answer")

        let treeAfterContinue = try await store.loadTree(for: session.sessionID)
        #expect(treeAfterContinue.node(id: cancelEvent.id) == nil)
        let eventsAfterContinue = treeAfterContinue.activePath
        let userTurns = eventsAfterContinue.filter {
            if case .userTurn = $0.payload { return true }
            return false
        }
        #expect(userTurns.count == 1) // Never duplicated, zero fake "Continue" user bubble!
        let seen = state.withLock { $0.seenPrompts }
        #expect(seen.count == 2)
        #expect(seen[0] == "Inspect project")
        #expect(seen[1] != "Inspect project")
        #expect(seen[1].contains("Continue"))

        await driver.disconnect()
    }

    @Test("DirectACPAgentDriver pre-dispatch failure sets remotePromptDispatched == false and retryTurn prunes error leaf and dispatches once")
    func directACPPreDispatchFailureAllowsCleanRetry() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("acp-predispatch-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let redactor = try Redactor()
        let store = try SessionStore(databaseURL: tempDir.appendingPathComponent("sessions.sqlite"), redactor: redactor)
        let planStore = PlanStore(sessionStore: store)
        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempDir)
        try await runtime.prepare()
        try await runtime.boot()

        struct PreDispatchMockState: Sendable {
            var spawnCount = 0
            var seenPrompts: [String] = []
        }
        let state = OSAllocatedUnfairLock(initialState: PreDispatchMockState())

        await runtime.setHandler { _, _, _, yield, stdinStream in
            let attempt = state.withLock { s -> Int in
                s.spawnCount += 1
                return s.spawnCount
            }
            if attempt == 1 {
                // Fail during spawn/initialize BEFORE session/prompt is ever dispatched.
                yield(.output(stream: .stderr, data: Data("handshake crash\n".utf8)))
                return (1, nil)
            }

            func sendJSON(_ dict: [String: Any]) {
                guard var data = try? JSONSerialization.data(withJSONObject: dict) else { return }
                data.append(0x0A)
                yield(.output(stream: .stdout, data: data))
            }

            var buffer = Data()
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
                                "agentInfo": ["name": "mock-acp", "version": "1.0.0"],
                                "agentCapabilities": ["loadSession": true],
                            ],
                        ])
                    case "session/new":
                        sendJSON([
                            "jsonrpc": "2.0",
                            "id": reqID,
                            "result": ["sessionId": "ext-predispatch-1"],
                        ])
                    case "session/prompt":
                        let params = obj["params"] as? [String: Any]
                        let blocks = params?["prompt"] as? [[String: Any]] ?? []
                        let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
                        state.withLock { $0.seenPrompts.append(text) }
                        sendJSON([
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": [
                                "sessionId": "ext-predispatch-1",
                                "update": [
                                    "sessionUpdate": "agent_message_chunk",
                                    "content": ["type": "text", "text": "Dispatched once cleanly"],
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

        let profile = ACPAgentProfile(displayName: "Mock ACP", command: ["/usr/bin/mock-acp"])
        let session = try await store.createSession(
            title: "ACP Pre-Dispatch Retry",
            activeRuntimeID: runtime.descriptor.id,
            agentDriverID: profile.driverID
        )
        let driver = DirectACPAgentDriver(
            sessionID: session.sessionID,
            profile: profile,
            runtime: runtime,
            sessionStore: store,
            planStore: planStore,
            redactor: redactor
        )
        _ = try await driver.syncFromStore()

        _ = try? await driver.runPrompt("Build release")
        let eventsAfterFail = try await store.activePathEvents(for: session.sessionID)
        let failEvent = try #require(eventsAfterFail.last {
            if case .turnFailed = $0.payload { return true }
            return false
        })
        if case .turnFailed(let failed) = failEvent.payload {
            #expect(failed.remotePromptDispatched == false)
        }

        let retrySummary = try await driver.retryTurn(fromStatusEventID: failEvent.id)
        #expect(retrySummary.finalText == "Dispatched once cleanly")

        let treeAfter = try await store.loadTree(for: session.sessionID)
        #expect(treeAfter.node(id: failEvent.id) == nil)
        #expect(state.withLock { $0.seenPrompts } == ["Build release"]) // Dispatched strictly ONCE!
        #expect(treeAfter.activePath.filter { $0.payload.eventType == .userTurn }.count == 1)

        await driver.disconnect()
    }
}
