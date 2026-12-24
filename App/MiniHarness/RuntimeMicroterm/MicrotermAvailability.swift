import CryptoKit
import Foundation
import os

/// Centralized iOS 26+ & asset bundle availability gate for `RuntimeMicroterm` (`microterm-wasm`).
///
/// TinyARM Wasm runs via standard WASI preview1 + `SharedArrayBuffer`
/// + dynamic WebAssembly JIT inside `WKWebView` starting on iOS 26.0+.
/// Fails closed whenever required bundles, kernel/rootfs images, or SHA-256 checksums are invalid.
enum MicrotermAvailability {
    static let minimumSupportedOSLabel = "iOS 26"

    static var isOSVersionSupported: Bool {
        #if canImport(WebKit)
        if #available(iOS 26.0, *) {
            return true
        }
        return false
        #else
        return false
        #endif
    }

    static func evaluate(
        osSupportedOverride: Bool? = nil,
        assetBundleOverrideURL: URL? = nil,
        bridgeBundleOverrideURL: URL? = nil
    ) -> LocalRuntimeAvailability {
        let osSupported = osSupportedOverride ?? isOSVersionSupported
        guard osSupported else {
            return .unsupportedOS(minimumVersion: minimumSupportedOSLabel)
        }
        do {
            _ = try MicrotermBridgeAssets.load(from: bridgeBundleOverrideURL)
            _ = try MicrotermAssetBundle.load(from: assetBundleOverrideURL)
            return .eligible
        } catch let err as MicrotermAssetError {
            switch err {
            case .bundleMissing(let path):
                return .assetsMissing(path: path)
            case .assetInvalid(let reason):
                return .assetsInvalid(reason: reason)
            }
        } catch {
            return .assetsInvalid(reason: error.localizedDescription)
        }
    }
}

enum MicrotermAssetError: Error, Sendable, Equatable, LocalizedError {
    case bundleMissing(path: String)
    case assetInvalid(reason: String)

    var errorDescription: String? {
        switch self {
        case .bundleMissing(let path):
            return "Microterm asset bundle missing: \(path)"
        case .assetInvalid(let reason):
            return "Microterm asset bundle invalid: \(reason)"
        }
    }
}

struct MicrotermAssetManifest: Codable, Sendable, Equatable {
    let releaseTag: String
    let distroName: String
    let debianSuite: String
    let kernelVersion: String
    let wasmGzipSHA256: String
    let jitJSSHA256: String
    let wasiShimSHA256: String
    let kernelGzipSHA256: String
    let rootfsGzipSHA256: String
    let rootfsSizeBytes: Int64
    let bridgeProtocolVersion: Int
    let seedFormatVersion: Int
}

struct MicrotermBridgeAssets: Sendable, Equatable {
    static let bundleResourceName = "MicrotermBridge"
    static let bundleExtension = "bundle"
    static let dataDiskSeedFilename = "datadisk-32g.mtsparse.gz"

    let hostHTMLURL: URL
    let hostCoordinatorMJSURL: URL
    let vmWorkerJSURL: URL
    let cpuWorkerJSURL: URL
    let dataDiskSeedURL: URL

    static func defaultBundleURL(overrideURL: URL? = nil) -> URL? {
        if let overrideURL {
            return FileManager.default.fileExists(atPath: overrideURL.path) ? overrideURL : nil
        }
        return Bundle.main.url(forResource: bundleResourceName, withExtension: bundleExtension)
    }

    static func load(from overrideURL: URL? = nil) throws -> MicrotermBridgeAssets {
        guard let bundleURL = defaultBundleURL(overrideURL: overrideURL) else {
            throw MicrotermAssetError.bundleMissing(path: "\(bundleResourceName).\(bundleExtension)")
        }
        let hostHTML = bundleURL.appendingPathComponent("host.html", isDirectory: false)
        let hostCoordinator = bundleURL.appendingPathComponent("host-coordinator.mjs", isDirectory: false)
        let vmWorker = bundleURL.appendingPathComponent("vm-worker.js", isDirectory: false)
        let cpuWorker = bundleURL.appendingPathComponent("cpu-worker.js", isDirectory: false)
        let seed = bundleURL.appendingPathComponent(dataDiskSeedFilename, isDirectory: false)
        let fm = FileManager.default
        guard fm.fileExists(atPath: hostHTML.path),
              fm.fileExists(atPath: hostCoordinator.path),
              fm.fileExists(atPath: vmWorker.path),
              fm.fileExists(atPath: cpuWorker.path),
              fm.fileExists(atPath: seed.path) else {
            throw MicrotermAssetError.assetInvalid(
                reason: "MicrotermBridge.bundle is missing required bridge scripts or \(dataDiskSeedFilename)."
            )
        }
        return MicrotermBridgeAssets(
            hostHTMLURL: hostHTML,
            hostCoordinatorMJSURL: hostCoordinator,
            vmWorkerJSURL: vmWorker,
            cpuWorkerJSURL: cpuWorker,
            dataDiskSeedURL: seed
        )
    }
}

struct MicrotermAssetBundle: Sendable, Equatable {
    static let bundleResourceName = "MicrotermAssets"
    static let bundleExtension = "bundle"

    let bundleURL: URL
    let manifest: MicrotermAssetManifest
    let wasmGzipURL: URL
    let jitJSURL: URL
    let wasiShimJSURL: URL
    let vmConfigURL: URL
    let kernelGzipURL: URL
    let rootfsGzipURL: URL

    static let requiredRelativePaths: [String] = [
        "manifest.json",
        "dist/tinyarm.wasm.gz",
        "dist/tinyarm-jit.js",
        "dist/browser_wasi_shim/index.js",
        "distro/config",
        "distro/bzImage.gz",
        "distro/debian-trixie.img.gz",
        "LICENSE",
    ]

    static func defaultBundleURL() -> URL? {
        Bundle.main.url(forResource: bundleResourceName, withExtension: bundleExtension)
    }

    static func load(from overrideURL: URL? = nil) throws -> MicrotermAssetBundle {
        guard let resolvedURL = overrideURL ?? defaultBundleURL() else {
            throw MicrotermAssetError.bundleMissing(path: "\(bundleResourceName).\(bundleExtension)")
        }
        let standardized = resolvedURL.standardizedFileURL
        let fm = FileManager.default
        guard fm.fileExists(atPath: standardized.path) else {
            throw MicrotermAssetError.bundleMissing(path: standardized.path)
        }
        for rel in requiredRelativePaths {
            let fileURL = standardized.appendingPathComponent(rel, isDirectory: false)
            guard fm.fileExists(atPath: fileURL.path) else {
                throw MicrotermAssetError.assetInvalid(reason: "Missing required Microterm asset '\(rel)'.")
            }
        }
        let manifestURL = standardized.appendingPathComponent("manifest.json", isDirectory: false)
        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: manifestURL)
        } catch {
            throw MicrotermAssetError.assetInvalid(reason: "Unreadable manifest.json: \(error.localizedDescription)")
        }
        let manifest: MicrotermAssetManifest
        do {
            manifest = try JSONDecoder().decode(MicrotermAssetManifest.self, from: manifestData)
        } catch {
            throw MicrotermAssetError.assetInvalid(reason: "Malformed manifest.json: \(error.localizedDescription)")
        }
        guard !manifest.debianSuite.isEmpty,
              manifest.wasmGzipSHA256.count == 64,
              manifest.jitJSSHA256.count == 64,
              manifest.wasiShimSHA256.count == 64,
              manifest.kernelGzipSHA256.count == 64,
              manifest.rootfsGzipSHA256.count == 64,
              manifest.rootfsSizeBytes > 0 else {
            throw MicrotermAssetError.assetInvalid(reason: "manifest.json has incomplete SHA-256 checksums or rootfsSizeBytes.")
        }

        return MicrotermAssetBundle(
            bundleURL: standardized,
            manifest: manifest,
            wasmGzipURL: standardized.appendingPathComponent("dist/tinyarm.wasm.gz", isDirectory: false),
            jitJSURL: standardized.appendingPathComponent("dist/tinyarm-jit.js", isDirectory: false),
            wasiShimJSURL: standardized.appendingPathComponent("dist/browser_wasi_shim/index.js", isDirectory: false),
            vmConfigURL: standardized.appendingPathComponent("distro/config", isDirectory: false),
            kernelGzipURL: standardized.appendingPathComponent("distro/bzImage.gz", isDirectory: false),
            rootfsGzipURL: standardized.appendingPathComponent("distro/debian-trixie.img.gz", isDirectory: false)
        )
    }

    private static let verifiedBundleCache = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    /// Performs streaming CryptoKit SHA-256 verification of all manifest-pinned assets in the bundle.
    /// Verified bundles are cached in-process keyed by `(bundlePath, manifestChecksums)` so subsequent
    /// boots stay instant while any tampered or corrupted asset fails closed.
    func verifySHA256Checksums(bypassCache: Bool = false) throws {
        let cacheKey = [
            bundleURL.path,
            manifest.wasmGzipSHA256,
            manifest.jitJSSHA256,
            manifest.wasiShimSHA256,
            manifest.kernelGzipSHA256,
            manifest.rootfsGzipSHA256,
        ].joined(separator: "|")

        if !bypassCache && Self.verifiedBundleCache.withLock({ $0.contains(cacheKey) }) {
            return
        }

        let targets: [(label: String, url: URL, expected: String)] = [
            ("dist/tinyarm.wasm.gz", wasmGzipURL, manifest.wasmGzipSHA256),
            ("dist/tinyarm-jit.js", jitJSURL, manifest.jitJSSHA256),
            ("dist/browser_wasi_shim/index.js", wasiShimJSURL, manifest.wasiShimSHA256),
            ("distro/bzImage.gz", kernelGzipURL, manifest.kernelGzipSHA256),
            ("distro/debian-trixie.img.gz", rootfsGzipURL, manifest.rootfsGzipSHA256),
        ]

        for item in targets {
            let actual = try Self.streamingSHA256Hex(of: item.url)
            guard WebKitHTTPAssetPolicy.constantTimeEquals(actual, item.expected.lowercased()) else {
                throw MicrotermAssetError.assetInvalid(
                    reason: "SHA-256 mismatch for '\(item.label)' (expected \(item.expected), got \(actual))."
                )
            }
        }

        Self.verifiedBundleCache.withLock { _ = $0.insert(cacheKey) }
    }

    private static func streamingSHA256Hex(of url: URL) throws -> String {
        let fh: FileHandle
        do {
            fh = try FileHandle(forReadingFrom: url)
        } catch {
            throw MicrotermAssetError.assetInvalid(reason: "Failed to open '\(url.lastPathComponent)' for checksum verification: \(error.localizedDescription)")
        }
        defer { try? fh.close() }

        var hasher = SHA256()
        while true {
            let chunk: Data
            do {
                chunk = try fh.read(upToCount: 256 * 1024) ?? Data()
            } catch {
                throw MicrotermAssetError.assetInvalid(reason: "Failed reading '\(url.lastPathComponent)': \(error.localizedDescription)")
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
