import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import os
import Testing
@testable import MiniHarness

private actor RegistryTestSecretVault: SecretVault {
    private var storage: [String: String] = [:]
    func setSecret(_ value: String, forKey key: String) async throws { storage[key] = value }
    func secret(forKey key: String) async throws -> String? { storage[key] }
    func deleteSecret(forKey key: String) async throws { storage.removeValue(forKey: key) }
    func allKeys() async throws -> [String] { storage.keys.sorted() }
    func allSecretValues() async throws -> [String] { Array(storage.values) }
}

@Suite("RuntimeRegistry Positive Allowlist Routing & Legacy Migration")
struct RuntimeRegistryLocalSwitchingTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSSHStore(in dir: URL) throws -> SSHConfigStore {
        let redactor = try Redactor()
        return try SSHConfigStore(
            storageURL: dir.appendingPathComponent("ssh.json"),
            secretVault: RegistryTestSecretVault(),
            redactor: redactor
        )
    }

    private actor MockLocalRuntime: ExecutionRuntime, RuntimeEnvironmentManageable {
        nonisolated let descriptor: RuntimeDescriptor
        nonisolated let rootfsDirectoryURL: URL
        nonisolated let workspacesDirectoryURL: URL
        nonisolated let guestTempDirectoryURL: URL? = nil
        nonisolated let shutdownCapability: RuntimeShutdownCapability = .cleanProcessTeardown
        private nonisolated let broadcaster = StateBroadcaster<RuntimeState>(initialState: .uninitialized)
        private let layout: WorkspaceStorageLayout

        init(id: RuntimeID = .localMicroterm, displayName: String = "Local Linux (Microterm)", baseDir: URL) {
            self.descriptor = RuntimeDescriptor(
                id: id,
                displayName: displayName,
                architecture: "aarch64",
                osSummary: "Debian 13",
                shellDialect: .bash,
                capabilities: [.interactivePTY, .backgroundProcesses, .bindMount, .snapshot]
            )
            self.layout = WorkspaceStorageLayout(baseDirectory: baseDir)
            self.rootfsDirectoryURL = baseDir.appendingPathComponent(id.rawValue, isDirectory: true)
            self.workspacesDirectoryURL = layout.workspacesDirectory
        }

        var currentState: RuntimeState { broadcaster.currentState }
        nonisolated func subscribeState() -> AsyncStream<RuntimeState> { broadcaster.subscribe() }
        func prepare() async throws { broadcaster.send(.preparing(progress: 1.0)) }
        func boot() async throws { broadcaster.send(.ready) }
        func suspend() async { broadcaster.send(.suspended) }
        func resume() async throws { broadcaster.send(.ready) }
        func shutdown() async { broadcaster.send(.stopped) }
        func reclaimMemory(urgency: MemoryUrgency) async {}
        func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
            throw RuntimeError.notReady(currentState: broadcaster.currentState)
        }
        nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
            MountedRuntimeFileSystem(runtimeID: descriptor.id, context: context, layout: layout)
        }
        func releaseSession(_ sessionID: SessionID) async {}
        func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
            SessionStoragePaths.localDefault(for: sessionID)
        }
        func rootfsStatus() async -> RootfsStatusSnapshot {
            RootfsStatusSnapshot(
                isInstalled: true,
                installedVersion: "1.0",
                expectedVersion: "1.0",
                architecture: "aarch64",
                rootfsPath: rootfsDirectoryURL.path,
                didResetWhileBooted: false,
                freshInstallNeedsMirrorAutoDetect: false,
                rootBackupInfo: nil
            )
        }
        func isKernelBooted() async -> Bool { broadcaster.currentState == .ready }
        func storageUsageSnapshot() async throws -> RuntimeStorageUsageSnapshot {
            RuntimeStorageUsageSnapshot(
                systemAllocatedBytes: 0,
                systemLogicalCapacityBytes: nil,
                workspacesBytes: 0,
                guestTempBytes: nil,
                backupBytes: nil
            )
        }
        func installOrPrepareRootfs(onProgress: @escaping @Sendable (Double) -> Void) async throws {}
        func resetRootfs(backupRootHome: Bool) async throws -> RootfsResetOutcome {
            .rebuiltImmediately(rootBackupCreated: backupRootHome)
        }
        func clearGuestTemporaryFiles() async throws -> Int64 { 0 }
        func backupRootHome() async throws -> RootHomeBackupInfo {
            RootHomeBackupInfo(createdAt: Date(), fileCount: 0, totalBytes: 0)
        }
        func restoreRootHomeFromBackup() async throws -> Int { 0 }
        func deleteRootHomeBackup() async throws {}
    }

    @Test("RuntimeRegistry fails closed for malformed ssh: and unknown IDs while routing local and legacy ish-arm64 to Microterm")
    func positiveAllowlistRoutingAndLegacyMigration() async throws {
        let dir = try makeTempDir("reg-route")
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "dev.miniharness.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(RuntimeID.legacyLocalISH.rawValue, forKey: RuntimeRegistry.preferredLocalRuntimeDefaultsKey)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let microterm = MockLocalRuntime(baseDir: dir)
        let registry = RuntimeRegistry(
            localCatalog: [
                LocalRuntimeCatalogEntry(
                    id: .localMicroterm,
                    displayName: "Local Linux (Microterm)",
                    subtitle: "Debian 13",
                    availability: .verified,
                    shutdownCapability: .cleanProcessTeardown,
                    factory: { microterm }
                )
            ],
            sshConfigStore: try makeSSHStore(in: dir),
            userDefaultsSuiteName: suiteName
        )

        #expect(registry.activeLocalRuntimeID == .localMicroterm)
        #expect(registry.activeLocalSnapshot.fallbackReason == nil)
        #expect(defaults.string(forKey: RuntimeRegistry.preferredLocalRuntimeDefaultsKey) == RuntimeID.localMicroterm.rawValue)

        #expect(registry.route(for: .localMicroterm) == .local)
        #expect(registry.route(for: .legacyLocalISH) == .local)
        #expect(await registry.existingRuntime(exactID: .legacyLocalISH)?.descriptor.id == .localMicroterm)

        let (resolvedLegacy, _) = try await registry.resolveSessionRuntime(for: .legacyLocalISH)
        #expect(resolvedLegacy.descriptor.id == .localMicroterm)

        let badSSH = RuntimeID("ssh:not-a-uuid")
        #expect(registry.route(for: badSSH) == .unsupported(badSSH))
        await #expect(throws: RuntimeRegistryError.unsupportedRuntimeID(badSSH)) {
            _ = try await registry.resolveSessionRuntime(for: badSSH)
        }

        let unknown = RuntimeID("evil-unknown")
        #expect(registry.route(for: unknown) == .unsupported(unknown))
        await #expect(throws: RuntimeRegistryError.unsupportedRuntimeID(unknown)) {
            _ = try await registry.resolveSessionRuntime(for: unknown)
        }
    }

    @Test("Unavailable Microterm reports explicit unavailable reason with zero silent fallback")
    func unavailableLocalEngineReportsExplicitReason() async throws {
        let dir = try makeTempDir("reg-unavail")
        defer { try? FileManager.default.removeItem(at: dir) }

        let registry = RuntimeRegistry(
            localCatalog: [
                LocalRuntimeCatalogEntry(
                    id: .localMicroterm,
                    displayName: "Local Linux (Microterm)",
                    subtitle: "Debian 13",
                    availability: .unsupportedOS(minimumVersion: "iOS 26"),
                    shutdownCapability: .cleanProcessTeardown,
                    factory: nil
                )
            ],
            sshConfigStore: try makeSSHStore(in: dir),
            userDefaultsSuiteName: "dev.miniharness.test.\(UUID().uuidString)"
        )

        let snap = registry.activeLocalSnapshot
        #expect(snap.effectiveRuntimeID == nil)
        #expect(snap.runtime == nil)
        #expect(snap.unavailableReason?.contains("iOS 26") == true)
        await #expect(throws: AppContainerError.self) {
            _ = try await registry.resolveSessionRuntime(for: .localMicroterm)
        }
    }

    @Test("SessionStore transparently migrates legacy ish-arm64 sessions onto localMicroterm")
    func sessionStoreMigratesLegacyLocalISH() async throws {
        let dir = try makeTempDir("reg-sqlite-mig")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        let created = try await store.createSession(
            title: "Legacy Session",
            activeRuntimeID: .legacyLocalISH,
            workingDirectory: "/workspaces"
        )
        #expect(created.activeRuntimeID == .localMicroterm)

        let reloaded = try await store.projection(for: created.sessionID)
        #expect(reloaded?.activeRuntimeID == .localMicroterm)
    }
}
