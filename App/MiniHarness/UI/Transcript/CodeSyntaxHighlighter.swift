import Foundation
import UIKit

// MARK: - HTML / SVG Preview Detector

enum CodeBlockPreviewDetector: Sendable {
    enum Kind: String, Equatable, Sendable {
        case html
        case svg

        var displayTitle: String {
            switch self {
            case .html: return String(localized: "HTML Preview")
            case .svg: return String(localized: "SVG Preview")
            }
        }
    }

    /// Detects whether a fenced code block can be rendered live inside `LocalWebPreviewViewController`.
    static func detect(language: String?, code: String) -> Kind? {
        let normalizedLang = language?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let normalizedLang, !normalizedLang.isEmpty {
            switch normalizedLang {
            case "html", "htm", "xhtml":
                return .html
            case "svg":
                return .svg
            default:
                break
            }
        }

        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 12 else { return nil }
        let lowerPrefix = trimmed.prefix(256).lowercased()

        if lowerPrefix.hasPrefix("<!doctype html") || lowerPrefix.hasPrefix("<html") {
            return .html
        }
        if lowerPrefix.hasPrefix("<svg") || (lowerPrefix.hasPrefix("<?xml") && lowerPrefix.contains("<svg")) {
            return .svg
        }
        return nil
    }
}

// MARK: - Native Single-Pass Swift Syntax Highlighter (Zero JSContext Overhead)

/// Fast, pure-Swift, `Sendable` single-pass syntax highlighter designed to run off the Main Thread.
/// Produces an `NSAttributedString` using dynamic `UIColor`s so Light/Dark switches cost zero re-work.
enum CodeSyntaxHighlighter: Sendable {
    private enum LanguageFamily {
        case swift
        case python
        case jsTS
        case json
        case markup
        case css
        case shell
        case sql
        case rust
        case go
        case cLike
        case yaml
        case plain
    }

    static func highlight(code: String, language: String?) -> ImmutableAttributedText {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = ChatTranscriptTheme.codeLineSpacing
        paragraph.lineBreakMode = .byClipping

        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: ChatTranscriptTheme.codeBlockFont(),
            .foregroundColor: ChatTranscriptTheme.syntaxPlain,
            .paragraphStyle: paragraph,
        ]

        let result = NSMutableAttributedString(string: code, attributes: baseAttributes)
        guard !code.isEmpty else { return ImmutableAttributedText(result) }

        let family = classify(language: language)
        guard family != .plain else { return ImmutableAttributedText(result) }

        switch family {
        case .markup:
            highlightMarkup(code, into: result)
        case .json:
            highlightJSON(code, into: result)
        default:
            highlightCodeLike(code, family: family, into: result)
        }

        return ImmutableAttributedText(result)
    }

    // MARK: - Language Classification

    private static func classify(language: String?) -> LanguageFamily {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return .plain
        }
        switch raw {
        case "swift":
            return .swift
        case "py", "python", "python3":
            return .python
        case "js", "javascript", "jsx", "ts", "typescript", "tsx", "mjs", "cjs":
            return .jsTS
        case "json", "jsonc":
            return .json
        case "html", "htm", "xhtml", "xml", "svg":
            return .markup
        case "css", "scss", "less":
            return .css
        case "sh", "bash", "zsh", "shell", "fish":
            return .shell
        case "sql", "sqlite", "postgres", "postgresql", "mysql":
            return .sql
        case "rs", "rust":
            return .rust
        case "go", "golang":
            return .go
        case "c", "h", "cpp", "cc", "cxx", "hpp", "objc", "objective-c", "m", "mm", "java", "kt", "kotlin", "cs", "csharp", "dart":
            return .cLike
        case "yml", "yaml", "toml":
            return .yaml
        default:
            return .plain
        }
    }

    // MARK: - General Code Scanner (Single Pass Over UTF-16)

    private static func highlightCodeLike(_ code: String, family: LanguageFamily, into output: NSMutableAttributedString) {
        let keywords = keywordSet(for: family)
        let supportsHashComment = (family == .python || family == .shell || family == .yaml)
        let supportsSlashComment = (family != .python && family != .shell && family != .yaml && family != .sql)
        let supportsDashComment = (family == .sql)

        let utf16 = Array(code.utf16)
        let n = utf16.count
        var i = 0

        @inline(__always)
        func applyColor(_ color: UIColor, start: Int, end: Int) {
            guard end > start else { return }
            output.addAttribute(.foregroundColor, value: color, range: NSRange(location: start, length: end - start))
        }

        while i < n {
            let ch = utf16[i]

            // Line comment: //
            if supportsSlashComment && ch == 0x2F && i + 1 < n && utf16[i + 1] == 0x2F {
                let start = i
                i += 2
                while i < n && utf16[i] != 0x0A { i += 1 }
                applyColor(ChatTranscriptTheme.syntaxComment, start: start, end: i)
                continue
            }

            // Block comment: /* ... */
            if supportsSlashComment && ch == 0x2F && i + 1 < n && utf16[i + 1] == 0x2A {
                let start = i
                i += 2
                while i + 1 < n && !(utf16[i] == 0x2A && utf16[i + 1] == 0x2F) { i += 1 }
                i = min(n, i + 2)
                applyColor(ChatTranscriptTheme.syntaxComment, start: start, end: i)
                continue
            }

            // Hash comment: # ...
            if supportsHashComment && ch == 0x23 {
                let start = i
                i += 1
                while i < n && utf16[i] != 0x0A { i += 1 }
                applyColor(ChatTranscriptTheme.syntaxComment, start: start, end: i)
                continue
            }

            // SQL comment: -- ...
            if supportsDashComment && ch == 0x2D && i + 1 < n && utf16[i + 1] == 0x2D {
                let start = i
                i += 2
                while i < n && utf16[i] != 0x0A { i += 1 }
                applyColor(ChatTranscriptTheme.syntaxComment, start: start, end: i)
                continue
            }

            // Strings: "...", '...', `...`
            if ch == 0x22 || ch == 0x27 || (family == .jsTS && ch == 0x60) {
                let quote = ch
                let start = i
                // Triple quotes """ or '''
                if (quote == 0x22 || quote == 0x27) && i + 2 < n && utf16[i + 1] == quote && utf16[i + 2] == quote {
                    i += 3
                    while i + 2 < n && !(utf16[i] == quote && utf16[i + 1] == quote && utf16[i + 2] == quote) {
                        if utf16[i] == 0x5C { i += 1 }
                        i += 1
                    }
                    i = min(n, i + 3)
                } else {
                    i += 1
                    while i < n && utf16[i] != quote && utf16[i] != 0x0A {
                        if utf16[i] == 0x5C && i + 1 < n { i += 2 } else { i += 1 }
                    }
                    if i < n && utf16[i] == quote { i += 1 }
                }
                applyColor(ChatTranscriptTheme.syntaxString, start: start, end: i)
                continue
            }

            // Attributes / Decorators / Directives: @identifier or #directive
            if ch == 0x40 || (family == .swift && ch == 0x23) || (family == .cLike && ch == 0x23) {
                let start = i
                i += 1
                while i < n && isIdentContinue(utf16[i]) { i += 1 }
                if i > start + 1 {
                    applyColor(ChatTranscriptTheme.syntaxAttribute, start: start, end: i)
                }
                continue
            }

            // Numbers
            if isDigit(ch) && (i == 0 || !isIdentContinue(utf16[i - 1])) {
                let start = i
                if ch == 0x30 && i + 1 < n && (utf16[i + 1] == 0x78 || utf16[i + 1] == 0x58) {
                    i += 2
                    while i < n && (isHexDigit(utf16[i]) || utf16[i] == 0x5F) { i += 1 }
                } else {
                    while i < n && (isDigit(utf16[i]) || utf16[i] == 0x2E || utf16[i] == 0x5F) { i += 1 }
                }
                applyColor(ChatTranscriptTheme.syntaxNumber, start: start, end: i)
                continue
            }

            // Identifiers / Keywords / Types
            if isIdentStart(ch) {
                let start = i
                i += 1
                while i < n && isIdentContinue(utf16[i]) { i += 1 }
                let token = String(utf16CodeUnits: Array(utf16[start..<i]), count: i - start)
                let lookup = (family == .sql) ? token.lowercased() : token
                if keywords.contains(lookup) {
                    applyColor(ChatTranscriptTheme.syntaxKeyword, start: start, end: i)
                } else if family != .sql && family != .shell && family != .yaml,
                          let first = token.utf16.first,
                          first >= 0x41 && first <= 0x5A,
                          token.count > 1 {
                    applyColor(ChatTranscriptTheme.syntaxType, start: start, end: i)
                }
                continue
            }

            i += 1
        }
    }

    // MARK: - JSON Scanner

    private static func highlightJSON(_ code: String, into output: NSMutableAttributedString) {
        let utf16 = Array(code.utf16)
        let n = utf16.count
        var i = 0

        while i < n {
            let ch = utf16[i]
            if ch == 0x22 { // "
                let start = i
                i += 1
                while i < n && utf16[i] != 0x22 && utf16[i] != 0x0A {
                    if utf16[i] == 0x5C && i + 1 < n { i += 2 } else { i += 1 }
                }
                if i < n && utf16[i] == 0x22 { i += 1 }

                // Peek ahead past spaces to see if followed by ':' (JSON key)
                var j = i
                while j < n && (utf16[j] == 0x20 || utf16[j] == 0x09) { j += 1 }
                let isKey = (j < n && utf16[j] == 0x3A)
                let color = isKey ? ChatTranscriptTheme.syntaxType : ChatTranscriptTheme.syntaxString
                output.addAttribute(.foregroundColor, value: color, range: NSRange(location: start, length: i - start))
                continue
            }

            if (isDigit(ch) || ch == 0x2D) && (i == 0 || !isIdentContinue(utf16[i - 1])) {
                let start = i
                if ch == 0x2D { i += 1 }
                let digitStart = i
                while i < n && (isDigit(utf16[i]) || utf16[i] == 0x2E || utf16[i] == 0x65 || utf16[i] == 0x45 || utf16[i] == 0x2B || utf16[i] == 0x2D) {
                    i += 1
                }
                if i > digitStart {
                    output.addAttribute(.foregroundColor, value: ChatTranscriptTheme.syntaxNumber, range: NSRange(location: start, length: i - start))
                }
                continue
            }

            if isIdentStart(ch) {
                let start = i
                while i < n && isIdentContinue(utf16[i]) { i += 1 }
                let token = String(utf16CodeUnits: Array(utf16[start..<i]), count: i - start)
                if token == "true" || token == "false" || token == "null" {
                    output.addAttribute(.foregroundColor, value: ChatTranscriptTheme.syntaxKeyword, range: NSRange(location: start, length: i - start))
                }
                continue
            }

            i += 1
        }
    }

    // MARK: - HTML / XML / SVG Scanner

    private static func highlightMarkup(_ code: String, into output: NSMutableAttributedString) {
        let utf16 = Array(code.utf16)
        let n = utf16.count
        var i = 0

        while i < n {
            let ch = utf16[i]
            if ch == 0x3C { // <
                // Comment <!-- ... -->
                if i + 3 < n && utf16[i + 1] == 0x21 && utf16[i + 2] == 0x2D && utf16[i + 3] == 0x2D {
                    let start = i
                    i += 4
                    while i + 2 < n && !(utf16[i] == 0x2D && utf16[i + 1] == 0x2D && utf16[i + 2] == 0x3E) {
                        i += 1
                    }
                    i = min(n, i + 3)
                    output.addAttribute(.foregroundColor, value: ChatTranscriptTheme.syntaxComment, range: NSRange(location: start, length: i - start))
                    continue
                }

                // Tag name
                i += 1
                if i < n && (utf16[i] == 0x2F || utf16[i] == 0x21 || utf16[i] == 0x3F) { i += 1 }
                let tagStart = i
                while i < n && (isIdentContinue(utf16[i]) || utf16[i] == 0x2D || utf16[i] == 0x3A) { i += 1 }
                if i > tagStart {
                    output.addAttribute(.foregroundColor, value: ChatTranscriptTheme.syntaxKeyword, range: NSRange(location: tagStart, length: i - tagStart))
                }

                // Attributes until '>'
                while i < n && utf16[i] != 0x3E {
                    let c = utf16[i]
                    if c == 0x22 || c == 0x27 {
                        let start = i
                        i += 1
                        while i < n && utf16[i] != c { i += 1 }
                        if i < n { i += 1 }
                        output.addAttribute(.foregroundColor, value: ChatTranscriptTheme.syntaxString, range: NSRange(location: start, length: i - start))
                    } else if isIdentStart(c) {
                        let start = i
                        while i < n && (isIdentContinue(utf16[i]) || utf16[i] == 0x2D || utf16[i] == 0x3A) { i += 1 }
                        output.addAttribute(.foregroundColor, value: ChatTranscriptTheme.syntaxAttribute, range: NSRange(location: start, length: i - start))
                    } else {
                        i += 1
                    }
                }
                if i < n { i += 1 }
                continue
            }
            i += 1
        }
    }

    // MARK: - Character Helpers & Keyword Tables

    @inline(__always)
    private static func isDigit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }

    @inline(__always)
    private static func isHexDigit(_ c: UInt16) -> Bool {
        isDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66)
    }

    @inline(__always)
    private static func isIdentStart(_ c: UInt16) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F
    }

    @inline(__always)
    private static func isIdentContinue(_ c: UInt16) -> Bool {
        isIdentStart(c) || isDigit(c)
    }

    private static func keywordSet(for family: LanguageFamily) -> Set<String> {
        switch family {
        case .swift:
            return [
                "import", "func", "let", "var", "struct", "class", "enum", "actor", "protocol",
                "extension", "init", "deinit", "return", "if", "else", "guard", "switch", "case",
                "default", "for", "in", "while", "repeat", "break", "continue", "throw", "throws",
                "try", "catch", "async", "await", "some", "any", "public", "private", "fileprivate",
                "internal", "open", "static", "final", "override", "mutating", "nonisolated",
                "weak", "unowned", "self", "Self", "super", "true", "false", "nil", "where",
                "typealias", "associatedtype", "defer", "do", "as", "is", "inout", "consuming", "borrowing",
            ]
        case .python:
            return [
                "def", "class", "return", "if", "elif", "else", "for", "in", "while", "break",
                "continue", "pass", "import", "from", "as", "try", "except", "finally", "raise",
                "with", "yield", "lambda", "async", "await", "and", "or", "not", "is",
                "True", "False", "None", "global", "nonlocal", "del", "assert", "match", "case",
            ]
        case .jsTS:
            return [
                "function", "const", "let", "var", "return", "if", "else", "switch", "case",
                "default", "for", "of", "in", "while", "do", "break", "continue", "class",
                "extends", "implements", "interface", "type", "enum", "import", "export", "from",
                "as", "new", "this", "super", "try", "catch", "finally", "throw", "async", "await",
                "true", "false", "null", "undefined", "typeof", "instanceof", "void", "readonly",
                "public", "private", "protected", "static", "abstract", "namespace", "keyof",
            ]
        case .rust:
            return [
                "fn", "let", "mut", "const", "static", "struct", "enum", "trait", "impl", "pub",
                "mod", "use", "crate", "super", "self", "Self", "if", "else", "match", "for",
                "in", "while", "loop", "break", "continue", "return", "async", "await", "move",
                "ref", "type", "where", "unsafe", "extern", "as", "dyn", "true", "false",
            ]
        case .go:
            return [
                "package", "import", "func", "var", "const", "type", "struct", "interface", "map",
                "chan", "if", "else", "switch", "case", "default", "for", "range", "break",
                "continue", "return", "go", "defer", "select", "fallthrough", "true", "false", "nil",
            ]
        case .sql:
            return [
                "select", "from", "where", "insert", "into", "values", "update", "set", "delete",
                "create", "table", "index", "view", "drop", "alter", "add", "join", "inner", "left",
                "right", "outer", "on", "as", "and", "or", "not", "in", "is", "null", "order", "by",
                "group", "having", "limit", "offset", "distinct", "union", "all", "case", "when",
                "then", "else", "end", "primary", "key", "foreign", "references", "default", "unique",
            ]
        case .shell:
            return [
                "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until",
                "case", "esac", "function", "return", "exit", "export", "local", "readonly",
                "echo", "cd", "pwd", "ls", "grep", "sed", "awk", "curl", "git", "sudo", "set",
            ]
        case .cLike:
            return [
                "if", "else", "switch", "case", "default", "for", "while", "do", "break", "continue",
                "return", "void", "int", "long", "short", "char", "float", "double", "bool", "auto",
                "const", "static", "extern", "struct", "class", "enum", "union", "typedef", "using",
                "namespace", "template", "typename", "public", "private", "protected", "virtual",
                "override", "final", "new", "delete", "this", "nullptr", "NULL", "true", "false",
                "try", "catch", "throw", "sizeof", "include", "define", "ifdef", "endif",
            ]
        case .css:
            return ["important", "from", "to", "and", "not", "only", "screen", "media", "keyframes"]
        case .yaml:
            return ["true", "false", "null", "yes", "no"]
        case .json, .markup, .plain:
            return []
        }
    }
}
