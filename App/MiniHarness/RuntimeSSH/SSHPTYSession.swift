import Foundation
import MiniRuntimeSPI
import NIOCore
import NIOFoundationCompat
import NIOSSH
import os

private final class SSHPTYChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let onClosed: @Sendable () -> Void
    private var finished = false

    init(
        continuation: AsyncThrowingStream<Data, Error>.Continuation,
        onClosed: @escaping @Sendable () -> Void
    ) {
        self.continuation = continuation
        self.onClosed = onClosed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let sshData = unwrapInboundIn(data)
        guard case .byteBuffer(var buf) = sshData.data,
              let bytes = buf.readData(length: buf.readableBytes),
              !bytes.isEmpty else {
            return
        }
        continuation.yield(bytes)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !finished {
            finished = true
            continuation.finish(throwing: error)
            onClosed()
        }
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !finished {
            finished = true
            continuation.finish()
            onClosed()
        }
        context.fireChannelInactive()
    }
}

/// Interactive remote PTY session over a multiplexed `NIOSSH` session channel,
/// seamlessly driving `MiniTerminalUI.TerminalSessionController`.
final class SSHPTYSession: PTYSession, @unchecked Sendable {
    let id: UUID
    let sessionID: SessionID
    let outputStream: AsyncThrowingStream<Data, Error>

    private let channel: any Channel
    private let closedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// Builds a validated POSIX login-shell launch command for a PTY session.
    /// Rejects invalid environment variable names or NUL bytes to prevent shell injection.
    static func buildLoginShellCommand(
        workingDirectory: String,
        homeDirectory: String,
        environment: [String: String]
    ) throws -> String {
        let expandedCwd = SSHCommandExecution.expandTilde(workingDirectory, homeDirectory: homeDirectory)
        guard !expandedCwd.contains("\0") else {
            throw RuntimeError.spawnFailed(reason: "PTY working directory contains NUL byte.")
        }
        var envExports = ""
        for key in environment.keys.sorted() {
            guard SSHPOSIXShell.isValidEnvKey(key) else {
                throw RuntimeError.spawnFailed(reason: "Invalid PTY environment variable name '\(key)'.")
            }
            guard let val = environment[key] else { continue }
            guard !val.contains("\0") else {
                throw RuntimeError.spawnFailed(reason: "PTY environment variable '\(key)' contains NUL byte.")
            }
            envExports += "export \(key)=\(SSHPOSIXShell.quote(val)); "
        }
        let cwd = SSHPOSIXShell.quote(expandedCwd)
        return "\(envExports)cd -- \(cwd) || printf 'warning: could not cd to %s\\r\\n' \(cwd); exec \"${SHELL:-/bin/sh}\" -l"
    }

    static func open(
        in context: RuntimeSessionContext,
        size: PTYSize,
        command: [String]?,
        environment: [String: String],
        homeDirectory: String = "/tmp",
        connectionManager: SSHConnectionManager,
        onClosed: (@Sendable (UUID) -> Void)? = nil
    ) async throws -> SSHPTYSession {
        // Validate command & environment BEFORE opening a remote SSH channel.
        let launchCommand: String
        if let command, let exe = command.first, !exe.isEmpty {
            let expandedCwd = SSHCommandExecution.expandTilde(context.workingDirectory, homeDirectory: homeDirectory)
            let req = ExecRequest(
                executable: exe,
                arguments: Array(command.dropFirst()),
                workingDirectory: expandedCwd,
                environment: environment
            )
            launchCommand = try SSHPOSIXShell.buildExecCommand(for: req, workingDirectory: expandedCwd)
        } else {
            launchCommand = try buildLoginShellCommand(
                workingDirectory: context.workingDirectory,
                homeDirectory: homeDirectory,
                environment: environment
            )
        }

        let ptyID = UUID()
        let closedOnce = OSAllocatedUnfairLock<Bool>(initialState: false)
        let fireClosed: @Sendable () -> Void = {
            let shouldFire = closedOnce.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if shouldFire {
                onClosed?(ptyID)
            }
        }

        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let channel = try await connectionManager.openSessionChannel { child in
            child.pipeline.addHandler(SSHPTYChannelHandler(continuation: continuation, onClosed: fireClosed))
        }

        let term = environment["TERM"] ?? "xterm-256color"
        let ptyReq = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: term,
            terminalCharacterWidth: Int(size.columns),
            terminalRowHeight: Int(size.rows),
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )
        let ptyPromise = channel.eventLoop.makePromise(of: Void.self)
        channel.triggerUserOutboundEvent(ptyReq, promise: ptyPromise)
        do {
            try await ptyPromise.futureResult.get()
        } catch {
            try? await channel.close().get()
            fireClosed()
            throw RuntimeError.spawnFailed(reason: "Remote PTY allocation failed: \(error.localizedDescription)")
        }

        let execPromise = channel.eventLoop.makePromise(of: Void.self)
        channel.triggerUserOutboundEvent(
            SSHChannelRequestEvent.ExecRequest(command: launchCommand, wantReply: true),
            promise: execPromise
        )
        do {
            try await execPromise.futureResult.get()
        } catch {
            try? await channel.close().get()
            fireClosed()
            throw RuntimeError.spawnFailed(reason: "Remote PTY shell startup failed: \(error.localizedDescription)")
        }

        continuation.onTermination = { [channel] termination in
            if case .cancelled = termination, channel.isActive {
                channel.close(promise: nil)
            }
            fireClosed()
        }

        return SSHPTYSession(id: ptyID, sessionID: context.sessionID, channel: channel, outputStream: stream)
    }

    private init(
        id: UUID,
        sessionID: SessionID,
        channel: any Channel,
        outputStream: AsyncThrowingStream<Data, Error>
    ) {
        self.id = id
        self.sessionID = sessionID
        self.channel = channel
        self.outputStream = outputStream
    }

    func write(_ data: Data) async throws {
        guard channel.isActive else {
            throw RuntimeError.stdinClosed
        }
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        let payload = SSHChannelData(type: .channel, data: .byteBuffer(buffer))
        try await channel.writeAndFlush(payload).get()
    }

    func resize(to size: PTYSize) async throws {
        guard channel.isActive else { return }
        let req = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: Int(size.columns),
            terminalRowHeight: Int(size.rows),
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )
        let promise = channel.eventLoop.makePromise(of: Void.self)
        channel.triggerUserOutboundEvent(req, promise: promise)
        try await promise.futureResult.get()
    }

    func close() async {
        let alreadyClosed = closedLock.withLock { state -> Bool in
            if state { return true }
            state = true
            return false
        }
        guard !alreadyClosed else { return }
        try? await channel.close().get()
    }
}
