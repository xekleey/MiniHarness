import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import os

/// Production `ExecutionRuntime` adapter backed by Microterm / TinyARM Wasm (`tinyarm.wasm` + `tinyarm-jit.js` + SMP)
/// running a single built-in **Debian 13 Trixie Slim (Linux 7.4 AArch64, glibc, `.bash`)** environment inside an
/// isolated iOS 26.0+ `WKWebView` WebContent process with:
/// - Capability-prefixed loopback HTTP (`MicrotermAssetServer` + `WebKitHTTPAssetPolicy`)
/// - Dual-channel MHRC v1 WebSocket transport (`hvc0` Control + `hvc1` Data/PTY)
/// - Pure-C99 zero-patch lwIP 2.2.1 L2 NAT/DHCP/DNS proxy (`MicrotermL2NetworkProxy` + `LibLwIPNet.xcframework`)
/// - Generation-guarded sparse `data.ext4` (`MicrotermSparseDiskStore`)
/// - Capability-handle `openat`/`O_NOFOLLOW` WASI 9P2000.L host mounts (`MicrotermWasiFSHandler`)
/// - Pull-based `BoundedCreditLedger` process & PTY streaming (`MicrotermRunningExecution` / `MicrotermPTYSession`)
///
/// Zero Go runtime. Zero silent fallback. Explicitly does NOT conform to
/// `RuntimeKernelMemoryBridge`, `NativeOffloadCapable`, or `PortForwardCapable`.
actor MicrotermRuntimeAdapter: ExecutionRuntime, InteractiveTerminalRuntime, MountableRuntime, SnapshotableRuntime, RuntimeEnvironmentManageable, PackageMirrorConfigurable, ContainerDNSConfigurable, RuntimeNetworkSyncCapable, RuntimeStopReasonTrackable, BackgroundExecutionCapabilityReporting, RuntimeInstanceLifecycleReporting {
    /// Guest Linux RAM, uniform across devices.
    ///
    /// The binding constraint is the per-process Jetsam limit of the `WKWebView` WebContent process, not
    /// device RAM: field tests show 12 GB iPhones get WebContent killed once guest usage reaches ~1 GiB
    /// (plus TinyARM heap, Wasm JIT code, and Worker overhead). Larger budgets only move the failure from a
    /// recoverable in-guest OOM kill to a full WebContent termination.
    static let guestMemoryMiB: Int = 1024
    /// Wasm linear memory headroom reserved for TinyARM's own heap, stacks, and buffers beyond guest RAM.
    static let wasmHeadroomMiB: Int = 256
    static let maxWasmPages: Int = (guestMemoryMiB + wasmHeadroomMiB) * 16
    static let guestRAMBudgetBytes: Int64 = Int64(guestMemoryMiB) * 1024 * 1024
    static let defaultSMPCores: Int = 2
    static let defaultGuestDNSServer: String = "10.0.2.2"
    private static let logger = Logger(subsystem: "dev.miniharness.app", category: "RuntimeMicroterm")

    /// Crash-loop breaker for automatic recovery after unexpected guest termination.
    private static let maxRecoveriesPerWindow = 3
    private static let recoveryWindow: Duration = .seconds(60)

    enum BootStage: String, Sendable {
        case idle
        case httpReady
        case wsReady
        case webkitLaunched
        case hostLoaded
        case wsConnected
        case wasmCompiled
        case vmStarted
        case guestdReady
        case controlProbeOK
        case ready
    }

    nonisolated let descriptor = RuntimeDescriptor(
        id: .localMicroterm,
        displayName: "Local Linux (Microterm)",
        architecture: "aarch64",
        osSummary: "Debian 13 (Trixie · Linux 7.4)",
        shellDialect: .bash,
        capabilities: [.interactivePTY, .backgroundProcesses, .bindMount, .snapshot]
    )

    nonisolated let storageLayout: WorkspaceStorageLayout
    nonisolated let rootfsDirectoryURL: URL
    nonisolated let workspacesDirectoryURL: URL
    nonisolated let guestTempDirectoryURL: URL? = nil
    nonisolated let shutdownCapability: RuntimeShutdownCapability = .cleanProcessTeardown

    private nonisolated let rootBackupDirectoryURL: URL
    private nonisolated let rootBackupArchiveURL: URL
    private nonisolated let rootBackupMetadataURL: URL
    private nonisolated let freshInstallFlagURL: URL
    private nonisolated let assetBundleOverrideURL: URL?
    private nonisolated let bridgeBundleOverrideURL: URL?

    private nonisolated let broadcaster = StateBroadcaster<RuntimeState>(initialState: .uninitialized)
    private nonisolated let diskStore: MicrotermSparseDiskStore
    private nonisolated let rootfsStore: MicrotermReadOnlyImageStore
    private nonisolated let wasiFS: MicrotermWasiFSHandler
    private nonisolated let streamTable = StreamDispatchTable()
    private nonisolated let bootLogBuffer = OSAllocatedUnfairLock<[String]>(initialState: [])
    private nonisolated let bootStageBox = OSAllocatedUnfairLock<BootStage>(initialState: .idle)

    nonisolated var currentBootStage: BootStage {
        bootStageBox.withLock { $0 }
    }

    nonisolated func recentBootLogs() -> [String] {
        bootLogBuffer.withLock { $0 }
    }

    private nonisolated func recordBootStage(_ stage: BootStage, detail: String? = nil) {
        bootStageBox.withLock { $0 = stage }
        if let detail, !detail.isEmpty {
            appendBootLog("[stage:\(stage.rawValue)] \(detail)")
        } else {
            appendBootLog("[stage:\(stage.rawValue)]")
        }
    }

    private nonisolated func appendBootLog(_ line: String) {
        print("[MT-DIAG] \(line)")
        if line.contains("[stage:hostLoaded]") {
            bootStageBox.withLock { if $0 == .webkitLaunched { $0 = .hostLoaded } }
        } else if line.contains("[stage:wsConnected]") {
            bootStageBox.withLock { $0 = .wsConnected }
        } else if line.contains("[stage:wasmCompiled]") {
            bootStageBox.withLock { $0 = .wasmCompiled }
        } else if line.contains("[stage:vmStarted]") {
            bootStageBox.withLock { $0 = .vmStarted }
        }
        bootLogBuffer.withLock { logs in
            logs.append(line)
            if logs.count > 200 {
                logs.removeFirst(logs.count - 200)
            }
        }
    }

    private let dnsSettingsStore: ContainerDNSSettingsStore
    private let mirrorStore: MirrorConfigurationStore
    private let environmentStore: LocalEnvironmentStore
    private let tailscaleService: TailscaleService?
    private let redactor: Redactor?

    private var activeGeneration: UInt64 = 0
    private var inFlightBootTask: Task<Void, Error>?
    private var inFlightBootToken: UUID?
    private var inFlightResumeTask: Task<Void, Error>?
    private var inFlightResumeToken: UUID?
    private var recoveryTask: Task<Void, Error>?
    private var recoveryToken: UUID?
    private var recentRecoveryInstants: [ContinuousClock.Instant] = []
    /// Host foreground activity, pushed by `BackgroundLifecycleManager` via `hostActivityDidChange`.
    /// A WKWebView cannot be cold-booted while the host scene is backgrounded.
    private var isHostForegroundActive = true
    private var unexpectedTerminationCount: UInt64 = 0
    private var latestUnexpectedTermination: RuntimeTerminationRecord?
    private var recordedStopReason: RuntimeStopReason?
    private var activeCapabilityTokens: [String] = []

    private var assetBundle: MicrotermAssetBundle?
    private var bridgeAssets: MicrotermBridgeAssets?
    private var httpServer: MicrotermAssetServer?
    private var transport: MicrotermDualChannelTransport?
    private var l2NetworkProxy: MicrotermL2NetworkProxy?
    private var webViewHost: WebKitRuntimeHost?
    private var eventBridge: EventBridge?
    private var bridgeReadyWaiter: (generation: UInt64, continuation: CheckedContinuation<Void, Error>)?
    private var dynamicMountCounter: Int = 0
    private var dynamicMountsByGuestPath: [String: (name: String, spec: BindMountSpec)] = [:]
    private var lastSnapshotInfo: RuntimeSnapshotInfo?

    // MARK: - Lock-Protected High-Throughput Stream Table

    private final class StreamDispatchTable: @unchecked Sendable {
        private struct State {
            var nextStreamID: UInt32 = 1
            var processes: [UInt32: MicrotermRunningExecution] = [:]
            var ptys: [UInt32: MicrotermPTYSession] = [:]
        }

        private let lock = OSAllocatedUnfairLock(initialState: State())

        func allocateStreamID() -> UInt32 {
            lock.withLock { state in
                let id = state.nextStreamID
                state.nextStreamID &+= 1
                if state.nextStreamID == 0 { state.nextStreamID = 1 }
                return id
            }
        }

        func registerProcess(_ exec: MicrotermRunningExecution) {
            lock.withLock { $0.processes[exec.streamID] = exec }
        }

        func removeProcess(streamID: UInt32) -> MicrotermRunningExecution? {
            lock.withLock { $0.processes.removeValue(forKey: streamID) }
        }

        func process(streamID: UInt32) -> MicrotermRunningExecution? {
            lock.withLock { $0.processes[streamID] }
        }

        func processes(for sessionID: SessionID) -> [MicrotermRunningExecution] {
            lock.withLock { $0.processes.values.filter { $0.handle.sessionID == sessionID } }
        }

        func registerPTY(_ pty: MicrotermPTYSession) {
            lock.withLock { $0.ptys[pty.streamID] = pty }
        }

        func removePTY(streamID: UInt32) -> MicrotermPTYSession? {
            lock.withLock { $0.ptys.removeValue(forKey: streamID) }
        }

        func pty(streamID: UInt32) -> MicrotermPTYSession? {
            lock.withLock { $0.ptys[streamID] }
        }

        func ptys(for sessionID: SessionID) -> [MicrotermPTYSession] {
            lock.withLock { $0.ptys.values.filter { $0.sessionID == sessionID } }
        }

        func drainAll() -> (processes: [MicrotermRunningExecution], ptys: [MicrotermPTYSession]) {
            lock.withLock { state in
                let procs = Array(state.processes.values)
                let ptys = Array(state.ptys.values)
                state.processes.removeAll()
                state.ptys.removeAll()
                return (procs, ptys)
            }
        }
    }

    // MARK: - Synchronous Transport Delegate Bridge

    private final class EventBridge: MicrotermTransportDelegate, @unchecked Sendable {
        weak var owner: MicrotermRuntimeAdapter?
        let streamTable: StreamDispatchTable

        init(owner: MicrotermRuntimeAdapter, streamTable: StreamDispatchTable) {
            self.owner = owner
            self.streamTable = streamTable
        }

        func microtermTransportConnected(generation: UInt64) {
            owner?.recordBootStage(.wsConnected, detail: "Bridge WS connected (gen=\(generation))")
            Self.log("Bridge WebSocket connected for generation \(generation).")
        }

        func microtermTransportDisconnected(generation: UInt64, reason: String) {
            Task { [weak owner] in
                await owner?.failGeneration(generation, reason: .connectionLost(reason: reason), stopReason: .transportFailed)
            }
        }

        func microtermReceivedEvent(generation: UInt64, name: String, payload: [String: Any]) {
            switch name {
            case "proc.stdoutEOF":
                if let streamID = (payload["streamID"] as? NSNumber)?.uint32Value {
                    streamTable.process(streamID: streamID)?.markStreamEOF(.stdout)
                }
            case "proc.stderrEOF":
                if let streamID = (payload["streamID"] as? NSNumber)?.uint32Value {
                    streamTable.process(streamID: streamID)?.markStreamEOF(.stderr)
                }
            case "proc.exited":
                if let streamID = (payload["streamID"] as? NSNumber)?.uint32Value {
                    let exitCode = (payload["exitCode"] as? NSNumber)?.int32Value ?? -1
                    let signal = (payload["signal"] as? NSNumber)?.int32Value
                    streamTable.process(streamID: streamID)?.notifyProcessExited(exitCode: exitCode, signal: signal)
                }
            case "proc.finished":
                if let streamID = (payload["streamID"] as? NSNumber)?.uint32Value {
                    let exitCode = (payload["exitCode"] as? NSNumber)?.int32Value ?? -1
                    let signal = (payload["signal"] as? NSNumber)?.int32Value
                    let proc = streamTable.removeProcess(streamID: streamID)
                    proc?.notifyWorkerFinished(exitCode: exitCode, signal: signal)
                }
            case "pty.eof", "pty.exited":
                if let streamID = (payload["streamID"] as? NSNumber)?.uint32Value {
                    let pty = streamTable.removePTY(streamID: streamID)
                    pty?.finish(error: nil)
                }
            case "bridge.ready":
                Task { [weak owner] in
                    await owner?.handleBridgeReady(generation: generation)
                }
            case "boot.log":
                if let text = payload["text"] as? String {
                    owner?.appendBootLog(text)
                    MicrotermRuntimeAdapter.logger.notice("[microterm] \(text, privacy: .public)")
                }
            default:
                break
            }
        }

        func microtermReceivedStreamData(generation: UInt64, kind: MicrotermMHRCKind, streamID: UInt32, data: Data) {
            switch kind {
            case .procStdout:
                streamTable.process(streamID: streamID)?.yieldOutput(stream: .stdout, data: data)
            case .procStderr:
                streamTable.process(streamID: streamID)?.yieldOutput(stream: .stderr, data: data)
            case .ptyOutput:
                streamTable.pty(streamID: streamID)?.yieldOutput(data)
            default:
                break
            }
        }

        private static func log(_ msg: String) {
            MicrotermRuntimeAdapter.logger.notice("\(msg, privacy: .public)")
        }
    }

    // MARK: - Init

    init(
        baseDirectory: URL,
        dnsSettingsStore: ContainerDNSSettingsStore = ContainerDNSSettingsStore(),
        mirrorStore: MirrorConfigurationStore = MirrorConfigurationStore(),
        environmentStore: LocalEnvironmentStore? = nil,
        tailscaleService: TailscaleService? = nil,
        redactor: Redactor? = nil,
        assetBundleOverrideURL: URL? = nil,
        bridgeBundleOverrideURL: URL? = nil
    ) {
        let layout = WorkspaceStorageLayout(baseDirectory: baseDirectory)
        self.storageLayout = layout
        self.rootfsDirectoryURL = baseDirectory.standardizedFileURL
            .appendingPathComponent("microterm", isDirectory: true)
        self.workspacesDirectoryURL = layout.workspacesDirectory
        self.rootBackupDirectoryURL = baseDirectory.standardizedFileURL
            .appendingPathComponent("microterm-root-backup", isDirectory: true)
        self.rootBackupArchiveURL = self.rootBackupDirectoryURL.appendingPathComponent("root.tar", isDirectory: false)
        self.rootBackupMetadataURL = self.rootBackupDirectoryURL.appendingPathComponent("backup-meta.json", isDirectory: false)
        self.freshInstallFlagURL = self.rootfsDirectoryURL.appendingPathComponent(".needs-mirror-autodetect", isDirectory: false)
        self.assetBundleOverrideURL = assetBundleOverrideURL
        self.bridgeBundleOverrideURL = bridgeBundleOverrideURL

        self.diskStore = MicrotermSparseDiskStore(microtermDirectoryURL: self.rootfsDirectoryURL)
        self.rootfsStore = MicrotermReadOnlyImageStore(microtermDirectoryURL: self.rootfsDirectoryURL)
        self.wasiFS = MicrotermWasiFSHandler()
        self.dnsSettingsStore = dnsSettingsStore
        self.mirrorStore = mirrorStore
        self.environmentStore = environmentStore ?? LocalEnvironmentStore(
            storageURL: LocalEnvironmentStore.defaultStorageURL(baseDirectory: baseDirectory)
        )
        self.tailscaleService = tailscaleService
        self.redactor = redactor
    }

    // MARK: - ExecutionRuntime Lifecycle

    var currentState: RuntimeState {
        broadcaster.currentState
    }

    var lastStopReason: RuntimeStopReason? {
        recordedStopReason
    }

    nonisolated func subscribeState() -> AsyncStream<RuntimeState> {
        broadcaster.subscribe()
    }

    func prepare() async throws {
        if broadcaster.currentState == .ready {
            return
        }
        guard MicrotermAvailability.isOSVersionSupported else {
            let err = RuntimeError.bootFailed(reason: String(localized: "Requires \(MicrotermAvailability.minimumSupportedOSLabel)+."))
            broadcaster.send(.failed(err.localizedDescription))
            throw err
        }
        broadcaster.send(.preparing(progress: 0.1))
        do {
            try storageLayout.ensureBaseDirectoriesExist()
            try FileManager.default.createDirectory(at: rootfsDirectoryURL, withIntermediateDirectories: true)
            Self.excludeFromBackup(rootfsDirectoryURL)
            let loadedAssets = try MicrotermAssetBundle.load(from: assetBundleOverrideURL)
            try loadedAssets.verifySHA256Checksums()
            let loadedBridge = try MicrotermBridgeAssets.load(from: bridgeBundleOverrideURL)
            self.assetBundle = loadedAssets
            self.bridgeAssets = loadedBridge
            if !diskStore.isDiskPresentOnHost {
                try? Data("1".utf8).write(to: freshInstallFlagURL, options: .atomic)
            }
            broadcaster.send(.preparing(progress: 1.0))
        } catch {
            broadcaster.send(.failed(error.localizedDescription))
            throw error
        }
    }

    func boot() async throws {
        if broadcaster.currentState == .ready && transport != nil {
            return
        }
        if let existingTask = inFlightBootTask {
            try await existingTask.value
            return
        }

        let token = UUID()
        let task = Task<Void, Error> {
            try await self.performSingleFlightBoot()
        }
        inFlightBootTask = task
        inFlightBootToken = token
        defer {
            if inFlightBootToken == token {
                inFlightBootTask = nil
                inFlightBootToken = nil
            }
        }
        try await task.value
    }

    private func performSingleFlightBoot() async throws {
        if broadcaster.currentState == .ready && transport != nil {
            return
        }
        if assetBundle == nil || bridgeAssets == nil {
            try await prepare()
        }
        guard let bundle = assetBundle, let bridge = bridgeAssets else {
            throw RuntimeError.bootFailed(reason: "Microterm assets were not prepared.")
        }

        recordedStopReason = nil
        bootLogBuffer.withLock { $0.removeAll(keepingCapacity: true) }
        bootStageBox.withLock { $0 = .idle }
        activeGeneration &+= 1
        let bootGen = activeGeneration
        broadcaster.send(.booting)

        do {
            try storageLayout.ensureBaseDirectoriesExist()
            diskStore.activateGeneration(bootGen)
            let diskMeta = try diskStore.ensureDiskSeeded(fromGzippedTemplateURL: bridge.dataDiskSeedURL, generation: bootGen)
            rootfsStore.activateGeneration(bootGen)
            let rootfsSizeBytes = try rootfsStore.ensureImagePrepared(
                fromGzippedURL: bundle.rootfsGzipURL,
                gzipSHA256: bundle.manifest.rootfsGzipSHA256,
                generation: bootGen
            )

            wasiFS.activateGeneration(bootGen)
            try wasiFS.registerNamedMount(name: "workspaces", hostDirectory: storageLayout.workspacesDirectory, readOnly: false)
            try wasiFS.registerNamedMount(name: "harness", hostDirectory: storageLayout.harnessDirectory, readOnly: false)
            for (_, entry) in dynamicMountsByGuestPath {
                try wasiFS.registerNamedMount(name: entry.name, hostDirectory: entry.spec.hostURL, readOnly: entry.spec.readOnly)
            }

            let httpToken = Self.generateCapabilityToken()
            let bridgePathToken = Self.generateCapabilityToken()
            let bridgeSubprotocol = "mh-mt-bridge-\(Self.generateCapabilityToken())"
            let networkPathToken = Self.generateCapabilityToken()
            let networkSubprotocol = "mh-mt-net-\(Self.generateCapabilityToken())"
            registerCapabilityTokensForRedaction([
                httpToken,
                bridgePathToken, bridgeSubprotocol,
                networkPathToken, networkSubprotocol,
            ])

            let portBox = OSAllocatedUnfairLock<(bridge: UInt16, net: UInt16)>(initialState: (0, 0))
            let diskSize = diskMeta.sizeBytes
            let hostRootfsSize = rootfsSizeBytes
            let http = MicrotermAssetServer(
                sessionToken: httpToken,
                assetBundle: bundle,
                bridgeAssets: bridge,
                bootstrapProvider: {
                    let ports = portBox.withLock { $0 }
                    return MicrotermAssetServer.BootstrapPayload(
                        generation: bootGen,
                        bridgeWSURL: "ws://127.0.0.1:\(ports.bridge)/\(bridgePathToken)",
                        bridgeSubprotocol: bridgeSubprotocol,
                        networkWSURL: "ws://127.0.0.1:\(ports.net)/\(networkPathToken)",
                        networkSubprotocol: networkSubprotocol,
                        smpCores: Self.defaultSMPCores,
                        guestMemoryMiB: Self.guestMemoryMiB,
                        maxMemoryPages: Self.maxWasmPages,
                        dataDiskSizeBytes: diskSize,
                        rootfsSizeBytes: hostRootfsSize,
                        jitEnabled: true
                    )
                }
            )
            let httpPort = try await http.start()
            let origin = "http://127.0.0.1:\(httpPort)"
            recordBootStage(.httpReady, detail: "port=\(httpPort)")

            let bridgeDelegate = EventBridge(owner: self, streamTable: streamTable)
            let diskRef = self.diskStore
            let rootfsRef = self.rootfsStore
            let fsRef = self.wasiFS
            let bridgeTransport = MicrotermDualChannelTransport(
                generation: bootGen,
                expectedOrigin: origin,
                bridgePathToken: bridgePathToken,
                bridgeSubprotocol: bridgeSubprotocol,
                delegate: bridgeDelegate,
                hostCallHandler: { gen, op, params, binary in
                    try Self.handleHostCall(
                        generation: gen,
                        op: op,
                        params: params,
                        binary: binary,
                        diskStore: diskRef,
                        rootfsStore: rootfsRef,
                        wasiFS: fsRef
                    )
                }
            )
            let bridgePort = try await bridgeTransport.start()
            portBox.withLock { $0.bridge = bridgePort }

            let l2Proxy = MicrotermL2NetworkProxy(
                expectedOrigin: origin,
                networkPathToken: networkPathToken,
                networkSubprotocol: networkSubprotocol,
                blockedControlPorts: [httpPort, bridgePort],
                tailscaleService: tailscaleService
            )
            let upstreamDNS = resolveUpstreamDNSServers()
            let netPort = try await l2Proxy.start(initialDNSServers: upstreamDNS)
            portBox.withLock { $0.net = netPort }
            recordBootStage(.wsReady, detail: "bridge=\(bridgePort) net=\(netPort)")

            self.httpServer = http
            self.transport = bridgeTransport
            self.l2NetworkProxy = l2Proxy
            self.eventBridge = bridgeDelegate

            let webHost = await MainActor.run {
                WebKitRuntimeHost(terminateHookJS: "globalThis.__miniharnessTerminateMicrotermWorker?.()")
            }
            self.webViewHost = webHost

            // Launch WKWebView and wait for guest PID 1 `miniharness-guestd` `bridge.ready` with a strict deadline.
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await self.waitForBridgeReady(generation: bootGen)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(45))
                    let stage = self.currentBootStage.rawValue
                    let tail = self.recentBootLogs().suffix(10).joined(separator: " | ")
                    let detail = tail.isEmpty ? "No boot logs received from WebKit host." : "Last logs: \(tail)"
                    throw RuntimeError.bootFailed(reason: "Timed out at stage '\(stage)' waiting for Microterm Debian 13 guestd readiness. \(detail)")
                }

                await MainActor.run {
                    webHost.launch(
                        hostPageURL: http.hostPageURL,
                        onDiagnostic: { [weak self] msg in
                            self?.appendBootLog("[webkit] \(msg)")
                            MicrotermRuntimeAdapter.logger.notice("[microterm-webkit] \(msg, privacy: .public)")
                        },
                        onProcessTerminated: { [weak self] reason in
                            Task { [weak self] in
                                await self?.failGeneration(
                                    bootGen,
                                    reason: .connectionLost(reason: reason),
                                    stopReason: .webContentTerminated
                                )
                            }
                        }
                    )
                }
                recordBootStage(.webkitLaunched)

                _ = try await group.next()
                group.cancelAll()
            }

            guard bootGen == activeGeneration else {
                throw CancellationError()
            }
            recordBootStage(.guestdReady)

            // Single 5-second bidirectional control-plane probe (`stats`) — zero bash in critical boot path.
            let statsData = try await bridgeTransport.sendRPCRequest(method: "stats", params: [:], timeout: .seconds(5))
            guard let statsObj = try? JSONSerialization.jsonObject(with: statsData) as? [String: Any],
                  (statsObj["ok"] as? Bool) == true else {
                throw RuntimeError.bootFailed(reason: "Microterm control-plane stats probe returned invalid payload.")
            }
            recordBootStage(.controlProbeOK)

            // Sync guest Linux CLOCK_REALTIME to host UTC so TLS certificate validation works immediately.
            await syncGuestClock(using: bridgeTransport)

            guard bootGen == activeGeneration else {
                throw CancellationError()
            }
            recordBootStage(.ready)
            broadcaster.send(.ready)

            // Only apply custom DNS or non-official mirrors asynchronously AFTER reaching .ready.
            if hasCustomPostBootConfiguration() {
                Task { [weak self] in
                    await self?.applyCustomPostBootConfigurationIfNeeded(generation: bootGen)
                }
            }
        } catch {
            await failGeneration(bootGen, reason: .bootFailed(reason: error.localizedDescription), stopReason: .transportFailed)
            broadcaster.send(.failed(error.localizedDescription))
            throw error
        }
    }

    // MARK: - BackgroundExecutionCapabilityReporting

    var canContinueExecutingInBackground: Bool {
        broadcaster.currentState == .ready
    }

    func flushDurabilityForBackgroundEntry() async {
        guard broadcaster.currentState == .ready, let transport else { return }
        _ = try? await transport.sendRPCRequest(method: "sync", params: [:], timeout: .milliseconds(2500))
        diskStore.persistMetadataIfNeeded()
    }

    func beginProtectedBackgroundExecution() async {
        guard broadcaster.currentState == .ready, let webHost = webViewHost else { return }
        await MainActor.run {
            webHost.startBackgroundExecutionLease()
        }
    }

    func endProtectedBackgroundExecution() async {
        guard let webHost = webViewHost else { return }
        await MainActor.run {
            webHost.stopBackgroundExecutionLease()
        }
    }

    func hostActivityDidChange(isForegroundActive: Bool) async {
        isHostForegroundActive = isForegroundActive
    }

    // MARK: - RuntimeInstanceLifecycleReporting

    var lastUnexpectedTermination: RuntimeTerminationRecord? {
        latestUnexpectedTermination
    }

    func suspend() async {
        await endProtectedBackgroundExecution()
        await flushDurabilityForBackgroundEntry()
    }

    func resume() async throws {
        if let reason = recordedStopReason,
           reason == .userRequested || reason == .switching || reason == .reset {
            return
        }
        if let existing = inFlightResumeTask {
            try await existing.value
            return
        }

        let token = UUID()
        let task = Task<Void, Error> {
            try await self.performSingleFlightResume()
        }
        inFlightResumeTask = task
        inFlightResumeToken = token
        defer {
            if inFlightResumeToken == token {
                inFlightResumeTask = nil
                inFlightResumeToken = nil
            }
        }
        try await task.value
    }

    private func performSingleFlightResume() async throws {
        if let reason = recordedStopReason,
           reason == .userRequested || reason == .switching || reason == .reset {
            return
        }

        if broadcaster.currentState == .ready, let transport {
            if let webHost = self.webViewHost {
                await MainActor.run {
                    webHost.stopBackgroundExecutionLease()
                    _ = webHost.ensureAttachedToActiveWindow()
                }
            }

            // Backoff liveness probe gives WebContent time to thaw after foreground activation
            // before concluding the process died.
            let probeTimeouts: [Duration] = [
                Duration.milliseconds(1500),
                Duration.seconds(2),
                Duration.seconds(3),
            ]
            var probeError: Error?
            var probeSucceeded = false
            for (attempt, timeout) in probeTimeouts.enumerated() {
                do {
                    _ = try await transport.sendRPCRequest(method: "stats", params: [:], timeout: timeout)
                    probeSucceeded = true
                    break
                } catch {
                    probeError = error
                    if attempt + 1 < probeTimeouts.count {
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            }

            if probeSucceeded {
                l2NetworkProxy?.notifyNetworkPathChanged()
                await syncGuestClock(using: transport)
                _ = try? await applyConfiguredDNS()
                return
            }

            await failGeneration(
                activeGeneration,
                reason: .connectionLost(reason: probeError?.localizedDescription ?? "Microterm foreground liveness probe failed."),
                stopReason: .webContentTerminated
            )
        }

        // WebContent may have been reclaimed while backgrounded: route through the single recovery policy.
        try await recoverFromUnexpectedStopIfNeeded(trigger: "foreground_resume")
    }

    func shutdown() async {
        await shutdown(reason: .userRequested)
    }

    func shutdown(reason: RuntimeStopReason) async {
        recordedStopReason = reason
        let shuttingGen = activeGeneration
        activeGeneration &+= 1
        broadcaster.send(.shuttingDown)

        inFlightBootTask?.cancel()
        inFlightBootTask = nil
        inFlightBootToken = nil
        inFlightResumeTask?.cancel()
        inFlightResumeTask = nil
        inFlightResumeToken = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveryToken = nil

        if let transport {
            _ = try? await transport.sendRPCRequest(method: "stop", params: [:], timeout: .seconds(3))
        }

        await teardownResources(
            generation: shuttingGen,
            error: RuntimeError.connectionLost(reason: "Microterm runtime shut down (\(reason.rawValue)).")
        )
        broadcaster.send(.stopped)
    }

    func reclaimMemory(urgency: MemoryUrgency) async {
        guard broadcaster.currentState == .ready, let transport else { return }
        _ = try? await transport.sendRPCRequest(method: "sync", params: [:], timeout: .seconds(3))
        diskStore.persistMetadataIfNeeded()
        if urgency >= .critical {
            _ = try? await transport.sendRPCRequest(method: "reclaimMemory", params: [:], timeout: .seconds(3))
        }
    }

    // MARK: - Process Execution & FileSystem

    func spawn(
        _ request: ExecRequest,
        in context: RuntimeSessionContext
    ) async throws -> any RunningExecution {
        let activeTransport = try await ensureReadyTransport()
        return try await spawnInternal(request, in: context, using: activeTransport)
    }

    private func spawnInternal(
        _ request: ExecRequest,
        in context: RuntimeSessionContext,
        using activeTransport: MicrotermDualChannelTransport,
        includeUserEnvironment: Bool = true
    ) async throws -> any RunningExecution {
        let resolvedCWD = GuestPathResolver.normalizeLexicalAbsolutePath(
            request.workingDirectory ?? context.workingDirectory
        )
        let streamID = streamTable.allocateStreamID()
        let execHandle = ExecutionHandle(
            runtimeID: descriptor.id,
            sessionID: context.sessionID
        )
        let mergedEnv = environmentStore.resolveEnvironment(
            runtimeDefaults: Self.runtimeDefaultEnvironment,
            overrides: request.environment,
            includeUserEntries: includeUserEnvironment
        )
        let commandLine = Self.composeExecCommand(
            executable: request.executable,
            arguments: request.arguments,
            environment: mergedEnv
        )

        let execution = MicrotermRunningExecution(
            handle: execHandle,
            streamID: streamID,
            stdinMode: request.stdinMode,
            mergeStderr: request.mergeStderr,
            timeout: request.timeout,
            sendStdinHandler: { [weak activeTransport] id, data in
                guard let activeTransport else { throw RuntimeError.processNotRunning }
                try activeTransport.sendDataStreamFrame(kind: .procStdin, channel: .bulk, streamID: id, data: data)
            },
            signalHandler: { [weak activeTransport] id, sigNum in
                guard let activeTransport else { throw RuntimeError.processNotRunning }
                _ = try await activeTransport.sendRPCRequest(
                    method: "proc.signal",
                    params: ["streamID": Int(id), "signal": Int(sigNum)],
                    timeout: .seconds(5)
                )
            },
            creditHandler: { [weak activeTransport] id, channel, delta in
                activeTransport?.sendStreamCredit(streamID: id, channel: channel, deltaBytes: delta)
            },
            forceCloseHandler: { [weak activeTransport] id in
                guard let activeTransport else { return }
                _ = try? await activeTransport.sendRPCRequest(
                    method: "proc.close",
                    params: ["streamID": Int(id)],
                    timeout: .seconds(3)
                )
            }
        )
        streamTable.registerProcess(execution)

        do {
            _ = try await activeTransport.sendRPCRequest(
                method: "proc.spawn",
                params: [
                    "streamID": Int(streamID),
                    "cwd": resolvedCWD,
                    "command": commandLine,
                    "stdinNull": request.stdinMode == .null ? 1 : 0,
                ],
                timeout: .seconds(30)
            )
            return execution
        } catch {
            _ = streamTable.removeProcess(streamID: streamID)
            let spawnErr = Self.mapSpawnError(error)
            execution.finishWithError(spawnErr)
            throw spawnErr
        }
    }

    nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
        let bridge = MicrotermGuestVFSBridge(
            callRPC: { [weak self] method, params in
                guard let self else { throw RuntimeError.notReady(currentState: .stopped) }
                return try await self.sendControlRPC(method: method, params: params)
            },
            runCommand: { [weak self] executable, arguments, stdin in
                guard let self else { throw RuntimeError.notReady(currentState: .stopped) }
                return try await self.runInternalShell(executable, arguments: arguments, stdin: stdin)
            }
        )
        return MountedRuntimeFileSystem(
            runtimeID: descriptor.id,
            context: context,
            layout: storageLayout,
            guestVFS: bridge
        )
    }

    func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
        SessionStoragePaths.localDefault(for: sessionID)
    }

    func releaseSession(_ sessionID: SessionID) async {
        for pty in streamTable.ptys(for: sessionID) {
            await pty.close()
        }
        for proc in streamTable.processes(for: sessionID) {
            await proc.terminate(gracePeriod: .milliseconds(250))
        }
    }

    // MARK: - InteractiveTerminalRuntime

    func openPTY(
        in context: RuntimeSessionContext,
        size: PTYSize,
        command: [String]?,
        environment: [String: String]
    ) async throws -> any PTYSession {
        let transport = try await ensureReadyTransport()

        let resolvedCWD = GuestPathResolver.normalizeLexicalAbsolutePath(context.workingDirectory)
        let streamID = streamTable.allocateStreamID()
        let mergedEnv = environmentStore.resolveEnvironment(
            runtimeDefaults: Self.runtimeDefaultEnvironment,
            overrides: environment
        )
        let ptyCommand: String
        if let command, let execBin = command.first, !execBin.isEmpty {
            ptyCommand = Self.composeExecCommand(
                executable: execBin,
                arguments: Array(command.dropFirst()),
                environment: mergedEnv
            )
        } else {
            let hasExplicitPATH = mergedEnv["PATH"] != Self.runtimeDefaultEnvironment["PATH"]
            let launch = hasExplicitPATH
                ? LocalEnvironmentStore.loginShellCommand(
                    dialect: descriptor.shellDialect,
                    resolvedPATH: mergedEnv["PATH"]
                )
                : ["/bin/bash", "-l"]
            ptyCommand = Self.composeExecCommand(
                executable: launch[0],
                arguments: Array(launch.dropFirst()),
                environment: mergedEnv
            )
        }
        let pty = MicrotermPTYSession(
            sessionID: context.sessionID,
            streamID: streamID,
            writeHandler: { [weak transport] id, data in
                guard let transport else { throw RuntimeError.processNotRunning }
                try transport.sendDataStreamFrame(kind: .ptyInput, channel: .pty, streamID: id, data: data)
            },
            resizeHandler: { [weak transport] id, newSize in
                guard let transport else { throw RuntimeError.processNotRunning }
                _ = try await transport.sendRPCRequest(
                    method: "pty.resize",
                    params: [
                        "streamID": Int(id),
                        "cols": Int(newSize.columns),
                        "rows": Int(newSize.rows),
                    ],
                    timeout: .seconds(5)
                )
            },
            closeHandler: { [weak transport] id in
                guard let transport else { return }
                _ = try? await transport.sendRPCRequest(
                    method: "pty.close",
                    params: ["streamID": Int(id)],
                    timeout: .seconds(5)
                )
            },
            creditHandler: { [weak transport] id, channel, delta in
                transport?.sendStreamCredit(streamID: id, channel: channel, deltaBytes: delta)
            }
        )
        streamTable.registerPTY(pty)

        do {
            _ = try await transport.sendRPCRequest(
                method: "pty.open",
                params: [
                    "streamID": Int(streamID),
                    "cwd": resolvedCWD,
                    "cols": Int(size.columns),
                    "rows": Int(size.rows),
                    "command": ptyCommand,
                ],
                timeout: .seconds(30)
            )
            return pty
        } catch {
            _ = streamTable.removePTY(streamID: streamID)
            let err = Self.mapSpawnError(error)
            pty.finish(error: err)
            throw err
        }
    }

    // MARK: - MountableRuntime

    func mount(_ spec: BindMountSpec) async throws {
        let normalizedGuest = GuestPathResolver.normalizeLexicalAbsolutePath(spec.guestPath)
        guard normalizedGuest != "/",
              normalizedGuest != WorkspaceStorageLayout.workspacesGuestRoot,
              normalizedGuest != WorkspaceStorageLayout.harnessGuestRoot else {
            throw RuntimeError.ioFailure(
                operation: "mount",
                path: normalizedGuest,
                reason: "Cannot override reserved mount point '\(normalizedGuest)'."
            )
        }
        dynamicMountCounter += 1
        let mountName = "dyn-\(dynamicMountCounter)"
        try wasiFS.registerNamedMount(name: mountName, hostDirectory: spec.hostURL, readOnly: spec.readOnly)
        dynamicMountsByGuestPath[normalizedGuest] = (mountName, spec)

        if broadcaster.currentState == .ready {
            let qGuest = MicrotermGuestVFSBridge.shellQuote(normalizedGuest)
            let qSrc = MicrotermGuestVFSBridge.shellQuote("/mnt/host/\(mountName)")
            let res = try await runInternalShell(
                "/bin/bash",
                arguments: ["-c", "mkdir -p -- \(qGuest) && mount --bind \(qSrc) \(qGuest)"],
                stdin: nil
            )
            if res.exitCode != 0 {
                dynamicMountsByGuestPath.removeValue(forKey: normalizedGuest)
                throw RuntimeError.ioFailure(
                    operation: "mount",
                    path: normalizedGuest,
                    reason: String(decoding: res.stderr, as: UTF8.self)
                )
            }
        }
    }

    func unmount(guestPath: String) async throws {
        let normalizedGuest = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        if broadcaster.currentState == .ready {
            let qGuest = MicrotermGuestVFSBridge.shellQuote(normalizedGuest)
            _ = try? await runInternalShell("/bin/bash", arguments: ["-c", "umount -- \(qGuest)"], stdin: nil)
        }
        dynamicMountsByGuestPath.removeValue(forKey: normalizedGuest)
    }

    // MARK: - SnapshotableRuntime & RuntimeEnvironmentManageable

    func resetSystemEnvironmentPreservingUserData() async throws {
        _ = try await resetRootfs(backupRootHome: false)
    }

    func currentSnapshotInfo() async -> RuntimeSnapshotInfo? {
        lastSnapshotInfo
    }

    private func resolvedAssetBundle() -> MicrotermAssetBundle? {
        if let cached = assetBundle { return cached }
        if let loaded = try? MicrotermAssetBundle.load(from: assetBundleOverrideURL) {
            assetBundle = loaded
            return loaded
        }
        return nil
    }

    func rootfsStatus() async -> RootfsStatusSnapshot {
        let bundle = resolvedAssetBundle()
        let expectedVersion = bundle?.manifest.distroName ?? "debian-13-trixie-slim"
        let installed = bundle != nil || diskStore.isDiskPresentOnHost
        let freshFlag = FileManager.default.fileExists(atPath: freshInstallFlagURL.path)
        return RootfsStatusSnapshot(
            isInstalled: installed,
            installedVersion: installed ? expectedVersion : nil,
            expectedVersion: expectedVersion,
            architecture: descriptor.architecture,
            rootfsPath: rootfsDirectoryURL.path,
            didResetWhileBooted: false,
            freshInstallNeedsMirrorAutoDetect: freshFlag,
            rootBackupInfo: loadRootBackupInfo()
        )
    }

    func isKernelBooted() async -> Bool {
        broadcaster.currentState == .ready || broadcaster.currentState == .suspended
    }

    func storageUsageSnapshot() async throws -> RuntimeStorageUsageSnapshot {
        let bundle = resolvedAssetBundle()
        let rootfsBundleBytes = bundle?.manifest.rootfsSizeBytes ?? 0
        let rootfsCachedBytes = rootfsStore.allocatedBytesOnDisk()
        let rootfsBytes = max(rootfsBundleBytes, rootfsCachedBytes)
        let allocated = rootfsBytes + diskStore.allocatedBytesOnDisk()
        let meta = diskStore.currentMetadata()
        let logical: Int64 = meta?.sizeBytes ?? MicrotermSparseDiskMetadata.defaultLogicalCapacityBytes
        async let workspacesBytes = Self.calculateDirectorySize(at: workspacesDirectoryURL)
        async let backupBytes = Self.calculateDirectorySize(at: rootBackupDirectoryURL)
        let resolvedBackup = try await backupBytes
        return RuntimeStorageUsageSnapshot(
            systemAllocatedBytes: allocated,
            systemLogicalCapacityBytes: logical,
            workspacesBytes: try await workspacesBytes,
            guestTempBytes: nil,
            backupBytes: resolvedBackup > 0 ? resolvedBackup : nil,
            rootfsImageBytes: rootfsBytes > 0 ? rootfsBytes : nil,
            guestRAMBudgetBytes: Self.guestRAMBudgetBytes
        )
    }

    func installOrPrepareRootfs(onProgress: @escaping @Sendable (Double) -> Void) async throws {
        onProgress(0.1)
        try await prepare()
        onProgress(1.0)
    }

    func resetRootfs(backupRootHome: Bool) async throws -> RootfsResetOutcome {
        var backupCreated = false
        if backupRootHome && diskStore.isDiskPresentOnHost {
            if broadcaster.currentState != .ready {
                try await boot()
            }
            _ = try await self.backupRootHome()
            backupCreated = true
        }

        if broadcaster.currentState == .ready || broadcaster.currentState == .suspended {
            await shutdown(reason: .reset)
        }

        try diskStore.reset()
        try FileManager.default.createDirectory(at: rootfsDirectoryURL, withIntermediateDirectories: true)
        Self.excludeFromBackup(rootfsDirectoryURL)
        try? Data("1".utf8).write(to: freshInstallFlagURL, options: .atomic)

        lastSnapshotInfo = RuntimeSnapshotInfo(
            id: "microterm-reset-\(Int(Date().timeIntervalSince1970))",
            createdAt: Date(),
            summary: "Reset Microterm data.ext4 preserving /workspaces"
        )
        return .rebuiltImmediately(rootBackupCreated: backupCreated)
    }

    func backupRootHome() async throws -> RootHomeBackupInfo {
        if broadcaster.currentState != .ready {
            try await boot()
        }
        let bridge = makeGuestVFSBridge()
        let exported = try await bridge.exportRootHomeTar()

        let fm = FileManager.default
        try fm.createDirectory(at: rootBackupDirectoryURL, withIntermediateDirectories: true)
        Self.excludeFromBackup(rootBackupDirectoryURL)

        try exported.tarData.write(to: rootBackupArchiveURL, options: .atomic)
        Self.excludeFromBackup(rootBackupArchiveURL)

        let info = RootHomeBackupInfo(
            createdAt: Date(),
            fileCount: exported.fileCount,
            totalBytes: exported.totalBytes,
            filePermissions: exported.permissions
        )
        let encoded = try JSONEncoder().encode(info)
        try encoded.write(to: rootBackupMetadataURL, options: .atomic)
        Self.excludeFromBackup(rootBackupMetadataURL)
        return info
    }

    func restoreRootHomeFromBackup() async throws -> Int {
        guard let info = loadRootBackupInfo(),
              let tarData = try? Data(contentsOf: rootBackupArchiveURL) else {
            throw RuntimeError.fileNotFound(path: rootBackupArchiveURL.path)
        }
        if broadcaster.currentState != .ready {
            try await boot()
        }
        let bridge = makeGuestVFSBridge()
        try await bridge.importRootHomeTar(tarData)
        return info.fileCount
    }

    func deleteRootHomeBackup() async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: rootBackupDirectoryURL.path) {
            try fm.removeItem(at: rootBackupDirectoryURL)
        }
    }

    func clearGuestTemporaryFiles() async throws -> Int64 {
        guard broadcaster.currentState == .ready else { return 0 }
        let bridge = makeGuestVFSBridge()
        return try await bridge.clearGuestTmp()
    }

    // MARK: - PackageMirrorConfigurable (Debian 13 Trixie Slim)

    nonisolated var supportedMirrorCategories: [MirrorCategory] {
        [.debian, .pip, .npm]
    }

    nonisolated var alpineBranch: String {
        ""
    }

    func consumeFreshInstallMirrorAutoDetectFlag() async -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: freshInstallFlagURL.path) else { return false }
        try? fm.removeItem(at: freshInstallFlagURL)
        return true
    }

    @discardableResult
    func applyMirrorConfiguration(for category: MirrorCategory) async throws -> Bool {
        guard supportedMirrorCategories.contains(category), broadcaster.currentState == .ready else {
            return false
        }
        return try await applyMirrorConfigurationInternal(for: category)
    }

    func applyAllMirrorConfigurations() async throws {
        guard broadcaster.currentState == .ready else { return }
        try await applyAllMirrorConfigurationsInternal()
    }

    private func applyMirrorConfigurationInternal(
        for category: MirrorCategory,
        using activeTransport: MicrotermDualChannelTransport? = nil
    ) async throws -> Bool {
        let bridge = makeGuestVFSBridge(using: activeTransport)
        let existingContent: String?
        if category == .npm, let data = try? await bridge.readFile(at: category.guestConfigPath) {
            existingContent = String(decoding: data, as: UTF8.self)
        } else {
            existingContent = nil
        }

        let action = MirrorConfigRenderer.configAction(
            for: category,
            activeMirror: mirrorStore.activeMirror(for: category),
            existingContent: existingContent,
            alpineBranch: ""
        )
        switch action {
        case let .write(guestPath, content):
            try await bridge.writeFile(Data(content.utf8), at: guestPath, createIntermediateDirectories: true)
        case let .removeIfExists(guestPath):
            if await bridge.exists(at: guestPath) {
                try await bridge.removeItem(at: guestPath)
            }
        }
        return true
    }

    private func applyAllMirrorConfigurationsInternal(
        using activeTransport: MicrotermDualChannelTransport? = nil
    ) async throws {
        for category in supportedMirrorCategories {
            _ = try await applyMirrorConfigurationInternal(for: category, using: activeTransport)
        }
    }

    // MARK: - ContainerDNSConfigurable & RuntimeNetworkSyncCapable

    @discardableResult
    func applyConfiguredDNS() async throws -> [String] {
        let upstream = resolveUpstreamDNSServers()
        l2NetworkProxy?.updateDNS(servers: upstream)
        if broadcaster.currentState == .ready {
            return try await applyConfiguredDNSInternal()
        }
        return dnsSettingsStore.effectiveCustomServers ?? [Self.defaultGuestDNSServer]
    }

    private func applyConfiguredDNSInternal(
        using activeTransport: MicrotermDualChannelTransport? = nil
    ) async throws -> [String] {
        // Guest eth0 uses LibLwIPNet's virtual IPv4 gateway 10.0.2.2:53, which forwards
        // DNS queries to the active host-configured IPv4/IPv6 upstream DNS servers.
        let content = "nameserver \(Self.defaultGuestDNSServer)\n"
        let bridge = makeGuestVFSBridge(using: activeTransport)
        try await bridge.writeFile(Data(content.utf8), at: "/etc/resolv.conf", createIntermediateDirectories: true)
        return dnsSettingsStore.effectiveCustomServers ?? [Self.defaultGuestDNSServer]
    }

    func readActiveNameservers() async -> [String] {
        dnsSettingsStore.effectiveCustomServers ?? [Self.defaultGuestDNSServer]
    }

    private func hasCustomPostBootConfiguration() -> Bool {
        if let customDNS = dnsSettingsStore.effectiveCustomServers, !customDNS.isEmpty {
            return true
        }
        for category in supportedMirrorCategories {
            if let mirror = mirrorStore.activeMirror(for: category), !mirror.isOfficial {
                return true
            }
        }
        return false
    }

    private func applyCustomPostBootConfigurationIfNeeded(generation: UInt64) async {
        guard generation == activeGeneration,
              broadcaster.currentState == .ready,
              let activeTransport = self.transport else {
            return
        }
        if let customDNS = dnsSettingsStore.effectiveCustomServers, !customDNS.isEmpty {
            _ = try? await applyConfiguredDNSInternal(using: activeTransport)
        }
        for category in supportedMirrorCategories {
            guard generation == activeGeneration, broadcaster.currentState == .ready else { return }
            if let mirror = mirrorStore.activeMirror(for: category), !mirror.isOfficial {
                _ = try? await applyMirrorConfigurationInternal(for: category, using: activeTransport)
            }
        }
    }

    func syncNetworkConfiguration() async -> Result<Void, Error> {
        guard broadcaster.currentState == .ready else { return .success(()) }
        l2NetworkProxy?.notifyNetworkPathChanged()
        do {
            _ = try await applyConfiguredDNS()
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    private func syncGuestClock(using activeTransport: MicrotermDualChannelTransport) async {
        let now = Date().timeIntervalSince1970
        let epochSeconds = Int64(now)
        guard epochSeconds >= 1_700_000_000 else { return }
        let epochNanos = Int64(max(0, min(999_999_999, (now - Double(epochSeconds)) * 1_000_000_000)))
        _ = try? await activeTransport.sendRPCRequest(
            method: "clock.set",
            params: [
                "epochSec": epochSeconds,
                "epochNsec": epochNanos,
            ],
            timeout: .seconds(5)
        )
    }

    private func resolveUpstreamDNSServers() -> [String] {
        if let custom = dnsSettingsStore.effectiveCustomServers, !custom.isEmpty {
            return custom
        }
        let resolvText = ContainerDNSSettingsStore.readSystemResolvConf()
        return ContainerDNSSettingsStore.parseActiveNameservers(fromResolvConf: resolvText)
    }

    // MARK: - Host Call Dispatch (Synchronous disk.* and wasiFs.* over Control WS)

    private static func handleHostCall(
        generation: UInt64,
        op: String,
        params: [String: Any],
        binary: Data,
        diskStore: MicrotermSparseDiskStore,
        rootfsStore: MicrotermReadOnlyImageStore,
        wasiFS: MicrotermWasiFSHandler
    ) throws -> (json: [String: Any], binary: Data) {
        switch op {
        case "disk.read":
            let target = (params["target"] as? String) ?? "data"
            let offset = (params["offset"] as? NSNumber)?.int64Value ?? -1
            let length = (params["length"] as? NSNumber)?.intValue ?? 0
            let data: Data
            if target == "rootfs" {
                data = try rootfsStore.read(offset: offset, length: length, generation: generation)
            } else {
                data = try diskStore.read(offset: offset, length: length, generation: generation)
            }
            return (["read": data.count], data)

        case "disk.write":
            let target = (params["target"] as? String) ?? "data"
            guard target != "rootfs" else {
                throw MicrotermWasiFSError(errnoCode: EROFS, code: "EROFS", message: "rootfs image is read-only.")
            }
            let offset = (params["offset"] as? NSNumber)?.int64Value ?? -1
            try diskStore.write(offset: offset, data: binary, generation: generation)
            return (["written": binary.count], Data())

        case "disk.flush":
            let target = (params["target"] as? String) ?? "data"
            if target == "rootfs" {
                return (["flushSeq": UInt64(0)], Data())
            }
            let seq = try diskStore.flush(generation: generation)
            return (["flushSeq": seq], Data())

        case "wasiFs.pathOpen":
            let parentID = (params["parentHandleID"] as? NSNumber)?.uint32Value ?? 0
            let path = (params["path"] as? String) ?? ""
            let opened = try wasiFS.pathOpen(
                generation: generation,
                parentHandleID: parentID,
                relativePath: path,
                create: (params["create"] as? Bool) ?? false,
                exclusive: (params["exclusive"] as? Bool) ?? false,
                truncate: (params["truncate"] as? Bool) ?? false,
                directoryOnly: (params["directoryOnly"] as? Bool) ?? false,
                write: (params["write"] as? Bool) ?? false,
                followSymlinks: (params["followSymlinks"] as? Bool) ?? false
            )
            return (["handleID": Int(opened.handleID), "isDirectory": opened.isDirectory], Data())

        case "wasiFs.pathCreateDirectory":
            let parentID = (params["parentHandleID"] as? NSNumber)?.uint32Value ?? 0
            let path = (params["path"] as? String) ?? ""
            try wasiFS.pathCreateDirectory(generation: generation, parentHandleID: parentID, relativePath: path)
            return (["ok": true], Data())

        case "wasiFs.pathUnlink":
            let parentID = (params["parentHandleID"] as? NSNumber)?.uint32Value ?? 0
            let path = (params["path"] as? String) ?? ""
            let isDir = (params["removeDirectory"] as? Bool) ?? false
            try wasiFS.pathUnlink(generation: generation, parentHandleID: parentID, relativePath: path, removeDirectory: isDir)
            return (["ok": true], Data())

        case "wasiFs.pathRename":
            let oldParent = (params["oldParentHandleID"] as? NSNumber)?.uint32Value ?? 0
            let oldPath = (params["oldPath"] as? String) ?? ""
            let newParent = (params["newParentHandleID"] as? NSNumber)?.uint32Value ?? 0
            let newPath = (params["newPath"] as? String) ?? ""
            try wasiFS.pathRename(
                generation: generation,
                oldParentHandleID: oldParent,
                oldPath: oldPath,
                newParentHandleID: newParent,
                newPath: newPath
            )
            return (["ok": true], Data())

        case "wasiFs.fdPread":
            let handleID = (params["handleID"] as? NSNumber)?.uint32Value ?? 0
            let offset = (params["offset"] as? NSNumber)?.int64Value ?? 0
            let length = (params["length"] as? NSNumber)?.intValue ?? 0
            let data = try wasiFS.fdPread(generation: generation, handleID: handleID, offset: offset, length: length)
            return (["read": data.count], data)

        case "wasiFs.fdPwrite":
            let handleID = (params["handleID"] as? NSNumber)?.uint32Value ?? 0
            let offset = (params["offset"] as? NSNumber)?.int64Value ?? 0
            let written = try wasiFS.fdPwrite(generation: generation, handleID: handleID, offset: offset, data: binary)
            return (["written": written], Data())

        case "wasiFs.fdReaddir":
            let handleID = (params["handleID"] as? NSNumber)?.uint32Value ?? 0
            let offset = (params["offset"] as? NSNumber)?.intValue ?? 0
            let limit = (params["limit"] as? NSNumber)?.intValue ?? 256
            let page = try wasiFS.fdReaddirPage(generation: generation, handleID: handleID, offset: offset, limit: limit)
            let encoded = page.entries.map { ["name": $0.name, "filetype": Int($0.filetype), "ino": $0.ino] as [String: Any] }
            var reply: [String: Any] = ["entries": encoded, "totalCount": page.totalCount]
            if let nextOffset = page.nextOffset {
                reply["nextOffset"] = nextOffset
            }
            return (reply, Data())

        case "wasiFs.fdFilestatGet":
            let handleID = (params["handleID"] as? NSNumber)?.uint32Value ?? 0
            let stat = try wasiFS.fdFilestatGet(generation: generation, handleID: handleID)
            return (stat.asJSONDictionary(), Data())

        case "wasiFs.pathFilestatGet":
            let parentID = (params["parentHandleID"] as? NSNumber)?.uint32Value ?? 0
            let path = (params["path"] as? String) ?? ""
            let followSymlinks = (params["followSymlinks"] as? Bool) ?? false
            let stat = try wasiFS.pathFilestatGet(
                generation: generation,
                parentHandleID: parentID,
                relativePath: path,
                followSymlinks: followSymlinks
            )
            return (stat.asJSONDictionary(), Data())

        case "wasiFs.pathReadlink":
            let parentID = (params["parentHandleID"] as? NSNumber)?.uint32Value ?? 0
            let path = (params["path"] as? String) ?? ""
            let target = try wasiFS.pathReadlink(generation: generation, parentHandleID: parentID, relativePath: path)
            return (["target": target], Data())

        case "wasiFs.pathSymlink":
            let parentID = (params["parentHandleID"] as? NSNumber)?.uint32Value ?? 0
            let target = (params["target"] as? String) ?? ""
            let linkPath = (params["linkPath"] as? String) ?? ""
            try wasiFS.pathSymlink(generation: generation, parentHandleID: parentID, target: target, linkPath: linkPath)
            return (["ok": true], Data())

        case "wasiFs.fdFilestatSetTimes":
            let handleID = (params["handleID"] as? NSNumber)?.uint32Value ?? 0
            let atimNs = Self.parseUInt64Param(params["atimNs"])
            let mtimNs = Self.parseUInt64Param(params["mtimNs"])
            let fstFlags = (params["fstFlags"] as? NSNumber)?.uint16Value ?? 0
            try wasiFS.fdFilestatSetTimes(generation: generation, handleID: handleID, atimNs: atimNs, mtimNs: mtimNs, fstFlags: fstFlags)
            return (["ok": true], Data())

        case "wasiFs.pathFilestatSetTimes":
            let parentID = (params["parentHandleID"] as? NSNumber)?.uint32Value ?? 0
            let path = (params["path"] as? String) ?? ""
            let atimNs = Self.parseUInt64Param(params["atimNs"])
            let mtimNs = Self.parseUInt64Param(params["mtimNs"])
            let fstFlags = (params["fstFlags"] as? NSNumber)?.uint16Value ?? 0
            let followSymlinks = (params["followSymlinks"] as? Bool) ?? false
            try wasiFS.pathFilestatSetTimes(
                generation: generation,
                parentHandleID: parentID,
                relativePath: path,
                atimNs: atimNs,
                mtimNs: mtimNs,
                fstFlags: fstFlags,
                followSymlinks: followSymlinks
            )
            return (["ok": true], Data())

        case "wasiFs.fdFilestatSetSize":
            let handleID = (params["handleID"] as? NSNumber)?.uint32Value ?? 0
            let size = (params["size"] as? NSNumber)?.int64Value ?? -1
            try wasiFS.fdFilestatSetSize(generation: generation, handleID: handleID, size: size)
            return (["ok": true], Data())

        case "wasiFs.fdClose":
            let handleID = (params["handleID"] as? NSNumber)?.uint32Value ?? 0
            try wasiFS.fdClose(generation: generation, handleID: handleID)
            return (["ok": true], Data())

        default:
            throw MicrotermTransportError.protocolViolation("Unsupported hostCall op '\(op)'.")
        }
    }

    // MARK: - Unified Generation Failure & Teardown

    private func failGeneration(
        _ generation: UInt64,
        reason: RuntimeError,
        stopReason: RuntimeStopReason
    ) async {
        guard generation == activeGeneration else { return }
        let lostReadyInstance = (broadcaster.currentState == .ready)
        recordedStopReason = stopReason
        activeGeneration &+= 1
        await teardownResources(generation: generation, error: reason)
        if broadcaster.currentState != .stopped && !broadcaster.currentState.isFailed {
            broadcaster.send(.stopped)
        }

        guard lostReadyInstance, Self.isUnexpectedStop(stopReason) else { return }
        unexpectedTerminationCount &+= 1
        latestUnexpectedTermination = RuntimeTerminationRecord(
            sequence: unexpectedTerminationCount,
            stopReason: stopReason,
            detail: reason.localizedDescription,
            lostState: "running and background processes, interactive shells, exported environment changes, and tmpfs contents such as /tmp were discarded; the persistent system disk and /workspaces are intact"
        )
        // Recover eagerly so the next tool call usually finds a ready guest; failures are re-attempted on demand.
        Task { [weak self] in
            try? await self?.recoverFromUnexpectedStopIfNeeded(trigger: "crash")
        }
    }

    // MARK: - Unexpected-Stop Recovery Policy

    private static func isUnexpectedStop(_ reason: RuntimeStopReason?) -> Bool {
        reason == .webContentTerminated || reason == .transportFailed
    }

    /// Single recovery policy for every entry point (eager post-crash, on-demand tool call, foreground resume):
    /// cold-reboots only after an unexpected stop, only while the host is foreground-active, and only within
    /// the crash-loop quota. Explicit stops (user, switch, reset) are never resurrected.
    private func recoverFromUnexpectedStopIfNeeded(trigger: String) async throws {
        if let pending = recoveryTask {
            try await pending.value
            return
        }
        let state = broadcaster.currentState
        guard state == .stopped || state.isFailed, Self.isUnexpectedStop(recordedStopReason) else {
            return
        }
        guard isHostForegroundActive else {
            throw RuntimeError.notReady(currentState: state)
        }
        guard consumeRecoveryQuota() else {
            Self.logger.error("Microterm recovery suppressed (\(trigger, privacy: .public)): crash-loop quota exhausted")
            throw RuntimeError.connectionLost(
                reason: "Microterm guest was terminated \(Self.maxRecoveriesPerWindow) times within 60s (likely repeated memory exhaustion). Automatic restart is paused; reduce memory usage and retry shortly."
            )
        }

        Self.logger.notice("Microterm recovering (\(trigger, privacy: .public)) after \(self.recordedStopReason?.rawValue ?? "unknown", privacy: .public)")
        let token = UUID()
        let task = Task<Void, Error> { try await self.boot() }
        recoveryTask = task
        recoveryToken = token
        defer {
            if recoveryToken == token {
                recoveryTask = nil
                recoveryToken = nil
            }
        }
        try await task.value
    }

    private func consumeRecoveryQuota() -> Bool {
        let now = ContinuousClock.now
        recentRecoveryInstants.removeAll { $0.duration(to: now) >= Self.recoveryWindow }
        guard recentRecoveryInstants.count < Self.maxRecoveriesPerWindow else { return false }
        recentRecoveryInstants.append(now)
        return true
    }

    /// Resolves a ready transport for guest-facing operations, joining an in-flight boot/recovery
    /// or triggering recovery after an unexpected stop instead of failing immediately.
    private func ensureReadyTransport() async throws -> MicrotermDualChannelTransport {
        if broadcaster.currentState == .ready, let transport {
            return transport
        }
        if inFlightBootTask != nil {
            try await boot()
        } else {
            try await recoverFromUnexpectedStopIfNeeded(trigger: "on_demand")
        }
        guard broadcaster.currentState == .ready, let transport else {
            throw RuntimeError.notReady(currentState: broadcaster.currentState)
        }
        return transport
    }

    private func teardownResources(generation: UInt64, error: Error) async {
        if let waiter = bridgeReadyWaiter, waiter.generation == generation {
            bridgeReadyWaiter = nil
            waiter.continuation.resume(throwing: error)
        }

        let (procs, ptys) = streamTable.drainAll()
        for proc in procs { proc.finishWithError(error) }
        for pty in ptys { pty.finish(error: error) }

        let currentTransport = self.transport
        self.transport = nil
        currentTransport?.failAndStop(reason: error.localizedDescription)

        self.l2NetworkProxy?.stop()
        self.l2NetworkProxy = nil

        self.httpServer?.stop()
        self.httpServer = nil

        self.eventBridge = nil

        if let host = self.webViewHost {
            self.webViewHost = nil
            await host.teardown()
        }

        wasiFS.revokeGenerationAndCloseHandles(generation)
        wasiFS.closeAll()
        diskStore.revokeGenerationAndDrain(generation)
        rootfsStore.revokeGenerationAndDrain(generation)
        unregisterCapabilityTokensFromRedaction()
    }

    // MARK: - Internal Helpers

    private func handleBridgeReady(generation: UInt64) {
        guard generation == activeGeneration,
              let waiter = bridgeReadyWaiter,
              waiter.generation == generation else {
            return
        }
        bridgeReadyWaiter = nil
        waiter.continuation.resume(returning: ())
    }

    private func waitForBridgeReady(generation: UInt64) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || generation != activeGeneration {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                bridgeReadyWaiter = (generation, continuation)
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelBridgeReadyWaiter(generation: generation)
            }
        }
    }

    private func cancelBridgeReadyWaiter(generation: UInt64) {
        guard let waiter = bridgeReadyWaiter, waiter.generation == generation else { return }
        bridgeReadyWaiter = nil
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func sendControlRPC(method: String, params: [String: any Sendable]) async throws -> Data {
        let activeTransport = try await ensureReadyTransport()
        return try await activeTransport.sendRPCRequest(method: method, params: params, timeout: .seconds(15))
    }

    private func makeGuestVFSBridge(
        using explicitTransport: MicrotermDualChannelTransport? = nil
    ) -> MicrotermGuestVFSBridge {
        MicrotermGuestVFSBridge(
            callRPC: { [weak self] method, params in
                guard let self else { throw RuntimeError.notReady(currentState: .stopped) }
                if let explicitTransport {
                    return try await explicitTransport.sendRPCRequest(method: method, params: params, timeout: .seconds(15))
                }
                return try await self.sendControlRPC(method: method, params: params)
            },
            runCommand: { [weak self] executable, arguments, stdin in
                guard let self else { throw RuntimeError.notReady(currentState: .stopped) }
                return try await self.runInternalShell(executable, arguments: arguments, stdin: stdin, using: explicitTransport)
            }
        )
    }

    private func runInternalShell(
        _ executable: String,
        arguments: [String],
        stdin: Data?,
        using explicitTransport: MicrotermDualChannelTransport? = nil
    ) async throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        let activeTransport: MicrotermDualChannelTransport
        if let explicitTransport {
            activeTransport = explicitTransport
        } else {
            if broadcaster.currentState != .ready {
                try await boot()
            }
            guard let t = self.transport else {
                throw RuntimeError.notReady(currentState: broadcaster.currentState)
            }
            activeTransport = t
        }
        let context = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: "/")
        let request = ExecRequest(
            executable: executable,
            arguments: arguments,
            workingDirectory: "/",
            environment: [:],
            timeout: .seconds(30),
            mergeStderr: false,
            stdinMode: stdin == nil ? .null : .pipe
        )
        let exec = try await spawnInternal(
            request,
            in: context,
            using: activeTransport,
            includeUserEnvironment: false
        )
        if let stdin {
            if !stdin.isEmpty {
                try await exec.sendStdin(stdin)
            }
            await exec.closeStdin()
        }

        var stdout = Data()
        var stderr = Data()
        var exitCode: Int32 = -1
        for try await event in exec.events {
            switch event {
            case .output(.stdout, let data): stdout.append(data)
            case .output(.stderr, let data): stderr.append(data)
            case .exited(let code, _): exitCode = code
            }
        }
        return (exitCode, stdout, stderr)
    }

    private static let runtimeDefaultEnvironment: [String: String] = [
        "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    ]

    static func composeExecCommand(
        executable: String,
        arguments: [String],
        environment: [String: String]
    ) -> String {
        let envPrefix = environment.keys.sorted().map { k in
            "\(k)=\(LocalEnvironmentStore.shellQuote(environment[k] ?? ""))"
        }.joined(separator: " ")
        let argv = ([executable] + arguments).map { LocalEnvironmentStore.shellQuote($0) }.joined(separator: " ")
        return envPrefix.isEmpty ? "exec \(argv)" : "exec env -- \(envPrefix) \(argv)"
    }

    private static func mapSpawnError(_ error: Error) -> RuntimeError {
        if case MicrotermMHRCDecodeError.payloadTooLarge(let actual, let limit) = error {
            return .spawnFailed(
                reason: "Command and environment payload (\(actual) bytes) exceeds Microterm control frame limit (\(limit) bytes)."
            )
        }
        return .spawnFailed(reason: error.localizedDescription)
    }

    private func loadRootBackupInfo() -> RootHomeBackupInfo? {
        guard let data = try? Data(contentsOf: rootBackupMetadataURL) else { return nil }
        return try? JSONDecoder().decode(RootHomeBackupInfo.self, from: data)
    }

    private func registerCapabilityTokensForRedaction(_ tokens: [String]) {
        unregisterCapabilityTokensFromRedaction()
        activeCapabilityTokens = tokens
        for token in tokens {
            redactor?.registerSecret(token)
        }
    }

    private func unregisterCapabilityTokensFromRedaction() {
        for token in activeCapabilityTokens {
            redactor?.unregisterSecret(token)
        }
        activeCapabilityTokens.removeAll()
    }

    private static func parseUInt64Param(_ raw: Any?) -> UInt64 {
        if let str = raw as? String, let parsed = UInt64(str) {
            return parsed
        }
        if let num = raw as? NSNumber {
            return num.uint64Value
        }
        return 0
    }

    private static func generateCapabilityToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    private static func calculateDirectorySize(at url: URL) async throws -> Int64 {
        await Task.detached(priority: .utility) {
            Self.calculateDirectorySizeSync(at: url)
        }.value
    }

    private static func calculateDirectorySizeSync(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let itemURL as URL in enumerator {
            guard let vals = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  vals.isRegularFile == true else {
                continue
            }
            total += Int64(vals.totalFileAllocatedSize ?? vals.fileSize ?? 0)
        }
        return total
    }
}

private extension RuntimeState {
    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}
