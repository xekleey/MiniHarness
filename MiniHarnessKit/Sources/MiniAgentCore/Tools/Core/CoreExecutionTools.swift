import Foundation
import MiniRuntimeSPI
import os

// MARK: - shell_exec

private final class ShellExecRaceGate<T: Sendable>: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<T, Error>?
        var result: Result<T, Error>?
        var isResumed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func install(_ continuation: CheckedContinuation<T, Error>) {
        let immediate: Result<T, Error>? = lock.withLock { state in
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
    func finish(with result: Result<T, Error>) -> Bool {
        let cont: CheckedContinuation<T, Error>? = lock.withLock { state in
            guard !state.isResumed, state.result == nil else { return nil }
            if let existing = state.continuation {
                state.continuation = nil
                state.isResumed = true
                return existing
            }
            state.result = result
            return nil
        }
        cont?.resume(with: result)
        return cont != nil
    }
}

public struct ShellExecTool: AgentTool, Sendable {
    public static let defaultTimeoutSeconds: Double = 30.0
    public static let maxTimeoutSeconds: Double = 300.0
    public static let maxInMemoryCaptureBytes: Int = 2 * 1024 * 1024
    /// Extra headroom above `timeoutSeconds` so the underlying runtime's own timeout fires first,
    /// while still guaranteeing deterministic detachment if `spawn()` or a custom runtime hangs.
    public static let hardDeadlineGrace: Duration = .milliseconds(750)

    private struct Arguments: Decodable {
        let command: String
        let workingDirectory: String?
        let timeoutSeconds: Double?
        let environment: [String: String]?
        let mergeStderr: Bool?
    }

    public let definition = ToolDefinition(
        name: "shell_exec",
        description: "Execute a short-lived stateless shell command in the active session runtime and return stdout, stderr, and exit code.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "command": .object([
                    "type": .string("string"),
                    "description": .string("POSIX shell command string to execute via /bin/sh -c."),
                ]),
                "workingDirectory": .object([
                    "type": .string("string"),
                    "description": .string("Optional guest working directory override."),
                ]),
                "timeoutSeconds": .object([
                    "type": .string("number"),
                    "description": .string("Execution timeout in seconds (0.1 to 300, default 30)."),
                ]),
                "environment": .object([
                    "type": .string("object"),
                    "description": .string("Optional extra environment variables."),
                    "additionalProperties": .object(["type": .string("string")]),
                ]),
                "mergeStderr": .object([
                    "type": .string("boolean"),
                    "description": .string("Merge stderr into stdout stream (default false)."),
                ]),
            ],
            required: ["command"]
        ),
        concurrencyTrait: .exclusive,
        defaultRiskLevel: .high
    )

    private let dialectMiddleware: ShellDialectMiddleware
    private let bashProvisioner: OnDemandBashProvisioner

    public init(
        dialectMiddleware: ShellDialectMiddleware = ShellDialectMiddleware(),
        bashProvisioner: OnDemandBashProvisioner = OnDemandBashProvisioner()
    ) {
        self.dialectMiddleware = dialectMiddleware
        self.bashProvisioner = bashProvisioner
    }

    public func policySubject(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) throws -> PolicySubject {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        let cwd = args.workingDirectory ?? context.runtimeContext.workingDirectory
        return .shellCommand(
            toolName: definition.name,
            command: args.command,
            workingDirectory: cwd,
            workspaceRoot: context.workspaceRoot,
            homeDirectory: context.runtime.descriptor.homeDirectory
        )
    }

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        let trimmedCmd = args.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCmd.isEmpty else {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "command must not be empty."
            )
        }

        let timeoutSec = args.timeoutSeconds ?? Self.defaultTimeoutSeconds
        guard timeoutSec >= 0.1 && timeoutSec <= Self.maxTimeoutSeconds else {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "timeoutSeconds (\(timeoutSec)) must be between 0.1 and \(Self.maxTimeoutSeconds)."
            )
        }

        let mergedEnv = args.environment ?? [:]
        for (key, value) in mergedEnv {
            do {
                try POSIXEnvironmentValidator.validate(name: key, value: value)
            } catch {
                throw ModelRecoverableError(
                    code: "invalid_arguments",
                    message: error.localizedDescription
                )
            }
        }

        let timeoutDuration = Duration.milliseconds(Int64(timeoutSec * 1_000))
        let effectiveCwd = args.workingDirectory ?? context.runtimeContext.workingDirectory

        // Transparently provision and switch to `/bin/bash` when a command targeting a BusyBox ash
        // runtime uses Bash-only syntax, falling back to `/bin/sh` with a reminder if unavailable.
        let dialectCheck = dialectMiddleware.inspect(
            command: args.command,
            for: context.runtime.descriptor
        )
        var shellExecutable = "/bin/sh"
        var bashFallbackFailureReason: String?
        if !dialectCheck.isCompatible && !dialectCheck.hasHardLimitViolation {
            let outcome = await bashProvisioner.ensureBash(
                using: context.runtime,
                in: context.runtimeContext,
                onStatus: { message in
                    await context.emitProgress(.statusMessage(callID: context.callID, message: message))
                }
            )
            try Task.checkCancellation()
            switch outcome {
            case .available:
                shellExecutable = "/bin/bash"
            case .unavailable(let reason):
                bashFallbackFailureReason = reason
            }
        }

        let mergeStderr = args.mergeStderr ?? false
        let initialShell = shellExecutable
        let initialFallbackReason = bashFallbackFailureReason
        let commandText = args.command
        let envSnapshot = mergedEnv
        let provisioner = bashProvisioner

        let activeExecutionBox = OSAllocatedUnfairLock<(any RunningExecution)?>(initialState: nil)
        let terminatedBox = OSAllocatedUnfairLock<Bool>(initialState: false)
        let triggerBackgroundTerminate: @Sendable () -> Void = {
            let shouldTerminate = terminatedBox.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            guard shouldTerminate, let running = activeExecutionBox.withLock({ $0 }) else { return }
            Task {
                await running.terminate(gracePeriod: .milliseconds(250))
            }
        }

        let gate = ShellExecRaceGate<ToolOutputPayload>()
        let workerTask = Task<Void, Never> {
            do {
                try Task.checkCancellation()
                var currentFallbackReason = initialFallbackReason
                let execution: any RunningExecution
                do {
                    let request = ExecRequest(
                        executable: initialShell,
                        arguments: ["-c", commandText],
                        workingDirectory: effectiveCwd,
                        environment: envSnapshot,
                        timeout: timeoutDuration,
                        mergeStderr: mergeStderr,
                        stdinMode: .null
                    )
                    execution = try await context.runtime.spawn(request, in: context.runtimeContext)
                } catch let error as RuntimeError where initialShell == "/bin/bash" {
                    // Self-heal if `/bin/bash` disappeared after being cached `.available` (e.g. `apk del bash`).
                    if case .spawnFailed = error {
                        await provisioner.markDisappeared(for: context.runtime.descriptor.id)
                        let retryOutcome = await provisioner.ensureBash(
                            using: context.runtime,
                            in: context.runtimeContext,
                            onStatus: { message in
                                await context.emitProgress(.statusMessage(callID: context.callID, message: message))
                            }
                        )
                        try Task.checkCancellation()
                        switch retryOutcome {
                        case .available:
                            let retryReq = ExecRequest(
                                executable: "/bin/bash",
                                arguments: ["-c", commandText],
                                workingDirectory: effectiveCwd,
                                environment: envSnapshot,
                                timeout: timeoutDuration,
                                mergeStderr: mergeStderr,
                                stdinMode: .null
                            )
                            execution = try await context.runtime.spawn(retryReq, in: context.runtimeContext)
                        case .unavailable(let reason):
                            currentFallbackReason = reason
                            let fallbackReq = ExecRequest(
                                executable: "/bin/sh",
                                arguments: ["-c", commandText],
                                workingDirectory: effectiveCwd,
                                environment: envSnapshot,
                                timeout: timeoutDuration,
                                mergeStderr: mergeStderr,
                                stdinMode: .null
                            )
                            execution = try await context.runtime.spawn(fallbackReq, in: context.runtimeContext)
                        }
                    } else {
                        throw error
                    }
                }

                activeExecutionBox.withLock { $0 = execution }
                if terminatedBox.withLock({ $0 }) || Task.isCancelled {
                    Task {
                        await execution.terminate(gracePeriod: .milliseconds(250))
                    }
                    throw CancellationError()
                }

                let payload = try await Self.collectExecutionOutput(
                    execution: execution,
                    context: context,
                    dialectCheck: dialectCheck,
                    bashFallbackFailureReason: currentFallbackReason
                )
                try Task.checkCancellation()
                gate.finish(with: .success(payload))
            } catch {
                gate.finish(with: .failure(error))
            }
        }

        let watchdogTask = Task<Void, Never> {
            do {
                try await Task.sleep(for: timeoutDuration + Self.hardDeadlineGrace)
                guard !Task.isCancelled else { return }
                gate.finish(with: .failure(RuntimeError.timedOut(after: timeoutDuration)))
                workerTask.cancel()
                triggerBackgroundTerminate()
            } catch {}
        }

        defer {
            watchdogTask.cancel()
            workerTask.cancel()
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
            }
        } onCancel: {
            gate.finish(with: .failure(CancellationError()))
            watchdogTask.cancel()
            workerTask.cancel()
            triggerBackgroundTerminate()
        }
    }

    private static func collectExecutionOutput(
        execution: any RunningExecution,
        context: ToolInvocationContext,
        dialectCheck: ShellDialectCheckResult,
        bashFallbackFailureReason: String?
    ) async throws -> ToolOutputPayload {
        var stdoutDecoder = IncrementalUTF8Decoder()
        var stderrDecoder = IncrementalUTF8Decoder()
        var stdoutProgressBuffer = ""
        var stderrProgressBuffer = ""
        var stdoutText = ""
        var stderrText = ""
        var stdoutCapturedBytes = 0
        var stderrCapturedBytes = 0
        var stdoutCapped = false
        var stderrCapped = false
        var exitCode: Int32 = 0
        var exitSignal: Int32?

        func flushProgressLines(buffer: inout String, force: Bool, stream: ExecStream) async {
            guard !buffer.isEmpty else { return }
            let emitText: String
            if force || buffer.utf8.count >= 4096 {
                emitText = buffer
                buffer.removeAll(keepingCapacity: true)
            } else if let lastNewline = buffer.lastIndex(of: "\n") {
                let splitEnd = buffer.index(after: lastNewline)
                emitText = String(buffer[..<splitEnd])
                buffer.removeSubrange(..<splitEnd)
            } else {
                return
            }
            let scrubbed = context.redactor?.redact(emitText) ?? emitText
            switch stream {
            case .stdout:
                await context.emitProgress(.stdoutChunk(callID: context.callID, text: scrubbed))
            case .stderr:
                await context.emitProgress(.stderrChunk(callID: context.callID, text: scrubbed))
            }
        }

        for try await event in execution.events {
            switch event {
            case .output(let stream, let data):
                switch stream {
                case .stdout:
                    let chunk = stdoutDecoder.decode(data)
                    if !chunk.isEmpty {
                        stdoutProgressBuffer.append(chunk)
                        await flushProgressLines(buffer: &stdoutProgressBuffer, force: false, stream: .stdout)
                        if !stdoutCapped {
                            let nextBytes = stdoutCapturedBytes + chunk.utf8.count
                            if nextBytes <= Self.maxInMemoryCaptureBytes {
                                stdoutText.append(chunk)
                                stdoutCapturedBytes = nextBytes
                            } else {
                                stdoutCapped = true
                            }
                        }
                    }
                case .stderr:
                    let chunk = stderrDecoder.decode(data)
                    if !chunk.isEmpty {
                        stderrProgressBuffer.append(chunk)
                        await flushProgressLines(buffer: &stderrProgressBuffer, force: false, stream: .stderr)
                        if !stderrCapped {
                            let nextBytes = stderrCapturedBytes + chunk.utf8.count
                            if nextBytes <= Self.maxInMemoryCaptureBytes {
                                stderrText.append(chunk)
                                stderrCapturedBytes = nextBytes
                            } else {
                                stderrCapped = true
                            }
                        }
                    }
                }
            case .exited(let code, let signal):
                exitCode = code
                exitSignal = signal
            }
        }

        let tailOut = stdoutDecoder.finish()
        if !tailOut.isEmpty {
            stdoutProgressBuffer.append(tailOut)
            if !stdoutCapped { stdoutText.append(tailOut) }
        }
        await flushProgressLines(buffer: &stdoutProgressBuffer, force: true, stream: .stdout)

        let tailErr = stderrDecoder.finish()
        if !tailErr.isEmpty {
            stderrProgressBuffer.append(tailErr)
            if !stderrCapped { stderrText.append(tailErr) }
        }
        await flushProgressLines(buffer: &stderrProgressBuffer, force: true, stream: .stderr)

        if stdoutCapped {
            stdoutText.append("\n[stdout truncated at \(Self.maxInMemoryCaptureBytes)-byte capture cap]")
        }
        if stderrCapped {
            stderrText.append("\n[stderr truncated at \(Self.maxInMemoryCaptureBytes)-byte capture cap]")
        }

        var parts: [String] = []
        if let exitSignal {
            parts.append("Exit code: \(exitCode) (terminated by signal \(exitSignal))")
        } else {
            parts.append("Exit code: \(exitCode)")
        }
        if !stdoutText.isEmpty {
            parts.append("STDOUT:\n\(stdoutText)")
        }
        if !stderrText.isEmpty {
            parts.append("STDERR:\n\(stderrText)")
        }

        if let reason = bashFallbackFailureReason,
           let reminder = dialectCheck.formatFallbackReminder(installFailure: reason) {
            parts.append(reminder)
        }

        let isError = (exitCode != 0 || exitSignal != nil)
        let errorCode: String? = if exitSignal != nil {
            "process_signaled"
        } else if exitCode != 0 {
            "non_zero_exit"
        } else {
            nil
        }

        return ToolOutputPayload(
            text: parts.joined(separator: "\n"),
            isError: isError,
            errorCode: errorCode
        )
    }
}

// MARK: - process_spawn

public struct ProcessSpawnTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let command: String
        let workingDirectory: String?
        let environment: [String: String]?
        let mergeStderr: Bool?
    }

    public let definition = ToolDefinition(
        name: "process_spawn",
        description: "Spawn a long-running background process inside the session runtime and return its opaque handle ID for incremental polling via process_poll.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "command": .object([
                    "type": .string("string"),
                    "description": .string("Shell command to run in the background."),
                ]),
                "workingDirectory": .object([
                    "type": .string("string"),
                    "description": .string("Optional guest working directory."),
                ]),
                "environment": .object([
                    "type": .string("object"),
                    "description": .string("Optional extra environment variables."),
                    "additionalProperties": .object(["type": .string("string")]),
                ]),
                "mergeStderr": .object([
                    "type": .string("boolean"),
                    "description": .string("Merge stderr into stdout (default true for combined log stream)."),
                ]),
            ],
            required: ["command"]
        ),
        concurrencyTrait: .exclusive,
        defaultRiskLevel: .high
    )

    private let dialectMiddleware: ShellDialectMiddleware
    private let bashProvisioner: OnDemandBashProvisioner

    public init(
        dialectMiddleware: ShellDialectMiddleware = ShellDialectMiddleware(),
        bashProvisioner: OnDemandBashProvisioner = OnDemandBashProvisioner()
    ) {
        self.dialectMiddleware = dialectMiddleware
        self.bashProvisioner = bashProvisioner
    }

    public func policySubject(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) throws -> PolicySubject {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        let cwd = args.workingDirectory ?? context.runtimeContext.workingDirectory
        return .shellCommand(
            toolName: definition.name,
            command: args.command,
            workingDirectory: cwd,
            workspaceRoot: context.workspaceRoot,
            homeDirectory: context.runtime.descriptor.homeDirectory
        )
    }

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        let trimmedCmd = args.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCmd.isEmpty else {
            throw ModelRecoverableError(code: "invalid_arguments", message: "command must not be empty.")
        }

        let mergedEnv = args.environment ?? [:]
        for (key, value) in mergedEnv {
            do {
                try POSIXEnvironmentValidator.validate(name: key, value: value)
            } catch {
                throw ModelRecoverableError(
                    code: "invalid_arguments",
                    message: error.localizedDescription
                )
            }
        }

        let effectiveCwd = args.workingDirectory ?? context.runtimeContext.workingDirectory
        let dialectCheck = dialectMiddleware.inspect(
            command: args.command,
            for: context.runtime.descriptor
        )
        var shellExecutable = "/bin/sh"
        if !dialectCheck.isCompatible && !dialectCheck.hasHardLimitViolation {
            if case .available = await bashProvisioner.ensureBash(using: context.runtime, in: context.runtimeContext) {
                shellExecutable = "/bin/bash"
            }
        }
        let request = ExecRequest(
            executable: shellExecutable,
            arguments: ["-c", args.command],
            workingDirectory: effectiveCwd,
            environment: mergedEnv,
            timeout: nil,
            mergeStderr: args.mergeStderr ?? true
        )

        let summary = try await context.processRegistry.spawn(
            request: request,
            commandSummary: args.command,
            in: context.runtimeContext,
            runtime: context.runtime,
            redactor: context.redactor
        )

        return ToolOutputPayload(
            text: """
            Spawned background process:
            handleID: \(summary.handle.id.uuidString.lowercased())
            runtimeID: \(summary.handle.runtimeID.rawValue)
            workingDirectory: \(summary.workingDirectory)
            status: running
            """,
            metadata: ["handleID": summary.handle.id.uuidString.lowercased()]
        )
    }
}

// MARK: - process_poll

public struct ProcessPollTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let handleID: String
        let cursor: Int?
        let maxBytes: Int?
    }

    public let definition = ToolDefinition(
        name: "process_poll",
        description: "Poll a background process for incremental log output starting at a byte cursor and inspect its execution status.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "handleID": .object([
                    "type": .string("string"),
                    "description": .string("Opaque process handle UUID returned by process_spawn."),
                ]),
                "cursor": .object([
                    "type": .string("integer"),
                    "description": .string("Byte cursor returned by the previous poll (default 0)."),
                    "minimum": .integer(0),
                ]),
                "maxBytes": .object([
                    "type": .string("integer"),
                    "description": .string("Maximum UTF-8 bytes to read in this poll (default 16384)."),
                    "minimum": .integer(1),
                    "maximum": .integer(262_144),
                ]),
            ],
            required: ["handleID"]
        ),
        concurrencyTrait: .readOnly,
        defaultRiskLevel: .low
    )

    private let dialectMiddleware: ShellDialectMiddleware
    private let bashProvisioner: OnDemandBashProvisioner

    public init(
        dialectMiddleware: ShellDialectMiddleware = ShellDialectMiddleware(),
        bashProvisioner: OnDemandBashProvisioner = OnDemandBashProvisioner()
    ) {
        self.dialectMiddleware = dialectMiddleware
        self.bashProvisioner = bashProvisioner
    }

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        guard let uuid = UUID(uuidString: args.handleID) else {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "Invalid handleID '\(args.handleID)': expected a UUID string."
            )
        }
        let cursor = args.cursor ?? 0
        let maxBytes = args.maxBytes ?? 16_384
        guard maxBytes >= 1 && maxBytes <= 262_144 else {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "maxBytes (\(maxBytes)) must be between 1 and 262144."
            )
        }

        let pollResult = try await context.processRegistry.poll(
            handleID: uuid,
            sessionID: context.sessionID,
            cursor: cursor,
            maxBytes: maxBytes
        )

        let statusLine: String = switch pollResult.status {
        case .running:
            "running"
        case .exited(let code, let signal):
            if let signal {
                "exited (code=\(code), signal=\(signal))"
            } else {
                "exited (code=\(code))"
            }
        case .failed(let reason):
            "failed (\(reason))"
        }

        var header: [String] = [
            "handleID: \(uuid.uuidString.lowercased())",
            "status: \(statusLine)",
            "nextCursor: \(pollResult.nextCursor)",
            "hasMore: \(pollResult.hasMore)",
        ]
        if pollResult.droppedBytes > 0 {
            header.append("droppedBytes: \(pollResult.droppedBytes)")
        }

        if pollResult.output.isEmpty {
            header.append("output: <no new output>")
        } else {
            header.append("output:\n\(pollResult.output)")
        }

        return ToolOutputPayload(
            text: header.joined(separator: "\n"),
            metadata: [
                "handleID": uuid.uuidString.lowercased(),
                "nextCursor": String(pollResult.nextCursor),
            ]
        )
    }
}

// MARK: - process_kill

public struct ProcessKillTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let handleID: String
        let signal: String?
        let graceSeconds: Double?
    }

    public let definition = ToolDefinition(
        name: "process_kill",
        description: "Terminate or send a POSIX signal (SIGTERM, SIGKILL, SIGINT) to a background process owned by the active session.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "handleID": .object([
                    "type": .string("string"),
                    "description": .string("Opaque process handle UUID returned by process_spawn."),
                ]),
                "signal": .object([
                    "type": .string("string"),
                    "description": .string("Optional POSIX signal: SIGTERM (default), SIGKILL, or SIGINT."),
                    "enum": .array([.string("SIGTERM"), .string("SIGKILL"), .string("SIGINT")]),
                ]),
                "graceSeconds": .object([
                    "type": .string("number"),
                    "description": .string("Graceful shutdown window before SIGKILL escalation when using SIGTERM (0.05 to 30, default 2.0)."),
                ]),
            ],
            required: ["handleID"]
        ),
        concurrencyTrait: .exclusive,
        defaultRiskLevel: .medium
    )

    private let dialectMiddleware: ShellDialectMiddleware
    private let bashProvisioner: OnDemandBashProvisioner

    public init(
        dialectMiddleware: ShellDialectMiddleware = ShellDialectMiddleware(),
        bashProvisioner: OnDemandBashProvisioner = OnDemandBashProvisioner()
    ) {
        self.dialectMiddleware = dialectMiddleware
        self.bashProvisioner = bashProvisioner
    }

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        guard let uuid = UUID(uuidString: args.handleID) else {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "Invalid handleID '\(args.handleID)': expected a UUID string."
            )
        }

        let posixSignal: POSIXSignal?
        if let rawSig = args.signal {
            switch rawSig.uppercased() {
            case "SIGTERM": posixSignal = .sigterm
            case "SIGKILL": posixSignal = .sigkill
            case "SIGINT": posixSignal = .sigint
            default:
                throw ModelRecoverableError(
                    code: "invalid_arguments",
                    message: "Unsupported signal '\(rawSig)'. Allowed signals: SIGTERM, SIGKILL, SIGINT."
                )
            }
        } else {
            posixSignal = nil
        }

        let graceSec = args.graceSeconds ?? 2.0
        guard graceSec >= 0.05 && graceSec <= 30.0 else {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "graceSeconds (\(graceSec)) must be between 0.05 and 30.0."
            )
        }

        let summary = try await context.processRegistry.kill(
            handleID: uuid,
            sessionID: context.sessionID,
            signal: posixSignal,
            gracePeriod: .milliseconds(Int64(graceSec * 1_000))
        )

        let statusDesc: String = switch summary.status {
        case .running: "running"
        case .exited(let code, let sig):
            sig.map { "exited (code=\(code), signal=\($0))" } ?? "exited (code=\(code))"
        case .failed(let reason): "failed (\(reason))"
        }

        return ToolOutputPayload(
            text: "Signaled background process \(uuid.uuidString.lowercased()); current status: \(statusDesc)."
        )
    }
}
