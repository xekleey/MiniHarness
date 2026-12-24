import Foundation

// MARK: - Mandatory Core Protocols (3 Primitives)

/// Core runtime contract implemented by every pluggable terminal/sandbox backend.
public protocol ExecutionRuntime: Sendable {
    var descriptor: RuntimeDescriptor { get }
    var currentState: RuntimeState { get async }

    /// Multicast state subscription factory.
    /// Every call returns an independent stream that yields the current state followed by all updates.
    func subscribeState() -> AsyncStream<RuntimeState>

    func prepare() async throws
    func boot() async throws
    func suspend() async
    func resume() async throws
    func shutdown() async
    func reclaimMemory(urgency: MemoryUrgency) async

    /// Stateless streaming command execution with explicit cwd/env to avoid prompt scraping.
    func spawn(
        _ request: ExecRequest,
        in context: RuntimeSessionContext
    ) async throws -> any RunningExecution

    /// File system view scoped to the given `RuntimeSessionContext` (using `context.workingDirectory`
    /// as the base for relative paths while allowing full access across workspaces and the Linux tree).
    func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem

    /// Releases backend-internal session state and reclaims leftover background processes.
    func releaseSession(_ sessionID: SessionID) async

    /// Returns managed per-session storage directories (offloads & attachments) inside this runtime's POSIX tree.
    func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths
}

/// Handle representing a single spawned command or background process execution.
public protocol RunningExecution: Sendable {
    var handle: ExecutionHandle { get }
    var events: AsyncThrowingStream<ExecEvent, Error> { get }

    func sendStdin(_ data: Data) async throws
    func closeStdin() async
    func terminate(gracePeriod: Duration) async
    func signal(_ signal: POSIXSignal) async throws
}

/// Unified runtime file system operating on standard POSIX paths (with relative paths resolved
/// against `context.workingDirectory`) across mounted workspaces and the guest Linux filesystem.
public protocol SessionFileSystem: Sendable {
    var runtimeID: RuntimeID { get }
    var context: RuntimeSessionContext { get }

    func canonicalGuestPath(for path: String) throws -> String
    func readFile(at path: String) async throws -> Data
    func writeFile(_ data: Data, at path: String, createIntermediateDirectories: Bool) async throws
    func removeItem(at path: String) async throws
    func createDirectory(at path: String, withIntermediateDirectories: Bool) async throws
    func listDirectory(at path: String) async throws -> [FileEntry]
    func stat(at path: String) async throws -> FileStat
    func stat(at path: String, followLinks: Bool) async throws -> FileStat
    func exists(at path: String) async -> Bool
    func moveItem(from sourcePath: String, to destinationPath: String) async throws
    /// Returns the host-side `URL` when `path` resides inside a host-mounted directory (e.g. `/workspaces`
    /// or `/var/harness`), or `nil` when it resides inside a guest virtual filesystem or remote host.
    func resolveHostURL(for path: String) throws -> URL?
}

public extension SessionFileSystem {
    func writeFile(_ data: Data, at path: String) async throws {
        try await writeFile(data, at: path, createIntermediateDirectories: true)
    }

    func createDirectory(at path: String) async throws {
        try await createDirectory(at: path, withIntermediateDirectories: true)
    }
}

// MARK: - Optional Capability Protocols

public struct PTYSize: Sendable, Equatable, Hashable, Codable {
    public let columns: UInt16
    public let rows: UInt16

    public init(columns: UInt16, rows: UInt16) {
        self.columns = max(1, columns)
        self.rows = max(1, rows)
    }
}

public protocol PTYSession: Sendable {
    var id: UUID { get }
    var sessionID: SessionID { get }
    var outputStream: AsyncThrowingStream<Data, Error> { get }

    func write(_ data: Data) async throws
    func resize(to size: PTYSize) async throws
    func close() async
}

public protocol InteractiveTerminalRuntime: ExecutionRuntime {
    func openPTY(
        in context: RuntimeSessionContext,
        size: PTYSize,
        command: [String]?,
        environment: [String: String]
    ) async throws -> any PTYSession
}

public struct BindMountSpec: Sendable, Equatable, Hashable, Codable {
    public let guestPath: String
    public let hostURL: URL
    public let readOnly: Bool

    public init(guestPath: String, hostURL: URL, readOnly: Bool) {
        self.guestPath = guestPath
        self.hostURL = hostURL
        self.readOnly = readOnly
    }
}

// MARK: - Optional Instance Lifecycle Reporting

/// Describes an unexpected (non-user-initiated) loss of a runtime's backing guest instance,
/// e.g. a WebKit WebContent process killed by Jetsam or a dropped guest transport.
public struct RuntimeTerminationRecord: Sendable, Equatable, Hashable, Codable {
    /// Monotonically increasing per runtime adapter; lets observers detect terminations they have not seen yet.
    public let sequence: UInt64
    public let stopReason: RuntimeStopReason
    /// Human-readable cause reported by the backend.
    public let detail: String
    /// Human-readable description of which guest state was lost and which survived.
    public let lostState: String
    public let occurredAt: Date

    public init(
        sequence: UInt64,
        stopReason: RuntimeStopReason,
        detail: String,
        lostState: String,
        occurredAt: Date = Date()
    ) {
        self.sequence = sequence
        self.stopReason = stopReason
        self.detail = detail
        self.lostState = lostState
        self.occurredAt = occurredAt
    }
}

/// Optional capability for runtimes whose guest instance can be lost and transparently re-created.
///
/// Recovery is the backend's responsibility; reporting the loss lets the agent layer tell the model that
/// in-memory guest state (processes, shells, tmpfs) is gone instead of silently continuing on a fresh guest.
public protocol RuntimeInstanceLifecycleReporting: ExecutionRuntime {
    /// Most recent unexpected termination since the adapter was created, or `nil` if none occurred.
    var lastUnexpectedTermination: RuntimeTerminationRecord? { get async }
}

public protocol MountableRuntime: ExecutionRuntime {
    func mount(_ spec: BindMountSpec) async throws
    func unmount(guestPath: String) async throws
}

public struct NativeOffloadRequest: Sendable, Equatable, Codable {
    public let command: String
    public let arguments: [String]
    public let workingDirectory: String
    public let sessionID: SessionID

    public init(
        command: String,
        arguments: [String],
        workingDirectory: String,
        sessionID: SessionID
    ) {
        self.command = command
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.sessionID = sessionID
    }
}

public struct NativeOffloadResponse: Sendable, Equatable, Codable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data = Data(), stderr: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public typealias NativeOffloadHandler = @Sendable (NativeOffloadRequest) async throws -> NativeOffloadResponse

public protocol NativeOffloadCapable: ExecutionRuntime {
    func registerOffload(
        guestPath: String,
        handler: @escaping NativeOffloadHandler
    ) async throws
    func unregisterOffload(guestPath: String) async
}

public struct RuntimeSnapshotInfo: Sendable, Equatable, Hashable, Codable {
    public let id: String
    public let createdAt: Date
    public let summary: String

    public init(id: String, createdAt: Date, summary: String) {
        self.id = id
        self.createdAt = createdAt
        self.summary = summary
    }
}

public protocol SnapshotableRuntime: ExecutionRuntime {
    func resetSystemEnvironmentPreservingUserData() async throws
    func currentSnapshotInfo() async -> RuntimeSnapshotInfo?
}

public struct PortForwardHandle: Sendable, Equatable, Hashable, Codable {
    public let id: UUID
    public let guestPort: UInt16
    public let localPort: UInt16

    public init(id: UUID = UUID(), guestPort: UInt16, localPort: UInt16) {
        self.id = id
        self.guestPort = guestPort
        self.localPort = localPort
    }
}

public protocol PortForwardCapable: ExecutionRuntime {
    func forwardPort(guestPort: UInt16) async throws -> PortForwardHandle
    func stopForwarding(_ handle: PortForwardHandle) async
    func activePortForwards() async -> [PortForwardHandle]
}

// MARK: - Optional Remote Content Search Capability

public struct ContentSearchQuery: Sendable, Equatable, Hashable {
    public let pattern: String
    public let rootPath: String
    public let isRegex: Bool
    public let caseSensitive: Bool
    public let maxMatches: Int
    public let maxFileBytes: Int

    public init(
        pattern: String,
        rootPath: String,
        isRegex: Bool = false,
        caseSensitive: Bool = true,
        maxMatches: Int = 100,
        maxFileBytes: Int = 1_048_576
    ) {
        self.pattern = pattern
        self.rootPath = rootPath
        self.isRegex = isRegex
        self.caseSensitive = caseSensitive
        self.maxMatches = maxMatches
        self.maxFileBytes = maxFileBytes
    }
}

public struct ContentSearchMatch: Sendable, Equatable, Hashable {
    public let path: String
    public let lineNumber: Int
    public let lineText: String

    public init(path: String, lineNumber: Int, lineText: String) {
        self.path = path
        self.lineNumber = lineNumber
        self.lineText = lineText
    }
}

public struct ContentSearchResult: Sendable, Equatable, Hashable {
    public let matches: [ContentSearchMatch]
    public let scannedFiles: Int?
    public let truncated: Bool

    public init(
        matches: [ContentSearchMatch],
        scannedFiles: Int? = nil,
        truncated: Bool = false
    ) {
        self.matches = matches
        self.scannedFiles = scannedFiles
        self.truncated = truncated
    }
}

public protocol ContentSearchableRuntime: ExecutionRuntime {
    func searchContent(
        _ query: ContentSearchQuery,
        in context: RuntimeSessionContext
    ) async throws -> ContentSearchResult
}
