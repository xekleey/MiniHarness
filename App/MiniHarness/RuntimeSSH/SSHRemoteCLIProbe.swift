import Foundation
import MiniAgentCore
import MiniRuntimeSPI

// MARK: - Remote ACP CLI Availability Probe & Discovery

enum RemoteCLIProbeStatus: Sendable, Equatable {
    /// Executable resolves directly in the host's non-interactive SSH PATH (or as an explicit executable path).
    case available(resolvedPath: String)
    /// Command runs via `npx` (adapter fetched/cached on demand); `companionCLIPath` is non-nil when
    /// the underlying CLI (e.g. `claude` or `codex`) is also present on the host.
    case readyViaNpx(npxPath: String, companionCLIPath: String?)
    /// Not in default non-interactive SSH PATH, but found in a common install directory (Homebrew, ~/.local/bin, nvm, etc.).
    case foundOutsideDefaultPath(suggestedPath: String, companionCLIPath: String? = nil)
    /// Executable was not found in default SSH PATH or common install locations.
    case missing(executable: String)

    var isAvailable: Bool {
        switch self {
        case .available, .readyViaNpx:
            return true
        case .foundOutsideDefaultPath, .missing:
            return false
        }
    }

    var suggestedAbsolutePath: String? {
        if case .foundOutsideDefaultPath(let path, _) = self {
            return path
        }
        return nil
    }
}

struct RemoteCLIProbeReport: Sendable, Equatable {
    let hostID: SSHHostID
    let remotePathEnv: String
    let resultsByProfileID: [UUID: RemoteCLIProbeStatus]
    let probedAt: Date

    init(
        hostID: SSHHostID,
        remotePathEnv: String,
        resultsByProfileID: [UUID: RemoteCLIProbeStatus],
        probedAt: Date = Date()
    ) {
        self.hostID = hostID
        self.remotePathEnv = remotePathEnv
        self.resultsByProfileID = resultsByProfileID
        self.probedAt = probedAt
    }
}

struct DiscoveredSSHACPPreset: Identifiable, Sendable, Equatable {
    let preset: SSHACPPreset
    let status: RemoteCLIProbeStatus
    /// Ready-to-run command (automatically swaps `command[0]` to the discovered absolute path when needed).
    let recommendedCommand: [String]
    let alreadyConfigured: Bool

    var id: String { preset.id }

    /// True when the native CLI (or companion CLI alongside `npx`) is confirmed installed on the host.
    var isDetectedInstalled: Bool {
        switch status {
        case .available:
            return true
        case .readyViaNpx(_, let companion):
            return companion != nil
        case .foundOutsideDefaultPath(_, let companion):
            return preset.isNpxAdapter ? (companion != nil) : true
        case .missing:
            return false
        }
    }

    /// True when this preset can be launched on the host (either directly or on-demand via `npx`).
    var isRunnable: Bool {
        switch status {
        case .available, .readyViaNpx, .foundOutsideDefaultPath:
            return true
        case .missing:
            return false
        }
    }
}

/// Probes whether configured ACP CLI executables exist on a target SSH host using the exact
/// non-interactive `PATH` semantics of `SSHCommandExecution`, plus fallback discovery across
/// common Homebrew / user / Node version manager directories so users get one-tap absolute path fixes.
enum SSHRemoteCLIProbe {
    static let startMarker = "__MH_ACP_PROBE_START__"
    static let endMarker = "__MH_ACP_PROBE_END__"

    /// Probes all `profiles` on `hostID` in a single lightweight SSH exec channel, reusing
    /// the host's multiplexed `SSHRuntimeAdapter` (and accept-new host-key pinning).
    static func probe(
        profiles: [ACPAgentProfile],
        on hostID: SSHHostID,
        runtimeRegistry: RuntimeRegistry,
        timeout: Duration = .seconds(12)
    ) async throws -> RemoteCLIProbeReport {
        let runtime = try await runtimeRegistry.sshRuntime(for: hostID)
        return try await probe(profiles: profiles, on: hostID, runtime: runtime, timeout: timeout)
    }

    static func probe(
        profiles: [ACPAgentProfile],
        on hostID: SSHHostID,
        runtime: any ExecutionRuntime,
        timeout: Duration = .seconds(12)
    ) async throws -> RemoteCLIProbeReport {
        guard !profiles.isEmpty else {
            return RemoteCLIProbeReport(hostID: hostID, remotePathEnv: "", resultsByProfileID: [:])
        }

        let script = buildProbeScript(for: profiles)
        let request = ExecRequest(
            executable: "/bin/sh",
            arguments: ["-s"],
            workingDirectory: "~",
            timeout: timeout,
            stdinMode: .pipe
        )
        let context = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: "~")
        let running = try await runtime.spawn(request, in: context)

        try await running.sendStdin(Data(script.utf8))
        await running.closeStdin()

        var outData = Data()
        var errData = Data()
        var exitCode: Int32 = 0
        for try await event in running.events {
            switch event {
            case .output(.stdout, let chunk):
                outData.append(chunk)
            case .output(.stderr, let chunk):
                errData.append(chunk)
            case .exited(let code, _):
                exitCode = code
            }
        }

        let stdout = String(decoding: outData, as: UTF8.self)
        if !stdout.contains(startMarker) {
            let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RuntimeError.ioFailure(
                operation: "probeRemoteCLI",
                path: "~",
                reason: errText.isEmpty
                    ? "Remote CLI probe failed (exit code \(exitCode))."
                    : errText
            )
        }

        return parseProbeOutput(stdout, hostID: hostID, profiles: profiles)
    }

    /// Scans all built-in `SSHACPPreset.allPresets` on `hostID` in one SSH exec call and computes
    /// ready-to-run commands (substituting absolute paths whenever a binary lives outside default SSH PATH).
    static func discoverPresets(
        on hostID: SSHHostID,
        existingAgents: [ACPAgentProfile],
        runtimeRegistry: RuntimeRegistry,
        timeout: Duration = .seconds(12)
    ) async throws -> [DiscoveredSSHACPPreset] {
        let runtime = try await runtimeRegistry.sshRuntime(for: hostID)
        return try await discoverPresets(
            on: hostID,
            existingAgents: existingAgents,
            runtime: runtime,
            timeout: timeout
        )
    }

    static func discoverPresets(
        on hostID: SSHHostID,
        existingAgents: [ACPAgentProfile],
        runtime: any ExecutionRuntime,
        timeout: Duration = .seconds(12)
    ) async throws -> [DiscoveredSSHACPPreset] {
        let presets = SSHACPPreset.allPresets
        let syntheticProfiles = presets.map { $0.makeProfile() }
        let report = try await probe(
            profiles: syntheticProfiles,
            on: hostID,
            runtime: runtime,
            timeout: timeout
        )

        return zip(presets, syntheticProfiles).map { preset, synthetic in
            let status = report.resultsByProfileID[synthetic.id] ?? .missing(executable: preset.command.first ?? "")
            let recommended = Self.recommendedCommand(for: preset.command, status: status)
            let alreadyConfigured = existingAgents.contains { existing in
                Self.matchesPreset(existing, preset: preset)
            }
            return DiscoveredSSHACPPreset(
                preset: preset,
                status: status,
                recommendedCommand: recommended,
                alreadyConfigured: alreadyConfigured
            )
        }
    }

    static func recommendedCommand(
        for baseCommand: [String],
        status: RemoteCLIProbeStatus
    ) -> [String] {
        guard !baseCommand.isEmpty else { return baseCommand }
        if case .foundOutsideDefaultPath(let suggestedPath, _) = status, !suggestedPath.isEmpty {
            var updated = baseCommand
            updated[0] = suggestedPath
            return updated
        }
        return baseCommand
    }

    static func matchesPreset(_ profile: ACPAgentProfile, preset: SSHACPPreset) -> Bool {
        if profile.displayName.caseInsensitiveCompare(preset.displayName) == .orderedSame {
            return true
        }
        guard let existingExec = profile.command.first, let presetExec = preset.command.first else {
            return false
        }
        let existingBase = URL(fileURLWithPath: existingExec).lastPathComponent
        let presetBase = URL(fileURLWithPath: presetExec).lastPathComponent
        guard existingBase == presetBase else { return false }
        return Array(profile.command.dropFirst()) == Array(preset.command.dropFirst())
    }

    /// Infers an optional companion native CLI (e.g. `claude` or `codex`) for known `npx` ACP adapters
    /// so probes do not falsely mark adapters "installed" merely because Node.js/`npx` is present.
    internal static func inferredCompanionExecutable(for command: [String]) -> String? {
        guard isNpxCommand(command) else { return nil }
        let joined = command.dropFirst().joined(separator: " ").lowercased()
        if joined.contains("claude-agent-acp") || joined.contains("claude-code-acp") {
            return "claude"
        }
        if joined.contains("codex-acp") {
            return "codex"
        }
        return nil
    }

    internal static func isNpxCommand(_ command: [String]) -> Bool {
        guard let first = command.first?.trimmingCharacters(in: .whitespacesAndNewlines), !first.isEmpty else {
            return false
        }
        return URL(fileURLWithPath: first).lastPathComponent == "npx"
    }

    internal static func buildProbeScript(for profiles: [ACPAgentProfile]) -> String {
        var lines: [String] = [
            "__mh_find_extra() {",
            "  __bin=\"$1\"",
            "  case \"$__bin\" in",
            "    */*) return 1 ;;",
            "  esac",
            "  for __dir in /opt/homebrew/bin /usr/local/bin \"$HOME/.local/bin\" \"$HOME/.opencode/bin\" \"$HOME/.npm-global/bin\" \"$HOME/.bun/bin\" \"$HOME/.cargo/bin\" \"$HOME/.volta/bin\" \"$HOME/.asdf/shims\" \"$HOME/.local/share/mise/shims\" \"$HOME/.fnm/current/bin\"; do",
            "    if [ -x \"$__dir/$__bin\" ] && [ ! -d \"$__dir/$__bin\" ]; then",
            "      printf '%s' \"$__dir/$__bin\"",
            "      return 0",
            "    fi",
            "  done",
            "  __nvm_best=\"\"",
            "  for __dir in \"$HOME\"/.nvm/versions/node/*/bin; do",
            "    if [ -x \"$__dir/$__bin\" ] && [ ! -d \"$__dir/$__bin\" ]; then",
            "      __nvm_best=\"$__dir/$__bin\"",
            "    fi",
            "  done",
            "  if [ -n \"$__nvm_best\" ]; then",
            "    printf '%s' \"$__nvm_best\"",
            "    return 0",
            "  fi",
            "  return 1",
            "}",
            "printf '\(startMarker)\\n'",
            "printf 'PATH\\t%s\\n' \"${PATH:-}\"",
        ]

        for profile in profiles {
            let id = profile.id.uuidString
            let rawExec = profile.command.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawExec.isEmpty, !rawExec.contains("\0") else {
                lines.append("printf 'MISSING\\t\(id)\\t\\n'")
                continue
            }
            let quotedExec = SSHPOSIXShell.quote(rawExec)
            let isNpx = isNpxCommand(profile.command)
            let companion = inferredCompanionExecutable(for: profile.command)

            if isNpx {
                if let companion {
                    let quotedComp = SSHPOSIXShell.quote(companion)
                    lines.append("__mh_comp=$(command -v -- \(quotedComp) 2>/dev/null || __mh_find_extra \(quotedComp) || true)")
                } else {
                    lines.append("__mh_comp=\"\"")
                }
                lines.append(
                    "if __mh_p=$(command -v -- \(quotedExec) 2>/dev/null) && [ -n \"$__mh_p\" ]; then "
                        + "printf 'NPX\\t\(id)\\t%s\\t%s\\n' \"$__mh_p\" \"$__mh_comp\"; "
                        + "elif __mh_e=$(__mh_find_extra \(quotedExec)) && [ -n \"$__mh_e\" ]; then "
                        + "printf 'EXTRA_NPX\\t\(id)\\t%s\\t%s\\n' \"$__mh_e\" \"$__mh_comp\"; "
                        + "else printf 'MISSING\\t\(id)\\t%s\\n' \(quotedExec); fi"
                )
            } else {
                lines.append(
                    "if __mh_p=$(command -v -- \(quotedExec) 2>/dev/null) && [ -n \"$__mh_p\" ]; then "
                        + "printf 'FOUND\\t\(id)\\t%s\\n' \"$__mh_p\"; "
                        + "elif __mh_e=$(__mh_find_extra \(quotedExec)) && [ -n \"$__mh_e\" ]; then "
                        + "printf 'EXTRA\\t\(id)\\t%s\\n' \"$__mh_e\"; "
                        + "else printf 'MISSING\\t\(id)\\t%s\\n' \(quotedExec); fi"
                )
            }
        }
        lines.append("printf '\(endMarker)\\n'")
        lines.append("")
        return lines.joined(separator: "\n")
    }

    internal static func parseProbeOutput(
        _ rawStdout: String,
        hostID: SSHHostID,
        profiles: [ACPAgentProfile]
    ) -> RemoteCLIProbeReport {
        var inBlock = false
        var remotePath = ""
        var results: [UUID: RemoteCLIProbeStatus] = [:]

        for rawLine in rawStdout.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line == startMarker {
                inBlock = true
                continue
            }
            if line == endMarker {
                break
            }
            guard inBlock, !line.isEmpty else { continue }

            if line.hasPrefix("PATH\t") {
                remotePath = String(line.dropFirst(5))
                continue
            }

            let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard parts.count >= 3, let profileID = UUID(uuidString: String(parts[1])) else {
                continue
            }
            let primary = String(parts[2])
            let secondary = parts.count >= 4 ? String(parts[3]) : ""
            let companionPath: String? = secondary.isEmpty ? nil : secondary

            switch parts[0] {
            case "FOUND":
                if !primary.isEmpty {
                    results[profileID] = .available(resolvedPath: primary)
                }
            case "NPX":
                if !primary.isEmpty {
                    results[profileID] = .readyViaNpx(npxPath: primary, companionCLIPath: companionPath)
                }
            case "EXTRA":
                if !primary.isEmpty {
                    results[profileID] = .foundOutsideDefaultPath(suggestedPath: primary)
                }
            case "EXTRA_NPX":
                if !primary.isEmpty {
                    results[profileID] = .foundOutsideDefaultPath(
                        suggestedPath: primary,
                        companionCLIPath: companionPath
                    )
                }
            case "MISSING":
                results[profileID] = .missing(executable: primary)
            default:
                break
            }
        }

        // Fill any profile whose line was unexpectedly missing from output.
        for profile in profiles where results[profile.id] == nil {
            let exec = profile.command.first ?? ""
            results[profile.id] = .missing(executable: exec)
        }

        return RemoteCLIProbeReport(
            hostID: hostID,
            remotePathEnv: remotePath,
            resultsByProfileID: results
        )
    }
}
