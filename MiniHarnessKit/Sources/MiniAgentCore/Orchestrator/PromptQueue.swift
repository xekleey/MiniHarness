import Foundation
import os

// MARK: - Canonical Pending Prompt Models

/// Dispatch priority for a pending user prompt while a session or chat is executing (or held).
public enum PromptDispatchMode: String, Sendable, Codable, Hashable {
    /// Queued FIFO behind the active turn; executes after the active turn completes naturally.
    case followUp
    /// High-priority steering; preempts the active turn at the earliest safe boundary
    /// (mid-turn injection for built-in Agent / PureChat MCP loops, or cancel-and-preempt for ACP).
    case steer
}

/// Immutable pending user prompt awaiting execution or mid-turn steering injection.
public struct QueuedPrompt: Sendable, Equatable, Hashable, Identifiable {
    public let id: UUID
    public let text: String
    public let attachments: [AttachmentDescriptor]
    public let mode: PromptDispatchMode
    public let enqueuedAt: Date

    public init(
        id: UUID = UUID(),
        text: String,
        attachments: [AttachmentDescriptor] = [],
        mode: PromptDispatchMode = .followUp,
        enqueuedAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.mode = mode
        self.enqueuedAt = enqueuedAt
    }

    public func withMode(_ newMode: PromptDispatchMode) -> QueuedPrompt {
        QueuedPrompt(
            id: id,
            text: text,
            attachments: attachments,
            mode: newMode,
            enqueuedAt: enqueuedAt
        )
    }
}

// MARK: - Unified Single-Shot Completion Gate

/// Thread-safe one-shot waiter gate shared across `AgentOrchestrator`, `DirectACPAgentDriver`, and `PureChatEngine`.
final class PromptCompletionGate<Summary: Sendable>: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<Summary, Error>?
        var result: Result<Summary, Error>?
        var isResumed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func wait(onCancel: @escaping @Sendable () -> Void = {}) async throws -> Summary {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<Summary, Error>? = lock.withLock { state in
                    if let existing = state.result, !state.isResumed {
                        state.isResumed = true
                        return existing
                    }
                    state.continuation = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.finish(with: .failure(CancellationError()))
            onCancel()
        }
    }

    func finish(with result: Result<Summary, Error>) {
        let cont: CheckedContinuation<Summary, Error>? = lock.withLock { state in
            guard !state.isResumed, state.result == nil else { return nil }
            if let existing = state.continuation {
                state.continuation = nil
                state.isResumed = true
                return existing
            }
            state.result = result
            return nil
        }
        cont?.resume(with: result)
    }
}

// MARK: - Actor-Owned Deterministic Prompt Queue Storage

/// Actor-isolated priority-partitioned prompt queue maintaining a strict invariant:
/// all `.steer` entries (in FIFO order) precede all `.followUp` entries (in FIFO order).
struct PromptQueueStorage<Summary: Sendable> {
    struct Entry {
        let prompt: QueuedPrompt
        let gate: PromptCompletionGate<Summary>?
    }

    private var entries: [Entry] = []

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    var hasSteering: Bool {
        entries.first?.prompt.mode == .steer
    }

    var steeringCount: Int {
        var n = 0
        for entry in entries {
            if entry.prompt.mode == .steer {
                n += 1
            } else {
                break
            }
        }
        return n
    }

    var snapshot: [QueuedPrompt] {
        entries.map(\.prompt)
    }

    mutating func enqueue(
        _ prompt: QueuedPrompt,
        gate: PromptCompletionGate<Summary>?
    ) {
        let entry = Entry(prompt: prompt, gate: gate)
        switch prompt.mode {
        case .steer:
            let insertIndex = entries.firstIndex(where: { $0.prompt.mode != .steer }) ?? entries.count
            entries.insert(entry, at: insertIndex)
        case .followUp:
            entries.append(entry)
        }
    }

    /// Promotes an existing pending `.followUp` entry into the `.steer` partition (preserving FIFO among steers).
    /// Returns the updated `QueuedPrompt` if the item was found (even if already `.steer`), or `nil` if not in queue.
    @discardableResult
    mutating func promoteToSteer(id: UUID) -> (prompt: QueuedPrompt, didChange: Bool)? {
        guard let index = entries.firstIndex(where: { $0.prompt.id == id }) else {
            return nil
        }
        let existing = entries[index]
        if existing.prompt.mode == .steer {
            return (existing.prompt, false)
        }
        entries.remove(at: index)
        let promoted = existing.prompt.withMode(.steer)
        let insertIndex = entries.firstIndex(where: { $0.prompt.mode != .steer }) ?? entries.count
        entries.insert(Entry(prompt: promoted, gate: existing.gate), at: insertIndex)
        return (promoted, true)
    }

    /// Removes a single pending entry by ID.
    @discardableResult
    mutating func remove(id: UUID) -> Entry? {
        guard let index = entries.firstIndex(where: { $0.prompt.id == id }) else {
            return nil
        }
        return entries.remove(at: index)
    }

    /// Pops and returns all `.steer` entries in FIFO order.
    mutating func popAllSteering() -> [Entry] {
        let count = steeringCount
        guard count > 0 else { return [] }
        let popped = Array(entries[..<count])
        entries.removeFirst(count)
        return popped
    }

    /// Pops the next entry to execute (`.steer` first, then `.followUp`).
    mutating func popNext() -> Entry? {
        guard !entries.isEmpty else { return nil }
        return entries.removeFirst()
    }

    /// Removes and returns all pending entries.
    @discardableResult
    mutating func removeAll() -> [Entry] {
        let all = entries
        entries.removeAll()
        return all
    }
}
