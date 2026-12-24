import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Unified Workspace & Host Storage Layout

/// Host-side directory layout for the single local Linux environment.
///
/// Storage hierarchy under `baseDirectory` (e.g. `<Application Support>/MiniHarness/`):
/// - `workspaces/`                       <-> Guest `/workspaces` (static bind mount; each folder is a user-created workspace)
/// - `harness/`                          <-> Guest `/var/harness` (static bind mount)
///   - `chats/<owner-session-id>/`       <-> Guest `/var/harness/chats/<owner-session-id>/` (per-session isolated folder)
///   - `attachments/<session-id>/`       <-> Guest `/var/harness/attachments/<session-id>/`
///   - `offloads/<session-id>/`          <-> Guest `/var/harness/offloads/<session-id>/`
/// - `ish/rootfs/`                       (Alpine Linux system rootfs; independently resettable without touching `workspaces/`)
public struct IsolatedChatPromotionResult: Sendable, Equatable, Hashable {
    public let folderName: String
    public let guestPath: String
    public let hostURL: URL
    public let movedExistingDirectory: Bool

    public init(
        folderName: String,
        guestPath: String,
        hostURL: URL,
        movedExistingDirectory: Bool
    ) {
        self.folderName = folderName
        self.guestPath = guestPath
        self.hostURL = hostURL
        self.movedExistingDirectory = movedExistingDirectory
    }
}

public enum IsolatedChatPromotionError: Error, Sendable, Equatable, LocalizedError {
    case invalidWorkspaceName(String)
    case workspaceAlreadyExists(String)
    case ioFailure(operation: String, path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .invalidWorkspaceName(let raw):
            return "Invalid workspace folder name '\(raw)'."
        case .workspaceAlreadyExists(let name):
            return "A workspace folder named '\(name)' already exists."
        case .ioFailure(let operation, let path, let reason):
            return "I/O failure during \(operation) at '\(path)': \(reason)"
        }
    }
}

public struct WorkspaceStorageLayout: Sendable, Hashable {
    public static let workspacesGuestRoot = "/workspaces"
    public static let harnessGuestRoot = "/var/harness"
    public static let isolatedChatsGuestRoot = "/var/harness/chats"
    public static let attachmentsGuestRoot = "/var/harness/attachments"
    public static let offloadsGuestRoot = "/var/harness/offloads"
    public static let pureChatAttachmentScheme = "purechat-attachment"

    public let baseDirectory: URL

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory.standardizedFileURL
    }

    public var workspacesDirectory: URL {
        baseDirectory.appendingPathComponent("workspaces", isDirectory: true)
    }

    public var harnessDirectory: URL {
        baseDirectory.appendingPathComponent("harness", isDirectory: true)
    }

    public var isolatedChatsRootDirectory: URL {
        harnessDirectory.appendingPathComponent("chats", isDirectory: true)
    }

    public var attachmentsRootDirectory: URL {
        harnessDirectory.appendingPathComponent("attachments", isDirectory: true)
    }

    public var offloadsRootDirectory: URL {
        harnessDirectory.appendingPathComponent("offloads", isDirectory: true)
    }

    /// Host-only Pure Chat attachment root strictly OUTSIDE `harness/` and `workspaces/`
    /// so the local Linux sandbox can never mount or inspect private Pure Chat files.
    public var pureChatAttachmentsRootDirectory: URL {
        baseDirectory.appendingPathComponent("pure_chat_attachments", isDirectory: true)
    }

    public func workspaceDirectory(named name: String) -> URL {
        workspacesDirectory.appendingPathComponent(name, isDirectory: true)
    }

    public func workspaceGuestPath(named name: String) -> String {
        "\(Self.workspacesGuestRoot)/\(name)"
    }

    public func isolatedChatDirectory(for ownerSessionID: SessionID) -> URL {
        isolatedChatsRootDirectory.appendingPathComponent(ownerSessionID.uuidString, isDirectory: true)
    }

    public static func isolatedChatGuestPath(for ownerSessionID: SessionID) -> String {
        "\(isolatedChatsGuestRoot)/\(ownerSessionID.uuidString)"
    }

    public func isolatedChatGuestPath(for ownerSessionID: SessionID) -> String {
        Self.isolatedChatGuestPath(for: ownerSessionID)
    }

    /// Parses `/var/harness/chats/<uuid>[/<subpath>]` into `(ownerSessionID, relativeSubpath)`.
    /// Returns `nil` for any path outside `/var/harness/chats/<valid-uuid>`.
    public static func parseIsolatedChatPath(
        _ guestPath: String
    ) -> (ownerSessionID: SessionID, relativeSubpath: String?)? {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        let prefix = isolatedChatsGuestRoot + "/"
        guard normalized.hasPrefix(prefix) else { return nil }
        let remainder = String(normalized.dropFirst(prefix.count))
        guard !remainder.isEmpty else { return nil }
        let parts = remainder.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = parts.first,
              let ownerID = SessionID(uuidString: String(first)) else {
            return nil
        }
        let subpath = parts.count > 1 ? String(parts[1]) : nil
        return (ownerID, subpath)
    }

    public func attachmentsDirectory(for sessionID: SessionID) -> URL {
        attachmentsRootDirectory.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    }

    public func offloadsDirectory(for sessionID: SessionID) -> URL {
        offloadsRootDirectory.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    }

    public func attachmentGuestPath(for sessionID: SessionID, filename: String) -> String {
        "\(Self.attachmentsGuestRoot)/\(sessionID.uuidString)/\(filename)"
    }

    public func offloadGuestPath(for sessionID: SessionID, filename: String) -> String {
        "\(Self.offloadsGuestRoot)/\(sessionID.uuidString)/\(filename)"
    }

    // MARK: - Pure Chat Sandbox-Isolated Attachments (Container-Relocation-Safe Logical URIs)

    public func pureChatAttachmentsDirectory(for chatID: UUID) -> URL {
        pureChatAttachmentsRootDirectory.appendingPathComponent(chatID.uuidString.lowercased(), isDirectory: true)
    }

    /// Returns a container-relocation-safe logical URI (`purechat-attachment://<chat-uuid>/<encoded-filename>`).
    public func pureChatAttachmentURI(for chatID: UUID, filename: String) -> String {
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? filename
        return "\(Self.pureChatAttachmentScheme)://\(chatID.uuidString.lowercased())/\(encoded)"
    }

    /// Parses a `purechat-attachment://<chat-uuid>/<filename>` URI into validated `(chatID, single-component filename)`.
    public static func parsePureChatAttachmentURI(_ uri: String) -> (chatID: UUID, filename: String)? {
        let prefix = "\(pureChatAttachmentScheme)://"
        guard uri.hasPrefix(prefix) else { return nil }
        let remainder = String(uri.dropFirst(prefix.count))
        guard let slashIndex = remainder.firstIndex(of: "/") else { return nil }
        let rawUUID = String(remainder[..<slashIndex])
        let rawEncodedName = String(remainder[remainder.index(after: slashIndex)...])
        guard let chatID = UUID(uuidString: rawUUID),
              let decodedName = rawEncodedName.removingPercentEncoding,
              let safeName = sanitizeWorkspaceFolderName(decodedName) else {
            return nil
        }
        return (chatID, safeName)
    }

    /// Rewrites `purechat-attachment://<sourceChatID>/<file>` to `<targetChatID>` when forking a Pure Chat.
    public static func rewritePureChatAttachmentURI(
        _ uri: String,
        from sourceChatID: UUID,
        to targetChatID: UUID
    ) -> String? {
        guard let parsed = parsePureChatAttachmentURI(uri),
              parsed.chatID == sourceChatID else {
            return nil
        }
        let encoded = parsed.filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? parsed.filename
        return "\(pureChatAttachmentScheme)://\(targetChatID.uuidString.lowercased())/\(encoded)"
    }

    @discardableResult
    public func ensurePureChatAttachmentsDirectoryExists(for chatID: UUID) throws -> URL {
        let dir = pureChatAttachmentsDirectory(for: chatID)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            throw RuntimeError.ioFailure(
                operation: "createDirectory",
                path: dir.path,
                reason: error.localizedDescription
            )
        }
    }

    /// Resolves `purechat-attachment://<chatID>/<filename>` to a host `URL` while enforcing strict
    /// canonical `realpath()` containment under `pureChatAttachmentsRootDirectory`.
    public func resolvePureChatAttachmentHostURL(for uri: String) throws -> URL {
        guard let parsed = Self.parsePureChatAttachmentURI(uri) else {
            throw RuntimeError.pathEscapeDenied(path: uri, reason: "Invalid Pure Chat attachment URI.")
        }
        let chatDir = pureChatAttachmentsDirectory(for: parsed.chatID)
        let candidate = chatDir.appendingPathComponent(parsed.filename, isDirectory: false).standardizedFileURL

        let fm = FileManager.default
        let canonicalRootPath: String
        if fm.fileExists(atPath: pureChatAttachmentsRootDirectory.path) {
            canonicalRootPath = Self.canonicalPOSIXPath(for: pureChatAttachmentsRootDirectory.path)
        } else {
            canonicalRootPath = pureChatAttachmentsRootDirectory.standardizedFileURL.path
        }

        // Verify symlink containment on existing parent/file components so symlinks can never escape.
        let checkTargetPath = fm.fileExists(atPath: candidate.path)
            ? candidate.path
            : (fm.fileExists(atPath: chatDir.path) ? chatDir.path : canonicalRootPath)
        let resolvedCheckPath = Self.canonicalPOSIXPath(for: checkTargetPath)
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
        guard resolvedCheckPath == canonicalRootPath || resolvedCheckPath.hasPrefix(rootPrefix) else {
            throw RuntimeError.pathEscapeDenied(
                path: uri,
                reason: "Symlink resolved outside pure_chat_attachments root (\(resolvedCheckPath))."
            )
        }

        return candidate
    }

    /// Removes Pure Chat attachment directory for `chatID`.
    public func removePureChatAttachments(for chatID: UUID) {
        let dir = pureChatAttachmentsDirectory(for: chatID)
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) {
            try? fm.removeItem(at: dir)
        }
    }

    /// Clones non-empty Pure Chat attachments via APFS CoW when forking a Pure Chat.
    @discardableResult
    public func clonePureChatAttachments(
        from sourceChatID: UUID,
        to targetChatID: UUID
    ) throws -> Bool {
        let fm = FileManager.default
        let src = pureChatAttachmentsDirectory(for: sourceChatID)
        guard let items = try? fm.contentsOfDirectory(atPath: src.path),
              items.contains(where: { $0 != ".DS_Store" }) else {
            return false
        }
        try fm.createDirectory(at: pureChatAttachmentsRootDirectory, withIntermediateDirectories: true)
        let dst = pureChatAttachmentsDirectory(for: targetChatID)
        do {
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.copyItem(at: src, to: dst)
            return true
        } catch {
            try? fm.removeItem(at: dst)
            throw RuntimeError.ioFailure(
                operation: "clonePureChatAttachments",
                path: targetChatID.uuidString,
                reason: error.localizedDescription
            )
        }
    }

    private static func canonicalPOSIXPath(for path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if realpath(path, &buffer) != nil {
            let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(decoding: bytes, as: UTF8.self)
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    public func ensureBaseDirectoriesExist() throws {
        let fm = FileManager.default
        let dirs = [
            workspacesDirectory,
            harnessDirectory,
            isolatedChatsRootDirectory,
            attachmentsRootDirectory,
            offloadsRootDirectory,
        ]
        for dir in dirs {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                throw RuntimeError.ioFailure(
                    operation: "createDirectory",
                    path: dir.path,
                    reason: error.localizedDescription
                )
            }
        }
    }

    public func ensureSessionAuxiliaryDirectoriesExist(for sessionID: SessionID) throws {
        try ensureBaseDirectoriesExist()
        let fm = FileManager.default
        for dir in [attachmentsDirectory(for: sessionID), offloadsDirectory(for: sessionID)] {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                throw RuntimeError.ioFailure(
                    operation: "createDirectory",
                    path: dir.path,
                    reason: error.localizedDescription
                )
            }
        }
    }

    @discardableResult
    public func ensureIsolatedChatDirectoryExists(for ownerSessionID: SessionID) throws -> URL {
        try ensureBaseDirectoriesExist()
        let dir = isolatedChatDirectory(for: ownerSessionID)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            throw RuntimeError.ioFailure(
                operation: "createDirectory",
                path: dir.path,
                reason: error.localizedDescription
            )
        }
    }

    /// Removes the isolated per-session directory under `harness/chats/<ownerSessionID>/`.
    public func removeIsolatedChatDirectory(for ownerSessionID: SessionID) {
        let dir = isolatedChatDirectory(for: ownerSessionID)
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) {
            try? fm.removeItem(at: dir)
        }
    }

    /// Clones an isolated session directory via APFS copy-on-write (`FileManager.copyItem`) when forking.
    /// If the source directory does not exist yet, creates an empty destination directory and returns `false`.
    @discardableResult
    public func cloneIsolatedChatDirectory(
        from sourceOwnerID: SessionID,
        to targetOwnerID: SessionID
    ) throws -> Bool {
        try ensureBaseDirectoriesExist()
        let fm = FileManager.default
        let src = isolatedChatDirectory(for: sourceOwnerID)
        let dst = isolatedChatDirectory(for: targetOwnerID)
        guard fm.fileExists(atPath: src.path) else {
            _ = try ensureIsolatedChatDirectoryExists(for: targetOwnerID)
            return false
        }
        do {
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.copyItem(at: src, to: dst)
            return true
        } catch {
            try? fm.removeItem(at: dst)
            throw RuntimeError.ioFailure(
                operation: "cloneIsolatedChatDirectory",
                path: targetOwnerID.uuidString,
                reason: error.localizedDescription
            )
        }
    }

    /// Atomically moves an isolated session directory into `/workspaces/<name>` (or creates an empty
    /// `/workspaces/<name>` folder when the isolated directory has not been materialized yet).
    public func promoteIsolatedChatDirectory(
        for ownerSessionID: SessionID,
        toWorkspaceNamed rawName: String
    ) throws -> IsolatedChatPromotionResult {
        guard let name = Self.sanitizeWorkspaceFolderName(rawName) else {
            throw IsolatedChatPromotionError.invalidWorkspaceName(rawName)
        }
        do {
            try ensureBaseDirectoriesExist()
        } catch {
            throw IsolatedChatPromotionError.ioFailure(
                operation: "ensureBaseDirectoriesExist",
                path: workspacesDirectory.path,
                reason: error.localizedDescription
            )
        }
        let fm = FileManager.default
        let dstURL = workspaceDirectory(named: name)
        if fm.fileExists(atPath: dstURL.path) {
            throw IsolatedChatPromotionError.workspaceAlreadyExists(name)
        }

        let srcURL = isolatedChatDirectory(for: ownerSessionID)
        let movedExisting: Bool
        do {
            if fm.fileExists(atPath: srcURL.path) {
                try fm.moveItem(at: srcURL, to: dstURL)
                movedExisting = true
            } else {
                try fm.createDirectory(at: dstURL, withIntermediateDirectories: true)
                movedExisting = false
            }
        } catch {
            throw IsolatedChatPromotionError.ioFailure(
                operation: "promoteIsolatedChatDirectory",
                path: dstURL.path,
                reason: error.localizedDescription
            )
        }

        return IsolatedChatPromotionResult(
            folderName: name,
            guestPath: workspaceGuestPath(named: name),
            hostURL: dstURL,
            movedExistingDirectory: movedExisting
        )
    }

    /// Deterministic filesystem rollback when database persistence fails after `promoteIsolatedChatDirectory`.
    public func rollbackPromotedIsolatedChatDirectory(
        _ result: IsolatedChatPromotionResult,
        backTo ownerSessionID: SessionID
    ) {
        let fm = FileManager.default
        let dstURL = result.hostURL
        guard fm.fileExists(atPath: dstURL.path) else { return }
        if result.movedExistingDirectory {
            let originalURL = isolatedChatDirectory(for: ownerSessionID)
            if !fm.fileExists(atPath: originalURL.path) {
                try? fm.moveItem(at: dstURL, to: originalURL)
            }
        } else {
            try? fm.removeItem(at: dstURL)
        }
    }

    /// Ensures a directory exists on the host when `guestPath` resides under a static host mount
    /// (`/workspaces/...` or `/var/harness/...`).
    @discardableResult
    public func ensureWorkspaceDirectoryExists(at guestPath: String) throws -> URL? {
        try ensureBaseDirectoriesExist()
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        let mountTable = defaultMountTable()
        let resolver = GuestPathResolver(mountTable: mountTable)
        let resolved = try resolver.resolve(
            normalized,
            in: RuntimeSessionContext(sessionID: SessionID(), workingDirectory: Self.workspacesGuestRoot)
        )
        guard case .hostMounted(_, let hostURL, _) = resolved else {
            return nil
        }
        do {
            try FileManager.default.createDirectory(at: hostURL, withIntermediateDirectories: true)
        } catch {
            throw RuntimeError.ioFailure(
                operation: "createDirectory",
                path: hostURL.path,
                reason: error.localizedDescription
            )
        }
        return hostURL
    }

    public func defaultMountTable() -> RuntimeMountTable {
        RuntimeMountTable(entries: [
            StaticMountEntry(guestPrefix: Self.workspacesGuestRoot, hostDirectory: workspacesDirectory),
            StaticMountEntry(guestPrefix: Self.harnessGuestRoot, hostDirectory: harnessDirectory),
        ])
    }

    /// Removes only session-owned auxiliary directories (attachments + offloads).
    /// Never removes any workspace folder under `workspaces/`.
    public func removeSessionAuxiliaryDirectories(for sessionID: SessionID) {
        let fm = FileManager.default
        for dir in [attachmentsDirectory(for: sessionID), offloadsDirectory(for: sessionID)] {
            if fm.fileExists(atPath: dir.path) {
                try? fm.removeItem(at: dir)
            }
        }
    }

    /// Clones non-empty session-owned auxiliary directories (`attachments/<id>` and `offloads/<id>`)
    /// via APFS copy-on-write (`FileManager.copyItem`) when forking a session so deleting the original
    /// session never breaks attachments or tool offloads referenced by the forked session.
    @discardableResult
    public func cloneSessionAuxiliaryDirectories(
        from sourceSessionID: SessionID,
        to targetSessionID: SessionID
    ) throws -> (clonedAttachments: Bool, clonedOffloads: Bool) {
        try ensureBaseDirectoriesExist()
        let fm = FileManager.default
        var createdDirs: [URL] = []

        func cloneIfNonEmpty(from src: URL, to dst: URL) throws -> Bool {
            guard let items = try? fm.contentsOfDirectory(atPath: src.path),
                  items.contains(where: { $0 != ".DS_Store" }) else {
                return false
            }
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.copyItem(at: src, to: dst)
            createdDirs.append(dst)
            return true
        }

        do {
            let clonedAttachments = try cloneIfNonEmpty(
                from: attachmentsDirectory(for: sourceSessionID),
                to: attachmentsDirectory(for: targetSessionID)
            )
            let clonedOffloads = try cloneIfNonEmpty(
                from: offloadsDirectory(for: sourceSessionID),
                to: offloadsDirectory(for: targetSessionID)
            )
            return (clonedAttachments, clonedOffloads)
        } catch {
            for dir in createdDirs {
                try? fm.removeItem(at: dir)
            }
            throw RuntimeError.ioFailure(
                operation: "cloneSessionAuxiliaryDirectories",
                path: targetSessionID.uuidString,
                reason: error.localizedDescription
            )
        }
    }

    /// Sanitizes and validates a user-chosen workspace folder name (single directory component).
    public static func sanitizeWorkspaceFolderName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            return nil
        }
        return trimmed
    }

    /// Extracts a concise display name for a workspace directory path (e.g. `/workspaces/my-app` -> `my-app`,
    /// `/var/harness/chats/<uuid>/src` -> `Session Folder/src`).
    public static func displayName(forWorkingDirectory path: String) -> String {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(path)
        if let isolated = parseIsolatedChatPath(normalized) {
            if let subpath = isolated.relativeSubpath, !subpath.isEmpty {
                return "Session Folder/\(subpath)"
            }
            return "Session Folder"
        }
        if normalized == workspacesGuestRoot {
            return "workspaces"
        }
        let prefix = workspacesGuestRoot + "/"
        if normalized.hasPrefix(prefix) {
            return String(normalized.dropFirst(prefix.count))
        }
        if normalized == "/" {
            return "/"
        }
        return URL(fileURLWithPath: normalized).lastPathComponent
    }
}

// MARK: - Static Mount Table & Guest Path Resolution

public struct StaticMountEntry: Sendable, Hashable {
    public let guestPrefix: String
    public let hostDirectory: URL

    public init(guestPrefix: String, hostDirectory: URL) {
        self.guestPrefix = GuestPathResolver.normalizeLexicalAbsolutePath(guestPrefix)
        self.hostDirectory = hostDirectory.standardizedFileURL
    }
}

public struct RuntimeMountTable: Sendable, Hashable {
    /// Sorted by longest `guestPrefix` first so nested mounts resolve deterministically.
    public let entries: [StaticMountEntry]

    public init(entries: [StaticMountEntry]) {
        self.entries = entries.sorted { lhs, rhs in
            if lhs.guestPrefix.count != rhs.guestPrefix.count {
                return lhs.guestPrefix.count > rhs.guestPrefix.count
            }
            return lhs.guestPrefix < rhs.guestPrefix
        }
    }

    public func match(guestPath: String) -> (entry: StaticMountEntry, relativeComponents: [String])? {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        for entry in entries {
            if normalized == entry.guestPrefix {
                return (entry, [])
            }
            let prefixWithSlash = entry.guestPrefix == "/" ? "/" : "\(entry.guestPrefix)/"
            if normalized.hasPrefix(prefixWithSlash) {
                let tail = normalized.dropFirst(prefixWithSlash.count)
                let components = tail.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                return (entry, components)
            }
        }
        return nil
    }
}

public enum ResolvedGuestPath: Sendable, Hashable {
    /// Path resides inside a host-mounted directory (e.g. `/workspaces/...` or `/var/harness/...`).
    /// Host-side I/O is 100% synchronized with the guest via `fakefs_bind_mount`.
    case hostMounted(guestPath: String, hostURL: URL, canonicalMountRoot: String)
    /// Path resides inside the guest Linux rootfs (e.g. `/tmp/...`, `/etc/...`, `/root/...`).
    /// Operations must go through the runtime's `GuestVFSDelegate` to keep `meta.db` coherent.
    case guestVirtual(guestPath: String)

    public var guestPath: String {
        switch self {
        case .hostMounted(let guestPath, _, _), .guestVirtual(let guestPath):
            return guestPath
        }
    }

    public var hostURL: URL? {
        switch self {
        case .hostMounted(_, let hostURL, _):
            return hostURL
        case .guestVirtual:
            return nil
        }
    }
}

/// Resolves standard POSIX paths against a static `RuntimeMountTable`.
///
/// Security invariant:
/// - Allows full cross-workspace and Linux filesystem addressing via standard POSIX paths.
/// - For host-mounted paths, enforces `lstat()` + `readlink()` + `realpath()` symlink containment
///   so symlinks inside mounted directories can NEVER escape the iOS host mount root into iOS system paths.
public struct GuestPathResolver: Sendable {
    public let mountTable: RuntimeMountTable

    private static let maxSymlinkHops = 40

    public init(mountTable: RuntimeMountTable) {
        self.mountTable = mountTable
    }

    public init(layout: WorkspaceStorageLayout) {
        self.mountTable = layout.defaultMountTable()
    }

    /// Normalizes a relative path, absolute POSIX path, or `~/...` path
    /// into a canonical absolute POSIX guest path.
    public func normalizeGuestPath(
        _ inputPath: String,
        in context: RuntimeSessionContext,
        homeDirectory: String = "/root"
    ) throws -> String {
        guard !inputPath.isEmpty else {
            throw RuntimeError.pathEscapeDenied(path: inputPath, reason: "Empty path is not allowed.")
        }
        guard !inputPath.contains("\0") else {
            throw RuntimeError.pathEscapeDenied(path: inputPath, reason: "Path contains NUL byte.")
        }
        guard !inputPath.contains("\\") else {
            throw RuntimeError.pathEscapeDenied(path: inputPath, reason: "Backslash characters are not allowed.")
        }

        let normalizedHome = Self.normalizeLexicalAbsolutePath(homeDirectory)
        let rawAbsolute: String
        if inputPath.hasPrefix("/") {
            rawAbsolute = inputPath
        } else if inputPath == "~" {
            rawAbsolute = normalizedHome
        } else if inputPath.hasPrefix("~/") {
            let tail = String(inputPath.dropFirst(2))
            rawAbsolute = normalizedHome == "/" ? "/\(tail)" : "\(normalizedHome)/\(tail)"
        } else {
            let base = context.workingDirectory.hasPrefix("/")
                ? context.workingDirectory
                : WorkspaceStorageLayout.workspacesGuestRoot
            rawAbsolute = base.hasSuffix("/") ? "\(base)\(inputPath)" : "\(base)/\(inputPath)"
        }

        return Self.normalizeLexicalAbsolutePath(rawAbsolute)
    }

    public func resolve(
        _ inputPath: String,
        in context: RuntimeSessionContext,
        homeDirectory: String = "/root",
        followFinalSymlink: Bool = true,
        ensureMountDirectory: Bool = true
    ) throws -> ResolvedGuestPath {
        let guestPath = try normalizeGuestPath(inputPath, in: context, homeDirectory: homeDirectory)

        guard let (entry, components) = mountTable.match(guestPath: guestPath) else {
            return .guestVirtual(guestPath: guestPath)
        }

        if ensureMountDirectory {
            do {
                try FileManager.default.createDirectory(at: entry.hostDirectory, withIntermediateDirectories: true)
            } catch {
                throw RuntimeError.ioFailure(
                    operation: "createDirectory",
                    path: entry.hostDirectory.path,
                    reason: error.localizedDescription
                )
            }
        } else if !FileManager.default.fileExists(atPath: entry.hostDirectory.path) {
            var url = entry.hostDirectory.standardizedFileURL
            for component in components {
                url.appendPathComponent(component)
            }
            return .hostMounted(
                guestPath: guestPath,
                hostURL: url,
                canonicalMountRoot: entry.hostDirectory.standardizedFileURL.path
            )
        }

        let canonicalRoot = try canonicalRealPath(of: entry.hostDirectory.path, originalInput: inputPath)
        if components.isEmpty {
            return .hostMounted(
                guestPath: guestPath,
                hostURL: URL(fileURLWithPath: canonicalRoot, isDirectory: true),
                canonicalMountRoot: canonicalRoot
            )
        }

        var symlinkHops = 0
        let finalHostPath = try walkAndVerifyHostMount(
            components: components,
            startingAt: canonicalRoot,
            canonicalRoot: canonicalRoot,
            followFinalSymlink: followFinalSymlink,
            symlinkHops: &symlinkHops,
            originalInput: inputPath
        )

        return .hostMounted(
            guestPath: guestPath,
            hostURL: URL(fileURLWithPath: finalHostPath),
            canonicalMountRoot: canonicalRoot
        )
    }

    public static func normalizeLexicalAbsolutePath(_ raw: String) -> String {
        var stack: [String] = []
        for component in raw.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
                continue
            }
            stack.append(String(component))
        }
        return "/" + stack.joined(separator: "/")
    }

    public static func canonicalizeExistingPath(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil else {
            return nil
        }
        return decodeCString(buffer)
    }

    // MARK: - Host-Mount Symlink Containment (Prevents iOS Host Container Escape)

    private func walkAndVerifyHostMount(
        components: [String],
        startingAt startDir: String,
        canonicalRoot: String,
        followFinalSymlink: Bool,
        symlinkHops: inout Int,
        originalInput: String
    ) throws -> String {
        var currentCanonical = startDir

        for (index, component) in components.enumerated() {
            let isLast = (index == components.count - 1)
            let candidate = "\(currentCanonical)/\(component)"
            var lstatBuf = stat()
            let lstatResult = lstat(candidate, &lstatBuf)

            if lstatResult == 0 {
                let isSymlink = (lstatBuf.st_mode & S_IFMT) == S_IFLNK
                if isSymlink {
                    if isLast && !followFinalSymlink {
                        guard Self.isContained(candidate, within: canonicalRoot) else {
                            throw RuntimeError.pathEscapeDenied(
                                path: originalInput,
                                reason: "Path escaped host mount root."
                            )
                        }
                        return candidate
                    }

                    symlinkHops += 1
                    guard symlinkHops <= Self.maxSymlinkHops else {
                        throw RuntimeError.pathEscapeDenied(
                            path: originalInput,
                            reason: "Symlink resolution exceeded maximum depth (possible symlink loop)."
                        )
                    }

                    let linkTarget = try readSymlinkTarget(at: candidate, originalInput: originalInput)
                    let targetLexical = Self.resolveLexicalTarget(linkTarget, relativeTo: currentCanonical)
                    guard Self.isContained(targetLexical, within: canonicalRoot) else {
                        throw RuntimeError.pathEscapeDenied(
                            path: originalInput,
                            reason: "Symlink at '\(component)' targets outside host mount root."
                        )
                    }

                    let relFromRoot = Self.relativeComponents(of: targetLexical, under: canonicalRoot)
                    let remainingComponents = isLast ? [] : Array(components[(index + 1)...])
                    return try walkAndVerifyHostMount(
                        components: relFromRoot + remainingComponents,
                        startingAt: canonicalRoot,
                        canonicalRoot: canonicalRoot,
                        followFinalSymlink: followFinalSymlink,
                        symlinkHops: &symlinkHops,
                        originalInput: originalInput
                    )
                } else {
                    let resolved = try canonicalRealPath(of: candidate, originalInput: originalInput)
                    guard Self.isContained(resolved, within: canonicalRoot) else {
                        throw RuntimeError.pathEscapeDenied(
                            path: originalInput,
                            reason: "Canonical path escaped host mount root."
                        )
                    }
                    currentCanonical = resolved
                }
            } else if errno == ENOENT {
                let remaining = components[index...].joined(separator: "/")
                let finalPath = "\(currentCanonical)/\(remaining)"
                guard Self.isContained(finalPath, within: canonicalRoot) else {
                    throw RuntimeError.pathEscapeDenied(
                        path: originalInput,
                        reason: "Path escaped host mount root."
                    )
                }
                return finalPath
            } else {
                throw RuntimeError.ioFailure(
                    operation: "lstat",
                    path: originalInput,
                    reason: String(cString: strerror(errno))
                )
            }
        }

        return currentCanonical
    }

    private func canonicalRealPath(of path: String, originalInput: String) throws -> String {
        guard let resolved = Self.canonicalizeExistingPath(path) else {
            throw RuntimeError.ioFailure(
                operation: "realpath",
                path: originalInput,
                reason: String(cString: strerror(errno))
            )
        }
        return resolved
    }

    private func readSymlinkTarget(at path: String, originalInput: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let count = readlink(path, &buffer, buffer.count - 1)
        guard count >= 0 else {
            throw RuntimeError.ioFailure(
                operation: "readlink",
                path: originalInput,
                reason: String(cString: strerror(errno))
            )
        }
        buffer[count] = 0
        return Self.decodeCString(buffer)
    }

    internal static func isContained(_ path: String, within root: String) -> Bool {
        if path == root {
            return true
        }
        let prefix = root.hasSuffix("/") ? root : "\(root)/"
        return path.hasPrefix(prefix)
    }

    internal static func relativeComponents(of absolutePath: String, under canonicalRoot: String) -> [String] {
        if absolutePath == canonicalRoot {
            return []
        }
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : "\(canonicalRoot)/"
        guard absolutePath.hasPrefix(prefix) else { return [] }
        let tail = absolutePath.dropFirst(prefix.count)
        return tail.split(separator: "/").map(String.init)
    }

    internal static func resolveLexicalTarget(_ target: String, relativeTo parentDir: String) -> String {
        let raw = target.hasPrefix("/") ? target : "\(parentDir)/\(target)"
        return normalizeLexicalAbsolutePath(raw)
    }

    private static func decodeCString(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: - Guest VFS Delegate (for Non-Mounted Linux Paths like /tmp, /etc, /root)

public protocol GuestVFSDelegate: Sendable {
    func readFile(at guestPath: String) async throws -> Data
    func writeFile(_ data: Data, at guestPath: String, createIntermediateDirectories: Bool) async throws
    func removeItem(at guestPath: String) async throws
    func createDirectory(at guestPath: String, withIntermediateDirectories: Bool) async throws
    func listDirectory(at guestPath: String) async throws -> [FileEntry]
    func stat(at guestPath: String) async throws -> FileStat
    func stat(at guestPath: String, followLinks: Bool) async throws -> FileStat
    func exists(at guestPath: String) async -> Bool
    func moveItem(from sourceGuestPath: String, to destinationGuestPath: String) async throws
}

/// Directory-backed `GuestVFSDelegate` for `InMemoryMockRuntime` and pure-Swift tests,
/// simulating the non-mounted Linux root filesystem (`/tmp`, `/etc`, `/root`, etc.) inside a host temp root.
public struct LocalDirectoryGuestVFS: GuestVFSDelegate, Sendable {
    public let rootDirectory: URL
    private let resolver: GuestPathResolver

    public init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.resolver = GuestPathResolver(
            mountTable: RuntimeMountTable(entries: [
                StaticMountEntry(guestPrefix: "/", hostDirectory: rootDirectory)
            ])
        )
    }

    private func hostURL(for guestPath: String, followFinalSymlink: Bool = true) throws -> URL {
        let ctx = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: "/")
        let resolved = try resolver.resolve(guestPath, in: ctx, followFinalSymlink: followFinalSymlink)
        guard case .hostMounted(_, let url, _) = resolved else {
            throw RuntimeError.internalError("LocalDirectoryGuestVFS failed to map '\(guestPath)'.")
        }
        return url
    }

    public func readFile(at guestPath: String) async throws -> Data {
        let url = try hostURL(for: guestPath)
        let info = try MountedRuntimeFileSystem.statSync(at: url, originalPath: guestPath)
        if info.kind == .directory {
            throw RuntimeError.isDirectory(path: guestPath)
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw RuntimeError.ioFailure(operation: "readFile", path: guestPath, reason: error.localizedDescription)
        }
    }

    public func writeFile(_ data: Data, at guestPath: String, createIntermediateDirectories: Bool) async throws {
        let url = try hostURL(for: guestPath)
        try AtomicFileWriter.write(data, to: url, createIntermediateDirectories: createIntermediateDirectories)
    }

    public func removeItem(at guestPath: String) async throws {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        if normalized == "/" {
            throw RuntimeError.pathEscapeDenied(path: guestPath, reason: "Cannot remove root directory.")
        }
        let url = try hostURL(for: normalized, followFinalSymlink: false)
        var sb = DarwinOrGlibcStat()
        guard lstat(url.path, &sb) == 0 else {
            throw RuntimeError.fileNotFound(path: guestPath)
        }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw RuntimeError.ioFailure(operation: "removeItem", path: guestPath, reason: error.localizedDescription)
        }
    }

    public func createDirectory(at guestPath: String, withIntermediateDirectories: Bool) async throws {
        let url = try hostURL(for: guestPath)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
        } catch {
            throw RuntimeError.ioFailure(operation: "createDirectory", path: guestPath, reason: error.localizedDescription)
        }
    }

    public func listDirectory(at guestPath: String) async throws -> [FileEntry] {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        let url = try hostURL(for: normalized)
        let dirStat = try MountedRuntimeFileSystem.statSync(at: url, originalPath: normalized)
        guard dirStat.kind == .directory else {
            throw RuntimeError.notDirectory(path: normalized)
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
        } catch {
            throw RuntimeError.ioFailure(operation: "listDirectory", path: normalized, reason: error.localizedDescription)
        }
        return try names.map { name in
            let childURL = url.appendingPathComponent(name)
            let childGuest = normalized == "/" ? "/\(name)" : "\(normalized)/\(name)"
            let childStat = try MountedRuntimeFileSystem.statSync(at: childURL, originalPath: childGuest)
            return FileEntry(name: name, guestPath: childGuest, stat: childStat)
        }
    }

    public func stat(at guestPath: String) async throws -> FileStat {
        try await stat(at: guestPath, followLinks: false)
    }

    public func stat(at guestPath: String, followLinks: Bool) async throws -> FileStat {
        let url = try hostURL(for: guestPath, followFinalSymlink: followLinks)
        return try MountedRuntimeFileSystem.statSync(at: url, originalPath: guestPath, followLinks: followLinks)
    }

    public func exists(at guestPath: String) async -> Bool {
        guard let url = try? hostURL(for: guestPath, followFinalSymlink: false) else {
            return false
        }
        var sb = DarwinOrGlibcStat()
        return lstat(url.path, &sb) == 0
    }

    public func moveItem(from sourceGuestPath: String, to destinationGuestPath: String) async throws {
        let srcURL = try hostURL(for: sourceGuestPath, followFinalSymlink: false)
        let dstURL = try hostURL(for: destinationGuestPath, followFinalSymlink: false)
        let fm = FileManager.default
        var srcStat = DarwinOrGlibcStat()
        guard lstat(srcURL.path, &srcStat) == 0 else {
            throw RuntimeError.fileNotFound(path: sourceGuestPath)
        }
        try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var dstStat = DarwinOrGlibcStat()
        if lstat(dstURL.path, &dstStat) == 0 {
            try fm.removeItem(at: dstURL)
        }
        do {
            try fm.moveItem(at: srcURL, to: dstURL)
        } catch {
            throw RuntimeError.ioFailure(operation: "moveItem", path: sourceGuestPath, reason: error.localizedDescription)
        }
    }

    #if canImport(Darwin)
    private typealias DarwinOrGlibcStat = Darwin.stat
    #elseif canImport(Glibc)
    private typealias DarwinOrGlibcStat = Glibc.stat
    #endif
}

// MARK: - Unified Mounted Runtime File System

/// Unified `SessionFileSystem` routing host-mounted directories (`/workspaces/...`, `/var/harness/...`)
/// directly to the host filesystem with symlink containment, and delegating all other Linux system paths
/// (`/tmp/...`, `/etc/...`, `/root/...`, etc.) to `guestVFS`.
public struct MountedRuntimeFileSystem: SessionFileSystem, Sendable {
    public let runtimeID: RuntimeID
    public let context: RuntimeSessionContext
    public let layout: WorkspaceStorageLayout
    public let resolver: GuestPathResolver
    public let guestVFS: (any GuestVFSDelegate)?

    public init(
        runtimeID: RuntimeID = .defaultLocal,
        context: RuntimeSessionContext,
        layout: WorkspaceStorageLayout,
        guestVFS: (any GuestVFSDelegate)? = nil
    ) {
        self.runtimeID = runtimeID
        self.context = context
        self.layout = layout
        self.resolver = GuestPathResolver(layout: layout)
        self.guestVFS = guestVFS
    }

    public func canonicalGuestPath(for path: String) throws -> String {
        try resolver.normalizeGuestPath(path, in: context)
    }

    public func resolveHostURL(for path: String) throws -> URL? {
        try resolver.resolve(path, in: context).hostURL
    }

    public func readFile(at path: String) async throws -> Data {
        switch try resolver.resolve(path, in: context) {
        case .hostMounted(_, let hostURL, _):
            let statInfo = try Self.statSync(at: hostURL, originalPath: path)
            if statInfo.kind == .directory {
                throw RuntimeError.isDirectory(path: path)
            }
            do {
                return try Data(contentsOf: hostURL)
            } catch {
                throw RuntimeError.ioFailure(operation: "readFile", path: path, reason: error.localizedDescription)
            }
        case .guestVirtual(let guestPath):
            let vfs = try requireGuestVFS(for: guestPath)
            return try await vfs.readFile(at: guestPath)
        }
    }

    public func writeFile(_ data: Data, at path: String, createIntermediateDirectories: Bool) async throws {
        switch try resolver.resolve(path, in: context) {
        case .hostMounted(_, let hostURL, _):
            try AtomicFileWriter.write(
                data,
                to: hostURL,
                createIntermediateDirectories: createIntermediateDirectories
            )
        case .guestVirtual(let guestPath):
            let vfs = try requireGuestVFS(for: guestPath)
            try await vfs.writeFile(data, at: guestPath, createIntermediateDirectories: createIntermediateDirectories)
        }
    }

    public func removeItem(at path: String) async throws {
        switch try resolver.resolve(path, in: context, followFinalSymlink: false) {
        case .hostMounted(let guestPath, let hostURL, let canonicalRoot):
            if hostURL.path == canonicalRoot {
                throw RuntimeError.pathEscapeDenied(path: path, reason: "Cannot remove mount root directory '\(guestPath)'.")
            }
            var sb = DarwinOrGlibcStat()
            guard lstat(hostURL.path, &sb) == 0 else {
                throw RuntimeError.fileNotFound(path: path)
            }
            do {
                try FileManager.default.removeItem(at: hostURL)
            } catch {
                throw RuntimeError.ioFailure(operation: "removeItem", path: path, reason: error.localizedDescription)
            }
        case .guestVirtual(let guestPath):
            let vfs = try requireGuestVFS(for: guestPath)
            try await vfs.removeItem(at: guestPath)
        }
    }

    public func createDirectory(at path: String, withIntermediateDirectories: Bool) async throws {
        switch try resolver.resolve(path, in: context) {
        case .hostMounted(_, let hostURL, _):
            do {
                try FileManager.default.createDirectory(
                    at: hostURL,
                    withIntermediateDirectories: withIntermediateDirectories
                )
            } catch {
                throw RuntimeError.ioFailure(operation: "createDirectory", path: path, reason: error.localizedDescription)
            }
        case .guestVirtual(let guestPath):
            let vfs = try requireGuestVFS(for: guestPath)
            try await vfs.createDirectory(at: guestPath, withIntermediateDirectories: withIntermediateDirectories)
        }
    }

    public func listDirectory(at path: String) async throws -> [FileEntry] {
        switch try resolver.resolve(path, in: context) {
        case .hostMounted(let guestPath, let hostURL, _):
            let dirStat = try Self.statSync(at: hostURL, originalPath: path)
            guard dirStat.kind == .directory else {
                throw RuntimeError.notDirectory(path: path)
            }
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: hostURL.path).sorted()
            } catch {
                throw RuntimeError.ioFailure(operation: "listDirectory", path: path, reason: error.localizedDescription)
            }
            var entries: [FileEntry] = []
            entries.reserveCapacity(names.count)
            for name in names {
                let childURL = hostURL.appendingPathComponent(name)
                let childGuest = guestPath.hasSuffix("/")
                    ? "\(guestPath)\(name)"
                    : "\(guestPath)/\(name)"
                let childStat = try Self.statSync(at: childURL, originalPath: childGuest)
                entries.append(FileEntry(name: name, guestPath: childGuest, stat: childStat))
            }
            return entries
        case .guestVirtual(let guestPath):
            let vfs = try requireGuestVFS(for: guestPath)
            return try await vfs.listDirectory(at: guestPath)
        }
    }

    public func stat(at path: String) async throws -> FileStat {
        try await stat(at: path, followLinks: false)
    }

    public func stat(at path: String, followLinks: Bool) async throws -> FileStat {
        switch try resolver.resolve(path, in: context, followFinalSymlink: followLinks) {
        case .hostMounted(_, let hostURL, _):
            return try Self.statSync(at: hostURL, originalPath: path, followLinks: followLinks)
        case .guestVirtual(let guestPath):
            let vfs = try requireGuestVFS(for: guestPath)
            return try await vfs.stat(at: guestPath, followLinks: followLinks)
        }
    }

    public func exists(at path: String) async -> Bool {
        guard let resolved = try? resolver.resolve(path, in: context, followFinalSymlink: false) else {
            return false
        }
        switch resolved {
        case .hostMounted(_, let hostURL, _):
            var sb = DarwinOrGlibcStat()
            return lstat(hostURL.path, &sb) == 0
        case .guestVirtual(let guestPath):
            guard let guestVFS else { return false }
            return await guestVFS.exists(at: guestPath)
        }
    }

    public func moveItem(from sourcePath: String, to destinationPath: String) async throws {
        let source = try resolver.resolve(sourcePath, in: context, followFinalSymlink: false)
        let destination = try resolver.resolve(destinationPath, in: context, followFinalSymlink: false)

        switch (source, destination) {
        case (.hostMounted(let srcGuest, let srcURL, let srcRoot), .hostMounted(let dstGuest, let dstURL, let dstRoot)):
            if srcURL.path == srcRoot {
                throw RuntimeError.pathEscapeDenied(path: sourcePath, reason: "Cannot move mount root directory '\(srcGuest)'.")
            }
            if dstURL.path == dstRoot {
                throw RuntimeError.pathEscapeDenied(path: destinationPath, reason: "Cannot overwrite mount root directory '\(dstGuest)'.")
            }
            let fm = FileManager.default
            var srcStat = DarwinOrGlibcStat()
            guard lstat(srcURL.path, &srcStat) == 0 else {
                throw RuntimeError.fileNotFound(path: sourcePath)
            }
            try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            var dstStat = DarwinOrGlibcStat()
            if lstat(dstURL.path, &dstStat) == 0 {
                try fm.removeItem(at: dstURL)
            }
            do {
                try fm.moveItem(at: srcURL, to: dstURL)
            } catch {
                throw RuntimeError.ioFailure(operation: "moveItem", path: sourcePath, reason: error.localizedDescription)
            }

        case (.guestVirtual(let srcGuest), .guestVirtual(let dstGuest)):
            let vfs = try requireGuestVFS(for: srcGuest)
            try await vfs.moveItem(from: srcGuest, to: dstGuest)

        default:
            // Cross-boundary move between host mount and guest rootfs: copy bytes and remove source.
            let data = try await readFile(at: source.guestPath)
            try await writeFile(data, at: destination.guestPath, createIntermediateDirectories: true)
            try await removeItem(at: source.guestPath)
        }
    }

    private func requireGuestVFS(for guestPath: String) throws -> any GuestVFSDelegate {
        guard let guestVFS else {
            throw RuntimeError.notReady(currentState: .uninitialized)
        }
        return guestVFS
    }

    internal static func statSync(at url: URL, originalPath: String, followLinks: Bool = false) throws -> FileStat {
        var sb = DarwinOrGlibcStat()
        let rc = fstatat(AT_FDCWD, url.path, &sb, followLinks ? 0 : AT_SYMLINK_NOFOLLOW)
        guard rc == 0 else {
            if errno == ENOENT {
                throw RuntimeError.fileNotFound(path: originalPath)
            }
            throw RuntimeError.ioFailure(
                operation: followLinks ? "stat" : "lstat",
                path: originalPath,
                reason: String(cString: strerror(errno))
            )
        }

        let kind: FileEntryKind
        switch sb.st_mode & S_IFMT {
        case S_IFREG: kind = .regularFile
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symbolicLink
        default: kind = .other
        }

        #if canImport(Darwin)
        let mtime = Date(timeIntervalSince1970: Double(sb.st_mtimespec.tv_sec) + Double(sb.st_mtimespec.tv_nsec) / 1e9)
        #else
        let mtime = Date(timeIntervalSince1970: Double(sb.st_mtim.tv_sec) + Double(sb.st_mtim.tv_nsec) / 1e9)
        #endif

        return FileStat(
            kind: kind,
            size: UInt64(max(0, sb.st_size)),
            modifiedAt: mtime,
            permissions: UInt16(sb.st_mode & 0o7777)
        )
    }

    #if canImport(Darwin)
    private typealias DarwinOrGlibcStat = Darwin.stat
    #elseif canImport(Glibc)
    private typealias DarwinOrGlibcStat = Glibc.stat
    #endif
}
