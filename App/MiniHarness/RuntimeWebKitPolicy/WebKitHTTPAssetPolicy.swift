import Foundation

/// Pure, protocol-agnostic HTTP & WebSocket security policy helpers for loopback WebKit runtimes.
///
/// Contains zero protocol transport state or runtime-specific routes:
/// - Constant-time capability token comparison
/// - Strict `Host` and `Origin` header validation
/// - Cross-origin isolation (COOP/COEP/CORP) + CSP (`wasm-unsafe-eval`, `worker-src 'self'`) headers
/// - Single-range HTTP `Range` parsing
enum WebKitHTTPAssetPolicy {
    static let defaultCSP =
        "default-src 'self'; script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval'; worker-src 'self'; connect-src 'self' ws://127.0.0.1:*"

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for idx in 0..<a.count {
            diff |= a[idx] ^ b[idx]
        }
        return diff == 0
    }

    static func validateLoopbackHost(_ hostHeader: String?, expectedPort: UInt16) -> Bool {
        guard let hostHeader else { return false }
        return constantTimeEquals(hostHeader, "127.0.0.1:\(expectedPort)")
    }

    static func validateOrigin(_ originHeader: String?, expectedOrigin: String) -> Bool {
        guard let originHeader else { return false }
        return constantTimeEquals(originHeader, expectedOrigin)
    }

    /// Parses `/<capabilityToken>/<route>` from a request target while rejecting encoded/raw traversal,
    /// backslashes, NUL bytes, and ambiguous double-encoded segments.
    static func extractCapabilityRoute(rawTarget: String, expectedToken: String) -> String? {
        let pathOnly = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? rawTarget
        guard pathOnly.hasPrefix("/"),
              !pathOnly.contains("\\"),
              !pathOnly.utf8.contains(0) else {
            return nil
        }
        guard let decoded = pathOnly.removingPercentEncoding,
              decoded.hasPrefix("/"),
              !decoded.contains("\\"),
              !decoded.utf8.contains(0),
              !decoded.contains("%") else {
            return nil
        }
        let segments = decoded.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard let firstSeg = segments.first, !firstSeg.isEmpty else {
            return nil
        }
        guard constantTimeEquals(String(firstSeg), expectedToken) else {
            return nil
        }
        let routeSegments = Array(segments.dropFirst())
        guard !routeSegments.isEmpty else { return nil }
        for seg in routeSegments {
            if seg.isEmpty || seg == "." || seg == ".." {
                return nil
            }
        }
        return routeSegments.map(String.init).joined(separator: "/")
    }

    /// Parses a single HTTP `Range: bytes=start-end` header against `totalSize`.
    static func parseByteRange(_ header: String, totalSize: Int64) -> (Int64, Int64)? {
        guard totalSize > 0 else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst("bytes=".count))
        guard !spec.contains(",") else { return nil }
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        let startStr = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let endStr = String(parts[1]).trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            guard let suffix = Int64(endStr), suffix > 0 else { return nil }
            let start = max(0, totalSize - suffix)
            return (start, totalSize - 1)
        }

        guard let start = Int64(startStr), start >= 0, start < totalSize else { return nil }
        let end: Int64
        if endStr.isEmpty {
            end = totalSize - 1
        } else {
            guard let parsedEnd = Int64(endStr), parsedEnd >= start else { return nil }
            end = min(parsedEnd, totalSize - 1)
        }
        return (start, end)
    }

    /// Standard cross-origin isolated HTTP/1.1 response header lines for WebKit Wasm/SAB runtimes.
    static func responseHeaderLines(
        status: String,
        contentType: String,
        contentLength: Int,
        contentEncoding: String? = nil,
        csp: String = defaultCSP,
        extraHeaders: [String] = []
    ) -> [String] {
        var lines: [String] = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(contentLength)",
            "Cross-Origin-Opener-Policy: same-origin",
            "Cross-Origin-Embedder-Policy: require-corp",
            "Cross-Origin-Resource-Policy: same-origin",
            "Referrer-Policy: no-referrer",
            "Cache-Control: no-store",
            "Content-Security-Policy: \(csp)",
            "Connection: close",
        ]
        if let contentEncoding {
            lines.append("Content-Encoding: \(contentEncoding)")
        }
        lines.append(contentsOf: extraHeaders)
        lines.append("")
        lines.append("")
        return lines
    }
}
