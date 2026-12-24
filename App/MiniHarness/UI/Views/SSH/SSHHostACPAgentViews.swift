import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI

// MARK: - Shell Argument Tokenizer

enum ShellArgumentTokenizer {
    /// Parses a command line string respecting single quotes, double quotes, and backslash escapes.
    static func tokenize(_ input: String) -> [String] {
        var args: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaping = false
        var hasToken = false

        for ch in input {
            if escaping {
                current.append(ch)
                escaping = false
                hasToken = true
                continue
            }
            if inSingle {
                if ch == "'" {
                    inSingle = false
                } else {
                    current.append(ch)
                }
                hasToken = true
                continue
            }
            if inDouble {
                if ch == "\"" {
                    inDouble = false
                } else if ch == "\\" {
                    escaping = true
                } else {
                    current.append(ch)
                }
                hasToken = true
                continue
            }
            switch ch {
            case "\\":
                escaping = true
                hasToken = true
            case "'":
                inSingle = true
                hasToken = true
            case "\"":
                inDouble = true
                hasToken = true
            default:
                if ch.isWhitespace {
                    if hasToken {
                        args.append(current)
                        current = ""
                        hasToken = false
                    }
                } else {
                    current.append(ch)
                    hasToken = true
                }
            }
        }
        if hasToken {
            args.append(current)
        }
        return args
    }

    static func format(_ args: [String]) -> String {
        args.map { arg in
            if arg.isEmpty {
                return "''"
            }
            let needsQuotes = arg.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "\\" })
            guard needsQuotes else { return arg }
            let escaped = arg.replacingOccurrences(of: "'", with: "'\\''")
            return "'\(escaped)'"
        }.joined(separator: " ")
    }
}

// MARK: - Probe Presentation Helper

struct HostAgentProbePresentation: Equatable {
    enum Tone: Equatable {
        case success
        case info
        case warning
        case error
    }

    let tone: Tone
    let title: String
    let detail: String?
    let suggestedAbsolutePath: String?

    var iconName: String {
        switch tone {
        case .success: return "checkmark.circle.fill"
        case .info: return "bolt.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        }
    }

    var color: Color {
        switch tone {
        case .success: return .green
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    static func from(_ status: RemoteCLIProbeStatus, latencyMS: Int? = nil) -> HostAgentProbePresentation {
        let timingSuffix = latencyMS.map { String(localized: " (\($0) ms)") } ?? ""
        switch status {
        case .available(let resolvedPath):
            return HostAgentProbePresentation(
                tone: .success,
                title: String(localized: "Available on host") + timingSuffix,
                detail: resolvedPath,
                suggestedAbsolutePath: nil
            )
        case .readyViaNpx(let npxPath, let companionPath):
            if let companionPath {
                return HostAgentProbePresentation(
                    tone: .success,
                    title: String(localized: "Installed (via npx)") + timingSuffix,
                    detail: "\(npxPath) · \(companionPath)",
                    suggestedAbsolutePath: nil
                )
            }
            return HostAgentProbePresentation(
                tone: .info,
                title: String(localized: "On-demand via npx") + timingSuffix,
                detail: npxPath,
                suggestedAbsolutePath: nil
            )
        case .foundOutsideDefaultPath(let suggestedPath, _):
            return HostAgentProbePresentation(
                tone: .warning,
                title: String(localized: "Found outside default SSH PATH"),
                detail: suggestedPath,
                suggestedAbsolutePath: suggestedPath
            )
        case .missing(let executable):
            return HostAgentProbePresentation(
                tone: .warning,
                title: String(localized: "'\(executable)' not found on host"),
                detail: String(localized: "Install it on the remote server or specify its absolute path."),
                suggestedAbsolutePath: nil
            )
        }
    }
}

// MARK: - Host-Scoped Single ACP Agent Detail View

struct SSHHostACPAgentDetailView: View {
    let container: AppContainer
    let hostID: SSHHostID
    let profileID: UUID
    let initialProbeStatus: RemoteCLIProbeStatus?

    @Environment(\.dismiss) private var dismiss

    @State private var hostName: String = ""
    @State private var profile: ACPAgentProfile?
    @State private var isTesting = false
    @State private var probePresentation: HostAgentProbePresentation?
    @State private var isEditing = false
    @State private var showDeleteConfirm = false
    @State private var errorMessage: String?

    init(
        container: AppContainer,
        hostID: SSHHostID,
        profileID: UUID,
        initialProbeStatus: RemoteCLIProbeStatus? = nil
    ) {
        self.container = container
        self.hostID = hostID
        self.profileID = profileID
        self.initialProbeStatus = initialProbeStatus
        if let initialProbeStatus {
            _probePresentation = State(initialValue: .from(initialProbeStatus))
        }
    }

    var body: some View {
        Group {
            if let profile {
                detailList(for: profile)
            } else {
                ContentUnavailableView(
                    "Agent Removed",
                    systemImage: "cpu",
                    description: Text("This ACP agent is no longer configured on this SSH host.")
                )
            }
        }
        .navigationTitle(profile?.displayName ?? String(localized: "ACP Agent"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if profile != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") {
                        isEditing = true
                    }
                }
            }
        }
        .sheet(isPresented: $isEditing) {
            if let profile {
                SSHHostACPAgentEditorSheet(
                    container: container,
                    hostID: hostID,
                    hostDisplayName: hostName,
                    existingProfile: profile,
                    onSaved: {
                        probePresentation = nil
                        reloadState()
                    }
                )
            }
        }
        .confirmationDialog(
            "Delete ACP Agent?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Agent", role: .destructive) {
                Task { await deleteAgent() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes this ACP agent from '\(hostName)'. Stored Keychain secrets are not deleted.")
        }
        .task {
            reloadState()
            for await snap in container.sshConfigStore.subscribe() {
                if Task.isCancelled { break }
                if let host = snap.host(for: hostID) {
                    hostName = host.displayName
                    profile = host.acpAgents.first { $0.id == profileID }
                } else {
                    profile = nil
                }
            }
        }
    }

    @ViewBuilder
    private func detailList(for profile: ACPAgentProfile) -> some View {
        List {
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Command") {
                if !hostName.isEmpty {
                    LabeledContent("SSH Host", value: hostName)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Launch Command")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(ShellArgumentTokenizer.format(profile.command))
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)

                if let executable = profile.command.first {
                    LabeledContent("Executable") {
                        Text(executable)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Button {
                    Task { await testProfile(profile) }
                } label: {
                    HStack {
                        if isTesting {
                            ProgressView()
                                .controlSize(.small)
                            Text("Testing on Host…")
                                .foregroundStyle(.secondary)
                        } else {
                            Label("Test on This Host", systemImage: "bolt.horizontal.circle")
                        }
                        Spacer()
                    }
                }
                .disabled(isTesting)

                if let presentation = probePresentation {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: presentation.iconName)
                            .foregroundStyle(presentation.color)
                            .font(.caption)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(presentation.title)
                                .font(.caption)
                                .foregroundStyle(presentation.tone == .error ? Color.red : Color.primary)
                            if let detail = presentation.detail {
                                Text(detail)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }

                    if let suggestedPath = presentation.suggestedAbsolutePath {
                        Button {
                            Task { await applySuggestedPath(suggestedPath, to: profile) }
                        } label: {
                            Label("Use Absolute Path", systemImage: "wand.and.stars")
                        }
                    }
                }
            } header: {
                Text("Remote Verification")
            }

            Section("Environment") {
                if profile.secretEnvKeys.isEmpty && profile.environment.isEmpty {
                    Text("No custom environment variables configured.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(profile.secretEnvKeys, id: \.self) { key in
                        LabeledContent {
                            Label("Keychain", systemImage: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } label: {
                            Text(key)
                                .font(.subheadline.monospaced())
                        }
                    }

                    ForEach(profile.environment.keys.sorted(), id: \.self) { key in
                        LabeledContent {
                            Text(profile.environment[key] ?? "")
                                .font(.subheadline.monospaced())
                                .foregroundStyle(.secondary)
                        } label: {
                            Text(key)
                                .font(.subheadline.monospaced())
                        }
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    HStack {
                        Spacer()
                        Text("Delete Agent")
                        Spacer()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func reloadState() {
        if let host = container.sshConfigStore.host(id: hostID) {
            hostName = host.displayName
            profile = host.acpAgents.first { $0.id == profileID }
        } else {
            profile = nil
        }
    }

    private func testProfile(_ profile: ACPAgentProfile) async {
        isTesting = true
        errorMessage = nil
        defer { isTesting = false }

        let clock = ContinuousClock()
        let started = clock.now
        do {
            let report = try await SSHRemoteCLIProbe.probe(
                profiles: [profile],
                on: hostID,
                runtimeRegistry: container.runtimeRegistry
            )
            let elapsed = started.duration(to: clock.now)
            let ms = max(1, Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
            if let status = report.resultsByProfileID[profile.id] {
                probePresentation = .from(status, latencyMS: ms)
            }
        } catch {
            probePresentation = HostAgentProbePresentation(
                tone: .error,
                title: String(localized: "SSH connection failed"),
                detail: error.localizedDescription,
                suggestedAbsolutePath: nil
            )
        }
    }

    private func applySuggestedPath(_ suggestedPath: String, to profile: ACPAgentProfile) async {
        guard !profile.command.isEmpty else { return }
        var updated = profile
        updated.command[0] = suggestedPath
        do {
            let saved = try await container.sshConfigStore.upsertACPAgent(updated, for: hostID)
            await container.invalidateExternalAgent(profileID: saved.id)
            reloadState()
            await testProfile(saved)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteAgent() async {
        do {
            try await container.sshConfigStore.deleteACPAgent(id: profileID, from: hostID)
            await container.invalidateExternalAgent(profileID: profileID)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Host-Scoped Add / Edit ACP Agent Sheet

struct SSHHostACPAgentEditorSheet: View {
    let container: AppContainer
    let hostID: SSHHostID
    let hostDisplayName: String
    let existingProfile: ACPAgentProfile?
    let initialPreset: SSHACPPreset?
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var profileID: UUID
    @State private var displayName: String = ""
    @State private var commandLine: String = ""
    @State private var extraEnvText: String = ""
    @State private var secretEnvKeys: [String] = []
    @State private var pendingSecretValues: [String: String] = [:]
    @State private var removedSecretKeys: Set<String> = []
    @State private var isTesting = false
    @State private var testPresentation: HostAgentProbePresentation?
    @State private var showAddSecretAlert: Bool = false
    @State private var newSecretKey: String = ""
    @State private var newSecretValue: String = ""
    @State private var errorMessage: String?

    init(
        container: AppContainer,
        hostID: SSHHostID,
        hostDisplayName: String,
        existingProfile: ACPAgentProfile?,
        initialPreset: SSHACPPreset? = nil,
        onSaved: @escaping () -> Void
    ) {
        self.container = container
        self.hostID = hostID
        self.hostDisplayName = hostDisplayName
        self.existingProfile = existingProfile
        self.initialPreset = initialPreset
        self.onSaved = onSaved
        _profileID = State(initialValue: existingProfile?.id ?? UUID())
    }

    private var parsedArgs: [String] {
        ShellArgumentTokenizer.tokenize(commandLine)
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

                Section {
                    if !hostDisplayName.isEmpty {
                        LabeledContent("SSH Host", value: hostDisplayName)
                    }

                    HStack {
                        Text("Name")
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        TextField("OpenCode", text: $displayName)
                            .multilineTextAlignment(.trailing)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Command")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("opencode acp", text: $commandLine)
                            .font(.callout.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("Agent Profile")
                }
                .onChange(of: commandLine) { _, _ in
                    testPresentation = nil
                }

                Section {
                    Button {
                        Task { await testDraftCommand() }
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Testing on Host…")
                                    .foregroundStyle(.secondary)
                            } else {
                                Label("Test on This Host", systemImage: "bolt.horizontal.circle")
                            }
                            Spacer()
                        }
                    }
                    .disabled(isTesting || parsedArgs.isEmpty)

                    if let presentation = testPresentation {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: presentation.iconName)
                                .foregroundStyle(presentation.color)
                                .font(.caption)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(presentation.title)
                                    .font(.caption)
                                    .foregroundStyle(presentation.tone == .error ? Color.red : Color.primary)
                                if let detail = presentation.detail {
                                    Text(detail)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                        }

                        if let suggestedPath = presentation.suggestedAbsolutePath {
                            Button {
                                var updated = parsedArgs
                                if !updated.isEmpty {
                                    updated[0] = suggestedPath
                                    commandLine = ShellArgumentTokenizer.format(updated)
                                    Task { await testDraftCommand() }
                                }
                            } label: {
                                Label("Use Absolute Path", systemImage: "wand.and.stars")
                            }
                        }
                    }
                } header: {
                    Text("Verify Command")
                }

                Section {
                    if secretEnvKeys.isEmpty {
                        Text("Optional — leave empty if this CLI is already logged in on the remote server.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(secretEnvKeys, id: \.self) { key in
                            LabeledContent {
                                Label("Keychain", systemImage: "lock.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } label: {
                                Text(key)
                                    .font(.subheadline.monospaced())
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    secretEnvKeys.removeAll { $0 == key }
                                    pendingSecretValues.removeValue(forKey: key)
                                    removedSecretKeys.insert(key)
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                        }
                    }

                    Button {
                        newSecretKey = ""
                        newSecretValue = ""
                        showAddSecretAlert = true
                    } label: {
                        Label("Add New Secret Env Key…", systemImage: "plus.circle")
                    }
                } header: {
                    Text("Secret Environment Keys")
                }

                Section {
                    TextEditor(text: $extraEnvText)
                        .font(.caption.monospaced())
                        .frame(minHeight: 80)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Extra Environment Variables")
                } footer: {
                    Text("One KEY=VALUE per line.")
                }
            }
            .navigationTitle(existingProfile == nil ? String(localized: "Add ACP Agent") : String(localized: "Edit ACP Agent"))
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
                    .disabled(displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || parsedArgs.isEmpty)
                }
            }
            .alert("Add Secret Environment Key", isPresented: $showAddSecretAlert) {
                TextField("Env key (e.g. ANTHROPIC_API_KEY)", text: $newSecretKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Secret value", text: $newSecretValue)
                Button("Add") {
                    let key = newSecretKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let value = newSecretValue
                    stageSecretEnvKey(key: key, value: value)
                }
                Button("Cancel", role: .cancel) {}
            }
            .task {
                if displayName.isEmpty, commandLine.isEmpty {
                    if let existing = existingProfile {
                        displayName = existing.displayName
                        commandLine = ShellArgumentTokenizer.format(existing.command)
                        extraEnvText = existing.environment
                            .sorted { $0.key < $1.key }
                            .map { "\($0.key)=\($0.value)" }
                            .joined(separator: "\n")
                        secretEnvKeys = existing.secretEnvKeys
                    } else if let preset = initialPreset {
                        displayName = preset.displayName
                        commandLine = ShellArgumentTokenizer.format(preset.command)
                    }
                }
            }
        }
    }

    private func testDraftCommand() async {
        let args = parsedArgs
        guard !args.isEmpty else { return }

        isTesting = true
        errorMessage = nil
        defer { isTesting = false }

        let draft = ACPAgentProfile(
            id: profileID,
            displayName: displayName.isEmpty ? (args.first ?? "ACP") : displayName,
            command: args
        )
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let report = try await SSHRemoteCLIProbe.probe(
                profiles: [draft],
                on: hostID,
                runtimeRegistry: container.runtimeRegistry
            )
            let elapsed = started.duration(to: clock.now)
            let ms = max(1, Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
            if let status = report.resultsByProfileID[draft.id] {
                testPresentation = .from(status, latencyMS: ms)
            }
        } catch {
            testPresentation = HostAgentProbePresentation(
                tone: .error,
                title: String(localized: "SSH connection failed"),
                detail: error.localizedDescription,
                suggestedAbsolutePath: nil
            )
        }
    }

    private func stageSecretEnvKey(key: String, value: String) {
        guard !key.isEmpty, !value.isEmpty else {
            errorMessage = String(localized: "Enter both an environment variable name and a secret value.")
            return
        }
        guard POSIXEnvironmentValidator.isValidKey(key), !POSIXEnvironmentValidator.isBlockedKey(key) else {
            errorMessage = String(localized: "Invalid environment key '\(key)'. Use letters, digits, and underscores only.")
            return
        }
        pendingSecretValues[key] = value
        removedSecretKeys.remove(key)
        if !secretEnvKeys.contains(key) {
            secretEnvKeys.append(key)
        }
        errorMessage = nil
    }

    private func save() async {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let args = parsedArgs
        guard !trimmedName.isEmpty, !args.isEmpty else {
            errorMessage = String(localized: "Enter both a display name and command.")
            return
        }

        var env: [String: String] = [:]
        for rawLine in extraEnvText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let eqIndex = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eqIndex]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                env[key] = value
            }
        }

        let profile = ACPAgentProfile(
            id: profileID,
            displayName: trimmedName,
            command: args,
            environment: env,
            secretEnvKeys: secretEnvKeys
        )

        do {
            for (key, value) in pendingSecretValues {
                let vaultKey = SecretVaultNamespace.sshACPVaultKey(profileID: profileID, name: key)
                try await container.secretVault.setSecret(value, forKey: vaultKey)
                container.redactor.registerSecret(value)
            }
            for key in removedSecretKeys where !secretEnvKeys.contains(key) {
                let vaultKey = SecretVaultNamespace.sshACPVaultKey(profileID: profileID, name: key)
                if let oldVal = try? await container.secretVault.secret(forKey: vaultKey), !oldVal.isEmpty {
                    container.redactor.unregisterSecret(oldVal)
                }
                try? await container.secretVault.deleteSecret(forKey: vaultKey)
            }
            _ = try await container.sshConfigStore.upsertACPAgent(profile, for: hostID)
            await container.invalidateExternalAgent(profileID: profile.id)
            onSaved()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Host CLI Scanner & One-Tap Installer Sheet

struct SSHHostACPScanSheet: View {
    let container: AppContainer
    let hostID: SSHHostID
    let hostDisplayName: String
    let onAdded: ([ACPAgentProfile]) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var discovered: [DiscoveredSSHACPPreset] = []
    @State private var selectedIDs: Set<String> = []
    @State private var isScanning = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var addableSelection: [DiscoveredSSHACPPreset] {
        discovered.filter { !$0.alreadyConfigured && selectedIDs.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if isScanning && discovered.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Scanning \(hostDisplayName)…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if let errorMessage {
                            Section {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.red)
                                    Text(errorMessage)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                            }
                        }

                        if !discovered.isEmpty {
                            Section {
                                ForEach(discovered) { item in
                                    scanRow(item)
                                }
                            } header: {
                                Text("Detected on \(hostDisplayName)")
                            }
                        }

                        Section {
                            Button {
                                Task { await runScan() }
                            } label: {
                                HStack {
                                    Label("Rescan Host", systemImage: "arrow.clockwise")
                                    Spacer()
                                    if isScanning {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                }
                            }
                            .disabled(isScanning || isSaving)
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Scan ACP CLIs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add (\(addableSelection.count))") {
                        Task { await addSelected() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isScanning || isSaving || addableSelection.isEmpty)
                }
            }
            .task {
                await runScan()
            }
        }
    }

    @ViewBuilder
    private func scanRow(_ item: DiscoveredSSHACPPreset) -> some View {
        let isSelected = selectedIDs.contains(item.id)
        let presentation = HostAgentProbePresentation.from(item.status)

        Button {
            guard !item.alreadyConfigured else { return }
            if isSelected {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
        } label: {
            HStack(spacing: 12) {
                if item.alreadyConfigured {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.preset.displayName)
                            .font(.body.weight(.medium))
                            .foregroundStyle(item.alreadyConfigured ? .secondary : .primary)
                        if item.alreadyConfigured {
                            Text("Added")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text(ShellArgumentTokenizer.format(item.recommendedCommand))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 4) {
                        Image(systemName: presentation.iconName)
                            .foregroundStyle(presentation.color)
                        Text(presentation.title)
                            .foregroundStyle(presentation.color)
                    }
                    .font(.caption2)
                }

                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(item.alreadyConfigured)
    }

    private func runScan() async {
        isScanning = true
        errorMessage = nil
        defer { isScanning = false }

        let existingAgents = container.sshConfigStore.acpAgents(for: hostID)
        do {
            let results = try await SSHRemoteCLIProbe.discoverPresets(
                on: hostID,
                existingAgents: existingAgents,
                runtimeRegistry: container.runtimeRegistry
            )
            discovered = results
            // Pre-select presets confirmed installed on this host (never false-positive on bare `npx`).
            selectedIDs = Set(
                results
                    .filter { !$0.alreadyConfigured && $0.isDetectedInstalled }
                    .map(\.id)
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func addSelected() async {
        let items = addableSelection
        guard !items.isEmpty else { return }

        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        var added: [ACPAgentProfile] = []
        do {
            for item in items {
                let profile = item.preset.makeProfile(commandOverride: item.recommendedCommand)
                let saved = try await container.sshConfigStore.upsertACPAgent(profile, for: hostID)
                added.append(saved)
            }
            onAdded(added)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
