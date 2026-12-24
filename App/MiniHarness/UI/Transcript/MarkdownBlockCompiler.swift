import CoreText
import Foundation
import UIKit

// MARK: - Compiled Markdown Block Models (Immutable, Sendable)

enum TableColumnAlignment: Int, Equatable, Sendable {
    case left
    case center
    case right

    var nsTextAlignment: NSTextAlignment {
        switch self {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        }
    }
}

enum RichTextBlockStyle: Equatable, Sendable {
    case paragraph
    case heading(level: Int)
    case listItem(indentLevel: Int, marker: String)
    case blockQuote(depth: Int)
}

struct CompiledTableModel: Equatable, Sendable {
    let columns: [TableColumnAlignment]
    let headerCells: [ImmutableAttributedText]
    let bodyRows: [[ImmutableAttributedText]]

    var columnCount: Int {
        max(
            columns.count,
            headerCells.count,
            bodyRows.map(\.count).max() ?? 0
        )
    }

    var rowCount: Int {
        (headerCells.isEmpty ? 0 : 1) + bodyRows.count
    }
}

struct PlannedTableLayout: Equatable, Sendable {
    let columnWidths: [CGFloat]
    let headerHeight: CGFloat
    let bodyRowHeights: [CGFloat]
    let contentWidth: CGFloat
    let totalHeight: CGFloat
    let needsHorizontalScroll: Bool
}

enum CompiledMarkdownBlock: Equatable, Sendable {
    case richText(id: String, text: ImmutableAttributedText, style: RichTextBlockStyle)
    case codeBlock(
        id: String,
        language: String?,
        code: String,
        highlightedCode: ImmutableAttributedText,
        previewKind: CodeBlockPreviewDetector.Kind?
    )
    case table(id: String, model: CompiledTableModel)
    case mathBlock(id: String, latex: String, size: CGSize)
    case thematicBreak(id: String)

    var id: String {
        switch self {
        case .richText(let id, _, _): return id
        case .codeBlock(let id, _, _, _, _): return id
        case .table(let id, _): return id
        case .mathBlock(let id, _, _): return id
        case .thematicBreak(let id): return id
        }
    }
}

// MARK: - Deterministic 3-Mode GFM Table Column Planner

enum TableColumnPlanner: Sendable {
    static let cellHorizontalPadding: CGFloat = 14
    static let headerVerticalPadding: CGFloat = 11
    static let bodyVerticalPadding: CGFloat = 10
    static let dividerWidth: CGFloat = 0.5
    static let minColumnWidth: CGFloat = 72
    static let minReadableWrapWidth: CGFloat = 96

    static func plan(for model: CompiledTableModel, containerWidth: CGFloat) -> PlannedTableLayout {
        let colCount = max(1, model.columnCount)
        let availableWidth = max(120, containerWidth)
        let totalDividerWidth = dividerWidth * CGFloat(max(0, colCount - 1))
        let maxColumnWidth = max(190, (availableWidth * 0.56).rounded(.down))

        // Measure natural single-line width per column.
        var naturalWidths = Array(repeating: minColumnWidth, count: colCount)

        func measureSingleLineWidth(_ text: NSAttributedString) -> CGFloat {
            guard text.length > 0 else { return minColumnWidth }
            let lines = text.string.components(separatedBy: "\n")
            if lines.count <= 1 {
                let line = CTLineCreateWithAttributedString(text)
                let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                return ceil(width) + cellHorizontalPadding * 2 + 4
            }
            // Multi-line (<br>) cell: measure widest individual line.
            var widest: CGFloat = minColumnWidth
            var offset = 0
            let nsString = text.string as NSString
            while offset < nsString.length {
                let lineRange = nsString.lineRange(for: NSRange(location: offset, length: 0))
                let trimmedLen = lineRange.length
                if trimmedLen > 0 {
                    let sub = text.attributedSubstring(from: NSRange(location: lineRange.location, length: trimmedLen))
                    let line = CTLineCreateWithAttributedString(sub)
                    let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                    widest = max(widest, ceil(width) + cellHorizontalPadding * 2 + 4)
                }
                offset = NSMaxRange(lineRange)
            }
            return widest
        }

        for col in 0..<colCount {
            if col < model.headerCells.count {
                naturalWidths[col] = max(naturalWidths[col], measureSingleLineWidth(model.headerCells[col].storage))
            }
            for row in model.bodyRows where col < row.count {
                naturalWidths[col] = max(naturalWidths[col], measureSingleLineWidth(row[col].storage))
            }
        }

        let naturalTotal = naturalWidths.reduce(0, +) + totalDividerWidth
        let plannedWidths: [CGFloat]
        let needsScroll: Bool

        if naturalTotal <= availableWidth {
            // Mode 1: Compact Fit — distribute extra space cleanly to fill containerWidth.
            let extra = availableWidth - naturalTotal
            let totalNaturalCols = max(1, naturalWidths.reduce(0, +))
            plannedWidths = naturalWidths.map { w in
                (w + extra * (w / totalNaturalCols)).rounded(.down)
            }
            needsScroll = false
        } else {
            // Check if Mode 2 (Balanced Wrap) fits without crushing any column below readable width.
            let usable = max(1, availableWidth - totalDividerWidth)
            let clampedNatural = naturalWidths.map { min($0, maxColumnWidth) }
            let clampedSum = max(1, clampedNatural.reduce(0, +))
            let scaled = clampedNatural.map { max(minColumnWidth, (usable * ($0 / clampedSum)).rounded(.down)) }
            let scaledSum = scaled.reduce(0, +) + totalDividerWidth
            let smallestCol = scaled.min() ?? minColumnWidth

            if scaledSum <= availableWidth + 1 && smallestCol >= minReadableWrapWidth {
                // Mode 2: Balanced Wrap within container width.
                plannedWidths = scaled
                needsScroll = false
            } else {
                // Mode 3: Horizontal Scroll — readable columns without squishing.
                plannedWidths = naturalWidths.map { min(max($0, minReadableWrapWidth), maxColumnWidth).rounded(.up) }
                needsScroll = true
            }
        }

        let contentWidth = max(availableWidth, plannedWidths.reduce(0, +) + totalDividerWidth)

        func measureRowHeight(_ cells: [ImmutableAttributedText], verticalPadding: CGFloat) -> CGFloat {
            var maxH: CGFloat = 20
            for col in 0..<colCount {
                guard col < cells.count, cells[col].length > 0 else { continue }
                let innerWidth = max(24, plannedWidths[col] - cellHorizontalPadding * 2)
                let textHeight = CoreTextMeasure.height(for: cells[col].storage, width: innerWidth)
                maxH = max(maxH, textHeight)
            }
            return ceil(maxH) + verticalPadding * 2
        }

        let headerHeight = model.headerCells.isEmpty ? 0 : measureRowHeight(model.headerCells, verticalPadding: headerVerticalPadding)
        let bodyRowHeights = model.bodyRows.map { measureRowHeight($0, verticalPadding: bodyVerticalPadding) }

        var totalHeight: CGFloat = 0
        if headerHeight > 0 {
            totalHeight += headerHeight
        }
        for (idx, h) in bodyRowHeights.enumerated() {
            if headerHeight > 0 || idx > 0 {
                totalHeight += dividerWidth
            }
            totalHeight += h
        }

        return PlannedTableLayout(
            columnWidths: plannedWidths,
            headerHeight: headerHeight,
            bodyRowHeights: bodyRowHeights,
            contentWidth: contentWidth,
            totalHeight: ceil(totalHeight) + 2, // outer hairline border safety
            needsHorizontalScroll: needsScroll
        )
    }
}

// MARK: - CoreText Exact Synchronous Measurement (Pixel-Matched to UITextView)

enum CoreTextMeasure {
    static func height(for attributedString: NSAttributedString, width: CGFloat) -> CGFloat {
        guard attributedString.length > 0, width > 1 else { return 0 }
        let framesetter = CTFramesetterCreateWithAttributedString(attributedString)
        let constraint = CGSize(width: width, height: .greatestFiniteMagnitude)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            constraint,
            nil
        )
        return ceil(suggested.height)
    }

    static func size(for attributedString: NSAttributedString, maxWidth: CGFloat) -> CGSize {
        guard attributedString.length > 0, maxWidth > 1 else { return .zero }
        let framesetter = CTFramesetterCreateWithAttributedString(attributedString)
        let constraint = CGSize(width: maxWidth, height: .greatestFiniteMagnitude)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            constraint,
            nil
        )
        return CGSize(width: ceil(min(suggested.width, maxWidth)), height: ceil(suggested.height))
    }
}

// MARK: - Incremental Streaming Block Splitter

/// Splits live streaming Markdown into immutable closed prefix chunks + 1 active tail chunk
/// so completed paragraphs, headings, closed code fences, and tables never re-parse during streaming.
enum StreamingMarkdownSplitter: Sendable {
    struct SplitResult: Equatable, Sendable {
        let committedChunks: [String]
        let activeTailChunk: String
    }

    static func split(_ raw: String) -> SplitResult {
        guard !raw.isEmpty else {
            return SplitResult(committedChunks: [], activeTailChunk: "")
        }

        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var committed: [String] = []
        var currentLines: [String] = []

        var inFence = false
        var fenceChar: Character = "`"
        var fenceLen = 3
        var inDisplayMath = false
        var inTable = false

        func flushCommitted() {
            let chunk = currentLines.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty {
                committed.append(chunk)
            }
            currentLines.removeAll(keepingCapacity: true)
        }

        for idx in lines.indices {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isLastLine = (idx == lines.count - 1)

            if inFence {
                currentLines.append(line)
                let count = trimmed.prefix(while: { $0 == fenceChar }).count
                if count >= fenceLen && trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty {
                    inFence = false
                    if !isLastLine {
                        flushCommitted()
                    }
                }
                continue
            }

            if inDisplayMath {
                currentLines.append(line)
                if trimmed == "$$" || (trimmed.hasSuffix("$$") && trimmed.count > 2) {
                    inDisplayMath = false
                    if !isLastLine {
                        flushCommitted()
                    }
                }
                continue
            }

            // Opening fenced code block
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if !currentLines.isEmpty {
                    flushCommitted()
                }
                fenceChar = trimmed.first!
                fenceLen = trimmed.prefix(while: { $0 == fenceChar }).count
                inFence = true
                inTable = false
                currentLines.append(line)
                continue
            }

            // Display math fence $$
            if trimmed == "$$" {
                if !currentLines.isEmpty {
                    flushCommitted()
                }
                inDisplayMath = true
                inTable = false
                currentLines.append(line)
                continue
            }

            // Single-line display math $$...$$
            if trimmed.hasPrefix("$$") && trimmed.hasSuffix("$$") && trimmed.count > 4 {
                if !currentLines.isEmpty {
                    flushCommitted()
                }
                currentLines.append(line)
                if !isLastLine {
                    flushCommitted()
                }
                continue
            }

            // Blank line outside fences/math commits the completed preceding block.
            if trimmed.isEmpty {
                inTable = false
                if !currentLines.isEmpty && !isLastLine {
                    flushCommitted()
                } else {
                    currentLines.append(line)
                }
                continue
            }

            // Track table continuity so rows stay grouped in one chunk.
            if trimmed.contains("|") && (trimmed.hasPrefix("|") || trimmed.hasSuffix("|")) {
                inTable = true
            } else if inTable {
                inTable = false
                flushCommitted()
            }

            currentLines.append(line)
        }

        let tail = currentLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // If everything flushed except nothing in tail, keep the last committed chunk as active
        // only when the stream doesn't end with a double newline.
        if tail.isEmpty && !committed.isEmpty && !normalized.hasSuffix("\n\n") {
            let last = committed.removeLast()
            return SplitResult(committedChunks: committed, activeTailChunk: last)
        }

        return SplitResult(committedChunks: committed, activeTailChunk: tail)
    }
}

// MARK: - Background Markdown Block Compiler (Foundation cmark-gfm + Bounded NSCache)

/// Compiles Markdown strings into flat, immutable `[CompiledMarkdownBlock]` arrays using
/// Apple Foundation's native C `cmark-gfm` parser (`AttributedString(markdown:)`) + native
/// Swift syntax highlighting + `SwiftUIMath` template image rasterization.
final class MarkdownBlockCompiler: @unchecked Sendable {
    static let shared = MarkdownBlockCompiler()

    private final class BlocksBox: NSObject {
        let blocks: [CompiledMarkdownBlock]
        init(_ blocks: [CompiledMarkdownBlock]) {
            self.blocks = blocks
        }
    }

    private let cache: NSCache<NSString, BlocksBox> = {
        let cache = NSCache<NSString, BlocksBox>()
        cache.countLimit = 400
        return cache
    }()

    private init() {}

    /// Synchronous cache lookup (O(1), zero parsing).
    func cachedBlocks(for raw: String, baseURL: URL?) -> [CompiledMarkdownBlock]? {
        let key = Self.cacheKey(raw: raw, baseURL: baseURL)
        return cache.object(forKey: key)?.blocks
    }

    /// Compiles Markdown into blocks on the caller's executor (safe on background threads).
    /// When the markdown contains `$` LaTeX math, hydrates `SwiftUIMath` images on `@MainActor`.
    func compile(
        raw: String,
        idPrefix: String,
        baseURL: URL?,
        cacheResult: Bool
    ) async -> [CompiledMarkdownBlock] {
        let key = Self.cacheKey(raw: raw, baseURL: baseURL)
        if cacheResult, let cached = cache.object(forKey: key) {
            return Self.rekey(cached.blocks, idPrefix: idPrefix)
        }

        let parsed = await Task.detached(priority: .userInitiated) {
            Self.parseOnBackground(raw: raw, idPrefix: idPrefix, baseURL: baseURL)
        }.value

        let hydrated: [CompiledMarkdownBlock]
        if parsed.needsMathHydration {
            hydrated = await Self.hydrateMath(parsed.blocks)
        } else {
            hydrated = parsed.blocks
        }

        if cacheResult {
            cache.setObject(BlocksBox(hydrated), forKey: key)
        }
        return hydrated
    }

    /// Synchronous compile for immediate tail rendering or unit tests (must be called on `@MainActor`
    /// when math hydration is needed).
    @MainActor
    func compileSync(
        raw: String,
        idPrefix: String,
        baseURL: URL?,
        cacheResult: Bool
    ) -> [CompiledMarkdownBlock] {
        let key = Self.cacheKey(raw: raw, baseURL: baseURL)
        if cacheResult, let cached = cache.object(forKey: key) {
            return Self.rekey(cached.blocks, idPrefix: idPrefix)
        }

        let parsed = Self.parseOnBackground(raw: raw, idPrefix: idPrefix, baseURL: baseURL)
        let finalBlocks = parsed.needsMathHydration
            ? Self.hydrateMathSync(parsed.blocks)
            : parsed.blocks

        if cacheResult {
            cache.setObject(BlocksBox(finalBlocks), forKey: key)
        }
        return finalBlocks
    }

    /// Batch pre-warms persisted messages on a background task so upward scrolling always hits cache.
    func prewarm(messages: [(text: String, baseURL: URL?)]) async {
        for entry in messages where !entry.text.isEmpty {
            let key = Self.cacheKey(raw: entry.text, baseURL: entry.baseURL)
            if cache.object(forKey: key) != nil { continue }
            _ = await compile(
                raw: entry.text,
                idPrefix: "prewarm",
                baseURL: entry.baseURL,
                cacheResult: true
            )
        }
    }

    func removeAll() {
        cache.removeAllObjects()
    }

    // MARK: - Private Cache Key & Rekeying

    private static func cacheKey(raw: String, baseURL: URL?) -> NSString {
        let base = baseURL?.absoluteString ?? ""
        return "\(base)\u{0}\(raw)" as NSString
    }

    private static func rekey(_ blocks: [CompiledMarkdownBlock], idPrefix: String) -> [CompiledMarkdownBlock] {
        blocks.enumerated().map { idx, block in
            let newID = "\(idPrefix)-b\(idx)"
            switch block {
            case .richText(_, let text, let style):
                return .richText(id: newID, text: text, style: style)
            case .codeBlock(_, let lang, let code, let highlighted, let previewKind):
                return .codeBlock(id: newID, language: lang, code: code, highlightedCode: highlighted, previewKind: previewKind)
            case .table(_, let model):
                return .table(id: newID, model: model)
            case .mathBlock(_, let latex, let size):
                return .mathBlock(id: newID, latex: latex, size: size)
            case .thematicBreak:
                return .thematicBreak(id: newID)
            }
        }
    }

    // MARK: - Background C cmark-gfm AST Walking

    private struct RawParseOutput: Sendable {
        let blocks: [CompiledMarkdownBlock]
        let needsMathHydration: Bool
    }

    private static func parseOnBackground(
        raw: String,
        idPrefix: String,
        baseURL: URL?
    ) -> RawParseOutput {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return RawParseOutput(blocks: [], needsMathHydration: false)
        }

        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        var attributed = (try? AttributedString(markdown: raw, options: options, baseURL: baseURL))
            ?? AttributedString(raw)

        normalizeInlineLineBreaks(&attributed)

        var blocks: [CompiledMarkdownBlock] = []
        var needsMath = false
        var blockCounter = 0

        func nextID() -> String {
            let id = "\(idPrefix)-b\(blockCounter)"
            blockCounter += 1
            return id
        }

        func appendRichText(
            slice: AttributedSubstring,
            style: RichTextBlockStyle,
            baseFont: UIFont,
            textColor: UIColor,
            lineSpacing: CGFloat,
            kern: CGFloat = 0,
            alignment: NSTextAlignment = .natural
        ) {
            let rawText = String(slice.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { return }

            // Standalone display math block: $$...$$
            if case .paragraph = style,
               rawText.hasPrefix("$$"),
               rawText.hasSuffix("$$"),
               rawText.count > 4 {
                let latex = String(rawText.dropFirst(2).dropLast(2))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !latex.isEmpty {
                    needsMath = true
                    blocks.append(.mathBlock(id: nextID(), latex: latex, size: CGSize(width: 120, height: 32)))
                    return
                }
            }

            let (nsAttr, hasInlineMath) = buildNSAttributedString(
                from: slice,
                baseFont: baseFont,
                textColor: textColor,
                lineSpacing: lineSpacing,
                kern: kern,
                alignment: alignment
            )
            if hasInlineMath {
                needsMath = true
            }
            if nsAttr.length > 0 {
                blocks.append(.richText(id: nextID(), text: ImmutableAttributedText(nsAttr), style: style))
            }
        }

        func walkBlocks(in slice: AttributedSubstring, parent: PresentationIntent.IntentType?, listDepth: Int, quoteDepth: Int) {
            let segments = topLevelSegments(in: slice, parent: parent)
            for seg in segments {
                let sub = slice[seg.range]
                guard let intent = seg.intent else {
                    appendRichText(
                        slice: sub,
                        style: quoteDepth > 0 ? .blockQuote(depth: quoteDepth) : .paragraph,
                        baseFont: ChatTranscriptTheme.bodyFont(),
                        textColor: quoteDepth > 0 ? ChatTranscriptTheme.secondaryText : ChatTranscriptTheme.primaryText,
                        lineSpacing: ChatTranscriptTheme.bodyLineSpacing
                    )
                    continue
                }

                switch intent.kind {
                case .paragraph:
                    appendRichText(
                        slice: sub,
                        style: quoteDepth > 0 ? .blockQuote(depth: quoteDepth) : .paragraph,
                        baseFont: quoteDepth > 0
                            ? UIFont.systemFont(ofSize: ChatTranscriptTheme.bodyFontSize * 0.95)
                            : ChatTranscriptTheme.bodyFont(),
                        textColor: quoteDepth > 0 ? ChatTranscriptTheme.secondaryText : ChatTranscriptTheme.primaryText,
                        lineSpacing: ChatTranscriptTheme.bodyLineSpacing
                    )

                case .header(let level):
                    let headingColor = (level >= 6) ? ChatTranscriptTheme.secondaryText : ChatTranscriptTheme.primaryText
                    appendRichText(
                        slice: sub,
                        style: .heading(level: level),
                        baseFont: ChatTranscriptTheme.headingFont(level: level),
                        textColor: headingColor,
                        lineSpacing: 3.0,
                        kern: ChatTranscriptTheme.headingKern(level: level)
                    )

                case .codeBlock(let languageHint):
                    var code = String(sub.characters)
                    if code.hasSuffix("\n") {
                        code.removeLast()
                    }
                    let trimmedLang = languageHint?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedLang?.lowercased() == "math" {
                        let latex = code.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !latex.isEmpty {
                            needsMath = true
                            blocks.append(.mathBlock(id: nextID(), latex: latex, size: CGSize(width: 120, height: 32)))
                        }
                    } else {
                        let highlighted = CodeSyntaxHighlighter.highlight(code: code, language: trimmedLang)
                        let previewKind = CodeBlockPreviewDetector.detect(language: trimmedLang, code: code)
                        blocks.append(
                            .codeBlock(
                                id: nextID(),
                                language: trimmedLang,
                                code: code,
                                highlightedCode: highlighted,
                                previewKind: previewKind
                            )
                        )
                    }

                case .thematicBreak:
                    blocks.append(.thematicBreak(id: nextID()))

                case .blockQuote:
                    walkBlocks(in: sub, parent: intent, listDepth: listDepth, quoteDepth: quoteDepth + 1)

                case .unorderedList, .orderedList:
                    let isOrdered: Bool = {
                        if case .orderedList = intent.kind { return true }
                        return false
                    }()
                    let itemSegments = topLevelSegments(in: sub, parent: intent)
                    for itemSeg in itemSegments {
                        let itemSub = sub[itemSeg.range]
                        let marker: String
                        if let itemIntent = itemSeg.intent, case .listItem(let ordinal) = itemIntent.kind {
                            if isOrdered {
                                marker = "\(ordinal)."
                            } else {
                                let bullets = ["•", "◦", "▪"]
                                marker = bullets[min(listDepth, bullets.count - 1)]
                            }
                            let innerSegments = topLevelSegments(in: itemSub, parent: itemIntent)
                            var emittedFirstParagraph = false
                            for inner in innerSegments {
                                let innerSub = itemSub[inner.range]
                                if let innerIntent = inner.intent {
                                    switch innerIntent.kind {
                                    case .paragraph where !emittedFirstParagraph:
                                        emittedFirstParagraph = true
                                        appendRichText(
                                            slice: innerSub,
                                            style: .listItem(indentLevel: listDepth, marker: marker),
                                            baseFont: ChatTranscriptTheme.bodyFont(),
                                            textColor: ChatTranscriptTheme.primaryText,
                                            lineSpacing: ChatTranscriptTheme.bodyLineSpacing
                                        )
                                    case .unorderedList, .orderedList:
                                        walkBlocks(in: innerSub, parent: itemIntent, listDepth: listDepth + 1, quoteDepth: quoteDepth)
                                    default:
                                        walkBlocks(in: innerSub, parent: itemIntent, listDepth: listDepth, quoteDepth: quoteDepth)
                                    }
                                } else if !emittedFirstParagraph {
                                    emittedFirstParagraph = true
                                    appendRichText(
                                        slice: innerSub,
                                        style: .listItem(indentLevel: listDepth, marker: marker),
                                        baseFont: ChatTranscriptTheme.bodyFont(),
                                        textColor: ChatTranscriptTheme.primaryText,
                                        lineSpacing: ChatTranscriptTheme.bodyLineSpacing
                                    )
                                }
                            }
                        } else {
                            walkBlocks(in: itemSub, parent: intent, listDepth: listDepth, quoteDepth: quoteDepth)
                        }
                    }

                case .table(let columns):
                    let alignments: [TableColumnAlignment] = columns.map { col in
                        switch col.alignment {
                        case .left: return .left
                        case .center: return .center
                        case .right: return .right
                        @unknown default: return .left
                        }
                    }
                    let (tableModel, tableHasMath) = parseTable(in: sub, tableIntent: intent, alignments: alignments)
                    if tableHasMath {
                        needsMath = true
                    }
                    if tableModel.rowCount > 0 {
                        blocks.append(.table(id: nextID(), model: tableModel))
                    }

                default:
                    walkBlocks(in: sub, parent: intent, listDepth: listDepth, quoteDepth: quoteDepth)
                }
            }
        }

        walkBlocks(
            in: attributed[attributed.startIndex..<attributed.endIndex],
            parent: nil,
            listDepth: 0,
            quoteDepth: 0
        )

        return RawParseOutput(blocks: blocks, needsMathHydration: needsMath)
    }

    // MARK: - Table Extraction

    private static func parseTable(
        in slice: AttributedSubstring,
        tableIntent: PresentationIntent.IntentType,
        alignments: [TableColumnAlignment]
    ) -> (CompiledTableModel, Bool) {
        var headerCells: [ImmutableAttributedText] = []
        var bodyRows: [[ImmutableAttributedText]] = []
        var hasMath = false

        let rowSegments = topLevelSegments(in: slice, parent: tableIntent)
        for rowSeg in rowSegments {
            guard let rowIntent = rowSeg.intent else { continue }
            let rowSub = slice[rowSeg.range]
            let isHeader: Bool
            switch rowIntent.kind {
            case .tableHeaderRow:
                isHeader = true
            case .tableRow:
                isHeader = false
            default:
                continue
            }

            let cellSegments = topLevelSegments(in: rowSub, parent: rowIntent)
            var cellsByCol: [Int: ImmutableAttributedText] = [:]
            var maxCol = max(0, alignments.count - 1)

            for (fallbackIdx, cellSeg) in cellSegments.enumerated() {
                let colIndex: Int
                if let cellIntent = cellSeg.intent, case .tableCell(let idx) = cellIntent.kind {
                    colIndex = idx
                } else {
                    colIndex = fallbackIdx
                }
                maxCol = max(maxCol, colIndex)

                let alignment = (colIndex < alignments.count) ? alignments[colIndex].nsTextAlignment : .left
                let (cellAttr, cellHasMath) = buildNSAttributedString(
                    from: rowSub[cellSeg.range],
                    baseFont: ChatTranscriptTheme.tableCellFont(isHeader: isHeader),
                    textColor: isHeader ? ChatTranscriptTheme.secondaryText : ChatTranscriptTheme.primaryText,
                    lineSpacing: ChatTranscriptTheme.tableCellLineSpacing,
                    kern: 0,
                    alignment: alignment
                )
                if cellHasMath { hasMath = true }
                cellsByCol[colIndex] = ImmutableAttributedText(cellAttr)
            }

            let colCount = max(alignments.count, maxCol + 1)
            let emptyCell = ImmutableAttributedText(NSAttributedString())
            let orderedRow = (0..<colCount).map { cellsByCol[$0] ?? emptyCell }
            if isHeader {
                headerCells = orderedRow
            } else {
                bodyRows.append(orderedRow)
            }
        }

        return (CompiledTableModel(columns: alignments, headerCells: headerCells, bodyRows: bodyRows), hasMath)
    }

    // MARK: - PresentationIntent Hierarchy Segmentation

    private struct IntentSegment {
        let intent: PresentationIntent.IntentType?
        let range: Range<AttributedString.Index>
    }

    private static func intentBefore(
        _ parent: PresentationIntent.IntentType?,
        in presentationIntent: PresentationIntent?
    ) -> PresentationIntent.IntentType? {
        guard let components = presentationIntent?.components, !components.isEmpty else {
            return nil
        }
        guard let parent else {
            return components.last
        }
        guard let idx = components.firstIndex(of: parent), idx > 0 else {
            return nil
        }
        return components[idx - 1]
    }

    private static func topLevelSegments(
        in slice: AttributedSubstring,
        parent: PresentationIntent.IntentType?
    ) -> [IntentSegment] {
        var result: [IntentSegment] = []
        var currentIntent: PresentationIntent.IntentType?
        var currentStart: AttributedString.Index?
        var currentEnd: AttributedString.Index?

        for run in slice.runs {
            let nextIntent = intentBefore(parent, in: run.presentationIntent)
            if currentStart == nil {
                currentIntent = nextIntent
                currentStart = run.range.lowerBound
                currentEnd = run.range.upperBound
            } else if nextIntent == currentIntent {
                currentEnd = run.range.upperBound
            } else {
                if let start = currentStart, let end = currentEnd {
                    result.append(IntentSegment(intent: currentIntent, range: start..<end))
                }
                currentIntent = nextIntent
                currentStart = run.range.lowerBound
                currentEnd = run.range.upperBound
            }
        }
        if let start = currentStart, let end = currentEnd {
            result.append(IntentSegment(intent: currentIntent, range: start..<end))
        }
        return result
    }

    // MARK: - Inline AttributedString → NSAttributedString Conversion

    private static let inlineMathMarkerKey = NSAttributedString.Key("MiniHarnessInlineMathLaTeX")
    private static let inlineMathFontSizeKey = NSAttributedString.Key("MiniHarnessInlineMathFontSize")

    private static func buildNSAttributedString(
        from slice: AttributedSubstring,
        baseFont: UIFont,
        textColor: UIColor,
        lineSpacing: CGFloat,
        kern: CGFloat = 0,
        alignment: NSTextAlignment
    ) -> (NSAttributedString, Bool) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping

        let output = NSMutableAttributedString()
        var foundInlineMath = false

        for run in slice.runs {
            let text = String(slice[run.range].characters)
            guard !text.isEmpty else { continue }

            let inline = run.inlinePresentationIntent ?? []
            let isCode = inline.contains(.code)
            let isBold = inline.contains(.stronglyEmphasized)
            let isItalic = inline.contains(.emphasized)
            let isStrike = inline.contains(.strikethrough)

            var attrs: [NSAttributedString.Key: Any] = [
                .paragraphStyle: paragraph,
            ]
            if kern != 0 {
                attrs[.kern] = kern
            }

            if isCode {
                attrs[.font] = ChatTranscriptTheme.inlineCodeFont(baseSize: baseFont.pointSize)
                attrs[.foregroundColor] = ChatTranscriptTheme.inlineCodeText
                attrs[ChatTranscriptTheme.inlineCodePillKey] = true
            } else {
                attrs[.font] = ChatTranscriptTheme.font(with: baseFont, bold: isBold, italic: isItalic)
                if let link = run.link {
                    attrs[.link] = link
                    attrs[.foregroundColor] = ChatTranscriptTheme.link
                } else if isStrike {
                    attrs[.foregroundColor] = ChatTranscriptTheme.secondaryText
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                } else {
                    attrs[.foregroundColor] = textColor
                }
            }

            if !isCode && run.link == nil && text.contains("$") {
                let segments = splitInlineMathSegments(in: text)
                for seg in segments {
                    switch seg {
                    case .plain(let plainText):
                        output.append(NSAttributedString(string: plainText, attributes: attrs))
                    case .math(let latex):
                        foundInlineMath = true
                        var mathAttrs = attrs
                        mathAttrs[inlineMathMarkerKey] = latex
                        mathAttrs[inlineMathFontSizeKey] = baseFont.pointSize
                        output.append(NSAttributedString(string: latex, attributes: mathAttrs))
                    }
                }
            } else {
                output.append(NSAttributedString(string: text, attributes: attrs))
            }
        }

        // Trim trailing newlines produced by Markdown block boundaries.
        while output.length > 0 && output.string.hasSuffix("\n") {
            output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
        }

        return (output, foundInlineMath)
    }

    // MARK: - Inline `$...$` Scanner (Avoids Currency like `$100` & Escaped `\$`)

    private enum InlineSegment {
        case plain(String)
        case math(String)
    }

    private static func splitInlineMathSegments(in text: String) -> [InlineSegment] {
        var result: [InlineSegment] = []
        let chars = Array(text)
        let n = chars.count
        var plainBuffer = ""
        var i = 0

        while i < n {
            if chars[i] == "\\" && i + 1 < n && chars[i + 1] == "$" {
                plainBuffer.append("$")
                i += 2
                continue
            }
            if chars[i] == "$" {
                // Skip `$$` (display math handled at block level) or `$ ` (leading space = currency)
                if i + 1 < n && (chars[i + 1] == "$" || chars[i + 1] == " " || chars[i + 1] == "\t") {
                    plainBuffer.append("$")
                    i += 1
                    continue
                }
                // Find closing unescaped `$` on same line without trailing space before `$`
                var j = i + 1
                var closing: Int?
                while j < n {
                    if chars[j] == "\n" { break }
                    if chars[j] == "\\" && j + 1 < n {
                        j += 2
                        continue
                    }
                    if chars[j] == "$" {
                        if j > i + 1 && chars[j - 1] != " " && chars[j - 1] != "\t" {
                            // Reject pure currency pair like "$10 and $20" if next char is digit
                            let afterIsDigit = (j + 1 < n && chars[j + 1].isNumber)
                            if !afterIsDigit {
                                closing = j
                            }
                        }
                        break
                    }
                    j += 1
                }
                if let end = closing {
                    let latex = String(chars[(i + 1)..<end])
                    if !plainBuffer.isEmpty {
                        result.append(.plain(plainBuffer))
                        plainBuffer.removeAll(keepingCapacity: true)
                    }
                    result.append(.math(latex))
                    i = end + 1
                    continue
                }
            }
            plainBuffer.append(chars[i])
            i += 1
        }

        if !plainBuffer.isEmpty {
            result.append(.plain(plainBuffer))
        }
        return result
    }

    // MARK: - `<br>` Normalization (Strictly Skipping Code Blocks & Inline Code)

    private static func normalizeInlineLineBreaks(_ attributed: inout AttributedString) {
        let rawString = String(attributed.characters)
        guard rawString.contains("<br") || rawString.contains("<BR") else { return }

        var replacements: [Range<AttributedString.Index>] = []

        for run in attributed.runs {
            if let inlineIntent = run.inlinePresentationIntent, inlineIntent.contains(.code) {
                continue
            }
            if let intent = run.presentationIntent,
               intent.components.contains(where: {
                   if case .codeBlock = $0.kind { return true }
                   return false
               }) {
                continue
            }

            let slice = String(attributed[run.range].characters)
            guard slice.contains("<br") || slice.contains("<BR") else { continue }

            var searchStart = slice.startIndex
            while searchStart < slice.endIndex,
                  let tagRange = slice.range(
                      of: #"<br\s*/?>"#,
                      options: [.regularExpression, .caseInsensitive],
                      range: searchStart..<slice.endIndex
                  ) {
                let startOffset = slice.distance(from: slice.startIndex, to: tagRange.lowerBound)
                let endOffset = slice.distance(from: slice.startIndex, to: tagRange.upperBound)
                let attrStart = attributed.index(run.range.lowerBound, offsetByCharacters: startOffset)
                let attrEnd = attributed.index(run.range.lowerBound, offsetByCharacters: endOffset)
                replacements.append(attrStart..<attrEnd)
                searchStart = tagRange.upperBound
            }
        }

        for range in replacements.reversed() {
            attributed.characters.replaceSubrange(range, with: "\n")
        }
    }

    // MARK: - MainActor SwiftUIMath Template Hydration (Cached Once Per Unique Formula)

    @MainActor
    private static func hydrateMath(_ blocks: [CompiledMarkdownBlock]) -> [CompiledMarkdownBlock] {
        hydrateMathSync(blocks)
    }

    @MainActor
    private static func hydrateMathSync(_ blocks: [CompiledMarkdownBlock]) -> [CompiledMarkdownBlock] {
        let rasterizer = MathFormulaRasterizer.shared

        func hydrateText(_ input: ImmutableAttributedText) -> ImmutableAttributedText {
            let mutable = NSMutableAttributedString(attributedString: input.storage)
            var rangesToReplace: [(NSRange, String, CGFloat, [NSAttributedString.Key: Any])] = []

            mutable.enumerateAttribute(
                inlineMathMarkerKey,
                in: NSRange(location: 0, length: mutable.length),
                options: []
            ) { value, range, _ in
                guard let latex = value as? String else { return }
                let fontSize = (mutable.attribute(inlineMathFontSizeKey, at: range.location, effectiveRange: nil) as? CGFloat)
                    ?? ChatTranscriptTheme.bodyFontSize
                var preserved = mutable.attributes(at: range.location, effectiveRange: nil)
                preserved.removeValue(forKey: inlineMathMarkerKey)
                preserved.removeValue(forKey: inlineMathFontSizeKey)
                rangesToReplace.append((range, latex, fontSize, preserved))
            }

            guard !rangesToReplace.isEmpty else { return input }

            for (range, latex, fontSize, preservedAttrs) in rangesToReplace.reversed() {
                if let attachment = rasterizer.inlineAttachment(for: latex, fontSize: fontSize) {
                    let attachStr = NSMutableAttributedString(attachment: attachment)
                    attachStr.addAttributes(preservedAttrs, range: NSRange(location: 0, length: attachStr.length))
                    mutable.replaceCharacters(in: range, with: attachStr)
                } else {
                    mutable.removeAttribute(inlineMathMarkerKey, range: range)
                    mutable.removeAttribute(inlineMathFontSizeKey, range: range)
                }
            }
            return ImmutableAttributedText(mutable)
        }

        return blocks.map { block in
            switch block {
            case .richText(let id, let text, let style):
                return .richText(id: id, text: hydrateText(text), style: style)
            case .table(let id, let model):
                let newHeader = model.headerCells.map(hydrateText)
                let newBody = model.bodyRows.map { $0.map(hydrateText) }
                return .table(
                    id: id,
                    model: CompiledTableModel(columns: model.columns, headerCells: newHeader, bodyRows: newBody)
                )
            case .mathBlock(let id, let latex, let fallbackSize):
                let size = rasterizer.render(latex: latex, style: .display, fontSize: 19)?.size ?? fallbackSize
                return .mathBlock(id: id, latex: latex, size: size)
            case .codeBlock, .thematicBreak:
                return block
            }
        }
    }
}
