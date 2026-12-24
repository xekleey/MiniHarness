import Foundation
import MiniRuntimeSPI

/// Cross-backend contract verification suite shared by `InMemoryMockRuntime` and production `ExecutionRuntime` backends.
public enum RuntimeContractTestSuite {
    public struct Failure: Error, Sendable, CustomStringConvertible {
        public let check: String
        public let detail: String

        public init(check: String, detail: String) {
            self.check = check
            self.detail = detail
        }

        public var description: String {
            "Contract check '\(check)' failed: \(detail)"
        }
    }

    public static func verifyAll(runtime: any ExecutionRuntime) async throws {
        try await verifyMulticastStateSubscription(runtime: runtime)
        try await verifyStreamingStdoutAndStderr(runtime: runtime)
        try await verifyIncrementalUTF8Streaming(runtime: runtime)
        try await verifyNullStdinImmediateEOF(runtime: runtime)
        try await verifyTimeoutAndTermination(runtime: runtime)
        try await verifyTimeoutThrowsTimedOut(runtime: runtime)
        try await verifySymlinkEscapeDenied(runtime: runtime)
        try await verifyMultiWorkspaceAndFullSystemAccess(runtime: runtime)
    }

    /// 1. Two independent subscribers receive state snapshots and transitions without competing.
    public static func verifyMulticastStateSubscription(runtime: any ExecutionRuntime) async throws {
        let streamA = runtime.subscribeState()
        let streamB = runtime.subscribeState()

        var iterA = streamA.makeAsyncIterator()
        var iterB = streamB.makeAsyncIterator()

        guard let initialA = await iterA.next(), let initialB = await iterB.next() else {
            throw Failure(check: "multicastState", detail: "Subscribers did not receive initial state snapshot.")
        }
        if initialA != initialB {
            throw Failure(check: "multicastState", detail: "Divergent initial states: \(initialA) vs \(initialB)")
        }

        if !initialA.isReady {
            try await runtime.boot()
        }

        let current = await runtime.currentState
        guard current.isReady else {
            throw Failure(check: "multicastState", detail: "Runtime did not reach .ready after boot() (got \(current)).")
        }
    }

    /// 2. Basic shell command produces stdout and exit code 0 cleanly.
    public static func verifyStreamingStdoutAndStderr(runtime: any ExecutionRuntime) async throws {
        let session = RuntimeSessionContext(sessionID: SessionID())
        defer { Task { await runtime.releaseSession(session.sessionID) } }

        let exec = try await runtime.spawn(
            .shell("echo hello-stdout && echo hello-stderr >&2"),
            in: session
        )

        var stdout = Data()
        var stderr = Data()
        var exitCode: Int32?

        for try await event in exec.events {
            switch event {
            case .output(.stdout, let data):
                stdout.append(data)
            case .output(.stderr, let data):
                stderr.append(data)
            case .exited(let code, _):
                exitCode = code
            }
        }

        let outStr = String(decoding: stdout, as: UTF8.self)
        let errStr = String(decoding: stderr, as: UTF8.self)
        guard exitCode == 0 else {
            throw Failure(check: "streamingStdoutStderr", detail: "Expected exit code 0, got \(String(describing: exitCode))")
        }
        guard outStr.contains("hello-stdout") else {
            throw Failure(check: "streamingStdoutStderr", detail: "Expected stdout to contain 'hello-stdout', got '\(outStr)'")
        }
        guard errStr.contains("hello-stderr") else {
            throw Failure(check: "streamingStdoutStderr", detail: "Expected stderr to contain 'hello-stderr', got '\(errStr)'")
        }
    }

    /// 3. Multi-byte UTF-8 (Chinese + emoji) survives streaming without replacement corruption.
    public static func verifyIncrementalUTF8Streaming(runtime: any ExecutionRuntime) async throws {
        let session = RuntimeSessionContext(sessionID: SessionID())
        defer { Task { await runtime.releaseSession(session.sessionID) } }

        let expected = "你好MiniHarness🚀测试"
        let exec = try await runtime.spawn(.shell("printf '\(expected)'"), in: session)

        var decoder = IncrementalUTF8Decoder()
        var decoded = ""
        var exitCode: Int32?

        for try await event in exec.events {
            switch event {
            case .output(.stdout, let data):
                // Feed byte-by-byte through IncrementalUTF8Decoder to stress boundary handling.
                for byte in data {
                    decoded.append(decoder.decode([byte]))
                }
            case .output(.stderr, _):
                break
            case .exited(let code, _):
                exitCode = code
            }
        }
        decoded.append(decoder.finish())

        guard exitCode == 0 else {
            throw Failure(check: "incrementalUTF8", detail: "Expected exit 0, got \(String(describing: exitCode))")
        }
        guard decoded == expected else {
            throw Failure(check: "incrementalUTF8", detail: "Expected '\(expected)', got '\(decoded)'")
        }
    }

    /// 4. Long-running command is cleanly terminated on timeout/terminate without hanging.
    public static func verifyTimeoutAndTermination(runtime: any ExecutionRuntime) async throws {
        let session = RuntimeSessionContext(sessionID: SessionID())
        defer { Task { await runtime.releaseSession(session.sessionID) } }

        let exec = try await runtime.spawn(.shell("sleep 30"), in: session)
        let start = ContinuousClock.now

        let terminator = Task {
            try? await Task.sleep(for: .milliseconds(120))
            await exec.terminate(gracePeriod: .milliseconds(100))
        }

        var sawExit = false
        for try await event in exec.events {
            if case .exited = event {
                sawExit = true
            }
        }
        await terminator.value
        let elapsed = ContinuousClock.now - start

        guard sawExit else {
            throw Failure(check: "timeoutTermination", detail: "Terminated process never emitted .exited event.")
        }
        guard elapsed < .seconds(5) else {
            throw Failure(check: "timeoutTermination", detail: "Termination took too long: \(elapsed)")
        }
    }

    /// 4a. Default `.null` stdin mode immediately yields EOF for stdin readers and rejects `sendStdin`.
    public static func verifyNullStdinImmediateEOF(runtime: any ExecutionRuntime) async throws {
        let session = RuntimeSessionContext(sessionID: SessionID())
        defer { Task { await runtime.releaseSession(session.sessionID) } }

        let start = ContinuousClock.now
        let exec = try await runtime.spawn(.shell("cat", timeout: .seconds(5), stdinMode: .null), in: session)

        do {
            try await exec.sendStdin(Data("should-fail\n".utf8))
            throw Failure(check: "nullStdin", detail: "Expected sendStdin to throw .stdinClosed under stdinMode == .null.")
        } catch let err as RuntimeError {
            guard case .stdinClosed = err else {
                throw Failure(check: "nullStdin", detail: "Expected .stdinClosed, got \(err)")
            }
        }

        var exitCode: Int32?
        for try await event in exec.events {
            if case .exited(let code, _) = event {
                exitCode = code
            }
        }
        let elapsed = ContinuousClock.now - start

        guard exitCode == 0 else {
            throw Failure(check: "nullStdin", detail: "Expected exit 0 from `cat` with null stdin, got \(String(describing: exitCode))")
        }
        guard elapsed < .seconds(3) else {
            throw Failure(check: "nullStdin", detail: "`cat` with null stdin took too long: \(elapsed)")
        }
    }

    /// 4b. Timeout deterministically fails the event stream with `RuntimeError.timedOut`.
    public static func verifyTimeoutThrowsTimedOut(runtime: any ExecutionRuntime) async throws {
        let session = RuntimeSessionContext(sessionID: SessionID())
        defer { Task { await runtime.releaseSession(session.sessionID) } }

        let start = ContinuousClock.now
        let exec = try await runtime.spawn(.shell("sleep 10", timeout: .milliseconds(250)), in: session)

        var sawTimedOut = false
        do {
            for try await _ in exec.events {}
        } catch let err as RuntimeError {
            if case .timedOut = err {
                sawTimedOut = true
            } else {
                throw Failure(check: "timeoutThrowsTimedOut", detail: "Expected .timedOut, got \(err)")
            }
        }
        let elapsed = ContinuousClock.now - start

        guard sawTimedOut else {
            throw Failure(check: "timeoutThrowsTimedOut", detail: "Expected RuntimeError.timedOut, stream ended cleanly.")
        }
        guard elapsed < .seconds(3) else {
            throw Failure(check: "timeoutThrowsTimedOut", detail: "Timed out execution took too long to finish: \(elapsed)")
        }
    }

    /// 4c. Real POSIX runtime check: detached background child holding stdout/stderr must not hang command exit.
    public static func verifyDetachedChildDoesNotHangExecution(runtime: any ExecutionRuntime) async throws {
        let session = RuntimeSessionContext(sessionID: SessionID())
        defer { Task { await runtime.releaseSession(session.sessionID) } }

        let start = ContinuousClock.now
        let exec = try await runtime.spawn(
            .shell("(sleep 10 &) ; echo detached-ok", timeout: .seconds(8)),
            in: session
        )

        var stdout = Data()
        var exitCode: Int32?
        for try await event in exec.events {
            switch event {
            case .output(.stdout, let data):
                stdout.append(data)
            case .output(.stderr, _):
                break
            case .exited(let code, _):
                exitCode = code
            }
        }
        let elapsed = ContinuousClock.now - start
        let text = String(decoding: stdout, as: UTF8.self)

        guard exitCode == 0 else {
            throw Failure(check: "detachedChild", detail: "Expected exit 0, got \(String(describing: exitCode))")
        }
        guard text.contains("detached-ok") else {
            throw Failure(check: "detachedChild", detail: "Expected stdout 'detached-ok', got '\(text)'")
        }
        guard elapsed < .seconds(3) else {
            throw Failure(check: "detachedChild", detail: "Command with detached child hung for \(elapsed)")
        }
    }

    /// 5. Symlink pointing outside host mount root is rejected by `SessionFileSystem` to protect iOS container boundaries.
    public static func verifySymlinkEscapeDenied(runtime: any ExecutionRuntime) async throws {
        let session = RuntimeSessionContext(sessionID: SessionID())
        defer { Task { await runtime.releaseSession(session.sessionID) } }

        let fs = runtime.fileSystem(for: session)
        guard let workspaceHostURL = try fs.resolveHostURL(for: WorkspaceStorageLayout.workspacesGuestRoot) else {
            throw Failure(check: "symlinkEscape", detail: "Expected host-mounted URL for workspaces root.")
        }
        try FileManager.default.createDirectory(at: workspaceHostURL, withIntermediateDirectories: true)
        let escapeLinkURL = workspaceHostURL.appendingPathComponent("escape_host_etc_link")

        try? FileManager.default.removeItem(at: escapeLinkURL)
        defer { try? FileManager.default.removeItem(at: escapeLinkURL) }
        try FileManager.default.createSymbolicLink(atPath: escapeLinkURL.path, withDestinationPath: "/etc")

        do {
            _ = try await fs.readFile(at: "\(WorkspaceStorageLayout.workspacesGuestRoot)/escape_host_etc_link/hosts")
            throw Failure(check: "symlinkEscape", detail: "Expected host symlink escape read to fail, but it succeeded.")
        } catch let error as RuntimeError {
            guard case .pathEscapeDenied = error else {
                throw Failure(check: "symlinkEscape", detail: "Expected .pathEscapeDenied, got \(error)")
            }
        }
    }

    /// 6. Workspaces are real directories under `/workspaces`:
    ///    - Sessions bound to distinct directories operate independently on relative paths
    ///    - Sessions bound to the same directory share files immediately
    ///    - A session can read/write across workspaces and into Linux system paths (e.g. `/tmp`).
    public static func verifyMultiWorkspaceAndFullSystemAccess(runtime: any ExecutionRuntime) async throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let dirA = "/workspaces/contract-a-\(suffix)"
        let dirB = "/workspaces/contract-b-\(suffix)"
        let sessionA = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: dirA)
        let sessionB = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: dirB)
        let sessionA2 = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: dirA)

        let fsA = runtime.fileSystem(for: sessionA)
        let fsB = runtime.fileSystem(for: sessionB)
        let fsA2 = runtime.fileSystem(for: sessionA2)

        try await fsA.createDirectory(at: dirA, withIntermediateDirectories: true)
        try await fsB.createDirectory(at: dirB, withIntermediateDirectories: true)

        defer {
            Task {
                try? await fsA.removeItem(at: dirA)
                try? await fsB.removeItem(at: dirB)
                try? await fsA.removeItem(at: "/tmp/contract-\(suffix).txt")
                await runtime.releaseSession(sessionA.sessionID)
                await runtime.releaseSession(sessionB.sessionID)
                await runtime.releaseSession(sessionA2.sessionID)
            }
        }

        async let runA: String = {
            let exec = try await runtime.spawn(.shell("echo alpha > note.txt && cat note.txt"), in: sessionA)
            return try await collectStdout(exec)
        }()
        async let runB: String = {
            let exec = try await runtime.spawn(.shell("echo beta > note.txt && cat note.txt"), in: sessionB)
            return try await collectStdout(exec)
        }()

        let (outA, outB) = try await (runA, runB)
        guard outA.trimmingCharacters(in: .whitespacesAndNewlines) == "alpha",
              outB.trimmingCharacters(in: .whitespacesAndNewlines) == "beta" else {
            throw Failure(check: "multiWorkspace", detail: "Unexpected relative outputs: A='\(outA)', B='\(outB)'")
        }

        // Shared workspace visibility between two chats bound to `dirA`.
        let sharedRead = try await fsA2.readFile(at: "note.txt")
        guard String(decoding: sharedRead, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "alpha" else {
            throw Failure(check: "multiWorkspace", detail: "Second chat bound to dirA did not see dirA/note.txt.")
        }

        // Cross-workspace write & read from sessionA into dirB.
        try await fsA.writeFile(Data("from-a\n".utf8), at: "../contract-b-\(suffix)/cross.txt")
        let crossRead = try await fsB.readFile(at: "cross.txt")
        guard String(decoding: crossRead, as: UTF8.self) == "from-a\n" else {
            throw Failure(check: "multiWorkspace", detail: "Cross-workspace write from dirA to dirB failed.")
        }

        // System path (`/tmp`) read & write coherence between FileSystem and shell.
        let tmpPath = "/tmp/contract-\(suffix).txt"
        try await fsA.writeFile(Data("sys-ok\n".utf8), at: tmpPath)
        let catTmp = try await runtime.spawn(.shell("cat \(tmpPath)"), in: sessionA)
        let tmpOut = try await collectStdout(catTmp)
        guard tmpOut.trimmingCharacters(in: .whitespacesAndNewlines) == "sys-ok" else {
            throw Failure(check: "multiWorkspace", detail: "Shell did not observe /tmp write (got '\(tmpOut)').")
        }
    }

    private static func collectStdout(_ execution: any RunningExecution) async throws -> String {
        var data = Data()
        for try await event in execution.events {
            if case .output(.stdout, let chunk) = event {
                data.append(chunk)
            }
        }
        return String(decoding: data, as: UTF8.self)
    }
}
