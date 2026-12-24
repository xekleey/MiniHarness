import Foundation
import MiniAgentCore
import MiniRuntimeSPI

/// `@MainActor @Observable` view model for Settings (LLM providers, Keychain secrets,
/// Local pluggable runtimes, Session-level runtime switching, Runtime lifecycle + non-destructive
/// system rootfs reset) and Live Diagnostics.
@MainActor
@Observable
final class SettingsAndDiagnosticsViewModel {
    let container: AppContainer
    weak var workspaceStore: WorkspaceStore?
    let mcpViewModel: MCPSettingsViewModel

    // MARK: - LLM Profile & Keychain State

    private(set) var profiles: [LLMProviderProfile] = []
    private(set) var activeSelection: ActiveModelSelection?
    private(set) var contextSettings: ContextManagementSettings = ContextManagementSettings()
    private(set) var modelCatalog: ModelMetadataCatalog = ModelCatalogDefaults.builtInCatalog
    private(set) var modelCatalogStatus: ModelCatalogStatus?
    private(set) var isUpdatingModelCatalog: Bool = false
    private(set) var apiKeyConfiguredByProfileID: [UUID: Bool] = [:]
    private(set) var testingProfileID: UUID?
    private(set) var testingModelID: String?
    private(set) var fetchingModelsProfileID: UUID?
    private(set) var modelFetchStatusByProfileID: [UUID: String] = [:]
    private(set) var connectionTestResultByProfileID: [UUID: (ok: Bool, message: String)] = [:]

    // MARK: - Local Linux Runtime & Subagent State

    private(set) var didResetRootfsWhileBooted: Bool = false
    private(set) var isPerformingRuntimeAction: Bool = false
    private(set) var enabledLocalEnvironmentCount: Int = 0
    @ObservationIgnored
    private var localEnvironmentObserverTask: Task<Void, Never>?
    private(set) var tailscaleStatus: TailscaleStatusSnapshot = .stopped
    @ObservationIgnored
    private var tailscaleStatusObserverTask: Task<Void, Never>?
    private(set) var subagentSettings: SubagentSettingsSnapshot = SubagentSettingsSnapshot()
    private(set) var webToolsSettings: WebToolsRuntimeSettings = .default
    private(set) var webSearchAPIKeyConfiguredByProvider: [WebSearchProviderKind: Bool] = [:]
    private(set) var isTestingWebSearch: Bool = false
    private(set) var webSearchTestResult: (ok: Bool, message: String)?

    // MARK: - Background & Speech State

    private(set) var backgroundSpeechSettings: BackgroundSpeechSettingsSnapshot = BackgroundSpeechSettingsSnapshot()
    private(set) var notificationAuthState: NotificationAuthState = .notDetermined
    @ObservationIgnored
    private var backgroundPrefsObserverTask: Task<Void, Never>?

    // MARK: - Diagnostics State

    private(set) var breadcrumbs: [BreadcrumbEntry] = []
    private(set) var previousCrashTrail: String?
    private(set) var perfSnapshot: PerfTraceSnapshot = PerfTraceSnapshot(summaries: [], recentSpans: [])
    private(set) var sessionCacheMetrics: [(sessionID: SessionID, metrics: SessionCacheMetrics)] = []
    private(set) var latestMemorySample: MemoryTelemetrySample?
    private(set) var kernelMetrics: RuntimeKernelMetrics?
    var selectedBreadcrumbCategory: BreadcrumbCategory?

    var statusNotice: String?
    var errorMessage: String?

    init(
        container: AppContainer,
        workspaceStore: WorkspaceStore? = nil,
        mcpViewModel: MCPSettingsViewModel? = nil
    ) {
        self.container = container
        self.workspaceStore = workspaceStore
        self.mcpViewModel = mcpViewModel ?? MCPSettingsViewModel(container: container)
        self.subagentSettings = container.subagentSettingsStore.currentSnapshot
        self.webToolsSettings = container.webToolsSettingsStore.currentSnapshot
        self.backgroundSpeechSettings = container.platformCoordinator.backgroundPreferences.current
        self.enabledLocalEnvironmentCount = container.localEnvironmentStore.enabledCount
        self.tailscaleStatus = container.tailscaleService.currentSnapshot
        startObservingBackgroundPreferences()
        startObservingLocalEnvironment()
        startObservingTailscaleStatus()
    }

    deinit {
        backgroundPrefsObserverTask?.cancel()
        localEnvironmentObserverTask?.cancel()
        tailscaleStatusObserverTask?.cancel()
    }

    private func startObservingBackgroundPreferences() {
        let prefsStream = container.platformCoordinator.backgroundPreferences.subscribe()
        backgroundPrefsObserverTask = Task { @MainActor [weak self] in
            for await snapshot in prefsStream {
                if Task.isCancelled { break }
                guard let self else { break }
                self.backgroundSpeechSettings = snapshot
            }
        }
    }

    private func startObservingLocalEnvironment() {
        let envStream = container.localEnvironmentStore.subscribe()
        localEnvironmentObserverTask = Task { @MainActor [weak self] in
            for await entries in envStream {
                if Task.isCancelled { break }
                guard let self else { break }
                self.enabledLocalEnvironmentCount = entries.filter(\.isEnabled).count
            }
        }
    }

    private func startObservingTailscaleStatus() {
        let tsStream = container.tailscaleService.subscribeStatus()
        tailscaleStatusObserverTask = Task { @MainActor [weak self] in
            for await snap in tsStream {
                if Task.isCancelled { break }
                guard let self else { break }
                self.tailscaleStatus = snap
            }
        }
    }

    func reloadAll() async {
        await reloadModelCatalogStatus()
        await reloadProfilesAndSecrets()
        await reloadSubagentSettings()
        await reloadWebToolsSettings()
        await reloadRuntimeMetadata()
        await reloadBackgroundSpeechStatus()
        await reloadDiagnosticsAsync()
    }

    // MARK: - Built-in Web & Browser Tools Settings

    func reloadWebToolsSettings() async {
        self.webToolsSettings = await container.webToolsSettingsStore.snapshot()
        self.webSearchAPIKeyConfiguredByProvider = await container.webToolsSettingsStore.apiKeyStatusByProvider()
    }

    func updateWebToolsSettings(_ mutate: @Sendable (inout WebToolsRuntimeSettings) -> Void) async {
        do {
            let updated = try await container.webToolsSettingsStore.update(mutate)
            self.webToolsSettings = updated
            await container.webSearchBackend.clearCache()
            await container.syncBuiltInWebToolsRegistration()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveWebSearchAPIKey(_ rawValue: String, for provider: WebSearchProviderKind) async {
        do {
            try await container.webToolsSettingsStore.saveAPIKey(rawValue, for: provider)
            self.webSearchAPIKeyConfiguredByProvider = await container.webToolsSettingsStore.apiKeyStatusByProvider()
            await container.webSearchBackend.clearCache()
            statusNotice = String(localized: "Saved API key for \(provider.displayName).")
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteWebSearchAPIKey(for provider: WebSearchProviderKind) async {
        do {
            try await container.webToolsSettingsStore.deleteAPIKey(for: provider)
            self.webSearchAPIKeyConfiguredByProvider = await container.webToolsSettingsStore.apiKeyStatusByProvider()
            await container.webSearchBackend.clearCache()
            statusNotice = String(localized: "Removed API key for \(provider.displayName).")
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func testWebSearchConnection() async {
        guard !isTestingWebSearch else { return }
        isTestingWebSearch = true
        webSearchTestResult = nil
        defer { isTestingWebSearch = false }
        do {
            await container.webSearchBackend.clearCache()
            let response = try await container.webSearchBackend.search(
                WebSearchRequest(query: "Swift programming language", maxResults: 2)
            )
            let notice = response.notice.map { " (\($0))" } ?? ""
            webSearchTestResult = (
                true,
                String(localized: "\(response.provider.displayName) returned \(response.items.count) result(s)\(notice).")
            )
        } catch {
            webSearchTestResult = (false, error.localizedDescription)
        }
    }

    var liveBrowserTabCount: Int {
        container.browserTabPoolRegistry.totalLiveTabCount
    }

    func clearAllAgentBrowserTabs() {
        container.browserTabPoolRegistry.clearAllSessions()
        statusNotice = String(localized: "Closed all in-app browser tabs.")
    }

    func clearPersistentBrowserWebsiteData() async {
        await container.browserTabPoolRegistry.clearPersistentWebsiteData()
        statusNotice = String(localized: "Cleared browser cookies and site data.")
    }

    // MARK: - Subagent Settings & Role Routing

    func reloadSubagentSettings() async {
        self.subagentSettings = await container.subagentSettingsStore.snapshot()
    }

    func updateMaxConcurrentSubagents(_ limit: Int) async {
        do {
            let updated = try await container.subagentSettingsStore.setMaxConcurrentSubagents(limit)
            self.subagentSettings = updated
            await container.subagentCoordinator.setMaxConcurrentSubagents(updated.maxConcurrentSubagents)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func updateSubagentModelOverride(_ selection: ActiveModelSelection?, for role: SubagentRole) async {
        do {
            self.subagentSettings = try await container.subagentSettingsStore.setModelOverride(selection, for: role)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func resetAllSubagentModelOverrides() async {
        do {
            self.subagentSettings = try await container.subagentSettingsStore.clearAllOverrides()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Background Execution & Speech

    func reloadBackgroundSpeechStatus() async {
        let coordinator = container.platformCoordinator
        self.backgroundSpeechSettings = coordinator.backgroundPreferences.current
        if let scheduler = coordinator.notificationScheduler {
            self.notificationAuthState = await scheduler.authorizationStatus()
        } else {
            self.notificationAuthState = .unavailable
        }
    }

    func updateBackgroundSpeechSettings(_ mutate: (inout BackgroundSpeechSettingsSnapshot) -> Void) {
        let coordinator = container.platformCoordinator
        let updated = coordinator.backgroundPreferences.update(mutate)
        self.backgroundSpeechSettings = updated
    }

    func requestNotificationPermission() async {
        guard let scheduler = container.platformCoordinator.notificationScheduler else { return }
        _ = await scheduler.requestAuthorizationIfNeeded()
        await reloadBackgroundSpeechStatus()
    }

    func speakVoiceTestSample() async {
        let sample = String(localized: "MiniHarness voice narration is ready.")
        await container.platformCoordinator.audioSpeechService.speakTestSample(sample)
    }

    // MARK: - LiteLLM Model Metadata Catalog

    func reloadModelCatalogStatus() async {
        self.modelCatalog = await container.modelCatalogStore.currentCatalog()
        self.modelCatalogStatus = await container.modelCatalogStore.status()
    }

    func updateModelCatalogSource(preset: ModelCatalogSourcePreset, customURL: String) async {
        do {
            self.modelCatalogStatus = try await container.modelCatalogStore.updateSourcePreference(
                preset: preset,
                customURLString: customURL
            )
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func updateModelCatalogFromRemote(preset: ModelCatalogSourcePreset, customURL: String = "") async -> Bool {
        guard !isUpdatingModelCatalog else { return false }
        isUpdatingModelCatalog = true
        defer { isUpdatingModelCatalog = false }

        do {
            let status = try await container.modelCatalogStore.updateFromRemote(
                preset: preset,
                customURLString: customURL
            )
            let freshCatalog = await container.modelCatalogStore.currentCatalog()
            self.modelCatalog = freshCatalog
            self.modelCatalogStatus = status
            let (_, refreshedCount) = try await container.profileStore.refreshUncustomizedModels(using: freshCatalog)
            await reloadProfilesAndSecrets()
            if refreshedCount > 0 {
                statusNotice = String(localized: "Updated model catalog (\(status.entryCount) models) and refreshed \(refreshedCount) model defaults.")
            } else {
                statusNotice = String(localized: "Updated model catalog (\(status.entryCount) models).")
            }
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            statusNotice = nil
            return false
        }
    }

    func importModelCatalog(from securityScopedURL: URL) async -> Bool {
        guard !isUpdatingModelCatalog else { return false }
        isUpdatingModelCatalog = true
        defer { isUpdatingModelCatalog = false }

        let accessed = securityScopedURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let data = try Data(contentsOf: securityScopedURL)
            let status = try await container.modelCatalogStore.importFromLocalData(
                data,
                sourceLabel: securityScopedURL.lastPathComponent
            )
            let freshCatalog = await container.modelCatalogStore.currentCatalog()
            self.modelCatalog = freshCatalog
            self.modelCatalogStatus = status
            let (_, refreshedCount) = try await container.profileStore.refreshUncustomizedModels(using: freshCatalog)
            await reloadProfilesAndSecrets()
            if refreshedCount > 0 {
                statusNotice = String(localized: "Imported model catalog (\(status.entryCount) models) and refreshed \(refreshedCount) model defaults.")
            } else {
                statusNotice = String(localized: "Imported model catalog (\(status.entryCount) models).")
            }
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            statusNotice = nil
            return false
        }
    }

    func restoreBuiltInModelCatalog() async {
        guard !isUpdatingModelCatalog else { return }
        isUpdatingModelCatalog = true
        defer { isUpdatingModelCatalog = false }

        do {
            let status = try await container.modelCatalogStore.restoreBuiltInSnapshot()
            let freshCatalog = await container.modelCatalogStore.currentCatalog()
            self.modelCatalog = freshCatalog
            self.modelCatalogStatus = status
            _ = try await container.profileStore.refreshUncustomizedModels(using: freshCatalog)
            await reloadProfilesAndSecrets()
            statusNotice = String(localized: "Restored built-in model catalog snapshot (\(status.entryCount) models).")
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
            statusNotice = nil
        }
    }

    // MARK: - LLM Profiles & Secrets

    func reloadProfilesAndSecrets() async {
        let snap = await container.profileStore.snapshot()
        self.profiles = snap.profiles
        self.activeSelection = snap.activeSelection
        self.contextSettings = snap.contextSettings

        var keyMap: [UUID: Bool] = [:]
        for profile in snap.profiles {
            let hasKey = (try? await container.profileStore.hasAPIKey(for: profile)) ?? false
            keyMap[profile.id] = hasKey
        }
        self.apiKeyConfiguredByProfileID = keyMap
        await workspaceStore?.refreshLLMStatus()
    }

    func saveProfile(
        _ profile: LLMProviderProfile,
        preferredActiveModelID: String? = nil,
        setActive: Bool = false,
        inlineAPIKey: String? = nil
    ) async -> Bool {
        do {
            _ = try await container.profileStore.upsertProfile(
                profile,
                preferredActiveModelID: preferredActiveModelID,
                setActive: setActive
            )
            if let inlineAPIKey {
                let trimmedKey = inlineAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedKey.isEmpty {
                    try await container.profileStore.setAPIKey(trimmedKey, for: profile)
                }
            }
            await reloadProfilesAndSecrets()
            statusNotice = String(localized: "Saved provider '\(profile.displayName)'.")
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Fetches `/models` live during provider creation before persisting to disk.
    func fetchModelsPreview(
        baseURLString: String,
        protocolKind: LLMProtocolKind,
        apiKey: String
    ) async throws -> [DiscoveredModelMetadata] {
        let trimmedURL = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmedURL),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            throw LLMProfileError.invalidBaseURL(baseURLString)
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw LLMProfileError.missingAPIKey(profileName: host, secretKey: "inline")
        }
        container.redactor.registerSecret(trimmedKey)
        return try await LLMModelDiscoveryClient.fetchModels(
            baseURL: url,
            protocolKind: protocolKind,
            apiKey: trimmedKey,
            urlSession: container.tailscaleHTTPTransport.urlSession(for: url)
        )
    }

    /// Sends a minimal streaming ping to verify endpoint URL, Keychain API key, and model ID.
    func testConnection(for profile: LLMProviderProfile, modelID: String? = nil) async {
        guard testingProfileID == nil else { return }
        let trimmedTarget = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModelID: String?
        if let trimmedTarget, !trimmedTarget.isEmpty {
            resolvedModelID = trimmedTarget
        } else if activeSelection?.profileID == profile.id, let activeID = activeSelection?.modelID {
            resolvedModelID = activeID
        } else {
            resolvedModelID = profile.enabledModels.first?.id ?? profile.models.first?.id
        }

        guard let resolvedModelID else {
            let msg = String(localized: "Add or enable at least one model before testing connection.")
            connectionTestResultByProfileID[profile.id] = (false, msg)
            errorMessage = msg
            statusNotice = nil
            return
        }

        testingProfileID = profile.id
        testingModelID = resolvedModelID
        defer {
            testingProfileID = nil
            testingModelID = nil
        }

        do {
            let endpoint = try profile.makeEndpointConfiguration(for: resolvedModelID)
            let hasKey = (try? await container.profileStore.hasAPIKey(for: profile)) ?? false
            guard hasKey else {
                let msg = String(localized: "API key for '\(profile.displayName)' is not set yet.")
                connectionTestResultByProfileID[profile.id] = (false, msg)
                errorMessage = msg
                statusNotice = nil
                return
            }

            let provider = LLMProviderFactory.makeProvider(
                configuration: endpoint,
                secretVault: container.secretVault,
                redactor: container.redactor
            )

            let probeRequest = LLMRequest(
                sessionID: SessionID(),
                epochIndex: 0,
                modelID: endpoint.modelID,
                systemBlocks: [LLMSystemBlock(text: "Reply with OK.")],
                tools: [],
                messages: [.user("ping")],
                staticPrefixFingerprint: "connection-probe",
                maxOutputTokens: 64,
                temperature: nil,
                reasoning: .disabled
            )

            let startedAt = ContinuousClock.now
            var receivedAnyEvent = false
            for try await event in provider.stream(probeRequest) {
                switch event {
                case .textDelta, .reasoningDelta, .reasoningBlockCompleted, .toolCallDelta, .usage, .finishReason:
                    receivedAnyEvent = true
                case .streamReset, .retrying:
                    break
                }
                if receivedAnyEvent {
                    break
                }
            }
            let elapsed = startedAt.duration(to: ContinuousClock.now)
            let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)

            if receivedAnyEvent {
                let msg = String(localized: "Connected (\(resolvedModelID)) in \(ms) ms")
                connectionTestResultByProfileID[profile.id] = (true, msg)
                statusNotice = "\(profile.displayName): \(msg)"
                errorMessage = nil
            } else {
                let msg = String(localized: "Endpoint closed stream without output.")
                connectionTestResultByProfileID[profile.id] = (false, msg)
                errorMessage = msg
                statusNotice = nil
            }
        } catch {
            let msg = container.redactor.redact(error.localizedDescription)
            connectionTestResultByProfileID[profile.id] = (false, msg)
            errorMessage = String(localized: "Connection test failed for '\(profile.displayName)': \(msg)")
            statusNotice = nil
        }
    }

    @discardableResult
    func fetchAvailableModels(for profile: LLMProviderProfile) async -> MergeDiscoveredModelsResult? {
        guard fetchingModelsProfileID == nil else { return nil }
        fetchingModelsProfileID = profile.id
        defer { fetchingModelsProfileID = nil }

        do {
            let baseURL = try profile.validateConnection()
            guard let apiKey = try await container.secretVault.secret(forKey: profile.apiKeySecretKey),
                  !apiKey.isEmpty else {
                let msg = String(localized: "Save an API key before fetching models.")
                modelFetchStatusByProfileID[profile.id] = msg
                errorMessage = msg
                return nil
            }
            let fetched = try await LLMModelDiscoveryClient.fetchModels(
                baseURL: baseURL,
                protocolKind: profile.protocolKind,
                apiKey: apiKey,
                timeoutSeconds: profile.requestTimeoutSeconds,
                urlSession: container.tailscaleHTTPTransport.urlSession(for: baseURL)
            )
            let catalog = await container.modelCatalogStore.currentCatalog()
            self.modelCatalog = catalog
            let result = try await container.profileStore.mergeDiscoveredModels(
                fetched,
                for: profile.id,
                catalog: catalog
            )
            await reloadProfilesAndSecrets()
            if result.newlyAddedCount > 0 {
                modelFetchStatusByProfileID[profile.id] = String(
                    localized: "Synced \(result.totalDiscovered) models (\(result.newlyAddedCount) added)"
                )
            } else {
                modelFetchStatusByProfileID[profile.id] = String(
                    localized: "Synced \(result.totalDiscovered) models"
                )
            }
            statusNotice = String(localized: "Discovered \(result.totalDiscovered) models from '\(profile.displayName)'.")
            errorMessage = nil
            return result
        } catch {
            let msg = container.redactor.redact(error.localizedDescription)
            modelFetchStatusByProfileID[profile.id] = String(localized: "Fetch failed: \(msg)")
            errorMessage = msg
            return nil
        }
    }

    func selectModel(_ modelID: String, in profileID: UUID) async {
        do {
            _ = try await container.profileStore.selectActiveModel(profileID: profileID, modelID: modelID)
            await reloadProfilesAndSecrets()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveModelConfig(_ config: LLMModelConfig, in profileID: UUID, selectNow: Bool = false) async -> Bool {
        do {
            _ = try await container.profileStore.upsertModel(config, in: profileID, selectNow: selectNow)
            await reloadProfilesAndSecrets()
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func removeModel(_ modelID: String, from profileID: UUID) async {
        do {
            _ = try await container.profileStore.removeModel(modelID, from: profileID)
            await reloadProfilesAndSecrets()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setModelEnabled(_ modelID: String, enabled: Bool, in profileID: UUID) async {
        do {
            _ = try await container.profileStore.setModelEnabled(modelID, enabled: enabled, in: profileID)
            await reloadProfilesAndSecrets()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setBulkModelsEnabled(_ enabled: Bool, chatOnly: Bool, in profileID: UUID) async {
        do {
            let catalog = await container.modelCatalogStore.currentCatalog()
            self.modelCatalog = catalog
            _ = try await container.profileStore.setBulkModelsEnabled(
                enabled,
                chatOnly: chatOnly,
                in: profileID,
                catalog: catalog
            )
            await reloadProfilesAndSecrets()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func catalogDefaultConfig(for model: LLMModelConfig, in profile: LLMProviderProfile) -> LLMModelConfig {
        modelCatalog.makeDefaultConfig(
            id: model.id,
            protocolKind: profile.protocolKind,
            discovered: DiscoveredModelMetadata(id: model.id, displayName: model.displayName),
            isEnabled: model.isEnabled,
            source: model.source
        )
    }

    @discardableResult
    func addCustomModel(_ modelID: String, to profile: LLMProviderProfile, selectNow: Bool = false) async -> LLMModelConfig? {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = LLMProfileError.emptyModelID.localizedDescription
            return nil
        }
        let catalog = await container.modelCatalogStore.currentCatalog()
        self.modelCatalog = catalog
        let config = catalog.makeDefaultConfig(
            id: trimmed,
            protocolKind: profile.protocolKind,
            discovered: nil,
            isEnabled: true,
            source: .custom
        )
        let saved = await saveModelConfig(config, in: profile.id, selectNow: selectNow)
        if saved {
            statusNotice = String(localized: "Added model '\(trimmed)'.")
            return config
        }
        return nil
    }

    func updateContextSettings(_ settings: ContextManagementSettings) async {
        do {
            _ = try await container.profileStore.updateContextSettings(settings)
            await reloadProfilesAndSecrets()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteProfile(_ id: UUID) async {
        do {
            _ = try await container.profileStore.deleteProfile(id)
            await reloadProfilesAndSecrets()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveAPIKey(_ value: String, for profile: LLMProviderProfile) async -> Bool {
        do {
            try await container.profileStore.setAPIKey(value, for: profile)
            await reloadProfilesAndSecrets()
            statusNotice = String(localized: "API key stored securely in Keychain for '\(profile.displayName)'.")
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func deleteAPIKey(for profile: LLMProviderProfile) async {
        do {
            try await container.profileStore.deleteAPIKey(for: profile)
            await reloadProfilesAndSecrets()
            statusNotice = String(localized: "Removed Keychain API key for '\(profile.displayName)'.")
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Runtime Lifecycle Management

    func reloadRuntimeMetadata() async {
        if let envRuntime = container.runtimeEnvironmentManager {
            didResetRootfsWhileBooted = await envRuntime.rootfsStatus().didResetWhileBooted
        } else {
            didResetRootfsWhileBooted = false
        }
    }

    func bootRuntime() async {
        guard let runtime = container.activeLocalRuntime else { return }
        isPerformingRuntimeAction = true
        defer { isPerformingRuntimeAction = false }
        do {
            try await runtime.boot()
            await container.connectLocalStdioMCPIfNeeded()
            await reloadRuntimeMetadata()
            statusNotice = String(localized: "Runtime '\(runtime.descriptor.displayName)' booted.")
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func reclaimRuntimeMemory() async {
        guard let runtime = container.activeLocalRuntime else { return }
        isPerformingRuntimeAction = true
        defer { isPerformingRuntimeAction = false }
        await runtime.reclaimMemory(urgency: .critical)
        await reloadDiagnosticsAsync()
        statusNotice = String(localized: "Reclaimed runtime memory caches.")
    }

    // MARK: - Diagnostics Introspection

    func reloadDiagnostics() {
        let diag = container.platformCoordinator.diagnostics
        let raw = diag.breadcrumbs.snapshot(limit: 200)
        if let selectedBreadcrumbCategory {
            self.breadcrumbs = raw.filter { $0.category == selectedBreadcrumbCategory }.reversed()
        } else {
            self.breadcrumbs = raw.reversed()
        }
        self.previousCrashTrail = diag.breadcrumbs.previousSessionTrail()
        self.perfSnapshot = diag.perfTrace.snapshot()
        self.latestMemorySample = container.platformCoordinator.sampleMemoryTelemetry()
        self.sessionCacheMetrics = container.activeOrchestratorCacheMetrics()
            .map { (sessionID: $0.key, metrics: $0.value) }
            .sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
    }

    func reloadDiagnosticsAsync() async {
        reloadDiagnostics()
        self.kernelMetrics = await container.platformCoordinator.readPrimaryKernelMetrics()
    }

    func forceMemorySampleAndDNSSync() async {
        container.platformCoordinator.refreshKernelMemoryStatusSynchronously()
        _ = await container.platformCoordinator.networkObserver.forceSyncDNS()
        await reloadDiagnosticsAsync()
    }
}
