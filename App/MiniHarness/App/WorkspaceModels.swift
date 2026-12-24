import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - Unified Single-Source-of-Truth Workspace Model

/// Identifies where a workspace physically lives. `runtimeID` and `rootPath` are strictly derived
/// from `WorkspaceTarget`, eliminating duplicate fields and cross-field inconsistency.
enum WorkspaceTarget: Sendable, Codable, Equatable, Hashable {
    case local(folderName: String)
    case ssh(hostID: SSHHostID, remotePath: String)
}

/// First-class workspace entity unifying local `/workspaces/*` folders and remote SSH directories.
struct Workspace: Identifiable, Sendable, Codable, Equatable, Hashable {
    let id: String
    var name: String
    var target: WorkspaceTarget
    var defaultDriverID: AgentDriverID
    var modifiedAt: Date?

    /// Display label of the remote SSH host (populated for `.ssh` workspaces; `nil` for `.local`).
    var sshHostLabel: String?

    init(
        id: String,
        name: String,
        target: WorkspaceTarget,
        defaultDriverID: AgentDriverID = .builtIn,
        modifiedAt: Date? = nil,
        sshHostLabel: String? = nil
    ) {
        self.id = id
        self.name = name
        self.target = target
        self.defaultDriverID = defaultDriverID
        self.modifiedAt = modifiedAt
        self.sshHostLabel = sshHostLabel
    }

    /// Logical runtime route for this workspace. For `.local`, prefer resolving the active local
    /// engine via `RuntimeRegistry` at execution/terminal/session creation time.
    var runtimeID: RuntimeID {
        switch target {
        case .local:
            return .defaultLocal
        case .ssh(let hostID, _):
            return .ssh(hostID: hostID)
        }
    }

    func resolvedRuntimeID(activeLocalRuntimeID: RuntimeID?) -> RuntimeID {
        switch target {
        case .local:
            return activeLocalRuntimeID ?? .defaultLocal
        case .ssh(let hostID, _):
            return .ssh(hostID: hostID)
        }
    }

    var rootPath: String {
        switch target {
        case .local(let folderName):
            return "\(WorkspaceStorageLayout.workspacesGuestRoot)/\(folderName)"
        case .ssh(_, let remotePath):
            return GuestPathResolver.normalizeLexicalAbsolutePath(remotePath)
        }
    }

    var isLocal: Bool {
        if case .local = target { return true }
        return false
    }

    var isSSH: Bool {
        if case .ssh = target { return true }
        return false
    }

    var localFolderName: String? {
        if case .local(let folderName) = target { return folderName }
        return nil
    }

    var sshHostID: SSHHostID? {
        if case .ssh(let hostID, _) = target { return hostID }
        return nil
    }

    var sshWorkspaceEntryID: UUID? {
        guard isSSH, id.hasPrefix("ssh:") else { return nil }
        return UUID(uuidString: String(id.dropFirst(4)))
    }

    static func localWorkspaceID(folderName: String) -> String {
        "\(WorkspaceStorageLayout.workspacesGuestRoot)/\(folderName)"
    }
}

// MARK: - Session & PureChat Title Presentation

extension PureChatSummary {
    /// Localized display title for lists and navigation bars without mutating persistence.
    var displayTitle: String {
        hasTitle ? title : String(localized: "New Chat")
    }

    /// Initial text for rename prompts (empty when untitled so users do not need to erase a placeholder).
    var renamePrefillTitle: String {
        hasTitle ? title : ""
    }
}

extension SessionProjection {
    /// Localized display title for lists and navigation bars without mutating persistence.
    var displayTitle: String {
        if hasTitle {
            return title
        }
        return isIsolatedSession ? String(localized: "New Session") : String(localized: "New Chat")
    }

    /// Initial text for rename prompts (empty when untitled so users do not need to erase a placeholder).
    var renamePrefillTitle: String {
        hasTitle ? title : ""
    }
}
