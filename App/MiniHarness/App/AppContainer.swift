import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniTerminalUI
import os

// MARK: - Dynamic Configurable LLM Provider Bridge

/// Production `LLMProvider` adapter that delegates to the currently configured `OpenAICompatibleProvider`
/// or `AnthropicProvider` (or an explicitly injected provider in automated tests).
///
/// Zero silent fallbacks: if no provider endpoint is configured or its API key is missing from `SecretVault`,
/// streaming fails immediately with a typed `FatalTurnError(code: "llm_not_configured")`.
final class ConfigurableLLMProvider: LLMProvider, Sendable {
    private struct State: Sendable {
        var endpoint: LLMEndpointConfiguration?
        var hasAPIKey: Bool
        var overrideProvider: (any LLMProvider)?
    }

    private let secretVault: any SecretVault
    private let transport: any LLMHTTPTransport
    private let redactor: Redactor
    private let lock: OSAllocatedUnfairLock<State>

    init(
        secretVault: any SecretVault,
        redactor: Redactor,
        transport: any LLMHTTPTransport = URLSessionHTTPTransport(),
        overrideProvider: (any LLMProvider)? = nil
    ) {
        self.secretVault = secretVault
        self.redactor = redactor
        self.transport = transport
        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                endpoint: nil,
                hasAPIKey: overrideProvider != nil,
                overrideProvider: overrideProvider
            )
        )
    }

    var providerID: String {
        lock.withLock { state in
            if let override = state.overrideProvider {
                return override.providerID
            }
            return state.endpoint?.providerID ?? "unconfigured"
        }
    }

    var defaultModelID: String {
        lock.withLock { state in
            if let override = state.overrideProvider {
                return override.defaultModelID
            }
            return state.endpoint?.modelID ?? "unconfigured"
        }
    }

    var contextWindowTokens: Int {
        lock.withLock { state in
            if let override = state.overrideProvider {
                return override.contextWindowTokens
            }
            return state.endpoint?.contextWindowTokens ?? 128_000
        }
    }

    var capabilities: LLMProviderCapabilities {
        lock.withLock { state in
            if let override = state.overrideProvider {
                return override.capabilities
            }
            return state.endpoint?.effectiveCapabilities ?? .standardMultimodal
        }
    }

    var isReadyForRequests: Bool {
        lock.withLock { state in
            if state.overrideProvider != nil {
                return true
            }
            return state.endpoint != nil && state.hasAPIKey
        }
    }

    var activeEndpoint: LLMEndpointConfiguration? {
        lock.withLock { $0.endpoint }
    }

    func updateConfiguration(endpoint: LLMEndpointConfiguration?, hasAPIKey: Bool) {
        lock.withLock { state in
            state.endpoint = endpoint
            state.hasAPIKey = hasAPIKey
        }
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let snapshot = lock.withLock { $0 }

        if let override = snapshot.overrideProvider {
            return override.stream(request)
        }

        guard let endpoint = snapshot.endpoint else {
            return Self.failingStream(
                FatalTurnError(
                    code: "llm_not_configured",
                    message: "No active LLM provider profile is configured. Open Settings to configure an OpenAI-compatible or Anthropic provider."
                )
            )
        }

        guard snapshot.hasAPIKey else {
            return Self.failingStream(
                FatalTurnError(
                    code: "llm_api_key_missing",
                    message: "API key '\(endpoint.apiKeySecretKey)' is not stored in Keychain. Open Settings to add your API key."
                )
            )
        }

        return makeProvider(for: endpoint).stream(request)
    }

    func makeProvider(for endpoint: LLMEndpointConfiguration) -> any LLMProvider {
        LLMProviderFactory.makeProvider(
            configuration: endpoint,
            secretVault: secretVault,
            transport: transport,
            redactor: redactor
        )
    }

    private static func failingStream(_ error: Error) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: error)
        }
    }
}

// MARK: - AppContainer (Production DI Composition Root)

enum AppContainerError: Error, Sendable, LocalizedError {
    case runtimeUnavailable(String)
    case llmNotConfigured(String)
    case sessionCannotBeDeletedWhileActive(SessionID)
    case isolatedSessionRequiresLocalBuiltInRuntime
    case invalidIsolatedSessionConfiguration(String)
    case sessionCannotBePromoted(String)

    var errorDescription: String? {
        switch self {
        case .runtimeUnavailable(let reason):
            return reason
        case .llmNotConfigured(let reason):
            return reason
        case .sessionCannotBeDeletedWhileActive(let id):
            return "Cancel active turn in session '\(id)' before deleting it."
        case .isolatedSessionRequiresLocalBuiltInRuntime:
            return String(localized: "Isolated session folders are only supported on the local Linux runtime with the Built-in Agent.")
        case .invalidIsolatedSessionConfiguration(let reason):
            return reason
        case .sessionCannotBePromoted(let reason):
            return reason
        }
    }
}

/// Production dependency injection container assembling `MiniRuntimeSPI`, `MiniAgentCore`,
/// `RuntimeMicroterm`, `PlatformCoordinator`, `DiagnosticsCenter`, and `LLMProfileStore`.
@MainActor
final class AppContainer {
    let baseDirectory: URL
    let storageLayout: WorkspaceStorageLayout
    let workspaceDirectoryStore: WorkspaceDirectoryStore
    let redactor: Redactor
    let secretVault: any SecretVault
    let pureChatStore: PureChatStore
    let sessionStore: SessionStore
    let fileEditGuard: FileEditGuard
    let planStore: PlanStore
    let processRegistry: BackgroundProcessRegistry
    let policyEngine: PolicyEngine
    let loopDetector: ToolLoopDetector
    let hookPipeline: AgentHookPipeline
    let pathLockCoordinator: SharedPathLockCoordinator
    let bashProvisioner: OnDemandBashProvisioner
    let toolRegistry: ToolRegistry
    let toolExecutionEngine: ToolExecutionEngine
    let mediaCache: ContentAddressedMediaCache
    let contextEngine: ContextEngine
    let llmProvider: ConfigurableLLMProvider
    let modelCatalogStore: ModelMetadataCatalogStore
    let profileStore: LLMProfileStore
    let subagentSettingsStore: SubagentSettingsStore
    let subagentCoordinator: SubagentCoordinator
    let webToolsSettingsStore: WebToolsSettingsStore
    let webSearchBackend: HTTPWebSearchBackend
    let webFetchBackend: URLSessionWebFetchBackend
    let browserTabPoolRegistry: BrowserTabPoolRegistry
    let webBrowserBackend: WKWebViewBrowserBackend
    let browserActionExecutor: BrowserActionExecutor
    let mcpServerStore: MCPServerStore
    let mcpOAuthEngine: MCPOAuth2Engine
    let mcpManager: MCPManager
    let remoteMCPToolExecutor: RemoteMCPToolExecutor
    let sshConfigStore: SSHConfigStore
    let runtimeRegistry: RuntimeRegistry
    let driverRegistry: SessionDriverRegistry
    let platformCoordinator: PlatformCoordinator
    let dnsSettingsStore: ContainerDNSSettingsStore
    let mirrorStore: MirrorConfigurationStore
    let localEnvironmentStore: LocalEnvironmentStore
    let tailscaleConfigStore: TailscaleConfigStore
    let tailscaleService: TailscaleService
    let tailscaleHTTPTransport: TailscaleRoutingHTTPTransport

    private var coreBootstrapTask: Task<Void, Never>?
    private var platformStarted: Bool = false
    private var lastAppliedEndpoint: LLMEndpointConfiguration?
    private var lastAppliedContextSettings: ContextManagementSettings = ContextManagementSettings()

    /// Active local Linux execution runtime backed directly by `RuntimeRegistry`'s single-source-of-truth snapshot.
    var activeLocalRuntime: (any ExecutionRuntime)? {
        runtimeRegistry.activeLocalRuntime
    }

    /// Convenience alias for `activeLocalRuntime` preserving call-site compatibility.
    var runtime: (any ExecutionRuntime)? {
        runtimeRegistry.activeLocalRuntime
    }

    var activeLocalRuntimeID: RuntimeID? {
        runtimeRegistry.activeLocalRuntimeID
    }

    var runtimeUnavailableReason: String? {
        runtimeRegistry.activeLocalUnavailableReason
    }

    /// Returns the attached local execution runtime or throws a typed `.runtimeUnavailable` error.
    func requireRuntime() throws -> any ExecutionRuntime {
        guard let runtime = activeLocalRuntime else {
            throw AppContainerError.runtimeUnavailable(
                runtimeUnavailableReason ?? "No local Linux execution runtime is attached."
            )
        }
        return runtime
    }

    /// Active runtime environment manager (`MicrotermRuntimeAdapter`) when available.
    var runtimeEnvironmentManager: (any RuntimeEnvironmentManageable)? {
        activeLocalRuntime as? any RuntimeEnvironmentManageable
    }

    /// Production initializer using real Application Support storage, iOS Keychain, SQLite WAL,
    /// and the local Linux runtime (`RuntimeMicroterm`).
    convenience init() throws {
        let baseDir = try RuntimeFactory.defaultStorageBaseDirectory()
        let vault = KeychainSecretVault()
        let dnsStore = ContainerDNSSettingsStore()
        let mirrorStore = MirrorConfigurationStore()
        let environmentStore = LocalEnvironmentStore(
            storageURL: LocalEnvironmentStore.defaultStorageURL(baseDirectory: baseDir)
        )
        let tsConfigStore = TailscaleConfigStore(
            storageURL: TailscaleConfigStore.defaultStorageURL(baseDirectory: baseDir),
            secretVault: vault
        )
        let tsService = TailscaleService(
            baseDirectory: baseDir,
            configStore: tsConfigStore
        )

        try self.init(
            baseDirectory: baseDir,
            secretVault: vault,
            localCatalogBuilder: { redactor, _ in
                RuntimeFactory.makeLocalRuntimeCatalog(
                    baseDirectory: baseDir,
                    dnsSettingsStore: dnsStore,
                    mirrorStore: mirrorStore,
                    environmentStore: environmentStore,
                    tailscaleService: tsService,
                    redactor: redactor
                )
            },
            overrideLLMProvider: nil,
            platformCoordinator: nil,
            policyConfiguration: .standard,
            dnsSettingsStore: dnsStore,
            mirrorStore: mirrorStore,
            localEnvironmentStore: environmentStore,
            tailscaleConfigStore: tsConfigStore,
            tailscaleService: tsService,
            runtimeDefaultsSuiteName: nil
        )
    }

    /// Designated injectable initializer (used by isolated Simulator tests injecting a single mock or adapter).
    convenience init(
        baseDirectory: URL,
        secretVault: any SecretVault,
        runtime: (any ExecutionRuntime)?,
        runtimeUnavailableReason: String? = nil,
        overrideLLMProvider: (any LLMProvider)? = nil,
        platformCoordinator: PlatformCoordinator? = nil,
        policyConfiguration: PolicyConfiguration = .standard,
        attachFatalSignalRecorder: Bool = true,
        dnsSettingsStore: ContainerDNSSettingsStore = ContainerDNSSettingsStore(),
        mirrorStore: MirrorConfigurationStore = MirrorConfigurationStore(),
        localEnvironmentStore: LocalEnvironmentStore? = nil
    ) throws {
        let isolatedSuiteName = "dev.miniharness.test.\(UUID().uuidString)"
        let catalog: [LocalRuntimeCatalogEntry]
        if let runtime {
            let desc = runtime.descriptor
            let shutdownCap = (runtime as? any RuntimeEnvironmentManageable)?.shutdownCapability
                ?? .cleanProcessTeardown
            catalog = [
                LocalRuntimeCatalogEntry(
                    id: desc.id,
                    displayName: desc.displayName,
                    subtitle: desc.osSummary,
                    availability: .verified,
                    shutdownCapability: shutdownCap,
                    factory: { runtime }
                ),
            ]
        } else {
            catalog = []
        }
        try self.init(
            baseDirectory: baseDirectory,
            secretVault: secretVault,
            localCatalogBuilder: { _, _ in catalog },
            runtimeUnavailableReason: runtimeUnavailableReason,
            overrideLLMProvider: overrideLLMProvider,
            platformCoordinator: platformCoordinator,
            policyConfiguration: policyConfiguration,
            attachFatalSignalRecorder: attachFatalSignalRecorder,
            dnsSettingsStore: dnsSettingsStore,
            mirrorStore: mirrorStore,
            localEnvironmentStore: localEnvironmentStore,
            runtimeDefaultsSuiteName: isolatedSuiteName
        )
    }

    /// Multi-engine catalog initializer (production & local runtime switching tests).
    init(
        baseDirectory: URL,
        secretVault: any SecretVault,
        localCatalogBuilder: (Redactor, PlatformCoordinator) -> [LocalRuntimeCatalogEntry],
        runtimeUnavailableReason: String? = nil,
        overrideLLMProvider: (any LLMProvider)? = nil,
        platformCoordinator: PlatformCoordinator? = nil,
        policyConfiguration: PolicyConfiguration = .standard,
        attachFatalSignalRecorder: Bool = true,
        dnsSettingsStore: ContainerDNSSettingsStore = ContainerDNSSettingsStore(),
        mirrorStore: MirrorConfigurationStore = MirrorConfigurationStore(),
        localEnvironmentStore: LocalEnvironmentStore? = nil,
        tailscaleConfigStore: TailscaleConfigStore? = nil,
        tailscaleService: TailscaleService? = nil,
        runtimeDefaultsSuiteName: String? = nil
    ) throws {
        self.baseDirectory = baseDirectory.standardizedFileURL
        self.dnsSettingsStore = dnsSettingsStore
        self.mirrorStore = mirrorStore
        self.localEnvironmentStore = localEnvironmentStore ?? LocalEnvironmentStore(
            storageURL: LocalEnvironmentStore.defaultStorageURL(baseDirectory: self.baseDirectory)
        )
        let resolvedTSConfigStore = tailscaleConfigStore ?? TailscaleConfigStore(
            storageURL: TailscaleConfigStore.defaultStorageURL(baseDirectory: self.baseDirectory),
            secretVault: secretVault
        )
        let resolvedTSService = tailscaleService ?? TailscaleService(
            baseDirectory: self.baseDirectory,
            configStore: resolvedTSConfigStore
        )
        self.tailscaleConfigStore = resolvedTSConfigStore
        self.tailscaleService = resolvedTSService
        let routingHTTPTransport = TailscaleRoutingHTTPTransport(tailscaleService: resolvedTSService)
        self.tailscaleHTTPTransport = routingHTTPTransport
        try FileManager.default.createDirectory(at: self.baseDirectory, withIntermediateDirectories: true)

        self.storageLayout = WorkspaceStorageLayout(baseDirectory: self.baseDirectory)
        self.workspaceDirectoryStore = WorkspaceDirectoryStore(layout: self.storageLayout)
        try self.storageLayout.ensureBaseDirectoriesExist()
        let redactor = try Redactor()
        self.redactor = redactor
        self.secretVault = secretVault

        let pureChatDBURL = self.baseDirectory.appendingPathComponent("pure_chats.sqlite", isDirectory: false)
        self.pureChatStore = try PureChatStore(databaseURL: pureChatDBURL, redactor: nil)

        let dbURL = self.baseDirectory.appendingPathComponent("sessions.sqlite", isDirectory: false)
        let sessionStore = try SessionStore(databaseURL: dbURL, redactor: nil)
        self.sessionStore = sessionStore

        let fileEditGuard = FileEditGuard(layout: self.storageLayout)
        self.fileEditGuard = fileEditGuard

        let planStore = PlanStore(sessionStore: sessionStore)
        self.planStore = planStore

        let processRegistry = BackgroundProcessRegistry()
        self.processRegistry = processRegistry

        let verifiedTailnetPeerPredicate: @Sendable (String) -> Bool = { host in
            resolvedTSService.isVerifiedTailnetPeerHost(host)
        }
        let policyEngine = PolicyEngine(
            configuration: policyConfiguration,
            isVerifiedTailnetPeer: verifiedTailnetPeerPredicate
        )
        self.policyEngine = policyEngine

        let loopDetector = ToolLoopDetector()
        self.loopDetector = loopDetector

        let hookPipeline = AgentHookPipeline(hooks: [
            ShellDialectHook(),
        ])
        self.hookPipeline = hookPipeline

        let toolRegistry = ToolRegistry(hookPipeline: hookPipeline)
        self.toolRegistry = toolRegistry

        let pathLockCoordinator = SharedPathLockCoordinator()
        self.pathLockCoordinator = pathLockCoordinator
        self.bashProvisioner = OnDemandBashProvisioner()

        let configurableProvider = ConfigurableLLMProvider(
            secretVault: secretVault,
            redactor: redactor,
            transport: routingHTTPTransport,
            overrideProvider: overrideLLMProvider
        )
        self.llmProvider = configurableProvider

        self.toolExecutionEngine = ToolExecutionEngine(
            registry: toolRegistry,
            policyEngine: policyEngine,
            loopDetector: loopDetector,
            hookPipeline: hookPipeline,
            sessionStore: sessionStore,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            redactor: nil,
            configuration: ToolExecutionEngineConfiguration(),
            pathLockCoordinator: pathLockCoordinator
        )

        let mediaCacheDir: URL
        if let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
           self.baseDirectory.path.contains("Application Support") {
            mediaCacheDir = cachesRoot
                .appendingPathComponent("MiniHarness", isDirectory: true)
                .appendingPathComponent("media_cache", isDirectory: true)
        } else {
            mediaCacheDir = self.baseDirectory.appendingPathComponent("media_cache", isDirectory: true)
        }
        let sharedMediaCache = ContentAddressedMediaCache(
            configuration: ContentAddressedMediaCache.Configuration(diskDirectory: mediaCacheDir)
        )
        self.mediaCache = sharedMediaCache

        self.contextEngine = ContextEngine(
            sessionStore: sessionStore,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            redactor: nil,
            summarizer: LLMCompactionSummarizer(provider: configurableProvider),
            mediaCache: sharedMediaCache
        )

        let configDir = self.baseDirectory.appendingPathComponent("Config", isDirectory: true)
        self.modelCatalogStore = ModelMetadataCatalogStore(configDirectory: configDir)
        let profilesURL = configDir.appendingPathComponent("llm_profiles.json", isDirectory: false)
        let profileStore = try LLMProfileStore(
            storageURL: profilesURL,
            secretVault: secretVault,
            redactor: redactor
        )
        self.profileStore = profileStore

        let subagentSettingsURL = configDir.appendingPathComponent("subagent_settings.json", isDirectory: false)
        let subagentSettingsStore = SubagentSettingsStore(storageURL: subagentSettingsURL)
        self.subagentSettingsStore = subagentSettingsStore

        let webToolsSettingsURL = configDir.appendingPathComponent("web_tools.json", isDirectory: false)
        let webToolsSettingsStore = WebToolsSettingsStore(
            storageURL: webToolsSettingsURL,
            secretVault: secretVault,
            redactor: redactor
        )
        self.webToolsSettingsStore = webToolsSettingsStore
        self.webSearchBackend = HTTPWebSearchBackend(
            settingsProvider: webToolsSettingsStore,
            secretVault: secretVault
        )
        self.webFetchBackend = URLSessionWebFetchBackend(
            isVerifiedTailnetPeer: verifiedTailnetPeerPredicate,
            tailscaleSessionConfigurationProvider: { url in
                guard let host = url.host,
                      resolvedTSService.isVerifiedTailnetPeerHost(host),
                      let proxyConfig = resolvedTSService.makeSOCKS5ProxyConfiguration() else {
                    return nil
                }
                let config = URLSessionConfiguration.ephemeral
                config.proxyConfigurations = [proxyConfig]
                return config
            }
        )
        let browserRegistry = BrowserTabPoolRegistry()
        self.browserTabPoolRegistry = browserRegistry
        let rawBrowserBackend = WKWebViewBrowserBackend(
            registry: browserRegistry,
            settingsProvider: webToolsSettingsStore
        )
        self.webBrowserBackend = rawBrowserBackend
        self.browserActionExecutor = BrowserActionExecutor(
            backend: rawBrowserBackend,
            settingsProvider: webToolsSettingsStore,
            storageLayout: storageLayout,
            redactor: redactor
        )

        let subagentModelResolver = AppSubagentModelResolver(
            settingsStore: subagentSettingsStore,
            profileStore: profileStore,
            defaultProvider: configurableProvider
        )
        self.subagentCoordinator = SubagentCoordinator(
            parentRegistry: toolRegistry,
            modelResolver: subagentModelResolver,
            policyEngine: policyEngine,
            hookPipeline: hookPipeline,
            sessionStore: sessionStore,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry,
            pathLockCoordinator: pathLockCoordinator,
            redactor: nil,
            configuration: SubagentCoordinatorConfiguration(
                maxConcurrentSubagents: subagentSettingsStore.currentSnapshot.maxConcurrentSubagents
            ),
            toolExecutionConfiguration: ToolExecutionEngineConfiguration(),
            mediaCache: sharedMediaCache
        )

        let mcpServersURL = configDir.appendingPathComponent("mcp_servers.json", isDirectory: false)
        let mcpStore = try MCPServerStore(
            storageURL: mcpServersURL,
            secretVault: secretVault,
            redactor: redactor
        )
        self.mcpServerStore = mcpStore

        let oauthAuthorizer = MCPOAuthSessionAuthorizer()
        let oauthEngine = MCPOAuth2Engine(
            httpTransport: routingHTTPTransport,
            secretVault: secretVault,
            redactor: redactor,
            interactiveAuthorizer: oauthAuthorizer,
            onPersistDynamicClient: { serverID, reg in
                try? await mcpStore.updateDynamicOAuthClientID(
                    reg.clientID,
                    hasClientSecret: reg.clientSecret != nil,
                    for: serverID
                )
            }
        )
        self.mcpOAuthEngine = oauthEngine

        let resolvedCoordinator: PlatformCoordinator
        if let providedCoordinator = platformCoordinator {
            resolvedCoordinator = providedCoordinator
        } else {
            let diagnosticsDir = self.baseDirectory.appendingPathComponent("Diagnostics", isDirectory: true)
            resolvedCoordinator = PlatformCoordinator(
                redactor: redactor,
                diagnosticsDirectory: diagnosticsDir,
                attachFatalSignalRecorder: attachFatalSignalRecorder
            )
        }
        self.platformCoordinator = resolvedCoordinator

        let sshConfigURL = configDir.appendingPathComponent("ssh_config.json", isDirectory: false)
        let sshStore = try SSHConfigStore(
            storageURL: sshConfigURL,
            secretVault: secretVault,
            redactor: redactor
        )
        self.sshConfigStore = sshStore

        let localCatalog = localCatalogBuilder(redactor, resolvedCoordinator)
        let registry = RuntimeRegistry(
            localCatalog: localCatalog,
            localUnavailableReason: runtimeUnavailableReason,
            sshConfigStore: sshStore,
            tailscaleService: resolvedTSService,
            platformCoordinator: resolvedCoordinator,
            userDefaultsSuiteName: runtimeDefaultsSuiteName
        )
        self.runtimeRegistry = registry

        let manager = MCPManager(
            toolRegistry: toolRegistry,
            httpTransport: routingHTTPTransport,
            secretVault: secretVault,
            redactor: redactor,
            oauthEngine: oauthEngine,
            runtimeProvider: { [weak registry] in registry?.activeLocalRuntime },
            pureChatStorageLayout: storageLayout,
            initialConfigurations: mcpStore.currentServers
        )
        self.mcpManager = manager
        self.remoteMCPToolExecutor = RemoteMCPToolExecutor(
            manager: manager,
            policyEngine: policyEngine,
            loopDetector: loopDetector,
            redactor: nil
        )

        let driverReg = SessionDriverRegistry(platformCoordinator: resolvedCoordinator)
        self.driverRegistry = driverReg
        resolvedCoordinator.setOnMemoryWarning { [weak driverReg, weak browserRegistry] in
            await browserRegistry?.evictAllIdleForMemoryWarning()
            await driverReg?.evictIdleOnMemoryWarning()
        }
    }

    // MARK: - Startup Bootstrap

    /// Performs idempotent async startup wiring. Core storage/tool bootstrap and platform service
    /// startup are tracked independently so an early `waitUntilBootstrapped()` call from a view
    /// can NEVER prevent `PlatformCoordinator.start(...)` from running.
    func bootstrap(
        startPlatformServices: Bool = true,
        installFatalSignalHandlers: Bool = true,
        debugRPCPort: UInt16? = nil
    ) async {
        await ensureCoreBootstrapped()

        if startPlatformServices && !platformStarted {
            platformStarted = true
            await platformCoordinator.networkObserver.registerPersistentSyncTarget(
                tailscaleService,
                id: "tailscale"
            )
            await platformCoordinator.start(
                installFatalSignalHandlers: installFatalSignalHandlers,
                startDebugRPCOnPort: debugRPCPort
            )
            let tsService = tailscaleService
            Task {
                await tsService.startIfEnabled()
            }
        }
    }

    /// Synchronizes `BuiltInWebToolPlugin` inside `ToolRegistry` with the latest user switches.
    func syncBuiltInWebToolsRegistration() async {
        let settings = await webToolsSettingsStore.snapshot()
        do {
            try await toolRegistry.syncBuiltInWebTools(
                settings: settings,
                settingsProvider: webToolsSettingsStore,
                searchBackend: webSearchBackend,
                fetchBackend: webFetchBackend,
                browserBackend: browserActionExecutor
            )
        } catch {
            platformCoordinator.diagnostics.breadcrumbs.record(
                category: .diagnostics,
                severity: .warning,
                message: "Built-in web tools sync failed: \(error.localizedDescription)"
            )
        }
    }

    /// Awaits completion of core bootstrap (tools, Redactor sync, interrupted session reconciliation).
    func waitUntilBootstrapped() async {
        await ensureCoreBootstrapped()
    }

    private func ensureCoreBootstrapped() async {
        if let existingTask = coreBootstrapTask {
            await existingTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performCoreBootstrap()
        }
        coreBootstrapTask = task
        await task.value
    }

    private func performCoreBootstrap() async {
        // 0. Ensure unified workspaces/harness directory layout exists.
        try? storageLayout.ensureBaseDirectoriesExist()

        // 1. Register built-in core tools, built-in web tools plugin, and unified child-session subagent tool.
        do {
            try await toolRegistry.registerCoreTools(bashProvisioner: bashProvisioner)
            try await toolRegistry.registerSubagentTool(coordinator: subagentCoordinator)
            await syncBuiltInWebToolsRegistration()
        } catch {
            platformCoordinator.diagnostics.breadcrumbs.record(
                category: .diagnostics,
                severity: .error,
                message: "Tool registration error: \(error.localizedDescription)"
            )
        }

        // 2. Sync secrets into Redactor independently per store so one Keychain error never skips others.
        do {
            try await profileStore.syncRedactorFromVault()
        } catch {
            platformCoordinator.diagnostics.breadcrumbs.record(
                category: .diagnostics,
                severity: .warning,
                message: "LLM profile Redactor sync failed: \(error.localizedDescription)"
            )
        }
        await sshConfigStore.syncRedactorFromVault()
        await mcpServerStore.syncRedactorFromVault()
        await webToolsSettingsStore.syncRedactorFromVault()
        await refreshActiveLLMProviderConfiguration()

        // 3. Reconcile any active turns interrupted by a previous process kill.
        do {
            _ = try await sessionStore.reconcileInterruptedSessionsOnBoot()
        } catch {
            platformCoordinator.diagnostics.breadcrumbs.record(
                category: .orchestrator,
                severity: .warning,
                message: "Interrupted session reconciliation failed: \(error.localizedDescription)"
            )
        }
        _ = try? await pureChatStore.reconcileInterruptedChatsOnBoot()

        // 4. Attach core services and the active local Linux runtime to PlatformCoordinator.
        await runtimeRegistry.startLocalStateRelayIfNeeded()
        await platformCoordinator.attachSessionStore(sessionStore)
        await platformCoordinator.attachLocalRuntime(activeLocalRuntime)

        // 5. Connect enabled remote HTTP/SSE MCP servers asynchronously off the critical startup path.
        //    Local `stdio` MCP servers are deferred until Workspace access so staying on Pure Chat
        //    (`Chats` Tab) NEVER boots any local Linux kernel.
        let mcpServers = await mcpServerStore.allServers()
        if mcpServers.contains(where: { $0.isEnabled && !$0.transport.isStdio }) {
            let manager = self.mcpManager
            Task.detached(priority: .utility) {
                await manager.connectAllEnabled(includeStdio: false)
            }
        }
    }

    /// Connects enabled local `stdio` MCP servers on demand once the user enters Workspaces
    /// or boots the active local Linux engine.
    func connectLocalStdioMCPIfNeeded() async {
        guard activeLocalRuntime != nil else { return }
        let mcpServers = await mcpServerStore.allServers()
        guard mcpServers.contains(where: { $0.isEnabled && $0.transport.isStdio }) else { return }
        await mcpManager.connectEnabledLocalStdio()
    }

    // MARK: - LLM Provider Configuration Sync

    func refreshActiveLLMProviderConfiguration() async {
        let snapshot = await profileStore.snapshot()
        let activeContext = await profileStore.activeModelContext()
        let nextEndpoint: LLMEndpointConfiguration?
        let hasKey: Bool
        if let (profile, model) = activeContext {
            do {
                nextEndpoint = try profile.makeEndpointConfiguration(for: model.id)
                hasKey = (try? await profileStore.hasAPIKey(for: profile)) ?? false
            } catch {
                nextEndpoint = nil
                hasKey = false
            }
        } else {
            nextEndpoint = nil
            hasKey = false
        }

        llmProvider.updateConfiguration(endpoint: nextEndpoint, hasAPIKey: hasKey)

        // When model parameters or context compaction settings change, recycle idle cached built-in orchestrators
        // so the next turn builds with the updated configuration without disrupting active turns.
        if lastAppliedEndpoint != nextEndpoint || lastAppliedContextSettings != snapshot.contextSettings {
            lastAppliedEndpoint = nextEndpoint
            lastAppliedContextSettings = snapshot.contextSettings
            await driverRegistry.recycleBuiltInAndPureChatsAfterLLMConfigChange()
        }
    }

    // MARK: - Unified Workspace Discovery

    func allWorkspaces() throws -> [Workspace] {
        let local = try workspaceDirectoryStore.listLocalWorkspaces()
        let sshSnapshot = sshConfigStore.currentSnapshot
        let hostsByID = Dictionary(uniqueKeysWithValues: sshSnapshot.hosts.map { ($0.id, $0) })
        let remote = sshSnapshot.workspaces.map { entry in
            let host = hostsByID[entry.hostID]
            return Workspace(
                id: entry.workspaceID,
                name: entry.displayName,
                target: .ssh(hostID: entry.hostID, remotePath: entry.remotePath),
                defaultDriverID: entry.defaultDriverID,
                modifiedAt: entry.modifiedAt,
                sshHostLabel: host?.endpointLabel ?? host?.displayName
            )
        }
        return local + remote
    }

    // MARK: - Session & Agent Driver Lifecycle

    func sessionFileSystem(
        for sessionID: SessionID,
        workingDirectory: String = WorkspaceStorageLayout.workspacesGuestRoot
    ) -> any SessionFileSystem {
        let context = RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDirectory)
        if let runtime {
            return runtime.fileSystem(for: context)
        }
        return MountedRuntimeFileSystem(context: context, layout: storageLayout)
    }

    func sessionFileSystem(
        for sessionID: SessionID,
        runtimeID: RuntimeID,
        workingDirectory: String
    ) async throws -> any SessionFileSystem {
        if !runtimeID.isRemoteSSH {
            return sessionFileSystem(for: sessionID, workingDirectory: workingDirectory)
        }
        let targetRuntime = try await runtimeRegistry.runtime(for: runtimeID)
        if await !targetRuntime.currentState.isReady {
            try await targetRuntime.boot()
        }
        let context = RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDirectory)
        return targetRuntime.fileSystem(for: context)
    }

    func existingDriver(for sessionID: SessionID) -> (any AgentSessionDriver)? {
        driverRegistry.existingDriver(for: sessionID)
    }

    func existingOrchestrator(for sessionID: SessionID) -> AgentOrchestrator? {
        driverRegistry.existingOrchestrator(for: sessionID)
    }

    func driver(for sessionID: SessionID) async throws -> any AgentSessionDriver {
        await waitUntilBootstrapped()
        let initialProjection = try await sessionStore.projection(for: sessionID)
        let targetRuntimeID = initialProjection?.activeRuntimeID ?? activeLocalRuntimeID ?? .defaultLocal
        let isLocalRoute = runtimeRegistry.route(for: targetRuntimeID) == .local
        let expectedLocalGen: UInt64? = isLocalRoute ? runtimeRegistry.currentLocalGeneration : nil

        return try await driverRegistry.driver(
            for: sessionID,
            localGeneration: expectedLocalGen
        ) { [weak self] in
            guard let self else {
                throw AppContainerError.runtimeUnavailable("AppContainer deallocated.")
            }
            let projection = try await self.sessionStore.projection(for: sessionID)
            let resolvedTargetID = projection?.activeRuntimeID ?? self.activeLocalRuntimeID ?? .defaultLocal
            let targetDriverID = projection?.agentDriverID ?? .builtIn
            let (targetRuntime, resolvedLocalGen) = try await self.runtimeRegistry.resolveSessionRuntime(for: resolvedTargetID)
            if let expectedLocalGen, let resolvedLocalGen, expectedLocalGen != resolvedLocalGen {
                throw AppContainerError.runtimeUnavailable("Local Linux runtime generation changed while initializing session.")
            }

            if !resolvedTargetID.isRemoteSSH {
                try self.storageLayout.ensureSessionAuxiliaryDirectoriesExist(for: sessionID)
                if let ownerID = projection?.isolatedOwnerSessionID {
                    try self.storageLayout.ensureIsolatedChatDirectoryExists(for: ownerID)
                }
            }

            switch targetDriverID {
            case .builtIn:
                let endpoint = self.llmProvider.activeEndpoint
                let contextSettings = await self.profileStore.snapshot().contextSettings
                let effectiveContextEngine: ContextEngine
                let orchestratorConfig: AgentOrchestratorConfiguration
                if let endpoint {
                    effectiveContextEngine = ContextEngine(
                        sessionStore: self.sessionStore,
                        planStore: self.planStore,
                        processRegistry: self.processRegistry,
                        hookPipeline: self.hookPipeline,
                        redactor: nil,
                        summarizer: LLMCompactionSummarizer(provider: self.llmProvider),
                        mediaCache: self.mediaCache,
                        configuration: ContextEngineConfiguration(
                            contextWindowTokens: endpoint.contextWindowTokens,
                            autoCompactionEnabled: contextSettings.autoCompactionEnabled,
                            compactionHighWatermarkRatio: contextSettings.compactionHighWatermarkRatio,
                            reservedOutputTokens: endpoint.maxOutputTokens,
                            enablePromptCaching: endpoint.enablePromptCaching
                        )
                    )
                    orchestratorConfig = AgentOrchestratorConfiguration(
                        maxOutputTokens: endpoint.maxOutputTokens,
                        temperature: endpoint.temperature,
                        reasoning: endpoint.reasoning
                    )
                } else {
                    effectiveContextEngine = self.contextEngine
                    orchestratorConfig = AgentOrchestratorConfiguration()
                }
                return AgentOrchestrator(
                    sessionID: sessionID,
                    runtime: targetRuntime,
                    llmProvider: self.llmProvider,
                    contextEngine: effectiveContextEngine,
                    toolExecutionEngine: self.toolExecutionEngine,
                    sessionStore: self.sessionStore,
                    planStore: self.planStore,
                    processRegistry: self.processRegistry,
                    hookPipeline: self.hookPipeline,
                    redactor: nil,
                    configuration: orchestratorConfig,
                    titleGenerator: SessionTitleGenerator()
                )
            case .acp(let profileID):
                return try self.makeDirectACPDriver(
                    sessionID: sessionID,
                    profileID: profileID,
                    runtimeID: resolvedTargetID,
                    runtime: targetRuntime,
                    workingDirectory: projection?.workingDirectory ?? RuntimeSessionContext.defaultWorkingDirectory
                )
            }
        }
    }

    /// Creates or retrieves an in-memory `DirectACPAgentDriver` for an unpersisted draft ACP session
    /// so `initialize` + `session/new` warmup can expose models/modes/commands before the first prompt.
    /// Once the draft is materialized into SQLite with the same `sessionID`, `driver(for:)` reuses
    /// this exact warmed-up instance without re-spawning the remote subprocess.
    func draftACPDriver(
        sessionID: SessionID,
        profileID: UUID,
        runtimeID: RuntimeID,
        workingDirectory: String
    ) async throws -> any AgentSessionDriver {
        await waitUntilBootstrapped()
        return try await driverRegistry.driver(for: sessionID, syncWithStore: false) { [weak self] in
            guard let self else {
                throw AppContainerError.runtimeUnavailable("AppContainer deallocated.")
            }
            let targetRuntime = try await self.runtimeRegistry.runtime(for: runtimeID)
            return try self.makeDirectACPDriver(
                sessionID: sessionID,
                profileID: profileID,
                runtimeID: runtimeID,
                runtime: targetRuntime,
                workingDirectory: workingDirectory
            )
        }
    }

    /// Evicts and disconnects any cached session driver (used when discarding or switching draft ACP sessions).
    func evictSessionDriver(_ sessionID: SessionID, force: Bool = true) async {
        try? await driverRegistry.evictSession(sessionID, force: force)
    }

    private func makeDirectACPDriver(
        sessionID: SessionID,
        profileID: UUID,
        runtimeID: RuntimeID,
        runtime: any ExecutionRuntime,
        workingDirectory: String
    ) throws -> DirectACPAgentDriver {
        guard let hostID = runtimeID.sshHostID else {
            throw AppContainerError.runtimeUnavailable(
                "Remote ACP agents require an SSH host runtime. Switch this session's agent driver to Built-in Agent."
            )
        }
        guard let profile = self.sshConfigStore.acpAgent(id: profileID, on: hostID) else {
            let hostName = self.sshConfigStore.host(id: hostID)?.displayName ?? hostID.uuidString
            throw AppContainerError.runtimeUnavailable(
                "ACP agent profile is no longer configured on '\(hostName)'. Switch this session's agent driver or configure it in Settings > SSH Hosts > \(hostName)."
            )
        }
        return DirectACPAgentDriver(
            sessionID: sessionID,
            profile: profile,
            runtime: runtime,
            sessionStore: self.sessionStore,
            planStore: self.planStore,
            secretVault: self.secretVault,
            redactor: nil,
            mediaCache: self.mediaCache,
            initialWorkingDirectory: workingDirectory
        )
    }

    func orchestrator(for sessionID: SessionID) async throws -> AgentOrchestrator {
        let resolved = try await driver(for: sessionID)
        guard let orchestrator = resolved as? AgentOrchestrator else {
            throw AppContainerError.runtimeUnavailable(
                "Session '\(sessionID)' uses an external ACP driver rather than the built-in agent orchestrator."
            )
        }
        return orchestrator
    }

    func createSession(
        id: SessionID = SessionID(),
        title: String = "",
        titleSource: SessionTitleSource? = nil,
        runtimeID: RuntimeID? = nil,
        workingDirectory: String = WorkspaceStorageLayout.workspacesGuestRoot,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        agentDriverID: AgentDriverID = .builtIn
    ) async throws -> SessionProjection {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitleSource = titleSource ?? (trimmed.isEmpty ? .untitled : .user)
        let effectiveTitle = resolvedTitleSource == .untitled ? "" : trimmed
        let resolvedRuntimeID = runtimeID ?? runtime?.descriptor.id ?? .defaultLocal
        let normalizedDir = GuestPathResolver.normalizeLexicalAbsolutePath(workingDirectory)

        var newlyCreatedIsolatedOwnerID: SessionID?
        switch workspaceBinding {
        case .isolated(let ownerSessionID):
            guard !resolvedRuntimeID.isRemoteSSH, agentDriverID.isBuiltIn else {
                throw AppContainerError.isolatedSessionRequiresLocalBuiltInRuntime
            }
            guard ownerSessionID == id else {
                throw AppContainerError.invalidIsolatedSessionConfiguration(
                    "Top-level isolated session '\(id)' must own its own isolated directory."
                )
            }
            let expectedRoot = WorkspaceStorageLayout.isolatedChatGuestPath(for: ownerSessionID)
            let expectedPrefix = expectedRoot + "/"
            guard normalizedDir == expectedRoot || normalizedDir.hasPrefix(expectedPrefix) else {
                throw AppContainerError.invalidIsolatedSessionConfiguration(
                    "Isolated session working directory '\(normalizedDir)' must reside inside '\(expectedRoot)'."
                )
            }
            let hostDir = storageLayout.isolatedChatDirectory(for: ownerSessionID)
            let existedBefore = FileManager.default.fileExists(atPath: hostDir.path)
            _ = try storageLayout.ensureIsolatedChatDirectoryExists(for: ownerSessionID)
            if !existedBefore {
                newlyCreatedIsolatedOwnerID = ownerSessionID
            }
            _ = try storageLayout.ensureWorkspaceDirectoryExists(at: normalizedDir)
        case .shared:
            if !resolvedRuntimeID.isRemoteSSH {
                _ = try? storageLayout.ensureWorkspaceDirectoryExists(at: normalizedDir)
            }
        }

        let projection: SessionProjection
        do {
            projection = try await sessionStore.createSession(
                id: id,
                title: effectiveTitle,
                titleSource: resolvedTitleSource,
                activeRuntimeID: resolvedRuntimeID,
                workingDirectory: normalizedDir,
                workspaceBinding: workspaceBinding,
                agentDriverID: agentDriverID
            )
        } catch {
            if let ownerToClean = newlyCreatedIsolatedOwnerID {
                storageLayout.removeIsolatedChatDirectory(for: ownerToClean)
            }
            throw error
        }
        if !resolvedRuntimeID.isRemoteSSH {
            try storageLayout.ensureSessionAuxiliaryDirectoriesExist(for: projection.sessionID)
        }
        return projection
    }

    func createIsolatedSession(
        id: SessionID = SessionID(),
        title: String = "",
        titleSource: SessionTitleSource? = nil
    ) async throws -> SessionProjection {
        try await createSession(
            id: id,
            title: title,
            titleSource: titleSource,
            runtimeID: runtime?.descriptor.id ?? .defaultLocal,
            workingDirectory: WorkspaceStorageLayout.isolatedChatGuestPath(for: id),
            workspaceBinding: .isolated(ownerSessionID: id),
            agentDriverID: .builtIn
        )
    }

    /// Forks a session at `throughEventID` into a brand-new standalone session.
    /// - Shared sessions share the same `workingDirectory` and clone auxiliary directories via APFS CoW.
    /// - Isolated sessions APFS CoW-clone `/var/harness/chats/<src>` into `/var/harness/chats/<dst>` and
    ///   rewrite event/workingDirectory references atomically.
    func forkSession(
        from sourceSessionID: SessionID,
        throughEventID: UUID,
        title: String? = nil
    ) async throws -> SessionProjection {
        if let driver = driverRegistry.existingDriver(for: sourceSessionID),
           driver.currentSnapshot.phase.isExecuting {
            throw OrchestratorError.notIdleForMutation(
                operation: "forkSession",
                currentPhase: driver.currentSnapshot.phase
            )
        }

        guard let sourceProjection = try await sessionStore.projection(for: sourceSessionID) else {
            throw SessionStoreError.sessionNotFound(sourceSessionID)
        }
        let isLocal = !(sourceProjection.activeRuntimeID ?? .defaultLocal).isRemoteSSH
        let newSessionID = SessionID()
        var rewrites: [(from: String, to: String)] = []
        var createdIsolatedDir = false
        let targetBinding: SessionWorkspaceBinding

        if isLocal, case .isolated(let sourceOwnerID) = sourceProjection.workspaceBinding {
            targetBinding = .isolated(ownerSessionID: newSessionID)
            _ = try storageLayout.cloneIsolatedChatDirectory(from: sourceOwnerID, to: newSessionID)
            createdIsolatedDir = true
            rewrites.append((
                from: WorkspaceStorageLayout.isolatedChatGuestPath(for: sourceOwnerID),
                to: WorkspaceStorageLayout.isolatedChatGuestPath(for: newSessionID)
            ))
        } else {
            targetBinding = sourceProjection.workspaceBinding
        }

        if isLocal {
            do {
                let cloned = try storageLayout.cloneSessionAuxiliaryDirectories(
                    from: sourceSessionID,
                    to: newSessionID
                )
                if cloned.clonedAttachments {
                    rewrites.append((
                        from: "\(WorkspaceStorageLayout.attachmentsGuestRoot)/\(sourceSessionID.uuidString)",
                        to: "\(WorkspaceStorageLayout.attachmentsGuestRoot)/\(newSessionID.uuidString)"
                    ))
                }
                if cloned.clonedOffloads {
                    rewrites.append((
                        from: "\(WorkspaceStorageLayout.offloadsGuestRoot)/\(sourceSessionID.uuidString)",
                        to: "\(WorkspaceStorageLayout.offloadsGuestRoot)/\(newSessionID.uuidString)"
                    ))
                }
            } catch {
                if createdIsolatedDir {
                    storageLayout.removeIsolatedChatDirectory(for: newSessionID)
                }
                throw error
            }
        }

        do {
            let forked = try await sessionStore.forkSession(
                from: sourceSessionID,
                throughEventID: throughEventID,
                newSessionID: newSessionID,
                title: title,
                targetWorkspaceBinding: targetBinding,
                pathRewrites: rewrites
            )
            if isLocal {
                try storageLayout.ensureSessionAuxiliaryDirectoriesExist(for: forked.sessionID)
            }
            return forked
        } catch {
            if isLocal {
                storageLayout.removeSessionAuxiliaryDirectories(for: newSessionID)
                if createdIsolatedDir {
                    storageLayout.removeIsolatedChatDirectory(for: newSessionID)
                }
            }
            throw error
        }
    }

    /// Atomically promotes a top-level local isolated session (`/var/harness/chats/<sid>`) into a
    /// persistent shared workspace folder (`/workspaces/<name>`), updating parent and subagent rows
    /// in a single SQLite transaction with deterministic filesystem rollback on failure.
    @discardableResult
    func promoteIsolatedSession(
        _ sessionID: SessionID,
        toWorkspaceNamed rawName: String
    ) async throws -> (workspace: WorkspaceFolder, session: SessionProjection) {
        guard let projection = try await sessionStore.projection(for: sessionID) else {
            throw SessionStoreError.sessionNotFound(sessionID)
        }
        guard !projection.isSubagent, projection.ownsIsolatedDirectory else {
            throw AppContainerError.sessionCannotBePromoted(
                String(localized: "Only isolated sessions can be saved as a workspace.")
            )
        }
        guard !(projection.activeRuntimeID ?? .defaultLocal).isRemoteSSH else {
            throw AppContainerError.isolatedSessionRequiresLocalBuiltInRuntime
        }
        if let driver = driverRegistry.existingDriver(for: sessionID),
           driver.currentSnapshot.phase.isExecuting {
            throw AppContainerError.sessionCannotBePromoted(
                String(localized: "Stop the running session before saving it as a workspace.")
            )
        }
        if await subagentCoordinator.hasActiveSubagents(for: sessionID) {
            throw AppContainerError.sessionCannotBePromoted(
                String(localized: "Wait for active subagents to finish before saving this session as a workspace.")
            )
        }

        try await driverRegistry.evictSession(sessionID, force: false)
        let children = (try? await sessionStore.childSessions(for: sessionID)) ?? []
        await processRegistry.terminateAll(for: sessionID)
        await fileEditGuard.clearTrackedSnapshots(for: sessionID)
        for child in children {
            await processRegistry.terminateAll(for: child.sessionID)
            await fileEditGuard.clearTrackedSnapshots(for: child.sessionID)
        }

        let moved: IsolatedChatPromotionResult
        do {
            moved = try storageLayout.promoteIsolatedChatDirectory(
                for: sessionID,
                toWorkspaceNamed: rawName
            )
        } catch let promoErr as IsolatedChatPromotionError {
            switch promoErr {
            case .invalidWorkspaceName(let raw):
                throw WorkspaceDirectoryError.invalidName(raw)
            case .workspaceAlreadyExists(let name):
                throw WorkspaceDirectoryError.alreadyExists(name)
            case .ioFailure:
                throw promoErr
            }
        }

        do {
            let updatedSession = try await sessionStore.promoteIsolatedSession(
                sessionID,
                toWorkspaceID: Workspace.localWorkspaceID(folderName: moved.folderName),
                toRootDirectory: moved.guestPath
            )
            let folder = WorkspaceFolder(
                name: moved.folderName,
                guestPath: moved.guestPath,
                hostURL: moved.hostURL,
                modifiedAt: Date()
            )
            return (folder, updatedSession)
        } catch {
            storageLayout.rollbackPromotedIsolatedChatDirectory(moved, backTo: sessionID)
            throw error
        }
    }

    @discardableResult
    func renameWorkspaceFolder(named oldName: String, to newName: String) async throws -> WorkspaceFolder {
        let oldGuestPath = storageLayout.workspaceGuestPath(named: oldName)
        if isAnyActiveLocalSessionInside(oldGuestPath) {
            throw WorkspaceDirectoryError.workspaceInUse(oldName)
        }
        let renamed = try workspaceDirectoryStore.renameWorkspace(named: oldName, to: newName)
        _ = try await sessionStore.remapWorkingDirectory(
            from: oldGuestPath,
            to: renamed.guestPath,
            runtimeScope: .localOnly,
            workspaceIDRemap: .set(Workspace.localWorkspaceID(folderName: renamed.name))
        )
        for driver in driverRegistry.allDrivers().values {
            _ = try? await driver.syncFromStore()
        }
        return renamed
    }

    func deleteWorkspaceFolder(named name: String) async throws {
        let targetGuestPath = storageLayout.workspaceGuestPath(named: name)
        if isAnyActiveLocalSessionInside(targetGuestPath) {
            throw WorkspaceDirectoryError.workspaceInUse(name)
        }
        try workspaceDirectoryStore.deleteWorkspace(named: name)
        _ = try await sessionStore.remapWorkingDirectory(
            from: targetGuestPath,
            to: WorkspaceStorageLayout.workspacesGuestRoot,
            runtimeScope: .localOnly,
            workspaceIDRemap: .set(nil),
            collapseSubpaths: true
        )
        for driver in driverRegistry.allDrivers().values {
            _ = try? await driver.syncFromStore()
        }
    }

    private func isAnyActiveLocalSessionInside(_ guestPrefix: String) -> Bool {
        let prefix = guestPrefix.hasSuffix("/") ? guestPrefix : "\(guestPrefix)/"
        for driver in driverRegistry.allDrivers().values {
            let snap = driver.currentSnapshot
            guard snap.phase.isExecuting else { continue }
            guard !driver.runtimeID.isRemoteSSH else { continue }
            let cwd = GuestPathResolver.normalizeLexicalAbsolutePath(snap.workingDirectory)
            if cwd == guestPrefix || cwd.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    func renameSession(_ sessionID: SessionID, title: String) async throws -> SessionProjection {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = trimmed.isEmpty ? "Untitled Session" : trimmed
        return try await sessionStore.renameSession(sessionID, title: effectiveTitle)
    }

    /// Switches a persisted session's agent driver (e.g. recovering an orphaned ACP session)
    /// and evicts any cached driver instance for that session.
    @discardableResult
    func updateSessionDriver(_ driverID: AgentDriverID, for sessionID: SessionID) async throws -> SessionProjection {
        try await driverRegistry.evictSession(sessionID, force: false)
        return try await sessionStore.updateAgentDriverID(driverID, for: sessionID, clearExternalSessionID: true)
    }

    func deleteSession(_ sessionID: SessionID, removeAuxiliaryDirectories: Bool = true) async throws {
        try await driverRegistry.evictSession(sessionID, force: false)

        let projection = try? await sessionStore.projection(for: sessionID)
        let targetRuntimeID = projection?.activeRuntimeID ?? .defaultLocal
        let targetRuntime = await runtimeRegistry.existingRuntime(for: targetRuntimeID)

        let childSessions = (try? await sessionStore.childSessions(for: sessionID)) ?? []
        await subagentCoordinator.cancelSubagents(for: sessionID, reason: "Session deleted")
        for child in childSessions {
            await processRegistry.terminateAll(for: child.sessionID)
            await fileEditGuard.clearTrackedSnapshots(for: child.sessionID)
            await loopDetector.reset(sessionID: child.sessionID)
            browserTabPoolRegistry.releaseSession(child.sessionID)
            let childRuntime = await runtimeRegistry.existingRuntime(for: child.activeRuntimeID ?? targetRuntimeID)
            await childRuntime?.releaseSession(child.sessionID)
        }

        await processRegistry.terminateAll(for: sessionID)
        await fileEditGuard.clearTrackedSnapshots(for: sessionID)
        await loopDetector.reset(sessionID: sessionID)
        browserTabPoolRegistry.releaseSession(sessionID)
        await targetRuntime?.releaseSession(sessionID)
        try await sessionStore.deleteSession(sessionID)

        // Delete session-owned local auxiliary directories (attachments/offloads) for local sessions,
        // and remove the isolated per-session directory ONLY when this session directly owns it
        // (subagents inherit `ownerSessionID != sessionID`, and shared `/workspaces/*` folders are never removed).
        if removeAuxiliaryDirectories && !targetRuntimeID.isRemoteSSH {
            for child in childSessions {
                storageLayout.removeSessionAuxiliaryDirectories(for: child.sessionID)
            }
            storageLayout.removeSessionAuxiliaryDirectories(for: sessionID)
            if projection?.ownsIsolatedDirectory == true {
                storageLayout.removeIsolatedChatDirectory(for: sessionID)
            }
        }
    }

    /// Deletes an SSH host in strict race-free order:
    /// 1. Remove from `SSHConfigStore` first so no concurrent caller can recreate an adapter for it.
    /// 2. Cancel & evict drivers + background processes targeting the host.
    /// 3. Shut down & evict the multiplexed `SSHRuntimeAdapter` (which notifies `TerminalSessionManager`).
    func deleteSSHHost(_ hostID: SSHHostID) async throws {
        try await sshConfigStore.deleteHost(id: hostID)
        await invalidateSSHHost(hostID)
    }

    /// Cancels active turns, disconnects cached drivers, terminates background processes, and shuts down
    /// the multiplexed `SSHRuntimeAdapter` for `hostID`.
    func invalidateSSHHost(_ hostID: SSHHostID) async {
        await driverRegistry.invalidateHost(hostID)
        await processRegistry.terminateAll(forRuntime: .ssh(hostID: hostID))
        await runtimeRegistry.invalidateSSHRuntime(for: hostID)
    }

    /// Invalidates every SSH host currently referencing `keyID` (e.g. after rotating that key's PEM).
    func invalidateSSHHostsUsingKey(_ keyID: SSHKeyID) async {
        let affectedHosts = sshConfigStore.hostsUsingKey(id: keyID)
        for host in affectedHosts {
            await invalidateSSHHost(host.id)
        }
    }

    /// Cancels active turns, disconnects, and evicts all `DirectACPAgentDriver`s using `profileID`.
    func invalidateExternalAgent(profileID: UUID) async {
        await driverRegistry.invalidateExternalAgent(profileID: profileID)
    }

    func activeOrchestratorCacheMetrics() -> [SessionID: SessionCacheMetrics] {
        driverRegistry.activeCacheMetrics()
    }

    // MARK: - Pure Chat Lifecycle (Independent of Linux Runtime & Agent Tools)

    func existingPureChatEngine(for chatID: PureChatID) -> PureChatEngine? {
        driverRegistry.existingPureChatEngine(for: chatID)
    }

    func pureChatEngine(for chatID: PureChatID) async throws -> PureChatEngine {
        await waitUntilBootstrapped()
        return try await driverRegistry.pureChatEngine(for: chatID) { [weak self] in
            guard let self else {
                throw AppContainerError.runtimeUnavailable("AppContainer deallocated.")
            }
            let endpoint = self.llmProvider.activeEndpoint
            let config = PureChatEngineConfiguration(
                baseSystemPrompt: PureChatEngineConfiguration.defaultSystemPrompt,
                maxOutputTokens: endpoint?.maxOutputTokens,
                temperature: endpoint?.temperature,
                reasoning: endpoint?.reasoning ?? .disabled,
                enablePromptCaching: endpoint?.enablePromptCaching ?? true,
                contextWindowTokens: endpoint?.contextWindowTokens ?? 128_000
            )
            return PureChatEngine(
                chatID: chatID,
                llmProvider: self.llmProvider,
                store: self.pureChatStore,
                redactor: nil,
                toolExecutor: self.remoteMCPToolExecutor,
                storageLayout: self.storageLayout,
                mediaCache: self.mediaCache,
                configuration: config,
                titleGenerator: SessionTitleGenerator()
            )
        }
    }

    func createPureChat(
        id: PureChatID = PureChatID(),
        title: String = "",
        titleSource: SessionTitleSource? = nil,
        systemPrompt: String? = nil
    ) async throws -> PureChatSummary {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitleSource = titleSource ?? (trimmed.isEmpty ? .untitled : .user)
        let effectiveTitle = resolvedTitleSource == .untitled ? "" : trimmed
        return try await pureChatStore.createChat(
            id: id,
            title: effectiveTitle,
            titleSource: resolvedTitleSource,
            systemPrompt: systemPrompt
        )
    }

    func renamePureChat(_ chatID: PureChatID, title: String) async throws -> PureChatSummary {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = trimmed.isEmpty ? "Untitled Chat" : trimmed
        return try await pureChatStore.renameChat(chatID, title: effectiveTitle)
    }

    func forkPureChat(
        from sourceChatID: PureChatID,
        throughMessageID: UUID,
        title: String? = nil
    ) async throws -> PureChatSummary {
        if let engine = driverRegistry.existingPureChatEngine(for: sourceChatID),
           engine.currentSnapshot.phase.isExecuting {
            throw PureChatError.notIdleForMutation(operation: "fork")
        }
        let newChatID = PureChatID()
        let cloned = try storageLayout.clonePureChatAttachments(
            from: sourceChatID.rawValue,
            to: newChatID.rawValue
        )
        do {
            return try await pureChatStore.forkChat(
                from: sourceChatID,
                throughMessageID: throughMessageID,
                newChatID: newChatID,
                title: title
            )
        } catch {
            if cloned {
                storageLayout.removePureChatAttachments(for: newChatID.rawValue)
            }
            throw error
        }
    }

    func deletePureChat(_ chatID: PureChatID) async throws {
        try await driverRegistry.evictPureChat(chatID)
        try await pureChatStore.deleteChat(chatID)
        storageLayout.removePureChatAttachments(for: chatID.rawValue)
    }

    func shutdown() async {
        coreBootstrapTask?.cancel()
        coreBootstrapTask = nil
        await mcpManager.disconnectAll()
        await driverRegistry.shutdownAll()
        await processRegistry.terminateAll()
        await platformCoordinator.stop()
        await runtimeRegistry.shutdownAll()
        await tailscaleService.shutdown()
        try? await sessionStore.close()
        try? await pureChatStore.close()
    }
}
