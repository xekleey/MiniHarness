import Compression
import Darwin
import Foundation

/// Persisted metadata for `<AppSupport>/MiniHarness/microterm/data.ext4`.
struct MicrotermSparseDiskMetadata: Codable, Sendable, Equatable {
    static let currentSeedFormatVersion = 2
    static let defaultLogicalCapacityBytes: Int64 = 32 * 1024 * 1024 * 1024

    let uid: String
    let sizeBytes: Int64
    let blockSize: Int
    let seedFormatVersion: Int
    var generation: Int64

    init(
        uid: String,
        sizeBytes: Int64,
        blockSize: Int,
        seedFormatVersion: Int = MicrotermSparseDiskMetadata.currentSeedFormatVersion,
        generation: Int64 = 0
    ) {
        self.uid = uid
        self.sizeBytes = sizeBytes
        self.blockSize = blockSize
        self.seedFormatVersion = seedFormatVersion
        self.generation = generation
    }
}

enum MicrotermSparseDiskError: Error, Sendable, Equatable, LocalizedError {
    case notInitialized
    case staleGeneration(expected: UInt64, actual: UInt64)
    case invalidRange(offset: Int64, length: Int, diskSize: Int64)
    case invalidSeedImage(reason: String)
    case posixFailure(operation: String, errnoCode: Int32)

    var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "Microterm persistent data disk is not initialized."
        case let .staleGeneration(expected, actual):
            return "Microterm disk I/O rejected for stale generation \(actual) (active: \(expected))."
        case let .invalidRange(offset, length, diskSize):
            return "Microterm disk I/O range [\(offset), +\(length)) is out of bounds for disk size \(diskSize)."
        case .invalidSeedImage(let reason):
            return "Microterm sparse disk template invalid: \(reason)"
        case let .posixFailure(operation, code):
            return "Microterm disk \(operation) failed with POSIX errno \(code) (\(String(cString: strerror(code))))."
        }
    }
}

/// Host-backed sparse ext4 block device store (`<AppSupport>/MiniHarness/microterm/data.ext4`).
///
/// Guarantees:
/// - **Generation barrier (`GenerationGate`)**: validates `generation` inside the serial I/O queue so
///   late callbacks from a revoked WebContent generation can never corrupt a newly reset/re-seeded disk.
/// - **Crash-safe atomic seeding**: writes into `.data.ext4.seed-<uuid>`, `fsync`s, atomically renames
///   into `data.ext4`, and atomically writes `disk-meta.json`.
/// - **iCloud backup exclusion**: excluded from iCloud backups (`isExcludedFromBackup = true`).
final class MicrotermSparseDiskStore: @unchecked Sendable {
    let microtermDirectoryURL: URL
    let diskImageURL: URL
    let metadataURL: URL

    private let queue = DispatchQueue(label: "dev.miniharness.microterm.disk", qos: .userInitiated)
    private let gate = GenerationGate(initialGeneration: 1, accepting: true)
    private var fileDescriptor: Int32 = -1
    private var metadata: MicrotermSparseDiskMetadata?
    private var flushSequence: UInt64 = 0
    private var dirtySinceLastFlush: Bool = false
    private var metadataNeedsPersist: Bool = false

    init(microtermDirectoryURL: URL) {
        self.microtermDirectoryURL = microtermDirectoryURL.standardizedFileURL
        self.diskImageURL = self.microtermDirectoryURL.appendingPathComponent("data.ext4", isDirectory: false)
        self.metadataURL = self.microtermDirectoryURL.appendingPathComponent("disk-meta.json", isDirectory: false)
    }

    deinit {
        closeLocked()
    }

    var isDiskPresentOnHost: Bool {
        queue.sync {
            let fm = FileManager.default
            return fm.fileExists(atPath: diskImageURL.path) && fm.fileExists(atPath: metadataURL.path)
        }
    }

    func activateGeneration(_ generation: UInt64) {
        queue.sync {
            gate.activate(generation)
            cleanupOrphanSeedFilesLocked()
        }
    }

    func revokeGenerationAndDrain(_ generation: UInt64) {
        queue.sync {
            if gate.currentGeneration == generation {
                gate.revoke(generation)
                closeLocked()
            }
        }
    }

    func currentMetadata() -> MicrotermSparseDiskMetadata? {
        queue.sync {
            if let metadata, metadata.seedFormatVersion == MicrotermSparseDiskMetadata.currentSeedFormatVersion {
                return metadata
            }
            guard let loaded = loadMetadataLocked(),
                  loaded.seedFormatVersion == MicrotermSparseDiskMetadata.currentSeedFormatVersion else {
                return nil
            }
            return loaded
        }
    }

    /// True sparse APFS allocated footprint on host disk.
    func allocatedBytesOnDisk() -> Int64 {
        queue.sync {
            guard let values = try? diskImageURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]) else {
                return 0
            }
            return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
    }

    func openExistingIfPresent(generation: UInt64? = nil) throws -> MicrotermSparseDiskMetadata? {
        try queue.sync {
            try verifyGenerationLocked(generation)
            cleanupOrphanSeedFilesLocked()
            let fm = FileManager.default
            guard fm.fileExists(atPath: diskImageURL.path),
                  let loaded = loadMetadataLocked(),
                  loaded.seedFormatVersion == MicrotermSparseDiskMetadata.currentSeedFormatVersion,
                  loaded.sizeBytes > 0,
                  loaded.blockSize >= 512 else {
                return nil
            }
            try ensureOpenLocked()
            self.metadata = loaded
            return loaded
        }
    }

    /// Ensures a valid sparse `data.ext4` exists on disk, seeding atomically from `mtsparse.gz` if absent.
    @discardableResult
    func ensureDiskSeeded(fromGzippedTemplateURL templateURL: URL, generation: UInt64? = nil) throws -> MicrotermSparseDiskMetadata {
        if let existing = try openExistingIfPresent(generation: generation) {
            return existing
        }
        let gzData = try Data(contentsOf: templateURL)
        let rawSparse = try Self.gunzip(gzData)
        let parsed = try Self.parseMTSparse(rawSparse)
        return try seedSparseBlocks(
            diskSize: parsed.diskSize,
            blockSize: parsed.blockSize,
            blocks: parsed.blocks,
            generation: generation
        )
    }

    func seedSparseBlocks(
        diskSize: Int64,
        blockSize: Int,
        blocks: [(offset: Int64, data: Data)],
        generation: UInt64? = nil
    ) throws -> MicrotermSparseDiskMetadata {
        try queue.sync {
            try verifyGenerationLocked(generation)
            guard diskSize > 0, blockSize >= 512 else {
                throw MicrotermSparseDiskError.invalidSeedImage(reason: "Invalid diskSize/blockSize.")
            }
            closeLocked()

            let fm = FileManager.default
            try fm.createDirectory(at: microtermDirectoryURL, withIntermediateDirectories: true)
            Self.excludeFromBackup(microtermDirectoryURL)
            cleanupOrphanSeedFilesLocked()

            let tempURL = microtermDirectoryURL.appendingPathComponent(
                ".data.ext4.seed-\(UUID().uuidString.lowercased())",
                isDirectory: false
            )
            let fd = Darwin.open(tempURL.path, O_RDWR | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
            guard fd >= 0 else {
                throw MicrotermSparseDiskError.posixFailure(operation: "open(seed)", errnoCode: errno)
            }

            do {
                if Darwin.ftruncate(fd, off_t(diskSize)) != 0 {
                    throw MicrotermSparseDiskError.posixFailure(operation: "ftruncate", errnoCode: errno)
                }
                for block in blocks {
                    guard block.offset >= 0, block.offset + Int64(block.data.count) <= diskSize else {
                        throw MicrotermSparseDiskError.invalidRange(
                            offset: block.offset,
                            length: block.data.count,
                            diskSize: diskSize
                        )
                    }
                    if !block.data.isEmpty {
                        try Self.pwriteAll(fd: fd, offset: block.offset, data: block.data)
                    }
                }
                if Darwin.fsync(fd) != 0 {
                    throw MicrotermSparseDiskError.posixFailure(operation: "fsync(seed)", errnoCode: errno)
                }
                Darwin.close(fd)
            } catch {
                Darwin.close(fd)
                try? fm.removeItem(at: tempURL)
                throw error
            }

            let renameRC = tempURL.path.withCString { src in
                diskImageURL.path.withCString { dst in
                    Darwin.rename(src, dst)
                }
            }
            guard renameRC == 0 else {
                let err = errno
                try? fm.removeItem(at: tempURL)
                throw MicrotermSparseDiskError.posixFailure(operation: "rename(seed)", errnoCode: err)
            }
            Self.excludeFromBackup(diskImageURL)

            let created = MicrotermSparseDiskMetadata(
                uid: UUID().uuidString.lowercased(),
                sizeBytes: diskSize,
                blockSize: blockSize,
                seedFormatVersion: MicrotermSparseDiskMetadata.currentSeedFormatVersion,
                generation: 1
            )
            try persistMetadataLocked(created)
            self.metadata = created
            self.flushSequence = 0
            self.dirtySinceLastFlush = false
            self.metadataNeedsPersist = false
            try ensureOpenLocked()
            return created
        }
    }

    func read(offset: Int64, length: Int, generation: UInt64? = nil) throws -> Data {
        try queue.sync {
            try verifyGenerationLocked(generation)
            guard let meta = metadata ?? loadMetadataLocked() else {
                throw MicrotermSparseDiskError.notInitialized
            }
            guard offset >= 0, length >= 0, offset + Int64(length) <= meta.sizeBytes else {
                throw MicrotermSparseDiskError.invalidRange(offset: offset, length: length, diskSize: meta.sizeBytes)
            }
            if length == 0 { return Data() }
            try ensureOpenLocked()

            var buffer = Data(count: length)
            try buffer.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var totalRead = 0
                while totalRead < length {
                    let rc = Darwin.pread(
                        fileDescriptor,
                        base.advanced(by: totalRead),
                        length - totalRead,
                        off_t(offset + Int64(totalRead))
                    )
                    if rc < 0 {
                        if errno == EINTR { continue }
                        throw MicrotermSparseDiskError.posixFailure(operation: "pread", errnoCode: errno)
                    }
                    if rc == 0 {
                        memset(base.advanced(by: totalRead), 0, length - totalRead)
                        break
                    }
                    totalRead += rc
                }
            }
            return buffer
        }
    }

    func write(offset: Int64, data: Data, generation: UInt64? = nil) throws {
        try queue.sync {
            try verifyGenerationLocked(generation)
            guard let meta = metadata ?? loadMetadataLocked() else {
                throw MicrotermSparseDiskError.notInitialized
            }
            guard offset >= 0, offset + Int64(data.count) <= meta.sizeBytes else {
                throw MicrotermSparseDiskError.invalidRange(offset: offset, length: data.count, diskSize: meta.sizeBytes)
            }
            if data.isEmpty { return }
            try ensureOpenLocked()
            try Self.pwriteAll(fd: fileDescriptor, offset: offset, data: data)
            dirtySinceLastFlush = true
        }
    }

    @discardableResult
    func flush(generation: UInt64? = nil) throws -> UInt64 {
        try queue.sync {
            try verifyGenerationLocked(generation)
            guard var meta = metadata ?? loadMetadataLocked() else {
                throw MicrotermSparseDiskError.notInitialized
            }
            try ensureOpenLocked()
            if Darwin.fsync(fileDescriptor) != 0 {
                throw MicrotermSparseDiskError.posixFailure(operation: "fsync", errnoCode: errno)
            }
            if dirtySinceLastFlush {
                meta.generation += 1
                self.metadata = meta
                dirtySinceLastFlush = false
                metadataNeedsPersist = true
            }
            flushSequence &+= 1
            return flushSequence
        }
    }

    func persistMetadataIfNeeded() {
        queue.sync {
            if metadataNeedsPersist, let meta = metadata {
                try? persistMetadataLocked(meta)
                metadataNeedsPersist = false
            }
        }
    }

    func reset() throws {
        try queue.sync {
            let nextGen = gate.advanceAndActivate()
            gate.revoke(nextGen)
            closeLocked()
            cleanupOrphanSeedFilesLocked()

            let fm = FileManager.default
            if fm.fileExists(atPath: diskImageURL.path) {
                try fm.removeItem(at: diskImageURL)
            }
            if fm.fileExists(atPath: metadataURL.path) {
                try fm.removeItem(at: metadataURL)
            }
            metadata = nil
            flushSequence = 0
            dirtySinceLastFlush = false
            metadataNeedsPersist = false
            gate.activate(nextGen)
        }
    }

    // MARK: - mtsparse & gzip Decoding

    /// Parses Microterm sparse ext4 template (`MTSPARSE` v1):
    /// Header (24 bytes):
    ///   [0..<8]   ASCII magic "MTSPARSE"
    ///   [8..<12]  u32 LE format version (must be 1)
    ///   [12..<20] u64 LE logical disk size in bytes
    ///   [20..<24] u32 LE chunk count
    /// Followed by `chunkCount` entries of `(u64 LE byteOffset, u32 LE byteLen, bytes[byteLen])`.
    static func parseMTSparse(_ data: Data) throws -> (diskSize: Int64, blockSize: Int, blocks: [(offset: Int64, data: Data)]) {
        guard data.count >= 24 else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Sparse header truncated.")
        }
        let magic = String(decoding: data.prefix(8), as: UTF8.self)
        guard magic == "MTSPARSE" else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Unexpected mtsparse magic '\(magic)'.")
        }

        let version = readU32LE(data, offset: 8)
        guard version == 1 else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Unsupported mtsparse version \(version).")
        }

        let rawLogicalSize = readU64LE(data, offset: 12)
        let chunkCount = Int(readU32LE(data, offset: 20))
        guard rawLogicalSize > 0, rawLogicalSize <= UInt64(Int64.max), chunkCount >= 0 else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Malformed mtsparse dimensions.")
        }
        let logicalSize = Int64(rawLogicalSize)

        var cursor = 24
        var blocks: [(offset: Int64, data: Data)] = []
        blocks.reserveCapacity(chunkCount)
        for _ in 0..<chunkCount {
            guard cursor + 12 <= data.count else {
                throw MicrotermSparseDiskError.invalidSeedImage(reason: "Truncated mtsparse chunk header.")
            }
            let rawOffset = readU64LE(data, offset: cursor)
            let len = Int(readU32LE(data, offset: cursor + 8))
            cursor += 12
            guard rawOffset <= UInt64(Int64.max),
                  len >= 0,
                  cursor + len <= data.count else {
                throw MicrotermSparseDiskError.invalidSeedImage(reason: "Truncated mtsparse chunk payload.")
            }
            let offset = Int64(rawOffset)
            guard offset >= 0, offset <= logicalSize - Int64(len) else {
                throw MicrotermSparseDiskError.invalidSeedImage(reason: "mtsparse chunk exceeds logical disk size.")
            }
            let slice = data.subdata(in: (data.startIndex + cursor)..<(data.startIndex + cursor + len))
            blocks.append((offset, slice))
            cursor += len
        }
        guard cursor == data.count else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Trailing bytes after mtsparse chunks.")
        }
        return (logicalSize, 4096, blocks)
    }

    static func gunzip(_ gz: Data) throws -> Data {
        guard gz.count >= 18, gz[gz.startIndex] == 0x1F, gz[gz.startIndex + 1] == 0x8B else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Invalid gzip header.")
        }
        // Locate RFC 1952 raw deflate stream start
        var idx = gz.startIndex + 10
        let flg = gz[gz.startIndex + 3]
        if (flg & 0x04) != 0 { // FEXTRA
            guard idx + 2 <= gz.endIndex else { throw MicrotermSparseDiskError.invalidSeedImage(reason: "Truncated gzip FEXTRA.") }
            let xlen = Int(gz[idx]) | (Int(gz[idx + 1]) << 8)
            idx += 2 + xlen
        }
        if (flg & 0x08) != 0 { // FNAME
            while idx < gz.endIndex && gz[idx] != 0 { idx += 1 }
            idx += 1
        }
        if (flg & 0x10) != 0 { // FCOMMENT
            while idx < gz.endIndex && gz[idx] != 0 { idx += 1 }
            idx += 1
        }
        if (flg & 0x02) != 0 { // FHCRC
            idx += 2
        }
        guard idx < gz.endIndex - 8 else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Truncated gzip payload.")
        }
        let deflated = gz.subdata(in: idx..<(gz.endIndex - 8))
        return try inflateRaw(deflated)
    }

    private static func inflateRaw(_ deflated: Data) throws -> Data {
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        stream.dst_ptr.deallocate()

        let status = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard status != COMPRESSION_STATUS_ERROR else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Failed to initialize zlib decoder.")
        }
        defer { compression_stream_destroy(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuf.deallocate() }

        try deflated.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = srcBase
            stream.src_size = deflated.count
            while true {
                stream.dst_ptr = dstBuf
                stream.dst_size = chunkSize
                let rc = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    output.append(dstBuf, count: produced)
                }
                if rc == COMPRESSION_STATUS_END {
                    break
                }
                if rc == COMPRESSION_STATUS_ERROR {
                    throw MicrotermSparseDiskError.invalidSeedImage(reason: "Corrupt gzip deflate stream.")
                }
            }
        }
        return output
    }

    // MARK: - Private Helpers (queue-isolated)

    private func verifyGenerationLocked(_ generation: UInt64?) throws {
        let target = generation ?? gate.currentGeneration
        guard gate.isValid(target) else {
            throw MicrotermSparseDiskError.staleGeneration(expected: gate.currentGeneration, actual: target)
        }
    }

    private func ensureOpenLocked() throws {
        if fileDescriptor >= 0 { return }
        let fd = Darwin.open(diskImageURL.path, O_RDWR)
        guard fd >= 0 else {
            throw MicrotermSparseDiskError.posixFailure(operation: "open", errnoCode: errno)
        }
        fileDescriptor = fd
    }

    private func closeLocked() {
        if fileDescriptor >= 0 {
            _ = Darwin.fsync(fileDescriptor)
            Darwin.close(fileDescriptor)
            fileDescriptor = -1
        }
        if metadataNeedsPersist, let meta = metadata {
            try? persistMetadataLocked(meta)
            metadataNeedsPersist = false
        }
    }

    private func cleanupOrphanSeedFilesLocked() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: microtermDirectoryURL.path) else { return }
        for name in items where name.hasPrefix(".data.ext4.seed-") {
            try? fm.removeItem(at: microtermDirectoryURL.appendingPathComponent(name))
        }
    }

    private func loadMetadataLocked() -> MicrotermSparseDiskMetadata? {
        guard let data = try? Data(contentsOf: metadataURL) else { return nil }
        return try? JSONDecoder().decode(MicrotermSparseDiskMetadata.self, from: data)
    }

    private func persistMetadataLocked(_ meta: MicrotermSparseDiskMetadata) throws {
        let data = try JSONEncoder().encode(meta)
        try data.write(to: metadataURL, options: .atomic)
        Self.excludeFromBackup(metadataURL)
    }

    private static func pwriteAll(fd: Int32, offset: Int64, data: Data) throws {
        var totalWritten = 0
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while totalWritten < data.count {
                let rc = Darwin.pwrite(
                    fd,
                    base.advanced(by: totalWritten),
                    data.count - totalWritten,
                    off_t(offset + Int64(totalWritten))
                )
                if rc < 0 {
                    if errno == EINTR { continue }
                    throw MicrotermSparseDiskError.posixFailure(operation: "pwrite", errnoCode: errno)
                }
                totalWritten += rc
            }
        }
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    private static func readU32LE(_ data: Data, offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func readU64LE(_ data: Data, offset: Int) -> UInt64 {
        UInt64(readU32LE(data, offset: offset)) | (UInt64(readU32LE(data, offset: offset + 4)) << 32)
    }
}

/// Host-backed read-only raw block device cache for immutable gzipped Linux rootfs images
/// (`<AppSupport>/MiniHarness/microterm/rootfs-<sha16>.img`).
///
/// Decompresses `debian-trixie.img.gz` once via streaming 64 KiB chunks (keeping Swift memory
/// flat), atomically renames into place, excludes from iCloud backup, and serves guest virtio-blk
/// reads via `pread` so WebContent never holds a 162 MiB `Uint8Array` in JS heap memory.
final class MicrotermReadOnlyImageStore: @unchecked Sendable {
    let microtermDirectoryURL: URL

    private let queue = DispatchQueue(label: "dev.miniharness.microterm.rootfs", qos: .userInitiated)
    private let gate = GenerationGate(initialGeneration: 1, accepting: true)
    private var fileDescriptor: Int32 = -1
    private var activeImageURL: URL?
    private var imageSizeBytes: Int64 = 0

    init(microtermDirectoryURL: URL) {
        self.microtermDirectoryURL = microtermDirectoryURL.standardizedFileURL
    }

    deinit {
        closeLocked()
    }

    func activateGeneration(_ generation: UInt64) {
        queue.sync {
            gate.activate(generation)
            cleanupOrphanTempFilesLocked()
        }
    }

    func revokeGenerationAndDrain(_ generation: UInt64) {
        queue.sync {
            if gate.currentGeneration == generation {
                gate.revoke(generation)
                closeLocked()
            }
        }
    }

    func allocatedBytesOnDisk() -> Int64 {
        queue.sync {
            guard let url = activeImageURL ?? findExistingImageURLLocked(),
                  let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]) else {
                return 0
            }
            return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
        }
    }

    /// Ensures the raw rootfs matching `gzipSHA256` is extracted on host disk and opened `O_RDONLY`.
    /// Returns the uncompressed byte length of the image.
    @discardableResult
    func ensureImagePrepared(
        fromGzippedURL gzippedURL: URL,
        gzipSHA256: String,
        generation: UInt64? = nil
    ) throws -> Int64 {
        try queue.sync {
            try verifyGenerationLocked(generation)
            cleanupOrphanTempFilesLocked()

            let prefix = String(gzipSHA256.prefix(16)).lowercased()
            guard !prefix.isEmpty else {
                throw MicrotermSparseDiskError.invalidSeedImage(reason: "Missing rootfs SHA-256 identifier.")
            }

            let fm = FileManager.default
            try fm.createDirectory(at: microtermDirectoryURL, withIntermediateDirectories: true)
            Self.excludeFromBackup(microtermDirectoryURL)

            let targetName = "rootfs-\(prefix).img"
            let targetURL = microtermDirectoryURL.appendingPathComponent(targetName, isDirectory: false)

            if fm.fileExists(atPath: targetURL.path),
               let attrs = try? fm.attributesOfItem(atPath: targetURL.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value,
               size > 0 {
                cleanupStaleImagesLocked(keepingName: targetName)
                if activeImageURL != targetURL || fileDescriptor < 0 {
                    closeLocked()
                    try openReadOnlyLocked(targetURL, sizeBytes: size)
                }
                return size
            }

            closeLocked()
            let tempURL = microtermDirectoryURL.appendingPathComponent(
                ".rootfs.seed-\(UUID().uuidString.lowercased())",
                isDirectory: false
            )
            let outSize: Int64
            do {
                outSize = try Self.streamGunzip(from: gzippedURL, to: tempURL)
                guard outSize > 0 else {
                    throw MicrotermSparseDiskError.invalidSeedImage(reason: "Decompressed rootfs image is empty.")
                }
            } catch {
                try? fm.removeItem(at: tempURL)
                throw error
            }

            let renameRC = tempURL.path.withCString { src in
                targetURL.path.withCString { dst in
                    Darwin.rename(src, dst)
                }
            }
            guard renameRC == 0 else {
                let err = errno
                try? fm.removeItem(at: tempURL)
                throw MicrotermSparseDiskError.posixFailure(operation: "rename(rootfs)", errnoCode: err)
            }
            Self.excludeFromBackup(targetURL)
            cleanupStaleImagesLocked(keepingName: targetName)
            try openReadOnlyLocked(targetURL, sizeBytes: outSize)
            return outSize
        }
    }

    func read(offset: Int64, length: Int, generation: UInt64? = nil) throws -> Data {
        try queue.sync {
            try verifyGenerationLocked(generation)
            guard fileDescriptor >= 0, imageSizeBytes > 0 else {
                throw MicrotermSparseDiskError.notInitialized
            }
            guard offset >= 0, length >= 0, offset + Int64(length) <= imageSizeBytes else {
                throw MicrotermSparseDiskError.invalidRange(offset: offset, length: length, diskSize: imageSizeBytes)
            }
            if length == 0 { return Data() }

            var buffer = Data(count: length)
            try buffer.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var totalRead = 0
                while totalRead < length {
                    let rc = Darwin.pread(
                        fileDescriptor,
                        base.advanced(by: totalRead),
                        length - totalRead,
                        off_t(offset + Int64(totalRead))
                    )
                    if rc < 0 {
                        if errno == EINTR { continue }
                        throw MicrotermSparseDiskError.posixFailure(operation: "pread(rootfs)", errnoCode: errno)
                    }
                    if rc == 0 {
                        memset(base.advanced(by: totalRead), 0, length - totalRead)
                        break
                    }
                    totalRead += rc
                }
            }
            return buffer
        }
    }

    // MARK: - Private Helpers

    private func verifyGenerationLocked(_ generation: UInt64?) throws {
        let target = generation ?? gate.currentGeneration
        guard gate.isValid(target) else {
            throw MicrotermSparseDiskError.staleGeneration(expected: gate.currentGeneration, actual: target)
        }
    }

    private func openReadOnlyLocked(_ url: URL, sizeBytes: Int64) throws {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw MicrotermSparseDiskError.posixFailure(operation: "open(rootfs)", errnoCode: errno)
        }
        self.fileDescriptor = fd
        self.activeImageURL = url
        self.imageSizeBytes = sizeBytes
    }

    private func closeLocked() {
        if fileDescriptor >= 0 {
            Darwin.close(fileDescriptor)
            fileDescriptor = -1
        }
        activeImageURL = nil
        imageSizeBytes = 0
    }

    private func findExistingImageURLLocked() -> URL? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: microtermDirectoryURL.path) else { return nil }
        guard let name = items.first(where: { $0.hasPrefix("rootfs-") && $0.hasSuffix(".img") }) else { return nil }
        return microtermDirectoryURL.appendingPathComponent(name, isDirectory: false)
    }

    private func cleanupOrphanTempFilesLocked() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: microtermDirectoryURL.path) else { return }
        for name in items where name.hasPrefix(".rootfs.seed-") {
            try? fm.removeItem(at: microtermDirectoryURL.appendingPathComponent(name))
        }
    }

    private func cleanupStaleImagesLocked(keepingName: String) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: microtermDirectoryURL.path) else { return }
        for name in items where name.hasPrefix("rootfs-") && name.hasSuffix(".img") && name != keepingName {
            try? fm.removeItem(at: microtermDirectoryURL.appendingPathComponent(name))
        }
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    /// Streams an RFC 1952 gzip file directly to `destURL` in 64 KiB chunks with bounded memory.
    private static func streamGunzip(from sourceURL: URL, to destURL: URL) throws -> Int64 {
        let inFD = Darwin.open(sourceURL.path, O_RDONLY)
        guard inFD >= 0 else {
            throw MicrotermSparseDiskError.posixFailure(operation: "open(rootfs.gz)", errnoCode: errno)
        }
        defer { Darwin.close(inFD) }

        var st = Darwin.stat()
        guard Darwin.fstat(inFD, &st) == 0 else {
            throw MicrotermSparseDiskError.posixFailure(operation: "fstat(rootfs.gz)", errnoCode: errno)
        }
        let totalCompressed = Int64(st.st_size)
        guard totalCompressed >= 18 else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Truncated gzip rootfs.")
        }

        // Parse RFC 1952 gzip header from the first 4 KiB
        let headerReadLen = Int(min(totalCompressed, 4096))
        var headerBuf = Data(count: headerReadLen)
        let gotHeader: Int = try headerBuf.withUnsafeMutableBytes { raw in
            let rc = Darwin.pread(inFD, raw.baseAddress!, headerReadLen, 0)
            guard rc == headerReadLen else {
                throw MicrotermSparseDiskError.posixFailure(operation: "pread(rootfs.gz header)", errnoCode: errno)
            }
            return rc
        }
        guard gotHeader >= 18, headerBuf[0] == 0x1F, headerBuf[1] == 0x8B else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Invalid gzip rootfs header.")
        }

        var idx = 10
        let flg = headerBuf[3]
        if (flg & 0x04) != 0 {
            guard idx + 2 <= gotHeader else { throw MicrotermSparseDiskError.invalidSeedImage(reason: "Truncated gzip FEXTRA.") }
            let xlen = Int(headerBuf[idx]) | (Int(headerBuf[idx + 1]) << 8)
            idx += 2 + xlen
        }
        if (flg & 0x08) != 0 {
            while idx < gotHeader && headerBuf[idx] != 0 { idx += 1 }
            idx += 1
        }
        if (flg & 0x10) != 0 {
            while idx < gotHeader && headerBuf[idx] != 0 { idx += 1 }
            idx += 1
        }
        if (flg & 0x02) != 0 {
            idx += 2
        }
        let deflateStart = Int64(idx)
        let deflateEnd = totalCompressed - 8
        guard deflateStart < deflateEnd else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Truncated gzip rootfs payload.")
        }

        let outFD = Darwin.open(destURL.path, O_RDWR | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard outFD >= 0 else {
            throw MicrotermSparseDiskError.posixFailure(operation: "open(rootfs.seed)", errnoCode: errno)
        }
        defer { Darwin.close(outFD) }

        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        stream.dst_ptr.deallocate()

        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) != COMPRESSION_STATUS_ERROR else {
            throw MicrotermSparseDiskError.invalidSeedImage(reason: "Failed to initialize zlib decoder for rootfs.")
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 64 * 1024
        let srcBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer {
            srcBuf.deallocate()
            dstBuf.deallocate()
        }

        var inOffset = deflateStart
        var totalWritten: Int64 = 0
        stream.src_ptr = UnsafePointer(srcBuf)
        stream.src_size = 0

        while true {
            if stream.src_size == 0 && inOffset < deflateEnd {
                let toRead = Int(min(Int64(chunkSize), deflateEnd - inOffset))
                let n = Darwin.pread(inFD, srcBuf, toRead, off_t(inOffset))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw MicrotermSparseDiskError.posixFailure(operation: "pread(rootfs.gz)", errnoCode: errno)
                }
                if n == 0 {
                    throw MicrotermSparseDiskError.invalidSeedImage(reason: "Unexpected EOF reading gzip rootfs.")
                }
                inOffset += Int64(n)
                stream.src_ptr = UnsafePointer(srcBuf)
                stream.src_size = n
            }

            let flags: Int32 = (inOffset >= deflateEnd) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            stream.dst_ptr = dstBuf
            stream.dst_size = chunkSize
            let rc = compression_stream_process(&stream, flags)
            let produced = chunkSize - stream.dst_size
            if produced > 0 {
                var written = 0
                while written < produced {
                    let w = Darwin.write(outFD, dstBuf.advanced(by: written), produced - written)
                    if w < 0 {
                        if errno == EINTR { continue }
                        throw MicrotermSparseDiskError.posixFailure(operation: "write(rootfs.seed)", errnoCode: errno)
                    }
                    written += w
                }
                totalWritten += Int64(produced)
            }
            if rc == COMPRESSION_STATUS_END {
                break
            }
            if rc == COMPRESSION_STATUS_ERROR {
                throw MicrotermSparseDiskError.invalidSeedImage(reason: "Corrupt gzip deflate stream in rootfs.")
            }
        }

        if Darwin.fsync(outFD) != 0 {
            throw MicrotermSparseDiskError.posixFailure(operation: "fsync(rootfs.seed)", errnoCode: errno)
        }
        return totalWritten
    }
}
