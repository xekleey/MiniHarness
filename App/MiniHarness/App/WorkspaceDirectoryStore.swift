import Foundation
import MiniRuntimeSPI

/// Lightweight metadata describing a real workspace folder under `/workspaces/<name>`.
struct WorkspaceFolder: Identifiable, Sendable, Hashable {
    let name: String
    let guestPath: String
    let hostURL: URL
    let modifiedAt: Date?

    var id: String { guestPath }
}

enum WorkspaceDirectoryError: Error, LocalizedError, Equatable {
    case invalidName(String)
    case alreadyExists(String)
    case notFound(String)
    case workspaceInUse(String)

    var errorDescription: String? {
        switch self {
        case .invalidName(let raw):
            return String(localized: "Invalid workspace folder name '\(raw)'.")
        case .alreadyExists(let name):
            return String(localized: "A workspace folder named '\(name)' already exists.")
        case .notFound(let name):
            return String(localized: "Workspace folder '\(name)' was not found.")
        case .workspaceInUse(let name):
            return String(localized: "Workspace '\(name)' has an active running chat. Stop the chat first.")
        }
    }
}

/// Manages real top-level workspace directories under `<base>/workspaces/` (`/workspaces/*`).
///
/// Workspaces are ordinary folders completely independent of chat session lifecycles:
/// multiple chats may bind to the same workspace folder, and deleting a chat never deletes its folder.
struct WorkspaceDirectoryStore: Sendable {
    let layout: WorkspaceStorageLayout

    init(layout: WorkspaceStorageLayout) {
        self.layout = layout
    }

    func listWorkspaces() throws -> [WorkspaceFolder] {
        try layout.ensureBaseDirectoriesExist()
        let fm = FileManager.default
        let rootURL = layout.workspacesDirectory
        let names = try fm.contentsOfDirectory(atPath: rootURL.path)

        var folders: [WorkspaceFolder] = []
        folders.reserveCapacity(names.count)
        for name in names {
            if name.hasPrefix(".") { continue }
            let url = rootURL.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let modified = attrs?[.modificationDate] as? Date
            folders.append(
                WorkspaceFolder(
                    name: name,
                    guestPath: layout.workspaceGuestPath(named: name),
                    hostURL: url,
                    modifiedAt: modified
                )
            )
        }

        return folders.sorted { lhs, rhs in
            lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    func listLocalWorkspaces() throws -> [Workspace] {
        try listWorkspaces().map { folder in
            Workspace(
                id: Workspace.localWorkspaceID(folderName: folder.name),
                name: folder.name,
                target: .local(folderName: folder.name),
                defaultDriverID: .builtIn,
                modifiedAt: folder.modifiedAt
            )
        }
    }

    @discardableResult
    func createWorkspace(named rawName: String) throws -> WorkspaceFolder {
        guard let name = WorkspaceStorageLayout.sanitizeWorkspaceFolderName(rawName) else {
            throw WorkspaceDirectoryError.invalidName(rawName)
        }
        try layout.ensureBaseDirectoriesExist()
        let url = layout.workspaceDirectory(named: name)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            throw WorkspaceDirectoryError.alreadyExists(name)
        }
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return WorkspaceFolder(
            name: name,
            guestPath: layout.workspaceGuestPath(named: name),
            hostURL: url,
            modifiedAt: Date()
        )
    }

    @discardableResult
    func renameWorkspace(named oldName: String, to newRawName: String) throws -> WorkspaceFolder {
        guard let validatedOld = WorkspaceStorageLayout.sanitizeWorkspaceFolderName(oldName),
              validatedOld == oldName else {
            throw WorkspaceDirectoryError.invalidName(oldName)
        }
        guard let newName = WorkspaceStorageLayout.sanitizeWorkspaceFolderName(newRawName) else {
            throw WorkspaceDirectoryError.invalidName(newRawName)
        }
        let fm = FileManager.default
        let srcURL = layout.workspaceDirectory(named: validatedOld)
        let dstURL = layout.workspaceDirectory(named: newName)
        guard fm.fileExists(atPath: srcURL.path) else {
            throw WorkspaceDirectoryError.notFound(validatedOld)
        }
        if validatedOld != newName, fm.fileExists(atPath: dstURL.path) {
            throw WorkspaceDirectoryError.alreadyExists(newName)
        }
        if validatedOld != newName {
            try fm.moveItem(at: srcURL, to: dstURL)
        }
        return WorkspaceFolder(
            name: newName,
            guestPath: layout.workspaceGuestPath(named: newName),
            hostURL: dstURL,
            modifiedAt: Date()
        )
    }

    func deleteWorkspace(named name: String) throws {
        guard let validatedName = WorkspaceStorageLayout.sanitizeWorkspaceFolderName(name),
              validatedName == name else {
            throw WorkspaceDirectoryError.invalidName(name)
        }
        let fm = FileManager.default
        let url = layout.workspaceDirectory(named: validatedName)
        guard fm.fileExists(atPath: url.path) else {
            throw WorkspaceDirectoryError.notFound(validatedName)
        }
        try fm.removeItem(at: url)
    }
}
