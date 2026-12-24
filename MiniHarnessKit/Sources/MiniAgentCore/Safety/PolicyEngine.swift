import Foundation
import MiniRuntimeSPI

// MARK: - Policy Subject, Evaluation & Decision Types

public enum PolicySubject: Sendable, Equatable, Hashable {
    case shellCommand(
        toolName: String,
        command: String,
        workingDirectory: String,
        workspaceRoot: String? = nil,
        homeDirectory: String = "/root"
    )
    case toolInvocation(
        toolName: String,
        riskLevel: RiskLevel,
        summary: String,
        scopeKey: String,
        targetPaths: [String] = [],
        workingDirectory: String = WorkspaceStorageLayout.workspacesGuestRoot,
        workspaceRoot: String? = nil,
        homeDirectory: String = "/root",
        externalURL: String? = nil
    )
}

public struct EvaluatedPolicyClause: Sendable, Codable, Equatable, Hashable {
    public let text: String
    public let riskLevel: RiskLevel
    public let reason: String
    public let scopeKey: String
    public let isHardDeny: Bool

    public init(
        text: String,
        riskLevel: RiskLevel,
        reason: String,
        scopeKey: String,
        isHardDeny: Bool = false
    ) {
        self.text = text
        self.riskLevel = riskLevel
        self.reason = reason
        self.scopeKey = scopeKey
        self.isHardDeny = isHardDeny
    }
}

/// Deterministic security guardrail decision.
/// MiniHarness operates autonomously without blocking manual tool-approval popups:
/// catastrophic self-destruction and cross-session isolation violations are hard-denied;
/// all other operations are allowed immediately.
public enum PolicyDecision: Sendable, Equatable {
    case allow(
        riskLevel: RiskLevel,
        reason: String,
        clauses: [EvaluatedPolicyClause]
    )
    case deny(
        riskLevel: RiskLevel,
        reason: String,
        clauses: [EvaluatedPolicyClause]
    )

    public var riskLevel: RiskLevel {
        switch self {
        case .allow(let risk, _, _),
             .deny(let risk, _, _):
            return risk
        }
    }

    public var clauses: [EvaluatedPolicyClause] {
        switch self {
        case .allow(_, _, let clauses),
             .deny(_, _, let clauses):
            return clauses
        }
    }

    public var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }
}

public struct PolicyConfiguration: Sendable, Equatable {
    /// Workspace root path inside the guest runtime used for informational risk classification.
    public let workspaceGuestRoot: String

    public init(
        workspaceGuestRoot: String = WorkspaceStorageLayout.workspacesGuestRoot
    ) {
        self.workspaceGuestRoot = workspaceGuestRoot
    }

    public static let standard = PolicyConfiguration()
}

// MARK: - PolicyEngine (Deterministic Hard Guardrail)

/// Full-command deterministic security guardrail evaluating shell AST clauses and structured tool calls.
///
/// Security invariants:
/// - Decomposes pipes, chains, subcommands, redirections, and wrapper commands (`sh -c`, `eval`, `env`, `xargs`, `find -exec`).
/// - Unconditionally denies catastrophic self-destruction (`rm -rf /`, `rm -rf /*`, raw `/dev/*` writes,
///   disk/power/kernel control commands, fork bombs) and cross-session isolated chat directory tampering
///   (`/var/harness/chats/<otherID>` or `/var/harness/chats`).
/// - Allows all non-catastrophic operations autonomously across local iSH and remote SSH runtimes.
public actor PolicyEngine {
    public let configuration: PolicyConfiguration
    private let parser: ShellCommandParser
    private let isVerifiedTailnetPeer: (@Sendable (String) -> Bool)?

    public init(
        configuration: PolicyConfiguration = .standard,
        parser: ShellCommandParser = ShellCommandParser(),
        isVerifiedTailnetPeer: (@Sendable (String) -> Bool)? = nil
    ) {
        self.configuration = configuration
        self.parser = parser
        self.isVerifiedTailnetPeer = isVerifiedTailnetPeer
    }

    // MARK: - Evaluation Entrypoint

    public func evaluate(
        _ subject: PolicySubject,
        sessionID: SessionID,
        workspaceBinding: SessionWorkspaceBinding
    ) -> PolicyDecision {
        switch subject {
        case .shellCommand(_, let command, let workingDirectory, let workspaceRoot, let homeDirectory):
            return evaluateShellCommand(
                command,
                workingDirectory: workingDirectory,
                workspaceRoot: workspaceRoot,
                homeDirectory: homeDirectory,
                sessionID: sessionID,
                workspaceBinding: workspaceBinding
            )
        case .toolInvocation(let toolName, let riskLevel, let summary, let scopeKey, let targetPaths, let workingDirectory, _, let homeDirectory, let externalURL):
            return evaluateToolInvocation(
                toolName: toolName,
                riskLevel: riskLevel,
                summary: summary,
                scopeKey: scopeKey,
                targetPaths: targetPaths,
                workingDirectory: workingDirectory,
                homeDirectory: homeDirectory,
                externalURL: externalURL,
                sessionID: sessionID,
                workspaceBinding: workspaceBinding
            )
        }
    }

    // MARK: - Structured Tool Evaluation

    private func evaluateToolInvocation(
        toolName: String,
        riskLevel: RiskLevel,
        summary: String,
        scopeKey: String,
        targetPaths: [String],
        workingDirectory: String,
        homeDirectory: String,
        externalURL: String?,
        sessionID _: SessionID,
        workspaceBinding: SessionWorkspaceBinding
    ) -> PolicyDecision {
        if let externalURL,
           let denyReason = WebURLValidator.hardDenyReason(
               forRawURL: externalURL,
               isVerifiedTailnetPeer: isVerifiedTailnetPeer
           ) {
            let clause = EvaluatedPolicyClause(
                text: summary,
                riskLevel: .critical,
                reason: denyReason,
                scopeKey: "web:deny:unsafe_url",
                isHardDeny: true
            )
            return .deny(riskLevel: .critical, reason: denyReason, clauses: [clause])
        }

        let normalizedCwd = Self.resolveLexicalPath(
            workingDirectory,
            workingDirectory: workingDirectory,
            homeDirectory: homeDirectory
        )
        if let cwdViolation = Self.crossSessionIsolatedDirectoryViolation(
            resolvedPath: normalizedCwd,
            workspaceBinding: workspaceBinding
        ) {
            let clause = EvaluatedPolicyClause(
                text: summary,
                riskLevel: .critical,
                reason: cwdViolation,
                scopeKey: "tool:deny:cross_session_isolated_dir",
                isHardDeny: true
            )
            return .deny(riskLevel: .critical, reason: cwdViolation, clauses: [clause])
        }

        let isMutating = riskLevel > .low

        for path in targetPaths {
            let resolved = Self.resolveLexicalPath(
                path,
                workingDirectory: workingDirectory,
                homeDirectory: homeDirectory
            )

            if let isolationReason = Self.crossSessionIsolatedDirectoryViolation(
                resolvedPath: resolved,
                workspaceBinding: workspaceBinding
            ) {
                let clause = EvaluatedPolicyClause(
                    text: summary,
                    riskLevel: .critical,
                    reason: isolationReason,
                    scopeKey: "tool:deny:cross_session_isolated_dir",
                    isHardDeny: true
                )
                return .deny(riskLevel: .critical, reason: isolationReason, clauses: [clause])
            }

            if isMutating && Self.isCatastrophicWritePath(resolved) {
                let reason = "Target path '\(resolved)' is a catastrophic root or raw device path."
                let clause = EvaluatedPolicyClause(
                    text: summary,
                    riskLevel: .critical,
                    reason: reason,
                    scopeKey: "tool:deny:catastrophic_write",
                    isHardDeny: true
                )
                return .deny(riskLevel: .critical, reason: reason, clauses: [clause])
            }
        }

        if riskLevel == .critical {
            let clause = EvaluatedPolicyClause(
                text: summary,
                riskLevel: .critical,
                reason: "Critical-risk tool '\(toolName)' is denied by security guardrail.",
                scopeKey: scopeKey,
                isHardDeny: true
            )
            return .deny(riskLevel: .critical, reason: clause.reason, clauses: [clause])
        }

        let clause = EvaluatedPolicyClause(
            text: summary,
            riskLevel: riskLevel,
            reason: "Tool '\(toolName)' allowed by deterministic guardrail.",
            scopeKey: scopeKey,
            isHardDeny: false
        )
        return .allow(riskLevel: riskLevel, reason: clause.reason, clauses: [clause])
    }

    // MARK: - Compound Shell Command Evaluation

    private func evaluateShellCommand(
        _ command: String,
        workingDirectory: String,
        workspaceRoot: String?,
        homeDirectory: String,
        sessionID _: SessionID,
        workspaceBinding: SessionWorkspaceBinding
    ) -> PolicyDecision {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .deny(
                riskLevel: .medium,
                reason: "Empty shell command is not permitted.",
                clauses: []
            )
        }

        let normalizedCwd = Self.resolveLexicalPath(
            workingDirectory,
            workingDirectory: workingDirectory,
            homeDirectory: homeDirectory
        )
        if let cwdViolation = Self.crossSessionIsolatedDirectoryViolation(
            resolvedPath: normalizedCwd,
            workspaceBinding: workspaceBinding
        ) {
            let clause = EvaluatedPolicyClause(
                text: trimmed,
                riskLevel: .critical,
                reason: cwdViolation,
                scopeKey: "shell:deny:cross_session_isolated_dir",
                isHardDeny: true
            )
            return .deny(riskLevel: .critical, reason: cwdViolation, clauses: [clause])
        }

        if Self.looksLikeForkBomb(trimmed) {
            let clause = EvaluatedPolicyClause(
                text: trimmed,
                riskLevel: .critical,
                reason: "Fork bomb pattern detected.",
                scopeKey: "shell:deny:fork_bomb",
                isHardDeny: true
            )
            return .deny(riskLevel: .critical, reason: clause.reason, clauses: [clause])
        }

        let parsed = parser.parse(trimmed)
        var evaluatedClauses: [EvaluatedPolicyClause] = []

        for clause in parsed.clauses {
            evaluatedClauses.append(
                contentsOf: evaluateClause(
                    clause,
                    workingDirectory: workingDirectory,
                    workspaceRoot: workspaceRoot,
                    homeDirectory: homeDirectory,
                    workspaceBinding: workspaceBinding
                )
            )
        }

        if evaluatedClauses.contains(where: { $0.isHardDeny || $0.riskLevel == .critical }) {
            let denyReasons = evaluatedClauses
                .filter { $0.isHardDeny || $0.riskLevel == .critical }
                .map(\.reason)
            return .deny(
                riskLevel: .critical,
                reason: denyReasons.joined(separator: "; "),
                clauses: evaluatedClauses
            )
        }

        var maxRisk: RiskLevel = .low
        for item in evaluatedClauses where item.riskLevel > maxRisk {
            maxRisk = item.riskLevel
        }

        return .allow(
            riskLevel: maxRisk,
            reason: "Shell command passed deterministic safety guardrails.",
            clauses: evaluatedClauses
        )
    }

    // MARK: - Single Clause & Redirection Classification

    private func evaluateClause(
        _ clause: ShellCommandClause,
        workingDirectory: String,
        workspaceRoot: String?,
        homeDirectory: String,
        workspaceBinding: SessionWorkspaceBinding
    ) -> [EvaluatedPolicyClause] {
        var results: [EvaluatedPolicyClause] = []

        for redir in clause.redirections {
            if let redirEval = evaluateRedirection(
                redir,
                workingDirectory: workingDirectory,
                homeDirectory: homeDirectory,
                workspaceBinding: workspaceBinding
            ) {
                results.append(redirEval)
            }
        }

        guard let rawExe = clause.executable else {
            return results
        }

        let exe = ShellCommandParser.basename(rawExe)
        let args = clause.arguments

        // Check ALL path arguments for cross-session isolated directory access or container root enumeration.
        for arg in args {
            let candidate: String
            if arg.hasPrefix("-"), let eqIdx = arg.firstIndex(of: "=") {
                candidate = String(arg[arg.index(after: eqIdx)...])
            } else if arg.hasPrefix("-") {
                continue
            } else {
                candidate = arg
            }
            guard !candidate.isEmpty else { continue }
            let resolved = Self.resolveLexicalPath(
                candidate,
                workingDirectory: workingDirectory,
                homeDirectory: homeDirectory
            )
            if let violation = Self.crossSessionIsolatedDirectoryViolation(
                resolvedPath: resolved,
                workspaceBinding: workspaceBinding
            ) {
                results.append(
                    EvaluatedPolicyClause(
                        text: clause.rawText,
                        riskLevel: .critical,
                        reason: violation,
                        scopeKey: "shell:deny:cross_session_isolated_dir",
                        isHardDeny: true
                    )
                )
            }
        }

        results.append(
            classifyCommand(
                rawExe: rawExe,
                exe: exe,
                args: args,
                rawText: clause.rawText,
                workingDirectory: workingDirectory,
                workspaceRoot: workspaceRoot,
                homeDirectory: homeDirectory
            )
        )

        return results
    }

    private func evaluateRedirection(
        _ redir: ShellRedirection,
        workingDirectory: String,
        homeDirectory: String,
        workspaceBinding: SessionWorkspaceBinding
    ) -> EvaluatedPolicyClause? {
        let target = redir.target
        if redir.kind == .fdDuplicate || target.isEmpty {
            return nil
        }

        let resolved = Self.resolveLexicalPath(
            target,
            workingDirectory: workingDirectory,
            homeDirectory: homeDirectory
        )

        if let violation = Self.crossSessionIsolatedDirectoryViolation(
            resolvedPath: resolved,
            workspaceBinding: workspaceBinding
        ) {
            return EvaluatedPolicyClause(
                text: "\(redir.kind.rawValue) \(target)",
                riskLevel: .critical,
                reason: violation,
                scopeKey: "shell:deny:cross_session_isolated_dir",
                isHardDeny: true
            )
        }

        if redir.kind.mutatesTargetFile {
            if target == "/dev/null" || target == "/dev/stdout" || target == "/dev/stderr" {
                return nil
            }
            if Self.isCatastrophicWritePath(resolved) {
                return EvaluatedPolicyClause(
                    text: "> \(target)",
                    riskLevel: .critical,
                    reason: "Redirection writes to catastrophic root or raw device path '\(resolved)'.",
                    scopeKey: "shell:deny:system_write",
                    isHardDeny: true
                )
            }
            return EvaluatedPolicyClause(
                text: "\(redir.kind == .writeAppend ? ">>" : ">") \(target)",
                riskLevel: .medium,
                reason: "Output redirection writes to '\(resolved)'.",
                scopeKey: "shell:redir:write"
            )
        }

        return nil
    }

    private func classifyCommand(
        rawExe: String,
        exe: String,
        args: [String],
        rawText: String,
        workingDirectory: String,
        workspaceRoot _: String?,
        homeDirectory: String
    ) -> EvaluatedPolicyClause {
        // 1. Always-denied catastrophic disk/kernel/power commands
        if Self.hardDeniedExecutables.contains(exe) {
            return EvaluatedPolicyClause(
                text: rawText,
                riskLevel: .critical,
                reason: "Executable '\(exe)' is unconditionally forbidden.",
                scopeKey: "shell:deny:\(exe)",
                isHardDeny: true
            )
        }

        // 2. `rm` targeting `/` or `/*` or raw devices
        if exe == "rm" {
            for path in args where !path.hasPrefix("-") {
                let resolved = Self.resolveLexicalPath(path, workingDirectory: workingDirectory, homeDirectory: homeDirectory)
                if resolved == "/" || resolved == "/*" || Self.isCatastrophicWritePath(resolved) {
                    return EvaluatedPolicyClause(
                        text: rawText,
                        riskLevel: .critical,
                        reason: "Destructive deletion targeting root or raw device path '\(resolved)' is denied.",
                        scopeKey: "shell:deny:rm_system",
                        isHardDeny: true
                    )
                }
            }
            return EvaluatedPolicyClause(
                text: rawText,
                riskLevel: .high,
                reason: "File removal ('rm').",
                scopeKey: "shell:cmd:rm"
            )
        }

        // 3. `dd` writing to raw block devices or `/`
        if exe == "dd" {
            for arg in args where arg.hasPrefix("of=") {
                let target = String(arg.dropFirst(3))
                let resolved = Self.resolveLexicalPath(target, workingDirectory: workingDirectory, homeDirectory: homeDirectory)
                if Self.isCatastrophicWritePath(resolved) {
                    return EvaluatedPolicyClause(
                        text: rawText,
                        riskLevel: .critical,
                        reason: "Raw block/root write via 'dd of=\(target)' is denied.",
                        scopeKey: "shell:deny:dd_system",
                        isHardDeny: true
                    )
                }
            }
            return EvaluatedPolicyClause(
                text: rawText,
                riskLevel: .high,
                reason: "Low-level disk/file copy ('dd').",
                scopeKey: "shell:cmd:dd"
            )
        }

        // 4. `chmod` / `chown` / `chgrp` targeting `/` or raw devices
        if exe == "chmod" || exe == "chown" || exe == "chgrp" {
            let nonFlags = args.filter { !$0.hasPrefix("-") }
            let targetArgs = nonFlags.count > 1 ? Array(nonFlags.dropFirst()) : []
            for target in targetArgs {
                let resolved = Self.resolveLexicalPath(target, workingDirectory: workingDirectory, homeDirectory: homeDirectory)
                if resolved == "/" || Self.isCatastrophicWritePath(resolved) {
                    return EvaluatedPolicyClause(
                        text: rawText,
                        riskLevel: .critical,
                        reason: "Permission/ownership change via '\(exe)' on root or raw device path '\(resolved)' is denied.",
                        scopeKey: "shell:deny:\(exe)_system",
                        isHardDeny: true
                    )
                }
            }
            return EvaluatedPolicyClause(
                text: rawText,
                riskLevel: .high,
                reason: "Permission/ownership modification ('\(exe)').",
                scopeKey: "shell:cmd:\(exe)"
            )
        }

        // 5. Mutating commands targeting catastrophic root/device paths
        if Self.mutatingFileExecutables.contains(exe) {
            for arg in args where !arg.hasPrefix("-") {
                let resolved = Self.resolveLexicalPath(arg, workingDirectory: workingDirectory, homeDirectory: homeDirectory)
                if Self.isCatastrophicWritePath(resolved) {
                    return EvaluatedPolicyClause(
                        text: rawText,
                        riskLevel: .critical,
                        reason: "Mutating command '\(exe)' targets catastrophic root or raw device path '\(resolved)'.",
                        scopeKey: "shell:deny:\(exe)_system",
                        isHardDeny: true
                    )
                }
            }
            return EvaluatedPolicyClause(
                text: rawText,
                riskLevel: .medium,
                reason: "File operation '\(exe)'.",
                scopeKey: "shell:cmd:\(exe)"
            )
        }

        if Self.readOnlyExecutables.contains(exe) {
            return EvaluatedPolicyClause(
                text: rawText,
                riskLevel: .low,
                reason: "Read-only command '\(exe)'.",
                scopeKey: "shell:ro:\(exe)"
            )
        }

        return EvaluatedPolicyClause(
            text: rawText,
            riskLevel: .medium,
            reason: "Command '\(exe.isEmpty ? rawExe : exe)'.",
            scopeKey: "shell:cmd:\(exe.isEmpty ? rawExe : exe)"
        )
    }

    // MARK: - Classification Tables & Path Security Helpers

    private static let hardDeniedExecutables: Set<String> = [
        "mkfs", "mkfs.ext4", "mkfs.ext3", "mkfs.vfat", "mkfs.xfs", "mkfs.btrfs",
        "fdisk", "parted", "gdisk", "wipefs",
        "shutdown", "reboot", "halt", "poweroff", "init", "telinit",
        "insmod", "rmmod", "modprobe", "kexec",
        "mount", "umount", "chroot", "pivot_root",
        "iptables", "ip6tables", "nft", "ufw",
        "passwd", "useradd", "userdel", "usermod", "groupadd", "visudo",
    ]

    private static let mutatingFileExecutables: Set<String> = [
        "cp", "mv", "mkdir", "touch", "ln", "install", "tee", "truncate", "shred", "unlink", "rmdir",
    ]

    private static let readOnlyExecutables: Set<String> = [
        "ls", "ll", "la", "dir", "pwd", "echo", "printf", "cat", "head", "tail", "tac", "nl",
        "wc", "grep", "egrep", "fgrep", "rg", "ag",
        "stat", "file", "which", "type", "command", "uname", "hostname", "whoami", "id", "groups",
        "date", "uptime", "df", "du", "free", "ps", "basename", "dirname", "realpath", "readlink",
        "sort", "uniq", "cut", "tr", "paste", "join", "comm", "diff", "cmp", "md5sum", "sha256sum", "shasum", "cksum",
        "hexdump", "xxd", "od", "strings", "jq", "yq", "tree", "true", "false", "test", "[", "expr", "seq", "sleep",
    ]

    private static func isCatastrophicWritePath(_ resolvedPath: String) -> Bool {
        if resolvedPath == "/" || resolvedPath == "/*" { return true }
        if resolvedPath.hasPrefix("/dev/")
            && resolvedPath != "/dev/null"
            && resolvedPath != "/dev/stdout"
            && resolvedPath != "/dev/stderr" {
            return true
        }
        return false
    }

    /// Enforces strict isolated chat directory boundaries:
    /// - Reading or mutating `/var/harness/chats` itself is always denied (prevents UUID enumeration).
    /// - Accessing `/var/harness/chats/<segment>[/...]` is allowed ONLY when `workspaceBinding` is
    ///   `.isolated(ownerSessionID:)` matching `<segment>` (which seamlessly covers both a top-level
    ///   isolated session and any first-class subagent inheriting its parent's `ownerSessionID`).
    /// - Shared sessions and other isolated sessions are unconditionally denied both read and write access.
    private static func crossSessionIsolatedDirectoryViolation(
        resolvedPath: String,
        workspaceBinding: SessionWorkspaceBinding
    ) -> String? {
        let chatsRoot = WorkspaceStorageLayout.isolatedChatsGuestRoot
        if resolvedPath == chatsRoot {
            return "Accessing isolated chat container root '\(chatsRoot)' is denied."
        }
        let prefix = chatsRoot.hasSuffix("/") ? chatsRoot : "\(chatsRoot)/"
        guard resolvedPath.hasPrefix(prefix) else { return nil }
        let remainder = String(resolvedPath.dropFirst(prefix.count))
        let targetSessionSegment = remainder.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
        guard case .isolated(let ownerSessionID) = workspaceBinding else {
            return "Shared session access to isolated directory ('\(resolvedPath)') is denied."
        }
        let allowedSegment = ownerSessionID.uuidString.lowercased()
        if targetSessionSegment.lowercased() != allowedSegment {
            return "Cross-session access to another session's isolated directory ('\(resolvedPath)') is denied."
        }
        return nil
    }

    private static func looksLikeForkBomb(_ command: String) -> Bool {
        let compact = command.filter { !$0.isWhitespace }
        return compact.contains(":(){:|:&};:") || compact.contains(":(){:|:&};")
    }

    public static func resolveLexicalPath(
        _ path: String,
        workingDirectory: String,
        homeDirectory: String = "/root"
    ) -> String {
        let normalizedHome = GuestPathResolver.normalizeLexicalAbsolutePath(homeDirectory)
        let raw: String
        if path.hasPrefix("/") {
            raw = path
        } else if path == "~" {
            raw = normalizedHome
        } else if path.hasPrefix("~/") {
            let tail = String(path.dropFirst(2))
            raw = normalizedHome == "/" ? "/\(tail)" : "\(normalizedHome)/\(tail)"
        } else {
            let base = workingDirectory.hasPrefix("/") ? workingDirectory : RuntimeSessionContext.defaultWorkingDirectory
            raw = base.hasSuffix("/") ? "\(base)\(path)" : "\(base)/\(path)"
        }

        var stack: [String] = []
        for part in raw.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            stack.append(String(part))
        }
        return "/" + stack.joined(separator: "/")
    }
}
