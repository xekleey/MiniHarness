import Foundation
import MiniRuntimeSPI
import os

/// Pull-based, credit-flow-controlled streaming handle for a single guest process executed over
/// `RuntimeMicroterm`'s dual-channel MHRC v1 transport (`hvc0` Control + `hvc1` Data).
///
/// Architectural guarantees:
/// - **True pull consumption (`AsyncThrowingStream(unfolding:)`)**: never drops head chunks.
/// - **Independent overflow-safe `BoundedCreditLedger` buckets (`stdout` & `stderr`)**: prevents
///   cross-stream deadlock and fails closed if a runaway producer exceeds `1 MiB` per stream.
/// - **Explicit 4-event termination semantics**: distinguishes `proc.exited`, `proc.stdoutEOF`,
///   `proc.stderrEOF`, and `proc.finished`, with a bounded 300ms orphan-grandchild drain window.
/// - **Strict `ExecStdinMode` parity**: `.null` rejects `sendStdin` immediately with `.stdinClosed`.
final class MicrotermRunningExecution: RunningExecution, @unchecked Sendable {
    static let creditRefillThresholdBytes: Int = 128 * 1024
    static let maxBufferedBytesPerStream: Int = 1024 * 1024
    static let defaultPostExitDrainGrace: Duration = .milliseconds(300)

    private enum PopAction {
        case suspend
        case yield(ExecEvent)
        case finish
        case fail(Error)
    }

    private struct MutableState {
        var stdoutChunks: [Data] = []
        var stderrChunks: [Data] = []
        var stdoutLedger = BoundedCreditLedger(
            maxBufferedBytes: MicrotermRunningExecution.maxBufferedBytesPerStream,
            refillThresholdBytes: MicrotermRunningExecution.creditRefillThresholdBytes
        )
        var stderrLedger = BoundedCreditLedger(
            maxBufferedBytes: MicrotermRunningExecution.maxBufferedBytesPerStream,
            refillThresholdBytes: MicrotermRunningExecution.creditRefillThresholdBytes
        )
        var preferStderrNext: Bool = false

        var stdoutEOF: Bool = false
        var stderrEOF: Bool = false
        var exitResult: (exitCode: Int32, signal: Int32?)?
        var workerFinished: Bool = false
        var terminalError: Error?
        var emittedExitEvent: Bool = false
        var isFinished: Bool = false
        var isStdinClosed: Bool

        var consumerWaiter: CheckedContinuation<ExecEvent?, Error>?
        var timeoutTask: Task<Void, Never>?
        var postExitDrainTask: Task<Void, Never>?
    }

    let handle: ExecutionHandle
    let streamID: UInt32
    private var _events: AsyncThrowingStream<ExecEvent, Error>!
    var events: AsyncThrowingStream<ExecEvent, Error> { _events }

    private let stateLock: OSAllocatedUnfairLock<MutableState>
    private let mergeStderr: Bool
    private let postExitDrainGrace: Duration
    private let sendStdinHandler: @Sendable (UInt32, Data) throws -> Void
    private let signalHandler: @Sendable (UInt32, Int32) async throws -> Void
    private let creditHandler: @Sendable (UInt32, MicrotermStreamCreditChannel, UInt32) -> Void
    private let forceCloseHandler: @Sendable (UInt32) async -> Void

    init(
        handle: ExecutionHandle,
        streamID: UInt32,
        stdinMode: ExecStdinMode,
        mergeStderr: Bool,
        timeout: Duration?,
        postExitDrainGrace: Duration = MicrotermRunningExecution.defaultPostExitDrainGrace,
        sendStdinHandler: @escaping @Sendable (UInt32, Data) throws -> Void,
        signalHandler: @escaping @Sendable (UInt32, Int32) async throws -> Void,
        creditHandler: @escaping @Sendable (UInt32, MicrotermStreamCreditChannel, UInt32) -> Void,
        forceCloseHandler: @escaping @Sendable (UInt32) async -> Void = { _ in }
    ) {
        self.handle = handle
        self.streamID = streamID
        self.mergeStderr = mergeStderr
        self.postExitDrainGrace = postExitDrainGrace
        self.sendStdinHandler = sendStdinHandler
        self.signalHandler = signalHandler
        self.creditHandler = creditHandler
        self.forceCloseHandler = forceCloseHandler
        self.stateLock = OSAllocatedUnfairLock(
            initialState: MutableState(isStdinClosed: stdinMode == .null)
        )

        self._events = AsyncThrowingStream(unfolding: { [weak self] in
            guard let self else { return nil }
            return try await self.nextEvent()
        })

        if let timeout {
            let task = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, let self else { return }
                let stillRunning = self.stateLock.withLock { !$0.isFinished }
                guard stillRunning else { return }
                await self.terminate(gracePeriod: .milliseconds(250))
                self.finishWithError(RuntimeError.timedOut(after: timeout))
            }
            self.stateLock.withLock { $0.timeoutTask = task }
        }
    }

    deinit {
        let (tTask, dTask) = stateLock.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?) in
            let t = state.timeoutTask
            let d = state.postExitDrainTask
            state.timeoutTask = nil
            state.postExitDrainTask = nil
            return (t, d)
        }
        tTask?.cancel()
        dTask?.cancel()
    }

    // MARK: - Inbound Stream & Lifecycle Events

    func yieldOutput(stream: ExecStream, data: Data) {
        guard !data.isEmpty else { return }
        let effectiveStream: ExecStream = mergeStderr ? .stdout : stream

        let result: (exceededLimit: Bool, wake: (CheckedContinuation<ExecEvent?, Error>, PopAction, (MicrotermStreamCreditChannel, UInt32)?)?) = stateLock.withLock { state in
            guard !state.isFinished else { return (false, nil) }
            switch effectiveStream {
            case .stdout:
                guard state.stdoutLedger.tryAcceptIncoming(data.count) else {
                    return (true, nil)
                }
                state.stdoutChunks.append(data)
            case .stderr:
                guard state.stderrLedger.tryAcceptIncoming(data.count) else {
                    return (true, nil)
                }
                state.stderrChunks.append(data)
            }
            return (false, Self.takeWakeActionLocked(&state))
        }

        if result.exceededLimit {
            let sid = self.streamID
            let closeFn = self.forceCloseHandler
            Task { await closeFn(sid) }
            finishWithError(
                RuntimeError.ioFailure(
                    operation: "readOutput",
                    path: nil,
                    reason: "Microterm guest process output exceeded bounded stream ceiling (\(Self.maxBufferedBytesPerStream) bytes)."
                )
            )
            return
        }

        if let (cont, action, credit) = result.wake {
            Self.resume(cont, with: action)
            if let (channel, delta) = credit, delta > 0 {
                creditHandler(streamID, channel, delta)
            }
        }
    }

    func markStreamEOF(_ stream: ExecStream) {
        let wake = stateLock.withLock { state -> (CheckedContinuation<ExecEvent?, Error>, PopAction, (MicrotermStreamCreditChannel, UInt32)?)? in
            guard !state.isFinished else { return nil }
            switch stream {
            case .stdout: state.stdoutEOF = true
            case .stderr: state.stderrEOF = true
            }
            if state.stdoutEOF && state.stderrEOF && state.exitResult != nil {
                state.postExitDrainTask?.cancel()
                state.postExitDrainTask = nil
            }
            return Self.takeWakeActionLocked(&state)
        }
        if let (cont, action, credit) = wake {
            Self.resume(cont, with: action)
            if let (channel, delta) = credit, delta > 0 {
                creditHandler(streamID, channel, delta)
            }
        }
    }

    func notifyProcessExited(exitCode: Int32, signal: Int32?) {
        let (timeoutToCancel, shouldStartDrainTimer, wake) = stateLock.withLock { state -> (Task<Void, Never>?, Bool, (CheckedContinuation<ExecEvent?, Error>, PopAction, (MicrotermStreamCreditChannel, UInt32)?)?) in
            let timeout = state.timeoutTask
            state.timeoutTask = nil
            guard !state.isFinished else { return (timeout, false, nil) }
            if state.exitResult == nil {
                state.exitResult = (exitCode, signal)
            }
            let startDrain = !(state.stdoutEOF && state.stderrEOF) && state.postExitDrainTask == nil
            return (timeout, startDrain, Self.takeWakeActionLocked(&state))
        }
        timeoutToCancel?.cancel()

        if let (cont, action, credit) = wake {
            Self.resume(cont, with: action)
            if let (channel, delta) = credit, delta > 0 {
                creditHandler(streamID, channel, delta)
            }
        }

        if shouldStartDrainTimer {
            let grace = self.postExitDrainGrace
            let drainTask = Task { [weak self] in
                try? await Task.sleep(for: grace)
                guard !Task.isCancelled, let self else { return }
                self.completePostExitDrainGrace()
            }
            let cancelImmediately = stateLock.withLock { state -> Bool in
                if state.isFinished || (state.stdoutEOF && state.stderrEOF) {
                    return true
                }
                state.postExitDrainTask = drainTask
                return false
            }
            if cancelImmediately {
                drainTask.cancel()
            }
        }
    }

    func notifyWorkerFinished(exitCode: Int32, signal: Int32?) {
        let (timeoutToCancel, drainToCancel, wake) = stateLock.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?, (CheckedContinuation<ExecEvent?, Error>, PopAction, (MicrotermStreamCreditChannel, UInt32)?)?) in
            let t = state.timeoutTask
            let d = state.postExitDrainTask
            state.timeoutTask = nil
            state.postExitDrainTask = nil
            guard !state.isFinished else { return (t, d, nil) }
            if state.exitResult == nil {
                state.exitResult = (exitCode, signal)
            }
            state.stdoutEOF = true
            state.stderrEOF = true
            state.workerFinished = true
            return (t, d, Self.takeWakeActionLocked(&state))
        }
        timeoutToCancel?.cancel()
        drainToCancel?.cancel()
        if let (cont, action, credit) = wake {
            Self.resume(cont, with: action)
            if let (channel, delta) = credit, delta > 0 {
                creditHandler(streamID, channel, delta)
            }
        }
    }

    func finishWithError(_ error: Error) {
        let (timeoutToCancel, drainToCancel, wake) = stateLock.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?, (CheckedContinuation<ExecEvent?, Error>, PopAction)?) in
            let t = state.timeoutTask
            let d = state.postExitDrainTask
            state.timeoutTask = nil
            state.postExitDrainTask = nil
            guard !state.isFinished else { return (t, d, nil) }
            state.terminalError = error
            state.isFinished = true
            let waiter = state.consumerWaiter
            state.consumerWaiter = nil
            return (t, d, waiter.map { ($0, .fail(error)) })
        }
        timeoutToCancel?.cancel()
        drainToCancel?.cancel()
        if let (cont, action) = wake {
            Self.resume(cont, with: action)
        }
    }

    // MARK: - RunningExecution Control Methods

    func sendStdin(_ data: Data) async throws {
        let canWrite = stateLock.withLock { !$0.isFinished && !$0.isStdinClosed }
        guard canWrite else {
            throw RuntimeError.stdinClosed
        }
        guard !data.isEmpty else { return }
        try sendStdinHandler(streamID, data)
    }

    func closeStdin() async {
        let shouldSendEOF = stateLock.withLock { state -> Bool in
            guard !state.isFinished && !state.isStdinClosed else { return false }
            state.isStdinClosed = true
            return true
        }
        if shouldSendEOF {
            try? sendStdinHandler(streamID, Data())
        }
    }

    func terminate(gracePeriod: Duration) async {
        let isRunning = stateLock.withLock { !$0.isFinished && $0.exitResult == nil }
        guard isRunning else { return }
        try? await signal(.sigterm)
        try? await Task.sleep(for: gracePeriod)
        let stillRunning = stateLock.withLock { !$0.isFinished && $0.exitResult == nil }
        if stillRunning {
            try? await signal(.sigkill)
            await forceCloseHandler(streamID)
        }
    }

    func signal(_ signal: POSIXSignal) async throws {
        let isRunning = stateLock.withLock { !$0.isFinished && $0.exitResult == nil }
        guard isRunning else {
            throw RuntimeError.processNotRunning
        }
        try await signalHandler(streamID, signal.rawValue)
    }

    // MARK: - Pull Loop & Credit Replenishment

    private func nextEvent() async throws -> ExecEvent? {
        try Task.checkCancellation()
        let creditBox = OSAllocatedUnfairLock<(MicrotermStreamCreditChannel, UInt32)?>(initialState: nil)

        let event: ExecEvent? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let action: PopAction = stateLock.withLock { state in
                    if Task.isCancelled {
                        return .fail(CancellationError())
                    }
                    if let (ready, credit) = Self.popNextActionLocked(&state) {
                        if let credit {
                            creditBox.withLock { $0 = credit }
                        }
                        return ready
                    }
                    state.consumerWaiter = continuation
                    return .suspend
                }
                Self.resume(continuation, with: action)
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let waiter = self.stateLock.withLock { state -> CheckedContinuation<ExecEvent?, Error>? in
                let w = state.consumerWaiter
                state.consumerWaiter = nil
                return w
            }
            waiter?.resume(throwing: CancellationError())
            Task { [weak self] in
                await self?.terminate(gracePeriod: .milliseconds(250))
            }
        }

        if let (channel, delta) = creditBox.withLock({ $0 }), delta > 0 {
            creditHandler(streamID, channel, delta)
        }
        return event
    }

    private func completePostExitDrainGrace() {
        let (shouldForceClose, wake) = stateLock.withLock { state -> (Bool, (CheckedContinuation<ExecEvent?, Error>, PopAction, (MicrotermStreamCreditChannel, UInt32)?)?) in
            state.postExitDrainTask = nil
            guard !state.isFinished else { return (false, nil) }
            let stillOpen = !(state.stdoutEOF && state.stderrEOF)
            state.stdoutEOF = true
            state.stderrEOF = true
            return (stillOpen, Self.takeWakeActionLocked(&state))
        }
        if shouldForceClose {
            let sid = self.streamID
            let closeFn = self.forceCloseHandler
            Task { await closeFn(sid) }
        }
        if let (cont, action, credit) = wake {
            Self.resume(cont, with: action)
            if let (channel, delta) = credit, delta > 0 {
                creditHandler(streamID, channel, delta)
            }
        }
    }

    private static func takeWakeActionLocked(
        _ state: inout MutableState
    ) -> (CheckedContinuation<ExecEvent?, Error>, PopAction, (MicrotermStreamCreditChannel, UInt32)?)? {
        guard let waiter = state.consumerWaiter else { return nil }
        guard let (action, credit) = popNextActionLocked(&state) else { return nil }
        state.consumerWaiter = nil
        return (waiter, action, credit)
    }

    private static func popNextActionLocked(
        _ state: inout MutableState
    ) -> (PopAction, (MicrotermStreamCreditChannel, UInt32)?)? {
        if let err = state.terminalError {
            state.isFinished = true
            return (.fail(err), nil)
        }

        let popStdoutFirst = !state.preferStderrNext
        if popStdoutFirst {
            if let result = popStdoutLocked(&state) { return result }
            if let result = popStderrLocked(&state) { return result }
        } else {
            if let result = popStderrLocked(&state) { return result }
            if let result = popStdoutLocked(&state) { return result }
        }

        if let exitResult = state.exitResult, state.stdoutEOF && state.stderrEOF {
            if !state.emittedExitEvent {
                state.emittedExitEvent = true
                return (.yield(.exited(exitCode: exitResult.exitCode, signal: exitResult.signal)), nil)
            }
            state.isFinished = true
            return (.finish, nil)
        }

        if state.isFinished {
            return (.finish, nil)
        }
        return nil
    }

    private static func popStdoutLocked(
        _ state: inout MutableState
    ) -> (PopAction, (MicrotermStreamCreditChannel, UInt32)?)? {
        guard !state.stdoutChunks.isEmpty else { return nil }
        let chunk = state.stdoutChunks.removeFirst()
        let delta = state.stdoutLedger.recordConsumed(chunk.count)
        state.preferStderrNext = true
        let credit: (MicrotermStreamCreditChannel, UInt32)? = delta > 0 ? (.stdout, delta) : nil
        return (.yield(.output(stream: .stdout, data: chunk)), credit)
    }

    private static func popStderrLocked(
        _ state: inout MutableState
    ) -> (PopAction, (MicrotermStreamCreditChannel, UInt32)?)? {
        guard !state.stderrChunks.isEmpty else { return nil }
        let chunk = state.stderrChunks.removeFirst()
        let delta = state.stderrLedger.recordConsumed(chunk.count)
        state.preferStderrNext = false
        let credit: (MicrotermStreamCreditChannel, UInt32)? = delta > 0 ? (.stderr, delta) : nil
        return (.yield(.output(stream: .stderr, data: chunk)), credit)
    }

    private static func resume(_ continuation: CheckedContinuation<ExecEvent?, Error>, with action: PopAction) {
        switch action {
        case .suspend:
            break
        case .yield(let event):
            continuation.resume(returning: event)
        case .finish:
            continuation.resume(returning: nil)
        case .fail(let error):
            continuation.resume(throwing: error)
        }
    }
}
