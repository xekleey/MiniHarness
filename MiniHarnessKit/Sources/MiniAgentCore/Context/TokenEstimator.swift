import Foundation

/// Deterministic token estimator used by `ContextEngine` and `SubagentCoordinator` for
/// high-watermark Epoch Compaction and budget enforcement.
public protocol TokenEstimator: Sendable {
    func estimateTokens(for text: String) -> Int
    func estimateTokens(for systemBlocks: [LLMSystemBlock]) -> Int
    func estimateTokens(for tools: [ToolDefinition]) -> Int
    func estimateTokens(for messages: [LLMMessage]) -> Int
}

/// Fast, deterministic, zero-dependency UTF-8 / CJK-aware token estimator.
///
/// Calibration:
/// - ASCII prose/code averages ~4 UTF-8 bytes per token (conservative 3.6 bytes/token for safety).
/// - Multi-byte UTF-8 characters (CJK, Emoji) average ~1.5–2 bytes per token (conservative 1.5 tokens per CJK scalar).
/// - Adds fixed structural framing overhead per message, tool call, and tool definition.
public struct HeuristicTokenEstimator: TokenEstimator, Sendable {
    public init() {}

    public func estimateTokens(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var asciiBytes = 0
        var nonASCIIScalars = 0
        for scalar in text.unicodeScalars {
            if scalar.isASCII {
                asciiBytes += 1
            } else {
                nonASCIIScalars += 1
            }
        }
        let asciiTokens = Int((Double(asciiBytes) / 3.6).rounded(.up))
        let nonASCIITokens = Int((Double(nonASCIIScalars) * 1.5).rounded(.up))
        return max(1, asciiTokens + nonASCIITokens)
    }

    public func estimateTokens(for systemBlocks: [LLMSystemBlock]) -> Int {
        systemBlocks.reduce(0) { partial, block in
            partial + 6 + estimateTokens(for: block.text)
        }
    }

    public func estimateTokens(for tools: [ToolDefinition]) -> Int {
        var total = 0
        for tool in tools {
            total += 16
            total += estimateTokens(for: tool.name)
            total += estimateTokens(for: tool.description)
            if let schema = try? tool.parametersSchema.canonicalJSONString() {
                total += estimateTokens(for: schema)
            }
        }
        return total
    }

    public func estimateTokens(for messages: [LLMMessage]) -> Int {
        var total = 0
        for message in messages {
            total += 6
            for block in message.blocks {
                switch block {
                case .text(let s):
                    total += estimateTokens(for: s)
                case .image(let img):
                    total += estimateTokens(for: img)
                case .document(let doc):
                    total += estimateTokens(for: doc)
                case .reasoning(let reasoningBlock):
                    if !reasoningBlock.text.isEmpty {
                        total += 4 + estimateTokens(for: reasoningBlock.text)
                    } else if let opaque = reasoningBlock.opaqueToken, !opaque.isEmpty {
                        total += 4 + min(512, max(16, opaque.count / 16))
                    } else {
                        total += 4
                    }
                case .toolCall(let call):
                    total += 12 + estimateTokens(for: call.toolName) + estimateTokens(for: call.argumentsJSON)
                case .toolResult(let result):
                    total += 12 + estimateTokens(for: result.toolName)
                    for part in result.parts {
                        switch part {
                        case .text(let s):
                            total += estimateTokens(for: s)
                        case .image(let img):
                            total += estimateTokens(for: img)
                        case .document(let doc):
                            total += estimateTokens(for: doc)
                        }
                    }
                }
            }
        }
        return total
    }

    public func estimateTokens(for image: LLMImageContent) -> Int {
        if let w = image.width, let h = image.height, w > 0, h > 0 {
            // Anthropic / OpenAI visual tile calibration: ~(w * h) / 750 clamped to [256, 2048].
            let raw = (w * h) / 750
            return min(2_048, max(256, raw))
        }
        return 1_200
    }

    public func estimateTokens(for document: LLMDocumentContent) -> Int {
        if let fallback = document.extractedTextFallback, !fallback.isEmpty {
            // PDFs sent natively are rasterized + text-parsed; keep conservative upper bound.
            return max(1_500, estimateTokens(for: fallback) + 1_000)
        }
        let approxBytes = (document.dataBase64.utf8.count * 3) / 4
        return min(32_000, max(1_500, approxBytes / 128))
    }
}
