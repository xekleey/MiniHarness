import Foundation
import MiniRuntimeSPI
import os

// MARK: - Wire Transport Contract

public enum MCPInboundMessage: Sendable {
    case jsonFrame(Data)
    case transportClosed(MCPError?)
    case stderrLine(String)
}

/// Pure bidirectional JSON-RPC frame transport decoupled from MCP protocol semantics.
public protocol MCPWireTransport: Sendable {
    var inboundMessages: AsyncStream<MCPInboundMessage> { get }

    func start() async throws
    func setNegotiatedProtocolVersion(_ version: String) async
    func startNotificationStreamIfSupported() async
    func send(_ payload: Data) async throws
    func close() async
}

public extension MCPWireTransport {
    func setNegotiatedProtocolVersion(_ version: String) async {}
    func startNotificationStreamIfSupported() async {}
}

// MARK: - Shared HTTP Auth Header Resolution

internal struct MCPHTTPAuthResolver: Sendable {
    let serverID: MCPServerID
    let serverURL: URL
    let auth: MCPAuthConfiguration
    let secretVault: any SecretVault
    let oauthEngine: MCPOAuth2Engine?
    let redactor: Redactor

    func resolveHeaders(
        forceOAuthRefresh: Bool = false,
        wwwAuthenticateHeader: String? = nil
    ) async throws -> [String: String] {
        switch auth {
        case .none:
            return [:]

        case .bearer(let secretKey):
            guard let token = try await secretVault.secret(forKey: secretKey), !token.isEmpty else {
                throw MCPError.authRequired(
                    reason: "Bearer token '\(secretKey)' is missing from Keychain."
                )
            }
            redactor.registerSecret(token)
            return ["Authorization": "Bearer \(token)"]

        case .customHeaders(let plainHeaders, let secretHeaderKeys):
            var resolved = plainHeaders
            for (headerName, secretKey) in secretHeaderKeys {
                guard let value = try await secretVault.secret(forKey: secretKey), !value.isEmpty else {
                    throw MCPError.authRequired(
                        reason: "Secret header '\(headerName)' (Keychain key '\(secretKey)') is missing."
                    )
                }
                redactor.registerSecret(value)
                resolved[headerName] = value
            }
            return resolved

        case .oauth2(let oauthConfig):
            guard let oauthEngine else {
                throw MCPError.oauthError(
                    code: "oauth_engine_unavailable",
                    message: "OAuth 2.1 engine is not configured."
                )
            }
            let accessToken = try await oauthEngine.validAccessToken(
                for: serverID,
                serverURL: serverURL,
                oauthConfig: oauthConfig,
                forceRefresh: forceOAuthRefresh,
                wwwAuthenticateHeader: wwwAuthenticateHeader
            )
            return ["Authorization": "Bearer \(accessToken)"]
        }
    }
}

// MARK: - 1. Streamable HTTP Transport (MCP 2025-03-26 / 2025-06-18)

public actor StreamableHTTPMCPTransport: MCPWireTransport {
    public nonisolated let inboundMessages: AsyncStream<MCPInboundMessage>

    private let serverID: MCPServerID
    private let endpointURL: URL
    private let authResolver: MCPHTTPAuthResolver
    private let httpTransport: any LLMHTTPTransport
    private let requestTimeoutSeconds: TimeInterval
    private let inboundContinuation: AsyncStream<MCPInboundMessage>.Continuation

    private var sessionID: String?
    private var protocolVersion: String = MCPProtocolVersion.preferred
    private var lastEventID: String?
    private var isStarted: Bool = false
    private var isClosed: Bool = false
    private var notificationTask: Task<Void, Never>?
    private var activePostTasks: [UUID: Task<Void, Never>] = [:]

    public init(
        serverID: MCPServerID,
        endpointURL: URL,
        auth: MCPAuthConfiguration,
        requestTimeoutSeconds: TimeInterval = 30,
        httpTransport: any LLMHTTPTransport = URLSessionHTTPTransport(),
        secretVault: any SecretVault,
        oauthEngine: MCPOAuth2Engine?,
        redactor: Redactor
    ) {
        self.serverID = serverID
        self.endpointURL = endpointURL
        self.authResolver = MCPHTTPAuthResolver(
            serverID: serverID,
            serverURL: endpointURL,
            auth: auth,
            secretVault: secretVault,
            oauthEngine: oauthEngine,
            redactor: redactor
        )
        self.httpTransport = httpTransport
        self.requestTimeoutSeconds = max(5, requestTimeoutSeconds)

        var captured: AsyncStream<MCPInboundMessage>.Continuation!
        self.inboundMessages = AsyncStream<MCPInboundMessage>(bufferingPolicy: .bufferingNewest(512)) { cont in
            captured = cont
        }
        self.inboundContinuation = captured
    }

    public func start() async throws {
        guard !isClosed else {
            throw MCPError.transportError(code: "transport_closed", message: "Streamable HTTP transport is closed.")
        }
        isStarted = true
    }

    public func setNegotiatedProtocolVersion(_ version: String) async {
        self.protocolVersion = version
    }

    public func startNotificationStreamIfSupported() async {
        guard isStarted, !isClosed, notificationTask == nil else { return }
        notificationTask = Task { [weak self] in
            await self?.runNotificationListener()
        }
    }

    public func send(_ payload: Data) async throws {
        guard isStarted, !isClosed else {
            throw MCPError.transportError(code: "transport_closed", message: "Streamable HTTP transport is not active.")
        }

        let response = try await executePOSTWithSingleAuthRetry(payload: payload)

        if let returnedSessionID = response.headerValue(for: "Mcp-Session-Id")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !returnedSessionID.isEmpty {
            self.sessionID = returnedSessionID
        }

        if response.statusCode == 202 || response.statusCode == 204 {
            return
        }

        let contentType = response.headerValue(for: "Content-Type")?.lowercased() ?? ""

        if contentType.contains("text/event-stream") {
            let streamID = UUID()
            let pumpTask = Task { [weak self] in
                await self?.consumeSSEStream(response.bodyChunks, trackLastEventID: false)
                await self?.removeActivePostTask(id: streamID)
            }
            activePostTasks[streamID] = pumpTask
            return
        }

        let bodyData = try await collectBodyData(from: response.bodyChunks, maxBytes: 16 * 1024 * 1024)
        if !bodyData.isEmpty {
            inboundContinuation.yield(.jsonFrame(bodyData))
        }
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true

        notificationTask?.cancel()
        notificationTask = nil

        for task in activePostTasks.values {
            task.cancel()
        }
        activePostTasks.removeAll()

        if let currentSessionID = sessionID {
            sessionID = nil
            await sendSessionDeleteBestEffort(sessionID: currentSessionID)
        }

        inboundContinuation.yield(.transportClosed(nil))
        inboundContinuation.finish()
    }

    // MARK: - Private HTTP Helpers

    private func executePOSTWithSingleAuthRetry(payload: Data) async throws -> LLMHTTPStreamResponse {
        var didRetryAuth = false
        var wwwAuthenticate: String?

        while true {
            let authHeaders = try await authResolver.resolveHeaders(
                forceOAuthRefresh: didRetryAuth,
                wwwAuthenticateHeader: wwwAuthenticate
            )

            var request = URLRequest(url: endpointURL)
            request.httpMethod = "POST"
            request.timeoutInterval = requestTimeoutSeconds
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
            if let sessionID {
                request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
            }
            for (header, value) in authHeaders {
                request.setValue(value, forHTTPHeaderField: header)
            }
            request.httpBody = payload

            let response: LLMHTTPStreamResponse
            do {
                response = try await httpTransport.stream(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MCPError.transportError(code: "http_post_failed", message: error.localizedDescription)
            }

            if response.statusCode == 401 {
                let challenge = response.headerValue(for: "WWW-Authenticate")
                if !didRetryAuth, authResolver.auth.isOAuth2 {
                    didRetryAuth = true
                    wwwAuthenticate = challenge
                    continue
                }
                let parsed = challenge.flatMap(MCPOAuth2Engine.parseWWWAuthenticate)
                throw MCPError.authRequired(
                    reason: "Server returned HTTP 401 Unauthorized.",
                    resourceMetadataURL: parsed?.resourceMetadataURL,
                    scopeHint: parsed?.scope
                )
            }

            if response.statusCode == 404, sessionID != nil {
                let body = await response.collectBodyText(maxBytes: 4_096)
                throw MCPError.sessionExpired(body.isEmpty ? "Remote server invalidated MCP session (HTTP 404)." : body)
            }

            if response.statusCode == 405 {
                let body = await response.collectBodyText(maxBytes: 4_096)
                throw MCPError.transportRejectedStreamableHTTP(
                    statusCode: 405,
                    detail: body.isEmpty ? "" : String(body.prefix(240))
                )
            }

            guard (200...299).contains(response.statusCode) else {
                let body = await response.collectBodyText(maxBytes: 8_192)
                throw MCPError.transportError(
                    code: "http_\(response.statusCode)",
                    message: "MCP HTTP \(response.statusCode): \(body.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: response.statusCode) : String(body.prefix(400)))"
                )
            }

            return response
        }
    }

    private func runNotificationListener() async {
        guard !isClosed else { return }
        guard let authHeaders = try? await authResolver.resolveHeaders() else { return }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 3600
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        if let sessionID {
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        if let lastEventID {
            request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID")
        }
        for (header, value) in authHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }

        guard let response = try? await httpTransport.stream(for: request) else { return }
        // Per MCP Streamable HTTP spec, 405 means server does not offer a GET notification stream.
        guard response.statusCode == 200 else { return }
        let contentType = response.headerValue(for: "Content-Type")?.lowercased() ?? ""
        guard contentType.contains("text/event-stream") else { return }

        await consumeSSEStream(response.bodyChunks, trackLastEventID: true)
    }

    private func consumeSSEStream(
        _ stream: AsyncThrowingStream<Data, Error>,
        trackLastEventID: Bool
    ) async {
        var parser = SSEParser()
        do {
            for try await chunk in stream {
                if Task.isCancelled || isClosed { break }
                let events = try parser.feed(chunk)
                for event in events {
                    if trackLastEventID, let id = event.id, !id.isEmpty {
                        lastEventID = id
                    }
                    let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        inboundContinuation.yield(.jsonFrame(Data(trimmed.utf8)))
                    }
                }
            }
            let trailing = try parser.finish()
            for event in trailing {
                let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    inboundContinuation.yield(.jsonFrame(Data(trimmed.utf8)))
                }
            }
        } catch {
            // Stream closed or cancelled; individual pending POST requests handle timeout/cancellation.
        }
    }

    private func sendSessionDeleteBestEffort(sessionID: String) async {
        guard let authHeaders = try? await authResolver.resolveHeaders() else { return }
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 5
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        for (header, value) in authHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }
        _ = try? await httpTransport.stream(for: request)
    }

    private func removeActivePostTask(id: UUID) {
        activePostTasks.removeValue(forKey: id)
    }

    private func collectBodyData(
        from stream: AsyncThrowingStream<Data, Error>,
        maxBytes: Int
    ) async throws -> Data {
        var data = Data()
        for try await chunk in stream {
            if data.count + chunk.count > maxBytes {
                throw MCPError.protocolError("MCP HTTP response body exceeded \(maxBytes) bytes.")
            }
            data.append(chunk)
        }
        return data
    }
}

// MARK: - 2. Legacy HTTP+SSE Transport (MCP 2024-11-05)

public actor LegacySSEMCPTransport: MCPWireTransport {
    public nonisolated let inboundMessages: AsyncStream<MCPInboundMessage>

    private let sseURL: URL
    private let authResolver: MCPHTTPAuthResolver
    private let httpTransport: any LLMHTTPTransport
    private let requestTimeoutSeconds: TimeInterval
    private let inboundContinuation: AsyncStream<MCPInboundMessage>.Continuation

    private var messageEndpointURL: URL?
    private var sseReaderTask: Task<Void, Never>?
    private var isClosed: Bool = false

    public init(
        serverID: MCPServerID,
        sseURL: URL,
        auth: MCPAuthConfiguration,
        requestTimeoutSeconds: TimeInterval = 30,
        httpTransport: any LLMHTTPTransport = URLSessionHTTPTransport(),
        secretVault: any SecretVault,
        oauthEngine: MCPOAuth2Engine?,
        redactor: Redactor
    ) {
        self.sseURL = sseURL
        self.authResolver = MCPHTTPAuthResolver(
            serverID: serverID,
            serverURL: sseURL,
            auth: auth,
            secretVault: secretVault,
            oauthEngine: oauthEngine,
            redactor: redactor
        )
        self.httpTransport = httpTransport
        self.requestTimeoutSeconds = max(5, requestTimeoutSeconds)

        var captured: AsyncStream<MCPInboundMessage>.Continuation!
        self.inboundMessages = AsyncStream<MCPInboundMessage>(bufferingPolicy: .bufferingNewest(512)) { cont in
            captured = cont
        }
        self.inboundContinuation = captured
    }

    public func start() async throws {
        guard !isClosed else {
            throw MCPError.transportError(code: "transport_closed", message: "Legacy SSE transport is closed.")
        }

        let response = try await openSSEStreamWithSingleAuthRetry()

        let endpointGate = EndpointWaiterGate()
        let baseURL = self.sseURL

        let reader = Task { [weak self] in
            var parser = SSEParser()
            var didResolveEndpoint = false

            do {
                for try await chunk in response.bodyChunks {
                    if Task.isCancelled { break }
                    let events = try parser.feed(chunk)
                    for event in events {
                        let eventName = (event.event ?? "message").trimmingCharacters(in: .whitespacesAndNewlines)
                        let payload = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !payload.isEmpty else { continue }

                        if eventName == "endpoint" {
                            guard let resolved = URL(string: payload, relativeTo: baseURL)?.absoluteURL else {
                                let err = MCPError.protocolError("Legacy SSE returned invalid endpoint URI '\(payload)'.")
                                if !didResolveEndpoint {
                                    didResolveEndpoint = true
                                    endpointGate.finish(with: .failure(err))
                                }
                                await self?.handleStreamEnded(error: err)
                                return
                            }
                            await self?.setMessageEndpointURL(resolved)
                            if !didResolveEndpoint {
                                didResolveEndpoint = true
                                endpointGate.finish(with: .success(resolved))
                            }
                        } else if eventName == "message" {
                            await self?.yieldFrame(Data(payload.utf8))
                        }
                    }
                }
                let trailing = try parser.finish()
                for event in trailing {
                    let eventName = (event.event ?? "message").trimmingCharacters(in: .whitespacesAndNewlines)
                    let payload = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
                    if eventName == "message", !payload.isEmpty {
                        await self?.yieldFrame(Data(payload.utf8))
                    }
                }
                let eofErr = MCPError.transportError(code: "sse_eof", message: "Legacy SSE stream closed by server.")
                if !didResolveEndpoint {
                    endpointGate.finish(with: .failure(eofErr))
                }
                await self?.handleStreamEnded(error: eofErr)
            } catch is CancellationError {
                if !didResolveEndpoint {
                    endpointGate.finish(with: .failure(CancellationError()))
                }
            } catch {
                let err = MCPError.transportError(code: "sse_stream_error", message: error.localizedDescription)
                if !didResolveEndpoint {
                    endpointGate.finish(with: .failure(err))
                }
                await self?.handleStreamEnded(error: err)
            }
        }
        self.sseReaderTask = reader

        let timeoutSeconds = self.requestTimeoutSeconds
        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            endpointGate.finish(
                with: .failure(MCPError.timeout(operation: "legacy_sse_endpoint_handshake", seconds: timeoutSeconds))
            )
        }
        defer { timeoutTask.cancel() }

        do {
            let resolvedURL = try await endpointGate.wait()
            self.messageEndpointURL = resolvedURL
        } catch {
            reader.cancel()
            self.sseReaderTask = nil
            throw error
        }
    }

    public func send(_ payload: Data) async throws {
        guard !isClosed, let postURL = messageEndpointURL else {
            throw MCPError.transportError(code: "sse_not_connected", message: "Legacy SSE message endpoint is not ready.")
        }

        var didRetryAuth = false
        var wwwAuthenticate: String?

        while true {
            let authHeaders = try await authResolver.resolveHeaders(
                forceOAuthRefresh: didRetryAuth,
                wwwAuthenticateHeader: wwwAuthenticate
            )

            var request = URLRequest(url: postURL)
            request.httpMethod = "POST"
            request.timeoutInterval = requestTimeoutSeconds
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            for (header, value) in authHeaders {
                request.setValue(value, forHTTPHeaderField: header)
            }
            request.httpBody = payload

            let response: LLMHTTPStreamResponse
            do {
                response = try await httpTransport.stream(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MCPError.transportError(code: "sse_post_failed", message: error.localizedDescription)
            }

            if response.statusCode == 401 {
                let challenge = response.headerValue(for: "WWW-Authenticate")
                if !didRetryAuth, authResolver.auth.isOAuth2 {
                    didRetryAuth = true
                    wwwAuthenticate = challenge
                    continue
                }
                let parsed = challenge.flatMap(MCPOAuth2Engine.parseWWWAuthenticate)
                throw MCPError.authRequired(
                    reason: "Legacy SSE server returned HTTP 401 Unauthorized.",
                    resourceMetadataURL: parsed?.resourceMetadataURL,
                    scopeHint: parsed?.scope
                )
            }

            guard (200...299).contains(response.statusCode) else {
                let body = await response.collectBodyText(maxBytes: 4_096)
                throw MCPError.transportError(
                    code: "sse_post_http_\(response.statusCode)",
                    message: "Legacy SSE POST failed (HTTP \(response.statusCode)): \(body.prefix(300))"
                )
            }
            return
        }
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        sseReaderTask?.cancel()
        sseReaderTask = nil
        messageEndpointURL = nil
        inboundContinuation.yield(.transportClosed(nil))
        inboundContinuation.finish()
    }

    // MARK: - Private Helpers

    private func openSSEStreamWithSingleAuthRetry() async throws -> LLMHTTPStreamResponse {
        var didRetryAuth = false
        var wwwAuthenticate: String?

        while true {
            let authHeaders = try await authResolver.resolveHeaders(
                forceOAuthRefresh: didRetryAuth,
                wwwAuthenticateHeader: wwwAuthenticate
            )

            var request = URLRequest(url: sseURL)
            request.httpMethod = "GET"
            request.timeoutInterval = 3600
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            for (header, value) in authHeaders {
                request.setValue(value, forHTTPHeaderField: header)
            }

            let response: LLMHTTPStreamResponse
            do {
                response = try await httpTransport.stream(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MCPError.transportError(code: "sse_connect_failed", message: error.localizedDescription)
            }

            if response.statusCode == 401 {
                let challenge = response.headerValue(for: "WWW-Authenticate")
                if !didRetryAuth, authResolver.auth.isOAuth2 {
                    didRetryAuth = true
                    wwwAuthenticate = challenge
                    continue
                }
                let parsed = challenge.flatMap(MCPOAuth2Engine.parseWWWAuthenticate)
                throw MCPError.authRequired(
                    reason: "Legacy SSE endpoint returned HTTP 401 Unauthorized.",
                    resourceMetadataURL: parsed?.resourceMetadataURL,
                    scopeHint: parsed?.scope
                )
            }

            guard (200...299).contains(response.statusCode) else {
                let body = await response.collectBodyText(maxBytes: 4_096)
                throw MCPError.transportError(
                    code: "sse_http_\(response.statusCode)",
                    message: "Legacy SSE handshake failed (HTTP \(response.statusCode)): \(body.prefix(300))"
                )
            }
            return response
        }
    }

    private func setMessageEndpointURL(_ url: URL) {
        self.messageEndpointURL = url
    }

    private func yieldFrame(_ data: Data) {
        guard !isClosed else { return }
        inboundContinuation.yield(.jsonFrame(data))
    }

    private func handleStreamEnded(error: MCPError?) {
        guard !isClosed else { return }
        isClosed = true
        inboundContinuation.yield(.transportClosed(error))
        inboundContinuation.finish()
    }
}

private final class EndpointWaiterGate: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<URL, Error>?
        var result: Result<URL, Error>?
        var isResumed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func wait() async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<URL, Error>? = lock.withLock { state in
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
        }
    }

    func finish(with result: Result<URL, Error>) {
        let cont: CheckedContinuation<URL, Error>? = lock.withLock { state in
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

// MARK: - 3. Local stdio Transport (ExecutionRuntime SPI — Runs in iSH Linux)

public actor StdioMCPTransport: MCPWireTransport {
    public static let maxLineBytes = 8 * 1024 * 1024
    public nonisolated let inboundMessages: AsyncStream<MCPInboundMessage>

    private let serverID: MCPServerID
    private let command: String
    private let arguments: [String]
    private let workingDirectory: String
    private let environment: [String: String]
    private let secretEnvironmentKeys: [String: String]
    private let runtime: any ExecutionRuntime
    private let secretVault: any SecretVault
    private let redactor: Redactor
    private let inboundContinuation: AsyncStream<MCPInboundMessage>.Continuation

    private var execution: (any RunningExecution)?
    private var readerTask: Task<Void, Never>?
    private var isClosed: Bool = false

    public init(
        serverID: MCPServerID,
        command: String,
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String],
        secretEnvironmentKeys: [String: String],
        runtime: any ExecutionRuntime,
        secretVault: any SecretVault,
        redactor: Redactor
    ) {
        self.serverID = serverID
        self.command = command
        self.arguments = arguments
        let trimmedWD = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedWD.isEmpty {
            self.workingDirectory = runtime.descriptor.locality.isRemote
                ? runtime.descriptor.homeDirectory
                : WorkspaceStorageLayout.workspacesGuestRoot
        } else {
            self.workingDirectory = trimmedWD
        }
        self.environment = environment
        self.secretEnvironmentKeys = secretEnvironmentKeys
        self.runtime = runtime
        self.secretVault = secretVault
        self.redactor = redactor

        var captured: AsyncStream<MCPInboundMessage>.Continuation!
        self.inboundMessages = AsyncStream<MCPInboundMessage>(bufferingPolicy: .bufferingNewest(512)) { cont in
            captured = cont
        }
        self.inboundContinuation = captured
    }

    public func start() async throws {
        guard !isClosed else {
            throw MCPError.transportError(code: "stdio_closed", message: "Stdio MCP transport is closed.")
        }
        let trimmedCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCmd.isEmpty else {
            throw MCPError.invalidConfiguration("Stdio MCP command must not be empty.")
        }

        // Ensure local Linux runtime is booted cleanly before spawning.
        let state = await runtime.currentState
        if !state.isReady {
            try await runtime.boot()
        }

        var mergedEnv = environment
        for (envKey, secretKey) in secretEnvironmentKeys {
            guard let secretValue = try await secretVault.secret(forKey: secretKey), !secretValue.isEmpty else {
                throw MCPError.authRequired(
                    reason: "Secret environment variable '\(envKey)' (Keychain key '\(secretKey)') is missing."
                )
            }
            redactor.registerSecret(secretValue)
            mergedEnv[envKey] = secretValue
        }

        let context = RuntimeSessionContext(
            sessionID: SessionID(serverID.rawValue),
            workingDirectory: workingDirectory
        )
        let execRequest = ExecRequest(
            executable: trimmedCmd,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: mergedEnv,
            timeout: nil,
            mergeStderr: false,
            stdinMode: .pipe
        )

        let running: any RunningExecution
        do {
            running = try await runtime.spawn(execRequest, in: context)
        } catch {
            throw MCPError.transportError(
                code: "stdio_spawn_failed",
                message: "Failed to start stdio MCP server '\(trimmedCmd)': \(error.localizedDescription)"
            )
        }

        self.execution = running
        self.readerTask = Task { [weak self] in
            await self?.pumpExecutionEvents(running)
        }
    }

    public func send(_ payload: Data) async throws {
        guard !isClosed, let execution else {
            throw MCPError.transportError(code: "stdio_not_running", message: "Stdio MCP process is not running.")
        }
        // Per MCP stdio specification, JSON-RPC messages MUST NOT contain embedded newlines.
        if payload.contains(0x0A) || payload.contains(0x0D) {
            throw MCPError.protocolError("Outbound stdio JSON-RPC payload contains embedded newline characters.")
        }
        var framed = Data(capacity: payload.count + 1)
        framed.append(payload)
        framed.append(0x0A) // '\n'
        do {
            try await execution.sendStdin(framed)
        } catch {
            throw MCPError.transportError(code: "stdio_write_failed", message: error.localizedDescription)
        }
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true

        let running = execution
        execution = nil

        if let running {
            await running.closeStdin()
            try? await Task.sleep(for: .milliseconds(250))
            await running.terminate(gracePeriod: .milliseconds(400))
        }

        readerTask?.cancel()
        readerTask = nil
        inboundContinuation.yield(.transportClosed(nil))
        inboundContinuation.finish()
    }

    // MARK: - Line-Delimited Framing & Stderr Capture

    private func pumpExecutionEvents(_ running: any RunningExecution) async {
        var stdoutDecoder = IncrementalUTF8Decoder()
        var stderrDecoder = IncrementalUTF8Decoder()
        var stdoutBuffer = ""
        var stderrBuffer = ""

        do {
            for try await event in running.events {
                if Task.isCancelled || isClosed { break }
                switch event {
                case .output(let stream, let data):
                    switch stream {
                    case .stdout:
                        stdoutBuffer.append(stdoutDecoder.decode(data))
                        if stdoutBuffer.utf8.count > Self.maxLineBytes {
                            let err = MCPError.protocolError("Stdio MCP server emitted a single line exceeding \(Self.maxLineBytes) bytes.")
                            handleProcessEnded(error: err)
                            return
                        }
                        while let newlineIndex = stdoutBuffer.firstIndex(of: "\n") {
                            var line = String(stdoutBuffer[..<newlineIndex])
                            stdoutBuffer.removeSubrange(...newlineIndex)
                            if line.hasSuffix("\r") { line.removeLast() }
                            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                inboundContinuation.yield(.jsonFrame(Data(trimmed.utf8)))
                            }
                        }

                    case .stderr:
                        stderrBuffer.append(stderrDecoder.decode(data))
                        while let newlineIndex = stderrBuffer.firstIndex(of: "\n") {
                            var line = String(stderrBuffer[..<newlineIndex])
                            stderrBuffer.removeSubrange(...newlineIndex)
                            if line.hasSuffix("\r") { line.removeLast() }
                            if !line.isEmpty {
                                inboundContinuation.yield(.stderrLine(redactor.redact(line)))
                            }
                        }
                    }

                case .exited(let exitCode, let signal):
                    flushRemainingBuffers(
                        stdoutBuffer: stdoutBuffer + stdoutDecoder.finish(),
                        stderrBuffer: stderrBuffer + stderrDecoder.finish()
                    )
                    let reason: String
                    if let signal {
                        reason = "Stdio MCP process terminated by signal \(signal)."
                    } else {
                        reason = "Stdio MCP process exited with code \(exitCode)."
                    }
                    handleProcessEnded(error: MCPError.transportError(code: "stdio_exited", message: reason))
                    return
                }
            }

            flushRemainingBuffers(
                stdoutBuffer: stdoutBuffer + stdoutDecoder.finish(),
                stderrBuffer: stderrBuffer + stderrDecoder.finish()
            )
            handleProcessEnded(error: MCPError.transportError(code: "stdio_eof", message: "Stdio MCP process stream ended."))
        } catch is CancellationError {
            return
        } catch {
            handleProcessEnded(error: MCPError.transportError(code: "stdio_io_error", message: error.localizedDescription))
        }
    }

    private func flushRemainingBuffers(stdoutBuffer: String, stderrBuffer: String) {
        let trimmedOut = stdoutBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedOut.isEmpty {
            inboundContinuation.yield(.jsonFrame(Data(trimmedOut.utf8)))
        }
        let trimmedErr = stderrBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedErr.isEmpty {
            inboundContinuation.yield(.stderrLine(redactor.redact(trimmedErr)))
        }
    }

    private func handleProcessEnded(error: MCPError?) {
        guard !isClosed else { return }
        isClosed = true
        execution = nil
        inboundContinuation.yield(.transportClosed(error))
        inboundContinuation.finish()
    }
}
