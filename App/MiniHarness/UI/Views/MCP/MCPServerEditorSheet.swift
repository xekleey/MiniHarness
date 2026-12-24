import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI

struct MCPServerEditorSheet: View {
    private enum TransportMode: String, CaseIterable, Identifiable {
        case streamableHTTP
        case legacySSE
        case stdio

        var id: String { rawValue }

        var title: String {
            switch self {
            case .streamableHTTP: return "Streamable HTTP"
            case .legacySSE: return "Legacy SSE"
            case .stdio: return "Local stdio"
            }
        }
    }

    private enum AuthMode: String, CaseIterable, Identifiable {
        case none
        case bearer
        case customHeaders
        case oauth2

        var id: String { rawValue }

        var title: String {
            switch self {
            case .none: return String(localized: "None")
            case .bearer: return "Bearer Token"
            case .customHeaders: return String(localized: "Custom Headers")
            case .oauth2: return "OAuth 2.1 (PKCE)"
            }
        }
    }

    private struct KeyValueDraft: Identifiable {
        let id = UUID()
        var key: String
        var value: String
        var isSecret: Bool
        var existingSecretKey: String?
    }

    let existingConfig: MCPServerConfiguration?
    @Bindable var viewModel: MCPSettingsViewModel

    @Environment(\.dismiss) private var dismiss

    @State private var serverID: MCPServerID
    @State private var displayName: String
    @State private var slug: String
    @State private var transportMode: TransportMode
    @State private var isEnabled: Bool
    @State private var scope: MCPServerScope
    @State private var approvalPolicy: MCPApprovalPolicy

    // Remote fields
    @State private var remoteURLString: String
    @State private var authMode: AuthMode
    @State private var bearerTokenInput: String = ""
    @State private var hasExistingBearerToken: Bool = false
    @State private var headerDrafts: [KeyValueDraft] = []

    // OAuth 2.1 optional overrides
    @State private var oauthClientID: String = ""
    @State private var oauthClientSecretInput: String = ""
    @State private var oauthScopesText: String = ""
    @State private var oauthAuthEndpointText: String = ""
    @State private var oauthTokenEndpointText: String = ""

    // Local stdio fields
    @State private var stdioCommand: String
    @State private var stdioArgsText: String
    @State private var stdioWorkingDir: String
    @State private var envDrafts: [KeyValueDraft] = []

    @State private var validationError: String?
    @State private var isSaving: Bool = false

    init(existingConfig: MCPServerConfiguration?, viewModel: MCPSettingsViewModel) {
        self.existingConfig = existingConfig
        self.viewModel = viewModel

        let id = existingConfig?.id ?? MCPServerID()
        _serverID = State(initialValue: id)
        _displayName = State(initialValue: existingConfig?.displayName ?? "")
        _slug = State(initialValue: existingConfig?.slug ?? "")
        _isEnabled = State(initialValue: existingConfig?.isEnabled ?? true)
        _scope = State(initialValue: existingConfig?.scope ?? .workspaceAndPureChat)
        _approvalPolicy = State(initialValue: existingConfig?.approvalPolicy ?? .useAnnotations)

        switch existingConfig?.transport {
        case .streamableHTTP(let url, let auth, _):
            _transportMode = State(initialValue: .streamableHTTP)
            _remoteURLString = State(initialValue: url.absoluteString)
            _stdioCommand = State(initialValue: "")
            _stdioArgsText = State(initialValue: "")
            _stdioWorkingDir = State(initialValue: WorkspaceStorageLayout.workspacesGuestRoot)
            let parsed = Self.extractAuthDraft(auth)
            _authMode = State(initialValue: parsed.mode)
            _headerDrafts = State(initialValue: parsed.headers)
            _oauthClientID = State(initialValue: parsed.oauth?.clientID ?? "")
            _oauthScopesText = State(initialValue: parsed.oauth?.scopes.joined(separator: " ") ?? "")
            _oauthAuthEndpointText = State(initialValue: parsed.oauth?.authorizationEndpoint?.absoluteString ?? "")
            _oauthTokenEndpointText = State(initialValue: parsed.oauth?.tokenEndpoint?.absoluteString ?? "")

        case .legacySSE(let url, let auth, _):
            _transportMode = State(initialValue: .legacySSE)
            _remoteURLString = State(initialValue: url.absoluteString)
            _stdioCommand = State(initialValue: "")
            _stdioArgsText = State(initialValue: "")
            _stdioWorkingDir = State(initialValue: WorkspaceStorageLayout.workspacesGuestRoot)
            let parsed = Self.extractAuthDraft(auth)
            _authMode = State(initialValue: parsed.mode)
            _headerDrafts = State(initialValue: parsed.headers)
            _oauthClientID = State(initialValue: parsed.oauth?.clientID ?? "")
            _oauthScopesText = State(initialValue: parsed.oauth?.scopes.joined(separator: " ") ?? "")
            _oauthAuthEndpointText = State(initialValue: parsed.oauth?.authorizationEndpoint?.absoluteString ?? "")
            _oauthTokenEndpointText = State(initialValue: parsed.oauth?.tokenEndpoint?.absoluteString ?? "")

        case .stdio(let command, let args, let cwd, let env, let secretEnv, _):
            _transportMode = State(initialValue: .stdio)
            _remoteURLString = State(initialValue: "")
            _authMode = State(initialValue: .none)
            _stdioCommand = State(initialValue: command)
            _stdioArgsText = State(initialValue: args.joined(separator: "\n"))
            _stdioWorkingDir = State(initialValue: cwd ?? WorkspaceStorageLayout.workspacesGuestRoot)
            var drafts: [KeyValueDraft] = env.keys.sorted().map {
                KeyValueDraft(key: $0, value: env[$0] ?? "", isSecret: false, existingSecretKey: nil)
            }
            for k in secretEnv.keys.sorted() {
                drafts.append(KeyValueDraft(key: k, value: "", isSecret: true, existingSecretKey: secretEnv[k]))
            }
            _envDrafts = State(initialValue: drafts)

        case nil:
            _transportMode = State(initialValue: .streamableHTTP)
            _remoteURLString = State(initialValue: "")
            _authMode = State(initialValue: .none)
            _stdioCommand = State(initialValue: "")
            _stdioArgsText = State(initialValue: "")
            _stdioWorkingDir = State(initialValue: WorkspaceStorageLayout.workspacesGuestRoot)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("General") {
                    TextField("Server Name (e.g. GitHub)", text: $displayName)
                    TextField("Identifier Slug (optional)", text: $slug)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("Enabled", isOn: $isEnabled)
                }

                Section {
                    Picker("Transport", selection: $transportMode) {
                        ForEach(TransportMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Transport")
                } footer: {
                    if transportMode == .stdio {
                        Text("Workspace sessions only.")
                    }
                }

                if transportMode == .stdio {
                    stdioConfigurationSection
                } else {
                    remoteConfigurationSection
                }

                Section {
                    if transportMode != .stdio {
                        Picker("Available In", selection: $scope) {
                            Text("Workspace + Pure Chat").tag(MCPServerScope.workspaceAndPureChat)
                            Text("Workspace Only").tag(MCPServerScope.workspaceOnly)
                        }
                    }

                    Picker("Tool Approval", selection: $approvalPolicy) {
                        Text("Follow Tool Annotations").tag(MCPApprovalPolicy.useAnnotations)
                        Text("Always Ask").tag(MCPApprovalPolicy.alwaysAsk)
                        Text("Auto-Allow Non-Destructive").tag(MCPApprovalPolicy.autoAllowNonDestructive)
                    }
                } header: {
                    Text("Scope & Safety")
                }
            }
            .navigationTitle(existingConfig == nil ? String(localized: "Add MCP Server") : String(localized: "Edit MCP Server"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await submit() }
                    }
                    .disabled(isSaving)
                }
            }
            .task {
                if case .bearer(let key) = existingConfig?.transport.authConfiguration {
                    hasExistingBearerToken = await viewModel.hasStoredSecret(forKey: key)
                }
            }
        }
    }

    // MARK: - Remote Sections

    @ViewBuilder
    private var remoteConfigurationSection: some View {
        Section("Endpoint") {
            TextField("https://mcp.example.com/mcp", text: $remoteURLString)
                .font(.system(.body, design: .monospaced))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }

        Section("Authentication") {
            Picker("Auth Type", selection: $authMode) {
                ForEach(AuthMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }

            switch authMode {
            case .none:
                EmptyView()

            case .bearer:
                SecureField(
                    hasExistingBearerToken ? String(localized: "Stored in Keychain (leave blank to keep)") : String(localized: "Bearer Token"),
                    text: $bearerTokenInput
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            case .customHeaders:
                ForEach($headerDrafts) { $draft in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            TextField("Header Name", text: $draft.key)
                                .font(.system(.subheadline, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Toggle("Secret", isOn: $draft.isSecret)
                                .labelsHidden()
                            Text("Secret")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if draft.isSecret {
                            SecureField(
                                draft.existingSecretKey != nil ? String(localized: "Stored in Keychain (leave blank to keep)") : String(localized: "Secret Value"),
                                text: $draft.value
                            )
                            .font(.system(.subheadline, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        } else {
                            TextField("Header Value", text: $draft.value)
                                .font(.system(.subheadline, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                }
                .onDelete { offsets in
                    headerDrafts.remove(atOffsets: offsets)
                }

                Button {
                    headerDrafts.append(KeyValueDraft(key: "", value: "", isSecret: false, existingSecretKey: nil))
                } label: {
                    Label("Add Header", systemImage: "plus")
                }

            case .oauth2:
                Text("Discovers OAuth 2.1 metadata automatically via RFC 9728 / RFC 8414 and registers via RFC 7591 when Client ID is blank.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("Client ID (optional)", text: $oauthClientID)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                SecureField("Client Secret (optional)", text: $oauthClientSecretInput)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                TextField("Scopes (space-separated, optional)", text: $oauthScopesText)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                DisclosureGroup("Custom OAuth Endpoints (Optional)") {
                    TextField("Authorization Endpoint URL", text: $oauthAuthEndpointText)
                        .font(.system(.caption, design: .monospaced))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Token Endpoint URL", text: $oauthTokenEndpointText)
                        .font(.system(.caption, design: .monospaced))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
        }
    }

    // MARK: - Local stdio Section

    @ViewBuilder
    private var stdioConfigurationSection: some View {
        Section {
            if !viewModel.isLocalRuntimeAvailable {
                Label("Local Linux runtime is unavailable on this simulator/device.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            TextField("Command (e.g. python3, node, /usr/local/bin/mcp)", text: $stdioCommand)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            VStack(alignment: .leading, spacing: 4) {
                Text("Arguments (one per line)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $stdioArgsText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 72)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            TextField("Working Directory", text: $stdioWorkingDir)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("Local Process (Linux Container)")
        }

        Section("Environment Variables") {
            ForEach($envDrafts) { $draft in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("ENV_NAME", text: $draft.key)
                            .font(.system(.subheadline, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Toggle("Secret", isOn: $draft.isSecret)
                            .labelsHidden()
                        Text("Secret")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if draft.isSecret {
                        SecureField(
                            draft.existingSecretKey != nil ? String(localized: "Stored in Keychain (leave blank to keep)") : String(localized: "Secret Value"),
                            text: $draft.value
                        )
                        .font(.system(.subheadline, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    } else {
                        TextField("Value", text: $draft.value)
                            .font(.system(.subheadline, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
            }
            .onDelete { offsets in
                envDrafts.remove(atOffsets: offsets)
            }

            Button {
                envDrafts.append(KeyValueDraft(key: "", value: "", isSecret: false, existingSecretKey: nil))
            } label: {
                Label("Add Environment Variable", systemImage: "plus")
            }
        }
    }

    // MARK: - Save Validation

    private func submit() async {
        validationError = nil
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            validationError = String(localized: "Please enter a server name.")
            return
        }

        var secretHeaderValues: [String: String] = [:]
        var secretEnvValues: [String: String] = [:]
        let transport: MCPTransportConfiguration

        switch transportMode {
        case .streamableHTTP, .legacySSE:
            let trimmedURL = remoteURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmedURL),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  url.host?.isEmpty == false else {
                validationError = String(localized: "Enter a valid http:// or https:// endpoint URL.")
                return
            }

            let auth: MCPAuthConfiguration
            switch authMode {
            case .none:
                auth = .none
            case .bearer:
                let secretKey = MCPServerStore.bearerSecretKey(for: serverID)
                if bearerTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasExistingBearerToken {
                    validationError = String(localized: "Enter a Bearer Token or choose None.")
                    return
                }
                auth = .bearer(secretKey: secretKey)
            case .customHeaders:
                var plain: [String: String] = [:]
                var secretKeys: [String: String] = [:]
                for draft in headerDrafts {
                    let k = draft.key.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !k.isEmpty else { continue }
                    if draft.isSecret {
                        let vaultKey = draft.existingSecretKey ?? MCPServerStore.headerSecretKey(for: serverID, headerName: k)
                        secretKeys[k] = vaultKey
                        if !draft.value.isEmpty {
                            secretHeaderValues[vaultKey] = draft.value
                        }
                    } else {
                        plain[k] = draft.value
                    }
                }
                auth = .customHeaders(plainHeaders: plain, secretHeaderKeys: secretKeys)
            case .oauth2:
                let scopes = oauthScopesText
                    .split(whereSeparator: { $0.isWhitespace || $0 == "," })
                    .map(String.init)
                let authEndpoint = URL(string: oauthAuthEndpointText.trimmingCharacters(in: .whitespacesAndNewlines))
                let tokenEndpoint = URL(string: oauthTokenEndpointText.trimmingCharacters(in: .whitespacesAndNewlines))
                let secretKey: String? = !oauthClientSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? MCPServerStore.oauthClientSecretKey(for: serverID)
                    : (existingConfig?.transport.authConfiguration.flatMap {
                        if case .oauth2(let o) = $0 { return o.clientSecretKey }
                        return nil
                    })
                auth = .oauth2(
                    MCPOAuthConfiguration(
                        clientID: oauthClientID,
                        clientSecretKey: secretKey,
                        scopes: scopes,
                        authorizationEndpoint: authEndpoint,
                        tokenEndpoint: tokenEndpoint
                    )
                )
            }

            transport = transportMode == .streamableHTTP
                ? .streamableHTTP(url: url, auth: auth)
                : .legacySSE(url: url, auth: auth)

        case .stdio:
            let cmd = stdioCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else {
                validationError = String(localized: "Enter an executable command for local stdio transport.")
                return
            }
            let args = stdioArgsText
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let wd = stdioWorkingDir.trimmingCharacters(in: .whitespacesAndNewlines)
            var plainEnv: [String: String] = [:]
            var secretEnvKeys: [String: String] = [:]
            for draft in envDrafts {
                let k = draft.key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !k.isEmpty else { continue }
                if draft.isSecret {
                    let vaultKey = draft.existingSecretKey ?? MCPServerStore.envSecretKey(for: serverID, envName: k)
                    secretEnvKeys[k] = vaultKey
                    if !draft.value.isEmpty {
                        secretEnvValues[vaultKey] = draft.value
                    }
                } else {
                    plainEnv[k] = draft.value
                }
            }
            transport = .stdio(
                command: cmd,
                arguments: args,
                workingDirectory: wd.isEmpty ? nil : wd,
                environment: plainEnv,
                secretEnvironmentKeys: secretEnvKeys
            )
        }

        let trimmedSlug = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = MCPServerConfiguration(
            id: serverID,
            displayName: trimmedName,
            slug: trimmedSlug.isEmpty ? nil : trimmedSlug,
            transport: transport,
            isEnabled: isEnabled,
            scope: scope,
            approvalPolicy: approvalPolicy,
            createdAt: existingConfig?.createdAt ?? Date(),
            updatedAt: Date()
        )

        isSaving = true
        let ok = await viewModel.saveServer(
            config,
            bearerTokenInput: authMode == .bearer ? bearerTokenInput : nil,
            secretHeaderInputs: secretHeaderValues,
            secretEnvInputs: secretEnvValues,
            oauthClientSecretInput: authMode == .oauth2 ? oauthClientSecretInput : nil
        )
        isSaving = false
        if ok {
            dismiss()
        } else {
            validationError = viewModel.errorMessage
        }
    }

    private static func extractAuthDraft(
        _ auth: MCPAuthConfiguration
    ) -> (mode: AuthMode, headers: [KeyValueDraft], oauth: MCPOAuthConfiguration?) {
        switch auth {
        case .none:
            return (.none, [], nil)
        case .bearer:
            return (.bearer, [], nil)
        case .customHeaders(let plain, let secretKeys):
            var drafts: [KeyValueDraft] = plain.keys.sorted().map {
                KeyValueDraft(key: $0, value: plain[$0] ?? "", isSecret: false, existingSecretKey: nil)
            }
            for k in secretKeys.keys.sorted() {
                drafts.append(KeyValueDraft(key: k, value: "", isSecret: true, existingSecretKey: secretKeys[k]))
            }
            return (.customHeaders, drafts, nil)
        case .oauth2(let cfg):
            return (.oauth2, [], cfg)
        }
    }
}
