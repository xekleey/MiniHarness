import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import Testing
@testable import MiniHarness

private actor RootfsTestSecretVault: SecretVault {
    private var storage: [String: String] = [:]

    func setSecret(_ value: String, forKey key: String) async throws {
        storage[key] = value
    }

    func secret(forKey key: String) async throws -> String? {
        storage[key]
    }

    func deleteSecret(forKey key: String) async throws {
        storage.removeValue(forKey: key)
    }

    func allKeys() async throws -> [String] {
        storage.keys.sorted()
    }

    func allSecretValues() async throws -> [String] {
        Array(storage.values)
    }
}

// MARK: - Mock Runtime (Full ISH-Style Capabilities)

private actor MockLocalRootfsRuntime: RuntimeEnvironmentManageable, PackageMirrorConfigurable, ContainerDNSConfigurable {
    nonisolated let descriptor = RuntimeDescriptor(
        id: "mock-local-rootfs",
        displayName: "Mock Local Linux",
        architecture: "aarch64",
        osSummary: "Alpine Linux 3.21 (Mock)",
        shellDialect: .busyboxAsh,
        capabilities: [.interactivePTY, .bindMount, .snapshot]
    )

    nonisolated let rootfsDirectoryURL: URL
    nonisolated let workspacesDirectoryURL: URL
    nonisolated let guestTempDirectoryURL: URL?
    private nonisolated let dnsFileURL: URL
    private nonisolated let broadcaster = StateBroadcaster<RuntimeState>(initialState: .uninitialized)
    private let layout: WorkspaceStorageLayout
    private let guestVFS: LocalDirectoryGuestVFS

    var isInstalled: Bool
    var booted: Bool
    var didResetWhileBooted: Bool = false
    var freshInstallNeedsMirrorAutoDetect: Bool = false
    var backupInfo: RootHomeBackupInfo?
    var appliedMirrors: [MirrorCategory] = []
    var clearedTempBytes: Int64 = 12_345

    private let dnsStore: ContainerDNSSettingsStore
    private let mirrorStore: MirrorConfigurationStore

    init(
        baseDirectory: URL,
        dnsStore: ContainerDNSSettingsStore,
        mirrorStore: MirrorConfigurationStore,
        isInstalled: Bool = true,
        booted: Bool = true,
        freshInstallNeedsMirrorAutoDetect: Bool = false
    ) {
        self.layout = WorkspaceStorageLayout(baseDirectory: baseDirectory)
        let rootfsDir = baseDirectory.appendingPathComponent("ish/rootfs", isDirectory: true)
        self.rootfsDirectoryURL = rootfsDir
        self.workspacesDirectoryURL = layout.workspacesDirectory
        self.guestTempDirectoryURL = rootfsDir.appendingPathComponent("data/tmp", isDirectory: true)
        self.dnsFileURL = baseDirectory.appendingPathComponent("ish/dns/resolv.conf", isDirectory: false)
        self.guestVFS = LocalDirectoryGuestVFS(rootDirectory: rootfsDir.appendingPathComponent("data", isDirectory: true))
        self.dnsStore = dnsStore
        self.mirrorStore = mirrorStore
        self.isInstalled = isInstalled
        self.booted = booted
        self.freshInstallNeedsMirrorAutoDetect = freshInstallNeedsMirrorAutoDetect
        if booted {
            broadcaster.send(.ready)
        }
    }

    var currentState: RuntimeState { broadcaster.currentState }
    nonisolated func subscribeState() -> AsyncStream<RuntimeState> { broadcaster.subscribe() }

    func prepare() async throws { isInstalled = true }
    func boot() async throws {
        isInstalled = true
        booted = true
        broadcaster.send(.ready)
    }
    func suspend() async { broadcaster.send(.suspended) }
    func resume() async throws { broadcaster.send(.ready) }
    func shutdown() async {
        booted = false
        broadcaster.send(.stopped)
    }
    func reclaimMemory(urgency: MemoryUrgency) async {}
    func releaseSession(_ sessionID: SessionID) async {}

    func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
        throw RuntimeError.unsupportedCapability("spawn")
    }

    nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
        MountedRuntimeFileSystem(runtimeID: descriptor.id, context: context, layout: layout, guestVFS: guestVFS)
    }

    func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
        SessionStoragePaths.localDefault(for: sessionID)
    }

    func rootfsStatus() async -> RootfsStatusSnapshot {
        RootfsStatusSnapshot(
            isInstalled: isInstalled,
            installedVersion: isInstalled ? "debian-13-mock" : nil,
            expectedVersion: "debian-13-mock",
            architecture: "aarch64",
            rootfsPath: rootfsDirectoryURL.path,
            didResetWhileBooted: didResetWhileBooted,
            freshInstallNeedsMirrorAutoDetect: freshInstallNeedsMirrorAutoDetect,
            rootBackupInfo: backupInfo
        )
    }

    func isKernelBooted() async -> Bool { booted }

    func storageUsageSnapshot() async throws -> RuntimeStorageUsageSnapshot {
        RuntimeStorageUsageSnapshot(
            systemAllocatedBytes: 0,
            systemLogicalCapacityBytes: nil,
            workspacesBytes: 0,
            guestTempBytes: clearedTempBytes,
            backupBytes: backupInfo?.totalBytes
        )
    }

    func installOrPrepareRootfs(onProgress: @escaping @Sendable (Double) -> Void) async throws {
        onProgress(0.5)
        isInstalled = true
        onProgress(1.0)
    }

    func resetRootfs(backupRootHome: Bool) async throws -> RootfsResetOutcome {
        if backupRootHome {
            backupInfo = RootHomeBackupInfo(
                createdAt: Date(),
                fileCount: 3,
                totalBytes: 2048,
                filePermissions: ["bin/run.sh": 0o755]
            )
        }
        if booted {
            isInstalled = false
            didResetWhileBooted = true
            broadcaster.send(.stopped)
            return .deletedRequiresRelaunch(rootBackupCreated: backupRootHome)
        } else {
            isInstalled = true
            return .rebuiltImmediately(rootBackupCreated: backupRootHome)
        }
    }

    func backupRootHome() async throws -> RootHomeBackupInfo {
        let info = RootHomeBackupInfo(
            createdAt: Date(),
            fileCount: 4,
            totalBytes: 4096,
            filePermissions: ["bin/run.sh": 0o755]
        )
        backupInfo = info
        return info
    }

    func restoreRootHomeFromBackup() async throws -> Int {
        guard let info = backupInfo else {
            throw RuntimeError.fileNotFound(path: "root-backup")
        }
        return info.fileCount
    }

    func deleteRootHomeBackup() async throws {
        backupInfo = nil
    }

    func clearGuestTemporaryFiles() async throws -> Int64 {
        clearedTempBytes
    }

    nonisolated var supportedMirrorCategories: [MirrorCategory] { [.alpine, .pip, .npm] }
    nonisolated var alpineBranch: String { "v3.21" }

    func consumeFreshInstallMirrorAutoDetectFlag() async -> Bool {
        guard freshInstallNeedsMirrorAutoDetect else { return false }
        freshInstallNeedsMirrorAutoDetect = false
        return true
    }

    @discardableResult
    func applyMirrorConfiguration(for category: MirrorCategory) async throws -> Bool {
        guard booted, !didResetWhileBooted else { return false }
        appliedMirrors.append(category)
        return true
    }

    func applyAllMirrorConfigurations() async throws {
        guard booted, !didResetWhileBooted else { return }
        for cat in MirrorCategory.allCases {
            appliedMirrors.append(cat)
        }
    }

    @discardableResult
    func applyConfiguredDNS() async throws -> [String] {
        try dnsStore.writeEffectiveResolvConf(to: dnsFileURL)
    }

    func readActiveNameservers() async -> [String] {
        let existing = ContainerDNSSettingsStore.readNameservers(from: dnsFileURL)
        if !existing.isEmpty { return existing }
        return (try? dnsStore.writeEffectiveResolvConf(to: dnsFileURL)) ?? []
    }
}

/// Minimal mock runtime simulating a kernel that conforms only to `ExecutionRuntime` + `ContainerDNSConfigurable`.
private actor MockWasmKernelRuntime: ExecutionRuntime, ContainerDNSConfigurable {
    nonisolated let descriptor = RuntimeDescriptor(
        id: "microterm-wasm",
        displayName: "Microterm Linux (Wasm)",
        architecture: "aarch64",
        osSummary: "Linux 7.4 (Debian 13 via TinyARM)",
        shellDialect: .bash,
        capabilities: [.interactivePTY, .bindMount, .portForwarding, .snapshot]
    )

    private nonisolated let broadcaster = StateBroadcaster<RuntimeState>(initialState: .ready)
    private let layout: WorkspaceStorageLayout
    private let guestVFS: LocalDirectoryGuestVFS
    private let dnsStore: ContainerDNSSettingsStore
    private nonisolated let dnsFileURL: URL

    init(baseDirectory: URL, dnsStore: ContainerDNSSettingsStore) {
        self.layout = WorkspaceStorageLayout(baseDirectory: baseDirectory)
        self.guestVFS = LocalDirectoryGuestVFS(
            rootDirectory: baseDirectory.appendingPathComponent("microterm/guest", isDirectory: true)
        )
        self.dnsStore = dnsStore
        self.dnsFileURL = baseDirectory.appendingPathComponent("microterm/dns/resolv.conf", isDirectory: false)
    }

    var currentState: RuntimeState { broadcaster.currentState }
    nonisolated func subscribeState() -> AsyncStream<RuntimeState> { broadcaster.subscribe() }

    func prepare() async throws {}
    func boot() async throws { broadcaster.send(.ready) }
    func suspend() async { broadcaster.send(.suspended) }
    func resume() async throws { broadcaster.send(.ready) }
    func shutdown() async { broadcaster.send(.stopped) }
    func reclaimMemory(urgency: MemoryUrgency) async {}
    func releaseSession(_ sessionID: SessionID) async {}

    func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
        throw RuntimeError.unsupportedCapability("spawn")
    }

    nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
        MountedRuntimeFileSystem(runtimeID: descriptor.id, context: context, layout: layout, guestVFS: guestVFS)
    }

    func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
        SessionStoragePaths.localDefault(for: sessionID)
    }

    @discardableResult
    func applyConfiguredDNS() async throws -> [String] {
        try dnsStore.writeEffectiveResolvConf(to: dnsFileURL)
    }

    func readActiveNameservers() async -> [String] {
        let existing = ContainerDNSSettingsStore.readNameservers(from: dnsFileURL)
        if !existing.isEmpty { return existing }
        return (try? dnsStore.writeEffectiveResolvConf(to: dnsFileURL)) ?? []
    }
}

// MARK: - Rootfs Management Unit Tests

@Suite("Rootfs Management Subsystem Tests")
struct RootfsManagementTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "dev.miniharness.tests.rootfs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-rootfs-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Container DNS Settings (Host-Backed resolv.conf)

    @Test("ContainerDNSSettings parses IPv4/IPv6, writes host resolv.conf before boot, and tracks isUsingCustomServersNow")
    func containerDNSParsingAndHostFile() throws {
        let baseDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let parsed = ContainerDNSSettingsStore.parse("1.1.1.1, 223.5.5.5\n2606:4700:4700::1111 1.1.1.1\nnot-an-ip 999.0.0.1")
        #expect(parsed.servers == ["1.1.1.1", "223.5.5.5", "2606:4700:4700::1111"])
        #expect(parsed.invalid == ["not-an-ip", "999.0.0.1"])
        #expect(!parsed.isValidForCustomMode)

        let store = ContainerDNSSettingsStore(defaults: defaults) {
            "nameserver 192.168.1.1\n"
        }
        let resolvFile = baseDir.appendingPathComponent("ish/dns/resolv.conf")

        #expect(store.mode == .auto)
        #expect(!store.isUsingCustomServersNow)
        let autoServers = try store.writeEffectiveResolvConf(to: resolvFile)
        #expect(autoServers == ["192.168.1.1"])
        #expect(ContainerDNSSettingsStore.readNameservers(from: resolvFile) == ["192.168.1.1"])

        // Custom mode without saved servers still uses system DNS and does NOT claim custom is active.
        store.setMode(.custom)
        #expect(!store.isUsingCustomServersNow)
        let customEmptyServers = try store.writeEffectiveResolvConf(to: resolvFile)
        #expect(customEmptyServers == ["192.168.1.1"])

        let saved = store.saveCustomServers(from: "223.5.5.5, 1.1.1.1")
        #expect(saved.isValidForCustomMode)
        #expect(store.isUsingCustomServersNow)
        let customServers = try store.writeEffectiveResolvConf(to: resolvFile)
        #expect(customServers == ["223.5.5.5", "1.1.1.1"])
        #expect(ContainerDNSSettingsStore.readNameservers(from: resolvFile) == ["223.5.5.5", "1.1.1.1"])

        store.setMode(.auto)
        #expect(!store.isUsingCustomServersNow)
        let restoredAuto = try store.writeEffectiveResolvConf(to: resolvFile)
        #expect(restoredAuto == ["192.168.1.1"])
    }

    // MARK: - Mirror Configuration & Speed Test

    @Test("MirrorConfigRenderer uses /etc/pip.conf and preserves unrelated .npmrc entries")
    func mirrorConfigRendering() {
        let tunaAlpine = MirrorCatalog.mirror(id: "alpine.tuna")!
        let alpineAction = MirrorConfigRenderer.configAction(for: .alpine, activeMirror: tunaAlpine)
        #expect(
            alpineAction == .write(
                guestPath: "/etc/apk/repositories",
                content: "https://mirrors.tuna.tsinghua.edu.cn/alpine/v3.21/main\nhttps://mirrors.tuna.tsinghua.edu.cn/alpine/v3.21/community\n"
            )
        )

        let alpineReset = MirrorConfigRenderer.configAction(for: .alpine, activeMirror: nil)
        #expect(
            alpineReset == .write(
                guestPath: "/etc/apk/repositories",
                content: "https://dl-cdn.alpinelinux.org/alpine/v3.21/main\nhttps://dl-cdn.alpinelinux.org/alpine/v3.21/community\n"
            )
        )

        let aliyunPip = MirrorCatalog.mirror(id: "pip.aliyun")!
        let pipAction = MirrorConfigRenderer.configAction(for: .pip, activeMirror: aliyunPip)
        if case .write(let path, let content) = pipAction {
            #expect(path == "/etc/pip.conf")
            #expect(content.contains("break-system-packages = true"))
            #expect(content.contains("index-url = https://mirrors.aliyun.com/pypi/simple/"))
            #expect(content.contains("trusted-host = mirrors.aliyun.com"))
        } else {
            Issue.record("Expected write action for custom pip mirror")
        }
        #expect(MirrorConfigRenderer.configAction(for: .pip, activeMirror: nil) == .removeIfExists(guestPath: "/etc/pip.conf"))

        let npmmirror = MirrorCatalog.mirror(id: "npm.npmmirror")!
        let existingNpmrc = "always-auth=true\nregistry=https://old.example.com/\nloglevel=warn\n"
        let npmAction = MirrorConfigRenderer.configAction(
            for: .npm,
            activeMirror: npmmirror,
            existingContent: existingNpmrc
        )
        #expect(
            npmAction == .write(
                guestPath: "/root/.npmrc",
                content: "always-auth=true\nloglevel=warn\nregistry=https://registry.npmmirror.com/\n"
            )
        )

        let npmRestoreWithExtra = MirrorConfigRenderer.configAction(
            for: .npm,
            activeMirror: nil,
            existingContent: existingNpmrc
        )
        #expect(
            npmRestoreWithExtra == .write(
                guestPath: "/root/.npmrc",
                content: "always-auth=true\nloglevel=warn\n"
            )
        )

        let npmRestoreEmpty = MirrorConfigRenderer.configAction(
            for: .npm,
            activeMirror: nil,
            existingContent: "registry=https://registry.npmmirror.com/\n"
        )
        #expect(npmRestoreEmpty == .removeIfExists(guestPath: "/root/.npmrc"))
    }

    @Test("MirrorConfigurationStore selectMirror synchronizes custom toggle unambiguously")
    func mirrorSelectToggleSync() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let latencies: [String: Int?] = [
            "npm.official": 450,
            "npm.npmmirror": 65,
            "npm.huawei": nil,
            "npm.tencent": 120,
        ]
        let store = MirrorConfigurationStore(defaults: defaults) { mirror in
            let ms = latencies[mirror.id] ?? nil
            return MirrorSpeedTestResult(
                mirror: mirror,
                latencyMs: ms,
                error: ms == nil ? "HTTP 405" : nil
            )
        }

        let results = await store.benchmark(mirrors: MirrorCatalog.mirrors(for: .npm))
        #expect(results.count == 4)
        #expect(results[0].mirror.id == "npm.npmmirror")
        #expect(results[3].error == "HTTP 405")

        // Selecting third-party mirror activates custom mode automatically.
        store.selectMirror(results[0].mirror)
        #expect(store.useCustomMirror(for: .npm))
        #expect(store.activeMirror(for: .npm)?.id == "npm.npmmirror")

        // Selecting official mirror disables custom mode automatically.
        let official = MirrorCatalog.mirror(id: "npm.official")!
        store.selectMirror(official)
        #expect(!store.useCustomMirror(for: .npm))
        #expect(store.activeMirror(for: .npm) == nil)
    }

    // MARK: - LinuxRuntimeViewModel

    @Test("LinuxRuntimeViewModel auto-sizes, syncs mirrors/DNS, clears /tmp, and performs direct reset")
    @MainActor
    func rootfsViewModelTransitions() async throws {
        let baseDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let dnsStore = ContainerDNSSettingsStore(defaults: defaults) {
            "nameserver 192.168.1.1\n"
        }
        let mirrorStore = MirrorConfigurationStore(defaults: defaults) { mirror in
            MirrorSpeedTestResult(mirror: mirror, latencyMs: mirror.id == "alpine.tuna" ? 42 : 300, error: nil)
        }
        let mockRuntime = MockLocalRootfsRuntime(
            baseDirectory: baseDir,
            dnsStore: dnsStore,
            mirrorStore: mirrorStore,
            isInstalled: true,
            booted: true
        )
        let container = try AppContainer(
            baseDirectory: baseDir,
            secretVault: RootfsTestSecretVault(),
            runtime: mockRuntime,
            attachFatalSignalRecorder: false,
            dnsSettingsStore: dnsStore,
            mirrorStore: mirrorStore
        )

        let vm = LinuxRuntimeViewModel(
            container: container,
            runtimeOverride: mockRuntime,
            diskSizeCalculator: { url in
                if url.lastPathComponent == "tmp" { return 4_000_000 }
                if url.lastPathComponent == "rootfs" { return 120_000_000 }
                return 8_000_000
            }
        )

        // Reload triggers automatic background disk sizing and populates DNS In Use.
        await vm.reload()
        try await Task.sleep(for: .milliseconds(50))
        #expect(vm.isSupported)
        #expect(vm.supportsEnvironmentManagement)
        #expect(vm.supportsPackageMirrors)
        #expect(vm.supportsContainerDNS)
        #expect(vm.status?.isInstalled == true)
        #expect(vm.activeNameservers == ["192.168.1.1"])
        #expect(vm.rootfsSizeBytes == 120_000_000)
        #expect(vm.workspacesSizeBytes == 8_000_000)
        #expect(vm.guestTempSizeBytes == 4_000_000)

        // Selecting a third-party mirror enables custom mode & applies immediately; selecting official disables it.
        let tuna = MirrorCatalog.mirror(id: "alpine.tuna")!
        let official = MirrorCatalog.mirror(id: "alpine.official")!
        await vm.selectMirror(tuna)
        #expect(vm.isCustomMirrorActive(for: .alpine))
        #expect(vm.isMirrorEffectivelySelected(tuna))
        await vm.selectMirror(official)
        #expect(!vm.isCustomMirrorActive(for: .alpine))
        #expect(vm.isMirrorEffectivelySelected(official))
        let applied = await mockRuntime.appliedMirrors
        #expect(applied == [.alpine, .alpine])

        // Container DNS Custom (empty) warns instead of claiming custom applied; saving applies cleanly.
        await vm.setDNSMode(.custom)
        #expect(vm.statusNotice == String(localized: "Using system DNS until you save custom DNS servers."))
        vm.dnsDraft = "1.1.1.1\n223.5.5.5"
        await vm.saveCustomDNS()
        #expect(vm.activeNameservers == ["1.1.1.1", "223.5.5.5"])
        await vm.setDNSMode(.auto)
        #expect(vm.activeNameservers == ["192.168.1.1"])

        // Clear /tmp temporary files
        await vm.clearTemporaryFiles()
        #expect(vm.statusNotice?.contains("/tmp") == true)

        // Direct reset while booted backs up /root, deletes rootfs, and marks didResetWhileBooted.
        await vm.resetRootfs(backupRootHome: true)
        #expect(vm.didResetWhileBooted)
        #expect(vm.status?.isInstalled == false)
        #expect(vm.status?.rootBackupInfo?.fileCount == 3)

        await vm.deleteRootHomeBackup()
        #expect(vm.status?.rootBackupInfo == nil)
    }

    @Test("LinuxRuntimeViewModel hides unimplemented capabilities for minimal runtimes")
    @MainActor
    func capabilityGatingForMinimalRuntime() async throws {
        let baseDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let dnsStore = ContainerDNSSettingsStore(defaults: defaults) {
            "nameserver 9.9.9.9\n"
        }
        let wasmRuntime = MockWasmKernelRuntime(baseDirectory: baseDir, dnsStore: dnsStore)
        let container = try AppContainer(
            baseDirectory: baseDir,
            secretVault: RootfsTestSecretVault(),
            runtime: wasmRuntime,
            attachFatalSignalRecorder: false,
            dnsSettingsStore: dnsStore
        )

        let vm = LinuxRuntimeViewModel(container: container, runtimeOverride: wasmRuntime)
        await vm.reload()

        #expect(vm.isSupported)
        #expect(vm.isKernelBooted)
        #expect(!vm.supportsEnvironmentManagement)
        #expect(!vm.supportsPackageMirrors)
        #expect(vm.supportsContainerDNS)
        #expect(vm.activeNameservers == ["9.9.9.9"])
    }

    // MARK: - Linux Root File Browser Protection & Guest VFS Preview

    @Test("FileBrowserViewModel protects system directories and stages guest VFS files for preview")
    @MainActor
    func linuxRootBrowserSafetyAndVFSPreview() async throws {
        let baseDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let dnsStore = ContainerDNSSettingsStore(defaults: defaults)
        let mirrorStore = MirrorConfigurationStore(defaults: defaults)
        let mockRuntime = MockLocalRootfsRuntime(
            baseDirectory: baseDir,
            dnsStore: dnsStore,
            mirrorStore: mirrorStore,
            isInstalled: true,
            booted: true
        )
        let container = try AppContainer(
            baseDirectory: baseDir,
            secretVault: RootfsTestSecretVault(),
            runtime: mockRuntime,
            attachFatalSignalRecorder: false,
            dnsSettingsStore: dnsStore,
            mirrorStore: mirrorStore
        )

        // Seed a guest virtual file at /etc/apk/repositories inside mock guestVFS.
        let etcDir = baseDir.appendingPathComponent("ish/rootfs/data/etc/apk", isDirectory: true)
        try FileManager.default.createDirectory(at: etcDir, withIntermediateDirectories: true)
        try Data("https://dl-cdn.alpinelinux.org/alpine/v3.21/main\n".utf8)
            .write(to: etcDir.appendingPathComponent("repositories"))

        let filesVM = FileBrowserViewModel(
            container: container,
            initialDirectory: "/",
            sessionID: nil
        )

        // System directories must be protected from deletion.
        #expect(FileBrowserViewModel.isProtectedSystemPath("/etc"))
        #expect(FileBrowserViewModel.isProtectedSystemPath("/usr"))
        #expect(FileBrowserViewModel.isProtectedSystemPath("/workspaces"))
        #expect(FileBrowserViewModel.isProtectedSystemPath("/var/harness"))
        #expect(!FileBrowserViewModel.isProtectedSystemPath("/etc/custom.txt"))

        let etcEntry = FileEntry(
            name: "etc",
            guestPath: "/etc",
            stat: FileStat(kind: .directory, size: 0, modifiedAt: nil, permissions: 0o755)
        )
        await filesVM.deleteEntry(etcEntry)
        #expect(filesVM.errorMessage?.contains("/etc") == true)

        // Guest VFS file stages cleanly for ResourcePreviewSheet instead of throwing host-URL error.
        await filesVM.openPreview(forPath: "/etc/apk/repositories")
        let preview = try #require(filesVM.selectedPreviewResource)
        #expect(preview.guestPath == "/etc/apk/repositories")
        #expect(preview.exists)
        #expect(try String(contentsOf: preview.hostURL, encoding: .utf8).contains("alpinelinux.org"))
    }
}
