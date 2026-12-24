import MiniAgentCore
import SwiftUI

/// Settings subpage listing all configured MCP servers, their live status, capabilities,
/// quick enable/disable toggles, JSON import, and navigation into detail/editor sheets.
struct MCPServersSettingsView: View {
    @Bindable var viewModel: MCPSettingsViewModel

    @State private var showingAddSheet = false
    @State private var editingConfig: MCPServerConfiguration?
    @State private var showingImportSheet = false
    @State private var importJSONText = ""

    var body: some View {
        Group {
            if viewModel.servers.isEmpty && viewModel.errorMessage == nil && viewModel.statusNotice == nil {
                LiquidGlassEmptyStateView(
                    "No MCP Servers",
                    systemImage: "puzzlepiece.extension.fill",
                    gradientColors: [.orange, .indigo]
                ) {
                    VStack(spacing: 12) {
                        Button {
                            showingAddSheet = true
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "plus")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                                Text("Add MCP Server")
                                    .font(.system(size: 15.5, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                            }
                            .padding(.horizontal, 14)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .large))

                        Button {
                            importJSONText = ""
                            showingImportSheet = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.badge.plus")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(ChatTheme.secondaryText)
                                Text("Import from JSON")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(ChatTheme.secondaryText)
                            }
                            .padding(.horizontal, 10)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                    }
                }
            } else {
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

                    if !viewModel.servers.isEmpty {
                        Section {
                            ForEach(viewModel.servers) { state in
                                NavigationLink {
                                    MCPServerDetailView(
                                        serverID: state.id,
                                        viewModel: viewModel,
                                        onEdit: { editingConfig = state.config }
                                    )
                                } label: {
                                    MCPServerRowView(
                                        state: state,
                                        isBusy: viewModel.busyServerIDs.contains(state.id),
                                        onToggleEnabled: { enabled in
                                            Task { await viewModel.toggleEnabled(enabled, for: state.id) }
                                        },
                                        onAuthorize: {
                                            Task { await viewModel.authorizeOAuth(serverID: state.id) }
                                        }
                                    )
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        Task { await viewModel.deleteServer(id: state.id) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }

                                    Button {
                                        editingConfig = state.config
                                    } label: {
                                        Label("Edit", systemImage: "pencil")
                                    }
                                    .tint(.blue)
                                }
                            }
                        } header: {
                            Text("Configured Servers")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .listSectionSpacing(.compact)
                .safeAreaInset(edge: .bottom) {
                    LiquidGlassGroupContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            Button {
                                showingAddSheet = true
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                    Text("Add MCP Server")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(ChatTheme.primaryText)
                                }
                                .padding(.horizontal, 12)
                            }
                            .modifier(LiquidGlassActionButtonModifier(controlSize: .large))

                            Button {
                                importJSONText = ""
                                showingImportSheet = true
                            } label: {
                                Image(systemName: "doc.badge.plus")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                                    .frame(width: 44, height: 44)
                                    .modifier(LiquidGlassCircleButtonModifier())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Import from JSON")
                        }
                    }
                    .padding(.top, 6)
                    .padding(.bottom, 10)
                }
            }
        }
        .navigationTitle("MCP Servers")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showingAddSheet = true
                    } label: {
                        Label("Add MCP Server", systemImage: "plus")
                    }
                    Button {
                        importJSONText = ""
                        showingImportSheet = true
                    } label: {
                        Label("Import JSON", systemImage: "doc.badge.plus")
                    }
                    Divider()
                    Button {
                        Task { await viewModel.reconnectAll() }
                    } label: {
                        Label("Reconnect All", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .refreshable {
            await viewModel.reconnectAll()
        }
        .sheet(isPresented: $showingAddSheet) {
            MCPServerEditorSheet(
                existingConfig: nil,
                viewModel: viewModel
            )
        }
        .sheet(item: $editingConfig) { config in
            MCPServerEditorSheet(
                existingConfig: config,
                viewModel: viewModel
            )
        }
        .sheet(isPresented: $showingImportSheet) {
            NavigationStack {
                Form {
                    Section {
                        TextEditor(text: $importJSONText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 220)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text("mcpServers JSON")
                    } footer: {
                        Text("Paste {\"mcpServers\": { ... }} JSON.")
                    }
                }
                .navigationTitle("Import MCP JSON")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showingImportSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Import") {
                            Task {
                                if await viewModel.importServersFromJSON(importJSONText) {
                                    showingImportSheet = false
                                }
                            }
                        }
                        .disabled(importJSONText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}

private struct MCPServerRowView: View {
    let state: MCPServerRuntimeState
    let isBusy: Bool
    let onToggleEnabled: (Bool) -> Void
    let onAuthorize: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(state.config.displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text(state.config.transport.transportBadgeLabel)
                        .font(.caption2.weight(.semibold).monospaced())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                        .foregroundStyle(.secondary)
                }

                Text(statusSummary)
                    .font(.caption)
                    .foregroundStyle(statusTextColor)
                    .lineLimit(2)
            }

            Spacer(minLength: 6)

            if isBusy || state.phase.isConnecting {
                ProgressView()
                    .controlSize(.small)
            } else if state.phase.needsAuthorization {
                Button("Sign In", action: onAuthorize)
                    .modifier(LiquidGlassActionButtonModifier(controlSize: .mini))
            } else {
                Toggle("", isOn: Binding(
                    get: { state.config.isEnabled },
                    set: { onToggleEnabled($0) }
                ))
                .labelsHidden()
            }
        }
        .padding(.vertical, 2)
    }

    private var statusColor: Color {
        switch state.phase {
        case .connected: return .green
        case .connecting: return .orange
        case .authRequired: return .indigo
        case .failed: return .red
        case .disabled, .disconnected: return .secondary.opacity(0.45)
        }
    }

    private var statusTextColor: Color {
        switch state.phase {
        case .failed: return .red
        case .authRequired: return .indigo
        default: return .secondary
        }
    }

    private var statusSummary: String {
        switch state.phase {
        case .connected:
            var parts: [String] = []
            if !state.tools.isEmpty { parts.append(String(localized: "\(state.tools.count) tools")) }
            if !state.resources.isEmpty || !state.resourceTemplates.isEmpty {
                let count = state.resources.count + state.resourceTemplates.count
                parts.append(String(localized: "\(count) resources"))
            }
            if !state.prompts.isEmpty { parts.append(String(localized: "\(state.prompts.count) prompts")) }
            return parts.isEmpty ? String(localized: "Connected") : parts.joined(separator: " · ")
        case .connecting:
            return String(localized: "Connecting…")
        case .authRequired(let reason):
            return reason
        case .failed(_, let message):
            return message
        case .disabled:
            return String(localized: "Disabled")
        case .disconnected:
            return String(localized: "Disconnected")
        }
    }
}
