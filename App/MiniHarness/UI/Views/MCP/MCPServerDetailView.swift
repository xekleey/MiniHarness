import MiniAgentCore
import SwiftUI
import UIKit

/// Live inspector for a single MCP server: connection status, OAuth sign-in/out,
/// Tools (with risk/annotation tags), Resources & Templates (with tap-to-preview),
/// Prompts, and stdio stderr diagnostics log.
struct MCPServerDetailView: View {
    let serverID: MCPServerID
    @Bindable var viewModel: MCPSettingsViewModel
    let onEdit: () -> Void

    @State private var previewedResourceTitle: String = ""
    @State private var previewedResourceText: String?
    @State private var previewError: String?
    @State private var isReadingResource = false

    private var state: MCPServerRuntimeState? {
        viewModel.servers.first(where: { $0.id == serverID })
    }

    var body: some View {
        Group {
            if let state {
                detailList(for: state)
            } else {
                ContentUnavailableView("Server Removed", systemImage: "puzzlepiece.extension")
            }
        }
        .navigationTitle(state?.config.displayName ?? "MCP Server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit", action: onEdit)
            }
        }
        .sheet(isPresented: Binding(
            get: { previewedResourceText != nil || previewError != nil },
            set: { if !$0 { previewedResourceText = nil; previewError = nil } }
        )) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let err = previewError {
                            Text(err)
                                .font(.callout)
                                .foregroundStyle(.red)
                        } else if let text = previewedResourceText {
                            Text(text)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(16)
                }
                .navigationTitle(previewedResourceTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") {
                            previewedResourceText = nil
                            previewError = nil
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func detailList(for state: MCPServerRuntimeState) -> some View {
        List {
            // MARK: Status & Actions
            Section("Connection") {
                LabeledContent("Status") {
                    statusPill(for: state.phase)
                }
                LabeledContent("Transport") {
                    Text(state.config.transport.transportBadgeLabel)
                        .font(.subheadline.monospaced())
                }
                LabeledContent("Slug") {
                    Text(state.config.slug)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.secondary)
                }
                if case .connected(let info) = state.phase {
                    LabeledContent("Server") {
                        Text("\(info.serverInfo.name) \(info.serverInfo.version)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Protocol") {
                        Text(info.protocolVersion)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                if case .failed(_, let message) = state.phase {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                } else if case .authRequired(let reason) = state.phase {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.indigo)
                }

                if state.config.transport.authConfiguration?.isOAuth2 == true {
                    Button {
                        Task { await viewModel.authorizeOAuth(serverID: state.id) }
                    } label: {
                        Label(
                            viewModel.oauthTokenPresentByServerID[state.id] == true
                                ? String(localized: "Re-authorize OAuth 2.1")
                                : String(localized: "Sign In with OAuth 2.1"),
                            systemImage: "person.badge.key.fill"
                        )
                    }
                    .disabled(viewModel.busyServerIDs.contains(state.id))

                    if viewModel.oauthTokenPresentByServerID[state.id] == true {
                        Button(role: .destructive) {
                            Task { await viewModel.signOutOAuth(serverID: state.id) }
                        } label: {
                            Label("Sign Out OAuth", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                }

                if state.config.isEnabled {
                    LiquidGlassGroupContainer(spacing: 8) {
                        Button {
                            Task { await viewModel.reconnect(serverID: state.id) }
                        } label: {
                            HStack(spacing: 7) {
                                if viewModel.busyServerIDs.contains(state.id) || state.phase.isConnecting {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                                Text("Reconnect")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(ChatTheme.primaryText)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 8)
                        }
                        .modifier(LiquidGlassActionButtonModifier(controlSize: .regular))
                        .disabled(viewModel.busyServerIDs.contains(state.id))
                    }
                    .padding(.vertical, 2)
                }
            }

            // MARK: Tools
            Section("Tools (\(state.tools.count))") {
                if state.tools.isEmpty {
                    Text("No tools advertised.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(state.tools) { tool in
                        let traits = tool.resolvedTraits(policy: state.config.approvalPolicy)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(tool.displayTitle)
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Text(traits.risk.rawValue.uppercased())
                                    .font(.caption2.weight(.semibold).monospaced())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(riskColor(traits.risk).opacity(0.14), in: Capsule())
                                    .foregroundStyle(riskColor(traits.risk))
                            }
                            if tool.displayTitle != tool.name {
                                Text(tool.name)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                            }
                            if !tool.description.isEmpty {
                                Text(tool.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            // MARK: Resources & Templates
            if !state.resources.isEmpty || !state.resourceTemplates.isEmpty {
                Section("Resources (\(state.resources.count + state.resourceTemplates.count))") {
                    ForEach(state.resources) { res in
                        Button {
                            Task { await inspectResource(res, serverID: state.id) }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(res.displayTitle)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if isReadingResource {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "eye")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(res.uri)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let desc = res.description, !desc.isEmpty {
                                    Text(desc)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    ForEach(state.resourceTemplates) { tpl in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(tpl.displayTitle)
                                .font(.subheadline.weight(.medium))
                            Text(tpl.uriTemplate)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            if let desc = tpl.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            // MARK: Prompts
            if !state.prompts.isEmpty {
                Section("Prompts (\(state.prompts.count))") {
                    ForEach(state.prompts) { prompt in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(prompt.displayTitle)
                                .font(.subheadline.weight(.medium))
                            if let desc = prompt.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if !prompt.arguments.isEmpty {
                                Text(prompt.arguments.map { $0.required ? "\($0.name)*" : $0.name }.joined(separator: ", "))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            // MARK: Stdio Diagnostics Log
            if !state.stderrTail.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(state.stderrTail.joined(separator: "\n"))
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button("Copy Stderr Log") {
                        UIPasteboard.general.string = state.stderrTail.joined(separator: "\n")
                    }
                    .font(.caption)
                } header: {
                    Text("Process Diagnostics (stderr)")
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func inspectResource(_ resource: MCPResourceDescriptor, serverID: MCPServerID) async {
        isReadingResource = true
        defer { isReadingResource = false }
        previewedResourceTitle = resource.displayTitle
        do {
            let contents = try await viewModel.readResource(serverID: serverID, uri: resource.uri)
            previewedResourceText = MCPReadResourceTool.formatContents(contents)
            previewError = nil
        } catch {
            previewError = error.localizedDescription
            previewedResourceText = nil
        }
    }

    @ViewBuilder
    private func statusPill(for phase: MCPServerConnectionPhase) -> some View {
        let (label, color): (String, Color) = switch phase {
        case .connected: (String(localized: "Connected"), .green)
        case .connecting: (String(localized: "Connecting…"), .orange)
        case .authRequired: (String(localized: "Auth Required"), .indigo)
        case .failed: (String(localized: "Failed"), .red)
        case .disabled: (String(localized: "Disabled"), .secondary)
        case .disconnected: (String(localized: "Disconnected"), .secondary)
        }
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.subheadline).foregroundStyle(color)
        }
    }

    private func riskColor(_ risk: RiskLevel) -> Color {
        switch risk {
        case .low: return .green
        case .medium: return .orange
        case .high, .critical: return .red
        }
    }
}
