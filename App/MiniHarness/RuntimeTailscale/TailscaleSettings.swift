import Darwin
import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import os

// MARK: - Configuration & State Models

struct TailscaleConfiguration: Sendable, Codable, Equatable, Hashable {
    static let authKeySecretKey = "miniharness.tailscale.authkey"

    var isEnabled: Bool
    var hostname: String
    var controlURL: String?
    var hasAuthKey: Bool
    var selectedExitNodeID: String?
    var routeLocalContainers: Bool

    init(
        isEnabled: Bool = false,
        hostname: String = TailscaleConfiguration.defaultHostname(),
        controlURL: String? = nil,
        hasAuthKey: Bool = false,
        selectedExitNodeID: String? = nil,
        routeLocalContainers: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.hostname = Self.sanitizeHostname(hostname)
        self.controlURL = Self.normalizeControlURL(controlURL)
        self.hasAuthKey = hasAuthKey
        let trimmedExit = selectedExitNodeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.selectedExitNodeID = (trimmedExit?.isEmpty == false) ? trimmedExit : nil
        self.routeLocalContainers = routeLocalContainers
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        let rawHost = try c.decodeIfPresent(String.self, forKey: .hostname) ?? Self.defaultHostname()
        self.hostname = Self.sanitizeHostname(rawHost)
        self.controlURL = Self.normalizeControlURL(try c.decodeIfPresent(String.self, forKey: .controlURL))
        self.hasAuthKey = try c.decodeIfPresent(Bool.self, forKey: .hasAuthKey) ?? false
        let rawExit = try c.decodeIfPresent(String.self, forKey: .selectedExitNodeID)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.selectedExitNodeID = (rawExit?.isEmpty == false) ? rawExit : nil
        self.routeLocalContainers = try c.decodeIfPresent(Bool.self, forKey: .routeLocalContainers) ?? true
    }

    static func defaultHostname() -> String {
        #if targetEnvironment(simulator)
        return "miniharness-sim"
        #else
        return "miniharness-ios"
        #endif
    }

    static func sanitizeHostname(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = lower.map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") {
                return ch
            }
            return "-"
        }
        let collapsed = String(allowed)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        let trimmed = String(collapsed.prefix(63))
        return trimmed.isEmpty ? defaultHostname() : trimmed
    }

    static func normalizeControlURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func validateControlURL(_ raw: String?) throws -> String? {
        guard let normalized = normalizeControlURL(raw) else { return nil }
        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else {
            throw TailscaleConfigurationError.invalidControlURL(normalized)
        }
        return normalized
    }
}

enum TailscaleConfigurationError: Error, Sendable, Equatable, LocalizedError {
    case invalidControlURL(String)

    var errorDescription: String? {
        switch self {
        case .invalidControlURL(let value):
            return String(localized: "Invalid Headscale / Control URL '\(value)'. Use a valid https:// URL.")
        }
    }
}

enum TailscaleBackendState: String, Sendable, Codable, Equatable, Hashable {
    case stopped = "Stopped"
    case starting = "Starting"
    case needsLogin = "NeedsLogin"
    case needsMachineAuth = "NeedsMachineAuth"
    case running = "Running"
    case noState = "NoState"
    case error = "Error"

    init(rawBackendState: String) {
        if let exact = TailscaleBackendState(rawValue: rawBackendState) {
            self = exact
            return
        }
        switch rawBackendState.lowercased() {
        case "running": self = .running
        case "needslogin": self = .needsLogin
        case "needsmachineauth": self = .needsMachineAuth
        case "starting": self = .starting
        case "stopped": self = .stopped
        case "error": self = .error
        default: self = .noState
        }
    }

    var isRunning: Bool {
        self == .running
    }
}

struct TailscalePeer: Identifiable, Sendable, Codable, Equatable, Hashable {
    let id: String
    let hostName: String
    let dnsName: String
    let tailscaleIPs: [String]
    let os: String
    let online: Bool
    let active: Bool
    let exitNode: Bool
    let exitNodeOption: Bool
    let tags: [String]
    let primaryRoutes: [String]
    let hasTailscaleSSH: Bool

    var primaryIPv4: String? {
        tailscaleIPs.first { !$0.contains(":") }
    }

    var primaryIPv6: String? {
        tailscaleIPs.first { $0.contains(":") }
    }

    var preferredAddress: String {
        if !dnsName.isEmpty { return dnsName }
        return primaryIPv4 ?? tailscaleIPs.first ?? hostName
    }

    var displayTitle: String {
        if !hostName.isEmpty { return hostName }
        if !dnsName.isEmpty {
            return dnsName.split(separator: ".").first.map(String.init) ?? dnsName
        }
        return primaryIPv4 ?? id
    }
}

struct TailscaleLoopbackEndpoints: Sendable, Equatable, Hashable {
    let socksPort: UInt16
    let dnsPort: UInt16
    let proxyUsername: String
    let proxyPassword: String

    var isUsable: Bool {
        socksPort > 0 && !proxyPassword.isEmpty
    }
}

struct TailscaleStatusSnapshot: Sendable, Equatable {
    var backendState: TailscaleBackendState
    var selfID: String?
    var selfHostName: String?
    var selfDNSName: String?
    var selfIPv4: String?
    var selfIPv6: String?
    var magicDNSSuffix: String?
    var browseToURL: String?
    var activeExitNodeID: String?
    var advertisedSubnets: [String]
    var peers: [TailscalePeer]
    var endpoints: TailscaleLoopbackEndpoints?
    var lastError: String?

    static let stopped = TailscaleStatusSnapshot(
        backendState: .stopped,
        selfID: nil,
        selfHostName: nil,
        selfDNSName: nil,
        selfIPv4: nil,
        selfIPv6: nil,
        magicDNSSuffix: nil,
        browseToURL: nil,
        activeExitNodeID: nil,
        advertisedSubnets: [],
        peers: [],
        endpoints: nil,
        lastError: nil
    )

    var isRunning: Bool {
        backendState == .running && (endpoints?.isUsable == true)
    }

    var onlinePeerCount: Int {
        peers.filter(\.online).count
    }

    var exitNodeOptions: [TailscalePeer] {
        peers.filter(\.exitNodeOption)
    }

    var ipv4AdvertisedSubnets: [String] {
        advertisedSubnets.filter { !$0.contains(":") }
    }

    var selfAddresses: [String] {
        [selfIPv4, selfIPv6].compactMap { addr in
            guard let addr, !addr.isEmpty else { return nil }
            return addr
        }
    }
}

// MARK: - Pure CIDR & MagicDNS Route Matcher

enum TailscaleRouteMatcher {
    /// Returns `true` when `rawHost` should be routed through the embedded Tailscale node
    /// (for SSH `.auto`, Host `URLSession`, etc.).
    ///
    /// Never matches loopback (`127.0.0.0/8`, `::1`, `localhost`), link-local (`169.254.0.0/16`,
    /// `fe80::/10`), or Microterm's virtual guest subnet (`10.0.2.0/24`).
    static func matchesTailnetRouting(
        host rawHost: String,
        snapshot: TailscaleStatusSnapshot
    ) -> Bool {
        guard snapshot.isRunning else { return false }
        let host = normalizeHost(rawHost)
        guard !host.isEmpty, !isAlwaysLocalHost(host) else { return false }

        if let ipv4 = parseIPv4(host) {
            if isAlwaysLocalIPv4(ipv4) { return false }
            // Tailscale CGNAT range 100.64.0.0/10
            if isIPv4InTailscaleCGNAT(ipv4) { return true }
            // Advertised IPv4 subnet routes
            for cidr in snapshot.advertisedSubnets where !cidr.contains(":") {
                if ipv4MatchesCIDR(ipv4, cidr: cidr) { return true }
            }
            // Active Exit Node routes non-LAN public IPv4 through Tailnet
            if hasActiveExitNode(snapshot) && !isRFC1918IPv4(ipv4) {
                return true
            }
            return false
        }

        if let ipv6 = parseIPv6(host) {
            if isAlwaysLocalIPv6(ipv6) { return false }
            // Tailscale IPv6 ULA range fd7a:115c:a1e0::/48
            if isIPv6InTailscaleULA(ipv6) { return true }
            for cidr in snapshot.advertisedSubnets where cidr.contains(":") {
                if ipv6MatchesCIDR(ipv6, cidr: cidr) { return true }
            }
            if hasActiveExitNode(snapshot) && !isLocalULAIPv6(ipv6) {
                return true
            }
            return false
        }

        // Domain / hostname match
        if let suffix = snapshot.magicDNSSuffix?.lowercased(), !suffix.isEmpty {
            if host == suffix || host.hasSuffix(".\(suffix)") {
                return true
            }
        }
        if host.hasSuffix(".ts.net") {
            return true
        }
        if matchesKnownPeerName(host, snapshot: snapshot) {
            return true
        }
        if hasActiveExitNode(snapshot) {
            return true
        }
        return false
    }

    /// Strict SSRF-safe predicate for `PolicyEngine` and `URLSessionWebFetchBackend`.
    /// Returns `true` ONLY when `snapshot.isRunning` and `rawHost` exactly matches an authenticated
    /// peer (or self) IP or MagicDNS/hostname in the live Tailnet NetMap.
    /// Never allows arbitrary unverified `100.64.0.0/10`, RFC 1918, loopback, or metadata addresses.
    static func matchesExactTailnetPeer(
        host rawHost: String,
        snapshot: TailscaleStatusSnapshot
    ) -> Bool {
        guard snapshot.isRunning else { return false }
        let host = normalizeHost(rawHost)
        guard !host.isEmpty, !isAlwaysLocalHost(host) else { return false }

        if let ipv4 = parseIPv4(host) {
            if isAlwaysLocalIPv4(ipv4) { return false }
            let canonical = formatIPv4(ipv4)
            if snapshot.selfIPv4 == canonical { return true }
            return snapshot.peers.contains { peer in
                peer.tailscaleIPs.contains(canonical)
            }
        }

        if let ipv6 = parseIPv6(host) {
            if isAlwaysLocalIPv6(ipv6) { return false }
            if let selfV6 = snapshot.selfIPv6, let parsedSelf = parseIPv6(selfV6), parsedSelf == ipv6 {
                return true
            }
            return snapshot.peers.contains { peer in
                peer.tailscaleIPs.contains { ipStr in
                    guard let parsed = parseIPv6(ipStr) else { return false }
                    return parsed == ipv6
                }
            }
        }

        return matchesKnownPeerName(host, snapshot: snapshot)
    }

    // MARK: - Helpers

    private static func hasActiveExitNode(_ snapshot: TailscaleStatusSnapshot) -> Bool {
        guard let exitID = snapshot.activeExitNodeID, !exitID.isEmpty else { return false }
        return true
    }

    private static func normalizeHost(_ raw: String) -> String {
        var s = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if s.hasPrefix("[") && s.hasSuffix("]") && s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        while s.hasSuffix(".") {
            s.removeLast()
        }
        return s
    }

    private static func isAlwaysLocalHost(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".localhost") || host == "0.0.0.0" || host == "::"
    }

    private static func matchesKnownPeerName(_ host: String, snapshot: TailscaleStatusSnapshot) -> Bool {
        if let selfDNS = snapshot.selfDNSName.map(normalizeHost), !selfDNS.isEmpty, selfDNS == host {
            return true
        }
        if let selfHost = snapshot.selfHostName.map(normalizeHost), !selfHost.isEmpty, selfHost == host {
            return true
        }
        for peer in snapshot.peers {
            let dns = normalizeHost(peer.dnsName)
            if !dns.isEmpty {
                if dns == host { return true }
                if let firstLabel = dns.split(separator: ".").first, String(firstLabel) == host {
                    return true
                }
            }
            let h = normalizeHost(peer.hostName)
            if !h.isEmpty && h == host {
                return true
            }
        }
        return false
    }

    static func parseIPv4(_ host: String) -> UInt32? {
        var addr = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    private static func formatIPv4(_ addr: UInt32) -> String {
        "\((addr >> 24) & 0xFF).\((addr >> 16) & 0xFF).\((addr >> 8) & 0xFF).\(addr & 0xFF)"
    }

    private static func isIPv4InTailscaleCGNAT(_ addr: UInt32) -> Bool {
        let a = (addr >> 24) & 0xFF
        let b = (addr >> 16) & 0xFF
        return a == 100 && (b & 0xC0) == 64
    }

    private static func isAlwaysLocalIPv4(_ addr: UInt32) -> Bool {
        let a = (addr >> 24) & 0xFF
        let b = (addr >> 16) & 0xFF
        let c = (addr >> 8) & 0xFF
        if a == 0 || a == 127 || a >= 224 { return true }
        if a == 169 && b == 254 { return true }
        if a == 10 && b == 0 && c == 2 { return true }
        return false
    }

    private static func isRFC1918IPv4(_ addr: UInt32) -> Bool {
        let a = (addr >> 24) & 0xFF
        let b = (addr >> 16) & 0xFF
        if a == 10 { return true }
        if a == 172 && (b & 0xF0) == 16 { return true }
        if a == 192 && b == 168 { return true }
        return false
    }

    static func ipv4MatchesCIDR(_ addr: UInt32, cidr: String) -> Bool {
        let parts = cidr.split(separator: "/", maxSplits: 1)
        guard parts.count == 2,
              let net = parseIPv4(String(parts[0])),
              let prefix = Int(parts[1]),
              prefix >= 0 && prefix <= 32 else {
            return false
        }
        if prefix == 0 { return true }
        let mask: UInt32 = ~UInt32(0) << UInt32(32 - prefix)
        return (addr & mask) == (net & mask)
    }

    static func parseIPv6(_ host: String) -> [UInt8]? {
        var addr = in6_addr()
        guard host.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else { return nil }
        return withUnsafeBytes(of: addr) { Array($0) }
    }

    private static func isIPv6InTailscaleULA(_ bytes: [UInt8]) -> Bool {
        // fd7a:115c:a1e0::/48
        bytes.count == 16 &&
            bytes[0] == 0xFD && bytes[1] == 0x7A &&
            bytes[2] == 0x11 && bytes[3] == 0x5C &&
            bytes[4] == 0xA1 && bytes[5] == 0xE0
    }

    private static func isAlwaysLocalIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return true }
        let isUnspecified = bytes.allSatisfy { $0 == 0 }
        let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
        let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
        let isMulticast = bytes[0] == 0xFF
        return isUnspecified || isLoopback || isLinkLocal || isMulticast
    }

    private static func isLocalULAIPv6(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16 && (bytes[0] & 0xFE) == 0xFC
    }

    static func ipv6MatchesCIDR(_ bytes: [UInt8], cidr: String) -> Bool {
        let parts = cidr.split(separator: "/", maxSplits: 1)
        guard parts.count == 2,
              let net = parseIPv6(String(parts[0])),
              let prefix = Int(parts[1]),
              prefix >= 0 && prefix <= 128,
              bytes.count == 16 else {
            return false
        }
        let fullBytes = prefix / 8
        let remBits = prefix % 8
        for i in 0..<fullBytes {
            if bytes[i] != net[i] { return false }
        }
        if remBits > 0 {
            let mask = UInt8(0xFF) << UInt8(8 - remBits)
            if (bytes[fullBytes] & mask) != (net[fullBytes] & mask) {
                return false
            }
        }
        return true
    }
}

// MARK: - TailscaleConfigStore

final class TailscaleConfigStore: Sendable {
    private let storageURL: URL
    private let secretVault: any SecretVault
    private let lock: OSAllocatedUnfairLock<TailscaleConfiguration>
    private let broadcaster: StateBroadcaster<TailscaleConfiguration>

    init(
        storageURL: URL,
        secretVault: any SecretVault
    ) {
        self.storageURL = storageURL
        self.secretVault = secretVault
        let loaded = Self.loadFromDisk(at: storageURL)
        self.lock = OSAllocatedUnfairLock(initialState: loaded)
        self.broadcaster = StateBroadcaster(initialState: loaded)
    }

    static func defaultStorageURL(baseDirectory: URL) -> URL {
        baseDirectory
            .appendingPathComponent("Config", isDirectory: true)
            .appendingPathComponent("tailscale.json", isDirectory: false)
    }

    var currentConfiguration: TailscaleConfiguration {
        lock.withLock { $0 }
    }

    func subscribe() -> AsyncStream<TailscaleConfiguration> {
        broadcaster.subscribe()
    }

    func readAuthKey() async throws -> String? {
        guard let raw = try await secretVault.secret(forKey: TailscaleConfiguration.authKeySecretKey) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    func save(
        configuration rawConfig: TailscaleConfiguration,
        authKeyUpdate: AuthKeyUpdate = .unchanged
    ) async throws -> TailscaleConfiguration {
        var config = rawConfig
        config.hostname = TailscaleConfiguration.sanitizeHostname(config.hostname)
        config.controlURL = try TailscaleConfiguration.validateControlURL(config.controlURL)

        switch authKeyUpdate {
        case .unchanged:
            let existing = try await readAuthKey()
            config.hasAuthKey = (existing != nil)
        case .set(let rawKey):
            let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                try? await secretVault.deleteSecret(forKey: TailscaleConfiguration.authKeySecretKey)
                config.hasAuthKey = false
            } else {
                try await secretVault.setSecret(trimmed, forKey: TailscaleConfiguration.authKeySecretKey)
                config.hasAuthKey = true
            }
        case .clear:
            try? await secretVault.deleteSecret(forKey: TailscaleConfiguration.authKeySecretKey)
            config.hasAuthKey = false
        }

        let finalConfig = config
        try persistToDisk(finalConfig)
        lock.withLock { $0 = finalConfig }
        broadcaster.send(finalConfig)
        return finalConfig
    }

    enum AuthKeyUpdate: Sendable, Equatable {
        case unchanged
        case set(String)
        case clear
    }

    private func persistToDisk(_ config: TailscaleConfiguration) throws {
        let dir = storageURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: storageURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
    }

    private static func loadFromDisk(at url: URL) -> TailscaleConfiguration {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(TailscaleConfiguration.self, from: data) else {
            return TailscaleConfiguration()
        }
        return decoded
    }
}
