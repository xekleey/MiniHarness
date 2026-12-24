import Foundation
import os

/// Frame-rate stream coalescer (16ms–33ms default window) designed for high-frequency
/// LLM `textDelta` and telemetry updates feeding SwiftUI `@MainActor` projections.
///
/// Guarantees:
/// - **Leading + trailing edge delivery**: emits the first update immediately, coalesces
///   bursts within `window` into the newest value, and flushes the trailing value when
///   the window expires or upstream finishes (the final state is never dropped).
/// - **Priority bypass**: `shouldEmitImmediately(next, previous)` lets phase transitions,
///   approvals, errors, and plan changes bypass the coalescing window with zero lag.
/// - **Deterministic cancellation**: cancelling the consumer immediately cancels the
///   upstream reader and any pending flush timer.
enum ThrottledStreamCoalescer {
    /// Default 24ms coalescing window (~42Hz, strictly inside the 16ms–33ms frame budget).
    static let defaultWindow: Duration = .milliseconds(24)

    static func coalesce<Element: Sendable>(
        _ upstream: AsyncStream<Element>,
        window: Duration = defaultWindow,
        shouldEmitImmediately: @escaping @Sendable (_ next: Element, _ lastEmitted: Element?) -> Bool = { _, _ in false }
    ) -> AsyncStream<Element> {
        let effectiveWindow = max(.zero, window)
        return AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
            let stateLock = OSAllocatedUnfairLock(initialState: CoalescerState<Element>())
            let clock = ContinuousClock()

            let drainEvents: @Sendable () -> Void = {
                while true {
                    let next: DrainAction<Element> = stateLock.withLock { state in
                        if state.isFinished {
                            state.emitQueue.removeAll()
                            state.shouldFinish = false
                            state.isDraining = false
                            return .done
                        }
                        if !state.emitQueue.isEmpty {
                            let batch = state.emitQueue
                            state.emitQueue.removeAll(keepingCapacity: true)
                            return .yield(batch)
                        }
                        if state.shouldFinish {
                            state.shouldFinish = false
                            state.isFinished = true
                            state.isDraining = false
                            return .finish
                        }
                        state.isDraining = false
                        return .done
                    }

                    // NEVER call `continuation.yield` or `continuation.finish` while holding `stateLock`:
                    // yielding wakes a waiting consumer task (acquiring Swift's StatusRecordLock), while
                    // task cancellation holds StatusRecordLock and synchronously invokes `onTermination`
                    // (which acquires `stateLock`) — causing an AB-BA deadlock.
                    switch next {
                    case .yield(let batch):
                        for item in batch {
                            continuation.yield(item)
                        }
                    case .finish:
                        continuation.finish()
                        return
                    case .done:
                        return
                    }
                }
            }

            let flushPending: @Sendable () -> Void = {
                let shouldDrain = stateLock.withLock { state -> Bool in
                    state.flushTask = nil
                    guard !state.isFinished, let pending = state.pending else {
                        return false
                    }
                    state.pending = nil
                    state.lastEmitted = pending
                    state.lastEmitTime = clock.now
                    state.emitQueue.append(pending)
                    guard !state.isDraining else { return false }
                    state.isDraining = true
                    return true
                }
                if shouldDrain {
                    drainEvents()
                }
            }

            let readerTask = Task {
                for await value in upstream {
                    if Task.isCancelled { break }

                    let action: CoalesceAction = stateLock.withLock { state in
                        guard !state.isFinished else { return .coalescedIntoExistingTimer }
                        let now = clock.now
                        let bypass = shouldEmitImmediately(value, state.lastEmitted)
                        let windowElapsed: Bool
                        if effectiveWindow == .zero {
                            windowElapsed = true
                        } else if let last = state.lastEmitTime {
                            windowElapsed = (last.duration(to: now) >= effectiveWindow)
                        } else {
                            windowElapsed = true
                        }

                        if bypass || windowElapsed {
                            let oldTimer = state.flushTask
                            state.flushTask = nil
                            state.pending = nil
                            state.lastEmitted = value
                            state.lastEmitTime = now
                            state.emitQueue.append(value)
                            let shouldDrain = !state.isDraining
                            if shouldDrain {
                                state.isDraining = true
                            }
                            return .emittedNow(oldTimer, shouldDrain: shouldDrain)
                        }

                        state.pending = value
                        if state.flushTask == nil, let last = state.lastEmitTime {
                            let elapsed = last.duration(to: now)
                            let remaining = effectiveWindow > elapsed ? (effectiveWindow - elapsed) : .zero
                            return .scheduleFlush(remaining)
                        }
                        return .coalescedIntoExistingTimer
                    }

                    switch action {
                    case .emittedNow(let oldTimer, let shouldDrain):
                        oldTimer?.cancel()
                        if shouldDrain {
                            drainEvents()
                        }

                    case .scheduleFlush(let delay):
                        let timer = Task {
                            if delay > .zero {
                                try? await clock.sleep(for: delay)
                            }
                            guard !Task.isCancelled else { return }
                            flushPending()
                        }
                        let timerToCancel: Task<Void, Never>? = stateLock.withLock { state in
                            if state.isFinished || state.pending == nil {
                                return timer
                            }
                            let previous = state.flushTask
                            state.flushTask = timer
                            return previous
                        }
                        timerToCancel?.cancel()

                    case .coalescedIntoExistingTimer:
                        break
                    }
                }

                // Upstream ended: enqueue any coalesced trailing value and finish in strict FIFO order.
                let (timerToCancel, shouldDrain) = stateLock.withLock { state -> (Task<Void, Never>?, Bool) in
                    guard !state.isFinished else {
                        let timer = state.flushTask
                        state.flushTask = nil
                        return (timer, false)
                    }
                    let timer = state.flushTask
                    state.flushTask = nil
                    if let trailing = state.pending {
                        state.pending = nil
                        state.emitQueue.append(trailing)
                    }
                    state.shouldFinish = true
                    let claimDrain = !state.isDraining
                    if claimDrain {
                        state.isDraining = true
                    }
                    return (timer, claimDrain)
                }
                timerToCancel?.cancel()
                if shouldDrain {
                    drainEvents()
                }
            }

            continuation.onTermination = { _ in
                let timer = stateLock.withLock { state -> Task<Void, Never>? in
                    state.isFinished = true
                    state.pending = nil
                    state.emitQueue.removeAll()
                    state.shouldFinish = false
                    let existing = state.flushTask
                    state.flushTask = nil
                    return existing
                }
                timer?.cancel()
                readerTask.cancel()
            }
        }
    }

    private enum DrainAction<Element: Sendable>: Sendable {
        case yield([Element])
        case finish
        case done
    }

    private enum CoalesceAction: Sendable {
        case emittedNow(Task<Void, Never>?, shouldDrain: Bool)
        case scheduleFlush(Duration)
        case coalescedIntoExistingTimer
    }

    private struct CoalescerState<Element: Sendable>: Sendable {
        var lastEmitted: Element?
        var lastEmitTime: ContinuousClock.Instant?
        var pending: Element?
        var emitQueue: [Element] = []
        var shouldFinish: Bool = false
        var isDraining: Bool = false
        var flushTask: Task<Void, Never>?
        var isFinished: Bool = false
    }
}
