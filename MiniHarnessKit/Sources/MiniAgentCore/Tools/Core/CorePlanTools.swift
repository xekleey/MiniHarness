import Foundation
import MiniRuntimeSPI

// MARK: - plan_update

public struct PlanUpdateTool: AgentTool, Sendable {
    private struct StepInput: Decodable {
        let id: String
        let title: String
        let status: PlanStepStatus?
        let notes: String?
    }

    private struct Arguments: Decodable {
        let action: String
        let goal: String?
        let steps: [StepInput]?
        let stepID: String?
        let status: PlanStepStatus?
        let notes: String?
    }

    public let definition = ToolDefinition(
        name: "plan_update",
        description: "Initialize/replace the session task plan (action='set') or update a single plan step status/notes (action='update_step'). Plans persist across Epoch Compaction.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "action": .object([
                    "type": .string("string"),
                    "enum": .array([.string("set"), .string("update_step")]),
                    "description": .string("Operation mode: 'set' replaces the plan with goal+steps; 'update_step' updates one step by stepID."),
                ]),
                "goal": .object([
                    "type": .string("string"),
                    "description": .string("Overall task goal (required when action='set')."),
                ]),
                "steps": .object([
                    "type": .string("array"),
                    "description": .string("Ordered plan steps (required when action='set')."),
                    "items": JSONValue.objectSchema(
                        properties: [
                            "id": .object(["type": .string("string")]),
                            "title": .object(["type": .string("string")]),
                            "status": .object([
                                "type": .string("string"),
                                "enum": .array(PlanStepStatus.allCases.map { .string($0.rawValue) }),
                            ]),
                            "notes": .object(["type": .string("string")]),
                        ],
                        required: ["id", "title"]
                    ),
                ]),
                "stepID": .object([
                    "type": .string("string"),
                    "description": .string("Identifier of the step to update (required when action='update_step')."),
                ]),
                "status": .object([
                    "type": .string("string"),
                    "enum": .array(PlanStepStatus.allCases.map { .string($0.rawValue) }),
                    "description": .string("New status for stepID (required when action='update_step')."),
                ]),
                "notes": .object([
                    "type": .string("string"),
                    "description": .string("Optional updated progress notes for stepID."),
                ]),
            ],
            required: ["action"]
        ),
        concurrencyTrait: .exclusive,
        defaultRiskLevel: .low
    )

    public init() {}

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)

        switch args.action {
        case "set":
            guard let goal = args.goal else {
                throw ModelRecoverableError(
                    code: "invalid_arguments",
                    message: "Missing required 'goal' for plan_update action='set'."
                )
            }
            guard let stepInputs = args.steps else {
                throw ModelRecoverableError(
                    code: "invalid_arguments",
                    message: "Missing required 'steps' array for plan_update action='set'."
                )
            }
            let steps = stepInputs.map {
                PlanStep(
                    id: $0.id,
                    title: $0.title,
                    status: $0.status ?? .pending,
                    notes: $0.notes
                )
            }
            let (plan, _) = try await context.planStore.setPlan(
                for: context.sessionID,
                goal: goal,
                steps: steps,
                turnID: context.turnID
            )
            return ToolOutputPayload(text: plan.renderForContextTail())

        case "update_step":
            guard let stepID = args.stepID else {
                throw ModelRecoverableError(
                    code: "invalid_arguments",
                    message: "Missing required 'stepID' for plan_update action='update_step'."
                )
            }
            guard let status = args.status else {
                throw ModelRecoverableError(
                    code: "invalid_arguments",
                    message: "Missing required 'status' for plan_update action='update_step'."
                )
            }
            let (plan, _) = try await context.planStore.updateStep(
                for: context.sessionID,
                stepID: stepID,
                status: status,
                notes: args.notes,
                turnID: context.turnID
            )
            return ToolOutputPayload(text: plan.renderForContextTail())

        default:
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "Unsupported plan_update action '\(args.action)'. Allowed actions: 'set', 'update_step'."
            )
        }
    }
}
