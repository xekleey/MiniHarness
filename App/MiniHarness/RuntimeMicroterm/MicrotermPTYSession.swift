import Foundation
import MiniRuntimeSPI
import os

/// Interactive Linux `/dev/pts/N` session backed by `RuntimeMicroterm`'s `miniharness-guestd`
/// (`pty.open` / `pty.resize` / `pty.close`), using pull-based bounded buffering via `BoundedCreditLedger`.
final class MicrotermPTYSession: PTYSession, @unchecked Sendable {
    static let creditRefillThresholdBytes: Int = 64 * 1024
    static let maxBufferedBytes: Int = 512 * 1024

    private enum PopAction {
        case suspend
        case yield(Data)
        case finish
        case fail(Error)
    }

    private struct MutableState {
        var chunks: [Data] = []
        var ledger = BoundedCreditLedger(
            maxBufferedBytes: MicrotermPTYSession.maxBufferedBytes,
            refillThresholdBytes: MicrotermPTYSession.creditRefillThresholdBytes
        )
        var isClosed: Bool = false
        var terminalError: Error?
        var consumerWaiter: CheckedContinuation<Data?, Error>?
    }

    let id: UUID
    let sessionID: SessionID
    let streamID: UInt32
    private var _outputStream: AsyncThrowingStream<Data, Error>!
    var outputStream: AsyncThrowingStream<Data, Error> { _outputStream }

    private let stateLock = OSAllocatedUnfairLock(initialState: MutableState())
    private let writeHandler: @Sendable (UInt32, Data) throws -> Void
    private let resizeHandler: @Sendable (UInt32, PTYSize) async throws -> Void
    private let closeHandler: @Sendable (UInt32) async -> Void
    private let creditHandler: @Sendable (UInt32, MicrotermStreamCreditChannel, UInt32) -> Void

    init(
        id: UUID = UUID(),
        sessionID: SessionID,
        streamID: UInt32,
        writeHandler: @escaping @Sendable (UInt32, Data) throws -> Void,
        resizeHandler: @escaping @Sendable (UInt32, PTYSize) async throws -> Void,
        closeHandler: @escaping @Sendable (UInt32) async -> Void,
        creditHandler: @escaping @Sendable (UInt32, MicrotermStreamCreditChannel, UInt32) -> Void
    ) {
        self.id = id
        self.sessionID = sessionID
        self.streamID = streamID
        self.writeHandler = writeHandler
        self.resizeHandler = resizeHandler
        self.closeHandler = closeHandler
        self.creditHandler = creditHandler

        self._outputStream = AsyncThrowingStream(unfolding: { [weak self] in
            guard let self else { return nil }
            return try await self.nextChunk()
        })
    }

    func yieldOutput(_ data: Data) {
        guard !data.isEmpty else { return }
        let (wake, creditDelta): ((CheckedContinuation<Data?, Error>, PopAction)?, UInt32) = stateLock.withLock { state in
            guard !state.isClosed else { return (nil, 0) }
            // Enforce bounded terminal scrollback ceiling: evict oldest chunks rather than OOMing the app.
            while !state.ledger.tryAcceptIncoming(data.count), !state.chunks.isEmpty {
                let dropped = state.chunks.removeFirst()
                state.ledger.recordDropped(dropped.count)
            }
            if state.chunks.isEmpty && data.count > Self.maxBufferedBytes {
                let tail = data.suffix(Self.maxBufferedBytes)
                _ = state.ledger.tryAcceptIncoming(tail.count)
                state.chunks.append(Data(tail))
            } else {
                state.chunks.append(data)
            }

            guard let waiter = state.consumerWaiter else { return (nil, 0) }
            state.consumerWaiter = nil
            let next = state.chunks.removeFirst()
            let delta = state.ledger.recordConsumed(next.count)
            return ((waiter, .yield(next)), delta)
        }
        if let (cont, action) = wake {
            Self.resume(cont, with: action)
        }
        if creditDelta > 0 {
            creditHandler(streamID, .pty, creditDelta)
        }
    }

    func finish(error: Error? = nil) {
        let wake: (CheckedContinuation<Data?, Error>, PopAction)? = stateLock.withLock { state in
            guard !state.isClosed else { return nil }
            state.isClosed = true
            state.terminalError = error
            guard let waiter = state.consumerWaiter else { return nil }
            state.consumerWaiter = nil
            if let error {
                return (waiter, .fail(error))
            }
            return (waiter, .finish)
        }
        if let (cont, action) = wake {
            Self.resume(cont, with: action)
        }
    }

    func write(_ data: Data) async throws {
        let open = stateLock.withLock { !$0.isClosed }
        guard open else {
            throw RuntimeError.processNotRunning
        }
        guard !data.isEmpty else { return }
        try writeHandler(streamID, data)
    }

    func resize(to size: PTYSize) async throws {
        let open = stateLock.withLock { !$0.isClosed }
        guard open else {
            throw RuntimeError.processNotRunning
        }
        try await resizeHandler(streamID, size)
    }

    func close() async {
        let shouldNotifyRemote = stateLock.withLock { state -> Bool in
            guard !state.isClosed else { return false }
            state.isClosed = true
            return true
        }
        let waiter = stateLock.withLock { state -> CheckedContinuation<Data?, Error>? in
            let w = state.consumerWaiter
            state.consumerWaiter = nil
            return w
        }
        waiter?.resume(returning: nil)
        if shouldNotifyRemote {
            await closeHandler(streamID)
        }
    }

    private func nextChunk() async throws -> Data? {
        try Task.checkCancellation()
        let creditBox = OSAllocatedUnfairLock<UInt32>(initialState: 0)

        let chunk: Data? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let action: PopAction = stateLock.withLock { state in
                    if Task.isCancelled {
                        return .fail(CancellationError())
                    }
                    if !state.chunks.isEmpty {
                        let next = state.chunks.removeFirst()
                        let delta = state.ledger.recordConsumed(next.count)
                        if delta > 0 {
                            creditBox.withLock { $0 = delta }
                        }
                        return .yield(next)
                    }
                    if let err = state.terminalError {
                        return .fail(err)
                    }
                    if state.isClosed {
                        return .finish
                    }
                    state.consumerWaiter = continuation
                    return .suspend
                }
                Self.resume(continuation, with: action)
            }
        } onCancel: { [weak self] in
            let waiter = self?.stateLock.withLock { state -> CheckedContinuation<Data?, Error>? in
                let w = state.consumerWaiter
                state.consumerWaiter = nil
                return w
            }
            waiter?.resume(throwing: CancellationError())
        }

        let delta = creditBox.withLock { $0 }
        if delta > 0 {
            creditHandler(streamID, .pty, delta)
        }
        return chunk
    }

    private static func resume(_ continuation: CheckedContinuation<Data?, Error>, with action: PopAction) {
        switch action {
        case .suspend: break
        case .yield(let data): continuation.resume(returning: data)
        case .finish: continuation.resume(returning: nil)
        case .fail(let error): continuation.resume(throwing: error)
        }
    }
}
