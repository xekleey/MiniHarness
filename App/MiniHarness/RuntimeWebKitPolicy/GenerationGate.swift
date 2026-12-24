import Foundation
import os

/// Pure monotonic generation admission & revocation gate shared across WebKit-backed runtimes.
///
/// Guarantees strict monotonicity: generation can only advance forward (never regress) and
/// late I/O callbacks from a revoked generation are rejected deterministically.
final class GenerationGate: @unchecked Sendable {
    private struct State: Sendable {
        var current: UInt64
        var accepting: Bool
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(initialGeneration: UInt64 = 0, accepting: Bool = false) {
        self.lock = OSAllocatedUnfairLock(initialState: State(current: initialGeneration, accepting: accepting))
    }

    var currentGeneration: UInt64 {
        lock.withLock { $0.current }
    }

    var isAccepting: Bool {
        lock.withLock { $0.accepting }
    }

    /// Advances to a strictly newer generation and opens admission.
    @discardableResult
    func advanceAndActivate() -> UInt64 {
        lock.withLock { state in
            state.current &+= 1
            if state.current == 0 { state.current = 1 }
            state.accepting = true
            return state.current
        }
    }

    /// Monotonically activates `generation` iff `generation >= current` (rejects stale regression).
    @discardableResult
    func activate(_ generation: UInt64) -> Bool {
        lock.withLock { state in
            guard generation > 0, generation >= state.current else { return false }
            state.current = generation
            state.accepting = true
            return true
        }
    }

    /// Closes admission for `generation` if it is still the active generation.
    @discardableResult
    func revoke(_ generation: UInt64) -> Bool {
        lock.withLock { state in
            guard state.current == generation else { return false }
            state.accepting = false
            return true
        }
    }

    /// Returns `true` iff `generation` is the active generation and admission is open.
    func isValid(_ generation: UInt64) -> Bool {
        lock.withLock { state in
            state.accepting && state.current == generation
        }
    }
}
