import UIKit

/// Pure UIKit Apple HIG semantic color palette, San Francisco typography, and editorial spacing
/// tokens for the chat transcript.
///
/// All colors are dynamic `UIColor` system or trait-aware providers, so switching Light / Dark
/// mode updates rendered `NSAttributedString`s, pills, borders, and surfaces automatically.
enum ChatTranscriptTheme {
    // MARK: - Horizontal Layout Insets (Apple Editorial Rhythm)

    static let horizontalPadding: CGFloat = 20
    static let topContentPadding: CGFloat = 16
    static let bottomContentPadding: CGFloat = 22

    // MARK: - Block Vertical Spacing

    static let turnSpacing: CGFloat = 24
    static let intraTurnPhaseSpacing: CGFloat = 14
    static let workRunHeaderToStepSpacing: CGFloat = 8
    static let workRunStepSpacing: CGFloat = 12
    static let reasoningToToolSpacing: CGFloat = 6
    static let consecutiveToolGroupSpacing: CGFloat = 8
    static let intraTurnLiveStatusSpacing: CGFloat = 10
    static let intraParagraphSpacing: CGFloat = 12
    static let intraHeadingTopSpacing: CGFloat = 22
    static let intraSubheadingTopSpacing: CGFloat = 16
    static let intraListSpacing: CGFloat = 6
    static let intraCardSpacing: CGFloat = 14
    static let intraFooterSpacing: CGFloat = 12

    // MARK: - Continuous Corner Radii

    static let cardCornerRadius: CGFloat = 16
    static let bubbleCornerRadius: CGFloat = 22
    static let inlineCodeCornerRadius: CGFloat = 5.5

    // MARK: - Custom AttributedString Keys

    /// Marks inline code runs so `ChatSelectableTextView` draws crisp rounded pills instead of
    /// harsh 90-degree `.backgroundColor` rectangles.
    static let inlineCodePillKey = NSAttributedString.Key("MiniHarnessInlineCodePill")

    // MARK: - Dynamic Apple Semantic Colors

    static let background = UIColor.systemBackground

    static let primaryText = UIColor.label
    static let secondaryText = UIColor.secondaryLabel
    static let tertiaryText = UIColor.tertiaryLabel

    static let link = UIColor.systemBlue

    static let inlineCodeText = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.92, green: 0.94, blue: 0.98, alpha: 1)
            : UIColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1)
    }

    static let inlineCodeBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.tertiarySystemFill.resolvedColor(with: traits)
            : UIColor(red: 0.935, green: 0.945, blue: 0.962, alpha: 1)
    }

    static let quoteBar = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.systemBlue.withAlphaComponent(0.55)
            : UIColor.systemBlue.withAlphaComponent(0.45)
    }

    static let quoteBarNested = UIColor.separator

    static let divider = UIColor.separator.withAlphaComponent(0.55)

    // User Message Bubble (Apple Messages-inspired System Blue Liquid Glass)
    static let userBubbleTint = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.04, green: 0.52, blue: 1.0, alpha: 0.86)
            : UIColor(red: 0.00, green: 0.48, blue: 1.0, alpha: 0.90)
    }

    static let userBubbleFallbackFill = UIColor.systemBlue

    static let userBubbleText = UIColor.white

    // Calm Elevated Content Surfaces (No heavy wireframe boxes)
    static let cardFill = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.110, green: 0.114, blue: 0.125, alpha: 1)
            : UIColor.secondarySystemBackground.resolvedColor(with: traits)
    }

    static let cardBorder = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.08)
            : UIColor.black.withAlphaComponent(0.06)
    }

    // Independent Liquid Glass Tool Capsules (calibrated for crisp separation on pure Light/Dark canvases)
    static let toolCapsuleGlassTint = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.055)
            : UIColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 0.24)
    }

    static let toolCapsuleErrorGlassTint = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.systemRed.withAlphaComponent(0.18)
            : UIColor.systemRed.withAlphaComponent(0.11)
    }

    static let toolCapsuleFallbackFill = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.135, green: 0.140, blue: 0.155, alpha: 0.92)
            : UIColor(red: 0.958, green: 0.962, blue: 0.972, alpha: 0.95)
    }

    static let toolCapsuleFallbackBorder = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.11)
            : UIColor.black.withAlphaComponent(0.075)
    }

    static let toolCapsuleErrorFallbackBorder = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.systemRed.withAlphaComponent(0.36)
            : UIColor.systemRed.withAlphaComponent(0.28)
    }

    static let subtleSeparator = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.09)
            : UIColor.black.withAlphaComponent(0.07)
    }

    static let controlPillFill = UIColor.tertiarySystemFill

    // Assistant Footer Chrome & Apple Editorial Footnote Typography
    static let footerIconTint = UIColor.secondaryLabel

    static let footerIconHighlightFill = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.11)
            : UIColor.black.withAlphaComponent(0.065)
    }

    static let footerStepperFill = UIColor.tertiarySystemFill

    static let footerMetaPrimaryText = UIColor.secondaryLabel

    static let footerMetaSecondaryText = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.secondaryLabel.resolvedColor(with: traits).withAlphaComponent(0.80)
            : UIColor.secondaryLabel.resolvedColor(with: traits).withAlphaComponent(0.76)
    }

    static let footerMetaSeparator = UIColor.quaternaryLabel

    static let codeBlockFill = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.098, green: 0.102, blue: 0.116, alpha: 1)
            : UIColor(red: 0.965, green: 0.969, blue: 0.978, alpha: 1)
    }

    static let codeHeaderFill = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.125, green: 0.130, blue: 0.146, alpha: 1)
            : UIColor(red: 0.945, green: 0.950, blue: 0.963, alpha: 1)
    }

    static let mathSurfaceFill = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.106, green: 0.110, blue: 0.122, alpha: 1)
            : UIColor(red: 0.969, green: 0.972, blue: 0.980, alpha: 1)
    }

    static let tableBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.102, green: 0.106, blue: 0.118, alpha: 1)
            : UIColor.systemBackground.resolvedColor(with: traits)
    }

    static let tableHeaderBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.138, green: 0.143, blue: 0.160, alpha: 1)
            : UIColor(red: 0.962, green: 0.966, blue: 0.976, alpha: 1)
    }

    static let tableBorder = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.10)
            : UIColor.black.withAlphaComponent(0.08)
    }

    // MARK: - Xcode Default Light & Dark Syntax Highlighting Palette

    static let syntaxPlain = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.92, green: 0.93, blue: 0.96, alpha: 1)
            : UIColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1)
    }

    static let syntaxKeyword = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.99, green: 0.37, blue: 0.64, alpha: 1)
            : UIColor(red: 0.61, green: 0.14, blue: 0.58, alpha: 1)
    }

    static let syntaxString = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.99, green: 0.42, blue: 0.36, alpha: 1)
            : UIColor(red: 0.77, green: 0.10, blue: 0.09, alpha: 1)
    }

    static let syntaxNumber = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.82, green: 0.75, blue: 0.41, alpha: 1)
            : UIColor(red: 0.11, green: 0.00, blue: 0.81, alpha: 1)
    }

    static let syntaxComment = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.42, green: 0.47, blue: 0.53, alpha: 1)
            : UIColor(red: 0.36, green: 0.42, blue: 0.47, alpha: 1)
    }

    static let syntaxType = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.36, green: 0.78, blue: 0.98, alpha: 1)
            : UIColor(red: 0.04, green: 0.39, blue: 0.49, alpha: 1)
    }

    static let syntaxAttribute = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.75, green: 0.56, blue: 0.98, alpha: 1)
            : UIColor(red: 0.39, green: 0.22, blue: 0.13, alpha: 1)
    }

    // MARK: - San Francisco Typography & Optical Kerning

    static let bodyFontSize: CGFloat = 16.5
    static let bodyLineSpacing: CGFloat = 5.0
    static let codeFontSize: CGFloat = 13.5
    static let codeLineSpacing: CGFloat = 4.4
    static let tableCellFontSize: CGFloat = 14.0
    static let tableCellLineSpacing: CGFloat = 3.6

    static func bodyFont(weight: UIFont.Weight = .regular) -> UIFont {
        UIFont.systemFont(ofSize: bodyFontSize, weight: weight)
    }

    static func headingFont(level: Int) -> UIFont {
        let clamped = max(1, min(level, 6))
        switch clamped {
        case 1: return UIFont.systemFont(ofSize: 23.5, weight: .bold)
        case 2: return UIFont.systemFont(ofSize: 20.0, weight: .semibold)
        case 3: return UIFont.systemFont(ofSize: 17.5, weight: .semibold)
        case 4: return UIFont.systemFont(ofSize: 16.5, weight: .semibold)
        case 5: return UIFont.systemFont(ofSize: 15.5, weight: .semibold)
        default: return UIFont.systemFont(ofSize: 14.5, weight: .semibold)
        }
    }

    static func headingKern(level: Int) -> CGFloat {
        switch max(1, min(level, 6)) {
        case 1: return -0.45
        case 2: return -0.32
        case 3: return -0.18
        case 4: return -0.08
        default: return 0
        }
    }

    static func inlineCodeFont(baseSize: CGFloat = bodyFontSize) -> UIFont {
        UIFont.monospacedSystemFont(ofSize: (baseSize * 0.84).rounded(.toNearestOrAwayFromZero), weight: .regular)
    }

    static func codeBlockFont() -> UIFont {
        UIFont.monospacedSystemFont(ofSize: codeFontSize, weight: .regular)
    }

    static func tableCellFont(isHeader: Bool) -> UIFont {
        isHeader
            ? UIFont.systemFont(ofSize: 13.0, weight: .semibold)
            : UIFont.systemFont(ofSize: tableCellFontSize, weight: .regular)
    }

    static func font(with baseFont: UIFont, bold: Bool, italic: Bool) -> UIFont {
        var traits = baseFont.fontDescriptor.symbolicTraits
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        if let descriptor = baseFont.fontDescriptor.withSymbolicTraits(traits) {
            return UIFont(descriptor: descriptor, size: baseFont.pointSize)
        }
        return baseFont
    }

    /// Formats raw fenced-code language tags into clean Apple DocC-style display names.
    static func displayLanguageName(for raw: String?) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return String(localized: "Code")
        }
        switch trimmed.lowercased() {
        case "swift": return "Swift"
        case "py", "python", "python3": return "Python"
        case "js", "javascript", "mjs", "cjs": return "JavaScript"
        case "jsx": return "JSX"
        case "ts", "typescript": return "TypeScript"
        case "tsx": return "TSX"
        case "json", "jsonc": return "JSON"
        case "html", "htm", "xhtml": return "HTML"
        case "svg": return "SVG"
        case "xml": return "XML"
        case "css": return "CSS"
        case "scss": return "SCSS"
        case "sh", "shell": return "Shell"
        case "bash": return "Bash"
        case "zsh": return "Zsh"
        case "sql", "sqlite", "postgres", "postgresql", "mysql": return "SQL"
        case "rs", "rust": return "Rust"
        case "go", "golang": return "Go"
        case "c": return "C"
        case "cpp", "cc", "cxx", "c++": return "C++"
        case "objc", "objective-c": return "Objective-C"
        case "java": return "Java"
        case "kt", "kotlin": return "Kotlin"
        case "yml", "yaml": return "YAML"
        case "toml": return "TOML"
        case "md", "markdown": return "Markdown"
        case "diff": return "Diff"
        case "dockerfile", "docker": return "Dockerfile"
        default: return trimmed.uppercased()
        }
    }
}

/// Thread-safe immutable box around `NSAttributedString` for Swift 6 strict concurrency.
struct ImmutableAttributedText: @unchecked Sendable, Equatable {
    let storage: NSAttributedString

    init(_ attributedString: NSAttributedString) {
        self.storage = NSAttributedString(attributedString: attributedString)
    }

    var length: Int { storage.length }
    var string: String { storage.string }

    static func == (lhs: ImmutableAttributedText, rhs: ImmutableAttributedText) -> Bool {
        lhs.storage.isEqual(to: rhs.storage)
    }
}
