import SwiftUI
import UIKit

/// Settings page for MiniHarness's standalone embedded Tailscale / Headscale node.
/// Works without installing or enabling the system Tailscale VPN app.
struct TailscaleSettingsView: View {
    let container: AppContainer

    @State private var config: TailscaleConfiguration = TailscaleConfiguration()
    @State private var status: TailscaleStatusSnapshot = .stopped
    @State private var hostnameInput: String = ""
    @State private var controlURLInput: String = ""
    @State private var authKeyInput: String = ""
    @State private var revealAuthKey: Bool = false
    @State private var showAdvanced: Bool = false
    @State private var peerSearchText: String = ""
    @State private var isBusy: Bool = false
    @State private var statusNotice: String?
    @State private var errorMessage: String?
    @State private var copiedAddress: String?
    @State private var importPrefillHost: SSHHostProfile?

    private var filteredPeers: [TailscalePeer] {
        let query = peerSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return status.peers }
        return status.peers.filter { peer in
            peer.hostName.lowercased().contains(query)
                || peer.dnsName.lowercased().contains(query)
                || peer.tailscaleIPs.contains(where: { $0.lowercased().contains(query) })
                || peer.os.lowercased().contains(query)
        }
    }

    var body: some View {
        List {
            if let notice = statusNotice {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(notice)
                            .font(.caption)
                        Spacer()
                        Button { statusNotice = nil } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let err = errorMessage ?? status.lastError {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                        if errorMessage != nil {
                            Button { errorMessage = nil } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // MARK: Master Switch & Node Status
            Section {
                Toggle(
                    "Enable Tailscale",
                    isOn: Binding(
                        get: { config.isEnabled },
                        set: { next in Task { await toggleEnabled(next) } }
                    )
                )
                .disabled(isBusy || !TailscaleService.isNativeLibraryAvailable)

                HStack {
                    Text("Status")
                    Spacer()
                    statusBadge
                }

                if let ip4 = status.selfIPv4 {
                    Button {
                        copyText(ip4)
                    } label: {
                        HStack {
                            Text("Tailscale IP")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(ip4)
                                .font(.subheadline.monospaced())
                                .foregroundStyle(.secondary)
                            Image(systemName: copiedAddress == ip4 ? "checkmark" : "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(copiedAddress == ip4 ? .green : .secondary)
                        }
                    }
                }

                if let suffix = status.magicDNSSuffix, !suffix.isEmpty {
                    LabeledContent("MagicDNS") {
                        Text(suffix)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent("Control Server") {
                    Text(config.controlURL ?? "tailscale.com")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } header: {
                Text("Embedded Node")
            } footer: {
                Text("Runs as an in-app userspace Tailscale node without replacing your iOS system VPN. Public traffic stays direct unless an Exit Node is selected.")
            }

            // MARK: Sign In / Out Actions
            if config.isEnabled {
                Section("Account") {
                    if status.backendState == .needsLogin || status.backendState == .needsMachineAuth || !status.isRunning {
                        Button {
                            Task { await performInteractiveLogin() }
                        } label: {
                            HStack {
                                Label("Sign In with Browser", systemImage: "safari")
                                Spacer()
                                if isBusy {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                        }
                        .disabled(isBusy)
                    }

                    if status.isRunning || status.backendState == .needsMachineAuth {
                        Button(role: .destructive) {
                            Task { await performLogout() }
                        } label: {
                            Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                        .disabled(isBusy)
                    }
                }
            }

            // MARK: Routing Options
            Section {
                Toggle(
                    "Route Local Linux Containers",
                    isOn: Binding(
                        get: { config.routeLocalContainers },
                        set: { next in Task { await updateRouteLocalContainers(next) } }
                    )
                )
                .disabled(isBusy)

                if status.isRunning {
                    Picker(
                        "Exit Node",
                        selection: Binding(
                            get: { config.selectedExitNodeID ?? "" },
                            set: { next in Task { await updateExitNode(next.isEmpty ? nil : next) } }
                        )
                    ) {
                        Text("None (Split Tunnel)").tag("")
                        ForEach(status.exitNodeOptions) { peer in
                            Text(peer.displayTitle).tag(peer.id)
                        }
                    }
                    .disabled(isBusy)
                }
            } header: {
                Text("Routing")
            } footer: {
                Text("When enabled, the local Linux container can transparently reach Tailnet IPs and MagicDNS names. Turn off to force the local container to connect directly.")
            }

            // MARK: Advanced (Headscale & Auth Key)
            Section {
                DisclosureGroup("Headscale, Auth Key & Hostname", isExpanded: $showAdvanced) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Device Hostname")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(TailscaleConfiguration.defaultHostname(), text: $hostnameInput)
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.vertical, 4)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Control URL (Optional Headscale)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("https://headscale.example.com", text: $controlURLInput)
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    .padding(.vertical, 4)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Pre-Auth Key (Optional)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Group {
                                if revealAuthKey {
                                    TextField(
                                        config.hasAuthKey
                                            ? String(localized: "Saved in Keychain (enter to replace)")
                                            : String(localized: "tskey-auth-..."),
                                        text: $authKeyInput
                                    )
                                } else {
                                    SecureField(
                                        config.hasAuthKey
                                            ? String(localized: "Saved in Keychain (enter to replace)")
                                            : String(localized: "tskey-auth-..."),
                                        text: $authKeyInput
                                    )
                                }
                            }
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                            Button {
                                revealAuthKey.toggle()
                            } label: {
                                Image(systemName: revealAuthKey ? "eye.slash" : "eye")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)

                    HStack {
                        Button("Save & Apply") {
                            Task { await saveAdvancedSettings() }
                        }
                        .disabled(isBusy)

                        Spacer()

                        if config.hasAuthKey {
                            Button("Clear Auth Key", role: .destructive) {
                                Task { await clearStoredAuthKey() }
                            }
                            .disabled(isBusy)
                        }
                    }
                }
            } header: {
                Text("Advanced")
            }

            // MARK: Discovered Tailnet Devices
            if status.isRunning {
                Section {
                    if status.peers.isEmpty {
                        Text("No peers discovered in this Tailnet yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        if status.peers.count > 4 {
                            TextField("Filter devices", text: $peerSearchText)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        ForEach(filteredPeers) { peer in
                            peerRow(peer)
                        }
                    }
                } header: {
                    Text("Tailnet Devices (\(status.onlinePeerCount)/\(status.peers.count) Online)")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Tailscale")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await loadInitialState()
            let statusStream = container.tailscaleService.subscribeStatus()
            for await snap in statusStream {
                if Task.isCancelled { break }
                self.status = snap
            }
        }
        .task {
            let configStream = container.tailscaleConfigStore.subscribe()
            for await cfg in configStream {
                if Task.isCancelled { break }
                self.config = cfg
            }
        }
        .sheet(item: $importPrefillHost) { prefill in
            SSHHostEditorSheet(
                container: container,
                existingHost: nil,
                prefillHost: prefill
            ) { saved in
                statusNotice = String(localized: "Added '\(saved.displayName)' to SSH Hosts.")
            }
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private var statusBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusDisplayLabel)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var statusColor: Color {
        switch status.backendState {
        case .running: return .green
        case .starting: return .orange
        case .needsLogin, .needsMachineAuth: return .yellow
        case .error: return .red
        case .stopped, .noState: return .gray
        }
    }

    private var statusDisplayLabel: String {
        switch status.backendState {
        case .running: return String(localized: "Connected")
        case .starting: return String(localized: "Connecting…")
        case .needsLogin: return String(localized: "Sign In Required")
        case .needsMachineAuth: return String(localized: "Awaiting Admin Approval")
        case .error: return String(localized: "Error")
        case .stopped, .noState: return String(localized: "Off")
        }
    }

    private func peerRow(_ peer: TailscalePeer) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(peer.online ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(peer.displayTitle)
                        .font(.body)
                        .lineLimit(1)
                    if !peer.os.isEmpty {
                        Text(peer.os)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if peer.hasTailscaleSSH {
                        Text("SSH")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.blue.opacity(0.14), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                }
                if let ip4 = peer.primaryIPv4 {
                    Text(peer.dnsName.isEmpty ? ip4 : "\(ip4) · \(peer.dnsName)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if let ip4 = peer.primaryIPv4 {
                Button {
                    copyText(ip4)
                } label: {
                    Image(systemName: copiedAddress == ip4 ? "checkmark" : "doc.on.doc")
                        .font(.subheadline)
                        .foregroundStyle(copiedAddress == ip4 ? .green : .secondary)
                }
                .buttonStyle(.borderless)
            }

            Button {
                let defaultAuth: SSHAuthenticationMethod
                if peer.hasTailscaleSSH {
                    defaultAuth = .tailscaleSSH
                } else if let firstKey = container.sshConfigStore.currentSnapshot.keys.first {
                    defaultAuth = .keyReference(keyID: firstKey.id)
                } else {
                    defaultAuth = .password(secretKey: SSHHostProfile.defaultPasswordSecretKey(for: SSHHostID()))
                }
                importPrefillHost = SSHHostProfile(
                    displayName: peer.displayTitle,
                    hostname: peer.preferredAddress,
                    port: 22,
                    username: "root",
                    authMethod: defaultAuth,
                    transportMode: .tailscale
                )
            } label: {
                Image(systemName: "plus.circle")
                    .font(.body)
                    .foregroundStyle(.blue)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: "Add as SSH Host"))
        }
        .padding(.vertical, 2)
    }

    // MARK: - Actions

    private func loadInitialState() async {
        let loaded = container.tailscaleConfigStore.currentConfiguration
        config = loaded
        status = container.tailscaleService.currentSnapshot
        hostnameInput = loaded.hostname
        controlURLInput = loaded.controlURL ?? ""
        showAdvanced = (loaded.controlURL != nil) || loaded.hasAuthKey
    }

    private func toggleEnabled(_ enabled: Bool) async {
        isBusy = true
        errorMessage = nil
        statusNotice = nil
        defer { isBusy = false }
        do {
            try await container.tailscaleService.setEnabled(enabled)
        } catch {
            errorMessage = error.localizedDescription
            config = container.tailscaleConfigStore.currentConfiguration
        }
    }

    private func performInteractiveLogin() async {
        isBusy = true
        errorMessage = nil
        statusNotice = nil
        defer { isBusy = false }
        do {
            try await container.tailscaleService.startInteractiveLogin()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performLogout() async {
        isBusy = true
        errorMessage = nil
        statusNotice = nil
        defer { isBusy = false }
        do {
            try await container.tailscaleService.logout()
            statusNotice = String(localized: "Signed out of Tailscale.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func updateRouteLocalContainers(_ enabled: Bool) async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        var next = config
        next.routeLocalContainers = enabled
        do {
            try await container.tailscaleService.updateConfiguration(next, authKeyUpdate: .unchanged)
        } catch {
            errorMessage = error.localizedDescription
            config = container.tailscaleConfigStore.currentConfiguration
        }
    }

    private func updateExitNode(_ nodeID: String?) async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await container.tailscaleService.setExitNode(nodeID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveAdvancedSettings() async {
        isBusy = true
        errorMessage = nil
        statusNotice = nil
        defer { isBusy = false }
        var next = config
        next.hostname = hostnameInput
        next.controlURL = controlURLInput
        let keyUpdate: TailscaleConfigStore.AuthKeyUpdate = authKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .unchanged
            : .set(authKeyInput)
        do {
            try await container.tailscaleService.updateConfiguration(next, authKeyUpdate: keyUpdate)
            authKeyInput = ""
            statusNotice = String(localized: "Saved Tailscale settings.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func clearStoredAuthKey() async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await container.tailscaleService.updateConfiguration(config, authKeyUpdate: .clear)
            authKeyInput = ""
            statusNotice = String(localized: "Cleared stored Tailscale auth key.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func copyText(_ text: String) {
        UIPasteboard.general.string = text
        copiedAddress = text
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedAddress == text {
                copiedAddress = nil
            }
        }
    }
}
