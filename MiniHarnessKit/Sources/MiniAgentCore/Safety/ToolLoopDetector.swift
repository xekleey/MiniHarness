import CryptoKit
import Foundation
import MiniRuntimeSPI

// MARK: - Loop Detection Models & Configuration

public struct ToolInvocationSignature: Sendable, Codable, Equatable, Hashable {
    public let toolName: String
    public let normalizedArgsHash: String

    public init(toolName: String, normalizedArgsHash: String) {
        self.toolName = toolName
        self.normalizedArgsHash = normalizedArgsHash
    }
}

public enum LoopGuardVerdict: Sendable, Equatable {
    case allow
    case warning(message: String, repetitionCount: Int)
    case critical(message: String, frozenSignature: ToolInvocationSignature)
    case circuitBreaker(message: String)
}

public struct ToolLoopDetectorConfiguration: Sendable, Equatable {
    public let windowSize: Int
    /// Identical `(toolName, normalizedArgsHash)` count in window that triggers `.warning`.
    public let repeatWarningThreshold: Int
    /// Identical `(toolName, normalizedArgsHash)` count in window that triggers `.critical` (freezes signature).
    public let repeatCriticalThreshold: Int
    /// Identical `(toolName, normalizedArgsHash)` count (or repeated calls to frozen signatures) that triggers `.circuitBreaker`.
    public let repeatCircuitBreakerThreshold: Int
    /// Consecutive tool errors that trigger `.warning`.
    public let consecutiveFailureWarningThreshold: Int
    /// Consecutive tool errors that trigger `.circuitBreaker`.
    public let consecutiveFailureBreakerThreshold: Int
    /// Consecutive unknown tool calls that trigger `.circuitBreaker`.
    public let consecutiveUnknownToolBreakerThreshold: Int
    /// Number of frozen-signature violations before triggering `.circuitBreaker`.
    public let frozenSignatureViolationBreakerThreshold: Int
    /// Minimum repeated alternating pairs (e.g. A-B-A-B-A-B = 3 cycles) to trigger `.circuitBreaker`.
    public let pingPongCycleBreakerThreshold: Int

    public init(
        windowSize: Int = 20,
        repeatWarningThreshold: Int = 2,
        repeatCriticalThreshold: Int = 3,
        repeatCircuitBreakerThreshold: Int = 5,
        consecutiveFailureWarningThreshold: Int = 3,
        consecutiveFailureBreakerThreshold: Int = 6,
        consecutiveUnknownToolBreakerThreshold: Int = 3,
        frozenSignatureViolationBreakerThreshold: Int = 2,
        pingPongCycleBreakerThreshold: Int = 3
    ) {
        self.windowSize = max(4, windowSize)
        self.repeatWarningThreshold = max(2, repeatWarningThreshold)
        self.repeatCriticalThreshold = max(self.repeatWarningThreshold + 1, repeatCriticalThreshold)
        self.repeatCircuitBreakerThreshold = max(self.repeatCriticalThreshold + 1, repeatCircuitBreakerThreshold)
        self.consecutiveFailureWarningThreshold = max(2, consecutiveFailureWarningThreshold)
        self.consecutiveFailureBreakerThreshold = max(self.consecutiveFailureWarningThreshold + 1, consecutiveFailureBreakerThreshold)
        self.consecutiveUnknownToolBreakerThreshold = max(2, consecutiveUnknownToolBreakerThreshold)
        self.frozenSignatureViolationBreakerThreshold = max(1, frozenSignatureViolationBreakerThreshold)
        self.pingPongCycleBreakerThreshold = max(2, pingPongCycleBreakerThreshold)
    }

    public static let standard = ToolLoopDetectorConfiguration()
}

// MARK: - ToolLoopDetector

/// Sliding-window loop guard tracking `(toolName, normalizedArgsHash, resultHash)`,
/// consecutive failures, unknown tool calls, and ping-pong cycles with 3-tier escalation:
/// `warning` → `critical` (freezes offending signature) → `circuitBreaker` (aborts turn).
public actor ToolLoopDetector {
    private struct HistoryEntry: Sendable, Equatable {
        let signature: ToolInvocationSignature
        let resultHash: String
        let isError: Bool
        let isUnknownTool: Bool
    }

    private struct SessionTracker: Sendable {
        var window: [HistoryEntry] = []
        var frozenSignatures: Set<ToolInvocationSignature> = []
        var frozenViolationCount: Int = 0
        var consecutiveFailures: Int = 0
        var consecutiveUnknownTools: Int = 0
    }

    public let configuration: ToolLoopDetectorConfiguration
    private var sessions: [SessionID: SessionTracker] = [:]

    public init(configuration: ToolLoopDetectorConfiguration = .standard) {
        self.configuration = configuration
    }

    /// Evaluates a tool call BEFORE execution.
    /// May return `.allow`, `.warning`, `.critical` (blocking & freezing signature), or `.circuitBreaker`.
    public func evaluateBeforeCall(
        sessionID: SessionID,
        toolName: String,
        argumentsJSON: String,
        isUnknownTool: Bool = false
    ) -> LoopGuardVerdict {
        var tracker = sessions[sessionID] ?? SessionTracker()
        let signature = Self.makeSignature(toolName: toolName, argumentsJSON: argumentsJSON)

        // 1. Check consecutive unknown tool runaway.
        if isUnknownTool {
            let projectedUnknown = tracker.consecutiveUnknownTools + 1
            if projectedUnknown >= configuration.consecutiveUnknownToolBreakerThreshold {
                tracker.consecutiveUnknownTools = projectedUnknown
                sessions[sessionID] = tracker
                return .circuitBreaker(
                    message: "Circuit breaker tripped: \(projectedUnknown) consecutive unknown tool calls (latest: '\(toolName)')."
                )
            }
        }

        // 2. Check if this exact `(toolName, normalizedArgsHash)` signature was already frozen at `.critical`.
        if tracker.frozenSignatures.contains(signature) {
            tracker.frozenViolationCount += 1
            sessions[sessionID] = tracker
            if tracker.frozenViolationCount >= configuration.frozenSignatureViolationBreakerThreshold {
                return .circuitBreaker(
                    message: "Circuit breaker tripped: model repeatedly invoked frozen tool signature '\(toolName)' (\(tracker.frozenViolationCount) violation(s))."
                )
            }
            return .critical(
                message: "Tool call '\(toolName)' with identical arguments is frozen due to repetitive loop detection. Choose a different tool or change parameters.",
                frozenSignature: signature
            )
        }

        // 3. Count identical `(toolName, normalizedArgsHash)` occurrences in the sliding window.
        let matchingEntries = tracker.window.filter { $0.signature == signature }
        let projectedCount = matchingEntries.count + 1
        let hasIdenticalResults = Self.hasRepeatedResultHash(matchingEntries)

        if projectedCount >= configuration.repeatCircuitBreakerThreshold {
            tracker.frozenSignatures.insert(signature)
            sessions[sessionID] = tracker
            return .circuitBreaker(
                message: "Circuit breaker tripped: tool '\(toolName)' called \(projectedCount) times with identical normalized arguments in the last \(configuration.windowSize) calls."
            )
        }

        if projectedCount >= configuration.repeatCriticalThreshold {
            tracker.frozenSignatures.insert(signature)
            sessions[sessionID] = tracker
            let detail = hasIdenticalResults ? " producing identical results" : ""
            return .critical(
                message: "Critical loop detected: tool '\(toolName)' called \(projectedCount) times with identical arguments\(detail). This exact invocation is now frozen; try a different strategy.",
                frozenSignature: signature
            )
        }

        if projectedCount >= configuration.repeatWarningThreshold {
            sessions[sessionID] = tracker
            return .warning(
                message: "Loop warning: tool '\(toolName)' is being repeated with identical arguments (attempt #\(projectedCount)). Verify whether a different approach is needed.",
                repetitionCount: projectedCount
            )
        }

        sessions[sessionID] = tracker
        return .allow
    }

    /// Records the result of a tool invocation AFTER execution and evaluates post-call loop / failure escalation.
    public func recordAfterCall(
        sessionID: SessionID,
        toolName: String,
        argumentsJSON: String,
        output: String,
        isError: Bool,
        errorCode: String? = nil,
        isUnknownTool: Bool = false
    ) -> LoopGuardVerdict {
        var tracker = sessions[sessionID] ?? SessionTracker()
        let signature = Self.makeSignature(toolName: toolName, argumentsJSON: argumentsJSON)
        let resultHash = Self.hashResult(output: output, isError: isError, errorCode: errorCode)

        tracker.window.append(
            HistoryEntry(
                signature: signature,
                resultHash: resultHash,
                isError: isError,
                isUnknownTool: isUnknownTool
            )
        )
        if tracker.window.count > configuration.windowSize {
            tracker.window.removeFirst(tracker.window.count - configuration.windowSize)
        }

        if isError {
            tracker.consecutiveFailures += 1
        } else {
            tracker.consecutiveFailures = 0
        }

        if isUnknownTool {
            tracker.consecutiveUnknownTools += 1
        } else {
            tracker.consecutiveUnknownTools = 0
        }

        // 1. Unknown tool breaker
        if tracker.consecutiveUnknownTools >= configuration.consecutiveUnknownToolBreakerThreshold {
            sessions[sessionID] = tracker
            return .circuitBreaker(
                message: "Circuit breaker tripped: \(tracker.consecutiveUnknownTools) consecutive unknown tool calls."
            )
        }

        // 2. Consecutive failure breaker
        if tracker.consecutiveFailures >= configuration.consecutiveFailureBreakerThreshold {
            sessions[sessionID] = tracker
            return .circuitBreaker(
                message: "Circuit breaker tripped: \(tracker.consecutiveFailures) consecutive tool failures."
            )
        }

        // 3. Ping-pong cycle detection (A -> B -> A -> B -> A -> B with identical signatures & results)
        if Self.detectPingPongCycle(in: tracker.window, minCycles: configuration.pingPongCycleBreakerThreshold) {
            sessions[sessionID] = tracker
            return .circuitBreaker(
                message: "Circuit breaker tripped: repeating alternating tool call cycle detected over \(configuration.pingPongCycleBreakerThreshold) consecutive cycles."
            )
        }

        // 4. Consecutive failure warning
        if tracker.consecutiveFailures >= configuration.consecutiveFailureWarningThreshold {
            sessions[sessionID] = tracker
            return .warning(
                message: "Loop warning: \(tracker.consecutiveFailures) consecutive tool calls have failed. Reassess assumptions before retrying.",
                repetitionCount: tracker.consecutiveFailures
            )
        }

        // 5. Same signature + same result repeated across window
        let sameSignatureAndResult = tracker.window.filter {
            $0.signature == signature && $0.resultHash == resultHash
        }.count
        if sameSignatureAndResult >= configuration.repeatWarningThreshold {
            sessions[sessionID] = tracker
            return .warning(
                message: "Loop warning: tool '\(toolName)' produced the exact same result \(sameSignatureAndResult) times for identical arguments.",
                repetitionCount: sameSignatureAndResult
            )
        }

        sessions[sessionID] = tracker
        return .allow
    }

    public func frozenSignatures(for sessionID: SessionID) -> Set<ToolInvocationSignature> {
        sessions[sessionID]?.frozenSignatures ?? []
    }

    public func reset(sessionID: SessionID) {
        sessions.removeValue(forKey: sessionID)
    }

    // MARK: - Canonical Normalization & Hashing

    public static func makeSignature(toolName: String, argumentsJSON: String) -> ToolInvocationSignature {
        let canonical = canonicalizeArgumentsJSON(argumentsJSON)
        return ToolInvocationSignature(
            toolName: toolName,
            normalizedArgsHash: sha256Hex(canonical)
        )
    }

    public static func canonicalizeArgumentsJSON(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return trimmed
        }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              JSONSerialization.isValidJSONObject(object),
              let normalizedData = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let normalizedString = String(data: normalizedData, encoding: .utf8) else {
            return trimmed
        }
        return normalizedString
    }

    private static func hashResult(output: String, isError: Bool, errorCode: String?) -> String {
        let composite = "\(isError ? "ERR" : "OK")|\(errorCode ?? "")|\(output)"
        return sha256Hex(composite)
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func hasRepeatedResultHash(_ entries: [HistoryEntry]) -> Bool {
        var seen = Set<String>()
        for entry in entries {
            if !seen.insert(entry.resultHash).inserted {
                return true
            }
        }
        return false
    }

    private static func detectPingPongCycle(in window: [HistoryEntry], minCycles: Int) -> Bool {
        let requiredLength = minCycles * 2
        guard window.count >= requiredLength else { return false }
        let suffix = Array(window.suffix(requiredLength))
        let first = suffix[0]
        let second = suffix[1]
        guard first.signature != second.signature else { return false }
        for idx in 0..<requiredLength {
            let expected = (idx % 2 == 0) ? first : second
            if suffix[idx].signature != expected.signature || suffix[idx].resultHash != expected.resultHash {
                return false
            }
        }
        return true
    }
}
