import Foundation

/// Lightweight `@MainActor` FIFO async mutex ensuring at most one browser operation runs
/// against a given `AgentBrowserTab` at a time, eliminating `@MainActor` re-entrancy races
/// across `browser_use` and user Sheet actions.
@MainActor
final class AsyncSerialGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var locked: Bool = false
    private var invalidationError: (any Error)?
    private var waiters: [Waiter] = []

    func withLock<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    /// Terminates all pending waiters and rejects future acquisitions (used when tearing down a tab).
    func invalidate(with error: any Error = CancellationError()) {
        guard invalidationError == nil else { return }
        invalidationError = error
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(throwing: error)
        }
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if let invalidationError {
            throw invalidationError
        }
        if !locked {
            locked = true
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if let invalidationError = self.invalidationError {
                    continuation.resume(throwing: invalidationError)
                } else if !self.locked {
                    self.locked = true
                    continuation.resume(returning: ())
                } else {
                    self.waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: waiterID)
            }
        }
    }

    private func release() {
        if let invalidationError {
            locked = false
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.continuation.resume(throwing: invalidationError)
            }
            return
        }
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: ())
        } else {
            locked = false
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: index)
        removed.continuation.resume(throwing: CancellationError())
    }
}
