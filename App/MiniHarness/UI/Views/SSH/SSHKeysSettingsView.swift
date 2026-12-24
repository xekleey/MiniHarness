import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit

/// Settings screen managing global reusable SSH keypairs (`SSHKeyProfile` in `ssh_config.json`,
/// with private key PEMs stored exclusively in iOS Keychain).
struct SSHKeysSettingsView: View {
    let container: AppContainer

    @State private var keys: [SSHKeyProfile] = []
    @State private var hosts: [SSHHostProfile] = []
    @State private var creationSheetMode: SSHKeyCreationSheet.Mode?
    @State private var statusBanner: String?
    @State private var errorBanner: String?

    var body: some View {
        Group {
            if keys.isEmpty && statusBanner == nil && errorBanner == nil {
                LiquidGlassEmptyStateView(
                    "No SSH Keys",
                    systemImage: "key.fill",
                    gradientColors: [.teal, .cyan]
                ) {
                    VStack(spacing: 12) {
                        Button {
                            creationSheetMode = .generate
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "key.radiowaves.forward")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(.teal)
                                Text("Generate Ed25519 Key")
                                    .font(.system(size: 15.5, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                            }
                            .padding(.horizontal, 14)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .large))

                        Button {
                            creationSheetMode = .importPEM
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(ChatTheme.secondaryText)
                                Text("Import Private Key")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(ChatTheme.secondaryText)
                            }
                            .padding(.horizontal, 10)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                    }
                }
            } else {
                List {
                    if let statusBanner {
                        Section {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                Text(statusBanner)
                                    .font(.caption)
                                Spacer()
                                Button {
                                    self.statusBanner = nil
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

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

                    if !keys.isEmpty {
                        Section {
                            ForEach(keys) { key in
                                NavigationLink {
                                    SSHKeyDetailView(
                                        container: container,
                                        keyID: key.id
                                    )
                                } label: {
                                    keyRow(key)
                                }
                                .contextMenu {
                                    if !key.publicKeyOpenSSH.isEmpty {
                                        Button {
                                            UIPasteboard.general.string = key.publicKeyOpenSSH
                                            statusBanner = String(localized: "Copied public key for '\(key.displayName)'.")
                                            errorBanner = nil
                                        } label: {
                                            Label("Copy Public Key (.pub)", systemImage: "doc.on.doc")
                                        }

                                        Button {
                                            UIPasteboard.general.string = authorizedKeysInstallCommand(for: key.publicKeyOpenSSH)
                                            statusBanner = String(localized: "Copied authorized_keys command for '\(key.displayName)'.")
                                            errorBanner = nil
                                        } label: {
                                            Label("Copy authorized_keys Command", systemImage: "terminal")
                                        }

                                        Divider()
                                    }

                                    Button(role: .destructive) {
                                        Task { await deleteKey(key) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        Task { await deleteKey(key) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        } header: {
                            Text("Global SSH Keys")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .listSectionSpacing(.compact)
                .safeAreaInset(edge: .bottom) {
                    LiquidGlassGroupContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            Button {
                                creationSheetMode = .generate
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: "key.radiowaves.forward")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(.teal)
                                    Text("Generate Ed25519 Key")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(ChatTheme.primaryText)
                                }
                                .padding(.horizontal, 12)
                            }
                            .modifier(LiquidGlassActionButtonModifier(controlSize: .large))

                            Button {
                                creationSheetMode = .importPEM
                            } label: {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                                    .frame(width: 44, height: 44)
                                    .modifier(LiquidGlassCircleButtonModifier())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Import Private Key")
                        }
                    }
                    .padding(.top, 6)
                    .padding(.bottom, 10)
                }
            }
        }
        .navigationTitle("SSH Keys")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        creationSheetMode = .generate
                    } label: {
                        Label("Generate Ed25519 Key", systemImage: "key.radiowaves.forward")
                    }
                    Button {
                        creationSheetMode = .importPEM
                    } label: {
                        Label("Import Private Key", systemImage: "square.and.arrow.down")
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add SSH Key")
            }
        }
        .sheet(item: $creationSheetMode) { mode in
            SSHKeyCreationSheet(
                container: container,
                initialMode: mode,
                onCreated: { created in
                    reloadSnapshot()
                    statusBanner = String(localized: "Saved SSH key '\(created.displayName)'.")
                    errorBanner = nil
                }
            )
        }
        .task {
            reloadSnapshot()
            for await snap in container.sshConfigStore.subscribe() {
                if Task.isCancelled { break }
                keys = snap.keys
                hosts = snap.hosts
            }
        }
    }

    @ViewBuilder
    private func keyRow(_ key: SSHKeyProfile) -> some View {
        let usedBy = hostsUsing(key.id)

        HStack(spacing: 12) {
            Image(systemName: "key.fill")
                .font(.subheadline)
                .foregroundStyle(.teal)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(key.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)

                Text(
                    key.shortFingerprint.isEmpty
                        ? key.shortAlgorithmLabel
                        : "\(key.shortAlgorithmLabel) · \(key.shortFingerprint)"
                )
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(
                usedBy.isEmpty
                    ? String(localized: "Unused")
                    : String(localized: "\(usedBy.count) host(s)")
            )
            .font(.subheadline)
            .foregroundStyle(usedBy.isEmpty ? Color.secondary : Color.accentColor)
        }
        .padding(.vertical, 2)
    }

    private func hostsUsing(_ keyID: SSHKeyID) -> [SSHHostProfile] {
        hosts.filter { $0.authMethod == .keyReference(keyID: keyID) }
    }

    private func reloadSnapshot() {
        let snap = container.sshConfigStore.currentSnapshot
        keys = snap.keys
        hosts = snap.hosts
    }

    private func deleteKey(_ key: SSHKeyProfile) async {
        do {
            try await container.sshConfigStore.deleteKey(id: key.id)
            reloadSnapshot()
            errorBanner = nil
            statusBanner = String(localized: "Removed SSH key '\(key.displayName)'.")
        } catch {
            errorBanner = error.localizedDescription
            statusBanner = nil
        }
    }
}

// MARK: - SSH Key Detail View (Native Push Navigation)

struct SSHKeyDetailView: View {
    let container: AppContainer
    let keyID: SSHKeyID

    @Environment(\.dismiss) private var dismiss

    @State private var keyProfile: SSHKeyProfile?
    @State private var referencingHosts: [SSHHostProfile] = []
    @State private var displayName: String = ""
    @State private var hasLoadedName = false
    @State private var replacementPEM: String = ""
    @State private var showReplaceSection = false
    @State private var copiedPublicKey = false
    @State private var copiedInstallCommand = false
    @State private var showDeleteConfirm = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var hasUnsavedChanges: Bool {
        guard let keyProfile else { return false }
        let nameChanged = displayName.trimmingCharacters(in: .whitespacesAndNewlines) != keyProfile.displayName
        let hasReplacement = !replacementPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return nameChanged || hasReplacement
    }

    var body: some View {
        Group {
            if let keyProfile {
                detailList(for: keyProfile)
            } else {
                ContentUnavailableView(
                    "SSH Key Removed",
                    systemImage: "key.slash",
                    description: Text("This SSH key is no longer available.")
                )
            }
        }
        .navigationTitle(keyProfile?.displayName ?? String(localized: "SSH Key"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if hasUnsavedChanges {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isSaving || displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .confirmationDialog(
            "Delete SSH Key?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete SSH Key", role: .destructive) {
                Task { await deleteKey() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The private key will be permanently removed from iOS Keychain.")
        }
        .task {
            reloadSnapshot()
            for await snap in container.sshConfigStore.subscribe() {
                if Task.isCancelled { break }
                applySnapshot(snap)
            }
        }
    }

    @ViewBuilder
    private func detailList(for key: SSHKeyProfile) -> some View {
        List {
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Key Profile") {
                HStack {
                    Text("Name")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    TextField("Key Name", text: $displayName)
                        .multilineTextAlignment(.trailing)
                        .onSubmit {
                            if hasUnsavedChanges {
                                Task { await save() }
                            }
                        }
                }

                LabeledContent("Algorithm", value: key.shortAlgorithmLabel)

                if !key.sha256Fingerprint.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SHA256 Fingerprint")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(key.sha256Fingerprint)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
            }

            if !key.publicKeyOpenSSH.isEmpty {
                Section {
                    Text(key.publicKeyOpenSSH)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(5)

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

                    Button {
                        UIPasteboard.general.string = authorizedKeysInstallCommand(for: key.publicKeyOpenSSH)
                        copiedInstallCommand = true
                    } label: {
                        Label(
                            copiedInstallCommand
                                ? String(localized: "Copied Server Command")
                                : String(localized: "Copy authorized_keys Command"),
                            systemImage: copiedInstallCommand ? "checkmark" : "terminal"
                        )
                    }
                } header: {
                    Text("Public Key (.pub)")
                } footer: {
                    Text("Add to ~/.ssh/authorized_keys on the server.")
                }
            }

            Section("Assigned SSH Hosts") {
                if referencingHosts.isEmpty {
                    Text("Not assigned to any SSH host yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(referencingHosts) { host in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(host.displayName)
                                .font(.body.weight(.medium))
                            Text(host.endpointLabel)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 1)
                    }
                }
            }

            Section {
                DisclosureGroup("Replace Private Key Material", isExpanded: $showReplaceSection) {
                    TextEditor(text: $replacementPEM)
                        .font(.caption2.monospaced())
                        .frame(minHeight: 110)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    if !replacementPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            Task { await save() }
                        } label: {
                            Label("Apply New Private Key", systemImage: "checkmark.shield")
                        }
                        .disabled(isSaving)
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    HStack {
                        Spacer()
                        Text("Delete SSH Key")
                        Spacer()
                    }
                }
                .disabled(!referencingHosts.isEmpty)
            } footer: {
                if !referencingHosts.isEmpty {
                    Text("Reassign or remove the SSH hosts using this key before deleting it.")
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func reloadSnapshot() {
        applySnapshot(container.sshConfigStore.currentSnapshot)
    }

    private func applySnapshot(_ snap: SSHConfigSnapshot) {
        let updated = snap.key(for: keyID)
        keyProfile = updated
        referencingHosts = snap.hosts(usingKey: keyID)
        if let updated, !hasLoadedName {
            displayName = updated.displayName
            hasLoadedName = true
        }
    }

    private func save() async {
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        let trimmedReplacement = replacementPEM.trimmingCharacters(in: .whitespacesAndNewlines)
        let isReplacing = !trimmedReplacement.isEmpty

        do {
            let updated = try await container.sshConfigStore.updateKey(
                id: keyID,
                displayName: displayName,
                replacementPrivateKeyPEM: isReplacing ? trimmedReplacement : nil
            )
            if isReplacing {
                await container.invalidateSSHHostsUsingKey(keyID)
                replacementPEM = ""
                showReplaceSection = false
            }
            displayName = updated.displayName
            copiedPublicKey = false
            copiedInstallCommand = false
            reloadSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteKey() async {
        do {
            try await container.sshConfigStore.deleteKey(id: keyID)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Reusable SSH Key Creation / Import Sheet

struct SSHKeyCreationSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case generate = "Generate"
        case importPEM = "Import"
        var id: String { rawValue }
    }

    let container: AppContainer
    let initialMode: Mode
    let onCreated: (SSHKeyProfile) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var mode: Mode
    @State private var displayName: String = ""
    @State private var privateKeyPEM: String = ""
    @State private var createdKey: SSHKeyProfile?
    @State private var copiedPublicKey = false
    @State private var copiedInstallCommand = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(
        container: AppContainer,
        initialMode: Mode = .generate,
        onCreated: @escaping (SSHKeyProfile) -> Void
    ) {
        self.container = container
        self.initialMode = initialMode
        self.onCreated = onCreated
        _mode = State(initialValue: initialMode)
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

                if let createdKey {
                    createdKeySummary(createdKey)
                } else {
                    Section {
                        Picker("Method", selection: $mode) {
                            Text("Generate Ed25519").tag(Mode.generate)
                            Text("Import Key").tag(Mode.importPEM)
                        }
                        .pickerStyle(.segmented)

                        HStack {
                            Text("Name")
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 12)
                            TextField("Device Ed25519", text: $displayName)
                                .multilineTextAlignment(.trailing)
                        }
                    } header: {
                        Text("SSH Key")
                    }

                    if mode == .generate {
                        Section {
                            Label(
                                "Creates a fresh Ed25519 keypair on this device. The private key stays inside iOS Keychain and can be shared across multiple SSH hosts.",
                                systemImage: "lock.shield"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    } else {
                        Section {
                            TextEditor(text: $privateKeyPEM)
                                .font(.caption2.monospaced())
                                .frame(minHeight: 130)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } header: {
                            Text("OpenSSH Private Key (PEM)")
                        } footer: {
                            Text("Unencrypted Ed25519 or ECDSA key.")
                        }
                    }
                }
            }
            .navigationTitle(
                createdKey != nil
                    ? String(localized: "SSH Key Created")
                    : (mode == .generate ? String(localized: "Generate SSH Key") : String(localized: "Import SSH Key"))
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if createdKey != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .fontWeight(.semibold)
                    }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(mode == .generate ? String(localized: "Generate") : String(localized: "Import")) {
                            Task { await submit() }
                        }
                        .fontWeight(.semibold)
                        .disabled(isSaving || !canSubmit)
                    }
                }
            }
            .onAppear {
                if displayName.isEmpty {
                    let count = container.sshConfigStore.currentSnapshot.keys.count
                    displayName = count == 0
                        ? String(localized: "Device Ed25519")
                        : String(localized: "SSH Key \(count + 1)")
                }
            }
        }
    }

    @ViewBuilder
    private func createdKeySummary(_ key: SSHKeyProfile) -> some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(key.displayName)
                        .font(.body.weight(.semibold))
                    Text("\(key.shortAlgorithmLabel) · \(key.shortFingerprint)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }

        Section {
            Text(key.publicKeyOpenSSH)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(5)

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

            Button {
                UIPasteboard.general.string = authorizedKeysInstallCommand(for: key.publicKeyOpenSSH)
                copiedInstallCommand = true
            } label: {
                Label(
                    copiedInstallCommand
                        ? String(localized: "Copied Server Command")
                        : String(localized: "Copy authorized_keys Command"),
                    systemImage: copiedInstallCommand ? "checkmark" : "terminal"
                )
            }
        } header: {
            Text("Public Key (.pub)")
        } footer: {
            Text("Add to ~/.ssh/authorized_keys on the server.")
        }
    }

    private var canSubmit: Bool {
        let hasName = !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if mode == .generate {
            return hasName
        }
        return hasName && !privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() async {
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if mode == .generate {
                let key = try await container.sshConfigStore.createGeneratedEd25519Key(displayName: name)
                onCreated(key)
                createdKey = key
            } else {
                let key = try await container.sshConfigStore.importPrivateKey(
                    displayName: name,
                    privateKeyPEM: privateKeyPEM
                )
                onCreated(key)
                dismiss()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private func authorizedKeysInstallCommand(for publicKeyLine: String) -> String {
    let quoted = SSHPOSIXShell.quote(publicKeyLine)
    return "mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '%s\\n' \(quoted) >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
}
