import Foundation
import MiniAgentCore
import MiniRuntimeSPI

/// Explicit errors thrown when a local runtime backend cannot be constructed.
/// Never falls back silently to mocks or temporary directories.
enum RuntimeFactoryError: Error, Sendable, Equatable, LocalizedError {
    case localMicrotermUnsupportedOS(minimumVersion: String)
    case localMicrotermAssetsMissing(path: String)
    case storageDirectoryUnavailable(reason: String)

    var errorDescription: String? {
        switch self {
        case .localMicrotermUnsupportedOS(let minimumVersion):
            return String(localized: "Requires \(minimumVersion)+.")
        case .localMicrotermAssetsMissing(let path):
            return "Microterm asset bundle missing at '\(path)'. Run Scripts/prepare-microterm-assets.sh before building."
        case .storageDirectoryUnavailable(let reason):
            return "Unable to resolve Application Support storage directory: \(reason)"
        }
    }
}

/// Composition root helper constructing the local Linux runtime catalog (`RuntimeMicroterm`) and concrete adapter.
enum RuntimeFactory {
    static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    static func defaultStorageBaseDirectory() throws -> URL {
        do {
            let appSupport = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            return appSupport.appendingPathComponent("MiniHarness", isDirectory: true)
        } catch {
            throw RuntimeFactoryError.storageDirectoryUnavailable(reason: error.localizedDescription)
        }
    }

    static func makeLocalMicrotermRuntime(
        baseDirectory: URL? = nil,
        dnsSettingsStore: ContainerDNSSettingsStore = ContainerDNSSettingsStore(),
        mirrorStore: MirrorConfigurationStore = MirrorConfigurationStore(),
        environmentStore: LocalEnvironmentStore? = nil,
        tailscaleService: TailscaleService? = nil,
        redactor: Redactor? = nil,
        assetBundleOverrideURL: URL? = nil,
        bridgeBundleOverrideURL: URL? = nil,
        osSupportedOverride: Bool? = nil
    ) throws -> any ExecutionRuntime {
        let availability = MicrotermAvailability.evaluate(
            osSupportedOverride: osSupportedOverride,
            assetBundleOverrideURL: assetBundleOverrideURL,
            bridgeBundleOverrideURL: bridgeBundleOverrideURL
        )
        switch availability {
        case .eligible, .verified:
            let resolvedBase = try baseDirectory ?? defaultStorageBaseDirectory()
            let resolvedEnvStore = environmentStore ?? LocalEnvironmentStore(
                storageURL: LocalEnvironmentStore.defaultStorageURL(baseDirectory: resolvedBase)
            )
            return MicrotermRuntimeAdapter(
                baseDirectory: resolvedBase,
                dnsSettingsStore: dnsSettingsStore,
                mirrorStore: mirrorStore,
                environmentStore: resolvedEnvStore,
                tailscaleService: tailscaleService,
                redactor: redactor,
                assetBundleOverrideURL: assetBundleOverrideURL,
                bridgeBundleOverrideURL: bridgeBundleOverrideURL
            )
        case .unsupportedOS(let minVersion):
            throw RuntimeFactoryError.localMicrotermUnsupportedOS(minimumVersion: minVersion)
        case .assetsMissing(let path):
            throw RuntimeFactoryError.localMicrotermAssetsMissing(path: path)
        case .assetsInvalid(let reason), .incompatible(let reason):
            throw RuntimeFactoryError.localMicrotermAssetsMissing(path: reason)
        }
    }

    /// Builds the local Linux runtime catalog (`microterm-wasm`).
    /// Unavailable engines remain visible with exact diagnostics rather than falling back silently.
    static func makeLocalRuntimeCatalog(
        baseDirectory: URL,
        dnsSettingsStore: ContainerDNSSettingsStore,
        mirrorStore: MirrorConfigurationStore,
        environmentStore: LocalEnvironmentStore,
        tailscaleService: TailscaleService? = nil,
        redactor: Redactor? = nil,
        microtermAssetBundleOverrideURL: URL? = nil,
        microtermBridgeBundleOverrideURL: URL? = nil,
        microtermOSSupportedOverride: Bool? = nil
    ) -> [LocalRuntimeCatalogEntry] {
        let microtermAvailability = MicrotermAvailability.evaluate(
            osSupportedOverride: microtermOSSupportedOverride,
            assetBundleOverrideURL: microtermAssetBundleOverrideURL,
            bridgeBundleOverrideURL: microtermBridgeBundleOverrideURL
        )
        let microtermFactory: (@Sendable () throws -> any ExecutionRuntime)?
        if microtermAvailability.isSelectable {
            microtermFactory = {
                try makeLocalMicrotermRuntime(
                    baseDirectory: baseDirectory,
                    dnsSettingsStore: dnsSettingsStore,
                    mirrorStore: mirrorStore,
                    environmentStore: environmentStore,
                    tailscaleService: tailscaleService,
                    redactor: redactor,
                    assetBundleOverrideURL: microtermAssetBundleOverrideURL,
                    bridgeBundleOverrideURL: microtermBridgeBundleOverrideURL,
                    osSupportedOverride: microtermOSSupportedOverride
                )
            }
        } else {
            microtermFactory = nil
        }

        return [
            LocalRuntimeCatalogEntry(
                id: .localMicroterm,
                displayName: "Local Linux (Microterm)",
                subtitle: String(localized: "Debian 13 (Trixie) · Isolated Linux container · iOS 26+"),
                availability: microtermAvailability,
                shutdownCapability: .cleanProcessTeardown,
                factory: microtermFactory
            )
        ]
    }
}
