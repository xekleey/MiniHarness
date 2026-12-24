import MiniAgentCore
import SwiftUI

/// Multi-instance provider management list with zero zombie default templates.
/// Supports adding custom relays or official providers, deleting down to 0 providers,
/// and configuring global context auto-compaction policy.
struct ProviderInstancesView: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel

    @Environment(\.colorScheme) private var colorScheme
    @State private var showAddProvider = false
    @State private var pendingDeleteProfile: LLMProviderProfile?
    @State private var addTapTrigger: Int = 0

    var body: some View {
        Group {
            if viewModel.profiles.isEmpty {
                emptyStateView
            } else {
                providerListView
            }
        }
        .navigationTitle("Providers & Models")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    addTapTrigger &+= 1
                    showAddProvider = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Provider")
            }
        }
        .sheet(isPresented: $showAddProvider) {
            AddProviderSheet(viewModel: viewModel)
        }
        .alert(
            "Delete Provider?",
            isPresented: Binding(
                get: { pendingDeleteProfile != nil },
                set: { if !$0 { pendingDeleteProfile = nil } }
            ),
            presenting: pendingDeleteProfile
        ) { profile in
            Button("Delete", role: .destructive) {
                Task { await viewModel.deleteProfile(profile.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { profile in
            Text("Remove \"\(profile.displayName)\" and all of its model configurations? You can re-add it at any time.")
        }
        .sensoryFeedback(.impact(weight: .light), trigger: addTapTrigger)
    }

    // MARK: - Liquid Glass Empty State

    private var emptyStateView: some View {
        ZStack {
            ChatTheme.background
                .ignoresSafeArea()

            RadialGradient(
                colors: [
                    Color(red: 0.35, green: 0.56, blue: 1.0)
                        .opacity(colorScheme == .dark ? 0.15 : 0.11),
                    Color.indigo
                        .opacity(colorScheme == .dark ? 0.06 : 0.045),
                    .clear
                ],
                center: .center,
                startRadius: 10,
                endRadius: 185
            )
            .frame(width: 370, height: 370)
            .offset(y: -26)
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                LiquidGlassHeroEmblem(
                    systemName: "server.rack",
                    gradientColors: [Color(red: 0.35, green: 0.56, blue: 1.0), .indigo]
                )
                .padding(.bottom, 18)

                Text("No API Providers")
                    .font(.system(size: 22, weight: .semibold))
                    .tracking(-0.3)
                    .foregroundStyle(ChatTheme.primaryText)
                    .padding(.bottom, 22)

                LiquidGlassGroupContainer(spacing: 12) {
                    Button {
                        addTapTrigger &+= 1
                        showAddProvider = true
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "plus")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text("Add Provider")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(ChatTheme.primaryText)
                        }
                        .padding(.horizontal, 14)
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
                }
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Populated List + Floating Liquid Glass CTA

    private var providerListView: some View {
        List {
            Section {
                ForEach(viewModel.profiles) { profile in
                    providerRowLink(profile)
                }
            } header: {
                Text("Providers")
            }

            Section {
                Toggle(
                    "Auto-Compact Context",
                    isOn: Binding(
                        get: { viewModel.contextSettings.autoCompactionEnabled },
                        set: { newValue in
                            var updated = viewModel.contextSettings
                            updated.autoCompactionEnabled = newValue
                            Task { await viewModel.updateContextSettings(updated) }
                        }
                    )
                )

                if viewModel.contextSettings.autoCompactionEnabled {
                    Picker(
                        "Compaction Threshold",
                        selection: Binding(
                            get: { viewModel.contextSettings.highWatermarkPercent },
                            set: { pct in
                                var updated = viewModel.contextSettings
                                updated.compactionHighWatermarkRatio = Double(pct) / 100.0
                                Task { await viewModel.updateContextSettings(updated) }
                            }
                        )
                    ) {
                        ForEach([55, 60, 65, 70, 75, 78, 80, 85, 90], id: \.self) { pct in
                            Text(pct, format: .percent).tag(pct)
                        }
                    }
                }
            } header: {
                Text("Context Management")
            }

            Section {
                NavigationLink {
                    ModelCatalogSettingsView(viewModel: viewModel)
                } label: {
                    HStack(spacing: 12) {
                        LiquidGlassProviderBadge(
                            systemName: "books.vertical.fill",
                            color: .blue,
                            size: 32
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Model Catalog")
                                .font(.body)
                            let count = viewModel.modelCatalogStatus?.entryCount ?? viewModel.modelCatalog.entryCount
                            let sourceText = viewModel.modelCatalogStatus?.isUsingUserOverride == true
                                ? String(localized: "Updated")
                                : String(localized: "Built-in")
                            Text("\(sourceText) · \(count) models")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
    }

    @ViewBuilder
    private func providerRowLink(_ profile: LLMProviderProfile) -> some View {
        let isActiveProvider = viewModel.activeSelection?.profileID == profile.id
        let activeModel = isActiveProvider
            ? viewModel.activeSelection.flatMap { profile.modelConfig(for: $0.modelID) }
            : nil
        let hasKey = viewModel.apiKeyConfiguredByProfileID[profile.id] == true
        let enabledModels = profile.enabledModels
        let hasModels = !enabledModels.isEmpty

        NavigationLink {
            ProviderDetailView(viewModel: viewModel, profileID: profile.id)
        } label: {
            HStack(spacing: 12) {
                LiquidGlassProviderBadge(
                    systemName: ProviderVisualStyle.iconName(for: profile),
                    color: ProviderVisualStyle.color(for: profile),
                    size: 36
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(profile.displayName)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if isActiveProvider {
                            Text("Active")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    if let activeModel {
                        HStack(spacing: 5) {
                            Text(activeModel.effectiveDisplayName)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text("·")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            Text(ContextUsageSnapshot.formatPresetBadge(activeModel.contextWindowTokens))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else if let firstModel = enabledModels.first {
                        Text(firstModel.effectiveDisplayName)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("No models enabled")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    HStack(spacing: 5) {
                        Text(profile.endpointHost)
                        Text("·")
                        Text(ProviderVisualStyle.protocolShortLabel(profile.protocolKind))
                        Text("·")
                        let enabledCount = enabledModels.count
                        let totalCount = profile.models.count
                        if totalCount > enabledCount {
                            Text("\(enabledCount)/\(totalCount) enabled")
                        } else {
                            Text(enabledCount == 1 ? String(localized: "1 model") : String(localized: "\(enabledCount) models"))
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                if !hasKey {
                    warningBadge(String(localized: "No Key"))
                } else if !hasModels {
                    warningBadge(String(localized: "No Models"))
                }
            }
            .padding(.vertical, 3)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                pendingDeleteProfile = profile
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func warningBadge(_ label: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Color.orange)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.orange.opacity(0.12), in: Capsule())
    }
}
