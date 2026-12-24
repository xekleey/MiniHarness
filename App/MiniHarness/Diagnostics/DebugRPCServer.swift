#if DEBUG
import Darwin
import Dispatch
import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import os
import Security

// MARK: - Debug RPC Errors & Data Source

enum DebugRPCServerError: Error, Sendable, Equatable, LocalizedError {
    case alreadyRunning
    case invalidToken
    case socketCreationFailed(errno: Int32)
    case bindFailed(port: UInt16, errno: Int32)
    case listenFailed(errno: Int32)
    case addressInspectionFailed(errno: Int32)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return "DebugRPCServer is already running."
        case .invalidToken:
            return "DebugRPCServer authentication token must be at least 16 characters."
        case .socketCreationFailed(let code):
            return "Failed to create loopback TCP socket (errno \(code))."
        case .bindFailed(let port, let code):
            return "Failed to bind 127.0.0.1:\(port) (errno \(code))."
        case .listenFailed(let code):
            return "Failed to listen on loopback TCP socket (errno \(code))."
        case .addressInspectionFailed(let code):
            return "Failed to inspect bound socket port (errno \(code))."
        }
    }
}

/// Read-only runtime & orchestrator introspection snapshots exposed by `DebugRPCServer`.
struct DebugRuntimeStatusView: Sendable, Codable, Equatable {
    let available: Bool
    let id: String?
    let displayName: String?
    let architecture: String?
    let osSummary: String?
    let state: String
    let kernelMetrics: RuntimeKernelMetrics?
}

struct DebugOrchestratorView: Sendable, Codable, Equatable {
    let sessionID: String
    let phase: String
    let workingDirectory: String
    let queuedPromptCount: Int
    let steeringPromptCount: Int
    let isQueueHeld: Bool
    let epochIndex: Int
    let lastStaticPrefixFingerprint: String?
    let totalSteps: Int
    let prefixStableSteps: Int
    let prefixInvalidations: Int
    let prefixStabilityRatio: Double
    let totalInputTokens: Int
    let totalCachedInputTokens: Int
    let totalOutputTokens: Int
    let tokenCacheHitRate: Double
    let compactionCount: Int

    init(snapshot: OrchestratorSnapshot) {
        self.sessionID = snapshot.sessionID.uuidString
        self.phase = Self.describe(snapshot.phase)
        self.workingDirectory = snapshot.workingDirectory
        self.queuedPromptCount = snapshot.queuedPromptCount
        self.steeringPromptCount = snapshot.queuedPrompts.filter { $0.mode == .steer }.count
        self.isQueueHeld = snapshot.isQueueHeld
        self.epochIndex = snapshot.epochIndex
        self.lastStaticPrefixFingerprint = snapshot.lastStaticPrefixFingerprint
        self.totalSteps = snapshot.cacheMetrics.totalSteps
        self.prefixStableSteps = snapshot.cacheMetrics.prefixStableSteps
        self.prefixInvalidations = snapshot.cacheMetrics.prefixInvalidations
        self.prefixStabilityRatio = snapshot.cacheMetrics.prefixStabilityRatio
        self.totalInputTokens = snapshot.cacheMetrics.totalInputTokens
        self.totalCachedInputTokens = snapshot.cacheMetrics.totalCachedInputTokens
        self.totalOutputTokens = snapshot.cacheMetrics.totalOutputTokens
        self.tokenCacheHitRate = snapshot.cacheMetrics.tokenCacheHitRate
        self.compactionCount = snapshot.cacheMetrics.compactionCount
    }

    private static func describe(_ phase: OrchestratorPhase) -> String {
        switch phase {
        case .idle:
            return "idle"
        case .running(let turnID, let stepIndex):
            return "running(turn=\(turnID.uuidString),step=\(stepIndex))"
        case .retrying(let turnID, let stepIndex, let retry):
            return "retrying(turn=\(turnID.uuidString),step=\(stepIndex),attempt=\(retry.attempt)/\(retry.maxAttempts),category=\(retry.category.rawValue))"
        case .executingTools(let turnID, let stepIndex):
            return "executing_tools(turn=\(turnID.uuidString),step=\(stepIndex))"
        case .stopping(let turnID):
            return "stopping(turn=\(turnID?.uuidString ?? "none"))"
        case .paused(let turnID, let reason):
            return "paused(turn=\(turnID?.uuidString ?? "none"),reason=\(reason))"
        case .failed(let turnID, let failure):
            return "failed(turn=\(turnID?.uuidString ?? "none"),category=\(failure.category.rawValue),domain=\(failure.domain.rawValue),code=\(failure.code),message=\(failure.message))"
        case .cancelled(let turnID, let reason):
            return "cancelled(turn=\(turnID?.uuidString ?? "none"),reason=\(reason))"
        }
    }
}

protocol DebugRPCDataSource: Sendable {
    func runtimeStatus() async -> DebugRuntimeStatusView
    func memoryTelemetry() async -> MemoryTelemetrySample
    func networkStatus() async -> NetworkStatusSnapshot
    func lifecycleStatus() async -> BackgroundLifecycleSnapshot
    func orchestratorSnapshots() async -> [DebugOrchestratorView]
    func breadcrumbs(limit: Int?) async -> [BreadcrumbEntry]
    func hangSnapshot() async -> HangDetectorSnapshot
    func perfSnapshot() async -> PerfTraceSnapshot
}

// MARK: - JSON-RPC 2.0 Wire Models

private enum RPCID: Sendable, Codable, Equatable {
    case string(String)
    case int(Int)
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else {
            throw DecodingError.typeMismatch(
                RPCID.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "JSON-RPC id must be string, integer, or null")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        case .null: try container.encodeNil()
        }
    }
}

private struct RPCRequestEnvelope: Sendable, Decodable {
    let jsonrpc: String
    let id: RPCID?
    let method: String
    let params: JSONValue?
}

private struct RPCErrorBody: Sendable, Encodable {
    let code: Int
    let message: String
}

private struct RPCResponseEnvelope: Sendable, Encodable {
    let jsonrpc: String = "2.0"
    let id: RPCID
    let result: JSONValue?
    let error: RPCErrorBody?
}

// MARK: - Loopback Authenticated Debug JSON-RPC Server (#if DEBUG only)

/// Localhost-only (`127.0.0.1`), Bearer-token-authenticated JSON-RPC 2.0 server compiled
/// strictly in `DEBUG` builds for inspecting runtime state, Jetsam telemetry, KV-Cache hit rates,
/// hang events, performance spans, and redacted breadcrumbs.
final class DebugRPCServer: Sendable {
    static let maxHeaderBytes = 16 * 1024
    static let maxBodyBytes = 256 * 1024
    static let defaultSocketTimeoutSeconds = 5

    private struct ServerState: Sendable {
        var isRunning: Bool = false
        var listenFD: Int32 = -1
        var boundPort: UInt16 = 0
        var startedAt: Date?
        var acceptSource: DispatchSourceRead?
    }

    let authToken: String
    let redactor: Redactor

    private let dataSource: any DebugRPCDataSource
    private let perfTrace: PerfTrace?
    private let breadcrumbs: CrashBreadcrumbs?
    private let lock = OSAllocatedUnfairLock(initialState: ServerState())
    private let acceptQueue = DispatchQueue(label: "dev.miniharness.debug-rpc.accept", qos: .utility)
    private let clientQueue = DispatchQueue(
        label: "dev.miniharness.debug-rpc.client",
        qos: .utility,
        attributes: .concurrent
    )

    init(
        authToken: String? = nil,
        redactor: Redactor,
        dataSource: any DebugRPCDataSource,
        perfTrace: PerfTrace? = nil,
        breadcrumbs: CrashBreadcrumbs? = nil
    ) throws {
        let resolvedToken = authToken ?? Self.generateRandomHexToken(byteCount: 32)
        guard resolvedToken.utf8.count >= 16 else {
            throw DebugRPCServerError.invalidToken
        }
        self.authToken = resolvedToken
        self.redactor = redactor
        self.dataSource = dataSource
        self.perfTrace = perfTrace
        self.breadcrumbs = breadcrumbs
    }

    deinit {
        stop()
    }

    var isRunning: Bool {
        lock.withLock { $0.isRunning }
    }

    var boundPort: UInt16 {
        lock.withLock { $0.boundPort }
    }

    var endpointURL: URL? {
        let port = boundPort
        guard port > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/rpc")
    }

    /// Binds strictly to `127.0.0.1` (`port == 0` chooses an ephemeral port) and begins serving JSON-RPC 2.0.
    @discardableResult
    func start(port: UInt16 = 0) throws -> UInt16 {
        let alreadyRunning = lock.withLock { $0.isRunning }
        guard !alreadyRunning else {
            throw DebugRPCServerError.alreadyRunning
        }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw DebugRPCServerError.socketCreationFailed(errno: errno)
        }

        var reuseAddr: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw DebugRPCServerError.bindFailed(port: port, errno: err)
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw DebugRPCServerError.listenFailed(errno: err)
        }

        var actualAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &actualAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw DebugRPCServerError.addressInspectionFailed(errno: err)
        }

        let actualPort = UInt16(bigEndian: actualAddr.sin_port)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections(listenFD: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        let startedAt = Date()
        lock.withLock { state in
            state.isRunning = true
            state.listenFD = fd
            state.boundPort = actualPort
            state.startedAt = startedAt
            state.acceptSource = source
        }
        source.resume()

        breadcrumbs?.record(
            category: .diagnostics,
            severity: .info,
            message: "DebugRPCServer listening on 127.0.0.1:\(actualPort)"
        )
        return actualPort
    }

    func stop() {
        let source = lock.withLock { state -> DispatchSourceRead? in
            guard state.isRunning else { return nil }
            state.isRunning = false
            state.boundPort = 0
            state.listenFD = -1
            let existing = state.acceptSource
            state.acceptSource = nil
            return existing
        }
        source?.cancel()
    }

    // MARK: - Accept & Client Handling

    private func acceptPendingConnections(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    break
                }
                break
            }

            // Defense-in-depth: verify peer is strictly IPv4 loopback 127.0.0.1.
            let peerAddr = UInt32(bigEndian: clientAddr.sin_addr.s_addr)
            guard peerAddr == INADDR_LOOPBACK else {
                Darwin.close(clientFD)
                continue
            }

            // BSD/Darwin `accept()` inherits `O_NONBLOCK` from the non-blocking listening socket;
            // restore blocking mode on `clientFD` so `SO_RCVTIMEO`/`SO_SNDTIMEO` govern bounded I/O.
            let clientFlags = fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0 && (clientFlags & O_NONBLOCK) != 0 {
                _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
            }

            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: Self.defaultSocketTimeoutSeconds, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            clientQueue.async { [weak self] in
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                self.handleClientConnection(fd: clientFD)
            }
        }
    }

    private func handleClientConnection(fd: Int32) {
        let parsed = readHTTPRequest(fd: fd)
        switch parsed {
        case .failure(let httpErr):
            let responseBody = encodeRedactedError(id: .null, code: httpErr.rpcCode, message: httpErr.message)
            writeHTTPResponse(fd: fd, statusCode: httpErr.statusCode, statusText: httpErr.statusText, body: responseBody)
            Darwin.close(fd)

        case .success(let request):
            guard request.path == "/rpc" else {
                let body = encodeRedactedError(id: .null, code: -32600, message: "Unknown endpoint '\(request.path)'. Use POST /rpc.")
                writeHTTPResponse(fd: fd, statusCode: 404, statusText: "Not Found", body: body)
                Darwin.close(fd)
                return
            }

            guard request.method == "POST" else {
                let body = encodeRedactedError(id: .null, code: -32600, message: "Only POST /rpc is supported.")
                writeHTTPResponse(fd: fd, statusCode: 405, statusText: "Method Not Allowed", body: body)
                Darwin.close(fd)
                return
            }

            guard isAuthorized(authorizationHeader: request.headers["authorization"]) else {
                let body = encodeRedactedError(id: .null, code: -32001, message: "Unauthorized: valid Bearer token required.")
                writeHTTPResponse(fd: fd, statusCode: 401, statusText: "Unauthorized", body: body)
                Darwin.close(fd)
                return
            }

            Task { [weak self] in
                guard let self else {
                    Darwin.close(fd)
                    return
                }
                let responseBody = await self.dispatchJSONRPC(bodyData: request.body)
                self.clientQueue.async { [weak self] in
                    defer { Darwin.close(fd) }
                    self?.writeHTTPResponse(fd: fd, statusCode: 200, statusText: "OK", body: responseBody)
                }
            }
        }
    }

    // MARK: - JSON-RPC 2.0 Dispatch

    private func dispatchJSONRPC(bodyData: Data) async -> Data {
        let perfToken = perfTrace?.beginSpan(category: .debugRPC, name: "rpc_dispatch")
        let envelope: RPCRequestEnvelope
        do {
            envelope = try JSONDecoder().decode(RPCRequestEnvelope.self, from: bodyData)
        } catch {
            if let perfToken { perfTrace?.endSpan(perfToken, outcome: .error) }
            return encodeRedactedError(id: .null, code: -32700, message: "Parse error: \(error.localizedDescription)")
        }

        let requestID = envelope.id ?? .null
        guard envelope.jsonrpc == "2.0", !envelope.method.isEmpty else {
            if let perfToken { perfTrace?.endSpan(perfToken, outcome: .error) }
            return encodeRedactedError(id: requestID, code: -32600, message: "Invalid JSON-RPC 2.0 request.")
        }

        let response: Data
        do {
            let resultValue = try await executeMethod(envelope.method, params: envelope.params)
            let redactedValue = redactJSONValue(resultValue)
            response = encodeEnvelope(RPCResponseEnvelope(id: requestID, result: redactedValue, error: nil))
            if let perfToken { perfTrace?.endSpan(perfToken, outcome: .ok) }
        } catch let rpcErr as RPCMethodError {
            response = encodeRedactedError(id: requestID, code: rpcErr.code, message: rpcErr.message)
            if let perfToken { perfTrace?.endSpan(perfToken, outcome: .error) }
        } catch {
            response = encodeRedactedError(id: requestID, code: -32603, message: "Internal error: \(error.localizedDescription)")
            if let perfToken { perfTrace?.endSpan(perfToken, outcome: .error) }
        }
        return response
    }

    private struct RPCMethodError: Error {
        let code: Int
        let message: String
    }

    private func executeMethod(_ method: String, params: JSONValue?) async throws -> JSONValue {
        switch method {
        case "health.ping":
            let (port, startedAt) = lock.withLock { ($0.boundPort, $0.startedAt) }
            let uptime = startedAt.map { Date().timeIntervalSince($0) } ?? 0
            return .object([
                "status": .string("ok"),
                "port": .integer(Int64(port)),
                "uptimeSeconds": .number(max(0, uptime)),
                "architecture": .string(RuntimeFactory.currentArchitecture),
            ])

        case "runtime.status":
            let status = await dataSource.runtimeStatus()
            return try toJSONValue(status)

        case "memory.telemetry":
            let telemetry = await dataSource.memoryTelemetry()
            return try toJSONValue(telemetry)

        case "network.status":
            let network = await dataSource.networkStatus()
            return try toJSONValue(network)

        case "lifecycle.status":
            let lifecycle = await dataSource.lifecycleStatus()
            return try toJSONValue(lifecycle)

        case "orchestrator.snapshots":
            let snapshots = await dataSource.orchestratorSnapshots()
            return try toJSONValue(snapshots)

        case "diagnostics.breadcrumbs":
            let limit = extractOptionalLimit(from: params)
            let entries = await dataSource.breadcrumbs(limit: limit)
            return try toJSONValue(entries)

        case "diagnostics.hangs":
            let hangs = await dataSource.hangSnapshot()
            return try toJSONValue(hangs)

        case "diagnostics.perf":
            let perf = await dataSource.perfSnapshot()
            return try toJSONValue(perf)

        case "diagnostics.snapshot":
            let runtime = await dataSource.runtimeStatus()
            let memory = await dataSource.memoryTelemetry()
            let network = await dataSource.networkStatus()
            let lifecycle = await dataSource.lifecycleStatus()
            let orchestrators = await dataSource.orchestratorSnapshots()
            let limit = extractOptionalLimit(from: params) ?? 50
            let crumbs = await dataSource.breadcrumbs(limit: limit)
            let hangs = await dataSource.hangSnapshot()
            let perf = await dataSource.perfSnapshot()
            return .object([
                "runtime": try toJSONValue(runtime),
                "memory": try toJSONValue(memory),
                "network": try toJSONValue(network),
                "lifecycle": try toJSONValue(lifecycle),
                "orchestrators": try toJSONValue(orchestrators),
                "breadcrumbs": try toJSONValue(crumbs),
                "hangs": try toJSONValue(hangs),
                "perf": try toJSONValue(perf),
            ])

        default:
            throw RPCMethodError(code: -32601, message: "Method not found: '\(method)'")
        }
    }

    private func extractOptionalLimit(from params: JSONValue?) -> Int? {
        guard case .object(let dict) = params,
              case .integer(let limit) = dict["limit"] else {
            return nil
        }
        return max(0, Int(limit))
    }

    // MARK: - Redaction & Encoding

    private func toJSONValue<T: Encodable>(_ value: T) throws -> JSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    private func redactJSONValue(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let text):
            return .string(redactor.redact(text))
        case .array(let elements):
            return .array(elements.map(redactJSONValue))
        case .object(let dict):
            var redacted: [String: JSONValue] = [:]
            redacted.reserveCapacity(dict.count)
            for (k, v) in dict {
                redacted[redactor.redact(k)] = redactJSONValue(v)
            }
            return .object(redacted)
        case .null, .bool, .integer, .number:
            return value
        }
    }

    private func encodeRedactedError(id: RPCID, code: Int, message: String) -> Data {
        let safeMessage = redactor.redact(message)
        return encodeEnvelope(RPCResponseEnvelope(id: id, result: nil, error: RPCErrorBody(code: code, message: safeMessage)))
    }

    private func encodeEnvelope(_ envelope: RPCResponseEnvelope) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(envelope)) ?? Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Encoding failure\"}}".utf8)
    }

    // MARK: - Minimal Strict HTTP/1.1 Framing

    private struct ParsedHTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private struct HTTPParseError: Error {
        let statusCode: Int
        let statusText: String
        let rpcCode: Int
        let message: String
    }

    private func readHTTPRequest(fd: Int32) -> Result<ParsedHTTPRequest, HTTPParseError> {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

        var headerEndRange: Range<Data.Index>?
        while headerEndRange == nil {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
                if let range = buffer.range(of: separator) {
                    headerEndRange = range
                    break
                }
                if buffer.count > Self.maxHeaderBytes {
                    return .failure(HTTPParseError(statusCode: 413, statusText: "Payload Too Large", rpcCode: -32600, message: "HTTP headers exceed limit."))
                }
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return .failure(HTTPParseError(statusCode: 400, statusText: "Bad Request", rpcCode: -32600, message: "Incomplete HTTP request."))
            }
        }

        guard let headerRange = headerEndRange else {
            return .failure(HTTPParseError(statusCode: 400, statusText: "Bad Request", rpcCode: -32600, message: "Missing HTTP header terminator."))
        }

        let headerData = buffer.subdata(in: buffer.startIndex..<headerRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .failure(HTTPParseError(statusCode: 400, statusText: "Bad Request", rpcCode: -32600, message: "Invalid UTF-8 in HTTP headers."))
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .failure(HTTPParseError(statusCode: 400, statusText: "Bad Request", rpcCode: -32600, message: "Empty HTTP request line."))
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            return .failure(HTTPParseError(statusCode: 400, statusText: "Bad Request", rpcCode: -32600, message: "Malformed HTTP request line."))
        }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let contentLength: Int
        if let rawLength = headers["content-length"] {
            guard let parsedLength = Int(rawLength), parsedLength >= 0 else {
                return .failure(HTTPParseError(statusCode: 400, statusText: "Bad Request", rpcCode: -32600, message: "Invalid Content-Length header."))
            }
            contentLength = parsedLength
        } else {
            contentLength = 0
        }

        guard contentLength <= Self.maxBodyBytes else {
            return .failure(HTTPParseError(statusCode: 413, statusText: "Payload Too Large", rpcCode: -32600, message: "Request body exceeds \(Self.maxBodyBytes) bytes."))
        }

        if headers["expect"]?.lowercased() == "100-continue" {
            let continueResp = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
            sendAll(fd: fd, data: continueResp)
        }

        var body = Data(buffer[headerRange.upperBound...])
        while body.count < contentLength {
            let remaining = contentLength - body.count
            let toRead = min(chunk.count, remaining)
            let n = Darwin.recv(fd, &chunk, toRead, 0)
            if n > 0 {
                body.append(contentsOf: chunk[0..<n])
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return .failure(HTTPParseError(statusCode: 400, statusText: "Bad Request", rpcCode: -32600, message: "Truncated HTTP request body."))
            }
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }

        return .success(ParsedHTTPRequest(method: method, path: path, headers: headers, body: body))
    }

    private func writeHTTPResponse(fd: Int32, statusCode: Int, statusText: String, body: Data) {
        let header =
            "HTTP/1.1 \(statusCode) \(statusText)\r\n" +
            "Content-Type: application/json; charset=utf-8\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        sendAll(fd: fd, data: payload)
    }

    private func sendAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if sent > 0 {
                    offset += sent
                } else if sent < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    // MARK: - Auth Helpers

    private func isAuthorized(authorizationHeader: String?) -> Bool {
        guard let header = authorizationHeader else { return false }
        guard header.count > 7, header.prefix(7).lowercased() == "bearer " else { return false }
        let presented = String(header.dropFirst(7))
        return Self.timingSafeEqual(presented, authToken)
    }

    static func timingSafeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let maxLen = max(a.count, b.count)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<maxLen {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            diff |= (av ^ bv)
        }
        return diff == 0
    }

    static func generateRandomHexToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with OSStatus \(status)")
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
#endif
