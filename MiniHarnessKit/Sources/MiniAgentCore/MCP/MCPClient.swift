import Foundation
import MiniRuntimeSPI
import os

/// Full MCP JSON-RPC 2.0 session client supporting:
/// - `initialize` handshake + protocol version negotiation (`2025-06-18` / `2025-03-26` / `2024-11-05`)
/// - Tools (`tools/list` paginated, `tools/call` with progress token routing)
/// - Resources (`resources/list`, `resources/templates/list`, `resources/read`)
/// - Prompts (`prompts/list`, `prompts/get`)
/// - Utility (`ping`, `notifications/cancelled`, `notifications/progress`)
/// - Server notifications (`tools/list_changed`, `resources/list_changed`, `resources/updated`, `prompts/list_changed`, `logging/message`)
public actor MCPClient {
    public typealias ProgressHandler = @Sendable (MCPProgressUpdate) async -> Void

    public static let clientInfo = MCPImplementationInfo(name: "MiniHarness", version: "1.0.0")
    public static let maxPaginationPages = 64
    public static let maxStderrLines = 120

    public nonisolated let notifications: AsyncStream<MCPServerNotification>

    private let transport: any MCPWireTransport
    private let defaultTimeoutSeconds: TimeInterval
    private let notificationContinuation: AsyncStream<MCPServerNotification>.Continuation

    private var nextRequestID: Int64 = 1
    private var pendingRequests: [Int64: RequestGate] = [:]
    private var progressHandlers: [String: ProgressHandler] = [:]
    private var inboundTask: Task<Void, Never>?
    private var connectedInfo: MCPConnectedServerInfo?
    private var stderrRing: [String] = []
    private var isDisconnected: Bool = false

    public init(
        transport: any MCPWireTransport,
        defaultTimeoutSeconds: TimeInterval = 30
    ) {
        self.transport = transport
        self.defaultTimeoutSeconds = max(5, defaultTimeoutSeconds)
        var captured: AsyncStream<MCPServerNotification>.Continuation!
        self.notifications = AsyncStream<MCPServerNotification>(bufferingPolicy: .bufferingNewest(128)) { cont in
            captured = cont
        }
        self.notificationContinuation = captured
    }

    public var serverInfo: MCPConnectedServerInfo? {
        connectedInfo
    }

    public var stderrLines: [String] {
        stderrRing
    }

    // MARK: - Connection Lifecycle

    @discardableResult
    public func connect() async throws -> MCPConnectedServerInfo {
        guard !isDisconnected else {
            throw MCPError.transportError(code: "client_closed", message: "MCPClient has already been disconnected.")
        }

        try await transport.start()

        if inboundTask == nil {
            inboundTask = Task { [weak self] in
                await self?.consumeInboundLoop()
            }
        }

        let initParams: JSONValue = .object([
            "protocolVersion": .string(MCPProtocolVersion.preferred),
            "capabilities": .object([:]),
            "clientInfo": .object([
                "name": .string(Self.clientInfo.name),
                "version": .string(Self.clientInfo.version),
            ]),
        ])

        let result: JSONValue
        do {
            result = try await sendRequest(method: "initialize", params: initParams, timeoutSeconds: defaultTimeoutSeconds)
        } catch {
            await disconnect()
            throw error
        }

        let parsedInfo = try Self.parseInitializeResult(result)
        self.connectedInfo = parsedInfo

        await transport.setNegotiatedProtocolVersion(parsedInfo.protocolVersion)
        try await sendNotification(method: "notifications/initialized", params: nil)
        await transport.startNotificationStreamIfSupported()

        return parsedInfo
    }

    public func disconnect() async {
        guard !isDisconnected else { return }
        isDisconnected = true
        inboundTask?.cancel()
        inboundTask = nil

        let pending = pendingRequests
        pendingRequests.removeAll()
        progressHandlers.removeAll()
        for gate in pending.values {
            gate.finish(with: .failure(MCPError.transportError(code: "disconnected", message: "MCP client disconnected.")))
        }

        await transport.close()
        notificationContinuation.finish()
    }

    // MARK: - Utility

    public func ping(timeoutSeconds: TimeInterval = 10) async throws {
        _ = try await sendRequest(method: "ping", params: .object([:]), timeoutSeconds: timeoutSeconds)
    }

    // MARK: - Tools

    public func listTools() async throws -> [MCPToolDescriptor] {
        guard connectedInfo?.capabilities.supportsTools == true else { return [] }
        var allTools: [MCPToolDescriptor] = []
        var cursor: String?

        for _ in 0..<Self.maxPaginationPages {
            var paramsObj: [String: JSONValue] = [:]
            if let cursor { paramsObj["cursor"] = .string(cursor) }
            let result = try await sendRequest(method: "tools/list", params: .object(paramsObj))
            guard case .object(let dict) = result else {
                throw MCPError.protocolError("tools/list response was not a JSON object.")
            }
            if case .array(let items) = dict["tools"] {
                for item in items {
                    if let tool = Self.parseToolDescriptor(item) {
                        allTools.append(tool)
                    }
                }
            }
            if case .string(let next) = dict["nextCursor"], !next.isEmpty {
                cursor = next
            } else {
                break
            }
        }
        return allTools
    }

    public func callTool(
        name: String,
        argumentsJSON: String,
        timeoutSeconds: TimeInterval? = nil,
        onProgress: ProgressHandler? = nil
    ) async throws -> MCPToolCallResult {
        let argumentsValue: JSONValue
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            argumentsValue = .object([:])
        } else if let data = trimmed.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) {
            argumentsValue = decoded
        } else {
            throw MCPError.protocolError("Tool arguments for '\(name)' are not valid JSON.")
        }

        var paramsObj: [String: JSONValue] = [
            "name": .string(name),
            "arguments": argumentsValue,
        ]

        var progressToken: String?
        if let onProgress {
            let token = "prog_\(UUID().uuidString.lowercased())"
            progressToken = token
            progressHandlers[token] = onProgress
            paramsObj["_meta"] = .object(["progressToken": .string(token)])
        }
        defer {
            if let progressToken {
                progressHandlers.removeValue(forKey: progressToken)
            }
        }

        let result = try await sendRequest(
            method: "tools/call",
            params: .object(paramsObj),
            timeoutSeconds: timeoutSeconds ?? max(defaultTimeoutSeconds, 120)
        )
        return try Self.parseToolCallResult(result)
    }

    // MARK: - Resources & Templates

    public func listResources() async throws -> [MCPResourceDescriptor] {
        guard connectedInfo?.capabilities.supportsResources == true else { return [] }
        var all: [MCPResourceDescriptor] = []
        var cursor: String?

        for _ in 0..<Self.maxPaginationPages {
            var paramsObj: [String: JSONValue] = [:]
            if let cursor { paramsObj["cursor"] = .string(cursor) }
            let result = try await sendRequest(method: "resources/list", params: .object(paramsObj))
            guard case .object(let dict) = result else {
                throw MCPError.protocolError("resources/list response was not a JSON object.")
            }
            if case .array(let items) = dict["resources"] {
                for item in items {
                    if let res = Self.parseResourceDescriptor(item) {
                        all.append(res)
                    }
                }
            }
            if case .string(let next) = dict["nextCursor"], !next.isEmpty {
                cursor = next
            } else {
                break
            }
        }
        return all
    }

    public func listResourceTemplates() async throws -> [MCPResourceTemplate] {
        guard connectedInfo?.capabilities.supportsResources == true else { return [] }
        var all: [MCPResourceTemplate] = []
        var cursor: String?

        for _ in 0..<Self.maxPaginationPages {
            var paramsObj: [String: JSONValue] = [:]
            if let cursor { paramsObj["cursor"] = .string(cursor) }
            let result: JSONValue
            do {
                result = try await sendRequest(method: "resources/templates/list", params: .object(paramsObj))
            } catch let error as MCPError {
                // Method Not Found (-32601) is valid when a resource-capable server has no templates.
                if case .jsonRPCError(let code, _, _) = error, code == -32601 {
                    return []
                }
                throw error
            }
            guard case .object(let dict) = result else {
                throw MCPError.protocolError("resources/templates/list response was not a JSON object.")
            }
            if case .array(let items) = dict["resourceTemplates"] {
                for item in items {
                    if let template = Self.parseResourceTemplate(item) {
                        all.append(template)
                    }
                }
            }
            if case .string(let next) = dict["nextCursor"], !next.isEmpty {
                cursor = next
            } else {
                break
            }
        }
        return all
    }

    public func readResource(uri: String) async throws -> [MCPResourceContent] {
        guard connectedInfo?.capabilities.supportsResources == true else {
            throw MCPError.capabilityUnsupported("resources")
        }
        let result = try await sendRequest(
            method: "resources/read",
            params: .object(["uri": .string(uri)])
        )
        guard case .object(let dict) = result,
              case .array(let contents) = dict["contents"] else {
            throw MCPError.protocolError("resources/read response did not contain a contents array.")
        }
        return contents.compactMap(Self.parseResourceContent)
    }

    // MARK: - Prompts

    public func listPrompts() async throws -> [MCPPromptDescriptor] {
        guard connectedInfo?.capabilities.supportsPrompts == true else { return [] }
        var all: [MCPPromptDescriptor] = []
        var cursor: String?

        for _ in 0..<Self.maxPaginationPages {
            var paramsObj: [String: JSONValue] = [:]
            if let cursor { paramsObj["cursor"] = .string(cursor) }
            let result = try await sendRequest(method: "prompts/list", params: .object(paramsObj))
            guard case .object(let dict) = result else {
                throw MCPError.protocolError("prompts/list response was not a JSON object.")
            }
            if case .array(let items) = dict["prompts"] {
                for item in items {
                    if let prompt = Self.parsePromptDescriptor(item) {
                        all.append(prompt)
                    }
                }
            }
            if case .string(let next) = dict["nextCursor"], !next.isEmpty {
                cursor = next
            } else {
                break
            }
        }
        return all
    }

    public func getPrompt(name: String, arguments: [String: String] = [:]) async throws -> MCPPromptResult {
        guard connectedInfo?.capabilities.supportsPrompts == true else {
            throw MCPError.capabilityUnsupported("prompts")
        }
        var paramsObj: [String: JSONValue] = ["name": .string(name)]
        if !arguments.isEmpty {
            let argObj = arguments.mapValues { JSONValue.string($0) }
            paramsObj["arguments"] = .object(argObj)
        }
        let result = try await sendRequest(method: "prompts/get", params: .object(paramsObj))
        return try Self.parsePromptResult(result)
    }

    // MARK: - JSON-RPC 2.0 Request / Notification Engine

    private func sendRequest(
        method: String,
        params: JSONValue?,
        timeoutSeconds: TimeInterval? = nil
    ) async throws -> JSONValue {
        guard !isDisconnected else {
            throw MCPError.transportError(code: "client_closed", message: "MCPClient is disconnected.")
        }

        let id = nextRequestID
        nextRequestID += 1

        var payloadObj: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": .integer(id),
            "method": .string(method),
        ]
        if let params {
            payloadObj["params"] = params
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let wireData = try encoder.encode(JSONValue.object(payloadObj))

        let gate = RequestGate()
        pendingRequests[id] = gate

        let effectiveTimeout = timeoutSeconds ?? defaultTimeoutSeconds
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(effectiveTimeout))
            guard !Task.isCancelled else { return }
            await self?.timeoutRequest(id: id, method: method, seconds: effectiveTimeout)
        }
        defer { timeoutTask.cancel() }

        do {
            try await transport.send(wireData)
        } catch {
            pendingRequests.removeValue(forKey: id)
            gate.finish(with: .failure(error))
            throw error
        }

        return try await gate.wait { [weak self] in
            Task {
                await self?.cancelRequest(id: id, reason: "Cancelled by client")
            }
        }
    }

    private func sendNotification(method: String, params: JSONValue?) async throws {
        var payloadObj: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "method": .string(method),
        ]
        if let params {
            payloadObj["params"] = params
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let wireData = try encoder.encode(JSONValue.object(payloadObj))
        try await transport.send(wireData)
    }

    private func timeoutRequest(id: Int64, method: String, seconds: TimeInterval) async {
        guard let gate = pendingRequests.removeValue(forKey: id) else { return }
        let err = MCPError.timeout(operation: method, seconds: seconds)
        gate.finish(with: .failure(err))
        try? await sendNotification(
            method: "notifications/cancelled",
            params: .object([
                "requestId": .integer(id),
                "reason": .string("Request timed out after \(Int(seconds.rounded()))s"),
            ])
        )
    }

    private func cancelRequest(id: Int64, reason: String) async {
        pendingRequests.removeValue(forKey: id)
        guard !isDisconnected else { return }
        try? await sendNotification(
            method: "notifications/cancelled",
            params: .object([
                "requestId": .integer(id),
                "reason": .string(reason),
            ])
        )
    }

    // MARK: - Inbound Message Dispatch Loop

    private func consumeInboundLoop() async {
        for await message in transport.inboundMessages {
            if Task.isCancelled { break }
            switch message {
            case .jsonFrame(let data):
                await handleInboundJSONFrame(data)
            case .stderrLine(let line):
                stderrRing.append(line)
                if stderrRing.count > Self.maxStderrLines {
                    stderrRing.removeFirst(stderrRing.count - Self.maxStderrLines)
                }
            case .transportClosed(let error):
                let failError: Error = error ?? MCPError.transportError(code: "transport_closed", message: "MCP transport closed.")
                let pending = pendingRequests
                pendingRequests.removeAll()
                for gate in pending.values {
                    gate.finish(with: .failure(failError))
                }
                return
            }
        }
    }

    private func handleInboundJSONFrame(_ data: Data) async {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            let preview = String(decoding: data.prefix(200), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if connectedInfo == nil {
                // Fail fast during handshake if a server emits non-JSON output (e.g. stdio traceback/banner)
                // instead of hanging until initialize timeout.
                let err = MCPError.protocolError(
                    "Server emitted non-JSON output before completing MCP handshake: \(preview)"
                )
                let pending = pendingRequests
                pendingRequests.removeAll()
                for gate in pending.values {
                    gate.finish(with: .failure(err))
                }
            }
            return
        }
        switch value {
        case .object(let dict):
            await dispatchJSONRPCMessage(dict)
        case .array(let batch):
            for item in batch {
                if case .object(let dict) = item {
                    await dispatchJSONRPCMessage(dict)
                }
            }
        default:
            break
        }
    }

    private func dispatchJSONRPCMessage(_ dict: [String: JSONValue]) async {
        // 1. Response correlated by `id` (has `result` or `error`, no `method`).
        if dict["method"] == nil, let idValue = dict["id"] {
            let numericID: Int64?
            switch idValue {
            case .integer(let i): numericID = i
            case .string(let s): numericID = Int64(s)
            default: numericID = nil
            }
            guard let numericID, let gate = pendingRequests.removeValue(forKey: numericID) else {
                return
            }
            if case .object(let errObj) = dict["error"] {
                let code: Int
                if case .integer(let c) = errObj["code"] {
                    code = Int(c)
                } else {
                    code = -32603
                }
                let message: String
                if case .string(let m) = errObj["message"] {
                    message = m
                } else {
                    message = "Unknown JSON-RPC error"
                }
                gate.finish(with: .failure(MCPError.jsonRPCError(code: code, message: message, data: errObj["data"])))
            } else {
                gate.finish(with: .success(dict["result"] ?? .object([:])))
            }
            return
        }

        // 2. Server-initiated JSON-RPC request (has both `id` and `method`).
        if let idValue = dict["id"], case .string(let method) = dict["method"] {
            await handleServerRequest(id: idValue, method: method)
            return
        }

        // 3. Server-initiated notification (has `method`, no `id`).
        if case .string(let method) = dict["method"] {
            await handleServerNotification(method: method, params: dict["params"])
        }
    }

    private func handleServerRequest(id: JSONValue, method: String) async {
        // Respond cleanly to server-initiated ping; reject unsupported client-side sampling/roots requests with -32601.
        let responseObj: [String: JSONValue]
        if method == "ping" {
            responseObj = [
                "jsonrpc": .string("2.0"),
                "id": id,
                "result": .object([:]),
            ]
        } else {
            responseObj = [
                "jsonrpc": .string("2.0"),
                "id": id,
                "error": .object([
                    "code": .integer(-32601),
                    "message": .string("Client method '\(method)' is not supported."),
                ]),
            ]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(JSONValue.object(responseObj)) {
            try? await transport.send(data)
        }
    }

    private func handleServerNotification(method: String, params: JSONValue?) async {
        switch method {
        case "notifications/tools/list_changed":
            notificationContinuation.yield(.toolsListChanged)

        case "notifications/resources/list_changed":
            notificationContinuation.yield(.resourcesListChanged)

        case "notifications/resources/updated":
            if case .object(let dict) = params, case .string(let uri) = dict["uri"] {
                notificationContinuation.yield(.resourceUpdated(uri: uri))
            }

        case "notifications/prompts/list_changed":
            notificationContinuation.yield(.promptsListChanged)

        case "notifications/progress":
            if case .object(let dict) = params {
                let token: String?
                switch dict["progressToken"] {
                case .string(let s): token = s
                case .integer(let i): token = String(i)
                default: token = nil
                }
                if let token, let handler = progressHandlers[token] {
                    let progress = Self.doubleValue(dict["progress"]) ?? 0
                    let total = Self.doubleValue(dict["total"])
                    let msg = Self.stringValue(dict["message"])
                    let update = MCPProgressUpdate(
                        progressToken: token,
                        progress: progress,
                        total: total,
                        message: msg
                    )
                    await handler(update)
                }
            }

        case "notifications/message":
            if case .object(let dict) = params {
                let level = Self.stringValue(dict["level"]) ?? "info"
                let logger = Self.stringValue(dict["logger"])
                let messageText: String
                if let s = Self.stringValue(dict["data"]) {
                    messageText = s
                } else if let dataVal = dict["data"], let jsonStr = try? dataVal.canonicalJSONString() {
                    messageText = jsonStr
                } else {
                    messageText = ""
                }
                notificationContinuation.yield(.loggingMessage(level: level, logger: logger, message: messageText))
            }

        default:
            break
        }
    }

    // MARK: - Strict Response Parsers

    private static func parseInitializeResult(_ value: JSONValue) throws -> MCPConnectedServerInfo {
        guard case .object(let dict) = value else {
            throw MCPError.protocolError("initialize result is not a JSON object.")
        }
        guard let protocolVersion = stringValue(dict["protocolVersion"]), !protocolVersion.isEmpty else {
            throw MCPError.protocolError("initialize result missing protocolVersion.")
        }

        let serverName: String
        let serverVersion: String
        if case .object(let infoObj) = dict["serverInfo"] {
            serverName = stringValue(infoObj["name"]) ?? "Unknown MCP Server"
            serverVersion = stringValue(infoObj["version"]) ?? "0.0.0"
        } else {
            serverName = "Unknown MCP Server"
            serverVersion = "0.0.0"
        }

        var supportsTools = false
        var toolsListChanged = false
        var supportsResources = false
        var resourcesSubscribe = false
        var resourcesListChanged = false
        var supportsPrompts = false
        var promptsListChanged = false

        if case .object(let caps) = dict["capabilities"] {
            if case .object(let toolsCap) = caps["tools"] {
                supportsTools = true
                toolsListChanged = boolValue(toolsCap["listChanged"]) ?? false
            }
            if case .object(let resCap) = caps["resources"] {
                supportsResources = true
                resourcesSubscribe = boolValue(resCap["subscribe"]) ?? false
                resourcesListChanged = boolValue(resCap["listChanged"]) ?? false
            }
            if case .object(let promptsCap) = caps["prompts"] {
                supportsPrompts = true
                promptsListChanged = boolValue(promptsCap["listChanged"]) ?? false
            }
        }

        return MCPConnectedServerInfo(
            protocolVersion: protocolVersion,
            serverInfo: MCPImplementationInfo(name: serverName, version: serverVersion),
            capabilities: MCPServerCapabilities(
                supportsTools: supportsTools,
                toolsListChanged: toolsListChanged,
                supportsResources: supportsResources,
                resourcesSubscribe: resourcesSubscribe,
                resourcesListChanged: resourcesListChanged,
                supportsPrompts: supportsPrompts,
                promptsListChanged: promptsListChanged
            ),
            instructions: stringValue(dict["instructions"])
        )
    }

    private static func parseToolDescriptor(_ value: JSONValue) -> MCPToolDescriptor? {
        guard case .object(let dict) = value,
              let name = stringValue(dict["name"]), !name.isEmpty else {
            return nil
        }
        let title = stringValue(dict["title"])
        let description = stringValue(dict["description"]) ?? ""
        let rawSchema = dict["inputSchema"] ?? JSONValue.objectSchema(properties: [:])
        let normalizedSchema = normalizeObjectSchema(rawSchema)

        var annotations: MCPToolAnnotations?
        if case .object(let ann) = dict["annotations"] {
            annotations = MCPToolAnnotations(
                title: stringValue(ann["title"]),
                readOnlyHint: boolValue(ann["readOnlyHint"]),
                destructiveHint: boolValue(ann["destructiveHint"]),
                idempotentHint: boolValue(ann["idempotentHint"]),
                openWorldHint: boolValue(ann["openWorldHint"])
            )
        }

        return MCPToolDescriptor(
            name: name,
            title: title,
            description: description,
            inputSchema: normalizedSchema,
            annotations: annotations
        )
    }

    /// Ensures every MCP tool `inputSchema` has `"type": "object"` and `"properties": {}` as required by OpenAI/Anthropic.
    private static func normalizeObjectSchema(_ schema: JSONValue) -> JSONValue {
        guard case .object(var dict) = schema else {
            return JSONValue.objectSchema(properties: [:], additionalProperties: true)
        }
        if dict["type"] == nil {
            dict["type"] = .string("object")
        }
        if dict["properties"] == nil {
            dict["properties"] = .object([:])
        }
        return .object(dict)
    }

    private static func parseToolCallResult(_ value: JSONValue) throws -> MCPToolCallResult {
        guard case .object(let dict) = value else {
            throw MCPError.protocolError("tools/call response is not a JSON object.")
        }
        var blocks: [MCPContentBlock] = []
        if case .array(let items) = dict["content"] {
            blocks = items.compactMap(parseContentBlock)
        }
        let structuredContent = dict["structuredContent"]
        let isError = boolValue(dict["isError"]) ?? false
        return MCPToolCallResult(
            content: blocks,
            structuredContent: structuredContent,
            isError: isError
        )
    }

    private static func parseContentBlock(_ value: JSONValue) -> MCPContentBlock? {
        guard case .object(let dict) = value,
              let type = stringValue(dict["type"]) else {
            return nil
        }
        switch type {
        case "text":
            return .text(stringValue(dict["text"]) ?? "")
        case "image":
            let data = stringValue(dict["data"]) ?? ""
            let mime = stringValue(dict["mimeType"]) ?? "image/png"
            return .image(dataBase64: data, mimeType: mime)
        case "audio":
            let data = stringValue(dict["data"]) ?? ""
            let mime = stringValue(dict["mimeType"]) ?? "audio/mpeg"
            return .audio(dataBase64: data, mimeType: mime)
        case "resource":
            if let res = dict["resource"].flatMap(parseResourceContent) {
                return .resource(res)
            }
            return nil
        case "resource_link":
            guard let uri = stringValue(dict["uri"]) else { return nil }
            let name = stringValue(dict["name"]) ?? uri
            return .resourceLink(
                uri: uri,
                name: name,
                title: stringValue(dict["title"]),
                description: stringValue(dict["description"]),
                mimeType: stringValue(dict["mimeType"])
            )
        default:
            if let raw = try? value.canonicalJSONString() {
                return .text(raw)
            }
            return nil
        }
    }

    private static func parseResourceDescriptor(_ value: JSONValue) -> MCPResourceDescriptor? {
        guard case .object(let dict) = value,
              let uri = stringValue(dict["uri"]), !uri.isEmpty else {
            return nil
        }
        let name = stringValue(dict["name"]) ?? uri
        let size: Int64?
        if case .integer(let i) = dict["size"] {
            size = i
        } else {
            size = nil
        }
        return MCPResourceDescriptor(
            uri: uri,
            name: name,
            title: stringValue(dict["title"]),
            description: stringValue(dict["description"]),
            mimeType: stringValue(dict["mimeType"]),
            size: size
        )
    }

    private static func parseResourceTemplate(_ value: JSONValue) -> MCPResourceTemplate? {
        guard case .object(let dict) = value,
              let uriTemplate = stringValue(dict["uriTemplate"]), !uriTemplate.isEmpty else {
            return nil
        }
        let name = stringValue(dict["name"]) ?? uriTemplate
        return MCPResourceTemplate(
            uriTemplate: uriTemplate,
            name: name,
            title: stringValue(dict["title"]),
            description: stringValue(dict["description"]),
            mimeType: stringValue(dict["mimeType"])
        )
    }

    private static func parseResourceContent(_ value: JSONValue) -> MCPResourceContent? {
        guard case .object(let dict) = value,
              let uri = stringValue(dict["uri"]), !uri.isEmpty else {
            return nil
        }
        return MCPResourceContent(
            uri: uri,
            mimeType: stringValue(dict["mimeType"]),
            text: stringValue(dict["text"]),
            blobBase64: stringValue(dict["blob"])
        )
    }

    private static func parsePromptDescriptor(_ value: JSONValue) -> MCPPromptDescriptor? {
        guard case .object(let dict) = value,
              let name = stringValue(dict["name"]), !name.isEmpty else {
            return nil
        }
        var args: [MCPPromptArgument] = []
        if case .array(let items) = dict["arguments"] {
            for item in items {
                if case .object(let argDict) = item,
                   let argName = stringValue(argDict["name"]), !argName.isEmpty {
                    args.append(
                        MCPPromptArgument(
                            name: argName,
                            description: stringValue(argDict["description"]),
                            required: boolValue(argDict["required"]) ?? false
                        )
                    )
                }
            }
        }
        return MCPPromptDescriptor(
            name: name,
            title: stringValue(dict["title"]),
            description: stringValue(dict["description"]),
            arguments: args
        )
    }

    private static func parsePromptResult(_ value: JSONValue) throws -> MCPPromptResult {
        guard case .object(let dict) = value else {
            throw MCPError.protocolError("prompts/get response is not a JSON object.")
        }
        var messages: [MCPPromptMessage] = []
        if case .array(let items) = dict["messages"] {
            for item in items {
                guard case .object(let msgDict) = item,
                      let role = stringValue(msgDict["role"]),
                      let contentVal = msgDict["content"],
                      let content = parseContentBlock(contentVal) else {
                    continue
                }
                messages.append(MCPPromptMessage(role: role, content: content))
            }
        }
        return MCPPromptResult(
            description: stringValue(dict["description"]),
            messages: messages
        )
    }

    private static func stringValue(_ value: JSONValue?) -> String? {
        guard case .string(let s) = value else { return nil }
        return s
    }

    private static func boolValue(_ value: JSONValue?) -> Bool? {
        guard case .bool(let b) = value else { return nil }
        return b
    }

    private static func doubleValue(_ value: JSONValue?) -> Double? {
        switch value {
        case .number(let d): return d
        case .integer(let i): return Double(i)
        default: return nil
        }
    }
}

// MARK: - Single-Shot Request Gate

private final class RequestGate: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<JSONValue, Error>?
        var result: Result<JSONValue, Error>?
        var isResumed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func wait(onCancel: @escaping @Sendable () -> Void) async throws -> JSONValue {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<JSONValue, Error>? = lock.withLock { state in
                    if let existing = state.result, !state.isResumed {
                        state.isResumed = true
                        return existing
                    }
                    state.continuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.finish(with: .failure(CancellationError()))
            onCancel()
        }
    }

    func finish(with result: Result<JSONValue, Error>) {
        let cont: CheckedContinuation<JSONValue, Error>? = lock.withLock { state in
            guard !state.isResumed, state.result == nil else { return nil }
            if let existing = state.continuation {
                state.continuation = nil
                state.isResumed = true
                return existing
            }
            state.result = result
            return nil
        }
        cont?.resume(with: result)
    }
}
