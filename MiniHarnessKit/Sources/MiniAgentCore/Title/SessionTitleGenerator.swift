import Foundation
import MiniRuntimeSPI

// MARK: - Session Title Provenance

/// Explicit provenance state for a chat or agent session title.
///
/// Replaces fragile magic-string comparisons (`title == "New Chat"`) and eliminates
/// overwrite races between asynchronous title generation and manual user renames:
/// - `.untitled`: freshly created session with no generated or user-provided title yet.
/// - `.auto`: title produced by `SessionTitleGenerator` or an external ACP `sessionInfoUpdate`.
/// - `.user`: title explicitly chosen or edited by the user (permanently locked against auto-overwrite).
public enum SessionTitleSource: String, Sendable, Codable, Hashable {
    case untitled
    case auto
    case user
}

// MARK: - Title Generation Context & Routing SPI

public struct SessionTitleContext: Sendable, Equatable {
    public let sessionID: SessionID
    public let userMessage: String
    public let assistantMessage: String
    public let attachmentNames: [String]

    public init(
        sessionID: SessionID,
        userMessage: String,
        assistantMessage: String,
        attachmentNames: [String] = []
    ) {
        self.sessionID = sessionID
        self.userMessage = userMessage
        self.assistantMessage = assistantMessage
        self.attachmentNames = attachmentNames
    }
}

public struct SessionTitleModelRoute: Sendable {
    public let provider: any LLMProvider
    public let modelID: String

    public init(provider: any LLMProvider, modelID: String) {
        self.provider = provider
        self.modelID = modelID
    }
}

/// Optional routing SPI deciding which `LLMProvider` and model produce automatic session titles.
/// Defaults to reusing the active session's provider with reasoning and tools disabled.
public protocol SessionTitleModelResolver: Sendable {
    func resolveModelRoute(
        defaultProvider: any LLMProvider,
        defaultModelID: String
    ) async -> SessionTitleModelRoute
}

public struct DefaultSessionTitleModelResolver: SessionTitleModelResolver, Sendable {
    public init() {}

    public func resolveModelRoute(
        defaultProvider: any LLMProvider,
        defaultModelID: String
    ) async -> SessionTitleModelRoute {
        SessionTitleModelRoute(provider: defaultProvider, modelID: defaultModelID)
    }
}

/// Pure-Swift service interface for generating concise session titles asynchronously from initial turn context.
public protocol SessionTitleGenerating: Sendable {
    func generateTitle(
        context: SessionTitleContext,
        defaultProvider: any LLMProvider,
        defaultModelID: String
    ) async -> String?
}

// MARK: - Built-In LLM Session Title Generator

/// Lightweight, single-shot LLM title generator shared by `PureChatEngine` and `AgentOrchestrator`.
///
/// Design invariants:
/// - Runs out-of-band from the primary conversation so it never pollutes transcript history or
///   invalidates the primary KV-Cache static prefix.
/// - Disables tools, prompt caching, and explicit reasoning effort to minimize latency and cost.
/// - Never writes fake fallback titles on failure: returns `nil` cleanly so the session stays
///   `.untitled` until another attempt or a user rename succeeds.
public struct SessionTitleGenerator: SessionTitleGenerating, Sendable {
    public static let defaultSystemPrompt = """
        You are a conversation title generator. Generate a concise title from the provided message(s) \
        that helps the user find this conversation later. \
        Match the user's primary language. \
        Never answer the user's request or ask follow-up questions. \
        Output ONLY a single line of plain title text (typically 4-16 characters for CJK or 3-7 words for English) \
        with no surrounding quotes, no markdown formatting, no prefixes, and no trailing punctuation.
        """

    public let modelResolver: any SessionTitleModelResolver
    public let maxTitleCharacters: Int
    public let maxInputSnippetCharacters: Int
    public let maxOutputTokens: Int

    public init(
        modelResolver: any SessionTitleModelResolver = DefaultSessionTitleModelResolver(),
        maxTitleCharacters: Int = 60,
        maxInputSnippetCharacters: Int = 600,
        maxOutputTokens: Int = 1024
    ) {
        self.modelResolver = modelResolver
        self.maxTitleCharacters = max(12, maxTitleCharacters)
        self.maxInputSnippetCharacters = max(120, maxInputSnippetCharacters)
        self.maxOutputTokens = max(64, maxOutputTokens)
    }

    public func generateTitle(
        context: SessionTitleContext,
        defaultProvider: any LLMProvider,
        defaultModelID: String
    ) async -> String? {
        guard !Task.isCancelled else { return nil }

        let userPrompt = buildPromptBody(from: context)
        guard !userPrompt.isEmpty else { return nil }

        let route = await modelResolver.resolveModelRoute(
            defaultProvider: defaultProvider,
            defaultModelID: defaultModelID
        )
        guard !Task.isCancelled else { return nil }

        let request = LLMRequest(
            sessionID: context.sessionID,
            epochIndex: 0,
            modelID: route.modelID,
            systemBlocks: [LLMSystemBlock(text: Self.defaultSystemPrompt, cacheControl: nil)],
            tools: [],
            toolCacheControl: nil,
            messages: [.user(userPrompt)],
            staticPrefixFingerprint: "session-title-v1",
            maxOutputTokens: maxOutputTokens,
            temperature: 0.2,
            reasoning: .disabled
        )

        do {
            var accumulator = LLMStreamAccumulator()
            let stream = route.provider.stream(request)
            for try await event in stream {
                try Task.checkCancellation()
                accumulator.apply(event)
            }
            let response = try accumulator.finalize(modelID: route.modelID)
            return Self.normalizeTitle(response.text, maxLength: maxTitleCharacters)
        } catch {
            return nil
        }
    }

    private func buildPromptBody(from context: SessionTitleContext) -> String {
        var sections: [String] = []

        let userExcerpt = Self.truncateSnippet(context.userMessage, limit: maxInputSnippetCharacters)
        if !userExcerpt.isEmpty {
            sections.append("User:\n\(userExcerpt)")
        }

        let cleanedAttachments = context.attachmentNames
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanedAttachments.isEmpty {
            sections.append("Attachments: \(cleanedAttachments.prefix(5).joined(separator: ", "))")
        }

        let assistantExcerpt = Self.truncateSnippet(context.assistantMessage, limit: maxInputSnippetCharacters)
        if !assistantExcerpt.isEmpty {
            sections.append("Assistant:\n\(assistantExcerpt)")
        }

        return sections.joined(separator: "\n\n")
    }

    private static func truncateSnippet(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard trimmed.count > limit else { return trimmed }
        let idx = trimmed.index(trimmed.startIndex, offsetBy: limit)
        return String(trimmed[..<idx]) + "…"
    }

    /// Normalizes a single model-generated or protocol-supplied title string.
    /// Returns `nil` when no meaningful text remains.
    public static func normalizeTitle(_ raw: String, maxLength: Int = 60) -> String? {
        let firstLine = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""

        guard !firstLine.isEmpty else { return nil }

        var cleaned = firstLine
        // Strip leading markdown heading markers (e.g. "# Title").
        while cleaned.hasPrefix("#") {
            cleaned.removeFirst()
            cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        }

        func stripTrailingPunctuation(_ s: inout String) {
            while let last = s.last, last == "." || last == "。" || last == "：" || last == ":" {
                s.removeLast()
                s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        stripTrailingPunctuation(&cleaned)

        // Strip matching wrapping quotes/brackets once.
        let quotePairs: [(Character, Character)] = [
            ("\"", "\""), ("'", "'"), ("`", "`"),
            ("“", "”"), ("‘", "’"), ("「", "」"), ("『", "』"), ("《", "》"),
        ]
        for (open, close) in quotePairs where cleaned.count >= 2 && cleaned.first == open && cleaned.last == close {
            cleaned.removeFirst()
            cleaned.removeLast()
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }

        stripTrailingPunctuation(&cleaned)

        guard !cleaned.isEmpty else { return nil }
        if cleaned.count > maxLength {
            let idx = cleaned.index(cleaned.startIndex, offsetBy: maxLength)
            cleaned = String(cleaned[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleaned.isEmpty ? nil : cleaned
    }
}
