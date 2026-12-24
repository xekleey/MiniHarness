import Foundation
import MiniRuntimeSPI

// MARK: - Content-Addressed Media Cache (KV-Cache Deterministic & Zero SSH Re-Download)

/// Content-addressed LRU cache (in-memory + optional `Library/Caches` disk backing) storing
/// normalized multimodal wire payloads (`LLMImageContent`, `PreparedPDFContent`) keyed strictly
/// by `(sha256, profileKey)`.
///
/// Architectural guarantees:
/// 1. **KV-Cache Stability**: Identical original content (`sha256`) always yields byte-for-byte
///    identical base64 strings across multi-step turns and app restarts.
/// 2. **Zero SSH Round-Trip Re-Download**: When iOS uploads an attachment to a remote SSH host,
///    pre-warming this cache by `sha256` lets `MultimodalContextPipeline` serve the LLM request
///    instantly from local storage without downloading the image back over SFTP.
/// 3. **Bounded Footprint**: Enforces both in-memory (~24 MiB) and disk (~120 MiB) ceilings with
///    atomic file writes and LRU eviction.
public actor ContentAddressedMediaCache {
    public struct Configuration: Sendable, Equatable {
        public let diskDirectory: URL?
        public let maxMemoryBytes: Int
        public let maxDiskBytes: Int

        public init(
            diskDirectory: URL? = nil,
            maxMemoryBytes: Int = 24 * 1_024 * 1_024,
            maxDiskBytes: Int = 120 * 1_024 * 1_024
        ) {
            self.diskDirectory = diskDirectory?.standardizedFileURL
            self.maxMemoryBytes = max(1_024 * 1_024, maxMemoryBytes)
            self.maxDiskBytes = max(4 * 1_024 * 1_024, maxDiskBytes)
        }

        public static let inMemoryOnly = Configuration(diskDirectory: nil)
    }

    private struct MemoryEntry: Sendable {
        let data: Data
        var lastAccessed: UInt64
    }

    public let configuration: Configuration

    private var memoryEntries: [String: MemoryEntry] = [:]
    private var memoryBytesUsed: Int = 0
    private var accessCounter: UInt64 = 0
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(configuration: Configuration = .inMemoryOnly) {
        self.configuration = configuration
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = enc
        self.decoder = JSONDecoder()
        if let dir = configuration.diskDirectory {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // MARK: - Image Cache API

    public func cachedImage(
        sha256: String,
        profile: ImageNormalizationProfile
    ) -> LLMImageContent? {
        let key = Self.cacheKey(sha256: sha256, namespace: profile.profileKey)
        guard let raw = loadRaw(forKey: key) else { return nil }
        return try? decoder.decode(LLMImageContent.self, from: raw)
    }

    public func storeImage(
        _ image: LLMImageContent,
        sha256: String,
        profile: ImageNormalizationProfile
    ) {
        // Strip transient `sourcePath` before caching so identical content shared across paths/sessions
        // deserializes cleanly and callers attach their own `sourcePath`.
        let canonical = LLMImageContent(
            mimeType: image.mimeType,
            dataBase64: image.dataBase64,
            width: image.width,
            height: image.height,
            sourcePath: nil
        )
        guard let raw = try? encoder.encode(canonical) else { return }
        let key = Self.cacheKey(sha256: sha256, namespace: profile.profileKey)
        storeRaw(raw, forKey: key)
    }

    /// Convenience helper used at upload staging time to pre-warm normalized images from disk URL.
    @discardableResult
    public func prewarmImage(
        fromFileAt url: URL,
        sha256: String,
        profile: ImageNormalizationProfile = .standard
    ) -> LLMImageContent? {
        if let existing = cachedImage(sha256: sha256, profile: profile) {
            return existing
        }
        guard let normalized = try? AttachmentIngestor.normalizeImage(fromFileAt: url, profile: profile) else {
            return nil
        }
        storeImage(normalized, sha256: sha256, profile: profile)
        return normalized
    }

    // MARK: - Prepared PDF Cache API

    public func cachedPDF(
        sha256: String,
        includeRasterPages: Bool
    ) -> PreparedPDFContent? {
        let ns = includeRasterPages ? "pdf_v1_raster" : "pdf_v1_text"
        let key = Self.cacheKey(sha256: sha256, namespace: ns)
        guard let raw = loadRaw(forKey: key) else { return nil }
        return try? decoder.decode(PreparedPDFContent.self, from: raw)
    }

    public func storePDF(
        _ prepared: PreparedPDFContent,
        sha256: String,
        includeRasterPages: Bool
    ) {
        let ns = includeRasterPages ? "pdf_v1_raster" : "pdf_v1_text"
        guard let raw = try? encoder.encode(prepared) else { return }
        let key = Self.cacheKey(sha256: sha256, namespace: ns)
        storeRaw(raw, forKey: key)
    }

    /// Raw original PDF bytes cache (bounded by `AttachmentIngestor.maxNativeInlinePDFBytes`) so
    /// SSH-uploaded PDFs do not require an SFTP download when sending native PDF blocks.
    public func cachedOriginalPDFBytes(sha256: String) -> Data? {
        let key = Self.cacheKey(sha256: sha256, namespace: "pdf_raw_v1")
        return loadRaw(forKey: key)
    }

    public func storeOriginalPDFBytes(_ data: Data, sha256: String) {
        guard data.count <= AttachmentIngestor.maxNativeInlinePDFBytes else { return }
        let key = Self.cacheKey(sha256: sha256, namespace: "pdf_raw_v1")
        storeRaw(data, forKey: key)
    }

    public func clearAll() {
        memoryEntries.removeAll()
        memoryBytesUsed = 0
        if let dir = configuration.diskDirectory {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    // MARK: - Internal Storage & Eviction

    private static func cacheKey(sha256: String, namespace: String) -> String {
        let safeHash = sha256.lowercased().filter { $0.isASCII && ($0.isHexDigit) }
        let safeNS = namespace.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return "\(safeHash)_\(safeNS)"
    }

    private func diskURL(forKey key: String) -> URL? {
        configuration.diskDirectory?.appendingPathComponent("\(key).cache", isDirectory: false)
    }

    private func loadRaw(forKey key: String) -> Data? {
        accessCounter &+= 1
        if var existing = memoryEntries[key] {
            existing.lastAccessed = accessCounter
            memoryEntries[key] = existing
            return existing.data
        }
        guard let fileURL = diskURL(forKey: key),
              let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]) else {
            return nil
        }
        // Touch modification date for disk LRU ordering.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
        insertIntoMemory(data, forKey: key)
        return data
    }

    private func storeRaw(_ data: Data, forKey key: String) {
        insertIntoMemory(data, forKey: key)
        if let fileURL = diskURL(forKey: key) {
            if let dir = configuration.diskDirectory {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try? AtomicFileWriter.write(data, to: fileURL)
            pruneDiskIfNeeded()
        }
    }

    private func insertIntoMemory(_ data: Data, forKey key: String) {
        accessCounter &+= 1
        if let prev = memoryEntries.removeValue(forKey: key) {
            memoryBytesUsed = max(0, memoryBytesUsed - prev.data.count)
        }
        // Skip memory retention for single items larger than half the memory cap (still disk-cached).
        guard data.count <= configuration.maxMemoryBytes / 2 else { return }
        memoryEntries[key] = MemoryEntry(data: data, lastAccessed: accessCounter)
        memoryBytesUsed += data.count

        while memoryBytesUsed > configuration.maxMemoryBytes, !memoryEntries.isEmpty {
            guard let oldestKey = memoryEntries.min(by: { $0.value.lastAccessed < $1.value.lastAccessed })?.key else {
                break
            }
            if let removed = memoryEntries.removeValue(forKey: oldestKey) {
                memoryBytesUsed = max(0, memoryBytesUsed - removed.data.count)
            }
        }
    }

    private func pruneDiskIfNeeded() {
        guard let dir = configuration.diskDirectory else { return }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        struct DiskItem {
            let url: URL
            let size: Int
            let modifiedAt: Date
        }

        var items: [DiskItem] = []
        var totalSize = 0
        for url in urls where url.pathExtension == "cache" {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let mod = values?.contentModificationDate ?? .distantPast
            items.append(DiskItem(url: url, size: size, modifiedAt: mod))
            totalSize += size
        }

        guard totalSize > configuration.maxDiskBytes else { return }
        items.sort { $0.modifiedAt < $1.modifiedAt }
        let targetBytes = Int(Double(configuration.maxDiskBytes) * 0.8)
        for item in items {
            guard totalSize > targetBytes else { break }
            try? fm.removeItem(at: item.url)
            totalSize -= item.size
        }
    }
}
