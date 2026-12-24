import Darwin
import Foundation
import os

/// POSIX errno error returned by `MicrotermWasiFSHandler` for direct WASI preview1 mapping.
struct MicrotermWasiFSError: Error, Sendable, Equatable {
    let errnoCode: Int32
    let code: String
    let message: String

    init(errnoCode: Int32, code: String, message: String = "") {
        self.errnoCode = errnoCode
        self.code = code
        self.message = message.isEmpty ? code : message
    }

    static func fromErrno(_ err: Int32, operation: String) -> MicrotermWasiFSError {
        let name: String
        switch err {
        case EPERM: name = "EPERM"
        case ENOENT: name = "ENOENT"
        case EIO: name = "EIO"
        case EBADF: name = "EBADF"
        case EACCES: name = "EACCES"
        case EEXIST: name = "EEXIST"
        case EXDEV: name = "EXDEV"
        case ENOTDIR: name = "ENOTDIR"
        case EISDIR: name = "EISDIR"
        case EINVAL: name = "EINVAL"
        case EROFS: name = "EROFS"
        case ENOTEMPTY: name = "ENOTEMPTY"
        case ELOOP: name = "ELOOP"
        default: name = "EIO"
        }
        return MicrotermWasiFSError(errnoCode: err, code: name, message: "\(operation): \(String(cString: strerror(err)))")
    }
}

struct MicrotermWasiDirEntry: Codable, Sendable, Equatable {
    let name: String
    let filetype: UInt8 // WASI: 3=dir, 4=regular, 7=symlink
    let ino: UInt64
}

struct MicrotermWasiFilestat: Codable, Sendable, Equatable {
    let dev: UInt64
    let ino: UInt64
    let filetype: UInt8
    let nlink: UInt64
    let size: UInt64
    let atimNs: UInt64
    let mtimNs: UInt64
    let ctimNs: UInt64

    func asJSONDictionary() -> [String: Any] {
        [
            "dev": dev,
            "ino": ino,
            "filetype": Int(filetype),
            "nlink": nlink,
            "size": size,
            "atimNs": atimNs,
            "mtimNs": mtimNs,
            "ctimNs": ctimNs,
        ]
    }
}

/// Capability-Handle WASI preview1 filesystem handler dedicated to `RuntimeMicroterm`.
///
/// Security & concurrency invariants:
/// - Strongly-typed capability handles (`containerRoot`, `mountRoot`, `directory`, `file`),
///   each bound to `(generation, mountID, readOnly, hostFD)`.
/// - `containerRoot` (handle 1) is strictly read-only and exposes ONLY named mounts
///   (`workspaces`, `harness`); any mutation at root returns `EROFS`.
/// - Cross-mount `rename` or `link` unconditionally fails with `EXDEV`.
/// - Every traversal delegates to `HostPathSecurityPolicy` (`openat` + `O_NOFOLLOW`),
///   preventing symlink escapes outside the mount root.
/// - Revoking a `generation` immediately closes all open handles and causes stale handle
///   accesses to fail closed with `EBADF` (also invoked before checkpoint rewind).
final class MicrotermWasiFSHandler: @unchecked Sendable {
    static let containerRootHandleID: UInt32 = 1

    private enum HandleKind {
        case containerRoot
        case mountRoot(mountID: String, fd: Int32, readOnly: Bool)
        case directory(mountID: String, relativeComponents: [String], fd: Int32, readOnly: Bool)
        case file(mountID: String, fd: Int32, readOnly: Bool)

        var mountID: String? {
            switch self {
            case .containerRoot: return nil
            case .mountRoot(let id, _, _), .directory(let id, _, _, _), .file(let id, _, _): return id
            }
        }

        var fd: Int32? {
            switch self {
            case .containerRoot: return nil
            case .mountRoot(_, let fd, _), .directory(_, _, let fd, _), .file(_, let fd, _): return fd
            }
        }

        var readOnly: Bool {
            switch self {
            case .containerRoot: return true
            case .mountRoot(_, _, let ro), .directory(_, _, _, let ro), .file(_, _, let ro): return ro
            }
        }

        var isDirectoryLike: Bool {
            switch self {
            case .containerRoot, .mountRoot, .directory: return true
            case .file: return false
            }
        }
    }

    private struct MountRegistration {
        let name: String // e.g. "workspaces" or "harness"
        let hostURL: URL
        let rootFD: Int32
        let readOnly: Bool
    }

    private final class CapabilityBox: @unchecked Sendable {
        let id: UInt32
        let generation: UInt64
        private let lock: OSAllocatedUnfairLock<(kind: HandleKind, closed: Bool)>

        init(id: UInt32, generation: UInt64, kind: HandleKind) {
            self.id = id
            self.generation = generation
            self.lock = OSAllocatedUnfairLock(initialState: (kind: kind, closed: false))
        }

        deinit {
            closeOwnedFD()
        }

        func access<T>(_ body: (HandleKind) throws -> T) throws -> T {
            try lock.withLockUnchecked { state in
                guard !state.closed else {
                    throw MicrotermWasiFSError(errnoCode: EBADF, code: "EBADF", message: "Handle closed.")
                }
                return try body(state.kind)
            }
        }

        func closeOwnedFD() {
            lock.withLock { state in
                guard !state.closed else { return }
                switch state.kind {
                case .directory(_, _, let fd, _), .file(_, let fd, _):
                    if fd >= 0 { Darwin.close(fd) }
                case .containerRoot, .mountRoot:
                    break // mount root FDs are owned by mounts table
                }
                state.closed = true
            }
        }
    }

    private struct State {
        var mounts: [String: MountRegistration] = [:]
        var handles: [UInt32: CapabilityBox] = [:]
        var nextHandleID: UInt32 = 2
    }

    private let gate = GenerationGate(initialGeneration: 0, accepting: false)
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    deinit {
        closeAll()
    }

    func activateGeneration(_ generation: UInt64) {
        gate.activate(generation)
        let oldHandles = stateLock.withLock { state -> [CapabilityBox] in
            let prev = Array(state.handles.values)
            state.handles.removeAll()
            state.nextHandleID = 2
            state.handles[Self.containerRootHandleID] = CapabilityBox(
                id: Self.containerRootHandleID,
                generation: generation,
                kind: .containerRoot
            )
            return prev
        }
        for box in oldHandles { box.closeOwnedFD() }
    }

    /// Revokes `generation` and closes every open guest file/directory handle (e.g. teardown or checkpoint rewind).
    func revokeGenerationAndCloseHandles(_ generation: UInt64) {
        gate.revoke(generation)
        let closed = stateLock.withLock { state -> [CapabilityBox] in
            let all = Array(state.handles.values)
            state.handles.removeAll()
            return all
        }
        for box in closed { box.closeOwnedFD() }
    }

    func registerNamedMount(name: String, hostDirectory: URL, readOnly: Bool = false) throws {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL", message: "Invalid mount name '\(name)'.")
        }
        let normalized = hostDirectory.standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: normalized, withIntermediateDirectories: true)
        let fd = Darwin.open(normalized.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw MicrotermWasiFSError.fromErrno(errno, operation: "open(mountRoot)")
        }
        let reg = MountRegistration(name: name, hostURL: normalized, rootFD: fd, readOnly: readOnly)
        let prev = stateLock.withLock { state -> MountRegistration? in
            let old = state.mounts[name]
            state.mounts[name] = reg
            return old
        }
        if let prev, prev.rootFD >= 0 {
            Darwin.close(prev.rootFD)
        }
    }

    func closeAll() {
        gate.revoke(gate.currentGeneration)
        let (boxes, mounts) = stateLock.withLock { state -> ([CapabilityBox], [MountRegistration]) in
            let b = Array(state.handles.values)
            let m = Array(state.mounts.values)
            state.handles.removeAll()
            state.mounts.removeAll()
            return (b, m)
        }
        for b in boxes { b.closeOwnedFD() }
        for m in mounts where m.rootFD >= 0 { Darwin.close(m.rootFD) }
    }

    // MARK: - Capability-Handle WASI Operations

    func pathOpen(
        generation: UInt64,
        parentHandleID: UInt32,
        relativePath: String,
        create: Bool = false,
        exclusive: Bool = false,
        truncate: Bool = false,
        directoryOnly: Bool = false,
        write: Bool = false,
        followSymlinks: Bool = false
    ) throws -> (handleID: UInt32, isDirectory: Bool) {
        let box = try requireValidHandle(parentHandleID, generation: generation)
        let rawSegments = try rawPathSegments(from: relativePath)

        return try box.access { kind in
            switch kind {
            case .containerRoot:
                let components = try normalizeComponents(relativePath)
                guard let first = components.first else {
                    return (Self.containerRootHandleID, true)
                }
                let mount = try requireMount(first)
                if components.count == 1 {
                    if write || create || truncate {
                        throw MicrotermWasiFSError(errnoCode: EISDIR, code: "EISDIR", message: "Mount root is a directory.")
                    }
                    let id = allocateHandle(generation: generation, kind: .mountRoot(mountID: mount.name, fd: mount.rootFD, readOnly: mount.readOnly))
                    return (id, true)
                }
                return try openUnderMount(
                    generation: generation,
                    mount: mount,
                    baseComponents: [],
                    rawSegments: Array(components.dropFirst()),
                    create: create,
                    exclusive: exclusive,
                    truncate: truncate,
                    directoryOnly: directoryOnly,
                    write: write,
                    followSymlinks: followSymlinks
                )

            case .mountRoot(let mountID, _, _):
                let mount = try requireMount(mountID)
                return try openUnderMount(
                    generation: generation,
                    mount: mount,
                    baseComponents: [],
                    rawSegments: rawSegments,
                    create: create,
                    exclusive: exclusive,
                    truncate: truncate,
                    directoryOnly: directoryOnly,
                    write: write,
                    followSymlinks: followSymlinks
                )

            case .directory(let mountID, let baseComponents, _, _):
                let mount = try requireMount(mountID)
                return try openUnderMount(
                    generation: generation,
                    mount: mount,
                    baseComponents: baseComponents,
                    rawSegments: rawSegments,
                    create: create,
                    exclusive: exclusive,
                    truncate: truncate,
                    directoryOnly: directoryOnly,
                    write: write,
                    followSymlinks: followSymlinks
                )

            case .file:
                throw MicrotermWasiFSError(errnoCode: ENOTDIR, code: "ENOTDIR")
            }
        }
    }

    func pathCreateDirectory(generation: UInt64, parentHandleID: UInt32, relativePath: String) throws {
        let (mountID, anchorFD, ro, subPath) = try resolveWritableTarget(generation: generation, parentHandleID: parentHandleID, relativePath: relativePath)
        _ = mountID
        guard !ro else { throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS") }
        try withHostParent(anchorFD: anchorFD, path: subPath) { dirFD, leaf in
            guard let leaf else { throw MicrotermWasiFSError(errnoCode: EEXIST, code: "EEXIST") }
            guard leaf.withCString({ Darwin.mkdirat(dirFD, $0, 0o755) }) == 0 else {
                throw MicrotermWasiFSError.fromErrno(errno, operation: "mkdirat")
            }
        }
    }

    func pathUnlink(generation: UInt64, parentHandleID: UInt32, relativePath: String, removeDirectory: Bool) throws {
        let (_, anchorFD, ro, subPath) = try resolveWritableTarget(generation: generation, parentHandleID: parentHandleID, relativePath: relativePath)
        guard !ro else { throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS") }
        try withHostParent(anchorFD: anchorFD, path: subPath) { dirFD, leaf in
            guard let leaf else { throw MicrotermWasiFSError(errnoCode: EBUSY, code: "EBUSY") }
            let flags: Int32 = removeDirectory ? AT_REMOVEDIR : 0
            guard leaf.withCString({ Darwin.unlinkat(dirFD, $0, flags) }) == 0 else {
                throw MicrotermWasiFSError.fromErrno(errno, operation: "unlinkat")
            }
        }
    }

    /// Strict cross-mount rename guard: renaming across different mounts unconditionally fails with `EXDEV`.
    func pathRename(
        generation: UInt64,
        oldParentHandleID: UInt32,
        oldPath: String,
        newParentHandleID: UInt32,
        newPath: String
    ) throws {
        let src = try resolveWritableTarget(generation: generation, parentHandleID: oldParentHandleID, relativePath: oldPath)
        let dst = try resolveWritableTarget(generation: generation, parentHandleID: newParentHandleID, relativePath: newPath)
        guard src.mountID == dst.mountID else {
            throw MicrotermWasiFSError(errnoCode: EXDEV, code: "EXDEV", message: "Cross-mount rename is forbidden.")
        }
        guard !src.readOnly && !dst.readOnly else {
            throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS")
        }
        try withHostParent(anchorFD: src.anchorFD, path: src.subPath) { oldDirFD, oldLeaf in
            guard let oldLeaf else { throw MicrotermWasiFSError(errnoCode: EBUSY, code: "EBUSY") }
            try withHostParent(anchorFD: dst.anchorFD, path: dst.subPath) { newDirFD, newLeaf in
                guard let newLeaf else { throw MicrotermWasiFSError(errnoCode: EBUSY, code: "EBUSY") }
                let rc = oldLeaf.withCString { o in
                    newLeaf.withCString { n in
                        Darwin.renameat(oldDirFD, o, newDirFD, n)
                    }
                }
                guard rc == 0 else {
                    throw MicrotermWasiFSError.fromErrno(errno, operation: "renameat")
                }
            }
        }
    }

    func fdPread(generation: UInt64, handleID: UInt32, offset: Int64, length: Int) throws -> Data {
        guard offset >= 0, length >= 0 else { throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL") }
        let box = try requireValidHandle(handleID, generation: generation)
        return try box.access { kind in
            guard case .file(_, let fd, _) = kind else {
                throw MicrotermWasiFSError(errnoCode: EISDIR, code: "EISDIR")
            }
            let capped = min(length, 256 * 1024)
            guard capped > 0 else { return Data() }
            var buf = Data(count: capped)
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.pread(fd, raw.baseAddress!, capped, off_t(offset))
            }
            guard n >= 0 else { throw MicrotermWasiFSError.fromErrno(errno, operation: "pread") }
            buf.count = n
            return buf
        }
    }

    func fdPwrite(generation: UInt64, handleID: UInt32, offset: Int64, data: Data) throws -> Int {
        guard offset >= 0 else { throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL") }
        let box = try requireValidHandle(handleID, generation: generation)
        return try box.access { kind in
            guard case .file(_, let fd, let ro) = kind else {
                throw MicrotermWasiFSError(errnoCode: EISDIR, code: "EISDIR")
            }
            guard !ro else { throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS") }
            guard !data.isEmpty else { return 0 }
            let n = data.withUnsafeBytes { raw in
                Darwin.pwrite(fd, raw.baseAddress!, data.count, off_t(offset))
            }
            guard n >= 0 else { throw MicrotermWasiFSError.fromErrno(errno, operation: "pwrite") }
            return n
        }
    }

    func fdReaddir(generation: UInt64, handleID: UInt32) throws -> [MicrotermWasiDirEntry] {
        try fdReaddirPage(generation: generation, handleID: handleID, offset: 0, limit: Int.max).entries
    }

    func fdReaddirPage(
        generation: UInt64,
        handleID: UInt32,
        offset: Int,
        limit: Int
    ) throws -> (entries: [MicrotermWasiDirEntry], totalCount: Int, nextOffset: Int?) {
        guard offset >= 0, limit > 0 else {
            throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL")
        }
        let box = try requireValidHandle(handleID, generation: generation)
        let allEntries: [MicrotermWasiDirEntry] = try box.access { kind in
            switch kind {
            case .containerRoot:
                let mounts = stateLock.withLock { Array($0.mounts.values) }.sorted { $0.name < $1.name }
                return mounts.enumerated().map { idx, m in
                    MicrotermWasiDirEntry(name: m.name, filetype: 3, ino: UInt64(idx + 2))
                }
            case .mountRoot(_, let fd, _), .directory(_, _, let fd, _):
                let dupFD = Darwin.dup(fd)
                guard dupFD >= 0 else { throw MicrotermWasiFSError.fromErrno(errno, operation: "dup") }
                guard let dir = Darwin.fdopendir(dupFD) else {
                    let e = errno
                    Darwin.close(dupFD)
                    throw MicrotermWasiFSError.fromErrno(e, operation: "fdopendir")
                }
                defer { Darwin.closedir(dir) }
                // dup(fd) shares the underlying open file description offset; rewind so repeated
                // paginated fdReaddirPage calls always scan from the start of the directory.
                Darwin.rewinddir(dir)
                var entries: [MicrotermWasiDirEntry] = []
                while let ptr = Darwin.readdir(dir) {
                    let name = withUnsafePointer(to: &ptr.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                    }
                    if name == "." || name == ".." || name.isEmpty { continue }
                    var sb = Darwin.stat()
                    guard name.withCString({ Darwin.fstatat(fd, $0, &sb, AT_SYMLINK_NOFOLLOW) }) == 0 else { continue }
                    entries.append(MicrotermWasiDirEntry(name: name, filetype: Self.wasiFiletype(sb.st_mode), ino: UInt64(sb.st_ino)))
                }
                entries.sort { $0.name < $1.name }
                return entries
            case .file:
                throw MicrotermWasiFSError(errnoCode: ENOTDIR, code: "ENOTDIR")
            }
        }
        let total = allEntries.count
        guard offset < total else {
            return ([], total, nil)
        }
        let end = min(total, offset + limit)
        let page = Array(allEntries[offset..<end])
        let next: Int? = end < total ? end : nil
        return (page, total, next)
    }

    func fdFilestatGet(generation: UInt64, handleID: UInt32) throws -> MicrotermWasiFilestat {
        let box = try requireValidHandle(handleID, generation: generation)
        return try box.access { kind in
            switch kind {
            case .containerRoot:
                return MicrotermWasiFilestat(dev: 0, ino: 1, filetype: 3, nlink: 2, size: 0, atimNs: 0, mtimNs: 0, ctimNs: 0)
            case .mountRoot(_, let fd, _), .directory(_, _, let fd, _), .file(_, let fd, _):
                var sb = Darwin.stat()
                guard Darwin.fstat(fd, &sb) == 0 else {
                    throw MicrotermWasiFSError.fromErrno(errno, operation: "fstat")
                }
                return Self.filestat(from: sb)
            }
        }
    }

    func pathFilestatGet(
        generation: UInt64,
        parentHandleID: UInt32,
        relativePath: String,
        followSymlinks: Bool = false
    ) throws -> MicrotermWasiFilestat {
        let box = try requireValidHandle(parentHandleID, generation: generation)
        let rawSegments = try rawPathSegments(from: relativePath)
        return try box.access { kind in
            switch kind {
            case .containerRoot:
                let components = try normalizeComponents(relativePath)
                guard let mountName = components.first else {
                    return MicrotermWasiFilestat(dev: 0, ino: 1, filetype: 3, nlink: 2, size: 0, atimNs: 0, mtimNs: 0, ctimNs: 0)
                }
                let mount = try requireMount(mountName)
                return try statUnderMount(
                    mount: mount,
                    baseComponents: [],
                    rawSegments: Array(components.dropFirst()),
                    followSymlinks: followSymlinks
                )
            case .mountRoot(let mountID, _, _):
                let mount = try requireMount(mountID)
                return try statUnderMount(mount: mount, baseComponents: [], rawSegments: rawSegments, followSymlinks: followSymlinks)
            case .directory(let mountID, let baseComponents, _, _):
                let mount = try requireMount(mountID)
                return try statUnderMount(mount: mount, baseComponents: baseComponents, rawSegments: rawSegments, followSymlinks: followSymlinks)
            case .file:
                throw MicrotermWasiFSError(errnoCode: ENOTDIR, code: "ENOTDIR")
            }
        }
    }

    func pathReadlink(generation: UInt64, parentHandleID: UInt32, relativePath: String) throws -> String {
        let box = try requireValidHandle(parentHandleID, generation: generation)
        let rawSegments = try rawPathSegments(from: relativePath)
        return try box.access { kind in
            switch kind {
            case .containerRoot:
                let components = try normalizeComponents(relativePath)
                guard let mountName = components.first, components.count >= 2 else {
                    throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL", message: "Not a symbolic link.")
                }
                let mount = try requireMount(mountName)
                return try withResolvedMountParent(mount: mount, baseComponents: [], rawSegments: Array(components.dropFirst()), followFinalSymlink: false) { dirFD, leaf, _ in
                    guard let leaf else { throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL") }
                    return try Self.readlinkAt(dirFD: dirFD, leaf: leaf)
                }
            case .mountRoot(let mountID, _, _):
                let mount = try requireMount(mountID)
                return try withResolvedMountParent(mount: mount, baseComponents: [], rawSegments: rawSegments, followFinalSymlink: false) { dirFD, leaf, _ in
                    guard let leaf else { throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL") }
                    return try Self.readlinkAt(dirFD: dirFD, leaf: leaf)
                }
            case .directory(let mountID, let baseComponents, _, _):
                let mount = try requireMount(mountID)
                return try withResolvedMountParent(mount: mount, baseComponents: baseComponents, rawSegments: rawSegments, followFinalSymlink: false) { dirFD, leaf, _ in
                    guard let leaf else { throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL") }
                    return try Self.readlinkAt(dirFD: dirFD, leaf: leaf)
                }
            case .file:
                throw MicrotermWasiFSError(errnoCode: ENOTDIR, code: "ENOTDIR")
            }
        }
    }

    func pathSymlink(generation: UInt64, parentHandleID: UInt32, target: String, linkPath: String) throws {
        guard !target.isEmpty, !target.utf8.contains(0) else {
            throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL", message: "Invalid symlink target.")
        }
        let (_, anchorFD, ro, subPath) = try resolveWritableTarget(generation: generation, parentHandleID: parentHandleID, relativePath: linkPath)
        guard !ro else { throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS") }
        try withHostParent(anchorFD: anchorFD, path: subPath) { dirFD, leaf in
            guard let leaf else { throw MicrotermWasiFSError(errnoCode: EEXIST, code: "EEXIST") }
            let rc = target.withCString { tgt in
                leaf.withCString { name in
                    Darwin.symlinkat(tgt, dirFD, name)
                }
            }
            guard rc == 0 else {
                throw MicrotermWasiFSError.fromErrno(errno, operation: "symlinkat")
            }
        }
    }

    func fdFilestatSetTimes(
        generation: UInt64,
        handleID: UInt32,
        atimNs: UInt64,
        mtimNs: UInt64,
        fstFlags: UInt16
    ) throws {
        let box = try requireValidHandle(handleID, generation: generation)
        try box.access { kind in
            switch kind {
            case .containerRoot:
                throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS")
            case .mountRoot(_, let fd, let ro),
                 .directory(_, _, let fd, let ro),
                 .file(_, let fd, let ro):
                guard !ro else { throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS") }
                var times = Self.makeTimespecs(atimNs: atimNs, mtimNs: mtimNs, fstFlags: fstFlags)
                guard Darwin.futimens(fd, &times) == 0 else {
                    throw MicrotermWasiFSError.fromErrno(errno, operation: "futimens")
                }
            }
        }
    }

    func pathFilestatSetTimes(
        generation: UInt64,
        parentHandleID: UInt32,
        relativePath: String,
        atimNs: UInt64,
        mtimNs: UInt64,
        fstFlags: UInt16,
        followSymlinks: Bool = false
    ) throws {
        let box = try requireValidHandle(parentHandleID, generation: generation)
        let rawSegments = try rawPathSegments(from: relativePath)
        var times = Self.makeTimespecs(atimNs: atimNs, mtimNs: mtimNs, fstFlags: fstFlags)

        try box.access { kind in
            let mount: MountRegistration
            let base: [String]
            let segs: [String]
            switch kind {
            case .containerRoot:
                let components = try normalizeComponents(relativePath)
                guard let mountName = components.first else {
                    throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS")
                }
                mount = try requireMount(mountName)
                base = []
                segs = Array(components.dropFirst())
            case .mountRoot(let mountID, _, _):
                mount = try requireMount(mountID)
                base = []
                segs = rawSegments
            case .directory(let mountID, let baseComponents, _, _):
                mount = try requireMount(mountID)
                base = baseComponents
                segs = rawSegments
            case .file:
                throw MicrotermWasiFSError(errnoCode: ENOTDIR, code: "ENOTDIR")
            }
            guard !mount.readOnly else { throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS") }
            try withResolvedMountParent(mount: mount, baseComponents: base, rawSegments: segs, followFinalSymlink: followSymlinks) { dirFD, leaf, _ in
                if let leaf {
                    let rc = leaf.withCString { Darwin.utimensat(dirFD, $0, &times, AT_SYMLINK_NOFOLLOW) }
                    guard rc == 0 else {
                        throw MicrotermWasiFSError.fromErrno(errno, operation: "utimensat")
                    }
                } else {
                    guard Darwin.futimens(dirFD, &times) == 0 else {
                        throw MicrotermWasiFSError.fromErrno(errno, operation: "futimens")
                    }
                }
            }
        }
    }

    func fdFilestatSetSize(generation: UInt64, handleID: UInt32, size: Int64) throws {
        guard size >= 0 else {
            throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL", message: "Negative truncate size.")
        }
        let box = try requireValidHandle(handleID, generation: generation)
        try box.access { kind in
            switch kind {
            case .file(_, let fd, let readOnly):
                guard !readOnly else {
                    throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS")
                }
                guard Darwin.ftruncate(fd, off_t(size)) == 0 else {
                    throw MicrotermWasiFSError.fromErrno(errno, operation: "ftruncate")
                }
            case .mountRoot, .directory, .containerRoot:
                throw MicrotermWasiFSError(errnoCode: EISDIR, code: "EISDIR")
            }
        }
    }

    func fdClose(generation: UInt64, handleID: UInt32) throws {
        guard gate.isValid(generation) else {
            throw MicrotermWasiFSError(errnoCode: EBADF, code: "EBADF", message: "Stale generation.")
        }
        guard handleID != Self.containerRootHandleID else { return }
        let removed = stateLock.withLock { $0.handles.removeValue(forKey: handleID) }
        removed?.closeOwnedFD()
    }

    // MARK: - Internal Helpers

    private func requireValidHandle(_ handleID: UInt32, generation: UInt64) throws -> CapabilityBox {
        guard gate.isValid(generation) else {
            throw MicrotermWasiFSError(errnoCode: EBADF, code: "EBADF", message: "Stale generation.")
        }
        guard let box = stateLock.withLock({ $0.handles[handleID] }), box.generation == generation else {
            throw MicrotermWasiFSError(errnoCode: EBADF, code: "EBADF", message: "Invalid handle \(handleID).")
        }
        return box
    }

    private func requireMount(_ name: String) throws -> MountRegistration {
        guard let m = stateLock.withLock({ $0.mounts[name] }) else {
            throw MicrotermWasiFSError(errnoCode: ENOENT, code: "ENOENT", message: "Unknown mount '\(name)'.")
        }
        return m
    }

    private func allocateHandle(generation: UInt64, kind: HandleKind) -> UInt32 {
        stateLock.withLock { state in
            var id = state.nextHandleID
            while id <= Self.containerRootHandleID || state.handles[id] != nil {
                id &+= 1
            }
            state.nextHandleID = id &+ 1
            state.handles[id] = CapabilityBox(id: id, generation: generation, kind: kind)
            return id
        }
    }

    private func normalizeComponents(_ rawPath: String) throws -> [String] {
        do {
            return try HostPathSecurityPolicy.normalizedComponents(from: rawPath)
        } catch HostPathSecurityPolicy.TraversalError.escapedRoot {
            throw MicrotermWasiFSError(errnoCode: EPERM, code: "EPERM", message: "Path escapes mount root.")
        } catch {
            throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL", message: "Invalid path.")
        }
    }

    private func withHostParent<T>(anchorFD: Int32, path: String, _ body: (Int32, String?) throws -> T) throws -> T {
        do {
            return try HostPathSecurityPolicy.withParentFD(anchorDirFD: anchorFD, rawPath: path, body)
        } catch let fsErr as MicrotermWasiFSError {
            throw fsErr
        } catch HostPathSecurityPolicy.TraversalError.posix(let op, let code) {
            throw MicrotermWasiFSError.fromErrno(code, operation: op)
        } catch HostPathSecurityPolicy.TraversalError.escapedRoot {
            throw MicrotermWasiFSError(errnoCode: EPERM, code: "EPERM")
        } catch {
            throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL")
        }
    }

    private func resolveWritableTarget(
        generation: UInt64,
        parentHandleID: UInt32,
        relativePath: String
    ) throws -> (mountID: String, anchorFD: Int32, readOnly: Bool, subPath: String) {
        let box = try requireValidHandle(parentHandleID, generation: generation)
        let components = try normalizeComponents(relativePath)
        return try box.access { kind in
            switch kind {
            case .containerRoot:
                guard let first = components.first else {
                    throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS", message: "Virtual container root is read-only.")
                }
                guard components.count >= 2 else {
                    throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS", message: "Cannot mutate virtual mount entries at container root.")
                }
                let mount = try requireMount(first)
                return (mount.name, mount.rootFD, mount.readOnly, components.dropFirst().joined(separator: "/"))
            case .mountRoot(let mountID, let fd, let ro), .directory(let mountID, _, let fd, let ro):
                return (mountID, fd, ro, components.joined(separator: "/"))
            case .file:
                throw MicrotermWasiFSError(errnoCode: ENOTDIR, code: "ENOTDIR")
            }
        }
    }

    private func rawPathSegments(from rawPath: String) throws -> [String] {
        guard !rawPath.utf8.contains(0) else {
            throw MicrotermWasiFSError(errnoCode: EINVAL, code: "EINVAL", message: "Path contains NUL byte.")
        }
        return rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    /// Containment-safe, component-by-component traversal rooted strictly at `mount.rootFD`.
    /// Every directory step uses `openat(..., O_NOFOLLOW)`; relative symlinks are expanded in userspace
    /// with a 40-hop loop limit, and any absolute symlink or `..` escaping `mount.rootFD` fails closed with `EPERM`.
    private func withResolvedMountParent<T>(
        mount: MountRegistration,
        baseComponents: [String],
        rawSegments: [String],
        followFinalSymlink: Bool,
        _ body: (Int32, String?, [String]) throws -> T
    ) throws -> T {
        var dirStack: [(name: String, fd: Int32)] = []
        defer {
            for entry in dirStack.reversed() {
                Darwin.close(entry.fd)
            }
        }

        // Open baseComponents from mount.rootFD (always trusted directory path inside mount)
        for seg in baseComponents {
            let curFD = dirStack.last?.fd ?? mount.rootFD
            let nextFD = seg.withCString { Darwin.openat(curFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
            guard nextFD >= 0 else {
                throw MicrotermWasiFSError.fromErrno(errno, operation: "openat(base)")
            }
            dirStack.append((seg, nextFD))
        }

        var queue = rawSegments
        var symlinkHops = 0
        let maxSymlinkHops = 40

        while !queue.isEmpty {
            let seg = queue.removeFirst()
            if seg.isEmpty || seg == "." { continue }
            if seg == ".." {
                guard let popped = dirStack.popLast() else {
                    throw MicrotermWasiFSError(errnoCode: EPERM, code: "EPERM", message: "Path escapes mount root.")
                }
                Darwin.close(popped.fd)
                continue
            }

            let curFD = dirStack.last?.fd ?? mount.rootFD
            let isLast = queue.isEmpty

            if isLast {
                if followFinalSymlink {
                    var sb = Darwin.stat()
                    let statRC = seg.withCString { Darwin.fstatat(curFD, $0, &sb, AT_SYMLINK_NOFOLLOW) }
                    if statRC == 0 && (sb.st_mode & S_IFMT) == S_IFLNK {
                        symlinkHops += 1
                        guard symlinkHops <= maxSymlinkHops else {
                            throw MicrotermWasiFSError(errnoCode: ELOOP, code: "ELOOP", message: "Too many symbolic links.")
                        }
                        let target = try Self.readlinkAt(dirFD: curFD, leaf: seg)
                        guard !target.hasPrefix("/") else {
                            throw MicrotermWasiFSError(errnoCode: EPERM, code: "EPERM", message: "Absolute symlink escapes mount root.")
                        }
                        let targetSegs = target.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                        queue.insert(contentsOf: targetSegs, at: 0)
                        continue
                    }
                }
                let parentComponents = dirStack.map(\.name)
                return try body(curFD, seg, parentComponents + [seg])
            }

            let nextFD = seg.withCString { Darwin.openat(curFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
            if nextFD >= 0 {
                dirStack.append((seg, nextFD))
                continue
            }
            let openErr = errno
            var sb = Darwin.stat()
            if (openErr == ELOOP || openErr == ENOTDIR),
               seg.withCString({ Darwin.fstatat(curFD, $0, &sb, AT_SYMLINK_NOFOLLOW) }) == 0,
               (sb.st_mode & S_IFMT) == S_IFLNK {
                symlinkHops += 1
                guard symlinkHops <= maxSymlinkHops else {
                    throw MicrotermWasiFSError(errnoCode: ELOOP, code: "ELOOP", message: "Too many symbolic links.")
                }
                let target = try Self.readlinkAt(dirFD: curFD, leaf: seg)
                guard !target.hasPrefix("/") else {
                    throw MicrotermWasiFSError(errnoCode: EPERM, code: "EPERM", message: "Absolute symlink escapes mount root.")
                }
                let targetSegs = target.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                queue.insert(contentsOf: targetSegs, at: 0)
                continue
            }
            throw MicrotermWasiFSError.fromErrno(openErr, operation: "openat(dir)")
        }

        let finalFD = dirStack.last?.fd ?? mount.rootFD
        return try body(finalFD, nil, dirStack.map(\.name))
    }

    private func openUnderMount(
        generation: UInt64,
        mount: MountRegistration,
        baseComponents: [String],
        rawSegments: [String],
        create: Bool,
        exclusive: Bool,
        truncate: Bool,
        directoryOnly: Bool,
        write: Bool,
        followSymlinks: Bool
    ) throws -> (handleID: UInt32, isDirectory: Bool) {
        if mount.readOnly && (write || create || truncate) {
            throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS")
        }
        let shouldFollowFinal = followSymlinks && !(create && exclusive)
        return try withResolvedMountParent(
            mount: mount,
            baseComponents: baseComponents,
            rawSegments: rawSegments,
            followFinalSymlink: shouldFollowFinal
        ) { dirFD, leaf, resolvedComponents in
            guard let leaf else {
                let dupFD = Darwin.dup(dirFD)
                guard dupFD >= 0 else { throw MicrotermWasiFSError.fromErrno(errno, operation: "dup") }
                let id = allocateHandle(
                    generation: generation,
                    kind: .directory(mountID: mount.name, relativeComponents: resolvedComponents, fd: dupFD, readOnly: mount.readOnly)
                )
                return (id, true)
            }
            var oflags: Int32 = O_NOFOLLOW
            if directoryOnly {
                oflags |= O_RDONLY | O_DIRECTORY
            } else if write {
                oflags |= O_RDWR
            } else {
                oflags |= O_RDONLY
            }
            if create { oflags |= O_CREAT }
            if exclusive { oflags |= O_EXCL }
            if truncate { oflags |= O_TRUNC }

            let opened = leaf.withCString { Darwin.openat(dirFD, $0, oflags, 0o644) }
            guard opened >= 0 else {
                throw MicrotermWasiFSError.fromErrno(errno, operation: "openat")
            }
            var sb = Darwin.stat()
            guard Darwin.fstat(opened, &sb) == 0 else {
                let e = errno
                Darwin.close(opened)
                throw MicrotermWasiFSError.fromErrno(e, operation: "fstat")
            }
            let isDir = (sb.st_mode & S_IFMT) == S_IFDIR
            let handleKind: HandleKind = isDir
                ? .directory(mountID: mount.name, relativeComponents: resolvedComponents, fd: opened, readOnly: mount.readOnly)
                : .file(mountID: mount.name, fd: opened, readOnly: mount.readOnly)
            let id = allocateHandle(generation: generation, kind: handleKind)
            return (id, isDir)
        }
    }

    private func statUnderMount(
        mount: MountRegistration,
        baseComponents: [String],
        rawSegments: [String],
        followSymlinks: Bool
    ) throws -> MicrotermWasiFilestat {
        try withResolvedMountParent(
            mount: mount,
            baseComponents: baseComponents,
            rawSegments: rawSegments,
            followFinalSymlink: followSymlinks
        ) { parentFD, leaf, _ in
            var sb = Darwin.stat()
            if let leaf {
                guard leaf.withCString({ Darwin.fstatat(parentFD, $0, &sb, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                    throw MicrotermWasiFSError.fromErrno(errno, operation: "fstatat")
                }
            } else {
                guard Darwin.fstat(parentFD, &sb) == 0 else {
                    throw MicrotermWasiFSError.fromErrno(errno, operation: "fstat")
                }
            }
            return Self.filestat(from: sb)
        }
    }

    private static func readlinkAt(dirFD: Int32, leaf: String) throws -> String {
        var buf = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let n = leaf.withCString { name in
            buf.withUnsafeMutableBufferPointer { raw in
                raw.withMemoryRebound(to: CChar.self) { cBuf in
                    Darwin.readlinkat(dirFD, name, cBuf.baseAddress, cBuf.count)
                }
            }
        }
        guard n >= 0 else {
            throw MicrotermWasiFSError.fromErrno(errno, operation: "readlinkat")
        }
        return String(decoding: buf.prefix(n), as: UTF8.self)
    }

    private static func makeTimespecs(atimNs: UInt64, mtimNs: UInt64, fstFlags: UInt16) -> [timespec] {
        let atimSpec: timespec
        if (fstFlags & 0x02) != 0 { // FSTFLAGS_ATIM_NOW
            atimSpec = timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW))
        } else if (fstFlags & 0x01) != 0 { // FSTFLAGS_ATIM
            atimSpec = timespec(tv_sec: Int(atimNs / 1_000_000_000), tv_nsec: Int(atimNs % 1_000_000_000))
        } else {
            atimSpec = timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
        }
        let mtimSpec: timespec
        if (fstFlags & 0x08) != 0 { // FSTFLAGS_MTIM_NOW
            mtimSpec = timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW))
        } else if (fstFlags & 0x04) != 0 { // FSTFLAGS_MTIM
            mtimSpec = timespec(tv_sec: Int(mtimNs / 1_000_000_000), tv_nsec: Int(mtimNs % 1_000_000_000))
        } else {
            mtimSpec = timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
        }
        return [atimSpec, mtimSpec]
    }

    private static func filestat(from sb: Darwin.stat) -> MicrotermWasiFilestat {
        let atimNs = UInt64(max(0, sb.st_atimespec.tv_sec)) &* 1_000_000_000 &+ UInt64(max(0, sb.st_atimespec.tv_nsec))
        let mtimNs = UInt64(max(0, sb.st_mtimespec.tv_sec)) &* 1_000_000_000 &+ UInt64(max(0, sb.st_mtimespec.tv_nsec))
        let ctimNs = UInt64(max(0, sb.st_ctimespec.tv_sec)) &* 1_000_000_000 &+ UInt64(max(0, sb.st_ctimespec.tv_nsec))
        return MicrotermWasiFilestat(
            dev: UInt64(sb.st_dev),
            ino: UInt64(sb.st_ino),
            filetype: wasiFiletype(sb.st_mode),
            nlink: UInt64(max(1, sb.st_nlink)),
            size: UInt64(max(0, sb.st_size)),
            atimNs: atimNs,
            mtimNs: mtimNs,
            ctimNs: ctimNs
        )
    }

    private static func wasiFiletype(_ mode: mode_t) -> UInt8 {
        switch mode & S_IFMT {
        case S_IFDIR: return 3
        case S_IFREG: return 4
        case S_IFLNK: return 7
        default: return 0
        }
    }
}
