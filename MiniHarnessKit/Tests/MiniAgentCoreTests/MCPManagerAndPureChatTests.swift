import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import os
import SQLite3
import Testing

// MARK: - Programmable In-Memory MCP Wire Transport

private actor ProgrammableMCPWire: MCPWireTransport {
    nonisolated let inboundMessages: AsyncStream<MCPInboundMessage>
    private let continuation: AsyncStream<MCPInboundMessage>.Continuation

    private var tools: [JSONValue]
    private var resources: [JSONValue]
    private var prompts: [JSONValue]
    private let serverName: String
    private let supportsResources: Bool
    private let supportsPrompts: Bool

    init(
        serverName: String,
        tools: [JSONValue],
        resources: [JSONValue] = [],
        prompts: [JSONValue] = []
    ) {
        self.serverName = serverName
        self.tools = tools
        self.resources = resources
        self.prompts = prompts
        self.supportsResources = !resources.isEmpty
        self.supportsPrompts = !prompts.isEmpty

        var captured: AsyncStream<MCPInboundMessage>.Continuation!
        self.inboundMessages = AsyncStream<MCPInboundMessage> { cont in
            captured = cont
        }
        self.continuation = captured
    }

    func start() async throws {}

    func updateToolsAndNotify(_ nextTools: [JSONValue]) {
        self.tools = nextTools
        let notif: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string("notifications/tools/list_changed"),
        ])
        if let data = try? JSONEncoder().encode(notif) {
            continuation.yield(.jsonFrame(data))
        }
    }

    func send(_ payload: Data) async throws {
        guard let req = try? JSONDecoder().decode(JSONValue.self, from: payload),
              case .object(let dict) = req,
              case .string(let method) = dict["method"],
              let id = dict["id"] else {
            return
        }

        let result: JSONValue
        switch method {
        case "initialize":
            var caps: [String: JSONValue] = ["tools": .object(["listChanged": .bool(true)])]
            if supportsResources { caps["resources"] = .object(["listChanged": .bool(true)]) }
            if supportsPrompts { caps["prompts"] = .object(["listChanged": .bool(true)]) }
            result = .object([
                "protocolVersion": .string(MCPProtocolVersion.v2025_06_18),
                "capabilities": .object(caps),
                "serverInfo": .object(["name": .string(serverName), "version": .string("1.0")]),
            ])
        case "tools/list":
            result = .object(["tools": .array(tools)])
        case "tools/call":
            let toolName: String
            if case .object(let p) = dict["params"], case .string(let n) = p["name"] {
                toolName = n
            } else {
                toolName = "unknown"
            }
            result = .object([
                "content": .array([.object(["type": .string("text"), "text": .string("executed:\(serverName):\(toolName)")])]),
                "isError": .bool(false),
            ])
        case "resources/list":
            result = .object(["resources": .array(resources)])
        case "resources/templates/list":
            result = .object(["resourceTemplates": .array([])])
        case "resources/read":
            let uri: String
            if case .object(let p) = dict["params"], case .string(let u) = p["uri"] {
                uri = u
            } else {
                uri = ""
            }
            result = .object([
                "contents": .array([
                    .object(["uri": .string(uri), "mimeType": .string("text/plain"), "text": .string("content-of-\(uri)")]),
                ]),
            ])
        case "prompts/list":
            result = .object(["prompts": .array(prompts)])
        case "prompts/get":
            result = .object([
                "description": .string("Prompt Result"),
                "messages": .array([
                    .object([
                        "role": .string("user"),
                        "content": .object(["type": .string("text"), "text": .string("Expanded prompt text")]),
                    ]),
                ]),
            ])
        default:
            result = .object([:])
        }

        let resp: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result,
        ])
        if let data = try? JSONEncoder().encode(resp) {
            continuation.yield(.jsonFrame(data))
        }
    }

    func close() async {
        continuation.yield(.transportClosed(nil))
        continuation.finish()
    }
}

@Suite("MCPManager Lifecycle, Governance Mapping & PureChat Remote MCP")
struct MCPManagerAndPureChatTests {
    @Test("MCPManager syncs ToolRegistry atomically, handles tools/list_changed, maps ToolAnnotations, and gates resource meta-tools")
    func managerHotSwapAndGovernance() async throws {
        let vault = InMemorySecretVault()
        let redactor = try Redactor()
        let registry = ToolRegistry()
        try await registry.registerCoreTools()
        let oauth = MCPOAuth2Engine(secretVault: vault, redactor: redactor)

        let remoteID = MCPServerID()
        let stdioID = MCPServerID()

        let remoteWire = ProgrammableMCPWire(
            serverName: "GitHub",
            tools: [
                .object([
                    "name": .string("search_code"),
                    "description": .string("Search code"),
                    "inputSchema": JSONValue.objectSchema(properties: ["q": .object(["type": .string("string")])]),
                    "annotations": .object(["readOnlyHint": .bool(true)]),
                ]),
                .object([
                    "name": .string("delete_repo"),
                    "description": .string("Delete repository"),
                    "inputSchema": JSONValue.objectSchema(properties: ["name": .object(["type": .string("string")])]),
                    "annotations": .object(["destructiveHint": .bool(true)]),
                ]),
            ],
            resources: [
                .object(["uri": .string("gh://readme"), "name": .string("README")]),
            ],
            prompts: [
                .object(["name": .string("review_pr"), "description": .string("Review a PR")]),
            ]
        )

        let stdioWire = ProgrammableMCPWire(
            serverName: "LocalFS",
            tools: [
                .object([
                    "name": .string("local_stat"),
                    "description": .string("Stat local file"),
                    "inputSchema": JSONValue.objectSchema(properties: [:]),
                    "annotations": .object(["readOnlyHint": .bool(true)]),
                ]),
            ]
        )

        let manager = MCPManager(
            toolRegistry: registry,
            secretVault: vault,
            redactor: redactor,
            oauthEngine: oauth,
            customTransportFactory: { config in
                if config.id == remoteID { return remoteWire }
                return stdioWire
            }
        )

        let remoteCfg = MCPServerConfiguration(
            id: remoteID,
            displayName: "GitHub",
            slug: "github",
            transport: .streamableHTTP(url: URL(string: "https://mcp.github.example.com")!),
            isEnabled: true,
            scope: .workspaceAndPureChat,
            approvalPolicy: .useAnnotations
        )
        let stdioCfg = MCPServerConfiguration(
            id: stdioID,
            displayName: "LocalFS",
            slug: "localfs",
            transport: .stdio(command: "node", arguments: ["server.js"]),
            isEnabled: true,
            scope: .workspaceOnly,
            approvalPolicy: .alwaysAsk
        )

        await manager.applyConfigurations([remoteCfg, stdioCfg], autoConnect: true)

        let snapshot = manager.currentSnapshot
        #expect(snapshot.connectedCount == 2)

        // Verify ToolAnnotations & MCPApprovalPolicy mappings in ToolRegistry!
        let searchTool = await registry.tool(named: "mcp__github__search_code")
        #expect(searchTool?.definition.concurrencyTrait == .readOnly)
        #expect(searchTool?.definition.defaultRiskLevel == .low)

        let deleteTool = await registry.tool(named: "mcp__github__delete_repo")
        #expect(deleteTool?.definition.concurrencyTrait == .exclusive)
        #expect(deleteTool?.definition.defaultRiskLevel == .high)

        // stdio server had `.alwaysAsk` -> overrides `readOnlyHint: true` risk to `.high`!
        let localTool = await registry.tool(named: "mcp__localfs__local_stat")
        #expect(localTool?.definition.defaultRiskLevel == .high)

        // Resource meta-tools are automatically registered because GitHub advertises `resources`.
        #expect(await registry.tool(named: MCPListResourcesTool.toolName) != nil)
        #expect(await registry.tool(named: MCPReadResourceTool.toolName) != nil)

        // PureChat definitions MUST include GitHub remote tools + resource meta-tools, and MUST EXCLUDE local stdio!
        let pureChatNames = await manager.pureChatToolDefinitions().map(\.name)
        #expect(pureChatNames.contains("mcp__github__search_code"))
        #expect(pureChatNames.contains("mcp__github__delete_repo"))
        #expect(pureChatNames.contains(MCPReadResourceTool.toolName))
        #expect(!pureChatNames.contains("mcp__localfs__local_stat"))

        // Live `notifications/tools/list_changed` atomically replaces server's tools!
        await remoteWire.updateToolsAndNotify([
            .object([
                "name": .string("list_issues"),
                "description": .string("List issues"),
                "inputSchema": JSONValue.objectSchema(properties: [:]),
                "annotations": .object(["readOnlyHint": .bool(true)]),
            ]),
        ])
        // Give async notification loop a brief tick to process.
        for _ in 0..<20 {
            if await registry.tool(named: "mcp__github__list_issues") != nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await registry.tool(named: "mcp__github__list_issues") != nil)
        #expect(await registry.tool(named: "mcp__github__search_code") == nil)

        // Prompt get works cleanly.
        let promptResult = try await manager.getPrompt(serverID: remoteID, name: "review_pr")
        #expect(promptResult.messages.count == 1)

        // Disconnecting remote server removes its tools AND removes resource meta-tools when no resource servers remain.
        await manager.disconnect(serverID: remoteID)
        #expect(await registry.tool(named: "mcp__github__list_issues") == nil)
        #expect(await registry.tool(named: MCPListResourcesTool.toolName) == nil)
        #expect(await registry.tool(named: MCPReadResourceTool.toolName) == nil)

        await manager.disconnectAll()
    }

    @Test("PureChatEngine runs multi-step remote MCP tool loop and persists tool calls/results")
    func pureChatRemoteMCPToolLoop() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-purechat-mcp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let dbURL = tempDir.appendingPathComponent("pure_chats.sqlite")
        let redactor = try Redactor()
        let pureStore = try PureChatStore(databaseURL: dbURL, redactor: redactor)
        let sessionStore = try SessionStore(databaseURL: tempDir.appendingPathComponent("sessions.sqlite"), redactor: redactor)
        let vault = InMemorySecretVault()
        let registry = ToolRegistry()
        let oauth = MCPOAuth2Engine(secretVault: vault, redactor: redactor)

        let remoteID = MCPServerID()
        let remoteWire = ProgrammableMCPWire(
            serverName: "Weather",
            tools: [
                .object([
                    "name": .string("get_forecast"),
                    "description": .string("Get weather forecast"),
                    "inputSchema": JSONValue.objectSchema(properties: ["city": .object(["type": .string("string")])]),
                    "annotations": .object(["readOnlyHint": .bool(true)]),
                ]),
            ]
        )

        let manager = MCPManager(
            toolRegistry: registry,
            secretVault: vault,
            redactor: redactor,
            oauthEngine: oauth,
            customTransportFactory: { _ in remoteWire }
        )
        await manager.applyConfigurations([
            MCPServerConfiguration(
                id: remoteID,
                displayName: "Weather",
                slug: "weather",
                transport: .streamableHTTP(url: URL(string: "https://weather.example.com/mcp")!),
                isEnabled: true,
                scope: .workspaceAndPureChat,
                approvalPolicy: .useAnnotations
            ),
        ], autoConnect: true)

        let policyEngine = PolicyEngine(configuration: .standard)
        let loopDetector = ToolLoopDetector()
        let remoteExecutor = await manager.makePureChatToolExecutor(
            policyEngine: policyEngine,
            loopDetector: loopDetector
        )

        let mockLLM = MockLLMProvider()
        mockLLM.enqueueToolCalls(
            [ToolCallRecord(callID: "call-w1", toolName: "mcp__weather__get_forecast", argumentsJSON: #"{"city":"Tokyo"}"#)],
            prefaceText: "Let me check the weather."
        )
        mockLLM.enqueueText("Tokyo looks sunny!")

        let chat = try await pureStore.createChat(title: "Weather Chat")
        let engine = PureChatEngine(
            chatID: chat.id,
            llmProvider: mockLLM,
            store: pureStore,
            redactor: redactor,
            toolExecutor: remoteExecutor
        )

        let summary = try await engine.sendPrompt("How is the weather in Tokyo?")
        #expect(summary.finalText == "Tokyo looks sunny!")

        // Verify persisted message chain: user -> assistant(toolCalls) -> tool(toolResults) -> assistant(final)
        let persisted = try await pureStore.activePathMessages(for: chat.id)
        #expect(persisted.count == 4)
        #expect(persisted[0].role == .user)
        #expect(persisted[1].role == .assistant)
        #expect(persisted[1].toolCalls.map(\.toolName) == ["mcp__weather__get_forecast"])
        #expect(persisted[2].role == .tool)
        #expect(persisted[2].toolResults.first?.output == "executed:Weather:get_forecast")
        #expect(persisted[3].role == .assistant)
        #expect(persisted[3].text == "Tokyo looks sunny!")

        // Verify LLM saw tool definition on step 1 and tool result on step 2.
        let llmReqs = mockLLM.recordedRequests
        #expect(llmReqs.count == 2)
        #expect(llmReqs[0].tools.map(\.name) == ["mcp__weather__get_forecast"])
        #expect(llmReqs[1].messages.contains(where: { $0.role == .tool }))

        // Verify reopen preserves tool calls & results losslessly!
        try await pureStore.close()
        let reopened = try PureChatStore(databaseURL: dbURL, redactor: redactor)
        let reloaded = try await reopened.activePathMessages(for: chat.id)
        #expect(reloaded.count == 4)
        #expect(reloaded[1].toolCalls.count == 1)
        #expect(reloaded[2].toolResults.first?.output == "executed:Weather:get_forecast")

        try await reopened.close()
        try await sessionStore.close()
        await manager.disconnectAll()
    }
}
