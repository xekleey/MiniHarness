import SwiftUI
import UniformTypeIdentifiers

/// Dedicated settings view for managing the bundled & user-updatable LiteLLM
/// `model_prices_and_context_window.json` metadata catalog.
struct ModelCatalogSettingsView: View {
    @Bindable var viewModel: SettingsAndDiagnosticsViewModel

    @State private var selectedPreset: ModelCatalogSourcePreset = .githubRaw
    @State private var customURLString: String = ""
    @State private var hasLoadedPreferences = false
    @State private var showJSONImporter = false
    @State private var showRestoreConfirm = false

    private var status: ModelCatalogStatus? {
        viewModel.modelCatalogStatus
    }

    private var effectiveURLString: String {
        switch selectedPreset {
        case .githubRaw, .jsDelivrCDN:
            return selectedPreset.defaultURLString
        case .custom:
            return customURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        }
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
                    }
                }
            }

            statusSection
            sourceSection
            actionsSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Model Metadata Catalog")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await viewModel.reloadModelCatalogStatus()
            if !hasLoadedPreferences, let status = viewModel.modelCatalogStatus {
                selectedPreset = status.sourcePreset
                customURLString = status.customURLString
                hasLoadedPreferences = true
            }
        }
        .fileImporter(
            isPresented: $showJSONImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let first = urls.first {
                    Task {
                        _ = await viewModel.importModelCatalog(from: first)
                    }
                }
            case .failure(let error):
                viewModel.errorMessage = error.localizedDescription
            }
        }
        .confirmationDialog("Restore Built-in Snapshot?", isPresented: $showRestoreConfirm, titleVisibility: .visible) {
            Button("Restore Built-in Snapshot", role: .destructive) {
                Task { await viewModel.restoreBuiltInModelCatalog() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the downloaded catalog file and reverts to the version bundled with MiniHarness.")
        }
    }

    // MARK: - Sections

    private var statusSection: some View {
        Section {
            LabeledContent("Active Source") {
                Text(status?.isUsingUserOverride == true ? String(localized: "User Updated") : String(localized: "Built-in Snapshot"))
                    .foregroundStyle(status?.isUsingUserOverride == true ? Color.accentColor : Color.secondary)
            }

            LabeledContent("Indexed Models") {
                Text("\(status?.entryCount ?? viewModel.modelCatalog.entryCount)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if let updatedAt = status?.lastUpdatedAt {
                LabeledContent("Last Updated") {
                    Text(updatedAt.formatted(date: .abbreviated, time: .shortened))
                        .foregroundStyle(.secondary)
                }
            }

            if let label = status?.lastSourceLabel, !label.isEmpty {
                LabeledContent("Origin") {
                    Text(label)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } header: {
            Text("Catalog Status")
        }
    }

    private var sourceSection: some View {
        Section {
            Picker("Download Source", selection: $selectedPreset) {
                ForEach(ModelCatalogSourcePreset.allCases) { preset in
                    Text(preset.localizedTitle).tag(preset)
                }
            }
            .onChange(of: selectedPreset) { _, newValue in
                guard hasLoadedPreferences, newValue != viewModel.modelCatalogStatus?.sourcePreset else {
                    return
                }
                Task {
                    await viewModel.updateModelCatalogSource(preset: newValue, customURL: customURLString)
                }
            }

            if selectedPreset == .custom {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Catalog JSON URL")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("https://example.com/model_prices_and_context_window.json", text: $customURLString)
                        .font(.system(.callout, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .onSubmit {
                            Task {
                                await viewModel.updateModelCatalogSource(preset: selectedPreset, customURL: customURLString)
                            }
                        }
                }
                .padding(.vertical, 2)
            } else {
                Text(effectiveURLString)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        } header: {
            Text("Update Source")
        }
    }

    private var actionsSection: some View {
        Section {
            Button {
                Task {
                    _ = await viewModel.updateModelCatalogFromRemote(
                        preset: selectedPreset,
                        customURL: customURLString
                    )
                }
            } label: {
                HStack {
                    if viewModel.isUpdatingModelCatalog {
                        ProgressView().controlSize(.small)
                        Text("Updating catalog…")
                            .foregroundStyle(.secondary)
                    } else {
                        Label("Update Catalog Now", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
            .disabled(viewModel.isUpdatingModelCatalog || effectiveURLString.isEmpty)

            Button {
                showJSONImporter = true
            } label: {
                Label("Import Local JSON File…", systemImage: "doc.badge.plus")
            }
            .disabled(viewModel.isUpdatingModelCatalog)

            if status?.isUsingUserOverride == true {
                Button(role: .destructive) {
                    showRestoreConfirm = true
                } label: {
                    Label("Restore Built-in Snapshot", systemImage: "arrow.counterclockwise")
                }
                .disabled(viewModel.isUpdatingModelCatalog)
            }
        } footer: {
            Text("User-customized models are never overwritten.")
        }
    }
}
