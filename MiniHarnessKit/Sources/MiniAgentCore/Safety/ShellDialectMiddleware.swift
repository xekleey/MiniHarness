import Foundation
import MiniRuntimeSPI

// MARK: - Bashism Findings & Report

public enum BashismKind: String, Sendable, Codable, Hashable {
    case extendedTest             // [[ ... ]]
    case hereString               // <<<
    case processSubstitution      // <(...) / >(...)
    case pipeStdoutStderr         // |&
    case combinedRedirect         // &> / &>>
    case functionKeyword          // function name { ... }
    case sourceBuiltin            // source file
    case bashBuiltin              // declare / typeset / shopt / mapfile / readarray / coproc
    case arrayAssignment          // arr=(a b) / arr+=(c)
    case arithmeticCommand        // (( ... )) (excluding $(( ... )))
    case parameterExpansion       // ${var^^} / ${var,,} / ${!var}
    case inputTooLarge            // Exceeded linear scan cap
}

public struct BashismFinding: Sendable, Codable, Equatable, Hashable {
    public let kind: BashismKind
    public let token: String
    public let suggestion: String

    public init(kind: BashismKind, token: String, suggestion: String) {
        self.kind = kind
        self.token = token
        self.suggestion = suggestion
    }
}

public struct ShellDialectCheckResult: Sendable, Equatable {
    public let dialect: ShellDialect
    public let wasChecked: Bool
    public let findings: [BashismFinding]

    public var isCompatible: Bool { findings.isEmpty }

    public init(dialect: ShellDialect, wasChecked: Bool, findings: [BashismFinding]) {
        self.dialect = dialect
        self.wasChecked = wasChecked
        self.findings = findings
    }

    public var hasHardLimitViolation: Bool {
        findings.contains { $0.kind == .inputTooLarge }
    }

    public func formatErrorMessage() -> String {
        var lines: [String] = [
            "Command contains bash-specific syntax incompatible with BusyBox ash (\(findings.count) issue(s)):"
        ]
        for finding in findings {
            lines.append("- [\(finding.kind.rawValue)] '\(finding.token)': \(finding.suggestion)")
        }
        lines.append("Rewrite the command using POSIX sh / BusyBox ash compatible syntax and retry.")
        return lines.joined(separator: "\n")
    }

    /// Concise, injection-safe `<system-reminder>` appended when a bashism script had to fall back
    /// to BusyBox `/bin/sh` because `/bin/bash` could not be installed.
    public func formatFallbackReminder(installFailure: String?) -> String? {
        let bashFindings = findings.filter { $0.kind != .inputTooLarge }
        guard !bashFindings.isEmpty else { return nil }

        let shown = Array(bashFindings.prefix(8))
        let overflow = max(0, bashFindings.count - shown.count)

        var lines: [String] = ["<system-reminder>"]
        if let reason = installFailure, !reason.isEmpty {
            lines.append("This command ran under BusyBox sh (NOT bash), because on-demand bash installation failed: \(Self.sanitize(reason)).")
        } else {
            lines.append("This command ran under BusyBox sh (NOT bash).")
        }
        lines.append("Detected bash-only syntax that BusyBox sh may reject or misinterpret:")
        for finding in shown {
            lines.append("- [\(finding.kind.rawValue)] `\(Self.sanitize(finding.token))`: \(Self.sanitize(finding.suggestion))")
        }
        if overflow > 0 {
            lines.append("... and \(overflow) more.")
        }
        lines.append("Either rewrite using POSIX sh syntax and retry, or retry unchanged once bash can be installed.")
        lines.append("</system-reminder>")
        return lines.joined(separator: "\n")
    }

    private static func sanitize(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "<", with: "\u{2039}")
            .replacingOccurrences(of: ">", with: "\u{203A}")
        s = String(s.unicodeScalars.filter { $0.value >= 0x20 || $0 == " " })
        if s.count > 120 {
            s = String(s.prefix(120)) + "…"
        }
        return s
    }
}

// MARK: - ShellDialectMiddleware (O(n) ReDoS-Free Scanner)

/// Linear-time BusyBox `ash` compatibility guard.
///
/// Design invariants:
/// - Activates STRICTLY when `RuntimeDescriptor.shellDialect == .busyboxAsh`.
/// - Strips heredoc bodies, comments, and quoted literal text BEFORE scanning so string payloads
///   (e.g., Python/JSON code inside `cat <<'EOF' ... EOF`) never produce false positives.
/// - Strictly O(n) character-by-character state machine with ZERO backtracking regexes (ReDoS-immune).
public struct ShellDialectMiddleware: Sendable {
    public static let defaultMaxScanBytes = 262_144

    public let maxScanBytes: Int

    public init(maxScanBytes: Int = ShellDialectMiddleware.defaultMaxScanBytes) {
        self.maxScanBytes = max(1024, maxScanBytes)
    }

    public func inspect(
        command: String,
        for descriptor: RuntimeDescriptor
    ) -> ShellDialectCheckResult {
        inspect(command: command, dialect: descriptor.shellDialect)
    }

    public func inspect(
        command: String,
        dialect: ShellDialect
    ) -> ShellDialectCheckResult {
        // Strictly active ONLY for BusyBox ash runtimes.
        guard dialect == .busyboxAsh else {
            return ShellDialectCheckResult(dialect: dialect, wasChecked: false, findings: [])
        }

        guard command.utf8.count <= maxScanBytes else {
            return ShellDialectCheckResult(
                dialect: dialect,
                wasChecked: true,
                findings: [
                    BashismFinding(
                        kind: .inputTooLarge,
                        token: "\(command.utf8.count) bytes",
                        suggestion: "Script exceeds \(maxScanBytes)-byte inline dialect scan cap; write it to a file via fs_write and execute it."
                    )
                ]
            )
        }

        let stripped = stripHeredocsCommentsAndQuotes(command)
        let findings = scanStrippedCommand(stripped)
        return ShellDialectCheckResult(dialect: dialect, wasChecked: true, findings: findings)
    }

    // MARK: - Pass 1: O(n) Stripper (Heredocs, Comments, Quoted Literals)

    private struct PendingHeredoc {
        let delimiter: String
        let stripLeadingTabs: Bool
    }

    /// Removes heredoc bodies, `#` comments, and quoted literal bodies (preserving `${...}` parameter
    /// expansions inside double quotes so `${var^^}` is still caught) in a single O(n) pass.
    internal func stripHeredocsCommentsAndQuotes(_ input: String) -> String {
        let chars = Array(input)
        let n = chars.count
        var out: [Character] = []
        out.reserveCapacity(n)

        var i = 0
        var pendingHeredocs: [PendingHeredoc] = []
        var atTokenStart = true

        func consumeHeredocBodies() {
            guard !pendingHeredocs.isEmpty else { return }
            let docs = pendingHeredocs
            pendingHeredocs.removeAll(keepingCapacity: true)

            for doc in docs {
                while i < n {
                    let lineStart = i
                    while i < n && chars[i] != "\n" {
                        i += 1
                    }
                    let line = String(chars[lineStart..<i])
                    if i < n && chars[i] == "\n" {
                        i += 1
                    }
                    let normalized = doc.stripLeadingTabs
                        ? String(line.drop(while: { $0 == "\t" }))
                        : line
                    if normalized == doc.delimiter {
                        break
                    }
                }
            }
        }

        while i < n {
            let c = chars[i]

            // Newline flushes pending heredoc bodies
            if c == "\n" {
                out.append("\n")
                i += 1
                atTokenStart = true
                consumeHeredocBodies()
                continue
            }

            // Comment at token boundary
            if c == "#" && atTokenStart {
                while i < n && chars[i] != "\n" {
                    i += 1
                }
                continue
            }

            // Backslash escape outside quotes
            if c == "\\" && i + 1 < n {
                out.append(" ")
                i += 2
                atTokenStart = false
                continue
            }

            // Single-quoted literal: strip contents completely
            if c == "'" {
                out.append(" ")
                i += 1
                while i < n && chars[i] != "'" {
                    i += 1
                }
                if i < n { i += 1 }
                atTokenStart = false
                continue
            }

            // Double-quoted string: strip literal text, preserve `${...}` and `$(...)` for bashism scanning
            if c == "\"" {
                out.append(" ")
                i += 1
                while i < n {
                    let q = chars[i]
                    if q == "\\" && i + 1 < n {
                        i += 2
                        continue
                    }
                    if q == "\"" {
                        i += 1
                        break
                    }
                    if q == "$" && i + 1 < n && chars[i + 1] == "{" {
                        // Preserve `${...}` so bash-only parameter expansions inside quotes are detected
                        out.append("$")
                        out.append("{")
                        i += 2
                        var depth = 1
                        while i < n && depth > 0 {
                            let p = chars[i]
                            if p == "{" { depth += 1 }
                            else if p == "}" { depth -= 1 }
                            out.append(p)
                            i += 1
                        }
                        continue
                    }
                    if q == "$" && i + 1 < n && chars[i + 1] == "(" {
                        // Preserve `$(...)` so bashisms inside command substitution inside quotes are detected
                        out.append(" ")
                        out.append("$")
                        out.append("(")
                        i += 2
                        var depth = 1
                        while i < n && depth > 0 {
                            let p = chars[i]
                            if p == "'" {
                                i += 1
                                while i < n && chars[i] != "'" { i += 1 }
                                if i < n { i += 1 }
                                out.append(" ")
                                continue
                            }
                            if p == "(" { depth += 1 }
                            else if p == ")" { depth -= 1 }
                            out.append(p)
                            i += 1
                        }
                        out.append(" ")
                        continue
                    }
                    i += 1
                }
                out.append(" ")
                atTokenStart = false
                continue
            }

            // Detect heredoc operator `<<` / `<<-` (distinct from `<<<` herestring!)
            if c == "<" && i + 1 < n && chars[i + 1] == "<" {
                if i + 2 < n && chars[i + 2] == "<" {
                    // `<<<` here-string: preserve so Pass 2 catches it!
                    out.append("<")
                    out.append("<")
                    out.append("<")
                    i += 3
                    atTokenStart = true
                    continue
                }
                var stripTabs = false
                out.append("<")
                out.append("<")
                i += 2
                if i < n && chars[i] == "-" {
                    stripTabs = true
                    out.append("-")
                    i += 1
                }
                // Skip horizontal whitespace before delimiter
                while i < n && (chars[i] == " " || chars[i] == "\t") {
                    out.append(" ")
                    i += 1
                }
                // Read delimiter word (stripping quotes/backslashes)
                var delim = ""
                while i < n {
                    let d = chars[i]
                    if d == " " || d == "\t" || d == "\r" || d == "\n"
                        || d == ";" || d == "|" || d == "&" || d == ")" {
                        break
                    }
                    if d == "'" || d == "\"" {
                        let quote = d
                        i += 1
                        while i < n && chars[i] != quote {
                            delim.append(chars[i])
                            i += 1
                        }
                        if i < n { i += 1 }
                    } else if d == "\\" && i + 1 < n {
                        delim.append(chars[i + 1])
                        i += 2
                    } else {
                        delim.append(d)
                        i += 1
                    }
                }
                if !delim.isEmpty {
                    pendingHeredocs.append(PendingHeredoc(delimiter: delim, stripLeadingTabs: stripTabs))
                }
                out.append(" ")
                atTokenStart = true
                continue
            }

            out.append(c)
            atTokenStart = (c == " " || c == "\t" || c == "\r" || c == ";" || c == "|" || c == "&" || c == "(" || c == ")")
            i += 1
        }

        return String(out)
    }

    // MARK: - Pass 2: O(n) Bashism Detector

    private func scanStrippedCommand(_ text: String) -> [BashismFinding] {
        let chars = Array(text)
        let n = chars.count
        var findings: [BashismFinding] = []
        var seenKeys = Set<String>()

        func addFinding(_ kind: BashismKind, token: String, suggestion: String) {
            let key = "\(kind.rawValue):\(token)"
            guard seenKeys.insert(key).inserted else { return }
            findings.append(BashismFinding(kind: kind, token: token, suggestion: suggestion))
        }

        var i = 0
        var atCommandPosition = true

        while i < n {
            let c = chars[i]

            // Whitespace
            if c == " " || c == "\t" || c == "\r" {
                i += 1
                continue
            }

            // Statement / pipeline separators reset command position
            if c == "\n" || c == ";" {
                atCommandPosition = true
                i += 1
                continue
            }

            if c == "|" {
                if i + 1 < n && chars[i + 1] == "&" {
                    addFinding(.pipeStdoutStderr, token: "|&", suggestion: "Use '2>&1 |' instead of '|&'.")
                    i += 2
                } else if i + 1 < n && chars[i + 1] == "|" {
                    i += 2
                } else {
                    i += 1
                }
                atCommandPosition = true
                continue
            }

            if c == "&" {
                if i + 1 < n && chars[i + 1] == "&" {
                    i += 2
                    atCommandPosition = true
                } else if i + 2 < n && chars[i + 1] == ">" && chars[i + 2] == ">" {
                    addFinding(.combinedRedirect, token: "&>>", suggestion: "Use '>>file 2>&1' instead of '&>>file'.")
                    i += 3
                } else if i + 1 < n && chars[i + 1] == ">" {
                    addFinding(.combinedRedirect, token: "&>", suggestion: "Use '>file 2>&1' instead of '&>file'.")
                    i += 2
                } else {
                    i += 1
                    atCommandPosition = true
                }
                continue
            }

            // Here-string `<<<` and process substitution `<(` / `>(`
            if c == "<" {
                if i + 2 < n && chars[i + 1] == "<" && chars[i + 2] == "<" {
                    addFinding(.hereString, token: "<<<", suggestion: "Use 'printf \"%s\\n\" \"...\" | command' instead of '<<<'.")
                    i += 3
                    continue
                }
                if i + 1 < n && chars[i + 1] == "(" {
                    addFinding(.processSubstitution, token: "<(...)", suggestion: "Use a temporary file or standard pipe instead of '<(...)'.")
                    i += 2
                    atCommandPosition = true
                    continue
                }
                i += 1
                continue
            }

            if c == ">" {
                if i + 1 < n && chars[i + 1] == "(" {
                    addFinding(.processSubstitution, token: ">(...)", suggestion: "Use a temporary file or standard pipe instead of '>(...)'.")
                    i += 2
                    atCommandPosition = true
                    continue
                }
                i += 1
                continue
            }

            // Arithmetic command `(( ... ))` at command position (strictly NOT `$(( ... ))`)
            if c == "(" {
                if atCommandPosition && i + 1 < n && chars[i + 1] == "(" {
                    addFinding(.arithmeticCommand, token: "(( ... ))", suggestion: "Use POSIX arithmetic expansion 'x=$(( ... ))' or '[ $(( ... )) -ne 0 ]' instead of '(( ... ))'.")
                    i += 2
                    atCommandPosition = false
                    continue
                }
                i += 1
                atCommandPosition = true
                continue
            }

            if c == ")" {
                i += 1
                continue
            }

            // Parameter expansion `${...}` and `$((...))` / `$(...)`
            if c == "$" {
                if i + 1 < n && chars[i + 1] == "{" {
                    let start = i
                    i += 2
                    var depth = 1
                    while i < n && depth > 0 {
                        if chars[i] == "{" { depth += 1 }
                        else if chars[i] == "}" { depth -= 1 }
                        i += 1
                    }
                    let expr = String(chars[start..<i])
                    if expr.hasPrefix("${!") {
                        addFinding(.parameterExpansion, token: expr, suggestion: "Indirect expansion '${!var}' is bash-only; avoid indirect variable references in ash.")
                    } else if expr.contains("^^") || expr.contains(",,") {
                        addFinding(.parameterExpansion, token: expr, suggestion: "Case-modifying expansion ('^^'/',,') is bash-only; use 'tr' instead.")
                    }
                    atCommandPosition = false
                    continue
                }
                if i + 2 < n && chars[i + 1] == "(" && chars[i + 2] == "(" {
                    // Valid POSIX arithmetic expansion `$((...))`: skip past `$((`
                    i += 3
                    atCommandPosition = false
                    continue
                }
                if i + 1 < n && chars[i + 1] == "(" {
                    // Valid POSIX command substitution `$(...)`: inner text starts at command position
                    i += 2
                    atCommandPosition = true
                    continue
                }
                i += 1
                atCommandPosition = false
                continue
            }

            // Read a word token (break before `$(` or `${` so POSIX `$((...))` and bash `${...}` are parsed cleanly).
            let wordStart = i
            while i < n {
                let w = chars[i]
                if w == " " || w == "\t" || w == "\r" || w == "\n"
                    || w == ";" || w == "|" || w == "&" || w == "(" || w == ")"
                    || w == "<" || w == ">" {
                    break
                }
                if w == "$" && i + 1 < n && (chars[i + 1] == "(" || chars[i + 1] == "{") {
                    break
                }
                i += 1
            }
            let word = String(chars[wordStart..<i])

            // Check array assignment `name=(` or `name+=(`
            if i < n && chars[i] == "(" && (word.hasSuffix("=") || word.hasSuffix("+=")) {
                let lhs = word.hasSuffix("+=") ? String(word.dropLast(2)) : String(word.dropLast(1))
                if Self.isValidIdentifier(lhs) {
                    addFinding(
                        .arrayAssignment,
                        token: "\(word)(...)",
                        suggestion: "Bash arrays are not supported in BusyBox ash; use POSIX positional parameters ('set -- ...') or newline-delimited data."
                    )
                    atCommandPosition = false
                    continue
                }
            }

            if atCommandPosition {
                if word == "[[" {
                    addFinding(.extendedTest, token: "[[", suggestion: "Use POSIX '[ ... ]' instead of '[[ ... ]]'.")
                    atCommandPosition = false
                    continue
                }
                if word == "function" {
                    addFinding(.functionKeyword, token: "function", suggestion: "Define POSIX functions as 'name() { ...; }' without the 'function' keyword.")
                    atCommandPosition = false
                    continue
                }
                if word == "source" {
                    addFinding(.sourceBuiltin, token: "source", suggestion: "Use POSIX '.' instead of 'source'.")
                    atCommandPosition = false
                    continue
                }
                let bashOnlyBuiltins: Set<String> = [
                    "declare", "typeset", "shopt", "mapfile", "readarray", "coproc", "select",
                ]
                if bashOnlyBuiltins.contains(word) {
                    addFinding(
                        .bashBuiltin,
                        token: word,
                        suggestion: "Builtin '\(word)' is bash-only and unavailable in BusyBox ash; use POSIX sh constructs."
                    )
                    atCommandPosition = false
                    continue
                }

                // Control-flow keywords keep next word in command position.
                let commandIntroducers: Set<String> = ["if", "then", "else", "elif", "while", "until", "do", "{", "!"]
                if commandIntroducers.contains(word) {
                    atCommandPosition = true
                    continue
                }

                // Leading `VAR=value` assignments keep next word in command position.
                if ShellCommandParser.isEnvironmentAssignment(word) {
                    atCommandPosition = true
                    continue
                }

                atCommandPosition = false
            }
        }

        return findings
    }

    private static func isValidIdentifier(_ text: String) -> Bool {
        guard let first = text.first, first.isASCII && (first.isLetter || first == "_") else {
            return false
        }
        return text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
}
