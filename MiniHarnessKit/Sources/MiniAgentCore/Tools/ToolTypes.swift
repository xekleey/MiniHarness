import Foundation
import MiniRuntimeSPI

// MARK: - Three-Tier Structured Error Taxonomy (ARCHITECTURE §5.5)

/// Recoverable domain error returned to the LLM as a structured `ToolResultRecord(isError: true)`
/// so the model can self-correct without aborting the session.
public struct ModelRecoverableError: Error, Sendable, Equatable, Hashable, LocalizedError {
    public let code: String
    public let message: String
    public let recoveryHint: String?

    public init(code: String, message: String, recoveryHint: String? = nil) {
        self.code = code
        self.message = message
        self.recoveryHint = recoveryHint
    }

    public var errorDescription: String? {
        formatForModel()
    }

    public func formatForModel() -> String {
        if let hint = recoveryHint, !hint.isEmpty {
            return "Error [\(code)]: \(message)\nRecovery hint: \(hint)"
        }
        return "Error [\(code)]: \(message)"
    }
}

/// Retryable infrastructure failure (e.g. LLM HTTP 429/5xx, SSE drop, transient network transition).
public struct TransientInfraError: Error, Sendable, Equatable, LocalizedError {
    public let category: TurnFailureCategory
    public let code: String
    public let message: String
    public let httpStatusCode: Int?
    public let suggestedDelay: Duration?

    public init(
        category: TurnFailureCategory? = nil,
        code: String,
        message: String,
        httpStatusCode: Int? = nil,
        suggestedDelay: Duration? = nil
    ) {
        self.category = category ?? TurnFailureCategory.inferred(fromCode: code, domain: .transientInfra)
        self.code = code
        self.message = message
        self.httpStatusCode = httpStatusCode
        self.suggestedDelay = suggestedDelay
    }

    public var errorDescription: String? {
        "Transient infrastructure error [\(code)]: \(message)"
    }
}

/// Unrecoverable turn-terminating failure (e.g. global loop circuit breaker, emergency OOM, invalid credentials).
public struct FatalTurnError: Error, Sendable, Equatable, LocalizedError {
    public let category: TurnFailureCategory
    public let code: String
    public let message: String
    public let httpStatusCode: Int?

    public init(
        category: TurnFailureCategory? = nil,
        code: String,
        message: String,
        httpStatusCode: Int? = nil
    ) {
        self.category = category ?? TurnFailureCategory.inferred(fromCode: code, domain: .fatalTurn)
        self.code = code
        self.message = message
        self.httpStatusCode = httpStatusCode
    }

    public var errorDescription: String? {
        "Fatal turn error [\(code)]: \(message)"
    }
}

// MARK: - Strict Sendable JSONValue

public enum JSONValue: Sendable, Equatable, Hashable, Codable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .integer(i)
        } else if let d = try? container.decode(Double.self) {
            self = .number(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .integer(let i):
            try container.encode(i)
        case .number(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .array(let arr):
            try container.encode(arr)
        case .object(let obj):
            try container.encode(obj)
        }
    }

    /// Deterministic sorted-key JSON string suitable for KV-Cache-stable tool schemas and hashing.
    public func canonicalJSONString() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard let str = String(data: data, encoding: .utf8) else {
            throw ModelRecoverableError(
                code: "json_encoding_failed",
                message: "Unable to encode JSONValue as UTF-8."
            )
        }
        return str
    }

    public static func objectSchema(
        properties: [String: JSONValue],
        required: [String] = [],
        additionalProperties: Bool = false
    ) -> JSONValue {
        var dict: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(additionalProperties),
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return .object(dict)
    }
}

// MARK: - Tool Traits, Definitions & Execution Contract

/// Concurrency scheduling trait declared by every tool (built-in or plugin).
public enum ToolConcurrencyTrait: String, Sendable, Codable, Hashable {
    /// Parallelizable within a batch up to the active concurrency quota.
    case readOnly
    /// Serialized per canonical target host path; distinct paths may execute concurrently.
    case workspaceMutating
    /// Serialized exclusively within a session (waits for all in-flight operations to drain).
    case exclusive
}

/// Immutable tool schema descriptor exported to the LLM static prefix and tool registry.
public struct ToolDefinition: Sendable, Codable, Equatable, Hashable {
    public let name: String
    public let description: String
    public let parametersSchema: JSONValue
    public let concurrencyTrait: ToolConcurrencyTrait
    public let defaultRiskLevel: RiskLevel

    public var isReadOnly: Bool { concurrencyTrait == .readOnly }

    public init(
        name: String,
        description: String,
        parametersSchema: JSONValue,
        concurrencyTrait: ToolConcurrencyTrait,
        defaultRiskLevel: RiskLevel
    ) {
        self.name = name
        self.description = description
        self.parametersSchema = parametersSchema
        self.concurrencyTrait = concurrencyTrait
        self.defaultRiskLevel = defaultRiskLevel
    }
}

public enum ToolProgressEvent: Sendable, Equatable {
    case started(callID: String, toolName: String)
    case stdoutChunk(callID: String, text: String)
    case stderrChunk(callID: String, text: String)
    case statusMessage(callID: String, message: String)
    case finished(callID: String, toolName: String, isError: Bool)
}

public struct ToolOutputPayload: Sendable, Equatable {
    public let text: String
    public let isError: Bool
    public let errorCode: String?
    public let artifactPaths: [String]
    public let metadata: [String: String]
    /// Structured visual/document attachments returned by this tool (persisted as lightweight metadata only).
    public let attachments: [AttachmentDescriptor]

    public init(
        text: String,
        isError: Bool = false,
        errorCode: String? = nil,
        artifactPaths: [String] = [],
        metadata: [String: String] = [:],
        attachments: [AttachmentDescriptor] = []
    ) {
        self.text = text
        self.isError = isError
        self.errorCode = errorCode
        self.artifactPaths = artifactPaths
        self.metadata = metadata
        self.attachments = attachments
    }
}

/// Complete runtime and persistence context passed to tools inside `ToolExecutionEngine`.
public struct ToolInvocationContext: Sendable {
    public let sessionID: SessionID
    public let turnID: UUID?
    public let callID: String
    public let runtimeContext: RuntimeSessionContext
    /// Strongly-typed workspace ownership binding for deterministic policy & subagent scoping.
    public let workspaceBinding: SessionWorkspaceBinding
    /// Optional workspace root boundary for policy risk scoping (defaults to runtime locality rules when `nil`).
    public let workspaceRoot: String?
    public let runtime: any ExecutionRuntime
    public let fileSystem: any SessionFileSystem
    public let sessionStore: SessionStore
    public let fileEditGuard: FileEditGuard
    public let planStore: PlanStore
    public let processRegistry: BackgroundProcessRegistry
    public let redactor: Redactor?
    public let emitProgress: @Sendable (ToolProgressEvent) async -> Void

    public init(
        sessionID: SessionID,
        turnID: UUID?,
        callID: String,
        runtimeContext: RuntimeSessionContext,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        workspaceRoot: String? = nil,
        runtime: any ExecutionRuntime,
        fileSystem: any SessionFileSystem,
        sessionStore: SessionStore,
        fileEditGuard: FileEditGuard,
        planStore: PlanStore,
        processRegistry: BackgroundProcessRegistry,
        redactor: Redactor? = nil,
        emitProgress: @escaping @Sendable (ToolProgressEvent) async -> Void = { _ in }
    ) {
        self.sessionID = sessionID
        self.turnID = turnID
        self.callID = callID
        self.runtimeContext = runtimeContext
        self.workspaceBinding = workspaceBinding
        self.workspaceRoot = workspaceRoot
        self.runtime = runtime
        self.fileSystem = fileSystem
        self.sessionStore = sessionStore
        self.fileEditGuard = fileEditGuard
        self.planStore = planStore
        self.processRegistry = processRegistry
        self.redactor = redactor
        self.emitProgress = emitProgress
    }
}

/// Core contract implemented by every built-in tool, plugin tool, and MCP adapter.
public protocol AgentTool: Sendable {
    var definition: ToolDefinition { get }

    /// Declares workspace/session paths touched by this invocation so `ToolExecutionEngine`
    /// can acquire deterministic canonical host path locks BEFORE execution.
    func targetPaths(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) throws -> [String]

    /// Constructs the security policy subject inspected by `PolicyEngine` BEFORE execution.
    func policySubject(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) throws -> PolicySubject

    /// Executes the tool logic inside the unified governance pipeline.
    func execute(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) async throws -> ToolOutputPayload
}

public extension AgentTool {
    func targetPaths(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) throws -> [String] {
        []
    }

    func policySubject(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) throws -> PolicySubject {
        let paths = (try? targetPaths(argumentsJSON: argumentsJSON, context: context)) ?? []
        let summary: String
        if paths.isEmpty {
            summary = "\(definition.name)(\(argumentsJSON.prefix(120)))"
        } else {
            summary = "\(definition.name) -> \(paths.joined(separator: ", "))"
        }
        return .toolInvocation(
            toolName: definition.name,
            riskLevel: definition.defaultRiskLevel,
            summary: summary,
            scopeKey: "tool:\(definition.name)",
            targetPaths: paths,
            workingDirectory: context.runtimeContext.workingDirectory,
            workspaceRoot: context.workspaceRoot,
            homeDirectory: context.runtime.descriptor.homeDirectory
        )
    }
}

// MARK: - Strict Tool Argument Decoding

public enum ToolArgumentDecoder {
    public static func decode<T: Decodable>(_ type: T.Type, from argumentsJSON: String, toolName: String) throws -> T {
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? "{}" : trimmed
        guard let data = effective.data(using: .utf8) else {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "Arguments for '\(toolName)' are not valid UTF-8.",
                recoveryHint: "Provide a valid UTF-8 JSON object matching the '\(toolName)' schema."
            )
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "Invalid JSON arguments for '\(toolName)': \(error.localizedDescription)",
                recoveryHint: "Verify required fields and parameter types against the '\(toolName)' tool schema."
            )
        }
    }
}
