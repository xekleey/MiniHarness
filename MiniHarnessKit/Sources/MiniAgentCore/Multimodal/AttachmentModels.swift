import Foundation
import MiniRuntimeSPI

// MARK: - Canonical Attachment Domain Model

/// Semantic media category assigned authoritatively at ingest time (magic bytes + extension).
public enum AttachmentKind: String, Sendable, Codable, Equatable, Hashable {
    case image
    case pdf
    case text
    case audio
    case video
    case binary
}

/// First-class, lightweight attachment reference shared across:
/// - `UserTurnEvent` (Agent Workspace user prompts)
/// - `ToolResultRecord` / `ToolOutputPayload` (tool-returned images & media artifacts)
/// - `PureChatMessage` (Pure Chat user attachments & remote MCP media)
/// - `DirectACPAgentDriver` (ACP v1 prompt blocks)
///
/// Architecture invariant:
/// Persistence stores ONLY this lightweight metadata + canonical path/URI (never raw base64 blobs).
/// Binary payloads are materialized deterministically on wire via `ContentAddressedMediaCache` + `AttachmentByteSource`.
public struct AttachmentDescriptor: Sendable, Codable, Equatable, Hashable {
    /// Canonical logical/guest path (e.g. `/var/harness/attachments/<sid>/img.jpg`,
    /// `/workspaces/app/plot.png`, remote SSH path, or `purechat-attachment://<chatID>/img.jpg`).
    public let path: String
    /// Sanitized display filename (single path component).
    public let filename: String
    /// Authoritative MIME type (e.g. `image/jpeg`, `image/png`, `application/pdf`, `text/plain`).
    public let mimeType: String
    /// High-level media classification.
    public let kind: AttachmentKind
    /// Original file byte count (`0` only when upgraded from legacy string-only records).
    public let byteCount: Int64
    /// Lowercase hex SHA-256 of the original file bytes (enables content-addressed caching & zero SSH re-download).
    public let sha256: String?
    /// Oriented pixel width for image attachments.
    public let pixelWidth: Int?
    /// Oriented pixel height for image attachments.
    public let pixelHeight: Int?
    /// Page count for PDF attachments.
    public let pageCount: Int?

    public init(
        path: String,
        filename: String? = nil,
        mimeType: String,
        kind: AttachmentKind,
        byteCount: Int64 = 0,
        sha256: String? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        pageCount: Int? = nil
    ) {
        self.path = path
        let resolvedName: String
        if let filename, !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedName = filename
        } else {
            resolvedName = Self.extractFilename(from: path)
        }
        self.filename = resolvedName
        self.mimeType = mimeType
        self.kind = kind
        self.byteCount = max(0, byteCount)
        self.sha256 = sha256
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.pageCount = pageCount
    }

    /// Returns a copy with `path` rewritten (used during session/PureChat fork and workspace rename)
    /// while preserving `sha256`, MIME type, dimensions, and page count intact.
    public func withRewrittenPath(_ newPath: String) -> AttachmentDescriptor {
        AttachmentDescriptor(
            path: newPath,
            filename: filename,
            mimeType: mimeType,
            kind: kind,
            byteCount: byteCount,
            sha256: sha256,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            pageCount: pageCount
        )
    }

    /// Losslessly upgrades a legacy bare POSIX path string into a typed `AttachmentDescriptor`.
    public static func inferredFromLegacyPath(_ rawPath: String) -> AttachmentDescriptor {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = extractFilename(from: trimmed)
        let (mime, kind) = AttachmentIngestor.classifyByFilename(name)
        return AttachmentDescriptor(
            path: trimmed,
            filename: name,
            mimeType: mime,
            kind: kind,
            byteCount: 0,
            sha256: nil,
            pixelWidth: nil,
            pixelHeight: nil,
            pageCount: nil
        )
    }

    /// Compact human-readable metadata label for model prompts and previews.
    public var promptMetadataSummary: String {
        var parts: [String] = [mimeType]
        if let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 {
            parts.append("\(w)x\(h)")
        }
        if let pages = pageCount, pages > 0 {
            parts.append("\(pages)p")
        }
        if byteCount > 0 {
            parts.append(Self.formatByteCount(byteCount))
        }
        return parts.joined(separator: ", ")
    }

    public static func extractFilename(from path: String) -> String {
        if let parsed = WorkspaceStorageLayout.parsePureChatAttachmentURI(path) {
            return parsed.filename
        }
        let last = URL(fileURLWithPath: path).lastPathComponent
        return (last.isEmpty || last == "/") ? path : last
    }

    public static func formatByteCount(_ bytes: Int64) -> String {
        if bytes < 1_024 {
            return "\(bytes) B"
        } else if bytes < 1_024 * 1_024 {
            return String(format: "%.1f KB", Double(bytes) / 1_024.0)
        } else {
            return String(format: "%.1f MB", Double(bytes) / (1_024.0 * 1_024.0))
        }
    }
}

// MARK: - Backward-Compatible Codable Array Helper (Legacy [String] + Structured [AttachmentDescriptor])

/// Decodes either `[AttachmentDescriptor]` or legacy `[String]` attachment arrays transparently.
public enum AttachmentDescriptorCoding {
    public static func decodeArray<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K
    ) throws -> [AttachmentDescriptor] {
        if let descriptors = try? container.decodeIfPresent([AttachmentDescriptor].self, forKey: key) {
            return descriptors
        }
        if let legacyPaths = try? container.decodeIfPresent([String].self, forKey: key) {
            return legacyPaths.map(AttachmentDescriptor.inferredFromLegacyPath)
        }
        return []
    }

    public static func decodeJSONString(_ json: String?) -> [AttachmentDescriptor] {
        guard let json, !json.isEmpty, let data = json.data(using: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        if let descriptors = try? decoder.decode([AttachmentDescriptor].self, from: data) {
            return descriptors
        }
        if let legacy = try? decoder.decode([String].self, from: data) {
            return legacy.map(AttachmentDescriptor.inferredFromLegacyPath)
        }
        return []
    }
}

// MARK: - Attachment Byte Source SPI

public enum AttachmentByteSourceError: Error, Sendable, Equatable, LocalizedError {
    case fileTooLarge(path: String, actualBytes: Int64, maxBytes: Int64)
    case fileNotFound(path: String)
    case unreadable(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .fileTooLarge(let path, let actual, let limit):
            return "Attachment '\(path)' (\(AttachmentDescriptor.formatByteCount(actual))) exceeds the \(AttachmentDescriptor.formatByteCount(limit)) read limit."
        case .fileNotFound(let path):
            return "Attachment '\(path)' does not exist."
        case .unreadable(let path, let reason):
            return "Unable to read attachment '\(path)': \(reason)"
        }
    }
}

/// Runtime-agnostic byte reader decoupling `MultimodalContextPipeline` from local host URLs,
/// iSH VFS, SSH SFTP, and Pure Chat local storage.
public protocol AttachmentByteSource: Sendable {
    func readBytes(at path: String, maxBytes: Int) async throws -> Data
}

/// Reads attachment bytes from an active `SessionFileSystem` (Local iSH or Remote SSH),
/// checking `stat()` size BEFORE pulling remote bytes over SFTP.
public struct SessionFileSystemByteSource: AttachmentByteSource, Sendable {
    public let fileSystem: any SessionFileSystem

    public init(fileSystem: any SessionFileSystem) {
        self.fileSystem = fileSystem
    }

    public func readBytes(at path: String, maxBytes: Int) async throws -> Data {
        do {
            if let stat = try? await fileSystem.stat(at: path, followLinks: true) {
                if stat.size > UInt64(maxBytes) {
                    throw AttachmentByteSourceError.fileTooLarge(
                        path: path,
                        actualBytes: Int64(min(stat.size, UInt64(Int64.max))),
                        maxBytes: Int64(maxBytes)
                    )
                }
            }
            let data = try await fileSystem.readFile(at: path)
            if data.count > maxBytes {
                throw AttachmentByteSourceError.fileTooLarge(
                    path: path,
                    actualBytes: Int64(data.count),
                    maxBytes: Int64(maxBytes)
                )
            }
            return data
        } catch let err as AttachmentByteSourceError {
            throw err
        } catch let runtimeErr as RuntimeError {
            if case .fileNotFound = runtimeErr {
                throw AttachmentByteSourceError.fileNotFound(path: path)
            }
            throw AttachmentByteSourceError.unreadable(path: path, reason: runtimeErr.localizedDescription)
        } catch {
            throw AttachmentByteSourceError.unreadable(path: path, reason: error.localizedDescription)
        }
    }
}

/// Reads Pure Chat attachments strictly from `WorkspaceStorageLayout.pureChatAttachmentsRootDirectory`
/// via container-relocation-safe `purechat-attachment://` URIs (zero ExecutionRuntime coupling).
public struct PureChatAttachmentByteSource: AttachmentByteSource, Sendable {
    public let storageLayout: WorkspaceStorageLayout

    public init(storageLayout: WorkspaceStorageLayout) {
        self.storageLayout = storageLayout
    }

    public func readBytes(at path: String, maxBytes: Int) async throws -> Data {
        let hostURL: URL
        do {
            hostURL = try storageLayout.resolvePureChatAttachmentHostURL(for: path)
        } catch {
            throw AttachmentByteSourceError.unreadable(path: path, reason: error.localizedDescription)
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: hostURL.path) else {
            throw AttachmentByteSourceError.fileNotFound(path: path)
        }
        if let attrs = try? fm.attributesOfItem(atPath: hostURL.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > Int64(maxBytes) {
            throw AttachmentByteSourceError.fileTooLarge(
                path: path,
                actualBytes: size.int64Value,
                maxBytes: Int64(maxBytes)
            )
        }

        do {
            let data = try Data(contentsOf: hostURL, options: [.mappedIfSafe])
            if data.count > maxBytes {
                throw AttachmentByteSourceError.fileTooLarge(
                    path: path,
                    actualBytes: Int64(data.count),
                    maxBytes: Int64(maxBytes)
                )
            }
            return data
        } catch let err as AttachmentByteSourceError {
            throw err
        } catch {
            throw AttachmentByteSourceError.unreadable(path: path, reason: error.localizedDescription)
        }
    }
}
