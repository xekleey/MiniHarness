import Foundation
import MiniRuntimeSPI

// MARK: - SFTP v3 Wire Constants

enum SFTPPacketType: UInt8 {
    case `init` = 1
    case version = 2
    case open = 3
    case close = 4
    case read = 5
    case write = 6
    case lstat = 7
    case fstat = 8
    case setstat = 9
    case opendir = 11
    case readdir = 12
    case remove = 13
    case mkdir = 14
    case rmdir = 15
    case realpath = 16
    case stat = 17
    case rename = 18
    case status = 101
    case handle = 102
    case data = 103
    case name = 104
    case attrs = 105
    case extended = 200
    case extendedReply = 201
}

struct SFTPOpenFlags: OptionSet {
    let rawValue: UInt32
    static let read  = SFTPOpenFlags(rawValue: 0x0000_0001)
    static let write = SFTPOpenFlags(rawValue: 0x0000_0002)
    static let creat = SFTPOpenFlags(rawValue: 0x0000_0008)
    static let trunc = SFTPOpenFlags(rawValue: 0x0000_0010)
    static let excl  = SFTPOpenFlags(rawValue: 0x0000_0020)
}

struct SFTPAttrFlags: OptionSet {
    let rawValue: UInt32
    static let size        = SFTPAttrFlags(rawValue: 0x0000_0001)
    static let uidgid      = SFTPAttrFlags(rawValue: 0x0000_0002)
    static let permissions = SFTPAttrFlags(rawValue: 0x0000_0004)
    static let acmodtime   = SFTPAttrFlags(rawValue: 0x0000_0008)
    static let extended    = SFTPAttrFlags(rawValue: 0x8000_0000)
}

enum SFTPStatusCode: UInt32 {
    case ok = 0
    case eof = 1
    case noSuchFile = 2
    case permissionDenied = 3
    case failure = 4
    case badMessage = 5
    case noConnection = 6
    case connectionLost = 7
    case opUnsupported = 8
}

// MARK: - SFTP Decoded Records & Transport Abstraction

struct SFTPFileAttributes: Sendable {
    let size: UInt64
    let permissions: UInt32
    let hasPermissions: Bool
    let mtime: UInt32?

    var fileStat: FileStat {
        let kind: FileEntryKind
        if hasPermissions {
            switch permissions & 0o170000 {
            case 0o040000: kind = .directory
            case 0o100000: kind = .regularFile
            case 0o120000: kind = .symbolicLink
            default: kind = .other
            }
        } else {
            kind = .other
        }
        return FileStat(
            kind: kind,
            size: size,
            modifiedAt: mtime.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            permissions: UInt16(permissions & 0o7777)
        )
    }
}

struct SFTPNameEntry: Sendable {
    let filename: String
    let longname: String
    let attributes: SFTPFileAttributes

    var fileStat: FileStat {
        var stat = attributes.fileStat
        // Some minimal SFTP servers omit SSH_FILEXFER_ATTR_PERMISSIONS in readdir;
        // infer directory/regular/symlink from RFC longname first char if missing.
        if !attributes.hasPermissions, let first = longname.first {
            let inferred: FileEntryKind
            switch first {
            case "d": inferred = .directory
            case "-": inferred = .regularFile
            case "l": inferred = .symbolicLink
            default: inferred = .other
            }
            stat = FileStat(
                kind: inferred,
                size: stat.size,
                modifiedAt: stat.modifiedAt,
                permissions: stat.permissions
            )
        }
        return stat
    }
}

private enum SFTPResponse: Sendable {
    case status(code: UInt32, message: String)
    case handle(Data)
    case data(Data)
    case names([SFTPNameEntry])
    case attrs(SFTPFileAttributes)
    case extendedReply(Data)
}

/// Abstract bidirectional byte stream for `SSHSFTPClient` (production: NIOSSH `sftp` subsystem channel;
/// tests: deterministic in-memory loopback SFTP server).
protocol SSHSFTPByteTransport: Sendable {
    var incomingData: AsyncThrowingStream<Data, Error> { get }
    func send(_ data: Data) async throws
    func close() async
}

// MARK: - Wire Codec

enum SFTPWireCodec {
    static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    static func appendUInt64(_ value: UInt64, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    static func appendBytes(_ bytes: Data, to data: inout Data) {
        appendUInt32(UInt32(bytes.count), to: &data)
        data.append(bytes)
    }

    static func appendString(_ string: String, to data: inout Data) {
        appendBytes(Data(string.utf8), to: &data)
    }

    static func encodeAttrs(permissions: UInt16? = nil) -> Data {
        var data = Data()
        if let permissions {
            appendUInt32(SFTPAttrFlags.permissions.rawValue, to: &data)
            appendUInt32(UInt32(permissions), to: &data)
        } else {
            appendUInt32(0, to: &data)
        }
        return data
    }

    fileprivate static func frame(type: SFTPPacketType, body: Data) -> Data {
        let totalLength = UInt32(1 + body.count)
        var out = Data(capacity: 4 + Int(totalLength))
        appendUInt32(totalLength, to: &out)
        out.append(type.rawValue)
        out.append(body)
        return out
    }

    struct Reader {
        private let data: Data
        private var offset: Int

        init(_ data: Data) {
            self.data = data
            self.offset = data.startIndex
        }

        var remaining: Int {
            data.endIndex - offset
        }

        mutating func readUInt8() throws -> UInt8 {
            guard remaining >= 1 else {
                throw RuntimeError.ioFailure(operation: "sftp.decode", path: nil, reason: "Unexpected EOF reading UInt8.")
            }
            let val = data[offset]
            offset += 1
            return val
        }

        mutating func readUInt32() throws -> UInt32 {
            guard remaining >= 4 else {
                throw RuntimeError.ioFailure(operation: "sftp.decode", path: nil, reason: "Unexpected EOF reading UInt32.")
            }
            let b0 = UInt32(data[offset])
            let b1 = UInt32(data[offset + 1])
            let b2 = UInt32(data[offset + 2])
            let b3 = UInt32(data[offset + 3])
            offset += 4
            return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
        }

        mutating func readUInt64() throws -> UInt64 {
            let hi = UInt64(try readUInt32())
            let lo = UInt64(try readUInt32())
            return (hi << 32) | lo
        }

        mutating func readBytes() throws -> Data {
            let length = Int(try readUInt32())
            guard length >= 0, remaining >= length else {
                throw RuntimeError.ioFailure(operation: "sftp.decode", path: nil, reason: "Unexpected EOF reading byte string (\(length) bytes).")
            }
            let end = offset + length
            let slice = Data(data[offset..<end])
            offset = end
            return slice
        }

        mutating func readString() throws -> String {
            let bytes = try readBytes()
            return String(decoding: bytes, as: UTF8.self)
        }

        mutating func readAttributes() throws -> SFTPFileAttributes {
            let flags = SFTPAttrFlags(rawValue: try readUInt32())
            var size: UInt64 = 0
            var permissions: UInt32 = 0
            let hasPermissions = flags.contains(.permissions)
            var mtime: UInt32?

            if flags.contains(.size) {
                size = try readUInt64()
            }
            if flags.contains(.uidgid) {
                _ = try readUInt32() // uid
                _ = try readUInt32() // gid
            }
            if hasPermissions {
                permissions = try readUInt32()
            }
            if flags.contains(.acmodtime) {
                _ = try readUInt32() // atime
                mtime = try readUInt32()
            }
            if flags.contains(.extended) {
                let count = try readUInt32()
                for _ in 0..<count {
                    _ = try readString()
                    _ = try readString()
                }
            }
            return SFTPFileAttributes(
                size: size,
                permissions: permissions,
                hasPermissions: hasPermissions,
                mtime: mtime
            )
        }

        mutating func readRemainingData() -> Data {
            let slice = Data(data[offset..<data.endIndex])
            offset = data.endIndex
            return slice
        }
    }
}

// MARK: - SSHSFTPClient

/// Single persistent SFTP v3 subsystem client multiplexing concurrent requests by monotonic `UInt32` request ID.
actor SSHSFTPClient {
    private static let chunkSize: Int = 32_768
    private static let maxReadBytes: Int = 64 * 1024 * 1024
    private static let bufferCompactThreshold: Int = 64 * 1024
    private static let defaultRPCTimeout: Duration = .seconds(30)

    private let transport: any SSHSFTPByteTransport
    private let onClosed: (@Sendable () -> Void)?
    private var nextRequestID: UInt32 = 1
    private var pending: [UInt32: CheckedContinuation<SFTPResponse, Error>] = [:]
    private var earlyResponses: [UInt32: SFTPResponse] = [:]
    private var versionContinuation: CheckedContinuation<(UInt32, [String: String]), Error>?
    private var earlyVersionResponse: (UInt32, [String: String])?
    private var readerTask: Task<Void, Never>?
    private var supportsPosixRename: Bool = false
    private var isInitialized: Bool = false
    private var isClosed: Bool = false

    init(
        transport: any SSHSFTPByteTransport,
        onClosed: (@Sendable () -> Void)? = nil
    ) {
        self.transport = transport
        self.onClosed = onClosed
    }

    deinit {
        readerTask?.cancel()
        if let vc = versionContinuation {
            vc.resume(throwing: RuntimeError.connectionLost(reason: "SFTP client deallocated."))
        }
        for (_, cont) in pending {
            cont.resume(throwing: RuntimeError.connectionLost(reason: "SFTP client deallocated."))
        }
    }

    var isOpen: Bool {
        !isClosed && isInitialized
    }

    func initialize(timeout: Duration = .seconds(15)) async throws {
        guard !isInitialized else { return }
        guard !isClosed else {
            throw RuntimeError.connectionLost(reason: "SFTP transport is closed.")
        }
        try Task.checkCancellation()

        let incoming = transport.incomingData
        readerTask = Task { [weak self] in
            await self?.runReadLoop(stream: incoming)
        }

        var body = Data(capacity: 4)
        SFTPWireCodec.appendUInt32(3, to: &body) // SFTP v3
        let initFrame = SFTPWireCodec.frame(type: .`init`, body: body)
        try await transport.send(initFrame)

        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
                await self?.failVersion(with: RuntimeError.timedOut(after: timeout))
            } catch {}
        }
        defer { timeoutTask.cancel() }

        let (_, extensions) = try await withTaskCancellationHandler {
            try await self.awaitVersionResponse()
        } onCancel: {
            Task { [weak self] in
                await self?.failVersion(with: CancellationError())
            }
        }
        self.supportsPosixRename = (extensions["posix-rename@openssh.com"] != nil)
        self.isInitialized = true
    }

    private func awaitVersionResponse() async throws -> (UInt32, [String: String]) {
        if let early = earlyVersionResponse {
            earlyVersionResponse = nil
            return early
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(UInt32, [String: String]), Error>) in
            if isClosed {
                continuation.resume(throwing: RuntimeError.connectionLost(reason: "SFTP transport closed during initialize."))
            } else {
                self.versionContinuation = continuation
            }
        }
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        readerTask?.cancel()
        readerTask = nil
        await transport.close()
        failAll(with: RuntimeError.connectionLost(reason: "SFTP channel closed."))
        onClosed?()
    }

    // MARK: - High-Level POSIX File Operations

    func realpath(at path: String, timeout: Duration = .seconds(10)) async throws -> String {
        var body = Data()
        SFTPWireCodec.appendString(path, to: &body)
        let response = try await sendRequest(type: .realpath, payload: body, timeout: timeout)
        switch response {
        case .names(let entries):
            if let first = entries.first {
                return first.filename
            }
            throw RuntimeError.ioFailure(operation: "realpath", path: path, reason: "Empty SFTP realpath response.")
        case .status(let code, let message):
            throw mapStatusError(code: code, message: message, operation: "realpath", path: path)
        default:
            throw RuntimeError.ioFailure(operation: "realpath", path: path, reason: "Unexpected SFTP realpath response.")
        }
    }

    func stat(at path: String, followLinks: Bool) async throws -> FileStat {
        var body = Data()
        SFTPWireCodec.appendString(path, to: &body)
        let response = try await sendRequest(type: followLinks ? .stat : .lstat, payload: body)
        switch response {
        case .attrs(let attrs):
            return attrs.fileStat
        case .status(let code, let message):
            throw mapStatusError(code: code, message: message, operation: followLinks ? "stat" : "lstat", path: path)
        default:
            throw RuntimeError.ioFailure(operation: "stat", path: path, reason: "Unexpected SFTP response.")
        }
    }

    func exists(at path: String) async -> Bool {
        (try? await stat(at: path, followLinks: false)) != nil
    }

    func readFile(at path: String) async throws -> Data {
        let info = try await stat(at: path, followLinks: true)
        if info.kind == .directory {
            throw RuntimeError.isDirectory(path: path)
        }
        if info.size > UInt64(Self.maxReadBytes) {
            throw RuntimeError.ioFailure(
                operation: "readFile",
                path: path,
                reason: "Remote file exceeds maximum in-memory read limit (\(Self.maxReadBytes) bytes)."
            )
        }

        let handle = try await openFile(path: path, flags: [.read])
        do {
            var result = Data()
            if info.size > 0 {
                result.reserveCapacity(Int(info.size))
            }

            var offset: UInt64 = 0
            while true {
                var body = Data()
                SFTPWireCodec.appendBytes(handle, to: &body)
                SFTPWireCodec.appendUInt64(offset, to: &body)
                SFTPWireCodec.appendUInt32(UInt32(Self.chunkSize), to: &body)
                let response = try await sendRequest(type: .read, payload: body)
                switch response {
                case .data(let chunk):
                    if chunk.isEmpty {
                        await closeHandleSilently(handle)
                        return result
                    }
                    if result.count + chunk.count > Self.maxReadBytes {
                        throw RuntimeError.ioFailure(
                            operation: "readFile",
                            path: path,
                            reason: "Remote file exceeded maximum in-memory read limit (\(Self.maxReadBytes) bytes)."
                        )
                    }
                    result.append(chunk)
                    offset += UInt64(chunk.count)
                case .status(let code, let message):
                    if code == SFTPStatusCode.eof.rawValue {
                        await closeHandleSilently(handle)
                        return result
                    }
                    throw mapStatusError(code: code, message: message, operation: "readFile", path: path)
                default:
                    throw RuntimeError.ioFailure(operation: "readFile", path: path, reason: "Unexpected SFTP read response.")
                }
            }
        } catch {
            await closeHandleSilently(handle)
            throw error
        }
    }

    func writeFile(_ data: Data, at path: String, createIntermediateDirectories: Bool) async throws {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(path)
        let parentDir = Self.parentDirectory(of: normalized)
        if createIntermediateDirectories && parentDir != "/" {
            try await createDirectory(at: parentDir, withIntermediateDirectories: true)
        }

        let existingLstat = try? await stat(at: normalized, followLinks: false)
        let shouldWriteInPlace: Bool = {
            guard let existing = existingLstat else { return false }
            // Preserve symlink targets and avoid destructive delete-then-rename when server lacks posix-rename.
            return existing.kind == .symbolicLink || !supportsPosixRename
        }()

        if shouldWriteInPlace {
            let handle = try await openFile(path: normalized, flags: [.write, .creat, .trunc])
            var handleClosed = false
            do {
                try await writeChunks(data, to: handle, reportedPath: normalized)
                try await closeHandle(handle, path: normalized)
                handleClosed = true
            } catch {
                if !handleClosed {
                    await closeHandleSilently(handle)
                }
                throw error
            }
            return
        }

        let preservedPermissions: UInt16? = {
            guard let existing = existingLstat, existing.permissions != 0 else { return nil }
            return existing.permissions
        }()

        let tempName = ".miniharness.tmp.\(UUID().uuidString.lowercased())"
        let tempPath = parentDir == "/" ? "/\(tempName)" : "\(parentDir)/\(tempName)"

        let handle = try await openFile(
            path: tempPath,
            flags: [.write, .creat, .excl],
            permissions: preservedPermissions
        )
        var handleClosed = false
        do {
            try await writeChunks(data, to: handle, reportedPath: normalized)
            try await closeHandle(handle, path: tempPath)
            handleClosed = true
            try await renameItem(from: tempPath, to: normalized)
        } catch {
            if !handleClosed {
                await closeHandleSilently(handle)
            }
            try? await removeFileOnly(at: tempPath)
            throw error
        }
    }

    private func writeChunks(_ data: Data, to handle: Data, reportedPath: String) async throws {
        var offset: UInt64 = 0
        while Int(offset) < data.count {
            let start = Int(offset)
            let end = min(data.count, start + Self.chunkSize)
            let slice = data.subdata(in: start..<end)
            var body = Data()
            SFTPWireCodec.appendBytes(handle, to: &body)
            SFTPWireCodec.appendUInt64(offset, to: &body)
            SFTPWireCodec.appendBytes(slice, to: &body)
            let resp = try await sendRequest(type: .write, payload: body)
            try expectOK(resp, operation: "writeFile", path: reportedPath)
            offset += UInt64(slice.count)
        }
    }

    func createDirectory(at path: String, withIntermediateDirectories: Bool) async throws {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(path)
        if normalized == "/" { return }

        if withIntermediateDirectories {
            let parts = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            var current = ""
            for part in parts {
                current += "/\(part)"
                do {
                    let existing = try await stat(at: current, followLinks: true)
                    if existing.kind == .directory { continue }
                    throw RuntimeError.notDirectory(path: current)
                } catch RuntimeError.fileNotFound {
                    do {
                        try await mkdirSingle(at: current)
                    } catch {
                        // Handle concurrent mkdir race idempotently if another writer created it.
                        if let raced = try? await stat(at: current, followLinks: true), raced.kind == .directory {
                            continue
                        }
                        throw error
                    }
                }
            }
        } else {
            try await mkdirSingle(at: normalized)
        }
    }

    func listDirectory(at path: String) async throws -> [FileEntry] {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(path)
        let dirStat = try await stat(at: normalized, followLinks: true)
        guard dirStat.kind == .directory else {
            throw RuntimeError.notDirectory(path: normalized)
        }

        var openBody = Data()
        SFTPWireCodec.appendString(normalized, to: &openBody)
        let openResp = try await sendRequest(type: .opendir, payload: openBody)
        let handle: Data
        switch openResp {
        case .handle(let h):
            handle = h
        case .status(let code, let message):
            throw mapStatusError(code: code, message: message, operation: "listDirectory", path: normalized)
        default:
            throw RuntimeError.ioFailure(operation: "listDirectory", path: normalized, reason: "Unexpected opendir response.")
        }

        do {
            var entries: [FileEntry] = []
            while true {
                var body = Data()
                SFTPWireCodec.appendBytes(handle, to: &body)
                let resp = try await sendRequest(type: .readdir, payload: body)
                switch resp {
                case .names(let batch):
                    for item in batch {
                        if item.filename == "." || item.filename == ".." { continue }
                        let childPath = normalized == "/" ? "/\(item.filename)" : "\(normalized)/\(item.filename)"
                        entries.append(
                            FileEntry(name: item.filename, guestPath: childPath, stat: item.fileStat)
                        )
                    }
                case .status(let code, let message):
                    if code == SFTPStatusCode.eof.rawValue {
                        await closeHandleSilently(handle)
                        return entries.sorted { $0.name < $1.name }
                    }
                    throw mapStatusError(code: code, message: message, operation: "listDirectory", path: normalized)
                default:
                    throw RuntimeError.ioFailure(operation: "listDirectory", path: normalized, reason: "Unexpected readdir response.")
                }
            }
        } catch {
            await closeHandleSilently(handle)
            throw error
        }
    }

    func removeItem(at path: String) async throws {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(path)
        if normalized == "/" {
            throw RuntimeError.pathEscapeDenied(path: path, reason: "Cannot remove root directory '/'.")
        }
        let info = try await stat(at: normalized, followLinks: false)
        try await removeItemKnownKind(at: normalized, kind: info.kind, depth: 0)
    }

    private func removeItemKnownKind(at normalized: String, kind: FileEntryKind, depth: Int) async throws {
        guard depth <= 64 else {
            throw RuntimeError.ioFailure(operation: "removeItem", path: normalized, reason: "Directory nesting depth exceeded limit.")
        }
        if kind == .directory {
            let children = try await listDirectory(at: normalized)
            for child in children {
                try await removeItemKnownKind(at: child.guestPath, kind: child.stat.kind, depth: depth + 1)
            }
            var body = Data()
            SFTPWireCodec.appendString(normalized, to: &body)
            let resp = try await sendRequest(type: .rmdir, payload: body)
            try expectOK(resp, operation: "removeItem", path: normalized)
        } else {
            try await removeFileOnly(at: normalized)
        }
    }

    func renameItem(from sourcePath: String, to destinationPath: String) async throws {
        let src = GuestPathResolver.normalizeLexicalAbsolutePath(sourcePath)
        let dst = GuestPathResolver.normalizeLexicalAbsolutePath(destinationPath)

        if supportsPosixRename {
            var body = Data()
            SFTPWireCodec.appendString("posix-rename@openssh.com", to: &body)
            SFTPWireCodec.appendString(src, to: &body)
            SFTPWireCodec.appendString(dst, to: &body)
            let resp = try await sendRequest(type: .extended, payload: body)
            try expectOK(resp, operation: "moveItem", path: src)
            return
        }

        var body = Data()
        SFTPWireCodec.appendString(src, to: &body)
        SFTPWireCodec.appendString(dst, to: &body)
        let resp = try await sendRequest(type: .rename, payload: body)
        try expectOK(resp, operation: "moveItem", path: src)
    }

    // MARK: - Low-Level Request/Response Framing

    private func openFile(
        path: String,
        flags: SFTPOpenFlags,
        permissions: UInt16? = nil
    ) async throws -> Data {
        var body = Data()
        SFTPWireCodec.appendString(path, to: &body)
        SFTPWireCodec.appendUInt32(flags.rawValue, to: &body)
        body.append(SFTPWireCodec.encodeAttrs(permissions: permissions))
        let resp = try await sendRequest(type: .open, payload: body)
        switch resp {
        case .handle(let handle):
            return handle
        case .status(let code, let message):
            throw mapStatusError(code: code, message: message, operation: "open", path: path)
        default:
            throw RuntimeError.ioFailure(operation: "open", path: path, reason: "Unexpected SFTP open response.")
        }
    }

    private func closeHandle(_ handle: Data, path: String) async throws {
        var body = Data()
        SFTPWireCodec.appendBytes(handle, to: &body)
        let resp = try await sendRequest(type: .close, payload: body)
        try expectOK(resp, operation: "close", path: path)
    }

    private func closeHandleSilently(_ handle: Data) async {
        guard !isClosed else { return }
        var body = Data()
        SFTPWireCodec.appendBytes(handle, to: &body)
        _ = try? await sendRequest(type: .close, payload: body, timeout: .seconds(5))
    }

    private func mkdirSingle(at path: String) async throws {
        var body = Data()
        SFTPWireCodec.appendString(path, to: &body)
        body.append(SFTPWireCodec.encodeAttrs())
        let resp = try await sendRequest(type: .mkdir, payload: body)
        try expectOK(resp, operation: "createDirectory", path: path)
    }

    private func removeFileOnly(at path: String) async throws {
        var body = Data()
        SFTPWireCodec.appendString(path, to: &body)
        let resp = try await sendRequest(type: .remove, payload: body)
        try expectOK(resp, operation: "removeItem", path: path)
    }

    private func sendRequest(
        type: SFTPPacketType,
        payload: Data,
        timeout: Duration = SSHSFTPClient.defaultRPCTimeout
    ) async throws -> SFTPResponse {
        guard !isClosed else {
            throw RuntimeError.connectionLost(reason: "SFTP transport is closed.")
        }
        guard isInitialized else {
            throw RuntimeError.notReady(currentState: .uninitialized)
        }
        try Task.checkCancellation()

        let reqID = nextRequestID
        nextRequestID &+= 1
        if nextRequestID == 0 { nextRequestID = 1 }

        var fullBody = Data(capacity: 4 + payload.count)
        SFTPWireCodec.appendUInt32(reqID, to: &fullBody)
        fullBody.append(payload)
        let frame = SFTPWireCodec.frame(type: type, body: fullBody)

        // Write strictly in actor order before registering continuation.
        try await transport.send(frame)
        guard !isClosed else {
            throw RuntimeError.connectionLost(reason: "SFTP transport closed while sending request.")
        }
        try Task.checkCancellation()

        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
                await self?.failPending(id: reqID, with: RuntimeError.timedOut(after: timeout))
            } catch {}
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            try await self.awaitPendingResponse(id: reqID)
        } onCancel: {
            Task { [weak self] in
                await self?.failPending(id: reqID, with: CancellationError())
            }
        }
    }

    private func awaitPendingResponse(id reqID: UInt32) async throws -> SFTPResponse {
        if let early = earlyResponses.removeValue(forKey: reqID) {
            return early
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SFTPResponse, Error>) in
            if isClosed {
                continuation.resume(throwing: RuntimeError.connectionLost(reason: "SFTP transport is closed."))
            } else {
                pending[reqID] = continuation
            }
        }
    }

    private func runReadLoop(stream: AsyncThrowingStream<Data, Error>) async {
        var buffer = Data()
        var readOffset = 0
        do {
            for try await chunk in stream {
                if Task.isCancelled { break }
                buffer.append(chunk)
                while (buffer.count - readOffset) >= 4 {
                    let base = buffer.index(buffer.startIndex, offsetBy: readOffset)
                    let b0 = UInt32(buffer[base])
                    let b1 = UInt32(buffer[base + 1])
                    let b2 = UInt32(buffer[base + 2])
                    let b3 = UInt32(buffer[base + 3])
                    let packetLen = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
                    guard packetLen > 0, packetLen <= 32 * 1024 * 1024 else {
                        throw RuntimeError.ioFailure(operation: "sftp.frame", path: nil, reason: "Invalid SFTP packet length \(packetLen).")
                    }
                    guard (buffer.count - readOffset) >= 4 + packetLen else { break }
                    let bodyStart = base + 4
                    let packetEnd = bodyStart + packetLen
                    let packet = Data(buffer[bodyStart..<packetEnd])
                    readOffset += 4 + packetLen
                    try handlePacket(packet)
                }
                if readOffset == buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                    readOffset = 0
                } else if readOffset >= Self.bufferCompactThreshold {
                    let startIdx = buffer.index(buffer.startIndex, offsetBy: readOffset)
                    buffer = Data(buffer[startIdx...])
                    readOffset = 0
                }
            }
            if !isClosed {
                isClosed = true
                failAll(with: RuntimeError.connectionLost(reason: "SFTP stream reached EOF."))
                onClosed?()
            }
        } catch {
            if !isClosed {
                isClosed = true
                failAll(with: error)
                onClosed?()
            }
        }
    }

    private func handlePacket(_ packet: Data) throws {
        var reader = SFTPWireCodec.Reader(packet)
        let rawType = try reader.readUInt8()

        if rawType == SFTPPacketType.version.rawValue {
            let version = try reader.readUInt32()
            var exts: [String: String] = [:]
            while reader.remaining >= 8 {
                let name = try reader.readString()
                let value = try reader.readString()
                exts[name] = value
            }
            if let cont = versionContinuation {
                versionContinuation = nil
                cont.resume(returning: (version, exts))
            } else if !isInitialized {
                earlyVersionResponse = (version, exts)
            }
            return
        }

        let reqID = try reader.readUInt32()

        // Decode inside do/catch so a malformed/truncated packet ALWAYS resumes `continuation`
        // before propagating the framing error to `runReadLoop`.
        let response: SFTPResponse
        do {
            switch SFTPPacketType(rawValue: rawType) {
            case .status:
                let code = try reader.readUInt32()
                let message = reader.remaining >= 4 ? (try reader.readString()) : ""
                response = .status(code: code, message: message)
            case .handle:
                let handle = try reader.readBytes()
                response = .handle(handle)
            case .data:
                let payload = try reader.readBytes()
                response = .data(payload)
            case .name:
                let count = try reader.readUInt32()
                var items: [SFTPNameEntry] = []
                items.reserveCapacity(Int(min(count, 4096)))
                for _ in 0..<count {
                    let filename = try reader.readString()
                    let longname = try reader.readString()
                    let attrs = try reader.readAttributes()
                    items.append(SFTPNameEntry(filename: filename, longname: longname, attributes: attrs))
                }
                response = .names(items)
            case .attrs:
                let attrs = try reader.readAttributes()
                response = .attrs(attrs)
            case .extendedReply:
                response = .extendedReply(reader.readRemainingData())
            default:
                throw RuntimeError.ioFailure(
                    operation: "sftp.decode",
                    path: nil,
                    reason: "Unsupported SFTP response type \(rawType)."
                )
            }
        } catch {
            if let continuation = pending.removeValue(forKey: reqID) {
                continuation.resume(throwing: error)
            }
            throw error
        }

        if let continuation = pending.removeValue(forKey: reqID) {
            continuation.resume(returning: response)
        } else if earlyResponses.count < 64 {
            earlyResponses[reqID] = response
        }
    }

    private func expectOK(_ response: SFTPResponse, operation: String, path: String) throws {
        if case .status(let code, let message) = response {
            guard code == SFTPStatusCode.ok.rawValue else {
                throw mapStatusError(code: code, message: message, operation: operation, path: path)
            }
            return
        }
        throw RuntimeError.ioFailure(operation: operation, path: path, reason: "Expected SFTP status response.")
    }

    private func mapStatusError(code: UInt32, message: String, operation: String, path: String) -> RuntimeError {
        switch SFTPStatusCode(rawValue: code) {
        case .noSuchFile:
            return .fileNotFound(path: path)
        case .permissionDenied:
            return .ioFailure(
                operation: operation,
                path: path,
                reason: message.isEmpty ? "Permission denied." : "Permission denied: \(message)"
            )
        case .noConnection, .connectionLost:
            return .connectionLost(reason: message.isEmpty ? "SFTP connection lost." : message)
        default:
            return .ioFailure(
                operation: operation,
                path: path,
                reason: message.isEmpty ? "SFTP status code \(code)" : message
            )
        }
    }

    private func failVersion(with error: Error) {
        if let cont = versionContinuation {
            versionContinuation = nil
            cont.resume(throwing: error)
        }
    }

    private func failPending(id: UInt32, with error: Error) {
        if let cont = pending.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func failAll(with error: Error) {
        failVersion(with: error)
        let all = pending
        pending.removeAll()
        for (_, cont) in all {
            cont.resume(throwing: error)
        }
    }

    private static func parentDirectory(of normalizedPath: String) -> String {
        guard normalizedPath != "/" else { return "/" }
        let url = URL(fileURLWithPath: normalizedPath).deletingLastPathComponent()
        return GuestPathResolver.normalizeLexicalAbsolutePath(url.path)
    }
}
