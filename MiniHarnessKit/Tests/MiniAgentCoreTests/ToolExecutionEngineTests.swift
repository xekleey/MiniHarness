import Foundation
import os
import Testing
import MiniRuntimeSPI
import MiniRuntimeTesting
import MiniAgentCore

// MARK: - Concurrency Probe Helpers

private actor ConcurrencyTracker {
    private var currentActive: Int = 0
    private var maxConcurrent: Int = 0
    private var events: [String] = []
    private var pathActiveCount: [String: Int] = [:]
    private var maxPathOverlap: [String: Int] = [:]

    func enter(label: String, pathKey: String? = nil) {
        currentActive += 1
        maxConcurrent = max(maxConcurrent, currentActive)
        events.append("start:\(label)")
        if let pathKey {
            let next = (pathActiveCount[pathKey] ?? 0) + 1
            pathActiveCount[pathKey] = next
            maxPathOverlap[pathKey] = max(maxPathOverlap[pathKey] ?? 0, next)
        }
    }

    func exit(label: String, pathKey: String? = nil) {
        currentActive = max(0, currentActive - 1)
        events.append("end:\(label)")
        if let pathKey {
            pathActiveCount[pathKey] = max(0, (pathActiveCount[pathKey] ?? 1) - 1)
        }
    }

    func peakConcurrency() -> Int { maxConcurrent }
    func peakOverlap(for pathKey: String) -> Int { maxPathOverlap[pathKey] ?? 0 }
    func recordedEvents() -> [String] { events }
}

private struct ProbeTool: AgentTool, Sendable {
    private struct Args: Decodable {
        let label: String
        let delayMs: Int
        let path: String?
        let output: String?
    }

    let definition: ToolDefinition
    let tracker: ConcurrencyTracker

    init(name: String, trait: ToolConcurrencyTrait, risk: RiskLevel = .low, tracker: ConcurrencyTracker) {
        self.definition = ToolDefinition(
            name: name,
            description: "Concurrency probe tool",
            parametersSchema: JSONValue.objectSchema(properties: [:]),
            concurrencyTrait: trait,
            defaultRiskLevel: risk
        )
        self.tracker = tracker
    }

    func targetPaths(argumentsJSON: String, context: ToolInvocationContext) throws -> [String] {
        let args = try ToolArgumentDecoder.decode(Args.self, from: argumentsJSON, toolName: definition.name)
        return args.path.map { [$0] } ?? []
    }

    func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Args.self, from: argumentsJSON, toolName: definition.name)
        let canonicalKey = args.path.flatMap { try? context.fileSystem.resolveHostURL(for: $0)?.standardizedFileURL.path }
        await tracker.enter(label: args.label, pathKey: canonicalKey)
        try await Task.sleep(for: .milliseconds(args.delayMs))
        await tracker.exit(label: args.label, pathKey: canonicalKey)
        return ToolOutputPayload(text: args.output ?? "done:\(args.label)")
    }
}

// MARK: - Zero-Intrusion Plugin & MCP Test Doubles

private actor HookTraceRecorder {
    private var entries: [String] = []
    func record(_ entry: String) { entries.append(entry) }
    func all() -> [String] { entries }
}

private struct PluginAuditHook: AgentHook, Sendable {
    let hookID = "plugin.sample.audit"
    let recorder: HookTraceRecorder

    func beforeToolExecution(_ context: inout BeforeToolHookContext) async throws -> BeforeToolHookDecision {
        await recorder.record("before:\(context.call.toolName)")
        return .proceed
    }

    func afterToolExecution(_ context: inout AfterToolHookContext) async throws {
        await recorder.record("after:\(context.call.toolName)")
    }
}

private struct SampleExternalTool: AgentTool, Sendable {
    private struct Args: Decodable { let value: String }

    let definition = ToolDefinition(
        name: "ext_echo",
        description: "Plugin-provided echo tool",
        parametersSchema: JSONValue.objectSchema(
            properties: ["value": .object(["type": .string("string")])],
            required: ["value"]
        ),
        concurrencyTrait: .readOnly,
        defaultRiskLevel: .low
    )

    func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Args.self, from: argumentsJSON, toolName: definition.name)
        return ToolOutputPayload(text: "plugin:\(args.value)")
    }
}

private struct SampleToolPlugin: ToolPlugin, Sendable {
    let id = "dev.miniharness.sample-plugin"
    let displayName = "Sample External Plugin"
    let version = "1.0.0"
    let tools: [any AgentTool] = [SampleExternalTool()]
    let hooks: [any AgentHook]

    init(recorder: HookTraceRecorder) {
        self.hooks = [PluginAuditHook(recorder: recorder)]
    }
}

private actor InMemoryMCPWireTransport: MCPWireTransport {
    nonisolated let inboundMessages: AsyncStream<MCPInboundMessage>
    private let continuation: AsyncStream<MCPInboundMessage>.Continuation

    init() {
        var captured: AsyncStream<MCPInboundMessage>.Continuation!
        self.inboundMessages = AsyncStream<MCPInboundMessage> { cont in
            captured = cont
        }
        self.continuation = captured
    }

    func start() async throws {}

    func send(_ payload: Data) async throws {
        guard let req = try? JSONDecoder().decode(JSONValue.self, from: payload),
              case .object(let dict) = req,
              case .string(let method) = dict["method"] else {
            return
        }
        guard let id = dict["id"] else { return }

        let result: JSONValue
        switch method {
        case "initialize":
            result = .object([
                "protocolVersion": .string(MCPProtocolVersion.v2025_06_18),
                "capabilities": .object(["tools": .object(["listChanged": .bool(true)])]),
                "serverInfo": .object(["name": .string("DocsMCP"), "version": .string("1.0.0")]),
            ])
        case "tools/list":
            result = .object([
                "tools": .array([
                    .object([
                        "name": .string("lookup"),
                        "description": .string("Look up documentation"),
                        "inputSchema": JSONValue.objectSchema(
                            properties: ["query": .object(["type": .string("string")])],
                            required: ["query"]
                        ),
                        "annotations": .object(["readOnlyHint": .bool(true)]),
                    ]),
                ]),
            ])
        case "tools/call":
            var argsText = "{}"
            if case .object(let params) = dict["params"],
               let args = params["arguments"],
               let encoded = try? args.canonicalJSONString() {
                argsText = encoded
            }
            result = .object([
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string("mcp(lookup): \(argsText) token=sk-ant-api03-secretvalue1234567890"),
                    ]),
                ]),
                "isError": .bool(false),
            ])
        default:
            result = .object([:])
        }

        let response: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result,
        ])
        let data = try JSONEncoder().encode(response)
        continuation.yield(.jsonFrame(data))
    }

    func close() async {
        continuation.yield(.transportClosed(nil))
        continuation.finish()
    }
}

// MARK: - ToolExecutionEngine & Core Toolset Tests

@Suite("ToolExecutionEngine, Core Toolset, Concurrency, Offload & Plugins")
struct ToolExecutionEngineTests {
    private struct TestHarness {
        let rootDir: URL
        let runtime: InMemoryMockRuntime
        let sessionStore: SessionStore
        let fileEditGuard: FileEditGuard
        let planStore: PlanStore
        let processRegistry: BackgroundProcessRegistry
        let secretVault: InMemorySecretVault
        let redactor: Redactor
        let policyEngine: PolicyEngine
        let loopDetector: ToolLoopDetector
        let hookPipeline: AgentHookPipeline
        let registry: ToolRegistry
        let engine: ToolExecutionEngine
        let sessionID: SessionID
        let runtimeContext: RuntimeSessionContext

        func teardown() async {
            await processRegistry.terminateAll(gracePeriod: .milliseconds(50))
            await runtime.shutdown()
            try? await sessionStore.close()
            try? FileManager.default.removeItem(at: rootDir)
        }
    }

    private func makeHarness(
        shellDialect: ShellDialect = .posixSh,
        autoAllowWorkspaceWrites: Bool = true,
        maxConcurrentReadOnly: Int = 4,
        offloadThresholdBytes: Int = 16_384,
        mockExecHandler: MockExecHandler? = nil
    ) async throws -> TestHarness {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-s3-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let descriptor = RuntimeDescriptor(
            id: RuntimeID("mock-\(shellDialect.rawValue)"),
            displayName: "Mock Runtime",
            architecture: "aarch64",
            osSummary: "Alpine Linux Mock",
            shellDialect: shellDialect,
            capabilities: [.backgroundProcesses]
        )
        let runtime = InMemoryMockRuntime(
            storageBaseDirectory: rootDir,
            descriptor: descriptor,
            handler: mockExecHandler
        )
        try await runtime.boot()

        let redactor = try Redactor()
        let sessionStore = try SessionStore(
            databaseURL: rootDir.appendingPathComponent("sessions.sqlite"),
            redactor: redactor
        )
        let fileEditGuard = FileEditGuard(layout: runtime.storageLayout)
        let planStore = PlanStore(sessionStore: sessionStore)
        let processRegistry = BackgroundProcessRegistry()
        let secretVault = InMemorySecretVault()
        let policyEngine = PolicyEngine()
        let loopDetector = ToolLoopDetector()
        let hookPipeline = AgentHookPipeline(hooks: [ShellDialectHook()])
        let registry = ToolRegistry(hookPipeline: hookPipeline)
        try await registry.registerCoreTools()

        let engine = ToolExecutionEngine(
            registry: registry,
            policyEngine: policyEngine,
            loopDetector: loopDetector,
            hookPipeline: hookPipeline,
            sessionStore: sessionStore,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            redactor: redactor,
            configuration: ToolExecutionEngineConfiguration(
                maxConcurrentReadOnly: maxConcurrentReadOnly,
                offloadThresholdBytes: offloadThresholdBytes,
                offloadSummaryHeadBytes: 1_024,
                offloadSummaryTailBytes: 1_024
            )
        )

        let sessionID = SessionID()
        _ = try await sessionStore.createSession(
            id: sessionID,
            title: "Stage 3 Test Session",
            activeRuntimeID: descriptor.id
        )
        try runtime.storageLayout.ensureSessionAuxiliaryDirectoriesExist(for: sessionID)
        let runtimeContext = RuntimeSessionContext(sessionID: sessionID)

        return TestHarness(
            rootDir: rootDir,
            runtime: runtime,
            sessionStore: sessionStore,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            secretVault: secretVault,
            redactor: redactor,
            policyEngine: policyEngine,
            loopDetector: loopDetector,
            hookPipeline: hookPipeline,
            registry: registry,
            engine: engine,
            sessionID: sessionID,
            runtimeContext: runtimeContext
        )
    }

    @Test("Concurrency traits enforce readOnly quota parallelism, same-path serialization (including symlink alias), and exclusive barriers")
    func concurrencyTraitSchedulingVerification() async throws {
        let h = try await makeHarness(maxConcurrentReadOnly: 2)
        defer { Task { await h.teardown() } }

        let tracker = ConcurrencyTracker()
        try await h.registry.register([
            ProbeTool(name: "probe_read", trait: .readOnly, risk: .low, tracker: tracker),
            ProbeTool(name: "probe_write", trait: .workspaceMutating, risk: .low, tracker: tracker),
            ProbeTool(name: "probe_excl", trait: .exclusive, risk: .low, tracker: tracker),
        ])

        // Create a real file + internal symlink alias pointing to the exact same file.
        let fs = h.runtime.fileSystem(for: h.runtimeContext)
        try await fs.writeFile(Data("seed".utf8), at: "shared.txt")
        let wsDir = h.runtime.storageLayout.workspacesDirectory
        try FileManager.default.createSymbolicLink(
            atPath: wsDir.appendingPathComponent("alias_shared.txt").path,
            withDestinationPath: "shared.txt"
        )
        let canonicalShared = try #require(try fs.resolveHostURL(for: "shared.txt")).standardizedFileURL.path

        // 1. 4 readOnly calls with quota=2 -> parallel (>1) and bounded (<=2).
        let readCalls = (1...4).map { idx in
            ToolCallRecord(
                callID: "r-\(idx)",
                toolName: "probe_read",
                argumentsJSON: #"{"label":"r\#(idx)","delayMs":60}"#
            )
        }
        let readOutcomes = try await h.engine.executeBatch(
            readCalls,
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(readOutcomes.map(\.result.callID) == ["r-1", "r-2", "r-3", "r-4"])
        #expect(await tracker.peakConcurrency() == 2)

        // 2. Dynamic concurrency quota reduction (e.g. ResourceGovernor Elevated state -> quota = 1).
        await h.engine.setMaxConcurrentReadOnly(1)
        let trackerSerial = ConcurrencyTracker()
        try await h.registry.register(ProbeTool(name: "probe_read_serial", trait: .readOnly, risk: .low, tracker: trackerSerial))
        let serialReads = (1...3).map { idx in
            ToolCallRecord(
                callID: "rs-\(idx)",
                toolName: "probe_read_serial",
                argumentsJSON: #"{"label":"rs\#(idx)","delayMs":30}"#
            )
        }
        _ = try await h.engine.executeBatch(serialReads, runtimeContext: h.runtimeContext, runtime: h.runtime)
        #expect(await trackerSerial.peakConcurrency() == 1)

        // 3. Same-path mutating writes (one via real path, one via symlink alias) MUST serialize strictly in batch order!
        await h.engine.setMaxConcurrentReadOnly(4)
        let mutTracker = ConcurrencyTracker()
        try await h.registry.register([
            ProbeTool(name: "mut_w", trait: .workspaceMutating, risk: .low, tracker: mutTracker),
            ProbeTool(name: "mut_ex", trait: .exclusive, risk: .low, tracker: mutTracker),
            ProbeTool(name: "mut_r", trait: .readOnly, risk: .low, tracker: mutTracker),
        ])

        let mixedBatch = [
            ToolCallRecord(callID: "m1", toolName: "mut_w", argumentsJSON: #"{"label":"w1","delayMs":50,"path":"shared.txt"}"#),
            ToolCallRecord(callID: "m2", toolName: "mut_w", argumentsJSON: #"{"label":"w2","delayMs":50,"path":"alias_shared.txt"}"#),
            ToolCallRecord(callID: "m3", toolName: "mut_w", argumentsJSON: #"{"label":"w3","delayMs":50,"path":"distinct.txt"}"#),
            ToolCallRecord(callID: "m4", toolName: "mut_ex", argumentsJSON: #"{"label":"ex1","delayMs":30}"#),
            ToolCallRecord(callID: "m5", toolName: "mut_r", argumentsJSON: #"{"label":"r_after","delayMs":20}"#),
        ]
        let mixedOutcomes = try await h.engine.executeBatch(
            mixedBatch,
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(mixedOutcomes.map(\.result.callID) == ["m1", "m2", "m3", "m4", "m5"])

        // Zero overlap on canonical `shared.txt` (even across symlink alias!).
        #expect(await mutTracker.peakOverlap(for: canonicalShared) == 1)
        let evs = await mutTracker.recordedEvents()
        let endW1 = try #require(evs.firstIndex(of: "end:w1"))
        let startW2 = try #require(evs.firstIndex(of: "start:w2"))
        #expect(endW1 < startW2)

        // Exclusive barrier: w1, w2, w3 all end BEFORE ex1 starts, and ex1 ends BEFORE r_after starts.
        let endW2 = try #require(evs.firstIndex(of: "end:w2"))
        let endW3 = try #require(evs.firstIndex(of: "end:w3"))
        let startEx1 = try #require(evs.firstIndex(of: "start:ex1"))
        let endEx1 = try #require(evs.firstIndex(of: "end:ex1"))
        let startRAfter = try #require(evs.firstIndex(of: "start:r_after"))
        #expect(endW2 < startEx1)
        #expect(endW3 < startEx1)
        #expect(endEx1 < startRAfter)
    }

    @Test("Offloads outputs exceeding 16KB to harness://offloads/<call_id>.log with full secret redaction everywhere")
    func mandatoryRedactionAnd16KBOffload() async throws {
        let h = try await makeHarness(offloadThresholdBytes: 16_384)
        defer { Task { await h.teardown() } }

        let customSecret = "MINIHARNESS_TOP_SECRET_TOKEN_XYZ987654"
        let anthropicLeak = "sk-ant-api03-supersecretleakvalue1234567890"
        h.redactor.registerSecret(customSecret)

        let tracker = ConcurrencyTracker()
        try await h.registry.register(ProbeTool(name: "big_output", trait: .readOnly, risk: .low, tracker: tracker))

        // Build > 20KB payload embedding secrets in head, middle, and tail.
        let head = "HEAD_MARKER secret=\(customSecret)\n"
        let body = String(repeating: "payload line with key \(anthropicLeak) and padding 0123456789abcdef\n", count: 320)
        let tail = "\nTAIL_MARKER secret=\(customSecret)"
        let payload = head + body + tail
        #expect(payload.utf8.count > 16_384)

        let argsData = try JSONSerialization.data(
            withJSONObject: ["label": "big", "delayMs": 1, "output": payload],
            options: []
        )
        let argsJSON = String(decoding: argsData, as: UTF8.self)

        let outcome = try await h.engine.execute(
            ToolCallRecord(callID: "call-big-01", toolName: "big_output", argumentsJSON: argsJSON),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )

        #expect(!outcome.result.isError)
        let expectedOffloadPath = h.runtime.storageLayout.offloadGuestPath(for: h.sessionID, filename: "call-big-01.log")
        let offloadPath = try #require(outcome.result.offloadedPath)
        #expect(offloadPath == expectedOffloadPath)
        #expect(outcome.artifactPaths.contains(offloadPath))

        // Inline summary must include head, tail, and offload path, and NEVER any plaintext secret!
        #expect(outcome.result.output.contains("HEAD_MARKER"))
        #expect(outcome.result.output.contains("TAIL_MARKER"))
        #expect(outcome.result.output.contains(expectedOffloadPath))
        #expect(!outcome.result.output.contains(customSecret))
        #expect(!outcome.result.output.contains(anthropicLeak))
        #expect(outcome.result.output.contains(Redactor.defaultPlaceholder))

        // Offloaded file on disk must ALSO be fully redacted and readable via fs_read!
        let fs = h.runtime.fileSystem(for: h.runtimeContext)
        let diskBytes = try await fs.readFile(at: offloadPath)
        let diskText = String(decoding: diskBytes, as: UTF8.self)
        #expect(diskText.contains("HEAD_MARKER"))
        #expect(diskText.contains("TAIL_MARKER"))
        #expect(!diskText.contains(customSecret))
        #expect(!diskText.contains(anthropicLeak))

        let readBack = try await h.engine.execute(
            ToolCallRecord(
                callID: "read-offload",
                toolName: "fs_read",
                argumentsJSON: #"{"path":"\#(offloadPath)","offsetLine":1,"limitLines":2}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!readBack.result.isError)
        #expect(readBack.result.output.contains("HEAD_MARKER"))
        #expect(!readBack.result.output.contains(customSecret))
    }

    @Test("Core file tools enforce optimistic locks and support grep/list")
    func coreFileToolsAndOptimisticLockParity() async throws {
        let h = try await makeHarness(autoAllowWorkspaceWrites: true)
        defer { Task { await h.teardown() } }

        // 1. Create new file via fs_write (no prior read required for brand-new file).
        let createRes = try await h.engine.execute(
            ToolCallRecord(
                callID: "fw-1",
                toolName: "fs_write",
                argumentsJSON: #"{"path":"src/app.swift","content":"let version = 1\nlet name = \"MiniHarness\"\n"}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!createRes.result.isError)

        // 2. Externally create an existing file NOT read by fs_read -> fs_edit MUST reject with read_before_edit_required!
        let fs = h.runtime.fileSystem(for: h.runtimeContext)
        try await fs.writeFile(Data("untracked content\n".utf8), at: "untracked.txt")

        let unreadEdit = try await h.engine.execute(
            ToolCallRecord(
                callID: "fe-unread",
                toolName: "fs_edit",
                argumentsJSON: #"{"path":"untracked.txt","oldText":"untracked","newText":"edited"}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(unreadEdit.result.isError)
        #expect(unreadEdit.result.errorCode == "read_before_edit_required")

        // 3. Read `src/app.swift` via fs_read, then edit cleanly via fs_edit.
        let readRes = try await h.engine.execute(
            ToolCallRecord(callID: "fr-1", toolName: "fs_read", argumentsJSON: #"{"path":"src/app.swift"}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!readRes.result.isError)
        #expect(readRes.result.output.contains("1| let version = 1"))

        let editRes = try await h.engine.execute(
            ToolCallRecord(
                callID: "fe-1",
                toolName: "fs_edit",
                argumentsJSON: #"{"path":"src/app.swift","oldText":"let version = 1","newText":"let version = 2"}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!editRes.result.isError)

        // 4. Simulate external terminal modification -> next fs_edit MUST reject with stale_file_conflict
        //    EVEN IF oldText no longer matches the externally edited contents!
        try await Task.sleep(for: .milliseconds(15))
        try await fs.writeFile(Data("let version = 99\nlet name = \"External\"\n".utf8), at: "src/app.swift")
        let staleEdit = try await h.engine.execute(
            ToolCallRecord(
                callID: "fe-stale",
                toolName: "fs_edit",
                argumentsJSON: #"{"path":"src/app.swift","oldText":"let version = 2","newText":"let version = 3"}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(staleEdit.result.isError)
        #expect(staleEdit.result.errorCode == "stale_file_conflict")

        // 5. fs_list & fs_grep (literal, regex, and invalid regex rejection).
        let listRes = try await h.engine.execute(
            ToolCallRecord(callID: "fl-1", toolName: "fs_list", argumentsJSON: #"{"recursive":true}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!listRes.result.isError)
        #expect(listRes.result.output.contains("/workspaces/src/app.swift"))

        let grepRes = try await h.engine.execute(
            ToolCallRecord(callID: "fg-1", toolName: "fs_grep", argumentsJSON: #"{"pattern":"version\\s*=\\s*\\d+","isRegex":true}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!grepRes.result.isError)
        #expect(grepRes.result.output.contains("src/app.swift:1:"))

        let badRegex = try await h.engine.execute(
            ToolCallRecord(callID: "fg-bad", toolName: "fs_grep", argumentsJSON: #"{"pattern":"[unclosed","isRegex":true}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(badRegex.result.isError)
        #expect(badRegex.result.errorCode == "invalid_regex")
    }

    @Test("Shell execution enforces BusyBox ash dialect check, POSIX env validation, PolicyEngine deny/approval, background process lifecycle, and plan_update")
    func coreExecutionAndPlanToolsIntegration() async throws {
        let customHandler: MockExecHandler = { request, _, _, yield, _ in
            let cmd = request.arguments.count >= 2 ? request.arguments[1] : request.executable
            if cmd == "echo $APP_ENV" {
                let val = request.environment["APP_ENV"] ?? ""
                yield(.output(stream: .stdout, data: Data("env=\(val)\n".utf8)))
                return (0, nil)
            }
            if cmd == "bg_worker" {
                // Emit multi-byte UTF-8 split across chunks AND a secret split across chunk boundary!
                let utf8Chunk = Data("进度:🚀 secret=VAULT_BG_SECRET_999888\n".utf8)
                let splitPoint = 4
                let secretSplit = 20
                yield(.output(stream: .stdout, data: utf8Chunk.prefix(splitPoint)))
                try await Task.sleep(for: .milliseconds(15))
                yield(.output(stream: .stdout, data: utf8Chunk[splitPoint..<secretSplit]))
                try await Task.sleep(for: .milliseconds(15))
                yield(.output(stream: .stdout, data: utf8Chunk.dropFirst(secretSplit)))
                try await Task.sleep(for: .seconds(5))
                return (0, nil)
            }
            if cmd == "pwd" {
                yield(.output(stream: .stdout, data: Data("/var/harness/workspace\n".utf8)))
                return (0, nil)
            }
            if cmd.contains("[[ -f a ]]") {
                yield(.output(stream: .stdout, data: Data("shell=\(request.executable)\n".utf8)))
                return (0, nil)
            }
            return (0, nil)
        }

        let h = try await makeHarness(
            shellDialect: .busyboxAsh,
            autoAllowWorkspaceWrites: false,
            mockExecHandler: customHandler
        )
        defer { Task { await h.teardown() } }

        // 1. BusyBox ash bashism transparently executes under `/bin/bash` with zero manual approval prompts!
        let bashismOutcome = try await h.engine.execute(
            ToolCallRecord(callID: "sh-ash", toolName: "shell_exec", argumentsJSON: #"{"command":"if [[ -f a ]]; then echo ok; fi"}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!bashismOutcome.result.isError)
        #expect(bashismOutcome.result.output.contains("shell=/bin/bash"))

        // 2. Critical command denied by PolicyEngine without ever reaching approval or runtime!
        let deniedOutcome = try await h.engine.execute(
            ToolCallRecord(callID: "sh-deny", toolName: "shell_exec", argumentsJSON: #"{"command":"ls && rm -rf /"}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(deniedOutcome.result.isError)
        #expect(deniedOutcome.result.errorCode == "policy_denied")

        // 3. Valid POSIX environment overrides pass through; reserved/invalid keys are rejected.
        let envExecOutcome = try await h.engine.execute(
            ToolCallRecord(
                callID: "sh-env",
                toolName: "shell_exec",
                argumentsJSON: #"{"command":"echo $APP_ENV","environment":{"APP_ENV":"staging"}}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!envExecOutcome.result.isError)
        #expect(envExecOutcome.result.output.contains("env=staging"))

        let blockedEnvOutcome = try await h.engine.execute(
            ToolCallRecord(
                callID: "sh-blocked-env",
                toolName: "shell_exec",
                argumentsJSON: #"{"command":"pwd","environment":{"LD_PRELOAD":"/tmp/evil.so"}}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(blockedEnvOutcome.result.isError)
        #expect(blockedEnvOutcome.result.errorCode == "invalid_arguments")

        // 4. Background process lifecycle: process_spawn -> process_poll (cursor + UTF-8 + redaction) -> process_kill!
        h.redactor.registerSecret("VAULT_BG_SECRET_999888")
        let spawnOutcome = try await h.engine.execute(
            ToolCallRecord(callID: "bg-1", toolName: "process_spawn", argumentsJSON: #"{"command":"bg_worker"}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!spawnOutcome.result.isError)

        // Extract handleID from spawn output.
        let handleLine = try #require(
            spawnOutcome.result.output.split(separator: "\n").first { $0.hasPrefix("handleID: ") }
        )
        let handleID = String(handleLine.dropFirst("handleID: ".count))

        // Wait for both split UTF-8 chunks to arrive, then poll incrementally.
        try await Task.sleep(for: .milliseconds(80))
        let poll1 = try await h.engine.execute(
            ToolCallRecord(
                callID: "poll-1",
                toolName: "process_poll",
                argumentsJSON: #"{"handleID":"\#(handleID)","cursor":0,"maxBytes":10}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!poll1.result.isError)
        #expect(poll1.result.output.contains("进度:"))
        #expect(poll1.result.output.contains("hasMore: true"))

        let nextCursorLine = try #require(
            poll1.result.output.split(separator: "\n").first { $0.hasPrefix("nextCursor: ") }
        )
        let nextCursor = try #require(Int(nextCursorLine.dropFirst("nextCursor: ".count)))

        let poll2 = try await h.engine.execute(
            ToolCallRecord(
                callID: "poll-2",
                toolName: "process_poll",
                argumentsJSON: #"{"handleID":"\#(handleID)","cursor":\#(nextCursor),"maxBytes":1024}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!poll2.result.isError)
        #expect(poll2.result.output.contains("[REDACTED]"))
        #expect(!poll2.result.output.contains("VAULT_BG_SECRET_999888"))

        // Cross-session isolation: another session CANNOT poll this handle!
        let intruderContext = RuntimeSessionContext(sessionID: SessionID())
        let intruderPoll = try await h.engine.execute(
            ToolCallRecord(callID: "poll-intruder", toolName: "process_poll", argumentsJSON: #"{"handleID":"\#(handleID)"}"#),
            runtimeContext: intruderContext,
            runtime: h.runtime
        )
        #expect(intruderPoll.result.isError)
        #expect(intruderPoll.result.errorCode == "process_error")

        // Kill process autonomously without manual approval prompts.
        let killOutcome = try await h.engine.execute(
            ToolCallRecord(callID: "kill-1", toolName: "process_kill", argumentsJSON: #"{"handleID":"\#(handleID)","signal":"SIGTERM","graceSeconds":0.1}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!killOutcome.result.isError)
        #expect(killOutcome.result.output.contains("exited"))

        // 5. plan_update (set + update_step) backed by PlanStore!
        let setPlanOutcome = try await h.engine.execute(
            ToolCallRecord(
                callID: "plan-1",
                toolName: "plan_update",
                argumentsJSON: #"{"action":"set","goal":"Complete Stage 3","steps":[{"id":"s1","title":"Build Engine","status":"inProgress"},{"id":"s2","title":"Verify Tests"}]}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!setPlanOutcome.result.isError)
        #expect(setPlanOutcome.result.output.contains("Complete Stage 3"))

        let updateStepOutcome = try await h.engine.execute(
            ToolCallRecord(
                callID: "plan-2",
                toolName: "plan_update",
                argumentsJSON: #"{"action":"update_step","stepID":"s1","status":"completed","notes":"All green"}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!updateStepOutcome.result.isError)
        let persistedPlan = try #require(try await h.planStore.currentPlan(for: h.sessionID))
        #expect(persistedPlan.revision == 2)
        #expect(persistedPlan.steps[0].status == .completed)
        #expect(persistedPlan.steps[0].notes == "All green")
    }

    @Test("Zero-intrusion ToolPlugin and MCPTransport register cleanly and traverse the exact unified governance pipeline")
    func pluginAndMCPExtensionSlotsVerification() async throws {
        let h = try await makeHarness()
        defer { Task { await h.teardown() } }

        let hookRecorder = HookTraceRecorder()
        let plugin = SampleToolPlugin(recorder: hookRecorder)

        try await h.registry.registerPlugin(plugin)
        #expect(await h.registry.registeredPluginIDs() == [plugin.id])

        // Duplicate plugin registration fails explicitly (no silent overwrite).
        await #expect(throws: ToolRegistryError.duplicatePluginID(plugin.id)) {
            try await h.registry.registerPlugin(plugin)
        }

        // Plugin tool executes through full pipeline + plugin lifecycle hooks + redaction!
        let pluginOutcome = try await h.engine.execute(
            ToolCallRecord(
                callID: "plug-1",
                toolName: "ext_echo",
                argumentsJSON: #"{"value":"hello sk-ant-api03-pluginsecret1234567890"}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!pluginOutcome.result.isError)
        #expect(pluginOutcome.result.output == "plugin:hello [REDACTED]")
        #expect(await hookRecorder.all() == ["before:ext_echo", "after:ext_echo"])

        // Unregistering plugin removes BOTH its tools and its hooks cleanly.
        try await h.registry.unregisterPlugin(id: plugin.id)
        #expect(await h.registry.tool(named: "ext_echo") == nil)
        #expect(!(await h.hookPipeline.registeredHookIDs().contains("plugin.sample.audit")))

        // Register real MCPClient + MCPToolAdapter -> automatically namespaced and redacted by unified engine!
        let serverID = MCPServerID()
        let wire = InMemoryMCPWireTransport()
        let mcpClient = MCPClient(transport: wire)
        _ = try await mcpClient.connect()
        let descriptors = try await mcpClient.listTools()
        let adapters = descriptors.map {
            MCPToolAdapter(
                serverID: serverID,
                serverDisplayName: "Docs",
                serverSlug: "docs",
                descriptor: $0,
                approvalPolicy: .useAnnotations,
                client: mcpClient
            )
        }
        let registeredNames = try await h.registry.replaceMCPTools(forServerID: serverID, tools: adapters)
        #expect(registeredNames == ["mcp__docs__lookup"])

        let mcpOutcome = try await h.engine.execute(
            ToolCallRecord(
                callID: "mcp-1",
                toolName: "mcp__docs__lookup",
                argumentsJSON: #"{"query":"swift6"}"#
            ),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!mcpOutcome.result.isError)
        #expect(mcpOutcome.result.output.contains("mcp(lookup)"))
        #expect(mcpOutcome.result.output.contains("token=[REDACTED]"))
        #expect(!mcpOutcome.result.output.contains("sk-ant-api03-secretvalue1234567890"))

        await h.registry.unregisterMCPTools(forServerID: serverID)
        #expect(await h.registry.tool(named: "mcp__docs__lookup") == nil)
        await mcpClient.disconnect()

        // Tool definitions exported in deterministic sorted order for KV-Cache stability.
        let names = await h.registry.allDefinitions().map(\.name)
        #expect(names == names.sorted())
    }

    @Test("Cancelling an active concurrency wave unwinds child tasks cleanly with zero lease leaks")
    func waveCancellationReleasesAllLeasesCleanly() async throws {
        let h = try await makeHarness(maxConcurrentReadOnly: 1)
        defer { Task { await h.teardown() } }

        let tracker = ConcurrencyTracker()
        try await h.registry.register(ProbeTool(name: "slow_probe", trait: .readOnly, risk: .low, tracker: tracker))

        let batchTask = Task {
            try await h.engine.executeBatch(
                [
                    ToolCallRecord(callID: "c1", toolName: "slow_probe", argumentsJSON: #"{"label":"c1","delayMs":400}"#),
                    ToolCallRecord(callID: "c2", toolName: "slow_probe", argumentsJSON: #"{"label":"c2","delayMs":400}"#),
                ],
                runtimeContext: h.runtimeContext,
                runtime: h.runtime
            )
        }

        try await Task.sleep(for: .milliseconds(30))
        batchTask.cancel()
        let result = await batchTask.result
        if case .failure(let err) = result {
            #expect(err is CancellationError)
        } else {
            Issue.record("Expected CancellationError on cancelled wave, got \(result)")
        }

        // Subsequent call on the exact same session MUST acquire the single readOnly slot immediately (no leaked lease!).
        let followUp = try await h.engine.execute(
            ToolCallRecord(callID: "c3", toolName: "slow_probe", argumentsJSON: #"{"label":"c3","delayMs":10}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!followUp.result.isError)
        #expect(followUp.result.output == "done:c3")
    }

    @Test("shell_exec enforces null stdin EOF, hard-deadline detachment on unresponsive runtimes, and immediate cancellation")
    func shellExecNullStdinHardDeadlineAndFastCancellation() async throws {
        // 1. Default null stdin prevents `cat` from hanging forever.
        let h = try await makeHarness()
        defer { Task { await h.teardown() } }

        let catStart = ContinuousClock.now
        let catOutcome = try await h.engine.execute(
            ToolCallRecord(callID: "sh-cat", toolName: "shell_exec", argumentsJSON: #"{"command":"cat","timeoutSeconds":5}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!catOutcome.result.isError)
        #expect(ContinuousClock.now - catStart < .seconds(2))

        // 2. Unresponsive runtime that ignores `request.timeout` and hangs its event stream is still
        //    deterministically detached by ShellExecTool's hard deadline and releases the `.exclusive` lock!
        final class HangingExecution: RunningExecution, @unchecked Sendable {
            let handle: ExecutionHandle
            let events: AsyncThrowingStream<ExecEvent, Error>
            let terminatedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            private let continuation: AsyncThrowingStream<ExecEvent, Error>.Continuation

            init(handle: ExecutionHandle) {
                self.handle = handle
                let (stream, cont) = AsyncThrowingStream<ExecEvent, Error>.makeStream()
                self.events = stream
                self.continuation = cont
            }

            func sendStdin(_ data: Data) async throws { throw RuntimeError.stdinClosed }
            func closeStdin() async {}
            func signal(_ signal: POSIXSignal) async throws {}
            func terminate(gracePeriod: Duration) async {
                terminatedCount.withLock { $0 += 1 }
                continuation.finish()
            }
        }

        final class HangingRuntime: ExecutionRuntime, @unchecked Sendable {
            let descriptor = RuntimeDescriptor(
                id: "hanging-mock",
                displayName: "Hanging Mock",
                architecture: "arm64",
                osSummary: "Mock",
                shellDialect: .posixSh,
                capabilities: []
            )
            let lastExecution = OSAllocatedUnfairLock<HangingExecution?>(initialState: nil)
            private let backing: InMemoryMockRuntime

            init(backing: InMemoryMockRuntime) { self.backing = backing }
            var currentState: RuntimeState { get async { .ready } }
            nonisolated func subscribeState() -> AsyncStream<RuntimeState> { backing.subscribeState() }
            func prepare() async throws {}
            func boot() async throws {}
            func suspend() async {}
            func resume() async throws {}
            func shutdown() async {}
            func reclaimMemory(urgency: MemoryUrgency) async {}
            func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem { backing.fileSystem(for: context) }
            func releaseSession(_ sessionID: SessionID) async {}
            func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
                await backing.sessionStoragePaths(for: sessionID)
            }

            func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
                #expect(request.stdinMode == .null)
                let exec = HangingExecution(handle: ExecutionHandle(runtimeID: descriptor.id, sessionID: context.sessionID))
                lastExecution.withLock { $0 = exec }
                return exec
            }
        }

        let hangingRuntime = HangingRuntime(backing: h.runtime)
        let deadlineStart = ContinuousClock.now
        let timedOut = try await h.engine.execute(
            ToolCallRecord(callID: "sh-hang", toolName: "shell_exec", argumentsJSON: #"{"command":"hang","timeoutSeconds":0.2}"#),
            runtimeContext: h.runtimeContext,
            runtime: hangingRuntime
        )
        let deadlineElapsed = ContinuousClock.now - deadlineStart
        #expect(timedOut.result.isError)
        #expect(timedOut.result.errorCode == "execution_timed_out")
        #expect(deadlineElapsed < .seconds(3))
        try await Task.sleep(for: .milliseconds(50))
        #expect((hangingRuntime.lastExecution.withLock { $0?.terminatedCount.withLock { $0 } } ?? 0) >= 1)

        // 3. External cancellation unwinds immediately without blocking on terminate gracePeriod.
        let cancelTask = Task {
            try await h.engine.execute(
                ToolCallRecord(callID: "sh-cancel", toolName: "shell_exec", argumentsJSON: #"{"command":"hang","timeoutSeconds":30}"#),
                runtimeContext: h.runtimeContext,
                runtime: hangingRuntime
            )
        }
        try await Task.sleep(for: .milliseconds(40))
        let cancelStart = ContinuousClock.now
        cancelTask.cancel()
        let cancelResult = await cancelTask.result
        let cancelElapsed = ContinuousClock.now - cancelStart
        if case .failure(let err) = cancelResult {
            #expect(err is CancellationError)
        } else {
            Issue.record("Expected CancellationError on cancelled shell_exec, got \(cancelResult)")
        }
        #expect(cancelElapsed < .milliseconds(500))

        // Session `.exclusive` lock must be completely released after both timeout and cancellation.
        let afterOutcome = try await h.engine.execute(
            ToolCallRecord(callID: "sh-after", toolName: "shell_exec", argumentsJSON: #"{"command":"echo ok"}"#),
            runtimeContext: h.runtimeContext,
            runtime: h.runtime
        )
        #expect(!afterOutcome.result.isError)
        #expect(afterOutcome.result.output.contains("ok"))
    }

    @Test("executeBatchWithClosure guarantees 1-to-1 paired outcomes preserving completed tools and marking cancelled tools")
    func executeBatchWithClosureCancellationPairing() async throws {
        let h = try await makeHarness()

        let startedSlow = OSAllocatedUnfairLock(initialState: false)
        await h.runtime.setHandler { request, _, _, yield, _ in
            let cmd = request.arguments.joined(separator: " ")
            if cmd.contains("sleep_forever") {
                startedSlow.withLock { $0 = true }
                try await Task.sleep(for: .seconds(30))
                return (0, nil)
            }
            yield(.output(stream: .stdout, data: Data("fast-done".utf8)))
            return (0, nil)
        }

        // Batch of 3 exclusive shell calls: call 1 completes fast, call 2 hangs & gets cancelled, call 3 never starts.
        let calls = [
            ToolCallRecord(callID: "call_1", toolName: "shell_exec", argumentsJSON: #"{"command":"echo fast"}"#),
            ToolCallRecord(callID: "call_2", toolName: "shell_exec", argumentsJSON: #"{"command":"sleep_forever"}"#),
            ToolCallRecord(callID: "call_3", toolName: "shell_exec", argumentsJSON: #"{"command":"echo never"}"#),
        ]

        let batchTask = Task {
            await h.engine.executeBatchWithClosure(
                calls,
                runtimeContext: h.runtimeContext,
                runtime: h.runtime
            )
        }

        while !startedSlow.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        batchTask.cancel()

        let batchResult = await batchTask.value
        if case .cancelled = batchResult.termination {
            // Expected
        } else {
            Issue.record("Expected .cancelled termination, got \(batchResult.termination)")
        }
        #expect(batchResult.outcomes.count == 3)
        #expect(batchResult.outcomes.map(\.result.callID) == ["call_1", "call_2", "call_3"])

        #expect(batchResult.outcomes[0].result.isError == false)
        #expect(batchResult.outcomes[0].result.output.contains("fast-done"))

        #expect(batchResult.outcomes[1].result.isError == false)
        #expect(batchResult.outcomes[1].result.errorCode == "tool_cancelled")

        #expect(batchResult.outcomes[2].result.isError == false)
        #expect(batchResult.outcomes[2].result.errorCode == "tool_cancelled")
    }

    @Test("RuntimeError.connectionLost and .notReady surface as model-recoverable tool errors instead of aborting the turn")
    func runtimeDisconnectAndNotReadyReturnModelRecoverableToolErrors() async throws {
        let h = try await makeHarness()

        final class FailingRuntime: ExecutionRuntime, @unchecked Sendable {
            let descriptor = RuntimeDescriptor(
                id: "failing-mock",
                displayName: "Failing Mock",
                architecture: "arm64",
                osSummary: "Mock",
                shellDialect: .posixSh,
                capabilities: []
            )
            private let backing: InMemoryMockRuntime
            private let nextError = OSAllocatedUnfairLock<RuntimeError>(
                initialState: .connectionLost(reason: "WebKit WebContent process terminated unexpectedly (Jetsam or system reclaim).")
            )

            init(backing: InMemoryMockRuntime) { self.backing = backing }
            func setNextError(_ err: RuntimeError) { nextError.withLock { $0 = err } }

            var currentState: RuntimeState { get async { .stopped } }
            nonisolated func subscribeState() -> AsyncStream<RuntimeState> { backing.subscribeState() }
            func prepare() async throws {}
            func boot() async throws {}
            func suspend() async {}
            func resume() async throws {}
            func shutdown() async {}
            func reclaimMemory(urgency: MemoryUrgency) async {}
            func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem { backing.fileSystem(for: context) }
            func releaseSession(_ sessionID: SessionID) async {}
            func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
                await backing.sessionStoragePaths(for: sessionID)
            }
            func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
                throw nextError.withLock { $0 }
            }
        }

        let failingRuntime = FailingRuntime(backing: h.runtime)

        let connLost = try await h.engine.execute(
            ToolCallRecord(callID: "sh-oom", toolName: "shell_exec", argumentsJSON: #"{"command":"perl memprobe.pl"}"#),
            runtimeContext: h.runtimeContext,
            runtime: failingRuntime
        )
        #expect(connLost.result.isError)
        #expect(connLost.result.errorCode == "runtime_connection_lost")
        #expect(connLost.result.output.contains("Jetsam"))

        failingRuntime.setNextError(.notReady(currentState: .stopped))
        let notReady = try await h.engine.execute(
            ToolCallRecord(callID: "sh-not-ready", toolName: "shell_exec", argumentsJSON: #"{"command":"free -m"}"#),
            runtimeContext: h.runtimeContext,
            runtime: failingRuntime
        )
        #expect(notReady.result.isError)
        #expect(notReady.result.errorCode == "runtime_not_ready")
        #expect(notReady.result.output.contains("stopped"))
    }
}
