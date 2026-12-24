import Foundation
import MiniRuntimeSPI

/// Bidirectional newline-delimited JSON-RPC 2.0 client over any `RunningExecution` stdio stream.
/// Works identically over any `ExecutionRuntime` (local Linux or remote SSH).
public actor ACPStdioClient {
    public typealias UpdateHandler = @Sendable (ACPSessionUpdate) async -> Void
    public typealias PermissionHandler = @Sendable (ACPPermissionRequest) async -> String?
    public typealias DisconnectHandler = @Sendable (Error?) async -> Void

    private static let maxLineBytes = 16 * 1024 * 1024
    private static let bufferCompactThreshold = 64 * 1024

    private enum InboundDispatch: Sendable {
        case update(ACPSessionUpdate)
        case response(id: Int64, result: Result<JSONValue, Error>)
    }

    private let execution: any RunningExecution
    private let redactor: Redactor?
    private let onUpdate: UpdateHandler
    private let onPermissionRequest: PermissionHandler
    private let onDisconnect: DisconnectHandler?

    private var nextRequestID: Int64 = 1
    private var pendingResponses: [Int64: CheckedContinuation<JSONValue, Error>] = [:]
    private var readerTask: Task<Void, Never>?
    private var dispatchTask: Task<Void, Never>?
    private var dispatchContinuation: AsyncStream<InboundDispatch>.Continuation?
    private var stderrTail: String = ""
    private var isClosed: Bool = false

    public init(
        execution: any RunningExecution,
        redactor: Redactor? = nil,
        onUpdate: @escaping UpdateHandler,
        onPermissionRequest: @escaping PermissionHandler,
        onDisconnect: DisconnectHandler? = nil
    ) {
        self.execution = execution
        self.redactor = redactor
        self.onUpdate = onUpdate
        self.onPermissionRequest = onPermissionRequest
        self.onDisconnect = onDisconnect
    }

    deinit {
        readerTask?.cancel()
        dispatchTask?.cancel()
        dispatchContinuation?.finish()
        if !isClosed {
            let exec = execution
            Task {
                await exec.closeStdin()
                await exec.terminate(gracePeriod: .milliseconds(200))
            }
        }
    }

    public func start() {
        guard readerTask == nil else { return }

        var captured: AsyncStream<InboundDispatch>.Continuation!
        let dispatchStream = AsyncStream<InboundDispatch>(bufferingPolicy: .unbounded) { cont in
            captured = cont
        }
        self.dispatchContinuation = captured
        let updateHandler = self.onUpdate
        self.dispatchTask = Task { [weak self] in
            for await item in dispatchStream {
                if Task.isCancelled { break }
                switch item {
                case .update(let update):
                    await updateHandler(update)
                case .response(let id, let result):
                    await self?.completePending(id: id, with: result)
                }
            }
        }

        let events = execution.events
        readerTask = Task { [weak self] in
            await self?.runReadLoop(events: events)
        }
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        readerTask?.cancel()
        readerTask = nil
        dispatchContinuation?.finish()
        dispatchContinuation = nil
        dispatchTask?.cancel()
        dispatchTask = nil
        await execution.closeStdin()
        await execution.terminate(gracePeriod: .milliseconds(250))
        failAllPending(with: ACPError.transportClosed)
    }

    // MARK: - Outbound JSON-RPC Requests & Notifications

    public func sendRequest(
        method: String,
        params: JSONValue,
        timeout: Duration? = nil
    ) async throws -> JSONValue {
        guard !isClosed else {
            throw ACPError.transportClosed
        }
        try Task.checkCancellation()

        let id = nextRequestID
        nextRequestID += 1

        let envelope: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": .integer(id),
            "method": .string(method),
            "params": params,
        ])
        let lineData = try Self.encodeJSONLine(envelope)

        // Write sequentially on the actor BEFORE suspending so writes are strictly ordered
        // and an already-cancelled caller never emits frames onto stdin.
        try await writeLine(lineData)
        guard !isClosed else {
            throw ACPError.transportClosed
        }
        try Task.checkCancellation()

        var timeoutTask: Task<Void, Never>?
        if let timeout {
            let seconds = max(1, Int(timeout.components.seconds))
            timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: timeout)
                    await self?.failPending(id: id, with: ACPError.requestTimedOut(method: method, seconds: seconds))
                } catch {}
            }
        }
        defer { timeoutTask?.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if isClosed {
                    continuation.resume(throwing: ACPError.transportClosed)
                } else {
                    pendingResponses[id] = continuation
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failPending(id: id, with: CancellationError())
            }
        }
    }

    public func sendNotification(method: String, params: JSONValue) async throws {
        guard !isClosed else {
            throw ACPError.transportClosed
        }
        let envelope: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string(method),
            "params": params,
        ])
        let lineData = try Self.encodeJSONLine(envelope)
        try await writeLine(lineData)
    }

    private func writeLine(_ data: Data) async throws {
        guard !isClosed else {
            throw ACPError.transportClosed
        }
        try await execution.sendStdin(data)
    }

    // MARK: - Inbound Read Loop

    private func runReadLoop(events: AsyncThrowingStream<ExecEvent, Error>) async {
        var stdoutBuffer = Data()
        var readOffset = 0
        var stderrDecoder = IncrementalUTF8Decoder()
        var exitCode: Int32 = 0
        var sawExit = false

        do {
            for try await event in events {
                if Task.isCancelled { break }
                switch event {
                case .output(let stream, let data):
                    switch stream {
                    case .stdout:
                        stdoutBuffer.append(data)
                        while true {
                            let searchStart = stdoutBuffer.index(stdoutBuffer.startIndex, offsetBy: readOffset)
                            let unreadCount = stdoutBuffer.count - readOffset
                            if unreadCount > Self.maxLineBytes {
                                throw ACPError.protocolError(
                                    code: -32700,
                                    message: "ACP stdout line exceeded maximum size (\(Self.maxLineBytes) bytes)."
                                )
                            }
                            guard let newlineIndex = stdoutBuffer[searchStart...].firstIndex(of: 0x0A) else {
                                break
                            }
                            let lineData = Data(stdoutBuffer[searchStart..<newlineIndex])
                            readOffset = stdoutBuffer.distance(from: stdoutBuffer.startIndex, to: newlineIndex) + 1
                            handleStdoutLine(lineData)
                        }
                        if readOffset == stdoutBuffer.count {
                            stdoutBuffer.removeAll(keepingCapacity: true)
                            readOffset = 0
                        } else if readOffset >= Self.bufferCompactThreshold {
                            let startIdx = stdoutBuffer.index(stdoutBuffer.startIndex, offsetBy: readOffset)
                            stdoutBuffer = Data(stdoutBuffer[startIdx...])
                            readOffset = 0
                        }
                    case .stderr:
                        let chunk = stderrDecoder.decode(data)
                        if !chunk.isEmpty {
                            appendStderrTail(chunk)
                        }
                    }
                case .exited(let code, _):
                    exitCode = code
                    sawExit = true
                }
            }
        } catch {
            if !isClosed {
                isClosed = true
                dispatchContinuation?.finish()
                failAllPending(with: error)
                if let onDisconnect {
                    Task { await onDisconnect(error) }
                }
            }
            return
        }

        if readOffset < stdoutBuffer.count {
            let startIdx = stdoutBuffer.index(stdoutBuffer.startIndex, offsetBy: readOffset)
            let trailing = Data(stdoutBuffer[startIdx...])
            handleStdoutLine(trailing)
            stdoutBuffer.removeAll()
        }
        let remainingErr = stderrDecoder.finish()
        if !remainingErr.isEmpty {
            appendStderrTail(remainingErr)
        }

        if !isClosed {
            isClosed = true
            dispatchContinuation?.finish()
            let err: Error = sawExit
                ? ACPError.processExitedPrematurely(
                    exitCode: exitCode,
                    stderr: redactor?.redact(stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)) ?? stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                : ACPError.transportClosed
            failAllPending(with: err)
            if let onDisconnect {
                Task { await onDisconnect(err) }
            }
        }
    }

    private func appendStderrTail(_ text: String) {
        stderrTail.append(text)
        if stderrTail.count > 4096 {
            stderrTail = String(stderrTail.suffix(4096))
        }
    }

    private func handleStdoutLine(_ rawLine: Data) {
        guard let trimmed = String(data: rawLine, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return
        }
        guard let cleanData = trimmed.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: cleanData),
              case .object(let obj) = decoded else {
            // Capture non-JSON stdout startup/error lines into diagnostic tail.
            appendStderrTail("[stdout] \(trimmed)\n")
            return
        }

        // Case 1: Response to our outbound request (has non-null `id` and no `method`).
        // Route through the same FIFO dispatch stream as `session/update` so all preceding updates
        // are guaranteed to be applied before `sendRequest` resumes.
        if obj["method"] == nil,
           let rawID = obj["id"],
           rawID != .null,
           let numericID = Self.extractIntID(rawID) {
            let result: Result<JSONValue, Error>
            if case .object(let errObj) = obj["error"] {
                let code = Self.extractInt(errObj["code"]) ?? -32000
                let message = Self.extractString(errObj["message"]) ?? "Unknown JSON-RPC error"
                result = .failure(ACPError.protocolError(code: code, message: redactor?.redact(message) ?? message))
            } else {
                result = .success(obj["result"] ?? .null)
            }
            dispatchContinuation?.yield(.response(id: numericID, result: result))
            return
        }

        // Case 2: Inbound notification or server->client request (has `method`).
        guard let method = Self.extractString(obj["method"]) else { return }
        let params = obj["params"] ?? .null
        let nonNullRequestID: JSONValue? = {
            guard let rawID = obj["id"], rawID != .null else { return nil }
            return rawID
        }()

        if method == "session/update" {
            let parsed = Self.parseSessionUpdate(params: params)
            dispatchContinuation?.yield(.update(parsed))
            return
        }

        if method == "session/request_permission", let requestID = nonNullRequestID {
            let request = Self.parsePermissionRequest(params: params)
            let permissionHandler = self.onPermissionRequest
            Task { [weak self] in
                let chosenOptionID = await permissionHandler(request)
                let responseEnvelope: JSONValue
                if let chosenOptionID {
                    responseEnvelope = .object([
                        "jsonrpc": .string("2.0"),
                        "id": requestID,
                        "result": .object([
                            "outcome": .object([
                                "outcome": .string("selected"),
                                "optionId": .string(chosenOptionID),
                            ]),
                        ]),
                    ])
                } else {
                    responseEnvelope = .object([
                        "jsonrpc": .string("2.0"),
                        "id": requestID,
                        "result": .object([
                            "outcome": .object([
                                "outcome": .string("cancelled"),
                            ]),
                        ]),
                    ])
                }
                if let line = try? Self.encodeJSONLine(responseEnvelope) {
                    try? await self?.writeLine(line)
                }
            }
            return
        }

        // For any unrecognized inbound server->client request with a non-null id, reply -32601.
        if let requestID = nonNullRequestID {
            let errorResponse: JSONValue = .object([
                "jsonrpc": .string("2.0"),
                "id": requestID,
                "error": .object([
                    "code": .integer(-32601),
                    "message": .string("Client method '\(method)' is not supported."),
                ]),
            ])
            Task { [weak self] in
                if let line = try? Self.encodeJSONLine(errorResponse) {
                    try? await self?.writeLine(line)
                }
            }
        }
    }

    private func completePending(id: Int64, with result: Result<JSONValue, Error>) {
        if let continuation = pendingResponses.removeValue(forKey: id) {
            continuation.resume(with: result)
        }
    }

    private func failPending(id: Int64, with error: Error) {
        if let continuation = pendingResponses.removeValue(forKey: id) {
            continuation.resume(throwing: error)
        }
    }

    private func failAllPending(with error: Error) {
        let all = pendingResponses
        pendingResponses.removeAll()
        for (_, continuation) in all {
            continuation.resume(throwing: error)
        }
    }

    // MARK: - ACP JSON Parsing Helpers

    internal static func encodeJSONLine(_ value: JSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    public static func parseSessionUpdate(params: JSONValue) -> ACPSessionUpdate {
        guard case .object(let root) = params else {
            return .unknown(kind: "non_object")
        }
        let updateObj: [String: JSONValue]
        if case .object(let nested) = root["update"] {
            updateObj = nested
        } else {
            updateObj = root
        }

        let kind = extractString(updateObj["sessionUpdate"])
            ?? extractString(updateObj["type"])
            ?? "unknown"

        switch kind {
        case "agent_message_chunk":
            return .agentMessageChunk(text: extractContentText(from: updateObj["content"]) ?? "")

        case "agent_thought_chunk":
            return .agentThoughtChunk(text: extractContentText(from: updateObj["content"]) ?? "")

        case "tool_call":
            let id = extractString(updateObj["toolCallId"]) ?? UUID().uuidString
            let title = extractString(updateObj["title"]) ?? extractString(updateObj["kind"]) ?? "tool"
            let toolKind = extractString(updateObj["kind"])
            let status = extractString(updateObj["status"]).flatMap(ACPToolCallStatus.init(rawValue:)) ?? .pending
            let rawInput = stringifyJSON(updateObj["rawInput"])
            let rawOutput = extractToolOutputText(from: updateObj)
            return .toolCall(
                ACPToolCallSnapshot(
                    toolCallId: id,
                    title: title,
                    kind: toolKind,
                    status: status,
                    rawInputJSON: rawInput,
                    rawOutputText: rawOutput
                )
            )

        case "tool_call_update":
            let id = extractString(updateObj["toolCallId"]) ?? UUID().uuidString
            let title = extractString(updateObj["title"])
            let status = extractString(updateObj["status"]).flatMap(ACPToolCallStatus.init(rawValue:))
            let rawInput = stringifyJSON(updateObj["rawInput"])
            let rawOutput = extractToolOutputText(from: updateObj)
            return .toolCallUpdate(
                toolCallId: id,
                title: title,
                status: status,
                rawInputJSON: rawInput,
                rawOutputText: rawOutput
            )

        case "plan":
            var entries: [ACPPlanEntry] = []
            if case .array(let arr) = updateObj["entries"] {
                for (index, item) in arr.enumerated() {
                    if case .object(let itemObj) = item {
                        let entryID = extractString(itemObj["id"]) ?? "step-\(index + 1)"
                        let content = extractString(itemObj["content"]) ?? extractString(itemObj["title"]) ?? ""
                        let status = extractString(itemObj["status"]) ?? "pending"
                        if !content.isEmpty {
                            entries.append(ACPPlanEntry(id: entryID, content: content, status: status))
                        }
                    }
                }
            }
            return .plan(entries: entries)

        case "usage_update":
            let used = extractInt(updateObj["used"]) ?? 0
            let size = extractInt(updateObj["size"]) ?? 0
            var costAmount: Double?
            var costCurrency: String?
            if case .object(let costObj) = updateObj["cost"] {
                costAmount = extractDouble(costObj["amount"])
                costCurrency = extractString(costObj["currency"])
            } else if let bareCost = extractDouble(updateObj["cost"]) {
                costAmount = bareCost
            }
            return .usageUpdate(
                ACPContextUsage(
                    usedTokens: used,
                    windowTokens: size,
                    costAmount: costAmount,
                    costCurrency: costCurrency
                )
            )

        case "config_option_update", "config_options_update":
            let parsed = parseConfigOptions(from: updateObj["configOptions"])
            return .configOptionsUpdate(parsed)

        case "current_mode_update":
            if let modeID = extractString(updateObj["currentModeId"]) ?? extractString(updateObj["modeId"]) {
                return .currentModeUpdate(modeID: modeID)
            }
            return .unknown(kind: kind)

        case "available_commands_update":
            let commands = parseAvailableCommands(from: updateObj["availableCommands"])
            return .availableCommandsUpdate(commands)

        case "session_info_update":
            let title = extractString(updateObj["title"])
            return .sessionInfoUpdate(title: title)

        default:
            return .unknown(kind: kind)
        }
    }

    /// Parses `session/new` or `session/load` result payloads, normalizing standard `configOptions`
    /// and legacy top-level `models` / `modes` into a single unified `[ACPSessionConfigOption]`.
    public static func parseSessionSetupResult(_ value: JSONValue) -> ACPSessionSetupResult {
        guard case .object(let obj) = value else {
            return ACPSessionSetupResult()
        }
        let sessionID = extractString(obj["sessionId"])
        var options = parseConfigOptions(from: obj["configOptions"])

        // Wire-edge normalization: synthesize unified select options if an older ACP CLI
        // still exposes top-level `models` / `modes` without equivalent `configOptions`.
        let hasModelOption = options.contains { $0.category == .model || $0.id.lowercased() == "model" }
        if !hasModelOption, let legacyModel = parseLegacyModelsOption(from: obj["models"]) {
            options.insert(legacyModel, at: 0)
        }
        let hasModeOption = options.contains { $0.category == .mode || $0.id.lowercased() == "mode" }
        if !hasModeOption, let legacyMode = parseLegacyModesOption(from: obj["modes"]) {
            options.append(legacyMode)
        }

        let commands: [ACPAvailableCommand]?
        if let rawCommands = obj["availableCommands"] {
            commands = parseAvailableCommands(from: rawCommands)
        } else {
            commands = nil
        }
        return ACPSessionSetupResult(
            sessionID: sessionID,
            configOptions: options,
            availableCommands: commands
        )
    }

    public static func parseConfigOptions(from value: JSONValue?) -> [ACPSessionConfigOption] {
        guard case .array(let arr) = value else { return [] }
        var result: [ACPSessionConfigOption] = []
        for item in arr {
            guard case .object(let optObj) = item,
                  let id = extractString(optObj["id"]), !id.isEmpty else {
                continue
            }
            let name = extractString(optObj["name"]) ?? id
            let description = extractString(optObj["description"])
            let categoryRaw = extractString(optObj["category"]) ?? id
            let category = ACPConfigOptionCategory(rawCategory: categoryRaw)
            let typeRaw = extractString(optObj["type"]) ?? "select"

            switch typeRaw.lowercased() {
            case "boolean", "bool":
                let current = extractBool(optObj["currentValue"]) ?? false
                result.append(
                    ACPSessionConfigOption(
                        id: id,
                        name: name,
                        description: description,
                        category: category,
                        kind: .boolean(currentValue: current),
                        mutationMethod: .setConfigOption
                    )
                )
            default:
                let current = extractString(optObj["currentValue"]) ?? ""
                let groups = parseSelectGroups(from: optObj["options"])
                result.append(
                    ACPSessionConfigOption(
                        id: id,
                        name: name,
                        description: description,
                        category: category,
                        kind: .select(currentValue: current, groups: groups),
                        mutationMethod: .setConfigOption
                    )
                )
            }
        }
        return result
    }

    public static func parseAvailableCommands(from value: JSONValue?) -> [ACPAvailableCommand] {
        guard case .array(let arr) = value else { return [] }
        var commands: [ACPAvailableCommand] = []
        for item in arr {
            guard case .object(let obj) = item,
                  let rawName = extractString(obj["name"]) else {
                continue
            }
            let normalizedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !normalizedName.isEmpty else { continue }
            let description = extractString(obj["description"]) ?? ""
            var inputHint: String?
            if case .object(let inputObj) = obj["input"] {
                inputHint = extractString(inputObj["hint"])
            }
            commands.append(
                ACPAvailableCommand(
                    name: normalizedName,
                    description: description,
                    inputHint: inputHint
                )
            )
        }
        return commands
    }

    public static func parsePromptResponse(_ value: JSONValue) -> ACPPromptResponse {
        guard case .object(let obj) = value else {
            return ACPPromptResponse(stopReason: .endTurn, usage: nil)
        }
        let stopReason = extractString(obj["stopReason"]).flatMap(ACPStopReason.init(rawValue:)) ?? .endTurn
        var usage: TokenUsage?
        if case .object(let usageObj) = obj["usage"] {
            let inputTokens = extractInt(usageObj["inputTokens"]) ?? 0
            let outputTokens = extractInt(usageObj["outputTokens"]) ?? 0
            let cachedRead = extractInt(usageObj["cachedReadTokens"])
                ?? extractInt(usageObj["cachedInputTokens"])
                ?? 0
            if inputTokens > 0 || outputTokens > 0 || cachedRead > 0 {
                usage = TokenUsage(
                    inputTokens: max(0, inputTokens),
                    outputTokens: max(0, outputTokens),
                    cachedInputTokens: max(0, cachedRead)
                )
            }
        }
        return ACPPromptResponse(stopReason: stopReason, usage: usage)
    }

    private static func parseSelectGroups(from value: JSONValue?) -> [ACPConfigSelectGroup] {
        guard case .array(let arr) = value else { return [] }
        var flatChoices: [ACPConfigSelectChoice] = []
        var grouped: [ACPConfigSelectGroup] = []

        for item in arr {
            guard case .object(let itemObj) = item else { continue }
            if case .array(let subOptions) = itemObj["options"] {
                let groupID = extractString(itemObj["group"])
                    ?? extractString(itemObj["id"])
                    ?? extractString(itemObj["name"])
                    ?? "group-\(grouped.count)"
                let groupName = extractString(itemObj["name"])
                let choices = subOptions.compactMap(parseSelectChoice)
                if !choices.isEmpty {
                    grouped.append(ACPConfigSelectGroup(id: groupID, name: groupName, options: choices))
                }
            } else if let choice = parseSelectChoice(item) {
                flatChoices.append(choice)
            }
        }

        if !flatChoices.isEmpty {
            grouped.insert(ACPConfigSelectGroup(id: "default", name: nil, options: flatChoices), at: 0)
        }
        return grouped
    }

    private static func parseSelectChoice(_ value: JSONValue) -> ACPConfigSelectChoice? {
        guard case .object(let obj) = value,
              let choiceValue = extractString(obj["value"]), !choiceValue.isEmpty else {
            return nil
        }
        let name = extractString(obj["name"]) ?? choiceValue
        let description = extractString(obj["description"])
        return ACPConfigSelectChoice(value: choiceValue, name: name, description: description)
    }

    private static func parseLegacyModelsOption(from value: JSONValue?) -> ACPSessionConfigOption? {
        guard case .object(let obj) = value,
              case .array(let available) = obj["availableModels"] else {
            return nil
        }
        let choices: [ACPConfigSelectChoice] = available.compactMap { item in
            guard case .object(let m) = item,
                  let modelID = extractString(m["modelId"]) ?? extractString(m["id"]),
                  !modelID.isEmpty else {
                return nil
            }
            let name = extractString(m["name"]) ?? modelID
            let description = extractString(m["description"])
            return ACPConfigSelectChoice(value: modelID, name: name, description: description)
        }
        guard !choices.isEmpty else { return nil }
        let current = extractString(obj["currentModelId"]) ?? choices.first?.value ?? ""
        return ACPSessionConfigOption(
            id: "model",
            name: "Model",
            description: nil,
            category: .model,
            kind: .select(
                currentValue: current,
                groups: [ACPConfigSelectGroup(id: "default", name: nil, options: choices)]
            ),
            mutationMethod: .legacySetModel
        )
    }

    private static func parseLegacyModesOption(from value: JSONValue?) -> ACPSessionConfigOption? {
        guard case .object(let obj) = value,
              case .array(let available) = obj["availableModes"] else {
            return nil
        }
        let choices: [ACPConfigSelectChoice] = available.compactMap { item in
            guard case .object(let m) = item,
                  let modeID = extractString(m["id"]),
                  !modeID.isEmpty else {
                return nil
            }
            let name = extractString(m["name"]) ?? modeID
            let description = extractString(m["description"])
            return ACPConfigSelectChoice(value: modeID, name: name, description: description)
        }
        guard !choices.isEmpty else { return nil }
        let current = extractString(obj["currentModeId"]) ?? choices.first?.value ?? ""
        return ACPSessionConfigOption(
            id: "mode",
            name: "Mode",
            description: nil,
            category: .mode,
            kind: .select(
                currentValue: current,
                groups: [ACPConfigSelectGroup(id: "default", name: nil, options: choices)]
            ),
            mutationMethod: .legacySetMode
        )
    }

    internal static func parsePermissionRequest(params: JSONValue) -> ACPPermissionRequest {
        guard case .object(let root) = params else {
            return ACPPermissionRequest(sessionId: "", toolCallTitle: nil, options: [])
        }
        let sessionId = extractString(root["sessionId"]) ?? ""
        var title: String?
        if case .object(let tc) = root["toolCall"] {
            title = extractString(tc["title"])
        }
        var options: [ACPPermissionOption] = []
        if case .array(let arr) = root["options"] {
            for item in arr {
                if case .object(let opt) = item,
                   let optionId = extractString(opt["optionId"]) {
                    let name = extractString(opt["name"]) ?? optionId
                    let kind = extractString(opt["kind"]) ?? "allow_once"
                    options.append(ACPPermissionOption(optionId: optionId, name: name, kind: kind))
                }
            }
        }
        return ACPPermissionRequest(sessionId: sessionId, toolCallTitle: title, options: options)
    }

    private static func extractContentText(from value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let s):
            return s
        case .object(let obj):
            if let text = extractString(obj["text"]) {
                return text
            }
            if let nested = obj["content"] {
                return extractContentText(from: nested)
            }
            return nil
        case .array(let arr):
            let parts = arr.compactMap { extractContentText(from: $0) }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        default:
            return nil
        }
    }

    private static func extractToolOutputText(from updateObj: [String: JSONValue]) -> String? {
        if let contentText = extractContentText(from: updateObj["content"]), !contentText.isEmpty {
            return contentText
        }
        if let rawOutput = updateObj["rawOutput"] {
            if case .string(let s) = rawOutput {
                return s
            }
            return stringifyJSON(rawOutput)
        }
        return nil
    }

    private static func stringifyJSON(_ value: JSONValue?) -> String? {
        guard let value, value != .null else { return nil }
        return try? value.canonicalJSONString()
    }

    internal static func extractString(_ value: JSONValue?) -> String? {
        guard case .string(let s) = value else { return nil }
        return s
    }

    internal static func extractInt(_ value: JSONValue?) -> Int? {
        switch value {
        case .integer(let i): return Int(i)
        case .number(let d): return Int(d)
        default: return nil
        }
    }

    internal static func extractDouble(_ value: JSONValue?) -> Double? {
        switch value {
        case .number(let d): return d
        case .integer(let i): return Double(i)
        default: return nil
        }
    }

    internal static func extractBool(_ value: JSONValue?) -> Bool? {
        guard case .bool(let flag) = value else { return nil }
        return flag
    }

    private static func extractIntID(_ value: JSONValue) -> Int64? {
        switch value {
        case .integer(let i): return i
        case .number(let d): return Int64(d)
        case .string(let s): return Int64(s)
        default: return nil
        }
    }
}
