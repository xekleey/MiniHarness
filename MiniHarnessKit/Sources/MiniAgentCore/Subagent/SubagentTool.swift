import Foundation
import MiniRuntimeSPI

// MARK: - Unified Core Tool: `subagent`

/// Foreground-synchronous, parallel-fan-out-capable subagent delegation tool with `resume_id` continuation.
///
/// Design:
/// - Single concise tool schema modeled after Claude Code (`Agent`) and OpenCode (`task`).
/// - Multiple `subagent` calls emitted in one parent assistant turn run concurrently inside
///   `ToolExecutionEngine` (bounded by `SubagentCoordinator`'s concurrency limiter).
/// - Every invocation runs as a first-class persisted child session on `AgentOrchestrator` and returns
///   a `subagent_id` in both text header and durable `ToolResultRecord.metadata` for seamless resumption.
public struct SubagentTool: AgentTool, Sendable {
    public static let toolName = "subagent"

    private struct Arguments: Decodable {
        let role: String
        let description: String
        let prompt: String
        let resumeID: String?
        let workingDirectory: String?
        let maxSteps: Int?

        private enum CodingKeys: String, CodingKey {
            case role
            case description
            case prompt
            case resumeID = "resume_id"
            case workingDirectory = "working_directory"
            case maxSteps = "max_steps"
        }
    }

    public let coordinator: SubagentCoordinator

    public let definition = ToolDefinition(
        name: SubagentTool.toolName,
        description: """
        Delegate a focused task to an isolated-context subagent running as a child session. Emit multiple `subagent` calls in the same turn to run independent tasks in parallel.
        Roles:
        - `explore`: Strictly read-only codebase/workspace investigation (fs_read, fs_list, fs_grep, process_poll). Ideal for fast parallel search and analysis.
        - `general`: Full-capability engineering worker (file read/write/edit, shell_exec, processes, MCP) for self-contained implementation, refactoring, or verification.
        - `plan`: Strictly read-only architecture and implementation planning specialist.
        Pass `resume_id` (from a previous `subagent` result) to continue the same subagent with its full preserved history.
        """,
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "role": .object([
                    "type": .string("string"),
                    "enum": .array(SubagentRole.allCases.map { .string($0.rawValue) }),
                    "description": .string("Subagent role profile determining tool boundary and system prompt: 'explore' (read-only), 'general' (read/write/shell), or 'plan' (read-only architect)."),
                ]),
                "description": .object([
                    "type": .string("string"),
                    "description": .string("Short 3-8 word task label shown live in the UI (e.g. 'Trace auth token refresh flow')."),
                ]),
                "prompt": .object([
                    "type": .string("string"),
                    "description": .string("Detailed, self-contained task instructions, context, and expected output format for the subagent."),
                ]),
                "resume_id": .object([
                    "type": .string("string"),
                    "description": .string("Optional subagent_id from a previous subagent call in this session to resume that subagent with its full conversation history."),
                ]),
                "working_directory": .object([
                    "type": .string("string"),
                    "description": .string("Optional guest working directory override (defaults to the current session working directory)."),
                ]),
                "max_steps": .object([
                    "type": .string("integer"),
                    "description": .string("Optional step limit clamped to the role's configured ceiling."),
                ]),
            ],
            required: ["role", "description", "prompt"]
        ),
        concurrencyTrait: .readOnly,
        defaultRiskLevel: .low
    )

    public init(coordinator: SubagentCoordinator) {
        self.coordinator = coordinator
    }

    public func execute(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        let normalizedRoleRaw = args.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let role = SubagentRole(rawValue: normalizedRoleRaw) else {
            let validList = SubagentRole.allCases.map(\.rawValue).joined(separator: ", ")
            throw ModelRecoverableError(
                code: "invalid_subagent_role",
                message: "Unknown subagent role '\(args.role)'.",
                recoveryHint: "Use one of the supported roles: \(validList)."
            )
        }

        let result = try await coordinator.run(
            role: role,
            description: args.description,
            prompt: args.prompt,
            resumeID: args.resumeID,
            workingDirectoryOverride: args.workingDirectory,
            maxSteps: args.maxSteps,
            parentCallID: context.callID,
            parentTurnID: context.turnID,
            runtimeContext: context.runtimeContext,
            runtime: context.runtime,
            emitProgress: context.emitProgress
        )

        let header = """
        Subagent Result (subagent_id=\(result.childSessionID.uuidString), role=\(result.role.rawValue), status=\(result.status.rawValue), steps=\(result.stepsUsed), tokens=\(result.totalTokens), model=\(result.modelID)):
        """
        let metadata: [String: String] = [
            SubagentMetadataKey.subagentID: result.childSessionID.uuidString,
            SubagentMetadataKey.role: result.role.rawValue,
            SubagentMetadataKey.modelID: result.modelID,
            SubagentMetadataKey.status: result.status.rawValue,
            SubagentMetadataKey.stepsUsed: String(result.stepsUsed),
            SubagentMetadataKey.inputTokens: String(result.usage.inputTokens),
            SubagentMetadataKey.outputTokens: String(result.usage.outputTokens),
            SubagentMetadataKey.cachedInputTokens: String(result.usage.cachedInputTokens),
            SubagentMetadataKey.resumed: result.wasResumed ? "true" : "false",
        ]

        return ToolOutputPayload(
            text: header + "\n" + result.summary,
            isError: result.isError,
            errorCode: result.errorCode,
            metadata: metadata
        )
    }
}
