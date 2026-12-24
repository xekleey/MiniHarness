import Foundation
import MiniRuntimeSPI
import Testing
@testable import MiniTerminalUI

@Suite("TerminalBuffer")
struct TerminalBufferTests {
    @Test("Applies SGR 16-color, xterm-256, 24-bit TrueColor, and text attributes accurately")
    func sgrColorsAndAttributes() {
        let buffer = TerminalBuffer(columns: 40, rows: 5)
        buffer.feed("\u{1B}[1;3;4;31;42mA\u{1B}[38;5;196;48;5;240mB\u{1B}[38;2;12;34;56;48:2::78:90:12mC\u{1B}[0mD")

        let cells = buffer.screenLine(at: 0).cells
        #expect(cells[0].content == "A")
        #expect(cells[0].style.attributes.contains(.bold))
        #expect(cells[0].style.attributes.contains(.italic))
        #expect(cells[0].style.attributes.contains(.underline))
        #expect(cells[0].style.foreground == .ansi(1))
        #expect(cells[0].style.background == .ansi(2))

        #expect(cells[1].content == "B")
        #expect(cells[1].style.foreground == .indexed(196))
        #expect(cells[1].style.background == .indexed(240))

        #expect(cells[2].content == "C")
        #expect(cells[2].style.foreground == .rgb(12, 34, 56))
        #expect(cells[2].style.background == .rgb(78, 90, 12))

        #expect(cells[3].content == "D")
        #expect(cells[3].style == .default)

        // Verify xterm-256 cube & grayscale math.
        let redCube = TerminalColor.resolveIndexed(196, theme: .defaultDark)
        #expect(redCube == TerminalRGB(red: 255, green: 0, blue: 0))
        let midGray = TerminalColor.resolveIndexed(240, theme: .defaultDark)
        #expect(midGray == TerminalRGB(red: 88, green: 88, blue: 88))
    }

    @Test("Handles cursor movement, save/restore, and erase/edit operations")
    func cursorMovementAndEditing() {
        let buffer = TerminalBuffer(columns: 10, rows: 4)
        buffer.feed("HelloWorld")
        buffer.feed("\u{1B}[1;6H\u{1B}[K") // CUP(1,6), EL(0) erase to EOL
        #expect(buffer.visibleScreenText().split(separator: "\n", omittingEmptySubsequences: false).first == "Hello")

        // Save cursor + red style, move elsewhere, write, then restore.
        buffer.feed("\u{1B}[2;3H\u{1B}[31m\u{1B}7")
        buffer.feed("\u{1B}[4;1H\u{1B}[34mXYZ")
        buffer.feed("\u{1B}8!")

        #expect(buffer.cursor.row == 1)
        #expect(buffer.cursor.column == 3)
        #expect(buffer.screenLine(at: 1).cells[2].content == "!")
        #expect(buffer.screenLine(at: 1).cells[2].style.foreground == .ansi(1))
        #expect(buffer.screenLine(at: 3).cells[0].content == "X")

        // Insert & Delete characters (ICH / DCH)
        buffer.feed("\u{1B}[1;1H\u{1B}[2P") // delete "He" -> "llo"
        #expect(buffer.screenLine(at: 0).cells[0].content == "l")
        #expect(buffer.screenLine(at: 0).cells[1].content == "l")
        #expect(buffer.screenLine(at: 0).cells[2].content == "o")
        buffer.feed("\u{1B}[2@AB") // insert 2 spaces then write "AB" -> "ABllo"
        let row0 = buffer.text(from: TerminalPoint(row: 0, column: 0), to: TerminalPoint(row: 0, column: 9))
        #expect(row0 == "ABllo")
    }

    @Test("Isolates alternate screen buffer (?1049h/?1049l) and restores primary screen and cursor")
    func alternateScreenBuffer() {
        let buffer = TerminalBuffer(columns: 20, rows: 4, maxScrollbackLines: 100)
        buffer.feed("Primary Line 1\r\nPrimary Line 2")
        let savedRow = buffer.cursor.row
        let savedCol = buffer.cursor.column

        buffer.feed("\u{1B}[?1049h")
        #expect(buffer.modes.alternateScreenActive == true)
        #expect(buffer.scrollbackCount == 0)
        buffer.feed("VIM BUFFER\r\nLine A\r\nLine B\r\nLine C\r\nLine D")
        #expect(buffer.visibleScreenText().contains("Line D"))
        // Scrolling in alt screen must never pollute primary scrollback.
        #expect(buffer.scrollbackCount == 0)

        buffer.feed("\u{1B}[?1049l")
        #expect(buffer.modes.alternateScreenActive == false)
        #expect(buffer.cursor.row == savedRow)
        #expect(buffer.cursor.column == savedCol)
        #expect(buffer.visibleScreenText().hasPrefix("Primary Line 1\nPrimary Line 2"))
        #expect(buffer.scrollbackCount == 0)
    }

    @Test("Handles 2-cell CJK & Emoji width, right-margin wrapping, wide overwrite hygiene, and 1-byte chunks")
    func wideCharactersAndChunking() {
        let buffer = TerminalBuffer(columns: 5, rows: 4)
        // "A中B🚀" = 1 + 2 + 1 = 4 cols, then '🚀' (width 2) doesn't fit at col 4 -> wraps to row 1 col 0..1!
        let input = Data("A中B🚀!\u{1B}[1;2HX".utf8)
        for byte in input {
            buffer.feed(Data([byte]))
        }

        // Row 0 originally had: [0]='A', [1]='中'(w=2), [2]=cont(w=0), [3]='B', [4]=' ' (wrapped)
        // Then CUP(1,2) overwrote col 1 ('中' lead) with 'X', which MUST clear col 2 continuation to ' '!
        let row0 = buffer.screenLine(at: 0)
        #expect(row0.cells[0].content == "A")
        #expect(row0.cells[1].content == "X")
        #expect(row0.cells[1].width == 1)
        #expect(row0.cells[2].content == " ")
        #expect(row0.cells[2].width == 1)
        #expect(row0.cells[3].content == "B")
        #expect(row0.isWrapped == true)

        let row1 = buffer.screenLine(at: 1)
        #expect(row1.cells[0].content == "🚀")
        #expect(row1.cells[0].width == 2)
        #expect(row1.cells[1].isContinuation == true)
        #expect(row1.cells[2].content == "!")
    }

    @Test("Merges combining marks and ZWJ Emoji sequences into single grapheme cells")
    func combiningMarksAndZWJEmoji() {
        let buffer = TerminalBuffer(columns: 20, rows: 2)
        // "e\u{0301}" (e + acute accent) and "👨‍👩‍👧" (man + ZWJ + woman + ZWJ + girl)
        buffer.feed("e\u{0301}👨‍👩‍👧X")

        let cells = buffer.screenLine(at: 0).cells
        #expect(cells[0].content == "e\u{0301}")
        #expect(cells[0].width == 1)
        #expect(cells[1].content == "👨‍👩‍👧")
        #expect(cells[1].width == 2)
        #expect(cells[2].isContinuation == true)
        #expect(cells[3].content == "X")
    }

    @Test("Enforces bounded ring scrollback, dynamic shrink, and CSI 3 J scrollback clear")
    func boundedScrollbackAndShrink() {
        let buffer = TerminalBuffer(columns: 20, rows: 3, maxScrollbackLines: 5)
        for i in 1...12 {
            buffer.feed("Line \(i)")
            if i < 12 {
                buffer.feed("\r\n")
            }
        }

        // Screen holds lines 10, 11, 12; scrollback capacity is 5 -> lines 5, 6, 7, 8, 9.
        #expect(buffer.scrollbackCount == 5)
        #expect(buffer.totalLineCount == 8)
        #expect(buffer.text(from: TerminalPoint(row: 0, column: 0), to: TerminalPoint(row: 0, column: 19)) == "Line 5")
        #expect(buffer.text(from: TerminalPoint(row: 4, column: 0), to: TerminalPoint(row: 4, column: 19)) == "Line 9")
        #expect(buffer.text(from: TerminalPoint(row: 7, column: 0), to: TerminalPoint(row: 7, column: 19)) == "Line 12")

        // Dynamically shrink scrollback (e.g. Critical memory pressure) to 2 lines -> keeps lines 8 & 9.
        buffer.setMaxScrollbackLines(2)
        #expect(buffer.scrollbackCount == 2)
        #expect(buffer.text(from: TerminalPoint(row: 0, column: 0), to: TerminalPoint(row: 0, column: 19)) == "Line 8")
        #expect(buffer.text(from: TerminalPoint(row: 1, column: 0), to: TerminalPoint(row: 1, column: 19)) == "Line 9")

        // CSI 3 J clears scrollback while preserving visible screen.
        buffer.feed("\u{1B}[3J")
        #expect(buffer.scrollbackCount == 0)
        #expect(buffer.visibleScreenText() == "Line 10\nLine 11\nLine 12")
    }

    @Test("Tracks dirty rows precisely and clears bitmap on consume")
    func dirtyRowTracking() {
        let buffer = TerminalBuffer(columns: 20, rows: 6)
        // Initial state has all rows dirty.
        let initial = buffer.consumeDirtyRows()
        #expect(initial == IndexSet(0..<6))
        #expect(buffer.dirtyRows.hasDirtyRows == false)

        // Move to row 3 (index 2) and write text -> marks old row (0) and new row (2) only.
        buffer.feed("\u{1B}[3;1HHello")
        let dirty = buffer.consumeDirtyRows()
        #expect(dirty == IndexSet([0, 2]))
        #expect(buffer.dirtyRows.hasDirtyRows == false)

        // Writing on the same row marks ONLY row 2.
        buffer.feed(" World")
        let sameRowDirty = buffer.consumeDirtyRows()
        #expect(sameRowDirty == IndexSet([2]))
    }

    @Test("Respects DECSTBM scroll margins without polluting scrollback")
    func scrollRegionDECSTBM() {
        let buffer = TerminalBuffer(columns: 15, rows: 5, maxScrollbackLines: 20)
        buffer.feed("Header\r\nRow1\r\nRow2\r\nRow3\r\nFooter")
        // Set scroll region to rows 2..4 (1-based).
        buffer.feed("\u{1B}[2;4r\u{1B}[4;1H\r\nRow4")

        #expect(buffer.scrollbackCount == 0)
        let lines = buffer.visibleScreenText().split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines == ["Header", "Row2", "Row3", "Row4", "Footer"])
    }

    @Test("Extracts text selection honoring soft wraps, scrollback, and word boundaries")
    func selectionAndCopyExtraction() {
        let buffer = TerminalBuffer(columns: 6, rows: 3, maxScrollbackLines: 10)
        // "abcdefghij" soft-wraps across row 0 ("abcdef") and row 1 ("ghij"), then hard newline + "hello world"
        buffer.feed("abcdefghij\r\nhi ok")

        buffer.selection = TerminalSelection(
            anchor: TerminalPoint(row: 0, column: 0),
            focus: TerminalPoint(row: 2, column: 4)
        )
        #expect(buffer.selectedText() == "abcdefghij\nhi ok")

        // Double-tap word selection on "hi"
        let wordSel = buffer.wordSelection(at: TerminalPoint(row: 2, column: 1))
        #expect(wordSel == TerminalSelection(
            anchor: TerminalPoint(row: 2, column: 0),
            focus: TerminalPoint(row: 2, column: 1)
        ))
    }

    @Test("Replies to DSR 6n cursor position queries and updates OSC title, cwd, and hyperlinks")
    func deviceRepliesAndOSC() {
        let buffer = TerminalBuffer(columns: 40, rows: 10)
        var replies: [String] = []
        buffer.onReply = { data in
            replies.append(String(decoding: data, as: UTF8.self))
        }

        buffer.feed("\u{1B}[4;7H\u{1B}[6n\u{1B}[c")
        buffer.feed("\u{1B}]2;MiniHarness Shell\u{07}\u{1B}]7;file://localhost/var/harness/workspace\u{07}")
        buffer.feed("\u{1B}]8;;https://miniharness.dev\u{1B}\\Link\u{1B}]8;;\u{1B}\\")

        #expect(replies == ["\u{1B}[4;7R", "\u{1B}[?62;22c"])
        #expect(buffer.title == "MiniHarness Shell")
        #expect(buffer.reportedWorkingDirectory == "/var/harness/workspace")

        let linkCell = buffer.screenLine(at: 3).cells[6]
        #expect(linkCell.content == "L")
        #expect(buffer.hyperlinkURL(for: linkCell.style.hyperlinkID) == "https://miniharness.dev")
    }

    @Test("Safely extracts selection and word bounds from older narrow scrollback rows after widening resize")
    func narrowScrollbackSelectionAfterWidenResize() {
        let buffer = TerminalBuffer(columns: 8, rows: 2, maxScrollbackLines: 10)
        buffer.feed("oldword\r\nrow2\r\nrow3")
        #expect(buffer.scrollbackCount == 1)

        // Widen terminal far beyond the stored scrollback line's cell count (8 -> 40).
        buffer.resize(columns: 40, rows: 2)
        #expect(buffer.scrollbackCount == 1)

        let extracted = buffer.text(
            from: TerminalPoint(row: 0, column: 0),
            to: TerminalPoint(row: 0, column: 39)
        )
        #expect(extracted == "oldword")

        let word = buffer.wordSelection(at: TerminalPoint(row: 0, column: 2))
        #expect(word == TerminalSelection(
            anchor: TerminalPoint(row: 0, column: 0),
            focus: TerminalPoint(row: 0, column: 6)
        ))
    }

    @Test("Shifts active selection accurately when a multi-line scroll crosses scrollback capacity")
    func selectionShiftsAcrossPartialToFullScrollbackEviction() {
        let buffer = TerminalBuffer(columns: 12, rows: 3, maxScrollbackLines: 5)
        // Push 4 lines into scrollback (capacity 5 -> 4/5 full).
        for i in 1...7 {
            buffer.feed("L\(i)")
            if i < 7 { buffer.feed("\r\n") }
        }
        #expect(buffer.scrollbackCount == 4)
        // Select "L4" currently at absolute row 3.
        buffer.selection = TerminalSelection(
            anchor: TerminalPoint(row: 3, column: 0),
            focus: TerminalPoint(row: 3, column: 1)
        )
        #expect(buffer.selectedText() == "L4")

        // Scroll up by 3 lines (SU 3): 4 + 3 = 7 > 5 -> exactly 2 lines evicted, so "L4" moves from row 3 -> row 1.
        buffer.feed("\u{1B}[3S")
        #expect(buffer.scrollbackCount == 5)
        #expect(buffer.selectedText() == "L4")
    }
}
