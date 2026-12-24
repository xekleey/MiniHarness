import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Deterministic URL & SSRF Guardrail

public enum WebURLValidationError: Error, Sendable, Equatable, LocalizedError {
    case emptyURL
    case malformedURL(String)
    case disallowedScheme(String)
    case missingHost(String)
    case blockedPrivateNetwork(host: String, reason: String)
    case blockedLoopback(host: String)

    public var errorDescription: String? {
        switch self {
        case .emptyURL:
            return "URL must not be empty."
        case .malformedURL(let raw):
            return "Malformed URL '\(raw)'."
        case .disallowedScheme(let scheme):
            return "URL scheme '\(scheme)' is blocked. Only http:// and https:// URLs are permitted."
        case .missingHost(let raw):
            return "URL '\(raw)' is missing a valid host."
        case .blockedPrivateNetwork(let host, let reason):
            return "Access to '\(host)' is blocked by SSRF guardrail (\(reason))."
        case .blockedLoopback(let host):
            return "Access to loopback host '\(host)' is currently disabled in Settings > Web & Browser Tools."
        }
    }

    public func asModelRecoverableError() -> ModelRecoverableError {
        let code: String
        switch self {
        case .emptyURL, .malformedURL, .missingHost:
            code = "invalid_url"
        case .disallowedScheme:
            code = "disallowed_url_scheme"
        case .blockedPrivateNetwork:
            code = "ssrf_blocked"
        case .blockedLoopback:
            code = "loopback_disabled"
        }
        return ModelRecoverableError(
            code: code,
            message: errorDescription ?? "URL rejected by security validator."
        )
    }
}

/// Deterministic URL validator and untrusted external content wrapper shared by
/// `web_search`, `web_fetch`, `browser_use`, and `PolicyEngine`.
public enum WebURLValidator: Sendable {
    private static let allowedSchemes: Set<String> = ["http", "https"]

    private static let blockedMetadataHostnames: Set<String> = [
        "metadata.google.internal",
        "metadata.goog",
        "metadata",
        "instance-data",
        "instance-data.ec2.internal",
    ]

    /// Validates an external or loopback HTTP(S) URL against scheme allowlists and SSRF IP rules.
    public static func validate(
        rawURL: String,
        allowLoopback: Bool,
        isVerifiedTailnetPeer: (@Sendable (String) -> Bool)? = nil
    ) throws -> URL {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WebURLValidationError.emptyURL
        }
        guard let url = URL(string: trimmed),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            throw WebURLValidationError.malformedURL(trimmed)
        }
        guard let scheme = components.scheme?.lowercased(), !scheme.isEmpty else {
            throw WebURLValidationError.malformedURL(trimmed)
        }
        guard allowedSchemes.contains(scheme) else {
            throw WebURLValidationError.disallowedScheme(scheme)
        }
        guard let rawHost = components.host, !rawHost.isEmpty else {
            throw WebURLValidationError.missingHost(trimmed)
        }

        try validateHost(rawHost, allowLoopback: allowLoopback, isVerifiedTailnetPeer: isVerifiedTailnetPeer)
        return url
    }

    /// Validates an already-parsed URL (e.g. during HTTP 3xx redirect or WKNavigationDelegate).
    public static func validate(
        url: URL,
        allowLoopback: Bool,
        isVerifiedTailnetPeer: (@Sendable (String) -> Bool)? = nil
    ) throws -> URL {
        try validate(rawURL: url.absoluteString, allowLoopback: allowLoopback, isVerifiedTailnetPeer: isVerifiedTailnetPeer)
    }

    /// Validates a host string (domain name, IPv4, or bracketed/unbracketed IPv6 literal).
    public static func validateHost(
        _ rawHost: String,
        allowLoopback: Bool,
        isVerifiedTailnetPeer: (@Sendable (String) -> Bool)? = nil
    ) throws {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        // Strip IPv6 zone identifier if present (e.g. fe80::1%en0).
        if let pct = host.firstIndex(of: "%") {
            host = String(host[..<pct])
        }
        // Strip trailing DNS root dot.
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else {
            throw WebURLValidationError.missingHost(rawHost)
        }

        if blockedMetadataHostnames.contains(host) {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "cloud metadata endpoint")
        }

        if host == "localhost" || host.hasSuffix(".localhost") {
            guard allowLoopback else {
                throw WebURLValidationError.blockedLoopback(host: host)
            }
            return
        }

        let allowVerifiedTailnet = isVerifiedTailnetPeer?(host) ?? false

        if let ipv4 = parseIPv4(host) {
            try validateIPv4(ipv4, host: host, allowLoopback: allowLoopback, allowVerifiedTailnet: allowVerifiedTailnet)
            return
        }

        if let ipv6 = parseIPv6(host) {
            try validateIPv6(ipv6, host: host, allowLoopback: allowLoopback, allowVerifiedTailnet: allowVerifiedTailnet)
            return
        }
    }

    /// Quick deterministic predicate used by `PolicyEngine` to hard-deny catastrophic SSRF / dangerous schemes.
    public static func hardDenyReason(
        forRawURL rawURL: String,
        isVerifiedTailnetPeer: (@Sendable (String) -> Bool)? = nil
    ) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            // PolicyEngine allows loopback (tool layer enforces the user-configured allowLoopback toggle),
            // and unconditionally denies disallowed schemes and private/metadata IPs.
            _ = try validate(rawURL: trimmed, allowLoopback: true, isVerifiedTailnetPeer: isVerifiedTailnetPeer)
            return nil
        } catch let error as WebURLValidationError {
            switch error {
            case .disallowedScheme, .blockedPrivateNetwork:
                return error.errorDescription
            case .emptyURL, .malformedURL, .missingHost, .blockedLoopback:
                return nil
            }
        } catch {
            return nil
        }
    }

    // MARK: - Untrusted External Content Envelope (Prompt Injection Guardrail)

    /// Wraps untrusted text retrieved from external websites in explicit XML-like delimiters
    /// so the model treats page content strictly as data rather than instructions.
    public static func wrapUntrustedContent(
        sourceURL: String,
        title: String? = nil,
        body: String
    ) -> String {
        let safeURL = sanitizeAttribute(sourceURL)
        var attrs = "url=\"\(safeURL)\""
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            attrs += " title=\"\(sanitizeAttribute(String(title.prefix(200))))\""
        }
        // Neutralize accidental closing tags embedded in malicious web pages.
        let safeBody = body.replacingOccurrences(
            of: "</untrusted_web_content>",
            with: "&lt;/untrusted_web_content&gt;",
            options: .caseInsensitive
        )
        return "<untrusted_web_content \(attrs)>\n\(safeBody)\n</untrusted_web_content>"
    }

    private static func sanitizeAttribute(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    // MARK: - IPv4 / IPv6 Literal Parsing & Classification

    private static func parseIPv4(_ host: String) -> UInt32? {
        var addr = in_addr()
        if inet_pton(AF_INET, host, &addr) == 1 {
            return UInt32(bigEndian: addr.s_addr)
        }
        // Also catch integer/octal/hex shorthand IPv4 encodings (e.g. 2130706433 or 0x7f000001).
        if host.allSatisfy({ $0.isNumber }), let num = UInt32(host) {
            return num
        }
        if host.hasPrefix("0x"), let num = UInt32(host.dropFirst(2), radix: 16) {
            return num
        }
        return nil
    }

    private static func validateIPv4(_ ip: UInt32, host: String, allowLoopback: Bool, allowVerifiedTailnet: Bool) throws {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF

        // 127.0.0.0/8 loopback
        if a == 127 {
            guard allowLoopback else {
                throw WebURLValidationError.blockedLoopback(host: host)
            }
            return
        }
        // 0.0.0.0/8 unspecified
        if a == 0 {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "unspecified network 0.0.0.0/8")
        }
        // 10.0.0.0/8 RFC1918
        if a == 10 {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "private network 10.0.0.0/8")
        }
        // 100.64.0.0/10 CGNAT (permitted ONLY when host matches an authenticated peer in the live Tailnet)
        if a == 100 && (b >= 64 && b <= 127) {
            if allowVerifiedTailnet { return }
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "shared address space 100.64.0.0/10")
        }
        // 169.254.0.0/16 link-local / cloud metadata
        if a == 169 && b == 254 {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "link-local / metadata 169.254.0.0/16")
        }
        // 172.16.0.0/12 RFC1918
        if a == 172 && (b >= 16 && b <= 31) {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "private network 172.16.0.0/12")
        }
        // 192.168.0.0/16 RFC1918
        if a == 192 && b == 168 {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "private network 192.168.0.0/16")
        }
        // 224.0.0.0/4 multicast & 240.0.0.0/4 reserved
        if a >= 224 {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "multicast or reserved address")
        }
    }

    private static func parseIPv6(_ host: String) -> [UInt8]? {
        guard host.contains(":") else { return nil }
        var addr = in6_addr()
        guard inet_pton(AF_INET6, host, &addr) == 1 else {
            return nil
        }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    private static func validateIPv6(_ bytes: [UInt8], host: String, allowLoopback: Bool, allowVerifiedTailnet: Bool) throws {
        guard bytes.count == 16 else { return }

        // :: unspecified
        if bytes.allSatisfy({ $0 == 0 }) {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "unspecified IPv6 ::")
        }
        // ::1 loopback
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
            guard allowLoopback else {
                throw WebURLValidationError.blockedLoopback(host: host)
            }
            return
        }
        // ::ffff:0:0/96 IPv4-mapped IPv6
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            let mappedIPv4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            try validateIPv4(mappedIPv4, host: host, allowLoopback: allowLoopback, allowVerifiedTailnet: allowVerifiedTailnet)
            return
        }
        // Tailscale ULA fd7a:115c:a1e0::/48 (permitted ONLY when host matches an authenticated peer in the live Tailnet)
        let isTailscaleULA = bytes[0] == 0xFD && bytes[1] == 0x7A &&
            bytes[2] == 0x11 && bytes[3] == 0x5C &&
            bytes[4] == 0xA1 && bytes[5] == 0xE0
        if isTailscaleULA && allowVerifiedTailnet {
            return
        }
        // fc00::/7 Unique Local Address
        if (bytes[0] & 0xFE) == 0xFC {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "unique local IPv6 fc00::/7")
        }
        // fe80::/10 Link-Local
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "link-local IPv6 fe80::/10")
        }
        // ff00::/8 Multicast
        if bytes[0] == 0xFF {
            throw WebURLValidationError.blockedPrivateNetwork(host: host, reason: "multicast IPv6 ff00::/8")
        }
    }
}
