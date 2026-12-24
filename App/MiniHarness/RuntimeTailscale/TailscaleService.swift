import AuthenticationServices
import Darwin
import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import Network
import UIKit
import os

#if HAS_TAILSCALE
import LibTailscale
#endif

// MARK: - Native Status Wire Decoder

private struct NativeStatusWirePayload: Decodable {
    struct Peer: Decodable {
        let id: String
        let hostName: String
        let dnsName: String
        let tailscaleIPs: [String]?
        let os: String?
        let online: Bool?
        let active: Bool?
        let exitNode: Bool?
        let exitNodeOption: Bool?
        let tags: [String]?
        let primaryRoutes: [String]?
        let hasTailscaleSSH: Bool?
    }

    let backendState: String?
    let selfID: String?
    let selfHostName: String?
    let selfDNSName: String?
    let selfIPv4: String?
    let selfIPv6: String?
    let magicDNSSuffix: String?
    let browseToURL: String?
    let activeExitNodeID: String?
    let advertisedSubnets: [String]?
    let peers: [Peer]?
    let socksPort: UInt16?
    let dnsPort: UInt16?
    let lastError: String?
}

// MARK: - TailscaleService Error

enum TailscaleServiceError: Error, Sendable, LocalizedError {
    case nativeUnavailable
    case notConnected
    case startFailed(String)
    case operationFailed(String)
    case loginURLTimedOut
    case noPresentationWindow

    var errorDescription: String? {
        switch self {
        case .nativeUnavailable:
            return String(localized: "Embedded Tailscale library is unavailable in this build.")
        case .notConnected:
            return String(localized: "Tailscale is not connected. Enable and sign in under Settings > Tailscale.")
        case .startFailed(let detail):
            return String(localized: "Failed to start Tailscale: \(detail)")
        case .operationFailed(let detail):
            return detail
        case .loginURLTimedOut:
            return String(localized: "Timed out waiting for Tailscale sign-in URL.")
        case .noPresentationWindow:
            return String(localized: "No active window is available to present Tailscale sign-in.")
        }
    }
}

// MARK: - Native Callback Bridge Box

private final class TailscaleCallbackBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<(@Sendable (UInt64) -> Void)?>(initialState: nil)

    func setHandler(_ handler: (@Sendable (UInt64) -> Void)?) {
        lock.withLock { $0 = handler }
    }

    func invoke(handle: UInt64) {
        let handler = lock.withLock { $0 }
        handler?(handle)
    }
}

#if HAS_TAILSCALE
private func tailscaleNativeStateCallback(_ ctx: UnsafeMutableRawPointer?, _ handle: UInt64) {
    guard let ctx else { return }
    let box = Unmanaged<TailscaleCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.invoke(handle: handle)
}
#endif

// MARK: - TailscaleService (Single Source of Truth)

actor TailscaleService: RuntimeNetworkSyncCapable {
    let configStore: TailscaleConfigStore
    private let stateDirectory: URL

    private nonisolated let snapshotLock = OSAllocatedUnfairLock<TailscaleStatusSnapshot>(initialState: .stopped)
    private nonisolated let handleLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private nonisolated let broadcaster = StateBroadcaster<TailscaleStatusSnapshot>(initialState: .stopped)
    private let callbackBox = TailscaleCallbackBox()

    private var activeHandle: UInt64 = 0
    private var activeConfigFingerprint: String?

    init(
        baseDirectory: URL,
        configStore: TailscaleConfigStore
    ) {
        self.stateDirectory = baseDirectory.appendingPathComponent("Tailscale", isDirectory: true)
        self.configStore = configStore
    }

    deinit {
        callbackBox.setHandler(nil)
        let handle = handleLock.withLock { h -> UInt64 in
            let current = h
            h = 0
            return current
        }
        #if HAS_TAILSCALE
        if handle != 0 {
            mh_ts_destroy(handle)
        }
        #endif
    }

    static var isNativeLibraryAvailable: Bool {
        #if HAS_TAILSCALE
        return true
        #else
        return false
        #endif
    }

    // MARK: - Lock-Free Hot-Path Queries

    nonisolated var currentSnapshot: TailscaleStatusSnapshot {
        snapshotLock.withLock { $0 }
    }

    nonisolated func subscribeStatus() -> AsyncStream<TailscaleStatusSnapshot> {
        broadcaster.subscribe()
    }

    nonisolated func shouldProxyHost(_ host: String) -> Bool {
        TailscaleRouteMatcher.matchesTailnetRouting(host: host, snapshot: currentSnapshot)
    }

    nonisolated func isVerifiedTailnetPeerHost(_ host: String) -> Bool {
        TailscaleRouteMatcher.matchesExactTailnetPeer(host: host, snapshot: currentSnapshot)
    }

    nonisolated func activeLoopbackEndpoints() -> TailscaleLoopbackEndpoints? {
        let snap = currentSnapshot
        guard snap.isRunning, let ep = snap.endpoints, ep.isUsable else { return nil }
        return ep
    }

    nonisolated func makeSOCKS5ProxyConfiguration() -> ProxyConfiguration? {
        guard let ep = activeLoopbackEndpoints(),
              let port = NWEndpoint.Port(rawValue: ep.socksPort) else {
            return nil
        }
        let config = ProxyConfiguration(socksv5Proxy: .hostPort(host: .ipv4(.loopback), port: port))
        config.applyCredential(username: ep.proxyUsername, password: ep.proxyPassword)
        return config
    }

    /// Direct non-blocking TCP dial bridge consumed by Microterm's `LibLwIPNet` C callback.
    /// Returns a Darwin `socketpair` FD (`O_NONBLOCK`, 1-byte connect status header) or `-1`.
    nonisolated func dialTCPFileDescriptor(
        ipv4BigEndian: UInt32,
        port: UInt16,
        timeoutMilliseconds: Int32 = 15_000
    ) -> Int32 {
        #if HAS_TAILSCALE
        let handle = handleLock.withLock { $0 }
        guard handle != 0, port != 0 else { return -1 }
        let ipHostOrder = UInt32(bigEndian: ipv4BigEndian)
        let ipString = "\((ipHostOrder >> 24) & 0xFF).\((ipHostOrder >> 16) & 0xFF).\((ipHostOrder >> 8) & 0xFF).\(ipHostOrder & 0xFF)"
        return ipString.withCString { cstr in
            mh_ts_dial_tcp_fd(handle, cstr, port, timeoutMilliseconds)
        }
        #else
        return -1
        #endif
    }

    // MARK: - Lifecycle

    func startIfEnabled() async {
        let config = configStore.currentConfiguration
        guard config.isEnabled else { return }
        try? await ensureStarted(with: config)
    }

    func setEnabled(_ enabled: Bool) async throws {
        var config = configStore.currentConfiguration
        config.isEnabled = enabled
        let saved = try await configStore.save(configuration: config, authKeyUpdate: .unchanged)
        if enabled {
            try await ensureStarted(with: saved)
        } else {
            teardownNode()
        }
    }

    func updateConfiguration(
        _ configuration: TailscaleConfiguration,
        authKeyUpdate: TailscaleConfigStore.AuthKeyUpdate = .unchanged
    ) async throws {
        let saved = try await configStore.save(configuration: configuration, authKeyUpdate: authKeyUpdate)
        if !saved.isEnabled {
            teardownNode()
            return
        }
        let nextFingerprint = try await computeConfigFingerprint(saved)
        if activeHandle != 0 && activeConfigFingerprint != nextFingerprint {
            teardownNode()
        }
        try await ensureStarted(with: saved)
    }

    func startInteractiveLogin() async throws {
        var config = configStore.currentConfiguration
        if !config.isEnabled {
            config.isEnabled = true
            config = try await configStore.save(configuration: config, authKeyUpdate: .unchanged)
        }
        try await ensureStarted(with: config)

        #if HAS_TAILSCALE
        guard activeHandle != 0 else { throw TailscaleServiceError.notConnected }

        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = mh_ts_start_login_interactive(activeHandle, &errBuf, errBuf.count)
        if rc != 0 {
            let msg = Self.decodeCStringBuffer(errBuf)
            throw TailscaleServiceError.operationFailed(msg.isEmpty ? "Failed to initiate interactive login." : msg)
        }

        // Wait up to 15s for the IPN watcher to deliver a non-empty BrowseToURL.
        let loginURL = try await waitForBrowseToURL(timeout: .seconds(15))
        await TailscaleWebAuthPresenter.shared.presentLoginURL(loginURL)
        refreshFromNative()
        #else
        throw TailscaleServiceError.nativeUnavailable
        #endif
    }

    func logout() async throws {
        #if HAS_TAILSCALE
        guard activeHandle != 0 else { return }
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = mh_ts_logout(activeHandle, &errBuf, errBuf.count)
        if rc != 0 {
            let msg = Self.decodeCStringBuffer(errBuf)
            throw TailscaleServiceError.operationFailed(msg.isEmpty ? "Failed to sign out of Tailscale." : msg)
        }
        refreshFromNative()
        #endif
    }

    func setExitNode(_ nodeID: String?) async throws {
        var config = configStore.currentConfiguration
        let trimmed = nodeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        config.selectedExitNodeID = normalized
        _ = try await configStore.save(configuration: config, authKeyUpdate: .unchanged)

        #if HAS_TAILSCALE
        guard activeHandle != 0 else { return }
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc: Int32
        if let normalized {
            rc = normalized.withCString { cstr in
                mh_ts_set_exit_node(activeHandle, cstr, &errBuf, errBuf.count)
            }
        } else {
            rc = mh_ts_set_exit_node(activeHandle, nil, &errBuf, errBuf.count)
        }
        if rc != 0 {
            let msg = Self.decodeCStringBuffer(errBuf)
            throw TailscaleServiceError.operationFailed(msg.isEmpty ? "Failed to update Exit Node." : msg)
        }
        refreshFromNative()
        #endif
    }

    func shutdown() async {
        teardownNode()
    }

    // MARK: - RuntimeNetworkSyncCapable

    func syncNetworkConfiguration() async -> Result<Void, Error> {
        rebindIfRunning()
        return .success(())
    }

    // MARK: - Internal Native Lifecycle

    private func ensureStarted(with config: TailscaleConfiguration) async throws {
        #if HAS_TAILSCALE
        let fingerprint = try await computeConfigFingerprint(config)
        if activeHandle != 0 && activeConfigFingerprint == fingerprint {
            refreshFromNative()
            return
        }
        if activeHandle != 0 {
            teardownNode()
        }

        let authKey = try await configStore.readAuthKey()
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)

        callbackBox.setHandler { [weak self] handle in
            Task { [weak self] in
                await self?.handleNativeStateNotification(for: handle)
            }
        }
        let ctxPtr = Unmanaged.passUnretained(callbackBox).toOpaque()

        let createdHandle: UInt64 = stateDirectory.path.withCString { dirPtr in
            config.hostname.withCString { hostPtr in
                Self.withOptionalCString(config.controlURL) { ctrlPtr in
                    Self.withOptionalCString(authKey) { keyPtr in
                        mh_ts_create(dirPtr, hostPtr, ctrlPtr, keyPtr, tailscaleNativeStateCallback, ctxPtr)
                    }
                }
            }
        }

        guard createdHandle != 0 else {
            callbackBox.setHandler(nil)
            throw TailscaleServiceError.startFailed("Failed to allocate embedded Tailscale node.")
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        let startRC = mh_ts_start(createdHandle, &errBuf, errBuf.count)
        if startRC != 0 {
            callbackBox.setHandler(nil)
            mh_ts_destroy(createdHandle)
            let detail = Self.decodeCStringBuffer(errBuf)
            publishSnapshot(
                TailscaleStatusSnapshot(
                    backendState: .error,
                    selfID: nil, selfHostName: nil, selfDNSName: nil,
                    selfIPv4: nil, selfIPv6: nil, magicDNSSuffix: nil,
                    browseToURL: nil, activeExitNodeID: nil,
                    advertisedSubnets: [], peers: [], endpoints: nil,
                    lastError: detail.isEmpty ? "Unknown start failure" : detail
                )
            )
            throw TailscaleServiceError.startFailed(detail.isEmpty ? "Unknown start failure" : detail)
        }

        activeHandle = createdHandle
        activeConfigFingerprint = fingerprint
        handleLock.withLock { $0 = createdHandle }

        if let exitID = config.selectedExitNodeID, !exitID.isEmpty {
            _ = exitID.withCString { cstr in
                mh_ts_set_exit_node(createdHandle, cstr, nil, 0)
            }
        }

        refreshFromNative()
        #else
        throw TailscaleServiceError.nativeUnavailable
        #endif
    }

    private func rebindIfRunning() {
        #if HAS_TAILSCALE
        guard activeHandle != 0 else { return }
        _ = mh_ts_rebind(activeHandle)
        refreshFromNative()
        #endif
    }

    private func teardownNode() {
        callbackBox.setHandler(nil)
        let handle = activeHandle
        activeHandle = 0
        activeConfigFingerprint = nil
        handleLock.withLock { $0 = 0 }
        #if HAS_TAILSCALE
        if handle != 0 {
            mh_ts_stop(handle)
            mh_ts_destroy(handle)
        }
        #endif
        publishSnapshot(.stopped)
    }

    private func handleNativeStateNotification(for handle: UInt64) {
        guard handle != 0, handle == activeHandle else { return }
        refreshFromNative()
    }

    private func refreshFromNative() {
        #if HAS_TAILSCALE
        guard activeHandle != 0 else {
            publishSnapshot(.stopped)
            return
        }

        var socksPort: UInt16 = 0
        var dnsPort: UInt16 = 0
        var userBuf = [CChar](repeating: 0, count: 128)
        var passBuf = [CChar](repeating: 0, count: 128)
        let epRC = mh_ts_get_endpoints(
            activeHandle,
            &socksPort,
            &dnsPort,
            &userBuf, userBuf.count,
            &passBuf, passBuf.count
        )
        let endpoints: TailscaleLoopbackEndpoints?
        if epRC == 0 && socksPort > 0 {
            endpoints = TailscaleLoopbackEndpoints(
                socksPort: socksPort,
                dnsPort: dnsPort,
                proxyUsername: Self.decodeCStringBuffer(userBuf),
                proxyPassword: Self.decodeCStringBuffer(passBuf)
            )
        } else {
            endpoints = nil
        }

        guard let rawCStr = mh_ts_copy_status_json(activeHandle) else { return }
        defer { mh_ts_free_string(rawCStr) }
        let jsonData = Data(String(cString: rawCStr).utf8)
        guard let wire = try? JSONDecoder().decode(NativeStatusWirePayload.self, from: jsonData) else {
            return
        }

        let peers: [TailscalePeer] = (wire.peers ?? []).map { p in
            TailscalePeer(
                id: p.id,
                hostName: p.hostName,
                dnsName: p.dnsName,
                tailscaleIPs: p.tailscaleIPs ?? [],
                os: p.os ?? "",
                online: p.online ?? false,
                active: p.active ?? false,
                exitNode: p.exitNode ?? false,
                exitNodeOption: p.exitNodeOption ?? false,
                tags: p.tags ?? [],
                primaryRoutes: p.primaryRoutes ?? [],
                hasTailscaleSSH: p.hasTailscaleSSH ?? false
            )
        }

        let snapshot = TailscaleStatusSnapshot(
            backendState: TailscaleBackendState(rawBackendState: wire.backendState ?? "NoState"),
            selfID: Self.nonEmpty(wire.selfID),
            selfHostName: Self.nonEmpty(wire.selfHostName),
            selfDNSName: Self.nonEmpty(wire.selfDNSName),
            selfIPv4: Self.nonEmpty(wire.selfIPv4),
            selfIPv6: Self.nonEmpty(wire.selfIPv6),
            magicDNSSuffix: Self.nonEmpty(wire.magicDNSSuffix),
            browseToURL: Self.nonEmpty(wire.browseToURL),
            activeExitNodeID: Self.nonEmpty(wire.activeExitNodeID),
            advertisedSubnets: wire.advertisedSubnets ?? [],
            peers: peers,
            endpoints: endpoints,
            lastError: Self.nonEmpty(wire.lastError)
        )
        publishSnapshot(snapshot)
        #endif
    }

    private func publishSnapshot(_ snapshot: TailscaleStatusSnapshot) {
        snapshotLock.withLock { $0 = snapshot }
        broadcaster.send(snapshot)
    }

    private func waitForBrowseToURL(timeout: Duration) async throws -> URL {
        if let existing = currentSnapshot.browseToURL, let url = URL(string: existing) {
            return url
        }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            refreshFromNative()
            let snap = currentSnapshot
            if let raw = snap.browseToURL, let url = URL(string: raw) {
                return url
            }
            if snap.backendState == .running {
                // Already authenticated (e.g. reused state directory).
                throw TailscaleServiceError.operationFailed(String(localized: "Already signed in to Tailscale."))
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw TailscaleServiceError.loginURLTimedOut
    }

    private func computeConfigFingerprint(_ config: TailscaleConfiguration) async throws -> String {
        let authKey = (try await configStore.readAuthKey()) ?? ""
        return "\(config.hostname)|\(config.controlURL ?? "")|\(authKey)"
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func decodeCStringBuffer(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func withOptionalCString<R>(_ value: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        guard let value, !value.isEmpty else {
            return body(nil)
        }
        return value.withCString { body($0) }
    }
}

// MARK: - ASWebAuthenticationSession Login Presenter

@MainActor
private final class TailscaleWebAuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = TailscaleWebAuthPresenter()
    private var activeSession: ASWebAuthenticationSession?
    private var activeAnchor: ASPresentationAnchor?

    func presentLoginURL(_ url: URL) async {
        guard let anchor = Self.resolveCurrentAnchor() else {
            _ = await UIApplication.shared.open(url)
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: nil
            ) { [weak self] _, _ in
                Task { @MainActor in
                    self?.activeSession = nil
                    self?.activeAnchor = nil
                }
                continuation.resume()
            }
            self.activeAnchor = anchor
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.activeSession = session
            if !session.start() {
                self.activeSession = nil
                self.activeAnchor = nil
                Task { @MainActor in
                    _ = await UIApplication.shared.open(url)
                }
                continuation.resume()
            }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        if let activeAnchor {
            return activeAnchor
        }
        if let resolved = Self.resolveCurrentAnchor() {
            return resolved
        }
        preconditionFailure("ASWebAuthenticationSession presented without an active UIWindowScene anchor.")
    }

    private static func resolveCurrentAnchor() -> ASPresentationAnchor? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let ordered = scenes.sorted { lhs, rhs in
            (lhs.activationState == .foregroundActive ? 0 : 1) < (rhs.activationState == .foregroundActive ? 0 : 1)
        }
        if let keyWindow = ordered.flatMap(\.windows).first(where: \.isKeyWindow) {
            return keyWindow
        }
        if let firstWindow = ordered.flatMap(\.windows).first {
            return firstWindow
        }
        return ordered.first.map { ASPresentationAnchor(windowScene: $0) }
    }
}

// MARK: - TailscaleRoutingHTTPTransport (Unified Host URLSession Router)

/// Single-point `LLMHTTPTransport` used by `ConfigurableLLMProvider`, `MCPManager`,
/// `MCPOAuth2Engine`, and `LLMProfileStore`/`ModelMetadataCatalogStore`.
///
/// Routes requests targeting Tailnet addresses through iOS 26 native `ProxyConfiguration(socksv5Proxy:)`
/// backed by `TailscaleService`, while sending all public Internet requests directly with zero overhead.
final class TailscaleRoutingHTTPTransport: LLMHTTPTransport, @unchecked Sendable {
    private struct CachedProxyTransport {
        let endpoints: TailscaleLoopbackEndpoints
        let transport: URLSessionHTTPTransport
        let urlSession: URLSession
    }

    private let tailscaleService: TailscaleService
    private let directTransport: URLSessionHTTPTransport
    private let cacheLock = OSAllocatedUnfairLock<CachedProxyTransport?>(initialState: nil)

    init(
        tailscaleService: TailscaleService,
        directConfiguration: URLSessionConfiguration = .ephemeral
    ) {
        self.tailscaleService = tailscaleService
        self.directTransport = URLSessionHTTPTransport(configuration: directConfiguration)
    }

    deinit {
        let old = cacheLock.withLock { cached -> URLSession? in
            let s = cached?.urlSession
            cached = nil
            return s
        }
        old?.finishTasksAndInvalidate()
    }

    func stream(for request: URLRequest) async throws -> LLMHTTPStreamResponse {
        if let host = request.url?.host,
           tailscaleService.shouldProxyHost(host),
           let proxied = resolvedProxiedPair()?.transport {
            return try await proxied.stream(for: request)
        }
        return try await directTransport.stream(for: request)
    }

    /// Returns a cached ephemeral `URLSession` using Tailscale's SOCKS5 `ProxyConfiguration` when
    /// `url` targets a Tailnet host, or `URLSession.shared` for direct public requests.
    func urlSession(for url: URL) -> URLSession {
        guard let host = url.host,
              tailscaleService.shouldProxyHost(host),
              let session = resolvedProxiedPair()?.urlSession else {
            return .shared
        }
        return session
    }

    private func resolvedProxiedPair() -> CachedProxyTransport? {
        guard let endpoints = tailscaleService.activeLoopbackEndpoints(),
              let proxyConfig = tailscaleService.makeSOCKS5ProxyConfiguration() else {
            let stale = cacheLock.withLock { cached -> URLSession? in
                let s = cached?.urlSession
                cached = nil
                return s
            }
            stale?.finishTasksAndInvalidate()
            return nil
        }

        let (result, staleSession) = cacheLock.withLock { cached -> (CachedProxyTransport, URLSession?) in
            if let cached, cached.endpoints == endpoints {
                return (cached, nil)
            }
            let oldSession = cached?.urlSession
            let config = URLSessionConfiguration.ephemeral
            config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            config.urlCache = nil
            config.proxyConfigurations = [proxyConfig]
            let transport = URLSessionHTTPTransport(configuration: config)
            let session = URLSession(configuration: config)
            let fresh = CachedProxyTransport(endpoints: endpoints, transport: transport, urlSession: session)
            cached = fresh
            return (fresh, oldSession)
        }
        staleSession?.finishTasksAndInvalidate()
        return result
    }
}
