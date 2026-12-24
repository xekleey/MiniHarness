import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import Observation

/// Single-source-of-truth `@MainActor @Observable` view model for MCP server management,
/// OAuth 2.1 interactive sign-in, capability inspection, and Composer Prompts/Resources actions.
@MainActor
@Observable
final class MCPSettingsViewModel {
    let container: AppContainer

    private(set) var snapshot: MCPSnapshot
    private(set) var busyServerIDs: Set<MCPServerID> = []
    private(set) var oauthTokenPresentByServerID: [MCPServerID: Bool] = [:]

    var statusNotice: String?
    var errorMessage: String?

    @ObservationIgnored private var observerTask: Task<Void, Never>?

    init(container: AppContainer) {
        self.container = container
        self.snapshot = container.mcpManager.currentSnapshot
        startObserving()
    }

    var servers: [MCPServerRuntimeState] {
        snapshot.servers
    }

    var connectedCount: Int {
        snapshot.connectedCount
    }

    var enabledCount: Int {
        snapshot.enabledCount
    }

    var isLocalRuntimeAvailable: Bool {
        container.activeLocalRuntime != nil
    }

    func connectedServers(forPureChat: Bool) -> [MCPServerRuntimeState] {
        snapshot.connectedServers(forPureChat: forPureChat)
    }

    func startObserving() {
        guard observerTask == nil else { return }
        let stream = container.mcpManager.subscribe()
        observerTask = Task { [weak self] in
            for await next in stream {
                guard let self, !Task.isCancelled else { return }
                self.snapshot = next
                await self.refreshOAuthTokenFlags(for: next.servers)
            }
        }
    }

    func stopObserving() {
        observerTask?.cancel()
        observerTask = nil
    }

    // MARK: - Server CRUD & Secret Persistence

    func saveServer(
        _ config: MCPServerConfiguration,
        bearerTokenInput: String?,
        secretHeaderInputs: [String: String],
        secretEnvInputs: [String: String],
        oauthClientSecretInput: String?
    ) async -> Bool {
        do {
            if let bearerTokenInput, !bearerTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await container.mcpServerStore.saveSecret(
                    bearerTokenInput,
                    forKey: MCPServerStore.bearerSecretKey(for: config.id)
                )
            }
            for (secretKey, secretValue) in secretHeaderInputs where !secretValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await container.mcpServerStore.saveSecret(secretValue, forKey: secretKey)
            }
            for (secretKey, secretValue) in secretEnvInputs where !secretValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await container.mcpServerStore.saveSecret(secretValue, forKey: secretKey)
            }
            if let oauthClientSecretInput, !oauthClientSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await container.mcpServerStore.saveSecret(
                    oauthClientSecretInput,
                    forKey: MCPServerStore.oauthClientSecretKey(for: config.id)
                )
            }

            let saved = try await container.mcpServerStore.upsert(config)
            let allConfigs = await container.mcpServerStore.allServers()
            errorMessage = nil
            statusNotice = String(localized: "Saved MCP server \"\(saved.displayName)\".")

            Task {
                await container.mcpManager.applyConfigurations(allConfigs, autoConnect: true)
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func toggleEnabled(_ isEnabled: Bool, for serverID: MCPServerID) async {
        do {
            _ = try await container.mcpServerStore.setEnabled(isEnabled, for: serverID)
            let allConfigs = await container.mcpServerStore.allServers()
            errorMessage = nil
            await container.mcpManager.applyConfigurations(allConfigs, autoConnect: isEnabled)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteServer(id serverID: MCPServerID) async {
        do {
            await container.mcpManager.disconnect(serverID: serverID)
            try await container.mcpServerStore.delete(serverID: serverID)
            let allConfigs = await container.mcpServerStore.allServers()
            await container.mcpManager.applyConfigurations(allConfigs, autoConnect: false)
            errorMessage = nil
            statusNotice = String(localized: "Deleted MCP server.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func reconnect(serverID: MCPServerID) async {
        guard !busyServerIDs.contains(serverID) else { return }
        busyServerIDs.insert(serverID)
        defer { busyServerIDs.remove(serverID) }
        errorMessage = nil
        await container.mcpManager.reconnect(serverID: serverID)
    }

    func reconnectAll() async {
        errorMessage = nil
        await container.mcpManager.connectAllEnabled(includeStdio: isLocalRuntimeAvailable)
    }

    // MARK: - OAuth 2.1 Interactive Sign-In / Sign-Out

    func authorizeOAuth(serverID: MCPServerID) async {
        guard !busyServerIDs.contains(serverID) else { return }
        busyServerIDs.insert(serverID)
        defer { busyServerIDs.remove(serverID) }

        do {
            try await container.mcpManager.authorizeInteractive(serverID: serverID)
            oauthTokenPresentByServerID[serverID] = true
            errorMessage = nil
            statusNotice = String(localized: "OAuth authorization succeeded.")
        } catch is CancellationError {
            // User cancelled system authentication sheet — not an error.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func signOutOAuth(serverID: MCPServerID) async {
        await container.mcpOAuthEngine.clearCredentials(for: serverID)
        oauthTokenPresentByServerID[serverID] = false
        await container.mcpManager.disconnect(serverID: serverID)
        statusNotice = String(localized: "Cleared OAuth credentials.")
    }

    // MARK: - JSON Import

    func importServersFromJSON(_ rawJSON: String) async -> Bool {
        do {
            let added = try await container.mcpServerStore.importFromJSON(rawJSON)
            let allConfigs = await container.mcpServerStore.allServers()
            errorMessage = nil
            statusNotice = String(localized: "Imported \(added.count) MCP server(s).")
            Task {
                await container.mcpManager.applyConfigurations(allConfigs, autoConnect: true)
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Resource & Prompt Operations

    func readResource(serverID: MCPServerID, uri: String) async throws -> [MCPResourceContent] {
        try await container.mcpManager.readResource(serverID: serverID, uri: uri)
    }

    func getPrompt(serverID: MCPServerID, name: String, arguments: [String: String]) async throws -> MCPPromptResult {
        try await container.mcpManager.getPrompt(serverID: serverID, name: name, arguments: arguments)
    }

    func hasStoredSecret(forKey key: String) async -> Bool {
        await container.mcpServerStore.hasSecret(forKey: key)
    }

    private func refreshOAuthTokenFlags(for states: [MCPServerRuntimeState]) async {
        var flags: [MCPServerID: Bool] = [:]
        for state in states {
            if state.config.transport.authConfiguration?.isOAuth2 == true {
                flags[state.id] = await container.mcpOAuthEngine.hasStoredToken(for: state.id)
            }
        }
        oauthTokenPresentByServerID = flags
    }
}
