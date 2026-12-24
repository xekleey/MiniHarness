import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI

/// Modal sheet for creating or editing a remote SSH workspace bound to a configured `SSHHostProfile`,
/// remote directory path (`~`, `~/...`, or `/...`), and default Agent Driver (Built-in or SSH ACP CLI profile).
struct SSHWorkspaceEditorSheet: View {
    let container: AppContainer
    let existingEntry: SSHWorkspaceEntry?
    let onSaved: (Workspace, Bool) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var hosts: [SSHHostProfile] = []
    @State private var selectedHostID: SSHHostID?
    @State private var remotePath: String = "~"
    @State private var displayName: String = ""
    @State private var selectedDriverID: AgentDriverID = .builtIn
    @State private var errorMessage: String?
    @State private var isSaving: Bool = false
    @State private var isPresentingAddHost: Bool = false
    @State private var isPresentingScanACP: Bool = false
    @State private var isPresentingManageHost: Bool = false

    private var isEditing: Bool { existingEntry != nil }

    private var selectedHost: SSHHostProfile? {
        guard let selectedHostID else { return nil }
        return hosts.first { $0.id == selectedHostID }
    }

    private var hostACPAgents: [ACPAgentProfile] {
        selectedHost?.acpAgents ?? []
    }

    init(
        container: AppContainer,
        existingEntry: SSHWorkspaceEntry? = nil,
        onSaved: @escaping (Workspace, Bool) -> Void
    ) {
        self.container = container
        self.existingEntry = existingEntry
        self.onSaved = onSaved
        let initialHosts = container.sshConfigStore.currentSnapshot.hosts
        let initialHostID = existingEntry?.hostID ?? initialHosts.first?.id
        _hosts = State(initialValue: initialHosts)
        _selectedHostID = State(initialValue: initialHostID)
        _remotePath = State(initialValue: existingEntry?.remotePath ?? "~")
        _displayName = State(initialValue: existingEntry?.displayName ?? "")
        _selectedDriverID = State(initialValue: existingEntry?.defaultDriverID ?? .builtIn)
    }

    var body: some View {
        NavigationStack {
            Group {
                if hosts.isEmpty {
                    emptyHostsView
                } else {
                    workspaceForm
                }
            }
            .navigationTitle(isEditing ? String(localized: "Edit SSH Workspace") : String(localized: "Add SSH Workspace"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                if !hosts.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        if isEditing {
                            Button("Save") {
                                Task { await saveWorkspace(startChat: false) }
                            }
                            .fontWeight(.semibold)
                            .disabled(isSaving || !canSave)
                        } else {
                            Menu("Add") {
                                Button("Add & Start Chat") {
                                    Task { await saveWorkspace(startChat: true) }
                                }
                                Button("Add Only") {
                                    Task { await saveWorkspace(startChat: false) }
                                }
                            }
                            .fontWeight(.semibold)
                            .disabled(isSaving || !canSave)
                        }
                    }
                }
            }
            .sheet(isPresented: $isPresentingAddHost) {
                SSHHostEditorSheet(
                    container: container,
                    existingHost: nil,
                    onSaved: { savedHost in
                        reloadConfig()
                        selectedHostID = savedHost.id
                    }
                )
            }
            .sheet(isPresented: $isPresentingScanACP) {
                if let host = selectedHost {
                    SSHHostACPScanSheet(
                        container: container,
                        hostID: host.id,
                        hostDisplayName: host.displayName,
                        onAdded: { added in
                            reloadConfig()
                            if let first = added.first, selectedDriverID == .builtIn {
                                selectedDriverID = .acp(profileID: first.id)
                            }
                        }
                    )
                }
            }
            .sheet(isPresented: $isPresentingManageHost) {
                if let host = selectedHost {
                    NavigationStack {
                        SSHHostDetailView(
                            container: container,
                            workspaceStore: nil,
                            hostID: host.id
                        )
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Done") {
                                    isPresentingManageHost = false
                                }
                            }
                        }
                    }
                }
            }
            .task {
                reloadConfig()
                await observeConfigChanges()
            }
        }
    }

    private var emptyHostsView: some View {
        LiquidGlassEmptyStateView(
            "No SSH Hosts Configured",
            systemImage: "server.rack",
            gradientColors: [Color(red: 0.24, green: 0.65, blue: 1.0), .blue]
        ) {
            Button {
                isPresentingAddHost = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "plus")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("Add SSH Host")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(ChatTheme.primaryText)
                }
                .padding(.horizontal, 14)
            }
            .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
        }
    }

    private var workspaceForm: some View {
        Form {
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("SSH Server") {
                Picker("Host", selection: $selectedHostID) {
                    ForEach(hosts) { host in
                        Text("\(host.displayName) (\(host.endpointLabel))")
                            .tag(Optional(host.id))
                    }
                }
                .onChange(of: selectedHostID) { _, _ in
                    reconcileSelectedDriver()
                }

                Button {
                    isPresentingAddHost = true
                } label: {
                    Label("Add Another SSH Host…", systemImage: "plus.circle")
                        .font(.subheadline)
                }
            }

            Section {
                HStack {
                    Text("Path")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    TextField("~/projects/app", text: $remotePath)
                        .font(.body.monospaced())
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                HStack {
                    Text("Name")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    TextField("Optional", text: $displayName)
                        .multilineTextAlignment(.trailing)
                }
            } header: {
                Text("Remote Directory")
            } footer: {
                Text("Use ~, ~/subdir, or an absolute path.")
            }

            Section {
                Picker("Default Agent", selection: $selectedDriverID) {
                    Text("Built-in Agent").tag(AgentDriverID.builtIn)
                    ForEach(hostACPAgents) { profile in
                        Text(profile.displayName)
                            .tag(AgentDriverID.acp(profileID: profile.id))
                    }
                }

                if selectedHost != nil {
                    Button {
                        isPresentingScanACP = true
                    } label: {
                        Label("Scan Installed CLIs…", systemImage: "sparkle.magnifyingglass")
                            .font(.subheadline)
                    }

                    Button {
                        isPresentingManageHost = true
                    } label: {
                        Label("Manage Host ACP Agents…", systemImage: "cpu")
                            .font(.subheadline)
                    }
                }
            } header: {
                Text("SSH Agent Driver")
            }
        }
    }

    private var canSave: Bool {
        selectedHostID != nil
            && !remotePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func reloadConfig() {
        let latestHosts = container.sshConfigStore.currentSnapshot.hosts
        hosts = latestHosts
        if selectedHostID == nil || !latestHosts.contains(where: { $0.id == selectedHostID }) {
            selectedHostID = latestHosts.first?.id
        }
        reconcileSelectedDriver()
    }

    private func reconcileSelectedDriver() {
        guard case .acp(let profileID) = selectedDriverID else { return }
        if !hostACPAgents.contains(where: { $0.id == profileID }) {
            selectedDriverID = .builtIn
        }
    }

    private func observeConfigChanges() async {
        for await snap in container.sshConfigStore.subscribe() {
            if Task.isCancelled { break }
            hosts = snap.hosts
            if selectedHostID == nil || !snap.hosts.contains(where: { $0.id == selectedHostID }) {
                selectedHostID = snap.hosts.first?.id
            }
            reconcileSelectedDriver()
        }
    }

    private func saveWorkspace(startChat: Bool) async {
        guard let hostID = selectedHostID else { return }
        let trimmedPath = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedPath == "~" || trimmedPath.hasPrefix("~/") || trimmedPath.hasPrefix("/") else {
            errorMessage = String(localized: "Remote directory must be '~', start with '~/', or start with '/'.")
            return
        }

        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        let normalizedPath = SSHWorkspaceEntry.normalizeRemotePath(trimmedPath)
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastComponent = URL(fileURLWithPath: normalizedPath).lastPathComponent
        let effectiveName = trimmedName.isEmpty
            ? (normalizedPath == "~" ? "~" : (lastComponent.isEmpty || lastComponent == "/" ? normalizedPath : lastComponent))
            : trimmedName

        let entry = SSHWorkspaceEntry(
            id: existingEntry?.id ?? UUID(),
            hostID: hostID,
            displayName: effectiveName,
            remotePath: normalizedPath,
            defaultDriverID: selectedDriverID,
            createdAt: existingEntry?.createdAt ?? Date(),
            modifiedAt: Date()
        )

        do {
            try await container.sshConfigStore.upsertWorkspace(entry)
            let host = hosts.first { $0.id == hostID }
            let workspace = Workspace(
                id: entry.workspaceID,
                name: entry.displayName,
                target: .ssh(hostID: entry.hostID, remotePath: entry.remotePath),
                defaultDriverID: entry.defaultDriverID,
                modifiedAt: entry.modifiedAt,
                sshHostLabel: host?.endpointLabel ?? host?.displayName
            )
            onSaved(workspace, startChat)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
