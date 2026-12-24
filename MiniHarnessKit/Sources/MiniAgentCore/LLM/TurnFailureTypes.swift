import Foundation

// MARK: - Canonical Turn Failure Taxonomy

/// Structured, domain-level classification for every turn-terminating failure across
/// LLM providers, HTTP transport, tool orchestration, and external ACP drivers.
///
/// Serves as the single source of truth for:
/// - Automatic retry eligibility (`isAutoRetryable`)
/// - Context overflow emergency recovery (`== .contextOverflow`)
/// - User-facing localized presentation and recovery actions (`defaultRecoveryAction`)
public enum TurnFailureCategory: String, Sendable, Codable, Hashable, CaseIterable {
    /// Missing/invalid API key, HTTP 401/403, or SecretVault credential failure.
    case authentication
    /// Billing/credit exhausted (HTTP 402 or HTTP 429 with `insufficient_quota` / billing code).
    case quotaExhausted
    /// Temporary rate limit (HTTP 429 without quota exhaustion, or provider rate-limit stream event).
    case rateLimited
    /// Prompt/history exceeded the model's context window (HTTP 413 or structured overflow error).
    case contextOverflow
    /// Requested model ID or endpoint route does not exist (HTTP 404 or `model_not_found`).
    case modelNotFound
    /// Non-overflow client request rejection (HTTP 400/422: unsupported parameter, schema, vision/PDF).
    case invalidRequest
    /// Model refused or safety-filtered the response (`refusal` / `content_filter`).
    case contentFiltered
    /// Local device is offline (`notConnectedToInternet`, `dataNotAllowed`, `internationalRoamingOff`).
    case networkOffline
    /// Hostname unreachable, DNS lookup failure, invalid URL, or TLS certificate validation failure.
    case dnsOrTLS
    /// Request or upstream gateway timed out (`URLError.timedOut`, HTTP 408/504, ACP timeout).
    case timeout
    /// Mid-flight TCP/connection drop or unable to reach host temporarily.
    case connectionLost
    /// Upstream provider server error or overload (HTTP 500/502/503/529, `overloaded_error`, `api_error`).
    case upstreamServer
    /// SSE stream closed cleanly/abruptly without terminal completion or with truncated tool metadata.
    case streamInterrupted
    /// Non-HTTP response, invalid UTF-8, malformed SSE framing, or incompatible JSON schema.
    case protocolMismatch
    /// Tool loop detector tripped its global circuit breaker.
    case loopCircuitBreaker
    /// Configured `maxStepsPerTurn` / `maxToolSteps` budget exhausted without convergence.
    case maxStepsExceeded
    /// External ACP subprocess crash, stdio closure, or remote session load error.
    case acpSessionError
    /// Fallback for unclassified or legacy persisted failures.
    case unknown

    /// Strictly true only for transient infrastructure failures that are safe to auto-retry.
    public var isAutoRetryable: Bool {
        switch self {
        case .rateLimited, .timeout, .connectionLost, .upstreamServer, .streamInterrupted:
            return true
        case .authentication,
             .quotaExhausted,
             .contextOverflow,
             .modelNotFound,
             .invalidRequest,
             .contentFiltered,
             .networkOffline,
             .dnsOrTLS,
             .protocolMismatch,
             .loopCircuitBreaker,
             .maxStepsExceeded,
             .acpSessionError,
             .unknown:
            return false
        }
    }

    /// Canonical default recovery action suggested for this failure category.
    public var defaultRecoveryAction: TurnRecoveryAction {
        switch self {
        case .authentication, .quotaExhausted:
            return .openProviderSettings
        case .modelNotFound:
            return .switchModel
        case .contextOverflow:
            return .compactAndRetry
        case .streamInterrupted:
            return .continueGeneration
        case .acpSessionError:
            return .resetACPSession
        case .rateLimited,
             .invalidRequest,
             .contentFiltered,
             .networkOffline,
             .dnsOrTLS,
             .timeout,
             .connectionLost,
             .upstreamServer,
             .protocolMismatch,
             .loopCircuitBreaker,
             .maxStepsExceeded,
             .unknown:
            return .retry
        }
    }

    /// Infers a structured category for legacy persisted `TurnFailedEvent` records created before `category` existed.
    public static func inferred(fromCode code: String, domain: ErrorDomain) -> TurnFailureCategory {
        let lower = code.lowercased()
        switch lower {
        case "invalid_credentials", "missing_api_key", "secret_vault_error", "http_401", "http_403":
            return .authentication
        case "insufficient_quota", "quota_exceeded", "http_402":
            return .quotaExhausted
        case "rate_limit_error", "rate_limit_exceeded", "http_429":
            return .rateLimited
        case "context_length_exceeded", "http_413":
            return .contextOverflow
        case "model_not_found", "not_found_error", "http_404":
            return .modelNotFound
        case "assistant_finish_error", "content_filtered", "content_filter", "refusal":
            return .contentFiltered
        case "network_offline", "network_-1009", "network_-1018", "network_-1020":
            return .networkOffline
        case "dns_or_tls", "network_-1003", "network_-1006", "network_-1200":
            return .dnsOrTLS
        case "acp_timeout", "http_408", "http_504", "network_-1001":
            return .timeout
        case "empty_http_response", "network_-1004", "network_-1005", "runtime_connection_lost", "runtime_not_ready":
            return .connectionLost
        case "overloaded_error", "overloaded", "server_error", "api_error", "http_500", "http_502", "http_503", "http_529":
            return .upstreamServer
        case "sse_stream_truncated", "missing_finish_reason", "incomplete_tool_call_stream":
            return .streamInterrupted
        case "sse_parse_error", "sse_json_decode_failed", "sse_invalid_utf8", "invalid_http_response":
            return .protocolMismatch
        case "loop_circuit_breaker":
            return .loopCircuitBreaker
        case "max_steps_exceeded":
            return .maxStepsExceeded
        case "acp_session_load_failed", "acp_error", "acp_runtime_error":
            return .acpSessionError
        default:
            if lower.hasPrefix("http_5") {
                return .upstreamServer
            }
            if lower.hasPrefix("http_4") {
                return .invalidRequest
            }
            return domain == .transientInfra ? .upstreamServer : .unknown
        }
    }
}

/// First-class recovery action presented on terminal turn status notices.
public enum TurnRecoveryAction: String, Sendable, Codable, Hashable {
    case retry
    case continueGeneration
    case openProviderSettings
    case switchModel
    case compactAndRetry
    case resetACPSession
}

/// Structural frontier-recovery mode when clearing a terminal `.turnFailed` / `.turnCancelled` leaf.
public enum TurnRecoveryPruneMode: Sendable, Equatable, Hashable {
    /// Prune strictly the terminal status leaf so execution resumes from its direct parent
    /// (e.g. `.userTurn`, `.toolResultBatch`, `.compactionEpoch`, or partial `.assistantTurn`).
    case terminalStatusOnly
    /// Prune the terminal status leaf AND, when its direct parent is a single-child incomplete
    /// text-only assistant leaf (`toolCalls.isEmpty && (finishReason == .error || .cancelled)`),
    /// prune that aborted assistant leaf as well so the failed LLM step re-executes cleanly
    /// from the preceding healthy frontier without discarding completed tool steps.
    case terminalStatusAndIncompleteAssistant
}

/// Live automatic retry backoff status broadcast to UI and Live Activity while `LLMRetryingProvider` waits.
public struct RetryStatus: Sendable, Codable, Equatable, Hashable {
    /// 1-based attempt number that is about to run next (e.g. `2` means retry #1 of `maxAttempts`).
    public let attempt: Int
    public let maxAttempts: Int
    public let delayMilliseconds: Int64
    public let category: TurnFailureCategory
    public let reason: String

    public init(
        attempt: Int,
        maxAttempts: Int,
        delayMilliseconds: Int64,
        category: TurnFailureCategory,
        reason: String
    ) {
        self.attempt = max(1, attempt)
        self.maxAttempts = max(self.attempt, maxAttempts)
        self.delayMilliseconds = max(0, delayMilliseconds)
        self.category = category
        self.reason = reason
    }
}
