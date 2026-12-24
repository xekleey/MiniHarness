import Foundation
import MiniAgentCore
import MiniRuntimeSPI

/// High-frequency, non-`@Observable` streaming channel delivering live assistant token deltas
/// directly from `WorkspaceStore` to the UIKit `ChatTranscriptViewController`.
///
/// Keeping streaming deltas off `WorkspaceStore.activeSessionDetail` guarantees zero SwiftUI
/// root/workspace/composer invalidation, zero `contextUsage` recomputation, and zero O(N)
/// persisted-history diffing while tokens arrive.
@MainActor
final class LiveStreamChannel {
    struct Snapshot: Equatable, Sendable {
        let sessionID: SessionID
        let turnID: UUID
        let stepIndex: Int
        let startedAt: Date
        let item: ConversationTimelineItem
        let latestUsage: TokenUsage?
        let toolStates: [String: ToolExecutionState]

        init(
            sessionID: SessionID,
            turnID: UUID,
            stepIndex: Int,
            startedAt: Date,
            item: ConversationTimelineItem,
            latestUsage: TokenUsage?,
            toolStates: [String: ToolExecutionState] = [:]
        ) {
            self.sessionID = sessionID
            self.turnID = turnID
            self.stepIndex = stepIndex
            self.startedAt = startedAt
            self.item = item
            self.latestUsage = latestUsage
            self.toolStates = toolStates
        }
    }

    private(set) var current: Snapshot?
    private var observers: [UUID: (Snapshot?) -> Void] = [:]

    func publish(_ snapshot: Snapshot?) {
        guard current != snapshot else { return }
        current = snapshot
        for handler in observers.values {
            handler(snapshot)
        }
    }

    @discardableResult
    func observe(_ handler: @escaping (Snapshot?) -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        return token
    }

    func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }
}
