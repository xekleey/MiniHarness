import Foundation
import MiniAgentCore

/// Pure presentation descriptor translating structured `TurnStatusNoticeKind` + capabilities
/// into calm, user-facing copy, expandable technical diagnostics, and context-aware recovery actions.
struct TurnNoticePresentation: Equatable, Sendable {
    enum Style: Equatable, Sendable {
        case error
        case cancelled
        case info
    }

    let style: Style
    let iconName: String
    let title: String
    let summary: String
    let diagnosticDetail: String?
    let primaryAction: TurnRecoveryAction?
    let secondaryAction: TurnRecoveryAction?

    static func build(
        kind: TurnStatusNoticeKind,
        isLatestOnActivePath: Bool,
        hasPartialAssistantOutput: Bool,
        isInteractive: Bool,
        supportsCompaction: Bool,
        supportsLocalLLMConfig: Bool
    ) -> TurnNoticePresentation {
        let allowActions = isLatestOnActivePath && isInteractive

        switch kind {
        case .workspaceChanged(let newDirectory):
            return TurnNoticePresentation(
                style: .info,
                iconName: "folder",
                title: String(localized: "Workspace Changed"),
                summary: newDirectory,
                diagnosticDetail: nil,
                primaryAction: nil,
                secondaryAction: nil
            )

        case .cancelled(let cancelled):
            let primary: TurnRecoveryAction?
            let secondary: TurnRecoveryAction?
            if allowActions {
                if cancelled.remotePromptDispatched == true {
                    // Remote ACP session already ingested the user prompt: continue without duplicating it.
                    primary = .continueGeneration
                    secondary = nil
                } else if hasPartialAssistantOutput {
                    primary = .continueGeneration
                    secondary = .retry
                } else {
                    primary = .retry
                    secondary = nil
                }
            } else {
                primary = nil
                secondary = nil
            }
            return TurnNoticePresentation(
                style: .cancelled,
                iconName: "stop.circle",
                title: String(localized: "Generation stopped"),
                summary: "",
                diagnosticDetail: nil,
                primaryAction: primary,
                secondaryAction: secondary
            )

        case .failed(let failure):
            let title = localizedTitle(for: failure)
            let summary = conciseSummary(for: failure)
            let diagnostic = formatDiagnostics(for: failure)
            let (primary, secondary): (TurnRecoveryAction?, TurnRecoveryAction?) = allowActions
                ? resolveActions(
                    for: failure,
                    hasPartialAssistantOutput: hasPartialAssistantOutput,
                    supportsCompaction: supportsCompaction,
                    supportsLocalLLMConfig: supportsLocalLLMConfig
                )
                : (nil, nil)

            return TurnNoticePresentation(
                style: .error,
                iconName: iconName(for: failure.category),
                title: title,
                summary: summary,
                diagnosticDetail: diagnostic,
                primaryAction: primary,
                secondaryAction: secondary
            )
        }
    }

    // MARK: - Action Resolution

    private static func resolveActions(
        for failure: TurnFailedEvent,
        hasPartialAssistantOutput: Bool,
        supportsCompaction: Bool,
        supportsLocalLLMConfig: Bool
    ) -> (TurnRecoveryAction?, TurnRecoveryAction?) {
        // When an external ACP session already received `session/prompt`, never offer a duplicate-prompt
        // `.retry` action; offer `.continueGeneration` (plus `.resetACPSession` on session transport errors).
        if failure.remotePromptDispatched == true {
            if failure.category == .acpSessionError {
                return (.continueGeneration, .resetACPSession)
            }
            return (.continueGeneration, nil)
        }

        switch failure.category {
        case .authentication, .quotaExhausted:
            return supportsLocalLLMConfig ? (.openProviderSettings, .retry) : (.retry, nil)

        case .modelNotFound:
            return supportsLocalLLMConfig ? (.switchModel, .retry) : (.retry, nil)

        case .contextOverflow:
            if supportsCompaction {
                return (.compactAndRetry, supportsLocalLLMConfig ? .switchModel : nil)
            }
            return supportsLocalLLMConfig ? (.switchModel, .retry) : (.retry, nil)

        case .streamInterrupted:
            return hasPartialAssistantOutput ? (.continueGeneration, .retry) : (.retry, nil)

        case .acpSessionError:
            if failure.code == "acp_session_load_failed" {
                return (.resetACPSession, .retry)
            }
            return (.retry, nil)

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
            return (.retry, nil)
        }
    }

    // MARK: - Localized Titles, Icons & Summaries

    private static func iconName(for category: TurnFailureCategory) -> String {
        switch category {
        case .networkOffline, .connectionLost:
            return "wifi.exclamationmark"
        case .authentication, .quotaExhausted:
            return "key.slash"
        case .rateLimited, .timeout:
            return "clock.badge.exclamationmark"
        case .contextOverflow:
            return "arrow.up.left.and.arrow.down.right"
        case .contentFiltered:
            return "hand.raised.circle"
        default:
            return "exclamationmark.circle.fill"
        }
    }

    private static func localizedTitle(for failure: TurnFailedEvent) -> String {
        switch failure.category {
        case .authentication:
            return String(localized: "Authentication Failed")
        case .quotaExhausted:
            return String(localized: "Quota or Balance Exhausted")
        case .rateLimited:
            return String(localized: "Rate Limit Reached")
        case .contextOverflow:
            return String(localized: "Context Length Exceeded")
        case .modelNotFound:
            return String(localized: "Model Unavailable")
        case .invalidRequest:
            return String(localized: "Request Rejected")
        case .contentFiltered:
            return String(localized: "Response Filtered")
        case .networkOffline:
            return String(localized: "No Internet Connection")
        case .dnsOrTLS:
            return String(localized: "Endpoint Connection Error")
        case .timeout:
            return String(localized: "Request Timed Out")
        case .connectionLost:
            return String(localized: "Connection Lost")
        case .upstreamServer:
            if let status = failure.httpStatusCode {
                return String(localized: "Upstream Server Error (HTTP \(status))")
            }
            return String(localized: "Upstream Server Error")
        case .streamInterrupted:
            return String(localized: "Response Stream Interrupted")
        case .protocolMismatch:
            return String(localized: "Incompatible Provider Response")
        case .loopCircuitBreaker:
            return String(localized: "Repeated Tool Loop Stopped")
        case .maxStepsExceeded:
            return String(localized: "Step Limit Reached")
        case .acpSessionError:
            return String(localized: "External Agent Session Error")
        case .unknown:
            return String(localized: "Request Failed")
        }
    }

    private static func conciseSummary(for failure: TurnFailedEvent) -> String {
        let cleaned = failure.message
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            return cleaned.count > 180 ? String(cleaned.prefix(180)) + "…" : cleaned
        }
        switch failure.category {
        case .networkOffline:
            return String(localized: "Check your network connection and try again.")
        case .authentication:
            return String(localized: "Verify your API key and provider permissions.")
        case .rateLimited:
            return String(localized: "Too many requests. Wait briefly and retry.")
        case .contextOverflow:
            return String(localized: "This conversation exceeded the model's context window.")
        default:
            return String(localized: "An unexpected error occurred while contacting the model.")
        }
    }

    private static func formatDiagnostics(for failure: TurnFailedEvent) -> String {
        var lines: [String] = []
        lines.append("Category: \(failure.category.rawValue)")
        if let status = failure.httpStatusCode {
            lines.append("HTTP Status: \(status)")
        }
        lines.append("Code: \(failure.code)")
        lines.append("Domain: \(failure.domain.rawValue)")
        if !failure.message.isEmpty {
            lines.append("Detail: \(failure.message)")
        }
        return lines.joined(separator: "\n")
    }
}

extension TurnRecoveryAction {
    var localizedLabel: String {
        switch self {
        case .retry:
            return String(localized: "Retry")
        case .continueGeneration:
            return String(localized: "Continue")
        case .openProviderSettings:
            return String(localized: "Providers")
        case .switchModel:
            return String(localized: "Switch Model")
        case .compactAndRetry:
            return String(localized: "Compact & Retry")
        case .resetACPSession:
            return String(localized: "Reset Session")
        }
    }
}

extension RetryStatus {
    func localizedStatusLine(remainingSeconds: Int) -> String {
        let cause: String
        switch category {
        case .rateLimited:
            cause = String(localized: "Rate limited")
        case .timeout:
            cause = String(localized: "Request timed out")
        case .connectionLost:
            cause = String(localized: "Connection dropped")
        case .upstreamServer:
            cause = String(localized: "Server busy")
        case .streamInterrupted:
            cause = String(localized: "Stream interrupted")
        default:
            cause = String(localized: "Temporary error")
        }
        if remainingSeconds > 0 {
            return String(localized: "\(cause) · retrying in \(remainingSeconds)s (\(attempt)/\(maxAttempts))…")
        }
        return String(localized: "\(cause) · retrying (\(attempt)/\(maxAttempts))…")
    }
}
