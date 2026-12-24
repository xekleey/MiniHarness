import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import os
import Testing

// MARK: - Scriptable Mock HTTP Transport

private final class ScriptedHTTPTransport: LLMHTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> LLMHTTPStreamResponse

    private struct State {
        var requests: [URLRequest] = []
        var handler: Handler
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(handler: @escaping Handler) {
        self.lock = OSAllocatedUnfairLock(initialState: State(handler: handler))
    }

    var recordedRequests: [URLRequest] {
        lock.withLock { $0.requests }
    }

    func stream(for request: URLRequest) async throws -> LLMHTTPStreamResponse {
        let handler = lock.withLock { state -> Handler in
            state.requests.append(request)
            return state.handler
        }
        return try await handler(request)
    }

    static func jsonResponse(
        status: Int = 200,
        headers: [String: String] = [:],
        json: JSONValue
    ) -> LLMHTTPStreamResponse {
        let data = (try? JSONEncoder().encode(json)) ?? Data()
        var mergedHeaders = headers
        mergedHeaders["Content-Type"] = "application/json"
        let stream = AsyncThrowingStream<Data, Error> { cont in
            cont.yield(data)
            cont.finish()
        }
        return LLMHTTPStreamResponse(statusCode: status, headers: mergedHeaders, bodyChunks: stream)
    }

    static func sseResponse(
        status: Int = 200,
        headers: [String: String] = [:],
        chunks: [String]
    ) -> LLMHTTPStreamResponse {
        var mergedHeaders = headers
        mergedHeaders["Content-Type"] = "text/event-stream"
        let stream = AsyncThrowingStream<Data, Error> { cont in
            for chunk in chunks {
                cont.yield(Data(chunk.utf8))
            }
            cont.finish()
        }
        return LLMHTTPStreamResponse(statusCode: status, headers: mergedHeaders, bodyChunks: stream)
    }

    static func emptyResponse(status: Int, headers: [String: String] = [:]) -> LLMHTTPStreamResponse {
        let stream = AsyncThrowingStream<Data, Error> { cont in
            cont.finish()
        }
        return LLMHTTPStreamResponse(statusCode: status, headers: headers, bodyChunks: stream)
    }
}

// MARK: - Mock Stdio ExecutionRuntime (Real Line-Delimited JSON-RPC over Stdin/Stdout)

private final class MockStdioExecution: RunningExecution, @unchecked Sendable {
    let handle: ExecutionHandle
    let events: AsyncThrowingStream<ExecEvent, Error>

    private struct State {
        var stdinBuffer: String = ""
        var didCloseStdin: Bool = false
        var didTerminate: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let continuation: AsyncThrowingStream<ExecEvent, Error>.Continuation
    private let secretToEmitInStderr: String

    var didCloseStdin: Bool { lock.withLock { $0.didCloseStdin } }
    var didTerminate: Bool { lock.withLock { $0.didTerminate } }

    init(handle: ExecutionHandle, secretToEmitInStderr: String) {
        self.handle = handle
        self.secretToEmitInStderr = secretToEmitInStderr
        var captured: AsyncThrowingStream<ExecEvent, Error>.Continuation!
        self.events = AsyncThrowingStream<ExecEvent, Error> { cont in
            captured = cont
        }
        self.continuation = captured
        // Emit stderr startup line containing a secret to verify redaction & stdout isolation.
        continuation.yield(.output(stream: .stderr, data: Data("booting stdio server secret=\(secretToEmitInStderr)\n".utf8)))
    }

    func sendStdin(_ data: Data) async throws {
        let lines: [String] = lock.withLock { state in
            state.stdinBuffer.append(String(decoding: data, as: UTF8.self))
            var out: [String] = []
            while let idx = state.stdinBuffer.firstIndex(of: "\n") {
                out.append(String(state.stdinBuffer[..<idx]))
                state.stdinBuffer.removeSubrange(...idx)
            }
            return out
        }

        for line in lines where !line.isEmpty {
            guard let req = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
                  case .object(let dict) = req,
                  case .string(let method) = dict["method"],
                  let id = dict["id"] else {
                continue
            }

            let result: JSONValue
            switch method {
            case "initialize":
                result = .object([
                    "protocolVersion": .string(MCPProtocolVersion.v2025_06_18),
                    "capabilities": .object([
                        "tools": .object(["listChanged": .bool(true)]),
                    ]),
                    "serverInfo": .object(["name": .string("LocalStdio"), "version": .string("1.2.3")]),
                ])
            case "tools/list":
                result = .object([
                    "tools": .array([
                        .object([
                            "name": .string("echo_stdio"),
                            "description": .string("Echo from stdio"),
                            "inputSchema": JSONValue.objectSchema(properties: ["msg": .object(["type": .string("string")])]),
                            "annotations": .object(["readOnlyHint": .bool(true)]),
                        ]),
                    ]),
                ])
            case "tools/call":
                result = .object([
                    "content": .array([.object(["type": .string("text"), "text": .string("stdio-ok")])]),
                    "isError": .bool(false),
                ])
            default:
                result = .object([:])
            }

            let resp = JSONValue.object([
                "jsonrpc": .string("2.0"),
                "id": id,
                "result": result,
            ])
            if let encoded = try? JSONEncoder().encode(resp) {
                // Split response across 2 chunks (including mid-line) to verify IncrementalUTF8Decoder framing!
                let split = encoded.count / 2
                continuation.yield(.output(stream: .stdout, data: encoded.prefix(split)))
                var tail = Data(encoded.dropFirst(split))
                tail.append(0x0A)
                continuation.yield(.output(stream: .stdout, data: tail))
            }
        }
    }

    func closeStdin() async {
        lock.withLock { $0.didCloseStdin = true }
    }

    func terminate(gracePeriod: Duration) async {
        lock.withLock { $0.didTerminate = true }
        continuation.yield(.exited(exitCode: 0, signal: nil))
        continuation.finish()
    }

    func signal(_ signal: POSIXSignal) async throws {}
}

private final class MockStdioRuntime: ExecutionRuntime, @unchecked Sendable {
    let descriptor = RuntimeDescriptor(
        id: "mock-stdio",
        displayName: "Mock Stdio Runtime",
        architecture: "arm64",
        osSummary: "Alpine Linux",
        shellDialect: .busyboxAsh,
        capabilities: [.backgroundProcesses]
    )
    private let baseMock = InMemoryMockRuntime()
    private let secretToEmit: String
    private let lastExecLock = OSAllocatedUnfairLock<MockStdioExecution?>(initialState: nil)
    private let lastRequestLock = OSAllocatedUnfairLock<ExecRequest?>(initialState: nil)

    init(secretToEmit: String) {
        self.secretToEmit = secretToEmit
    }

    var lastExecution: MockStdioExecution? { lastExecLock.withLock { $0 } }
    var lastSpawnRequest: ExecRequest? { lastRequestLock.withLock { $0 } }

    var currentState: RuntimeState {
        get async { await baseMock.currentState }
    }
    func subscribeState() -> AsyncStream<RuntimeState> { baseMock.subscribeState() }
    func prepare() async throws { try await baseMock.prepare() }
    func boot() async throws { try await baseMock.boot() }
    func suspend() async { await baseMock.suspend() }
    func resume() async throws { try await baseMock.resume() }
    func shutdown() async { await baseMock.shutdown() }
    func reclaimMemory(urgency: MemoryUrgency) async { await baseMock.reclaimMemory(urgency: urgency) }
    func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem { baseMock.fileSystem(for: context) }
    func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths { .localDefault(for: sessionID) }
    func releaseSession(_ sessionID: SessionID) async { await baseMock.releaseSession(sessionID) }

    func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
        lastRequestLock.withLock { $0 = request }
        let exec = MockStdioExecution(
            handle: ExecutionHandle(runtimeID: descriptor.id, sessionID: context.sessionID),
            secretToEmitInStderr: secretToEmit
        )
        lastExecLock.withLock { $0 = exec }
        return exec
    }
}

// MARK: - Test Suite

@Suite("MCP Protocol, Name Codec & Three Wire Transports")
struct MCPProtocolTests {
    @Test("MCPToolNameCodec guarantees <=64 char ^[a-zA-Z0-9_-]{1,64}$ determinism and zero collisions")
    func toolNameCodecGuarantees() {
        let serverID = MCPServerID()

        let simple = MCPToolNameCodec.encodeWireName(serverID: serverID, serverSlug: "GitHub MCP", remoteToolName: "search_issues")
        #expect(simple == "mcp__github_mcp__search_issues")
        #expect(MCPToolNameCodec.isValidWireName(simple))
        #expect(MCPToolNameCodec.parseDisplayComponents(wireName: simple)?.serverSlug == "github_mcp")
        #expect(MCPToolNameCodec.parseDisplayComponents(wireName: simple)?.toolName == "search_issues")

        // Dotted vs underscored names must NOT collide after sanitization.
        let dotted = MCPToolNameCodec.encodeWireName(serverID: serverID, serverSlug: "srv", remoteToolName: "repo.list")
        let underscored = MCPToolNameCodec.encodeWireName(serverID: serverID, serverSlug: "srv", remoteToolName: "repo_list")
        #expect(dotted != underscored)
        #expect(MCPToolNameCodec.isValidWireName(dotted))
        #expect(MCPToolNameCodec.isValidWireName(underscored))

        // Over-64-char names must truncate deterministically to <=64 chars with distinct hashes.
        let longA = MCPToolNameCodec.encodeWireName(
            serverID: serverID,
            serverSlug: "enterprise_server",
            remoteToolName: "search_pull_request_review_comments_by_repository_and_author_v1"
        )
        let longB = MCPToolNameCodec.encodeWireName(
            serverID: serverID,
            serverSlug: "enterprise_server",
            remoteToolName: "search_pull_request_review_comments_by_repository_and_author_v2"
        )
        #expect(longA.count <= 64)
        #expect(longB.count <= 64)
        #expect(longA != longB)
        #expect(MCPToolNameCodec.isValidWireName(longA))
        #expect(MCPToolNameCodec.isValidWireName(longB))
        // Deterministic across repeated calls (KV-Cache stability).
        #expect(
            longA == MCPToolNameCodec.encodeWireName(
                serverID: serverID,
                serverSlug: "enterprise_server",
                remoteToolName: "search_pull_request_review_comments_by_repository_and_author_v1"
            )
        )
    }

    @Test("StreamableHTTPMCPTransport handles JSON, SSE progress streaming, Mcp-Session-Id, DELETE, and pagination")
    func streamableHTTPFullLifecycle() async throws {
        let serverID = MCPServerID()
        let vault = InMemorySecretVault()
        try await vault.setSecret("bearer-top-secret-value", forKey: "mcp.bearer.test")
        let redactor = try Redactor()
        let endpoint = URL(string: "https://mcp.example.com/v1")!

        let http = ScriptedHTTPTransport { request in
            if request.httpMethod == "GET" {
                // Server declines optional GET stream with 405 (valid per spec).
                return ScriptedHTTPTransport.emptyResponse(status: 405)
            }
            if request.httpMethod == "DELETE" {
                return ScriptedHTTPTransport.emptyResponse(status: 204)
            }

            let body = request.httpBody ?? Data()
            guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: body),
                  case .object(let dict) = decoded,
                  case .string(let method) = dict["method"] else {
                return ScriptedHTTPTransport.emptyResponse(status: 400)
            }

            if dict["id"] == nil {
                return ScriptedHTTPTransport.emptyResponse(status: 202)
            }

            let id = dict["id"]!
            switch method {
            case "initialize":
                return ScriptedHTTPTransport.jsonResponse(
                    headers: ["Mcp-Session-Id": "sess-xyz-99"],
                    json: .object([
                        "jsonrpc": .string("2.0"),
                        "id": id,
                        "result": .object([
                            "protocolVersion": .string(MCPProtocolVersion.v2025_06_18),
                            "capabilities": .object([
                                "tools": .object(["listChanged": .bool(true)]),
                                "resources": .object(["subscribe": .bool(false)]),
                                "prompts": .object(["listChanged": .bool(true)]),
                            ]),
                            "serverInfo": .object(["name": .string("DemoHTTP"), "version": .string("2.0.0")]),
                        ]),
                    ])
                )

            case "tools/list":
                // Verify paginated cursor traversal!
                let cursor: String?
                if case .object(let p) = dict["params"], case .string(let c) = p["cursor"] {
                    cursor = c
                } else {
                    cursor = nil
                }
                if cursor == nil {
                    return ScriptedHTTPTransport.jsonResponse(json: .object([
                        "jsonrpc": .string("2.0"),
                        "id": id,
                        "result": .object([
                            "tools": .array([
                                .object([
                                    "name": .string("search"),
                                    "description": .string("Search docs"),
                                    "inputSchema": JSONValue.objectSchema(properties: ["q": .object(["type": .string("string")])]),
                                    "annotations": .object(["readOnlyHint": .bool(true)]),
                                ]),
                            ]),
                            "nextCursor": .string("page2"),
                        ]),
                    ]))
                } else {
                    return ScriptedHTTPTransport.jsonResponse(json: .object([
                        "jsonrpc": .string("2.0"),
                        "id": id,
                        "result": .object([
                            "tools": .array([
                                .object([
                                    "name": .string("delete_item"),
                                    "description": .string("Delete an item"),
                                    "inputSchema": JSONValue.objectSchema(properties: ["id": .object(["type": .string("string")])]),
                                    "annotations": .object(["destructiveHint": .bool(true)]),
                                ]),
                            ]),
                        ]),
                    ]))
                }

            case "tools/call":
                // Stream SSE progress notification followed by final JSON-RPC response!
                var token = ""
                if case .object(let p) = dict["params"],
                   case .object(let meta) = p["_meta"],
                   case .string(let t) = meta["progressToken"] {
                    token = t
                }
                let progressEvent = #"data: {"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"\#(token)","progress":50,"total":100,"message":"Halfway done"}}"# + "\n\n"
                let idNum: Int64 = if case .integer(let i) = id { i } else { 0 }
                let finalEvent = #"data: {"jsonrpc":"2.0","id":\#(idNum),"result":{"content":[{"type":"text","text":"Found 3 results"}],"isError":false}}"# + "\n\n"
                return ScriptedHTTPTransport.sseResponse(chunks: [progressEvent, finalEvent])

            case "resources/list":
                return ScriptedHTTPTransport.jsonResponse(json: .object([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "result": .object([
                        "resources": .array([
                            .object([
                                "uri": .string("docs://guide"),
                                "name": .string("Guide"),
                                "mimeType": .string("text/markdown"),
                            ]),
                        ]),
                    ]),
                ]))

            case "resources/read":
                return ScriptedHTTPTransport.jsonResponse(json: .object([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "result": .object([
                        "contents": .array([
                            .object([
                                "uri": .string("docs://guide"),
                                "mimeType": .string("text/markdown"),
                                "text": .string("# Welcome"),
                            ]),
                        ]),
                    ]),
                ]))

            case "prompts/list":
                return ScriptedHTTPTransport.jsonResponse(json: .object([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "result": .object([
                        "prompts": .array([
                            .object([
                                "name": .string("summarize"),
                                "description": .string("Summarize a topic"),
                                "arguments": .array([
                                    .object(["name": .string("topic"), "required": .bool(true)]),
                                ]),
                            ]),
                        ]),
                    ]),
                ]))

            case "prompts/get":
                return ScriptedHTTPTransport.jsonResponse(json: .object([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "result": .object([
                        "description": .string("Summarize prompt"),
                        "messages": .array([
                            .object([
                                "role": .string("user"),
                                "content": .object(["type": .string("text"), "text": .string("Please summarize Swift 6")]),
                            ]),
                        ]),
                    ]),
                ]))

            default:
                return ScriptedHTTPTransport.jsonResponse(json: .object([
                    "jsonrpc": .string("2.0"),
                    "id": id,
                    "result": .object([:]),
                ]))
            }
        }

        let transport = StreamableHTTPMCPTransport(
            serverID: serverID,
            endpointURL: endpoint,
            auth: .bearer(secretKey: "mcp.bearer.test"),
            httpTransport: http,
            secretVault: vault,
            oauthEngine: nil,
            redactor: redactor
        )
        let client = MCPClient(transport: transport)
        let info = try await client.connect()
        #expect(info.serverInfo.name == "DemoHTTP")
        #expect(info.protocolVersion == MCPProtocolVersion.v2025_06_18)

        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["search", "delete_item"])

        let progressMessages = OSAllocatedUnfairLock<[String]>(initialState: [])
        let callRes = try await client.callTool(name: "search", argumentsJSON: #"{"q":"mcp"}"#) { update in
            if let m = update.message {
                progressMessages.withLock { $0.append(m) }
            }
        }
        #expect(!callRes.isError)
        #expect(callRes.content == [.text("Found 3 results")])
        #expect(progressMessages.withLock { $0 } == ["Halfway done"])

        let resources = try await client.listResources()
        #expect(resources.map(\.uri) == ["docs://guide"])
        let contents = try await client.readResource(uri: "docs://guide")
        #expect(contents.first?.text == "# Welcome")

        let prompts = try await client.listPrompts()
        #expect(prompts.map(\.name) == ["summarize"])
        let promptRes = try await client.getPrompt(name: "summarize", arguments: ["topic": "Swift 6"])
        #expect(promptRes.messages.count == 1)

        await client.disconnect()

        let requests = http.recordedRequests
        let postRequests = requests.filter { $0.httpMethod == "POST" }
        #expect(postRequests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer bearer-top-secret-value" })
        // After initialize returned Mcp-Session-Id, subsequent requests must carry it.
        #expect(postRequests.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "Mcp-Session-Id") == "sess-xyz-99" })
        // Disconnect sends explicit DELETE with Mcp-Session-Id.
        let deleteReqs = requests.filter { $0.httpMethod == "DELETE" }
        #expect(deleteReqs.count == 1)
        #expect(deleteReqs.first?.value(forHTTPHeaderField: "Mcp-Session-Id") == "sess-xyz-99")
    }

    @Test("StreamableHTTPMCPTransport fails explicitly with diagnostic error on HTTP 405 (zero silent fallback)")
    func streamableHTTPRejects405Explicitly() async throws {
        let vault = InMemorySecretVault()
        let redactor = try Redactor()
        let http = ScriptedHTTPTransport { _ in
            ScriptedHTTPTransport.emptyResponse(status: 405)
        }
        let transport = StreamableHTTPMCPTransport(
            serverID: MCPServerID(),
            endpointURL: URL(string: "https://legacy.example.com/sse")!,
            auth: .none,
            httpTransport: http,
            secretVault: vault,
            oauthEngine: nil,
            redactor: redactor
        )
        let client = MCPClient(transport: transport)
        do {
            _ = try await client.connect()
            Issue.record("Expected transportRejectedStreamableHTTP error")
        } catch let error as MCPError {
            if case .transportRejectedStreamableHTTP(let status, _) = error {
                #expect(status == 405)
            } else {
                Issue.record("Unexpected MCPError: \(error)")
            }
        }
    }

    @Test("LegacySSEMCPTransport resolves relative endpoint event and correlates POST -> SSE responses")
    func legacySSEHandshakeAndCall() async throws {
        let vault = InMemorySecretVault()
        let redactor = try Redactor()
        let sseContinuationLock = OSAllocatedUnfairLock<AsyncThrowingStream<Data, Error>.Continuation?>(initialState: nil)

        let http = ScriptedHTTPTransport { request in
            if request.httpMethod == "GET" {
                let stream = AsyncThrowingStream<Data, Error> { cont in
                    sseContinuationLock.withLock { $0 = cont }
                    cont.yield(Data("event: endpoint\ndata: /messages?session=abc123\n\n".utf8))
                }
                return LLMHTTPStreamResponse(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    bodyChunks: stream
                )
            }

            // POST to /messages?session=abc123 -> push response on GET SSE channel!
            #expect(request.url?.absoluteString == "https://legacy.example.com/messages?session=abc123")
            if let body = request.httpBody,
               let req = try? JSONDecoder().decode(JSONValue.self, from: body),
               case .object(let dict) = req,
               case .string(let method) = dict["method"],
               let id = dict["id"],
               case .integer(let idNum) = id {
                let payload: String
                if method == "initialize" {
                    payload = #"{"jsonrpc":"2.0","id":\#(idNum),"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"LegacySrv","version":"0.9"}}}"#
                } else {
                    payload = #"{"jsonrpc":"2.0","id":\#(idNum),"result":{"tools":[{"name":"ping_legacy","description":"Legacy ping","inputSchema":{"type":"object","properties":{}}}]}}"#
                }
                sseContinuationLock.withLock { $0 }?.yield(Data("event: message\ndata: \(payload)\n\n".utf8))
            }
            return ScriptedHTTPTransport.emptyResponse(status: 202)
        }

        let transport = LegacySSEMCPTransport(
            serverID: MCPServerID(),
            sseURL: URL(string: "https://legacy.example.com/sse")!,
            auth: .none,
            httpTransport: http,
            secretVault: vault,
            oauthEngine: nil,
            redactor: redactor
        )
        let client = MCPClient(transport: transport)
        let info = try await client.connect()
        #expect(info.serverInfo.name == "LegacySrv")
        #expect(info.protocolVersion == MCPProtocolVersion.v2024_11_05)

        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["ping_legacy"])

        await client.disconnect()
        sseContinuationLock.withLock { $0 }?.finish()
    }

    @Test("StdioMCPTransport runs via ExecutionRuntime SPI, injects secret env, scrubs stderr, and closes cleanly")
    func stdioTransportOverExecutionRuntimeSPI() async throws {
        let secretVal = "super-secret-stdio-key-98765"
        let vault = InMemorySecretVault()
        try await vault.setSecret(secretVal, forKey: "mcp.stdio.key")
        let redactor = try Redactor()
        let runtime = MockStdioRuntime(secretToEmit: secretVal)

        let transport = StdioMCPTransport(
            serverID: MCPServerID(),
            command: "/usr/bin/python3",
            arguments: ["-m", "demo_mcp"],
            workingDirectory: "/workspaces",
            environment: ["LOG_LEVEL": "info"],
            secretEnvironmentKeys: ["API_KEY": "mcp.stdio.key"],
            runtime: runtime,
            secretVault: vault,
            redactor: redactor
        )
        let client = MCPClient(transport: transport)
        let info = try await client.connect()
        #expect(info.serverInfo.name == "LocalStdio")

        // Verify secret env was injected cleanly into spawn request.
        #expect(runtime.lastSpawnRequest?.environment["API_KEY"] == secretVal)
        #expect(runtime.lastSpawnRequest?.environment["LOG_LEVEL"] == "info")

        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["echo_stdio"])

        let call = try await client.callTool(name: "echo_stdio", argumentsJSON: #"{"msg":"hi"}"#)
        #expect(call.content == [.text("stdio-ok")])

        // Verify stderr was captured and secret was redacted!
        let stderr = await client.stderrLines
        #expect(!stderr.isEmpty)
        #expect(stderr.joined(separator: "\n").contains("[REDACTED]"))
        #expect(!stderr.joined(separator: "\n").contains(secretVal))

        await client.disconnect()
        #expect(runtime.lastExecution?.didCloseStdin == true)
        #expect(runtime.lastExecution?.didTerminate == true)
    }
}
