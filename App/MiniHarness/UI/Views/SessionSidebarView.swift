import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI

/// Native iOS Workspaces home view modeled on Apple Notes / Mail / Home:
/// authentic `.insetGrouped` sections with calm negative space, unified SF Symbol hierarchy,
/// inline header shortcuts (Files / New Chat), and native swipe actions.
struct SessionSidebarView: View {
    @Binding var homeMode: WorkspaceHomeMode
    let sessions: [SessionProjection]
    let workspaces: [Workspace]
    let localFoldersByPath: [String: WorkspaceFolder]
    var sshHosts: [SSHHostProfile] = []
    let sshHostStates: [SSHHostID: RuntimeState]
    let globalStatus: AppGlobalStatusProjection
    let errorBanner: String?
    let onDismissError: () -> Void
    let onSelectSession: (SessionID) -> Void
    let onCreateIsolatedSession: () async -> Void
    let onCreateSession: (RuntimeID, String, SessionWorkspaceBinding, AgentDriverID) async -> Void
    let onPromoteIsolatedSession: (SessionID, String) async -> Bool
    let onBrowseIsolatedSessionFiles: (SessionProjection) -> Void
    let onCreateWorkspace: (String) -> WorkspaceFolder?
    let onAddSSHWorkspace: () -> Void
    var onEditSSHWorkspace: ((Workspace) -> Void)? = nil
    let onRenameWorkspace: (String, String) async -> Void
    let onDeleteWorkspace: (String) async -> Void
    let onDeleteSSHWorkspace: (UUID) async -> Void
    let onBrowseWorkspaceFiles: (RuntimeID, String) -> Void
    let onOpenPortForwarding: (SSHHostID, String) -> Void
    let onRenameSession: (SessionID, String) async -> Void
    let onDeleteSession: (SessionID) async -> Void

    private static let collapsedDefaultsKey = "dev.miniharness.collapsedWorkspaceIDs"
    private static let previewSessionLimit = 5

    @State private var collapsedGroupIDs: Set<String> = {
        let saved = UserDefaults.standard.stringArray(forKey: SessionSidebarView.collapsedDefaultsKey) ?? []
        return Set(saved)
    }()
    @State private var expandedAllSessionGroupIDs: Set<String> = []
    @State private var renamingSession: SessionProjection?
    @State private var renameSessionDraft: String = ""
    @State private var promotingSession: SessionProjection?
    @State private var promoteWorkspaceDraft: String = ""
    @State private var isCreatingWorkspace = false
    @State private var newWorkspaceName: String = ""
    @State private var renamingWorkspace: WorkspaceFolder?
    @State private var renameWorkspaceDraft: String = ""
    @State private var deletingWorkspace: WorkspaceFolder?
    @State private var deletingSSHWorkspace: Workspace?

    private var isolatedTimeGroups: [IsolatedSessionTimeGroup] {
        IsolatedSessionTimeGroup.buildGroups(sessions: sessions)
    }

    private var workspaceGroups: [WorkspaceSessionGroup] {
        WorkspaceSessionGroup.buildGroups(
            workspaces: workspaces,
            sessions: sessions,
            localFoldersByPath: localFoldersByPath
        )
    }

    var body: some View {
        let withWorkspaceAlerts = attachWorkspaceDialogs(to: primaryContent)
        return attachSessionDialogs(to: withWorkspaceAlerts)
    }

    private var primaryContent: some View {
        Group {
            switch homeMode {
            case .sessions:
                if isolatedTimeGroups.isEmpty && errorBanner == nil {
                    emptyIsolatedSessionsView
                } else {
                    isolatedSessionsList
                }
            case .workspaces:
                if workspaceGroups.isEmpty && errorBanner == nil {
                    emptyWorkspacesView
                } else {
                    sidebarList
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Workspace Mode", selection: $homeMode) {
                    ForEach(WorkspaceHomeMode.allCases) { mode in
                        Text(verbatim: mode.displayTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
            }

            ToolbarItem(placement: .topBarTrailing) {
                switch homeMode {
                case .sessions:
                    Button {
                        Task { await onCreateIsolatedSession() }
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("New Session")

                case .workspaces:
                    Menu {
                        Button {
                            newWorkspaceName = ""
                            isCreatingWorkspace = true
                        } label: {
                            Label("New Local Workspace", systemImage: "folder.badge.plus")
                        }

                        Button {
                            onAddSSHWorkspace()
                        } label: {
                            Label("Add SSH Workspace…", systemImage: "server.rack")
                        }
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                    .accessibilityLabel("Add Workspace")
                }
            }
        }
    }

    // MARK: - Isolated Sessions List (OpenMinis Single-Session-Per-Folder Mode)

    private var isolatedSessionsList: some View {
        List {
            if let error = errorBanner {
                errorBannerSection(error)
            }

            ForEach(isolatedTimeGroups) { group in
                Section(group.title) {
                    ForEach(group.sessions) { session in
                        let isolatedRoot = session.isolatedOwnerSessionID.map {
                            WorkspaceStorageLayout.isolatedChatGuestPath(for: $0)
                        }
                        Button {
                            onSelectSession(session.sessionID)
                        } label: {
                            SessionRowView(
                                session: session,
                                workspaceContextPath: isolatedRoot,
                                agentDriverLabel: nil,
                                showsWorkspaceBadge: false,
                                showsDisclosureChevron: true,
                                previewLineLimit: 1
                            )
                            .contentShape(Rectangle())
                        }
                        .tint(.primary)
                        .contextMenu {
                            Button {
                                onBrowseIsolatedSessionFiles(session)
                            } label: {
                                Label("Browse Files", systemImage: "folder")
                            }

                            if session.ownsIsolatedDirectory {
                                Button {
                                    promoteWorkspaceDraft = WorkspacePathFormatter.suggestedWorkspaceName(
                                        fromSessionTitle: session.hasTitle ? session.title : session.lastMessagePreview,
                                        existingNames: Set(localFoldersByPath.values.map(\.name))
                                    )
                                    promotingSession = session
                                } label: {
                                    Label("Save as Workspace…", systemImage: "folder.badge.plus")
                                }
                                .disabled(session.status == .running || session.status == .paused)
                            }

                            Divider()

                            Button {
                                renameSessionDraft = session.renamePrefillTitle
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

                            Button {
                                renameSessionDraft = session.renamePrefillTitle
                                renamingSession = session
                            } label: {
                                Label("Rename", systemImage: "pencil")
                            }
                            .tint(.indigo)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var emptyIsolatedSessionsView: some View {
        LiquidGlassEmptyStateView(
            "No Sessions Yet",
            systemImage: "folder.badge.person.crop",
            subtitle: String(localized: "Each session gets its own dedicated folder. Save any session as a shared workspace later."),
            gradientColors: [Color(red: 0.24, green: 0.77, blue: 1.0), .indigo]
        ) {
            Button {
                Task { await onCreateIsolatedSession() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("New Session")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(ChatTheme.primaryText)
                }
                .padding(.horizontal, 12)
            }
            .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
        }
    }

    // MARK: - Native Inset Grouped Workspaces List

    private var sidebarList: some View {
        List {
            if let error = errorBanner {
                errorBannerSection(error)
            }

            ForEach(workspaceGroups) { group in
                workspaceSection(for: group)
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
    }

    @ViewBuilder
    private func errorBannerSection(_ error: String) -> some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(error)
                    .font(.subheadline)
                    .foregroundStyle(.red)
                Spacer()
                Button(action: onDismissError) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var emptyWorkspacesView: some View {
        LiquidGlassEmptyStateView(
            "No Workspaces Yet",
            systemImage: "folder.fill",
            gradientColors: [Color(red: 0.24, green: 0.77, blue: 1.0), .blue]
        ) {
            Button {
                newWorkspaceName = ""
                isCreatingWorkspace = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("New Workspace Folder")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(ChatTheme.primaryText)
                }
                .padding(.horizontal, 12)
            }
            .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
        }
    }

    // MARK: - Workspace Section

    @ViewBuilder
    private func workspaceSection(for group: WorkspaceSessionGroup) -> some View {
        let isCollapsed = collapsedGroupIDs.contains(group.id)
        let isShowingAll = expandedAllSessionGroupIDs.contains(group.id)
        let visibleSessions: [SessionProjection] = {
            if isShowingAll || group.sessions.count <= Self.previewSessionLimit {
                return group.sessions
            }
            return Array(group.sessions.prefix(Self.previewSessionLimit))
        }()
        let hiddenCount = max(0, group.sessions.count - visibleSessions.count)

        Section {
            if !isCollapsed {
                if group.sessions.isEmpty {
                    Button {
                        Task {
                            await onCreateSession(
                                group.runtimeID,
                                group.guestPath,
                                .shared(workspaceID: group.workspace?.id),
                                group.defaultDriverID
                            )
                        }
                    } label: {
                        Label("New Chat", systemImage: "plus.circle.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                } else {
                    ForEach(visibleSessions) { session in
                        Button {
                            onSelectSession(session.sessionID)
                        } label: {
                            SessionRowView(
                                session: session,
                                workspaceContextPath: group.guestPath,
                                agentDriverLabel: externalAgentLabel(for: session.agentDriverID),
                                showsWorkspaceBadge: false,
                                showsDisclosureChevron: true,
                                previewLineLimit: 1
                            )
                            .contentShape(Rectangle())
                        }
                        .tint(.primary)
                        .contextMenu {
                            Button {
                                renameSessionDraft = session.renamePrefillTitle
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

                            Button {
                                renameSessionDraft = session.renamePrefillTitle
                                renamingSession = session
                            } label: {
                                Label("Rename", systemImage: "pencil")
                            }
                            .tint(.indigo)
                        }
                    }

                    if group.sessions.count > Self.previewSessionLimit {
                        Button {
                            withAnimation(.snappy(duration: 0.22)) {
                                toggleShowAllSessions(group.id)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(
                                    isShowingAll
                                        ? String(localized: "Show less")
                                        : String(localized: "Show \(hiddenCount) more chats")
                                )
                                .font(.subheadline)
                                .foregroundStyle(Color.accentColor)

                                Spacer()

                                Image(systemName: isShowingAll ? "chevron.up" : "chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                    }
                }
            }
        } header: {
            workspaceSectionHeader(for: group, isCollapsed: isCollapsed)
                .textCase(nil)
        }
    }

    private func workspaceSectionHeader(
        for group: WorkspaceSessionGroup,
        isCollapsed: Bool
    ) -> some View {
        let canManageLocalFolder = group.folder != nil
        let sshHostState: RuntimeState? = group.sshHostID.map { sshHostStates[$0] ?? .uninitialized }

        return HStack(spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    toggleCollapsed(group.id)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: group.isSSH ? "server.rack" : (group.isCustomPath ? "terminal.fill" : "folder.fill"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(group.isSSH ? Color.blue : (group.isCustomPath ? Color.secondary : Color.accentColor))

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(group.title)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            if let sshHostState {
                                Circle()
                                    .fill(sshStateColor(sshHostState))
                                    .frame(width: 7, height: 7)
                            }
                        }

                        if group.isSSH {
                            Text([group.sshHostLabel, group.guestPath].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    if isCollapsed {
                        if group.hasActiveExecution {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 7, height: 7)
                        }
                        if !group.sessions.isEmpty {
                            Text("\(group.sessions.count)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isCollapsed ? "Expand workspace" : "Collapse workspace")

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Button {
                    onBrowseWorkspaceFiles(group.runtimeID, group.guestPath)
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 14.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Browse Files")

                Button {
                    setCollapsed(false, for: group.id)
                    Task {
                        await onCreateSession(
                            group.runtimeID,
                            group.guestPath,
                            .shared(workspaceID: group.workspace?.id),
                            group.defaultDriverID
                        )
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New Chat in \(group.title)")

                Menu {
                    if group.isSSH, let hostID = group.sshHostID {
                        let hostAgents = acpAgents(for: hostID)
                        Menu {
                            Button {
                                setCollapsed(false, for: group.id)
                                Task {
                                    await onCreateSession(
                                        group.runtimeID,
                                        group.guestPath,
                                        .shared(workspaceID: group.workspace?.id),
                                        .builtIn
                                    )
                                }
                            } label: {
                                Label("Built-in Agent", systemImage: "sparkles")
                            }

                            if !hostAgents.isEmpty {
                                Divider()
                                ForEach(hostAgents) { profile in
                                    Button {
                                        setCollapsed(false, for: group.id)
                                        Task {
                                            await onCreateSession(
                                                group.runtimeID,
                                                group.guestPath,
                                                .shared(workspaceID: group.workspace?.id),
                                                .acp(profileID: profile.id)
                                            )
                                        }
                                    } label: {
                                        Label(profile.displayName, systemImage: "cpu")
                                    }
                                }
                            }
                        } label: {
                            Label("New Chat with Agent…", systemImage: "cpu")
                        }
                    }

                    if let hostID = group.sshHostID {
                        Button {
                            onOpenPortForwarding(hostID, group.sshHostLabel ?? group.title)
                        } label: {
                            Label("Port Forwarding…", systemImage: "arrow.left.arrow.right")
                        }
                    }

                    if canManageLocalFolder, let folder = group.folder {
                        Divider()

                        Button {
                            renameWorkspaceDraft = folder.name
                            renamingWorkspace = folder
                        } label: {
                            Label("Rename Workspace…", systemImage: "pencil")
                        }

                        Button(role: .destructive) {
                            deletingWorkspace = folder
                        } label: {
                            Label("Delete Workspace…", systemImage: "trash")
                        }
                    } else if group.isSSH, let workspace = group.workspace {
                        Divider()

                        if let onEditSSHWorkspace {
                            Button {
                                onEditSSHWorkspace(workspace)
                            } label: {
                                Label("Edit SSH Workspace…", systemImage: "pencil")
                            }
                        }

                        Button(role: .destructive) {
                            deletingSSHWorkspace = workspace
                        } label: {
                            Label("Remove SSH Workspace…", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Workspace actions for \(group.title)")
            }
        }
        .padding(.bottom, 4)
        .contextMenu {
            Button {
                setCollapsed(false, for: group.id)
                Task {
                    await onCreateSession(
                        group.runtimeID,
                        group.guestPath,
                        .shared(workspaceID: group.workspace?.id),
                        group.defaultDriverID
                    )
                }
            } label: {
                Label("New Chat Here", systemImage: "square.and.pencil")
            }

            if group.isSSH, let hostID = group.sshHostID {
                let hostAgents = acpAgents(for: hostID)
                Menu {
                    Button {
                        setCollapsed(false, for: group.id)
                        Task {
                            await onCreateSession(
                                group.runtimeID,
                                group.guestPath,
                                .shared(workspaceID: group.workspace?.id),
                                .builtIn
                            )
                        }
                    } label: {
                        Label("Built-in Agent", systemImage: "sparkles")
                    }

                    if !hostAgents.isEmpty {
                        Divider()
                        ForEach(hostAgents) { profile in
                            Button {
                                setCollapsed(false, for: group.id)
                                Task {
                                    await onCreateSession(
                                        group.runtimeID,
                                        group.guestPath,
                                        .shared(workspaceID: group.workspace?.id),
                                        .acp(profileID: profile.id)
                                    )
                                }
                            } label: {
                                Label(profile.displayName, systemImage: "cpu")
                            }
                        }
                    }
                } label: {
                    Label("New Chat with Agent…", systemImage: "cpu")
                }
            }

            Button {
                onBrowseWorkspaceFiles(group.runtimeID, group.guestPath)
            } label: {
                Label("Browse Files", systemImage: "folder")
            }

            if let hostID = group.sshHostID {
                Button {
                    onOpenPortForwarding(hostID, group.sshHostLabel ?? group.title)
                } label: {
                    Label("Port Forwarding…", systemImage: "arrow.left.arrow.right")
                }
            }

            if let folder = group.folder {
                Divider()

                Button {
                    renameWorkspaceDraft = folder.name
                    renamingWorkspace = folder
                } label: {
                    Label("Rename Workspace…", systemImage: "pencil")
                }

                Button(role: .destructive) {
                    deletingWorkspace = folder
                } label: {
                    Label("Delete Workspace…", systemImage: "trash")
                }
            } else if group.isSSH, let workspace = group.workspace {
                Divider()

                if let onEditSSHWorkspace {
                    Button {
                        onEditSSHWorkspace(workspace)
                    } label: {
                        Label("Edit SSH Workspace…", systemImage: "pencil")
                    }
                }

                Button(role: .destructive) {
                    deletingSSHWorkspace = workspace
                } label: {
                    Label("Remove SSH Workspace…", systemImage: "trash")
                }
            }
        }
    }

    private func acpAgents(for hostID: SSHHostID) -> [ACPAgentProfile] {
        sshHosts.first(where: { $0.id == hostID })?.acpAgents ?? []
    }

    private func externalAgentLabel(for driverID: AgentDriverID) -> String? {
        guard case .acp(let profileID) = driverID else { return nil }
        for host in sshHosts {
            if let match = host.acpAgents.first(where: { $0.id == profileID }) {
                return match.displayName
            }
        }
        return String(localized: "External ACP Agent")
    }

    private func sshStateColor(_ state: RuntimeState) -> Color {
        switch state {
        case .ready: return .green
        case .booting, .preparing: return .orange
        case .failed: return .red
        default: return .secondary.opacity(0.45)
        }
    }

    // MARK: - Dialogs

    private func attachWorkspaceDialogs<V: View>(to content: V) -> some View {
        content
            .alert("New Workspace Folder", isPresented: $isCreatingWorkspace) {
                TextField("Folder name", text: $newWorkspaceName)
                Button("Create & Chat") {
                    let name = newWorkspaceName
                    newWorkspaceName = ""
                    if let folder = onCreateWorkspace(name) {
                        let wsID = Workspace.localWorkspaceID(folderName: folder.name)
                        setCollapsed(false, for: wsID)
                        let localRuntimeID = globalStatus.runtimeDescriptor?.id ?? .defaultLocal
                        Task { await onCreateSession(localRuntimeID, folder.guestPath, .shared(workspaceID: wsID), .builtIn) }
                    }
                }
                Button("Create Only") {
                    let name = newWorkspaceName
                    newWorkspaceName = ""
                    if let folder = onCreateWorkspace(name) {
                        setCollapsed(false, for: Workspace.localWorkspaceID(folderName: folder.name))
                    }
                }
                Button("Cancel", role: .cancel) {
                    newWorkspaceName = ""
                }
            }
            .alert(
                "Rename Workspace",
                isPresented: isRenamingWorkspaceBinding,
                presenting: renamingWorkspace
            ) { folder in
                TextField("Folder name", text: $renameWorkspaceDraft)
                Button("Save") {
                    let newName = renameWorkspaceDraft
                    Task { await onRenameWorkspace(folder.name, newName) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(
                "Delete Workspace",
                isPresented: isDeletingWorkspaceBinding,
                titleVisibility: .visible,
                presenting: deletingWorkspace
            ) { folder in
                Button("Delete Workspace", role: .destructive) {
                    Task { await onDeleteWorkspace(folder.name) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { folder in
                Text("Files inside '/workspaces/\(folder.name)' will be permanently deleted. Chats bound to this workspace will be kept under '/workspaces'.")
            }
            .confirmationDialog(
                "Remove SSH Workspace",
                isPresented: isDeletingSSHWorkspaceBinding,
                titleVisibility: .visible,
                presenting: deletingSSHWorkspace
            ) { workspace in
                Button("Remove Workspace", role: .destructive) {
                    if let entryID = workspace.sshWorkspaceEntryID {
                        Task { await onDeleteSSHWorkspace(entryID) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { workspace in
                Text("This removes '\(workspace.name)' from MiniHarness only. Remote files on the server are untouched.")
            }
    }

    private func attachSessionDialogs<V: View>(to content: V) -> some View {
        content
            .alert(
                "Rename Chat",
                isPresented: isRenamingSessionBinding,
                presenting: renamingSession
            ) { session in
                TextField("Chat title", text: $renameSessionDraft)
                Button("Save") {
                    let newTitle = renameSessionDraft
                    Task { await onRenameSession(session.sessionID, newTitle) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .alert(
                "Save as Workspace",
                isPresented: isPromotingSessionBinding,
                presenting: promotingSession
            ) { session in
                TextField("Folder name", text: $promoteWorkspaceDraft)
                Button("Save") {
                    let name = promoteWorkspaceDraft
                    Task {
                        let promoted = await onPromoteIsolatedSession(session.sessionID, name)
                        if promoted {
                            homeMode = .workspaces
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Move this session's files into a shared workspace folder under /workspaces/.")
            }
    }

    private var isRenamingWorkspaceBinding: Binding<Bool> {
        Binding(
            get: { renamingWorkspace != nil },
            set: { if !$0 { renamingWorkspace = nil } }
        )
    }

    private var isDeletingWorkspaceBinding: Binding<Bool> {
        Binding(
            get: { deletingWorkspace != nil },
            set: { if !$0 { deletingWorkspace = nil } }
        )
    }

    private var isDeletingSSHWorkspaceBinding: Binding<Bool> {
        Binding(
            get: { deletingSSHWorkspace != nil },
            set: { if !$0 { deletingSSHWorkspace = nil } }
        )
    }

    private var isRenamingSessionBinding: Binding<Bool> {
        Binding(
            get: { renamingSession != nil },
            set: { if !$0 { renamingSession = nil } }
        )
    }

    private var isPromotingSessionBinding: Binding<Bool> {
        Binding(
            get: { promotingSession != nil },
            set: { if !$0 { promotingSession = nil } }
        )
    }

    // MARK: - Collapse & Expansion State

    private func toggleCollapsed(_ groupID: String) {
        if collapsedGroupIDs.contains(groupID) {
            collapsedGroupIDs.remove(groupID)
        } else {
            collapsedGroupIDs.insert(groupID)
        }
        persistCollapsedIDs()
    }

    private func setCollapsed(_ collapsed: Bool, for groupID: String) {
        if collapsed {
            collapsedGroupIDs.insert(groupID)
        } else {
            collapsedGroupIDs.remove(groupID)
        }
        persistCollapsedIDs()
    }

    private func toggleShowAllSessions(_ groupID: String) {
        if expandedAllSessionGroupIDs.contains(groupID) {
            expandedAllSessionGroupIDs.remove(groupID)
        } else {
            expandedAllSessionGroupIDs.insert(groupID)
        }
    }

    private func persistCollapsedIDs() {
        UserDefaults.standard.set(Array(collapsedGroupIDs).sorted(), forKey: Self.collapsedDefaultsKey)
    }
}

// MARK: - Smart Relative Timestamp Formatter

enum SessionTimestampFormatter {
    static func string(for date: Date, relativeTo now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return String(localized: "Yesterday")
        }
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)),
           date >= weekAgo {
            return date.formatted(.dateTime.weekday(.abbreviated))
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

// MARK: - Shared Session Row (Apple Mail / Messages Rhythm)

/// Shared session list row used across both Workspace sections and the cross-workspace Search tab.
struct SessionRowView: View {
    let session: SessionProjection
    var workspaceContextPath: String? = nil
    var sshHostLabel: String? = nil
    var agentDriverLabel: String? = nil
    var showsWorkspaceBadge: Bool = true
    var showsDisclosureChevron: Bool = false
    var previewLineLimit: Int = 2

    private var isRemoteSSH: Bool {
        session.activeRuntimeID?.isRemoteSSH ?? false
    }

    private var workspaceLabel: String {
        WorkspacePathFormatter.displayLabel(
            for: session.workingDirectory,
            binding: session.workspaceBinding,
            runtimeID: session.activeRuntimeID ?? .defaultLocal,
            sshHostLabel: sshHostLabel
        )
    }

    private var nestedSubpath: String? {
        guard let workspaceContextPath else { return nil }
        return session.nestedSubpath(under: workspaceContextPath)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 6) {
                if let indicator = statusIndicator(session.status) {
                    Circle()
                        .fill(indicator.color)
                        .frame(width: 7.5, height: 7.5)
                }

                Text(session.displayTitle)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    if let statusText = statusTrailingLabel(session.status) {
                        Text(statusText.text)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(statusText.color)
                    } else {
                        Text(SessionTimestampFormatter.string(for: session.updatedAt))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    if showsDisclosureChevron {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.quaternary)
                    }
                }
                .fixedSize()
            }

            if !session.lastMessagePreview.isEmpty {
                Text(session.lastMessagePreview)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(previewLineLimit)
            } else {
                Text("No messages yet")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
            }

            if agentDriverLabel != nil || showsWorkspaceBadge || nestedSubpath != nil {
                HStack(spacing: 5) {
                    if let agentDriverLabel {
                        Text(agentDriverLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    if agentDriverLabel != nil && (showsWorkspaceBadge || nestedSubpath != nil) {
                        Text(verbatim: "·")
                            .font(.caption)
                            .foregroundStyle(.quaternary)
                    }

                    if showsWorkspaceBadge {
                        HStack(spacing: 4) {
                            Image(systemName: isRemoteSSH ? "server.rack" : (session.isIsolatedSession ? "folder.badge.person.crop" : "folder"))
                                .font(.caption2)
                                .foregroundStyle(isRemoteSSH ? Color.blue : Color.secondary)
                            Text(workspaceLabel)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .foregroundStyle(.tertiary)
                    } else if let subpath = nestedSubpath {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.caption2)
                            Text(subpath)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .foregroundStyle(.tertiary)
                    }
                }
                .padding(.top, 1)
            }
        }
        .padding(.vertical, 2)
    }

    private struct StatusIndicator {
        let color: Color
    }

    private struct StatusTrailingLabel {
        let text: String
        let color: Color
    }

    private func statusIndicator(_ status: SessionStatus) -> StatusIndicator? {
        switch status {
        case .idle:
            return nil
        case .running:
            return StatusIndicator(color: .accentColor)
        case .paused:
            return StatusIndicator(color: .orange)
        case .failed:
            return StatusIndicator(color: .red)
        case .cancelled:
            return StatusIndicator(color: .secondary)
        }
    }

    private func statusTrailingLabel(_ status: SessionStatus) -> StatusTrailingLabel? {
        switch status {
        case .running:
            return StatusTrailingLabel(text: String(localized: "Running"), color: .accentColor)
        case .paused:
            return StatusTrailingLabel(text: String(localized: "Paused"), color: .orange)
        case .failed:
            return StatusTrailingLabel(text: String(localized: "Failed"), color: .red)
        case .idle, .cancelled:
            return nil
        }
    }
}
