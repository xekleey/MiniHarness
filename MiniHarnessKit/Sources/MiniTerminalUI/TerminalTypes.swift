import Foundation

// MARK: - Colors & Theme

/// Resolved 24-bit RGB color component triple.
public struct TerminalRGB: Sendable, Equatable, Hashable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init(hex: UInt32) {
        self.red = UInt8((hex >> 16) & 0xFF)
        self.green = UInt8((hex >> 8) & 0xFF)
        self.blue = UInt8(hex & 0xFF)
    }

    public var redComponent: Double { Double(red) / 255.0 }
    public var greenComponent: Double { Double(green) / 255.0 }
    public var blueComponent: Double { Double(blue) / 255.0 }
}

/// Terminal color representation covering default theme colors, ANSI 16, xterm-256, and 24-bit TrueColor.
public enum TerminalColor: Sendable, Equatable, Hashable {
    case defaultForeground
    case defaultBackground
    case ansi(UInt8)        // 0...15
    case indexed(UInt8)     // 0...255 (xterm palette)
    case rgb(UInt8, UInt8, UInt8)

    /// Resolves this color to an concrete 24-bit RGB triple using the provided theme.
    public func resolve(with theme: TerminalTheme, isForeground: Bool) -> TerminalRGB {
        switch self {
        case .defaultForeground:
            return theme.foreground
        case .defaultBackground:
            return theme.background
        case .ansi(let code):
            return theme.ansiColor(index: Int(code & 0x0F))
        case .indexed(let index):
            return Self.resolveIndexed(index, theme: theme)
        case .rgb(let r, let g, let b):
            return TerminalRGB(red: r, green: g, blue: b)
        }
    }

    /// Resolves a standard xterm-256 palette index (0...255) to RGB.
    public static func resolveIndexed(_ index: UInt8, theme: TerminalTheme) -> TerminalRGB {
        let idx = Int(index)
        if idx < 16 {
            return theme.ansiColor(index: idx)
        }
        if idx < 232 {
            // 6x6x6 color cube: indices 16...231
            let cube = idx - 16
            let rIdx = cube / 36
            let gIdx = (cube % 36) / 6
            let bIdx = cube % 6
            let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
            return TerminalRGB(red: levels[rIdx], green: levels[gIdx], blue: levels[bIdx])
        }
        // 24-step grayscale ramp: indices 232...255
        let gray = UInt8(8 + (idx - 232) * 10)
        return TerminalRGB(red: gray, green: gray, blue: gray)
    }
}

/// Visual color theme used by the terminal canvas renderer.
public struct TerminalTheme: Sendable, Equatable, Hashable {
    public let name: String
    public let foreground: TerminalRGB
    public let background: TerminalRGB
    public let cursor: TerminalRGB
    public let cursorText: TerminalRGB
    public let selection: TerminalRGB
    public let selectionAlpha: Double
    /// Exactly 16 ANSI colors: 0...7 normal, 8...15 bright.
    public let ansiPalette: [TerminalRGB]

    public init(
        name: String,
        foreground: TerminalRGB,
        background: TerminalRGB,
        cursor: TerminalRGB,
        cursorText: TerminalRGB,
        selection: TerminalRGB,
        selectionAlpha: Double = 0.35,
        ansiPalette: [TerminalRGB]
    ) {
        precondition(ansiPalette.count == 16, "TerminalTheme.ansiPalette must contain exactly 16 ANSI colors.")
        self.name = name
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.cursorText = cursorText
        self.selection = selection
        self.selectionAlpha = selectionAlpha
        self.ansiPalette = ansiPalette
    }

    public func ansiColor(index: Int) -> TerminalRGB {
        ansiPalette[max(0, min(15, index))]
    }

    public static let defaultDark = TerminalTheme(
        name: "MiniHarness Dark",
        foreground: TerminalRGB(hex: 0xE6EDF3),
        background: TerminalRGB(hex: 0x0D1117),
        cursor: TerminalRGB(hex: 0x58A6FF),
        cursorText: TerminalRGB(hex: 0x0D1117),
        selection: TerminalRGB(hex: 0x388BFD),
        selectionAlpha: 0.35,
        ansiPalette: [
            TerminalRGB(hex: 0x484F58), // 0 black
            TerminalRGB(hex: 0xFF7B72), // 1 red
            TerminalRGB(hex: 0x3FB950), // 2 green
            TerminalRGB(hex: 0xD29922), // 3 yellow
            TerminalRGB(hex: 0x58A6FF), // 4 blue
            TerminalRGB(hex: 0xBC8CFF), // 5 magenta
            TerminalRGB(hex: 0x39C5CF), // 6 cyan
            TerminalRGB(hex: 0xB1BAC4), // 7 white
            TerminalRGB(hex: 0x6E7681), // 8 bright black
            TerminalRGB(hex: 0xFFA198), // 9 bright red
            TerminalRGB(hex: 0x56D364), // 10 bright green
            TerminalRGB(hex: 0xE3B341), // 11 bright yellow
            TerminalRGB(hex: 0x79C0FF), // 12 bright blue
            TerminalRGB(hex: 0xD2A8FF), // 13 bright magenta
            TerminalRGB(hex: 0x56D4DD), // 14 bright cyan
            TerminalRGB(hex: 0xF0F6FC), // 15 bright white
        ]
    )

    public static let defaultLight = TerminalTheme(
        name: "MiniHarness Light",
        foreground: TerminalRGB(hex: 0x1F2328),
        background: TerminalRGB(hex: 0xFFFFFF),
        cursor: TerminalRGB(hex: 0x0969DA),
        cursorText: TerminalRGB(hex: 0xFFFFFF),
        selection: TerminalRGB(hex: 0x0969DA),
        selectionAlpha: 0.25,
        ansiPalette: [
            TerminalRGB(hex: 0x24292F), // 0 black
            TerminalRGB(hex: 0xCF222E), // 1 red
            TerminalRGB(hex: 0x116329), // 2 green
            TerminalRGB(hex: 0x4D2D00), // 3 yellow
            TerminalRGB(hex: 0x0969DA), // 4 blue
            TerminalRGB(hex: 0x8250DF), // 5 magenta
            TerminalRGB(hex: 0x1B7C83), // 6 cyan
            TerminalRGB(hex: 0x6E7781), // 7 white
            TerminalRGB(hex: 0x57606A), // 8 bright black
            TerminalRGB(hex: 0xA40E26), // 9 bright red
            TerminalRGB(hex: 0x1A7F37), // 10 bright green
            TerminalRGB(hex: 0x633C01), // 11 bright yellow
            TerminalRGB(hex: 0x218BFF), // 12 bright blue
            TerminalRGB(hex: 0xA475F9), // 13 bright magenta
            TerminalRGB(hex: 0x3192AA), // 14 bright cyan
            TerminalRGB(hex: 0x8C959F), // 15 bright white
        ]
    )
}

// MARK: - Cell Style & Grid Primitives

public struct TerminalStyleAttributes: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let bold          = TerminalStyleAttributes(rawValue: 1 << 0)
    public static let dim           = TerminalStyleAttributes(rawValue: 1 << 1)
    public static let italic        = TerminalStyleAttributes(rawValue: 1 << 2)
    public static let underline     = TerminalStyleAttributes(rawValue: 1 << 3)
    public static let blink         = TerminalStyleAttributes(rawValue: 1 << 4)
    public static let inverse       = TerminalStyleAttributes(rawValue: 1 << 5)
    public static let hidden        = TerminalStyleAttributes(rawValue: 1 << 6)
    public static let strikethrough = TerminalStyleAttributes(rawValue: 1 << 7)
}

public struct TerminalStyle: Sendable, Equatable, Hashable {
    public var foreground: TerminalColor
    public var background: TerminalColor
    public var attributes: TerminalStyleAttributes
    /// Non-zero index into the buffer's OSC 8 hyperlink table.
    public var hyperlinkID: UInt32

    public static let `default` = TerminalStyle(
        foreground: .defaultForeground,
        background: .defaultBackground,
        attributes: [],
        hyperlinkID: 0
    )

    public init(
        foreground: TerminalColor = .defaultForeground,
        background: TerminalColor = .defaultBackground,
        attributes: TerminalStyleAttributes = [],
        hyperlinkID: UInt32 = 0
    ) {
        self.foreground = foreground
        self.background = background
        self.attributes = attributes
        self.hyperlinkID = hyperlinkID
    }
}

/// Single display cell in the terminal grid.
/// Wide characters occupy two consecutive cells: the leading cell has `width == 2` and the
/// trailing continuation cell has `width == 0` with empty `content`.
public struct TerminalCell: Sendable, Equatable, Hashable {
    public var content: String
    public var width: UInt8
    public var style: TerminalStyle

    public static let empty = TerminalCell(content: " ", width: 1, style: .default)

    public static func blank(style: TerminalStyle) -> TerminalCell {
        TerminalCell(content: " ", width: 1, style: style)
    }

    public static func continuation(style: TerminalStyle) -> TerminalCell {
        TerminalCell(content: "", width: 0, style: style)
    }

    public init(content: String, width: UInt8, style: TerminalStyle) {
        self.content = content
        self.width = width
        self.style = style
    }

    public var isContinuation: Bool {
        width == 0
    }

    public var isWideLead: Bool {
        width == 2
    }
}

/// Single row of cells in either scrollback history or the active screen.
public struct TerminalLine: Sendable, Equatable {
    public var cells: [TerminalCell]
    /// True if this line wrapped softly onto the next row (DECAWM), false if terminated by a hard newline.
    public var isWrapped: Bool

    public init(cells: [TerminalCell], isWrapped: Bool = false) {
        self.cells = cells
        self.isWrapped = isWrapped
    }

    public static func blank(columns: Int, style: TerminalStyle = .default) -> TerminalLine {
        TerminalLine(
            cells: Array(repeating: TerminalCell.blank(style: style), count: max(1, columns)),
            isWrapped: false
        )
    }
}

// MARK: - Cursor, Modes & Selection

public enum TerminalCursorStyle: Sendable, Equatable, Hashable {
    case block
    case underline
    case bar
}

public struct TerminalCursor: Sendable, Equatable, Hashable {
    public var row: Int
    public var column: Int
    public var visible: Bool
    public var style: TerminalCursorStyle
    /// True when a character was written at the rightmost column and the next printable
    /// character should wrap before printing (standard VT100 xenl / pending wrap behavior).
    public var pendingWrap: Bool

    public init(
        row: Int = 0,
        column: Int = 0,
        visible: Bool = true,
        style: TerminalCursorStyle = .block,
        pendingWrap: Bool = false
    ) {
        self.row = row
        self.column = column
        self.visible = visible
        self.style = style
        self.pendingWrap = pendingWrap
    }
}

public enum TerminalMouseReportingMode: Sendable, Equatable, Hashable {
    case none
    case x10
    case normal
    case buttonEvent
    case anyEvent
}

public struct TerminalModes: Sendable, Equatable, Hashable {
    /// DECAWM (?7): automatic right-margin wrapping.
    public var autoWrap: Bool = true
    /// DECOM (?6): cursor addressing relative to scroll margins.
    public var originMode: Bool = false
    /// IRM (4): insert vs replace mode.
    public var insertMode: Bool = false
    /// DECTCEM (?25): cursor visibility.
    public var cursorVisible: Bool = true
    /// DECCKM (?1): application cursor keys (`ESC O A` vs `ESC [ A`).
    public var applicationCursorKeys: Bool = false
    /// DECKPAM / DECKPNM: application keypad mode.
    public var applicationKeypad: Bool = false
    /// ?2004: bracketed paste mode.
    public var bracketedPaste: Bool = false
    /// ?47 / ?1047 / ?1049: alternate screen buffer active.
    public var alternateScreenActive: Bool = false
    /// LNM (20): LF performs CR+LF.
    public var lineFeedNewLineMode: Bool = false
    /// ?1004: send focus in/out CSI I / CSI O events.
    public var focusEvents: Bool = false
    /// ?9 / ?1000 / ?1002 / ?1003 mouse reporting.
    public var mouseReporting: TerminalMouseReportingMode = .none
    /// ?1006 SGR extended mouse encoding.
    public var sgrMouseEncoding: Bool = false

    public init() {}
}

/// Absolute cell coordinate across the combined `[scrollback..., screen...]` virtual buffer.
public struct TerminalPoint: Sendable, Equatable, Hashable, Comparable {
    public let row: Int
    public let column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }

    public static func < (lhs: TerminalPoint, rhs: TerminalPoint) -> Bool {
        if lhs.row != rhs.row {
            return lhs.row < rhs.row
        }
        return lhs.column < rhs.column
    }
}

/// Inclusive cell range representing a user text selection across scrollback and screen rows.
public struct TerminalSelection: Sendable, Equatable, Hashable {
    public var anchor: TerminalPoint
    public var focus: TerminalPoint

    public init(anchor: TerminalPoint, focus: TerminalPoint) {
        self.anchor = anchor
        self.focus = focus
    }

    public var start: TerminalPoint {
        min(anchor, focus)
    }

    public var end: TerminalPoint {
        max(anchor, focus)
    }

    public func contains(row: Int, column: Int) -> Bool {
        let point = TerminalPoint(row: row, column: column)
        return point >= start && point <= end
    }
}
