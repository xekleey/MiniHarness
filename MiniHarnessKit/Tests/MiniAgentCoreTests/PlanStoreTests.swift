import Foundation
import Testing
import MiniRuntimeSPI
import MiniAgentCore

@Suite("PlanStore (Structured Working Memory + Compaction Immunity)")
struct PlanStoreTests {
    private func makeTempDir(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
    }

    @Test("Validates plan invariants strictly and increments revisions deterministically")
    func planValidationAndUpdates() async throws {
        let dir = makeTempDir("plan-store")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SessionStore(databaseURL: dir.appendingPathComponent("plans.sqlite"))
        defer { Task { try? await store.close() } }
        let planStore = PlanStore(sessionStore: store)

        let sid = SessionID()
        _ = try await store.createSession(id: sid, title: "Plan Test")

        #expect(try await planStore.currentPlan(for: sid) == nil)

        // Strict validation errors (zero silent coercion).
        await #expect(throws: PlanError.emptyGoal) {
            _ = try await planStore.setPlan(for: sid, goal: "   ", steps: [PlanStep(id: "s1", title: "Step 1")])
        }
        await #expect(throws: PlanError.emptySteps) {
            _ = try await planStore.setPlan(for: sid, goal: "Ship", steps: [])
        }
        await #expect(throws: PlanError.emptyStepID) {
            _ = try await planStore.setPlan(for: sid, goal: "Ship", steps: [PlanStep(id: " ", title: "Step 1")])
        }
        await #expect(throws: PlanError.duplicateStepID("s1")) {
            _ = try await planStore.setPlan(for: sid, goal: "Ship", steps: [
                PlanStep(id: "s1", title: "A"),
                PlanStep(id: "s1", title: "B"),
            ])
        }
        await #expect(throws: PlanError.emptyStepTitle(stepID: "s1")) {
            _ = try await planStore.setPlan(for: sid, goal: "Ship", steps: [PlanStep(id: "s1", title: "")])
        }
        await #expect(throws: PlanError.planNotFound(sessionID: sid)) {
            _ = try await planStore.updateStep(for: sid, stepID: "s1", status: .completed)
        }

        // Valid plan creation.
        let (rev1, _) = try await planStore.setPlan(
            for: sid,
            goal: "Build Stage 2 Persistence",
            steps: [
                PlanStep(id: "sqlite", title: "Implement SessionStore", status: .inProgress),
                PlanStep(id: "vault", title: "Implement SecretVault", status: .pending),
            ]
        )
        #expect(rev1.revision == 1)
        #expect(try await planStore.currentPlan(for: sid) == rev1)

        // Updating unknown step fails explicitly.
        await #expect(throws: PlanError.stepNotFound(stepID: "unknown")) {
            _ = try await planStore.updateStep(for: sid, stepID: "unknown", status: .completed)
        }

        // Update existing step status & notes.
        let (rev2, _) = try await planStore.updateStep(
            for: sid,
            stepID: "sqlite",
            status: .completed,
            notes: "WAL + migrations verified"
        )
        #expect(rev2.revision == 2)
        #expect(rev2.steps[0].status == .completed)
        #expect(rev2.steps[0].notes == "WAL + migrations verified")
        #expect(rev2.steps[1].status == .pending)

        let rendered = rev2.renderForContextTail()
        #expect(rendered.contains("### Active Task Plan (rev 2)"))
        #expect(rendered.contains("- [x] `sqlite`: Implement SessionStore — WAL + migrations verified"))
        #expect(rendered.contains("- [ ] `vault`: Implement SecretVault"))
    }

    @Test("Survives Epoch Compaction and SQLite restart without stale state")
    func compactionAndRestartParity() async throws {
        let dir = makeTempDir("plan-lifecycle")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("plans.sqlite")

        let sid = SessionID()
        let eventIDAtRev2: UUID
        let planRev2: SessionPlan

        do {
            let store = try SessionStore(databaseURL: dbURL)
            let planStore = PlanStore(sessionStore: store)
            _ = try await store.createSession(id: sid, title: "Long Task")

            _ = try await planStore.setPlan(
                for: sid,
                goal: "Refactor Core",
                steps: [
                    PlanStep(id: "a", title: "Step A", status: .inProgress),
                    PlanStep(id: "b", title: "Step B", status: .pending),
                ]
            )

            let (p2, env2) = try await planStore.updateStep(for: sid, stepID: "a", status: .completed)
            planRev2 = p2
            eventIDAtRev2 = env2.id

            // Append Compaction Epoch carrying `preservedPlan`.
            _ = try await store.append(
                .compactionEpoch(CompactionEpochEvent(
                    epochIndex: 1,
                    coveredThroughEventID: eventIDAtRev2,
                    summaryText: "Completed Step A.",
                    preservedPlan: planRev2,
                    estimatedTokensBefore: 90_000,
                    estimatedTokensAfter: 5_000
                )),
                to: sid
            )

            // Advance source to revision 3.
            let (p3, _) = try await planStore.updateStep(for: sid, stepID: "b", status: .completed)
            #expect(p3.revision == 3)

            try await store.close()
        }

        // Reopen from disk and verify Compaction preservation and latest revision parity.
        let reopenedStore = try SessionStore(databaseURL: dbURL)
        defer { Task { try? await reopenedStore.close() } }
        let reopenedPlans = PlanStore(sessionStore: reopenedStore)

        let restoredPlan = try #require(try await reopenedPlans.currentPlan(for: sid))
        #expect(restoredPlan.revision == 3)
        #expect(restoredPlan.steps[0].status == .completed)
        #expect(restoredPlan.steps[1].status == .completed)
    }
}
