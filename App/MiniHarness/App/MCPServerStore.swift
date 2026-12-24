import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - Persisted File Envelope

private struct MCPServerStoreDocument: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = MCPServerStoreDocument.currentSchemaVersion
    var servers: [MCPServerConfiguration] = []
}

enum MCPServerStoreError: Error, Sendable, Equatable, LocalizedError {
    case serverNotFound(MCPServerID)
    case duplicateSlug(String)
    case invalidConfiguration(String)
    case invalidImportJSON(String)

    var errorDescription: String? {
        switch self {
        case .serverNotFound(let id):
            return "MCP server '\(id)' not found."
        case .duplicateSlug(let slug):
            return "An MCP server with identifier '\(slug)' already exists."
        case .invalidConfiguration(let reason):
            return reason
        case .invalidImportJSON(let reason):
            return "Invalid MCP JSON configuration: \(reason)"
        }
    }
}

// MARK: - MCPServerStore (Actor + Synchronous Frame-0 StateBroadcaster)

/// Persistent configuration store for MCP servers (`Config/mcp_servers.json`).
///
/// Mirrors `LLMProfileStore`:
/// - Synchronously hydrates `StateBroadcaster<[MCPServerConfiguration]>` during `init` for Frame-0 rendering.
/// - Writes atomically via `AtomicFileWriter`.
/// - Stores all bearer tokens, secret headers, secret env vars, and OAuth tokens exclusively in `SecretVault` (Keychain)
///   and keeps `Redactor` synced.
actor MCPServerStore {
    let storageURL: URL
    private let secretVault: any SecretVault
    private let redactor: Redactor
    private let broadcaster: StateBroadcaster<[MCPServerConfiguration]>

    private var servers: [MCPServerConfiguration] {
        didSet {
            broadcaster.send(servers)
        }
    }

    init(
        storageURL: URL,
        secretVault: any SecretVault,
        redactor: Redactor
    ) throws {
        self.storageURL = storageURL.standardizedFileURL
        self.secretVault = secretVault
        self.redactor = redactor

        let initialServers: [MCPServerConfiguration]
        if FileManager.default.fileExists(atPath: self.storageURL.path) {
            let data = try Data(contentsOf: self.storageURL)
            let doc = try JSONDecoder().decode(MCPServerStoreDocument.self, from: data)
            initialServers = doc.servers
        } else {
            initialServers = []
        }

        self.servers = initialServers
        self.broadcaster = StateBroadcaster(initialState: initialServers)
    }

    nonisolated var currentServers: [MCPServerConfiguration] {
        broadcaster.currentState
    }

    nonisolated func subscribe() -> AsyncStream<[MCPServerConfiguration]> {
        broadcaster.subscribe()
    }

    func allServers() -> [MCPServerConfiguration] {
        servers
    }

    /// Registers all persisted MCP bearer tokens, secret headers, OAuth secrets, and stdio secret env vars
    /// into `Redactor` on boot so secrets never leak before a server connects.
    func syncRedactorFromVault() async {
        for server in servers {
            var keys: [String] = []
            switch server.transport {
            case .streamableHTTP(_, let auth, _),
                 .legacySSE(_, let auth, _):
                switch auth {
                case .bearer(let key):
                    keys.append(key)
                case .customHeaders(_, let secretHeaderKeys):
                    keys.append(contentsOf: secretHeaderKeys.values)
                case .oauth2(let oauth):
                    if let key = oauth.clientSecretKey {
                        keys.append(key)
                    }
                    keys.append(Self.oauthClientSecretKey(for: server.id))
                    keys.append(MCPOAuth2Engine.tokenSecretKey(for: server.id))
                case .none:
                    break
                }
            case .stdio(_, _, _, _, let secretEnvKeys, _):
                keys.append(contentsOf: secretEnvKeys.values)
            }
            for key in Set(keys) {
                if let value = try? await secretVault.secret(forKey: key), !value.isEmpty {
                    redactor.registerSecret(value)
                }
            }
        }
    }

    func server(id: MCPServerID) -> MCPServerConfiguration? {
        servers.first(where: { $0.id == id })
    }

    // MARK: - Keychain Secret Key Conventions

    static func bearerSecretKey(for serverID: MCPServerID) -> String {
        "mcp.bearer.\(serverID.uuidString)"
    }

    static func headerSecretKey(for serverID: MCPServerID, headerName: String) -> String {
        let safe = headerName.lowercased().map { ($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")) ? $0 : "_" }
        return "mcp.header.\(serverID.uuidString).\(String(safe))"
    }

    static func envSecretKey(for serverID: MCPServerID, envName: String) -> String {
        let safe = envName.map { ($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")) ? $0 : "_" }
        return "mcp.env.\(serverID.uuidString).\(String(safe))"
    }

    static func oauthClientSecretKey(for serverID: MCPServerID) -> String {
        "mcp.oauth.client_secret.\(serverID.uuidString)"
    }

    // MARK: - CRUD Operations

    @discardableResult
    func upsert(_ configuration: MCPServerConfiguration) throws -> MCPServerConfiguration {
        try Self.validate(configuration)

        var normalized = configuration
        normalized.updatedAt = Date()
        normalized.slug = uniqueSlug(for: normalized.slug, excludingID: normalized.id)

        if let index = servers.firstIndex(where: { $0.id == normalized.id }) {
            servers[index] = normalized
        } else {
            servers.append(normalized)
        }
        try persist()
        return normalized
    }

    @discardableResult
    func setEnabled(_ isEnabled: Bool, for serverID: MCPServerID) throws -> MCPServerConfiguration {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else {
            throw MCPServerStoreError.serverNotFound(serverID)
        }
        servers[index].isEnabled = isEnabled
        servers[index].updatedAt = Date()
        try persist()
        return servers[index]
    }

    /// Persists a dynamically registered OAuth `client_id` (RFC 7591) onto an existing OAuth2 server configuration.
    func updateDynamicOAuthClientID(
        _ clientID: String,
        hasClientSecret: Bool,
        for serverID: MCPServerID
    ) throws {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        var config = servers[index]
        switch config.transport {
        case .streamableHTTP(let url, .oauth2(var oauth), let timeout):
            oauth.clientID = clientID
            if hasClientSecret {
                oauth.clientSecretKey = MCPOAuth2Engine.dynamicClientSecretKey(for: serverID)
            }
            config.transport = .streamableHTTP(url: url, auth: .oauth2(oauth), requestTimeoutSeconds: timeout)
        case .legacySSE(let url, .oauth2(var oauth), let timeout):
            oauth.clientID = clientID
            if hasClientSecret {
                oauth.clientSecretKey = MCPOAuth2Engine.dynamicClientSecretKey(for: serverID)
            }
            config.transport = .legacySSE(url: url, auth: .oauth2(oauth), requestTimeoutSeconds: timeout)
        default:
            return
        }
        config.updatedAt = Date()
        servers[index] = config
        try persist()
    }

    func delete(serverID: MCPServerID) async throws {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else {
            throw MCPServerStoreError.serverNotFound(serverID)
        }
        let removed = servers.remove(at: index)
        try persist()
        await cleanupSecrets(for: removed)
    }

    // MARK: - Keychain Secret Helpers

    func saveSecret(_ value: String, forKey key: String) async throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try? await secretVault.deleteSecret(forKey: key)
            return
        }
        try await secretVault.setSecret(trimmed, forKey: key)
        redactor.registerSecret(trimmed)
    }

    func hasSecret(forKey key: String) async -> Bool {
        if let val = try? await secretVault.secret(forKey: key), !val.isEmpty {
            return true
        }
        return false
    }

    func deleteSecret(forKey key: String) async {
        try? await secretVault.deleteSecret(forKey: key)
    }

    /// Imports servers from standard `{ "mcpServers": { "<name>": { ... } } }` JSON snippets.
    /// Returns newly added server configurations.
    func importFromJSON(_ rawJSON: String) async throws -> [MCPServerConfiguration] {
        let parsed = try MCPConfigJSONImporter.parse(rawJSON)
        var added: [MCPServerConfiguration] = []
        for item in parsed {
            for (secretKey, secretValue) in item.secretsToStore {
                try await saveSecret(secretValue, forKey: secretKey)
            }
            let saved = try upsert(item.configuration)
            added.append(saved)
        }
        return added
    }

    // MARK: - Private Validation & Persistence

    private func cleanupSecrets(for config: MCPServerConfiguration) async {
        try? await secretVault.deleteSecret(forKey: Self.bearerSecretKey(for: config.id))
        try? await secretVault.deleteSecret(forKey: MCPOAuth2Engine.tokenSecretKey(for: config.id))
        try? await secretVault.deleteSecret(forKey: MCPOAuth2Engine.dynamicClientSecretKey(for: config.id))

        switch config.transport {
        case .streamableHTTP(_, let auth, _), .legacySSE(_, let auth, _):
            switch auth {
            case .bearer(let key):
                try? await secretVault.deleteSecret(forKey: key)
            case .customHeaders(_, let secretHeaders):
                for key in secretHeaders.values {
                    try? await secretVault.deleteSecret(forKey: key)
                }
            case .oauth2(let oauth):
                if let key = oauth.clientSecretKey {
                    try? await secretVault.deleteSecret(forKey: key)
                }
            case .none:
                break
            }
        case .stdio(_, _, _, _, let secretEnvKeys, _):
            for key in secretEnvKeys.values {
                try? await secretVault.deleteSecret(forKey: key)
            }
        }
    }

    private func uniqueSlug(for base: String, excludingID: MCPServerID) -> String {
        let taken = Set(servers.filter { $0.id != excludingID }.map(\.slug))
        if !taken.contains(base) { return base }
        for n in 2...999 {
            let suffix = "_\(n)"
            let candidate = "\(String(base.prefix(max(1, MCPToolNameCodec.maxSlugLength - suffix.count))))\(suffix)"
            if !taken.contains(candidate) { return candidate }
        }
        return "\(String(base.prefix(12)))_\(UUID().uuidString.prefix(6).lowercased())"
    }

    private func persist() throws {
        let doc = MCPServerStoreDocument(
            schemaVersion: MCPServerStoreDocument.currentSchemaVersion,
            servers: servers
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(doc)
        try AtomicFileWriter.write(data, to: storageURL)
    }

    static func validate(_ config: MCPServerConfiguration) throws {
        switch config.transport {
        case .streamableHTTP(let url, _, _), .legacySSE(let url, _, _):
            guard let scheme = url.scheme?.lowercased(),
                  (scheme == "https" || scheme == "http"),
                  let host = url.host, !host.isEmpty else {
                throw MCPServerStoreError.invalidConfiguration(
                    "Remote MCP server URL must be a valid http:// or https:// address."
                )
            }
        case .stdio(let command, _, _, _, _, _):
            if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw MCPServerStoreError.invalidConfiguration(
                    "Local stdio MCP server requires a non-empty command."
                )
            }
        }
    }
}

// MARK: - Strict JSON Config Importer (`mcpServers` format)

struct ImportedMCPServerDraft: Sendable {
    let configuration: MCPServerConfiguration
    let secretsToStore: [String: String]
}

enum MCPConfigJSONImporter {
    static func parse(_ rawJSON: String) throws -> [ImportedMCPServerDraft] {
        guard let data = rawJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MCPServerStoreError.invalidImportJSON("Expected a JSON object.")
        }

        let entries: [String: Any]
        if let wrapped = root["mcpServers"] as? [String: Any] {
            entries = wrapped
        } else if let wrapped = root["servers"] as? [String: Any] {
            entries = wrapped
        } else {
            entries = root
        }

        guard !entries.isEmpty else {
            throw MCPServerStoreError.invalidImportJSON("No server entries found.")
        }

        var results: [ImportedMCPServerDraft] = []
        for name in entries.keys.sorted() {
            guard let def = entries[name] as? [String: Any] else {
                throw MCPServerStoreError.invalidImportJSON("Entry '\(name)' must be a JSON object.")
            }
            let serverID = MCPServerID()
            var secrets: [String: String] = [:]

            if let urlStr = (def["url"] as? String) ?? (def["serverUrl"] as? String) {
                guard let url = URL(string: urlStr.trimmingCharacters(in: .whitespacesAndNewlines)),
                      let scheme = url.scheme?.lowercased(),
                      (scheme == "http" || scheme == "https"),
                      url.host?.isEmpty == false else {
                    throw MCPServerStoreError.invalidImportJSON("Entry '\(name)' has invalid URL '\(urlStr)'.")
                }

                let typeRaw = ((def["type"] as? String) ?? (def["transport"] as? String) ?? "").lowercased()
                let isLegacySSE = typeRaw == "sse" || typeRaw == "legacy-sse" || typeRaw == "legacy_sse"

                var auth: MCPAuthConfiguration = .none
                if let headers = def["headers"] as? [String: String], !headers.isEmpty {
                    var plainHeaders: [String: String] = [:]
                    var secretHeaders: [String: String] = [:]
                    for (headerName, headerValue) in headers {
                        let lower = headerName.lowercased()
                        if lower == "authorization" || lower.contains("token") || lower.contains("key") || lower.contains("secret") {
                            let key = MCPServerStore.headerSecretKey(for: serverID, headerName: headerName)
                            secretHeaders[headerName] = key
                            secrets[key] = headerValue
                        } else {
                            plainHeaders[headerName] = headerValue
                        }
                    }
                    if plainHeaders.isEmpty,
                       secretHeaders.count == 1,
                       let (hdrName, hdrKey) = secretHeaders.first,
                       hdrName.lowercased() == "authorization",
                       let rawAuth = secrets[hdrKey],
                       rawAuth.lowercased().hasPrefix("bearer ") {
                        let token = String(rawAuth.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                        secrets.removeValue(forKey: hdrKey)
                        let bearerKey = MCPServerStore.bearerSecretKey(for: serverID)
                        secrets[bearerKey] = token
                        auth = .bearer(secretKey: bearerKey)
                    } else {
                        auth = .customHeaders(plainHeaders: plainHeaders, secretHeaderKeys: secretHeaders)
                    }
                } else if typeRaw == "oauth" || (def["oauth"] as? Bool) == true {
                    auth = .oauth2(MCPOAuthConfiguration())
                }

                let transport: MCPTransportConfiguration = isLegacySSE
                    ? .legacySSE(url: url, auth: auth)
                    : .streamableHTTP(url: url, auth: auth)

                let cfg = MCPServerConfiguration(
                    id: serverID,
                    displayName: name,
                    transport: transport,
                    isEnabled: (def["disabled"] as? Bool) != true,
                    scope: .workspaceAndPureChat,
                    approvalPolicy: .useAnnotations
                )
                results.append(ImportedMCPServerDraft(configuration: cfg, secretsToStore: secrets))
            } else if let command = def["command"] as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let args = (def["args"] as? [String]) ?? []
                let cwd = (def["cwd"] as? String) ?? (def["workingDirectory"] as? String)
                var plainEnv: [String: String] = [:]
                var secretEnv: [String: String] = [:]
                if let env = def["env"] as? [String: String] {
                    for (envKey, envValue) in env {
                        let upper = envKey.uppercased()
                        if upper.contains("TOKEN") || upper.contains("KEY") || upper.contains("SECRET") || upper.contains("PASSWORD") {
                            let vaultKey = MCPServerStore.envSecretKey(for: serverID, envName: envKey)
                            secretEnv[envKey] = vaultKey
                            secrets[vaultKey] = envValue
                        } else {
                            plainEnv[envKey] = envValue
                        }
                    }
                }
                let cfg = MCPServerConfiguration(
                    id: serverID,
                    displayName: name,
                    transport: .stdio(
                        command: command,
                        arguments: args,
                        workingDirectory: cwd,
                        environment: plainEnv,
                        secretEnvironmentKeys: secretEnv
                    ),
                    isEnabled: (def["disabled"] as? Bool) != true,
                    scope: .workspaceOnly,
                    approvalPolicy: .useAnnotations
                )
                results.append(ImportedMCPServerDraft(configuration: cfg, secretsToStore: secrets))
            } else {
                throw MCPServerStoreError.invalidImportJSON("Entry '\(name)' must declare either 'url' or 'command'.")
            }
        }
        return results
    }
}
