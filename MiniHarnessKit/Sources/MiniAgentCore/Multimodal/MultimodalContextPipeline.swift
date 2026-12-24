import Foundation
import MiniRuntimeSPI

// MARK: - Multimodal Context Mode & Policy

public enum MultimodalContextMode: Sendable, Equatable {
    /// Agent Workspace / Subagent mode: runtime tools (`fs_read`, `shell_exec`) exist,
    /// so text/code attachments stay as path + metadata references (unless `inlineSmallTextBytes > 0`)
    /// while image/PDF attachments are materialized inline AND keep their POSIX path for tool manipulation.
    case agentWorkspace(inlineSmallTextBytes: Int = 0)

    /// Pure Chat mode: no filesystem tools exist, so text/code attachments MUST be inlined into the prompt
    /// within strict byte caps alongside inline images and PDFs.
    case pureChat(
        maxTextFileBytes: Int = 65_536,
        maxTotalTextBytesPerMessage: Int = 131_072
    )

    public var isAgentWorkspace: Bool {
        if case .agentWorkspace = self { return true }
        return false
    }
}

public struct MultimodalPolicy: Sendable, Equatable {
    public let capabilities: LLMProviderCapabilities
    /// Hard upper bound on visual items (images / scanned PDF pages) materialized in a single request.
    /// In Agent mode, discrete Epoch Compaction (`ContextEngineConfiguration.maxImagesPerEpoch`)
    /// triggers BEFORE this cap to protect KV-Cache stability.
    public let hardMaxVisualItemsPerRequest: Int
    /// Total raw binary media bytes ceiling across a single request (default 18 MiB raw ≈ 24 MiB base64)
    /// to prevent HTTP 413 Payload Too Large errors on multi-image + PDF turns.
    public let maxTotalMediaBytesPerRequest: Int

    public init(
        capabilities: LLMProviderCapabilities,
        hardMaxVisualItemsPerRequest: Int = 20,
        maxTotalMediaBytesPerRequest: Int = 18 * 1_024 * 1_024
    ) {
        self.capabilities = capabilities
        self.hardMaxVisualItemsPerRequest = max(1, hardMaxVisualItemsPerRequest)
        self.maxTotalMediaBytesPerRequest = max(512 * 1_024, maxTotalMediaBytesPerRequest)
    }
}

// MARK: - Unified Turn Input for Multimodal Materialization

public enum MultimodalConversationEntry: Sendable, Equatable {
    case rawMessage(LLMMessage)
    case userTurn(text: String, attachments: [AttachmentDescriptor], cacheControl: LLMCacheControl? = nil)
    case toolResults([ToolResultRecord], cacheControl: LLMCacheControl? = nil)
}

// MARK: - MultimodalContextPipeline (Shared by ContextEngine & PureChatEngine)

/// Single shared multimodal materializer turning lightweight `AttachmentDescriptor` references
/// (from both user turns and tool results) into deterministic `LLMMessage` wire blocks.
///
/// Guarantees:
/// 1. Content-addressed caching by `sha256` -> byte-identical base64 across steps & zero SSH re-downloads.
/// 2. SHA-256 verification on cache miss -> never silently injects a later overwritten file into an earlier turn.
/// 3. Cumulative request media byte budget -> automatic compact image fallback / PDF text fallback to prevent HTTP 413.
/// 4. Graceful capability degradation when `supportsVision == false` or `supportsNativePDF == false`.
public struct MultimodalContextPipeline: Sendable {
    public let mediaCache: ContentAddressedMediaCache

    public init(mediaCache: ContentAddressedMediaCache = ContentAddressedMediaCache()) {
        self.mediaCache = mediaCache
    }

    /// Materializes a full conversation sequence into provider-agnostic `LLMMessage`s.
    public func materialize(
        entries: [MultimodalConversationEntry],
        mode: MultimodalContextMode,
        policy: MultimodalPolicy,
        byteSource: (any AttachmentByteSource)?
    ) async -> [LLMMessage] {
        // Pass 1: Assign deterministic slot IDs to all visual/PDF attachments across the conversation.
        var allVisualSlots: [VisualSlotKey] = []
        for (entryIdx, entry) in entries.enumerated() {
            switch entry {
            case .rawMessage:
                break
            case .userTurn(_, let attachments, _):
                for (attIdx, att) in attachments.enumerated() where att.kind == .image || att.kind == .pdf {
                    allVisualSlots.append(VisualSlotKey(entryIndex: entryIdx, subIndex: 0, attachmentIndex: attIdx))
                }
            case .toolResults(let results, _):
                for (resIdx, res) in results.enumerated() {
                    for (attIdx, att) in res.attachments.enumerated() where att.kind == .image || att.kind == .pdf {
                        allVisualSlots.append(VisualSlotKey(entryIndex: entryIdx, subIndex: resIdx, attachmentIndex: attIdx))
                    }
                }
            }
        }

        let allowedSlots: Set<VisualSlotKey>
        if allVisualSlots.count <= policy.hardMaxVisualItemsPerRequest {
            allowedSlots = Set(allVisualSlots)
        } else {
            // Hard fallback only when compaction is disabled or a single turn exceeds API ceiling.
            allowedSlots = Set(allVisualSlots.suffix(policy.hardMaxVisualItemsPerRequest))
        }

        var remainingMediaBytes = policy.maxTotalMediaBytesPerRequest
        var remainingVisualItems = policy.hardMaxVisualItemsPerRequest

        // Pass 2: Materialize entries in chronological order.
        var outputMessages: [LLMMessage] = []
        outputMessages.reserveCapacity(entries.count)

        for (entryIdx, entry) in entries.enumerated() {
            switch entry {
            case .rawMessage(let msg):
                outputMessages.append(msg)

            case .userTurn(let text, let attachments, let cacheControl):
                let parts = await materializeUserTurnParts(
                    entryIndex: entryIdx,
                    text: text,
                    attachments: attachments,
                    allowedSlots: allowedSlots,
                    remainingVisualItems: &remainingVisualItems,
                    remainingMediaBytes: &remainingMediaBytes,
                    mode: mode,
                    policy: policy,
                    byteSource: byteSource
                )
                outputMessages.append(LLMMessage.user(parts: parts, cacheControl: cacheControl))

            case .toolResults(let results, let cacheControl):
                var blocks: [LLMToolResultBlock] = []
                blocks.reserveCapacity(results.count)
                for (resIdx, record) in results.enumerated() {
                    let block = await materializeToolResultBlock(
                        entryIndex: entryIdx,
                        resultIndex: resIdx,
                        record: record,
                        allowedSlots: allowedSlots,
                        remainingVisualItems: &remainingVisualItems,
                        remainingMediaBytes: &remainingMediaBytes,
                        policy: policy,
                        byteSource: byteSource
                    )
                    blocks.append(block)
                }
                outputMessages.append(LLMMessage.toolResultBlocks(blocks, cacheControl: cacheControl))
            }
        }

        return outputMessages
    }

    // MARK: - User Turn Materialization

    private func materializeUserTurnParts(
        entryIndex: Int,
        text: String,
        attachments: [AttachmentDescriptor],
        allowedSlots: Set<VisualSlotKey>,
        remainingVisualItems: inout Int,
        remainingMediaBytes: inout Int,
        mode: MultimodalContextMode,
        policy: MultimodalPolicy,
        byteSource: (any AttachmentByteSource)?
    ) async -> [LLMContentPart] {
        var parts: [LLMContentPart] = []
        var textSections: [String] = []
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty {
            textSections.append(text)
        }

        if attachments.isEmpty {
            return [.text(text)]
        }

        // In Agent mode, always preserve a concise canonical path list so the model can still
        // pass original files to `fs_read`, `shell_exec`, or Python scripts.
        if mode.isAgentWorkspace {
            let listing = attachments.map { att in
                "- \(att.path) (\(att.promptMetadataSummary))"
            }.joined(separator: "\n")
            textSections.append("Attachments:\n\(listing)")
        }

        var remainingInlineTextBytes: Int
        let perFileTextCap: Int
        switch mode {
        case .agentWorkspace(let smallCap):
            perFileTextCap = max(0, smallCap)
            remainingInlineTextBytes = max(0, smallCap * 4)
        case .pureChat(let maxFile, let maxTotal):
            perFileTextCap = max(0, maxFile)
            remainingInlineTextBytes = max(0, maxTotal)
        }

        var mediaParts: [LLMContentPart] = []
        var extraNotices: [String] = []

        for (attIdx, att) in attachments.enumerated() {
            switch att.kind {
            case .image:
                let key = VisualSlotKey(entryIndex: entryIndex, subIndex: 0, attachmentIndex: attIdx)
                let resolved = await resolveImageAttachment(
                    att,
                    isAllowedByWindow: allowedSlots.contains(key),
                    isAgentMode: mode.isAgentWorkspace,
                    remainingVisualItems: &remainingVisualItems,
                    remainingMediaBytes: &remainingMediaBytes,
                    policy: policy,
                    byteSource: byteSource
                )
                switch resolved {
                case .image(let img):
                    mediaParts.append(.image(img))
                case .notice(let note):
                    extraNotices.append(note)
                }

            case .pdf:
                let key = VisualSlotKey(entryIndex: entryIndex, subIndex: 0, attachmentIndex: attIdx)
                let resolved = await resolvePDFAttachment(
                    att,
                    isAllowedByWindow: allowedSlots.contains(key),
                    isAgentMode: mode.isAgentWorkspace,
                    remainingVisualItems: &remainingVisualItems,
                    remainingMediaBytes: &remainingMediaBytes,
                    policy: policy,
                    byteSource: byteSource
                )
                for part in resolved {
                    if case .text(let s) = part {
                        extraNotices.append(s)
                    } else {
                        mediaParts.append(part)
                    }
                }

            case .text:
                if perFileTextCap > 0, remainingInlineTextBytes > 0, let byteSource {
                    let cap = min(perFileTextCap, remainingInlineTextBytes)
                    if let inlined = await inlineTextAttachment(att, maxBytes: cap, byteSource: byteSource) {
                        extraNotices.append(inlined.rendered)
                        remainingInlineTextBytes = max(0, remainingInlineTextBytes - inlined.consumedBytes)
                    } else if !mode.isAgentWorkspace {
                        extraNotices.append("[Attachment unavailable: \(att.filename) (\(att.promptMetadataSummary))]")
                    }
                } else if !mode.isAgentWorkspace {
                    extraNotices.append("[Attached text file omitted due to inline text budget: \(att.filename) (\(att.promptMetadataSummary))]")
                }

            case .audio, .video, .binary:
                if !mode.isAgentWorkspace {
                    extraNotices.append("[Attached file: \(att.filename) (\(att.promptMetadataSummary)) — binary/media type is not directly readable in Pure Chat]")
                }
            }
        }

        if !extraNotices.isEmpty {
            textSections.append(extraNotices.joined(separator: "\n\n"))
        }

        let combinedText = textSections.joined(separator: "\n\n")
        if !combinedText.isEmpty {
            parts.append(.text(combinedText))
        } else if mediaParts.isEmpty {
            parts.append(.text("Please inspect the attached files."))
        }
        parts.append(contentsOf: mediaParts)
        return parts
    }

    // MARK: - Tool Result Materialization

    private func materializeToolResultBlock(
        entryIndex: Int,
        resultIndex: Int,
        record: ToolResultRecord,
        allowedSlots: Set<VisualSlotKey>,
        remainingVisualItems: inout Int,
        remainingMediaBytes: inout Int,
        policy: MultimodalPolicy,
        byteSource: (any AttachmentByteSource)?
    ) async -> LLMToolResultBlock {
        var parts: [LLMContentPart] = []
        var textOutput = record.output
        var mediaParts: [LLMContentPart] = []
        var notices: [String] = []

        for (attIdx, att) in record.attachments.enumerated() {
            switch att.kind {
            case .image:
                let key = VisualSlotKey(entryIndex: entryIndex, subIndex: resultIndex, attachmentIndex: attIdx)
                let resolved = await resolveImageAttachment(
                    att,
                    isAllowedByWindow: allowedSlots.contains(key),
                    isAgentMode: true,
                    remainingVisualItems: &remainingVisualItems,
                    remainingMediaBytes: &remainingMediaBytes,
                    policy: policy,
                    byteSource: byteSource
                )
                switch resolved {
                case .image(let img):
                    mediaParts.append(.image(img))
                case .notice(let note):
                    notices.append(note)
                }

            case .pdf:
                let key = VisualSlotKey(entryIndex: entryIndex, subIndex: resultIndex, attachmentIndex: attIdx)
                let resolved = await resolvePDFAttachment(
                    att,
                    isAllowedByWindow: allowedSlots.contains(key),
                    isAgentMode: true,
                    remainingVisualItems: &remainingVisualItems,
                    remainingMediaBytes: &remainingMediaBytes,
                    policy: policy,
                    byteSource: byteSource
                )
                for part in resolved {
                    if case .text(let s) = part {
                        notices.append(s)
                    } else {
                        mediaParts.append(part)
                    }
                }

            default:
                break
            }
        }

        if !notices.isEmpty {
            let suffix = notices.joined(separator: "\n")
            textOutput = textOutput.isEmpty ? suffix : "\(textOutput)\n\(suffix)"
        }
        if !textOutput.isEmpty || mediaParts.isEmpty {
            parts.append(.text(textOutput))
        }
        parts.append(contentsOf: mediaParts)

        return LLMToolResultBlock(
            callID: record.callID,
            toolName: record.toolName,
            isError: record.isError,
            errorCode: record.errorCode,
            parts: parts
        )
    }

    // MARK: - Single Attachment Resolution (Image / PDF / Text)

    private struct VisualSlotKey: Hashable {
        let entryIndex: Int
        let subIndex: Int
        let attachmentIndex: Int
    }

    private enum ResolvedImageOutcome {
        case image(LLMImageContent)
        case notice(String)
    }

    private func resolveImageAttachment(
        _ att: AttachmentDescriptor,
        isAllowedByWindow: Bool,
        isAgentMode: Bool,
        remainingVisualItems: inout Int,
        remainingMediaBytes: inout Int,
        policy: MultimodalPolicy,
        byteSource: (any AttachmentByteSource)?
    ) async -> ResolvedImageOutcome {
        guard policy.capabilities.supportsVision else {
            let hint = isAgentMode ? " (\(att.path))" : ""
            return .notice("[Image omitted: active model does not support vision — \(att.filename)\(hint)]")
        }
        guard isAllowedByWindow, remainingVisualItems > 0 else {
            let suffix = isAgentMode ? " — call fs_read('\(att.path)') to re-inspect" : ""
            return .notice("[Earlier image omitted to stay within visual budget: \(att.filename)\(suffix)]")
        }

        // Choose compact profile automatically when remaining media budget is tight.
        let preferredProfile: ImageNormalizationProfile = (remainingMediaBytes < 4 * 1_024 * 1_024)
            ? .compact
            : .standard

        // 1. Fast path: Content-addressed cache hit by `sha256` (zero disk/SFTP read!).
        if let sha = att.sha256,
           let cached = await mediaCache.cachedImage(sha256: sha, profile: preferredProfile) {
            let approxBytes = (cached.dataBase64.utf8.count * 3) / 4
            if approxBytes <= remainingMediaBytes {
                remainingVisualItems -= 1
                remainingMediaBytes -= approxBytes
                return .image(cached.withSourcePath(att.path))
            }
            if preferredProfile != .compact,
               let compactCached = await mediaCache.cachedImage(sha256: sha, profile: .compact) {
                let compactBytes = (compactCached.dataBase64.utf8.count * 3) / 4
                if compactBytes <= remainingMediaBytes {
                    remainingVisualItems -= 1
                    remainingMediaBytes -= compactBytes
                    return .image(compactCached.withSourcePath(att.path))
                }
            }
        }

        // 2. Fallback: Read from AttachmentByteSource (with SHA-256 staleness verification!).
        guard let byteSource else {
            return .notice("[Image unavailable: no storage reader for \(att.filename)]")
        }

        let rawData: Data
        do {
            rawData = try await byteSource.readBytes(
                at: att.path,
                maxBytes: AttachmentIngestor.maxVisionInputBytes
            )
        } catch {
            return .notice("[Image unavailable: \(att.filename) — \(error.localizedDescription)]")
        }

        let actualSHA = AttachmentIngestor.sha256Hex(of: rawData)
        if let expectedSHA = att.sha256, expectedSHA.lowercased() != actualSHA.lowercased() {
            let hint = isAgentMode ? "; see later turn or re-read via fs_read('\(att.path)')" : ""
            return .notice("[Image at \(att.filename) was later modified on disk\(hint)]")
        }

        // Check cache again now that we know `actualSHA` (covers legacy records where `att.sha256 == nil`).
        if att.sha256 == nil,
           let cached = await mediaCache.cachedImage(sha256: actualSHA, profile: preferredProfile) {
            let approxBytes = (cached.dataBase64.utf8.count * 3) / 4
            if approxBytes <= remainingMediaBytes {
                remainingVisualItems -= 1
                remainingMediaBytes -= approxBytes
                return .image(cached.withSourcePath(att.path))
            }
        }

        // Normalize image (try preferred profile first, then compact if needed for request byte cap).
        let profilesToTry: [ImageNormalizationProfile] = (preferredProfile == .compact)
            ? [.compact]
            : [.standard, .compact]

        for profile in profilesToTry {
            guard let normalized = try? AttachmentIngestor.normalizeImage(
                from: rawData,
                profile: profile,
                sourcePath: att.path
            ) else {
                return .notice("[Image could not be decoded: \(att.filename)]")
            }
            await mediaCache.storeImage(normalized, sha256: actualSHA, profile: profile)
            let approxBytes = (normalized.dataBase64.utf8.count * 3) / 4
            if approxBytes <= remainingMediaBytes {
                remainingVisualItems -= 1
                remainingMediaBytes -= approxBytes
                return .image(normalized)
            }
        }

        return .notice("[Image omitted due to per-request media payload size limit: \(att.filename)]")
    }

    private func resolvePDFAttachment(
        _ att: AttachmentDescriptor,
        isAllowedByWindow: Bool,
        isAgentMode: Bool,
        remainingVisualItems: inout Int,
        remainingMediaBytes: inout Int,
        policy: MultimodalPolicy,
        byteSource: (any AttachmentByteSource)?
    ) async -> [LLMContentPart] {
        // Resolve original PDF bytes (cache first for zero SSH re-download, else byteSource).
        var rawPDF: Data?
        if let sha = att.sha256 {
            rawPDF = await mediaCache.cachedOriginalPDFBytes(sha256: sha)
        }

        let maxPDFRead = max(AttachmentIngestor.maxNativeInlinePDFBytes, AttachmentIngestor.maxVisionInputBytes)
        if rawPDF == nil, let byteSource {
            if let loaded = try? await byteSource.readBytes(at: att.path, maxBytes: maxPDFRead) {
                let actualSHA = AttachmentIngestor.sha256Hex(of: loaded)
                if let expectedSHA = att.sha256, expectedSHA.lowercased() != actualSHA.lowercased() {
                    let hint = isAgentMode ? "; re-read if needed" : ""
                    return [.text("[PDF '\(att.filename)' was later modified on disk\(hint)]")]
                }
                rawPDF = loaded
                if loaded.count <= AttachmentIngestor.maxNativeInlinePDFBytes {
                    await mediaCache.storeOriginalPDFBytes(loaded, sha256: actualSHA)
                }
            }
        }

        let effectiveSHA = att.sha256 ?? rawPDF.map(AttachmentIngestor.sha256Hex(of:))

        // Path A: Native PDF document block (Anthropic Messages / OpenAI Responses) when within caps.
        if policy.capabilities.supportsNativePDF,
           isAllowedByWindow,
           remainingVisualItems > 0,
           let rawPDF,
           rawPDF.count <= min(policy.capabilities.maxInlinePDFBytes, remainingMediaBytes) {
            var fallbackText: String?
            if let effectiveSHA,
               let cachedPrepared = await mediaCache.cachedPDF(sha256: effectiveSHA, includeRasterPages: false) {
                fallbackText = cachedPrepared.extractedText.isEmpty ? nil : cachedPrepared.extractedText
            } else if let prepared = try? AttachmentIngestor.preparePDF(from: rawPDF, sourcePath: att.path, rasterizeScannedPages: false) {
                if let effectiveSHA {
                    await mediaCache.storePDF(prepared, sha256: effectiveSHA, includeRasterPages: false)
                }
                fallbackText = prepared.extractedText.isEmpty ? nil : prepared.extractedText
            }
            remainingVisualItems -= 1
            remainingMediaBytes -= rawPDF.count
            return [
                .document(
                    LLMDocumentContent(
                        filename: att.filename,
                        mimeType: "application/pdf",
                        dataBase64: rawPDF.base64EncodedString(),
                        extractedTextFallback: fallbackText,
                        sourcePath: att.path
                    )
                )
            ]
        }

        // Path B: Extracted text fallback (+ scanned page rasterization for OpenAI Chat Completions).
        let wantsRaster = policy.capabilities.supportsVision && isAllowedByWindow && remainingVisualItems > 0
        var prepared: PreparedPDFContent?
        if let effectiveSHA {
            prepared = await mediaCache.cachedPDF(sha256: effectiveSHA, includeRasterPages: wantsRaster)
        }
        if prepared == nil, let rawPDF {
            if let extracted = try? AttachmentIngestor.preparePDF(
                from: rawPDF,
                sourcePath: att.path,
                rasterizeScannedPages: wantsRaster,
                rasterProfile: (remainingMediaBytes < 4 * 1_024 * 1_024) ? .compact : .standard
            ) {
                prepared = extracted
                if let effectiveSHA {
                    await mediaCache.storePDF(extracted, sha256: effectiveSHA, includeRasterPages: wantsRaster)
                }
            }
        }

        guard let prepared else {
            return [.text("[PDF unavailable: \(att.filename) (\(att.promptMetadataSummary))]")]
        }

        var parts: [LLMContentPart] = []
        if !prepared.extractedText.isEmpty {
            parts.append(
                .text("<attached_pdf name=\"\(att.filename)\" pages=\"\(prepared.pageCount)\">\n\(prepared.extractedText)\n</attached_pdf>")
            )
        }
        if prepared.isLikelyScanned && wantsRaster && !prepared.rasterizedPages.isEmpty {
            var includedPages = 0
            for pageImage in prepared.rasterizedPages {
                guard remainingVisualItems > 0 else { break }
                let approxBytes = (pageImage.dataBase64.utf8.count * 3) / 4
                guard approxBytes <= remainingMediaBytes else { break }
                remainingVisualItems -= 1
                remainingMediaBytes -= approxBytes
                includedPages += 1
                parts.append(.image(pageImage))
            }
            if includedPages > 0 {
                parts.insert(
                    .text("[Scanned PDF '\(att.filename)' (\(prepared.pageCount) pages): rendered first \(includedPages) page(s) as images below]"),
                    at: 0
                )
            }
        }
        if parts.isEmpty {
            parts.append(.text("[PDF '\(att.filename)' (\(prepared.pageCount) pages) contains no extractable text]"))
        }
        return parts
    }

    private func inlineTextAttachment(
        _ att: AttachmentDescriptor,
        maxBytes: Int,
        byteSource: any AttachmentByteSource
    ) async -> (rendered: String, consumedBytes: Int)? {
        // Read up to maxBytes + 4 KiB so we know whether truncation occurred without reading giant files.
        let readCap = min(Int(AttachmentIngestor.maxIngestFileBytes), maxBytes + 4_096)
        guard let rawData = try? await byteSource.readBytes(at: att.path, maxBytes: readCap) else {
            return nil
        }
        guard !rawData.contains(0x00),
              let fullText = String(data: rawData, encoding: .utf8) else {
            return nil
        }
        let truncated = fullText.utf8.count > maxBytes
        let body = truncated
            ? AttachmentIngestor.truncateUTF8(fullText, maxBytes: maxBytes) + "\n...[truncated at \(AttachmentDescriptor.formatByteCount(Int64(maxBytes)))]"
            : fullText
        let header = "<attached_file name=\"\(att.filename)\" mime=\"\(att.mimeType)\" bytes=\"\(rawData.count)\">"
        let rendered = "\(header)\n\(body)\n</attached_file>"
        return (rendered, body.utf8.count)
    }
}
