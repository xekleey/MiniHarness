import CryptoKit
import Foundation
import MiniRuntimeSPI
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - File Edit Guard Types & Errors

public enum FileEditGuardError: Error, Sendable, Equatable, LocalizedError {
    case readBeforeEditRequired(path: String)
    case staleFileConflict(
        path: String,
        expectedSHA256: String?,
        actualSHA256: String?,
        reason: String
    )
    case unsupportedFileKind(path: String)

    public var errorDescription: String? {
        switch self {
        case .readBeforeEditRequired(let path):
            return "Read-before-edit required for existing file '\(path)'. Read the file before modifying it."
        case .staleFileConflict(let path, let expected, let actual, let reason):
            return "Optimistic lock conflict for '\(path)': \(reason) (expected=\(expected ?? "none"), actual=\(actual ?? "none"))."
        case .unsupportedFileKind(let path):
            return "Unsupported file kind at '\(path)'; only regular files can be read or edited."
        }
    }
}

public enum EditLockMode: Sendable, Equatable {
    /// Strictly requires a prior recorded read snapshot of the file before mutation.
    case requirePriorRead
    /// Allows creating a brand-new file without a prior read, while requiring a prior read
    /// and matching snapshot if the file already exists on disk (or was previously read).
    case createNewOrMatchPriorRead
}

public struct FileReadSnapshot: Sendable, Codable, Equatable, Hashable {
    public let path: String
    public let existed: Bool
    public let contentSHA256: String?
    public let modifiedAtNanoseconds: Int64?
    public let size: UInt64?

    public init(
        path: String,
        existed: Bool,
        contentSHA256: String?,
        modifiedAtNanoseconds: Int64?,
        size: UInt64?
    ) {
        self.path = GuestPathResolver.normalizeLexicalAbsolutePath(path)
        self.existed = existed
        self.contentSHA256 = contentSHA256
        self.modifiedAtNanoseconds = modifiedAtNanoseconds
        self.size = size
    }
}

public struct FileWriteReceipt: Sendable, Equatable, Hashable {
    public let path: String
    public let created: Bool
    public let byteCount: Int
    public let contentSHA256: String

    public init(
        path: String,
        created: Bool,
        byteCount: Int,
        contentSHA256: String
    ) {
        self.path = path
        self.created = created
        self.byteCount = byteCount
        self.contentSHA256 = contentSHA256
    }
}

// MARK: - FileEditGuard

/// Pure in-memory Read-Before-Edit optimistic file lock guard for `fs_read`, `fs_write`, and `fs_edit`.
/// Prevents blind overwrites of unread files and detects external modifications between read and edit
/// without persisting disk blobs or checkpoint logs.
public actor FileEditGuard {
    public let layout: WorkspaceStorageLayout
    public let resolver: GuestPathResolver

    private struct LockKey: Hashable {
        let sessionID: SessionID
        let runtimeID: RuntimeID
        let canonicalPath: String
    }

    private struct DiskFileState {
        let existed: Bool
        let contentSHA256: String?
        let modifiedAtNanoseconds: Int64?
        let size: UInt64?
        let data: Data?
    }

    private var readSnapshots: [LockKey: FileReadSnapshot] = [:]

    public init(layout: WorkspaceStorageLayout) {
        self.layout = layout
        self.resolver = GuestPathResolver(layout: layout)
    }

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Read-Before-Edit Optimistic Locking

    /// Reads an existing file via `fileSystem` and records its optimistic lock snapshot in memory.
    public func readAndTrack(
        at path: String,
        in context: RuntimeSessionContext,
        fileSystem: (any SessionFileSystem)? = nil
    ) async throws -> (data: Data, snapshot: FileReadSnapshot) {
        let fs = fileSystem ?? MountedRuntimeFileSystem(context: context, layout: layout)
        let canonicalPath = try fs.canonicalGuestPath(for: path)
        let lockPath = (try? fs.resolveHostURL(for: canonicalPath)?.path) ?? canonicalPath
        let disk = try await inspectFileState(at: canonicalPath, fileSystem: fs)
        guard disk.existed, let data = disk.data else {
            throw RuntimeError.fileNotFound(path: path)
        }
        let snapshot = FileReadSnapshot(
            path: canonicalPath,
            existed: true,
            contentSHA256: disk.contentSHA256,
            modifiedAtNanoseconds: disk.modifiedAtNanoseconds,
            size: disk.size
        )
        storeSnapshot(
            snapshot,
            for: LockKey(sessionID: context.sessionID, runtimeID: fs.runtimeID, canonicalPath: lockPath)
        )
        return (data, snapshot)
    }

    /// Records the current state (existing or absent) of a path for optimistic lock validation.
    public func recordSnapshot(
        at path: String,
        in context: RuntimeSessionContext,
        fileSystem: (any SessionFileSystem)? = nil
    ) async throws -> FileReadSnapshot {
        let fs = fileSystem ?? MountedRuntimeFileSystem(context: context, layout: layout)
        let canonicalPath = try fs.canonicalGuestPath(for: path)
        let lockPath = (try? fs.resolveHostURL(for: canonicalPath)?.path) ?? canonicalPath
        let disk = try await inspectFileState(at: canonicalPath, fileSystem: fs)
        let snapshot = FileReadSnapshot(
            path: canonicalPath,
            existed: disk.existed,
            contentSHA256: disk.contentSHA256,
            modifiedAtNanoseconds: disk.modifiedAtNanoseconds,
            size: disk.size
        )
        storeSnapshot(
            snapshot,
            for: LockKey(sessionID: context.sessionID, runtimeID: fs.runtimeID, canonicalPath: lockPath)
        )
        return snapshot
    }

    /// Verifies the Read-Before-Edit optimistic lock for an existing file without updating the snapshot.
    public func readVerifiedForEdit(
        at path: String,
        in context: RuntimeSessionContext,
        fileSystem: (any SessionFileSystem)? = nil
    ) async throws -> Data {
        let fs = fileSystem ?? MountedRuntimeFileSystem(context: context, layout: layout)
        let canonicalPath = try fs.canonicalGuestPath(for: path)
        let lockPath = (try? fs.resolveHostURL(for: canonicalPath)?.path) ?? canonicalPath
        let current = try await inspectFileState(at: canonicalPath, fileSystem: fs)
        try verifyOptimisticLock(
            reportedPath: canonicalPath,
            lockPath: lockPath,
            current: current,
            sessionID: context.sessionID,
            runtimeID: fs.runtimeID,
            mode: .requirePriorRead
        )
        guard current.existed, let data = current.data else {
            throw RuntimeError.fileNotFound(path: path)
        }
        return data
    }

    /// Writes `newData` after enforcing optimistic lock checks and refreshes the in-memory snapshot.
    public func writeTracked(
        _ newData: Data,
        at path: String,
        in context: RuntimeSessionContext,
        fileSystem: (any SessionFileSystem)? = nil,
        lockMode: EditLockMode = .createNewOrMatchPriorRead,
        createIntermediateDirectories: Bool = true
    ) async throws -> FileWriteReceipt {
        let fs = fileSystem ?? MountedRuntimeFileSystem(context: context, layout: layout)
        let canonicalPath = try fs.canonicalGuestPath(for: path)
        let lockPath = (try? fs.resolveHostURL(for: canonicalPath)?.path) ?? canonicalPath
        let current = try await inspectFileState(at: canonicalPath, fileSystem: fs)
        try verifyOptimisticLock(
            reportedPath: canonicalPath,
            lockPath: lockPath,
            current: current,
            sessionID: context.sessionID,
            runtimeID: fs.runtimeID,
            mode: lockMode
        )

        let afterHash = Self.sha256Hex(newData)
        try await fs.writeFile(
            newData,
            at: canonicalPath,
            createIntermediateDirectories: createIntermediateDirectories
        )

        let updatedMtimeNs = try await inspectModifiedAtNanoseconds(at: canonicalPath, fileSystem: fs)
        let newSnapshot = FileReadSnapshot(
            path: canonicalPath,
            existed: true,
            contentSHA256: afterHash,
            modifiedAtNanoseconds: updatedMtimeNs,
            size: UInt64(newData.count)
        )
        storeSnapshot(
            newSnapshot,
            for: LockKey(sessionID: context.sessionID, runtimeID: fs.runtimeID, canonicalPath: lockPath)
        )

        return FileWriteReceipt(
            path: canonicalPath,
            created: !current.existed,
            byteCount: newData.count,
            contentSHA256: afterHash
        )
    }

    public func recordedSnapshot(
        for path: String,
        sessionID: SessionID,
        runtimeID: RuntimeID? = nil
    ) -> FileReadSnapshot? {
        let canonical = GuestPathResolver.normalizeLexicalAbsolutePath(path)
        let ctx = RuntimeSessionContext(sessionID: sessionID)
        let hostLockPath = (try? resolver.resolve(
            canonical,
            in: ctx,
            followFinalSymlink: true,
            ensureMountDirectory: false
        ).hostURL?.path) ?? canonical
        if let runtimeID {
            if let direct = readSnapshots[LockKey(sessionID: sessionID, runtimeID: runtimeID, canonicalPath: canonical)] {
                return direct
            }
            if hostLockPath != canonical {
                return readSnapshots[LockKey(sessionID: sessionID, runtimeID: runtimeID, canonicalPath: hostLockPath)]
            }
            return nil
        }
        return readSnapshots.first { key, _ in
            key.sessionID == sessionID && (key.canonicalPath == hostLockPath || key.canonicalPath == canonical)
        }?.value
    }

    public func clearTrackedSnapshots(for sessionID: SessionID) {
        readSnapshots = readSnapshots.filter { $0.key.sessionID != sessionID }
    }

    public func clearTrackedSnapshots(forRuntimeID runtimeID: RuntimeID) {
        readSnapshots = readSnapshots.filter { $0.key.runtimeID != runtimeID }
    }

    public func clearAllLocalSnapshots() {
        readSnapshots = readSnapshots.filter { $0.key.runtimeID.isRemoteSSH }
    }

    // MARK: - Internal Helpers

    private func verifyOptimisticLock(
        reportedPath: String,
        lockPath: String,
        current: DiskFileState,
        sessionID: SessionID,
        runtimeID: RuntimeID,
        mode: EditLockMode
    ) throws {
        let key = LockKey(sessionID: sessionID, runtimeID: runtimeID, canonicalPath: lockPath)
        guard let snapshot = readSnapshots[key] else {
            switch mode {
            case .requirePriorRead:
                throw FileEditGuardError.readBeforeEditRequired(path: reportedPath)
            case .createNewOrMatchPriorRead:
                if current.existed {
                    throw FileEditGuardError.readBeforeEditRequired(path: reportedPath)
                }
                return
            }
        }

        if current.existed != snapshot.existed {
            let reason = current.existed
                ? "File was created externally since last read."
                : "File was deleted externally since last read."
            throw FileEditGuardError.staleFileConflict(
                path: reportedPath,
                expectedSHA256: snapshot.contentSHA256,
                actualSHA256: current.contentSHA256,
                reason: reason
            )
        }

        if current.contentSHA256 != snapshot.contentSHA256 {
            throw FileEditGuardError.staleFileConflict(
                path: reportedPath,
                expectedSHA256: snapshot.contentSHA256,
                actualSHA256: current.contentSHA256,
                reason: "File contents changed externally since last read."
            )
        }

        if let snapMtime = snapshot.modifiedAtNanoseconds,
           let curMtime = current.modifiedAtNanoseconds,
           curMtime != snapMtime {
            throw FileEditGuardError.staleFileConflict(
                path: reportedPath,
                expectedSHA256: snapshot.contentSHA256,
                actualSHA256: current.contentSHA256,
                reason: "File modification timestamp changed externally since last read."
            )
        }
    }

    private static let maxTrackedSnapshotsPerSession = 512

    private func storeSnapshot(_ snapshot: FileReadSnapshot, for key: LockKey) {
        readSnapshots[key] = snapshot
        let sessionKeys = readSnapshots.keys.filter { $0.sessionID == key.sessionID }
        if sessionKeys.count > Self.maxTrackedSnapshotsPerSession {
            // Trim excess entries while keeping the newly written key.
            let excess = sessionKeys.count - Self.maxTrackedSnapshotsPerSession
            for candidate in sessionKeys where candidate != key {
                readSnapshots.removeValue(forKey: candidate)
                if readSnapshots.keys.filter({ $0.sessionID == key.sessionID }).count <= Self.maxTrackedSnapshotsPerSession {
                    break
                }
            }
            _ = excess
        }
    }

    private func inspectModifiedAtNanoseconds(
        at canonicalPath: String,
        fileSystem: any SessionFileSystem
    ) async throws -> Int64? {
        if let hostURL = try fileSystem.resolveHostURL(for: canonicalPath) {
            var sb = DarwinOrGlibcStat()
            guard stat(hostURL.path, &sb) == 0 else { return nil }
            #if canImport(Darwin)
            return Int64(sb.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(sb.st_mtimespec.tv_nsec)
            #else
            return Int64(sb.st_mtim.tv_sec) * 1_000_000_000 + Int64(sb.st_mtim.tv_nsec)
            #endif
        }
        let statInfo = try await fileSystem.stat(at: canonicalPath, followLinks: true)
        return statInfo.modifiedAt.map(Self.dateToNanoseconds)
    }

    private static func dateToNanoseconds(_ date: Date) -> Int64 {
        let interval = date.timeIntervalSince1970
        let wholeSeconds = Int64(floor(interval))
        let fracNanos = Int64(((interval - Double(wholeSeconds)) * 1_000_000_000).rounded())
        return wholeSeconds &* 1_000_000_000 &+ fracNanos
    }

    private func inspectFileState(
        at canonicalPath: String,
        fileSystem: any SessionFileSystem
    ) async throws -> DiskFileState {
        if let hostURL = try fileSystem.resolveHostURL(for: canonicalPath) {
            return try inspectHostFileState(at: hostURL, originalPath: canonicalPath)
        }

        let statInfo: FileStat
        do {
            statInfo = try await fileSystem.stat(at: canonicalPath, followLinks: true)
        } catch RuntimeError.fileNotFound {
            return DiskFileState(
                existed: false,
                contentSHA256: nil,
                modifiedAtNanoseconds: nil,
                size: nil,
                data: nil
            )
        }

        if statInfo.kind == .directory {
            throw RuntimeError.isDirectory(path: canonicalPath)
        }
        guard statInfo.kind == .regularFile else {
            throw FileEditGuardError.unsupportedFileKind(path: canonicalPath)
        }

        let data = try await fileSystem.readFile(at: canonicalPath)
        let hash = Self.sha256Hex(data)
        let mtimeNs = statInfo.modifiedAt.map(Self.dateToNanoseconds)
        return DiskFileState(
            existed: true,
            contentSHA256: hash,
            modifiedAtNanoseconds: mtimeNs,
            size: UInt64(data.count),
            data: data
        )
    }

    private func inspectHostFileState(at hostURL: URL, originalPath: String) throws -> DiskFileState {
        var sb = DarwinOrGlibcStat()
        guard lstat(hostURL.path, &sb) == 0 else {
            if errno == ENOENT {
                return DiskFileState(
                    existed: false,
                    contentSHA256: nil,
                    modifiedAtNanoseconds: nil,
                    size: nil,
                    data: nil
                )
            }
            throw RuntimeError.ioFailure(
                operation: "lstat",
                path: originalPath,
                reason: String(cString: strerror(errno))
            )
        }

        let mode = sb.st_mode & S_IFMT
        if mode == S_IFDIR {
            throw RuntimeError.isDirectory(path: originalPath)
        }
        guard mode == S_IFREG else {
            throw FileEditGuardError.unsupportedFileKind(path: originalPath)
        }

        #if canImport(Darwin)
        let mtimeNs = Int64(sb.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(sb.st_mtimespec.tv_nsec)
        #else
        let mtimeNs = Int64(sb.st_mtim.tv_sec) * 1_000_000_000 + Int64(sb.st_mtim.tv_nsec)
        #endif

        let data: Data
        do {
            data = try Data(contentsOf: hostURL)
        } catch {
            throw RuntimeError.ioFailure(operation: "readFile", path: originalPath, reason: error.localizedDescription)
        }
        let hash = Self.sha256Hex(data)
        return DiskFileState(
            existed: true,
            contentSHA256: hash,
            modifiedAtNanoseconds: mtimeNs,
            size: UInt64(data.count),
            data: data
        )
    }

    private typealias DarwinOrGlibcStat = stat
}
