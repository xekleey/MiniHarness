import Darwin
import Foundation

/// Unified SSRF destination validator shared by local sandbox network proxies.
///
/// Blocks all non-public / special-purpose destinations fail-closed:
/// - Empty host, `localhost`, `*.localhost`
/// - IPv4: `0.0.0.0/8`, `10.0.0.0/8` (RFC 1918), `100.64.0.0/10` (CGNAT), `127.0.0.0/8` (loopback),
///   `169.254.0.0/16` (link-local / metadata), `172.16.0.0/12` (RFC 1918), `192.0.0.0/24`,
///   `192.0.2.0/24` / `198.51.100.0/24` / `203.0.113.0/24` (TEST-NET), `192.168.0.0/16` (RFC 1918),
///   `198.18.0.0/15` (benchmarking), `224.0.0.0/4` (multicast), `240.0.0.0/4` (reserved/broadcast)
/// - IPv6: `::/128`, `::1/128`, `fc00::/7` (ULA), `fe80::/10` (link-local), `ff00::/8` (multicast),
///   `2001:db8::/32` (documentation), and `::ffff:0:0/96` IPv4-mapped equivalents
/// - Explicit internal host control ports on loopback
enum LoopbackSSRFGuard {
    static func isBlockedDestination(
        host rawHost: String,
        port: UInt16,
        blockedControlPorts: Set<UInt16> = []
    ) -> Bool {
        let host = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))

        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost") || host == "0.0.0.0" || host == "::" {
            return true
        }

        // IPv4 literal check
        var ipv4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            let addr = UInt32(bigEndian: ipv4.s_addr)
            return isBlockedIPv4(addr, port: port, blockedControlPorts: blockedControlPorts)
        }

        // IPv6 literal check
        var ipv6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            return isBlockedIPv6(bytes, port: port, blockedControlPorts: blockedControlPorts)
        }

        if blockedControlPorts.contains(port) && (host == "127.0.0.1" || host == "::1" || host == "localhost") {
            return true
        }
        return false
    }

    /// Raw binary address check used directly by native post-DNS dialer callbacks (`AF_INET` / `AF_INET6`).
    static func isBlockedIPAddress(
        addressFamily: Int32,
        bytes: [UInt8],
        port: UInt16,
        blockedControlPorts: Set<UInt16> = []
    ) -> Bool {
        if addressFamily == AF_INET, bytes.count >= 4 {
            let addr = (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
            return isBlockedIPv4(addr, port: port, blockedControlPorts: blockedControlPorts)
        }
        if addressFamily == AF_INET6, bytes.count >= 16 {
            return isBlockedIPv6(Array(bytes.prefix(16)), port: port, blockedControlPorts: blockedControlPorts)
        }
        // Fail closed on unrecognized address families or malformed byte lengths.
        return true
    }

    /// Local on-device Linux VM egress validator for virtual L2 network proxies.
    ///
    /// Protects the iOS host process boundary fail-closed by blocking host loopback (`127.0.0.0/8`,
    /// `::1`), unspecified (`0.0.0.0/8`, `::`), the virtual guest subnet (`10.0.2.0/24`),
    /// local loopback VPN tunnel subnets (`10.7.0.0/24`), iOS `lockdownd` (`TCP/UDP 62078`),
    /// link-local/metadata (`169.254.0.0/16`, `fe80::/10`), multicast, broadcast/reserved, and
    /// IPv4-mapped equivalents, while permitting real iOS networking targets:
    /// - Public Internet
    /// - VPN Fake-IP pools (`198.18.0.0/15`, used by Clash/Mihomo/sing-box/Shadowrocket/Surge)
    /// - Tailscale / CGNAT (`100.64.0.0/10`)
    /// - Local LAN / VPN TUN RFC 1918 destinations (`192.168.0.0/16`, `172.16.0.0/12`, `10.0.0.0/8`
    ///   excluding `10.0.2.0/24` and `10.7.0.0/24`).
    static let blockedSystemDaemonPorts: Set<UInt16> = [62078]

    static func isBlockedLocalRuntimeEgress(
        addressFamily: Int32,
        bytes: [UInt8],
        port: UInt16,
        blockedControlPorts: Set<UInt16> = []
    ) -> Bool {
        if blockedSystemDaemonPorts.contains(port) {
            return true
        }
        if addressFamily == AF_INET, bytes.count >= 4 {
            let addr = (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
            return isBlockedLocalRuntimeIPv4(addr, port: port, blockedControlPorts: blockedControlPorts)
        }
        if addressFamily == AF_INET6, bytes.count >= 16 {
            return isBlockedLocalRuntimeIPv6(Array(bytes.prefix(16)), port: port, blockedControlPorts: blockedControlPorts)
        }
        return true
    }

    private static func isBlockedLocalRuntimeIPv4(
        _ addr: UInt32,
        port: UInt16,
        blockedControlPorts: Set<UInt16>
    ) -> Bool {
        let a = (addr >> 24) & 0xFF
        let b = (addr >> 16) & 0xFF
        let c = (addr >> 8) & 0xFF

        // 0.0.0.0/8 (unspecified -> connects to localhost on Darwin), 127.0.0.0/8 (host loopback)
        if a == 0 || a == 127 { return true }
        // 10.0.2.0/24 (virtual guest subnet itself) & 10.7.0.0/24 (loopback VPN tunnel range)
        if a == 10 && b == 0 && c == 2 { return true }
        if a == 10 && b == 7 && c == 0 { return true }
        // 169.254.0.0/16 (link-local / cloud metadata)
        if a == 169 && b == 254 { return true }
        // 224.0.0.0/4 (multicast) & 240.0.0.0/4 (reserved / broadcast 255.255.255.255)
        if a >= 224 { return true }
        if blockedControlPorts.contains(port) && a == 127 { return true }
        return false
    }

    private static func isBlockedLocalRuntimeIPv6(
        _ bytes: [UInt8],
        port: UInt16,
        blockedControlPorts: Set<UInt16>
    ) -> Bool {
        guard bytes.count == 16 else { return true }
        let isUnspecified = bytes.allSatisfy { $0 == 0 }
        let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
        let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 // fe80::/10
        let isMulticast = bytes[0] == 0xFF                              // ff00::/8
        if isUnspecified || isLoopback || isLinkLocal || isMulticast {
            return true
        }
        let isV4Mapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        let isNAT64WellKnown = bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy { $0 == 0 }
        if isV4Mapped || isNAT64WellKnown {
            let addr = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isBlockedLocalRuntimeIPv4(addr, port: port, blockedControlPorts: blockedControlPorts)
        }
        return false
    }

    private static func isBlockedIPv4(
        _ addr: UInt32,
        port: UInt16,
        blockedControlPorts: Set<UInt16>
    ) -> Bool {
        let a = (addr >> 24) & 0xFF
        let b = (addr >> 16) & 0xFF
        let c = (addr >> 8) & 0xFF

        // 0.0.0.0/8 (unspecified), 10.0.0.0/8 (RFC1918), 127.0.0.0/8 (loopback)
        if a == 0 || a == 10 || a == 127 { return true }
        // 100.64.0.0/10 (CGNAT)
        if a == 100 && (b & 0xC0) == 64 { return true }
        // 169.254.0.0/16 (link-local / cloud metadata)
        if a == 169 && b == 254 { return true }
        // 172.16.0.0/12 (RFC1918)
        if a == 172 && (b & 0xF0) == 16 { return true }
        // 192.0.0.0/24 (IETF protocol assignments), 192.0.2.0/24 (TEST-NET-1)
        if a == 192 && b == 0 && (c == 0 || c == 2) { return true }
        // 192.168.0.0/16 (RFC1918)
        if a == 192 && b == 168 { return true }
        // 198.18.0.0/15 (benchmarking), 198.51.100.0/24 (TEST-NET-2)
        if a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100)) { return true }
        // 203.0.113.0/24 (TEST-NET-3)
        if a == 203 && b == 0 && c == 113 { return true }
        // 224.0.0.0/4 (multicast) & 240.0.0.0/4 (reserved / broadcast 255.255.255.255)
        if a >= 224 { return true }
        if blockedControlPorts.contains(port) && a == 127 { return true }
        return false
    }

    private static func isBlockedIPv6(
        _ bytes: [UInt8],
        port: UInt16,
        blockedControlPorts: Set<UInt16>
    ) -> Bool {
        guard bytes.count == 16 else { return true }
        let isUnspecified = bytes.allSatisfy { $0 == 0 }
        let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
        let isULA = (bytes[0] & 0xFE) == 0xFC                     // fc00::/7
        let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 // fe80::/10
        let isMulticast = bytes[0] == 0xFF                        // ff00::/8
        let isDocumentation = bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8 // 2001:db8::/32
        if isUnspecified || isLoopback || isULA || isLinkLocal || isMulticast || isDocumentation {
            return true
        }
        // IPv4-mapped (::ffff:0:0/96) and IPv4-translated (64:ff9b::/96)
        let isV4Mapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        let isNAT64WellKnown = bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy { $0 == 0 }
        if isV4Mapped || isNAT64WellKnown {
            let addr = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isBlockedIPv4(addr, port: port, blockedControlPorts: blockedControlPorts)
        }
        if blockedControlPorts.contains(port) && isLoopback {
            return true
        }
        return false
    }
}
