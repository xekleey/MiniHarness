import Foundation
import MiniRuntimeSPI

// MARK: - MCP Tool Adapter (Bridges MCP Tools -> AgentTool & ToolExecutionEngine)

/// Bridges an MCP server tool into `AgentTool` so it traverses the exact unified governance pipeline:
/// `ToolLoopDetector` -> `BeforeHooks` -> `PolicyEngine` -> `ApprovalBroker` -> `Concurrency Scheduler`
/// -> `MCPClient.callTool` -> `Redactor` -> `>16KB Offload` -> `AfterHooks`.
public struct MCPToolAdapter: AgentTool, Sendable {
    public let serverID: MCPServerID
    public let serverDisplayName: String
    public let serverSlug: String
    public let remoteToolName: String
    public let descriptor: MCPToolDescriptor
    public let definition: ToolDefinition
    private let client: MCPClient

    public init(
        serverID: MCPServerID,
        serverDisplayName: String,
        serverSlug: String,
        descriptor: MCPToolDescriptor,
        approvalPolicy: MCPApprovalPolicy,
        client: MCPClient
    ) {
        self.serverID = serverID
        self.serverDisplayName = serverDisplayName
        self.serverSlug = serverSlug
        self.remoteToolName = descriptor.name
        self.descriptor = descriptor
        self.client = client

        let wireName = MCPToolNameCodec.encodeWireName(
            serverID: serverID,
            serverSlug: serverSlug,
            remoteToolName: descriptor.name
        )
        let traits = descriptor.resolvedTraits(policy: approvalPolicy)
        let desc = descriptor.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveDescription = desc.isEmpty
            ? "MCP tool '\(descriptor.name)' from server '\(serverDisplayName)'."
            : "[\(serverDisplayName)] \(desc)"

        self.definition = ToolDefinition(
            name: wireName,
            description: effectiveDescription,
            parametersSchema: descriptor.inputSchema,
            concurrencyTrait: traits.concurrency,
            defaultRiskLevel: traits.risk
        )
    }

    public func policySubject(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) throws -> PolicySubject {
        let preview = argumentsJSON.count > 120 ? "\(argumentsJSON.prefix(120))…" : argumentsJSON
        return .toolInvocation(
            toolName: definition.name,
            riskLevel: definition.defaultRiskLevel,
            summary: "\(serverDisplayName) · \(remoteToolName)(\(preview))",
            scopeKey: "mcp:\(serverID.uuidString):\(remoteToolName)",
            targetPaths: [],
            workingDirectory: context.runtimeContext.workingDirectory
        )
    }

    public func execute(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) async throws -> ToolOutputPayload {
        do {
            let result = try await client.callTool(
                name: remoteToolName,
                argumentsJSON: argumentsJSON
            ) { update in
                let message: String
                if let text = update.message, !text.isEmpty {
                    message = text
                } else if let total = update.total, total > 0 {
                    let pct = Int(((update.progress / total) * 100.0).rounded())
                    message = "\(remoteToolName): \(pct)%"
                } else {
                    message = "\(remoteToolName): \(Int(update.progress))"
                }
                await context.emitProgress(.statusMessage(callID: context.callID, message: message))
            }

            return await Self.formatToolResult(
                result,
                callID: context.callID,
                sessionID: context.sessionID,
                fileSystem: context.fileSystem,
                runtime: context.runtime
            )
        } catch let error as MCPError {
            return ToolOutputPayload(
                text: error.localizedDescription,
                isError: true,
                errorCode: error.errorCode
            )
        }
    }

    /// Formats `MCPToolCallResult` into `ToolOutputPayload`, saving binary image/audio/resource blobs
    /// into the runtime's session offload directory when a `SessionFileSystem` is available (never dumping
    /// megabytes of raw base64 into LLM token context).
    public static func formatToolResult(
        _ result: MCPToolCallResult,
        callID: String,
        sessionID: SessionID,
        fileSystem: (any SessionFileSystem)?,
        runtime: (any ExecutionRuntime)? = nil,
        pureChatStorageLayout: WorkspaceStorageLayout? = nil
    ) async -> ToolOutputPayload {
        var parts: [String] = []
        var artifactPaths: [String] = []
        var toolAttachments: [AttachmentDescriptor] = []
        var binaryIndex = 0
        let storagePaths: SessionStoragePaths?
        if let runtime {
            storagePaths = await runtime.sessionStoragePaths(for: sessionID)
        } else if fileSystem != nil {
            storagePaths = .localDefault(for: sessionID)
        } else {
            storagePaths = nil
        }

        for block in result.content {
            switch block {
            case .text(let text):
                if !text.isEmpty {
                    parts.append(text)
                }

            case .image(let base64, let mimeType):
                binaryIndex += 1
                if let persisted = await persistBinaryBlob(
                    base64: base64,
                    mimeType: mimeType,
                    prefix: "image",
                    index: binaryIndex,
                    callID: callID,
                    sessionID: sessionID,
                    storagePaths: storagePaths,
                    fileSystem: fileSystem,
                    pureChatStorageLayout: pureChatStorageLayout
                ) {
                    artifactPaths.append(persisted.logicalPath)
                    let descriptor = AttachmentIngestor.inspect(data: persisted.data, path: persisted.logicalPath)
                    toolAttachments.append(descriptor)
                    parts.append("[Image saved: \(persisted.logicalPath) (\(descriptor.promptMetadataSummary))]")
                } else {
                    let approxBytes = (base64.utf8.count * 3) / 4
                    parts.append("[Image content: \(mimeType), ~\(approxBytes) bytes]")
                }

            case .audio(let base64, let mimeType):
                binaryIndex += 1
                if let persisted = await persistBinaryBlob(
                    base64: base64,
                    mimeType: mimeType,
                    prefix: "audio",
                    index: binaryIndex,
                    callID: callID,
                    sessionID: sessionID,
                    storagePaths: storagePaths,
                    fileSystem: fileSystem,
                    pureChatStorageLayout: pureChatStorageLayout
                ) {
                    artifactPaths.append(persisted.logicalPath)
                    parts.append("[Audio saved: \(persisted.logicalPath) (\(mimeType))]")
                } else {
                    let approxBytes = (base64.utf8.count * 3) / 4
                    parts.append("[Audio content: \(mimeType), ~\(approxBytes) bytes]")
                }

            case .resource(let res):
                if let text = res.text, !text.isEmpty {
                    parts.append("[Resource: \(res.uri)]\n\(text)")
                } else if let blob = res.blobBase64, !blob.isEmpty {
                    binaryIndex += 1
                    let mime = res.mimeType ?? "application/octet-stream"
                    if let persisted = await persistBinaryBlob(
                        base64: blob,
                        mimeType: mime,
                        prefix: "resource",
                        index: binaryIndex,
                        callID: callID,
                        sessionID: sessionID,
                        storagePaths: storagePaths,
                        fileSystem: fileSystem,
                        pureChatStorageLayout: pureChatStorageLayout
                    ) {
                        artifactPaths.append(persisted.logicalPath)
                        let descriptor = AttachmentIngestor.inspect(data: persisted.data, path: persisted.logicalPath)
                        if descriptor.kind == .image || descriptor.kind == .pdf {
                            toolAttachments.append(descriptor)
                        }
                        parts.append("[Resource binary saved: \(persisted.logicalPath) (uri: \(res.uri), \(mime))]")
                    } else {
                        let approxBytes = (blob.utf8.count * 3) / 4
                        parts.append("[Resource binary: \(res.uri) (\(mime), ~\(approxBytes) bytes)]")
                    }
                } else {
                    parts.append("[Resource: \(res.uri)]")
                }

            case .resourceLink(let uri, let name, let title, let description, let mimeType):
                var line = "[Resource Link: \(title ?? name) — \(uri)"
                if let mimeType { line += " (\(mimeType))" }
                line += "]"
                if let description, !description.isEmpty {
                    line += " \(description)"
                }
                parts.append(line)
            }
        }

        if let structured = result.structuredContent,
           let canonical = try? structured.canonicalJSONString() {
            if parts.isEmpty {
                parts.append(canonical)
            } else {
                parts.append("Structured Result:\n\(canonical)")
            }
        }

        let combined = parts.joined(separator: "\n\n")
        return ToolOutputPayload(
            text: combined,
            isError: result.isError,
            errorCode: result.isError ? "mcp_tool_error" : nil,
            artifactPaths: artifactPaths,
            attachments: toolAttachments
        )
    }

    private static func persistBinaryBlob(
        base64: String,
        mimeType: String,
        prefix: String,
        index: Int,
        callID: String,
        sessionID: SessionID,
        storagePaths: SessionStoragePaths?,
        fileSystem: (any SessionFileSystem)?,
        pureChatStorageLayout: WorkspaceStorageLayout?
    ) async -> (logicalPath: String, data: Data)? {
        guard let data = Data(base64Encoded: base64), !data.isEmpty else {
            return nil
        }
        let ext = fileExtension(for: mimeType)
        let safeCallID = callID.map { ($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")) ? $0 : "_" }
        let filename = "mcp_\(String(safeCallID))_\(prefix)_\(index).\(ext)"

        if let fileSystem, let storagePaths {
            let guestPath = storagePaths.offloadPath(filename: filename)
            do {
                try await fileSystem.writeFile(data, at: guestPath, createIntermediateDirectories: true)
                return (guestPath, data)
            } catch {
                return nil
            }
        }

        if let pureChatStorageLayout {
            do {
                let dir = try pureChatStorageLayout.ensurePureChatAttachmentsDirectoryExists(for: sessionID.rawValue)
                let hostURL = dir.appendingPathComponent(filename, isDirectory: false)
                try AtomicFileWriter.write(data, to: hostURL)
                let uri = pureChatStorageLayout.pureChatAttachmentURI(for: sessionID.rawValue, filename: filename)
                return (uri, data)
            } catch {
                return nil
            }
        }

        return nil
    }

    private static func fileExtension(for mimeType: String) -> String {
        switch mimeType.lowercased() {
        case "image/png": return "png"
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/webp": return "webp"
        case "image/gif": return "gif"
        case "image/svg+xml": return "svg"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/wav", "audio/x-wav": return "wav"
        case "audio/ogg": return "ogg"
        case "application/pdf": return "pdf"
        case "application/json": return "json"
        default: return "bin"
        }
    }
}

// MARK: - MCP Resource Meta-Tools (Registered Only When Resource-Capable Servers Are Connected)

public struct MCPListResourcesTool: AgentTool, Sendable {
    public static let toolName = "mcp_list_resources"

    public let definition: ToolDefinition
    private let manager: MCPManager
    private let remoteOnly: Bool

    public init(manager: MCPManager, remoteOnly: Bool = false) {
        self.manager = manager
        self.remoteOnly = remoteOnly
        self.definition = ToolDefinition(
            name: Self.toolName,
            description: "List available MCP resources and URI templates from connected MCP servers.",
            parametersSchema: JSONValue.objectSchema(
                properties: [
                    "server": .object([
                        "type": .string("string"),
                        "description": .string("Optional MCP server slug or display name filter."),
                    ]),
                ],
                required: []
            ),
            concurrencyTrait: .readOnly,
            defaultRiskLevel: .low
        )
    }

    private struct Arguments: Decodable {
        let server: String?
    }

    public func execute(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: Self.toolName)
        let text = await manager.formatAvailableResourcesText(filterServer: args.server, remoteOnly: remoteOnly)
        return ToolOutputPayload(text: text)
    }
}

public struct MCPReadResourceTool: AgentTool, Sendable {
    public static let toolName = "mcp_read_resource"

    public let definition: ToolDefinition
    private let manager: MCPManager
    private let remoteOnly: Bool

    public init(manager: MCPManager, remoteOnly: Bool = false) {
        self.manager = manager
        self.remoteOnly = remoteOnly
        self.definition = ToolDefinition(
            name: Self.toolName,
            description: "Read the contents of a specific MCP resource by server slug and resource URI.",
            parametersSchema: JSONValue.objectSchema(
                properties: [
                    "server": .object([
                        "type": .string("string"),
                        "description": .string("MCP server slug or display name returned by mcp_list_resources."),
                    ]),
                    "uri": .object([
                        "type": .string("string"),
                        "description": .string("Exact resource URI to read."),
                    ]),
                ],
                required: ["server", "uri"]
            ),
            concurrencyTrait: .readOnly,
            defaultRiskLevel: .low
        )
    }

    private struct Arguments: Decodable {
        let server: String
        let uri: String
    }

    public func execute(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: Self.toolName)
        do {
            let contents = try await manager.readResource(
                serverIdentifier: args.server,
                uri: args.uri,
                remoteOnly: remoteOnly
            )
            let formatted = Self.formatContents(contents)
            return ToolOutputPayload(text: formatted)
        } catch let error as MCPError {
            return ToolOutputPayload(text: error.localizedDescription, isError: true, errorCode: error.errorCode)
        }
    }

    public static func formatContents(_ contents: [MCPResourceContent]) -> String {
        guard !contents.isEmpty else { return "(resource returned empty contents)" }
        return contents.map { item in
            var header = "Resource: \(item.uri)"
            if let mime = item.mimeType { header += " (\(mime))" }
            if let text = item.text {
                return "\(header)\n\n\(text)"
            }
            if let blob = item.blobBase64 {
                let approxBytes = (blob.utf8.count * 3) / 4
                return "\(header)\n\n[Binary payload: ~\(approxBytes) bytes]"
            }
            return header
        }.joined(separator: "\n\n---\n\n")
    }
}

// MARK: - Remote MCP Tool Executor for Pure Chat (Zero ExecutionRuntime Coupling)

/// Pure-Swift remote MCP tool executor dedicated to `PureChatEngine`.
///
/// Architectural guarantees:
/// - Exposes ONLY remote MCP servers (`.streamableHTTP` / `.legacySSE`) with `scope == .workspaceAndPureChat`.
/// - Zero dependency on `ExecutionRuntime`, `SessionFileSystem`, `FileEditGuard`, `PlanStore`, or `BackgroundProcessRegistry`.
/// - Still traverses `ToolLoopDetector`, `PolicyEngine`, and `Redactor` with zero bypasses.
public actor RemoteMCPToolExecutor: PureChatToolExecutor {
    public static let maxInlineOutputBytes = 16_384

    private let manager: MCPManager
    private let policyEngine: PolicyEngine
    private let loopDetector: ToolLoopDetector
    private let redactor: Redactor?

    public init(
        manager: MCPManager,
        policyEngine: PolicyEngine,
        loopDetector: ToolLoopDetector,
        redactor: Redactor? = nil
    ) {
        self.manager = manager
        self.policyEngine = policyEngine
        self.loopDetector = loopDetector
        self.redactor = redactor
    }

    public func availableToolDefinitions() async -> [ToolDefinition] {
        await manager.pureChatToolDefinitions()
    }

    public func execute(
        calls: [ToolCallRecord],
        chatID: PureChatID,
        turnID: UUID,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void
    ) async throws -> [ToolResultRecord] {
        let batchResult = await executeWithClosure(
            calls: calls,
            chatID: chatID,
            turnID: turnID,
            emitProgress: emitProgress
        )
        switch batchResult.termination {
        case .completed:
            return batchResult.outcomes.map(\.result)
        case .cancelled:
            throw CancellationError()
        case .failed(let error):
            throw error
        }
    }

    public func executeWithClosure(
        calls: [ToolCallRecord],
        chatID: PureChatID,
        turnID: UUID,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void,
        onToolStateChanged: (@Sendable (String, ToolExecutionState) async -> Void)? = nil
    ) async -> ToolBatchExecutionResult {
        var outcomes: [ToolExecutionOutcome] = []
        outcomes.reserveCapacity(calls.count)
        var termination: ToolBatchTermination = .completed

        for call in calls {
            if Task.isCancelled {
                termination = .cancelled
                break
            }
            do {
                await onToolStateChanged?(call.callID, .running)
                let record = try await executeSingle(
                    call,
                    chatID: chatID,
                    turnID: turnID,
                    emitProgress: emitProgress
                )
                let outcome = ToolExecutionOutcome(result: record)
                outcomes.append(outcome)
                await onToolStateChanged?(call.callID, .completed(record))
            } catch is CancellationError {
                termination = .cancelled
                break
            } catch {
                termination = .failed(error)
                break
            }
        }

        if outcomes.count < calls.count {
            let isCancelled: Bool
            if case .cancelled = termination { isCancelled = true } else { isCancelled = false }
            for remainingCall in calls[outcomes.count...] {
                outcomes.append(
                    ToolExecutionOutcome(
                        result: ToolResultRecord(
                            callID: remainingCall.callID,
                            toolName: remainingCall.toolName,
                            output: isCancelled ? "[Cancelled by user]" : "[Aborted due to turn error]",
                            isError: !isCancelled,
                            errorCode: isCancelled ? "tool_cancelled" : "tool_aborted",
                            offloadedPath: nil,
                            durationMilliseconds: 0
                        )
                    )
                )
            }
        }

        return ToolBatchExecutionResult(outcomes: outcomes, termination: termination)
    }

    private func executeSingle(
        _ call: ToolCallRecord,
        chatID: PureChatID,
        turnID: UUID,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void
    ) async throws -> ToolResultRecord {
        let clock = ContinuousClock()
        let start = clock.now
        let sessionID = SessionID(chatID.rawValue)

        await emitProgress(.started(callID: call.callID, toolName: call.toolName))

        func finish(
            output: String,
            isError: Bool,
            errorCode: String?,
            attachments: [AttachmentDescriptor] = []
        ) async -> ToolResultRecord {
            let scrubbed = truncateIfNeeded(redactor?.redact(output) ?? output)
            let elapsed = clock.now - start
            let ms = Int64(elapsed.components.seconds) * 1_000
                + Int64(elapsed.components.attoseconds / 1_000_000_000_000_000)
            await emitProgress(.finished(callID: call.callID, toolName: call.toolName, isError: isError))
            return ToolResultRecord(
                callID: call.callID,
                toolName: call.toolName,
                output: scrubbed,
                isError: isError,
                errorCode: errorCode,
                offloadedPath: nil,
                durationMilliseconds: max(0, ms),
                attachments: attachments
            )
        }

        // 1. Lookup tool strictly in remote Pure-Chat-eligible set.
        guard let binding = await manager.resolvePureChatToolBinding(wireName: call.toolName) else {
            let verdict = await loopDetector.evaluateBeforeCall(
                sessionID: sessionID,
                toolName: call.toolName,
                argumentsJSON: call.argumentsJSON,
                isUnknownTool: true
            )
            if case .circuitBreaker(let msg) = verdict {
                throw FatalTurnError(code: "loop_circuit_breaker", message: msg)
            }
            let msg = "Error [unknown_tool]: Remote MCP tool '\(call.toolName)' is not available in this chat."
            let post = await loopDetector.recordAfterCall(
                sessionID: sessionID,
                toolName: call.toolName,
                argumentsJSON: call.argumentsJSON,
                output: msg,
                isError: true,
                errorCode: "unknown_tool",
                isUnknownTool: true
            )
            if case .circuitBreaker(let breakerMsg) = post {
                throw FatalTurnError(code: "loop_circuit_breaker", message: breakerMsg)
            }
            return await finish(output: msg, isError: true, errorCode: "unknown_tool")
        }

        // 2. Pre-call loop detection.
        var warningPrefix: String?
        let preVerdict = await loopDetector.evaluateBeforeCall(
            sessionID: sessionID,
            toolName: call.toolName,
            argumentsJSON: call.argumentsJSON,
            isUnknownTool: false
        )
        switch preVerdict {
        case .allow:
            break
        case .warning(let msg, _):
            warningPrefix = msg
        case .critical(let msg, _):
            return await finish(output: "Error [loop_signature_frozen]: \(msg)", isError: true, errorCode: "loop_signature_frozen")
        case .circuitBreaker(let msg):
            throw FatalTurnError(code: "loop_circuit_breaker", message: msg)
        }

        // 3. PolicyEngine guardrail check.
        let subject = PolicySubject.toolInvocation(
            toolName: call.toolName,
            riskLevel: binding.definition.defaultRiskLevel,
            summary: binding.policySummary(argumentsJSON: call.argumentsJSON),
            scopeKey: binding.scopeKey,
            targetPaths: [],
            workingDirectory: "/"
        )
        let decision = await policyEngine.evaluate(
            subject,
            sessionID: sessionID,
            workspaceBinding: .shared(workspaceID: nil)
        )
        switch decision {
        case .allow:
            break
        case .deny(_, let reason, _):
            return await finish(output: "Error [policy_denied]: \(reason)", isError: true, errorCode: "policy_denied")
        }

        // 4. Execute remote MCP call (or remote resource meta-tool).
        let payload = try await binding.execute(
            callID: call.callID,
            sessionID: sessionID,
            argumentsJSON: call.argumentsJSON,
            emitProgress: emitProgress
        )

        var text = payload.text
        if let warningPrefix {
            text = "[Loop Warning] \(warningPrefix)\n\n\(text)"
        }

        let record = await finish(
            output: text,
            isError: payload.isError,
            errorCode: payload.errorCode,
            attachments: payload.attachments
        )
        let postVerdict = await loopDetector.recordAfterCall(
            sessionID: sessionID,
            toolName: call.toolName,
            argumentsJSON: call.argumentsJSON,
            output: record.output,
            isError: record.isError,
            errorCode: record.errorCode,
            isUnknownTool: false
        )
        if case .circuitBreaker(let msg) = postVerdict {
            throw FatalTurnError(code: "loop_circuit_breaker", message: msg)
        }
        return record
    }

    private func truncateIfNeeded(_ text: String) -> String {
        guard text.utf8.count > Self.maxInlineOutputBytes else { return text }
        let head = String(decoding: text.utf8.prefix(6_144), as: UTF8.self)
        let tail = String(decoding: text.utf8.suffix(4_096), as: UTF8.self)
        return "\(head)\n\n… [Truncated \(text.utf8.count) bytes to \(Self.maxInlineOutputBytes) byte Pure Chat limit] …\n\n\(tail)"
    }
}

/// Internal executable binding returned by `MCPManager` for Pure Chat remote MCP tool calls.
public struct RemoteMCPToolBinding: Sendable {
    public let definition: ToolDefinition
    public let scopeKey: String
    private let summaryBuilder: @Sendable (String) -> String
    private let executor: @Sendable (String, SessionID, String, @escaping @Sendable (ToolProgressEvent) async -> Void) async throws -> ToolOutputPayload

    public init(
        definition: ToolDefinition,
        scopeKey: String,
        summaryBuilder: @escaping @Sendable (String) -> String,
        executor: @escaping @Sendable (String, SessionID, String, @escaping @Sendable (ToolProgressEvent) async -> Void) async throws -> ToolOutputPayload
    ) {
        self.definition = definition
        self.scopeKey = scopeKey
        self.summaryBuilder = summaryBuilder
        self.executor = executor
    }

    public func policySummary(argumentsJSON: String) -> String {
        summaryBuilder(argumentsJSON)
    }

    public func execute(
        callID: String,
        sessionID: SessionID,
        argumentsJSON: String,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void
    ) async throws -> ToolOutputPayload {
        try await executor(callID, sessionID, argumentsJSON, emitProgress)
    }
}
