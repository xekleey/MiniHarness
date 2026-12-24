import Foundation

// MARK: - Parsed Shell Command AST (Lightweight Clause & Redirection Model)

public enum ShellRedirectionKind: String, Sendable, Codable, Hashable {
    case writeTruncate   // >, >|, &>
    case writeAppend     // >>, &>>
    case readWrite       // <>
    case read            // <
    case heredoc         // <<, <<-
    case herestring      // <<<
    case fdDuplicate     // >&, <&

    public var mutatesTargetFile: Bool {
        switch self {
        case .writeTruncate, .writeAppend, .readWrite:
            return true
        case .read, .heredoc, .herestring, .fdDuplicate:
            return false
        }
    }
}

public struct ShellRedirection: Sendable, Codable, Hashable {
    public let kind: ShellRedirectionKind
    public let fileDescriptor: Int?
    public let target: String

    public init(kind: ShellRedirectionKind, fileDescriptor: Int? = nil, target: String) {
        self.kind = kind
        self.fileDescriptor = fileDescriptor
        self.target = target
    }
}

public enum ShellClauseOrigin: Sendable, Codable, Hashable {
    case topLevel
    case commandSubstitution
    case processSubstitution
    case wrapperUnwrap(wrapper: String)
}

public struct ShellCommandClause: Sendable, Codable, Hashable {
    public let rawText: String
    public let environmentAssignments: [String]
    public let executable: String?
    public let arguments: [String]
    public let redirections: [ShellRedirection]
    public let origin: ShellClauseOrigin

    public init(
        rawText: String,
        environmentAssignments: [String] = [],
        executable: String?,
        arguments: [String] = [],
        redirections: [ShellRedirection] = [],
        origin: ShellClauseOrigin = .topLevel
    ) {
        self.rawText = rawText
        self.environmentAssignments = environmentAssignments
        self.executable = executable
        self.arguments = arguments
        self.redirections = redirections
        self.origin = origin
    }
}

public struct ParsedShellCommand: Sendable, Equatable {
    public let rawCommand: String
    public let clauses: [ShellCommandClause]
    public let parseIssues: [String]

    public var hasParseIssues: Bool { !parseIssues.isEmpty }

    public init(rawCommand: String, clauses: [ShellCommandClause], parseIssues: [String] = []) {
        self.rawCommand = rawCommand
        self.clauses = clauses
        self.parseIssues = parseIssues
    }
}

// MARK: - Lightweight POSIX Shell Lexer & Structural Splitter

/// Linear-time POSIX shell command splitter for security policy evaluation.
///
/// Decomposes pipelines (`|`, `|&`), command lists (`&&`, `||`, `;`, `&`, newlines),
/// subshells (`(...)`), command groups (`{ ...; }`), redirections (`>`, `>>`, `>|`, `<>`, `&>`, `<`, `<<`, `<<<`),
/// nested command substitutions (`$(...)`, `` `...` ``), process substitutions (`<(...)`, `>(...)`),
/// and nested command wrappers (`sh -c`, `eval`, `exec`, `env`, `xargs`, `timeout`, `nohup`, `find -exec`).
public struct ShellCommandParser: Sendable {
    public static let defaultMaxNestingDepth = 16
    public static let defaultMaxInputBytes = 262_144

    public let maxNestingDepth: Int
    public let maxInputBytes: Int

    public init(
        maxNestingDepth: Int = ShellCommandParser.defaultMaxNestingDepth,
        maxInputBytes: Int = ShellCommandParser.defaultMaxInputBytes
    ) {
        self.maxNestingDepth = max(1, maxNestingDepth)
        self.maxInputBytes = max(1024, maxInputBytes)
    }

    public func parse(_ command: String) -> ParsedShellCommand {
        guard command.utf8.count <= maxInputBytes else {
            return ParsedShellCommand(
                rawCommand: command,
                clauses: [],
                parseIssues: ["Command exceeds maximum analyzable byte limit (\(maxInputBytes) bytes)."]
            )
        }

        var clauses: [ShellCommandClause] = []
        var issues: [String] = []
        parseRecursive(
            command,
            origin: .topLevel,
            depth: 0,
            clauses: &clauses,
            issues: &issues
        )
        return ParsedShellCommand(rawCommand: command, clauses: clauses, parseIssues: issues)
    }

    // MARK: - Recursive Structural Parser

    private struct PendingHeredoc {
        let delimiter: String
        let stripLeadingTabs: Bool
        let expandSubstitutions: Bool
    }

    private enum Token {
        case word(text: String, wasQuoted: Bool)
        case operatorToken(String)
        case redirection(kind: ShellRedirectionKind, fd: Int?, operatorText: String)
        case newline
    }

    private func parseRecursive(
        _ input: String,
        origin: ShellClauseOrigin,
        depth: Int,
        clauses: inout [ShellCommandClause],
        issues: inout [String]
    ) {
        guard depth <= maxNestingDepth else {
            issues.append("Shell command nesting exceeded maximum depth (\(maxNestingDepth)).")
            return
        }

        var nestedSubcommands: [(String, ShellClauseOrigin)] = []
        let tokens = tokenize(
            input,
            nestedSubcommands: &nestedSubcommands,
            issues: &issues
        )

        var currentTokens: [Token] = []

        func flushClause() {
            guard !currentTokens.isEmpty else { return }
            defer { currentTokens.removeAll(keepingCapacity: true) }

            let built = buildClause(
                from: currentTokens,
                origin: origin,
                nestedSubcommands: &nestedSubcommands,
                issues: &issues
            )
            if let built {
                clauses.append(built)
                unwrapKnownWrappers(
                    from: built,
                    depth: depth,
                    clauses: &clauses,
                    issues: &issues
                )
            }
        }

        for token in tokens {
            switch token {
            case .newline:
                flushClause()
            case .operatorToken(let op):
                if op == "|" || op == "|&" || op == "&&" || op == "||" || op == ";" || op == "&"
                    || op == "(" || op == ")" {
                    flushClause()
                }
            case .word(let text, let wasQuoted):
                if !wasQuoted && (text == "{" || text == "}" || text == "then" || text == "do"
                    || text == "else" || text == "elif" || text == "fi" || text == "done") {
                    flushClause()
                } else if !wasQuoted && currentTokens.isEmpty
                    && (text == "if" || text == "while" || text == "until" || text == "!") {
                    // Control-flow introducer; following tokens are the condition/command itself.
                    continue
                } else {
                    currentTokens.append(token)
                }
            case .redirection:
                currentTokens.append(token)
            }
        }
        flushClause()

        // Recursively parse every discovered command/process substitution so max(risk) covers all nested commands.
        for (nestedSource, nestedOrigin) in nestedSubcommands {
            parseRecursive(
                nestedSource,
                origin: nestedOrigin,
                depth: depth + 1,
                clauses: &clauses,
                issues: &issues
            )
        }
    }

    private func buildClause(
        from tokens: [Token],
        origin: ShellClauseOrigin,
        nestedSubcommands: inout [(String, ShellClauseOrigin)],
        issues: inout [String]
    ) -> ShellCommandClause? {
        var words: [String] = []
        var redirections: [ShellRedirection] = []
        var rawParts: [String] = []

        var i = 0
        while i < tokens.count {
            switch tokens[i] {
            case .word(let text, _):
                words.append(text)
                rawParts.append(text)
                i += 1
            case .redirection(let kind, let fd, let opText):
                rawParts.append(opText)
                if i + 1 < tokens.count, case .word(let target, _) = tokens[i + 1] {
                    redirections.append(ShellRedirection(kind: kind, fileDescriptor: fd, target: target))
                    rawParts.append(target)
                    i += 2
                } else {
                    issues.append("Redirection '\(opText)' is missing a target operand.")
                    redirections.append(ShellRedirection(kind: kind, fileDescriptor: fd, target: ""))
                    i += 1
                }
            case .operatorToken, .newline:
                i += 1
            }
        }

        guard !words.isEmpty || !redirections.isEmpty else { return nil }

        // Separate leading POSIX environment variable assignments (NAME=VALUE).
        var envAssignments: [String] = []
        var idx = 0
        while idx < words.count, Self.isEnvironmentAssignment(words[idx]) {
            envAssignments.append(words[idx])
            idx += 1
        }

        let executable: String?
        let arguments: [String]
        if idx < words.count {
            executable = words[idx]
            arguments = Array(words[(idx + 1)...])
        } else {
            executable = nil
            arguments = []
        }

        // Handle `find ... -exec cmd args ;` / `-execdir` / `-ok` / `-okdir`
        if let exe = executable, Self.basename(exe) == "find" {
            let execKeywords: Set<String> = ["-exec", "-execdir", "-ok", "-okdir"]
            var argIdx = 0
            while argIdx < arguments.count {
                if execKeywords.contains(arguments[argIdx]) {
                    argIdx += 1
                    var subWords: [String] = []
                    while argIdx < arguments.count && arguments[argIdx] != ";" && arguments[argIdx] != "+" {
                        subWords.append(arguments[argIdx])
                        argIdx += 1
                    }
                    if !subWords.isEmpty {
                        nestedSubcommands.append((subWords.joined(separator: " "), .wrapperUnwrap(wrapper: "find-exec")))
                    }
                }
                argIdx += 1
            }
        }

        return ShellCommandClause(
            rawText: rawParts.joined(separator: " "),
            environmentAssignments: envAssignments,
            executable: executable,
            arguments: arguments,
            redirections: redirections,
            origin: origin
        )
    }

    private func unwrapKnownWrappers(
        from clause: ShellCommandClause,
        depth: Int,
        clauses: inout [ShellCommandClause],
        issues: inout [String]
    ) {
        guard depth < maxNestingDepth else {
            issues.append("Shell command wrapper unwrapping exceeded maximum depth (\(maxNestingDepth)).")
            return
        }
        guard let rawExe = clause.executable else { return }
        let exe = Self.basename(rawExe)
        let args = clause.arguments

        // 1. Shell `-c` invocation: sh/ash/bash/zsh/dash/ksh -c "<script>"
        let shells: Set<String> = ["sh", "ash", "bash", "zsh", "dash", "ksh"]
        if shells.contains(exe) {
            var i = 0
            while i < args.count {
                let arg = args[i]
                if arg == "-c" || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.contains("c")) {
                    if i + 1 < args.count {
                        parseRecursive(
                            args[i + 1],
                            origin: .wrapperUnwrap(wrapper: "\(exe) -c"),
                            depth: depth + 1,
                            clauses: &clauses,
                            issues: &issues
                        )
                    }
                    break
                }
                i += 1
            }
            return
        }

        // 2. `eval <args...>`
        if exe == "eval", !args.isEmpty {
            let script = args.joined(separator: " ")
            parseRecursive(
                script,
                origin: .wrapperUnwrap(wrapper: "eval"),
                depth: depth + 1,
                clauses: &clauses,
                issues: &issues
            )
            return
        }

        // 3. `exec`, `command`, `nohup`, `time`, `builtin`
        let directPrefixes: Set<String> = ["exec", "command", "nohup", "time", "builtin"]
        if directPrefixes.contains(exe) {
            var idx = 0
            while idx < args.count, args[idx].hasPrefix("-") {
                if args[idx] == "--" {
                    idx += 1
                    break
                }
                idx += 1
            }
            if idx < args.count {
                let inner = ShellCommandClause(
                    rawText: args[idx...].joined(separator: " "),
                    executable: args[idx],
                    arguments: Array(args[(idx + 1)...]),
                    origin: .wrapperUnwrap(wrapper: exe)
                )
                clauses.append(inner)
                unwrapKnownWrappers(from: inner, depth: depth + 1, clauses: &clauses, issues: &issues)
            }
            return
        }

        // 4. `env [opts] [KEY=VAL ...] cmd [args...]`
        if exe == "env" {
            var idx = 0
            while idx < args.count {
                let arg = args[idx]
                if arg == "--" {
                    idx += 1
                    break
                }
                if arg == "-S" || arg == "--split-string" {
                    if idx + 1 < args.count {
                        parseRecursive(
                            args[idx + 1],
                            origin: .wrapperUnwrap(wrapper: "env -S"),
                            depth: depth + 1,
                            clauses: &clauses,
                            issues: &issues
                        )
                    }
                    return
                }
                if arg == "-u" || arg == "-C" {
                    idx += 2
                    continue
                }
                if arg.hasPrefix("-") || Self.isEnvironmentAssignment(arg) {
                    idx += 1
                    continue
                }
                break
            }
            if idx < args.count {
                let inner = ShellCommandClause(
                    rawText: args[idx...].joined(separator: " "),
                    executable: args[idx],
                    arguments: Array(args[(idx + 1)...]),
                    origin: .wrapperUnwrap(wrapper: "env")
                )
                clauses.append(inner)
                unwrapKnownWrappers(from: inner, depth: depth + 1, clauses: &clauses, issues: &issues)
            }
            return
        }

        // 5. `nice [-n N] cmd ...` and `timeout [opts] duration cmd ...`
        if exe == "nice" {
            var idx = 0
            while idx < args.count {
                if args[idx] == "-n", idx + 1 < args.count {
                    idx += 2
                } else if args[idx].hasPrefix("-") {
                    idx += 1
                } else {
                    break
                }
            }
            if idx < args.count {
                let inner = ShellCommandClause(
                    rawText: args[idx...].joined(separator: " "),
                    executable: args[idx],
                    arguments: Array(args[(idx + 1)...]),
                    origin: .wrapperUnwrap(wrapper: "nice")
                )
                clauses.append(inner)
                unwrapKnownWrappers(from: inner, depth: depth + 1, clauses: &clauses, issues: &issues)
            }
            return
        }

        if exe == "timeout" {
            var idx = 0
            while idx < args.count, args[idx].hasPrefix("-") {
                if args[idx] == "-s" || args[idx] == "-k" || args[idx] == "--signal" || args[idx] == "--kill-after" {
                    idx += 2
                } else {
                    idx += 1
                }
            }
            // Skip duration operand
            if idx < args.count { idx += 1 }
            if idx < args.count {
                let inner = ShellCommandClause(
                    rawText: args[idx...].joined(separator: " "),
                    executable: args[idx],
                    arguments: Array(args[(idx + 1)...]),
                    origin: .wrapperUnwrap(wrapper: "timeout")
                )
                clauses.append(inner)
                unwrapKnownWrappers(from: inner, depth: depth + 1, clauses: &clauses, issues: &issues)
            }
            return
        }

        // 6. `xargs [opts] [cmd [args...]]`
        if exe == "xargs" {
            let valueFlags: Set<String> = ["-n", "-L", "-P", "-I", "-J", "-d", "-s", "-E", "-a"]
            var idx = 0
            while idx < args.count {
                let arg = args[idx]
                if arg == "--" {
                    idx += 1
                    break
                }
                if valueFlags.contains(arg) {
                    idx += 2
                    continue
                }
                if arg.hasPrefix("-") {
                    idx += 1
                    continue
                }
                break
            }
            if idx < args.count {
                let inner = ShellCommandClause(
                    rawText: args[idx...].joined(separator: " "),
                    executable: args[idx],
                    arguments: Array(args[(idx + 1)...]),
                    origin: .wrapperUnwrap(wrapper: "xargs")
                )
                clauses.append(inner)
                unwrapKnownWrappers(from: inner, depth: depth + 1, clauses: &clauses, issues: &issues)
            }
            return
        }

        // 7. `sudo` / `doas` / `su`
        if exe == "sudo" || exe == "doas" {
            let valueFlags: Set<String> = ["-u", "-g", "-C", "-h", "-p", "-r", "-t"]
            var idx = 0
            while idx < args.count {
                let arg = args[idx]
                if arg == "--" {
                    idx += 1
                    break
                }
                if valueFlags.contains(arg) {
                    idx += 2
                    continue
                }
                if arg.hasPrefix("-") {
                    idx += 1
                    continue
                }
                break
            }
            if idx < args.count {
                let inner = ShellCommandClause(
                    rawText: args[idx...].joined(separator: " "),
                    executable: args[idx],
                    arguments: Array(args[(idx + 1)...]),
                    origin: .wrapperUnwrap(wrapper: exe)
                )
                clauses.append(inner)
                unwrapKnownWrappers(from: inner, depth: depth + 1, clauses: &clauses, issues: &issues)
            }
        }
    }

    // MARK: - Lexer

    private func tokenize(
        _ input: String,
        nestedSubcommands: inout [(String, ShellClauseOrigin)],
        issues: inout [String]
    ) -> [Token] {
        let chars = Array(input)
        let n = chars.count
        var i = 0
        var tokens: [Token] = []
        var pendingHeredocs: [PendingHeredoc] = []
        var awaitingHeredocDelimiter: Bool = false
        var awaitingHeredocStripTabs: Bool = false

        func consumePendingHeredocs() {
            guard !pendingHeredocs.isEmpty else { return }
            let docs = pendingHeredocs
            pendingHeredocs.removeAll(keepingCapacity: true)

            for doc in docs {
                var bodyChars: [Character] = []
                var foundTerminator = false
                while i < n {
                    let lineStart = i
                    while i < n && chars[i] != "\n" {
                        i += 1
                    }
                    let line = String(chars[lineStart..<i])
                    if i < n && chars[i] == "\n" {
                        i += 1
                    }
                    let comparedLine: String
                    if doc.stripLeadingTabs {
                        comparedLine = String(line.drop(while: { $0 == "\t" }))
                    } else {
                        comparedLine = line
                    }
                    if comparedLine == doc.delimiter {
                        foundTerminator = true
                        break
                    }
                    bodyChars.append(contentsOf: line)
                    bodyChars.append("\n")
                }
                if !foundTerminator {
                    issues.append("Unterminated heredoc expecting delimiter '\(doc.delimiter)'.")
                }
                if doc.expandSubstitutions && !bodyChars.isEmpty {
                    extractSubstitutionsFromRawSegment(
                        bodyChars,
                        nestedSubcommands: &nestedSubcommands,
                        issues: &issues
                    )
                }
            }
        }

        while i < n {
            let c = chars[i]

            // Skip horizontal whitespace
            if c == " " || c == "\t" || c == "\r" {
                i += 1
                continue
            }

            // Newline separator (also triggers pending heredoc consumption)
            if c == "\n" {
                tokens.append(.newline)
                i += 1
                consumePendingHeredocs()
                continue
            }

            // Comment starting a new token
            if c == "#" {
                while i < n && chars[i] != "\n" {
                    i += 1
                }
                continue
            }

            // Process substitution `<(...)` / `>(...)`
            if (c == "<" || c == ">"), i + 1 < n, chars[i + 1] == "(" {
                let start = i
                i += 2
                if let inner = readBalancedParentheses(chars, index: &i, issues: &issues) {
                    nestedSubcommands.append((inner, .processSubstitution))
                    tokens.append(.word(text: String(chars[start..<i]), wasQuoted: false))
                } else {
                    issues.append("Unterminated process substitution starting with '\(c)('.")
                }
                continue
            }

            // Check optional leading numeric FD before `<` or `>` (e.g., `2>`, `1>>`, `2>&1`)
            if c.isASCII && c.isNumber {
                var fdEnd = i
                while fdEnd < n && chars[fdEnd].isASCII && chars[fdEnd].isNumber {
                    fdEnd += 1
                }
                if fdEnd < n && (chars[fdEnd] == "<" || chars[fdEnd] == ">") {
                    let fdNum = Int(String(chars[i..<fdEnd]))
                    i = fdEnd
                    let redir = readRedirectionOperator(chars, index: &i, explicitFD: fdNum)
                    tokens.append(redir.token)
                    if redir.isHeredoc {
                        awaitingHeredocDelimiter = true
                        awaitingHeredocStripTabs = redir.stripTabs
                    }
                    continue
                }
            }

            // Multi-character and single-character shell operators & redirections
            if c == "&" {
                if i + 1 < n && chars[i + 1] == "&" {
                    tokens.append(.operatorToken("&&"))
                    i += 2
                } else if i + 2 < n && chars[i + 1] == ">" && chars[i + 2] == ">" {
                    tokens.append(.redirection(kind: .writeAppend, fd: nil, operatorText: "&>>"))
                    i += 3
                } else if i + 1 < n && chars[i + 1] == ">" {
                    tokens.append(.redirection(kind: .writeTruncate, fd: nil, operatorText: "&>"))
                    i += 2
                } else {
                    tokens.append(.operatorToken("&"))
                    i += 1
                }
                continue
            }

            if c == "|" {
                if i + 1 < n && chars[i + 1] == "|" {
                    tokens.append(.operatorToken("||"))
                    i += 2
                } else if i + 1 < n && chars[i + 1] == "&" {
                    tokens.append(.operatorToken("|&"))
                    i += 2
                } else {
                    tokens.append(.operatorToken("|"))
                    i += 1
                }
                continue
            }

            if c == ";" {
                if i + 1 < n && chars[i + 1] == ";" {
                    tokens.append(.operatorToken(";;"))
                    i += 2
                } else {
                    tokens.append(.operatorToken(";"))
                    i += 1
                }
                continue
            }

            if c == "(" || c == ")" {
                tokens.append(.operatorToken(String(c)))
                i += 1
                continue
            }

            if c == ">" || c == "<" {
                let redir = readRedirectionOperator(chars, index: &i, explicitFD: nil)
                tokens.append(redir.token)
                if redir.isHeredoc {
                    awaitingHeredocDelimiter = true
                    awaitingHeredocStripTabs = redir.stripTabs
                }
                continue
            }

            // Otherwise read a shell word (handling quotes, escapes, `$(...)`, backticks)
            var word = ""
            var hadQuotesOrEscape = false
            while i < n {
                let ch = chars[i]
                if ch == " " || ch == "\t" || ch == "\r" || ch == "\n"
                    || ch == "|" || ch == "&" || ch == ";" || ch == "(" || ch == ")"
                    || ch == "<" || ch == ">" {
                    break
                }

                if ch == "'" {
                    hadQuotesOrEscape = true
                    i += 1
                    var closed = false
                    while i < n {
                        if chars[i] == "'" {
                            closed = true
                            i += 1
                            break
                        }
                        word.append(chars[i])
                        i += 1
                    }
                    if !closed {
                        issues.append("Unterminated single-quoted string.")
                    }
                    continue
                }

                if ch == "\"" {
                    hadQuotesOrEscape = true
                    i += 1
                    var closed = false
                    while i < n {
                        let q = chars[i]
                        if q == "\"" {
                            closed = true
                            i += 1
                            break
                        }
                        if q == "\\" && i + 1 < n {
                            let next = chars[i + 1]
                            if next == "\n" {
                                i += 2
                                continue
                            }
                            if next == "\"" || next == "\\" || next == "$" || next == "`" {
                                word.append(next)
                                i += 2
                                continue
                            }
                        }
                        if q == "$" && i + 1 < n && chars[i + 1] == "(" {
                            let subStart = i
                            readDollarParen(
                                chars,
                                index: &i,
                                nestedSubcommands: &nestedSubcommands,
                                issues: &issues
                            )
                            word.append(contentsOf: chars[subStart..<i])
                            continue
                        }
                        if q == "`" {
                            let btStart = i
                            readBacktick(
                                chars,
                                index: &i,
                                nestedSubcommands: &nestedSubcommands,
                                issues: &issues
                            )
                            word.append(contentsOf: chars[btStart..<i])
                            continue
                        }
                        word.append(q)
                        i += 1
                    }
                    if !closed {
                        issues.append("Unterminated double-quoted string.")
                    }
                    continue
                }

                if ch == "\\" {
                    hadQuotesOrEscape = true
                    if i + 1 < n {
                        if chars[i + 1] == "\n" {
                            i += 2
                            continue
                        }
                        word.append(chars[i + 1])
                        i += 2
                    } else {
                        i += 1
                    }
                    continue
                }

                if ch == "$" && i + 1 < n && chars[i + 1] == "(" {
                    let subStart = i
                    readDollarParen(
                        chars,
                        index: &i,
                        nestedSubcommands: &nestedSubcommands,
                        issues: &issues
                    )
                    word.append(contentsOf: chars[subStart..<i])
                    continue
                }

                if ch == "`" {
                    let btStart = i
                    readBacktick(
                        chars,
                        index: &i,
                        nestedSubcommands: &nestedSubcommands,
                        issues: &issues
                    )
                    word.append(contentsOf: chars[btStart..<i])
                    continue
                }

                word.append(ch)
                i += 1
            }

            tokens.append(.word(text: word, wasQuoted: hadQuotesOrEscape))
            if awaitingHeredocDelimiter {
                pendingHeredocs.append(
                    PendingHeredoc(
                        delimiter: word,
                        stripLeadingTabs: awaitingHeredocStripTabs,
                        expandSubstitutions: !hadQuotesOrEscape
                    )
                )
                awaitingHeredocDelimiter = false
                awaitingHeredocStripTabs = false
            }
        }

        return tokens
    }

    private func readRedirectionOperator(
        _ chars: [Character],
        index i: inout Int,
        explicitFD: Int?
    ) -> (token: Token, isHeredoc: Bool, stripTabs: Bool) {
        let n = chars.count
        let c = chars[i]
        let fdPrefix = explicitFD.map(String.init) ?? ""

        if c == ">" {
            if i + 1 < n && chars[i + 1] == ">" {
                i += 2
                return (.redirection(kind: .writeAppend, fd: explicitFD, operatorText: "\(fdPrefix)>>"), false, false)
            }
            if i + 1 < n && chars[i + 1] == "|" {
                i += 2
                return (.redirection(kind: .writeTruncate, fd: explicitFD, operatorText: "\(fdPrefix)>|"), false, false)
            }
            if i + 1 < n && chars[i + 1] == "&" {
                i += 2
                return (.redirection(kind: .fdDuplicate, fd: explicitFD, operatorText: "\(fdPrefix)>&"), false, false)
            }
            i += 1
            return (.redirection(kind: .writeTruncate, fd: explicitFD, operatorText: "\(fdPrefix)>"), false, false)
        } else {
            // c == "<"
            if i + 2 < n && chars[i + 1] == "<" && chars[i + 2] == "<" {
                i += 3
                return (.redirection(kind: .herestring, fd: explicitFD, operatorText: "\(fdPrefix)<<<"), false, false)
            }
            if i + 2 < n && chars[i + 1] == "<" && chars[i + 2] == "-" {
                i += 3
                return (.redirection(kind: .heredoc, fd: explicitFD, operatorText: "\(fdPrefix)<<-"), true, true)
            }
            if i + 1 < n && chars[i + 1] == "<" {
                i += 2
                return (.redirection(kind: .heredoc, fd: explicitFD, operatorText: "\(fdPrefix)<<"), true, false)
            }
            if i + 1 < n && chars[i + 1] == ">" {
                i += 2
                return (.redirection(kind: .readWrite, fd: explicitFD, operatorText: "\(fdPrefix)<>"), false, false)
            }
            if i + 1 < n && chars[i + 1] == "&" {
                i += 2
                return (.redirection(kind: .fdDuplicate, fd: explicitFD, operatorText: "\(fdPrefix)<&"), false, false)
            }
            i += 1
            return (.redirection(kind: .read, fd: explicitFD, operatorText: "\(fdPrefix)<"), false, false)
        }
    }

    private func readDollarParen(
        _ chars: [Character],
        index i: inout Int,
        nestedSubcommands: inout [(String, ShellClauseOrigin)],
        issues: inout [String]
    ) {
        let n = chars.count
        // Distinguish `$(( ... ))` arithmetic expansion from `$( ... )` command substitution.
        if i + 2 < n && chars[i] == "$" && chars[i + 1] == "(" && chars[i + 2] == "(" {
            let saved = i
            i += 3
            var innerChars: [Character] = []
            var depth = 0
            var closedArithmetic = false
            while i < n {
                let ch = chars[i]
                if ch == "(" {
                    depth += 1
                    innerChars.append(ch)
                    i += 1
                } else if ch == ")" {
                    if depth == 0 && i + 1 < n && chars[i + 1] == ")" {
                        i += 2
                        closedArithmetic = true
                        break
                    }
                    depth = max(0, depth - 1)
                    innerChars.append(ch)
                    i += 1
                } else {
                    innerChars.append(ch)
                    i += 1
                }
            }
            if closedArithmetic {
                // Still inspect inside arithmetic expression for nested `$(...)` or backticks!
                extractSubstitutionsFromRawSegment(
                    innerChars,
                    nestedSubcommands: &nestedSubcommands,
                    issues: &issues
                )
                return
            } else {
                // Fall back to parsing as `$( ( ... ) )` command substitution.
                i = saved
            }
        }

        // Standard `$( ... )` command substitution
        i += 2 // skip "$("
        if let inner = readBalancedParentheses(chars, index: &i, issues: &issues) {
            nestedSubcommands.append((inner, .commandSubstitution))
        } else {
            issues.append("Unterminated command substitution '$(...)'.")
        }
    }

    private func readBalancedParentheses(
        _ chars: [Character],
        index i: inout Int,
        issues: inout [String]
    ) -> String? {
        let n = chars.count
        let start = i
        var depth = 1
        var inSingleQuote = false
        var inDoubleQuote = false

        while i < n {
            let ch = chars[i]
            if inSingleQuote {
                if ch == "'" { inSingleQuote = false }
                i += 1
                continue
            }
            if inDoubleQuote {
                if ch == "\\" && i + 1 < n {
                    i += 2
                    continue
                }
                if ch == "\"" {
                    inDoubleQuote = false
                }
                i += 1
                continue
            }

            if ch == "\\" && i + 1 < n {
                i += 2
                continue
            }
            if ch == "'" {
                inSingleQuote = true
                i += 1
                continue
            }
            if ch == "\"" {
                inDoubleQuote = true
                i += 1
                continue
            }
            if ch == "(" {
                depth += 1
                i += 1
                continue
            }
            if ch == ")" {
                depth -= 1
                if depth == 0 {
                    let inner = String(chars[start..<i])
                    i += 1
                    return inner
                }
                i += 1
                continue
            }
            i += 1
        }
        return nil
    }

    private func readBacktick(
        _ chars: [Character],
        index i: inout Int,
        nestedSubcommands: inout [(String, ShellClauseOrigin)],
        issues: inout [String]
    ) {
        let n = chars.count
        i += 1 // skip opening '`'
        var inner = ""
        var closed = false
        while i < n {
            let ch = chars[i]
            if ch == "\\" && i + 1 < n {
                let next = chars[i + 1]
                if next == "`" || next == "\\" || next == "$" {
                    inner.append(next)
                    i += 2
                    continue
                }
            }
            if ch == "`" {
                closed = true
                i += 1
                break
            }
            inner.append(ch)
            i += 1
        }
        if !closed {
            issues.append("Unterminated backtick command substitution.")
        }
        nestedSubcommands.append((inner, .commandSubstitution))
    }

    private func extractSubstitutionsFromRawSegment(
        _ chars: [Character],
        nestedSubcommands: inout [(String, ShellClauseOrigin)],
        issues: inout [String]
    ) {
        let n = chars.count
        var i = 0
        while i < n {
            if chars[i] == "\\" && i + 1 < n {
                i += 2
                continue
            }
            if chars[i] == "$" && i + 1 < n && chars[i + 1] == "(" {
                readDollarParen(chars, index: &i, nestedSubcommands: &nestedSubcommands, issues: &issues)
                continue
            }
            if chars[i] == "`" {
                readBacktick(chars, index: &i, nestedSubcommands: &nestedSubcommands, issues: &issues)
                continue
            }
            i += 1
        }
    }

    // MARK: - Helpers

    internal static func isEnvironmentAssignment(_ word: String) -> Bool {
        guard let eqIndex = word.firstIndex(of: "="), eqIndex > word.startIndex else {
            return false
        }
        let name = word[..<eqIndex]
        guard let first = name.first, first.isASCII && (first.isLetter || first == "_") else {
            return false
        }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    internal static func basename(_ executable: String) -> String {
        if let slash = executable.lastIndex(of: "/") {
            return String(executable[executable.index(after: slash)...])
        }
        return executable
    }
}
