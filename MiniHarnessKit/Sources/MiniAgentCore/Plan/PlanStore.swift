import Foundation
import MiniRuntimeSPI

public enum PlanError: Error, Sendable, Equatable, LocalizedError {
    case emptyGoal
    case emptySteps
    case emptyStepID
    case duplicateStepID(String)
    case emptyStepTitle(stepID: String)
    case planNotFound(sessionID: SessionID)
    case stepNotFound(stepID: String)

    public var errorDescription: String? {
        switch self {
        case .emptyGoal:
            return "Plan goal must not be empty."
        case .emptySteps:
            return "Plan must contain at least one step."
        case .emptyStepID:
            return "Plan step identifier must not be empty."
        case .duplicateStepID(let id):
            return "Duplicate plan step identifier '\(id)'."
        case .emptyStepTitle(let id):
            return "Plan step '\(id)' must have a non-empty title."
        case .planNotFound(let sessionID):
            return "No active plan exists for session '\(sessionID)'."
        case .stepNotFound(let stepID):
            return "Plan step '\(stepID)' does not exist in the current plan."
        }
    }
}

/// Structured task plan manager backed directly by `SessionStore`.
///
/// Design invariants:
/// - Single source of truth in `SessionStore` (`.planUpdated` & `.compactionEpoch` events):
///   automatically survives process restart and Epoch Compaction with zero stale cache.
/// - Strictly validates plan invariants before persisting; never silently coerces invalid plans.
public actor PlanStore {
    public let sessionStore: SessionStore

    public init(sessionStore: SessionStore) {
        self.sessionStore = sessionStore
    }

    /// Reconstructs the current active plan from the latest `.planUpdated` or `.compactionEpoch`
    /// event along the session's active conversation branch.
    public func currentPlan(for sessionID: SessionID) async throws -> SessionPlan? {
        guard let latest = try await sessionStore.latestActiveEvent(
            for: sessionID,
            matching: [.planUpdated, .compactionEpoch]
        ) else {
            return nil
        }

        switch latest.payload {
        case .planUpdated(let event):
            return event.plan
        case .compactionEpoch(let event):
            return event.preservedPlan
        default:
            return nil
        }
    }

    /// Replaces or initializes the session's structured task plan and persists a `.planUpdated` event.
    @discardableResult
    public func setPlan(
        for sessionID: SessionID,
        goal: String,
        steps: [PlanStep],
        turnID: UUID? = nil,
        timestamp: Date = Date()
    ) async throws -> (plan: SessionPlan, envelope: SessionEventEnvelope) {
        let validatedGoal = try Self.validateGoal(goal)
        let validatedSteps = try Self.validateSteps(steps)

        let previousRevision = try await currentPlan(for: sessionID)?.revision ?? 0
        let plan = SessionPlan(
            goal: validatedGoal,
            revision: previousRevision + 1,
            steps: validatedSteps,
            updatedAt: timestamp
        )

        let (envelope, _) = try await sessionStore.append(
            .planUpdated(PlanUpdatedEvent(plan: plan)),
            to: sessionID,
            turnID: turnID,
            timestamp: timestamp
        )

        guard case .planUpdated(let persisted) = envelope.payload else {
            preconditionFailure("Expected .planUpdated payload from SessionStore.append")
        }
        return (persisted.plan, envelope)
    }

    /// Updates the status (and optional notes) of a single step by ID, incrementing plan revision.
    @discardableResult
    public func updateStep(
        for sessionID: SessionID,
        stepID: String,
        status: PlanStepStatus,
        notes: String? = nil,
        turnID: UUID? = nil,
        timestamp: Date = Date()
    ) async throws -> (plan: SessionPlan, envelope: SessionEventEnvelope) {
        guard let existing = try await currentPlan(for: sessionID) else {
            throw PlanError.planNotFound(sessionID: sessionID)
        }

        guard let targetIndex = existing.steps.firstIndex(where: { $0.id == stepID }) else {
            throw PlanError.stepNotFound(stepID: stepID)
        }

        var updatedSteps = existing.steps
        let oldStep = updatedSteps[targetIndex]
        let resolvedNotes: String?
        if let notes {
            let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedNotes = trimmed.isEmpty ? nil : trimmed
        } else {
            resolvedNotes = oldStep.notes
        }
        updatedSteps[targetIndex] = PlanStep(
            id: oldStep.id,
            title: oldStep.title,
            status: status,
            notes: resolvedNotes
        )

        let nextPlan = SessionPlan(
            goal: existing.goal,
            revision: existing.revision + 1,
            steps: updatedSteps,
            updatedAt: timestamp
        )

        let (envelope, _) = try await sessionStore.append(
            .planUpdated(PlanUpdatedEvent(plan: nextPlan)),
            to: sessionID,
            turnID: turnID,
            timestamp: timestamp
        )

        guard case .planUpdated(let persisted) = envelope.payload else {
            preconditionFailure("Expected .planUpdated payload from SessionStore.append")
        }
        return (persisted.plan, envelope)
    }

    // MARK: - Validation

    private static func validateGoal(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PlanError.emptyGoal
        }
        return trimmed
    }

    private static func validateSteps(_ steps: [PlanStep]) throws -> [PlanStep] {
        guard !steps.isEmpty else {
            throw PlanError.emptySteps
        }
        var seenIDs = Set<String>()
        var normalized: [PlanStep] = []
        normalized.reserveCapacity(steps.count)

        for step in steps {
            let trimmedID = step.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else {
                throw PlanError.emptyStepID
            }
            guard seenIDs.insert(trimmedID).inserted else {
                throw PlanError.duplicateStepID(trimmedID)
            }
            let trimmedTitle = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTitle.isEmpty else {
                throw PlanError.emptyStepTitle(stepID: trimmedID)
            }
            let trimmedNotes = step.notes?.trimmingCharacters(in: .whitespacesAndNewlines)
            normalized.append(
                PlanStep(
                    id: trimmedID,
                    title: trimmedTitle,
                    status: step.status,
                    notes: (trimmedNotes?.isEmpty == false) ? trimmedNotes : nil
                )
            )
        }
        return normalized
    }
}
