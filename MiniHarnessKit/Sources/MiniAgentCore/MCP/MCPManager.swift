import Foundation
import MiniRuntimeSPI

/// Single-source-of-truth lifecycle coordinator for all configured MCP servers (Streamable HTTP, Legacy SSE, and local stdio).
///
/// Guarantees:
/// - Single-flight per-server connect/reconnect (no duplicate sockets or child processes).
/// - Atomic server-scoped registration into `ToolRegistry` (including automatic `notifications/tools/list_changed` refresh).
/// - Strict scope isolation: local stdio servers only register into Workspace `ToolRegistry`, never into Pure Chat.
/// - Non-blocking broadcast snapshots via `StateBroadcaster<MCPSnapshot>`.
public actor MCPManager {
    public typealias WireTransportFactory = @Sendable (MCPServerConfiguration) throws -> any MCPWireTransport

    private struct ManagedServer {
        var config: MCPServerConfiguration
        var phase: MCPServerConnectionPhase
        var client: MCPClient?
        var notificationTask: Task<Void, Never>?
        var connectTask: Task<Void, Never>?
        var tools: [MCPToolDescriptor] = []
        var adapters: [MCPToolAdapter] = []
        var resources: [MCPResourceDescriptor] = []
        var resourceTemplates: [MCPResourceTemplate] = []
        var prompts: [MCPPromptDescriptor] = []
        var stderrTail: [String] = []
        var lastUpdatedAt: Date = Date()
        var pendingAuthMetadataURL: URL?
        var pendingAuthScopeHint: String?
    }

    private let toolRegistry: ToolRegistry
    private let httpTransport: any LLMHTTPTransport
    private let secretVault: any SecretVault
    private let redactor: Redactor
    private let oauthEngine: MCPOAuth2Engine
    private let runtimeProvider: @Sendable () -> (any ExecutionRuntime)?
    private let pureChatStorageLayout: WorkspaceStorageLayout?
    private let customTransportFactory: WireTransportFactory?

    private nonisolated let broadcaster: StateBroadcaster<MCPSnapshot>
    private var servers: [MCPServerID: ManagedServer] = [:]
    private var serverOrder: [MCPServerID] = []

    public init(
        toolRegistry: ToolRegistry,
        httpTransport: any LLMHTTPTransport = URLSessionHTTPTransport(),
        secretVault: any SecretVault,
        redactor: Redactor,
        oauthEngine: MCPOAuth2Engine,
        runtimeProvider: @escaping @Sendable () -> (any ExecutionRuntime)? = { nil },
        pureChatStorageLayout: WorkspaceStorageLayout? = nil,
        customTransportFactory: WireTransportFactory? = nil,
        initialConfigurations: [MCPServerConfiguration] = []
    ) {
        self.toolRegistry = toolRegistry
        self.httpTransport = httpTransport
        self.secretVault = secretVault
        self.redactor = redactor
        self.oauthEngine = oauthEngine
        self.runtimeProvider = runtimeProvider
        self.pureChatStorageLayout = pureChatStorageLayout
        self.customTransportFactory = customTransportFactory

        var initialStates: [MCPServerRuntimeState] = []
        for config in initialConfigurations {
            let phase: MCPServerConnectionPhase = config.isEnabled ? .disconnected : .disabled
            initialStates.append(MCPServerRuntimeState(config: config, phase: phase))
        }
        self.broadcaster = StateBroadcaster(initialState: MCPSnapshot(servers: initialStates))

        for config in initialConfigurations {
            let phase: MCPServerConnectionPhase = config.isEnabled ? .disconnected : .disabled
            self.servers[config.id] = ManagedServer(config: config, phase: phase)
            self.serverOrder.append(config.id)
        }
    }

    // MARK: - Multicast State Snapshot

    public nonisolated var currentSnapshot: MCPSnapshot {
        broadcaster.currentState
    }

    public nonisolated func subscribe(
        bufferingPolicy: AsyncStream<MCPSnapshot>.Continuation.BufferingPolicy = .bufferingNewest(32)
    ) -> AsyncStream<MCPSnapshot> {
        broadcaster.subscribe(bufferingPolicy: bufferingPolicy)
    }

    // MARK: - Configuration Sync

    /// Applies an authoritative list of server configurations:
    /// - Removes deleted servers and unregisters their tools cleanly.
    /// - Disconnects disabled or transport/auth-mutated servers.
    /// - Connects newly added/enabled/updated servers in parallel if `autoConnect` is true.
    public func applyConfigurations(
        _ configurations: [MCPServerConfiguration],
        autoConnect: Bool = false
    ) async {
        let newIDs = Set(configurations.map(\.id))
        let removedIDs = serverOrder.filter { !newIDs.contains($0) }

        for removedID in removedIDs {
            await teardownServer(serverID: removedID)
            servers.removeValue(forKey: removedID)
        }

        var toConnect: [MCPServerID] = []
        serverOrder = configurations.map(\.id)

        for config in configurations {
            if var existing = servers[config.id] {
                let transportChanged = existing.config.transport != config.transport
                let policyOrSlugChanged = existing.config.approvalPolicy != config.approvalPolicy
                    || existing.config.slug != config.slug
                    || existing.config.displayName != config.displayName
                    || existing.config.effectiveScope != config.effectiveScope

                existing.config = config
                existing.lastUpdatedAt = Date()

                if !config.isEnabled {
                    servers[config.id] = existing
                    await teardownServer(serverID: config.id)
                    servers[config.id]?.phase = .disabled
                } else if transportChanged {
                    servers[config.id] = existing
                    await teardownServer(serverID: config.id)
                    servers[config.id]?.phase = .disconnected
                    if autoConnect { toConnect.append(config.id) }
                } else if policyOrSlugChanged, existing.phase.isConnected, let client = existing.client {
                    servers[config.id] = existing
                    await rebuildAdaptersAndSyncRegistry(serverID: config.id, client: client)
                } else {
                    servers[config.id] = existing
                    if autoConnect && !existing.phase.isConnected && !existing.phase.isConnecting {
                        toConnect.append(config.id)
                    }
                }
            } else {
                let phase: MCPServerConnectionPhase = config.isEnabled ? .disconnected : .disabled
                servers[config.id] = ManagedServer(config: config, phase: phase)
                if autoConnect && config.isEnabled {
                    toConnect.append(config.id)
                }
            }
        }

        await syncResourceMetaToolsInRegistry()
        publishSnapshot()

        if !toConnect.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for id in toConnect {
                    group.addTask {
                        await self.connect(serverID: id)
                    }
                }
            }
        }
    }

    // MARK: - Connection Lifecycle (Single-Flight per Server)

    /// Connects all enabled servers in parallel with strict per-server fault isolation.
    public func connectAllEnabled(includeStdio: Bool = true) async {
        let targetIDs = serverOrder.filter { id in
            guard let entry = servers[id], entry.config.isEnabled else { return false }
            if !includeStdio && entry.config.transport.isStdio { return false }
            return !entry.phase.isConnected
        }
        guard !targetIDs.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            for id in targetIDs {
                group.addTask {
                    await self.connect(serverID: id)
                }
            }
        }
    }

    public func connect(serverID: MCPServerID) async {
        guard let existing = servers[serverID] else { return }
        guard existing.config.isEnabled else {
            servers[serverID]?.phase = .disabled
            publishSnapshot()
            return
        }
        if let activeTask = existing.connectTask {
            await activeTask.value
            return
        }
        if existing.phase.isConnected {
            return
        }

        let task = Task<Void, Never> {
            await self.performConnect(serverID: serverID)
        }
        servers[serverID]?.connectTask = task
        await task.value
        servers[serverID]?.connectTask = nil
    }

    public func disconnect(serverID: MCPServerID) async {
        guard servers[serverID] != nil else { return }
        await teardownServer(serverID: serverID)
        if let config = servers[serverID]?.config {
            servers[serverID]?.phase = config.isEnabled ? .disconnected : .disabled
            servers[serverID]?.lastUpdatedAt = Date()
        }
        await syncResourceMetaToolsInRegistry()
        publishSnapshot()
    }

    public func reconnect(serverID: MCPServerID) async {
        await disconnect(serverID: serverID)
        await connect(serverID: serverID)
    }

    public func disconnectAll() async {
        for id in serverOrder {
            await teardownServer(serverID: id)
            if let config = servers[id]?.config {
                servers[id]?.phase = config.isEnabled ? .disconnected : .disabled
            }
        }
        await syncResourceMetaToolsInRegistry()
        publishSnapshot()
    }

    /// Disconnects all local `stdio` MCP servers (cancelling in-flight connects and unregistering their tools)
    /// while leaving remote HTTP/SSE MCP servers completely undisturbed.
    public func disconnectLocalStdio() async {
        let stdioIDs = serverOrder.filter { servers[$0]?.config.transport.isStdio == true }
        guard !stdioIDs.isEmpty else { return }
        for id in stdioIDs {
            await teardownServer(serverID: id)
            if let config = servers[id]?.config {
                servers[id]?.phase = config.isEnabled ? .disconnected : .disabled
                servers[id]?.lastUpdatedAt = Date()
            }
        }
        await syncResourceMetaToolsInRegistry()
        publishSnapshot()
    }

    /// Connects all enabled local `stdio` MCP servers on demand once a local Linux runtime is active.
    public func connectEnabledLocalStdio() async {
        let stdioIDs = serverOrder.filter { id in
            guard let entry = servers[id],
                  entry.config.isEnabled,
                  entry.config.transport.isStdio else { return false }
            return !entry.phase.isConnected
        }
        guard !stdioIDs.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for id in stdioIDs {
                group.addTask {
                    await self.connect(serverID: id)
                }
            }
        }
    }

    /// Runs interactive OAuth 2.1 + PKCE sign-in (`ASWebAuthenticationSession` in App) and immediately connects on success.
    public func authorizeInteractive(serverID: MCPServerID) async throws {
        guard let entry = servers[serverID] else {
            throw MCPError.serverNotFound(serverID)
        }
        guard let serverURL = entry.config.transport.remoteURL,
              case .oauth2(let oauthConfig) = entry.config.transport.authConfiguration else {
            throw MCPError.invalidConfiguration("Server '\(entry.config.displayName)' is not configured for OAuth 2.1.")
        }

        let outcome = try await oauthEngine.authenticateInteractive(
            serverID: serverID,
            serverURL: serverURL,
            oauthConfig: oauthConfig,
            resourceMetadataURL: entry.pendingAuthMetadataURL,
            scopeHint: entry.pendingAuthScopeHint
        )

        // Keep in-memory OAuth clientID/secretKey immediately in sync after RFC 7591 Dynamic Client Registration
        // so subsequent token refreshes in the same app session carry the registered client_id.
        if let dynamicClient = outcome.dynamicClient, var current = servers[serverID]?.config {
            var updatedOAuth = oauthConfig
            updatedOAuth.clientID = dynamicClient.clientID
            if dynamicClient.clientSecret != nil {
                updatedOAuth.clientSecretKey = MCPOAuth2Engine.dynamicClientSecretKey(for: serverID)
            }
            switch current.transport {
            case .streamableHTTP(let url, _, let timeout):
                current.transport = .streamableHTTP(url: url, auth: .oauth2(updatedOAuth), requestTimeoutSeconds: timeout)
            case .legacySSE(let url, _, let timeout):
                current.transport = .legacySSE(url: url, auth: .oauth2(updatedOAuth), requestTimeoutSeconds: timeout)
            case .stdio:
                break
            }
            servers[serverID]?.config = current
        }

        servers[serverID]?.pendingAuthMetadataURL = nil
        servers[serverID]?.pendingAuthScopeHint = nil
        await reconnect(serverID: serverID)
    }

    /// Invoked on iOS foreground resume: pings connected servers and cleanly reconnects any dropped sockets/processes.
    public func handleDidEnterForeground() async {
        let connectedIDs = serverOrder.filter { servers[$0]?.phase.isConnected == true }
        guard !connectedIDs.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            for id in connectedIDs {
                group.addTask {
                    await self.verifyOrReconnectOnForeground(serverID: id)
                }
            }
        }
    }

    // MARK: - Resources & Prompts API (Used by Agent Meta-Tools & Composer UI)

    public func readResource(serverID: MCPServerID, uri: String) async throws -> [MCPResourceContent] {
        guard let entry = servers[serverID] else {
            throw MCPError.serverNotFound(serverID)
        }
        guard entry.phase.isConnected, let client = entry.client else {
            throw MCPError.notConnected(entry.config.displayName)
        }
        return try await client.readResource(uri: uri)
    }

    public func readResource(
        serverIdentifier: String,
        uri: String,
        remoteOnly: Bool = false
    ) async throws -> [MCPResourceContent] {
        let lowered = serverIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched = serverOrder.compactMap { servers[$0] }.first { entry in
            guard entry.phase.isConnected else { return false }
            if remoteOnly && !(entry.config.transport.isRemote && entry.config.effectiveScope == .workspaceAndPureChat) {
                return false
            }
            return entry.config.slug.lowercased() == lowered
                || entry.config.displayName.lowercased() == lowered
                || entry.config.id.uuidString == lowered
        }
        guard let matched, let client = matched.client else {
            throw MCPError.notConnected(serverIdentifier)
        }
        return try await client.readResource(uri: uri)
    }

    public func getPrompt(
        serverID: MCPServerID,
        name: String,
        arguments: [String: String] = [:]
    ) async throws -> MCPPromptResult {
        guard let entry = servers[serverID] else {
            throw MCPError.serverNotFound(serverID)
        }
        guard entry.phase.isConnected, let client = entry.client else {
            throw MCPError.notConnected(entry.config.displayName)
        }
        return try await client.getPrompt(name: name, arguments: arguments)
    }

    public func formatAvailableResourcesText(filterServer: String?, remoteOnly: Bool) -> String {
        let filterLower = filterServer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var lines: [String] = []

        for id in serverOrder {
            guard let entry = servers[id], entry.phase.isConnected else { continue }
            if remoteOnly && !(entry.config.transport.isRemote && entry.config.effectiveScope == .workspaceAndPureChat) {
                continue
            }
            if let filterLower, !filterLower.isEmpty {
                let matches = entry.config.slug.lowercased() == filterLower
                    || entry.config.displayName.lowercased() == filterLower
                if !matches { continue }
            }
            guard !entry.resources.isEmpty || !entry.resourceTemplates.isEmpty else { continue }

            lines.append("## Server: \(entry.config.displayName) (slug: `\(entry.config.slug)`)")
            for res in entry.resources {
                var desc = "- `\(res.uri)` — \(res.displayTitle)"
                if let mime = res.mimeType { desc += " [\(mime)]" }
                if let d = res.description, !d.isEmpty { desc += ": \(d)" }
                lines.append(desc)
            }
            for tpl in entry.resourceTemplates {
                var desc = "- Template `\(tpl.uriTemplate)` — \(tpl.displayTitle)"
                if let mime = tpl.mimeType { desc += " [\(mime)]" }
                if let d = tpl.description, !d.isEmpty { desc += ": \(d)" }
                lines.append(desc)
            }
        }

        if lines.isEmpty {
            return "No MCP resources are currently advertised by connected servers."
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Pure Chat Remote-Only Tool Surface

    public func makePureChatToolExecutor(
        policyEngine: PolicyEngine,
        loopDetector: ToolLoopDetector
    ) -> RemoteMCPToolExecutor {
        RemoteMCPToolExecutor(
            manager: self,
            policyEngine: policyEngine,
            loopDetector: loopDetector,
            redactor: redactor
        )
    }

    public func pureChatToolDefinitions() -> [ToolDefinition] {
        var defs: [ToolDefinition] = []
        var hasRemoteResources = false

        for id in serverOrder {
            guard let entry = servers[id],
                  entry.phase.isConnected,
                  entry.config.transport.isRemote,
                  entry.config.effectiveScope == .workspaceAndPureChat else {
                continue
            }
            defs.append(contentsOf: entry.adapters.map(\.definition))
            if case .connected(let info) = entry.phase, info.capabilities.supportsResources {
                hasRemoteResources = true
            }
        }

        if hasRemoteResources {
            defs.append(MCPListResourcesTool(manager: self, remoteOnly: true).definition)
            defs.append(MCPReadResourceTool(manager: self, remoteOnly: true).definition)
        }

        return defs.sorted { $0.name < $1.name }
    }

    public func resolvePureChatToolBinding(wireName: String) -> RemoteMCPToolBinding? {
        if wireName == MCPListResourcesTool.toolName {
            let tool = MCPListResourcesTool(manager: self, remoteOnly: true)
            let mgr = self
            return RemoteMCPToolBinding(
                definition: tool.definition,
                scopeKey: "tool:\(MCPListResourcesTool.toolName)",
                summaryBuilder: { _ in "List remote MCP resources" },
                executor: { _, _, argumentsJSON, _ in
                    struct Args: Decodable { let server: String? }
                    let args = try ToolArgumentDecoder.decode(Args.self, from: argumentsJSON, toolName: MCPListResourcesTool.toolName)
                    let text = await mgr.formatAvailableResourcesText(filterServer: args.server, remoteOnly: true)
                    return ToolOutputPayload(text: text)
                }
            )
        }

        if wireName == MCPReadResourceTool.toolName {
            let tool = MCPReadResourceTool(manager: self, remoteOnly: true)
            let mgr = self
            return RemoteMCPToolBinding(
                definition: tool.definition,
                scopeKey: "tool:\(MCPReadResourceTool.toolName)",
                summaryBuilder: { args in "Read remote MCP resource (\(args.prefix(100)))" },
                executor: { _, _, argumentsJSON, _ in
                    struct Args: Decodable { let server: String; let uri: String }
                    let args = try ToolArgumentDecoder.decode(Args.self, from: argumentsJSON, toolName: MCPReadResourceTool.toolName)
                    do {
                        let contents = try await mgr.readResource(serverIdentifier: args.server, uri: args.uri, remoteOnly: true)
                        return ToolOutputPayload(text: MCPReadResourceTool.formatContents(contents))
                    } catch let error as MCPError {
                        return ToolOutputPayload(text: error.localizedDescription, isError: true, errorCode: error.errorCode)
                    }
                }
            )
        }

        for id in serverOrder {
            guard let entry = servers[id],
                  entry.phase.isConnected,
                  entry.config.transport.isRemote,
                  entry.config.effectiveScope == .workspaceAndPureChat,
                  let client = entry.client else {
                continue
            }
            if let adapter = entry.adapters.first(where: { $0.definition.name == wireName }) {
                let serverDisplayName = entry.config.displayName
                let remoteToolName = adapter.remoteToolName
                let scopeKey = "mcp:\(entry.config.id.uuidString):\(remoteToolName)"
                return RemoteMCPToolBinding(
                    definition: adapter.definition,
                    scopeKey: scopeKey,
                    summaryBuilder: { args in
                        let preview = args.count > 120 ? "\(args.prefix(120))…" : args
                        return "\(serverDisplayName) · \(remoteToolName)(\(preview))"
                    },
                    executor: { callID, sessionID, argumentsJSON, emitProgress in
                        do {
                            let result = try await client.callTool(
                                name: remoteToolName,
                                argumentsJSON: argumentsJSON
                            ) { update in
                                let msg = update.message ?? "\(remoteToolName): \(Int(update.progress))"
                                await emitProgress(.statusMessage(callID: callID, message: msg))
                            }
                            return await MCPToolAdapter.formatToolResult(
                                result,
                                callID: callID,
                                sessionID: sessionID,
                                fileSystem: nil,
                                pureChatStorageLayout: self.pureChatStorageLayout
                            )
                        } catch let error as MCPError {
                            return ToolOutputPayload(
                                text: error.localizedDescription,
                                isError: true,
                                errorCode: error.errorCode
                            )
                        }
                    }
                )
            }
        }
        return nil
    }

    // MARK: - Internal Connection & Refresh Pipeline

    private func performConnect(serverID: MCPServerID) async {
        guard let config = servers[serverID]?.config, config.isEnabled else { return }

        servers[serverID]?.phase = .connecting
        servers[serverID]?.lastUpdatedAt = Date()
        publishSnapshot()

        let wireTransport: any MCPWireTransport
        do {
            wireTransport = try makeWireTransport(for: config)
        } catch let error as MCPError {
            applyConnectionError(error, for: serverID, client: nil)
            return
        } catch {
            applyConnectionError(
                MCPError.transportError(code: "transport_init_failed", message: error.localizedDescription),
                for: serverID,
                client: nil
            )
            return
        }

        let timeoutSeconds: TimeInterval = switch config.transport {
        case .streamableHTTP(_, _, let t), .legacySSE(_, _, let t): t
        case .stdio(_, _, _, _, _, let t): t
        }
        let client = MCPClient(transport: wireTransport, defaultTimeoutSeconds: timeoutSeconds)

        do {
            let info = try await client.connect()
            guard servers[serverID]?.config.isEnabled == true else {
                await client.disconnect()
                return
            }

            let tools = try await client.listTools()
            let resources = try await client.listResources()
            let templates = try await client.listResourceTemplates()
            let prompts = try await client.listPrompts()
            let stderr = await client.stderrLines

            let adapters = tools.map { descriptor in
                MCPToolAdapter(
                    serverID: config.id,
                    serverDisplayName: config.displayName,
                    serverSlug: config.slug,
                    descriptor: descriptor,
                    approvalPolicy: config.approvalPolicy,
                    client: client
                )
            }

            try await toolRegistry.replaceMCPTools(forServerID: serverID, tools: adapters)

            let notifTask = Task { [weak self] in
                for await notification in client.notifications {
                    if Task.isCancelled { break }
                    await self?.handleNotification(notification, from: serverID, client: client)
                }
            }

            servers[serverID]?.client = client
            servers[serverID]?.notificationTask = notifTask
            servers[serverID]?.phase = .connected(info)
            servers[serverID]?.tools = tools
            servers[serverID]?.adapters = adapters
            servers[serverID]?.resources = resources
            servers[serverID]?.resourceTemplates = templates
            servers[serverID]?.prompts = prompts
            servers[serverID]?.stderrTail = stderr
            servers[serverID]?.pendingAuthMetadataURL = nil
            servers[serverID]?.pendingAuthScopeHint = nil
            servers[serverID]?.lastUpdatedAt = Date()

            await syncResourceMetaToolsInRegistry()
            publishSnapshot()
        } catch let error as MCPError {
            let stderr = await client.stderrLines
            await client.disconnect()
            servers[serverID]?.stderrTail = stderr
            applyConnectionError(error, for: serverID, client: nil)
        } catch is CancellationError {
            await client.disconnect()
            if servers[serverID]?.config.isEnabled == true {
                servers[serverID]?.phase = .disconnected
                publishSnapshot()
            }
        } catch {
            let stderr = await client.stderrLines
            await client.disconnect()
            servers[serverID]?.stderrTail = stderr
            applyConnectionError(
                MCPError.transportError(code: "connect_failed", message: error.localizedDescription),
                for: serverID,
                client: nil
            )
        }
    }

    private func applyConnectionError(_ error: MCPError, for serverID: MCPServerID, client: MCPClient?) {
        guard servers[serverID] != nil else { return }
        switch error {
        case .authRequired(let reason, let metadataURL, let scopeHint):
            servers[serverID]?.phase = .authRequired(reason: reason)
            servers[serverID]?.pendingAuthMetadataURL = metadataURL
            servers[serverID]?.pendingAuthScopeHint = scopeHint
        default:
            servers[serverID]?.phase = .failed(code: error.errorCode, message: error.localizedDescription)
        }
        servers[serverID]?.lastUpdatedAt = Date()
        publishSnapshot()
    }

    private func handleNotification(
        _ notification: MCPServerNotification,
        from serverID: MCPServerID,
        client: MCPClient
    ) async {
        guard servers[serverID]?.client === client else { return }
        do {
            switch notification {
            case .toolsListChanged:
                let tools = try await client.listTools()
                servers[serverID]?.tools = tools
                await rebuildAdaptersAndSyncRegistry(serverID: serverID, client: client)
            case .resourcesListChanged:
                let resources = try await client.listResources()
                let templates = try await client.listResourceTemplates()
                servers[serverID]?.resources = resources
                servers[serverID]?.resourceTemplates = templates
                servers[serverID]?.lastUpdatedAt = Date()
                publishSnapshot()
            case .promptsListChanged:
                let prompts = try await client.listPrompts()
                servers[serverID]?.prompts = prompts
                servers[serverID]?.lastUpdatedAt = Date()
                publishSnapshot()
            case .resourceUpdated, .loggingMessage:
                break
            }
        } catch let error as MCPError {
            applyConnectionError(error, for: serverID, client: client)
        } catch {
            applyConnectionError(
                MCPError.transportError(code: "refresh_failed", message: error.localizedDescription),
                for: serverID,
                client: client
            )
        }
    }

    private func rebuildAdaptersAndSyncRegistry(serverID: MCPServerID, client: MCPClient) async {
        guard let entry = servers[serverID] else { return }
        let adapters = entry.tools.map { descriptor in
            MCPToolAdapter(
                serverID: entry.config.id,
                serverDisplayName: entry.config.displayName,
                serverSlug: entry.config.slug,
                descriptor: descriptor,
                approvalPolicy: entry.config.approvalPolicy,
                client: client
            )
        }
        do {
            try await toolRegistry.replaceMCPTools(forServerID: serverID, tools: adapters)
            servers[serverID]?.adapters = adapters
            servers[serverID]?.lastUpdatedAt = Date()
            publishSnapshot()
        } catch {
            servers[serverID]?.phase = .failed(code: "tool_registration_conflict", message: error.localizedDescription)
            publishSnapshot()
        }
    }

    private func verifyOrReconnectOnForeground(serverID: MCPServerID) async {
        guard let entry = servers[serverID],
              entry.phase.isConnected,
              let client = entry.client else {
            return
        }
        do {
            try await client.ping(timeoutSeconds: 5)
        } catch {
            await reconnect(serverID: serverID)
        }
    }

    private func teardownServer(serverID: MCPServerID) async {
        guard var entry = servers[serverID] else { return }
        entry.connectTask?.cancel()
        entry.connectTask = nil
        entry.notificationTask?.cancel()
        entry.notificationTask = nil
        let client = entry.client
        entry.client = nil
        entry.tools = []
        entry.adapters = []
        entry.resources = []
        entry.resourceTemplates = []
        entry.prompts = []
        servers[serverID] = entry

        await toolRegistry.unregisterMCPTools(forServerID: serverID)
        if let client {
            await client.disconnect()
        }
    }

    private func syncResourceMetaToolsInRegistry() async {
        let hasAnyResourceServer = serverOrder.contains { id in
            guard let entry = servers[id], case .connected(let info) = entry.phase else { return false }
            return info.capabilities.supportsResources
        }
        if hasAnyResourceServer {
            let metaTools: [any AgentTool] = [
                MCPListResourcesTool(manager: self, remoteOnly: false),
                MCPReadResourceTool(manager: self, remoteOnly: false),
            ]
            try? await toolRegistry.setMCPResourceMetaTools(metaTools)
        } else {
            try? await toolRegistry.setMCPResourceMetaTools([])
        }
    }

    private func makeWireTransport(for config: MCPServerConfiguration) throws -> any MCPWireTransport {
        if let customTransportFactory {
            return try customTransportFactory(config)
        }

        switch config.transport {
        case .streamableHTTP(let url, let auth, let timeout):
            return StreamableHTTPMCPTransport(
                serverID: config.id,
                endpointURL: url,
                auth: auth,
                requestTimeoutSeconds: timeout,
                httpTransport: httpTransport,
                secretVault: secretVault,
                oauthEngine: oauthEngine,
                redactor: redactor
            )

        case .legacySSE(let url, let auth, let timeout):
            return LegacySSEMCPTransport(
                serverID: config.id,
                sseURL: url,
                auth: auth,
                requestTimeoutSeconds: timeout,
                httpTransport: httpTransport,
                secretVault: secretVault,
                oauthEngine: oauthEngine,
                redactor: redactor
            )

        case .stdio(let command, let arguments, let workingDirectory, let environment, let secretEnvKeys, _):
            guard let runtime = runtimeProvider() else {
                throw MCPError.runtimeUnavailable(
                    "Local stdio MCP servers require a local Linux runtime, which is currently unavailable on this device."
                )
            }
            return StdioMCPTransport(
                serverID: config.id,
                command: command,
                arguments: arguments,
                workingDirectory: workingDirectory,
                environment: environment,
                secretEnvironmentKeys: secretEnvKeys,
                runtime: runtime,
                secretVault: secretVault,
                redactor: redactor
            )
        }
    }

    private func publishSnapshot() {
        var states: [MCPServerRuntimeState] = []
        states.reserveCapacity(serverOrder.count)

        for id in serverOrder {
            guard let entry = servers[id] else { continue }
            states.append(
                MCPServerRuntimeState(
                    config: entry.config,
                    phase: entry.phase,
                    tools: entry.tools,
                    resources: entry.resources,
                    resourceTemplates: entry.resourceTemplates,
                    prompts: entry.prompts,
                    stderrTail: entry.stderrTail,
                    lastUpdatedAt: entry.lastUpdatedAt
                )
            )
        }

        broadcaster.send(MCPSnapshot(servers: states))
    }
}
