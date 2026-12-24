import MiniAgentCore
import SwiftUI

/// Settings page configuring subagent concurrency cap and optional per-role model routing overrides.
struct SubagentSettingsView: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel
    @State private var pickingRole: SubagentRole?

    var body: some View {
        List {
            Section {
                Stepper(
                    value: Binding(
                        get: { viewModel.subagentSettings.maxConcurrentSubagents },
                        set: { newValue in
                            Task {
                                await viewModel.updateMaxConcurrentSubagents(newValue)
                            }
                        }
                    ),
                    in: SubagentCoordinatorConfiguration.minConcurrentSubagents...SubagentCoordinatorConfiguration.maxConcurrentSubagentsCeiling
                ) {
                    HStack {
                        Text("Max Concurrent Subagents")
                        Spacer()
                        Text("\(viewModel.subagentSettings.maxConcurrentSubagents)")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Concurrency")
            }

            Section {
                ForEach(SubagentRole.allCases) { role in
                    Button {
                        pickingRole = role
                    } label: {
                        roleRow(for: role)
                    }
                    .buttonStyle(.plain)
                }

                if !viewModel.subagentSettings.modelOverrides.isEmpty {
                    Button(role: .destructive) {
                        Task {
                            await viewModel.resetAllSubagentModelOverrides()
                        }
                    } label: {
                        Text("Reset All Roles to Inherit Active Model")
                    }
                }
            } header: {
                Text("Role Model Routing")
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .navigationTitle("Subagents")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $pickingRole) { role in
            SubagentRoleModelPickerSheet(
                role: role,
                profiles: viewModel.profiles,
                apiKeyConfiguredByProfileID: viewModel.apiKeyConfiguredByProfileID,
                currentSelection: viewModel.subagentSettings.modelOverride(for: role),
                onSelect: { selection in
                    Task {
                        await viewModel.updateSubagentModelOverride(selection, for: role)
                    }
                }
            )
            .presentationDetents([.medium, .large])
        }
        .task {
            await viewModel.reloadSubagentSettings()
        }
    }

    private func roleRow(for role: SubagentRole) -> some View {
        let boundLabel = resolvedModelLabel(for: role)
        return HStack(spacing: 12) {
            LiquidGlassProviderBadge(
                systemName: roleIcon(role),
                color: roleTint(role),
                size: 34
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(roleDisplayName(role))
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(role.isReadOnly ? String(localized: "Read-only") : String(localized: "Read & Write"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(role.isReadOnly ? Color.blue : Color.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (role.isReadOnly ? Color.blue : Color.orange).opacity(0.12),
                            in: Capsule()
                        )
                }
                Text(roleSubtitle(role))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(boundLabel)
                    .font(.caption.monospaced())
                    .foregroundStyle(viewModel.subagentSettings.modelOverride(for: role) == nil ? Color.secondary : Color.accentColor)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func resolvedModelLabel(for role: SubagentRole) -> String {
        guard let selection = viewModel.subagentSettings.modelOverride(for: role) else {
            return String(localized: "Inherit Active Model")
        }
        if let profile = viewModel.profiles.first(where: { $0.id == selection.profileID }),
           let model = profile.models.first(where: { $0.id == selection.modelID }) {
            let hasKey = viewModel.apiKeyConfiguredByProfileID[profile.id] ?? false
            let base = "\(profile.displayName) · \(model.effectiveDisplayName)"
            return hasKey ? base : "\(base) (\(String(localized: "No API Key")))"
        }
        return String(localized: "Inherit Active Model")
    }

    private func roleIcon(_ role: SubagentRole) -> String {
        switch role {
        case .explore: return "magnifyingglass"
        case .general: return "gearshape.2"
        case .plan: return "list.bullet.clipboard"
        }
    }

    private func roleTint(_ role: SubagentRole) -> Color {
        switch role {
        case .explore: return .blue
        case .general: return .orange
        case .plan: return .purple
        }
    }

    private func roleDisplayName(_ role: SubagentRole) -> String {
        switch role {
        case .explore: return String(localized: "Explore")
        case .general: return String(localized: "General")
        case .plan: return String(localized: "Plan")
        }
    }

    private func roleSubtitle(_ role: SubagentRole) -> String {
        switch role {
        case .explore:
            return String(localized: "Fast codebase search, file reading, and log investigation.")
        case .general:
            return String(localized: "Full file editing, shell execution, and MCP verification tasks.")
        case .plan:
            return String(localized: "Architecture analysis and step-by-step implementation planning.")
        }
    }
}

private struct SubagentRoleModelPickerSheet: View {
    let role: SubagentRole
    let profiles: [LLMProviderProfile]
    let apiKeyConfiguredByProfileID: [UUID: Bool]
    let currentSelection: ActiveModelSelection?
    let onSelect: (ActiveModelSelection?) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        onSelect(nil)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Inherit Active Model")
                                    .foregroundStyle(.primary)
                                Text("Always uses the parent session's currently selected model.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if currentSelection == nil {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }

                ForEach(profiles) { profile in
                    let hasKey = apiKeyConfiguredByProfileID[profile.id] ?? false
                    if !profile.models.isEmpty {
                        Section {
                            ForEach(profile.models) { model in
                                let candidate = ActiveModelSelection(profileID: profile.id, modelID: model.id)
                                Button {
                                    onSelect(candidate)
                                    dismiss()
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(model.effectiveDisplayName)
                                                .foregroundStyle(hasKey ? .primary : .secondary)
                                            Text(model.id)
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if currentSelection == candidate {
                                            Image(systemName: "checkmark")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                }
                                .disabled(!hasKey)
                            }
                        } header: {
                            HStack {
                                Text(profile.displayName)
                                if !hasKey {
                                    Text("· API Key Required")
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(role.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
