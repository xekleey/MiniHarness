import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI

/// Dedicated native Search tab page for locating and opening both Pure Chats and Workspace sessions.
struct SessionSearchView: View {
    let pureChats: [PureChatSummary]
    let sessions: [SessionProjection]
    var workspaces: [Workspace] = []
    var sshHosts: [SSHHostProfile] = []
    @Binding var searchText: String
    let errorBanner: String?
    let onDismissError: () -> Void
    let onOpenPureChat: (PureChatID) -> Void
    let onRenamePureChat: (PureChatID, String) async -> Void
    let onDeletePureChat: (PureChatID) async -> Void
    let onOpenSession: (SessionID) -> Void
    let onRenameSession: (SessionID, String) async -> Void
    let onDeleteSession: (SessionID) async -> Void

    @State private var renamingPureChat: PureChatSummary?
    @State private var renamingSession: SessionProjection?
    @State private var renameDraft: String = ""

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matchingPureChats: [PureChatSummary] {
        guard !trimmedQuery.isEmpty else { return pureChats }
        return pureChats.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.lastMessagePreview.localizedCaseInsensitiveContains(trimmedQuery)
                || "Chat".localizedCaseInsensitiveContains(trimmedQuery)
                || String(localized: "Chat").localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private func sshHost(for session: SessionProjection) -> SSHHostProfile? {
        guard let hostID = session.activeRuntimeID?.sshHostID else { return nil }
        return sshHosts.first(where: { $0.id == hostID })
    }

    private func workspace(for session: SessionProjection) -> Workspace? {
        if let explicitID = session.sharedWorkspaceID,
           let matched = workspaces.first(where: { $0.id == explicitID }) {
            return matched
        }
        return nil
    }

    private func agentDriverLabel(for session: SessionProjection) -> String? {
        guard case .acp(let profileID) = session.agentDriverID else { return nil }
        if let host = sshHost(for: session),
           let match = host.acpAgents.first(where: { $0.id == profileID }) {
            return match.displayName
        }
        for host in sshHosts {
            if let match = host.acpAgents.first(where: { $0.id == profileID }) {
                return match.displayName
            }
        }
        return String(localized: "External ACP Agent")
    }

    private var matchingSessions: [SessionProjection] {
        guard !trimmedQuery.isEmpty else { return sessions }
        return sessions.filter { session in
            let displayLabel = WorkspacePathFormatter.displayLabel(
                for: session.workingDirectory,
                binding: session.workspaceBinding,
                runtimeID: session.activeRuntimeID ?? .defaultLocal,
                sshHostLabel: sshHost(for: session)?.displayName
            )
            if session.displayTitle.localizedCaseInsensitiveContains(trimmedQuery)
                || session.lastMessagePreview.localizedCaseInsensitiveContains(trimmedQuery)
                || displayLabel.localizedCaseInsensitiveContains(trimmedQuery)
                || (!session.isIsolatedSession && session.workingDirectory.localizedCaseInsensitiveContains(trimmedQuery))
                || (session.isIsolatedSession && (
                    "Session Folder".localizedCaseInsensitiveContains(trimmedQuery)
                    || WorkspacePathFormatter.isolatedFolderLocalizedTitle.localizedCaseInsensitiveContains(trimmedQuery)
                )) {
                return true
            }
            if let host = sshHost(for: session),
               (host.displayName.localizedCaseInsensitiveContains(trimmedQuery)
                || host.hostname.localizedCaseInsensitiveContains(trimmedQuery)
                || host.endpointLabel.localizedCaseInsensitiveContains(trimmedQuery)
                || "ssh".localizedCaseInsensitiveContains(trimmedQuery)) {
                return true
            }
            if let ws = workspace(for: session),
               (ws.name.localizedCaseInsensitiveContains(trimmedQuery)
                || ws.rootPath.localizedCaseInsensitiveContains(trimmedQuery)) {
                return true
            }
            if let agentLabel = agentDriverLabel(for: session),
               (agentLabel.localizedCaseInsensitiveContains(trimmedQuery)
                || "acp".localizedCaseInsensitiveContains(trimmedQuery)) {
                return true
            }
            return false
        }
    }

    private var hasAnyMatches: Bool {
        !matchingPureChats.isEmpty || !matchingSessions.isEmpty
    }

    var body: some View {
        Group {
            if !hasAnyMatches && errorBanner == nil {
                    if trimmedQuery.isEmpty {
                        LiquidGlassEmptyStateView(
                            "Search Chats",
                            systemImage: "magnifyingglass",
                            gradientColors: [Color(red: 0.24, green: 0.77, blue: 1.0), .indigo],
                            emblemSize: 76
                        )
                    } else {
                        ContentUnavailableView.search(text: trimmedQuery)
                    }
                } else {
                    List {
                        if let error = errorBanner {
                            Section {
                                HStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.red)
                                    Text(error)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                    Spacer()
                                    Button(action: onDismissError) {
                                        Image(systemName: "xmark")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if !matchingPureChats.isEmpty {
                            Section(
                                trimmedQuery.isEmpty
                                    ? String(localized: "Chats")
                                    : String(localized: "Chats (\(matchingPureChats.count))")
                            ) {
                                ForEach(matchingPureChats) { chat in
                                    Button {
                                        onOpenPureChat(chat.id)
                                    } label: {
                                        PureChatRowView(chat: chat, showsChatBadge: true)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button {
                                            renameDraft = chat.renamePrefillTitle
                                            renamingPureChat = chat
                                        } label: {
                                            Label("Rename", systemImage: "pencil")
                                        }
                                        Button(role: .destructive) {
                                            Task { await onDeletePureChat(chat.id) }
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        Button(role: .destructive) {
                                            Task { await onDeletePureChat(chat.id) }
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        }

                        if !matchingSessions.isEmpty {
                            Section(
                                trimmedQuery.isEmpty
                                    ? String(localized: "Workspaces")
                                    : String(localized: "Workspaces (\(matchingSessions.count))")
                            ) {
                                ForEach(matchingSessions) { session in
                                    Button {
                                        onOpenSession(session.sessionID)
                                    } label: {
                                        SessionRowView(
                                            session: session,
                                            sshHostLabel: sshHost(for: session)?.displayName,
                                            agentDriverLabel: agentDriverLabel(for: session),
                                            showsWorkspaceBadge: true
                                        )
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button {
                                            renameDraft = session.renamePrefillTitle
                                            renamingSession = session
                                        } label: {
                                            Label("Rename", systemImage: "pencil")
                                        }
                                        Button(role: .destructive) {
                                            Task { await onDeleteSession(session.sessionID) }
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        Button(role: .destructive) {
                                            Task { await onDeleteSession(session.sessionID) }
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
        .alert(
            "Rename Chat",
            isPresented: Binding(
                get: { renamingPureChat != nil },
                set: { if !$0 { renamingPureChat = nil } }
            ),
            presenting: renamingPureChat
        ) { chat in
            TextField("Chat title", text: $renameDraft)
            Button("Save") {
                let newTitle = renameDraft
                Task { await onRenamePureChat(chat.id, newTitle) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            "Rename Chat",
            isPresented: Binding(
                get: { renamingSession != nil },
                set: { if !$0 { renamingSession = nil } }
            ),
            presenting: renamingSession
        ) { session in
            TextField("Chat title", text: $renameDraft)
            Button("Save") {
                let newTitle = renameDraft
                Task { await onRenameSession(session.sessionID, newTitle) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
