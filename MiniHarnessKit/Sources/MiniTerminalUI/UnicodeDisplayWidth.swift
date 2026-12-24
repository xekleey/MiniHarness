import Foundation

/// Pure-Swift terminal cell display width classifier (POSIX `wcwidth` + Unicode East Asian Width
/// + Emoji presentation + Combining/ZWJ/Variation Selector rules).
public enum UnicodeDisplayWidth {
    /// Classification of how a Unicode scalar contributes to terminal cell columns.
    public enum ScalarCategory: Sendable, Equatable {
        /// Zero-width combining mark, variation selector, ZWJ/ZWNJ, or skin tone modifier
        /// that attaches to the preceding cell's grapheme cluster.
        case combiningOrExtend
        /// Non-printable control or format scalar that occupies 0 columns and is not appended.
        case zeroWidthIgnorable
        /// Standard single-column narrow glyph.
        case narrow
        /// Double-column wide glyph (CJK, Hangul, Fullwidth, Emoji).
        case wide
    }

    /// Returns the terminal column width (`0`, `1`, or `2`) for a single Unicode scalar.
    public static func width(of scalar: Unicode.Scalar) -> UInt8 {
        switch classify(scalar) {
        case .combiningOrExtend, .zeroWidthIgnorable:
            return 0
        case .narrow:
            return 1
        case .wide:
            return 2
        }
    }

    /// Returns whether `scalar` should extend the preceding cell's grapheme cluster
    /// (combining marks, variation selectors, ZWJ, skin-tone modifiers).
    public static func isCombiningOrExtend(_ scalar: Unicode.Scalar) -> Bool {
        classify(scalar) == .combiningOrExtend
    }

    public static func classify(_ scalar: Unicode.Scalar) -> ScalarCategory {
        let v = scalar.value

        // Fast path: printable ASCII.
        if v >= 0x20 && v <= 0x7E {
            return .narrow
        }
        // C0 / DEL / C1 controls.
        if v < 0x20 || (v >= 0x7F && v <= 0x9F) {
            return .zeroWidthIgnorable
        }
        // Soft hyphen is narrow in terminals unless suppressed; keep standard wcwidth=1 for 0xAD.
        if v == 0x00AD {
            return .narrow
        }

        // Variation selectors, ZWJ, ZWNJ, Keycap combining enclosing mark, Emoji skin-tone modifiers.
        if v == 0x200D || v == 0x200C || v == 0x20E3 {
            return .combiningOrExtend
        }
        if (v >= 0xFE00 && v <= 0xFE0F) || (v >= 0xE0100 && v <= 0xE01EF) {
            return .combiningOrExtend
        }
        if v >= 0x1F3FB && v <= 0x1F3FF {
            return .combiningOrExtend
        }
        // Tag characters used in subdivision flag emoji sequences (e.g. England/Scotland/Wales).
        if v >= 0xE0020 && v <= 0xE007F {
            return .combiningOrExtend
        }

        // Zero-width space / BOM / directional formatting characters.
        if v == 0x200B || v == 0xFEFF || (v >= 0x200E && v <= 0x200F) || (v >= 0x202A && v <= 0x202E) || (v >= 0x2060 && v <= 0x206F) {
            return .zeroWidthIgnorable
        }

        // Unicode General Category Mn / Me (non-spacing / enclosing combining marks).
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark:
            return .combiningOrExtend
        default:
            break
        }

        // Emoji with default emoji presentation (Unicode UTS #51) occupy 2 cells in modern terminals.
        if scalar.properties.isEmojiPresentation {
            return .wide
        }
        // Regional Indicator Symbols (flags: pairs of U+1F1E6...U+1F1FF).
        if v >= 0x1F1E6 && v <= 0x1F1FF {
            return .wide
        }

        // East Asian Wide (W) and Fullwidth (F) ranges (Unicode 15.1 / 16.0).
        if isEastAsianWide(v) {
            return .wide
        }

        return .narrow
    }

    private static func isEastAsianWide(_ v: UInt32) -> Bool {
        switch v {
        case 0x1100...0x115F,   // Hangul Jamo init consonants
             0x231A...0x231B,   // Watch, Hourglass
             0x2329...0x232A,   // Angle brackets
             0x23E9...0x23EC,   // Media arrows
             0x23F0, 0x23F3,
             0x25FD...0x25FE,
             0x2614...0x2615,
             0x2648...0x2653,
             0x267F, 0x2693, 0x26A1,
             0x26AA...0x26AB,
             0x26BD...0x26BE,
             0x26C4...0x26C5,
             0x26CE, 0x26D4, 0x26EA,
             0x26F2...0x26F3,
             0x26F5, 0x26FA, 0x26FD,
             0x2705,
             0x270A...0x270B,
             0x2728, 0x274C, 0x274E,
             0x2753...0x2755,
             0x2757,
             0x2795...0x2797,
             0x27B0, 0x27BF,
             0x2B1B...0x2B1C,
             0x2B50, 0x2B55,
             0x2E80...0x2EFF,   // CJK Radicals Supplement
             0x2F00...0x2FDF,   // Kangxi Radicals
             0x2FF0...0x2FFF,   // Ideographic Description Characters
             0x3000...0x303E,   // CJK Symbols and Punctuation
             0x3041...0x3096,   // Hiragana
             0x3099...0x30FF,   // Hiragana/Katakana
             0x3105...0x312F,   // Bopomofo
             0x3131...0x318E,   // Hangul Compatibility Jamo
             0x3190...0x31E3,   // Kanbun / CJK Strokes
             0x31F0...0x321E,   // Katakana Phonetic Extensions / Enclosed CJK
             0x3220...0x3247,
             0x3250...0x4DBF,   // CJK Unified Ideographs Extension A
             0x4E00...0xA48C,   // CJK Unified Ideographs & Yi
             0xA490...0xA4C6,   // Yi Radicals
             0xA960...0xA97C,   // Hangul Jamo Extended-A
             0xAC00...0xD7A3,   // Hangul Syllables
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0xFE10...0xFE19,   // Vertical Forms
             0xFE30...0xFE6B,   // CJK Compatibility Forms & Small Form Variants
             0xFF01...0xFF60,   // Fullwidth ASCII & Punctuation
             0xFFE0...0xFFE6,   // Fullwidth Currency/Symbols
             0x16FE0...0x16FE4,
             0x16FF0...0x16FF1,
             0x17000...0x187F7, // Tangut
             0x18800...0x18CD5,
             0x18D00...0x18D08,
             0x1AFF0...0x1B2FB, // Kana Extended / Nushu
             0x1F004, 0x1F0CF,
             0x1F18E,
             0x1F191...0x1F19A,
             0x1F200...0x1F202,
             0x1F210...0x1F23B,
             0x1F240...0x1F248,
             0x1F250...0x1F251,
             0x1F260...0x1F265,
             0x1F300...0x1F64F, // Misc Symbols & Pictographs, Emoticons
             0x1F680...0x1F6FF, // Transport & Map Symbols
             0x1F900...0x1FAFF, // Supplemental Symbols & Pictographs, Extended-A
             0x20000...0x2FFFD, // CJK Extension B..F
             0x30000...0x3FFFD: // CJK Extension G..I
            return true
        default:
            return false
        }
    }
}
