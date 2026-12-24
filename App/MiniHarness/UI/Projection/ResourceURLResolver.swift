import Foundation
import MiniRuntimeSPI

// MARK: - Resolved Resource Kind

enum ResolvedResourceKind: Sendable, Equatable, Hashable {
    case image
    case audio
    case video
    case codeOrText(languageHint: String?)
    case document
    case directory
    case binary

    var systemImageName: String {
        switch self {
        case .image: return "photo"
        case .audio: return "waveform"
        case .video: return "film"
        case .codeOrText: return "doc.text"
        case .document: return "doc.richtext"
        case .directory: return "folder"
        case .binary: return "doc.zipper"
        }
    }

    var isInlineMedia: Bool {
        switch self {
        case .image, .audio, .video:
            return true
        case .codeOrText, .document, .directory, .binary:
            return false
        }
    }
}

struct ResolvedHarnessResource: Identifiable, Sendable, Equatable, Hashable {
    let guestPath: String
    let hostURL: URL
    let fileName: String
    let kind: ResolvedResourceKind
    let fileSize: UInt64?
    let exists: Bool
    let isRemote: Bool

    init(
        guestPath: String,
        hostURL: URL,
        fileName: String,
        kind: ResolvedResourceKind,
        fileSize: UInt64?,
        exists: Bool,
        isRemote: Bool = false
    ) {
        self.guestPath = guestPath
        self.hostURL = hostURL
        self.fileName = fileName
        self.kind = kind
        self.fileSize = fileSize
        self.exists = exists
        self.isRemote = isRemote
    }

    static func remote(guestPath: String) -> ResolvedHarnessResource {
        let url = URL(fileURLWithPath: guestPath)
        let name = url.lastPathComponent.isEmpty ? guestPath : url.lastPathComponent
        return ResolvedHarnessResource(
            guestPath: guestPath,
            hostURL: url,
            fileName: name,
            kind: ResourceURLResolver.classify(url: url),
            fileSize: nil,
            exists: false,
            isRemote: true
        )
    }

    var id: String { guestPath }

    var isInsideWorkspaces: Bool {
        guestPath == WorkspaceStorageLayout.workspacesGuestRoot
            || guestPath.hasPrefix(WorkspaceStorageLayout.workspacesGuestRoot + "/")
    }

    var isWebPreviewable: Bool {
        guard exists else { return false }
        let ext = hostURL.pathExtension.lowercased()
        return ext == "html" || ext == "htm" || ext == "svg"
    }

    /// Returns the scoped host directory mounted by `LocalWebPreviewServer` for serving relative assets
    /// (the owning `/workspaces/<name>` or `/var/harness/chats/<ownerID>` root folder, or the file's parent directory).
    var webPreviewReadAccessRoot: URL {
        let standardized = hostURL.standardizedFileURL
        for containerRoot in [
            WorkspaceStorageLayout.workspacesGuestRoot,
            WorkspaceStorageLayout.isolatedChatsGuestRoot,
        ] {
            let rootPrefix = containerRoot + "/"
            if guestPath.hasPrefix(rootPrefix) {
                let relative = String(guestPath.dropFirst(rootPrefix.count))
                let components = relative.split(separator: "/")
                if components.count >= 2 {
                    let stepsUp = components.count - 1
                    var dir = standardized
                    for _ in 0..<stepsUp {
                        dir.deleteLastPathComponent()
                    }
                    return dir
                }
            }
        }
        return standardized.deletingLastPathComponent()
    }
}

// MARK: - Unified POSIX Resource Resolver

/// Resolves standard POSIX paths (e.g. `/workspaces/my-app/plot.png`, `/var/harness/attachments/...`)
/// into host `URL`s for native QuickLook/media preview and export.
struct ResourceURLResolver: Sendable {
    let layout: WorkspaceStorageLayout
    let resolver: GuestPathResolver

    init(layout: WorkspaceStorageLayout) {
        self.layout = layout
        self.resolver = GuestPathResolver(layout: layout)
    }

    func resolve(
        path rawPath: String,
        in context: RuntimeSessionContext
    ) throws -> ResolvedHarnessResource {
        // Handle sandbox-isolated Pure Chat logical attachment URIs first.
        if rawPath.hasPrefix("\(WorkspaceStorageLayout.pureChatAttachmentScheme)://") {
            let hostURL = try layout.resolvePureChatAttachmentHostURL(for: rawPath)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: hostURL.path, isDirectory: &isDir)
            let fileSize: UInt64?
            if exists, !isDir.boolValue,
               let attrs = try? fm.attributesOfItem(atPath: hostURL.path),
               let num = attrs[.size] as? NSNumber {
                fileSize = num.uint64Value
            } else {
                fileSize = nil
            }
            let kind: ResolvedResourceKind = (exists && isDir.boolValue)
                ? .directory
                : Self.classify(url: hostURL)
            let fileName = hostURL.lastPathComponent.isEmpty ? rawPath : hostURL.lastPathComponent
            return ResolvedHarnessResource(
                guestPath: rawPath,
                hostURL: hostURL,
                fileName: fileName,
                kind: kind,
                fileSize: fileSize,
                exists: exists
            )
        }

        let resolved = try resolver.resolve(rawPath, in: context)
        guard case .hostMounted(let guestPath, let hostURL, _) = resolved else {
            throw RuntimeError.ioFailure(
                operation: "resolvePreview",
                path: rawPath,
                reason: "Path '\(resolved.guestPath)' resides inside guest virtual rootfs and cannot be previewed directly via host URL."
            )
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: hostURL.path, isDirectory: &isDir)

        let fileSize: UInt64?
        if exists, !isDir.boolValue,
           let attrs = try? fm.attributesOfItem(atPath: hostURL.path),
           let num = attrs[.size] as? NSNumber {
            fileSize = num.uint64Value
        } else {
            fileSize = nil
        }

        let kind: ResolvedResourceKind = (exists && isDir.boolValue)
            ? .directory
            : Self.classify(url: hostURL)

        let fileName = hostURL.lastPathComponent.isEmpty ? guestPath : hostURL.lastPathComponent

        return ResolvedHarnessResource(
            guestPath: guestPath,
            hostURL: hostURL,
            fileName: fileName,
            kind: kind,
            fileSize: fileSize,
            exists: exists
        )
    }

    // MARK: - Media & File Classification

    static func classify(url: URL) -> ResolvedResourceKind {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif":
            return .image
        case "mp3", "m4a", "wav", "aac", "flac", "ogg", "opus", "aiff":
            return .audio
        case "mp4", "mov", "m4v", "webm":
            return .video
        case "pdf", "rtf", "pages", "numbers", "key", "docx", "xlsx", "pptx":
            return .document
        case "swift", "py", "js", "jsx", "ts", "tsx", "json", "jsonl", "yaml", "yml",
             "toml", "md", "markdown", "txt", "log", "sh", "ash", "bash", "zsh",
             "c", "h", "cc", "cpp", "hpp", "m", "mm", "rs", "go", "java", "kt",
             "html", "htm", "svg", "css", "scss", "xml", "sql", "csv", "tsv", "ini", "conf",
             "cfg", "env", "dockerfile", "makefile", "gitignore", "diff", "patch":
            return .codeOrText(languageHint: ext)
        case "":
            let name = url.lastPathComponent.lowercased()
            if ["makefile", "dockerfile", "readme", "license", "procfile"].contains(name) {
                return .codeOrText(languageHint: name)
            }
            return .codeOrText(languageHint: nil)
        default:
            return .binary
        }
    }

    // MARK: - Markdown / Text Resource Path Extraction

    private static let extractionRegex: NSRegularExpression = {
        // Matches mounted workspace/isolated-chat/attachment/offload POSIX paths.
        try! NSRegularExpression(
            pattern: #"(?:/workspaces|/var/harness/(?:chats|attachments|offloads))/[^\s\)\]\}\"'`<>]+"#,
            options: []
        )
    }()

    /// Extracts deduplicated mounted resource paths referenced inside Markdown or plain text.
    static func extractResourcePaths(from text: String) -> [String] {
        guard text.contains("/workspaces/") || text.contains("/var/harness/") else {
            return []
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = extractionRegex.matches(in: text, options: [], range: nsRange)
        guard !matches.isEmpty else { return [] }

        var seen = Set<String>()
        var results: [String] = []

        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            var candidate = String(text[range])
            while let last = candidate.last, ".,;:!?".contains(last) {
                candidate.removeLast()
            }
            guard !candidate.isEmpty, !Self.isBareDirectoryPath(candidate) else { continue }
            if seen.insert(candidate).inserted {
                results.append(candidate)
            }
        }
        return results
    }

    /// Resolves only real, existing, non-directory previewable files referenced in assistant text,
    /// ensuring workspace/subdirectory folder mentions never render ugly folder chips below messages.
    func extractPreviewableFilePaths(
        from text: String,
        in context: RuntimeSessionContext
    ) -> [String] {
        Self.extractResourcePaths(from: text).filter { rawPath in
            guard let resolved = try? resolve(path: rawPath, in: context),
                  resolved.exists,
                  resolved.kind != .directory else {
                return false
            }
            return true
        }
    }

    private static func isBareDirectoryPath(_ path: String) -> Bool {
        if path.hasSuffix("/") {
            return true
        }
        if path.hasPrefix("/workspaces/") {
            let rest = path.dropFirst("/workspaces/".count)
            // Bare workspace root like `/workspaces/default` is always a directory, never a file.
            return !rest.contains("/")
        }
        if let isolated = WorkspaceStorageLayout.parseIsolatedChatPath(path),
           isolated.relativeSubpath == nil {
            // Bare isolated session root `/var/harness/chats/<uuid>` is always a directory.
            return true
        }
        return false
    }
}
