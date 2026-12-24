import Foundation
import MiniRuntimeSPI

// MARK: - Agent Driver Identity & External ACP Profile

/// Identifies which Agent orchestration driver owns a session.
/// Stored canonically in `SessionStore` (`agent_driver_id` column).
public enum AgentDriverID: Sendable, Hashable, Codable, CustomStringConvertible {
    case builtIn
    case acp(profileID: UUID)

    public var rawValue: String {
        switch self {
        case .builtIn:
            return "builtin"
        case .acp(let profileID):
            return "acp:\(profileID.uuidString.lowercased())"
        }
    }

    public init?(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "builtin" {
            self = .builtIn
            return
        }
        if trimmed.hasPrefix("acp:"),
           let uuid = UUID(uuidString: String(trimmed.dropFirst(4))) {
            self = .acp(profileID: uuid)
            return
        }
        return nil
    }

    public var isBuiltIn: Bool {
        if case .builtIn = self { return true }
        return false
    }

    public var acpProfileID: UUID? {
        if case .acp(let id) = self { return id }
        return nil
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = Self(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid AgentDriverID: '\(raw)'"
            )
        }
        self = parsed
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Configuration for a standard ACP (Agent Client Protocol) stdio CLI agent.
/// Orthogonal to the underlying `ExecutionRuntime` (runs on Local iSH or any SSH host).
public struct ACPAgentProfile: Identifiable, Sendable, Codable, Equatable, Hashable {
    public let id: UUID
    public var displayName: String
    /// Executable + arguments (e.g. `["opencode", "acp"]` or `["npx", "-y", "@agentclientprotocol/claude-agent-acp"]`).
    public var command: [String]
    /// Extra non-secret environment variables passed to the spawned ACP process.
    public var environment: [String: String]
    /// Keychain secret keys resolved via `SecretVault` and injected into process environment.
    public var secretEnvKeys: [String]

    public init(
        id: UUID = UUID(),
        displayName: String,
        command: [String],
        environment: [String: String] = [:],
        secretEnvKeys: [String] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.command = command
        self.environment = environment
        self.secretEnvKeys = secretEnvKeys
    }

    public var driverID: AgentDriverID {
        .acp(profileID: id)
    }
}

// MARK: - ACP JSON-RPC 2.0 Errors

public enum ACPError: Error, Sendable, Equatable, LocalizedError {
    case invalidCommand(String)
    case processExitedPrematurely(exitCode: Int32, stderr: String)
    case transportClosed
    case requestTimedOut(method: String, seconds: Int)
    case sessionLoadFailed(remoteSessionID: String, reason: String)
    case secretConfigurationFailed(key: String, reason: String)
    case protocolError(code: Int, message: String)
    case invalidResponse(method: String, detail: String)
    case unsupportedCapability(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidCommand(let reason):
            return "Invalid ACP agent command: \(reason)"
        case .processExitedPrematurely(let code, let stderr):
            if stderr.isEmpty {
                return "ACP agent process exited unexpectedly with status \(code)."
            }
            return "ACP agent process exited with status \(code): \(stderr)"
        case .transportClosed:
            return "ACP agent stdio connection closed unexpectedly."
        case .requestTimedOut(let method, let seconds):
            return "ACP request '\(method)' timed out after \(seconds)s."
        case .sessionLoadFailed(let remoteSessionID, let reason):
            return "Failed to resume remote ACP session '\(remoteSessionID)': \(reason)"
        case .secretConfigurationFailed(let key, let reason):
            return "Failed to load secret environment variable '\(key)': \(reason)"
        case .protocolError(let code, let message):
            return "ACP protocol error (\(code)): \(message)"
        case .invalidResponse(let method, let detail):
            return "Invalid ACP response for '\(method)': \(detail)"
        case .unsupportedCapability(let detail):
            return "ACP agent does not support required capability: \(detail)"
        case .cancelled:
            return "ACP turn was cancelled."
        }
    }
}

// MARK: - ACP Wire Protocol Models (Agent Client Protocol v1)

public struct ACPInitializeCapabilities: Sendable, Codable, Equatable {
    public let loadSession: Bool

    public init(loadSession: Bool = false) {
        self.loadSession = loadSession
    }
}

public struct ACPInitializeResult: Sendable, Equatable {
    public let protocolVersion: Int
    public let agentName: String?
    public let agentVersion: String?
    public let capabilities: ACPInitializeCapabilities

    public init(
        protocolVersion: Int,
        agentName: String? = nil,
        agentVersion: String? = nil,
        capabilities: ACPInitializeCapabilities = ACPInitializeCapabilities()
    ) {
        self.protocolVersion = protocolVersion
        self.agentName = agentName
        self.agentVersion = agentVersion
        self.capabilities = capabilities
    }
}

public enum ACPToolCallStatus: String, Sendable, Codable, Equatable, Hashable {
    case pending
    case inProgress = "in_progress"
    case completed
    case failed
}

public struct ACPPlanEntry: Sendable, Equatable, Hashable {
    public let id: String
    public let content: String
    public let status: String

    public init(id: String, content: String, status: String) {
        self.id = id
        self.content = content
        self.status = status
    }
}

public struct ACPToolCallSnapshot: Sendable, Equatable, Hashable {
    public let toolCallId: String
    public let title: String
    public let kind: String?
    public let status: ACPToolCallStatus
    public let rawInputJSON: String?
    public let rawOutputText: String?

    public init(
        toolCallId: String,
        title: String,
        kind: String? = nil,
        status: ACPToolCallStatus = .pending,
        rawInputJSON: String? = nil,
        rawOutputText: String? = nil
    ) {
        self.toolCallId = toolCallId
        self.title = title
        self.kind = kind
        self.status = status
        self.rawInputJSON = rawInputJSON
        self.rawOutputText = rawOutputText
    }
}

// MARK: - ACP Session Config Options, Usage & Commands

/// Standardized ACP configuration option category (`configOptions[].category`).
public enum ACPConfigOptionCategory: Sendable, Equatable, Hashable {
    case model
    case mode
    case thoughtLevel
    case custom(String)

    public init(rawCategory: String) {
        switch rawCategory.lowercased() {
        case "model":
            self = .model
        case "mode":
            self = .mode
        case "thought_level", "thoughtlevel", "reasoning_effort", "reasoning":
            self = .thoughtLevel
        default:
            self = .custom(rawCategory)
        }
    }

    public var rawValue: String {
        switch self {
        case .model: return "model"
        case .mode: return "mode"
        case .thoughtLevel: return "thought_level"
        case .custom(let raw): return raw
        }
    }
}

public struct ACPConfigSelectChoice: Identifiable, Sendable, Equatable, Hashable {
    public let value: String
    public let name: String
    public let description: String?

    public var id: String { value }

    public init(value: String, name: String, description: String? = nil) {
        self.value = value
        self.name = name
        self.description = description
    }
}

public struct ACPConfigSelectGroup: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let name: String?
    public let options: [ACPConfigSelectChoice]

    public init(id: String, name: String? = nil, options: [ACPConfigSelectChoice]) {
        self.id = id
        self.name = name
        self.options = options
    }
}

public enum ACPConfigOptionValue: Sendable, Equatable, Hashable {
    case string(String)
    case bool(Bool)
}

/// Wire mutation RPC method recorded at the JSON-RPC parser boundary so upper layers
/// operate exclusively on a single unified `ACPSessionConfigOption` model.
public enum ACPConfigMutationMethod: Sendable, Equatable, Hashable {
    case setConfigOption
    case legacySetModel
    case legacySetMode
}

public struct ACPSessionConfigOption: Identifiable, Sendable, Equatable, Hashable {
    public enum Kind: Sendable, Equatable, Hashable {
        case select(currentValue: String, groups: [ACPConfigSelectGroup])
        case boolean(currentValue: Bool)
    }

    public let id: String
    public let name: String
    public let description: String?
    public let category: ACPConfigOptionCategory
    public let kind: Kind
    public let mutationMethod: ACPConfigMutationMethod

    public init(
        id: String,
        name: String,
        description: String? = nil,
        category: ACPConfigOptionCategory,
        kind: Kind,
        mutationMethod: ACPConfigMutationMethod = .setConfigOption
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.category = category
        self.kind = kind
        self.mutationMethod = mutationMethod
    }

    public var allSelectChoices: [ACPConfigSelectChoice] {
        guard case .select(_, let groups) = kind else { return [] }
        return groups.flatMap(\.options)
    }

    public var currentSelectChoice: ACPConfigSelectChoice? {
        guard case .select(let currentValue, let groups) = kind else { return nil }
        for group in groups {
            if let match = group.options.first(where: { $0.value == currentValue }) {
                return match
            }
        }
        return nil
    }

    public var currentDisplayValue: String? {
        switch kind {
        case .select(let currentValue, _):
            if let choice = currentSelectChoice {
                return choice.name
            }
            return currentValue.isEmpty ? nil : currentValue
        case .boolean(let flag):
            return flag ? "On" : "Off"
        }
    }

    public func updatingCurrentValue(_ newValue: ACPConfigOptionValue) -> ACPSessionConfigOption {
        switch (kind, newValue) {
        case (.select(_, let groups), .string(let str)):
            return ACPSessionConfigOption(
                id: id,
                name: name,
                description: description,
                category: category,
                kind: .select(currentValue: str, groups: groups),
                mutationMethod: mutationMethod
            )
        case (.boolean, .bool(let flag)):
            return ACPSessionConfigOption(
                id: id,
                name: name,
                description: description,
                category: category,
                kind: .boolean(currentValue: flag),
                mutationMethod: mutationMethod
            )
        default:
            return self
        }
    }
}

/// Real-time context window utilization and optional cumulative cost reported by ACP `usage_update`.
public struct ACPContextUsage: Sendable, Equatable, Hashable {
    public let usedTokens: Int
    public let windowTokens: Int
    public let costAmount: Double?
    public let costCurrency: String?

    public init(
        usedTokens: Int,
        windowTokens: Int,
        costAmount: Double? = nil,
        costCurrency: String? = nil
    ) {
        self.usedTokens = max(0, usedTokens)
        self.windowTokens = max(0, windowTokens)
        self.costAmount = costAmount
        self.costCurrency = costCurrency
    }

    public var remainingTokens: Int {
        max(0, windowTokens - usedTokens)
    }

    public var usageRatio: Double {
        guard windowTokens > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedTokens) / Double(windowTokens)))
    }

    public var percent: Int {
        Int((usageRatio * 100.0).rounded())
    }
}

/// Slash command advertised by an ACP agent via `available_commands_update`.
public struct ACPAvailableCommand: Identifiable, Sendable, Equatable, Hashable {
    public let name: String
    public let description: String
    public let inputHint: String?

    public var id: String { name }

    public init(name: String, description: String, inputHint: String? = nil) {
        self.name = name
        self.description = description
        self.inputHint = inputHint
    }
}

public enum ACPConnectionState: Sendable, Equatable, Hashable {
    case disconnected
    case connecting
    case connected
    case failed(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }
}

/// Single cohesive snapshot of an external ACP session's live control plane and telemetry.
public struct ACPSessionState: Sendable, Equatable, Hashable {
    public var connectionState: ACPConnectionState
    public var agentName: String?
    public var agentVersion: String?
    public var remoteSessionID: String?
    public var supportsLoadSession: Bool
    public var configOptions: [ACPSessionConfigOption]
    public var contextUsage: ACPContextUsage?
    public var availableCommands: [ACPAvailableCommand]

    public init(
        connectionState: ACPConnectionState = .disconnected,
        agentName: String? = nil,
        agentVersion: String? = nil,
        remoteSessionID: String? = nil,
        supportsLoadSession: Bool = false,
        configOptions: [ACPSessionConfigOption] = [],
        contextUsage: ACPContextUsage? = nil,
        availableCommands: [ACPAvailableCommand] = []
    ) {
        self.connectionState = connectionState
        self.agentName = agentName
        self.agentVersion = agentVersion
        self.remoteSessionID = remoteSessionID
        self.supportsLoadSession = supportsLoadSession
        self.configOptions = configOptions
        self.contextUsage = contextUsage
        self.availableCommands = availableCommands
    }

    public var modelOption: ACPSessionConfigOption? {
        configOptions.first { $0.category == .model }
            ?? configOptions.first { $0.id.lowercased() == "model" }
    }

    public var modeOption: ACPSessionConfigOption? {
        configOptions.first { $0.category == .mode }
            ?? configOptions.first { $0.id.lowercased() == "mode" }
    }

    public var thoughtLevelOption: ACPSessionConfigOption? {
        configOptions.first { $0.category == .thoughtLevel }
            ?? configOptions.first { $0.id.lowercased() == "thought_level" }
    }

    public var otherConfigOptions: [ACPSessionConfigOption] {
        let reserved = Set([modelOption?.id, modeOption?.id, thoughtLevelOption?.id].compactMap { $0 })
        return configOptions.filter { !reserved.contains($0.id) }
    }

    public var activeModelDisplayName: String? {
        modelOption?.currentDisplayValue
    }

    public var compactCommand: ACPAvailableCommand? {
        availableCommands.first { $0.name.lowercased() == "compact" }
    }
}

public struct ACPSessionSetupResult: Sendable, Equatable {
    public let sessionID: String?
    public let configOptions: [ACPSessionConfigOption]
    public let availableCommands: [ACPAvailableCommand]?

    public init(
        sessionID: String? = nil,
        configOptions: [ACPSessionConfigOption] = [],
        availableCommands: [ACPAvailableCommand]? = nil
    ) {
        self.sessionID = sessionID
        self.configOptions = configOptions
        self.availableCommands = availableCommands
    }
}

public struct ACPPromptResponse: Sendable, Equatable {
    public let stopReason: ACPStopReason
    public let usage: TokenUsage?

    public init(stopReason: ACPStopReason, usage: TokenUsage? = nil) {
        self.stopReason = stopReason
        self.usage = usage
    }
}

/// Normalized ACP `session/update` notification variants.
public enum ACPSessionUpdate: Sendable, Equatable {
    case agentMessageChunk(text: String)
    case agentThoughtChunk(text: String)
    case toolCall(ACPToolCallSnapshot)
    case toolCallUpdate(
        toolCallId: String,
        title: String?,
        status: ACPToolCallStatus?,
        rawInputJSON: String?,
        rawOutputText: String?
    )
    case plan(entries: [ACPPlanEntry])
    case usageUpdate(ACPContextUsage)
    case configOptionsUpdate([ACPSessionConfigOption])
    case currentModeUpdate(modeID: String)
    case availableCommandsUpdate([ACPAvailableCommand])
    case sessionInfoUpdate(title: String?)
    case unknown(kind: String)

    /// Session-level control/telemetry updates that must ALWAYS be applied even while
    /// `session/load` is replaying historical transcript chunks or when no turn is active.
    public var isSessionMetadataUpdate: Bool {
        switch self {
        case .usageUpdate, .configOptionsUpdate, .currentModeUpdate, .availableCommandsUpdate, .sessionInfoUpdate:
            return true
        case .agentMessageChunk, .agentThoughtChunk, .toolCall, .toolCallUpdate, .plan, .unknown:
            return false
        }
    }
}

public struct ACPPermissionOption: Sendable, Equatable, Hashable {
    public let optionId: String
    public let name: String
    public let kind: String // e.g. "allow_always", "allow_once", "reject_once", "reject_always"

    public init(optionId: String, name: String, kind: String) {
        self.optionId = optionId
        self.name = name
        self.kind = kind
    }
}

public struct ACPPermissionRequest: Sendable, Equatable {
    public let sessionId: String
    public let toolCallTitle: String?
    public let options: [ACPPermissionOption]

    public init(sessionId: String, toolCallTitle: String?, options: [ACPPermissionOption]) {
        self.sessionId = sessionId
        self.toolCallTitle = toolCallTitle
        self.options = options
    }

    /// Picks the highest-priority allow option for unattended execution (`allow_always` > `allow_once` > first option).
    public func preferredAutoAllowOptionID() -> String? {
        if let always = options.first(where: { $0.kind == "allow_always" }) {
            return always.optionId
        }
        if let once = options.first(where: { $0.kind == "allow_once" }) {
            return once.optionId
        }
        if let anyAllow = options.first(where: { $0.kind.lowercased().contains("allow") }) {
            return anyAllow.optionId
        }
        return options.first?.optionId
    }
}

public enum ACPStopReason: String, Sendable, Codable, Equatable, Hashable {
    case endTurn = "end_turn"
    case maxTokens = "max_tokens"
    case maxTurnRequests = "max_turn_requests"
    case refusal
    case cancelled

    public var finishReason: AssistantFinishReason {
        switch self {
        case .endTurn, .maxTurnRequests, .refusal:
            return .stop
        case .maxTokens:
            return .maxTokens
        case .cancelled:
            return .cancelled
        }
    }
}
