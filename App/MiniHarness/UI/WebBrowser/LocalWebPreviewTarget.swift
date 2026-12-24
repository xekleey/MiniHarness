import Foundation

// MARK: - Local Web Preview Target

/// Descriptor for local HTML/SVG preview presentations served via `LocalWebPreviewServer`.
enum LocalWebPreviewTarget: Identifiable, Equatable, Sendable {
    enum InlineKind: String, Equatable, Sendable {
        case html
        case svg

        var displayTitle: String {
            switch self {
            case .html: return String(localized: "HTML Preview")
            case .svg: return String(localized: "SVG Preview")
            }
        }
    }

    case localFile(fileURL: URL, rootDirectory: URL, title: String)
    case inlineDocument(id: String, kind: InlineKind, source: String, workspaceRoot: URL?)

    var id: String {
        switch self {
        case .localFile(let fileURL, _, _):
            return "file:\(fileURL.standardizedFileURL.path)"
        case .inlineDocument(let id, _, _, _):
            return "inline:\(id)"
        }
    }

    var displayTitle: String {
        switch self {
        case .localFile(_, _, let title):
            return title
        case .inlineDocument(_, let kind, _, _):
            return kind.displayTitle
        }
    }

    var exportURL: URL? {
        switch self {
        case .localFile(let fileURL, _, _):
            return fileURL
        case .inlineDocument:
            return nil
        }
    }
}

// MARK: - Address Parser

/// Pure, deterministic URL parser used by `WebAddressLauncherSheet` before handing off to `SFSafariViewController`.
enum WebAddressParser: Sendable {
    enum Result: Equatable, Sendable {
        case url(URL)
        case invalid(String)
    }

    static func parse(_ rawInput: String) -> Result {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .invalid(String(localized: "Enter a web address."))
        }
        guard !trimmed.contains(where: \.isWhitespace) else {
            return .invalid(String(localized: "URL cannot contain spaces."))
        }

        // 1. Explicit scheme with authority separator (`scheme://...`).
        if let schemeRange = trimmed.range(of: "://") {
            let scheme = String(trimmed[..<schemeRange.lowerBound]).lowercased()
            guard scheme == "http" || scheme == "https" else {
                return .invalid(String(localized: "Unsupported URL scheme: \(scheme)"))
            }
            return validateHTTPURL(trimmed)
        }

        // 2. Reject explicit non-HTTP schemes like `file:/etc/passwd`, `javascript:alert(1)`, `tel:123`
        //    while allowing `host:port` patterns like `localhost:3000`, `127.0.0.1:8080`, or `[::1]:8080`.
        if !trimmed.hasPrefix("["), let colonIdx = trimmed.firstIndex(of: ":") {
            let prefix = String(trimmed[..<colonIdx])
            let suffix = String(trimmed[trimmed.index(after: colonIdx)...])
            let looksLikePortSuffix = Self.startsWithPortNumber(suffix)
            let looksLikeHost = prefix.lowercased() == "localhost"
                || prefix.contains(".")
                || Self.isIPv4Address(prefix)
            if !looksLikePortSuffix && !looksLikeHost && Self.isValidSchemeName(prefix) {
                return .invalid(String(localized: "Unsupported URL scheme: \(prefix.lowercased())"))
            }
        }

        // 3. Infer `http://` for local / loopback / LAN addresses and `https://` for public domains.
        let inferredScheme = Self.shouldDefaultToHTTP(trimmed) ? "http" : "https"
        let candidate = "\(inferredScheme)://\(trimmed)"
        return validateHTTPURL(candidate, requireDomainOrLocalHost: true)
    }

    private static func validateHTTPURL(
        _ candidate: String,
        requireDomainOrLocalHost: Bool = false
    ) -> Result {
        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            return .invalid(String(localized: "Invalid web address."))
        }

        if requireDomainOrLocalHost {
            let lowerHost = host.lowercased()
            let isLocal = lowerHost == "localhost"
                || lowerHost == "::1"
                || lowerHost.hasSuffix(".local")
                || isIPv4Address(lowerHost)
            let hasDomainDot = lowerHost.contains(".") && !lowerHost.hasPrefix(".") && !lowerHost.hasSuffix(".")
            guard isLocal || hasDomainDot else {
                return .invalid(String(localized: "Enter a valid domain or address."))
            }
        }

        return .url(url)
    }

    private static func shouldDefaultToHTTP(_ input: String) -> Bool {
        let lower = input.lowercased()
        if lower == "localhost"
            || lower.hasPrefix("localhost:")
            || lower.hasPrefix("localhost/")
            || lower.hasPrefix("[::1]")
            || lower.hasPrefix("127.")
            || lower.hasPrefix("10.")
            || lower.hasPrefix("192.168.") {
            return true
        }
        let hostPart = extractHostToken(from: lower)
        if hostPart.hasSuffix(".local") || isIPv4Address(hostPart) {
            return true
        }
        return false
    }

    private static func extractHostToken(from input: String) -> String {
        let beforePath = input.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? input
        let beforeQuery = beforePath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? beforePath
        if beforeQuery.hasPrefix("["), let close = beforeQuery.firstIndex(of: "]") {
            return String(beforeQuery[beforeQuery.index(after: beforeQuery.startIndex)..<close])
        }
        return beforeQuery.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? beforeQuery
    }

    private static func startsWithPortNumber(_ suffix: String) -> Bool {
        guard !suffix.isEmpty else { return false }
        var digits = ""
        for ch in suffix {
            if ch.isNumber {
                digits.append(ch)
            } else if ch == "/" || ch == "?" || ch == "#" {
                break
            } else {
                return false
            }
        }
        guard let port = Int(digits), (1...65535).contains(port) else { return false }
        return true
    }

    private static func isValidSchemeName(_ s: String) -> Bool {
        guard let first = s.first, first.isLetter else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }
    }

    private static func isIPv4Address(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let val = Int(part) else { return false }
            return (0...255).contains(val)
        }
    }
}
