import Foundation
import os

// MARK: - Cross-Agent Canonical File Path Lock Coordinator

private final class PathLockGate: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<Void, Error>?
        var result: Result<Void, Error>?
        var isResumed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func install(_ continuation: CheckedContinuation<Void, Error>) {
        let immediate: Result<Void, Error>? = lock.withLock { state in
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

    @discardableResult
    func finish(with result: Result<Void, Error>) -> Bool {
        enum Action {
            case alreadyFinished
            case storedForInstall
            case resumeNow(CheckedContinuation<Void, Error>)
        }

        let action: Action = lock.withLock { state in
            if state.isResumed || state.result != nil {
                return .alreadyFinished
            }
            if let stored = state.continuation {
                state.continuation = nil
                state.isResumed = true
                return .resumeNow(stored)
            }
            state.result = result
            return .storedForInstall
        }

        switch action {
        case .alreadyFinished:
            return false
        case .storedForInstall:
            return true
        case .resumeNow(let cont):
            cont.resume(with: result)
            return true
        }
    }
}

/// Fair, deadlock-free canonical file path RW lock coordinator shared across a parent session
/// and its concurrent child subagent sessions.
///
/// Guarantees:
/// - **Multi-reader / Single-writer**: Concurrent `.read` operations on the same path proceed in parallel;
///   `.write` operations acquire exclusive access to every canonical target path.
/// - **Deadlock-free**: Acquires all target paths atomically in sorted canonical order (no incremental AB-BA lock cycles).
/// - **Zero lease leaks**: Cancellation races against waiter drains are resolved atomically via `PathLockGate`.
/// - **DAG separation**: Completely decoupled from per-session `.exclusive` barriers so parent `subagent` tool calls
///   (which declare `targetPaths = []`) never deadlock against child `shell_exec` or file mutations.
public actor SharedPathLockCoordinator {
    public enum AccessMode: Sendable, Equatable, Hashable {
        case read
        case write
    }

    public struct Lease: Sendable, Equatable, Hashable {
        let mode: AccessMode
        let canonicalPaths: [String]
    }

    private struct Waiter {
        let id: UUID
        let mode: AccessMode
        let canonicalPaths: [String]
        let gate: PathLockGate
    }

    private var readersByPath: [String: Int] = [:]
    private var writersByPath: [String: Int] = [:]
    private var queue: [Waiter] = []

    public init() {}

    public func acquire(
        mode: AccessMode,
        canonicalPaths: [String]
    ) async throws -> Lease {
        let normalized = Array(Set(canonicalPaths)).sorted()
        guard !normalized.isEmpty else {
            return Lease(mode: mode, canonicalPaths: [])
        }
        try Task.checkCancellation()

        if canGrantImmediately(mode: mode, paths: normalized, earlierWaiters: queue) {
            grant(mode: mode, paths: normalized)
            return Lease(mode: mode, canonicalPaths: normalized)
        }

        let waiterID = UUID()
        let gate = PathLockGate()
        queue.append(Waiter(id: waiterID, mode: mode, canonicalPaths: normalized, gate: gate))

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
            }
        } onCancel: {
            gate.finish(with: .failure(CancellationError()))
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }

        return Lease(mode: mode, canonicalPaths: normalized)
    }

    public func release(_ lease: Lease) {
        guard !lease.canonicalPaths.isEmpty else { return }
        switch lease.mode {
        case .read:
            for path in lease.canonicalPaths {
                let next = max(0, (readersByPath[path] ?? 0) - 1)
                if next == 0 {
                    readersByPath.removeValue(forKey: path)
                } else {
                    readersByPath[path] = next
                }
            }
        case .write:
            for path in lease.canonicalPaths {
                let next = max(0, (writersByPath[path] ?? 0) - 1)
                if next == 0 {
                    writersByPath.removeValue(forKey: path)
                } else {
                    writersByPath[path] = next
                }
            }
        }
        drainQueue()
    }

    private func cancelWaiter(id: UUID) {
        queue.removeAll { $0.id == id }
        drainQueue()
    }

    private func drainQueue() {
        var idx = 0
        while idx < queue.count {
            let candidate = queue[idx]
            let earlier = Array(queue[..<idx])
            if canGrantImmediately(mode: candidate.mode, paths: candidate.canonicalPaths, earlierWaiters: earlier) {
                queue.remove(at: idx)
                if candidate.gate.finish(with: .success(())) {
                    grant(mode: candidate.mode, paths: candidate.canonicalPaths)
                }
                continue
            }
            idx += 1
        }
    }

    private func canGrantImmediately(
        mode: AccessMode,
        paths: [String],
        earlierWaiters: [Waiter]
    ) -> Bool {
        switch mode {
        case .read:
            for path in paths {
                if (writersByPath[path] ?? 0) > 0 {
                    return false
                }
                if earlierWaiters.contains(where: { $0.mode == .write && $0.canonicalPaths.contains(path) }) {
                    return false
                }
            }
            return true

        case .write:
            for path in paths {
                if (writersByPath[path] ?? 0) > 0 || (readersByPath[path] ?? 0) > 0 {
                    return false
                }
                if earlierWaiters.contains(where: { $0.canonicalPaths.contains(path) }) {
                    return false
                }
            }
            return true
        }
    }

    private func grant(mode: AccessMode, paths: [String]) {
        switch mode {
        case .read:
            for path in paths {
                readersByPath[path, default: 0] += 1
            }
        case .write:
            for path in paths {
                writersByPath[path, default: 0] += 1
            }
        }
    }
}
