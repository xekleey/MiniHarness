import MiniAgentCore
import SwiftUI

/// iOS 26 Liquid Glass provider detail screen:
/// - Compact Hero Card with live status, Test Connection, and 1-tap Connection & Key sheet
/// - Liquid Glass Models Action Bar (Refresh from API, Add Custom Model, Batch Toggle)
/// - Models list immediately above the fold — tap any model to configure capabilities, toggle to enable/disable
struct ProviderDetailView: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel
    let profileID: UUID

    @Environment(\.dismiss) private var dismiss

    private enum ModelListFilter: String, CaseIterable, Identifiable {
        case all
        case enabled

        var id: String { rawValue }
    }

    @State private var showConnectionSheet = false
    @State private var showAddCustomModel = false
    @State private var customModelDraft = ""
    @State private var modelSearchText = ""
    @State private var modelFilter: ModelListFilter = .all
    @State private var editingModelID: String?
    @State private var actionTapTrigger: Int = 0

    private var profile: LLMProviderProfile? {
        viewModel.profiles.first(where: { $0.id == profileID })
    }

    private var hasKey: Bool {
        viewModel.apiKeyConfiguredByProfileID[profileID] == true
    }

    var body: some View {
        Group {
            if let profile {
                detailList(for: profile)
            } else {
                ContentUnavailableView(
                    "Provider Removed",
                    systemImage: "key.slash",
                    description: Text("This provider profile is no longer available.")
                )
            }
        }
        .navigationTitle(profile?.displayName ?? String(localized: "Provider"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showConnectionSheet) {
            ProviderConnectionSheet(
                viewModel: viewModel,
                profileID: profileID,
                onDeleted: { dismiss() }
            )
        }
        .navigationDestination(item: $editingModelID) { modelID in
            if let profile, let model = profile.modelConfig(for: modelID) {
                let isActive = viewModel.activeSelection?.profileID == profile.id
                    && viewModel.activeSelection?.modelID == model.id
                ModelConfigEditorView(
                    profile: profile,
                    model: model,
                    isActiveModel: isActive,
                    onResetToCatalogDefaults: {
                        viewModel.catalogDefaultConfig(for: model, in: profile)
                    },
                    onSave: { updated in
                        _ = await viewModel.saveModelConfig(updated, in: profile.id)
                    },
                    onSelectAsActive: {
                        await viewModel.selectModel(model.id, in: profile.id)
                    },
                    onTest: {
                        guard let latest = viewModel.profiles.first(where: { $0.id == profile.id }) else {
                            return nil
                        }
                        await viewModel.testConnection(for: latest, modelID: model.id)
                        return viewModel.connectionTestResultByProfileID[profile.id]
                    }
                )
            }
        }
        .alert("Add Custom Model", isPresented: $showAddCustomModel) {
            TextField("e.g. deepseek-chat", text: $customModelDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Add & Configure") {
                let modelID = customModelDraft
                customModelDraft = ""
                Task {
                    guard let latest = viewModel.profiles.first(where: { $0.id == profileID }) else { return }
                    if let created = await viewModel.addCustomModel(modelID, to: latest, selectNow: latest.enabledModels.isEmpty) {
                        editingModelID = created.id
                    }
                }
            }
            Button("Add") {
                let modelID = customModelDraft
                customModelDraft = ""
                Task {
                    guard let latest = viewModel.profiles.first(where: { $0.id == profileID }) else { return }
                    _ = await viewModel.addCustomModel(modelID, to: latest, selectNow: latest.enabledModels.isEmpty)
                }
            }
            Button("Cancel", role: .cancel) {
                customModelDraft = ""
            }
        } message: {
            Text("Enter the exact model identifier accepted by this endpoint.")
        }
        .sensoryFeedback(.impact(weight: .light), trigger: actionTapTrigger)
    }

    private func detailList(for profile: LLMProviderProfile) -> some View {
        List {
            heroHeaderSection(profile)
            modelsActionBarSection(profile)
            modelsListSection(profile)
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
    }

    // MARK: - Provider Hero Card (Status + Test + 1-Tap Connection Sheet)

    private func heroHeaderSection(_ profile: LLMProviderProfile) -> some View {
        let brandColor = ProviderVisualStyle.color(for: profile)
        let activeTestModel = (viewModel.activeSelection?.profileID == profile.id ? viewModel.activeSelection?.modelID : nil)
            ?? profile.enabledModels.first?.id
            ?? profile.models.first?.id
        let isTesting = viewModel.testingProfileID == profile.id
        let canTest = hasKey && activeTestModel != nil && viewModel.testingProfileID == nil

        return Section {
            HStack(spacing: 12) {
                LiquidGlassProviderBadge(
                    systemName: ProviderVisualStyle.iconName(for: profile),
                    color: brandColor,
                    size: 42
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(profile.displayName)
                            .font(.headline)
                            .foregroundStyle(ChatTheme.primaryText)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        HStack(spacing: 4) {
                            Circle()
                                .fill(hasKey ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text(hasKey ? String(localized: "Saved in Keychain") : String(localized: "No Key"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(hasKey ? Color.secondary : Color.orange)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (hasKey ? Color(.tertiarySystemFill) : Color.orange.opacity(0.12)),
                            in: Capsule()
                        )
                    }

                    HStack(spacing: 5) {
                        Text(profile.endpointHost)
                            .font(.caption.monospaced())
                        Text("·")
                        Text(ProviderVisualStyle.protocolShortLabel(profile.protocolKind))
                            .font(.caption)
                    }
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
            .padding(.vertical, 2)

            LiquidGlassGroupContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        actionTapTrigger &+= 1
                        Task {
                            if let refreshed = viewModel.profiles.first(where: { $0.id == profileID }) {
                                await viewModel.testConnection(for: refreshed, modelID: activeTestModel)
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Testing…")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            } else {
                                Image(systemName: "bolt.horizontal.circle")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(canTest ? brandColor : ChatTheme.tertiaryText)
                                Text("Test Connection")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(canTest ? ChatTheme.primaryText : ChatTheme.tertiaryText)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                    .disabled(!canTest)

                    Button {
                        actionTapTrigger &+= 1
                        showConnectionSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: hasKey ? "slider.horizontal.3" : "key.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(hasKey ? ChatTheme.primaryText : Color.orange)
                            Text(hasKey ? String(localized: "Connection & Key") : String(localized: "Set API Key"))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(hasKey ? ChatTheme.primaryText : Color.orange)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                }
            }
            .padding(.vertical, 2)

            if let result = viewModel.connectionTestResultByProfileID[profile.id] {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: result.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(result.ok ? .green : .red)
                        .font(.caption)
                        .padding(.top, 2)
                    Text(result.message)
                        .font(.caption)
                        .foregroundStyle(result.ok ? Color.secondary : Color.red)
                }
            }
        }
    }

    // MARK: - Liquid Glass Models Action Bar

    private func modelsActionBarSection(_ profile: LLMProviderProfile) -> some View {
        let allModels = profile.models
        let enabledCount = profile.enabledModels.count
        let isFetching = viewModel.fetchingModelsProfileID == profile.id
        let canRefresh = hasKey && viewModel.fetchingModelsProfileID == nil

        return Section {
            VStack(alignment: .leading, spacing: 8) {
                LiquidGlassGroupContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            actionTapTrigger &+= 1
                            Task {
                                if let refreshed = viewModel.profiles.first(where: { $0.id == profileID }) {
                                    let result = await viewModel.fetchAvailableModels(for: refreshed)
                                    if let result, result.newlyAddedCount > 0 && result.autoEnabledCount == 0 {
                                        modelFilter = .all
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if isFetching {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Fetching models…")
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(canRefresh ? Color.accentColor : ChatTheme.tertiaryText)
                                    Text("Refresh Models from API")
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundStyle(canRefresh ? ChatTheme.primaryText : ChatTheme.tertiaryText)
                                        .lineLimit(1)
                                }

                                if !allModels.isEmpty {
                                    Text("\(enabledCount)/\(allModels.count)")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 8)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
                        .disabled(!canRefresh)

                        Button {
                            actionTapTrigger &+= 1
                            customModelDraft = ""
                            showAddCustomModel = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(ChatTheme.primaryText)
                                .frame(width: 44, height: 44)
                                .modifier(LiquidGlassCircleButtonModifier())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add Custom Model ID")

                        if allModels.count > 1 {
                            Menu {
                                Button {
                                    Task { await viewModel.setBulkModelsEnabled(true, chatOnly: true, in: profile.id) }
                                } label: {
                                    Label("Enable Chat Models", systemImage: "checkmark.circle")
                                }

                                if enabledCount > 0 {
                                    Button(role: .destructive) {
                                        Task { await viewModel.setBulkModelsEnabled(false, chatOnly: false, in: profile.id) }
                                    } label: {
                                        Label("Disable All", systemImage: "xmark.circle")
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                                    .frame(width: 44, height: 44)
                                    .modifier(LiquidGlassCircleButtonModifier())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let fetchStatus = viewModel.modelFetchStatusByProfileID[profile.id] {
                    Text(fetchStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } header: {
            Text("Models")
        }
    }

    // MARK: - Models List

    private func modelsListSection(_ profile: LLMProviderProfile) -> some View {
        let allModels = profile.models
        let enabledCount = profile.enabledModels.count
        let hasDisabledModels = enabledCount < allModels.count
        let query = modelSearchText.trimmingCharacters(in: .whitespacesAndNewlines)

        let filteredModels = allModels.filter { model in
            if modelFilter == .enabled && hasDisabledModels && !model.isEnabled {
                return false
            }
            guard !query.isEmpty else { return true }
            return model.id.localizedCaseInsensitiveContains(query)
                || model.effectiveDisplayName.localizedCaseInsensitiveContains(query)
        }
        let sortedModels = filteredModels.sorted { lhs, rhs in
            if lhs.isEnabled != rhs.isEnabled {
                return lhs.isEnabled && !rhs.isEnabled
            }
            return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
        }
        let visibleModels = Array(sortedModels.prefix(100))

        return Section {
            if hasDisabledModels && !allModels.isEmpty {
                Picker("Filter", selection: $modelFilter) {
                    Text("All (\(allModels.count))").tag(ModelListFilter.all)
                    Text("Enabled (\(enabledCount))").tag(ModelListFilter.enabled)
                }
                .pickerStyle(.segmented)
            }

            if allModels.count > 6 {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                    TextField("Filter models…", text: $modelSearchText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout)
                    if !modelSearchText.isEmpty {
                        Button {
                            modelSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if allModels.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "cpu")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                    Text("No models enabled")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else if visibleModels.isEmpty {
                Text("No matching models.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(visibleModels) { model in
                    modelRow(model, in: profile)
                }

                if sortedModels.count > visibleModels.count {
                    Text("Showing first \(visibleModels.count) of \(sortedModels.count) matches. Refine filter to narrow down.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func modelRow(_ model: LLMModelConfig, in profile: LLMProviderProfile) -> some View {
        let isSelected = viewModel.activeSelection?.profileID == profile.id
            && viewModel.activeSelection?.modelID == model.id

        return HStack(spacing: 10) {
            Button {
                editingModelID = model.id
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(model.effectiveDisplayName)
                                .font(.system(.subheadline, design: model.displayName == nil ? .monospaced : .default).weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(model.isEnabled ? .primary : .secondary)
                                .lineLimit(1)

                            if isSelected {
                                Text("Active")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                            }
                        }

                        if model.displayName != nil {
                            Text(model.id)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }

                        ModelCapabilitiesInlineStrip(model: model)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Toggle("", isOn: Binding(
                get: { model.isEnabled },
                set: { newValue in
                    Task { await viewModel.setModelEnabled(model.id, enabled: newValue, in: profile.id) }
                }
            ))
            .labelsHidden()
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                Task { await viewModel.removeModel(model.id, from: profile.id) }
            } label: {
                Label("Remove", systemImage: "trash")
            }

            if !isSelected {
                Button {
                    Task { await viewModel.selectModel(model.id, in: profile.id) }
                } label: {
                    Label("Use", systemImage: "checkmark.circle")
                }
                .tint(.accentColor)
            }

            Button {
                Task { await viewModel.testConnection(for: profile, modelID: model.id) }
            } label: {
                Label("Test", systemImage: "bolt")
            }
            .tint(.blue)
        }
    }
}

// MARK: - Dedicated Provider Connection & Key Sheet

/// Focused modal sheet for editing a provider's Name, API Protocol, Base URL,
/// Keychain API Key, or deleting the provider — always 1 tap away from the Hero Card.
private struct ProviderConnectionSheet: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel
    let profileID: UUID
    let onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var displayName: String = ""
    @State private var baseURLString: String = ""
    @State private var hasLoadedFields = false
    @State private var apiKeyDraft: String = ""
    @State private var revealAPIKey = false
    @State private var showRemoveKeyConfirm = false
    @State private var showDeleteProviderConfirm = false
    @State private var actionTapTrigger: Int = 0

    private var profile: LLMProviderProfile? {
        viewModel.profiles.first(where: { $0.id == profileID })
    }

    private var hasKey: Bool {
        viewModel.apiKeyConfiguredByProfileID[profileID] == true
    }

    private var hasUnsavedText: Bool {
        guard let profile else { return false }
        return displayName != profile.displayName || baseURLString != profile.baseURLString
    }

    private func previewEndpointURL(for profile: LLMProviderProfile) -> String? {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = comps.host, !host.isEmpty,
              let url = comps.url else {
            return nil
        }
        let sampleModelID = profile.enabledModels.first?.id ?? profile.models.first?.id ?? "{model}"
        let resolved = LLMProviderProfile.resolvedChatEndpointURL(
            baseURL: url,
            protocolKind: profile.protocolKind,
            modelID: sampleModelID
        )
        return resolved.absoluteString.removingPercentEncoding ?? resolved.absoluteString
    }

    var body: some View {
        NavigationStack {
            Group {
                if let profile {
                    Form {
                        Section("Provider") {
                            HStack {
                                Text("Name")
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 12)
                                TextField("Display Name", text: $displayName)
                                    .multilineTextAlignment(.trailing)
                                    .textContentType(.nickname)
                                    .onSubmit {
                                        Task { await commitConnectionText(for: profile) }
                                    }
                            }

                            Picker(
                                "API Protocol",
                                selection: Binding(
                                    get: { profile.protocolKind },
                                    set: { newProtocol in
                                        Task {
                                            var updated = latestDraftProfile(from: profile)
                                            updated.protocolKind = newProtocol
                                            _ = await viewModel.saveProfile(updated)
                                        }
                                    }
                                )
                            ) {
                                ForEach(LLMProtocolKind.allCases, id: \.self) { kind in
                                    Text(verbatim: ProviderVisualStyle.protocolDisplayName(kind)).tag(kind)
                                }
                            }
                        }

                        Section {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Base URL")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                TextField("https://api.example.com/v1", text: $baseURLString)
                                    .font(.system(.callout, design: .monospaced))
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .keyboardType(.URL)
                                    .onSubmit {
                                        Task { await commitConnectionText(for: profile) }
                                    }
                            }
                            .padding(.vertical, 2)
                        } header: {
                            Text("Endpoint")
                        } footer: {
                            if let resolved = previewEndpointURL(for: profile) {
                                Text("POST \(resolved)")
                                    .font(.caption2.monospaced())
                            }
                        }

                        apiKeySection(profile)

                        Section {
                            Button(role: .destructive) {
                                showDeleteProviderConfirm = true
                            } label: {
                                HStack {
                                    Spacer()
                                    Text("Delete Provider")
                                    Spacer()
                                }
                            }
                        }
                    }
                    .listSectionSpacing(.compact)
                }
            }
            .navigationTitle("Connection & Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        Task {
                            if let profile, hasUnsavedText {
                                await commitConnectionText(for: profile)
                            }
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                if let profile, !hasLoadedFields {
                    loadFields(from: profile)
                }
            }
            .confirmationDialog("Remove API Key?", isPresented: $showRemoveKeyConfirm, titleVisibility: .visible) {
                Button("Remove from Keychain", role: .destructive) {
                    if let profile {
                        Task { await viewModel.deleteAPIKey(for: profile) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The stored key will be deleted from iOS Keychain.")
            }
            .confirmationDialog("Delete Provider?", isPresented: $showDeleteProviderConfirm, titleVisibility: .visible) {
                Button("Delete Provider", role: .destructive) {
                    Task {
                        await viewModel.deleteProfile(profileID)
                        dismiss()
                        onDeleted()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes this provider and all of its model configurations from MiniHarness.")
            }
            .sensoryFeedback(.impact(weight: .light), trigger: actionTapTrigger)
        }
    }

    private func apiKeySection(_ profile: LLMProviderProfile) -> some View {
        let canSaveKey = !apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return Section("API Key") {
            HStack(spacing: 8) {
                Group {
                    if revealAPIKey {
                        TextField(hasKey ? String(localized: "Paste new API key to replace…") : "sk-…", text: $apiKeyDraft)
                    } else {
                        SecureField(hasKey ? String(localized: "Paste new API key to replace…") : "sk-…", text: $apiKeyDraft)
                    }
                }
                .font(.system(.callout, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

                Button {
                    revealAPIKey.toggle()
                } label: {
                    Image(systemName: revealAPIKey ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            LiquidGlassGroupContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        let key = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !key.isEmpty else { return }
                        actionTapTrigger &+= 1
                        Task {
                            if hasUnsavedText {
                                await commitConnectionText(for: profile)
                            }
                            let latestProfile = viewModel.profiles.first(where: { $0.id == profileID }) ?? profile
                            if await viewModel.saveAPIKey(key, for: latestProfile) {
                                apiKeyDraft = ""
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(canSaveKey ? Color.accentColor : ChatTheme.tertiaryText)
                            Text(hasKey ? String(localized: "Update API Key") : String(localized: "Save API Key"))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(canSaveKey ? ChatTheme.primaryText : ChatTheme.tertiaryText)
                        }
                        .padding(.horizontal, 6)
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                    .disabled(!canSaveKey)

                    if hasKey {
                        Spacer()
                        Button(role: .destructive) {
                            showRemoveKeyConfirm = true
                        } label: {
                            Text("Remove")
                                .font(.system(size: 13.5, weight: .medium))
                                .padding(.horizontal, 6)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func loadFields(from profile: LLMProviderProfile) {
        displayName = profile.displayName
        baseURLString = profile.baseURLString
        hasLoadedFields = true
    }

    private func latestDraftProfile(from profile: LLMProviderProfile) -> LLMProviderProfile {
        var updated = profile
        if hasLoadedFields {
            updated.displayName = displayName
            updated.baseURLString = baseURLString
        }
        return updated
    }

    private func commitConnectionText(for profile: LLMProviderProfile) async {
        let updated = latestDraftProfile(from: profile)
        let saved = await viewModel.saveProfile(updated)
        if saved, let refreshed = viewModel.profiles.first(where: { $0.id == profileID }) {
            loadFields(from: refreshed)
        }
    }
}
