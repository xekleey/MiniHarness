import Foundation
import MiniRuntimeSPI

// MARK: - Bounded O(1) Ring Buffer

/// Fixed-capacity ring buffer providing O(1) append/eviction and random-access indexing
/// without `Array.removeFirst()` O(N) element shifting.
internal struct BoundedRingBuffer<Element: Sendable>: Sendable {
    private var storage: [Element?]
    private var head: Int = 0
    public private(set) var count: Int = 0
    public private(set) var capacity: Int

    public init(capacity: Int) {
        let cap = max(0, capacity)
        self.capacity = cap
        self.storage = Array(repeating: nil, count: cap)
    }

    public var isEmpty: Bool { count == 0 }

    public mutating func append(_ element: Element) {
        guard capacity > 0 else { return }
        if count < capacity {
            let index = (head + count) % capacity
            storage[index] = element
            count += 1
        } else {
            storage[head] = element
            head = (head + 1) % capacity
        }
    }

    public mutating func popLast() -> Element? {
        guard count > 0, capacity > 0 else { return nil }
        let lastIndex = (head + count - 1) % capacity
        let element = storage[lastIndex]
        storage[lastIndex] = nil
        count -= 1
        return element
    }

    public subscript(index: Int) -> Element {
        precondition(index >= 0 && index < count, "RingBuffer index out of bounds")
        return storage[(head + index) % capacity]!
    }

    public mutating func removeAll(keepingCapacity: Bool = true) {
        head = 0
        count = 0
        if keepingCapacity {
            for i in 0..<storage.count {
                storage[i] = nil
            }
        } else {
            storage = Array(repeating: nil, count: capacity)
        }
    }

    /// Adjusts capacity dynamically (e.g. under iOS memory pressure), retaining the most recent lines.
    public mutating func resize(newCapacity: Int) {
        let clamped = max(0, newCapacity)
        if clamped == capacity {
            return
        }
        guard clamped > 0 else {
            capacity = 0
            head = 0
            count = 0
            storage = []
            return
        }
        let retainCount = min(count, clamped)
        let startOffset = count - retainCount
        var nextStorage: [Element?] = Array(repeating: nil, count: clamped)
        for i in 0..<retainCount {
            nextStorage[i] = self[startOffset + i]
        }
        storage = nextStorage
        capacity = clamped
        head = 0
        count = retainCount
    }
}

// MARK: - Dirty Row Bitmap

/// Compact bitset tracking which visible screen rows require incremental CoreText redraw.
public struct DirtyRowBitmap: Sendable, Equatable {
    private var words: [UInt64]
    public private(set) var rowCount: Int
    public private(set) var allDirty: Bool = true

    public init(rowCount: Int) {
        let count = max(1, rowCount)
        self.rowCount = count
        self.words = Array(repeating: ~UInt64(0), count: (count + 63) / 64)
        self.allDirty = true
    }

    public mutating func resize(rowCount: Int) {
        let count = max(1, rowCount)
        self.rowCount = count
        self.words = Array(repeating: ~UInt64(0), count: (count + 63) / 64)
        self.allDirty = true
    }

    public mutating func markDirty(row: Int) {
        guard row >= 0 && row < rowCount else { return }
        words[row >> 6] |= (UInt64(1) << UInt64(row & 63))
    }

    public mutating func markDirty(range: ClosedRange<Int>) {
        let lower = max(0, range.lowerBound)
        let upper = min(rowCount - 1, range.upperBound)
        guard lower <= upper else { return }
        for row in lower...upper {
            words[row >> 6] |= (UInt64(1) << UInt64(row & 63))
        }
    }

    public mutating func markAllDirty() {
        for i in 0..<words.count {
            words[i] = ~UInt64(0)
        }
        allDirty = true
    }

    public func isDirty(row: Int) -> Bool {
        guard row >= 0 && row < rowCount else { return false }
        if allDirty { return true }
        return (words[row >> 6] & (UInt64(1) << UInt64(row & 63))) != 0
    }

    public var hasDirtyRows: Bool {
        if allDirty { return true }
        for word in words where word != 0 {
            return true
        }
        return false
    }

    /// Returns all currently dirty row indices in ascending order and clears the bitmap.
    public mutating func consumeDirtyRows() -> IndexSet {
        var result = IndexSet()
        if allDirty {
            result.insert(integersIn: 0..<rowCount)
        } else {
            for wordIndex in 0..<words.count {
                var word = words[wordIndex]
                while word != 0 {
                    let bit = word.trailingZeroBitCount
                    let row = (wordIndex << 6) + bit
                    if row < rowCount {
                        result.insert(row)
                    }
                    word &= word - 1
                }
            }
        }
        clearAll()
        return result
    }

    public mutating func clearAll() {
        for i in 0..<words.count {
            words[i] = 0
        }
        allDirty = false
    }
}

// MARK: - TerminalBuffer

/// Runtime-agnostic VT100/xterm terminal grid engine supporting:
/// - Bounded O(1) ring scrollback buffer (dynamically shrinkable under memory pressure)
/// - Primary and alternate screen buffers (`?47` / `?1047` / `?1049`)
/// - Dirty-row bitmap for zero-flicker incremental rendering
/// - Wide characters (CJK/Emoji 2-column width), combining marks / ZWJ grapheme extension
/// - Full SGR (16 ANSI / xterm-256 / 24-bit TrueColor / attributes), DECSTBM scroll regions,
///   cursor save/restore, tab stops, OSC title/cwd/hyperlinks, and DSR/DA1 device replies
/// - Soft-wrap-aware text selection and copy extraction across scrollback + screen
public final class TerminalBuffer {
    public static let defaultMaxScrollbackLines = 5_000
    private static let maxHyperlinks = 2_048

    private struct SavedCursorState {
        var row: Int
        var column: Int
        var style: TerminalStyle
        var originMode: Bool
        var autoWrap: Bool
        var pendingWrap: Bool
        var g0LineDrawing: Bool
        var g1LineDrawing: Bool
        var activeCharsetG1: Bool
    }

    private struct ScreenStorage {
        var lines: [TerminalLine]
        var cursor: TerminalCursor
        var savedCursor: SavedCursorState?
        var scrollTop: Int
        var scrollBottom: Int
        var style: TerminalStyle

        init(columns: Int, rows: Int) {
            self.lines = (0..<rows).map { _ in TerminalLine.blank(columns: columns) }
            self.cursor = TerminalCursor(row: 0, column: 0, visible: true, style: .block, pendingWrap: false)
            self.savedCursor = nil
            self.scrollTop = 0
            self.scrollBottom = max(0, rows - 1)
            self.style = .default
        }
    }

    public private(set) var columns: Int
    public private(set) var rows: Int
    public private(set) var modes = TerminalModes()
    public private(set) var title: String = ""
    public private(set) var reportedWorkingDirectory: String?
    public private(set) var dirtyRows: DirtyRowBitmap
    public var selection: TerminalSelection? {
        didSet {
            if oldValue != selection {
                dirtyRows.markAllDirty()
            }
        }
    }

    /// Callback invoked when the terminal must send a synchronous reply back to the PTY
    /// (e.g. DSR `CSI 6 n` cursor position report, DA1 `CSI c` primary device attributes).
    public var onReply: ((Data) -> Void)?
    /// Callback invoked when BEL (`0x07`) is received.
    public var onBell: (() -> Void)?
    /// Callback invoked when OSC 0 / 2 updates the terminal title.
    public var onTitleChange: ((String) -> Void)?

    private var parser = ANSIParser()
    private var primaryScreen: ScreenStorage
    private var alternateScreen: ScreenStorage
    private var scrollback: BoundedRingBuffer<TerminalLine>
    private var tabStops: Set<Int>

    // DEC Special Graphics (G0/G1 line drawing charset)
    private var g0LineDrawing = false
    private var g1LineDrawing = false
    private var activeCharsetG1 = false

    // REP (`CSI n b`) remembers the last printed scalar
    private var lastPrintedScalar: Unicode.Scalar?

    // OSC 8 hyperlink table (1-based IDs; 0 means no hyperlink)
    private var hyperlinkURLByID: [UInt32: String] = [:]
    private var nextHyperlinkID: UInt32 = 1

    public init(
        columns: Int = 80,
        rows: Int = 24,
        maxScrollbackLines: Int = TerminalBuffer.defaultMaxScrollbackLines
    ) {
        let cols = max(1, columns)
        let rws = max(1, rows)
        self.columns = cols
        self.rows = rws
        self.primaryScreen = ScreenStorage(columns: cols, rows: rws)
        self.alternateScreen = ScreenStorage(columns: cols, rows: rws)
        self.scrollback = BoundedRingBuffer(capacity: max(0, maxScrollbackLines))
        self.dirtyRows = DirtyRowBitmap(rowCount: rws)
        self.tabStops = Self.defaultTabStops(columns: cols)
    }

    public convenience init(size: PTYSize, maxScrollbackLines: Int = TerminalBuffer.defaultMaxScrollbackLines) {
        self.init(
            columns: Int(size.columns),
            rows: Int(size.rows),
            maxScrollbackLines: maxScrollbackLines
        )
    }

    // MARK: - Public Read Accessors

    public var size: PTYSize {
        PTYSize(columns: UInt16(clamping: columns), rows: UInt16(clamping: rows))
    }

    public var maxScrollbackLines: Int {
        scrollback.capacity
    }

    /// Number of scrollback lines currently stored (always `0` while alternate screen is active).
    public var scrollbackCount: Int {
        modes.alternateScreenActive ? 0 : scrollback.count
    }

    /// Total addressable lines across `[scrollback..., screen...]`.
    public var totalLineCount: Int {
        scrollbackCount + rows
    }

    public var cursor: TerminalCursor {
        activeScreen.cursor
    }

    public var currentStyle: TerminalStyle {
        activeScreen.style
    }

    public var scrollTop: Int {
        activeScreen.scrollTop
    }

    public var scrollBottom: Int {
        activeScreen.scrollBottom
    }

    /// Returns a visible screen row (`0 ..< rows`).
    public func screenLine(at row: Int) -> TerminalLine {
        precondition(row >= 0 && row < rows, "Screen row \(row) out of bounds 0..<\(rows)")
        return activeScreen.lines[row]
    }

    /// Returns a line in the combined `[scrollback..., screen...]` virtual address space (`0 ..< totalLineCount`).
    public func line(atAbsoluteRow absoluteRow: Int) -> TerminalLine {
        let sbCount = scrollbackCount
        precondition(absoluteRow >= 0 && absoluteRow < sbCount + rows, "Absolute row \(absoluteRow) out of bounds")
        if absoluteRow < sbCount {
            return scrollback[absoluteRow]
        }
        return activeScreen.lines[absoluteRow - sbCount]
    }

    /// Resolves an OSC 8 hyperlink ID attached to a cell's style.
    public func hyperlinkURL(for id: UInt32) -> String? {
        guard id != 0 else { return nil }
        return hyperlinkURLByID[id]
    }

    /// Consumes and clears the dirty-row bitmap.
    public func consumeDirtyRows() -> IndexSet {
        dirtyRows.consumeDirtyRows()
    }

    /// Marks every visible row dirty (e.g. after theme, font, or scroll viewport changes).
    public func markAllRowsDirty() {
        dirtyRows.markAllDirty()
    }

    /// Dynamically updates the scrollback ring capacity (e.g. under iOS Jetsam memory pressure).
    public func setMaxScrollbackLines(_ newLimit: Int) {
        let previousCount = scrollback.count
        scrollback.resize(newCapacity: max(0, newLimit))
        if scrollback.count != previousCount {
            if let sel = selection {
                let evicted = max(0, previousCount - scrollback.count)
                selection = shiftSelectionUp(sel, by: evicted)
            }
            dirtyRows.markAllDirty()
        }
    }

    // MARK: - Feeding Data & Actions

    /// Feeds raw PTY bytes through the embedded `ANSIParser` and applies all actions to the grid.
    public func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        let oldCursorRow = activeScreen.cursor.row
        parser.feed(data) { action in
            apply(action)
        }
        let newCursorRow = activeScreen.cursor.row
        if oldCursorRow != newCursorRow {
            dirtyRows.markDirty(row: oldCursorRow)
            dirtyRows.markDirty(row: newCursorRow)
        }
    }

    /// Convenience UTF-8 string feed helper.
    public func feed(_ text: String) {
        feed(Data(text.utf8))
    }

    /// Flushes any trailing incomplete UTF-8 bytes at stream EOF.
    public func finishStream() {
        parser.finish { action in
            apply(action)
        }
    }

    /// Applies a single decoded `ANSIAction` directly to the buffer.
    public func apply(_ action: ANSIAction) {
        switch action {
        case .print(let scalar):
            printScalar(scalar)
        case .execute(let byte):
            executeC0(byte)
        case .escDispatch(let intermediates, let final):
            handleESC(intermediates: intermediates, final: final)
        case .csiDispatch(let prefix, let params, let intermediates, let final):
            handleCSI(prefix: prefix, params: params, intermediates: intermediates, final: final)
        case .oscDispatch(let command, let payload):
            handleOSC(command: command, payload: payload)
        }
    }

    /// Hard resets the terminal (`RIS`, `ESC c`).
    public func reset() {
        parser.reset()
        modes = TerminalModes()
        primaryScreen = ScreenStorage(columns: columns, rows: rows)
        alternateScreen = ScreenStorage(columns: columns, rows: rows)
        scrollback.removeAll(keepingCapacity: true)
        tabStops = Self.defaultTabStops(columns: columns)
        g0LineDrawing = false
        g1LineDrawing = false
        activeCharsetG1 = false
        lastPrintedScalar = nil
        hyperlinkURLByID.removeAll(keepingCapacity: true)
        nextHyperlinkID = 1
        title = ""
        reportedWorkingDirectory = nil
        selection = nil
        dirtyRows.markAllDirty()
    }

    // MARK: - Resizing

    public func resize(to newSize: PTYSize) {
        resize(columns: Int(newSize.columns), rows: Int(newSize.rows))
    }

    public func resize(columns newColumns: Int, rows newRows: Int) {
        let targetCols = max(1, newColumns)
        let targetRows = max(1, newRows)
        guard targetCols != columns || targetRows != rows else { return }

        resizeScreen(&primaryScreen, toColumns: targetCols, toRows: targetRows, recordScrollback: true)
        resizeScreen(&alternateScreen, toColumns: targetCols, toRows: targetRows, recordScrollback: false)

        columns = targetCols
        rows = targetRows
        tabStops = Self.defaultTabStops(columns: targetCols)
        selection = nil
        dirtyRows.resize(rowCount: targetRows)
    }

    private func resizeScreen(
        _ screen: inout ScreenStorage,
        toColumns newCols: Int,
        toRows newRows: Int,
        recordScrollback: Bool
    ) {
        // 1. Adjust column width of every existing row, preserving wide-char integrity at the right edge.
        for rowIdx in 0..<screen.lines.count {
            var line = screen.lines[rowIdx]
            if line.cells.count > newCols {
                line.cells.removeLast(line.cells.count - newCols)
                // If truncating split a wide character right at the new boundary, blank its lead cell.
                if let last = line.cells.last, last.isWideLead {
                    line.cells[newCols - 1] = TerminalCell.blank(style: last.style)
                }
            } else if line.cells.count < newCols {
                let extra = newCols - line.cells.count
                line.cells.append(contentsOf: repeatElement(TerminalCell.empty, count: extra))
            }
            screen.lines[rowIdx] = line
        }

        // 2. Adjust row count.
        let currentRows = screen.lines.count
        if newRows < currentRows {
            // Shrink height: push excess lines above the cursor into scrollback first, then trim bottom.
            var linesToRemove = currentRows - newRows
            let removableFromTop = min(linesToRemove, screen.cursor.row)
            if removableFromTop > 0 {
                for i in 0..<removableFromTop {
                    if recordScrollback {
                        scrollback.append(screen.lines[i])
                    }
                }
                screen.lines.removeFirst(removableFromTop)
                screen.cursor.row -= removableFromTop
                linesToRemove -= removableFromTop
            }
            if linesToRemove > 0 {
                screen.lines.removeLast(min(linesToRemove, screen.lines.count - 1))
            }
        } else if newRows > currentRows {
            let extraRows = newRows - currentRows
            // Pull back from scrollback on primary screen if available, otherwise append blank lines.
            var restoredFromScrollback = 0
            if recordScrollback {
                var popped: [TerminalLine] = []
                while restoredFromScrollback < extraRows, var prev = scrollback.popLast() {
                    if prev.cells.count > newCols {
                        prev.cells.removeLast(prev.cells.count - newCols)
                        if let last = prev.cells.last, last.isWideLead {
                            prev.cells[newCols - 1] = TerminalCell.blank(style: last.style)
                        }
                    } else if prev.cells.count < newCols {
                        prev.cells.append(contentsOf: repeatElement(TerminalCell.empty, count: newCols - prev.cells.count))
                    }
                    popped.append(prev)
                    restoredFromScrollback += 1
                }
                if !popped.isEmpty {
                    screen.lines.insert(contentsOf: popped.reversed(), at: 0)
                    screen.cursor.row += restoredFromScrollback
                }
            }
            let remainingExtra = extraRows - restoredFromScrollback
            if remainingExtra > 0 {
                for _ in 0..<remainingExtra {
                    screen.lines.append(TerminalLine.blank(columns: newCols))
                }
            }
        }

        // 3. Clamp cursor and reset scroll margins to full screen.
        screen.scrollTop = 0
        screen.scrollBottom = max(0, newRows - 1)
        screen.cursor.row = max(0, min(newRows - 1, screen.cursor.row))
        screen.cursor.column = max(0, min(newCols - 1, screen.cursor.column))
        screen.cursor.pendingWrap = false
    }

    // MARK: - Text Extraction & Selection

    /// Returns the currently selected text (or empty string if no selection is active).
    public func selectedText() -> String {
        guard let selection else { return "" }
        return text(from: selection.start, to: selection.end)
    }

    /// Extracts text between two inclusive absolute points, honoring soft wraps and wide characters.
    public func text(from start: TerminalPoint, to end: TerminalPoint) -> String {
        let total = totalLineCount
        guard total > 0 else { return "" }

        let lo = min(start, end)
        let hi = max(start, end)
        let firstRow = max(0, min(total - 1, lo.row))
        let lastRow = max(0, min(total - 1, hi.row))
        guard firstRow <= lastRow else { return "" }

        var output = ""
        for absRow in firstRow...lastRow {
            let line = line(atAbsoluteRow: absRow)
            let lineLen = line.cells.count
            guard lineLen > 0 else {
                if absRow < lastRow && !line.isWrapped {
                    output.append("\n")
                }
                continue
            }
            let maxCol = min(columns, lineLen) - 1
            let colStart = (absRow == firstRow) ? max(0, min(maxCol, lo.column)) : 0
            let colEnd = (absRow == lastRow) ? max(0, min(maxCol, hi.column)) : maxCol

            var rowText = ""
            if colStart <= colEnd {
                // If selection starts on the trailing continuation cell of a wide char, include its lead cell.
                var effectiveStart = colStart
                if effectiveStart > 0 && line.cells[effectiveStart].isContinuation {
                    effectiveStart -= 1
                }
                for col in effectiveStart...colEnd {
                    let cell = line.cells[col]
                    if cell.isContinuation {
                        continue
                    }
                    rowText.append(cell.content)
                }
            }

            // Trim trailing spaces on hard-newline rows (or the final selected row when selecting full lines),
            // preserving exact spacing on soft-wrapped lines.
            if !line.isWrapped {
                while rowText.last == " " {
                    rowText.removeLast()
                }
            }

            output.append(rowText)
            if absRow < lastRow && !line.isWrapped {
                output.append("\n")
            }
        }
        return output
    }

    /// Computes a word-boundary selection around `point` (for double-tap selection).
    public func wordSelection(at point: TerminalPoint) -> TerminalSelection? {
        let total = totalLineCount
        guard point.row >= 0 && point.row < total && point.column >= 0 && point.column < columns else {
            return nil
        }
        let line = line(atAbsoluteRow: point.row)
        let lineCols = min(columns, line.cells.count)
        guard lineCols > 0 else { return nil }
        var col = min(point.column, lineCols - 1)
        if col > 0 && line.cells[col].isContinuation {
            col -= 1
        }
        guard isWordCell(line.cells[col]) else {
            return TerminalSelection(anchor: point, focus: point)
        }
        var left = col
        while left > 0 {
            let prev = line.cells[left - 1]
            if prev.isContinuation {
                if left >= 2 && isWordCell(line.cells[left - 2]) {
                    left -= 2
                    continue
                }
                break
            }
            if isWordCell(prev) {
                left -= 1
            } else {
                break
            }
        }
        var right = col
        if line.cells[right].isWideLead && right + 1 < lineCols {
            right += 1
        }
        while right + 1 < lineCols {
            let next = line.cells[right + 1]
            if isWordCell(next) {
                right += 1
                if next.isWideLead && right + 1 < lineCols {
                    right += 1
                }
            } else {
                break
            }
        }
        return TerminalSelection(
            anchor: TerminalPoint(row: point.row, column: left),
            focus: TerminalPoint(row: point.row, column: right)
        )
    }

    private func isWordCell(_ cell: TerminalCell) -> Bool {
        guard !cell.content.isEmpty, cell.content != " " else { return false }
        for scalar in cell.content.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return false
            }
            switch scalar {
            case "(", ")", "[", "]", "{", "}", "<", ">", "'", "\"", "`", ";", ",", "|", "&":
                return false
            default:
                continue
            }
        }
        return true
    }

    /// Returns the plain trimmed text of all visible screen rows joined by `\n` (useful for inspection and tests).
    public func visibleScreenText() -> String {
        var result: [String] = []
        result.reserveCapacity(rows)
        for row in 0..<rows {
            var lineText = ""
            for cell in activeScreen.lines[row].cells where !cell.isContinuation {
                lineText.append(cell.content)
            }
            while lineText.last == " " {
                lineText.removeLast()
            }
            result.append(lineText)
        }
        return result.joined(separator: "\n")
    }

    // MARK: - Internal Active Screen Access

    private var activeScreen: ScreenStorage {
        get { modes.alternateScreenActive ? alternateScreen : primaryScreen }
        set {
            if modes.alternateScreenActive {
                alternateScreen = newValue
            } else {
                primaryScreen = newValue
            }
        }
    }

    // MARK: - Printing & Wide Character Hygiene

    private func printScalar(_ rawScalar: Unicode.Scalar) {
        let scalar = mapLineDrawingCharsetIfNeeded(rawScalar)
        let category = UnicodeDisplayWidth.classify(scalar)

        switch category {
        case .zeroWidthIgnorable:
            return
        case .combiningOrExtend:
            attachCombiningScalar(scalar)
            return
        case .narrow, .wide:
            break
        }

        let cellWidth: Int = (category == .wide) ? 2 : 1
        lastPrintedScalar = scalar

        // Check if preceding cell ended with ZWJ (U+200D) so Emoji ZWJ sequences merge into a single 2-cell grapheme.
        if cellWidth == 2 && tryAttachAfterZWJ(scalar) {
            return
        }

        var screen = activeScreen

        // Handle pending wrap from previous character written at the right margin.
        if screen.cursor.pendingWrap {
            if modes.autoWrap {
                screen.lines[screen.cursor.row].isWrapped = true
                dirtyRows.markDirty(row: screen.cursor.row)
                screen.cursor.column = 0
                screen.cursor.pendingWrap = false
                advanceLine(&screen)
            } else {
                screen.cursor.column = columns - 1
                screen.cursor.pendingWrap = false
            }
        }

        // If a 2-column wide character does not fit at the last column:
        if cellWidth == 2 && screen.cursor.column == columns - 1 {
            if columns == 1 {
                // Degenerate 1-column terminal: place as 1-cell fallback.
                writeSingleCell(&screen, content: String(scalar), width: 1)
                activeScreen = screen
                return
            }
            if modes.autoWrap {
                // Clear orphaned last column, soft-wrap, and place wide glyph at column 0..1 on next row.
                clearCellPreservingWidePartners(&screen.lines[screen.cursor.row], at: screen.cursor.column, style: screen.style)
                screen.lines[screen.cursor.row].isWrapped = true
                dirtyRows.markDirty(row: screen.cursor.row)
                screen.cursor.column = 0
                advanceLine(&screen)
            } else {
                // Auto-wrap disabled: overwrite columns - 2 ..< columns - 1.
                screen.cursor.column = max(0, columns - 2)
            }
        }

        // Insert mode (IRM): shift existing cells right before writing.
        if modes.insertMode {
            insertBlankCellsInRow(&screen.lines[screen.cursor.row], at: screen.cursor.column, count: cellWidth, style: screen.style)
        }

        let row = screen.cursor.row
        let col = screen.cursor.column
        let style = screen.style

        if cellWidth == 2 {
            clearCellPreservingWidePartners(&screen.lines[row], at: col, style: style)
            clearCellPreservingWidePartners(&screen.lines[row], at: col + 1, style: style)
            screen.lines[row].cells[col] = TerminalCell(content: String(scalar), width: 2, style: style)
            screen.lines[row].cells[col + 1] = TerminalCell.continuation(style: style)
            dirtyRows.markDirty(row: row)

            if col + 2 >= columns {
                screen.cursor.column = columns - 1
                screen.cursor.pendingWrap = modes.autoWrap
            } else {
                screen.cursor.column = col + 2
                screen.cursor.pendingWrap = false
            }
        } else {
            writeSingleCell(&screen, content: String(scalar), width: 1)
        }

        activeScreen = screen
    }

    private func writeSingleCell(_ screen: inout ScreenStorage, content: String, width: UInt8) {
        let row = screen.cursor.row
        let col = screen.cursor.column
        let style = screen.style
        clearCellPreservingWidePartners(&screen.lines[row], at: col, style: style)
        screen.lines[row].cells[col] = TerminalCell(content: content, width: width, style: style)
        dirtyRows.markDirty(row: row)

        if col + 1 >= columns {
            screen.cursor.column = columns - 1
            screen.cursor.pendingWrap = modes.autoWrap
        } else {
            screen.cursor.column = col + 1
            screen.cursor.pendingWrap = false
        }
    }

    /// Attaches a zero-width combining scalar / variation selector / ZWJ / skin-tone modifier
    /// to the most recently written cell.
    private func attachCombiningScalar(_ scalar: Unicode.Scalar) {
        var screen = activeScreen
        let row = screen.cursor.row
        var targetCol: Int
        if screen.cursor.pendingWrap {
            targetCol = columns - 1
        } else {
            targetCol = screen.cursor.column - 1
        }
        guard targetCol >= 0 && targetCol < columns else { return }
        if screen.lines[row].cells[targetCol].isContinuation && targetCol > 0 {
            targetCol -= 1
        }
        // Cap grapheme cluster length to prevent malicious infinite combining-mark DoS.
        if screen.lines[row].cells[targetCol].content.unicodeScalars.count < 16 {
            screen.lines[row].cells[targetCol].content.unicodeScalars.append(scalar)
            dirtyRows.markDirty(row: row)
            activeScreen = screen
        }
    }

    /// If the immediately preceding cell ends with U+200D (ZWJ), appends the emoji scalar to form
    /// a single ZWJ emoji grapheme cluster (e.g. 👨‍👩‍👧) instead of advancing another 2 columns.
    private func tryAttachAfterZWJ(_ scalar: Unicode.Scalar) -> Bool {
        var screen = activeScreen
        let row = screen.cursor.row
        var targetCol = screen.cursor.pendingWrap ? (columns - 1) : (screen.cursor.column - 1)
        guard targetCol >= 0 && targetCol < columns else { return false }
        if screen.lines[row].cells[targetCol].isContinuation && targetCol > 0 {
            targetCol -= 1
        }
        guard screen.lines[row].cells[targetCol].content.unicodeScalars.last == "\u{200D}" else {
            return false
        }
        if screen.lines[row].cells[targetCol].content.unicodeScalars.count < 16 {
            screen.lines[row].cells[targetCol].content.unicodeScalars.append(scalar)
            dirtyRows.markDirty(row: row)
            activeScreen = screen
        }
        return true
    }

    /// Clears a cell and also blanks its wide-character partner if overwriting half of a 2-column glyph.
    private func clearCellPreservingWidePartners(_ line: inout TerminalLine, at col: Int, style: TerminalStyle) {
        guard col >= 0 && col < line.cells.count else { return }
        let existing = line.cells[col]
        if existing.isWideLead && col + 1 < line.cells.count && line.cells[col + 1].isContinuation {
            line.cells[col + 1] = TerminalCell.blank(style: style)
        } else if existing.isContinuation && col > 0 && line.cells[col - 1].isWideLead {
            line.cells[col - 1] = TerminalCell.blank(style: style)
        }
        line.cells[col] = TerminalCell.blank(style: style)
    }

    private func insertBlankCellsInRow(_ line: inout TerminalLine, at col: Int, count: Int, style: TerminalStyle) {
        guard col >= 0 && col < columns && count > 0 else { return }
        let shift = min(count, columns - col)
        // Ensure we don't leave a dangling half-wide char at the insertion split point.
        if line.cells[col].isContinuation && col > 0 {
            line.cells[col - 1] = TerminalCell.blank(style: style)
            line.cells[col] = TerminalCell.blank(style: style)
        }
        for i in stride(from: columns - 1, through: col + shift, by: -1) {
            line.cells[i] = line.cells[i - shift]
        }
        for i in col..<(col + shift) {
            line.cells[i] = TerminalCell.blank(style: style)
        }
        // Ensure right boundary doesn't end with an orphaned wide lead cell.
        if line.cells[columns - 1].isWideLead {
            line.cells[columns - 1] = TerminalCell.blank(style: style)
        }
    }

    private func mapLineDrawingCharsetIfNeeded(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let useLineDrawing = activeCharsetG1 ? g1LineDrawing : g0LineDrawing
        guard useLineDrawing else { return scalar }
        switch scalar {
        case "`": return "\u{25C6}" // ◆
        case "a": return "\u{2592}" // ▒
        case "f": return "\u{00B0}" // °
        case "g": return "\u{00B1}" // ±
        case "j": return "\u{2518}" // ┘
        case "k": return "\u{2510}" // ┐
        case "l": return "\u{250C}" // ┌
        case "m": return "\u{2514}" // └
        case "n": return "\u{253C}" // ┼
        case "q": return "\u{2500}" // ─
        case "t": return "\u{251C}" // ├
        case "u": return "\u{2524}" // ┤
        case "v": return "\u{2534}" // ┴
        case "w": return "\u{252C}" // ┬
        case "x": return "\u{2502}" // │
        case "y": return "\u{2264}" // ≤
        case "z": return "\u{2265}" // ≥
        case "{": return "\u{03C0}" // π
        case "|": return "\u{2260}" // ≠
        case "}": return "\u{00A3}" // £
        case "~": return "\u{00B7}" // ·
        default: return scalar
        }
    }

    // MARK: - C0 Controls

    private func executeC0(_ byte: UInt8) {
        switch byte {
        case 0x07: // BEL
            onBell?()
        case 0x08: // BS
            var screen = activeScreen
            if screen.cursor.pendingWrap {
                screen.cursor.pendingWrap = false
            } else if screen.cursor.column > 0 {
                screen.cursor.column -= 1
            }
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen
        case 0x09: // HT (Tab)
            var screen = activeScreen
            screen.cursor.pendingWrap = false
            let nextTab = nextTabStop(after: screen.cursor.column)
            screen.cursor.column = nextTab
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen
        case 0x0A, 0x0B, 0x0C: // LF, VT, FF
            var screen = activeScreen
            screen.cursor.pendingWrap = false
            if modes.lineFeedNewLineMode {
                screen.cursor.column = 0
            }
            advanceLine(&screen)
            activeScreen = screen
        case 0x0D: // CR
            var screen = activeScreen
            screen.cursor.column = 0
            screen.cursor.pendingWrap = false
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen
        case 0x0E: // SO (Shift Out -> G1)
            activeCharsetG1 = true
        case 0x0F: // SI (Shift In -> G0)
            activeCharsetG1 = false
        default:
            break
        }
    }

    // MARK: - ESC Sequences

    private func handleESC(intermediates: [UInt8], final: UInt8) {
        if intermediates.isEmpty {
            switch final {
            case 0x37: // ESC 7 (DECSC)
                saveCursor()
            case 0x38: // ESC 8 (DECRC)
                restoreCursor()
            case 0x44: // ESC D (IND - Index)
                var screen = activeScreen
                screen.cursor.pendingWrap = false
                advanceLine(&screen)
                activeScreen = screen
            case 0x45: // ESC E (NEL - Next Line)
                var screen = activeScreen
                screen.cursor.column = 0
                screen.cursor.pendingWrap = false
                advanceLine(&screen)
                activeScreen = screen
            case 0x48: // ESC H (HTS - Horizontal Tab Set)
                tabStops.insert(activeScreen.cursor.column)
            case 0x4D: // ESC M (RI - Reverse Index)
                var screen = activeScreen
                screen.cursor.pendingWrap = false
                reverseIndex(&screen)
                activeScreen = screen
            case 0x63: // ESC c (RIS - Full Reset)
                reset()
            case 0x3D: // ESC = (DECKPAM)
                modes.applicationKeypad = true
            case 0x3E: // ESC > (DECKPNM)
                modes.applicationKeypad = false
            default:
                break
            }
        } else if intermediates == [0x28] { // ESC ( X -> Designate G0
            g0LineDrawing = (final == 0x30) // '0' = DEC Special Graphics
        } else if intermediates == [0x29] { // ESC ) X -> Designate G1
            g1LineDrawing = (final == 0x30)
        }
    }

    // MARK: - CSI Sequences

    private func handleCSI(prefix: UInt8?, params: [CSIParameter], intermediates: [UInt8], final: UInt8) {
        if prefix == 0x3F { // '?' DEC private mode
            handleDECPrivateCSI(params: params, final: final)
            return
        }
        if prefix == 0x3E { // '>' secondary DA
            if final == 0x63 { // 'c'
                onReply?(Data("\u{1B}[>0;10;1c".utf8))
            }
            return
        }
        if intermediates == [0x20] && final == 0x71 { // DECSCUSR: CSI Ps SP q
            let ps = param(params, 0, default: 0)
            var screen = activeScreen
            switch ps {
            case 0, 1, 2: screen.cursor.style = .block
            case 3, 4: screen.cursor.style = .underline
            case 5, 6: screen.cursor.style = .bar
            default: break
            }
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen
            return
        }
        guard prefix == nil && intermediates.isEmpty else { return }

        switch final {
        case 0x40: // '@' ICH - Insert Character
            let count = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            screen.cursor.pendingWrap = false
            insertBlankCellsInRow(&screen.lines[screen.cursor.row], at: screen.cursor.column, count: count, style: eraseStyle(screen.style))
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x41: // 'A' CUU - Cursor Up
            let n = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            let oldRow = screen.cursor.row
            let minRow = (oldRow >= screen.scrollTop) ? screen.scrollTop : 0
            screen.cursor.row = max(minRow, oldRow - n)
            screen.cursor.pendingWrap = false
            dirtyRows.markDirty(row: oldRow)
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x42: // 'B' CUD - Cursor Down
            let n = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            let oldRow = screen.cursor.row
            let maxRow = (oldRow <= screen.scrollBottom) ? screen.scrollBottom : (rows - 1)
            screen.cursor.row = min(maxRow, oldRow + n)
            screen.cursor.pendingWrap = false
            dirtyRows.markDirty(row: oldRow)
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x43: // 'C' CUF - Cursor Forward
            let n = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            screen.cursor.column = min(columns - 1, screen.cursor.column + n)
            screen.cursor.pendingWrap = false
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x44: // 'D' CUB - Cursor Backward
            let n = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            screen.cursor.column = max(0, screen.cursor.column - n)
            screen.cursor.pendingWrap = false
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x45: // 'E' CNL - Cursor Next Line
            let n = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            let oldRow = screen.cursor.row
            screen.cursor.row = min(rows - 1, oldRow + n)
            screen.cursor.column = 0
            screen.cursor.pendingWrap = false
            dirtyRows.markDirty(row: oldRow)
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x46: // 'F' CPL - Cursor Previous Line
            let n = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            let oldRow = screen.cursor.row
            screen.cursor.row = max(0, oldRow - n)
            screen.cursor.column = 0
            screen.cursor.pendingWrap = false
            dirtyRows.markDirty(row: oldRow)
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x47, 0x60: // 'G' CHA / '`' HPA - Cursor Character Absolute
            let col = max(1, param(params, 0, default: 1)) - 1
            var screen = activeScreen
            screen.cursor.column = max(0, min(columns - 1, col))
            screen.cursor.pendingWrap = false
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x48, 0x66: // 'H' CUP / 'f' HVP - Cursor Position
            let targetRow1 = max(1, param(params, 0, default: 1))
            let targetCol1 = max(1, param(params, 1, default: 1))
            var screen = activeScreen
            let oldRow = screen.cursor.row
            let baseRow = modes.originMode ? screen.scrollTop : 0
            let maxRow = modes.originMode ? screen.scrollBottom : (rows - 1)
            screen.cursor.row = max(baseRow, min(maxRow, baseRow + targetRow1 - 1))
            screen.cursor.column = max(0, min(columns - 1, targetCol1 - 1))
            screen.cursor.pendingWrap = false
            dirtyRows.markDirty(row: oldRow)
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x49: // 'I' CHT - Cursor Forward Tabulation
            let count = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            screen.cursor.pendingWrap = false
            for _ in 0..<count {
                screen.cursor.column = nextTabStop(after: screen.cursor.column)
            }
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x4A: // 'J' ED - Erase in Display
            handleEraseDisplay(mode: param(params, 0, default: 0))

        case 0x4B: // 'K' EL - Erase in Line
            handleEraseLine(mode: param(params, 0, default: 0))

        case 0x4C: // 'L' IL - Insert Lines
            let count = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            screen.cursor.pendingWrap = false
            if screen.cursor.row >= screen.scrollTop && screen.cursor.row <= screen.scrollBottom {
                scrollRegionDown(&screen, top: screen.cursor.row, bottom: screen.scrollBottom, lines: count)
            }
            activeScreen = screen

        case 0x4D: // 'M' DL - Delete Lines
            let count = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            screen.cursor.pendingWrap = false
            if screen.cursor.row >= screen.scrollTop && screen.cursor.row <= screen.scrollBottom {
                scrollRegionUp(&screen, top: screen.cursor.row, bottom: screen.scrollBottom, lines: count, recordScrollback: false)
            }
            activeScreen = screen

        case 0x50: // 'P' DCH - Delete Character
            let count = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            screen.cursor.pendingWrap = false
            deleteCellsInRow(&screen.lines[screen.cursor.row], at: screen.cursor.column, count: count, style: eraseStyle(screen.style))
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x53: // 'S' SU - Scroll Up
            let count = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            let fullPrimary = !modes.alternateScreenActive && screen.scrollTop == 0 && screen.scrollBottom == rows - 1
            scrollRegionUp(&screen, top: screen.scrollTop, bottom: screen.scrollBottom, lines: count, recordScrollback: fullPrimary)
            activeScreen = screen

        case 0x54: // 'T' SD - Scroll Down
            let count = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            scrollRegionDown(&screen, top: screen.scrollTop, bottom: screen.scrollBottom, lines: count)
            activeScreen = screen

        case 0x58: // 'X' ECH - Erase Character
            let count = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            screen.cursor.pendingWrap = false
            let row = screen.cursor.row
            let startCol = screen.cursor.column
            let endCol = min(columns - 1, startCol + count - 1)
            let style = eraseStyle(screen.style)
            if startCol <= endCol {
                for col in startCol...endCol {
                    clearCellPreservingWidePartners(&screen.lines[row], at: col, style: style)
                }
                dirtyRows.markDirty(row: row)
            }
            activeScreen = screen

        case 0x5A: // 'Z' CBT - Cursor Backward Tabulation
            let count = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            screen.cursor.pendingWrap = false
            for _ in 0..<count {
                screen.cursor.column = previousTabStop(before: screen.cursor.column)
            }
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x62: // 'b' REP - Repeat Preceding Graphic Character
            if let scalar = lastPrintedScalar {
                let count = min(columns * rows, max(1, param(params, 0, default: 1)))
                for _ in 0..<count {
                    printScalar(scalar)
                }
            }

        case 0x63: // 'c' DA1 - Primary Device Attributes
            if param(params, 0, default: 0) == 0 {
                // VT220 with ANSI color support
                onReply?(Data("\u{1B}[?62;22c".utf8))
            }

        case 0x64: // 'd' VPA - Line Position Absolute
            let targetRow1 = max(1, param(params, 0, default: 1))
            var screen = activeScreen
            let oldRow = screen.cursor.row
            let baseRow = modes.originMode ? screen.scrollTop : 0
            let maxRow = modes.originMode ? screen.scrollBottom : (rows - 1)
            screen.cursor.row = max(baseRow, min(maxRow, baseRow + targetRow1 - 1))
            screen.cursor.pendingWrap = false
            dirtyRows.markDirty(row: oldRow)
            dirtyRows.markDirty(row: screen.cursor.row)
            activeScreen = screen

        case 0x67: // 'g' TBC - Tab Clear
            let mode = param(params, 0, default: 0)
            if mode == 0 {
                tabStops.remove(activeScreen.cursor.column)
            } else if mode == 3 {
                tabStops.removeAll()
            }

        case 0x68: // 'h' SM - Set Mode
            for p in params {
                switch p.valueOrDefault(0) {
                case 4: modes.insertMode = true
                case 20: modes.lineFeedNewLineMode = true
                default: break
                }
            }

        case 0x6C: // 'l' RM - Reset Mode
            for p in params {
                switch p.valueOrDefault(0) {
                case 4: modes.insertMode = false
                case 20: modes.lineFeedNewLineMode = false
                default: break
                }
            }

        case 0x6D: // 'm' SGR - Select Graphic Rendition
            handleSGR(params: params)

        case 0x6E: // 'n' DSR - Device Status Report
            let ps = param(params, 0, default: 0)
            if ps == 5 {
                onReply?(Data("\u{1B}[0n".utf8))
            } else if ps == 6 {
                let screen = activeScreen
                let reportedRow = modes.originMode ? (screen.cursor.row - screen.scrollTop + 1) : (screen.cursor.row + 1)
                let reportedCol = screen.cursor.column + 1
                onReply?(Data("\u{1B}[\(max(1, reportedRow));\(max(1, reportedCol))R".utf8))
            }

        case 0x72: // 'r' DECSTBM - Set Top and Bottom Margins
            let top1 = max(1, param(params, 0, default: 1))
            let bottom1 = max(1, param(params, 1, default: rows))
            let top = min(rows - 1, top1 - 1)
            let bottom = min(rows - 1, bottom1 - 1)
            if top < bottom {
                var screen = activeScreen
                screen.scrollTop = top
                screen.scrollBottom = bottom
                screen.cursor.row = modes.originMode ? top : 0
                screen.cursor.column = 0
                screen.cursor.pendingWrap = false
                dirtyRows.markAllDirty()
                activeScreen = screen
            }

        case 0x73: // 's' SCOSC - Save Cursor Position
            saveCursor()

        case 0x75: // 'u' SCORC - Restore Cursor Position
            restoreCursor()

        default:
            break
        }
    }

    private func handleDECPrivateCSI(params: [CSIParameter], final: UInt8) {
        guard final == 0x68 || final == 0x6C else { return } // 'h' (DECSET) or 'l' (DECRST)
        let enabled = (final == 0x68)

        for p in params {
            guard let mode = p.value else { continue }
            switch mode {
            case 1: // DECCKM
                modes.applicationCursorKeys = enabled
            case 6: // DECOM
                modes.originMode = enabled
                var screen = activeScreen
                screen.cursor.row = enabled ? screen.scrollTop : 0
                screen.cursor.column = 0
                screen.cursor.pendingWrap = false
                dirtyRows.markAllDirty()
                activeScreen = screen
            case 7: // DECAWM
                modes.autoWrap = enabled
            case 9: // X10 mouse
                modes.mouseReporting = enabled ? .x10 : .none
            case 25: // DECTCEM
                modes.cursorVisible = enabled
                var screen = activeScreen
                screen.cursor.visible = enabled
                dirtyRows.markDirty(row: screen.cursor.row)
                activeScreen = screen
            case 47: // Alternate screen (simple)
                switchAlternateScreen(active: enabled, saveCursor: false, clearAlternate: false)
            case 1000: // Normal mouse tracking
                modes.mouseReporting = enabled ? .normal : .none
            case 1002: // Button-event mouse tracking
                modes.mouseReporting = enabled ? .buttonEvent : .none
            case 1003: // Any-event mouse tracking
                modes.mouseReporting = enabled ? .anyEvent : .none
            case 1004: // Focus reporting
                modes.focusEvents = enabled
            case 1006: // SGR extended mouse encoding
                modes.sgrMouseEncoding = enabled
            case 1047: // Alternate screen (clear on switch)
                switchAlternateScreen(active: enabled, saveCursor: false, clearAlternate: true)
            case 1048: // Save / restore cursor
                if enabled { saveCursor() } else { restoreCursor() }
            case 1049: // Alternate screen + save/restore cursor + clear alternate
                switchAlternateScreen(active: enabled, saveCursor: true, clearAlternate: true)
            case 2004: // Bracketed paste
                modes.bracketedPaste = enabled
            default:
                break
            }
        }
    }

    private func switchAlternateScreen(active: Bool, saveCursor shouldSaveCursor: Bool, clearAlternate: Bool) {
        guard active != modes.alternateScreenActive else {
            if active && clearAlternate {
                alternateScreen.lines = (0..<rows).map { _ in TerminalLine.blank(columns: columns) }
                alternateScreen.cursor.row = 0
                alternateScreen.cursor.column = 0
                alternateScreen.cursor.pendingWrap = false
                dirtyRows.markAllDirty()
            }
            return
        }

        if active {
            if shouldSaveCursor {
                saveCursor()
            }
            modes.alternateScreenActive = true
            alternateScreen = ScreenStorage(columns: columns, rows: rows)
            alternateScreen.cursor.visible = modes.cursorVisible
            selection = nil
        } else {
            if clearAlternate {
                alternateScreen.lines = (0..<rows).map { _ in TerminalLine.blank(columns: columns) }
            }
            modes.alternateScreenActive = false
            primaryScreen.cursor.visible = modes.cursorVisible
            if shouldSaveCursor {
                restoreCursor()
            }
            selection = nil
        }
        dirtyRows.markAllDirty()
    }

    // MARK: - SGR (Select Graphic Rendition)

    private func handleSGR(params: [CSIParameter]) {
        var screen = activeScreen
        if params.isEmpty {
            screen.style = TerminalStyle(
                foreground: .defaultForeground,
                background: .defaultBackground,
                attributes: [],
                hyperlinkID: screen.style.hyperlinkID
            )
            activeScreen = screen
            return
        }

        var idx = 0
        while idx < params.count {
            let p = params[idx]
            let code = p.valueOrDefault(0)

            switch code {
            case 0:
                screen.style = TerminalStyle(
                    foreground: .defaultForeground,
                    background: .defaultBackground,
                    attributes: [],
                    hyperlinkID: screen.style.hyperlinkID
                )
            case 1: screen.style.attributes.insert(.bold)
            case 2: screen.style.attributes.insert(.dim)
            case 3: screen.style.attributes.insert(.italic)
            case 4: screen.style.attributes.insert(.underline)
            case 5, 6: screen.style.attributes.insert(.blink)
            case 7: screen.style.attributes.insert(.inverse)
            case 8: screen.style.attributes.insert(.hidden)
            case 9: screen.style.attributes.insert(.strikethrough)
            case 21: screen.style.attributes.remove(.bold)
            case 22:
                screen.style.attributes.remove(.bold)
                screen.style.attributes.remove(.dim)
            case 23: screen.style.attributes.remove(.italic)
            case 24: screen.style.attributes.remove(.underline)
            case 25: screen.style.attributes.remove(.blink)
            case 27: screen.style.attributes.remove(.inverse)
            case 28: screen.style.attributes.remove(.hidden)
            case 29: screen.style.attributes.remove(.strikethrough)

            case 30...37:
                screen.style.foreground = .ansi(UInt8(code - 30))
            case 38:
                let (color, consumed) = parseExtendedColor(params: params, at: idx)
                if let color {
                    screen.style.foreground = color
                }
                idx += consumed
                continue
            case 39:
                screen.style.foreground = .defaultForeground

            case 40...47:
                screen.style.background = .ansi(UInt8(code - 40))
            case 48:
                let (color, consumed) = parseExtendedColor(params: params, at: idx)
                if let color {
                    screen.style.background = color
                }
                idx += consumed
                continue
            case 49:
                screen.style.background = .defaultBackground

            case 90...97:
                screen.style.foreground = .ansi(UInt8(code - 90 + 8))
            case 100...107:
                screen.style.background = .ansi(UInt8(code - 100 + 8))

            default:
                break
            }

            idx += 1
        }

        activeScreen = screen
    }

    /// Parses extended SGR 38/48 colors in both semicolon (`38;5;N`, `38;2;R;G;B`)
    /// and colon-subparameter (`38:5:N`, `38:2::R:G:B`, `38:2:R:G:B`) formats.
    private func parseExtendedColor(params: [CSIParameter], at index: Int) -> (TerminalColor?, Int) {
        let current = params[index]
        // Colon-separated subparameter form: `38:5:N` or `38:2:[colorspace]:R:G:B`
        if !current.subparameters.isEmpty {
            let mode = current.subparameters[0] ?? 0
            if mode == 5, current.subparameters.count >= 2, let n = current.subparameters[1] {
                return (.indexed(UInt8(clamping: n)), 1)
            }
            if mode == 2 {
                if current.subparameters.count >= 5 {
                    // ISO 8613-6 form: 38:2:<colorspace>:R:G:B
                    let r = UInt8(clamping: current.subparameters[2] ?? 0)
                    let g = UInt8(clamping: current.subparameters[3] ?? 0)
                    let b = UInt8(clamping: current.subparameters[4] ?? 0)
                    return (.rgb(r, g, b), 1)
                } else if current.subparameters.count >= 4 {
                    // Shorthand colon form: 38:2:R:G:B
                    let r = UInt8(clamping: current.subparameters[1] ?? 0)
                    let g = UInt8(clamping: current.subparameters[2] ?? 0)
                    let b = UInt8(clamping: current.subparameters[3] ?? 0)
                    return (.rgb(r, g, b), 1)
                }
            }
            return (nil, 1)
        }

        // Standard xterm semicolon-separated form: `38;5;N` or `38;2;R;G;B`
        guard index + 1 < params.count else { return (nil, 1) }
        let mode = params[index + 1].valueOrDefault(0)
        if mode == 5, index + 2 < params.count {
            let n = UInt8(clamping: params[index + 2].valueOrDefault(0))
            return (.indexed(n), 3)
        }
        if mode == 2, index + 4 < params.count {
            let r = UInt8(clamping: params[index + 2].valueOrDefault(0))
            let g = UInt8(clamping: params[index + 3].valueOrDefault(0))
            let b = UInt8(clamping: params[index + 4].valueOrDefault(0))
            return (.rgb(r, g, b), 5)
        }
        return (nil, 1)
    }

    // MARK: - Erase & Edit Helpers

    private func eraseStyle(_ style: TerminalStyle) -> TerminalStyle {
        // BCE (Background Color Erase): erased cells inherit the active background color only.
        TerminalStyle(
            foreground: .defaultForeground,
            background: style.background,
            attributes: [],
            hyperlinkID: 0
        )
    }

    private func handleEraseDisplay(mode: Int) {
        var screen = activeScreen
        let style = eraseStyle(screen.style)
        let row = screen.cursor.row
        let col = screen.cursor.column

        switch mode {
        case 0: // Cursor to end of display
            eraseRowRange(&screen.lines[row], cols: col...(columns - 1), style: style)
            screen.lines[row].isWrapped = false
            dirtyRows.markDirty(row: row)
            if row + 1 < rows {
                for r in (row + 1)..<rows {
                    screen.lines[r] = TerminalLine.blank(columns: columns, style: style)
                    dirtyRows.markDirty(row: r)
                }
            }
        case 1: // Start of display to cursor
            if row > 0 {
                for r in 0..<row {
                    screen.lines[r] = TerminalLine.blank(columns: columns, style: style)
                    dirtyRows.markDirty(row: r)
                }
            }
            eraseRowRange(&screen.lines[row], cols: 0...col, style: style)
            dirtyRows.markDirty(row: row)
        case 2: // Entire screen
            for r in 0..<rows {
                screen.lines[r] = TerminalLine.blank(columns: columns, style: style)
            }
            dirtyRows.markAllDirty()
        case 3: // Clear scrollback history (xterm CSI 3 J)
            if !modes.alternateScreenActive {
                scrollback.removeAll(keepingCapacity: true)
                selection = nil
                dirtyRows.markAllDirty()
            }
        default:
            break
        }
        activeScreen = screen
    }

    private func handleEraseLine(mode: Int) {
        var screen = activeScreen
        let style = eraseStyle(screen.style)
        let row = screen.cursor.row
        let col = screen.cursor.column

        switch mode {
        case 0: // Cursor to EOL
            eraseRowRange(&screen.lines[row], cols: col...(columns - 1), style: style)
            screen.lines[row].isWrapped = false
        case 1: // SOL to cursor
            eraseRowRange(&screen.lines[row], cols: 0...col, style: style)
        case 2: // Entire line
            screen.lines[row] = TerminalLine.blank(columns: columns, style: style)
        default:
            return
        }
        dirtyRows.markDirty(row: row)
        activeScreen = screen
    }

    private func eraseRowRange(_ line: inout TerminalLine, cols: ClosedRange<Int>, style: TerminalStyle) {
        let lower = max(0, cols.lowerBound)
        let upper = min(columns - 1, cols.upperBound)
        guard lower <= upper else { return }
        for col in lower...upper {
            clearCellPreservingWidePartners(&line, at: col, style: style)
        }
    }

    private func deleteCellsInRow(_ line: inout TerminalLine, at col: Int, count: Int, style: TerminalStyle) {
        guard col >= 0 && col < columns && count > 0 else { return }
        let shift = min(count, columns - col)
        // Cleanly break any wide character straddling either end of the deleted range.
        if line.cells[col].isContinuation && col > 0 {
            line.cells[col - 1] = TerminalCell.blank(style: style)
        }
        let afterIdx = col + shift
        if afterIdx < columns && line.cells[afterIdx].isContinuation {
            line.cells[afterIdx] = TerminalCell.blank(style: style)
        }
        if col + shift < columns {
            for i in col..<(columns - shift) {
                line.cells[i] = line.cells[i + shift]
            }
        }
        for i in (columns - shift)..<columns {
            line.cells[i] = TerminalCell.blank(style: style)
        }
        line.isWrapped = false
    }

    // MARK: - Scrolling & Cursor Save/Restore

    private func advanceLine(_ screen: inout ScreenStorage) {
        let oldRow = screen.cursor.row
        if oldRow == screen.scrollBottom {
            let recordScrollback = !modes.alternateScreenActive
                && screen.scrollTop == 0
                && screen.scrollBottom == rows - 1
            scrollRegionUp(
                &screen,
                top: screen.scrollTop,
                bottom: screen.scrollBottom,
                lines: 1,
                recordScrollback: recordScrollback
            )
        } else if oldRow < rows - 1 {
            screen.cursor.row = oldRow + 1
            dirtyRows.markDirty(row: oldRow)
            dirtyRows.markDirty(row: screen.cursor.row)
        }
    }

    private func reverseIndex(_ screen: inout ScreenStorage) {
        let oldRow = screen.cursor.row
        if oldRow == screen.scrollTop {
            scrollRegionDown(&screen, top: screen.scrollTop, bottom: screen.scrollBottom, lines: 1)
        } else if oldRow > 0 {
            screen.cursor.row = oldRow - 1
            dirtyRows.markDirty(row: oldRow)
            dirtyRows.markDirty(row: screen.cursor.row)
        }
    }

    private func scrollRegionUp(
        _ screen: inout ScreenStorage,
        top: Int,
        bottom: Int,
        lines count: Int,
        recordScrollback: Bool
    ) {
        guard top <= bottom && top >= 0 && bottom < rows && count > 0 else { return }
        let regionHeight = bottom - top + 1
        let shift = min(count, regionHeight)
        let style = eraseStyle(screen.style)

        if recordScrollback {
            let previousCount = scrollback.count
            for i in 0..<shift {
                scrollback.append(screen.lines[top + i])
            }
            let evicted = (previousCount + shift) - scrollback.count
            if evicted > 0, let sel = selection {
                selection = shiftSelectionUp(sel, by: evicted)
            }
        }

        if shift < regionHeight {
            for r in top...(bottom - shift) {
                screen.lines[r] = screen.lines[r + shift]
            }
        }
        for r in (bottom - shift + 1)...bottom {
            screen.lines[r] = TerminalLine.blank(columns: columns, style: style)
        }
        dirtyRows.markDirty(range: top...bottom)
    }

    private func scrollRegionDown(_ screen: inout ScreenStorage, top: Int, bottom: Int, lines count: Int) {
        guard top <= bottom && top >= 0 && bottom < rows && count > 0 else { return }
        let regionHeight = bottom - top + 1
        let shift = min(count, regionHeight)
        let style = eraseStyle(screen.style)

        if shift < regionHeight {
            for r in stride(from: bottom, through: top + shift, by: -1) {
                screen.lines[r] = screen.lines[r - shift]
            }
        }
        for r in top..<(top + shift) {
            screen.lines[r] = TerminalLine.blank(columns: columns, style: style)
        }
        dirtyRows.markDirty(range: top...bottom)
    }

    private func saveCursor() {
        var screen = activeScreen
        screen.savedCursor = SavedCursorState(
            row: screen.cursor.row,
            column: screen.cursor.column,
            style: screen.style,
            originMode: modes.originMode,
            autoWrap: modes.autoWrap,
            pendingWrap: screen.cursor.pendingWrap,
            g0LineDrawing: g0LineDrawing,
            g1LineDrawing: g1LineDrawing,
            activeCharsetG1: activeCharsetG1
        )
        activeScreen = screen
    }

    private func restoreCursor() {
        var screen = activeScreen
        guard let saved = screen.savedCursor else { return }
        let oldRow = screen.cursor.row
        screen.cursor.row = max(0, min(rows - 1, saved.row))
        screen.cursor.column = max(0, min(columns - 1, saved.column))
        screen.cursor.pendingWrap = saved.pendingWrap
        screen.style = saved.style
        modes.originMode = saved.originMode
        modes.autoWrap = saved.autoWrap
        g0LineDrawing = saved.g0LineDrawing
        g1LineDrawing = saved.g1LineDrawing
        activeCharsetG1 = saved.activeCharsetG1
        dirtyRows.markDirty(row: oldRow)
        dirtyRows.markDirty(row: screen.cursor.row)
        activeScreen = screen
    }

    // MARK: - OSC Sequences

    private func handleOSC(command: Int?, payload: String) {
        guard let command else { return }
        switch command {
        case 0, 2: // Window / Icon+Window title
            title = payload
            onTitleChange?(payload)
        case 7: // Current working directory URI (e.g. file://host/path)
            if let url = URL(string: payload), url.isFileURL {
                reportedWorkingDirectory = url.path
            } else if !payload.isEmpty {
                reportedWorkingDirectory = payload
            }
        case 8: // Hyperlink: OSC 8 ; params ; URI ST
            if let sep = payload.firstIndex(of: ";") {
                let uri = String(payload[payload.index(after: sep)...])
                var screen = activeScreen
                if uri.isEmpty {
                    screen.style.hyperlinkID = 0
                } else {
                    if hyperlinkURLByID.count >= Self.maxHyperlinks {
                        hyperlinkURLByID.removeAll(keepingCapacity: true)
                    }
                    let id = nextHyperlinkID
                    nextHyperlinkID &+= 1
                    if nextHyperlinkID == 0 { nextHyperlinkID = 1 }
                    hyperlinkURLByID[id] = uri
                    screen.style.hyperlinkID = id
                }
                activeScreen = screen
            }
        default:
            break
        }
    }

    // MARK: - Utilities

    private func param(_ params: [CSIParameter], _ index: Int, default fallback: Int) -> Int {
        guard index < params.count else { return fallback }
        return params[index].value ?? fallback
    }

    private func nextTabStop(after column: Int) -> Int {
        guard column + 1 < columns else { return columns - 1 }
        for col in (column + 1)..<columns {
            if tabStops.contains(col) {
                return col
            }
        }
        return columns - 1
    }

    private func previousTabStop(before column: Int) -> Int {
        guard column > 0 else { return 0 }
        for col in stride(from: column - 1, through: 0, by: -1) {
            if tabStops.contains(col) {
                return col
            }
        }
        return 0
    }

    private static func defaultTabStops(columns: Int) -> Set<Int> {
        var stops = Set<Int>()
        var col = 8
        while col < columns {
            stops.insert(col)
            col += 8
        }
        return stops
    }

    private func shiftSelectionUp(_ selection: TerminalSelection, by lines: Int) -> TerminalSelection? {
        guard lines > 0 else { return selection }
        let newAnchorRow = selection.anchor.row - lines
        let newFocusRow = selection.focus.row - lines
        if newAnchorRow < 0 && newFocusRow < 0 {
            return nil
        }
        return TerminalSelection(
            anchor: TerminalPoint(row: max(0, newAnchorRow), column: newAnchorRow < 0 ? 0 : selection.anchor.column),
            focus: TerminalPoint(row: max(0, newFocusRow), column: newFocusRow < 0 ? 0 : selection.focus.column)
        )
    }
}
