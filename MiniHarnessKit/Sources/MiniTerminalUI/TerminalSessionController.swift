import Foundation
import MiniRuntimeSPI

/// Connection lifecycle state of a `TerminalSessionController`.
public enum TerminalSessionState: Sendable, Equatable {
    case detached
    case attached(sessionID: SessionID, ptyID: UUID)
    case closed
    case failed(String)
}

/// Runtime-agnostic `@MainActor` controller binding any `MiniRuntimeSPI.PTYSession`
/// to a `TerminalBuffer`, with frame-coalesced output draining (~60Hz) so high-throughput
/// build logs never block the main thread while keeping interactive keystrokes immediate.
@MainActor
public final class TerminalSessionController {
    public let buffer: TerminalBuffer
    public private(set) var state: TerminalSessionState = .detached
    public private(set) var title: String = ""

    /// Invoked on the main actor after `buffer` has processed new output, resize, or reset.
    public var onBufferDidUpdate: (() -> Void)?
    /// Invoked on the main actor when the PTY connection state changes.
    public var onStateDidChange: ((TerminalSessionState) -> Void)?
    /// Invoked on the main actor when OSC 0/2 updates the terminal title.
    public var onTitleDidChange: ((String) -> Void)?
    /// Invoked on the main actor when BEL (`0x07`) is received.
    public var onBell: (() -> Void)?

    private var pty: (any PTYSession)?
    private var readerTask: Task<Void, Never>?
    private var pendingWrites: [Data] = []
    private var writePumpTask: Task<Void, Never>?
    private var pendingChunks: [Data] = []
    private var pendingBytesCount: Int = 0
    private var flushTask: Task<Void, Never>?
    private let coalesceInterval: Duration

    /// Maximum queued raw bytes per flush batch before forcing an immediate drain.
    private static let immediateFlushByteThreshold = 65_536

    public init(
        size: PTYSize = PTYSize(columns: 80, rows: 24),
        maxScrollbackLines: Int = TerminalBuffer.defaultMaxScrollbackLines,
        coalesceInterval: Duration = .milliseconds(16)
    ) {
        self.buffer = TerminalBuffer(size: size, maxScrollbackLines: maxScrollbackLines)
        self.coalesceInterval = coalesceInterval
        wireBufferCallbacks()
    }

    deinit {
        readerTask?.cancel()
        writePumpTask?.cancel()
        flushTask?.cancel()
    }

    // MARK: - Lifecycle

    /// Attaches a live `PTYSession`, draining its `outputStream` into `buffer`.
    public func attach(pty: any PTYSession) {
        detach()
        self.pty = pty
        updateState(.attached(sessionID: pty.sessionID, ptyID: pty.id))

        let stream = pty.outputStream
        readerTask = Task { [weak self] in
            do {
                for try await chunk in stream {
                    guard let self, !Task.isCancelled else { return }
                    self.enqueueOutput(chunk)
                }
                guard let self, !Task.isCancelled else { return }
                self.flushPendingOutputNow()
                self.buffer.finishStream()
                self.onBufferDidUpdate?()
                self.pty = nil
                self.updateState(.closed)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.flushPendingOutputNow()
                self.pty = nil
                if error is CancellationError {
                    self.updateState(.detached)
                } else {
                    self.updateState(.failed(error.localizedDescription))
                }
            }
        }
    }

    /// Detaches from the current `PTYSession` without closing the remote PTY.
    public func detach() {
        readerTask?.cancel()
        readerTask = nil
        writePumpTask?.cancel()
        writePumpTask = nil
        pendingWrites.removeAll(keepingCapacity: true)
        flushTask?.cancel()
        flushTask = nil
        flushPendingOutputNow()
        pty = nil
        if state != .detached {
            updateState(.detached)
        }
    }

    /// Closes the underlying `PTYSession` and stops reading output.
    public func close() async {
        let activePTY = pty
        readerTask?.cancel()
        readerTask = nil
        writePumpTask?.cancel()
        writePumpTask = nil
        pendingWrites.removeAll(keepingCapacity: true)
        flushTask?.cancel()
        flushTask = nil
        flushPendingOutputNow()
        pty = nil
        if let activePTY {
            await activePTY.close()
        }
        updateState(.closed)
    }

    // MARK: - Input & Resize

    /// Sends raw bytes to the attached `PTYSession` in strict FIFO order.
    public func sendRawInput(_ data: Data) {
        guard !data.isEmpty, pty != nil else { return }
        pendingWrites.append(data)
        if writePumpTask == nil {
            startWritePump()
        }
    }

    private func startWritePump() {
        writePumpTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                guard !self.pendingWrites.isEmpty else {
                    self.writePumpTask = nil
                    return
                }
                guard let activePTY = self.pty else {
                    self.pendingWrites.removeAll(keepingCapacity: true)
                    self.writePumpTask = nil
                    return
                }
                let nextChunk = self.pendingWrites.removeFirst()
                do {
                    try await activePTY.write(nextChunk)
                } catch {
                    if !Task.isCancelled && self.pty?.id == activePTY.id {
                        self.pendingWrites.removeAll(keepingCapacity: true)
                        self.writePumpTask = nil
                        self.updateState(.failed(error.localizedDescription))
                    }
                    return
                }
            }
            self?.writePumpTask = nil
        }
    }

    /// Encodes a logical key + modifier combination using active `TerminalModes` and writes to the PTY.
    public func sendKey(_ key: TerminalKey, modifiers: TerminalKeyModifiers = []) {
        let data = TerminalInputEncoder.encode(key: key, modifiers: modifiers, modes: buffer.modes)
        sendRawInput(data)
    }

    /// Encodes text input with optional modifiers and writes to the PTY.
    public func sendText(_ text: String, modifiers: TerminalKeyModifiers = []) {
        let data = TerminalInputEncoder.encodeText(text, modifiers: modifiers)
        sendRawInput(data)
    }

    /// Pastes text into the PTY honoring bracketed paste mode (`?2004`).
    public func paste(_ text: String) {
        let data = TerminalInputEncoder.encodePaste(text, bracketed: buffer.modes.bracketedPaste)
        sendRawInput(data)
    }

    /// Resizes both `TerminalBuffer` and the attached `PTYSession`.
    public func resize(to newSize: PTYSize) {
        guard newSize != buffer.size else { return }
        buffer.resize(to: newSize)
        onBufferDidUpdate?()

        guard let activePTY = pty else { return }
        Task {
            try? await activePTY.resize(to: newSize)
        }
    }

    /// Dynamically shrinks or expands scrollback retention (used by memory pressure governance).
    public func setMaxScrollbackLines(_ limit: Int) {
        buffer.setMaxScrollbackLines(limit)
        onBufferDidUpdate?()
    }

    /// Synchronously drains any buffered output chunks into `TerminalBuffer`.
    public func flushPendingOutputNow() {
        flushTask?.cancel()
        flushTask = nil
        guard !pendingChunks.isEmpty else { return }
        let chunks = pendingChunks
        pendingChunks.removeAll(keepingCapacity: true)
        pendingBytesCount = 0
        for chunk in chunks {
            buffer.feed(chunk)
        }
        onBufferDidUpdate?()
    }

    // MARK: - Private

    private func wireBufferCallbacks() {
        buffer.onReply = { [weak self] replyData in
            self?.sendRawInput(replyData)
        }
        buffer.onBell = { [weak self] in
            self?.onBell?()
        }
        buffer.onTitleChange = { [weak self] newTitle in
            self?.title = newTitle
            self?.onTitleDidChange?(newTitle)
        }
    }

    private func enqueueOutput(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        pendingChunks.append(chunk)
        pendingBytesCount += chunk.count

        if pendingBytesCount >= Self.immediateFlushByteThreshold || coalesceInterval == .zero {
            flushPendingOutputNow()
            return
        }

        if flushTask == nil {
            let interval = coalesceInterval
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                self.flushPendingOutputNow()
            }
        }
    }

    private func updateState(_ newState: TerminalSessionState) {
        guard state != newState else { return }
        state = newState
        onStateDidChange?(newState)
    }
}
