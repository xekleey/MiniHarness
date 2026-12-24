import Foundation
import MiniRuntimeSPI
import os

// MARK: - SSHRuntimeAdapter (ExecutionRuntime + InteractiveTerminalRuntime + PortForwardCapable + ContentSearchableRuntime)

/// Thin, multiplexed remote SSH backend implementing `MiniRuntimeSPI`.
/// One `SSHRuntimeAdapter` owns one `SSHConnectionManager` per `SSHHostProfile`; all workspaces,
/// agent turns (Built-in & Direct ACP), terminals, SFTP file browsers, and port forwards on that
/// host share the same TCP/SSHv2 connection.
actor SSHRuntimeAdapter: ExecutionRuntime, InteractiveTerminalRuntime, PortForwardCapable, ContentSearchableRuntime, RuntimeNetworkSyncCapable {
    private struct ProbeMetadata: Sendable {
        var descriptor: RuntimeDescriptor
        var remoteCacheRoot: String
        var hasRipgrep: Bool
    }

    nonisolated let hostID: SSHHostID
    private let configStore: SSHConfigStore
    private let connectionManager: SSHConnectionManager
    private let portForwarder: SSHPortForwarder
    private nonisolated let broadcaster = StateBroadcaster<RuntimeState>(initialState: .uninitialized)
    private nonisolated let metadataLock: OSAllocatedUnfairLock<ProbeMetadata>

    private var bootGeneration: UInt64 = 0
    private var inFlightBootTask: (token: UUID, task: Task<Void, Error>)?
    private var keepAliveTask: Task<Void, Never>?
    private var activeExecutions: [ExecutionHandle: SSHCommandExecution] = [:]
    private var activePTYs: [UUID: (sessionID: SessionID, pty: SSHPTYSession)] = [:]

    init(
        profile: SSHHostProfile,
        configStore: SSHConfigStore,
        tailscaleService: TailscaleService? = nil
    ) {
        self.hostID = profile.id
        self.configStore = configStore
        let manager = SSHConnectionManager(
            hostID: profile.id,
            configStore: configStore,
            tailscaleService: tailscaleService
        )
        self.connectionManager = manager
        self.portForwarder = SSHPortForwarder(connectionManager: manager)

        let initialDescriptor = RuntimeDescriptor(
            id: profile.runtimeID,
            displayName: profile.displayName,
            architecture: "remote",
            osSummary: "SSH (\(profile.endpointLabel))",
            shellDialect: .posixSh,
            capabilities: [.interactivePTY, .backgroundProcesses, .portForwarding, .remoteContentSearch],
            locality: .remoteSSH(hostLabel: profile.endpointLabel),
            homeDirectory: "/tmp"
        )
        let defaultCache = profile.remoteCacheBasePath ?? "/tmp/miniharness"
        self.metadataLock = OSAllocatedUnfairLock(
            initialState: ProbeMetadata(
                descriptor: initialDescriptor,
                remoteCacheRoot: defaultCache,
                hasRipgrep: false
            )
        )
    }

    nonisolated var descriptor: RuntimeDescriptor {
        metadataLock.withLock { $0.descriptor }
    }

    var currentState: RuntimeState {
        broadcaster.currentState
    }

    nonisolated func subscribeState() -> AsyncStream<RuntimeState> {
        broadcaster.subscribe()
    }

    func activePortForwards() async -> [PortForwardHandle] {
        await portForwarder.listActiveForwards()
    }

    // MARK: - Lifecycle (Single-Flight Boot & Honest Disconnect)

    func prepare() async throws {
        // SSH backends require no offline local preparation.
    }

    func boot() async throws {
        if await connectionManager.isConnected, broadcaster.currentState.isReady {
            return
        }
        if let existing = inFlightBootTask {
            return try await existing.task.value
        }

        let token = UUID()
        let generation = bootGeneration &+ 1
        bootGeneration = generation

        let task = Task<Void, Error> { [weak self] in
            guard let self else {
                throw RuntimeError.connectionLost(reason: "SSHRuntimeAdapter deallocated.")
            }
            try await self.performBoot(generation: generation)
        }
        inFlightBootTask = (token, task)
        defer {
            if inFlightBootTask?.token == token {
                inFlightBootTask = nil
            }
        }
        try await task.value
    }

    func suspend() async {
        // Pause periodic keepalive while iOS suspends the app; foreground resume runs an immediate liveness probe.
        keepAliveTask?.cancel()
        keepAliveTask = nil
    }

    func resume() async throws {
        guard broadcaster.currentState.isReady else { return }
        let alive = await connectionManager.probeLiveness(timeout: .seconds(5))
        if alive {
            startKeepAliveLoop()
        } else {
            await handleDisconnect(reason: "SSH connection was closed while app was in background.")
        }
    }

    func shutdown() async {
        bootGeneration &+= 1
        keepAliveTask?.cancel()
        keepAliveTask = nil
        inFlightBootTask?.task.cancel()
        inFlightBootTask = nil
        broadcaster.send(.shuttingDown)

        let execs = Array(activeExecutions.values)
        activeExecutions.removeAll()
        for exec in execs {
            await exec.terminate(gracePeriod: .milliseconds(150))
        }

        let ptys = Array(activePTYs.values.map(\.pty))
        activePTYs.removeAll()
        for pty in ptys {
            await pty.close()
        }

        await portForwarder.stopAll()
        await connectionManager.disconnect()
        broadcaster.send(.stopped)
    }

    func reclaimMemory(urgency: MemoryUrgency) async {
        // Remote SSH host holds no local VM/JIT memory footprint.
    }

    // MARK: - ExecutionRuntime Primitives

    func spawn(
        _ request: ExecRequest,
        in context: RuntimeSessionContext
    ) async throws -> any RunningExecution {
        if !(await connectionManager.isConnected) || !broadcaster.currentState.isReady {
            try await boot()
        }
        let homeDir = metadataLock.withLock { $0.descriptor.homeDirectory }
        let execution = try await SSHCommandExecution.launch(
            request: request,
            context: context,
            runtimeID: descriptor.id,
            homeDirectory: homeDir,
            connectionManager: connectionManager,
            onComplete: { [weak self] finishedHandle in
                Task { [weak self] in
                    await self?.removeExecution(finishedHandle)
                }
            }
        )
        activeExecutions[execution.handle] = execution
        return execution
    }

    private func removeExecution(_ handle: ExecutionHandle) {
        activeExecutions.removeValue(forKey: handle)
    }

    nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
        let meta = metadataLock.withLock { $0 }
        let lock = self.metadataLock
        return SSHSessionFileSystem(
            runtimeID: meta.descriptor.id,
            context: context,
            homeDirectory: meta.descriptor.homeDirectory,
            connectionManager: connectionManager,
            homeDirectoryProvider: { lock.withLock { $0.descriptor.homeDirectory } },
            ensureBooted: { [weak self] in
                guard let self else {
                    throw RuntimeError.connectionLost(reason: "SSHRuntimeAdapter deallocated.")
                }
                try await self.boot()
            }
        )
    }

    func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
        let root = metadataLock.withLock { $0.remoteCacheRoot }
        return SessionStoragePaths(
            offloadsDirectory: "\(root)/offloads/\(sessionID.uuidString)",
            attachmentsDirectory: "\(root)/attachments/\(sessionID.uuidString)"
        )
    }

    func releaseSession(_ sessionID: SessionID) async {
        let matchingExecs = activeExecutions.values.filter { $0.handle.sessionID == sessionID }
        for exec in matchingExecs {
            activeExecutions.removeValue(forKey: exec.handle)
            await exec.terminate(gracePeriod: .milliseconds(150))
        }

        let matchingPTYIDs = activePTYs.compactMap { id, entry in
            entry.sessionID == sessionID ? id : nil
        }
        for id in matchingPTYIDs {
            if let entry = activePTYs.removeValue(forKey: id) {
                await entry.pty.close()
            }
        }

        if await connectionManager.isConnected {
            let paths = await sessionStoragePaths(for: sessionID)
            let fs = fileSystem(for: RuntimeSessionContext(sessionID: sessionID, workingDirectory: "/"))
            try? await fs.removeItem(at: paths.offloadsDirectory)
            try? await fs.removeItem(at: paths.attachmentsDirectory)
        }
    }

    // MARK: - InteractiveTerminalRuntime

    func openPTY(
        in context: RuntimeSessionContext,
        size: PTYSize,
        command: [String]?,
        environment: [String: String]
    ) async throws -> any PTYSession {
        if !(await connectionManager.isConnected) || !broadcaster.currentState.isReady {
            try await boot()
        }
        let homeDir = metadataLock.withLock { $0.descriptor.homeDirectory }
        let pty = try await SSHPTYSession.open(
            in: context,
            size: size,
            command: command,
            environment: environment,
            homeDirectory: homeDir,
            connectionManager: connectionManager,
            onClosed: { [weak self] closedID in
                Task { [weak self] in
                    await self?.removePTY(closedID)
                }
            }
        )
        activePTYs[pty.id] = (context.sessionID, pty)
        return pty
    }

    private func removePTY(_ id: UUID) {
        activePTYs.removeValue(forKey: id)
    }

    // MARK: - PortForwardCapable

    func forwardPort(guestPort: UInt16) async throws -> PortForwardHandle {
        if !(await connectionManager.isConnected) || !broadcaster.currentState.isReady {
            try await boot()
        }
        return try await portForwarder.forwardPort(guestPort: guestPort)
    }

    func stopForwarding(_ handle: PortForwardHandle) async {
        await portForwarder.stopForwarding(handle)
    }

    // MARK: - ContentSearchableRuntime (Remote rg / grep Acceleration)

    func searchContent(
        _ query: ContentSearchQuery,
        in context: RuntimeSessionContext
    ) async throws -> ContentSearchResult {
        if !(await connectionManager.isConnected) || !broadcaster.currentState.isReady {
            try await boot()
        }
        let meta = metadataLock.withLock { $0 }
        let expandedRoot = SSHCommandExecution.expandTilde(query.rootPath, homeDirectory: meta.descriptor.homeDirectory)
        let quotedRoot = SSHPOSIXShell.quote(expandedRoot)
        let quotedPattern = SSHPOSIXShell.quote(query.pattern)
        let clampedMaxMatches = max(1, query.maxMatches)
        let clampedMaxBytes = max(1, query.maxFileBytes)

        let shellCmd: String
        if meta.hasRipgrep {
            var flags = ["--no-heading", "--line-number", "--with-filename", "--color", "never"]
            if !query.isRegex { flags.append("--fixed-strings") }
            if !query.caseSensitive { flags.append("--ignore-case") }
            flags.append("--max-filesize")
            flags.append("\(clampedMaxBytes)")
            shellCmd = "rg \(flags.joined(separator: " ")) -- \(quotedPattern) \(quotedRoot)"
        } else {
            // Portable POSIX/BusyBox flags without GNU-only `--exclude-dir`.
            var flags = ["-rnI"]
            if !query.isRegex { flags.append("-F") }
            if !query.caseSensitive { flags.append("-i") }
            shellCmd = "grep \(flags.joined(separator: " ")) -- \(quotedPattern) \(quotedRoot)"
        }

        let execReq = ExecRequest.shell(shellCmd, workingDirectory: context.workingDirectory, timeout: .seconds(30))
        let running = try await spawn(execReq, in: context)
        var outData = Data()
        var errData = Data()
        var exitCode: Int32 = 0
        for try await event in running.events {
            switch event {
            case .output(.stdout, let chunk):
                outData.append(chunk)
            case .output(.stderr, let chunk):
                errData.append(chunk)
            case .exited(let code, _):
                exitCode = code
            }
        }

        // Standard grep/rg exit codes: 0 = match found, 1 = no match, >= 2 = actual error.
        if exitCode >= 2 && outData.isEmpty {
            let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RuntimeError.ioFailure(
                operation: "searchContent",
                path: expandedRoot,
                reason: errText.isEmpty ? "Remote search failed with exit code \(exitCode)." : errText
            )
        }

        let text = String(decoding: outData, as: UTF8.self)
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: true)

        var matches: [ContentSearchMatch] = []
        matches.reserveCapacity(min(rawLines.count, clampedMaxMatches))
        var truncated = false
        for rawLine in rawLines {
            if matches.count >= clampedMaxMatches {
                truncated = true
                break
            }
            if let parsed = Self.parseSearchLine(String(rawLine)) {
                if !meta.hasRipgrep && parsed.path.contains("/.git/") {
                    continue
                }
                matches.append(parsed)
            }
        }

        return ContentSearchResult(matches: matches, scannedFiles: nil, truncated: truncated)
    }

    /// Parses `path:lineNumber:lineText` cleanly even when `path` itself contains `:` characters.
    internal static func parseSearchLine(_ line: String) -> ContentSearchMatch? {
        var searchIndex = line.startIndex
        while let colon1 = line[searchIndex...].firstIndex(of: ":") {
            let afterColon1 = line.index(after: colon1)
            guard let colon2 = line[afterColon1...].firstIndex(of: ":") else {
                return nil
            }
            let candidateNum = line[afterColon1..<colon2]
            if !candidateNum.isEmpty, candidateNum.allSatisfy(\.isNumber), let lineNumber = Int(candidateNum) {
                let path = String(line[..<colon1])
                let content = String(line[line.index(after: colon2)...])
                return ContentSearchMatch(path: path, lineNumber: lineNumber, lineText: content)
            }
            searchIndex = afterColon1
        }
        return nil
    }

    // MARK: - Private Boot, Probe & Real Keepalive

    private func performBoot(generation: UInt64) async throws {
        broadcaster.send(.booting)
        await connectionManager.setOnDisconnect { [weak self] reason in
            Task { [weak self] in
                await self?.handleDisconnect(reason: reason)
            }
        }

        do {
            _ = try await connectionManager.ensureConnected()
            try Task.checkCancellation()
            try await probeRemoteEnvironment()
            guard !Task.isCancelled, bootGeneration == generation else {
                throw CancellationError()
            }
            broadcaster.send(.ready)
            startKeepAliveLoop()
        } catch {
            // Disconnect half-booted transport on probe failure so no leaked socket remains.
            await connectionManager.disconnect()
            if bootGeneration == generation {
                if error is CancellationError {
                    broadcaster.send(.stopped)
                } else {
                    broadcaster.send(.failed(error.localizedDescription))
                }
            }
            throw error
        }
    }

    private func probeRemoteEnvironment() async throws {
        let profile = try await connectionManager.currentProfile()
        // Feed script via stdin to `/bin/sh -s` with explicit start/end delimiters so remote
        // login shells like `fish`/`csh` or noisy `.bashrc`/`.zshenv` banners cannot break parsing.
        let probeScript = """
        printf '__MH_PROBE_BEGIN__\\n'
        printf '%s\\n' "$(uname -m 2>/dev/null || echo unknown)"
        printf '%s\\n' "$(uname -s -r 2>/dev/null || echo POSIX)"
        printf '%s\\n' "${HOME:-/tmp}"
        printf '%s\\n' "$(basename "${SHELL:-/bin/sh}" 2>/dev/null || echo sh)"
        printf '%s\\n' "$(id -u 2>/dev/null || echo 0)"
        printf '%s\\n' "$(command -v rg 2>/dev/null || true)"
        printf '%s\\n' "${XDG_CACHE_HOME:-}"
        printf '__MH_PROBE_END__\\n'
        """

        let exec = try await SSHCommandExecution.launchRawCommand(
            "/bin/sh -s",
            sessionID: SessionID(),
            runtimeID: profile.runtimeID,
            mergeStderr: false,
            stdinMode: .pipe,
            timeout: .seconds(10),
            connectionManager: connectionManager
        )
        try await exec.sendStdin(Data((probeScript + "\n").utf8))
        await exec.closeStdin()

        var output = Data()
        for try await event in exec.events {
            if case .output(.stdout, let data) = event {
                output.append(data)
            }
        }

        let fullText = String(decoding: output, as: UTF8.self)
        let rawLines = fullText
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }

        let lines: [String]
        if let beginIdx = rawLines.firstIndex(of: "__MH_PROBE_BEGIN__"),
           let endIdx = rawLines[(beginIdx + 1)...].firstIndex(of: "__MH_PROBE_END__") {
            lines = Array(rawLines[(beginIdx + 1)..<endIdx])
        } else {
            lines = rawLines
        }

        let arch = lines.indices.contains(0) && !lines[0].isEmpty ? lines[0] : "unknown"
        let osSummary = lines.indices.contains(1) && !lines[1].isEmpty ? lines[1] : "Remote POSIX"
        let rawHome = lines.indices.contains(2) && !lines[2].isEmpty ? lines[2] : "/tmp"
        let homeDir = GuestPathResolver.normalizeLexicalAbsolutePath(rawHome)
        let shellName = lines.indices.contains(3) ? lines[3].lowercased() : "sh"
        let uid = lines.indices.contains(4) && !lines[4].isEmpty ? lines[4] : "0"
        let hasRG = lines.indices.contains(5) && !lines[5].isEmpty
        let xdgCache = lines.indices.contains(6) && !lines[6].isEmpty ? lines[6] : nil

        let dialect: ShellDialect
        switch shellName {
        case "bash": dialect = .bash
        case "zsh": dialect = .zsh
        case "ash": dialect = .busyboxAsh
        default: dialect = .posixSh
        }

        let cacheRoot: String
        if let override = profile.remoteCacheBasePath, !override.isEmpty {
            cacheRoot = GuestPathResolver.normalizeLexicalAbsolutePath(override)
        } else if let xdgCache {
            cacheRoot = GuestPathResolver.normalizeLexicalAbsolutePath("\(xdgCache)/miniharness")
        } else if homeDir != "/" && homeDir != "/tmp" {
            cacheRoot = GuestPathResolver.normalizeLexicalAbsolutePath("\(homeDir)/.cache/miniharness")
        } else {
            cacheRoot = "/tmp/miniharness-\(uid)"
        }

        let updatedDescriptor = RuntimeDescriptor(
            id: profile.runtimeID,
            displayName: profile.displayName,
            architecture: arch,
            osSummary: osSummary,
            shellDialect: dialect,
            capabilities: [.interactivePTY, .backgroundProcesses, .portForwarding, .remoteContentSearch],
            locality: .remoteSSH(hostLabel: profile.endpointLabel),
            homeDirectory: homeDir
        )

        metadataLock.withLock { meta in
            meta.descriptor = updatedDescriptor
            meta.remoteCacheRoot = cacheRoot
            meta.hasRipgrep = hasRG
        }
    }

    private func startKeepAliveLoop() {
        keepAliveTask?.cancel()
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = (try? await self.connectionManager.currentProfile().keepAliveIntervalSeconds) ?? 30
                try? await Task.sleep(for: .seconds(max(5, interval)))
                guard !Task.isCancelled else { return }
                let alive = await self.connectionManager.probeLiveness(timeout: .seconds(5))
                if !alive {
                    await self.handleDisconnect(reason: "SSH keepalive detected dropped connection.")
                    return
                }
            }
        }
    }

    private func handleDisconnect(reason: String?) async {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        await portForwarder.stopAll()
        if let reason, !reason.isEmpty {
            broadcaster.send(.failed(reason))
        } else {
            broadcaster.send(.stopped)
        }
    }

    // MARK: - RuntimeNetworkSyncCapable

    /// Called by `NetworkObserver` on Wi-Fi / Cellular path changes.
    /// Executes a real bounded round-trip liveness probe so half-open sockets are caught immediately.
    func syncNetworkConfiguration() async -> Result<Void, Error> {
        guard broadcaster.currentState.isReady else {
            return .success(())
        }
        let alive = await connectionManager.probeLiveness(timeout: .seconds(5))
        if !alive {
            await handleDisconnect(reason: "Network path changed and SSH connection lost.")
        }
        return .success(())
    }
}
