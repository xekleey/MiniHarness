import Foundation
import MiniRuntimeSPI
import NIOCore
import NIOFoundationCompat
import NIOSSH
import os

// MARK: - POSIX Safe Command Quoting

enum SSHPOSIXShell {
    /// Strict POSIX environment variable identifier (`^[A-Za-z_][A-Za-z0-9_]*$`).
    static func isValidEnvKey(_ key: String) -> Bool {
        POSIXEnvironmentValidator.isValidKey(key)
    }

    /// Wraps `value` in strict POSIX single quotes (`'` -> `'\''`) so arbitrary paths, env values,
    /// and arguments can NEVER be interpreted or injected by the remote shell.
    static func quote(_ value: String) -> String {
        if value.isEmpty {
            return "''"
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Builds a deterministic POSIX command string setting cwd, environment, stdin redirection, and exec target.
    /// Rejects NUL bytes and invalid environment variable identifiers.
    static func buildExecCommand(
        for request: ExecRequest,
        workingDirectory: String
    ) throws -> String {
        if workingDirectory.contains("\0") || request.executable.contains("\0")
            || request.arguments.contains(where: { $0.contains("\0") }) {
            throw RuntimeError.spawnFailed(reason: "Command or working directory contains NUL byte.")
        }

        var segments: [String] = []
        if !workingDirectory.isEmpty {
            segments.append("cd -- \(quote(workingDirectory))")
        }

        var execParts: [String] = []
        if !request.environment.isEmpty {
            execParts.append("env")
            for key in request.environment.keys.sorted() {
                guard isValidEnvKey(key) else {
                    throw RuntimeError.spawnFailed(reason: "Invalid environment variable name '\(key)'.")
                }
                guard let val = request.environment[key] else { continue }
                if val.contains("\0") {
                    throw RuntimeError.spawnFailed(reason: "Environment variable '\(key)' contains NUL byte.")
                }
                execParts.append(quote("\(key)=\(val)"))
            }
            execParts.append("--")
            execParts.append(quote(request.executable))
        } else {
            execParts.append("--")
            execParts.append(quote(request.executable))
        }
        for arg in request.arguments {
            execParts.append(quote(arg))
        }

        var execCommand = "exec " + execParts.joined(separator: " ")
        if request.stdinMode == .null {
            execCommand += " < /dev/null"
        }
        if request.mergeStderr {
            execCommand += " 2>&1"
        }
        segments.append(execCommand)
        return segments.joined(separator: " && ")
    }
}

// MARK: - NIOSSH Session Exec Channel Handler

private final class SSHExecChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let continuation: AsyncThrowingStream<ExecEvent, Error>.Continuation
    private let mergeStderr: Bool
    private let postExitDrainGrace: TimeAmount
    private var execReplyPromise: EventLoopPromise<Void>?
    private let onFinished: @Sendable () -> Void
    private var pendingExitCode: Int32?
    private var pendingExitSignal: Int32?
    private var postExitDrainTask: Scheduled<Void>?
    private var finished = false

    init(
        continuation: AsyncThrowingStream<ExecEvent, Error>.Continuation,
        mergeStderr: Bool,
        postExitDrainGrace: TimeAmount = .milliseconds(500),
        execReplyPromise: EventLoopPromise<Void>? = nil,
        onFinished: @escaping @Sendable () -> Void
    ) {
        self.continuation = continuation
        self.mergeStderr = mergeStderr
        self.postExitDrainGrace = postExitDrainGrace
        self.execReplyPromise = execReplyPromise
        self.onFinished = onFinished
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !finished else { return }
        let sshData = unwrapInboundIn(data)
        guard case .byteBuffer(var buf) = sshData.data,
              let bytes = buf.readData(length: buf.readableBytes),
              !bytes.isEmpty else {
            return
        }
        switch sshData.type {
        case .channel:
            continuation.yield(.output(stream: .stdout, data: bytes))
        case .stdErr:
            continuation.yield(.output(stream: mergeStderr ? .stdout : .stderr, data: bytes))
        default:
            break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is ChannelSuccessEvent {
            execReplyPromise?.succeed(())
            execReplyPromise = nil
        } else if event is ChannelFailureEvent {
            let err = RuntimeError.spawnFailed(reason: "Remote SSH server rejected exec request.")
            execReplyPromise?.fail(err)
            execReplyPromise = nil
            if !finished {
                finished = true
                continuation.finish(throwing: err)
                onFinished()
            }
            context.close(promise: nil)
        } else if let exitStatus = event as? SSHChannelRequestEvent.ExitStatus {
            // RFC 4254 §6.10: `exit-status` / `exit-signal` may arrive before trailing `CHANNEL_DATA`
            // and `CHANNEL_EOF`/`CHANNEL_CLOSE`. Record the exit status and bound the drain window so
            // remote orphan grandchildren holding stdout/stderr cannot hang the channel until timeout.
            pendingExitCode = Int32(exitStatus.exitStatus)
            pendingExitSignal = nil
            schedulePostExitDrainIfNeeded(context: context)
        } else if let exitSignal = event as? SSHChannelRequestEvent.ExitSignal {
            let sigNum = Self.posixSignalNumber(for: exitSignal.signalName)
            pendingExitCode = 128 + (sigNum ?? 15)
            pendingExitSignal = sigNum
            schedulePostExitDrainIfNeeded(context: context)
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        postExitDrainTask?.cancel()
        postExitDrainTask = nil
        execReplyPromise?.fail(error)
        execReplyPromise = nil
        if !finished {
            finished = true
            continuation.finish(throwing: error)
            onFinished()
        }
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        postExitDrainTask?.cancel()
        postExitDrainTask = nil
        if let pendingReply = execReplyPromise {
            execReplyPromise = nil
            pendingReply.fail(RuntimeError.connectionLost(reason: "SSH exec channel closed before server confirmed exec request."))
        }
        if !finished {
            finished = true
            // Never fabricate exit code 0 when a channel drops without sending `exit-status` / `exit-signal`.
            let reportedCode = pendingExitCode ?? -1
            continuation.yield(.exited(exitCode: reportedCode, signal: pendingExitSignal))
            continuation.finish()
            onFinished()
        }
        context.fireChannelInactive()
    }

    private func schedulePostExitDrainIfNeeded(context: ChannelHandlerContext) {
        guard !finished, postExitDrainTask == nil else { return }
        let channel = context.channel
        postExitDrainTask = context.eventLoop.scheduleTask(in: postExitDrainGrace) { [weak self] in
            guard let self, !self.finished else { return }
            self.postExitDrainTask = nil
            self.finished = true
            let reportedCode = self.pendingExitCode ?? -1
            self.continuation.yield(.exited(exitCode: reportedCode, signal: self.pendingExitSignal))
            self.continuation.finish()
            self.onFinished()
            if channel.isActive {
                channel.close(promise: nil)
            }
        }
    }

    private static func posixSignalNumber(for name: String) -> Int32? {
        switch name.uppercased() {
        case "HUP": return 1
        case "INT": return 2
        case "QUIT": return 3
        case "KILL": return 9
        case "TERM": return 15
        case "CONT": return 18
        case "STOP": return 19
        case "WINCH": return 28
        default: return nil
        }
    }
}

// MARK: - SSHCommandExecution (RunningExecution)

final class SSHCommandExecution: RunningExecution, @unchecked Sendable {
    private static let defaultExecRequestTimeout: Duration = .seconds(15)
    private static let ioControlTimeout: Duration = .seconds(2)

    let handle: ExecutionHandle
    let events: AsyncThrowingStream<ExecEvent, Error>

    private let channel: any Channel
    private let allowsStdin: Bool
    private let continuation: AsyncThrowingStream<ExecEvent, Error>.Continuation
    private let timeoutTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private let closedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    static func launch(
        request: ExecRequest,
        context: RuntimeSessionContext,
        runtimeID: RuntimeID,
        homeDirectory: String = "/tmp",
        connectionManager: SSHConnectionManager,
        onComplete: (@Sendable (ExecutionHandle) -> Void)? = nil
    ) async throws -> SSHCommandExecution {
        let rawCwd = request.workingDirectory ?? context.workingDirectory
        let effectiveCwd = Self.expandTilde(rawCwd, homeDirectory: homeDirectory)
        let remoteCommand = try SSHPOSIXShell.buildExecCommand(for: request, workingDirectory: effectiveCwd)
        return try await launchRawCommand(
            remoteCommand,
            sessionID: context.sessionID,
            runtimeID: runtimeID,
            mergeStderr: request.mergeStderr,
            stdinMode: request.stdinMode,
            timeout: request.timeout,
            connectionManager: connectionManager,
            onComplete: onComplete
        )
    }

    static func launchRawCommand(
        _ remoteCommand: String,
        sessionID: SessionID,
        runtimeID: RuntimeID,
        mergeStderr: Bool,
        stdinMode: ExecStdinMode = .pipe,
        timeout: Duration?,
        connectionManager: SSHConnectionManager,
        onComplete: (@Sendable (ExecutionHandle) -> Void)? = nil
    ) async throws -> SSHCommandExecution {
        let handle = ExecutionHandle(runtimeID: runtimeID, sessionID: sessionID)
        let completionOnce = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

        let (stream, continuation) = AsyncThrowingStream<ExecEvent, Error>.makeStream()
        let execReplyPromise = SSHConnectionManager.eventLoopGroup.next().makePromise(of: Void.self)
        let channel: any Channel
        do {
            channel = try await connectionManager.openSessionChannel { child in
                child.pipeline.addHandler(
                    SSHExecChannelHandler(
                        continuation: continuation,
                        mergeStderr: mergeStderr,
                        execReplyPromise: execReplyPromise,
                        onFinished: {
                            let callback = completionOnce.withLock { slot -> (@Sendable () -> Void)? in
                                let cb = slot
                                slot = nil
                                return cb
                            }
                            callback?()
                        }
                    )
                )
            }
        } catch {
            execReplyPromise.fail(error)
            continuation.finish(throwing: error)
            throw error
        }

        let execRequestTimeout: Duration
        if let timeout {
            execRequestTimeout = timeout < Self.defaultExecRequestTimeout ? timeout : Self.defaultExecRequestTimeout
        } else {
            execRequestTimeout = Self.defaultExecRequestTimeout
        }

        let execWritePromise = channel.eventLoop.makePromise(of: Void.self)
        channel.triggerUserOutboundEvent(
            SSHChannelRequestEvent.ExecRequest(command: remoteCommand, wantReply: true),
            promise: execWritePromise
        )
        let execConfirmedFuture = execWritePromise.futureResult.flatMap {
            execReplyPromise.futureResult
        }
        do {
            try await SSHNIOAsync.awaitFuture(execConfirmedFuture, timeout: execRequestTimeout)
        } catch is CancellationError {
            execReplyPromise.fail(CancellationError())
            channel.close(promise: nil)
            continuation.finish(throwing: CancellationError())
            throw CancellationError()
        } catch let runtimeErr as RuntimeError {
            execReplyPromise.fail(runtimeErr)
            channel.close(promise: nil)
            continuation.finish(throwing: runtimeErr)
            throw runtimeErr
        } catch {
            execReplyPromise.fail(error)
            channel.close(promise: nil)
            let wrapped = RuntimeError.spawnFailed(reason: error.localizedDescription)
            continuation.finish(throwing: wrapped)
            throw wrapped
        }

        let execution = SSHCommandExecution(
            handle: handle,
            channel: channel,
            allowsStdin: stdinMode == .pipe,
            events: stream,
            continuation: continuation,
            timeout: timeout
        )

        let finishHook: @Sendable () -> Void = { [weak execution] in
            execution?.cancelTimeout()
            onComplete?(handle)
        }
        let alreadyFinished = completionOnce.withLock { slot -> Bool in
            if !channel.isActive {
                return true
            }
            slot = finishHook
            return false
        }
        if alreadyFinished {
            finishHook()
        }

        continuation.onTermination = { [channel, weak execution] termination in
            execution?.cancelTimeout()
            if case .cancelled = termination {
                if channel.isActive {
                    channel.close(promise: nil)
                }
            }
        }

        return execution
    }

    private init(
        handle: ExecutionHandle,
        channel: any Channel,
        allowsStdin: Bool,
        events: AsyncThrowingStream<ExecEvent, Error>,
        continuation: AsyncThrowingStream<ExecEvent, Error>.Continuation,
        timeout: Duration?
    ) {
        self.handle = handle
        self.channel = channel
        self.allowsStdin = allowsStdin
        self.events = events
        self.continuation = continuation

        if let timeout {
            let task = Task { [channel] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, channel.isActive else { return }
                continuation.finish(throwing: RuntimeError.timedOut(after: timeout))
                channel.triggerUserOutboundEvent(
                    SSHChannelRequestEvent.SignalRequest(signal: "TERM"),
                    promise: nil
                )
                try? await Task.sleep(for: .milliseconds(250))
                if channel.isActive {
                    channel.triggerUserOutboundEvent(
                        SSHChannelRequestEvent.SignalRequest(signal: "KILL"),
                        promise: nil
                    )
                    channel.close(promise: nil)
                }
            }
            self.timeoutTaskLock.withLock { $0 = task }
        }
    }

    deinit {
        cancelTimeout()
    }

    func cancelTimeout() {
        let task = timeoutTaskLock.withLock { slot -> Task<Void, Never>? in
            let existing = slot
            slot = nil
            return existing
        }
        task?.cancel()
    }

    func sendStdin(_ data: Data) async throws {
        guard allowsStdin, channel.isActive else {
            throw RuntimeError.stdinClosed
        }
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        let payload = SSHChannelData(type: .channel, data: .byteBuffer(buffer))
        do {
            try await SSHNIOAsync.awaitFuture(
                channel.writeAndFlush(payload),
                timeout: Self.defaultExecRequestTimeout
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RuntimeError.stdinClosed
        }
    }

    func closeStdin() async {
        guard allowsStdin, channel.isActive else { return }
        try? await SSHNIOAsync.awaitFuture(
            channel.close(mode: .output),
            timeout: Self.ioControlTimeout
        )
    }

    func signal(_ signal: POSIXSignal) async throws {
        guard channel.isActive else {
            throw RuntimeError.processNotRunning
        }
        let name: String = switch signal {
        case .sighup: "HUP"
        case .sigint: "INT"
        case .sigquit: "QUIT"
        case .sigkill: "KILL"
        case .sigterm: "TERM"
        case .sigcont: "CONT"
        case .sigstop: "STOP"
        case .sigwinch: "WINCH"
        }
        let promise = channel.eventLoop.makePromise(of: Void.self)
        channel.triggerUserOutboundEvent(
            SSHChannelRequestEvent.SignalRequest(signal: name),
            promise: promise
        )
        try await SSHNIOAsync.awaitFuture(promise.futureResult, timeout: Self.ioControlTimeout)
    }

    func terminate(gracePeriod: Duration) async {
        cancelTimeout()
        let alreadyClosed = closedLock.withLock { state -> Bool in
            if state { return true }
            state = true
            return false
        }
        guard !alreadyClosed else { return }
        guard channel.isActive else { return }

        try? await signal(.sigterm)
        if gracePeriod > .zero {
            try? await Task.sleep(for: gracePeriod)
        }
        if channel.isActive {
            try? await signal(.sigkill)
            let closeFuture: EventLoopFuture<Void> = channel.close()
            try? await SSHNIOAsync.awaitFuture(closeFuture, timeout: Self.ioControlTimeout)
        }
        // Guarantee the stream terminates even if the underlying transport is half-open.
        continuation.yield(.exited(exitCode: 128 + POSIXSignal.sigkill.rawValue, signal: POSIXSignal.sigkill.rawValue))
        continuation.finish()
    }

    static func expandTilde(_ path: String, homeDirectory: String) -> String {
        let normalizedHome = GuestPathResolver.normalizeLexicalAbsolutePath(homeDirectory)
        if path == "~" || path == "~/" {
            return normalizedHome
        }
        if path.hasPrefix("~/") {
            let tail = String(path.dropFirst(2))
            return normalizedHome == "/" ? "/\(tail)" : "\(normalizedHome)/\(tail)"
        }
        return path
    }
}
