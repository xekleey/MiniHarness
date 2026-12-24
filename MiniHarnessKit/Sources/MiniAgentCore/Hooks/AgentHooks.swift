import Foundation
import MiniRuntimeSPI

// MARK: - Hook Contexts & Decisions

public struct TurnHookContext: Sendable {
    public let sessionID: SessionID
    public let turnID: UUID
    public let userInput: String?
    public let runtimeDescriptor: RuntimeDescriptor
    public let timestamp: Date

    public init(
        sessionID: SessionID,
        turnID: UUID,
        userInput: String? = nil,
        runtimeDescriptor: RuntimeDescriptor,
        timestamp: Date = Date()
    ) {
        self.sessionID = sessionID
        self.turnID = turnID
        self.userInput = userInput
        self.runtimeDescriptor = runtimeDescriptor
        self.timestamp = timestamp
    }
}

public struct BeforeToolHookContext: Sendable {
    public let sessionID: SessionID
    public let turnID: UUID?
    public let call: ToolCallRecord
    public let toolDefinition: ToolDefinition
    public let runtimeDescriptor: RuntimeDescriptor
    public let policySubject: PolicySubject
    public let redactor: Redactor?

    public init(
        sessionID: SessionID,
        turnID: UUID?,
        call: ToolCallRecord,
        toolDefinition: ToolDefinition,
        runtimeDescriptor: RuntimeDescriptor,
        policySubject: PolicySubject,
        redactor: Redactor? = nil
    ) {
        self.sessionID = sessionID
        self.turnID = turnID
        self.call = call
        self.toolDefinition = toolDefinition
        self.runtimeDescriptor = runtimeDescriptor
        self.policySubject = policySubject
        self.redactor = redactor
    }
}

public enum BeforeToolHookDecision: Sendable, Equatable {
    case proceed
    case block(ModelRecoverableError)
    case abortTurn(FatalTurnError)
}

public struct AfterToolHookContext: Sendable {
    public let sessionID: SessionID
    public let turnID: UUID?
    public let call: ToolCallRecord
    public let toolDefinition: ToolDefinition
    public let runtimeDescriptor: RuntimeDescriptor
    public var result: ToolResultRecord
    public var artifactPaths: [String]

    public init(
        sessionID: SessionID,
        turnID: UUID?,
        call: ToolCallRecord,
        toolDefinition: ToolDefinition,
        runtimeDescriptor: RuntimeDescriptor,
        result: ToolResultRecord,
        artifactPaths: [String]
    ) {
        self.sessionID = sessionID
        self.turnID = turnID
        self.call = call
        self.toolDefinition = toolDefinition
        self.runtimeDescriptor = runtimeDescriptor
        self.result = result
        self.artifactPaths = artifactPaths
    }
}

public struct CompactionHookContext: Sendable {
    public let sessionID: SessionID
    public let currentEpoch: Int
    public let estimatedTokens: Int
    public let contextWindowLimit: Int
    public let activePlan: SessionPlan?

    public init(
        sessionID: SessionID,
        currentEpoch: Int,
        estimatedTokens: Int,
        contextWindowLimit: Int,
        activePlan: SessionPlan?
    ) {
        self.sessionID = sessionID
        self.currentEpoch = currentEpoch
        self.estimatedTokens = estimatedTokens
        self.contextWindowLimit = contextWindowLimit
        self.activePlan = activePlan
    }
}

public struct ErrorHookContext: Sendable {
    public let sessionID: SessionID
    public let turnID: UUID?
    public let domain: ErrorDomain
    public let code: String
    public let message: String
    public let toolName: String?

    public init(
        sessionID: SessionID,
        turnID: UUID?,
        domain: ErrorDomain,
        code: String,
        message: String,
        toolName: String? = nil
    ) {
        self.sessionID = sessionID
        self.turnID = turnID
        self.domain = domain
        self.code = code
        self.message = message
        self.toolName = toolName
    }
}

// MARK: - Declarative AgentHook Protocol (All 6 Lifecycle Points)

public protocol AgentHook: Sendable {
    var hookID: String { get }

    func beforeTurn(_ context: TurnHookContext) async throws
    func afterTurn(_ context: TurnHookContext) async throws
    func beforeToolExecution(_ context: inout BeforeToolHookContext) async throws -> BeforeToolHookDecision
    func afterToolExecution(_ context: inout AfterToolHookContext) async throws
    func beforeCompaction(_ context: CompactionHookContext) async throws
    func onError(_ context: ErrorHookContext) async
}

public extension AgentHook {
    func beforeTurn(_ context: TurnHookContext) async throws {}
    func afterTurn(_ context: TurnHookContext) async throws {}
    func beforeToolExecution(_ context: inout BeforeToolHookContext) async throws -> BeforeToolHookDecision { .proceed }
    func afterToolExecution(_ context: inout AfterToolHookContext) async throws {}
    func beforeCompaction(_ context: CompactionHookContext) async throws {}
    func onError(_ context: ErrorHookContext) async {}
}

// MARK: - Ordered Declarative Hook Pipeline

public actor AgentHookPipeline {
    private var hooks: [any AgentHook] = []

    public init(hooks: [any AgentHook] = []) {
        self.hooks = hooks
    }

    public func register(_ hook: any AgentHook) {
        if let idx = hooks.firstIndex(where: { $0.hookID == hook.hookID }) {
            hooks[idx] = hook
        } else {
            hooks.append(hook)
        }
    }

    public func unregister(hookID: String) {
        hooks.removeAll { $0.hookID == hookID }
    }

    public func registeredHookIDs() -> [String] {
        hooks.map(\.hookID)
    }

    public func runBeforeTurn(_ context: TurnHookContext) async throws {
        let snapshot = hooks
        for hook in snapshot {
            try await hook.beforeTurn(context)
        }
    }

    public func runAfterTurn(_ context: TurnHookContext) async throws {
        let snapshot = hooks
        for hook in snapshot {
            try await hook.afterTurn(context)
        }
    }

    public func runBeforeToolExecution(
        _ context: inout BeforeToolHookContext
    ) async throws -> BeforeToolHookDecision {
        let snapshot = hooks
        for hook in snapshot {
            let decision = try await hook.beforeToolExecution(&context)
            switch decision {
            case .proceed:
                continue
            case .block, .abortTurn:
                return decision
            }
        }
        return .proceed
    }

    public func runAfterToolExecution(_ context: inout AfterToolHookContext) async throws {
        let snapshot = hooks
        for hook in snapshot {
            try await hook.afterToolExecution(&context)
        }
    }

    public func runBeforeCompaction(_ context: CompactionHookContext) async throws {
        let snapshot = hooks
        for hook in snapshot {
            try await hook.beforeCompaction(context)
        }
    }

    public func runOnError(_ context: ErrorHookContext) async {
        let snapshot = hooks
        for hook in snapshot {
            await hook.onError(context)
        }
    }
}

// MARK: - Built-in Core Middleware Hooks

/// Guards `shell_exec` commands against oversized inline dialect payloads while allowing
/// standard bashisms through so `ShellExecTool` can transparently switch to on-demand `/bin/bash`.
public struct ShellDialectHook: AgentHook, Sendable {
    public let hookID = "core.shell-dialect"
    public let middleware: ShellDialectMiddleware

    public init(middleware: ShellDialectMiddleware = ShellDialectMiddleware()) {
        self.middleware = middleware
    }

    public func beforeToolExecution(
        _ context: inout BeforeToolHookContext
    ) async throws -> BeforeToolHookDecision {
        guard case .shellCommand(_, let command, _, _, _) = context.policySubject else {
            return .proceed
        }
        let check = middleware.inspect(command: command, for: context.runtimeDescriptor)
        guard check.hasHardLimitViolation else {
            return .proceed
        }
        return .block(
            ModelRecoverableError(
                code: "shell_dialect_incompatible",
                message: check.formatErrorMessage(),
                recoveryHint: "Write oversized scripts to a file via fs_write and execute the file."
            )
        )
    }
}
