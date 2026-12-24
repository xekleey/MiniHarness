import Foundation
import MiniRuntimeSPI

// MARK: - Compaction Summarizer SPI

public struct CompactionInput: Sendable, Equatable {
    public let sessionID: SessionID
    public let nextEpochIndex: Int
    public let previousSummary: String?
    public let eventsToSummarize: [SessionEventEnvelope]
    public let preservedPlan: SessionPlan?
    public let artifactPaths: [String]
    public let maxSummaryCharacters: Int

    public init(
        sessionID: SessionID,
        nextEpochIndex: Int,
        previousSummary: String?,
        eventsToSummarize: [SessionEventEnvelope],
        preservedPlan: SessionPlan?,
        artifactPaths: [String],
        maxSummaryCharacters: Int
    ) {
        self.sessionID = sessionID
        self.nextEpochIndex = nextEpochIndex
        self.previousSummary = previousSummary
        self.eventsToSummarize = eventsToSummarize
        self.preservedPlan = preservedPlan
        self.artifactPaths = artifactPaths
        self.maxSummaryCharacters = max(512, maxSummaryCharacters)
    }
}

public protocol CompactionSummarizer: Sendable {
    func summarize(_ input: CompactionInput) async throws -> String
}

/// Deterministic, zero-network structured summarizer suitable for bounded offline compaction and tests.
public struct DeterministicCompactionSummarizer: CompactionSummarizer, Sendable {
    public init() {}

    public func summarize(_ input: CompactionInput) async throws -> String {
        var lines: [String] = []

        if let previous = input.previousSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !previous.isEmpty {
            lines.append("Prior Epoch Carryover:")
            lines.append(String(previous.prefix(max(256, input.maxSummaryCharacters / 3))))
        }

        var userHighlights: [String] = []
        var assistantHighlights: [String] = []
        var toolErrorHighlights: [String] = []

        for envelope in input.eventsToSummarize {
            switch envelope.payload {
            case .userTurn(let event):
                let compact = Self.singleLine(event.text, limit: 180)
                if !compact.isEmpty {
                    userHighlights.append("#\(envelope.sequence): \(compact)")
                }
            case .assistantTurn(let event):
                let compact = Self.singleLine(event.text, limit: 180)
                if !compact.isEmpty {
                    assistantHighlights.append("#\(envelope.sequence): \(compact)")
                }
            case .toolResultBatch(let batch):
                for result in batch.results where result.isError {
                    let msg = Self.singleLine(result.output, limit: 120)
                    toolErrorHighlights.append("\(result.toolName)[\(result.errorCode ?? "error")]: \(msg)")
                }
            default:
                break
            }
        }

        if !userHighlights.isEmpty {
            lines.append("User Requests:")
            for item in userHighlights.suffix(8) {
                lines.append("- \(item)")
            }
        }
        if !assistantHighlights.isEmpty {
            lines.append("Completed Progress:")
            for item in assistantHighlights.suffix(8) {
                lines.append("- \(item)")
            }
        }
        if !toolErrorHighlights.isEmpty {
            lines.append("Notable Tool Errors Encountered:")
            for item in toolErrorHighlights.suffix(6) {
                lines.append("- \(item)")
            }
        }

        if lines.isEmpty {
            lines.append("Prior turns compacted into Epoch \(input.nextEpochIndex).")
        }

        let joined = lines.joined(separator: "\n")
        if joined.count <= input.maxSummaryCharacters {
            return joined
        }
        let cutoff = joined.index(joined.startIndex, offsetBy: input.maxSummaryCharacters)
        return String(joined[..<cutoff]) + "\n[Summary truncated to fit compaction budget]"
    }

    private static func singleLine(_ text: String, limit: Int) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: limit)
        return String(collapsed[..<idx]) + "…"
    }
}

/// LLM-backed structured compaction summarizer invoking an `LLMProvider` directly with a clean
/// summarization prompt and propagating any fatal errors explicitly (zero silent fallbacks).
public struct LLMCompactionSummarizer: CompactionSummarizer, Sendable {
    public let provider: any LLMProvider
    public let modelID: String?
    public let retryPolicy: LLMRetryPolicy

    public init(
        provider: any LLMProvider,
        modelID: String? = nil,
        retryPolicy: LLMRetryPolicy = LLMRetryPolicy(maxAttempts: 3)
    ) {
        self.provider = provider
        self.modelID = modelID
        self.retryPolicy = retryPolicy
    }

    public func summarize(_ input: CompactionInput) async throws -> String {
        let transcript = Self.renderCompactTranscript(input)
        let systemPrompt = """
        You are compacting an ongoing engineering session into a clean Epoch Checkpoint summary.
        Produce a concise, factual summary covering:
        1. Key user goals and constraints established so far.
        2. Completed actions, verified findings, and decisions made.
        3. Files created/modified/deleted and any unresolved issues.
        Do NOT invent facts. Keep the output concise and strictly under \(input.maxSummaryCharacters) characters.
        """

        let request = LLMRequest(
            sessionID: input.sessionID,
            epochIndex: input.nextEpochIndex,
            modelID: modelID ?? provider.defaultModelID,
            systemBlocks: [LLMSystemBlock(text: systemPrompt, cacheControl: nil)],
            tools: [],
            toolCacheControl: nil,
            messages: [.user(transcript)],
            staticPrefixFingerprint: "compaction-\(input.nextEpochIndex)",
            maxOutputTokens: min(1_536, max(256, input.maxSummaryCharacters / 3)),
            temperature: nil,
            reasoning: .disabled
        )

        let effectiveProvider: any LLMProvider = (provider is LLMRetryingProvider)
            ? provider
            : LLMRetryingProvider(wrapping: provider, policy: retryPolicy)

        var accumulator = LLMStreamAccumulator()
        for try await event in effectiveProvider.stream(request) {
            try Task.checkCancellation()
            accumulator.apply(event)
        }
        let response = try accumulator.finalize(modelID: request.modelID)
        let trimmed = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw FatalTurnError(
                code: "empty_compaction_summary",
                message: "LLM compaction summarizer returned an empty summary."
            )
        }
        if trimmed.count <= input.maxSummaryCharacters {
            return trimmed
        }
        let idx = trimmed.index(trimmed.startIndex, offsetBy: input.maxSummaryCharacters)
        return String(trimmed[..<idx])
    }

    private static func renderCompactTranscript(_ input: CompactionInput) -> String {
        var parts: [String] = []
        if let previous = input.previousSummary, !previous.isEmpty {
            parts.append("## Previous Epoch Summary\n\(previous)")
        }
        if let plan = input.preservedPlan {
            parts.append(plan.renderForContextTail())
        }
        if !input.artifactPaths.isEmpty {
            parts.append("## Artifacts\n" + input.artifactPaths.map { "- \($0)" }.joined(separator: "\n"))
        }
        parts.append("## Events To Compact")
        for envelope in input.eventsToSummarize {
            switch envelope.payload {
            case .userTurn(let e):
                parts.append("[seq \(envelope.sequence) USER] \(e.text.prefix(1_200))")
            case .assistantTurn(let e):
                let callNames = e.toolCalls.map(\.toolName).joined(separator: ", ")
                let callNote = callNames.isEmpty ? "" : " (calls: \(callNames))"
                parts.append("[seq \(envelope.sequence) ASSISTANT\(callNote)] \(e.text.prefix(1_200))")
            case .toolResultBatch(let batch):
                for r in batch.results {
                    let status = r.isError ? "ERR(\(r.errorCode ?? "error"))" : "OK"
                    parts.append("[seq \(envelope.sequence) TOOL \(r.toolName) \(status)] \(r.output.prefix(600))")
                }
            default:
                break
            }
        }
        return parts.joined(separator: "\n\n")
    }
}

// MARK: - ContextEngine Configuration & Assembly Result

public struct ContextEngineConfiguration: Sendable, Equatable {
    public let contextWindowTokens: Int
    /// Whether discrete Epoch Compaction runs automatically when reaching `compactionHighWatermarkRatio`.
    public let autoCompactionEnabled: Bool
    /// High-watermark ratio in `(0.30, 0.95]` triggering discrete Epoch Compaction (default `0.78`).
    public let compactionHighWatermarkRatio: Double
    public let reservedOutputTokens: Int
    public let maxSummaryCharacters: Int
    public let enablePromptCaching: Bool
    /// Discrete visual high-watermark: when an Epoch accumulates more than this many images/PDFs,
    /// triggers discrete Epoch Compaction (rather than per-turn sliding eviction) to keep KV-Cache stable.
    public let maxImagesPerEpoch: Int

    public init(
        contextWindowTokens: Int = 128_000,
        autoCompactionEnabled: Bool = true,
        compactionHighWatermarkRatio: Double = 0.78,
        reservedOutputTokens: Int = 4_096,
        maxSummaryCharacters: Int = 4_000,
        enablePromptCaching: Bool = true,
        maxImagesPerEpoch: Int = 16
    ) {
        self.contextWindowTokens = max(1_024, contextWindowTokens)
        self.autoCompactionEnabled = autoCompactionEnabled
        self.compactionHighWatermarkRatio = min(max(0.30, compactionHighWatermarkRatio), 0.95)
        self.reservedOutputTokens = max(128, min(reservedOutputTokens, self.contextWindowTokens / 2))
        self.maxSummaryCharacters = max(512, maxSummaryCharacters)
        self.enablePromptCaching = enablePromptCaching
        self.maxImagesPerEpoch = max(2, maxImagesPerEpoch)
    }

    public var compactionTriggerTokenThreshold: Int {
        Int((Double(contextWindowTokens) * compactionHighWatermarkRatio).rounded(.down))
    }
}

public struct ContextAssemblyResult: Sendable, Equatable {
    public let request: LLMRequest
    public let staticPrefix: StaticPrefix
    public let epochIndex: Int
    public let estimatedInputTokens: Int
    public let contextWindowTokens: Int
    public let compactionPerformed: CompactionEpochEvent?

    public init(
        request: LLMRequest,
        staticPrefix: StaticPrefix,
        epochIndex: Int,
        estimatedInputTokens: Int,
        contextWindowTokens: Int,
        compactionPerformed: CompactionEpochEvent?
    ) {
        self.request = request
        self.staticPrefix = staticPrefix
        self.epochIndex = epochIndex
        self.estimatedInputTokens = estimatedInputTokens
        self.contextWindowTokens = contextWindowTokens
        self.compactionPerformed = compactionPerformed
    }
}

// MARK: - KV-Cache Friendly ContextEngine

/// Prefix-Stable + Discrete High-Watermark Epoch Compaction context engine (ARCHITECTURE §5.2).
///
/// Guarantees:
/// 1. Static prefix (`System Prompt + RuntimeDescriptor + sorted Tool Schemas`) stays byte-identical
///    across every turn within an Epoch and carries explicit Prompt Cache breakpoints.
/// 2. Volatile state (`cwd`, `PlanStore`, active background processes, memory pressure) is injected
///    strictly at the tail of the latest Turn — never mutating the static prefix or earlier turns.
/// 3. Discrete Epoch Compaction fires ONLY when estimated tokens cross the configured high watermark
///    (default 78%), invoking `hookPipeline.runBeforeCompaction`, preserving `PlanStore` + artifact URIs
///    losslessly, persisting `.compactionEpoch` to `SessionStore`, and starting a clean cache epoch.
public actor ContextEngine {
    public let sessionStore: SessionStore
    public let planStore: PlanStore
    public let processRegistry: BackgroundProcessRegistry
    public let hookPipeline: AgentHookPipeline
    public let redactor: Redactor?
    public let staticPrefixBuilder: StaticPrefixBuilder
    public let volatileTailInjector: VolatileTailInjector
    public let tokenEstimator: any TokenEstimator
    public let summarizer: any CompactionSummarizer
    public let mediaCache: ContentAddressedMediaCache
    public let multimodalPipeline: MultimodalContextPipeline
    public let configuration: ContextEngineConfiguration

    public init(
        sessionStore: SessionStore,
        planStore: PlanStore,
        processRegistry: BackgroundProcessRegistry,
        hookPipeline: AgentHookPipeline,
        redactor: Redactor? = nil,
        staticPrefixBuilder: StaticPrefixBuilder = StaticPrefixBuilder(),
        volatileTailInjector: VolatileTailInjector = VolatileTailInjector(),
        tokenEstimator: any TokenEstimator = HeuristicTokenEstimator(),
        summarizer: any CompactionSummarizer = DeterministicCompactionSummarizer(),
        mediaCache: ContentAddressedMediaCache = ContentAddressedMediaCache(),
        configuration: ContextEngineConfiguration = ContextEngineConfiguration()
    ) {
        self.sessionStore = sessionStore
        self.planStore = planStore
        self.processRegistry = processRegistry
        self.hookPipeline = hookPipeline
        self.redactor = redactor
        self.staticPrefixBuilder = staticPrefixBuilder
        self.volatileTailInjector = volatileTailInjector
        self.tokenEstimator = tokenEstimator
        self.summarizer = summarizer
        self.mediaCache = mediaCache
        self.multimodalPipeline = MultimodalContextPipeline(mediaCache: mediaCache)
        self.configuration = configuration
    }

    /// Assembles a KV-Cache-friendly `LLMRequest` for the current session state, triggering
    /// discrete Epoch Compaction automatically if estimated input tokens or visual item counts reach the high watermark.
    public func assembleRequest(
        sessionID: SessionID,
        turnID: UUID?,
        modelID: String,
        baseSystemPrompt: String,
        runtimeDescriptor: RuntimeDescriptor,
        tools: [ToolDefinition],
        workingDirectory: String,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        fileSystem: (any SessionFileSystem)? = nil,
        providerCapabilities: LLMProviderCapabilities = .standardMultimodal,
        ephemeralNotices: [String] = [],
        maxOutputTokens: Int? = nil,
        temperature: Double? = nil,
        reasoning: LLMReasoningDirective = .disabled
    ) async throws -> ContextAssemblyResult {
        // 1. Build byte-stable static prefix (strictly independent of volatile state).
        let staticPrefix = try staticPrefixBuilder.build(
            baseSystemPrompt: baseSystemPrompt,
            runtimeDescriptor: runtimeDescriptor,
            tools: tools,
            enablePromptCaching: configuration.enablePromptCaching
        )

        // 2. Load volatile runtime state (injected ONLY at tail).
        let activePlan = try await planStore.currentPlan(for: sessionID)
        let activeProcesses = await processRegistry.listProcesses(for: sessionID, activeOnly: true)
        let volatileState = VolatileRuntimeState(
            workingDirectory: workingDirectory,
            workspaceBinding: workspaceBinding,
            activePlan: activePlan,
            activeProcesses: activeProcesses,
            ephemeralNotices: ephemeralNotices
        )

        // 3. Load active-branch events and latest compaction checkpoint strictly along the active path.
        let activePath = try await sessionStore.activePathEvents(for: sessionID)
        var (currentCompaction, epochEvents) = Self.extractCurrentEpoch(from: activePath)
        var epochIndex = currentCompaction?.epochIndex ?? 0

        let byteSource: (any AttachmentByteSource)? = fileSystem.map(SessionFileSystemByteSource.init)
        let visualCountBefore = Self.countVisualAttachments(in: epochEvents)

        // 4. Construct candidate messages + volatile tail and estimate token pressure.
        var historyMessages = await buildEpochMessages(
            compaction: currentCompaction,
            events: epochEvents,
            byteSource: byteSource,
            providerCapabilities: providerCapabilities
        )
        var finalMessages = volatileTailInjector.inject(volatileState, into: historyMessages)
        var estimatedInputTokens = estimateTotalInputTokens(
            staticPrefix: staticPrefix,
            messages: finalMessages
        )

        let triggerThreshold = configuration.compactionTriggerTokenThreshold
        var compactionPerformed: CompactionEpochEvent?

        // 5. Discrete high-watermark Epoch Compaction (never mutates earlier turns incrementally).
        let shouldCompactForTokens = estimatedInputTokens >= triggerThreshold
        let shouldCompactForImages = providerCapabilities.supportsVision && visualCountBefore > configuration.maxImagesPerEpoch

        if configuration.autoCompactionEnabled,
           (shouldCompactForTokens || shouldCompactForImages),
           let outcome = try await performCompaction(
               sessionID: sessionID,
               turnID: turnID,
               staticPrefix: staticPrefix,
               currentCompaction: currentCompaction,
               epochIndex: epochIndex,
               epochEvents: epochEvents,
               estimatedTokensBefore: estimatedInputTokens,
               activePlan: activePlan,
               activeProcesses: activeProcesses,
               workingDirectory: workingDirectory,
               workspaceBinding: workspaceBinding,
               ephemeralNotices: ephemeralNotices,
               byteSource: byteSource,
               providerCapabilities: providerCapabilities,
               preserveLatestUserTurn: true
           ) {
            currentCompaction = outcome.event
            epochIndex = outcome.event.epochIndex
            epochEvents = outcome.trailingEvents
            historyMessages = outcome.historyMessages
            finalMessages = outcome.finalMessages
            estimatedInputTokens = outcome.estimatedAfter
            compactionPerformed = outcome.event
        }

        let effectiveMaxOutput = maxOutputTokens ?? configuration.reservedOutputTokens
        let request = LLMRequest(
            sessionID: sessionID,
            epochIndex: epochIndex,
            modelID: modelID,
            systemBlocks: staticPrefix.systemBlocks,
            tools: staticPrefix.tools,
            toolCacheControl: staticPrefix.toolCacheControl,
            messages: finalMessages,
            staticPrefixFingerprint: staticPrefix.sha256Fingerprint,
            maxOutputTokens: effectiveMaxOutput,
            temperature: temperature,
            reasoning: reasoning
        )

        return ContextAssemblyResult(
            request: request,
            staticPrefix: staticPrefix,
            epochIndex: epochIndex,
            estimatedInputTokens: estimatedInputTokens,
            contextWindowTokens: configuration.contextWindowTokens,
            compactionPerformed: compactionPerformed
        )
    }

    /// Pure read-only check verifying whether a safe compaction boundary exists along the active path
    /// (optionally truncated through `throughEventID`) before mutating session state for `compactAndRetry`.
    public func hasCompactableHistory(
        for sessionID: SessionID,
        throughEventID: UUID? = nil,
        preserveLatestUserTurn: Bool
    ) async throws -> Bool {
        let path: [SessionEventEnvelope]
        if let throughEventID {
            let tree = try await sessionStore.loadTree(for: sessionID)
            guard tree.node(id: throughEventID) != nil else {
                return false
            }
            path = tree.pathToNode(throughEventID)
        } else {
            path = try await sessionStore.activePathEvents(for: sessionID)
        }
        let (_, epochEvents) = Self.extractCurrentEpoch(from: path)
        guard !epochEvents.isEmpty else {
            return false
        }
        let boundaryIndex: Int? = preserveLatestUserTurn
            ? findSafeCompactionBoundaryIndex(in: epochEvents)
            : latestBalancedIndex(in: epochEvents)
        return boundaryIndex != nil
    }

    /// Explicitly compacts the current epoch into a new Epoch Checkpoint on demand
    /// (used both for user-triggered "Compact Now" when idle and emergency overflow recovery).
    /// Returns `nil` when there are no compactable events in the current epoch.
    @discardableResult
    public func compactNow(
        sessionID: SessionID,
        turnID: UUID?,
        baseSystemPrompt: String,
        runtimeDescriptor: RuntimeDescriptor,
        tools: [ToolDefinition],
        workingDirectory: String,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        ephemeralNotices: [String] = [],
        preserveLatestUserTurn: Bool = false
    ) async throws -> CompactionEpochEvent? {
        let staticPrefix = try staticPrefixBuilder.build(
            baseSystemPrompt: baseSystemPrompt,
            runtimeDescriptor: runtimeDescriptor,
            tools: tools,
            enablePromptCaching: configuration.enablePromptCaching
        )
        let activePlan = try await planStore.currentPlan(for: sessionID)
        let activeProcesses = await processRegistry.listProcesses(for: sessionID, activeOnly: true)
        let volatileState = VolatileRuntimeState(
            workingDirectory: workingDirectory,
            workspaceBinding: workspaceBinding,
            activePlan: activePlan,
            activeProcesses: activeProcesses,
            ephemeralNotices: ephemeralNotices
        )

        let activePath = try await sessionStore.activePathEvents(for: sessionID)
        let (currentCompaction, epochEvents) = Self.extractCurrentEpoch(from: activePath)

        guard !epochEvents.isEmpty else {
            return nil
        }

        let epochIndex = currentCompaction?.epochIndex ?? 0
        let historyMessages = await buildEpochMessages(
            compaction: currentCompaction,
            events: epochEvents,
            byteSource: nil,
            providerCapabilities: .textOnly
        )
        let finalMessages = volatileTailInjector.inject(volatileState, into: historyMessages)
        let estimatedInputTokens = estimateTotalInputTokens(
            staticPrefix: staticPrefix,
            messages: finalMessages
        )

        let outcome = try await performCompaction(
            sessionID: sessionID,
            turnID: turnID,
            staticPrefix: staticPrefix,
            currentCompaction: currentCompaction,
            epochIndex: epochIndex,
            epochEvents: epochEvents,
            estimatedTokensBefore: estimatedInputTokens,
            activePlan: activePlan,
            activeProcesses: activeProcesses,
            workingDirectory: workingDirectory,
            workspaceBinding: workspaceBinding,
            ephemeralNotices: ephemeralNotices,
            byteSource: nil,
            providerCapabilities: .textOnly,
            preserveLatestUserTurn: preserveLatestUserTurn
        )
        return outcome?.event
    }

    private struct CompactionExecutionOutcome {
        let event: CompactionEpochEvent
        let trailingEvents: [SessionEventEnvelope]
        let historyMessages: [LLMMessage]
        let finalMessages: [LLMMessage]
        let estimatedAfter: Int
    }

    private func performCompaction(
        sessionID: SessionID,
        turnID: UUID?,
        staticPrefix: StaticPrefix,
        currentCompaction: CompactionEpochEvent?,
        epochIndex: Int,
        epochEvents: [SessionEventEnvelope],
        estimatedTokensBefore: Int,
        activePlan: SessionPlan?,
        activeProcesses: [BackgroundProcessSummary],
        workingDirectory: String,
        workspaceBinding: SessionWorkspaceBinding,
        ephemeralNotices: [String],
        byteSource: (any AttachmentByteSource)?,
        providerCapabilities: LLMProviderCapabilities,
        preserveLatestUserTurn: Bool
    ) async throws -> CompactionExecutionOutcome? {
        let boundaryIndex: Int? = preserveLatestUserTurn
            ? findSafeCompactionBoundaryIndex(in: epochEvents)
            : latestBalancedIndex(in: epochEvents)

        guard let boundaryIndex else {
            return nil
        }
        let boundaryEvent = epochEvents[boundaryIndex]
        let eventsToCompact = Array(epochEvents[...boundaryIndex])
        guard !eventsToCompact.isEmpty else {
            return nil
        }

        let hookContext = CompactionHookContext(
            sessionID: sessionID,
            currentEpoch: epochIndex,
            estimatedTokens: estimatedTokensBefore,
            contextWindowLimit: configuration.contextWindowTokens,
            activePlan: activePlan
        )
        try await hookPipeline.runBeforeCompaction(hookContext)

        // Re-read active plan in case a beforeCompaction hook updated it.
        let preservedPlan = try await planStore.currentPlan(for: sessionID)
        let artifactPaths = collectArtifactPaths(
            prior: currentCompaction?.artifactPaths ?? [],
            events: eventsToCompact
        )

        let nextEpochIndex = epochIndex + 1
        let rawSummary = try await summarizer.summarize(
            CompactionInput(
                sessionID: sessionID,
                nextEpochIndex: nextEpochIndex,
                previousSummary: currentCompaction?.summaryText,
                eventsToSummarize: eventsToCompact,
                preservedPlan: preservedPlan,
                artifactPaths: artifactPaths,
                maxSummaryCharacters: configuration.maxSummaryCharacters
            )
        )
        let redactedSummary = redactor?.redact(rawSummary) ?? rawSummary

        let trailingEvents = Array(epochEvents[(boundaryIndex + 1)...])
        let provisionalEvent = CompactionEpochEvent(
            epochIndex: nextEpochIndex,
            coveredThroughEventID: boundaryEvent.id,
            summaryText: redactedSummary,
            preservedPlan: preservedPlan,
            artifactPaths: artifactPaths,
            estimatedTokensBefore: estimatedTokensBefore,
            estimatedTokensAfter: 0
        )
        let updatedVolatileState = VolatileRuntimeState(
            workingDirectory: workingDirectory,
            workspaceBinding: workspaceBinding,
            activePlan: preservedPlan,
            activeProcesses: activeProcesses,
            ephemeralNotices: ephemeralNotices
        )
        let nextHistoryMessages = await buildEpochMessages(
            compaction: provisionalEvent,
            events: trailingEvents,
            byteSource: byteSource,
            providerCapabilities: providerCapabilities
        )
        let nextFinalMessages = volatileTailInjector.inject(updatedVolatileState, into: nextHistoryMessages)
        let estimatedAfter = estimateTotalInputTokens(
            staticPrefix: staticPrefix,
            messages: nextFinalMessages
        )

        let finalCompactionEvent = CompactionEpochEvent(
            epochIndex: nextEpochIndex,
            coveredThroughEventID: boundaryEvent.id,
            summaryText: redactedSummary,
            preservedPlan: preservedPlan,
            artifactPaths: artifactPaths,
            estimatedTokensBefore: estimatedTokensBefore,
            estimatedTokensAfter: estimatedAfter
        )

        _ = try await sessionStore.append(
            .compactionEpoch(finalCompactionEvent),
            to: sessionID,
            turnID: turnID
        )

        return CompactionExecutionOutcome(
            event: finalCompactionEvent,
            trailingEvents: trailingEvents,
            historyMessages: nextHistoryMessages,
            finalMessages: nextFinalMessages,
            estimatedAfter: estimatedAfter
        )
    }

    // MARK: - Epoch History Reconstruction

    private static func countVisualAttachments(in events: [SessionEventEnvelope]) -> Int {
        var total = 0
        for envelope in events {
            switch envelope.payload {
            case .userTurn(let event):
                for att in event.attachments where att.kind == .image || att.kind == .pdf {
                    total += 1
                }
            case .toolResultBatch(let batch):
                for result in batch.results {
                    for att in result.attachments where att.kind == .image || att.kind == .pdf {
                        total += 1
                    }
                }
            default:
                break
            }
        }
        return total
    }

    private func buildEpochMessages(
        compaction: CompactionEpochEvent?,
        events: [SessionEventEnvelope],
        byteSource: (any AttachmentByteSource)?,
        providerCapabilities: LLMProviderCapabilities
    ) async -> [LLMMessage] {
        var entries: [MultimodalConversationEntry] = []

        if let compaction {
            let handoffText = Self.renderCompactionHandoff(compaction)
            entries.append(
                .rawMessage(
                    LLMMessage(
                        role: .user,
                        blocks: [.text(handoffText)],
                        cacheControl: configuration.enablePromptCaching ? .ephemeral : nil
                    )
                )
            )
        }

        var pendingExpectedToolCallIDs: [ToolCallRecord] = []

        func flushInterruptedToolCallsIfNeeded() {
            guard !pendingExpectedToolCallIDs.isEmpty else { return }
            let syntheticResults = pendingExpectedToolCallIDs.map { call in
                ToolResultRecord(
                    callID: call.callID,
                    toolName: call.toolName,
                    output: "[Turn interrupted before tool result was recorded]",
                    isError: true,
                    errorCode: "turn_interrupted",
                    offloadedPath: nil,
                    durationMilliseconds: 0
                )
            }
            entries.append(.toolResults(syntheticResults))
            pendingExpectedToolCallIDs.removeAll()
        }

        for envelope in events {
            switch envelope.payload {
            case .userTurn(let event):
                flushInterruptedToolCallsIfNeeded()
                entries.append(.userTurn(text: event.text, attachments: event.attachments))

            case .assistantTurn(let event):
                flushInterruptedToolCallsIfNeeded()
                if !event.text.isEmpty || !event.toolCalls.isEmpty || !event.reasoningBlocks.isEmpty {
                    entries.append(
                        .rawMessage(
                            .assistant(
                                text: event.text,
                                reasoningBlocks: event.reasoningBlocks,
                                toolCalls: event.toolCalls
                            )
                        )
                    )
                    if !event.toolCalls.isEmpty {
                        pendingExpectedToolCallIDs = event.toolCalls
                    }
                }

            case .toolResultBatch(let batch):
                if !pendingExpectedToolCallIDs.isEmpty {
                    let returnedIDs = Set(batch.results.map(\.callID))
                    var combined = batch.results
                    for expected in pendingExpectedToolCallIDs where !returnedIDs.contains(expected.callID) {
                        combined.append(
                            ToolResultRecord(
                                callID: expected.callID,
                                toolName: expected.toolName,
                                output: "[Turn interrupted before tool result was recorded]",
                                isError: true,
                                errorCode: "turn_interrupted",
                                offloadedPath: nil,
                                durationMilliseconds: 0
                            )
                        )
                    }
                    entries.append(.toolResults(combined))
                    pendingExpectedToolCallIDs.removeAll()
                } else if !batch.results.isEmpty {
                    entries.append(.toolResults(batch.results))
                }

            case .turnFailed, .turnCancelled:
                flushInterruptedToolCallsIfNeeded()

            case .toolCallBatch, .planUpdated, .runtimeSwitched, .workspaceChanged, .compactionEpoch:
                break
            }
        }

        flushInterruptedToolCallsIfNeeded()

        var messages = await multimodalPipeline.materialize(
            entries: entries,
            mode: .agentWorkspace(),
            policy: MultimodalPolicy(capabilities: providerCapabilities),
            byteSource: byteSource
        )

        // Place a rolling ephemeral cache breakpoint on the latest stable history message
        // strictly BEFORE the trailing volatile turn:
        // - If the epoch ends with `.tool` or `.assistant`, pin that last message (VolatileTailInjector
        //   appends a separate trailing `.user` runtime-context message after it).
        // - If the epoch ends with an unpinned `.user` turn (which receives the volatile tail),
        //   pin the preceding stable history message (`count - 2`) so the entire prior conversation
        //   hits KV-Cache without polluting or splitting the trailing user turn.
        if configuration.enablePromptCaching, !messages.isEmpty {
            let targetIndex: Int?
            if let last = messages.last, last.role == .user, last.cacheControl == nil {
                targetIndex = messages.count >= 2 ? messages.count - 2 : nil
            } else {
                targetIndex = messages.count - 1
            }
            if let idx = targetIndex, messages[idx].cacheControl == nil {
                let target = messages[idx]
                messages[idx] = LLMMessage(
                    role: target.role,
                    blocks: target.blocks,
                    cacheControl: .ephemeral
                )
            }
        }

        return messages
    }

    /// Extracts the active compaction checkpoint (if any) and the trailing uncompacted events
    /// strictly along `activePath`, completely isolated from sibling conversation branches.
    private static func extractCurrentEpoch(
        from activePath: [SessionEventEnvelope]
    ) -> (compaction: CompactionEpochEvent?, events: [SessionEventEnvelope]) {
        guard let latestCompactionEnvelope = activePath.last(where: { $0.payload.eventType == .compactionEpoch }),
              case .compactionEpoch(let compaction) = latestCompactionEnvelope.payload else {
            return (nil, activePath.filter { $0.payload.eventType != .compactionEpoch })
        }

        if let coveredIndex = activePath.firstIndex(where: { $0.id == compaction.coveredThroughEventID }) {
            let tail = activePath[(coveredIndex + 1)...].filter { $0.payload.eventType != .compactionEpoch }
            return (compaction, tail)
        }
        return (compaction, activePath.filter { $0.payload.eventType != .compactionEpoch })
    }

    /// Finds the highest safe event index to compact without dropping the active user turn
    /// or splitting an `.assistantTurn(toolCalls)` from its `.toolResultBatch`.
    private func findSafeCompactionBoundaryIndex(in epochEvents: [SessionEventEnvelope]) -> Int? {
        guard !epochEvents.isEmpty else { return nil }

        // Strategy 1: Preserve the entire active user turn verbatim by compacting strictly before
        // the latest `.userTurn` event whenever earlier history exists in this epoch.
        if let latestUserIndex = epochEvents.lastIndex(where: { $0.payload.eventType == .userTurn }),
           latestUserIndex > 0 {
            let candidateEvents = Array(epochEvents[..<latestUserIndex])
            if let safeIndex = latestBalancedIndex(in: candidateEvents) {
                return safeIndex
            }
        }

        // Strategy 2: Single very long turn with many tool steps crossed the watermark.
        let toolBatchIndices = epochEvents.indices.filter {
            epochEvents[$0].payload.eventType == .toolResultBatch
        }
        if toolBatchIndices.count >= 2 {
            return toolBatchIndices[toolBatchIndices.count - 2]
        }
        if let lastToolBatchIdx = toolBatchIndices.last, lastToolBatchIdx < epochEvents.count - 1 {
            return lastToolBatchIdx
        }

        return nil
    }

    private func latestBalancedIndex(in events: [SessionEventEnvelope]) -> Int? {
        var lastSafeIndex: Int?
        var awaitingToolResults = false

        for (index, envelope) in events.enumerated() {
            switch envelope.payload {
            case .assistantTurn(let turn):
                awaitingToolResults = !turn.toolCalls.isEmpty
                if !awaitingToolResults {
                    lastSafeIndex = index
                }
            case .toolResultBatch:
                awaitingToolResults = false
                lastSafeIndex = index
            case .turnFailed, .turnCancelled:
                awaitingToolResults = false
                lastSafeIndex = index
            default:
                if !awaitingToolResults {
                    lastSafeIndex = index
                }
            }
        }
        return lastSafeIndex
    }

    private func collectArtifactPaths(
        prior: [String],
        events: [SessionEventEnvelope]
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []

        func insert(_ path: String) {
            if seen.insert(path).inserted {
                result.append(path)
            }
        }

        for path in prior { insert(path) }
        for envelope in events {
            switch envelope.payload {
            case .userTurn(let turn):
                for att in turn.attachments { insert(att.path) }
            case .toolResultBatch(let batch):
                for res in batch.results {
                    if let offloaded = res.offloadedPath {
                        insert(offloaded)
                    }
                    for att in res.attachments {
                        insert(att.path)
                    }
                }
            default:
                break
            }
        }

        return result.sorted()
    }

    private func estimateTotalInputTokens(
        staticPrefix: StaticPrefix,
        messages: [LLMMessage]
    ) -> Int {
        tokenEstimator.estimateTokens(for: staticPrefix.systemBlocks)
            + tokenEstimator.estimateTokens(for: staticPrefix.tools)
            + tokenEstimator.estimateTokens(for: messages)
    }

    private static func renderCompactionHandoff(_ event: CompactionEpochEvent) -> String {
        var sections: [String] = [
            "## Session Epoch \(event.epochIndex) Checkpoint",
            event.summaryText,
        ]
        if let plan = event.preservedPlan {
            sections.append(plan.renderForContextTail())
        }
        if !event.artifactPaths.isEmpty {
            let paths = event.artifactPaths.map { "- \($0)" }.joined(separator: "\n")
            sections.append("### Tracked Artifacts & Offloads\n\(paths)")
        }
        return sections.joined(separator: "\n\n")
    }
}
