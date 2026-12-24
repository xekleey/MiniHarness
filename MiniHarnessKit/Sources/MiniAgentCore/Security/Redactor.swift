import Foundation
import os

public enum RedactorError: Error, Sendable, Equatable, LocalizedError {
    case invalidPattern(name: String, pattern: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .invalidPattern(let name, let pattern, let reason):
            return "Invalid redaction regex rule '\(name)' (\(pattern)): \(reason)"
        }
    }
}

/// A compiled regular-expression redaction rule.
public struct RedactionRule: Sendable {
    public let name: String
    public let pattern: String
    public let replacementTemplate: String
    fileprivate let regex: NSRegularExpression

    public init(
        name: String,
        pattern: String,
        replacementTemplate: String,
        options: NSRegularExpression.Options = []
    ) throws {
        self.name = name
        self.pattern = pattern
        self.replacementTemplate = replacementTemplate
        do {
            self.regex = try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            throw RedactorError.invalidPattern(
                name: name,
                pattern: pattern,
                reason: error.localizedDescription
            )
        }
    }
}

/// Dual-track secret redactor (exact secret matching + precompiled token/key regex rules).
///
/// Designed for synchronous, thread-safe use across tool outputs, incremental streams,
/// `SessionStore` persistence, and crash diagnostic breadcrumbs.
public final class Redactor: Sendable {
    public static let defaultPlaceholder = "[REDACTED]"
    public static let defaultMinimumExactSecretLength = 6

    private struct State: Sendable {
        var exactSecrets: Set<String>
        var sortedExactSecrets: [String]
        var rules: [RedactionRule]
    }

    public let placeholder: String
    public let minimumExactSecretLength: Int
    private let lock: OSAllocatedUnfairLock<State>

    public init(
        exactSecrets: [String] = [],
        additionalRules: [RedactionRule] = [],
        includeDefaultRules: Bool = true,
        placeholder: String = Redactor.defaultPlaceholder,
        minimumExactSecretLength: Int = Redactor.defaultMinimumExactSecretLength
    ) throws {
        let minLen = max(1, minimumExactSecretLength)
        self.placeholder = placeholder
        self.minimumExactSecretLength = minLen

        let baseRules = includeDefaultRules ? try Self.makeDefaultRules(placeholder: placeholder) : []
        let filtered = Set(exactSecrets.filter { $0.utf8.count >= minLen })
        let sorted = Self.sortByLengthDescending(filtered)

        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                exactSecrets: filtered,
                sortedExactSecrets: sorted,
                rules: baseRules + additionalRules
            )
        )
    }

    /// Registers an exact secret value to be scrubbed from all outputs.
    /// Values shorter than `minimumExactSecretLength` bytes are ignored to avoid corrupting normal text.
    public func registerSecret(_ secret: String) {
        guard secret.utf8.count >= minimumExactSecretLength else { return }
        lock.withLock { state in
            if state.exactSecrets.insert(secret).inserted {
                state.sortedExactSecrets = Self.sortByLengthDescending(state.exactSecrets)
            }
        }
    }

    public func unregisterSecret(_ secret: String) {
        lock.withLock { state in
            if state.exactSecrets.remove(secret) != nil {
                state.sortedExactSecrets = Self.sortByLengthDescending(state.exactSecrets)
            }
        }
    }

    public func replaceSecrets(_ secrets: [String]) {
        let filtered = Set(secrets.filter { $0.utf8.count >= minimumExactSecretLength })
        let sorted = Self.sortByLengthDescending(filtered)
        lock.withLock { state in
            state.exactSecrets = filtered
            state.sortedExactSecrets = sorted
        }
    }

    /// Loads all secrets from a `SecretVault` into the exact-match set.
    public func sync(from vault: any SecretVault) async throws {
        let values = try await vault.allSecretValues()
        replaceSecrets(values)
    }

    /// Redacts sensitive exact secrets and token/key regex patterns from `text`.
    public func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }

        let (secrets, rules) = lock.withLock { state in
            (state.sortedExactSecrets, state.rules)
        }

        var result = text

        // Track 1: Exact secret match (longest-first to avoid partial substring leakage).
        for secret in secrets where result.contains(secret) {
            result = result.replacingOccurrences(of: secret, with: placeholder)
        }

        // Track 2: Precompiled regex signature rules.
        for rule in rules {
            let fullRange = NSRange(result.startIndex..<result.endIndex, in: result)
            result = rule.regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: fullRange,
                withTemplate: rule.replacementTemplate
            )
        }

        return result
    }

    /// Redacts UTF-8 text data cleanly. Non-UTF-8 binary blobs are returned untouched.
    public func redactUTF8Data(_ data: Data) -> Data {
        guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else {
            return data
        }
        let redacted = redact(text)
        return redacted == text ? data : Data(redacted.utf8)
    }

    /// Redacts all free-text fields in a `SessionEventPayload` before persistence.
    public func redact(_ payload: SessionEventPayload) -> SessionEventPayload {
        switch payload {
        case .userTurn(let e):
            return .userTurn(UserTurnEvent(
                text: redact(e.text),
                attachments: e.attachments
            ))

        case .assistantTurn(let e):
            return .assistantTurn(AssistantTurnEvent(
                text: redact(e.text),
                reasoningBlocks: e.reasoningBlocks.map { block in
                    guard block.kind == .thought else { return block }
                    let redactedText = redact(block.text)
                    let preservedToken = (redactedText == block.text) ? block.opaqueToken : nil
                    return LLMReasoningBlock(
                        origin: block.origin,
                        kind: .thought,
                        text: redactedText,
                        opaqueToken: preservedToken,
                        itemID: block.itemID
                    )
                },
                reasoningDurationMilliseconds: e.reasoningDurationMilliseconds,
                toolCalls: e.toolCalls.map {
                    ToolCallRecord(
                        callID: $0.callID,
                        toolName: $0.toolName,
                        argumentsJSON: redact($0.argumentsJSON),
                        wireMetadata: $0.wireMetadata
                    )
                },
                usage: e.usage,
                modelID: e.modelID,
                finishReason: e.finishReason
            ))

        case .toolCallBatch(let e):
            return .toolCallBatch(ToolCallBatchEvent(
                calls: e.calls.map {
                    ToolCallRecord(
                        callID: $0.callID,
                        toolName: $0.toolName,
                        argumentsJSON: redact($0.argumentsJSON),
                        wireMetadata: $0.wireMetadata
                    )
                }
            ))

        case .toolResultBatch(let e):
            return .toolResultBatch(ToolResultBatchEvent(
                results: e.results.map {
                    ToolResultRecord(
                        callID: $0.callID,
                        toolName: $0.toolName,
                        output: redact($0.output),
                        isError: $0.isError,
                        errorCode: $0.errorCode,
                        offloadedPath: $0.offloadedPath,
                        durationMilliseconds: $0.durationMilliseconds,
                        metadata: $0.metadata.map { dict in
                            dict.mapValues { redact($0) }
                        },
                        attachments: $0.attachments
                    )
                }
            ))

        case .planUpdated(let e):
            return .planUpdated(PlanUpdatedEvent(plan: redact(e.plan)))

        case .runtimeSwitched:
            return payload

        case .workspaceChanged:
            return payload

        case .compactionEpoch(let e):
            return .compactionEpoch(CompactionEpochEvent(
                epochIndex: e.epochIndex,
                coveredThroughEventID: e.coveredThroughEventID,
                summaryText: redact(e.summaryText),
                preservedPlan: e.preservedPlan.map(redact),
                artifactPaths: e.artifactPaths,
                estimatedTokensBefore: e.estimatedTokensBefore,
                estimatedTokensAfter: e.estimatedTokensAfter
            ))

        case .turnFailed(let e):
            return .turnFailed(TurnFailedEvent(
                domain: e.domain,
                category: e.category,
                code: e.code,
                message: redact(e.message),
                httpStatusCode: e.httpStatusCode,
                isRetryable: e.isRetryable,
                remotePromptDispatched: e.remotePromptDispatched
            ))

        case .turnCancelled(let e):
            return .turnCancelled(TurnCancelledEvent(
                reason: redact(e.reason),
                remotePromptDispatched: e.remotePromptDispatched
            ))
        }
    }

    public func redact(_ plan: SessionPlan) -> SessionPlan {
        SessionPlan(
            goal: redact(plan.goal),
            revision: plan.revision,
            steps: plan.steps.map {
                PlanStep(
                    id: $0.id,
                    title: redact($0.title),
                    status: $0.status,
                    notes: $0.notes.map(redact)
                )
            },
            updatedAt: plan.updatedAt
        )
    }

    // MARK: - Default Pattern Library

    public static func makeDefaultRules(placeholder: String = defaultPlaceholder) throws -> [RedactionRule] {
        let escaped = NSRegularExpression.escapedTemplate(for: placeholder)
        return [
            // PEM Private Keys (bounded scan to prevent quadratic backtracking on malformed logs)
            try RedactionRule(
                name: "pem-private-key",
                pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]{1,16384}?-----END [A-Z0-9 ]*PRIVATE KEY-----"#,
                replacementTemplate: escaped
            ),
            // Anthropic API keys
            try RedactionRule(
                name: "anthropic-api-key",
                pattern: #"(?<![A-Za-z0-9_-])sk-ant-[A-Za-z0-9_-]{16,}(?![A-Za-z0-9_-])"#,
                replacementTemplate: escaped
            ),
            // OpenAI / OpenAI-compatible project/user keys
            try RedactionRule(
                name: "openai-api-key",
                pattern: #"(?<![A-Za-z0-9_-])sk-(?:proj-|live-|svcacct-)?[A-Za-z0-9_-]{20,}(?![A-Za-z0-9_-])"#,
                replacementTemplate: escaped
            ),
            // Stripe secret / restricted keys
            try RedactionRule(
                name: "stripe-key",
                pattern: #"(?<![A-Za-z0-9_])(?:sk|rk)_(?:live|test)_[0-9A-Za-z]{16,}(?![A-Za-z0-9_])"#,
                replacementTemplate: escaped
            ),
            // GitHub classic & fine-grained PATs
            try RedactionRule(
                name: "github-token",
                pattern: #"(?<![A-Za-z0-9_])(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}(?![A-Za-z0-9_])"#,
                replacementTemplate: escaped
            ),
            try RedactionRule(
                name: "github-fine-grained-pat",
                pattern: #"(?<![A-Za-z0-9_])github_pat_[A-Za-z0-9_]{20,}(?![A-Za-z0-9_])"#,
                replacementTemplate: escaped
            ),
            // Google / Gemini API keys
            try RedactionRule(
                name: "google-api-key",
                pattern: #"(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{35}(?![A-Za-z0-9_-])"#,
                replacementTemplate: escaped
            ),
            // AWS Access Key IDs
            try RedactionRule(
                name: "aws-access-key-id",
                pattern: #"(?<![A-Za-z0-9])(?:AKIA|ASIA)[0-9A-Z]{16}(?![A-Za-z0-9])"#,
                replacementTemplate: escaped
            ),
            // Slack tokens
            try RedactionRule(
                name: "slack-token",
                pattern: #"(?<![A-Za-z0-9-])xox[baprs]-[0-9A-Za-z-]{10,}(?![A-Za-z0-9-])"#,
                replacementTemplate: escaped
            ),
            // Authorization: Bearer / Basic headers (preserve header name)
            try RedactionRule(
                name: "authorization-header",
                pattern: #"(?i)(\bAuthorization\s*:\s*(?:Bearer|Basic)\s+)([A-Za-z0-9._~+/=-]{8,})"#,
                replacementTemplate: "$1\(escaped)"
            ),
            // Standalone Bearer tokens
            try RedactionRule(
                name: "bearer-token",
                pattern: #"(?i)(\bBearer\s+)([A-Za-z0-9_-]{16,}(?:\.[A-Za-z0-9_-]+){0,2})"#,
                replacementTemplate: "$1\(escaped)"
            ),
            // JSON Web Tokens (3 base64url segments starting with eyJ)
            try RedactionRule(
                name: "jwt-token",
                pattern: #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}(?![A-Za-z0-9_-])"#,
                replacementTemplate: escaped
            ),
            // Key-value secret assignments (e.g., API_KEY=..., "password": "...")
            try RedactionRule(
                name: "secret-kv-assignment",
                pattern: #"(?i)(\b(?:api[_-]?key|secret[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret|private[_-]?key|password|passwd)\b["']?\s*[:=]\s*["']?)([^\s"'`,;}{]{8,})(["']?)"#,
                replacementTemplate: "$1\(escaped)$3"
            ),
        ]
    }

    private static func sortByLengthDescending(_ values: Set<String>) -> [String] {
        values.sorted { lhs, rhs in
            if lhs.utf8.count != rhs.utf8.count {
                return lhs.utf8.count > rhs.utf8.count
            }
            return lhs < rhs
        }
    }
}
