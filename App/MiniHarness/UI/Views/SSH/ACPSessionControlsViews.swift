import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit

// MARK: - ACP Session Config & Model Picker Sheet

struct ACPSessionConfigSheet: View {
    let agentDisplayName: String
    let externalState: ACPSessionState?
    let isExecuting: Bool
    let isMissingExternalAgent: Bool
    let availableExternalAgents: [ACPAgentProfile]
    let currentDriverID: AgentDriverID
    let onSelectConfigOption: (String, ACPConfigOptionValue) async -> Void
    let onReconnect: () async -> Void
    let onResetRemoteSession: () async -> Void
    let onSwitchDriver: ((AgentDriverID) async -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var searchText: String = ""
    @State private var updatingOptionID: String?
    @State private var isReconnecting: Bool = false
    @State private var isResetting: Bool = false

    private var connectionState: ACPConnectionState {
        externalState?.connectionState ?? .disconnected
    }

    private var modelOption: ACPSessionConfigOption? {
        externalState?.modelOption
    }

    private var totalModelChoices: Int {
        modelOption?.allSelectChoices.count ?? 0
    }

    private var nonModelOptions: [ACPSessionConfigOption] {
        guard let state = externalState else { return [] }
        let modelID = state.modelOption?.id
        return state.configOptions.filter { $0.id != modelID }
    }

    var body: some View {
        NavigationStack {
            List {
                agentStatusSection

                if let modelOption, case .select(let currentValue, let groups) = modelOption.kind {
                    modelSections(option: modelOption, currentValue: currentValue, groups: groups)
                }

                if !nonModelOptions.isEmpty {
                    additionalConfigSection
                }

                sessionActionsSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle(agentDisplayName)
            .navigationBarTitleDisplayMode(.inline)
            .modifier(ConditionalSearchableModifier(enabled: totalModelChoices > 10, text: $searchText))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Done")) {
                        dismiss()
                    }
                }
            }
        }
    }

    // MARK: - Status Section

    @ViewBuilder
    private var agentStatusSection: some View {
        Section {
            HStack(spacing: 10) {
                statusDot
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusTitle)
                        .font(.subheadline.weight(.medium))
                    if let subtitle = statusSubtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                Spacer(minLength: 8)
                if connectionState.isConnecting || isReconnecting {
                    ProgressView()
                        .controlSize(.small)
                } else if !connectionState.isConnected {
                    Button(String(localized: "Connect")) {
                        Task {
                            isReconnecting = true
                            await onReconnect()
                            isReconnecting = false
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .disabled(isExecuting)
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text(String(localized: "ACP Connection"))
        }
    }

    @ViewBuilder
    private var statusDot: some View {
        switch connectionState {
        case .connected:
            Circle().fill(Color.green).frame(width: 8, height: 8)
        case .connecting:
            Circle().fill(Color.blue).frame(width: 8, height: 8)
        case .failed:
            Circle().fill(Color.red).frame(width: 8, height: 8)
        case .disconnected:
            Circle().fill(Color.secondary.opacity(0.45)).frame(width: 8, height: 8)
        }
    }

    private var statusTitle: String {
        switch connectionState {
        case .connected:
            if let name = externalState?.agentName, !name.isEmpty {
                if let version = externalState?.agentVersion, !version.isEmpty {
                    return "\(name) \(version)"
                }
                return name
            }
            return String(localized: "Connected")
        case .connecting:
            return String(localized: "Connecting to ACP agent…")
        case .disconnected:
            return String(localized: "Not connected")
        case .failed:
            return String(localized: "Connection failed")
        }
    }

    private var statusSubtitle: String? {
        switch connectionState {
        case .failed(let message):
            return message
        case .connected:
            if modelOption == nil && nonModelOptions.isEmpty {
                return String(localized: "This ACP agent did not advertise configurable models or options.")
            }
            return nil
        case .connecting:
            return String(localized: "Fetching available models, modes, and commands…")
        case .disconnected:
            return String(localized: "Connect to load models and session options from the remote agent.")
        }
    }

    // MARK: - Model Selection Sections

    @ViewBuilder
    private func modelSections(
        option: ACPSessionConfigOption,
        currentValue: String,
        groups: [ACPConfigSelectGroup]
    ) -> some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filteredGroups: [ACPConfigSelectGroup] = groups.compactMap { group in
            let choices = query.isEmpty
                ? group.options
                : group.options.filter { choice in
                    choice.name.lowercased().contains(query)
                        || choice.value.lowercased().contains(query)
                        || (choice.description?.lowercased().contains(query) ?? false)
                }
            guard !choices.isEmpty else { return nil }
            return ACPConfigSelectGroup(id: group.id, name: group.name, options: choices)
        }

        if filteredGroups.isEmpty {
            Section(option.name) {
                Text(String(localized: "No matching models"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else {
            ForEach(filteredGroups) { group in
                Section {
                    ForEach(group.options) { choice in
                        let isSelected = (choice.value == currentValue)
                        Button {
                            guard !isSelected, !isExecuting else { return }
                            Task {
                                updatingOptionID = option.id
                                await onSelectConfigOption(option.id, .string(choice.value))
                                updatingOptionID = nil
                            }
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(choice.name)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    if let desc = choice.description, !desc.isEmpty {
                                        Text(desc)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    } else if choice.value != choice.name {
                                        Text(choice.value)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 8)
                                if updatingOptionID == option.id && !isSelected {
                                    ProgressView().controlSize(.mini)
                                } else if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isExecuting || updatingOptionID != nil)
                    }
                } header: {
                    Text(group.name ?? option.name)
                }
            }
        }
    }

    // MARK: - Mode, Thought Level & Custom Options

    private var additionalConfigSection: some View {
        Section(String(localized: "Session Options")) {
            ForEach(nonModelOptions) { option in
                switch option.kind {
                case .select(let currentValue, let groups):
                    let flatChoices = groups.flatMap(\.options)
                    Menu {
                        ForEach(groups) { group in
                            if let groupName = group.name, !groupName.isEmpty, groups.count > 1 {
                                Section(groupName) {
                                    ForEach(group.options) { choice in
                                        selectChoiceMenuButton(option: option, choice: choice, isSelected: choice.value == currentValue)
                                    }
                                }
                            } else {
                                ForEach(group.options) { choice in
                                    selectChoiceMenuButton(option: option, choice: choice, isSelected: choice.value == currentValue)
                                }
                            }
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.name)
                                    .foregroundStyle(.primary)
                                if let desc = option.description, !desc.isEmpty {
                                    Text(desc)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 8)
                            if updatingOptionID == option.id {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(flatChoices.first(where: { $0.value == currentValue })?.name ?? currentValue)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .disabled(isExecuting || updatingOptionID != nil)

                case .boolean(let currentValue):
                    Toggle(isOn: Binding(
                        get: { currentValue },
                        set: { newValue in
                            guard !isExecuting else { return }
                            Task {
                                updatingOptionID = option.id
                                await onSelectConfigOption(option.id, .bool(newValue))
                                updatingOptionID = nil
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.name)
                            if let desc = option.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                    .disabled(isExecuting || updatingOptionID != nil)
                }
            }
        }
    }

    @ViewBuilder
    private func selectChoiceMenuButton(
        option: ACPSessionConfigOption,
        choice: ACPConfigSelectChoice,
        isSelected: Bool
    ) -> some View {
        Button {
            guard !isSelected else { return }
            Task {
                updatingOptionID = option.id
                await onSelectConfigOption(option.id, .string(choice.value))
                updatingOptionID = nil
            }
        } label: {
            if isSelected {
                Label(choice.name, systemImage: "checkmark")
            } else {
                Text(choice.name)
            }
        }
    }

    // MARK: - Session Actions

    private var sessionActionsSection: some View {
        Section(String(localized: "Remote Session")) {
            Button {
                Task {
                    isReconnecting = true
                    await onReconnect()
                    isReconnecting = false
                }
            } label: {
                HStack {
                    Label(String(localized: "Reconnect ACP Session"), systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if isReconnecting {
                        ProgressView().controlSize(.mini)
                    }
                }
            }
            .disabled(isExecuting || isReconnecting || isResetting || isMissingExternalAgent)

            Button {
                Task {
                    isResetting = true
                    await onResetRemoteSession()
                    isResetting = false
                }
            } label: {
                HStack {
                    Label(String(localized: "Start New Remote Session"), systemImage: "arrow.counterclockwise")
                    Spacer()
                    if isResetting {
                        ProgressView().controlSize(.mini)
                    }
                }
            }
            .disabled(isExecuting || isReconnecting || isResetting || isMissingExternalAgent)

            if let onSwitchDriver {
                Menu {
                    Button {
                        Task {
                            await onSwitchDriver(.builtIn)
                            dismiss()
                        }
                    } label: {
                        if currentDriverID == .builtIn {
                            Label(String(localized: "Built-in Agent"), systemImage: "checkmark")
                        } else {
                            Text(String(localized: "Built-in Agent"))
                        }
                    }
                    ForEach(availableExternalAgents) { profile in
                        Button {
                            Task {
                                await onSwitchDriver(profile.driverID)
                                dismiss()
                            }
                        } label: {
                            if currentDriverID == profile.driverID {
                                Label(profile.displayName, systemImage: "checkmark")
                            } else {
                                Text(profile.displayName)
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label(String(localized: "Switch Agent Driver"), systemImage: "cpu")
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .disabled(isExecuting)
            }
        }
    }
}

private struct ConditionalSearchableModifier: ViewModifier {
    let enabled: Bool
    @Binding var text: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $text, prompt: String(localized: "Filter models"))
        } else {
            content
        }
    }
}

// MARK: - ACP Context & Session Inspector Sheet

struct ACPSessionInspectorSheet: View {
    let agentDisplayName: String
    let workingDirectory: String
    let externalState: ACPSessionState?
    let cacheMetrics: SessionCacheMetrics
    let isExecuting: Bool
    let onRunSlashCommand: (ACPAvailableCommand) -> Void
    let onReconnect: () async -> Void
    let onResetRemoteSession: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var copiedSessionID = false
    @State private var isReconnecting = false
    @State private var isResetting = false

    private var contextUsage: ACPContextUsage? {
        externalState?.contextUsage
    }

    private var connectionState: ACPConnectionState {
        externalState?.connectionState ?? .disconnected
    }

    private var occupancyTint: Color {
        guard let usage = contextUsage else { return .secondary }
        if usage.usageRatio >= 0.85 { return .red }
        if usage.usageRatio >= 0.60 { return .orange }
        return .accentColor
    }

    private var hasTokenTelemetry: Bool {
        cacheMetrics.totalInputTokens > 0 || cacheMetrics.totalOutputTokens > 0
    }

    private var cacheHitRate: Double? {
        guard cacheMetrics.totalInputTokens > 0, cacheMetrics.totalCachedInputTokens > 0 else { return nil }
        return min(1.0, max(0.0, Double(cacheMetrics.totalCachedInputTokens) / Double(cacheMetrics.totalInputTokens)))
    }

    private var orderedCommands: [ACPAvailableCommand] {
        guard let commands = externalState?.availableCommands, !commands.isEmpty else { return [] }
        return commands.sorted { lhs, rhs in
            let lhsCompact = lhs.name.lowercased() == "compact"
            let rhsCompact = rhs.name.lowercased() == "compact"
            if lhsCompact != rhsCompact { return lhsCompact }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            List {
                contextWindowSection

                if hasTokenTelemetry {
                    tokenUsageSection
                }

                if !orderedCommands.isEmpty {
                    commandsSection
                }

                remoteSessionSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle(String(localized: "ACP Context & Session"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Done")) {
                        dismiss()
                    }
                }
            }
        }
    }

    // MARK: - Context Window

    private var contextWindowSection: some View {
        Section(String(localized: "Context Window")) {
            if let usage = contextUsage, usage.windowTokens > 0 {
                HStack(spacing: 16) {
                    ZStack {
                        Circle()
                            .stroke(Color.secondary.opacity(0.18), lineWidth: 6)
                        Circle()
                            .trim(from: 0, to: max(usage.usedTokens > 0 ? 0.03 : 0, usage.usageRatio))
                            .stroke(
                                occupancyTint,
                                style: StrokeStyle(lineWidth: 6, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                        Text(usage.percent, format: .percent)
                            .font(.system(size: 14, weight: .bold, design: .rounded).monospacedDigit())
                    }
                    .frame(width: 58, height: 58)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(ContextUsageSnapshot.formatCompactTokens(usage.usedTokens)) / \(ContextUsageSnapshot.formatCompactTokens(usage.windowTokens)) tokens")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                        Text("\(ContextUsageSnapshot.formatCompactTokens(usage.remainingTokens)) tokens remaining")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let costText = formattedCost(amount: usage.costAmount, currency: usage.costCurrency) {
                            Text(String(localized: "Session cost: \(costText)"))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(.vertical, 4)
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "gauge.with.dots.needle.0percent")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(String(localized: "Context occupancy unavailable"))
                            .font(.subheadline.weight(.medium))
                        Text(
                            connectionState.isConnecting
                                ? String(localized: "Connecting to remote ACP agent…")
                                : String(localized: "This ACP agent has not reported context window usage via usage_update yet.")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            if let modelName = externalState?.activeModelDisplayName {
                LabeledContent(String(localized: "Active Model")) {
                    Text(modelName)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if let modeName = externalState?.modeOption?.currentDisplayValue {
                LabeledContent(String(localized: "Mode")) {
                    Text(modeName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LabeledContent(String(localized: "Agent")) {
                Text(agentVersionLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Token Usage

    private var tokenUsageSection: some View {
        Section(String(localized: "Turn Token Usage")) {
            LabeledContent(String(localized: "Total Input Tokens")) {
                Text(ContextUsageSnapshot.formatCompactTokens(cacheMetrics.totalInputTokens))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if cacheMetrics.totalCachedInputTokens > 0 {
                LabeledContent(String(localized: "Cached Read Tokens")) {
                    if let hitRate = cacheHitRate {
                        Text("\(ContextUsageSnapshot.formatCompactTokens(cacheMetrics.totalCachedInputTokens)) (\(hitRate.formatted(.percent.precision(.fractionLength(0)))))")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(ContextUsageSnapshot.formatCompactTokens(cacheMetrics.totalCachedInputTokens))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            LabeledContent(String(localized: "Total Output Tokens")) {
                Text(ContextUsageSnapshot.formatCompactTokens(cacheMetrics.totalOutputTokens))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Slash Commands

    private var commandsSection: some View {
        Section {
            ForEach(orderedCommands) { command in
                Button {
                    dismiss()
                    onRunSlashCommand(command)
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: "/\(command.name)")
                                    .font(.subheadline.weight(.semibold).monospaced())
                                    .foregroundStyle(.primary)
                                if let hint = command.inputHint, !hint.isEmpty {
                                    Text(hint)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }
                            if !command.description.isEmpty {
                                Text(command.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 6)
                        Image(systemName: command.inputHint == nil ? "play.circle" : "text.insert")
                            .font(.subheadline)
                            .foregroundStyle(Color.accentColor)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isExecuting)
            }
        } header: {
            Text(String(localized: "Agent Commands"))
        }
    }

    // MARK: - Remote Session Details

    private var remoteSessionSection: some View {
        Section(String(localized: "Remote Session")) {
            LabeledContent(String(localized: "Working Directory")) {
                Text(workingDirectory)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let remoteID = externalState?.remoteSessionID, !remoteID.isEmpty {
                Button {
                    UIPasteboard.general.string = remoteID
                    copiedSessionID = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedSessionID = false
                    }
                } label: {
                    LabeledContent(String(localized: "Remote Session ID")) {
                        HStack(spacing: 5) {
                            Text(copiedSessionID ? String(localized: "Copied") : remoteID)
                                .font(.caption.monospaced())
                                .foregroundStyle(copiedSessionID ? .green : .secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: copiedSessionID ? "checkmark" : "doc.on.doc")
                                .font(.caption2)
                                .foregroundStyle(copiedSessionID ? .green : .secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
            }

            LabeledContent(String(localized: "Session Resume")) {
                Text((externalState?.supportsLoadSession ?? false) ? String(localized: "Supported") : String(localized: "Not advertised"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                Task {
                    isReconnecting = true
                    await onReconnect()
                    isReconnecting = false
                }
            } label: {
                HStack {
                    Label(String(localized: "Reconnect ACP Session"), systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if isReconnecting {
                        ProgressView().controlSize(.mini)
                    }
                }
            }
            .disabled(isExecuting || isReconnecting || isResetting)

            Button {
                Task {
                    isResetting = true
                    await onResetRemoteSession()
                    isResetting = false
                }
            } label: {
                HStack {
                    Label(String(localized: "Start New Remote Session"), systemImage: "arrow.counterclockwise")
                    Spacer()
                    if isResetting {
                        ProgressView().controlSize(.mini)
                    }
                }
            }
            .disabled(isExecuting || isReconnecting || isResetting)
        }
    }

    private var agentVersionLabel: String {
        if let name = externalState?.agentName, !name.isEmpty {
            if let version = externalState?.agentVersion, !version.isEmpty {
                return "\(name) (\(version))"
            }
            return name
        }
        return agentDisplayName
    }

    private func formattedCost(amount: Double?, currency: String?) -> String? {
        guard let amount, amount >= 0 else { return nil }
        let code = currency?.uppercased() ?? "USD"
        if code == "USD" {
            return String(format: "$%.4f", amount)
        }
        return String(format: "%.4f %@", amount, code)
    }
}

// MARK: - ACP Slash Command Suggestion Strip

struct ACPSlashCommandSuggestionStrip: View {
    let commands: [ACPAvailableCommand]
    let onSelect: (ACPAvailableCommand) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(commands.prefix(12)) { command in
                    Button {
                        onSelect(command)
                    } label: {
                        HStack(spacing: 5) {
                            Text(verbatim: "/\(command.name)")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(ChatTheme.primaryText)
                            if !command.description.isEmpty {
                                Text(command.description)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(ChatTheme.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: 260, alignment: .leading)
                        .background(ChatTheme.composerControlFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)
        }
    }
}
