import MiniAgentCore
import SwiftUI

// MARK: - Shared Model Capabilities Strip

/// Compact, scannable inline summary of a model's core capabilities:
/// context length, vision support, and reasoning strength.
struct ModelCapabilitiesInlineStrip: View {
    let model: LLMModelConfig
    var showActiveReasoningLevel: Bool = true

    var body: some View {
        HStack(spacing: 6) {
            Text(ContextUsageSnapshot.formatPresetBadge(model.contextWindowTokens))
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color(.tertiarySystemFill), in: Capsule())
                .foregroundStyle(.secondary)

            if model.supportsVision {
                Image(systemName: "eye")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .accessibilityLabel("Vision")
            }

            if model.reasoning.isSupported {
                let isActive = model.reasoning.activeLevel != .off
                HStack(spacing: 3) {
                    Image(systemName: "brain")
                        .font(.system(size: 9.5, weight: .medium))
                    if showActiveReasoningLevel && isActive {
                        Text(verbatim: model.reasoning.activeLevel.nativeLabel)
                            .font(.caption2.weight(.medium))
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(
                    isActive ? Color.accentColor.opacity(0.14) : Color(.tertiarySystemFill),
                    in: Capsule()
                )
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .accessibilityLabel("Reasoning")
            }
        }
        .lineLimit(1)
    }
}

// MARK: - Model Configuration Editor

/// Capability-first per-model configuration view:
/// - Capabilities: Vision & Reasoning Strength (protocol wire format is auto-inferred; zero "Reasoning Protocol" or "Budget" jargon)
/// - Context & Output: 1-tap presets + direct numeric editing in one compact section
/// - Model: Model ID, optional Display Name, and Chat visibility toggle
/// - Advanced (collapsed): Custom Temperature and Reset to Defaults
/// - Liquid Glass Test Model action with inline verification feedback
struct ModelConfigEditorView: View {
    let profile: LLMProviderProfile
    let initialModel: LLMModelConfig
    let isActiveModel: Bool
    let onResetToCatalogDefaults: (() -> LLMModelConfig)?
    let onSave: (LLMModelConfig) async -> Void
    let onSelectAsActive: (() async -> Void)?
    let onTest: (() async -> (ok: Bool, message: String)?)?

    @State private var lastSavedModel: LLMModelConfig
    @State private var displayName: String
    @State private var contextWindowText: String
    @State private var maxOutputText: String
    @State private var supportsVision: Bool
    @State private var supportsReasoning: Bool
    @State private var supportedLevels: Set<ReasoningEffortLevel>
    @State private var activeReasoningLevel: ReasoningEffortLevel
    @State private var useCustomTemperature: Bool
    @State private var temperatureValue: Double
    @State private var isEnabled: Bool
    @State private var showAdvanced: Bool = false
    @State private var isTesting: Bool = false
    @State private var testResult: (ok: Bool, message: String)?
    @State private var isMarkedActive: Bool

    init(
        profile: LLMProviderProfile,
        model: LLMModelConfig,
        isActiveModel: Bool = false,
        onResetToCatalogDefaults: (() -> LLMModelConfig)? = nil,
        onSave: @escaping (LLMModelConfig) async -> Void,
        onSelectAsActive: (() async -> Void)? = nil,
        onTest: (() async -> (ok: Bool, message: String)?)? = nil
    ) {
        self.profile = profile
        self.initialModel = model
        self.isActiveModel = isActiveModel
        self.onResetToCatalogDefaults = onResetToCatalogDefaults
        self.onSave = onSave
        self.onSelectAsActive = onSelectAsActive
        self.onTest = onTest

        _lastSavedModel = State(initialValue: model)
        _displayName = State(initialValue: model.displayName ?? "")
        _contextWindowText = State(initialValue: String(model.contextWindowTokens))
        _maxOutputText = State(initialValue: String(model.maxOutputTokens))
        _supportsVision = State(initialValue: model.supportsVision)
        _supportsReasoning = State(initialValue: model.reasoning.isSupported)
        let initialSupported = !model.reasoning.isSupported
            ? Set([ReasoningEffortLevel.low, .medium, .high])
            : Set(model.reasoning.supportedLevels)
        _supportedLevels = State(initialValue: initialSupported)
        _activeReasoningLevel = State(initialValue: model.reasoning.activeLevel)
        _useCustomTemperature = State(initialValue: model.temperature != nil)
        _temperatureValue = State(initialValue: model.temperature ?? 0.7)
        _isEnabled = State(initialValue: model.isEnabled)
        _isMarkedActive = State(initialValue: isActiveModel)
    }

    // MARK: - Derived State

    private var orderedSupportedLevels: [ReasoningEffortLevel] {
        ModelReasoningConfig.normalizeLevels(Array(supportedLevels), isSupported: supportsReasoning)
    }

    private var selectableLevelsForPicker: [ReasoningEffortLevel] {
        guard supportsReasoning else { return [.off] }
        return [.off] + orderedSupportedLevels
    }

    private var resolvedContextWindow: Int {
        max(1_024, Int(contextWindowText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? lastSavedModel.contextWindowTokens)
    }

    private var resolvedMaxOutput: Int {
        max(64, Int(maxOutputText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? lastSavedModel.maxOutputTokens)
    }

    private var reasoningEnabledBinding: Binding<Bool> {
        Binding(
            get: { supportsReasoning },
            set: { enabled in
                withAnimation(.snappy(duration: 0.2)) {
                    supportsReasoning = enabled
                    if enabled {
                        if supportedLevels.isEmpty {
                            supportedLevels = [.low, .medium, .high]
                        }
                        if activeReasoningLevel == .off {
                            activeReasoningLevel = supportedLevels.contains(.medium)
                                ? .medium
                                : (orderedSupportedLevels.first ?? .medium)
                        }
                    } else {
                        activeReasoningLevel = .off
                    }
                }
                persistIfChanged()
            }
        )
    }

    private func buildConfig(isCustomized: Bool) -> LLMModelConfig {
        let reasoningConfig = ModelReasoningConfig(
            isSupported: supportsReasoning,
            supportedLevels: Array(supportedLevels),
            activeLevel: activeReasoningLevel
        )
        return LLMModelConfig(
            id: initialModel.id,
            displayName: displayName,
            contextWindowTokens: resolvedContextWindow,
            maxOutputTokens: resolvedMaxOutput,
            temperature: useCustomTemperature ? temperatureValue : nil,
            usesMaxCompletionTokens: lastSavedModel.usesMaxCompletionTokens,
            reasoning: reasoningConfig,
            supportsVision: supportsVision,
            isEnabled: isEnabled,
            source: initialModel.source,
            isCustomized: isCustomized
        )
    }

    private func hasFieldDiff(against reference: LLMModelConfig) -> Bool {
        let candidate = buildConfig(isCustomized: reference.isCustomized)
        return candidate.displayName != reference.displayName
            || candidate.contextWindowTokens != reference.contextWindowTokens
            || candidate.maxOutputTokens != reference.maxOutputTokens
            || candidate.temperature != reference.temperature
            || candidate.reasoning != reference.reasoning
            || candidate.supportsVision != reference.supportsVision
            || candidate.isEnabled != reference.isEnabled
    }

    // MARK: - Body

    var body: some View {
        Form {
            capabilitiesSection
            contextAndOutputSection
            modelIdentitySection
            advancedSection
            if onTest != nil {
                testSection
            }
        }
        .listSectionSpacing(.compact)
        .navigationTitle(displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? initialModel.id : displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let onSelectAsActive, !isMarkedActive {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Use") {
                        Task {
                            await persistNowIfChanged()
                            await onSelectAsActive()
                            isMarkedActive = true
                            isEnabled = true
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .onChange(of: supportsVision) { _, _ in persistIfChanged() }
        .onChange(of: isEnabled) { _, _ in persistIfChanged() }
        .onChange(of: activeReasoningLevel) { _, _ in persistIfChanged() }
        .onChange(of: useCustomTemperature) { _, _ in persistIfChanged() }
        .onDisappear {
            if hasFieldDiff(against: lastSavedModel) {
                let updated = buildConfig(isCustomized: true)
                lastSavedModel = updated
                Task { await onSave(updated) }
            }
        }
    }

    // MARK: - Sections

    private var capabilitiesSection: some View {
        Section("Capabilities") {
            Toggle(isOn: $supportsVision) {
                Label("Vision", systemImage: "eye")
            }

            Toggle(isOn: reasoningEnabledBinding) {
                Label("Reasoning", systemImage: "brain")
            }

            if supportsReasoning {
                Picker("Reasoning Strength", selection: $activeReasoningLevel) {
                    ForEach(selectableLevelsForPicker) { level in
                        Text(verbatim: level.nativeLabel).tag(level)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Selectable Levels")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(ReasoningEffortLevel.nonOffLevels) { level in
                                let isOn = supportedLevels.contains(level)
                                Button {
                                    toggleSupportedLevel(level)
                                } label: {
                                    Text(verbatim: level.nativeLabel)
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(
                                            isOn ? Color.accentColor : Color(.tertiarySystemFill),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(isOn ? Color.white : Color.primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var contextAndOutputSection: some View {
        Section("Context & Output") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Context Window")
                    Spacer()
                    TextField("128000", text: $contextWindowText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 120)
                        .onSubmit { persistIfChanged() }
                }

                presetChipsRow(
                    presets: LLMModelConfig.contextWindowPresets,
                    selectedValue: resolvedContextWindow
                ) { value in
                    contextWindowText = String(value)
                    persistIfChanged()
                }
            }
            .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Max Output")
                    Spacer()
                    TextField("8192", text: $maxOutputText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 120)
                        .onSubmit { persistIfChanged() }
                }

                presetChipsRow(
                    presets: LLMModelConfig.maxOutputPresets,
                    selectedValue: resolvedMaxOutput
                ) { value in
                    maxOutputText = String(value)
                    persistIfChanged()
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var modelIdentitySection: some View {
        Section("Model") {
            LabeledContent("Model ID") {
                Text(initialModel.id)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
            }

            HStack {
                Text("Display Name")
                Spacer(minLength: 12)
                TextField("Optional", text: $displayName)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(.secondary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { persistIfChanged() }
            }

            Toggle("Show in Chat", isOn: $isEnabled)
        }
    }

    private var advancedSection: some View {
        Section {
            DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                Toggle("Custom Temperature", isOn: $useCustomTemperature)
                if useCustomTemperature {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Temperature")
                            Spacer()
                            Text(String(format: "%.2f", temperatureValue))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $temperatureValue, in: 0.0...2.0, step: 0.05) { editing in
                            if !editing {
                                persistIfChanged()
                            }
                        }
                    }
                }

                if let onResetToCatalogDefaults {
                    Button(role: .destructive) {
                        let defaults = onResetToCatalogDefaults()
                        applyModelValues(defaults)
                        lastSavedModel = defaults
                        Task { await onSave(defaults) }
                    } label: {
                        Label("Reset to Defaults", systemImage: "arrow.counterclockwise")
                    }
                }
            }
        }
    }

    private var testSection: some View {
        let brandColor = ProviderVisualStyle.color(for: profile)
        return Section {
            LiquidGlassGroupContainer(spacing: 10) {
                Button {
                    guard let onTest else { return }
                    Task { await runModelTest(onTest) }
                } label: {
                    HStack(spacing: 7) {
                        if isTesting {
                            ProgressView()
                                .controlSize(.small)
                            Text("Testing \(initialModel.id)…")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Image(systemName: "bolt.horizontal.circle")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(brandColor)
                            Text("Test Model")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(ChatTheme.primaryText)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 8)
                }
                .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
                .disabled(isTesting)
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if let testResult {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: testResult.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(testResult.ok ? .green : .red)
                        .font(.footnote)
                        .padding(.top, 1)
                    Text(testResult.message)
                        .font(.footnote)
                        .foregroundStyle(testResult.ok ? Color.secondary : Color.red)
                }
            }
        }
    }

    // MARK: - Helpers

    private func presetChipsRow(
        presets: [Int],
        selectedValue: Int,
        onPick: @escaping (Int) -> Void
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(presets, id: \.self) { preset in
                    let isSelected = (preset == selectedValue)
                    Button {
                        onPick(preset)
                    } label: {
                        Text(ContextUsageSnapshot.formatPresetBadge(preset))
                            .font(.caption.weight(.medium).monospacedDigit())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                isSelected ? Color.accentColor : Color(.tertiarySystemFill),
                                in: Capsule()
                            )
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func persistIfChanged() {
        guard hasFieldDiff(against: lastSavedModel) else { return }
        let updated = buildConfig(isCustomized: true)
        lastSavedModel = updated
        Task { await onSave(updated) }
    }

    private func persistNowIfChanged() async {
        guard hasFieldDiff(against: lastSavedModel) else { return }
        let updated = buildConfig(isCustomized: true)
        lastSavedModel = updated
        await onSave(updated)
    }

    private func runModelTest(_ onTest: @escaping () async -> (ok: Bool, message: String)?) async {
        isTesting = true
        defer { isTesting = false }
        await persistNowIfChanged()
        testResult = await onTest()
    }

    private func applyModelValues(_ model: LLMModelConfig) {
        contextWindowText = String(model.contextWindowTokens)
        maxOutputText = String(model.maxOutputTokens)
        supportsVision = model.supportsVision
        supportsReasoning = model.reasoning.isSupported
        supportedLevels = !model.reasoning.isSupported
            ? Set([ReasoningEffortLevel.low, .medium, .high])
            : Set(model.reasoning.supportedLevels)
        activeReasoningLevel = model.reasoning.activeLevel
        useCustomTemperature = model.temperature != nil
        temperatureValue = model.temperature ?? 0.7
        isEnabled = model.isEnabled
    }

    private func toggleSupportedLevel(_ level: ReasoningEffortLevel) {
        if supportedLevels.contains(level) {
            if supportedLevels.count > 1 {
                supportedLevels.remove(level)
                if activeReasoningLevel == level {
                    activeReasoningLevel = .off
                }
                persistIfChanged()
            }
        } else {
            supportedLevels.insert(level)
            persistIfChanged()
        }
    }
}
