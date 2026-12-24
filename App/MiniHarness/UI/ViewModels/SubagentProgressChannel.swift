import Foundation
import MiniAgentCore
import MiniRuntimeSPI

/// High-frequency, non-`@Observable` live progress channel delivering `SubagentRunSnapshot` updates
/// directly from `WorkspaceStore` to visible UIKit `ToolGroupBlockCell` rows.
///
/// Keeping subagent step/tool progress off SwiftUI `@Observable` state guarantees zero SwiftUI
/// `body` invalidation, zero `collectionView.reloadData()` flicker, and zero spinner resets.
@MainActor
final class SubagentProgressChannel {
    private(set) var current: [String: SubagentRunSnapshot] = [:]
    private var observers: [UUID: ([String: SubagentRunSnapshot]) -> Void] = [:]

    func publish(_ snapshotsByCallID: [String: SubagentRunSnapshot]) {
        guard current != snapshotsByCallID else { return }
        current = snapshotsByCallID
        for handler in observers.values {
            handler(snapshotsByCallID)
        }
    }

    @discardableResult
    func observe(_ handler: @escaping ([String: SubagentRunSnapshot]) -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        return token
    }

    func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }
}
