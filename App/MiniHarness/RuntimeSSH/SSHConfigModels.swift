import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - SSH Host, Global Key & Workspace Configuration Models (Single Source of Truth)

public typealias SSHHostID = UUID
public typealias SSHKeyID = UUID

/// Global reusable SSH private/public key profile stored in `ssh_config.json`
/// while the private key PEM itself lives exclusively in iOS Keychain (`SecretVault`).
public struct SSHKeyProfile: Identifiable, Sendable, Codable, Equatable, Hashable {
    public let id: SSHKeyID
    public var displayName: String
    public var keyType: String
    public var publicKeyOpenSSH: String
    public var sha256Fingerprint: String
    public let secretKey: String
    public let createdAt: Date

    public init(
        id: SSHKeyID = UUID(),
        displayName: String,
        keyType: String,
        publicKeyOpenSSH: String,
        sha256Fingerprint: String,
        secretKey: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.keyType = keyType
        self.publicKeyOpenSSH = publicKeyOpenSSH
        self.sha256Fingerprint = sha256Fingerprint
        self.secretKey = secretKey ?? Self.defaultSecretKey(for: id)
        self.createdAt = createdAt
    }

    public static func defaultSecretKey(for keyID: SSHKeyID) -> String {
        "miniharness.ssh.key.\(keyID.uuidString.lowercased())"
    }

    public var shortAlgorithmLabel: String {
        switch keyType {
        case "ssh-ed25519": return "Ed25519"
        case "ecdsa-sha2-nistp256": return "ECDSA P-256"
        case "ecdsa-sha2-nistp384": return "ECDSA P-384"
        case "ecdsa-sha2-nistp521": return "ECDSA P-521"
        case "": return "SSH Key"
        default: return keyType
        }
    }

    public var shortFingerprint: String {
        guard sha256Fingerprint.count > 22 else { return sha256Fingerprint }
        return "\(sha256Fingerprint.prefix(19))…"
    }
}

public enum SSHTransportMode: String, Sendable, Codable, Equatable, Hashable, CaseIterable, Identifiable {
    case auto
    case direct
    case tailscale

    public var id: String { rawValue }
}

public enum SSHAuthenticationMethod: Sendable, Codable, Equatable, Hashable {
    case password(secretKey: String)
    case keyReference(keyID: SSHKeyID)
    case tailscaleSSH

    public var isKeyReference: Bool {
        if case .keyReference = self { return true }
        return false
    }

    public var isTailscaleSSH: Bool {
        if case .tailscaleSSH = self { return true }
        return false
    }

    public var passwordSecretKey: String? {
        if case .password(let key) = self { return key }
        return nil
    }

    public var referencedKeyID: SSHKeyID? {
        if case .keyReference(let id) = self { return id }
        return nil
    }
}

/// Persisted TOFU host key embedded directly on `SSHHostProfile` (zero orphan known_hosts entries).
public struct SSHTrustedHostKey: Sendable, Codable, Equatable, Hashable {
    public let keyType: String
    public let sha256Fingerprint: String
    public let publicKeyOpenSSH: String
    public let trustedAt: Date

    public init(
        keyType: String,
        sha256Fingerprint: String,
        publicKeyOpenSSH: String,
        trustedAt: Date = Date()
    ) {
        self.keyType = keyType
        self.sha256Fingerprint = sha256Fingerprint
        self.publicKeyOpenSSH = publicKeyOpenSSH
        self.trustedAt = trustedAt
    }
}

/// Built-in quick-start ACP CLI presets for host discovery and one-tap setup.
/// Presets are stateless templates; once added, each host owns an independent `ACPAgentProfile`.
public struct SSHACPPreset: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let displayName: String
    public let command: [String]
    /// Optional native CLI executable associated with an `npx` ACP adapter
    /// (e.g. `claude` for `@agentclientprotocol/claude-agent-acp`).
    public let companionExecutable: String?

    public init(
        id: String,
        displayName: String,
        command: [String],
        companionExecutable: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.command = command
        self.companionExecutable = companionExecutable
    }

    public var isNpxAdapter: Bool {
        command.first == "npx"
    }

    public func makeProfile(commandOverride: [String]? = nil) -> ACPAgentProfile {
        ACPAgentProfile(
            id: UUID(),
            displayName: displayName,
            command: commandOverride ?? command
        )
    }

    public static let allPresets: [SSHACPPreset] = [
        SSHACPPreset(
            id: "opencode",
            displayName: "OpenCode",
            command: ["opencode", "acp"]
        ),
        SSHACPPreset(
            id: "claude-code",
            displayName: "Claude Code",
            command: ["npx", "-y", "@agentclientprotocol/claude-agent-acp"],
            companionExecutable: "claude"
        ),
        SSHACPPreset(
            id: "codex",
            displayName: "Codex",
            command: ["npx", "-y", "@agentclientprotocol/codex-acp"],
            companionExecutable: "codex"
        ),
        SSHACPPreset(
            id: "gemini",
            displayName: "Gemini CLI",
            command: ["gemini", "--experimental-acp"]
        ),
    ]
}

public struct SSHHostProfile: Identifiable, Sendable, Codable, Equatable, Hashable {
    public let id: SSHHostID
    public var displayName: String
    public var hostname: String
    public var port: UInt16
    public var username: String
    public var authMethod: SSHAuthenticationMethod
    public var transportMode: SSHTransportMode
    public var trustedHostKey: SSHTrustedHostKey?
    public var keepAliveIntervalSeconds: Int
    public var connectTimeoutSeconds: Int
    public var remoteCacheBasePath: String?
    /// Host-scoped ACP CLI agents configured for this server (independent paths & env per host).
    public var acpAgents: [ACPAgentProfile]

    public init(
        id: SSHHostID = UUID(),
        displayName: String,
        hostname: String,
        port: UInt16 = 22,
        username: String,
        authMethod: SSHAuthenticationMethod,
        transportMode: SSHTransportMode = .auto,
        trustedHostKey: SSHTrustedHostKey? = nil,
        keepAliveIntervalSeconds: Int = 30,
        connectTimeoutSeconds: Int = 15,
        remoteCacheBasePath: String? = nil,
        acpAgents: [ACPAgentProfile] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.hostname = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port == 0 ? 22 : port
        self.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authMethod = authMethod
        self.transportMode = transportMode
        self.trustedHostKey = trustedHostKey
        self.keepAliveIntervalSeconds = max(5, keepAliveIntervalSeconds)
        self.connectTimeoutSeconds = max(3, connectTimeoutSeconds)
        self.remoteCacheBasePath = remoteCacheBasePath
        self.acpAgents = acpAgents
    }

    public var runtimeID: RuntimeID {
        .ssh(hostID: id)
    }

    public var endpointLabel: String {
        let formattedHost = hostname.contains(":") && !hostname.hasPrefix("[") ? "[\(hostname)]" : hostname
        return port == 22 ? "\(username)@\(formattedHost)" : "\(username)@\(formattedHost):\(port)"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(SSHHostID.self, forKey: .id)
        self.displayName = try c.decode(String.self, forKey: .displayName)
        self.hostname = (try c.decode(String.self, forKey: .hostname)).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPort = try c.decode(UInt16.self, forKey: .port)
        self.port = rawPort == 0 ? 22 : rawPort
        self.username = (try c.decode(String.self, forKey: .username)).trimmingCharacters(in: .whitespacesAndNewlines)
        self.authMethod = try c.decode(SSHAuthenticationMethod.self, forKey: .authMethod)
        self.transportMode = try c.decodeIfPresent(SSHTransportMode.self, forKey: .transportMode) ?? .auto
        self.trustedHostKey = try c.decodeIfPresent(SSHTrustedHostKey.self, forKey: .trustedHostKey)
        let rawKeepAlive = try c.decodeIfPresent(Int.self, forKey: .keepAliveIntervalSeconds) ?? 30
        self.keepAliveIntervalSeconds = max(5, rawKeepAlive)
        let rawConnectTimeout = try c.decodeIfPresent(Int.self, forKey: .connectTimeoutSeconds) ?? 15
        self.connectTimeoutSeconds = max(3, rawConnectTimeout)
        self.remoteCacheBasePath = try c.decodeIfPresent(String.self, forKey: .remoteCacheBasePath)
        self.acpAgents = try c.decodeIfPresent([ACPAgentProfile].self, forKey: .acpAgents) ?? []
    }

    public static func defaultPasswordSecretKey(for hostID: SSHHostID) -> String {
        "miniharness.ssh.\(hostID.uuidString.lowercased()).password"
    }
}

/// Persisted SSH workspace binding stored atomically alongside `SSHHostProfile` in `ssh_config.json`.
public struct SSHWorkspaceEntry: Identifiable, Sendable, Codable, Equatable, Hashable {
    public let id: UUID
    public let hostID: SSHHostID
    public var displayName: String
    public var remotePath: String
    public var defaultDriverID: AgentDriverID
    public let createdAt: Date
    public var modifiedAt: Date

    public init(
        id: UUID = UUID(),
        hostID: SSHHostID,
        displayName: String,
        remotePath: String,
        defaultDriverID: AgentDriverID = .builtIn,
        createdAt: Date = Date(),
        modifiedAt: Date = Date()
    ) {
        self.id = id
        self.hostID = hostID
        self.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.remotePath = Self.normalizeRemotePath(remotePath)
        self.defaultDriverID = defaultDriverID
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
    }

    public static func normalizeRemotePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" || trimmed == "~/" {
            return "~"
        }
        if trimmed.hasPrefix("~/") {
            let tail = String(trimmed.dropFirst(2))
            let cleanedTail = GuestPathResolver.normalizeLexicalAbsolutePath("/\(tail)")
            return cleanedTail == "/" ? "~" : "~\(cleanedTail)"
        }
        return GuestPathResolver.normalizeLexicalAbsolutePath(trimmed)
    }

    public var workspaceID: String {
        "ssh:\(id.uuidString.lowercased())"
    }
}

public struct SSHConfigSnapshot: Sendable, Codable, Equatable, Hashable {
    public var keys: [SSHKeyProfile]
    public var hosts: [SSHHostProfile]
    public var workspaces: [SSHWorkspaceEntry]

    public init(
        keys: [SSHKeyProfile] = [],
        hosts: [SSHHostProfile] = [],
        workspaces: [SSHWorkspaceEntry] = []
    ) {
        self.keys = keys
        self.hosts = hosts
        self.workspaces = workspaces
    }

    public func host(for id: SSHHostID) -> SSHHostProfile? {
        hosts.first { $0.id == id }
    }

    public func key(for id: SSHKeyID) -> SSHKeyProfile? {
        keys.first { $0.id == id }
    }

    public func hosts(usingKey keyID: SSHKeyID) -> [SSHHostProfile] {
        hosts.filter { $0.authMethod == .keyReference(keyID: keyID) }
    }

    public func acpAgents(for hostID: SSHHostID) -> [ACPAgentProfile] {
        host(for: hostID)?.acpAgents ?? []
    }

    public func acpAgent(id: UUID, on hostID: SSHHostID) -> ACPAgentProfile? {
        host(for: hostID)?.acpAgents.first { $0.id == id }
    }

    public func acpAgent(id: UUID) -> (host: SSHHostProfile, agent: ACPAgentProfile)? {
        for host in hosts {
            if let agent = host.acpAgents.first(where: { $0.id == id }) {
                return (host, agent)
            }
        }
        return nil
    }
}
