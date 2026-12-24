import MiniAgentCore
import SwiftUI

/// Staged MCP Resource snapshot attached to a draft message in Workspace or Pure Chat composer.
struct StagedMCPResource: Identifiable, Equatable, Sendable {
    let id: String
    let serverName: String
    let uri: String
    let title: String
    let formattedContent: String

    init(serverID: MCPServerID, serverName: String, uri: String, title: String, formattedContent: String) {
        self.id = "\(serverID.uuidString)::\(uri)"
        self.serverName = serverName
        self.uri = uri
        self.title = title
        self.formattedContent = formattedContent
    }
}

/// Shared Composer Sheet letting users invoke MCP Prompts (with interactive arguments form)
/// or attach MCP Resources cleanly in both Workspace and Pure Chat.
struct MCPComposerMenuSheet: View {
    private struct SelectedPromptTarget: Identifiable {
        let id = UUID()
        let serverID: MCPServerID
        let serverName: String
        let prompt: MCPPromptDescriptor
    }

    let forPureChat: Bool
    @Bindable var mcpViewModel: MCPSettingsViewModel
    let onInsertPromptText: (String) -> Void
    let onAttachResource: (StagedMCPResource) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var selectedPrompt: SelectedPromptTarget?
    @State private var loadingID: String?
    @State private var errorMessage: String?

    private var eligibleServers: [MCPServerRuntimeState] {
        mcpViewModel.connectedServers(forPureChat: forPureChat)
    }

    private var hasAnyPrompts: Bool {
        eligibleServers.contains { !$0.prompts.isEmpty }
    }

    private var hasAnyResources: Bool {
        eligibleServers.contains { !$0.resources.isEmpty }
    }

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                if eligibleServers.isEmpty {
                    LiquidGlassEmptyStateView(
                        "No Connected MCP Servers",
                        systemImage: "puzzlepiece.extension.fill",
                        gradientColors: [.orange, .indigo],
                        emblemSize: 72,
                        usesFullCanvasBackground: false
                    )
                    .padding(.vertical, 28)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    // Connected summary strip
                    Section("Connected Servers") {
                        ForEach(eligibleServers) { server in
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(server.config.displayName)
                                        .font(.subheadline.weight(.medium))
                                    Text("\(server.tools.count) tools · \(server.resources.count) resources · \(server.prompts.count) prompts")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(server.config.transport.transportBadgeLabel)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    // Prompts Section
                    if hasAnyPrompts {
                        Section("Prompts") {
                            ForEach(eligibleServers) { server in
                                ForEach(server.prompts) { prompt in
                                    let rowID = "prompt::\(server.id.uuidString)::\(prompt.name)"
                                    Button {
                                        if prompt.arguments.isEmpty {
                                            Task {
                                                await resolvePrompt(
                                                    serverID: server.id,
                                                    prompt: prompt,
                                                    arguments: [:],
                                                    rowID: rowID
                                                )
                                            }
                                        } else {
                                            selectedPrompt = SelectedPromptTarget(
                                                serverID: server.id,
                                                serverName: server.config.displayName,
                                                prompt: prompt
                                            )
                                        }
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: "text.bubble")
                                                .foregroundStyle(.indigo)
                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 6) {
                                                    Text(prompt.displayTitle)
                                                        .font(.subheadline.weight(.medium))
                                                        .foregroundStyle(.primary)
                                                    Text(server.config.displayName)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                                if let desc = prompt.description, !desc.isEmpty {
                                                    Text(desc)
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(2)
                                                }
                                            }
                                            Spacer()
                                            if loadingID == rowID {
                                                ProgressView().controlSize(.small)
                                            } else if !prompt.arguments.isEmpty {
                                                Image(systemName: "chevron.right")
                                                    .font(.caption2)
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                    }
                                    .disabled(loadingID != nil)
                                }
                            }
                        }
                    }

                    // Resources Section
                    if hasAnyResources {
                        Section("Attach Resource") {
                            ForEach(eligibleServers) { server in
                                ForEach(server.resources) { resource in
                                    let rowID = "res::\(server.id.uuidString)::\(resource.uri)"
                                    Button {
                                        Task {
                                            await attachResource(
                                                serverID: server.id,
                                                serverName: server.config.displayName,
                                                resource: resource,
                                                rowID: rowID
                                            )
                                        }
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: "doc.plaintext")
                                                .foregroundStyle(.teal)
                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 6) {
                                                    Text(resource.displayTitle)
                                                        .font(.subheadline.weight(.medium))
                                                        .foregroundStyle(.primary)
                                                    Text(server.config.displayName)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                                Text(resource.uri)
                                                    .font(.caption2.monospaced())
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            if loadingID == rowID {
                                                ProgressView().controlSize(.small)
                                            } else {
                                                Image(systemName: "plus.circle")
                                                    .foregroundStyle(.teal)
                                            }
                                        }
                                    }
                                    .disabled(loadingID != nil)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("MCP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $selectedPrompt) { target in
                MCPPromptArgumentsSheet(
                    serverName: target.serverName,
                    prompt: target.prompt,
                    onSubmit: { argValues in
                        let rowID = "prompt::\(target.serverID.uuidString)::\(target.prompt.name)"
                        await resolvePrompt(
                            serverID: target.serverID,
                            prompt: target.prompt,
                            arguments: argValues,
                            rowID: rowID
                        )
                    }
                )
            }
        }
    }

    private func resolvePrompt(
        serverID: MCPServerID,
        prompt: MCPPromptDescriptor,
        arguments: [String: String],
        rowID: String
    ) async {
        loadingID = rowID
        errorMessage = nil
        defer { loadingID = nil }
        do {
            let result = try await mcpViewModel.getPrompt(
                serverID: serverID,
                name: prompt.name,
                arguments: arguments
            )
            let rendered = Self.renderPromptResult(result)
            guard !rendered.isEmpty else {
                errorMessage = String(localized: "MCP prompt returned empty content.")
                return
            }
            onInsertPromptText(rendered)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func attachResource(
        serverID: MCPServerID,
        serverName: String,
        resource: MCPResourceDescriptor,
        rowID: String
    ) async {
        loadingID = rowID
        errorMessage = nil
        defer { loadingID = nil }
        do {
            let contents = try await mcpViewModel.readResource(serverID: serverID, uri: resource.uri)
            let formatted = MCPReadResourceTool.formatContents(contents)
            let staged = StagedMCPResource(
                serverID: serverID,
                serverName: serverName,
                uri: resource.uri,
                title: resource.displayTitle,
                formattedContent: formatted
            )
            onAttachResource(staged)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    static func renderPromptResult(_ result: MCPPromptResult) -> String {
        result.messages.compactMap { msg -> String? in
            switch msg.content {
            case .text(let text):
                return text
            case .resource(let res):
                return MCPReadResourceTool.formatContents([res])
            case .resourceLink(let uri, let name, let title, _, _):
                return "[\(title ?? name): \(uri)]"
            case .image(_, let mime):
                return "[Image (\(mime))]"
            case .audio(_, let mime):
                return "[Audio (\(mime))]"
            }
        }
        .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        .joined(separator: "\n\n")
    }
}

/// Interactive argument entry sheet for parameterized MCP Prompts.
struct MCPPromptArgumentsSheet: View {
    let serverName: String
    let prompt: MCPPromptDescriptor
    let onSubmit: ([String: String]) async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]
    @State private var isSubmitting = false

    private var canSubmit: Bool {
        for arg in prompt.arguments where arg.required {
            let val = (values[arg.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if val.isEmpty { return false }
        }
        return !isSubmitting
    }

    var body: some View {
        NavigationStack {
            Form {
                if let desc = prompt.description, !desc.isEmpty {
                    Section {
                        Text(desc)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } header: {
                        Text(serverName)
                    }
                }

                Section("Arguments") {
                    ForEach(prompt.arguments) { arg in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Text(arg.name)
                                    .font(.subheadline.weight(.medium).monospaced())
                                if arg.required {
                                    Text("*")
                                        .foregroundStyle(.red)
                                }
                            }
                            if let desc = arg.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            TextField(arg.name, text: Binding(
                                get: { values[arg.name] ?? "" },
                                set: { values[arg.name] = $0 }
                            ))
                            .textInputAutocapitalization(.never)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle(prompt.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Insert") {
                        Task {
                            isSubmitting = true
                            let filtered = values.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                            await onSubmit(filtered)
                            isSubmitting = false
                            dismiss()
                        }
                    }
                    .disabled(!canSubmit)
                }
            }
        }
    }
}
