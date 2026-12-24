import SwiftUI

/// Detail screen for configuring and benchmarking package mirrors for a single category (APK, pip, or npm).
struct MirrorCategoryDetailView: View {
    let category: MirrorCategory
    @Bindable var viewModel: LinuxRuntimeViewModel

    private var sortedResults: [MirrorSpeedTestResult] {
        viewModel.mirrorResults[category] ?? []
    }

    var body: some View {
        List {
            if let notice = viewModel.statusNotice {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(notice)
                            .font(.caption)
                        Spacer()
                        Button {
                            viewModel.statusNotice = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let error = viewModel.errorMessage {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                        Button {
                            viewModel.errorMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section("Current") {
                Toggle("Use Custom Mirror", isOn: Binding(
                    get: { viewModel.isCustomMirrorActive(for: category) },
                    set: { enabled in
                        Task { await viewModel.setUseCustomMirror(enabled, for: category) }
                    }
                ))

                if viewModel.isCustomMirrorActive(for: category),
                   let mirror = viewModel.selectedMirror(for: category) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mirror.name)
                            .font(.body.weight(.medium))
                        Text(mirror.baseURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    Text("Official (Default)")
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Config File", value: category.guestConfigPath)
                    .font(.caption.monospaced())
            }

            Section(sortedResults.isEmpty ? String(localized: "Mirrors") : String(localized: "Speed Test Results")) {
                if sortedResults.isEmpty {
                    ForEach(MirrorCatalog.mirrors(for: category, alpineBranch: viewModel.activeAlpineBranch)) { mirror in
                        Button {
                            Task { await viewModel.selectMirror(mirror) }
                        } label: {
                            mirrorRow(mirror: mirror, result: nil)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    ForEach(sortedResults) { result in
                        Button {
                            Task { await viewModel.selectMirror(result.mirror) }
                        } label: {
                            mirrorRow(mirror: result.mirror, result: result)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section {
                Button {
                    viewModel.runMirrorTest(for: category)
                } label: {
                    HStack(spacing: 12) {
                        SettingsIconBadge(systemName: "bolt.fill", color: .orange)
                        Text("Test Speed")
                            .foregroundStyle(.primary)
                    }
                }
                .disabled(viewModel.isTestingMirrors)

                if viewModel.isTestingMirrors {
                    ProgressView(value: viewModel.mirrorTestProgress)
                        .animation(.default, value: viewModel.mirrorTestProgress)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(category.localizedTitle)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func mirrorRow(mirror: MirrorEntry, result: MirrorSpeedTestResult?) -> some View {
        let isSelected = viewModel.isMirrorEffectivelySelected(mirror)
        return HStack(spacing: 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(mirror.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                    if mirror.isOfficial {
                        Text("Official")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    Text(mirror.region)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Text(mirror.baseURL)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if let result {
                if let ms = result.latencyMs {
                    MirrorLatencyBadge(milliseconds: ms)
                } else {
                    Text(result.error ?? String(localized: "Failed"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .contentShape(Rectangle())
    }
}
