import Darwin
import Foundation
import os

@_silgen_name("miniharness_read_system_resolv_conf")
private func miniharness_read_system_resolv_conf(
    _ outBuf: UnsafeMutablePointer<CChar>,
    _ bufSize: Int
) -> Int

/// Container DNS resolution mode for `/etc/resolv.conf` inside the local Linux runtime.
enum ContainerDNSMode: String, CaseIterable, Sendable, Equatable, Codable {
    /// Follow iOS system DNS on boot and network transitions.
    case auto
    /// Write user-specified nameservers to `/etc/resolv.conf` and preserve them across network changes.
    case custom
}

/// Result of parsing and validating user-supplied DNS server input.
struct ContainerDNSParseResult: Sendable, Equatable {
    /// Deduplicated, order-preserving list of valid IPv4/IPv6 addresses.
    let servers: [String]
    /// Tokens that failed strict IPv4/IPv6 validation.
    let invalid: [String]

    var isValidForCustomMode: Bool {
        invalid.isEmpty && !servers.isEmpty
    }
}

/// Thread-safe persistence, strict IP validation, and host-backed `/etc/resolv.conf` rendering
/// for container DNS configuration.
final class ContainerDNSSettingsStore: @unchecked Sendable {
    static let modeDefaultsKey = "dev.miniharness.containerDNS.mode"
    static let serversDefaultsKey = "dev.miniharness.containerDNS.servers"

    private let defaults: UserDefaults
    private let systemResolvProvider: @Sendable () -> String
    private let lock = OSAllocatedUnfairLock()

    init(
        defaults: UserDefaults = .standard,
        systemResolvProvider: @escaping @Sendable () -> String = ContainerDNSSettingsStore.readSystemResolvConf
    ) {
        self.defaults = defaults
        self.systemResolvProvider = systemResolvProvider
    }

    var mode: ContainerDNSMode {
        lock.withLock {
            guard let raw = defaults.string(forKey: Self.modeDefaultsKey),
                  let parsed = ContainerDNSMode(rawValue: raw) else {
                return .auto
            }
            return parsed
        }
    }

    var savedServers: [String] {
        lock.withLock {
            let raw = defaults.string(forKey: Self.serversDefaultsKey) ?? ""
            return Self.parse(raw).servers
        }
    }

    var savedServersText: String {
        savedServers.joined(separator: "\n")
    }

    /// Returns validated custom servers if mode is `.custom` and at least one valid IP is stored;
    /// otherwise returns `nil` (indicating system/auto DNS is in use).
    var effectiveCustomServers: [String]? {
        lock.withLock {
            let currentMode: ContainerDNSMode
            if let raw = defaults.string(forKey: Self.modeDefaultsKey),
               let parsed = ContainerDNSMode(rawValue: raw) {
                currentMode = parsed
            } else {
                currentMode = .auto
            }
            guard currentMode == .custom else { return nil }
            let raw = defaults.string(forKey: Self.serversDefaultsKey) ?? ""
            let servers = Self.parse(raw).servers
            return servers.isEmpty ? nil : servers
        }
    }

    /// `true` only when Custom mode is active AND at least one valid custom server is saved.
    var isUsingCustomServersNow: Bool {
        effectiveCustomServers != nil
    }

    func setMode(_ newMode: ContainerDNSMode) {
        lock.withLock {
            defaults.set(newMode.rawValue, forKey: Self.modeDefaultsKey)
        }
    }

    @discardableResult
    func saveCustomServers(from rawInput: String) -> ContainerDNSParseResult {
        let parsed = Self.parse(rawInput)
        guard parsed.isValidForCustomMode else {
            return parsed
        }
        lock.withLock {
            defaults.set(parsed.servers.joined(separator: "\n"), forKey: Self.serversDefaultsKey)
        }
        return parsed
    }

    /// Writes the effective `/etc/resolv.conf` contents (either Custom servers or current iOS system DNS)
    /// to the host-backed file bind-mounted at `/etc/resolv.conf`, and returns the active nameservers.
    @discardableResult
    func writeEffectiveResolvConf(to hostFileURL: URL) throws -> [String] {
        let fm = FileManager.default
        let parentDir = hostFileURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        var mutableParent = parentDir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableParent.setResourceValues(values)

        let content: String
        if let customServers = effectiveCustomServers {
            content = Self.renderResolvConf(servers: customServers)
        } else {
            let systemContent = systemResolvProvider()
            if !Self.parseActiveNameservers(fromResolvConf: systemContent).isEmpty {
                content = systemContent
            } else {
                content = "nameserver 1.1.1.1\nnameserver 8.8.8.8\n"
            }
        }

        try Data(content.utf8).write(to: hostFileURL, options: .atomic)
        return Self.parseActiveNameservers(fromResolvConf: content)
    }

    /// Reads the active `nameserver` list from the host-backed `resolv.conf` file.
    static func readNameservers(from hostFileURL: URL) -> [String] {
        guard let text = try? String(contentsOf: hostFileURL, encoding: .utf8) else {
            return []
        }
        return parseActiveNameservers(fromResolvConf: text)
    }

    /// Reads current iOS system DNS resolver state via `libresolv` (`res_ninit` / `res_getservers`).
    static func readSystemResolvConf() -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        let written = buffer.withUnsafeMutableBufferPointer { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return miniharness_read_system_resolv_conf(base, ptr.count)
        }
        guard written > 0 else { return "" }
        let bytes = buffer.prefix(written).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Parses newline-, comma-, or whitespace-separated IPv4/IPv6 server addresses.
    static func parse(_ rawInput: String) -> ContainerDNSParseResult {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;"))
        let tokens = rawInput
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var valid: [String] = []
        var seenValid = Set<String>()
        var invalid: [String] = []
        var seenInvalid = Set<String>()

        for token in tokens {
            if isValidIPAddress(token) {
                if seenValid.insert(token).inserted {
                    valid.append(token)
                }
            } else if seenInvalid.insert(token).inserted {
                invalid.append(token)
            }
        }

        return ContainerDNSParseResult(servers: valid, invalid: invalid)
    }

    /// Strictly validates an IPv4 or IPv6 literal using POSIX `inet_pton`.
    static func isValidIPAddress(_ candidate: String) -> Bool {
        var ipv4 = in_addr()
        if candidate.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return true
        }
        var ipv6 = in6_addr()
        if candidate.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            return true
        }
        return false
    }

    /// Renders canonical `/etc/resolv.conf` contents for the given validated nameservers.
    static func renderResolvConf(servers: [String]) -> String {
        var lines = ["# Managed by MiniHarness (Custom DNS)"]
        for server in servers {
            lines.append("nameserver \(server)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Extracts active `nameserver` entries from `/etc/resolv.conf` text.
    static func parseActiveNameservers(fromResolvConf text: String) -> [String] {
        var result: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix(";") else {
                continue
            }
            let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
            guard parts.count >= 2, parts[0] == "nameserver" else {
                continue
            }
            let ip = String(parts[1])
            if !ip.isEmpty {
                result.append(ip)
            }
        }
        return result
    }
}
