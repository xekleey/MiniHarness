import Foundation
import MiniRuntimeSPI

/// Scriptable handler for `InMemoryMockRuntime` command execution.
public typealias MockExecHandler = @Sendable (
    _ request: ExecRequest,
    _ context: RuntimeSessionContext,
    _ fileSystem: MountedRuntimeFileSystem,
    _ yield: @Sendable (ExecEvent) -> Void,
    _ stdinStream: AsyncStream<Data>
) async throws -> (exitCode: Int32, signal: Int32?)

/// Host-directory-backed mock `ExecutionRuntime` for fast pure-Swift tests and non-ARM64 Simulator debugging.
/// Uses the real `MountedRuntimeFileSystem` and `LocalDirectoryGuestVFS` so mounted workspace I/O,
/// cross-workspace access, Linux system path access, and symlink containment match production semantics.
public actor InMemoryMockRuntime: ExecutionRuntime {
    public nonisolated let descriptor: RuntimeDescriptor
    public nonisolated let storageLayout: WorkspaceStorageLayout
    public nonisolated let guestVFS: LocalDirectoryGuestVFS

    private nonisolated let broadcaster: StateBroadcaster<RuntimeState>
    private var customHandler: MockExecHandler?
    private var activeExecutions: [ExecutionHandle: MockRunningExecution] = [:]
    private var memoryReclaimLog: [MemoryUrgency] = []
    private var releasedSessions: [SessionID] = []

    public init(
        storageBaseDirectory: URL? = nil,
        descriptor: RuntimeDescriptor = RuntimeDescriptor(
            id: "mock-local",
            displayName: "Local Mock Runtime",
            architecture: "host-mock",
            osSummary: "MiniHarness Mock POSIX Runtime",
            shellDialect: .posixSh,
            capabilities: [.backgroundProcesses]
        ),
        handler: MockExecHandler? = nil
    ) {
        let baseDir = storageBaseDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-mock-\(UUID().uuidString.lowercased())", isDirectory: true)
        self.descriptor = descriptor
        self.storageLayout = WorkspaceStorageLayout(baseDirectory: baseDir)
        self.guestVFS = LocalDirectoryGuestVFS(
            rootDirectory: baseDir.appendingPathComponent("mock-rootfs", isDirectory: true)
        )
        self.broadcaster = StateBroadcaster(initialState: .uninitialized)
        self.customHandler = handler
    }

    public var currentState: RuntimeState {
        broadcaster.currentState
    }

    public nonisolated func subscribeState() -> AsyncStream<RuntimeState> {
        broadcaster.subscribe()
    }

    public func setHandler(_ handler: MockExecHandler?) {
        self.customHandler = handler
    }

    public func recordedMemoryReclaims() -> [MemoryUrgency] {
        memoryReclaimLog
    }

    public func recordedReleasedSessions() -> [SessionID] {
        releasedSessions
    }

    public func prepare() async throws {
        let state = broadcaster.currentState
        if case .ready = state { return }
        broadcaster.send(.preparing(progress: 0.0))
        try storageLayout.ensureBaseDirectoriesExist()
        for dir in ["tmp", "etc", "root", "var"] {
            try FileManager.default.createDirectory(
                at: guestVFS.rootDirectory.appendingPathComponent(dir, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        broadcaster.send(.preparing(progress: 1.0))
    }

    public func boot() async throws {
        let state = broadcaster.currentState
        if case .ready = state { return }
        if case .uninitialized = state {
            try await prepare()
        }
        broadcaster.send(.booting)
        broadcaster.send(.ready)
    }

    public func suspend() async {
        guard broadcaster.currentState == .ready else { return }
        broadcaster.send(.suspended)
    }

    public func resume() async throws {
        if broadcaster.currentState == .suspended {
            broadcaster.send(.ready)
        } else if broadcaster.currentState != .ready {
            try await boot()
        }
    }

    public func shutdown() async {
        broadcaster.send(.shuttingDown)
        let running = Array(activeExecutions.values)
        activeExecutions.removeAll()
        for exec in running {
            await exec.terminate(gracePeriod: .milliseconds(50))
        }
        broadcaster.send(.stopped)
    }

    public func reclaimMemory(urgency: MemoryUrgency) async {
        memoryReclaimLog.append(urgency)
        if urgency == .emergency {
            let running = Array(activeExecutions.values)
            for exec in running {
                await exec.terminate(gracePeriod: .milliseconds(20))
            }
        }
    }

    public nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
        MountedRuntimeFileSystem(runtimeID: descriptor.id, context: context, layout: storageLayout, guestVFS: guestVFS)
    }

    public func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
        .localDefault(for: sessionID)
    }

    public func releaseSession(_ sessionID: SessionID) async {
        releasedSessions.append(sessionID)
        let toStop = activeExecutions.values.filter { $0.handle.sessionID == sessionID }
        for exec in toStop {
            activeExecutions.removeValue(forKey: exec.handle)
            await exec.terminate(gracePeriod: .milliseconds(50))
        }
    }

    public func spawn(
        _ request: ExecRequest,
        in context: RuntimeSessionContext
    ) async throws -> any RunningExecution {
        guard broadcaster.currentState == .ready else {
            throw RuntimeError.notReady(currentState: broadcaster.currentState)
        }

        try storageLayout.ensureSessionAuxiliaryDirectoriesExist(for: context.sessionID)
        let effectiveContext = request.workingDirectory.map { context.withWorkingDirectory($0) } ?? context
        _ = try? storageLayout.ensureWorkspaceDirectoryExists(at: effectiveContext.workingDirectory)
        let fs = MountedRuntimeFileSystem(runtimeID: descriptor.id, context: effectiveContext, layout: storageLayout, guestVFS: guestVFS)
        let handle = ExecutionHandle(runtimeID: descriptor.id, sessionID: context.sessionID)
        let handler = customHandler ?? Self.defaultBuiltinHandler

        let execution = MockRunningExecution(
            handle: handle,
            request: request,
            context: effectiveContext,
            fileSystem: fs,
            handler: handler,
            onFinish: { [weak self] finishedHandle in
                Task {
                    await self?.removeExecution(finishedHandle)
                }
            }
        )
        activeExecutions[handle] = execution
        return execution
    }

    private func removeExecution(_ handle: ExecutionHandle) {
        activeExecutions.removeValue(forKey: handle)
    }

    // MARK: - Default Builtin Command Simulator

    private static let defaultBuiltinHandler: MockExecHandler = { request, context, fs, yield, stdinStream in
        let commandLine: String
        if (request.executable == "/bin/sh" || request.executable == "sh"),
           request.arguments.count >= 2,
           request.arguments[0] == "-c" {
            commandLine = request.arguments[1]
        } else {
            commandLine = ([request.executable] + request.arguments).joined(separator: " ")
        }

        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return (0, nil)
        }

        // Split sequential `&&` clauses for lightweight mock execution.
        let clauses = trimmed.components(separatedBy: "&&").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for clause in clauses {
            try Task.checkCancellation()
            let (code, sig) = try await executeSingleClause(
                clause,
                context: context,
                fs: fs,
                mergeStderr: request.mergeStderr,
                yield: yield,
                stdinStream: stdinStream
            )
            if code != 0 || sig != nil {
                return (code, sig)
            }
        }
        return (0, nil)
    }

    private static func executeSingleClause(
        _ clause: String,
        context: RuntimeSessionContext,
        fs: MountedRuntimeFileSystem,
        mergeStderr: Bool,
        yield: @Sendable (ExecEvent) -> Void,
        stdinStream: AsyncStream<Data>
    ) async throws -> (Int32, Int32?) {
        func emitOut(_ text: String) {
            yield(.output(stream: .stdout, data: Data(text.utf8)))
        }
        func emitErr(_ text: String) {
            yield(.output(stream: mergeStderr ? .stdout : .stderr, data: Data(text.utf8)))
        }

        // Support simple `printf`/`echo ... > path` redirection for multi-session contract tests.
        if let redirectRange = clause.range(of: " > ") {
            let lhs = String(clause[..<redirectRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let rhs = String(clause[redirectRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            var payload = ""
            if lhs.hasPrefix("echo ") {
                let body = String(lhs.dropFirst(5)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                payload = body + "\n"
            } else if lhs.hasPrefix("printf ") {
                payload = String(lhs.dropFirst(7))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    .replacingOccurrences(of: "\\n", with: "\n")
            }
            try await fs.writeFile(Data(payload.utf8), at: rhs)
            return (0, nil)
        }

        if clause == "pwd" {
            emitOut(context.workingDirectory + "\n")
            return (0, nil)
        }

        if clause == "uname" || clause == "uname -a" {
            emitOut("Linux miniharness-mock 6.6.0 aarch64 GNU/Linux\n")
            return (0, nil)
        }

        if clause.hasPrefix("echo ") {
            let rest = String(clause.dropFirst(5))
            if rest.hasSuffix(" >&2") {
                let body = String(rest.dropLast(4)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                emitErr(body + "\n")
            } else {
                let body = rest.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                emitOut(body + "\n")
            }
            return (0, nil)
        }

        if clause.hasPrefix("printf ") {
            let body = String(clause.dropFirst(7))
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                .replacingOccurrences(of: "\\n", with: "\n")
            emitOut(body)
            return (0, nil)
        }

        if clause == "cat" {
            for await chunk in stdinStream {
                yield(.output(stream: .stdout, data: chunk))
            }
            return (0, nil)
        }

        if clause.hasPrefix("cat ") {
            let target = String(clause.dropFirst(4)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            do {
                let data = try await fs.readFile(at: target)
                yield(.output(stream: .stdout, data: data))
                return (0, nil)
            } catch {
                emitErr("cat: \(target): \(error.localizedDescription)\n")
                return (1, nil)
            }
        }

        if clause == "ls" || clause.hasPrefix("ls ") {
            let parts = clause.split(separator: " ").map(String.init)
            let targetPath = parts.last(where: { !$0.hasPrefix("-") && $0 != "ls" }) ?? context.workingDirectory
            do {
                let entries = try await fs.listDirectory(at: targetPath)
                for entry in entries {
                    emitOut("\(entry.name)\n")
                }
                return (0, nil)
            } catch {
                emitErr("ls: \(targetPath): \(error.localizedDescription)\n")
                return (1, nil)
            }
        }

        if clause.hasPrefix("sleep ") {
            let arg = String(clause.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            let seconds = Double(arg) ?? 1.0
            try await Task.sleep(for: .seconds(seconds))
            return (0, nil)
        }

        if clause.hasPrefix("exit ") {
            let arg = String(clause.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            return (Int32(arg) ?? 0, nil)
        }

        emitErr("sh: \(clause): command not simulated in InMemoryMockRuntime\n")
        return (127, nil)
    }
}

private final class MockRunningExecution: RunningExecution, @unchecked Sendable {
    let handle: ExecutionHandle
    let events: AsyncThrowingStream<ExecEvent, Error>

    private let stdinContinuation: AsyncStream<Data>.Continuation
    private let allowsStdin: Bool
    private let stateLock = NSLock()
    private var workerTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var terminationSignal: Int32?
    private var timedOutDuration: Duration?
    private var isFinished: Bool = false

    init(
        handle: ExecutionHandle,
        request: ExecRequest,
        context: RuntimeSessionContext,
        fileSystem: MountedRuntimeFileSystem,
        handler: @escaping MockExecHandler,
        onFinish: @escaping @Sendable (ExecutionHandle) -> Void
    ) {
        self.handle = handle
        self.allowsStdin = (request.stdinMode == .pipe)

        var capturedStdinCont: AsyncStream<Data>.Continuation!
        let stdinStream = AsyncStream<Data> { continuation in
            capturedStdinCont = continuation
        }
        self.stdinContinuation = capturedStdinCont
        if !allowsStdin {
            capturedStdinCont.finish()
        }

        var capturedEventCont: AsyncThrowingStream<ExecEvent, Error>.Continuation!
        self.events = AsyncThrowingStream<ExecEvent, Error> { continuation in
            capturedEventCont = continuation
        }

        let eventContinuation = capturedEventCont!

        self.workerTask = Task { [weak self] in
            defer {
                self?.markFinished()
                onFinish(handle)
            }

            do {
                let result = try await handler(
                    request,
                    context,
                    fileSystem,
                    { event in
                        eventContinuation.yield(event)
                    },
                    stdinStream
                )
                if let timedOut = self?.readTimedOutDuration() {
                    eventContinuation.finish(throwing: RuntimeError.timedOut(after: timedOut))
                } else {
                    eventContinuation.yield(.exited(exitCode: result.exitCode, signal: result.signal))
                    eventContinuation.finish()
                }
            } catch is CancellationError {
                if let timedOut = self?.readTimedOutDuration() {
                    eventContinuation.finish(throwing: RuntimeError.timedOut(after: timedOut))
                } else {
                    let sig = self?.readTerminationSignal() ?? POSIXSignal.sigterm.rawValue
                    eventContinuation.yield(.exited(exitCode: 128 + sig, signal: sig))
                    eventContinuation.finish()
                }
            } catch {
                eventContinuation.finish(throwing: error)
            }
        }

        if let timeout = request.timeout {
            self.timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, let self else { return }
                self.cancelForTimeout(timeout)
            }
        }
    }

    func sendStdin(_ data: Data) async throws {
        guard allowsStdin, !readFinished() else {
            throw RuntimeError.stdinClosed
        }
        stdinContinuation.yield(data)
    }

    func closeStdin() async {
        stdinContinuation.finish()
    }

    func signal(_ signal: POSIXSignal) async throws {
        guard !readFinished() else {
            throw RuntimeError.processNotRunning
        }
        if signal == .sigterm || signal == .sigkill || signal == .sigint {
            cancelWithSignal(signal.rawValue)
        }
    }

    func terminate(gracePeriod: Duration) async {
        if readFinished() { return }
        cancelWithSignal(POSIXSignal.sigterm.rawValue)
        _ = await workerTask?.value
    }

    private func cancelForTimeout(_ timeout: Duration) {
        stateLock.lock()
        guard !isFinished else {
            stateLock.unlock()
            return
        }
        if timedOutDuration == nil {
            timedOutDuration = timeout
        }
        if terminationSignal == nil {
            terminationSignal = POSIXSignal.sigterm.rawValue
        }
        let task = workerTask
        stateLock.unlock()

        stdinContinuation.finish()
        task?.cancel()
    }

    private func cancelWithSignal(_ sig: Int32) {
        stateLock.lock()
        if terminationSignal == nil {
            terminationSignal = sig
        }
        let task = workerTask
        let timer = timeoutTask
        stateLock.unlock()

        stdinContinuation.finish()
        timer?.cancel()
        task?.cancel()
    }

    private func markFinished() {
        stateLock.lock()
        isFinished = true
        let timer = timeoutTask
        timeoutTask = nil
        stateLock.unlock()
        stdinContinuation.finish()
        timer?.cancel()
    }

    private func readFinished() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isFinished
    }

    private func readTerminationSignal() -> Int32? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return terminationSignal
    }

    private func readTimedOutDuration() -> Duration? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return timedOutDuration
    }
}
