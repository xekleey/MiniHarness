import Foundation
import MiniRuntimeSPI

// MARK: - Protocol Versions

public enum MCPProtocolVersion {
    public static let v2025_06_18 = "2025-06-18"
    public static let v2025_03_26 = "2025-03-26"
    public static let v2024_11_05 = "2024-11-05"

    /// Latest MCP protocol version advertised by MiniHarness during `initialize`.
    public static let preferred = v2025_06_18
    /// Ordered set of protocol versions supported by MiniHarness.
    public static let supported: [String] = [v2025_06_18, v2025_03_26, v2024_11_05]
}

// MARK: - Identifiers & Server Configuration

public struct MCPServerID: Sendable, Hashable, Codable, CustomStringConvertible {
    public let rawValue: UUID

    public init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public init?(uuidString: String) {
        guard let uuid = UUID(uuidString: uuidString) else { return nil }
        self.rawValue = uuid
    }

    public var uuidString: String { rawValue.uuidString.lowercased() }
    public var description: String { uuidString }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let uuid = UUID(uuidString: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid MCPServerID UUID string: \(raw)"
            )
        }
        self.rawValue = uuid
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(uuidString)
    }
}

public enum MCPServerScope: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    /// Available in both Workspace Agent sessions and Pure Chat conversations (remote transports only).
    case workspaceAndPureChat
    /// Restricted to Workspace Agent sessions only (mandatory for local stdio servers).
    case workspaceOnly
}

public enum MCPApprovalPolicy: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    /// Derives risk level and concurrency trait from MCP `ToolAnnotations` (`readOnlyHint`, `destructiveHint`).
    case useAnnotations
    /// Treats every tool on this server as `.high` risk regardless of server-claimed annotations.
    case alwaysAsk
    /// Maps non-destructive tools to `.low` risk while keeping destructive tools at `.high`.
    case autoAllowNonDestructive
}

public struct MCPOAuthConfiguration: Sendable, Codable, Equatable, Hashable {
    public static let defaultCallbackScheme = "miniharness"
    public static let defaultRedirectURI = "miniharness://oauth/mcp/callback"

    /// Optional static OAuth client ID (if nil, RFC 7591 Dynamic Client Registration is attempted).
    public var clientID: String?
    /// Optional Keychain key holding a static or dynamically registered `client_secret`.
    public var clientSecretKey: String?
    /// Optional explicit scopes (space-separated or array); when empty, discovered scopes are used.
    public var scopes: [String]
    /// Optional override for OAuth Authorization Endpoint (skips RFC 9728/8414 discovery when paired with `tokenEndpoint`).
    public var authorizationEndpoint: URL?
    /// Optional override for OAuth Token Endpoint.
    public var tokenEndpoint: URL?
    /// Redirect URI registered in Info.plist (`miniharness://oauth/mcp/callback`).
    public var redirectURI: String

    public init(
        clientID: String? = nil,
        clientSecretKey: String? = nil,
        scopes: [String] = [],
        authorizationEndpoint: URL? = nil,
        tokenEndpoint: URL? = nil,
        redirectURI: String = MCPOAuthConfiguration.defaultRedirectURI
    ) {
        self.clientID = clientID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.clientSecretKey = clientSecretKey?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.scopes = scopes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.redirectURI = redirectURI
    }

    public var callbackScheme: String {
        URL(string: redirectURI)?.scheme ?? Self.defaultCallbackScheme
    }
}

public enum MCPAuthConfiguration: Sendable, Codable, Equatable, Hashable {
    case none
    case bearer(secretKey: String)
    case customHeaders(
        plainHeaders: [String: String] = [:],
        /// Maps HTTP header name -> `SecretVault` key name.
        secretHeaderKeys: [String: String] = [:]
    )
    case oauth2(MCPOAuthConfiguration)

    public var isOAuth2: Bool {
        if case .oauth2 = self { return true }
        return false
    }
}

public enum MCPTransportConfiguration: Sendable, Codable, Equatable, Hashable {
    /// MCP Streamable HTTP transport (`2025-03-26` / `2025-06-18`).
    case streamableHTTP(
        url: URL,
        auth: MCPAuthConfiguration = .none,
        requestTimeoutSeconds: TimeInterval = 30
    )
    /// MCP Legacy HTTP+SSE transport (`2024-11-05`).
    case legacySSE(
        url: URL,
        auth: MCPAuthConfiguration = .none,
        requestTimeoutSeconds: TimeInterval = 30
    )
    /// Local stdio MCP server executed inside `ExecutionRuntime` (iSH Linux).
    case stdio(
        command: String,
        arguments: [String] = [],
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        /// Maps guest process environment variable name -> `SecretVault` key name.
        secretEnvironmentKeys: [String: String] = [:],
        startupTimeoutSeconds: TimeInterval = 20
    )

    public var isRemote: Bool {
        switch self {
        case .streamableHTTP, .legacySSE: return true
        case .stdio: return false
        }
    }

    public var isStdio: Bool { !isRemote }

    public var remoteURL: URL? {
        switch self {
        case .streamableHTTP(let url, _, _), .legacySSE(let url, _, _):
            return url
        case .stdio:
            return nil
        }
    }

    public var authConfiguration: MCPAuthConfiguration? {
        switch self {
        case .streamableHTTP(_, let auth, _), .legacySSE(_, let auth, _):
            return auth
        case .stdio:
            return nil
        }
    }

    public var transportBadgeLabel: String {
        switch self {
        case .streamableHTTP: return "HTTP"
        case .legacySSE: return "SSE"
        case .stdio: return "stdio"
        }
    }
}

public struct MCPServerConfiguration: Sendable, Codable, Equatable, Hashable, Identifiable {
    public let id: MCPServerID
    public var displayName: String
    /// Sanitized deterministic namespace slug (`[a-z0-9_-]`, max 20 chars) used in tool wire names.
    public var slug: String
    public var transport: MCPTransportConfiguration
    public var isEnabled: Bool
    public var scope: MCPServerScope
    public var approvalPolicy: MCPApprovalPolicy
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: MCPServerID = MCPServerID(),
        displayName: String,
        slug: String? = nil,
        transport: MCPTransportConfiguration,
        isEnabled: Bool = true,
        scope: MCPServerScope? = nil,
        approvalPolicy: MCPApprovalPolicy = .useAnnotations,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.displayName = trimmedName.isEmpty ? "MCP Server" : trimmedName
        self.slug = MCPToolNameCodec.sanitizeSlug(slug ?? self.displayName, fallbackID: id)
        self.transport = transport
        self.isEnabled = isEnabled
        // Local stdio servers are strictly workspace-only (Pure Chat never touches ExecutionRuntime).
        if transport.isStdio {
            self.scope = .workspaceOnly
        } else {
            self.scope = scope ?? .workspaceAndPureChat
        }
        self.approvalPolicy = approvalPolicy
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Effective scope enforcing the invariant that stdio servers never leak into Pure Chat.
    public var effectiveScope: MCPServerScope {
        transport.isStdio ? .workspaceOnly : scope
    }
}

// MARK: - MCP Protocol Capability & Entity Models

public struct MCPImplementationInfo: Sendable, Codable, Equatable, Hashable {
    public let name: String
    public let version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

public struct MCPServerCapabilities: Sendable, Codable, Equatable, Hashable {
    public let supportsTools: Bool
    public let toolsListChanged: Bool
    public let supportsResources: Bool
    public let resourcesSubscribe: Bool
    public let resourcesListChanged: Bool
    public let supportsPrompts: Bool
    public let promptsListChanged: Bool

    public init(
        supportsTools: Bool = false,
        toolsListChanged: Bool = false,
        supportsResources: Bool = false,
        resourcesSubscribe: Bool = false,
        resourcesListChanged: Bool = false,
        supportsPrompts: Bool = false,
        promptsListChanged: Bool = false
    ) {
        self.supportsTools = supportsTools
        self.toolsListChanged = toolsListChanged
        self.supportsResources = supportsResources
        self.resourcesSubscribe = resourcesSubscribe
        self.resourcesListChanged = resourcesListChanged
        self.supportsPrompts = supportsPrompts
        self.promptsListChanged = promptsListChanged
    }
}

public struct MCPConnectedServerInfo: Sendable, Codable, Equatable, Hashable {
    public let protocolVersion: String
    public let serverInfo: MCPImplementationInfo
    public let capabilities: MCPServerCapabilities
    public let instructions: String?
    public let connectedAt: Date

    public init(
        protocolVersion: String,
        serverInfo: MCPImplementationInfo,
        capabilities: MCPServerCapabilities,
        instructions: String? = nil,
        connectedAt: Date = Date()
    ) {
        self.protocolVersion = protocolVersion
        self.serverInfo = serverInfo
        self.capabilities = capabilities
        self.instructions = instructions
        self.connectedAt = connectedAt
    }
}

// MARK: - Tools

public struct MCPToolAnnotations: Sendable, Codable, Equatable, Hashable {
    public let title: String?
    public let readOnlyHint: Bool?
    public let destructiveHint: Bool?
    public let idempotentHint: Bool?
    public let openWorldHint: Bool?

    public init(
        title: String? = nil,
        readOnlyHint: Bool? = nil,
        destructiveHint: Bool? = nil,
        idempotentHint: Bool? = nil,
        openWorldHint: Bool? = nil
    ) {
        self.title = title
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }
}

public struct MCPToolDescriptor: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { name }
    public let name: String
    public let title: String?
    public let description: String
    public let inputSchema: JSONValue
    public let annotations: MCPToolAnnotations?

    public init(
        name: String,
        title: String? = nil,
        description: String = "",
        inputSchema: JSONValue = JSONValue.objectSchema(properties: [:]),
        annotations: MCPToolAnnotations? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
    }

    public var displayTitle: String {
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        if let t = annotations?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        return name
    }

    /// Maps MCP ToolAnnotations + server approval policy cleanly into MiniHarness governance traits.
    public func resolvedTraits(policy: MCPApprovalPolicy) -> (concurrency: ToolConcurrencyTrait, risk: RiskLevel) {
        let isReadOnly = annotations?.readOnlyHint == true
        let isNonDestructive = annotations?.destructiveHint == false

        switch policy {
        case .alwaysAsk:
            return (isReadOnly ? .readOnly : .exclusive, .high)
        case .useAnnotations:
            if isReadOnly {
                return (.readOnly, .low)
            } else if isNonDestructive {
                return (.exclusive, .medium)
            } else {
                return (.exclusive, .high)
            }
        case .autoAllowNonDestructive:
            if isReadOnly {
                return (.readOnly, .low)
            } else if isNonDestructive {
                return (.exclusive, .low)
            } else {
                return (.exclusive, .high)
            }
        }
    }
}

public enum MCPContentBlock: Sendable, Codable, Equatable, Hashable {
    case text(String)
    case image(dataBase64: String, mimeType: String)
    case audio(dataBase64: String, mimeType: String)
    case resource(MCPResourceContent)
    case resourceLink(
        uri: String,
        name: String,
        title: String? = nil,
        description: String? = nil,
        mimeType: String? = nil
    )
}

public struct MCPToolCallResult: Sendable, Codable, Equatable, Hashable {
    public let content: [MCPContentBlock]
    public let structuredContent: JSONValue?
    public let isError: Bool

    public init(
        content: [MCPContentBlock],
        structuredContent: JSONValue? = nil,
        isError: Bool = false
    ) {
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
    }
}

// MARK: - Resources

public struct MCPResourceDescriptor: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { uri }
    public let uri: String
    public let name: String
    public let title: String?
    public let description: String?
    public let mimeType: String?
    public let size: Int64?

    public init(
        uri: String,
        name: String,
        title: String? = nil,
        description: String? = nil,
        mimeType: String? = nil,
        size: Int64? = nil
    ) {
        self.uri = uri
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
        self.size = size
    }

    public var displayTitle: String {
        title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? name
    }
}

public struct MCPResourceTemplate: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { uriTemplate }
    public let uriTemplate: String
    public let name: String
    public let title: String?
    public let description: String?
    public let mimeType: String?

    public init(
        uriTemplate: String,
        name: String,
        title: String? = nil,
        description: String? = nil,
        mimeType: String? = nil
    ) {
        self.uriTemplate = uriTemplate
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
    }

    public var displayTitle: String {
        title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? name
    }
}

public struct MCPResourceContent: Sendable, Codable, Equatable, Hashable {
    public let uri: String
    public let mimeType: String?
    public let text: String?
    public let blobBase64: String?

    public init(
        uri: String,
        mimeType: String? = nil,
        text: String? = nil,
        blobBase64: String? = nil
    ) {
        self.uri = uri
        self.mimeType = mimeType
        self.text = text
        self.blobBase64 = blobBase64
    }
}

// MARK: - Prompts

public struct MCPPromptArgument: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String?
    public let required: Bool

    public init(name: String, description: String? = nil, required: Bool = false) {
        self.name = name
        self.description = description
        self.required = required
    }
}

public struct MCPPromptDescriptor: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { name }
    public let name: String
    public let title: String?
    public let description: String?
    public let arguments: [MCPPromptArgument]

    public init(
        name: String,
        title: String? = nil,
        description: String? = nil,
        arguments: [MCPPromptArgument] = []
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.arguments = arguments
    }

    public var displayTitle: String {
        title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? name
    }
}

public struct MCPPromptMessage: Sendable, Codable, Equatable, Hashable {
    public let role: String
    public let content: MCPContentBlock

    public init(role: String, content: MCPContentBlock) {
        self.role = role
        self.content = content
    }
}

public struct MCPPromptResult: Sendable, Codable, Equatable, Hashable {
    public let description: String?
    public let messages: [MCPPromptMessage]

    public init(description: String? = nil, messages: [MCPPromptMessage]) {
        self.description = description
        self.messages = messages
    }
}

// MARK: - Notifications & Progress

public struct MCPProgressUpdate: Sendable, Equatable, Hashable {
    public let progressToken: String
    public let progress: Double
    public let total: Double?
    public let message: String?

    public init(progressToken: String, progress: Double, total: Double? = nil, message: String? = nil) {
        self.progressToken = progressToken
        self.progress = progress
        self.total = total
        self.message = message
    }
}

public enum MCPServerNotification: Sendable, Equatable, Hashable {
    case toolsListChanged
    case resourcesListChanged
    case resourceUpdated(uri: String)
    case promptsListChanged
    case loggingMessage(level: String, logger: String?, message: String)
}

// MARK: - Manager Runtime State & Snapshot

public enum MCPServerConnectionPhase: Sendable, Codable, Equatable, Hashable {
    case disabled
    case disconnected
    case connecting
    case authRequired(reason: String)
    case connected(MCPConnectedServerInfo)
    case failed(code: String, message: String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    public var needsAuthorization: Bool {
        if case .authRequired = self { return true }
        return false
    }
}

public struct MCPServerRuntimeState: Sendable, Equatable, Identifiable {
    public var id: MCPServerID { config.id }
    public let config: MCPServerConfiguration
    public let phase: MCPServerConnectionPhase
    public let tools: [MCPToolDescriptor]
    public let resources: [MCPResourceDescriptor]
    public let resourceTemplates: [MCPResourceTemplate]
    public let prompts: [MCPPromptDescriptor]
    public let stderrTail: [String]
    public let lastUpdatedAt: Date

    public init(
        config: MCPServerConfiguration,
        phase: MCPServerConnectionPhase,
        tools: [MCPToolDescriptor] = [],
        resources: [MCPResourceDescriptor] = [],
        resourceTemplates: [MCPResourceTemplate] = [],
        prompts: [MCPPromptDescriptor] = [],
        stderrTail: [String] = [],
        lastUpdatedAt: Date = Date()
    ) {
        self.config = config
        self.phase = phase
        self.tools = tools
        self.resources = resources
        self.resourceTemplates = resourceTemplates
        self.prompts = prompts
        self.stderrTail = stderrTail
        self.lastUpdatedAt = lastUpdatedAt
    }
}

public struct MCPSnapshot: Sendable, Equatable {
    public let servers: [MCPServerRuntimeState]

    public init(servers: [MCPServerRuntimeState] = []) {
        self.servers = servers
    }

    public var connectedCount: Int {
        servers.filter { $0.phase.isConnected }.count
    }

    public var enabledCount: Int {
        servers.filter { $0.config.isEnabled }.count
    }

    public func connectedServers(forPureChat: Bool) -> [MCPServerRuntimeState] {
        servers.filter { state in
            guard state.phase.isConnected else { return false }
            if forPureChat {
                return state.config.transport.isRemote && state.config.effectiveScope == .workspaceAndPureChat
            }
            return true
        }
    }

    public static let empty = MCPSnapshot()
}

// MARK: - Structured MCP Errors

public enum MCPError: Error, Sendable, Equatable, LocalizedError {
    case serverNotFound(MCPServerID)
    case serverDisabled(String)
    case notConnected(String)
    case invalidConfiguration(String)
    case runtimeUnavailable(String)
    case authRequired(reason: String, resourceMetadataURL: URL? = nil, scopeHint: String? = nil)
    case oauthError(code: String, message: String)
    case transportRejectedStreamableHTTP(statusCode: Int, detail: String)
    case sessionExpired(String)
    case transportError(code: String, message: String)
    case protocolError(String)
    case jsonRPCError(code: Int, message: String, data: JSONValue? = nil)
    case timeout(operation: String, seconds: TimeInterval)
    case capabilityUnsupported(String)

    public var errorCode: String {
        switch self {
        case .serverNotFound: return "mcp_server_not_found"
        case .serverDisabled: return "mcp_server_disabled"
        case .notConnected: return "mcp_not_connected"
        case .invalidConfiguration: return "mcp_invalid_config"
        case .runtimeUnavailable: return "mcp_runtime_unavailable"
        case .authRequired: return "mcp_auth_required"
        case .oauthError(let code, _): return "mcp_oauth_\(code)"
        case .transportRejectedStreamableHTTP: return "mcp_streamable_http_rejected"
        case .sessionExpired: return "mcp_session_expired"
        case .transportError(let code, _): return code
        case .protocolError: return "mcp_protocol_error"
        case .jsonRPCError(let code, _, _): return "mcp_jsonrpc_\(code)"
        case .timeout: return "mcp_timeout"
        case .capabilityUnsupported: return "mcp_capability_unsupported"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .serverNotFound(let id):
            return "MCP server '\(id)' does not exist."
        case .serverDisabled(let name):
            return "MCP server '\(name)' is disabled."
        case .notConnected(let name):
            return "MCP server '\(name)' is not connected."
        case .invalidConfiguration(let detail):
            return "Invalid MCP configuration: \(detail)"
        case .runtimeUnavailable(let detail):
            return "Local Linux runtime unavailable for stdio MCP server: \(detail)"
        case .authRequired(let reason, _, _):
            return "Authorization required: \(reason)"
        case .oauthError(let code, let message):
            return "OAuth error [\(code)]: \(message)"
        case .transportRejectedStreamableHTTP(let status, let detail):
            return "Server rejected Streamable HTTP POST (HTTP \(status)). If this server uses the legacy 2024-11-05 HTTP+SSE transport, change Transport to Legacy SSE. \(detail)"
        case .sessionExpired(let detail):
            return "MCP session expired: \(detail)"
        case .transportError(_, let message):
            return message
        case .protocolError(let detail):
            return "MCP protocol error: \(detail)"
        case .jsonRPCError(let code, let message, _):
            return "MCP JSON-RPC error (\(code)): \(message)"
        case .timeout(let operation, let seconds):
            return "MCP operation '\(operation)' timed out after \(Int(seconds.rounded()))s."
        case .capabilityUnsupported(let cap):
            return "MCP server does not advertise capability '\(cap)'."
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
