import Foundation

// MARK: - Identifiers & Session Context

/// Strongly-typed session identifier used across all runtime and agent boundaries.
public struct SessionID: Sendable, Hashable, Codable, CustomStringConvertible {
    public let rawValue: UUID

    public init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public init?(uuidString: String) {
        guard let uuid = UUID(uuidString: uuidString) else {
            return nil
        }
        self.rawValue = uuid
    }

    public var uuidString: String { rawValue.uuidString.lowercased() }
    public var description: String { uuidString }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let uuid = UUID(uuidString: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid SessionID UUID string: \(raw)"
            )
        }
        self.rawValue = uuid
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(uuidString)
    }
}

/// Stable identifier of a runtime backend (e.g. `"microterm-wasm"`, `"ssh:<uuid>"`, `"mock-local"`).
public struct RuntimeID: Sendable, Hashable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
    /// Built-in local Linux runtime (`microterm-wasm`, Debian 13).
    public static let localMicroterm: RuntimeID = "microterm-wasm"
    /// Canonical default local Linux runtime identifier.
    public static let defaultLocal: RuntimeID = .localMicroterm
    /// Legacy local runtime identifier persisted by pre-2.0 installations (`"ish-arm64"`),
    /// kept strictly for seamless read/routing migration onto `.localMicroterm`.
    public static let legacyLocalISH: RuntimeID = "ish-arm64"

    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public static func ssh(hostID: UUID) -> RuntimeID {
        RuntimeID("ssh:\(hostID.uuidString.lowercased())")
    }

    public var isRemoteSSH: Bool {
        rawValue.hasPrefix("ssh:")
    }

    public var sshHostID: UUID? {
        guard isRemoteSSH else { return nil }
        return UUID(uuidString: String(rawValue.dropFirst(4)))
    }

    /// Positive allowlist check for built-in local Linux runtime identifiers.
    /// Includes `legacyLocalISH` so pre-2.0 SQLite sessions route transparently onto `.localMicroterm`.
    /// Never uses negation (`!isRemoteSSH`) so malformed or unknown runtime IDs cannot silently route to local execution.
    public var isBuiltInLocal: Bool {
        self == .localMicroterm || self == .legacyLocalISH
    }

    /// Normalizes legacy local runtime identifiers (`"ish-arm64"`) onto `.defaultLocal`.
    /// Remote SSH and custom runtime identifiers are returned unchanged.
    public var canonicalizedForLocalMigration: RuntimeID {
        self == .legacyLocalISH ? .defaultLocal : self
    }

    /// Positive route classification separating known local runtimes, valid SSH hosts, and unsupported/malformed IDs.
    public func route(additionalLocalIDs: Set<RuntimeID> = []) -> RuntimeRoute {
        if isRemoteSSH {
            if let hostID = sshHostID {
                return .ssh(hostID)
            }
            return .unsupported(self)
        }
        if isBuiltInLocal || additionalLocalIDs.contains(self) {
            return .local
        }
        return .unsupported(self)
    }

    public var description: String { rawValue }
}

/// Positive, fail-closed routing classification for a `RuntimeID`.
public enum RuntimeRoute: Sendable, Equatable, Hashable {
    case local
    case ssh(UUID)
    case unsupported(RuntimeID)
}

/// Explicit cause explaining why a runtime transitioned out of `.ready`, preventing unintended auto-resurrection.
public enum RuntimeStopReason: String, Sendable, Codable, Equatable, Hashable {
    case userRequested = "user_requested"
    case switching
    case reset
    case webContentTerminated = "web_content_terminated"
    case transportFailed = "transport_failed"
    case memoryPressure = "memory_pressure"
}

/// Identifies where a runtime backend executes.
public enum RuntimeLocality: Sendable, Codable, Equatable, Hashable {
    case localSandbox
    case remoteSSH(hostLabel: String)

    public var isRemote: Bool {
        if case .remoteSSH = self { return true }
        return false
    }
}

/// Per-session managed artifact directories inside the target runtime's POSIX tree.
public struct SessionStoragePaths: Sendable, Codable, Equatable, Hashable {
    public let offloadsDirectory: String
    public let attachmentsDirectory: String

    public init(offloadsDirectory: String, attachmentsDirectory: String) {
        self.offloadsDirectory = GuestPathResolver.normalizeLexicalAbsolutePath(offloadsDirectory)
        self.attachmentsDirectory = GuestPathResolver.normalizeLexicalAbsolutePath(attachmentsDirectory)
    }

    public static func localDefault(for sessionID: SessionID) -> SessionStoragePaths {
        SessionStoragePaths(
            offloadsDirectory: "\(WorkspaceStorageLayout.offloadsGuestRoot)/\(sessionID.uuidString)",
            attachmentsDirectory: "\(WorkspaceStorageLayout.attachmentsGuestRoot)/\(sessionID.uuidString)"
        )
    }

    public func offloadPath(filename: String) -> String {
        "\(offloadsDirectory)/\(filename)"
    }

    public func attachmentPath(filename: String) -> String {
        "\(attachmentsDirectory)/\(filename)"
    }
}

/// Declares the ownership model binding a session to its workspace filesystem.
///
/// Invariants:
/// - `.isolated(ownerSessionID:)` represents a local-only per-session isolated directory at
///   `/var/harness/chats/<ownerSessionID>`. Top-level isolated sessions have
///   `ownerSessionID == sessionID`; subagent child sessions inherit the parent's
///   `ownerSessionID` so policy guardrails grant access to the parent's folder while
///   deleting a child session never removes the parent's directory.
/// - `.shared(workspaceID:)` binds to a shared persistent workspace (local `/workspaces/<name>`
///   or remote SSH `"ssh:<uuid>"`), or `nil` for ad-hoc paths.
public enum SessionWorkspaceBinding: Sendable, Codable, Equatable, Hashable {
    case isolated(ownerSessionID: SessionID)
    case shared(workspaceID: String?)

    public var isIsolated: Bool {
        if case .isolated = self { return true }
        return false
    }

    public var isolatedOwnerSessionID: SessionID? {
        if case .isolated(let ownerID) = self { return ownerID }
        return nil
    }

    public var sharedWorkspaceID: String? {
        if case .shared(let workspaceID) = self { return workspaceID }
        return nil
    }

    /// True iff `sessionID` directly owns (and is responsible for deleting/promoting) an isolated directory.
    public func ownsIsolatedDirectory(for sessionID: SessionID) -> Bool {
        isolatedOwnerSessionID == sessionID
    }
}

/// Pure business-semantic session execution context.
/// Never carries backend-specific handles (such as C-hook tokens, POSIX PIDs, or runtime-internal slots).
public struct RuntimeSessionContext: Sendable, Hashable, Codable {
    public static let defaultWorkingDirectory = WorkspaceStorageLayout.workspacesGuestRoot

    public let sessionID: SessionID
    public let workingDirectory: String

    public init(
        sessionID: SessionID,
        workingDirectory: String = RuntimeSessionContext.defaultWorkingDirectory
    ) {
        self.sessionID = sessionID
        self.workingDirectory = workingDirectory
    }

    public func withWorkingDirectory(_ workingDirectory: String) -> RuntimeSessionContext {
        RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDirectory)
    }
}

/// Opaque cross-runtime process handle immune to POSIX PID reuse and PID-less sandbox backends.
public struct ExecutionHandle: Sendable, Hashable, Codable {
    public let id: UUID
    public let runtimeID: RuntimeID
    public let sessionID: SessionID

    public init(id: UUID = UUID(), runtimeID: RuntimeID, sessionID: SessionID) {
        self.id = id
        self.runtimeID = runtimeID
        self.sessionID = sessionID
    }
}

// MARK: - Runtime Metadata & Capabilities

public enum ShellDialect: String, Sendable, Codable, Hashable {
    case busyboxAsh
    case posixSh
    case bash
    case zsh
}

public struct RuntimeCapabilities: OptionSet, Sendable, Codable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let interactivePTY      = RuntimeCapabilities(rawValue: 1 << 0)
    public static let backgroundProcesses = RuntimeCapabilities(rawValue: 1 << 1)
    public static let bindMount           = RuntimeCapabilities(rawValue: 1 << 2)
    public static let nativeOffload       = RuntimeCapabilities(rawValue: 1 << 3)
    public static let snapshot            = RuntimeCapabilities(rawValue: 1 << 4)
    public static let portForwarding      = RuntimeCapabilities(rawValue: 1 << 5)
    public static let remoteContentSearch = RuntimeCapabilities(rawValue: 1 << 6)
}

public struct RuntimeDescriptor: Sendable, Codable, Equatable, Hashable {
    public let id: RuntimeID
    public let displayName: String
    public let architecture: String
    public let osSummary: String
    public let shellDialect: ShellDialect
    public let capabilities: RuntimeCapabilities
    public let locality: RuntimeLocality
    public let homeDirectory: String

    public init(
        id: RuntimeID,
        displayName: String,
        architecture: String,
        osSummary: String,
        shellDialect: ShellDialect,
        capabilities: RuntimeCapabilities,
        locality: RuntimeLocality = .localSandbox,
        homeDirectory: String = "/root"
    ) {
        self.id = id
        self.displayName = displayName
        self.architecture = architecture
        self.osSummary = osSummary
        self.shellDialect = shellDialect
        self.capabilities = capabilities
        self.locality = locality
        self.homeDirectory = GuestPathResolver.normalizeLexicalAbsolutePath(homeDirectory)
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, architecture, osSummary, shellDialect, capabilities, locality, homeDirectory
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(RuntimeID.self, forKey: .id)
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.architecture = try container.decode(String.self, forKey: .architecture)
        self.osSummary = try container.decode(String.self, forKey: .osSummary)
        self.shellDialect = try container.decode(ShellDialect.self, forKey: .shellDialect)
        self.capabilities = try container.decode(RuntimeCapabilities.self, forKey: .capabilities)
        self.locality = try container.decodeIfPresent(RuntimeLocality.self, forKey: .locality) ?? .localSandbox
        let rawHome = try container.decodeIfPresent(String.self, forKey: .homeDirectory) ?? "/root"
        self.homeDirectory = GuestPathResolver.normalizeLexicalAbsolutePath(rawHome)
    }
}

// MARK: - Lifecycle & Resource Pressure

public enum RuntimeState: Sendable, Equatable, Hashable {
    case uninitialized
    case preparing(progress: Double?)
    case booting
    case ready
    case suspended
    case shuttingDown
    case stopped
    case failed(String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

public enum MemoryUrgency: Int, Sendable, Codable, Comparable, Hashable {
    case normal = 0
    case elevated = 1
    case critical = 2
    case emergency = 3

    public static func < (lhs: MemoryUrgency, rhs: MemoryUrgency) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// MARK: - Process Execution Types

public enum POSIXSignal: Int32, Sendable, Codable, Hashable {
    case sighup   = 1
    case sigint   = 2
    case sigquit  = 3
    case sigkill  = 9
    case sigterm  = 15
    case sigcont  = 18
    case sigstop  = 19
    case sigwinch = 28
}

/// Controls how standard input (fd 0) is wired for a spawned execution.
public enum ExecStdinMode: String, Sendable, Codable, Hashable {
    /// Non-interactive execution: fd 0 is bound to `/dev/null` (immediate EOF); `sendStdin` throws `.stdinClosed`.
    case null
    /// Interactive/protocol pipe: caller may stream bytes via `sendStdin` and signal EOF via `closeStdin`.
    case pipe
}

public struct ExecRequest: Sendable, Equatable, Hashable {
    public let executable: String
    public let arguments: [String]
    public let workingDirectory: String?
    public let environment: [String: String]
    public let timeout: Duration?
    public let mergeStderr: Bool
    public let stdinMode: ExecStdinMode

    public init(
        executable: String,
        arguments: [String] = [],
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        timeout: Duration? = nil,
        mergeStderr: Bool = false,
        stdinMode: ExecStdinMode = .null
    ) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.timeout = timeout
        self.mergeStderr = mergeStderr
        self.stdinMode = stdinMode
    }

    public static func shell(
        _ command: String,
        shellPath: String = "/bin/sh",
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        timeout: Duration? = nil,
        mergeStderr: Bool = false,
        stdinMode: ExecStdinMode = .null
    ) -> ExecRequest {
        ExecRequest(
            executable: shellPath,
            arguments: ["-c", command],
            workingDirectory: workingDirectory,
            environment: environment,
            timeout: timeout,
            mergeStderr: mergeStderr,
            stdinMode: stdinMode
        )
    }
}

public enum ExecStream: String, Sendable, Codable, Hashable {
    case stdout
    case stderr
}

public enum ExecEvent: Sendable, Equatable, Hashable {
    case output(stream: ExecStream, data: Data)
    case exited(exitCode: Int32, signal: Int32?)
}

// MARK: - File System Metadata

public enum FileEntryKind: String, Sendable, Codable, Hashable {
    case regularFile
    case directory
    case symbolicLink
    case other
}

public struct FileStat: Sendable, Codable, Equatable, Hashable {
    public let kind: FileEntryKind
    public let size: UInt64
    public let modifiedAt: Date?
    public let permissions: UInt16

    public init(
        kind: FileEntryKind,
        size: UInt64,
        modifiedAt: Date?,
        permissions: UInt16
    ) {
        self.kind = kind
        self.size = size
        self.modifiedAt = modifiedAt
        self.permissions = permissions
    }
}

public struct FileEntry: Sendable, Codable, Equatable, Hashable {
    public let name: String
    public let guestPath: String
    public let stat: FileStat

    public init(name: String, guestPath: String, stat: FileStat) {
        self.name = name
        self.guestPath = guestPath
        self.stat = stat
    }
}

// MARK: - Errors

public enum RuntimeError: Error, Sendable, Equatable, LocalizedError {
    case notReady(currentState: RuntimeState)
    case bootFailed(reason: String)
    case spawnFailed(reason: String)
    case invalidWorkingDirectory(path: String)
    case processNotRunning
    case stdinClosed
    case timedOut(after: Duration)
    case cancelled
    case unsupportedCapability(String)
    case pathEscapeDenied(path: String, reason: String)
    case fileNotFound(path: String)
    case isDirectory(path: String)
    case notDirectory(path: String)
    case ioFailure(operation: String, path: String?, reason: String)
    case hostKeyMismatch(host: String, expectedFingerprint: String, actualFingerprint: String)
    case authenticationFailed(reason: String)
    case connectionLost(reason: String)
    case internalError(String)

    public var errorDescription: String? {
        switch self {
        case .notReady(let state):
            return "Runtime is not ready (current state: \(state))."
        case .bootFailed(let reason):
            return "Runtime boot failed: \(reason)"
        case .spawnFailed(let reason):
            return "Process spawn failed: \(reason)"
        case .invalidWorkingDirectory(let path):
            return "Invalid working directory: \(path)"
        case .processNotRunning:
            return "Target process is no longer running."
        case .stdinClosed:
            return "Process standard input is closed."
        case .timedOut(let duration):
            return "Execution timed out after \(duration)."
        case .cancelled:
            return "Execution was cancelled."
        case .unsupportedCapability(let name):
            return "Runtime does not support capability: \(name)"
        case .pathEscapeDenied(let path, let reason):
            return "Path access denied for '\(path)': \(reason)"
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .isDirectory(let path):
            return "Expected file but found directory: \(path)"
        case .notDirectory(let path):
            return "Expected directory but found non-directory: \(path)"
        case .ioFailure(let op, let path, let reason):
            if let path {
                return "I/O failure during \(op) at '\(path)': \(reason)"
            }
            return "I/O failure during \(op): \(reason)"
        case .hostKeyMismatch(let host, let expected, let actual):
            return "SSH host key changed for '\(host)' (expected \(expected), received \(actual)). Reset the trusted host key in SSH Host settings if this change was intentional."
        case .authenticationFailed(let reason):
            return "SSH authentication failed: \(reason)"
        case .connectionLost(let reason):
            return "Remote runtime connection lost: \(reason)"
        case .internalError(let message):
            return "Runtime internal error: \(message)"
        }
    }
}
