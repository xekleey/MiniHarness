import MiniRuntimeSPI
import SwiftUI

/// Native `.insetGrouped` editor for global local environment variables shared across
/// local Linux runtimes, interactive terminal sessions, and local stdio MCP servers.
struct LocalEnvironmentVariablesView: View {
    let store: LocalEnvironmentStore

    @State private var entries: [LocalEnvironmentEntry]
    @State private var editingEntry: LocalEnvironmentEntry?
    @State private var isAddingNew = false
    @State private var errorMessage: String?

    init(store: LocalEnvironmentStore) {
        self.store = store
        _entries = State(initialValue: store.entries)
    }

    var body: some View {
        Group {
            if entries.isEmpty {
                LiquidGlassEmptyStateView(
                    "No Environment Variables",
                    systemImage: "slider.horizontal.3",
                    subtitle: String(localized: "Applies to new local Linux processes, terminal sessions, and local stdio MCP servers. Remote SSH hosts are unaffected. Values are stored in plain text."),
                    gradientColors: [.indigo, .blue]
                ) {
                    Button {
                        isAddingNew = true
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "plus")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text("Add Variable")
                                .font(.system(size: 15.5, weight: .semibold))
                                .foregroundStyle(ChatTheme.primaryText)
                        }
                        .padding(.horizontal, 14)
                    }
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
                }
            } else {
                List {
                    if let errorMessage {
                        Section {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }

                    Section {
                        ForEach(entries) { entry in
                            Button {
                                editingEntry = entry
                            } label: {
                                HStack(spacing: 12) {
                                    Text(entry.name)
                                        .font(.system(.subheadline, design: .monospaced).weight(.medium))
                                        .foregroundStyle(entry.isEnabled ? .primary : .secondary)
                                        .lineLimit(1)

                                    Spacer(minLength: 12)

                                    Text(entry.value)
                                        .font(.system(.subheadline, design: .monospaced))
                                        .foregroundStyle(entry.isEnabled ? .secondary : .tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .opacity(entry.isEnabled ? 1 : 0.55)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    deleteVariable(id: entry.id)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }

                                Button {
                                    setVariableEnabled(!entry.isEnabled, for: entry.id)
                                } label: {
                                    Label(
                                        entry.isEnabled ? String(localized: "Disable") : String(localized: "Enable"),
                                        systemImage: entry.isEnabled ? "pause.circle" : "play.circle"
                                    )
                                }
                                .tint(entry.isEnabled ? .orange : .green)
                            }
                        }
                    } footer: {
                        Text("Applies to new local Linux processes, terminal sessions, and local stdio MCP servers. Remote SSH hosts are unaffected. Values are stored in plain text.")
                    }
                }
                .listStyle(.insetGrouped)
                .safeAreaInset(edge: .bottom) {
                    LiquidGlassGroupContainer(spacing: 10) {
                        Button {
                            isAddingNew = true
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "plus")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                                Text("Add Variable")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                            }
                            .padding(.horizontal, 12)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .large))
                    }
                    .padding(.top, 6)
                    .padding(.bottom, 10)
                }
            }
        }
        .navigationTitle("Environment Variables")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isAddingNew = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Variable")
            }
        }
        .sheet(isPresented: $isAddingNew) {
            LocalEnvironmentEditorSheet(existingEntry: nil) { name, value, isEnabled in
                saveVariable(name: name, value: value, isEnabled: isEnabled, existingID: nil)
            }
        }
        .sheet(item: $editingEntry) { entry in
            LocalEnvironmentEditorSheet(
                existingEntry: entry,
                onSave: { name, value, isEnabled in
                    saveVariable(name: name, value: value, isEnabled: isEnabled, existingID: entry.id)
                },
                onDelete: {
                    deleteVariable(id: entry.id)
                }
            )
        }
        .task {
            for await updated in store.subscribe() {
                entries = updated
            }
        }
    }

    private func saveVariable(
        name: String,
        value: String,
        isEnabled: Bool,
        existingID: UUID?
    ) -> String? {
        do {
            _ = try store.upsert(
                name: name,
                value: value,
                isEnabled: isEnabled,
                existingID: existingID
            )
            entries = store.entries
            errorMessage = nil
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func setVariableEnabled(_ enabled: Bool, for id: UUID) {
        do {
            try store.setEnabled(enabled, for: id)
            entries = store.entries
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteVariable(id: UUID) {
        do {
            try store.delete(id: id)
            entries = store.entries
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct LocalEnvironmentEditorSheet: View {
    private static let literalWarningKeys: Set<String> = ["PATH", "HOME", "SHELL"]

    let existingEntry: LocalEnvironmentEntry?
    let onSave: (String, String, Bool) -> String?
    var onDelete: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var value: String
    @State private var isEnabled: Bool
    @State private var errorMessage: String?

    init(
        existingEntry: LocalEnvironmentEntry?,
        onSave: @escaping (String, String, Bool) -> String?,
        onDelete: (() -> Void)? = nil
    ) {
        self.existingEntry = existingEntry
        self.onSave = onSave
        self.onDelete = onDelete
        _name = State(initialValue: existingEntry?.name ?? "")
        _value = State(initialValue: existingEntry?.value ?? "")
        _isEnabled = State(initialValue: existingEntry?.isEnabled ?? true)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var liveValidationError: String? {
        guard !trimmedName.isEmpty else { return nil }
        if !POSIXEnvironmentValidator.isValidKey(trimmedName) {
            return String(localized: "Use letters, digits, and underscores (cannot start with a digit).")
        }
        if POSIXEnvironmentValidator.isBlockedKey(trimmedName) {
            return String(localized: "'\(trimmedName)' is reserved by the runtime and cannot be overridden.")
        }
        return nil
    }

    private var showsLiteralValueNote: Bool {
        liveValidationError == nil && Self.literalWarningKeys.contains(trimmedName)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && liveValidationError == nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Name")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("HTTP_PROXY", text: $name)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Value")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Value", text: $value, axis: .vertical)
                            .lineLimit(1...5)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.vertical, 2)

                    Toggle("Enabled", isOn: $isEnabled)
                } footer: {
                    if let liveValidationError {
                        Text(liveValidationError)
                            .foregroundStyle(.red)
                    } else if showsLiteralValueNote {
                        Text("Values are passed literally without $VAR or ~ expansion. Internal runtime commands remain isolated.")
                    }
                }

                if existingEntry != nil, let onDelete {
                    Section {
                        Button(role: .destructive) {
                            onDelete()
                            dismiss()
                        } label: {
                            HStack {
                                Spacer()
                                Text("Delete Variable")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle(
                existingEntry == nil
                    ? String(localized: "New Environment Variable")
                    : String(localized: "Edit Environment Variable")
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let error = onSave(trimmedName, value, isEnabled) {
                            errorMessage = error
                        } else {
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
        }
    }
}
