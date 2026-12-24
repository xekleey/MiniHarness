import Foundation
import MiniRuntimeSPI

// MARK: - Background Process Types & Errors

public enum BackgroundProcessStatus: Sendable, Codable, Equatable, Hashable {
    case running
    case exited(exitCode: Int32, signal: Int32?)
    case failed(reason: String)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

public struct BackgroundProcessSummary: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: UUID { handle.id }

    public let handle: ExecutionHandle
    public let command: String
    public let workingDirectory: String
    public let status: BackgroundProcessStatus
    public let startedAt: Date
    public let endedAt: Date?
    public let totalLogBytes: Int

    public init(
        handle: ExecutionHandle,
        command: String,
        workingDirectory: String,
        status: BackgroundProcessStatus,
        startedAt: Date,
        endedAt: Date?,
        totalLogBytes: Int
    ) {
        self.handle = handle
        self.command = command
        self.workingDirectory = workingDirectory
        self.status = status
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.totalLogBytes = totalLogBytes
    }
}

public struct BackgroundProcessPollResult: Sendable, Equatable {
    public let handle: ExecutionHandle
    public let status: BackgroundProcessStatus
    public let output: String
    public let nextCursor: Int
    public let droppedBytes: Int
    public let hasMore: Bool

    public init(
        handle: ExecutionHandle,
        status: BackgroundProcessStatus,
        output: String,
        nextCursor: Int,
        droppedBytes: Int,
        hasMore: Bool
    ) {
        self.handle = handle
        self.status = status
        self.output = output
        self.nextCursor = nextCursor
        self.droppedBytes = droppedBytes
        self.hasMore = hasMore
    }
}

public enum BackgroundProcessError: Error, Sendable, Equatable, LocalizedError {
    case processNotFound(UUID)
    case sessionMismatch(handleID: UUID)
    case invalidCursor(Int)
    case invalidMaxBytes(Int)

    public var errorDescription: String? {
        switch self {
        case .processNotFound(let id):
            return "Background process '\(id.uuidString.lowercased())' was not found."
        case .sessionMismatch(let id):
            return "Background process '\(id.uuidString.lowercased())' does not belong to the active session."
        case .invalidCursor(let cursor):
            return "Invalid log cursor \(cursor); cursor must be >= 0."
        case .invalidMaxBytes(let maxBytes):
            return "Invalid maxBytes \(maxBytes); must be > 0."
        }
    }
}

// MARK: - BackgroundProcessRegistry

/// Session-isolated manager for long-running background processes (`process_spawn` / `process_poll` / `process_kill`).
///
/// Guarantees:
/// - Enforces strict session isolation on all poll/stdin/kill operations.
/// - Decodes raw stdout/stderr streams via independent `IncrementalUTF8Decoder` instances.
/// - Scrubs all stored output with `Redactor` BEFORE appending to the bounded log buffer.
/// - Maintains monotonic logical byte cursors even when oldest logs roll off the bounded buffer.
public actor BackgroundProcessRegistry {
    public static let defaultMaxLogBytesPerProcess = 2 * 1024 * 1024 // 2 MB
    public static let defaultMaxProcessesPerSession = 16

    private struct ManagedProcess {
        let handle: ExecutionHandle
        let execution: any RunningExecution
        let redactor: Redactor?
        let command: String
        let workingDirectory: String
        let startedAt: Date
        var endedAt: Date?
        var status: BackgroundProcessStatus
        var baseOffset: Int
        var logBytes: Data
        var collectorTask: Task<Void, Never>?

        var endOffset: Int { baseOffset + logBytes.count }

        func summary() -> BackgroundProcessSummary {
            BackgroundProcessSummary(
                handle: handle,
                command: command,
                workingDirectory: workingDirectory,
                status: status,
                startedAt: startedAt,
                endedAt: endedAt,
                totalLogBytes: endOffset
            )
        }
    }

    public let maxLogBytesPerProcess: Int
    public let maxProcessesPerSession: Int

    private var processes: [UUID: ManagedProcess] = [:]
    private var inFlightSpawns: [SessionID: Int] = [:]

    public init(
        maxLogBytesPerProcess: Int = BackgroundProcessRegistry.defaultMaxLogBytesPerProcess,
        maxProcessesPerSession: Int = BackgroundProcessRegistry.defaultMaxProcessesPerSession
    ) {
        self.maxLogBytesPerProcess = max(4096, maxLogBytesPerProcess)
        self.maxProcessesPerSession = max(1, maxProcessesPerSession)
    }

    /// Spawns a background process on `runtime` and starts incremental log capture.
    public func spawn(
        request: ExecRequest,
        commandSummary: String,
        in context: RuntimeSessionContext,
        runtime: any ExecutionRuntime,
        redactor: Redactor? = nil
    ) async throws -> BackgroundProcessSummary {
        guard runtime.descriptor.capabilities.contains(.backgroundProcesses) else {
            throw RuntimeError.unsupportedCapability("backgroundProcesses")
        }

        let runningInSession = processes.values.filter {
            $0.handle.sessionID == context.sessionID && $0.status.isRunning
        }.count
        let pendingSpawns = inFlightSpawns[context.sessionID] ?? 0
        guard (runningInSession + pendingSpawns) < maxProcessesPerSession else {
            throw ModelRecoverableError(
                code: "background_process_limit_reached",
                message: "Session already has \(runningInSession + pendingSpawns) active/pending background processes (limit: \(maxProcessesPerSession)).",
                recoveryHint: "Terminate unneeded background processes using process_kill before spawning more."
            )
        }

        inFlightSpawns[context.sessionID, default: 0] += 1
        defer {
            let next = (inFlightSpawns[context.sessionID] ?? 1) - 1
            if next <= 0 {
                inFlightSpawns.removeValue(forKey: context.sessionID)
            } else {
                inFlightSpawns[context.sessionID] = next
            }
        }

        let execution = try await runtime.spawn(request, in: context)
        let handle = execution.handle
        let effectiveCwd = request.workingDirectory ?? context.workingDirectory
        let redactedCommand = redactor?.redact(commandSummary) ?? commandSummary

        let managed = ManagedProcess(
            handle: handle,
            execution: execution,
            redactor: redactor,
            command: redactedCommand,
            workingDirectory: effectiveCwd,
            startedAt: Date(),
            endedAt: nil,
            status: .running,
            baseOffset: 0,
            logBytes: Data(),
            collectorTask: nil
        )
        processes[handle.id] = managed

        let collector = Task { [weak self] in
            var stdoutDecoder = IncrementalUTF8Decoder()
            var stderrDecoder = IncrementalUTF8Decoder()

            do {
                for try await event in execution.events {
                    guard let self else { break }
                    switch event {
                    case .output(let stream, let data):
                        let decoded: String
                        switch stream {
                        case .stdout:
                            decoded = stdoutDecoder.decode(data)
                        case .stderr:
                            decoded = stderrDecoder.decode(data)
                        }
                        if !decoded.isEmpty {
                            let scrubbed = redactor?.redact(decoded) ?? decoded
                            await self.appendLog(scrubbed, for: handle.id)
                        }
                    case .exited(let exitCode, let signal):
                        let tailOut = stdoutDecoder.finish()
                        let tailErr = stderrDecoder.finish()
                        if !tailOut.isEmpty {
                            await self.appendLog(redactor?.redact(tailOut) ?? tailOut, for: handle.id)
                        }
                        if !tailErr.isEmpty {
                            await self.appendLog(redactor?.redact(tailErr) ?? tailErr, for: handle.id)
                        }
                        await self.markExited(handleID: handle.id, exitCode: exitCode, signal: signal)
                    }
                }
                // Stream closed cleanly without explicit `.exited` event (defensive completion).
                if let self {
                    let tailOut = stdoutDecoder.finish()
                    let tailErr = stderrDecoder.finish()
                    if !tailOut.isEmpty {
                        await self.appendLog(redactor?.redact(tailOut) ?? tailOut, for: handle.id)
                    }
                    if !tailErr.isEmpty {
                        await self.appendLog(redactor?.redact(tailErr) ?? tailErr, for: handle.id)
                    }
                    await self.markFinishedIfStillRunning(handleID: handle.id)
                }
            } catch {
                if let self {
                    await self.markFailed(handleID: handle.id, reason: redactor?.redact(error.localizedDescription) ?? error.localizedDescription)
                }
            }
        }

        processes[handle.id]?.collectorTask = collector
        return processes[handle.id]!.summary()
    }

    /// Reads incremental redacted logs starting at byte offset `cursor`.
    public func poll(
        handleID: UUID,
        sessionID: SessionID,
        cursor: Int = 0,
        maxBytes: Int = 16_384
    ) throws -> BackgroundProcessPollResult {
        guard cursor >= 0 else {
            throw BackgroundProcessError.invalidCursor(cursor)
        }
        guard maxBytes > 0 else {
            throw BackgroundProcessError.invalidMaxBytes(maxBytes)
        }
        let process = try requireProcess(handleID: handleID, sessionID: sessionID)

        let droppedBytes: Int
        let effectiveStartOffset: Int
        if cursor < process.baseOffset {
            droppedBytes = process.baseOffset - cursor
            effectiveStartOffset = process.baseOffset
        } else {
            droppedBytes = 0
            effectiveStartOffset = min(cursor, process.endOffset)
        }

        let localStart = effectiveStartOffset - process.baseOffset
        let available = process.logBytes.count - localStart
        guard available > 0 else {
            return BackgroundProcessPollResult(
                handle: process.handle,
                status: process.status,
                output: "",
                nextCursor: process.endOffset,
                droppedBytes: droppedBytes,
                hasMore: false
            )
        }

        let rawSliceLen = min(available, maxBytes)
        let localEnd = Self.alignUTF8Boundary(in: process.logBytes, start: localStart, proposedEnd: localStart + rawSliceLen)
        let slice = process.logBytes.subdata(in: localStart..<localEnd)
        let rawOutput = String(decoding: slice, as: UTF8.self)
        let output = process.redactor?.redact(rawOutput) ?? rawOutput
        let nextCursor = process.baseOffset + localEnd
        let hasMore = nextCursor < process.endOffset

        return BackgroundProcessPollResult(
            handle: process.handle,
            status: process.status,
            output: output,
            nextCursor: nextCursor,
            droppedBytes: droppedBytes,
            hasMore: hasMore
        )
    }

    public func sendStdin(
        handleID: UUID,
        sessionID: SessionID,
        data: Data
    ) async throws {
        let process = try requireProcess(handleID: handleID, sessionID: sessionID)
        try await process.execution.sendStdin(data)
    }

    public func closeStdin(
        handleID: UUID,
        sessionID: SessionID
    ) async throws {
        let process = try requireProcess(handleID: handleID, sessionID: sessionID)
        await process.execution.closeStdin()
    }

    /// Sends a signal or performs graceful termination (`SIGTERM` -> `SIGKILL`) on a background process.
    @discardableResult
    public func kill(
        handleID: UUID,
        sessionID: SessionID,
        signal: POSIXSignal? = nil,
        gracePeriod: Duration = .seconds(2)
    ) async throws -> BackgroundProcessSummary {
        let process = try requireProcess(handleID: handleID, sessionID: sessionID)
        if process.status.isRunning {
            if let signal, signal != .sigterm {
                do {
                    try await process.execution.signal(signal)
                } catch RuntimeError.processNotRunning {
                    // Process exited between status check and signal delivery.
                }
            } else {
                await process.execution.terminate(gracePeriod: gracePeriod)
            }
        }
        // Wait briefly for collector task to drain final exit status if process already terminated.
        if let updated = processes[handleID], !updated.status.isRunning {
            return updated.summary()
        }
        if let collector = processes[handleID]?.collectorTask, signal == nil || signal == .sigterm || signal == .sigkill {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await collector.value
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(3))
                }
                await group.next()
                group.cancelAll()
            }
            if let proc = processes[handleID], proc.status.isRunning {
                proc.collectorTask?.cancel()
                markExited(handleID: handleID, exitCode: -1, signal: signal?.rawValue ?? POSIXSignal.sigkill.rawValue)
            }
        }
        guard let final = processes[handleID] else {
            throw BackgroundProcessError.processNotFound(handleID)
        }
        return final.summary()
    }

    public func summary(handleID: UUID, sessionID: SessionID) throws -> BackgroundProcessSummary {
        try requireProcess(handleID: handleID, sessionID: sessionID).summary()
    }

    public func listProcesses(
        for sessionID: SessionID,
        activeOnly: Bool = false
    ) -> [BackgroundProcessSummary] {
        processes.values
            .filter { $0.handle.sessionID == sessionID && (!activeOnly || $0.status.isRunning) }
            .map { $0.summary() }
            .sorted {
                if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
                return $0.handle.id.uuidString < $1.handle.id.uuidString
            }
    }

    /// Lists tracked background processes across all sessions (for platform governance & diagnostics).
    public func listAllProcesses(activeOnly: Bool = false) -> [BackgroundProcessSummary] {
        processes.values
            .filter { !activeOnly || $0.status.isRunning }
            .map { $0.summary() }
            .sorted {
                if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
                return $0.handle.id.uuidString < $1.handle.id.uuidString
            }
    }

    /// Terminates and cleans up all background processes belonging to `sessionID`.
    public func terminateAll(
        for sessionID: SessionID,
        gracePeriod: Duration = .milliseconds(500)
    ) async {
        let targets = processes.values.filter { $0.handle.sessionID == sessionID }
        for proc in targets {
            if proc.status.isRunning {
                await proc.execution.terminate(gracePeriod: gracePeriod)
            }
            proc.collectorTask?.cancel()
            processes.removeValue(forKey: proc.handle.id)
        }
    }

    /// Terminates and cleans up all background processes belonging to `runtimeID`.
    public func terminateAll(
        forRuntime runtimeID: RuntimeID,
        gracePeriod: Duration = .milliseconds(500)
    ) async {
        let targets = processes.values.filter { $0.handle.runtimeID == runtimeID }
        for proc in targets {
            if proc.status.isRunning {
                await proc.execution.terminate(gracePeriod: gracePeriod)
            }
            proc.collectorTask?.cancel()
            processes.removeValue(forKey: proc.handle.id)
        }
    }

    /// Terminates and cleans up every tracked process across all sessions.
    public func terminateAll(gracePeriod: Duration = .milliseconds(500)) async {
        let targets = Array(processes.values)
        processes.removeAll()
        for proc in targets {
            if proc.status.isRunning {
                await proc.execution.terminate(gracePeriod: gracePeriod)
            }
            proc.collectorTask?.cancel()
        }
    }

    // MARK: - Internal State Updates

    private func requireProcess(handleID: UUID, sessionID: SessionID) throws -> ManagedProcess {
        guard let process = processes[handleID] else {
            throw BackgroundProcessError.processNotFound(handleID)
        }
        guard process.handle.sessionID == sessionID else {
            throw BackgroundProcessError.sessionMismatch(handleID: handleID)
        }
        return process
    }

    private static let crossChunkRedactionOverlapBytes = 512

    private func appendLog(_ text: String, for handleID: UUID) {
        guard var process = processes[handleID], !text.isEmpty else { return }
        let priorCount = process.logBytes.count
        process.logBytes.append(contentsOf: text.utf8)

        if let redactor = process.redactor {
            // Re-redact a bounded overlap tail window so secrets split across arbitrary stdout/stderr
            // chunk boundaries are scrubbed cleanly in-place before any poll can observe them.
            let rawWindowStart = max(0, priorCount - Self.crossChunkRedactionOverlapBytes)
            let windowStart = Self.advanceToUTF8StartBoundary(in: process.logBytes, from: rawWindowStart)
            if windowStart < process.logBytes.count {
                let tailSlice = process.logBytes.subdata(in: windowStart..<process.logBytes.count)
                let tailText = String(decoding: tailSlice, as: UTF8.self)
                let scrubbedTail = redactor.redact(tailText)
                if scrubbedTail != tailText {
                    process.logBytes.replaceSubrange(windowStart..<process.logBytes.count, with: Data(scrubbedTail.utf8))
                }
            }
        }

        if process.logBytes.count > maxLogBytesPerProcess {
            let excess = process.logBytes.count - maxLogBytesPerProcess
            let dropCount = Self.advanceToUTF8StartBoundary(in: process.logBytes, from: excess)
            process.logBytes.removeFirst(dropCount)
            process.baseOffset += dropCount
        }
        processes[handleID] = process
    }

    private static let maxRetainedExitedPerSession = 16
    private static let maxExitedLogRetentionBytes = 64 * 1024

    private func pruneExitedProcesses(for sessionID: SessionID) {
        let exited = processes.values
            .filter { $0.handle.sessionID == sessionID && !$0.status.isRunning }
            .sorted { ($0.endedAt ?? $0.startedAt) < ($1.endedAt ?? $1.startedAt) }
        if exited.count > Self.maxRetainedExitedPerSession {
            let overflow = exited.count - Self.maxRetainedExitedPerSession
            for stale in exited.prefix(overflow) {
                processes.removeValue(forKey: stale.handle.id)
            }
        }
    }

    private func trimExitedLogIfNeeded(_ process: inout ManagedProcess) {
        if process.logBytes.count > Self.maxExitedLogRetentionBytes {
            let excess = process.logBytes.count - Self.maxExitedLogRetentionBytes
            let dropCount = Self.advanceToUTF8StartBoundary(in: process.logBytes, from: excess)
            process.logBytes.removeFirst(dropCount)
            process.baseOffset += dropCount
        }
    }

    private func markExited(handleID: UUID, exitCode: Int32, signal: Int32?) {
        guard var process = processes[handleID] else { return }
        process.status = .exited(exitCode: exitCode, signal: signal)
        process.endedAt = Date()
        trimExitedLogIfNeeded(&process)
        let sessionID = process.handle.sessionID
        processes[handleID] = process
        pruneExitedProcesses(for: sessionID)
    }

    private func markFinishedIfStillRunning(handleID: UUID) {
        guard var process = processes[handleID], process.status.isRunning else { return }
        process.status = .exited(exitCode: 0, signal: nil)
        process.endedAt = Date()
        trimExitedLogIfNeeded(&process)
        let sessionID = process.handle.sessionID
        processes[handleID] = process
        pruneExitedProcesses(for: sessionID)
    }

    private func markFailed(handleID: UUID, reason: String) {
        guard var process = processes[handleID] else { return }
        process.status = .failed(reason: reason)
        process.endedAt = Date()
        trimExitedLogIfNeeded(&process)
        let sessionID = process.handle.sessionID
        processes[handleID] = process
        pruneExitedProcesses(for: sessionID)
    }

    /// Adjusts `proposedEnd` backward by up to 3 bytes so we never split a multi-byte UTF-8 sequence.
    private static func alignUTF8Boundary(in data: Data, start: Int, proposedEnd: Int) -> Int {
        guard proposedEnd < data.count else { return proposedEnd }
        var end = proposedEnd
        var stepped = 0
        // Continuation bytes have top two bits `10xxxxxx` (`(b & 0xC0) == 0x80`).
        while end > start && stepped < 4 && (data[end] & 0xC0) == 0x80 {
            end -= 1
            stepped += 1
        }
        // If even `start` wouldn't advance (e.g. maxBytes < character width), advance forward to next boundary.
        if end == start {
            var forward = proposedEnd
            while forward < data.count && (data[forward] & 0xC0) == 0x80 {
                forward += 1
            }
            return forward
        }
        return end
    }

    /// Adjusts `index` forward past any UTF-8 continuation bytes so the retained front starts cleanly.
    private static func advanceToUTF8StartBoundary(in data: Data, from index: Int) -> Int {
        var idx = min(index, data.count)
        while idx < data.count && (data[idx] & 0xC0) == 0x80 {
            idx += 1
        }
        return idx
    }
}
