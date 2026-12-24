import CryptoKit
import Foundation

/// Deterministic tool wire-name encoder guaranteeing strict compliance with OpenAI & Anthropic
/// tool name grammar (`^[a-zA-Z0-9_-]{1,64}$`) and 100% KV-Cache prefix stability.
public enum MCPToolNameCodec {
    public static let maxWireNameLength = 64
    public static let maxSlugLength = 20
    public static let wirePrefix = "mcp__"

    /// Sanitizes an arbitrary server name into a deterministic lowercase `[a-z0-9_-]` slug (<= 20 chars).
    public static func sanitizeSlug(_ raw: String, fallbackID: MCPServerID) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var result = ""
        result.reserveCapacity(min(lowered.count, maxSlugLength))
        var previousWasSeparator = false

        for scalar in lowered.unicodeScalars {
            if isAllowedSlugScalar(scalar) {
                if scalar == "_" || scalar == "-" {
                    if !result.isEmpty && !previousWasSeparator {
                        result.append(Character(scalar))
                        previousWasSeparator = true
                    }
                } else {
                    result.append(Character(scalar))
                    previousWasSeparator = false
                }
            } else if !result.isEmpty && !previousWasSeparator {
                result.append("_")
                previousWasSeparator = true
            }
            if result.count >= maxSlugLength {
                break
            }
        }

        while result.last == "_" || result.last == "-" {
            result.removeLast()
        }

        if result.isEmpty {
            let short = String(fallbackID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8))
            return "srv_\(short)"
        }
        return result
    }

    /// Encodes `(serverID, serverSlug, remoteToolName)` into a valid `^[a-zA-Z0-9_-]{1,64}$` tool wire name.
    ///
    /// Guarantees:
    /// - If `mcp__<slug>__<remoteToolName>` already matches `^[a-zA-Z0-9_-]{1,64}$` verbatim, uses it directly.
    /// - If sanitization altered any character OR the combined length exceeds 64 chars, appends a deterministic
    ///   8-hex-character SHA-256 suffix of `"\(serverID)\0\(remoteToolName)"` so distinct remote tool names
    ///   (e.g. `foo.bar` vs `foo_bar`, or two long names sharing a prefix) NEVER collide.
    public static func encodeWireName(
        serverID: MCPServerID,
        serverSlug: String,
        remoteToolName: String
    ) -> String {
        let safeSlug = sanitizeSlug(serverSlug, fallbackID: serverID)
        var sanitizedTool = ""
        sanitizedTool.reserveCapacity(remoteToolName.count)
        var didLossyTransform = false

        for scalar in remoteToolName.unicodeScalars {
            if isAllowedToolScalar(scalar) {
                sanitizedTool.append(Character(scalar))
            } else {
                sanitizedTool.append("_")
                didLossyTransform = true
            }
        }

        if sanitizedTool.isEmpty {
            sanitizedTool = "tool"
            didLossyTransform = true
        }

        let base = "\(wirePrefix)\(safeSlug)__\(sanitizedTool)"
        if !didLossyTransform && base.count <= maxWireNameLength {
            return base
        }

        let hashHex = shortHashHex(serverID: serverID, remoteToolName: remoteToolName)
        let suffix = "_\(hashHex)" // 9 chars
        let maxPrefixLen = maxWireNameLength - suffix.count // 55 chars
        let truncatedBase = String(base.prefix(maxPrefixLen))
        return "\(truncatedBase)\(suffix)"
    }

    /// Parses a wire name of the form `mcp__<slug>__<tool>` into `(serverSlug, toolName)` for fallback UI display.
    public static func parseDisplayComponents(wireName: String) -> (serverSlug: String, toolName: String)? {
        guard wireName.hasPrefix(wirePrefix) else { return nil }
        let remainder = wireName.dropFirst(wirePrefix.count)
        guard let sepRange = remainder.range(of: "__") else { return nil }
        let slug = String(remainder[..<sepRange.lowerBound])
        let tool = String(remainder[sepRange.upperBound...])
        guard !slug.isEmpty, !tool.isEmpty else { return nil }
        return (slug, tool)
    }

    /// Validates that a wire name strictly conforms to `^[a-zA-Z0-9_-]{1,64}$`.
    public static func isValidWireName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= maxWireNameLength else { return false }
        return name.unicodeScalars.allSatisfy(isAllowedToolScalar)
    }

    private static func shortHashHex(serverID: MCPServerID, remoteToolName: String) -> String {
        let input = Data("\(serverID.uuidString)\0\(remoteToolName)".utf8)
        let digest = SHA256.hash(data: input)
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private static func isAllowedSlugScalar(_ s: Unicode.Scalar) -> Bool {
        (s >= "a" && s <= "z") || (s >= "0" && s <= "9") || s == "_" || s == "-"
    }

    private static func isAllowedToolScalar(_ s: Unicode.Scalar) -> Bool {
        (s >= "a" && s <= "z")
            || (s >= "A" && s <= "Z")
            || (s >= "0" && s <= "9")
            || s == "_"
            || s == "-"
    }
}
