#if canImport(UIKit)
import CoreGraphics
import CoreText
import MiniRuntimeSPI
import SwiftUI
import UIKit

/// High-performance CoreText incremental dirty-row terminal canvas view.
///
/// Rendering guarantees:
/// - Redraws ONLY rows invalidated by `TerminalBuffer.dirtyRows` (`setNeedsDisplay(rowRect)`).
/// - Coalesces contiguous background spans to minimize `CGContext.fill` calls.
/// - Renders styled text runs via `CTLine` with bold/italic font caching, underline/strikethrough,
///   inverse video, dim alpha, 24-bit TrueColor / xterm-256 / ANSI 16, wide CJK/Emoji 2-column
///   placement, selection highlight overlay, and block/underline/bar cursor.
/// - Supports smooth scrollback pan, double-tap word selection, long-press drag selection,
///   pinch-to-zoom font sizing, and automatic `PTYSize` recalculation on bounds/font change.
@MainActor
public final class TerminalCanvasView: UIView {
    public let controller: TerminalSessionController
    public let inputViewResponder = TerminalInputView(frame: .zero)

    public var theme: TerminalTheme {
        didSet {
            guard oldValue != theme else { return }
            backgroundColor = uiColor(from: theme.background)
            controller.buffer.markAllRowsDirty()
            setNeedsDisplay()
        }
    }

    public private(set) var metrics: TerminalFontMetrics

    /// Lines scrolled upward into scrollback (`0` = live bottom screen).
    public private(set) var scrollOffsetLines: Int = 0
    private var lastObservedScrollbackCount: Int = 0

    private let horizontalInset: CGFloat = 8.0
    private let verticalInset: CGFloat = 6.0

    // Cached CoreText font variants for the current font size.
    private var regularFont: CTFont
    private var boldFont: CTFont
    private var italicFont: CTFont
    private var boldItalicFont: CTFont

    // Gesture tracking
    private var panStartScrollOffset: Int = 0
    private var pinchStartFontSize: CGFloat = TerminalFontMetrics.defaultFontSize
    private var selectionAnchorPoint: TerminalPoint?
    private var lastReportedGridSize: PTYSize?

    public init(
        controller: TerminalSessionController,
        theme: TerminalTheme = .defaultDark,
        fontSize: CGFloat = TerminalFontMetrics.defaultFontSize
    ) {
        self.controller = controller
        self.theme = theme
        let initialMetrics = TerminalFontMetrics(fontSize: fontSize)
        self.metrics = initialMetrics
        self.regularFont = TerminalFontMetrics.makeCTFont(name: initialMetrics.fontName, size: initialMetrics.fontSize, bold: false, italic: false)
        self.boldFont = TerminalFontMetrics.makeCTFont(name: initialMetrics.fontName, size: initialMetrics.fontSize, bold: true, italic: false)
        self.italicFont = TerminalFontMetrics.makeCTFont(name: initialMetrics.fontName, size: initialMetrics.fontSize, bold: false, italic: true)
        self.boldItalicFont = TerminalFontMetrics.makeCTFont(name: initialMetrics.fontName, size: initialMetrics.fontSize, bold: true, italic: true)

        super.init(frame: .zero)

        isOpaque = true
        contentMode = .redraw
        backgroundColor = uiColor(from: theme.background)
        clearsContextBeforeDrawing = false

        addSubview(inputViewResponder)
        wireInputAndController()
        installGestures()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            controller.onBufferDidUpdate = { [weak self] in
                self?.applyDirtyRedraw()
            }
            controller.buffer.markAllRowsDirty()
            setNeedsDisplay()
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        inputViewResponder.frame = .zero
        updateGridSizeIfNeeded()
    }

    // MARK: - Public Controls

    public func focusKeyboard() {
        inputViewResponder.becomeFirstResponder()
    }

    public func dismissKeyboard() {
        inputViewResponder.resignFirstResponder()
    }

    public func setFontSize(_ newSize: CGFloat) {
        let clamped = max(TerminalFontMetrics.minFontSize, min(TerminalFontMetrics.maxFontSize, newSize))
        guard abs(clamped - metrics.fontSize) >= 0.25 else { return }
        metrics = TerminalFontMetrics(fontName: metrics.fontName, fontSize: clamped)
        rebuildFontCache()
        updateGridSizeIfNeeded()
        controller.buffer.markAllRowsDirty()
        setNeedsDisplay()
    }

    public func scrollToBottom() {
        guard scrollOffsetLines != 0 else { return }
        scrollOffsetLines = 0
        controller.buffer.markAllRowsDirty()
        setNeedsDisplay()
    }

    public func copySelectionToPasteboard() {
        let text = controller.buffer.selectedText()
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        controller.buffer.selection = nil
        applyDirtyRedraw()
    }

    public func pasteFromPasteboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        scrollToBottom()
        controller.paste(text)
    }

    /// Invalidates ONLY the dirty row rectangles reported by `TerminalBuffer`.
    public func applyDirtyRedraw() {
        let currentScrollback = controller.buffer.scrollbackCount
        if scrollOffsetLines > 0 && currentScrollback > lastObservedScrollbackCount {
            // Keep the user's reading viewport anchored when new lines arrive while viewing scrollback.
            scrollOffsetLines = min(currentScrollback, scrollOffsetLines + (currentScrollback - lastObservedScrollbackCount))
        }
        lastObservedScrollbackCount = currentScrollback

        if scrollOffsetLines > currentScrollback {
            scrollOffsetLines = currentScrollback
        }

        if scrollOffsetLines > 0 {
            // While viewing scrollback, dirty live-screen rows don't map 1:1 unless scrolled;
            // consume to keep bitmap clean and redraw only if visible viewport is affected.
            let _ = controller.buffer.consumeDirtyRows()
            setNeedsDisplay()
            return
        }

        if controller.buffer.dirtyRows.allDirty {
            _ = controller.buffer.consumeDirtyRows()
            setNeedsDisplay()
            return
        }

        let dirtyIndices = controller.buffer.consumeDirtyRows()
        guard !dirtyIndices.isEmpty else { return }

        for row in dirtyIndices {
            let rect = CGRect(
                x: 0,
                y: verticalInset + CGFloat(row) * metrics.lineHeight,
                width: bounds.width,
                height: metrics.lineHeight
            )
            setNeedsDisplay(rect)
        }
    }

    // MARK: - CoreText Incremental Drawing

    public override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let buffer = controller.buffer
        let bgCG = cgColor(from: theme.background)

        // Fill damaged rect background.
        ctx.setFillColor(bgCG)
        ctx.fill(rect)

        let rows = buffer.rows
        let cols = buffer.columns
        let sbCount = buffer.scrollbackCount
        let effectiveScrollOffset = min(scrollOffsetLines, sbCount)
        let firstAbsoluteRow = sbCount - effectiveScrollOffset

        // Determine the exact range of viewport rows intersecting `rect`.
        let firstVisibleRow = max(0, Int(floor((rect.minY - verticalInset) / metrics.lineHeight)))
        let lastVisibleRow = min(rows - 1, Int(ceil((rect.maxY - verticalInset) / metrics.lineHeight)))
        guard firstVisibleRow <= lastVisibleRow else { return }

        let selection = buffer.selection
        let cursor = buffer.cursor
        let showCursor = (effectiveScrollOffset == 0) && cursor.visible

        ctx.textMatrix = .identity

        for viewRow in firstVisibleRow...lastVisibleRow {
            let absRow = firstAbsoluteRow + viewRow
            guard absRow >= 0 && absRow < buffer.totalLineCount else { continue }
            let line = buffer.line(atAbsoluteRow: absRow)
            let rowY = verticalInset + CGFloat(viewRow) * metrics.lineHeight

            drawRowBackgrounds(
                ctx: ctx,
                line: line,
                cols: cols,
                absRow: absRow,
                rowY: rowY,
                selection: selection
            )

            drawRowGlyphs(
                ctx: ctx,
                line: line,
                cols: cols,
                rowY: rowY
            )

            if showCursor && viewRow == cursor.row {
                drawCursor(ctx: ctx, cursor: cursor, line: line, rowY: rowY)
            }
        }
    }

    private func drawRowBackgrounds(
        ctx: CGContext,
        line: TerminalLine,
        cols: Int,
        absRow: Int,
        rowY: CGFloat,
        selection: TerminalSelection?
    ) {
        let cellW = metrics.cellWidth
        let lineH = metrics.lineHeight
        let limit = min(cols, line.cells.count)

        var col = 0
        while col < limit {
            let cell = line.cells[col]
            let bgRGB = resolvedBackgroundRGB(for: cell.style)
            let isDefaultBG = (bgRGB == theme.background)

            if !isDefaultBG {
                var spanEnd = col + 1
                while spanEnd < limit && resolvedBackgroundRGB(for: line.cells[spanEnd].style) == bgRGB {
                    spanEnd += 1
                }
                let bgRect = CGRect(
                    x: horizontalInset + CGFloat(col) * cellW,
                    y: rowY,
                    width: CGFloat(spanEnd - col) * cellW,
                    height: lineH
                )
                ctx.setFillColor(cgColor(from: bgRGB))
                ctx.fill(bgRect)
                col = spanEnd
            } else {
                col += 1
            }
        }

        // Draw translucent selection overlay if this row intersects the active selection.
        if let selection, absRow >= selection.start.row && absRow <= selection.end.row {
            let selStartCol = (absRow == selection.start.row) ? max(0, selection.start.column) : 0
            let selEndCol = (absRow == selection.end.row) ? min(cols - 1, selection.end.column) : (cols - 1)
            if selStartCol <= selEndCol {
                let selRect = CGRect(
                    x: horizontalInset + CGFloat(selStartCol) * cellW,
                    y: rowY,
                    width: CGFloat(selEndCol - selStartCol + 1) * cellW,
                    height: lineH
                )
                ctx.setFillColor(cgColor(from: theme.selection, alpha: theme.selectionAlpha))
                ctx.fill(selRect)
            }
        }
    }

    private func drawRowGlyphs(
        ctx: CGContext,
        line: TerminalLine,
        cols: Int,
        rowY: CGFloat
    ) {
        let cellW = metrics.cellWidth
        let baselineY = rowY + metrics.ascent + max(0, (metrics.lineHeight - (metrics.ascent + metrics.descent)) * 0.5)
        let limit = min(cols, line.cells.count)

        var col = 0
        while col < limit {
            let cell = line.cells[col]
            if cell.isContinuation || cell.content.isEmpty || cell.style.attributes.contains(.hidden) {
                col += 1
                continue
            }

            // Skip plain spaces unless underlined or struck through.
            if cell.content == " "
                && !cell.style.attributes.contains(.underline)
                && !cell.style.attributes.contains(.strikethrough)
                && cell.style.hyperlinkID == 0 {
                col += 1
                continue
            }

            let style = cell.style
            let isWide = cell.isWideLead

            // Coalesce contiguous narrow ASCII cells sharing identical style into a single CTLine run
            // for maximum CoreText throughput; draw wide/complex grapheme clusters cell-by-cell for exact grid pitch.
            if !isWide && isSimpleASCII(cell.content) {
                var runText = cell.content
                let startCol = col
                col += 1
                while col < limit {
                    let next = line.cells[col]
                    guard !next.isContinuation,
                          !next.isWideLead,
                          next.style == style,
                          isSimpleASCII(next.content) else {
                        break
                    }
                    runText.append(next.content)
                    col += 1
                }
                drawStyledRun(
                    ctx: ctx,
                    text: runText,
                    style: style,
                    startCol: startCol,
                    columnSpan: col - startCol,
                    baselineY: baselineY,
                    rowY: rowY
                )
            } else {
                let span = isWide ? 2 : 1
                drawStyledRun(
                    ctx: ctx,
                    text: cell.content,
                    style: style,
                    startCol: col,
                    columnSpan: span,
                    baselineY: baselineY,
                    rowY: rowY
                )
                col += span
            }
        }
    }

    private func drawStyledRun(
        ctx: CGContext,
        text: String,
        style: TerminalStyle,
        startCol: Int,
        columnSpan: Int,
        baselineY: CGFloat,
        rowY: CGFloat
    ) {
        let fgRGB = resolvedForegroundRGB(for: style)
        let alpha: CGFloat = style.attributes.contains(.dim) ? 0.58 : 1.0
        let fgColor = cgColor(from: fgRGB, alpha: alpha)
        let font = selectFont(for: style.attributes)

        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgColor,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let ctLine = CTLineCreateWithAttributedString(attrStr)

        let x = horizontalInset + CGFloat(startCol) * metrics.cellWidth

        ctx.saveGState()
        // CoreText expects Y-up coordinates while UIView uses Y-down.
        ctx.translateBy(x: x, y: baselineY)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.textPosition = .zero
        CTLineDraw(ctLine, ctx)
        ctx.restoreGState()

        let spanWidth = CGFloat(columnSpan) * metrics.cellWidth
        if style.attributes.contains(.underline) || style.hyperlinkID != 0 {
            ctx.setFillColor(fgColor)
            ctx.fill(CGRect(x: x, y: baselineY + 1.5, width: spanWidth, height: 1.0))
        }
        if style.attributes.contains(.strikethrough) {
            ctx.setFillColor(fgColor)
            ctx.fill(CGRect(x: x, y: rowY + metrics.lineHeight * 0.5, width: spanWidth, height: 1.0))
        }
    }

    private func drawCursor(ctx: CGContext, cursor: TerminalCursor, line: TerminalLine, rowY: CGFloat) {
        guard cursor.column >= 0 && cursor.column < line.cells.count else { return }
        let cell = line.cells[cursor.column]
        let widthCols: CGFloat = cell.isWideLead ? 2.0 : 1.0
        let x = horizontalInset + CGFloat(cursor.column) * metrics.cellWidth
        let width = widthCols * metrics.cellWidth

        ctx.setFillColor(cgColor(from: theme.cursor))
        switch cursor.style {
        case .block:
            let blockRect = CGRect(x: x, y: rowY, width: width, height: metrics.lineHeight)
            ctx.fill(blockRect)
            if !cell.content.isEmpty
                && cell.content != " "
                && !cell.isContinuation
                && !cell.style.attributes.contains(.hidden) {
                let baselineY = rowY + metrics.ascent + max(0, (metrics.lineHeight - (metrics.ascent + metrics.descent)) * 0.5)
                let attrs: [NSAttributedString.Key: Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String): selectFont(for: cell.style.attributes),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): cgColor(from: theme.cursorText),
                ]
                let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: cell.content, attributes: attrs))
                ctx.saveGState()
                ctx.translateBy(x: x, y: baselineY)
                ctx.scaleBy(x: 1.0, y: -1.0)
                ctx.textPosition = .zero
                CTLineDraw(ctLine, ctx)
                ctx.restoreGState()
            }
        case .underline:
            ctx.fill(CGRect(x: x, y: rowY + metrics.lineHeight - 2.0, width: width, height: 2.0))
        case .bar:
            ctx.fill(CGRect(x: x, y: rowY, width: 2.0, height: metrics.lineHeight))
        }
    }

    // MARK: - Gestures & Interaction

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        tap.require(toFail: doubleTap)
        addGestureRecognizer(doubleTap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        addGestureRecognizer(longPress)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(pinch)
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if controller.buffer.selection != nil {
            controller.buffer.selection = nil
            applyDirtyRedraw()
        }
        focusKeyboard()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        let point = absolutePoint(for: gesture.location(in: self))
        controller.buffer.selection = controller.buffer.wordSelection(at: point)
        applyDirtyRedraw()
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let sbCount = controller.buffer.scrollbackCount
        guard sbCount > 0 else { return }

        switch gesture.state {
        case .began:
            panStartScrollOffset = scrollOffsetLines
        case .changed:
            let translationY = gesture.translation(in: self).y
            let deltaLines = Int(round(translationY / metrics.lineHeight))
            let clamped = max(0, min(sbCount, panStartScrollOffset + deltaLines))
            if clamped != scrollOffsetLines {
                scrollOffsetLines = clamped
                setNeedsDisplay()
            }
        default:
            break
        }
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        let point = absolutePoint(for: gesture.location(in: self))
        switch gesture.state {
        case .began:
            selectionAnchorPoint = point
            controller.buffer.selection = TerminalSelection(anchor: point, focus: point)
            applyDirtyRedraw()
        case .changed:
            if let anchor = selectionAnchorPoint {
                controller.buffer.selection = TerminalSelection(anchor: anchor, focus: point)
                applyDirtyRedraw()
            }
        case .ended, .cancelled:
            selectionAnchorPoint = nil
        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchStartFontSize = metrics.fontSize
        case .changed:
            setFontSize(pinchStartFontSize * gesture.scale)
        default:
            break
        }
    }

    private func absolutePoint(for location: CGPoint) -> TerminalPoint {
        let col = max(0, min(controller.buffer.columns - 1, Int(floor((location.x - horizontalInset) / metrics.cellWidth))))
        let viewRow = max(0, min(controller.buffer.rows - 1, Int(floor((location.y - verticalInset) / metrics.lineHeight))))
        let sbCount = controller.buffer.scrollbackCount
        let effectiveScrollOffset = min(scrollOffsetLines, sbCount)
        let absRow = max(0, min(controller.buffer.totalLineCount - 1, (sbCount - effectiveScrollOffset) + viewRow))
        return TerminalPoint(row: absRow, column: col)
    }

    // MARK: - Wiring & Helpers

    private func wireInputAndController() {
        controller.onBufferDidUpdate = { [weak self] in
            self?.applyDirtyRedraw()
        }

        inputViewResponder.onKey = { [weak self] key, mods in
            guard let self else { return }
            self.scrollToBottom()
            self.controller.sendKey(key, modifiers: mods)
        }

        inputViewResponder.onText = { [weak self] text, mods in
            guard let self else { return }
            self.scrollToBottom()
            self.controller.sendText(text, modifiers: mods)
        }

        inputViewResponder.onCopyRequested = { [weak self] in
            self?.copySelectionToPasteboard()
        }

        inputViewResponder.onPasteRequested = { [weak self] in
            self?.pasteFromPasteboard()
        }
    }

    private func updateGridSizeIfNeeded() {
        guard bounds.width > 0 && bounds.height > 0 else { return }
        let newSize = metrics.gridSize(
            for: bounds.size,
            horizontalInset: horizontalInset,
            verticalInset: verticalInset
        )
        if newSize != lastReportedGridSize {
            lastReportedGridSize = newSize
            controller.resize(to: newSize)
        }
    }

    private func rebuildFontCache() {
        regularFont = TerminalFontMetrics.makeCTFont(name: metrics.fontName, size: metrics.fontSize, bold: false, italic: false)
        boldFont = TerminalFontMetrics.makeCTFont(name: metrics.fontName, size: metrics.fontSize, bold: true, italic: false)
        italicFont = TerminalFontMetrics.makeCTFont(name: metrics.fontName, size: metrics.fontSize, bold: false, italic: true)
        boldItalicFont = TerminalFontMetrics.makeCTFont(name: metrics.fontName, size: metrics.fontSize, bold: true, italic: true)
    }

    private func selectFont(for attrs: TerminalStyleAttributes) -> CTFont {
        let isBold = attrs.contains(.bold)
        let isItalic = attrs.contains(.italic)
        switch (isBold, isItalic) {
        case (false, false): return regularFont
        case (true, false):  return boldFont
        case (false, true):  return italicFont
        case (true, true):   return boldItalicFont
        }
    }

    private func resolvedForegroundRGB(for style: TerminalStyle) -> TerminalRGB {
        if style.attributes.contains(.inverse) {
            return style.background.resolve(with: theme, isForeground: false)
        }
        return style.foreground.resolve(with: theme, isForeground: true)
    }

    private func resolvedBackgroundRGB(for style: TerminalStyle) -> TerminalRGB {
        if style.attributes.contains(.inverse) {
            return style.foreground.resolve(with: theme, isForeground: true)
        }
        return style.background.resolve(with: theme, isForeground: false)
    }

    private func isSimpleASCII(_ s: String) -> Bool {
        var iter = s.utf8.makeIterator()
        guard let b = iter.next(), iter.next() == nil else { return false }
        return b >= 0x20 && b <= 0x7E
    }

    private func cgColor(from rgb: TerminalRGB, alpha: CGFloat = 1.0) -> CGColor {
        UIColor(
            red: rgb.redComponent,
            green: rgb.greenComponent,
            blue: rgb.blueComponent,
            alpha: alpha
        ).cgColor
    }

    private func uiColor(from rgb: TerminalRGB) -> UIColor {
        UIColor(
            red: rgb.redComponent,
            green: rgb.greenComponent,
            blue: rgb.blueComponent,
            alpha: 1.0
        )
    }
}

// MARK: - SwiftUI Bridge

/// Runtime-agnostic SwiftUI wrapper around `TerminalCanvasView`.
public struct TerminalView: UIViewRepresentable {
    public let controller: TerminalSessionController
    public var theme: TerminalTheme
    public var fontSize: CGFloat
    public var autoFocus: Bool

    public init(
        controller: TerminalSessionController,
        theme: TerminalTheme = .defaultDark,
        fontSize: CGFloat = TerminalFontMetrics.defaultFontSize,
        autoFocus: Bool = false
    ) {
        self.controller = controller
        self.theme = theme
        self.fontSize = fontSize
        self.autoFocus = autoFocus
    }

    public func makeUIView(context: Context) -> TerminalCanvasView {
        let view = TerminalCanvasView(controller: controller, theme: theme, fontSize: fontSize)
        if autoFocus {
            DispatchQueue.main.async {
                view.focusKeyboard()
            }
        }
        return view
    }

    public func updateUIView(_ uiView: TerminalCanvasView, context: Context) {
        if uiView.theme != theme {
            uiView.theme = theme
        }
        if abs(uiView.metrics.fontSize - fontSize) >= 0.25 {
            uiView.setFontSize(fontSize)
        }
    }
}
#endif
