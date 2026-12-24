import MiniAgentCore
import SwiftUI

/// Pure quick model switcher sheet presented from the Chat composer model capsule.
/// Lists only enabled models across providers; all per-model configuration lives in Providers & Models.
struct ModelPickerSheet: View {
    let profiles: [LLMProviderProfile]
    let activeSelection: ActiveModelSelection?
    let hasKeyByProfileID: [UUID: Bool]
    let onSelectModel: (UUID, String) async -> Void
    let onOpenManageProviders: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var searchText: String = ""

    private var query: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredProfiles: [(profile: LLMProviderProfile, models: [LLMModelConfig])] {
        profiles.compactMap { profile in
            let models = profile.enabledModels.filter { model in
                guard !query.isEmpty else { return true }
                return model.id.localizedCaseInsensitiveContains(query)
                    || model.effectiveDisplayName.localizedCaseInsensitiveContains(query)
                    || profile.displayName.localizedCaseInsensitiveContains(query)
            }
            guard !models.isEmpty else { return nil }
            return (profile, models)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if profiles.allSatisfy({ $0.enabledModels.isEmpty }) {
                    ZStack {
                        ChatTheme.background
                            .ignoresSafeArea()

                        RadialGradient(
                            colors: [
                                Color(red: 0.35, green: 0.56, blue: 1.0)
                                    .opacity(colorScheme == .dark ? 0.14 : 0.10),
                                Color.indigo
                                    .opacity(colorScheme == .dark ? 0.05 : 0.04),
                                .clear
                            ],
                            center: .center,
                            startRadius: 10,
                            endRadius: 170
                        )
                        .frame(width: 340, height: 340)
                        .offset(y: -20)
                        .allowsHitTesting(false)

                        VStack(spacing: 0) {
                            LiquidGlassHeroEmblem(
                                systemName: "cpu",
                                gradientColors: [Color(red: 0.35, green: 0.56, blue: 1.0), .indigo],
                                size: 78
                            )
                            .padding(.bottom, 18)

                            Text("No Models Configured")
                                .font(.system(size: 21, weight: .semibold))
                                .tracking(-0.3)
                                .foregroundStyle(ChatTheme.primaryText)
                                .padding(.bottom, 22)

                            LiquidGlassGroupContainer(spacing: 12) {
                                Button {
                                    dismiss()
                                    onOpenManageProviders()
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: "plus")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                        Text("Configure Providers")
                                            .font(.system(size: 15.5, weight: .semibold))
                                            .foregroundStyle(ChatTheme.primaryText)
                                    }
                                    .padding(.horizontal, 14)
                                }
                                .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
                            }
                        }
                        .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if filteredProfiles.isEmpty {
                            ContentUnavailableView.search(text: searchText)
                        } else {
                            ForEach(filteredProfiles, id: \.profile.id) { group in
                                let hasKey = hasKeyByProfileID[group.profile.id] == true
                                Section {
                                    ForEach(group.models) { model in
                                        let isSelected = activeSelection?.profileID == group.profile.id
                                            && activeSelection?.modelID == model.id
                                        Button {
                                            Task {
                                                await onSelectModel(group.profile.id, model.id)
                                                dismiss()
                                            }
                                        } label: {
                                            HStack(spacing: 10) {
                                                Circle()
                                                    .fill(hasKey ? Color.green : Color.orange)
                                                    .frame(width: 7, height: 7)

                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(model.effectiveDisplayName)
                                                        .font(.system(.subheadline, design: model.displayName == nil ? .monospaced : .default).weight(isSelected ? .semibold : .regular))
                                                        .foregroundStyle(.primary)
                                                        .lineLimit(1)

                                                    ModelCapabilitiesInlineStrip(model: model)
                                                }

                                                Spacer()

                                                if isSelected {
                                                    Image(systemName: "checkmark")
                                                        .font(.footnote.weight(.semibold))
                                                        .foregroundStyle(Color.accentColor)
                                                }
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                } header: {
                                    HStack(spacing: 6) {
                                        Image(systemName: ProviderVisualStyle.iconName(for: group.profile))
                                            .font(.caption2)
                                            .foregroundStyle(ProviderVisualStyle.color(for: group.profile))
                                        Text(group.profile.displayName)
                                        if !hasKey {
                                            Text("· No Key")
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                }
                            }
                        }

                        Section {
                            Button {
                                dismiss()
                                onOpenManageProviders()
                            } label: {
                                Label("Manage Providers & Models", systemImage: "server.rack")
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search models or providers")
                }
            }
            .navigationTitle("Choose Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
