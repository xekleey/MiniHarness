import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit

/// Settings screen managing SSH remote host profiles (`ssh_config.json`), Keychain credentials,
/// connection testing, port forwarding, and trusted host key inspection.
struct SSHHostsSettingsView: View {
    let container: AppContainer
    let workspaceStore: WorkspaceStore?

    @State private var hosts: [SSHHostProfile] = []
    @State private var keys: [SSHKeyProfile] = []
    @State private var hostStates: [SSHHostID: RuntimeState] = [:]
    @State private var editingHost: SSHHostProfile?
    @State private var portForwardHost: SSHHostProfile?
    @State private var isCreatingHost = false
    @State private var testingHostID: SSHHostID?
    @State private var lastTestResultByHostID: [SSHHostID: HostTestOutcome] = [:]
    @State private var errorBanner: String?

    var body: some View {
        Group {
            if hosts.isEmpty && errorBanner == nil {
                LiquidGlassEmptyStateView(
                    "No SSH Hosts",
                    systemImage: "server.rack",
                    gradientColors: [Color(red: 0.24, green: 0.65, blue: 1.0), .blue]
                ) {
                    Button {
                        isCreatingHost = true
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
            } else {
                List {
                    if let errorBanner {
                        Section {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.red)
                                Text(errorBanner)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                Spacer()
                                Button {
                                    self.errorBanner = nil
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if !hosts.isEmpty {
                        Section {
                            ForEach(hosts) { host in
                                NavigationLink {
                                    SSHHostDetailView(
                                        container: container,
                                        workspaceStore: workspaceStore,
                                        hostID: host.id
                                    )
                                } label: {
                                    hostRow(host)
                                }
                                .contextMenu {
                                    Button {
                                        Task { await testConnection(host) }
                                    } label: {
                                        Label("Test Connection", systemImage: "bolt.horizontal.circle")
                                    }
                                    .disabled(testingHostID != nil)

                                    Button {
                                        portForwardHost = host
                                    } label: {
                                        Label("Port Forwarding", systemImage: "arrow.left.arrow.right")
                                    }

                                    Button {
                                        editingHost = host
                                    } label: {
                                        Label("Edit", systemImage: "pencil")
                                    }

                                    if (hostStates[host.id] ?? .uninitialized).isReady {
                                        Button {
                                            Task { await container.invalidateSSHHost(host.id) }
                                        } label: {
                                            Label("Disconnect", systemImage: "eject")
                                        }
                                    }

                                    Divider()

                                    Button(role: .destructive) {
                                        Task { await deleteHost(host) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        Task { await deleteHost(host) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }

                                    Button {
                                        Task { await testConnection(host) }
                                    } label: {
                                        Label("Test", systemImage: "bolt.horizontal.circle")
                                    }
                                    .tint(.blue)
                                }
                            }
                        } header: {
                            Text("Configured Hosts")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .listSectionSpacing(.compact)
                .safeAreaInset(edge: .bottom) {
                    LiquidGlassGroupContainer(spacing: 10) {
                        Button {
                            isCreatingHost = true
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "plus")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                                Text("Add SSH Host")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                            }
                            .padding(.horizontal, 12)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
                    }
                    .padding(.top, 6)
                    .padding(.bottom, 10)
                }
            }
        }
        .navigationTitle("SSH Hosts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isCreatingHost = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add SSH Host")
            }
        }
        .sheet(isPresented: $isCreatingHost) {
            SSHHostEditorSheet(
                container: container,
                existingHost: nil,
                onSaved: { _ in
                    reloadHosts()
                    workspaceStore?.refreshWorkspaces()
                }
            )
        }
        .sheet(item: $editingHost) { host in
            SSHHostEditorSheet(
                container: container,
                existingHost: host,
                onSaved: { _ in
                    reloadHosts()
                    workspaceStore?.refreshWorkspaces()
                }
            )
        }
        .sheet(item: $portForwardHost) { host in
            PortForwardSheet(
                container: container,
                hostID: host.id,
                hostDisplayName: host.displayName
            )
            .presentationDetents([.medium, .large])
        }
        .task {
            reloadHosts()
            await observeStreams()
        }
    }

    @ViewBuilder
    private func hostRow(_ host: SSHHostProfile) -> some View {
        let state = hostStates[host.id] ?? .uninitialized
        let testOutcome = lastTestResultByHostID[host.id]

        HStack(spacing: 12) {
            Circle()
                .fill(stateColor(state))
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 3) {
                Text(host.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)

                Text(host.endpointLabel)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if let testOutcome {
                    HStack(spacing: 4) {
                        Image(systemName: testOutcome.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(testOutcome.succeeded ? .green : .red)
                        Text(testOutcome.summary)
                            .foregroundStyle(testOutcome.succeeded ? Color.secondary : Color.red)
                    }
                    .font(.caption2)
                    .lineLimit(1)
                } else {
                    Text(authMethodLabel(host.authMethod))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if testingHostID == host.id {
                ProgressView()
                    .controlSize(.small)
            } else {
                Text(stateLabel(state))
                    .font(.subheadline)
                    .foregroundStyle(state == .ready ? Color.green : Color.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func reloadHosts() {
        let snap = container.sshConfigStore.currentSnapshot
        hosts = snap.hosts
        keys = snap.keys
        hostStates = container.runtimeRegistry.currentHostStates
    }

    private func observeStreams() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await snap in container.sshConfigStore.subscribe() {
                    if Task.isCancelled { break }
                    await MainActor.run {
                        hosts = snap.hosts
                        keys = snap.keys
                    }
                }
            }
            group.addTask {
                for await states in container.runtimeRegistry.subscribeHostStates() {
                    if Task.isCancelled { break }
                    await MainActor.run {
                        hostStates = states
                    }
                }
            }
        }
    }

    private func testConnection(_ host: SSHHostProfile) async {
        testingHostID = host.id
        errorBanner = nil
        defer { testingHostID = nil }

        do {
            let result = try await SSHConnectionManager.testConnectivity(
                profile: host,
                configStore: container.sshConfigStore,
                tailscaleService: container.tailscaleService
            )
            lastTestResultByHostID[host.id] = HostTestOutcome(
                succeeded: true,
                summary: String(localized: "Connected (\(result.latencyMilliseconds) ms)")
            )
            reloadHosts()
        } catch {
            lastTestResultByHostID[host.id] = HostTestOutcome(
                succeeded: false,
                summary: error.localizedDescription
            )
        }
    }

    private func deleteHost(_ host: SSHHostProfile) async {
        do {
            try await container.deleteSSHHost(host.id)
            lastTestResultByHostID.removeValue(forKey: host.id)
            reloadHosts()
            workspaceStore?.refreshWorkspaces()
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    private func authMethodLabel(_ method: SSHAuthenticationMethod) -> String {
        switch method {
        case .password:
            return String(localized: "Password")
        case .keyReference(let keyID):
            if let key = keys.first(where: { $0.id == keyID }) {
                return String(localized: "SSH Key · \(key.displayName)")
            }
            return String(localized: "Missing SSH Key")
        case .tailscaleSSH:
            return String(localized: "Tailscale SSH")
        }
    }

    private func stateColor(_ state: RuntimeState) -> Color {
        switch state {
        case .ready: return .green
        case .booting, .preparing: return .orange
        case .failed: return .red
        default: return .secondary.opacity(0.45)
        }
    }

    private func stateLabel(_ state: RuntimeState) -> String {
        switch state {
        case .ready: return String(localized: "Connected")
        case .booting, .preparing: return String(localized: "Connecting…")
        case .failed: return String(localized: "Error")
        case .stopped, .uninitialized: return String(localized: "Idle")
        case .suspended: return String(localized: "Suspended")
        case .shuttingDown: return String(localized: "Closing")
        }
    }
}

private struct HostTestOutcome: Equatable {
    let succeeded: Bool
    let summary: String
}

// MARK: - SSH Host Detail View

struct SSHHostDetailView: View {
    let container: AppContainer
    let workspaceStore: WorkspaceStore?
    let hostID: SSHHostID

    @Environment(\.dismiss) private var dismiss

    @State private var host: SSHHostProfile?
    @State private var keys: [SSHKeyProfile] = []
    @State private var runtimeState: RuntimeState = .uninitialized
    @State private var activeForwardCount: Int = 0
    @State private var isTesting = false
    @State private var testOutcome: HostTestOutcome?
    @State private var isEditing = false
    @State private var isShowingPortForward = false
    @State private var isShowingACPScan = false
    @State private var isCreatingCustomAgent = false
    @State private var addingPreset: SSHACPPreset?
    @State private var isProbingAgents = false
    @State private var agentProbeReport: RemoteCLIProbeReport?
    @State private var showResetHostKeyConfirm = false
    @State private var showDeleteHostConfirm = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let host {
                detailList(for: host)
            } else {
                ContentUnavailableView(
                    "SSH Host Removed",
                    systemImage: "server.rack",
                    description: Text("This SSH host configuration is no longer available.")
                )
            }
        }
        .navigationTitle(host?.displayName ?? String(localized: "SSH Host"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if host != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") {
                        isEditing = true
                    }
                }
            }
        }
        .sheet(isPresented: $isEditing) {
            if let host {
                SSHHostEditorSheet(
                    container: container,
                    existingHost: host,
                    onSaved: { _ in
                        testOutcome = nil
                        reloadSnapshot()
                        workspaceStore?.refreshWorkspaces()
                    }
                )
            }
        }
        .sheet(isPresented: $isShowingPortForward) {
            if let host {
                PortForwardSheet(
                    container: container,
                    hostID: host.id,
                    hostDisplayName: host.displayName
                )
                .presentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: $isShowingACPScan) {
            if let host {
                SSHHostACPScanSheet(
                    container: container,
                    hostID: host.id,
                    hostDisplayName: host.displayName,
                    onAdded: { _ in
                        agentProbeReport = nil
                        reloadSnapshot()
                        workspaceStore?.refreshWorkspaces()
                    }
                )
            }
        }
        .sheet(isPresented: $isCreatingCustomAgent) {
            if let host {
                SSHHostACPAgentEditorSheet(
                    container: container,
                    hostID: host.id,
                    hostDisplayName: host.displayName,
                    existingProfile: nil,
                    onSaved: {
                        agentProbeReport = nil
                        reloadSnapshot()
                        workspaceStore?.refreshWorkspaces()
                    }
                )
            }
        }
        .sheet(item: $addingPreset) { preset in
            if let host {
                SSHHostACPAgentEditorSheet(
                    container: container,
                    hostID: host.id,
                    hostDisplayName: host.displayName,
                    existingProfile: nil,
                    initialPreset: preset,
                    onSaved: {
                        agentProbeReport = nil
                        reloadSnapshot()
                        workspaceStore?.refreshWorkspaces()
                    }
                )
            }
        }
        .confirmationDialog(
            "Reset Trusted Host Key?",
            isPresented: $showResetHostKeyConfirm,
            titleVisibility: .visible
        ) {
            Button("Reset Host Key", role: .destructive) {
                Task { await resetTrustedHostKey() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The server's fingerprint will be verified again on the next SSH connection.")
        }
        .confirmationDialog(
            "Delete SSH Host?",
            isPresented: $showDeleteHostConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete SSH Host", role: .destructive) {
                Task { await deleteHost() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes this host and any SSH workspaces linked to it. Shared global SSH keys remain in SSH Keys.")
        }
        .task {
            reloadSnapshot()
            await reloadForwardCount()
            await observeStreams()
        }
    }

    @ViewBuilder
    private func detailList(for host: SSHHostProfile) -> some View {
        List {
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            // MARK: Connection
            Section("Connection") {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(stateColor(runtimeState))
                            .frame(width: 7, height: 7)
                        Text(stateLabel(runtimeState))
                            .foregroundStyle(runtimeState == .ready ? Color.green : Color.secondary)
                    }
                }

                LabeledContent("Address") {
                    Text(host.endpointLabel)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                LabeledContent("Authentication", value: authDisplayName(host.authMethod))

                LabeledContent("Keep-Alive", value: keepAliveLabel(host.keepAliveIntervalSeconds))

                if let cachePath = host.remoteCacheBasePath, !cachePath.isEmpty {
                    LabeledContent("Remote Cache") {
                        Text(cachePath)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    Task { await testConnection(host) }
                } label: {
                    HStack {
                        if isTesting {
                            ProgressView()
                                .controlSize(.small)
                            Text("Testing Connection…")
                                .foregroundStyle(.secondary)
                        } else {
                            Label("Test Connection", systemImage: "bolt.horizontal.circle")
                        }
                        Spacer()
                    }
                }
                .disabled(isTesting)

                if let testOutcome {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: testOutcome.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(testOutcome.succeeded ? .green : .red)
                            .font(.caption)
                            .padding(.top, 2)
                        Text(testOutcome.summary)
                            .font(.caption)
                            .foregroundStyle(testOutcome.succeeded ? Color.secondary : Color.red)
                            .textSelection(.enabled)
                    }
                }

                if runtimeState.isReady {
                    Button {
                        Task {
                            await container.invalidateSSHHost(host.id)
                            await reloadForwardCount()
                        }
                    } label: {
                        Label("Disconnect", systemImage: "eject")
                    }
                }
            }

            // MARK: Networking
            Section("Networking") {
                Button {
                    isShowingPortForward = true
                } label: {
                    HStack {
                        Label("Port Forwarding", systemImage: "arrow.left.arrow.right")
                            .foregroundStyle(.primary)
                        Spacer()
                        if activeForwardCount > 0 {
                            Text("\(activeForwardCount)")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            // MARK: Host-Scoped ACP Agents
            Section {
                if host.acpAgents.isEmpty {
                    Text("No ACP CLI agents configured on this host yet. Built-in Agent works with zero remote setup, or scan to add OpenCode, Claude Code, Codex, or Gemini CLI.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(host.acpAgents) { agent in
                        let probeStatus = agentProbeReport?.resultsByProfileID[agent.id]
                        NavigationLink {
                            SSHHostACPAgentDetailView(
                                container: container,
                                hostID: host.id,
                                profileID: agent.id,
                                initialProbeStatus: probeStatus
                            )
                        } label: {
                            acpAgentRow(agent, status: probeStatus)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                Task { await deleteACPAgent(agent) }
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }

                    Button {
                        Task { await verifyAllACPAgents(host) }
                    } label: {
                        HStack {
                            if isProbingAgents {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Checking Installed CLIs…")
                                    .foregroundStyle(.secondary)
                            } else {
                                Label("Verify All Agents", systemImage: "stethoscope")
                            }
                            Spacer()
                            if let report = agentProbeReport, !isProbingAgents {
                                let readyCount = report.resultsByProfileID.values.filter(\.isAvailable).count
                                Text("\(readyCount)/\(host.acpAgents.count)")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(isProbingAgents)
                }

                Button {
                    isShowingACPScan = true
                } label: {
                    Label("Scan Installed CLIs…", systemImage: "sparkle.magnifyingglass")
                }

                Menu {
                    ForEach(SSHACPPreset.allPresets) { preset in
                        Button {
                            addingPreset = preset
                        } label: {
                            Label(preset.displayName, systemImage: "cpu")
                        }
                    }
                    Divider()
                    Button {
                        isCreatingCustomAgent = true
                    } label: {
                        Label("Custom Command…", systemImage: "terminal")
                    }
                } label: {
                    Label("Add ACP Agent…", systemImage: "plus.circle")
                }
            } header: {
                Text("ACP Agents")
            }

            // MARK: Host Verification (TOFU)
            Section {
                if let key = host.trustedHostKey {
                    LabeledContent("Key Type") {
                        Text(key.keyType)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("SHA256 Fingerprint")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(key.sha256Fingerprint)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)

                    LabeledContent(
                        "Trusted On",
                        value: key.trustedAt.formatted(date: .abbreviated, time: .shortened)
                    )

                    Button(role: .destructive) {
                        showResetHostKeyConfirm = true
                    } label: {
                        Label("Reset Trusted Host Key", systemImage: "arrow.counterclockwise")
                    }
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "shield")
                            .foregroundStyle(.secondary)
                        Text("Host fingerprint is automatically pinned on first connection and strictly verified on future connections.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Host Key Verification")
            }

            // MARK: Danger
            Section {
                Button(role: .destructive) {
                    showDeleteHostConfirm = true
                } label: {
                    HStack {
                        Spacer()
                        Text("Delete SSH Host")
                        Spacer()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func reloadSnapshot() {
        let snap = container.sshConfigStore.currentSnapshot
        host = snap.host(for: hostID)
        keys = snap.keys
        runtimeState = container.runtimeRegistry.currentHostStates[hostID] ?? .uninitialized
    }

    private func reloadForwardCount() async {
        guard let runtime = await container.runtimeRegistry.existingRuntime(for: .ssh(hostID: hostID)) as? any PortForwardCapable else {
            activeForwardCount = 0
            return
        }
        activeForwardCount = await runtime.activePortForwards().count
    }

    private func observeStreams() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await snap in container.sshConfigStore.subscribe() {
                    if Task.isCancelled { break }
                    await MainActor.run {
                        host = snap.host(for: hostID)
                        keys = snap.keys
                    }
                }
            }
            group.addTask {
                for await states in container.runtimeRegistry.subscribeHostStates() {
                    if Task.isCancelled { break }
                    await MainActor.run {
                        runtimeState = states[hostID] ?? .uninitialized
                    }
                    await reloadForwardCount()
                }
            }
        }
    }

    private func testConnection(_ host: SSHHostProfile) async {
        isTesting = true
        errorMessage = nil
        defer { isTesting = false }

        do {
            let result = try await SSHConnectionManager.testConnectivity(
                profile: host,
                configStore: container.sshConfigStore,
                tailscaleService: container.tailscaleService
            )
            testOutcome = HostTestOutcome(
                succeeded: true,
                summary: String(localized: "Connection succeeded in \(result.latencyMilliseconds) ms.")
            )
            reloadSnapshot()
        } catch {
            testOutcome = HostTestOutcome(
                succeeded: false,
                summary: error.localizedDescription
            )
        }
    }

    private func resetTrustedHostKey() async {
        do {
            try await container.sshConfigStore.clearTrustedHostKey(for: hostID)
            await container.invalidateSSHHost(hostID)
            testOutcome = nil
            reloadSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private func acpAgentRow(_ agent: ACPAgentProfile, status: RemoteCLIProbeStatus?) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(agent.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)

                Text(ShellArgumentTokenizer.format(agent.command))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let status {
                    let presentation = HostAgentProbePresentation.from(status)
                    Text(presentation.title)
                        .font(.caption2)
                        .foregroundStyle(presentation.color)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            if let status {
                let presentation = HostAgentProbePresentation.from(status)
                Image(systemName: presentation.iconName)
                    .font(.subheadline)
                    .foregroundStyle(presentation.color)
            } else if !agent.secretEnvKeys.isEmpty {
                Image(systemName: "key.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func verifyAllACPAgents(_ host: SSHHostProfile) async {
        guard !host.acpAgents.isEmpty else { return }
        isProbingAgents = true
        errorMessage = nil
        defer { isProbingAgents = false }

        do {
            agentProbeReport = try await SSHRemoteCLIProbe.probe(
                profiles: host.acpAgents,
                on: host.id,
                runtimeRegistry: container.runtimeRegistry
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteACPAgent(_ agent: ACPAgentProfile) async {
        do {
            try await container.sshConfigStore.deleteACPAgent(id: agent.id, from: hostID)
            await container.invalidateExternalAgent(profileID: agent.id)
            agentProbeReport = nil
            reloadSnapshot()
            workspaceStore?.refreshWorkspaces()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteHost() async {
        do {
            try await container.deleteSSHHost(hostID)
            workspaceStore?.refreshWorkspaces()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func authDisplayName(_ method: SSHAuthenticationMethod) -> String {
        switch method {
        case .password:
            return String(localized: "Password")
        case .keyReference(let keyID):
            if let key = keys.first(where: { $0.id == keyID }) {
                return "\(key.displayName) (\(key.shortAlgorithmLabel))"
            }
            return String(localized: "Missing SSH Key")
        case .tailscaleSSH:
            return String(localized: "Tailscale SSH (Keyless)")
        }
    }

    private func stateColor(_ state: RuntimeState) -> Color {
        switch state {
        case .ready: return .green
        case .booting, .preparing: return .orange
        case .failed: return .red
        default: return .secondary.opacity(0.45)
        }
    }

    private func stateLabel(_ state: RuntimeState) -> String {
        switch state {
        case .ready: return String(localized: "Connected")
        case .booting, .preparing: return String(localized: "Connecting…")
        case .failed: return String(localized: "Error")
        case .stopped, .uninitialized: return String(localized: "Idle")
        case .suspended: return String(localized: "Suspended")
        case .shuttingDown: return String(localized: "Closing")
        }
    }
}

// MARK: - SSH Host Editor Sheet

struct SSHHostEditorSheet: View {
    enum AuthChoice: String, CaseIterable, Identifiable {
        case privateKey = "Private Key"
        case password = "Password"
        case tailscaleSSH = "Tailscale SSH"
        var id: String { rawValue }
    }

    private static let keepAlivePresetSeconds: [Int] = [15, 30, 45, 60, 90, 120]

    let container: AppContainer
    let existingHost: SSHHostProfile?
    let prefillHost: SSHHostProfile?
    let onSaved: (SSHHostProfile) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var displayName: String = ""
    @State private var hostname: String = ""
    @State private var portText: String = "22"
    @State private var username: String = ""
    @State private var transportMode: SSHTransportMode = .auto
    @State private var authChoice: AuthChoice = .privateKey
    @State private var initialAuthChoice: AuthChoice?
    @State private var availableKeys: [SSHKeyProfile] = []
    @State private var selectedKeyID: SSHKeyID?
    @State private var keyCreationMode: SSHKeyCreationSheet.Mode?
    @State private var passwordInput: String = ""
    @State private var revealPassword: Bool = false
    @State private var remoteCacheOverride: String = ""
    @State private var keepAliveSeconds: Int = 30
    @State private var trustedHostKey: SSHTrustedHostKey?
    @State private var hasExistingPassword: Bool = false
    @State private var copiedPublicKey: Bool = false
    @State private var showAdvanced: Bool = false
    @State private var isTesting: Bool = false
    @State private var testOutcome: HostTestOutcome?
    @State private var errorMessage: String?
    @State private var isSaving: Bool = false

    private var canReuseStoredPassword: Bool {
        hasExistingPassword && initialAuthChoice == .password
    }

    private var selectedKeyProfile: SSHKeyProfile? {
        guard let selectedKeyID else { return nil }
        return availableKeys.first { $0.id == selectedKeyID }
    }

    private var keepAliveOptions: [Int] {
        var options = Self.keepAlivePresetSeconds
        if !options.contains(keepAliveSeconds) {
            options.append(keepAliveSeconds)
            options.sort()
        }
        return options
    }

    private var canTestConnection: Bool {
        guard canSave else { return false }
        switch authChoice {
        case .password:
            return !passwordInput.isEmpty || canReuseStoredPassword
        case .privateKey:
            return selectedKeyID != nil
        case .tailscaleSSH:
            return true
        }
    }

    private var tailnetPeers: [TailscalePeer] {
        container.tailscaleService.currentSnapshot.peers
    }

    private let hostID: SSHHostID

    init(
        container: AppContainer,
        existingHost: SSHHostProfile?,
        prefillHost: SSHHostProfile? = nil,
        onSaved: @escaping (SSHHostProfile) -> Void
    ) {
        self.container = container
        self.existingHost = existingHost
        self.prefillHost = prefillHost
        self.onSaved = onSaved
        self.hostID = existingHost?.id ?? prefillHost?.id ?? SSHHostID()
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                // MARK: Connection Fields
                Section("Server") {
                    HStack {
                        Text("Name")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        TextField("Optional", text: $displayName)
                            .multilineTextAlignment(.trailing)
                    }

                    HStack {
                        Text("Host")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        TextField("192.168.1.10", text: $hostname)
                            .font(.body.monospaced())
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }

                    HStack {
                        Text("Port")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        TextField("22", text: $portText)
                            .font(.body.monospacedDigit())
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                    }

                    HStack {
                        Text("Username")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        TextField("ubuntu", text: $username)
                            .font(.body.monospaced())
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Picker("Connection Route", selection: $transportMode) {
                        Text("Auto").tag(SSHTransportMode.auto)
                        Text("Direct").tag(SSHTransportMode.direct)
                        Text("Tailscale").tag(SSHTransportMode.tailscale)
                    }
                    .onChange(of: transportMode) { _, _ in
                        testOutcome = nil
                    }

                    if !tailnetPeers.isEmpty {
                        Menu {
                            ForEach(tailnetPeers) { peer in
                                Button {
                                    if displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        displayName = peer.displayTitle
                                    }
                                    hostname = peer.preferredAddress
                                    transportMode = .tailscale
                                    if peer.hasTailscaleSSH {
                                        authChoice = .tailscaleSSH
                                    }
                                    testOutcome = nil
                                } label: {
                                    Text("\(peer.displayTitle) (\(peer.primaryIPv4 ?? peer.preferredAddress))")
                                }
                            }
                        } label: {
                            Label("Pick from Tailnet", systemImage: "network")
                        }
                    }
                }
                .onChange(of: hostname) { _, newValue in
                    if let existing = existingHost,
                       newValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != existing.hostname.lowercased() {
                        trustedHostKey = nil
                    }
                    testOutcome = nil
                }
                .onChange(of: portText) { _, newValue in
                    if let existing = existingHost,
                       UInt16(newValue.trimmingCharacters(in: .whitespacesAndNewlines)) != existing.port {
                        trustedHostKey = nil
                    }
                    testOutcome = nil
                }

                // MARK: Authentication
                Section {
                    Picker("Authentication", selection: $authChoice) {
                        Text("SSH Key").tag(AuthChoice.privateKey)
                        Text("Password").tag(AuthChoice.password)
                        Text("Tailscale").tag(AuthChoice.tailscaleSSH)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: authChoice) { _, _ in
                        testOutcome = nil
                    }

                    if authChoice == .tailscaleSSH {
                        Text("Uses your embedded Tailscale identity with keyless Tailscale SSH (requires Tailscale SSH enabled on the target machine).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if authChoice == .password {
                        HStack(spacing: 8) {
                            Group {
                                if revealPassword {
                                    TextField(
                                        canReuseStoredPassword
                                            ? String(localized: "Saved in Keychain (leave blank to keep)")
                                            : String(localized: "SSH Password"),
                                        text: $passwordInput
                                    )
                                } else {
                                    SecureField(
                                        canReuseStoredPassword
                                            ? String(localized: "Saved in Keychain (leave blank to keep)")
                                            : String(localized: "SSH Password"),
                                        text: $passwordInput
                                    )
                                }
                            }
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                            Button {
                                revealPassword.toggle()
                            } label: {
                                Image(systemName: revealPassword ? "eye.slash" : "eye")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        if availableKeys.isEmpty {
                            Text("No global SSH keys yet. Generate an Ed25519 key or import an existing private key to share across hosts.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Button {
                                keyCreationMode = .generate
                            } label: {
                                Label("Generate Ed25519 Key…", systemImage: "key.radiowaves.forward")
                            }

                            Button {
                                keyCreationMode = .importPEM
                            } label: {
                                Label("Import Private Key…", systemImage: "square.and.arrow.down")
                            }
                        } else {
                            Picker("SSH Key", selection: $selectedKeyID) {
                                ForEach(availableKeys) { key in
                                    Text("\(key.displayName) (\(key.shortAlgorithmLabel))")
                                        .tag(Optional(key.id))
                                }
                            }
                            .onChange(of: selectedKeyID) { _, _ in
                                copiedPublicKey = false
                                testOutcome = nil
                            }

                            if let key = selectedKeyProfile {
                                if !key.sha256Fingerprint.isEmpty {
                                    LabeledContent("Fingerprint") {
                                        Text(key.shortFingerprint)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                if !key.publicKeyOpenSSH.isEmpty {
                                    Button {
                                        UIPasteboard.general.string = key.publicKeyOpenSSH
                                        copiedPublicKey = true
                                    } label: {
                                        Label(
                                            copiedPublicKey
                                                ? String(localized: "Copied Public Key")
                                                : String(localized: "Copy Public Key (.pub)"),
                                            systemImage: copiedPublicKey ? "checkmark" : "doc.on.doc"
                                        )
                                    }
                                }
                            }

                            Menu {
                                Button {
                                    keyCreationMode = .generate
                                } label: {
                                    Label("Generate Ed25519 Key", systemImage: "key.radiowaves.forward")
                                }
                                Button {
                                    keyCreationMode = .importPEM
                                } label: {
                                    Label("Import Private Key", systemImage: "square.and.arrow.down")
                                }
                            } label: {
                                Label("New or Import SSH Key…", systemImage: "plus.circle")
                            }
                        }
                    }
                } header: {
                    Text("Authentication")
                }

                // MARK: Connectivity Test
                Section {
                    Button {
                        Task { await testDraftConnection() }
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Testing Connection…")
                                    .foregroundStyle(.secondary)
                            } else {
                                Label("Test Connection", systemImage: "bolt.horizontal.circle")
                            }
                            Spacer()
                        }
                    }
                    .disabled(isTesting || isSaving || !canTestConnection)

                    if let testOutcome {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: testOutcome.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(testOutcome.succeeded ? .green : .red)
                                .font(.caption)
                                .padding(.top, 2)
                            Text(testOutcome.summary)
                                .font(.caption)
                                .foregroundStyle(testOutcome.succeeded ? Color.secondary : Color.red)
                                .textSelection(.enabled)
                        }
                    }
                }

                // MARK: Trusted Host Key (when already pinned)
                if let key = trustedHostKey {
                    Section("Trusted Host Key") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(key.keyType)
                                .font(.caption.weight(.semibold))
                            Text(key.sha256Fingerprint)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Text("Trusted on \(key.trustedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }

                        Button(role: .destructive) {
                            trustedHostKey = nil
                            testOutcome = nil
                        } label: {
                            Label("Reset Trusted Host Key", systemImage: "arrow.counterclockwise")
                        }
                    }
                }

                // MARK: Advanced (Clean Apple Picker, no Stepper)
                Section {
                    DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                        Picker("Keep-Alive", selection: $keepAliveSeconds) {
                            ForEach(keepAliveOptions, id: \.self) { seconds in
                                Text(keepAliveLabel(seconds)).tag(seconds)
                            }
                        }

                        HStack {
                            Text("Remote Cache")
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 12)
                            TextField("Default", text: $remoteCacheOverride)
                                .font(.body.monospaced())
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                }
            }
            .navigationTitle(existingHost == nil ? String(localized: "Add SSH Host") : String(localized: "Edit SSH Host"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isSaving || isTesting || !canSave)
                }
            }
            .sheet(item: $keyCreationMode) { mode in
                SSHKeyCreationSheet(
                    container: container,
                    initialMode: mode,
                    onCreated: { created in
                        availableKeys = container.sshConfigStore.currentSnapshot.keys
                        selectedKeyID = created.id
                        copiedPublicKey = false
                        errorMessage = nil
                        testOutcome = nil
                    }
                )
            }
            .task {
                await loadInitialFields()
            }
        }
    }

    private var canSave: Bool {
        let baseValid = !hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0
        guard baseValid else { return false }
        if authChoice == .privateKey {
            return selectedKeyID != nil
        }
        return true
    }

    private func loadInitialFields() async {
        availableKeys = container.sshConfigStore.currentSnapshot.keys

        guard let host = existingHost ?? prefillHost else {
            selectedKeyID = availableKeys.first?.id
            return
        }
        displayName = host.displayName
        hostname = host.hostname
        portText = "\(host.port)"
        username = host.username
        transportMode = host.transportMode
        keepAliveSeconds = host.keepAliveIntervalSeconds
        remoteCacheOverride = host.remoteCacheBasePath ?? ""
        trustedHostKey = existingHost?.trustedHostKey
        showAdvanced = host.keepAliveIntervalSeconds != 30 || !(host.remoteCacheBasePath ?? "").isEmpty

        switch host.authMethod {
        case .password:
            authChoice = .password
            initialAuthChoice = existingHost != nil ? .password : nil
            hasExistingPassword = existingHost != nil ? await container.sshConfigStore.hasCredential(for: host) : false
            selectedKeyID = availableKeys.first?.id
        case .keyReference(let keyID):
            authChoice = .privateKey
            initialAuthChoice = existingHost != nil ? .privateKey : nil
            selectedKeyID = availableKeys.contains(where: { $0.id == keyID })
                ? keyID
                : availableKeys.first?.id
        case .tailscaleSSH:
            authChoice = .tailscaleSSH
            initialAuthChoice = existingHost != nil ? .tailscaleSSH : nil
            selectedKeyID = availableKeys.first?.id
        }
    }

    private func buildDraftProfile() -> (profile: SSHHostProfile, passwordToStore: String?)? {
        let trimmedHost = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
            errorMessage = String(localized: "Enter a valid TCP port (1–65535).")
            return nil
        }
        let effectiveName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(trimmedUser)@\(trimmedHost)"
            : displayName.trimmingCharacters(in: .whitespacesAndNewlines)

        let authMethod: SSHAuthenticationMethod
        let passwordToStore: String?

        switch authChoice {
        case .password:
            let secretKey = SSHHostProfile.defaultPasswordSecretKey(for: hostID)
            authMethod = .password(secretKey: secretKey)
            if !passwordInput.isEmpty {
                passwordToStore = passwordInput
            } else if canReuseStoredPassword {
                passwordToStore = nil
            } else {
                errorMessage = String(localized: "Enter an SSH password or switch to SSH Key authentication.")
                return nil
            }
        case .privateKey:
            guard let keyID = selectedKeyID else {
                errorMessage = String(localized: "Select or create a global SSH key first.")
                return nil
            }
            authMethod = .keyReference(keyID: keyID)
            passwordToStore = nil
        case .tailscaleSSH:
            authMethod = .tailscaleSSH
            passwordToStore = nil
        }

        let cachePath = remoteCacheOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = SSHHostProfile(
            id: hostID,
            displayName: effectiveName,
            hostname: trimmedHost,
            port: port,
            username: trimmedUser,
            authMethod: authMethod,
            transportMode: transportMode,
            trustedHostKey: trustedHostKey,
            keepAliveIntervalSeconds: keepAliveSeconds,
            remoteCacheBasePath: cachePath.isEmpty ? nil : cachePath,
            acpAgents: existingHost?.acpAgents ?? []
        )
        return (profile, passwordToStore)
    }

    private func testDraftConnection() async {
        errorMessage = nil
        guard let draft = buildDraftProfile() else { return }

        isTesting = true
        defer { isTesting = false }

        do {
            let result = try await SSHConnectionManager.testConnectivity(
                profile: draft.profile,
                passwordOverride: draft.passwordToStore,
                configStore: container.sshConfigStore,
                tailscaleService: container.tailscaleService
            )
            if let verifiedKey = result.trustedHostKey {
                trustedHostKey = verifiedKey
            }
            testOutcome = HostTestOutcome(
                succeeded: true,
                summary: String(localized: "Connection succeeded in \(result.latencyMilliseconds) ms.")
            )
        } catch {
            testOutcome = HostTestOutcome(
                succeeded: false,
                summary: error.localizedDescription
            )
        }
    }

    private func save() async {
        errorMessage = nil
        guard let draft = buildDraftProfile() else { return }

        isSaving = true
        defer { isSaving = false }

        do {
            _ = try await container.sshConfigStore.upsertHost(draft.profile, secretValue: draft.passwordToStore)
            if existingHost?.trustedHostKey != nil && trustedHostKey == nil {
                try await container.sshConfigStore.clearTrustedHostKey(for: draft.profile.id)
            }
            await container.invalidateSSHHost(draft.profile.id)
            onSaved(draft.profile)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private func keepAliveLabel(_ seconds: Int) -> String {
    String(localized: "\(seconds)s")
}
