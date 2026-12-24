import Foundation
#if canImport(os)
import os
#endif

/// Thread-safe multicast state broadcaster backed by independent bounded `AsyncStream`s.
///
/// Guarantees:
/// - Every `subscribe()` call receives the current state immediately upon registration,
///   then receives every subsequent state transition in strict FIFO order without competing
///   with other subscribers.
/// - Subscriber continuations are automatically cleaned up when their consumer cancels or finishes.
/// - `continuation.yield` and `continuation.finish` are NEVER invoked while holding the internal
///   storage lock, preventing AB-BA deadlocks with Swift's `StatusRecordLock` during `Task.cancel()`.
public final class StateBroadcaster<State: Sendable>: Sendable {
    private struct SubscriberState: Sendable {
        let continuation: AsyncStream<State>.Continuation
        var pending: [State]
        var finishPending: Bool = false
        var isDraining: Bool = false
    }

    private struct Storage: Sendable {
        var current: State
        var isFinished: Bool = false
        var subscribers: [UUID: SubscriberState] = [:]
    }

    #if canImport(os)
    private let lock: OSAllocatedUnfairLock<Storage>
    #else
    private let nsLock = NSLock()
    private nonisolated(unsafe) var storage: Storage
    #endif

    public init(initialState: State) {
        #if canImport(os)
        self.lock = OSAllocatedUnfairLock(initialState: Storage(current: initialState))
        #else
        self.storage = Storage(current: initialState)
        #endif
    }

    public var currentState: State {
        withStorage { $0.current }
    }

    public var subscriberCount: Int {
        withStorage { $0.subscribers.count }
    }

    public func subscribe(
        bufferingPolicy: AsyncStream<State>.Continuation.BufferingPolicy = .bufferingNewest(32)
    ) -> AsyncStream<State> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            let finishedSnapshot: State? = withStorage { state in
                if state.isFinished {
                    return state.current
                }
                // Queue the initial snapshot and claim the drain loop under lock so concurrent
                // `send(_:)` calls can never deliver a newer state ahead of `initial`, while keeping
                // `continuation.yield` strictly outside the lock.
                state.subscribers[token] = SubscriberState(
                    continuation: continuation,
                    pending: [state.current],
                    finishPending: false,
                    isDraining: true
                )
                return nil
            }

            if let finishedSnapshot {
                continuation.yield(finishedSnapshot)
                continuation.finish()
                return
            }

            continuation.onTermination = { [weak self] _ in
                self?.removeSubscriber(token)
            }
            drainSubscriber(token)
        }
    }

    public func send(_ newState: State) {
        let tokensToDrain = withStorage { state -> [UUID] in
            guard !state.isFinished else { return [] }
            state.current = newState
            var drainTokens: [UUID] = []
            drainTokens.reserveCapacity(state.subscribers.count)
            for token in state.subscribers.keys {
                state.subscribers[token]?.pending.append(newState)
                if state.subscribers[token]?.isDraining == false {
                    state.subscribers[token]?.isDraining = true
                    drainTokens.append(token)
                }
            }
            return drainTokens
        }
        for token in tokensToDrain {
            drainSubscriber(token)
        }
    }

    public func finish() {
        let tokensToDrain = withStorage { state -> [UUID] in
            guard !state.isFinished else { return [] }
            state.isFinished = true
            var drainTokens: [UUID] = []
            drainTokens.reserveCapacity(state.subscribers.count)
            for token in state.subscribers.keys {
                state.subscribers[token]?.finishPending = true
                if state.subscribers[token]?.isDraining == false {
                    state.subscribers[token]?.isDraining = true
                    drainTokens.append(token)
                }
            }
            return drainTokens
        }
        for token in tokensToDrain {
            drainSubscriber(token)
        }
    }

    private enum DrainAction: Sendable {
        case yield(AsyncStream<State>.Continuation, [State])
        case finish(AsyncStream<State>.Continuation)
        case done
    }

    private func drainSubscriber(_ token: UUID) {
        while true {
            let action: DrainAction = withStorage { state in
                guard var subscriber = state.subscribers[token] else {
                    return .done
                }
                if !subscriber.pending.isEmpty {
                    let batch = subscriber.pending
                    subscriber.pending.removeAll(keepingCapacity: true)
                    state.subscribers[token] = subscriber
                    return .yield(subscriber.continuation, batch)
                }
                if subscriber.finishPending {
                    state.subscribers.removeValue(forKey: token)
                    return .finish(subscriber.continuation)
                }
                subscriber.isDraining = false
                state.subscribers[token] = subscriber
                return .done
            }

            switch action {
            case .yield(let continuation, let batch):
                for item in batch {
                    continuation.yield(item)
                }
            case .finish(let continuation):
                continuation.finish()
                return
            case .done:
                return
            }
        }
    }

    private func removeSubscriber(_ token: UUID) {
        withStorage { state in
            _ = state.subscribers.removeValue(forKey: token)
        }
    }

    private func withStorage<R: Sendable>(_ body: @Sendable (inout Storage) -> R) -> R {
        #if canImport(os)
        return lock.withLock(body)
        #else
        nsLock.lock()
        defer { nsLock.unlock() }
        return body(&storage)
        #endif
    }
}
