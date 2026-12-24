import Foundation
import MiniRuntimeSPI

// MARK: - Runtime System Environment Snapshots

/// Metadata describing a persisted `/root` home directory backup stored outside a runtime's system image/rootfs.
struct RootHomeBackupInfo: Sendable, Equatable, Codable {
    let createdAt: Date
    let fileCount: Int
    let totalBytes: Int64
    /// Non-default (`!= 0o644`) POSIX permission bits keyed by `/root`-relative path.
    let filePermissions: [String: UInt16]

    init(
        createdAt: Date,
        fileCount: Int,
        totalBytes: Int64,
        filePermissions: [String: UInt16] = [:]
    ) {
        self.createdAt = createdAt
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.filePermissions = filePermissions
    }
}

/// Snapshot of the local Linux runtime's system environment (e.g. Microterm Debian 13 rootfs & sparse ext4 disk).
struct RootfsStatusSnapshot: Sendable, Equatable {
    let isInstalled: Bool
    let installedVersion: String?
    let expectedVersion: String
    let architecture: String
    let rootfsPath: String
    let didResetWhileBooted: Bool
    let freshInstallNeedsMirrorAutoDetect: Bool
    let rootBackupInfo: RootHomeBackupInfo?
}

/// Outcome of requesting a system environment reset.
enum RootfsResetOutcome: Sendable, Equatable {
    /// Kernel was not booted yet (or supports clean in-process restart); system environment was rebuilt immediately.
    case rebuiltImmediately(rootBackupCreated: Bool)
    /// Kernel was already booted in-process and cannot be unmounted (e.g. `ish-arm64` PID 1); relaunch required.
    case deletedRequiresRelaunch(rootBackupCreated: Bool)
}

/// Describes whether a local runtime can be completely torn down in-process.
enum RuntimeShutdownCapability: Sendable, Equatable {
    /// Isolated out-of-process worker/VM (e.g. `microterm-wasm`): can be cleanly stopped and torn down in-process.
    case cleanProcessTeardown
}

/// Unified storage usage snapshot reported by a local runtime so Settings UI never hardcodes disk/fakefs layout.
struct RuntimeStorageUsageSnapshot: Sendable, Equatable {
    /// Actual allocated host disk bytes for the runtime's system environment (fakefs dir or sparse ext4 allocation).
    let systemAllocatedBytes: Int64
    /// Optional logical capacity ceiling (e.g. sparse ext4 logical size), `nil` for directory-backed rootfs.
    let systemLogicalCapacityBytes: Int64?
    /// Shared host `/workspaces` size in bytes.
    let workspacesBytes: Int64
    /// Optional host-visible `/tmp` size (`nil` for in-memory `tmpfs` runtimes).
    let guestTempBytes: Int64?
    /// Optional saved `/root` backup size outside the system environment.
    let backupBytes: Int64?
    /// Optional bundled read-only rootfs image size in bytes (e.g. EROFS or Debian rootfs pack).
    let rootfsImageBytes: Int64?
    /// Optional configured Guest RAM budget in bytes (e.g. 1 GiB for Microterm).
    let guestRAMBudgetBytes: Int64?

    init(
        systemAllocatedBytes: Int64,
        systemLogicalCapacityBytes: Int64?,
        workspacesBytes: Int64,
        guestTempBytes: Int64?,
        backupBytes: Int64?,
        rootfsImageBytes: Int64? = nil,
        guestRAMBudgetBytes: Int64? = nil
    ) {
        self.systemAllocatedBytes = systemAllocatedBytes
        self.systemLogicalCapacityBytes = systemLogicalCapacityBytes
        self.workspacesBytes = workspacesBytes
        self.guestTempBytes = guestTempBytes
        self.backupBytes = backupBytes
        self.rootfsImageBytes = rootfsImageBytes
        self.guestRAMBudgetBytes = guestRAMBudgetBytes
    }
}

/// Optional capability allowing runtimes to record explicit stop reasons so `BackgroundLifecycleManager`
/// never resurrects a runtime that the user explicitly stopped or switched away from.
protocol RuntimeStopReasonTrackable: ExecutionRuntime {
    var lastStopReason: RuntimeStopReason? { get async }
    func shutdown(reason: RuntimeStopReason) async
}

/// Optional capability declaring whether a runtime can currently continue executing while the
/// iOS host app is in the background, plus lifecycle hooks for durability flushing and
/// protected background execution leases (e.g., WebKit `ProcessThrottler` JS execution lease).
protocol BackgroundExecutionCapabilityReporting: ExecutionRuntime {
    /// Whether this runtime can currently continue executing in the background while
    /// `BGContinuedProcessingTask` is active.
    var canContinueExecutingInBackground: Bool { get async }
    /// Performs a fast, high-priority durability flush (e.g., ext4 `sync` + metadata persistence)
    /// during the initial background entry window.
    func flushDurabilityForBackgroundEntry() async
    /// Starts any runtime-specific auxiliary keep-alive lease needed during protected background execution.
    func beginProtectedBackgroundExecution() async
    /// Releases any runtime-specific auxiliary keep-alive lease on foreground return, idle, or suspension.
    func endProtectedBackgroundExecution() async
    /// Notifies the runtime when the host scene transitions between foreground-active and backgrounded.
    /// Runtimes whose cold boot requires an active foreground window (e.g. `WKWebView`) observe this
    /// instead of querying `UIApplication.shared` directly.
    func hostActivityDidChange(isForegroundActive: Bool) async
}

extension BackgroundExecutionCapabilityReporting {
    func beginProtectedBackgroundExecution() async {}
    func endProtectedBackgroundExecution() async {}
    func hostActivityDidChange(isForegroundActive: Bool) async {}
}

// MARK: - Capability-Based Runtime Management Protocols

/// Optional app-layer capability for local runtimes that own an on-disk system environment
/// (rootfs directory, EROFS/ext4 disk image, `/tmp` storage, and `/root` backup/restore).
///
/// Each kernel owns its own system storage layout while sharing host `/workspaces` and `/var/harness`.
protocol RuntimeEnvironmentManageable: ExecutionRuntime {
    var rootfsDirectoryURL: URL { get }
    var workspacesDirectoryURL: URL { get }
    /// Host URL for guest `/tmp`, or `nil` when `/tmp` resides inside guest `tmpfs`.
    var guestTempDirectoryURL: URL? { get }
    var shutdownCapability: RuntimeShutdownCapability { get }

    func rootfsStatus() async -> RootfsStatusSnapshot
    func isKernelBooted() async -> Bool
    func storageUsageSnapshot() async throws -> RuntimeStorageUsageSnapshot

    func installOrPrepareRootfs(onProgress: @escaping @Sendable (Double) -> Void) async throws
    func resetRootfs(backupRootHome: Bool) async throws -> RootfsResetOutcome

    func backupRootHome() async throws -> RootHomeBackupInfo
    func restoreRootHomeFromBackup() async throws -> Int
    func deleteRootHomeBackup() async throws

    func clearGuestTemporaryFiles() async throws -> Int64
}

extension RuntimeEnvironmentManageable {
    var shutdownCapability: RuntimeShutdownCapability {
        .cleanProcessTeardown
    }
}

/// Optional app-layer capability for runtimes that support configuring guest package mirrors
/// (Alpine APK, Debian APT, pip, npm). Each conforming runtime MUST explicitly declare its
/// `supportedMirrorCategories` and `alpineBranch` (no implicit `MirrorCategory.allCases` fallback).
protocol PackageMirrorConfigurable: ExecutionRuntime {
    var supportedMirrorCategories: [MirrorCategory] { get }
    /// Alpine repository branch matching this runtime's distribution image (e.g. `"v3.21"` or `"v3.24"`),
    /// or empty string for non-Alpine runtimes (e.g. Debian 13).
    var alpineBranch: String { get }

    func consumeFreshInstallMirrorAutoDetectFlag() async -> Bool

    /// Applies the persisted mirror configuration for `category`.
    /// Returns `true` if written live to a booted kernel, or `false` if deferred until next boot.
    @discardableResult
    func applyMirrorConfiguration(for category: MirrorCategory) async throws -> Bool
    func applyAllMirrorConfigurations() async throws
}

/// Optional app-layer capability for runtimes whose container DNS (`/etc/resolv.conf` or host proxy)
/// can be configured between Auto (iOS system DNS) and Custom nameservers.
protocol ContainerDNSConfigurable: ExecutionRuntime {
    /// Applies the persisted DNS configuration (Auto or Custom) and returns the active nameservers.
    @discardableResult
    func applyConfiguredDNS() async throws -> [String]
    func readActiveNameservers() async -> [String]
}
