import Foundation

/// Single shared classifier mapping HTTP responses, SSE error events, `URLError` transport failures,
/// and credential lookups into structured `TransientInfraError` / `FatalTurnError` values across
/// all built-in LLM providers (`AnthropicProvider`, `OpenAICompatibleProvider`,
/// `OpenAIResponsesProvider`, `GeminiProvider`).
public enum LLMErrorClassifier {
    // MARK: - Shared Credential Resolution

    public static func resolveAPIKey(
        secretKey: String,
        vault: any SecretVault,
        redactor: Redactor?
    ) async throws -> String {
        let value: String?
        do {
            value = try await vault.secret(forKey: secretKey)
        } catch {
            throw FatalTurnError(
                category: .authentication,
                code: "secret_vault_error",
                message: "Failed to load API key '\(secretKey)' from SecretVault: \(error.localizedDescription)"
            )
        }
        guard let apiKey = value?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            throw FatalTurnError(
                category: .authentication,
                code: "missing_api_key",
                message: "API key secret '\(secretKey)' is not configured in SecretVault."
            )
        }
        redactor?.registerSecret(apiKey)
        return apiKey
    }

    // MARK: - Transport Error Classification

    public static func classifyTransportError(_ error: Error) -> Error {
        if error is CancellationError {
            return error
        }
        if error is TransientInfraError || error is FatalTurnError {
            return error
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return CancellationError()

            case .notConnectedToInternet,
                 .internationalRoamingOff,
                 .dataNotAllowed:
                return FatalTurnError(
                    category: .networkOffline,
                    code: "network_\(urlError.code.rawValue)",
                    message: urlError.localizedDescription
                )

            case .cannotFindHost,
                 .dnsLookupFailed,
                 .secureConnectionFailed,
                 .serverCertificateHasBadDate,
                 .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid,
                 .clientCertificateRejected,
                 .clientCertificateRequired,
                 .badURL,
                 .unsupportedURL:
                return FatalTurnError(
                    category: .dnsOrTLS,
                    code: "network_\(urlError.code.rawValue)",
                    message: urlError.localizedDescription
                )

            case .timedOut:
                return TransientInfraError(
                    category: .timeout,
                    code: "network_\(urlError.code.rawValue)",
                    message: urlError.localizedDescription
                )

            case .networkConnectionLost,
                 .cannotConnectToHost,
                 .resourceUnavailable:
                return TransientInfraError(
                    category: .connectionLost,
                    code: "network_\(urlError.code.rawValue)",
                    message: urlError.localizedDescription
                )

            default:
                return FatalTurnError(
                    category: .unknown,
                    code: "http_transport_error",
                    message: urlError.localizedDescription
                )
            }
        }
        return TransientInfraError(
            category: .connectionLost,
            code: "http_transport_error",
            message: error.localizedDescription
        )
    }

    // MARK: - HTTP Status + Wire Body Classification

    public static func classifyHTTPError(
        protocolKind: LLMProtocolKind,
        statusCode: Int,
        body: String,
        retryAfter: Duration?
    ) -> Error {
        let extracted = extractErrorDetails(from: body)
        let detail = extracted.message
        let combinedCodes = [extracted.type, extracted.code]
            .compactMap { $0?.lowercased() }
        let lowerMessage = detail.lowercased()

        switch statusCode {
        case 401, 403:
            return FatalTurnError(
                category: .authentication,
                code: "invalid_credentials",
                message: detail,
                httpStatusCode: statusCode
            )

        case 402:
            return FatalTurnError(
                category: .quotaExhausted,
                code: extracted.code ?? "insufficient_quota",
                message: detail,
                httpStatusCode: statusCode
            )

        case 404:
            return FatalTurnError(
                category: .modelNotFound,
                code: extracted.code ?? "model_not_found",
                message: detail,
                httpStatusCode: statusCode
            )

        case 413:
            return FatalTurnError(
                category: .contextOverflow,
                code: "context_length_exceeded",
                message: detail,
                httpStatusCode: statusCode
            )

        case 408, 504:
            return TransientInfraError(
                category: .timeout,
                code: "http_\(statusCode)",
                message: detail,
                httpStatusCode: statusCode,
                suggestedDelay: retryAfter
            )

        case 429:
            if isQuotaOrBillingExhausted(codes: combinedCodes, lowerMessage: lowerMessage) {
                return FatalTurnError(
                    category: .quotaExhausted,
                    code: extracted.code ?? "insufficient_quota",
                    message: detail,
                    httpStatusCode: statusCode
                )
            }
            return TransientInfraError(
                category: .rateLimited,
                code: "http_429",
                message: detail,
                httpStatusCode: statusCode,
                suggestedDelay: retryAfter
            )

        case 500...599:
            return TransientInfraError(
                category: .upstreamServer,
                code: "http_\(statusCode)",
                message: detail,
                httpStatusCode: statusCode,
                suggestedDelay: retryAfter
            )

        default:
            if isQuotaOrBillingExhausted(codes: combinedCodes, lowerMessage: lowerMessage) {
                return FatalTurnError(
                    category: .quotaExhausted,
                    code: extracted.code ?? "insufficient_quota",
                    message: detail,
                    httpStatusCode: statusCode
                )
            }
            if isContextOverflow(codes: combinedCodes, lowerMessage: lowerMessage) {
                return FatalTurnError(
                    category: .contextOverflow,
                    code: "context_length_exceeded",
                    message: detail,
                    httpStatusCode: statusCode
                )
            }
            if isModelNotFound(codes: combinedCodes, lowerMessage: lowerMessage) {
                return FatalTurnError(
                    category: .modelNotFound,
                    code: extracted.code ?? "model_not_found",
                    message: detail,
                    httpStatusCode: statusCode
                )
            }
            if isContentFiltered(codes: combinedCodes, lowerMessage: lowerMessage) {
                return FatalTurnError(
                    category: .contentFiltered,
                    code: extracted.code ?? "content_filtered",
                    message: detail,
                    httpStatusCode: statusCode
                )
            }
            let effectiveCode = extracted.code ?? extracted.type ?? "http_\(statusCode)"
            return FatalTurnError(
                category: .invalidRequest,
                code: effectiveCode,
                message: detail,
                httpStatusCode: statusCode
            )
        }
    }

    // MARK: - SSE In-Band Error Event Classification

    public static func classifyStreamError(
        protocolKind: LLMProtocolKind,
        type: String?,
        code: String?,
        message: String?
    ) -> Error {
        let effectiveCode = code ?? type ?? "provider_stream_error"
        let effectiveMessage = (message?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? message!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "Provider stream returned an error (\(effectiveCode))."
        let combinedCodes = [type, code].compactMap { $0?.lowercased() }
        let lowerMessage = effectiveMessage.lowercased()

        if isQuotaOrBillingExhausted(codes: combinedCodes, lowerMessage: lowerMessage) {
            return FatalTurnError(
                category: .quotaExhausted,
                code: effectiveCode,
                message: effectiveMessage
            )
        }
        if combinedCodes.contains(where: {
            $0 == "rate_limit_error"
                || $0 == "rate_limit_exceeded"
                || $0 == "too_many_requests"
                || $0 == "resource_exhausted"
        }) {
            return TransientInfraError(
                category: .rateLimited,
                code: effectiveCode,
                message: effectiveMessage
            )
        }
        if combinedCodes.contains(where: {
            $0 == "overloaded_error"
                || $0 == "overloaded"
                || $0 == "server_error"
                || $0 == "api_error"
                || $0 == "unavailable"
                || $0 == "internal"
                || $0 == "deadline_exceeded"
        }) {
            return TransientInfraError(
                category: .upstreamServer,
                code: effectiveCode,
                message: effectiveMessage
            )
        }
        if isContextOverflow(codes: combinedCodes, lowerMessage: lowerMessage) {
            return FatalTurnError(
                category: .contextOverflow,
                code: "context_length_exceeded",
                message: effectiveMessage
            )
        }
        if isModelNotFound(codes: combinedCodes, lowerMessage: lowerMessage) {
            return FatalTurnError(
                category: .modelNotFound,
                code: effectiveCode,
                message: effectiveMessage
            )
        }
        if isContentFiltered(codes: combinedCodes, lowerMessage: lowerMessage) {
            return FatalTurnError(
                category: .contentFiltered,
                code: effectiveCode,
                message: effectiveMessage
            )
        }
        if combinedCodes.contains(where: {
            $0 == "authentication_error"
                || $0 == "permission_error"
                || $0 == "unauthenticated"
                || $0 == "permission_denied"
        }) {
            return FatalTurnError(
                category: .authentication,
                code: effectiveCode,
                message: effectiveMessage
            )
        }
        return FatalTurnError(
            category: .invalidRequest,
            code: effectiveCode,
            message: effectiveMessage
        )
    }

    // MARK: - Structured Error Envelope Extraction & Precision Matchers

    private struct ExtractedWireError {
        let type: String?
        let code: String?
        let message: String
    }

    private struct GenericErrorEnvelope: Decodable {
        let error: GenericErrorBody?
        let message: String?
        let detail: String?
    }

    private struct GenericErrorBody: Decodable {
        let type: String?
        let code: String?
        let status: String?
        let message: String?

        private enum CodingKeys: String, CodingKey {
            case type, code, status, message
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.type = try? container.decodeIfPresent(String.self, forKey: .type)
            self.status = try? container.decodeIfPresent(String.self, forKey: .status)
            if let strCode = try? container.decodeIfPresent(String.self, forKey: .code) {
                self.code = strCode
            } else if let intCode = try? container.decodeIfPresent(Int.self, forKey: .code) {
                self.code = String(intCode)
            } else {
                self.code = nil
            }
            self.message = try? container.decodeIfPresent(String.self, forKey: .message)
        }
    }

    private static func extractErrorDetails(from body: String) -> ExtractedWireError {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8) {
            if let parsed = try? JSONDecoder().decode(GenericErrorEnvelope.self, from: data) {
                if let extracted = extractFromEnvelope(parsed) {
                    return extracted
                }
            } else if let arrayParsed = try? JSONDecoder().decode([GenericErrorEnvelope].self, from: data),
                      let first = arrayParsed.first,
                      let extracted = extractFromEnvelope(first) {
                // Google Gemini REST streaming endpoints occasionally wrap error objects in a top-level array.
                return extracted
            }
        }
        guard !trimmed.isEmpty else {
            return ExtractedWireError(type: nil, code: nil, message: "Empty error response body.")
        }
        // If an upstream proxy returned an HTML error page (e.g. Cloudflare / Nginx 502),
        // avoid dumping raw HTML markup into the user-visible message.
        let lower = trimmed.lowercased()
        if lower.hasPrefix("<!doctype html") || lower.hasPrefix("<html") {
            if let titleRangeStart = lower.range(of: "<title>"),
               let titleRangeEnd = lower.range(of: "</title>", range: titleRangeStart.upperBound..<lower.endIndex) {
                let rawTitle = String(trimmed[titleRangeStart.upperBound..<titleRangeEnd.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawTitle.isEmpty {
                    return ExtractedWireError(type: nil, code: nil, message: rawTitle)
                }
            }
            return ExtractedWireError(type: nil, code: nil, message: "Upstream gateway returned an HTML error page.")
        }
        return ExtractedWireError(type: nil, code: nil, message: String(trimmed.prefix(400)))
    }

    private static func extractFromEnvelope(_ parsed: GenericErrorEnvelope) -> ExtractedWireError? {
        if let err = parsed.error, let msg = err.message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
            let effectiveType = err.type ?? err.status
            let effectiveCode = err.code ?? err.status
            return ExtractedWireError(type: effectiveType, code: effectiveCode, message: msg)
        }
        if let msg = parsed.message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
            return ExtractedWireError(type: nil, code: nil, message: msg)
        }
        if let detail = parsed.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            return ExtractedWireError(type: nil, code: nil, message: detail)
        }
        return nil
    }

    private static func isQuotaOrBillingExhausted(codes: [String], lowerMessage: String) -> Bool {
        let quotaCodes: Set<String> = [
            "insufficient_quota",
            "billing_hard_limit_reached",
            "credit_balance_too_low",
            "quota_exceeded",
            "billing_not_active",
            "insufficient_balance",
        ]
        if codes.contains(where: { quotaCodes.contains($0) }) {
            return true
        }
        let quotaPhrases = [
            "exceeded your current quota",
            "insufficient_quota",
            "credit balance is too low",
            "billing hard limit",
            "insufficient balance",
            "out of credits",
        ]
        return quotaPhrases.contains(where: { lowerMessage.contains($0) })
    }

    private static func isContextOverflow(codes: [String], lowerMessage: String) -> Bool {
        let overflowCodes: Set<String> = [
            "context_length_exceeded",
            "string_above_max_length",
            "max_tokens_exceeded",
            "prompt_too_long",
            "request_too_large",
        ]
        if codes.contains(where: { overflowCodes.contains($0) }) {
            return true
        }
        let overflowPhrases = [
            "prompt is too long",
            "input is too long",
            "context_length_exceeded",
            "maximum context length",
            "maximum context window",
            "exceeds the model's maximum",
            "exceeds the maximum context",
            "exceeds context window",
            "too many tokens",
            "token limit exceeded",
            "reduce the length of the messages",
            "request too large for model",
        ]
        return overflowPhrases.contains(where: { lowerMessage.contains($0) })
    }

    private static func isModelNotFound(codes: [String], lowerMessage: String) -> Bool {
        if codes.contains(where: { $0 == "model_not_found" || $0 == "not_found_error" || $0 == "not_found" }) {
            return true
        }
        let phrases = [
            "does not exist or you do not have access",
            "model_not_found",
            "model not found",
            "is not a valid model",
            "unknown model",
        ]
        return phrases.contains(where: { lowerMessage.contains($0) })
    }

    private static func isContentFiltered(codes: [String], lowerMessage: String) -> Bool {
        if codes.contains(where: { $0 == "content_filter" || $0 == "content_policy_violation" || $0 == "refusal" }) {
            return true
        }
        let phrases = [
            "content_policy_violation",
            "blocked by content filter",
            "output blocked by content filtering",
            "safety policy",
        ]
        return phrases.contains(where: { lowerMessage.contains($0) })
    }
}
