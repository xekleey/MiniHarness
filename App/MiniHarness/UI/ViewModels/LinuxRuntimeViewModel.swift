import Darwin
import Foundation
import MiniRuntimeSPI
import os

private final class CancellableTaskBox: Sendable {
    private let lock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    func replace(with task: Task<Void, Never>?) {
        let previous = lock.withLock { slot -> Task<Void, Never>? in
            let old = slot
            slot = task
            return old
        }
        previous?.cancel()
    }

    func cancel() {
        replace(with: nil)
    }

    deinit {
        cancel()
    }
}

/// `@MainActor @Observable` view model driving `LinuxRuntimeView` and `MirrorCategoryDetailView`.
///
/// Observes `RuntimeRegistry`'s active local runtime slot (`ActiveLocalRuntimeSnapshot`) and
/// dynamically probes the active `ExecutionRuntime`'s optional capabilities:
/// - `RuntimeEnvironmentManageable` (system rootfs / image status, storage usage, reset, `/root` backup, `/tmp` cleanup)
/// - `PackageMirrorConfigurable` (Debian APT / pip / npm mirrors supported by the active kernel)
/// - `ContainerDNSConfigurable` (host-backed Auto vs Custom DNS)
@MainActor
@Observable
final class LinuxRuntimeViewModel {
    let container: AppContainer
    private let runtimeOverride: (any ExecutionRuntime)?
    private let customDiskSizeCalculator: (@Sendable (URL) async throws -> Int64)?

    // MARK: - Local Engine Slot Snapshot

    private(set) var activeLocalSnapshot: ActiveLocalRuntimeSnapshot
    private var lastObservedGeneration: UInt64
    private let slotObserverTaskBox = CancellableTaskBox()

    // MARK: - Active Runtime & Capability Snapshots

    private(set) var runtimeState: RuntimeState = .uninitialized
    private(set) var status: RootfsStatusSnapshot?
    private(set) var isKernelBooted: Bool = false
    private(set) var isProcessing: Bool = false
    private(set) var processingMessage: String?
    private(set) var installProgress: Double = 0
    var statusNotice: String?
    var errorMessage: String?

    // MARK: - Automatic Cancellable Disk Usage

    private(set) var rootfsSizeBytes: Int64?
    private(set) var systemLogicalCapacityBytes: Int64?
    private(set) var workspacesSizeBytes: Int64?
    private(set) var guestTempSizeBytes: Int64?
    private(set) var backupSizeBytes: Int64?
    private(set) var isCalculatingSize: Bool = false
    private let sizeTaskBox = CancellableTaskBox()

    // MARK: - Package Mirrors State

    private(set) var mirrorResults: [MirrorCategory: [MirrorSpeedTestResult]] = [:]
    private(set) var isTestingMirrors: Bool = false
    private(set) var mirrorTestProgress: Double = 0
    private(set) var selectedMirrorIDByCategory: [MirrorCategory: String] = [:]
    private(set) var useCustomMirrorByCategory: [MirrorCategory: Bool] = [:]
    private let mirrorTestTaskBox = CancellableTaskBox()

    // MARK: - Container Network (DNS) State

    private(set) var dnsMode: ContainerDNSMode = .auto
    var dnsDraft: String = ""
    private(set) var activeNameservers: [String] = []

    init(
        container: AppContainer,
        runtimeOverride: (any ExecutionRuntime)? = nil,
        diskSizeCalculator: (@Sendable (URL) async throws -> Int64)? = nil
    ) {
        self.container = container
        self.runtimeOverride = runtimeOverride
        self.customDiskSizeCalculator = diskSizeCalculator
        let initialSlot = container.runtimeRegistry.activeLocalSnapshot
        self.activeLocalSnapshot = initialSlot
        self.lastObservedGeneration = initialSlot.generation
        loadMirrorSelectionsFromStore()
        loadDNSSettingsFromStore()
    }

    var localCatalog: [LocalRuntimeCatalogDescriptor] {
        runtimeOverride == nil ? activeLocalSnapshot.catalog : []
    }

    var activeLocalRuntimeID: RuntimeID? {
        activeRuntime?.descriptor.id ?? activeLocalSnapshot.effectiveRuntimeID
    }

    var fallbackReason: String? {
        runtimeOverride == nil ? activeLocalSnapshot.fallbackReason : nil
    }

    var activeAlpineBranch: String {
        mirrorRuntime?.alpineBranch ?? MirrorCatalog.defaultAlpineBranch
    }

    var supportsCleanShutdown: Bool {
        environmentRuntime?.shutdownCapability == .cleanProcessTeardown
    }

    var activeRuntime: (any ExecutionRuntime)? {
        runtimeOverride ?? activeLocalSnapshot.runtime ?? container.activeLocalRuntime
    }

    var environmentRuntime: (any RuntimeEnvironmentManageable)? {
        activeRuntime as? any RuntimeEnvironmentManageable
    }

    var mirrorRuntime: (any PackageMirrorConfigurable)? {
        activeRuntime as? any PackageMirrorConfigurable
    }

    var dnsRuntime: (any ContainerDNSConfigurable)? {
        activeRuntime as? any ContainerDNSConfigurable
    }

    var isSupported: Bool {
        activeRuntime != nil
    }

    var supportsEnvironmentManagement: Bool {
        environmentRuntime != nil
    }

    var supportsPackageMirrors: Bool {
        mirrorRuntime != nil && !supportedMirrorCategories.isEmpty
    }

    var supportsContainerDNS: Bool {
        dnsRuntime != nil
    }

    var supportedMirrorCategories: [MirrorCategory] {
        mirrorRuntime?.supportedMirrorCategories ?? []
    }

    var didResetWhileBooted: Bool {
        status?.didResetWhileBooted == true
    }

    var canOperateOnEnvironment: Bool {
        guard !didResetWhileBooted else { return false }
        if let status {
            return status.isInstalled
        }
        return activeRuntime != nil
    }

    var dnsParseResult: ContainerDNSParseResult {
        ContainerDNSSettingsStore.parse(dnsDraft)
    }

    var dnsDraftChanged: Bool {
        dnsParseResult.servers != container.dnsSettingsStore.savedServers
    }

    var formattedRootfsSize: String? {
        guard let bytes = rootfsSizeBytes else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var formattedSystemLogicalCapacity: String? {
        guard let bytes = systemLogicalCapacityBytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var formattedWorkspacesSize: String? {
        guard let bytes = workspacesSizeBytes else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var formattedGuestTempSize: String? {
        guard let bytes = guestTempSizeBytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var formattedBackupSize: String? {
        guard let bytes = backupSizeBytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - Refresh, Local Engine Switching & Cleanup

    func startObservingLocalSlot() {
        guard runtimeOverride == nil else { return }
        let stream = container.runtimeRegistry.subscribeActiveLocalRuntime()
        let task = Task { [weak self] in
            for await snapshot in stream {
                guard let self, !Task.isCancelled else { return }
                let generationChanged = snapshot.generation != self.lastObservedGeneration
                self.activeLocalSnapshot = snapshot
                if generationChanged {
                    self.lastObservedGeneration = snapshot.generation
                    self.sizeTaskBox.cancel()
                    self.isCalculatingSize = false
                    self.mirrorTestTaskBox.cancel()
                    self.isTestingMirrors = false
                    self.rootfsSizeBytes = nil
                    self.systemLogicalCapacityBytes = nil
                    self.workspacesSizeBytes = nil
                    self.guestTempSizeBytes = nil
                    self.backupSizeBytes = nil
                    self.mirrorResults = [:]
                    await self.reload()
                } else {
                    self.runtimeState = snapshot.state
                    if let envRuntime = self.environmentRuntime {
                        self.isKernelBooted = await envRuntime.isKernelBooted()
                    } else {
                        self.isKernelBooted = snapshot.state.isReady
                    }
                }
            }
        }
        slotObserverTaskBox.replace(with: task)
    }

    func stopKernel() async {
        guard let runtime = activeRuntime, supportsCleanShutdown, !isProcessing else { return }
        isProcessing = true
        processingMessage = String(localized: "Stopping Linux kernel…")
        statusNotice = nil
        errorMessage = nil
        defer {
            isProcessing = false
            processingMessage = nil
        }

        if let trackable = runtime as? any RuntimeStopReasonTrackable {
            await trackable.shutdown(reason: .userRequested)
        } else {
            await runtime.shutdown()
        }
        await reload()
        statusNotice = String(localized: "Stopped Linux kernel '\(runtime.descriptor.displayName)'.")
    }

    func reload() async {
        if runtimeOverride == nil {
            activeLocalSnapshot = container.runtimeRegistry.activeLocalSnapshot
            lastObservedGeneration = activeLocalSnapshot.generation
        }
        loadMirrorSelectionsFromStore()
        loadDNSSettingsFromStore()

        guard let runtime = activeRuntime else {
            runtimeState = .uninitialized
            status = nil
            isKernelBooted = false
            activeNameservers = []
            return
        }

        runtimeState = await runtime.currentState

        if let envRuntime = environmentRuntime {
            status = await envRuntime.rootfsStatus()
            isKernelBooted = await envRuntime.isKernelBooted()
        } else {
            status = nil
            isKernelBooted = runtimeState.isReady
        }

        if let dnsRuntime {
            activeNameservers = await dnsRuntime.readActiveNameservers()
        } else {
            activeNameservers = []
        }

        if let envRuntime = environmentRuntime,
           status?.isInstalled == true,
           status?.didResetWhileBooted != true,
           rootfsSizeBytes == nil,
           !isCalculatingSize {
            calculateDiskUsage(for: envRuntime)
        }

        if let mirrorRuntime,
           status?.isInstalled == true,
           status?.didResetWhileBooted != true,
           status?.freshInstallNeedsMirrorAutoDetect == true,
           await mirrorRuntime.consumeFreshInstallMirrorAutoDetectFlag() {
            autoDetectMirrorsOnce()
        }
    }

    func cancelBackgroundTasks() {
        slotObserverTaskBox.cancel()
        sizeTaskBox.cancel()
        isCalculatingSize = false
        mirrorTestTaskBox.cancel()
        isTestingMirrors = false
    }

    // MARK: - Cancellable Disk Usage

    func calculateDiskUsage() {
        guard let envRuntime = environmentRuntime else { return }
        calculateDiskUsage(for: envRuntime)
    }

    private func calculateDiskUsage(for runtime: any RuntimeEnvironmentManageable) {
        isCalculatingSize = true
        let expectedGeneration = activeLocalSnapshot.generation
        let customCalculator = customDiskSizeCalculator

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let usage: RuntimeStorageUsageSnapshot
                if let customCalculator {
                    let rootfsURL = runtime.rootfsDirectoryURL
                    let workspacesURL = runtime.workspacesDirectoryURL
                    let tempURL = runtime.guestTempDirectoryURL
                    async let rootfsBytes = customCalculator(rootfsURL)
                    async let workspacesBytes = customCalculator(workspacesURL)
                    let rSize = try await rootfsBytes
                    let wSize = try await workspacesBytes
                    let tSize: Int64? = if let tempURL {
                        try await customCalculator(tempURL)
                    } else {
                        nil
                    }
                    usage = RuntimeStorageUsageSnapshot(
                        systemAllocatedBytes: rSize,
                        systemLogicalCapacityBytes: nil,
                        workspacesBytes: wSize,
                        guestTempBytes: tSize,
                        backupBytes: nil
                    )
                } else {
                    usage = try await runtime.storageUsageSnapshot()
                }
                guard !Task.isCancelled,
                      self.runtimeOverride != nil || self.activeLocalSnapshot.generation == expectedGeneration else {
                    return
                }
                self.rootfsSizeBytes = usage.systemAllocatedBytes
                self.systemLogicalCapacityBytes = usage.systemLogicalCapacityBytes
                self.workspacesSizeBytes = usage.workspacesBytes
                self.guestTempSizeBytes = usage.guestTempBytes
                self.backupSizeBytes = usage.backupBytes
                self.isCalculatingSize = false
            } catch is CancellationError {
                self.isCalculatingSize = false
            } catch {
                if self.runtimeOverride != nil || self.activeLocalSnapshot.generation == expectedGeneration {
                    self.isCalculatingSize = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
        sizeTaskBox.replace(with: task)
    }

    func cancelDiskUsageCalculation() {
        sizeTaskBox.cancel()
        isCalculatingSize = false
    }

    // MARK: - Package Mirrors

    private func loadMirrorSelectionsFromStore() {
        let store = container.mirrorStore
        var selected: [MirrorCategory: String] = [:]
        var enabled: [MirrorCategory: Bool] = [:]
        for category in MirrorCategory.allCases {
            if let id = store.selectedMirrorID(for: category) {
                selected[category] = id
            }
            enabled[category] = store.useCustomMirror(for: category)
        }
        selectedMirrorIDByCategory = selected
        useCustomMirrorByCategory = enabled
    }

    func selectedMirror(for category: MirrorCategory) -> MirrorEntry? {
        guard let id = selectedMirrorIDByCategory[category] else { return nil }
        return MirrorCatalog.mirror(id: id, alpineBranch: activeAlpineBranch)
    }

    func isCustomMirrorActive(for category: MirrorCategory) -> Bool {
        useCustomMirrorByCategory[category] == true && selectedMirrorIDByCategory[category] != nil
    }

    /// Returns whether `mirror` is the effective active row for its category.
    func isMirrorEffectivelySelected(_ mirror: MirrorEntry) -> Bool {
        if isCustomMirrorActive(for: mirror.category) {
            return selectedMirrorIDByCategory[mirror.category] == mirror.id
        }
        return mirror.isOfficial
    }

    func fastestResult(for category: MirrorCategory) -> MirrorSpeedTestResult? {
        mirrorResults[category]?.first(where: { $0.isSuccess })
    }

    func runAllMirrorTests() {
        let categories = supportedMirrorCategories
        guard !categories.isEmpty else { return }

        isTestingMirrors = true
        mirrorTestProgress = 0
        errorMessage = nil

        let expectedGeneration = activeLocalSnapshot.generation
        let branch = activeAlpineBranch
        let store = container.mirrorStore
        let mirrorsToTest = categories.flatMap { MirrorCatalog.mirrors(for: $0, alpineBranch: branch) }

        let task = Task { [weak self] in
            guard let self else { return }
            let results = await store.benchmark(mirrors: mirrorsToTest) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.runtimeOverride != nil || self.activeLocalSnapshot.generation == expectedGeneration else {
                        return
                    }
                    self.mirrorTestProgress = progress
                }
            }
            guard !Task.isCancelled,
                  self.runtimeOverride != nil || self.activeLocalSnapshot.generation == expectedGeneration else {
                self.isTestingMirrors = false
                return
            }

            var grouped: [MirrorCategory: [MirrorSpeedTestResult]] = [:]
            for category in categories {
                let categoryItems = results.filter { $0.mirror.category == category }
                grouped[category] = MirrorConfigurationStore.sortResults(categoryItems)
            }
            self.mirrorResults = grouped
            self.mirrorTestProgress = 1.0
            self.isTestingMirrors = false
        }
        mirrorTestTaskBox.replace(with: task)
    }

    /// Runs a one-time speed test after a fresh system environment extraction and activates
    /// the fastest non-official mirror per supported category.
    private func autoDetectMirrorsOnce() {
        let categories = supportedMirrorCategories
        guard !categories.isEmpty else { return }

        isTestingMirrors = true
        mirrorTestProgress = 0

        let expectedGeneration = activeLocalSnapshot.generation
        let branch = activeAlpineBranch
        let store = container.mirrorStore
        let mirrorsToTest = categories.flatMap { MirrorCatalog.mirrors(for: $0, alpineBranch: branch) }

        let task = Task { [weak self] in
            guard let self else { return }
            let results = await store.benchmark(mirrors: mirrorsToTest) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.runtimeOverride != nil || self.activeLocalSnapshot.generation == expectedGeneration else {
                        return
                    }
                    self.mirrorTestProgress = progress
                }
            }
            guard !Task.isCancelled,
                  self.runtimeOverride != nil || self.activeLocalSnapshot.generation == expectedGeneration else {
                self.isTestingMirrors = false
                return
            }

            var grouped: [MirrorCategory: [MirrorSpeedTestResult]] = [:]
            for category in categories {
                let categoryItems = results.filter { $0.mirror.category == category }
                grouped[category] = MirrorConfigurationStore.sortResults(categoryItems)
            }
            self.mirrorResults = grouped

            for category in categories {
                guard let fastest = grouped[category]?.first(where: { $0.isSuccess }),
                      !fastest.mirror.isOfficial else {
                    continue
                }
                store.selectMirror(fastest.mirror)
                self.selectedMirrorIDByCategory[category] = fastest.mirror.id
                self.useCustomMirrorByCategory[category] = true
                _ = try? await self.mirrorRuntime?.applyMirrorConfiguration(for: category)
            }

            self.mirrorTestProgress = 1.0
            self.isTestingMirrors = false
        }
        mirrorTestTaskBox.replace(with: task)
    }

    func runMirrorTest(for category: MirrorCategory) {
        isTestingMirrors = true
        mirrorTestProgress = 0
        errorMessage = nil

        let expectedGeneration = activeLocalSnapshot.generation
        let branch = activeAlpineBranch
        let store = container.mirrorStore
        let mirrors = MirrorCatalog.mirrors(for: category, alpineBranch: branch)

        let task = Task { [weak self] in
            guard let self else { return }
            let results = await store.benchmark(mirrors: mirrors) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.runtimeOverride != nil || self.activeLocalSnapshot.generation == expectedGeneration else {
                        return
                    }
                    self.mirrorTestProgress = progress
                }
            }
            guard !Task.isCancelled,
                  self.runtimeOverride != nil || self.activeLocalSnapshot.generation == expectedGeneration else {
                self.isTestingMirrors = false
                return
            }
            self.mirrorResults[category] = results
            self.mirrorTestProgress = 1.0
            self.isTestingMirrors = false
        }
        mirrorTestTaskBox.replace(with: task)
    }

    /// Selecting an official mirror switches back to official default;
    /// selecting a third-party mirror enables custom mode and applies immediately.
    func selectMirror(_ mirror: MirrorEntry) async {
        container.mirrorStore.selectMirror(mirror)
        if mirror.isOfficial {
            useCustomMirrorByCategory[mirror.category] = false
            await applyMirrorPreference(for: mirror.category, customEnabled: false, mirrorName: nil)
        } else {
            selectedMirrorIDByCategory[mirror.category] = mirror.id
            useCustomMirrorByCategory[mirror.category] = true
            await applyMirrorPreference(for: mirror.category, customEnabled: true, mirrorName: mirror.name)
        }
    }

    func setUseCustomMirror(_ enabled: Bool, for category: MirrorCategory) async {
        if enabled {
            let current = selectedMirror(for: category)
            if current == nil || current?.isOfficial == true {
                let candidate = fastestResult(for: category)?.mirror.isOfficial == false
                    ? fastestResult(for: category)?.mirror
                    : MirrorCatalog.mirrors(for: category, alpineBranch: activeAlpineBranch).first(where: { !$0.isOfficial })
                if let candidate {
                    container.mirrorStore.setSelectedMirror(candidate)
                    selectedMirrorIDByCategory[category] = candidate.id
                }
            }
        }
        container.mirrorStore.setUseCustomMirror(enabled, for: category)
        useCustomMirrorByCategory[category] = enabled
        let name = enabled ? selectedMirror(for: category)?.name : nil
        await applyMirrorPreference(for: category, customEnabled: enabled, mirrorName: name)
    }

    private func applyMirrorPreference(
        for category: MirrorCategory,
        customEnabled: Bool,
        mirrorName: String?
    ) async {
        guard let runtime = mirrorRuntime else { return }
        do {
            let appliedLive = try await runtime.applyMirrorConfiguration(for: category)
            if let envRuntime = environmentRuntime {
                isKernelBooted = await envRuntime.isKernelBooted()
            }
            errorMessage = nil
            if customEnabled, let mirrorName {
                statusNotice = appliedLive
                    ? String(localized: "Applied mirror '\(mirrorName)' to \(category.guestConfigPath).")
                    : String(localized: "Saved mirror '\(mirrorName)'. It will be applied automatically on next boot.")
            } else {
                statusNotice = appliedLive
                    ? String(localized: "Restored official default for \(category.guestConfigPath).")
                    : String(localized: "Saved official default. It will be applied automatically on next boot.")
            }
        } catch {
            errorMessage = error.localizedDescription
            statusNotice = nil
        }
    }

    // MARK: - Container Network (DNS)

    private func loadDNSSettingsFromStore() {
        dnsMode = container.dnsSettingsStore.mode
        dnsDraft = container.dnsSettingsStore.savedServersText
    }

    func setDNSMode(_ newMode: ContainerDNSMode) async {
        container.dnsSettingsStore.setMode(newMode)
        dnsMode = newMode
        await applyDNSConfiguration()
    }

    func saveCustomDNS() async {
        let parsed = container.dnsSettingsStore.saveCustomServers(from: dnsDraft)
        guard parsed.isValidForCustomMode else {
            return
        }
        dnsDraft = parsed.servers.joined(separator: "\n")
        await applyDNSConfiguration()
    }

    func applyDNSConfiguration() async {
        guard let runtime = dnsRuntime else { return }
        do {
            let inUse = try await runtime.applyConfiguredDNS()
            activeNameservers = inUse
            errorMessage = nil
            if dnsMode == .auto {
                statusNotice = String(localized: "Container DNS synced to system DNS.")
            } else if container.dnsSettingsStore.isUsingCustomServersNow {
                statusNotice = String(localized: "Applied custom DNS servers to /etc/resolv.conf.")
            } else {
                statusNotice = String(localized: "Using system DNS until you save custom DNS servers.")
            }
        } catch {
            errorMessage = error.localizedDescription
            statusNotice = nil
        }
    }

    // MARK: - System Environment Lifecycle Actions

    func installRootfs() async {
        guard let runtime = environmentRuntime, !isProcessing else { return }
        isProcessing = true
        installProgress = 0
        processingMessage = String(localized: "Installing Linux system environment…")
        statusNotice = nil
        errorMessage = nil
        defer {
            isProcessing = false
            processingMessage = nil
            installProgress = 0
        }

        do {
            try await runtime.installOrPrepareRootfs { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.installProgress = progress
                }
            }
            rootfsSizeBytes = nil
            await reload()
            statusNotice = String(localized: "System environment installed and ready.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func resetRootfs(backupRootHome: Bool) async {
        guard let runtime = environmentRuntime, !isProcessing else { return }
        isProcessing = true
        processingMessage = backupRootHome
            ? String(localized: "Backing up /root and resetting system environment…")
            : String(localized: "Resetting system environment…")
        statusNotice = nil
        errorMessage = nil
        defer {
            isProcessing = false
            processingMessage = nil
        }

        do {
            let outcome = try await runtime.resetRootfs(backupRootHome: backupRootHome)
            await container.bashProvisioner.invalidate(for: runtime.descriptor.id)
            await container.fileEditGuard.clearAllLocalSnapshots()
            rootfsSizeBytes = nil
            systemLogicalCapacityBytes = nil
            guestTempSizeBytes = nil
            backupSizeBytes = nil
            await reload()
            switch outcome {
            case .rebuiltImmediately(let backedUp):
                statusNotice = backedUp
                    ? String(localized: "System rootfs rebuilt cleanly and /root was backed up. You can restore /root below whenever ready.")
                    : String(localized: "System rootfs rebuilt cleanly. All workspaces and chats were preserved.")
            case .deletedRequiresRelaunch(let backedUp):
                statusNotice = backedUp
                    ? String(localized: "Backed up /root and deleted system rootfs. Restart MiniHarness to initialize a fresh Linux environment.")
                    : String(localized: "Deleted system rootfs. Restart MiniHarness to initialize a fresh Linux environment.")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clearTemporaryFiles() async {
        guard let runtime = environmentRuntime, !isProcessing else { return }
        isProcessing = true
        processingMessage = String(localized: "Clearing /tmp temporary files…")
        statusNotice = nil
        errorMessage = nil
        defer {
            isProcessing = false
            processingMessage = nil
        }

        do {
            let freed = try await runtime.clearGuestTemporaryFiles()
            rootfsSizeBytes = nil
            guestTempSizeBytes = nil
            await reload()
            let formatted = ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)
            statusNotice = String(localized: "Cleared /tmp temporary files (freed \(formatted)).")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func backupRootHomeNow() async {
        guard let runtime = environmentRuntime, !isProcessing else { return }
        isProcessing = true
        processingMessage = String(localized: "Backing up /root…")
        statusNotice = nil
        errorMessage = nil
        defer {
            isProcessing = false
            processingMessage = nil
        }

        do {
            let info = try await runtime.backupRootHome()
            await reload()
            let formatted = ByteCountFormatter.string(fromByteCount: info.totalBytes, countStyle: .file)
            statusNotice = String(localized: "Backed up /root (\(info.fileCount) files, \(formatted)).")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func restoreRootHome() async {
        guard let runtime = environmentRuntime, !isProcessing else { return }
        isProcessing = true
        processingMessage = String(localized: "Restoring /root backup…")
        statusNotice = nil
        errorMessage = nil
        defer {
            isProcessing = false
            processingMessage = nil
        }

        do {
            let restoredFiles = try await runtime.restoreRootHomeFromBackup()
            rootfsSizeBytes = nil
            await reload()
            statusNotice = String(localized: "Restored \(restoredFiles) files into /root.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteRootHomeBackup() async {
        guard let runtime = environmentRuntime, !isProcessing else { return }
        isProcessing = true
        processingMessage = String(localized: "Deleting /root backup…")
        statusNotice = nil
        errorMessage = nil
        defer {
            isProcessing = false
            processingMessage = nil
        }

        do {
            try await runtime.deleteRootHomeBackup()
            await reload()
            statusNotice = String(localized: "Deleted /root backup.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
