import Foundation
import MiniAgentCore
import MiniRuntimeSPI

/// Sort order options for the unified Linux POSIX file browser.
enum FileBrowserSortKey: String, CaseIterable, Identifiable, Sendable {
    case name
    case modified
    case size

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .name: return String(localized: "Name")
        case .modified: return String(localized: "Date Modified")
        case .size: return String(localized: "Size")
        }
    }
}

/// `@MainActor @Observable` view model driving the single unified Linux POSIX File Browser
/// across sessions, workspaces, and Linux Runtime root browsing.
@MainActor
@Observable
final class FileBrowserViewModel {
    private static let sortKeyDefaultsKey = "dev.miniharness.fileBrowser.sortKey"
    private static let sortAscendingDefaultsKey = "dev.miniharness.fileBrowser.sortAscending"
    private static let showHiddenDefaultsKey = "dev.miniharness.fileBrowser.showHidden"
    private static let maxVFSPreviewBytes = 16 * 1024 * 1024
    private static let maxUploadFileBytes = 32 * 1024 * 1024

    private static let protectedSystemPaths: Set<String> = [
        "/",
        "/bin",
        "/dev",
        "/etc",
        "/lib",
        "/proc",
        "/root",
        "/sbin",
        "/sys",
        "/tmp",
        "/usr",
        "/var",
        "/var/harness",
        WorkspaceStorageLayout.isolatedChatsGuestRoot,
        WorkspaceStorageLayout.attachmentsGuestRoot,
        WorkspaceStorageLayout.offloadsGuestRoot,
        WorkspaceStorageLayout.workspacesGuestRoot,
    ]

    let container: AppContainer
    /// Target execution runtime (`.defaultLocal` or `.ssh(hostID:)`).
    let runtimeID: RuntimeID
    /// Optional bound session ID when opened from a chat session.
    let sessionID: SessionID?
    /// Strongly-typed workspace ownership binding; `.isolated` locks navigation and breadcrumbs inside the session folder.
    let workspaceBinding: SessionWorkspaceBinding
    let isolatedRootDisplayName: String?
    let resourceResolver: ResourceURLResolver

    private(set) var initialDirectory: String
    private(set) var currentGuestPath: String
    private(set) var entries: [FileEntry] = []
    private(set) var isLoading: Bool = false
    var errorMessage: String?

    var sortKey: FileBrowserSortKey {
        didSet {
            UserDefaults.standard.set(sortKey.rawValue, forKey: Self.sortKeyDefaultsKey)
        }
    }
    var sortAscending: Bool {
        didSet {
            UserDefaults.standard.set(sortAscending, forKey: Self.sortAscendingDefaultsKey)
        }
    }
    var showHiddenFiles: Bool {
        didSet {
            UserDefaults.standard.set(showHiddenFiles, forKey: Self.showHiddenDefaultsKey)
        }
    }

    var selectedPreviewResource: ResolvedHarnessResource?

    private let ephemeralContextSessionID = SessionID()
    private let vfsPreviewStagingDirectory: URL

    static func isProtectedSystemPath(_ guestPath: String) -> Bool {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        return protectedSystemPaths.contains(normalized)
    }

    var isolatedRootGuestPath: String? {
        guard !isRemoteSSH, case .isolated(let ownerID) = workspaceBinding else { return nil }
        return WorkspaceStorageLayout.isolatedChatGuestPath(for: ownerID)
    }

    var isIsolatedScoped: Bool {
        isolatedRootGuestPath != nil
    }

    var isolatedRootTitle: String {
        let trimmed = isolatedRootDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? WorkspacePathFormatter.isolatedFolderLocalizedTitle : trimmed
    }

    func isProtectedPath(_ guestPath: String) -> Bool {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        if Self.isProtectedSystemPath(normalized) {
            return true
        }
        if let isolatedRoot = isolatedRootGuestPath, normalized == isolatedRoot {
            return true
        }
        return false
    }

    var displayCurrentPath: String {
        WorkspacePathFormatter.displayLabel(
            for: currentGuestPath,
            binding: workspaceBinding,
            runtimeID: runtimeID
        )
    }

    var visibleEntries: [FileEntry] {
        let filtered = showHiddenFiles
            ? entries
            : entries.filter { !$0.name.hasPrefix(".") }

        return filtered.sorted { lhs, rhs in
            if lhs.stat.kind == .directory && rhs.stat.kind != .directory { return true }
            if lhs.stat.kind != .directory && rhs.stat.kind == .directory { return false }

            let comparison: ComparisonResult
            switch sortKey {
            case .name:
                comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            case .modified:
                let lDate = lhs.stat.modifiedAt ?? .distantPast
                let rDate = rhs.stat.modifiedAt ?? .distantPast
                if lDate == rDate {
                    comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                } else {
                    comparison = lDate < rDate ? .orderedAscending : .orderedDescending
                }
            case .size:
                if lhs.stat.size == rhs.stat.size {
                    comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                } else {
                    comparison = lhs.stat.size < rhs.stat.size ? .orderedAscending : .orderedDescending
                }
            }
            return sortAscending ? (comparison == .orderedAscending) : (comparison == .orderedDescending)
        }
    }

    var isRemoteSSH: Bool {
        runtimeID.isRemoteSSH
    }

    var navigationTitle: String {
        if let isolatedRoot = isolatedRootGuestPath {
            if currentGuestPath == isolatedRoot {
                return isolatedRootTitle
            }
            let name = URL(fileURLWithPath: currentGuestPath).lastPathComponent
            return name.isEmpty || name == "/" ? isolatedRootTitle : name
        }
        if currentGuestPath == "/" {
            return isRemoteSSH ? String(localized: "Remote Root (/)") : String(localized: "Linux Root (/)")
        }
        if isRemoteSSH {
            let name = URL(fileURLWithPath: currentGuestPath).lastPathComponent
            return name.isEmpty || name == "/" ? currentGuestPath : name
        }
        return WorkspaceStorageLayout.localizedDisplayName(forWorkingDirectory: currentGuestPath)
    }

    private var sessionContext: RuntimeSessionContext {
        RuntimeSessionContext(
            sessionID: sessionID ?? ephemeralContextSessionID,
            workingDirectory: initialDirectory
        )
    }

    private func resolveFileSystem() async throws -> any SessionFileSystem {
        try await container.sessionFileSystem(
            for: sessionID ?? ephemeralContextSessionID,
            runtimeID: runtimeID,
            workingDirectory: initialDirectory
        )
    }

    init(
        container: AppContainer,
        runtimeID: RuntimeID = .defaultLocal,
        initialDirectory: String = WorkspaceStorageLayout.workspacesGuestRoot,
        sessionID: SessionID? = nil,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        isolatedRootDisplayName: String? = nil
    ) {
        let normalized = runtimeID.isRemoteSSH
            ? SSHWorkspaceEntry.normalizeRemotePath(initialDirectory)
            : GuestPathResolver.normalizeLexicalAbsolutePath(initialDirectory)
        let effectiveInitial: String
        if !runtimeID.isRemoteSSH, case .isolated(let ownerID) = workspaceBinding {
            let isolatedRoot = WorkspaceStorageLayout.isolatedChatGuestPath(for: ownerID)
            let prefix = isolatedRoot + "/"
            effectiveInitial = (normalized == isolatedRoot || normalized.hasPrefix(prefix))
                ? normalized
                : isolatedRoot
        } else {
            effectiveInitial = normalized
        }
        self.container = container
        self.runtimeID = runtimeID
        self.sessionID = sessionID
        self.workspaceBinding = workspaceBinding
        self.isolatedRootDisplayName = isolatedRootDisplayName
        self.initialDirectory = effectiveInitial
        self.currentGuestPath = effectiveInitial
        self.resourceResolver = ResourceURLResolver(layout: container.storageLayout)

        let defaults = UserDefaults.standard
        if let rawSort = defaults.string(forKey: Self.sortKeyDefaultsKey),
           let parsedSort = FileBrowserSortKey(rawValue: rawSort) {
            self.sortKey = parsedSort
        } else {
            self.sortKey = .name
        }
        if defaults.object(forKey: Self.sortAscendingDefaultsKey) != nil {
            self.sortAscending = defaults.bool(forKey: Self.sortAscendingDefaultsKey)
        } else {
            self.sortAscending = true
        }
        self.showHiddenFiles = defaults.bool(forKey: Self.showHiddenDefaultsKey)
        self.vfsPreviewStagingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-vfs-preview-\(UUID().uuidString.lowercased())", isDirectory: true)
    }

    deinit {
        let stagingDir = vfsPreviewStagingDirectory
        if FileManager.default.fileExists(atPath: stagingDir.path) {
            try? FileManager.default.removeItem(at: stagingDir)
        }
    }

    var isAtInitialDirectory: Bool {
        currentGuestPath == initialDirectory
    }

    var canNavigateUp: Bool {
        if let isolatedRoot = isolatedRootGuestPath {
            return currentGuestPath != isolatedRoot
        }
        return currentGuestPath != "/" && currentGuestPath != "~"
    }

    var isCurrentDirectoryHostMounted: Bool {
        guard !isRemoteSSH else { return false }
        return currentGuestPath == WorkspaceStorageLayout.workspacesGuestRoot
            || currentGuestPath.hasPrefix(WorkspaceStorageLayout.workspacesGuestRoot + "/")
            || currentGuestPath == WorkspaceStorageLayout.harnessGuestRoot
            || currentGuestPath.hasPrefix(WorkspaceStorageLayout.harnessGuestRoot + "/")
    }

    var pathBreadcrumbs: [(label: String, guestPath: String)] {
        if let isolatedRoot = isolatedRootGuestPath {
            var crumbs: [(String, String)] = [(isolatedRootTitle, isolatedRoot)]
            let prefix = isolatedRoot + "/"
            if currentGuestPath.hasPrefix(prefix) {
                let tail = String(currentGuestPath.dropFirst(prefix.count))
                let parts = tail.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                var accumulated = isolatedRoot
                for part in parts {
                    accumulated += "/\(part)"
                    crumbs.append((part, accumulated))
                }
            }
            return crumbs
        }
        if currentGuestPath == "~" {
            return [("~", "~")]
        }
        if currentGuestPath.hasPrefix("~/") {
            var crumbs: [(String, String)] = [("~", "~")]
            let tail = String(currentGuestPath.dropFirst(2))
            let parts = tail.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            var accumulated = "~"
            for part in parts {
                accumulated += "/\(part)"
                crumbs.append((part, accumulated))
            }
            return crumbs
        }
        var crumbs: [(String, String)] = [("/", "/")]
        let parts = currentGuestPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var accumulated = ""
        for part in parts {
            accumulated += "/\(part)"
            crumbs.append((part, accumulated))
        }
        return crumbs
    }

    func navigate(to guestPath: String) async {
        let normalized = isRemoteSSH
            ? SSHWorkspaceEntry.normalizeRemotePath(guestPath)
            : GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        if let isolatedRoot = isolatedRootGuestPath {
            let prefix = isolatedRoot + "/"
            guard normalized == isolatedRoot || normalized.hasPrefix(prefix) else {
                errorMessage = String(localized: "Navigation outside this session folder is not allowed.")
                return
            }
        }
        currentGuestPath = normalized
        await reloadDirectory()
    }

    func navigateToInitialDirectory() async {
        await navigate(to: initialDirectory)
    }

    func navigateToHome() async {
        await navigate(to: "~")
    }

    func navigateToAllWorkspaces() async {
        await navigate(to: WorkspaceStorageLayout.workspacesGuestRoot)
    }

    func activateEntry(_ entry: FileEntry) async {
        switch entry.stat.kind {
        case .directory:
            await navigate(to: entry.guestPath)
        case .symbolicLink:
            if await isSymlinkTargetingDirectory(entry.guestPath) {
                await navigate(to: entry.guestPath)
            } else {
                await openPreview(for: entry)
            }
        case .regularFile, .other:
            await openPreview(for: entry)
        }
    }

    private func isSymlinkTargetingDirectory(_ guestPath: String) async -> Bool {
        let normalized = isRemoteSSH
            ? SSHWorkspaceEntry.normalizeRemotePath(guestPath)
            : GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        guard let fs = try? await resolveFileSystem() else {
            return false
        }
        if let followed = try? await fs.stat(at: normalized, followLinks: true) {
            return followed.kind == .directory
        }
        return (try? await fs.listDirectory(at: normalized)) != nil
    }

    func navigateUp() async {
        guard canNavigateUp else { return }
        if currentGuestPath.hasPrefix("~/") {
            let tail = String(currentGuestPath.dropFirst(2))
            let parts = tail.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if parts.count <= 1 {
                currentGuestPath = "~"
            } else {
                currentGuestPath = "~/" + parts.dropLast().joined(separator: "/")
            }
            await reloadDirectory()
            return
        }
        let parts = currentGuestPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.count <= 1 {
            currentGuestPath = "/"
        } else {
            currentGuestPath = "/" + parts.dropLast().joined(separator: "/")
        }
        await reloadDirectory()
    }

    func reloadDirectory() async {
        isLoading = true
        defer { isLoading = false }
        let expectedLocalGen: UInt64? = isRemoteSSH ? nil : container.runtimeRegistry.currentLocalGeneration

        do {
            if !isRemoteSSH {
                try container.storageLayout.ensureBaseDirectoriesExist()
                _ = try? container.storageLayout.ensureWorkspaceDirectoryExists(at: initialDirectory)
                if !isCurrentDirectoryHostMounted,
                   let (resolved, resolvedGen) = try? await container.runtimeRegistry.resolveSessionRuntime(for: runtimeID) {
                    if let expectedLocalGen, let resolvedGen, expectedLocalGen != resolvedGen {
                        return
                    }
                    let state = await resolved.currentState
                    if !state.isReady {
                        try await resolved.boot()
                    }
                }
            }
            let fs = try await resolveFileSystem()
            let listed = try await fs.listDirectory(at: currentGuestPath)
            if let expectedLocalGen, container.runtimeRegistry.currentLocalGeneration != expectedLocalGen {
                return
            }
            self.entries = listed.sorted { lhs, rhs in
                if lhs.stat.kind == .directory && rhs.stat.kind != .directory { return true }
                if lhs.stat.kind != .directory && rhs.stat.kind == .directory { return false }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            errorMessage = nil
        } catch {
            if let expectedLocalGen, container.runtimeRegistry.currentLocalGeneration != expectedLocalGen {
                return
            }
            self.entries = []
            errorMessage = error.localizedDescription
        }
    }

    func createFolder(named name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let targetPath = currentGuestPath == "/" ? "/\(trimmed)" : "\(currentGuestPath)/\(trimmed)"
        do {
            let fs = try await resolveFileSystem()
            try await fs.createDirectory(at: targetPath, withIntermediateDirectories: true)
            await reloadDirectory()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteEntry(_ entry: FileEntry) async {
        if isProtectedPath(entry.guestPath) {
            errorMessage = String(localized: "Protected system directory '\(entry.guestPath)' cannot be deleted.")
            return
        }
        do {
            let fs = try await resolveFileSystem()
            try await fs.removeItem(at: entry.guestPath)
            await reloadDirectory()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func importFile(from securityScopedURL: URL) async {
        await importItems(from: [securityScopedURL])
    }

    func importItems(from securityScopedURLs: [URL]) async {
        guard !securityScopedURLs.isEmpty else { return }
        let fs: any SessionFileSystem
        do {
            fs = try await resolveFileSystem()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        var firstError: Error?

        for url in securityScopedURLs {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                try await copyImportedItem(from: url, intoDirectory: currentGuestPath, fs: fs)
            } catch {
                if firstError == nil { firstError = error }
            }
        }

        await reloadDirectory()
        if let firstError {
            errorMessage = firstError.localizedDescription
        }
    }

    private func copyImportedItem(
        from sourceURL: URL,
        intoDirectory parentGuestDir: String,
        fs: any SessionFileSystem
    ) async throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDir) else {
            return
        }
        let name = sourceURL.lastPathComponent
        let targetPath = parentGuestDir == "/" ? "/\(name)" : "\(parentGuestDir)/\(name)"

        if isDir.boolValue {
            try await fs.createDirectory(at: targetPath, withIntermediateDirectories: true)
            let children = try FileManager.default.contentsOfDirectory(
                at: sourceURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            for child in children {
                try await copyImportedItem(from: child, intoDirectory: targetPath, fs: fs)
            }
        } else {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path),
               let size = attrs[.size] as? NSNumber,
               size.uint64Value > UInt64(Self.maxUploadFileBytes) {
                let limitText = ByteCountFormatter.string(
                    fromByteCount: Int64(Self.maxUploadFileBytes),
                    countStyle: .file
                )
                throw RuntimeError.ioFailure(
                    operation: "upload",
                    path: targetPath,
                    reason: String(localized: "File '\(name)' exceeds the \(limitText) upload limit.")
                )
            }
            let data = try Data(contentsOf: sourceURL)
            try await fs.writeFile(data, at: targetPath, createIntermediateDirectories: true)
        }
    }

    func openPreview(for entry: FileEntry) async {
        let sizeHint: UInt64? = entry.stat.kind == .symbolicLink ? nil : entry.stat.size
        await openPreview(forPath: entry.guestPath, knownSize: sizeHint)
    }

    func openPreview(forPath guestPath: String, knownSize: UInt64? = nil) async {
        do {
            let canonicalGuestPath = isRemoteSSH
                ? SSHWorkspaceEntry.normalizeRemotePath(guestPath)
                : GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
            if !isRemoteSSH,
               let resolved = try? resourceResolver.resolver.resolve(canonicalGuestPath, in: sessionContext),
               case .hostMounted = resolved {
                selectedPreviewResource = try resourceResolver.resolve(path: canonicalGuestPath, in: sessionContext)
                errorMessage = nil
                return
            }

            let limitText = ByteCountFormatter.string(
                fromByteCount: Int64(Self.maxVFSPreviewBytes),
                countStyle: .file
            )
            if let knownSize, knownSize > UInt64(Self.maxVFSPreviewBytes) {
                errorMessage = String(localized: "File is larger than the \(limitText) preview limit.")
                return
            }
            let fs = try await resolveFileSystem()
            // Always follow symlinks via stat before reading so a symlink to a multi-GB file cannot OOM the app.
            if let followedStat = try? await fs.stat(at: canonicalGuestPath, followLinks: true) {
                if followedStat.kind == .directory {
                    await navigate(to: canonicalGuestPath)
                    return
                }
                if followedStat.size > UInt64(Self.maxVFSPreviewBytes) {
                    errorMessage = String(localized: "File is larger than the \(limitText) preview limit.")
                    return
                }
            }
            let data = try await fs.readFile(at: canonicalGuestPath)
            if data.count > Self.maxVFSPreviewBytes {
                errorMessage = String(localized: "File is larger than the \(limitText) preview limit.")
                return
            }
            let stagedURL = try stageGuestPreviewFile(data: data, guestPath: canonicalGuestPath)
            let fileName = stagedURL.lastPathComponent
            selectedPreviewResource = ResolvedHarnessResource(
                guestPath: canonicalGuestPath,
                hostURL: stagedURL,
                fileName: fileName,
                kind: ResourceURLResolver.classify(url: stagedURL),
                fileSize: UInt64(data.count),
                exists: true
            )
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func stageGuestPreviewFile(data: Data, guestPath: String) throws -> URL {
        let fm = FileManager.default
        let slotDir = vfsPreviewStagingDirectory.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try fm.createDirectory(at: slotDir, withIntermediateDirectories: true)
        let rawName = URL(fileURLWithPath: guestPath).lastPathComponent
        let fileName = rawName.isEmpty || rawName == "/" ? "file" : rawName
        let fileURL = slotDir.appendingPathComponent(fileName, isDirectory: false)
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }
}
