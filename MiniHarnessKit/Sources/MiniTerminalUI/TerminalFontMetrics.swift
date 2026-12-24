import CoreGraphics
import CoreText
import Foundation
import MiniRuntimeSPI

/// Monospace font metrics computed via CoreText for exact grid sizing and glyph alignment
/// across both iOS rendering and macOS layout unit tests.
public struct TerminalFontMetrics: Sendable, Equatable {
    public let fontName: String
    public let fontSize: CGFloat
    public let cellWidth: CGFloat
    public let lineHeight: CGFloat
    public let ascent: CGFloat
    public let descent: CGFloat
    public let leading: CGFloat

    public static let minFontSize: CGFloat = 9.0
    public static let maxFontSize: CGFloat = 28.0
    public static let defaultFontSize: CGFloat = 13.0

    public init(
        fontName: String = "Menlo-Regular",
        fontSize: CGFloat = TerminalFontMetrics.defaultFontSize,
        lineHeightMultiplier: CGFloat = 1.15
    ) {
        let clampedSize = max(Self.minFontSize, min(Self.maxFontSize, fontSize))
        self.fontName = fontName
        self.fontSize = clampedSize

        let ctFont = Self.makeCTFont(name: fontName, size: clampedSize, bold: false, italic: false)
        let asc = CTFontGetAscent(ctFont)
        let desc = CTFontGetDescent(ctFont)
        let lead = CTFontGetLeading(ctFont)

        // Measure the exact advance of ASCII 'M' in this monospace font.
        var glyph: CGGlyph = 0
        var char: UniChar = 0x004D // 'M'
        var advance = CGSize.zero
        if CTFontGetGlyphsForCharacters(ctFont, &char, &glyph, 1) {
            CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &advance, 1)
        }

        let measuredWidth = advance.width > 0 ? ceil(advance.width * 100.0) / 100.0 : ceil(clampedSize * 0.6)
        let rawLineHeight = asc + desc + lead
        let computedLineHeight = max(ceil(rawLineHeight * lineHeightMultiplier), ceil(clampedSize))

        self.cellWidth = max(1.0, measuredWidth)
        self.ascent = asc
        self.descent = desc
        self.leading = lead
        self.lineHeight = max(1.0, computedLineHeight)
    }

    /// Computes how many columns and rows fit inside `viewportSize` with the given insets.
    public func gridSize(
        for viewportSize: CGSize,
        horizontalInset: CGFloat = 8.0,
        verticalInset: CGFloat = 6.0
    ) -> PTYSize {
        let usableWidth = max(cellWidth, viewportSize.width - horizontalInset * 2.0)
        let usableHeight = max(lineHeight, viewportSize.height - verticalInset * 2.0)
        let cols = max(1, Int(floor(usableWidth / cellWidth)))
        let rows = max(1, Int(floor(usableHeight / lineHeight)))
        return PTYSize(columns: UInt16(clamping: cols), rows: UInt16(clamping: rows))
    }

    /// Creates a CoreText font with optional bold/italic symbolic traits, falling back cleanly
    /// to system monospace (`CTFontCreateUIFontForLanguage(.userFixedPitch, ...)`).
    public static func makeCTFont(
        name: String,
        size: CGFloat,
        bold: Bool,
        italic: Bool
    ) -> CTFont {
        let base: CTFont
        let named = CTFontCreateWithName(name as CFString, size, nil)
        let actualName = CTFontCopyPostScriptName(named) as String
        if actualName.isEmpty {
            base = CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil) ?? named
        } else {
            base = named
        }

        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        guard !traits.isEmpty else { return base }

        if let styled = CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) {
            return styled
        }
        return base
    }
}
