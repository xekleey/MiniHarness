import MiniAgentCore
import SwiftUI

/// Single-page unified Add Provider sheet:
/// - Floating Liquid Glass quick-fill template strip
/// - Clean Endpoint & API Key inputs with live POST URL preview
/// - Liquid Glass Fetch Models action bar, manual ID pill, search filter, and selectable model rows
struct AddProviderSheet: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTemplate: ProviderQuickFillTemplate = .custom
    @State private var draftProfileID = UUID()
    @State private var displayName: String = ""
    @State private var protocolKind: LLMProtocolKind = .openAIChatCompletions
    @State private var baseURLString: String = ""
    @State private var apiKeyInput: String = ""
    @State private var revealAPIKey: Bool = false
    @State private var setActive: Bool = true

    @State private var draftModels: [LLMModelConfig] = []
    @State private var customModelDraft: String = ""
    @State private var modelSearchText: String = ""
    @State private var isFetchingModels: Bool = false
    @State private var fetchErrorMessage: String?
    @State private var isSaving: Bool = false
    @State private var validationError: String?
    @State private var fetchTapTrigger: Int = 0

    private var parsedBaseURL: URL? {
        let trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        return comps.url
    }

    private var previewEndpointURL: String? {
        guard let url = parsedBaseURL else { return nil }
        let resolved = LLMProviderProfile.resolvedChatEndpointURL(baseURL: url, protocolKind: protocolKind)
        return resolved.absoluteString.removingPercentEncoding ?? resolved.absoluteString
    }

    private var effectiveDisplayName: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return parsedBaseURL?.host ?? ""
    }

    private var enabledDraftModels: [LLMModelConfig] {
        draftModels.filter(\.isEnabled)
    }

    private var filteredDraftModels: [LLMModelConfig] {
        let q = modelSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = draftModels.filter { model in
            guard !q.isEmpty else { return true }
            return model.id.localizedCaseInsensitiveContains(q)
                || model.effectiveDisplayName.localizedCaseInsensitiveContains(q)
        }
        return matches.sorted { lhs, rhs in
            if lhs.isEnabled != rhs.isEnabled {
                return lhs.isEnabled && !rhs.isEnabled
            }
            return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
        }
    }

    private var canFetchLiveModels: Bool {
        parsedBaseURL != nil
            && !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isFetchingModels
    }

    private var canAddInlineCustomModel: Bool {
        !customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if let validationError {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text(validationError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }

                templateStripSection
                providerIdentitySection
                endpointSection
                modelsActionBarSection
                modelsListSection

                if !enabledDraftModels.isEmpty {
                    Section {
                        Toggle("Activate Immediately", isOn: $setActive)
                    }
                }
            }
            .listSectionSpacing(.compact)
            .navigationTitle("Add Provider")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await saveProvider() }
                    } label: {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Add")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isSaving || parsedBaseURL == nil)
                }
            }
            .sensoryFeedback(.impact(weight: .light), trigger: fetchTapTrigger)
        }
    }

    // MARK: - Floating Liquid Glass Template Strip

    private var templateStripSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                LiquidGlassGroupContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(ProviderQuickFillTemplate.allCases) { template in
                            let isSelected = (template == selectedTemplate)
                            let tint = ProviderVisualStyle.color(for: template)

                            Button {
                                withAnimation(.snappy(duration: 0.22)) {
                                    applyTemplate(template)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: ProviderVisualStyle.iconName(for: template))
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(isSelected ? .white : tint)
                                    Text(template.localizedName)
                                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? .white : ChatTheme.primaryText)
                                }
                                .padding(.horizontal, 13)
                                .frame(height: 34)
                                .modifier(LiquidGlassCapsuleButtonModifier(tint: isSelected ? tint : nil))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 6)
                }
            }
            .scrollClipDisabled()
            .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
    }

    // MARK: - Provider & Endpoint

    private var providerIdentitySection: some View {
        Section("Provider") {
            HStack {
                Text("Name")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                TextField(parsedBaseURL?.host ?? String(localized: "Optional"), text: $displayName)
                    .multilineTextAlignment(.trailing)
                    .textContentType(.nickname)
            }

            Picker("API Protocol", selection: $protocolKind) {
                ForEach(LLMProtocolKind.allCases, id: \.self) { kind in
                    Text(verbatim: ProviderVisualStyle.protocolDisplayName(kind)).tag(kind)
                }
            }
        }
    }

    private var endpointSection: some View {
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
            }
            .padding(.vertical, 2)

            HStack(spacing: 8) {
                Group {
                    if revealAPIKey {
                        TextField("sk-…", text: $apiKeyInput)
                    } else {
                        SecureField("sk-…", text: $apiKeyInput)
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
        } header: {
            Text("Endpoint & API Key")
        } footer: {
            if let resolved = previewEndpointURL {
                Text("POST \(resolved)")
                    .font(.caption2.monospaced())
            }
        }
    }

    // MARK: - Liquid Glass Fetch Models Action Bar

    private var modelsActionBarSection: some View {
        Section {
            LiquidGlassGroupContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        fetchTapTrigger &+= 1
                        Task { await fetchLiveModels() }
                    } label: {
                        HStack(spacing: 8) {
                            if isFetchingModels {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Fetching models…")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(canFetchLiveModels ? Color.accentColor : ChatTheme.tertiaryText)
                                Text("Fetch Models from API")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(canFetchLiveModels ? ChatTheme.primaryText : ChatTheme.tertiaryText)
                            }

                            if !draftModels.isEmpty {
                                Text("\(enabledDraftModels.count)/\(draftModels.count)")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 12)
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
                    .disabled(!canFetchLiveModels)

                    if draftModels.count > 1 {
                        Menu {
                            Button {
                                setBulkDraftEnabled(true, chatOnly: true)
                            } label: {
                                Label("Enable Chat Models", systemImage: "checkmark.circle")
                            }

                            if !enabledDraftModels.isEmpty {
                                Button(role: .destructive) {
                                    setBulkDraftEnabled(false, chatOnly: false)
                                } label: {
                                    Label("Clear Selection", systemImage: "xmark.circle")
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
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } header: {
            Text("Models")
        }
    }

    private var modelsListSection: some View {
        Section {
            if let fetchErrorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.top, 2)
                    Text(fetchErrorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            HStack(spacing: 10) {
                TextField("Add model ID manually…", text: $customModelDraft)
                    .font(.system(.callout, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { addInlineCustomModel() }

                Button {
                    addInlineCustomModel()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(canAddInlineCustomModel ? .white : ChatTheme.tertiaryText)
                        .frame(width: 30, height: 30)
                        .modifier(
                            LiquidGlassCircleButtonModifier(
                                tint: canAddInlineCustomModel ? Color.accentColor : nil
                            )
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canAddInlineCustomModel)
                .accessibilityLabel("Add")
            }

            if draftModels.count > 6 {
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

            let visibleDraftModels = Array(filteredDraftModels.prefix(80))
            ForEach(visibleDraftModels) { model in
                Button {
                    toggleDraftModelEnabled(model.id)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: model.isEnabled ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 18))
                            .foregroundStyle(model.isEnabled ? Color.accentColor : Color.secondary.opacity(0.6))

                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.effectiveDisplayName)
                                .font(.system(.subheadline, design: model.displayName == nil ? .monospaced : .default).weight(model.isEnabled ? .medium : .regular))
                                .foregroundStyle(model.isEnabled ? .primary : .secondary)
                                .lineLimit(1)

                            ModelCapabilitiesInlineStrip(
                                model: model,
                                showActiveReasoningLevel: false
                            )
                        }

                        Spacer()
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if filteredDraftModels.count > visibleDraftModels.count {
                Text("Showing first \(visibleDraftModels.count) of \(filteredDraftModels.count) matches. Refine filter to narrow down.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Actions

    private func applyTemplate(_ template: ProviderQuickFillTemplate) {
        selectedTemplate = template
        displayName = template.defaultDisplayName
        protocolKind = template.defaultProtocolKind
        baseURLString = template.defaultBaseURL
        draftModels = []
        modelSearchText = ""
        fetchErrorMessage = nil
        validationError = nil
    }

    private func toggleDraftModelEnabled(_ modelID: String) {
        guard let idx = draftModels.firstIndex(where: { $0.id == modelID }) else { return }
        draftModels[idx].isEnabled.toggle()
    }

    private func setBulkDraftEnabled(_ enabled: Bool, chatOnly: Bool) {
        let catalog = viewModel.modelCatalog
        for idx in draftModels.indices {
            if enabled && chatOnly && catalog.isLikelyNonChatModel(draftModels[idx].id) {
                continue
            }
            draftModels[idx].isEnabled = enabled
        }
    }

    private func addInlineCustomModel() {
        let trimmed = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = draftModels.firstIndex(where: { $0.id == trimmed }) {
            draftModels[idx].isEnabled = true
        } else {
            let config = viewModel.modelCatalog.makeDefaultConfig(
                id: trimmed,
                protocolKind: protocolKind,
                discovered: nil,
                isEnabled: true,
                source: .custom
            )
            draftModels.insert(config, at: 0)
        }
        customModelDraft = ""
    }

    private func fetchLiveModels() async {
        fetchErrorMessage = nil
        isFetchingModels = true
        defer { isFetchingModels = false }

        do {
            let fetched = try await viewModel.fetchModelsPreview(
                baseURLString: baseURLString,
                protocolKind: protocolKind,
                apiKey: apiKeyInput
            )
            let catalog = viewModel.modelCatalog
            let existingByID = Dictionary(uniqueKeysWithValues: draftModels.map { ($0.id, $0) })
            let chatCount = fetched.reduce(into: 0) { count, item in
                if !catalog.isLikelyNonChatModel(item.id) {
                    count += 1
                }
            }
            let autoEnableChat = draftModels.filter(\.isEnabled).isEmpty
                && chatCount <= LLMProfileStore.defaultAutoEnableChatModelThreshold

            var merged: [LLMModelConfig] = draftModels.filter { $0.source == .custom }
            var seenIDs = Set(merged.map(\.id))

            for item in fetched where seenIDs.insert(item.id).inserted {
                let isEnabled: Bool
                if let existing = existingByID[item.id] {
                    isEnabled = existing.isEnabled
                } else {
                    isEnabled = autoEnableChat && !catalog.isLikelyNonChatModel(item.id)
                }
                let config = catalog.makeDefaultConfig(
                    id: item.id,
                    protocolKind: protocolKind,
                    discovered: item,
                    isEnabled: isEnabled,
                    source: .discovered
                )
                merged.append(config)
            }
            draftModels = merged
        } catch {
            fetchErrorMessage = error.localizedDescription
        }
    }

    private func saveProvider() async {
        let pendingCustom = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        var finalModels = draftModels
        if !pendingCustom.isEmpty, !finalModels.contains(where: { $0.id == pendingCustom }) {
            let config = viewModel.modelCatalog.makeDefaultConfig(
                id: pendingCustom,
                protocolKind: protocolKind,
                discovered: nil,
                isEnabled: true,
                source: .custom
            )
            finalModels.insert(config, at: 0)
        }

        let profile = LLMProviderProfile(
            id: draftProfileID,
            displayName: effectiveDisplayName,
            protocolKind: protocolKind,
            baseURLString: baseURLString,
            models: finalModels
        )

        do {
            _ = try profile.validateConnection()
        } catch {
            validationError = error.localizedDescription
            return
        }

        isSaving = true
        defer { isSaving = false }

        let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = await viewModel.saveProfile(
            profile,
            preferredActiveModelID: profile.enabledModels.first?.id,
            setActive: setActive,
            inlineAPIKey: trimmedKey.isEmpty ? nil : trimmedKey
        )
        guard saved else {
            validationError = viewModel.errorMessage
            return
        }
        dismiss()
    }
}
