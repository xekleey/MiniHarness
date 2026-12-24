import Foundation
import MiniRuntimeSPI

// MARK: - Subagent Model Routing SPI

/// Resolved model, provider, and context parameters for a subagent invocation.
public struct SubagentModelRoute: Sendable {
    public let provider: any LLMProvider
    public let modelID: String
    public let contextWindowTokens: Int
    public let maxOutputTokens: Int?
    public let temperature: Double?
    public let reasoning: LLMReasoningDirective
    public let enablePromptCaching: Bool
    public let autoCompactionEnabled: Bool
    public let compactionHighWatermarkRatio: Double

    public init(
        provider: any LLMProvider,
        modelID: String? = nil,
        contextWindowTokens: Int? = nil,
        maxOutputTokens: Int? = nil,
        temperature: Double? = nil,
        reasoning: LLMReasoningDirective = .disabled,
        enablePromptCaching: Bool = true,
        autoCompactionEnabled: Bool = true,
        compactionHighWatermarkRatio: Double = 0.78
    ) {
        self.provider = provider
        self.modelID = modelID ?? provider.defaultModelID
        self.contextWindowTokens = max(1_024, contextWindowTokens ?? provider.contextWindowTokens)
        self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature
        self.reasoning = reasoning
        self.enablePromptCaching = enablePromptCaching
        self.autoCompactionEnabled = autoCompactionEnabled
        self.compactionHighWatermarkRatio = compactionHighWatermarkRatio
    }
}

/// Pure-Swift SPI resolving which LLM provider & model configuration a given subagent role should run on.
public protocol SubagentModelResolver: Sendable {
    func resolveModelRoute(
        for role: SubagentRole,
        parentSessionID: SessionID
    ) async -> SubagentModelRoute
}

/// Default `SubagentModelResolver` inheriting the parent's `LLMProvider` and context settings.
public struct InheritedSubagentModelResolver: SubagentModelResolver, Sendable {
    public let provider: any LLMProvider
    public let modelID: String?
    public let maxOutputTokens: Int?
    public let temperature: Double?
    public let reasoning: LLMReasoningDirective
    public let enablePromptCaching: Bool
    public let autoCompactionEnabled: Bool
    public let compactionHighWatermarkRatio: Double

    public init(
        provider: any LLMProvider,
        modelID: String? = nil,
        maxOutputTokens: Int? = nil,
        temperature: Double? = nil,
        reasoning: LLMReasoningDirective = .disabled,
        enablePromptCaching: Bool = true,
        autoCompactionEnabled: Bool = true,
        compactionHighWatermarkRatio: Double = 0.78
    ) {
        self.provider = provider
        self.modelID = modelID
        self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature
        self.reasoning = reasoning
        self.enablePromptCaching = enablePromptCaching
        self.autoCompactionEnabled = autoCompactionEnabled
        self.compactionHighWatermarkRatio = compactionHighWatermarkRatio
    }

    public func resolveModelRoute(
        for role: SubagentRole,
        parentSessionID: SessionID
    ) async -> SubagentModelRoute {
        SubagentModelRoute(
            provider: provider,
            modelID: modelID ?? provider.defaultModelID,
            contextWindowTokens: provider.contextWindowTokens,
            maxOutputTokens: maxOutputTokens,
            temperature: temperature,
            reasoning: reasoning,
            enablePromptCaching: enablePromptCaching,
            autoCompactionEnabled: autoCompactionEnabled,
            compactionHighWatermarkRatio: compactionHighWatermarkRatio
        )
    }
}
