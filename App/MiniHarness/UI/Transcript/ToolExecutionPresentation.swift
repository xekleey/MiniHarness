import MiniAgentCore
import MiniRuntimeSPI
import SwiftUI
import UIKit

/// Single source of truth for tool execution display metadata (icon, semantic tint,
/// localized title, streaming-safe summary extraction, duration formatting, and subagent
/// live progress subtitles) shared across UIKit transcript capsules and SwiftUI sheets.
struct ToolExecutionPresentation: Equatable {
    let iconName: String
    let tint: UIColor
    let title: String
    let summary: String?

    var swiftUITint: Color {
        Color(uiColor: tint)
    }

    /// Single source of truth for localized tool display titles.
    static func displayTitle(for toolName: String) -> String {
        switch toolName {
        case "shell_exec", "exec_shell", "run_shell", "shell", "bash":
            return String(localized: "Shell")
        case "process_spawn":
            return String(localized: "Spawn")
        case "process_poll":
            return String(localized: "Poll")
        case "process_kill":
            return String(localized: "Kill")
        case "read_file", "fs_read":
            return String(localized: "Read")
        case "write_file", "fs_write":
            return String(localized: "Write")
        case "edit_file", "patch_file", "fs_edit":
            return String(localized: "Edit")
        case "list_dir", "list_files", "fs_list":
            return String(localized: "List")
        case "fs_grep", "grep_search", "search_files", "glob", "find_files":
            return String(localized: "Search")
        case "update_plan", "plan_update":
            return String(localized: "Plan")
        case "subagent", "subagent_run":
            return String(localized: "Subagent")
        case "mcp_list_resources":
            return String(localized: "MCP Resources")
        case "mcp_read_resource":
            return String(localized: "Read Resource")
        case BuiltInWebToolName.webSearch:
            return String(localized: "Web Search")
        case BuiltInWebToolName.webFetch:
            return String(localized: "Web Fetch")
        case BuiltInWebToolName.browserUse:
            return String(localized: "Browser")
        default:
            if let parsed = MCPToolNameCodec.parseDisplayComponents(wireName: toolName) {
                return "\(parsed.serverSlug) · \(parsed.toolName)"
            }
            return toolName
        }
    }

    /// Restrained, Apple-HIG-calibrated semantic presentation for a tool execution item.
    static func make(for entry: ToolExecutionDisplayItem) -> ToolExecutionPresentation {
        let args = extractTopLevelArguments(from: entry.argumentsJSON)
        let title = displayTitle(for: entry.toolName)

        switch entry.toolName {
        case "shell_exec", "exec_shell", "run_shell", "shell", "bash":
            let cmd = (args["command"] as? String) ?? (args["cmd"] as? String)
            return ToolExecutionPresentation(
                iconName: "terminal",
                tint: ChatTranscriptTheme.secondaryText,
                title: title,
                summary: cmd.map { "$ \($0.trimmingCharacters(in: .whitespacesAndNewlines))" }
            )
        case "process_spawn":
            let cmd = (args["command"] as? String) ?? (args["cmd"] as? String)
            return ToolExecutionPresentation(
                iconName: "play.circle",
                tint: ChatTranscriptTheme.secondaryText,
                title: title,
                summary: cmd.map { "$ \($0.trimmingCharacters(in: .whitespacesAndNewlines))" }
            )
        case "process_poll":
            return ToolExecutionPresentation(
                iconName: "waveform.path",
                tint: ChatTranscriptTheme.secondaryText,
                title: title,
                summary: (args["handle_id"] as? String) ?? (args["handleID"] as? String)
            )
        case "process_kill":
            return ToolExecutionPresentation(
                iconName: "stop.circle",
                tint: .systemOrange,
                title: title,
                summary: (args["handle_id"] as? String) ?? (args["handleID"] as? String)
            )
        case "read_file", "fs_read":
            let path = (args["path"] as? String) ?? (args["uri"] as? String)
            return ToolExecutionPresentation(
                iconName: "doc.text",
                tint: .systemBlue,
                title: title,
                summary: path.map(shortPath)
            )
        case "write_file", "fs_write":
            let path = (args["path"] as? String) ?? (args["uri"] as? String)
            return ToolExecutionPresentation(
                iconName: "square.and.pencil",
                tint: .systemOrange,
                title: title,
                summary: path.map(shortPath)
            )
        case "edit_file", "patch_file", "fs_edit":
            let path = (args["path"] as? String) ?? (args["uri"] as? String)
            return ToolExecutionPresentation(
                iconName: "pencil.line",
                tint: .systemOrange,
                title: title,
                summary: path.map(shortPath)
            )
        case "list_dir", "list_files", "fs_list":
            let path = (args["path"] as? String) ?? (args["uri"] as? String) ?? "."
            return ToolExecutionPresentation(
                iconName: "folder",
                tint: .systemBlue,
                title: title,
                summary: shortPath(path)
            )
        case "fs_grep", "grep_search", "search_files", "glob", "find_files":
            return ToolExecutionPresentation(
                iconName: "magnifyingglass",
                tint: .systemBlue,
                title: title,
                summary: (args["pattern"] as? String) ?? (args["query"] as? String)
            )
        case "update_plan", "plan_update":
            return ToolExecutionPresentation(
                iconName: "checklist",
                tint: .systemIndigo,
                title: title,
                summary: (args["goal"] as? String) ?? (args["action"] as? String)
            )
        case "subagent", "subagent_run":
            let roleRaw = (args["role"] as? String)?.lowercased()
            let role = roleRaw.flatMap { SubagentRole(rawValue: $0) }
            let desc = (args["description"] as? String) ?? (args["objective"] as? String)
            switch role {
            case .explore:
                return ToolExecutionPresentation(
                    iconName: "magnifyingglass",
                    tint: .systemBlue,
                    title: String(localized: "Explore"),
                    summary: desc
                )
            case .general:
                return ToolExecutionPresentation(
                    iconName: "gearshape.2",
                    tint: .systemOrange,
                    title: String(localized: "General"),
                    summary: desc
                )
            case .plan:
                return ToolExecutionPresentation(
                    iconName: "list.bullet.clipboard",
                    tint: .systemPurple,
                    title: String(localized: "Plan"),
                    summary: desc
                )
            case nil:
                return ToolExecutionPresentation(
                    iconName: "sparkles",
                    tint: .systemIndigo,
                    title: String(localized: "Subagent"),
                    summary: desc
                )
            }
        case "mcp_list_resources":
            return ToolExecutionPresentation(
                iconName: "puzzlepiece.extension",
                tint: .systemIndigo,
                title: title,
                summary: args["server"] as? String
            )
        case "mcp_read_resource":
            return ToolExecutionPresentation(
                iconName: "doc.plaintext",
                tint: .systemIndigo,
                title: title,
                summary: args["uri"] as? String
            )
        case BuiltInWebToolName.webSearch:
            return ToolExecutionPresentation(
                iconName: "globe.americas",
                tint: .systemBlue,
                title: title,
                summary: args["query"] as? String
            )
        case BuiltInWebToolName.webFetch:
            let rawURL = args["url"] as? String
            let host = rawURL.flatMap { URL(string: $0)?.host } ?? rawURL
            return ToolExecutionPresentation(
                iconName: "arrow.down.doc",
                tint: .systemIndigo,
                title: title,
                summary: host
            )
        case BuiltInWebToolName.browserUse:
            let action = (args["action"] as? String) ?? "browser"
            let target = (args["url"] as? String)
                ?? (args["ref"] as? String).map { "@\($0)" }
                ?? (args["selector"] as? String)
            let summary = target.map { "\(action) · \($0)" } ?? action
            return ToolExecutionPresentation(
                iconName: "safari",
                tint: .systemCyan,
                title: title,
                summary: summary
            )
        default:
            let firstArg = args.values.compactMap { $0 as? String }.first
            if MCPToolNameCodec.parseDisplayComponents(wireName: entry.toolName) != nil {
                return ToolExecutionPresentation(
                    iconName: "puzzlepiece.extension",
                    tint: .systemIndigo,
                    title: title,
                    summary: firstArg
                )
            }
            return ToolExecutionPresentation(
                iconName: "wrench.and.screwdriver",
                tint: ChatTranscriptTheme.secondaryText,
                title: title,
                summary: firstArg
            )
        }
    }

    static func formatDuration(_ ms: Int64) -> String {
        if ms < 1000 { return "\(ms)ms" }
        return String(format: "%.1fs", Double(ms) / 1000.0)
    }

    /// Formats live or persisted subagent progress subtitle text.
    static func subagentSubtitleText(
        for entry: ToolExecutionDisplayItem,
        snapshot: SubagentRunSnapshot?
    ) -> String {
        if let snapshot, entry.isPending || snapshot.status.isActive {
            switch snapshot.status {
            case .queued:
                return String(localized: "Queued…")
            case .running:
                let stepPrefix = String(localized: "Step \(snapshot.stepsCompleted)/\(snapshot.maxSteps)")
                if let toolName = snapshot.activeToolName {
                    let toolLabel = displayTitle(for: toolName)
                    if let detail = snapshot.activeToolSummary, !detail.isEmpty {
                        return "\(stepPrefix) · \(toolLabel) \(detail)"
                    }
                    return "\(stepPrefix) · \(toolLabel)…"
                }
                return "\(stepPrefix) · " + String(localized: "Thinking…")
            default:
                break
            }
        }

        switch entry.state {
        case .queued:
            return String(localized: "Queued…")
        case .running:
            return String(localized: "Starting subagent…")
        case .completed:
            break
        }

        let meta = entry.result?.metadata ?? [:]
        var parts: [String] = []
        if let stepsRaw = meta[SubagentMetadataKey.stepsUsed], let steps = Int(stepsRaw), steps > 0 {
            parts.append(steps == 1 ? String(localized: "1 step") : String(localized: "\(steps) steps"))
        } else if let snapshot, snapshot.stepsCompleted > 0 {
            let steps = snapshot.stepsCompleted
            parts.append(steps == 1 ? String(localized: "1 step") : String(localized: "\(steps) steps"))
        }

        let inTokens = meta[SubagentMetadataKey.inputTokens].flatMap(Int.init) ?? snapshot?.totalInputTokens ?? 0
        let outTokens = meta[SubagentMetadataKey.outputTokens].flatMap(Int.init) ?? snapshot?.totalOutputTokens ?? 0
        let totalTokens = inTokens + outTokens
        if totalTokens > 0 {
            parts.append(formatCompactTokens(totalTokens))
        }

        if let model = meta[SubagentMetadataKey.modelID] ?? snapshot?.modelID, !model.isEmpty {
            parts.append(shortModelLabel(model))
        }

        if let statusRaw = meta[SubagentMetadataKey.status],
           statusRaw == SubagentExecutionStatus.maxStepsReached.rawValue {
            parts.append(String(localized: "Step limit"))
        } else if entry.isError {
            parts.append(String(localized: "Failed"))
        }

        if parts.isEmpty {
            return entry.isError ? String(localized: "Failed") : String(localized: "Completed")
        }
        return parts.joined(separator: " · ")
    }

    /// Extracts top-level string fields from either complete or incomplete streaming JSON objects.
    /// Bounded to the first 2 KiB so large file-write payloads stay O(1) on every stream tick.
    static func extractTopLevelArguments(from rawJSON: String) -> [String: Any] {
        if let data = rawJSON.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return dict
        }

        let bytes = Array(rawJSON.utf8.prefix(2048))
        var result: [String: Any] = [:]
        var i = 0

        func skipWhitespace() {
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    i += 1
                } else {
                    break
                }
            }
        }

        func readString(allowUnterminated: Bool) -> String? {
            guard i < bytes.count, bytes[i] == 0x22 /* " */ else { return nil }
            i += 1
            var out: [UInt8] = []
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x22 /* " */ {
                    i += 1
                    return String(decoding: out, as: UTF8.self)
                }
                if b == 0x5C /* \ */ {
                    guard i + 1 < bytes.count else {
                        i += 1
                        return allowUnterminated ? String(decoding: out, as: UTF8.self) : nil
                    }
                    let esc = bytes[i + 1]
                    i += 2
                    switch esc {
                    case 0x22, 0x5C, 0x2F: out.append(esc)
                    case 0x6E: out.append(0x0A)
                    case 0x72: out.append(0x0D)
                    case 0x74: out.append(0x09)
                    case 0x75:
                        if i + 4 <= bytes.count,
                           let hex = String(bytes: bytes[i..<(i + 4)], encoding: .ascii),
                           let scalarVal = UInt32(hex, radix: 16),
                           let scalar = UnicodeScalar(scalarVal) {
                            out.append(contentsOf: String(scalar).utf8)
                            i += 4
                        } else {
                            return allowUnterminated ? String(decoding: out, as: UTF8.self) : nil
                        }
                    default:
                        out.append(esc)
                    }
                } else {
                    out.append(b)
                    i += 1
                }
            }
            return allowUnterminated ? String(decoding: out, as: UTF8.self) : nil
        }

        func skipNonStringValue() {
            var depth = 0
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x22 {
                    _ = readString(allowUnterminated: true)
                    continue
                }
                if b == 0x7B || b == 0x5B {
                    depth += 1
                } else if b == 0x7D || b == 0x5D {
                    if depth == 0 { return }
                    depth -= 1
                } else if b == 0x2C && depth == 0 {
                    return
                }
                i += 1
            }
        }

        skipWhitespace()
        guard i < bytes.count, bytes[i] == 0x7B /* { */ else { return result }
        i += 1

        while i < bytes.count {
            skipWhitespace()
            if i >= bytes.count || bytes[i] == 0x7D /* } */ { break }
            if bytes[i] == 0x2C /* , */ {
                i += 1
                continue
            }
            guard let key = readString(allowUnterminated: false) else { break }
            skipWhitespace()
            guard i < bytes.count, bytes[i] == 0x3A /* : */ else { break }
            i += 1
            skipWhitespace()
            guard i < bytes.count else { break }
            if bytes[i] == 0x22 /* " */ {
                if let val = readString(allowUnterminated: true), !val.isEmpty {
                    result[key] = val
                }
            } else {
                skipNonStringValue()
            }
        }

        return result
    }

    private static func shortPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/workspaces/") {
            return String(trimmed.dropFirst("/workspaces/".count))
        }
        return trimmed
    }

    private static func formatCompactTokens(_ count: Int) -> String {
        if count >= 1_000 {
            return String(format: "%.1fk tok", Double(count) / 1_000.0)
        }
        return "\(count) tok"
    }

    private static func shortModelLabel(_ raw: String) -> String {
        if let slash = raw.lastIndex(of: "/") {
            return String(raw[raw.index(after: slash)...])
        }
        return raw
    }
}

// MARK: - Work Run Summary & Collapse Policy (Single Source of Truth)

/// Single source of truth resolving collapsibility, user override vs default expansion,
/// and summary presentation for an `agentWorkRun`.
struct WorkRunResolvedState: Equatable, Sendable {
    let isCollapsible: Bool
    let isExpanded: Bool
    let presentation: WorkRunPresentation
}

/// Display metadata and collapse policy for an `agentWorkRun` group of interleaved
/// reasoning steps and full-width Liquid Glass tool capsules.
struct WorkRunPresentation: Equatable, Sendable {
    let title: String
    let breakdown: String?
    let durationText: String?
    let totalToolCount: Int
    let errorCount: Int
    let runningCount: Int
    let isActive: Bool
    let isExpanded: Bool

    var hasError: Bool { errorCount > 0 }

    static func resolve(
        runID: String,
        steps: [AgentWorkStep],
        hasFollowingAssistantText: Bool,
        isActive: Bool,
        overrides: [String: Bool]
    ) -> WorkRunResolvedState {
        let collapsible = isCollapsible(
            steps: steps,
            hasFollowingAssistantText: hasFollowingAssistantText,
            isActive: isActive
        )
        let defaultCollapsed = defaultIsCollapsed(
            steps: steps,
            hasFollowingAssistantText: hasFollowingAssistantText,
            isActive: isActive
        )
        let expanded = collapsible ? (overrides[runID] ?? !defaultCollapsed) : true
        let presentation = make(steps: steps, isActive: isActive, isExpanded: expanded)
        return WorkRunResolvedState(
            isCollapsible: collapsible,
            isExpanded: expanded,
            presentation: presentation
        )
    }

    /// Determines whether a work run warrants a collapsible header / Liquid Glass summary capsule.
    /// Single 1–2 tool batches without interleaved reasoning stay bare with zero wrapper noise.
    static func isCollapsible(
        steps: [AgentWorkStep],
        hasFollowingAssistantText: Bool,
        isActive: Bool
    ) -> Bool {
        if steps.count >= 2 { return true }
        let totalTools = steps.reduce(0) { $0 + $1.toolEntries.count }
        if totalTools >= 3 { return true }
        if !isActive && hasFollowingAssistantText && steps.count == 1 {
            let hasReasoning = !(steps[0].reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasReasoning && totalTools > 0
        }
        return false
    }

    /// Default collapse state before any explicit user tap override:
    /// - Active runs stay expanded so live thinking & Liquid Glass tool capsules stream visibly.
    /// - Settled runs with errors or no following prose stay expanded so issues & results stay visible.
    /// - Settled clean runs followed by assistant prose auto-collapse into one Liquid Glass summary capsule.
    static func defaultIsCollapsed(
        steps: [AgentWorkStep],
        hasFollowingAssistantText: Bool,
        isActive: Bool
    ) -> Bool {
        guard isCollapsible(steps: steps, hasFollowingAssistantText: hasFollowingAssistantText, isActive: isActive) else {
            return false
        }
        if isActive { return false }
        if !hasFollowingAssistantText { return false }
        if steps.contains(where: { $0.toolEntries.contains(where: \.isError) }) {
            return false
        }
        return true
    }

    static func make(
        steps: [AgentWorkStep],
        isActive: Bool,
        isExpanded: Bool
    ) -> WorkRunPresentation {
        var totalToolCount = 0
        var errorCount = 0
        var runningCount = 0
        var totalDurationMS: Int64 = 0
        var countsByTitle: [String: Int] = [:]
        var titleOrder: [String] = []
        var activeToolTitle: String?

        for step in steps {
            if let rMS = step.reasoningDurationMilliseconds, rMS > 0 {
                totalDurationMS += rMS
            }
            for entry in step.toolEntries {
                totalToolCount += 1
                if entry.isError { errorCount += 1 }
                if entry.isRunning {
                    runningCount += 1
                    activeToolTitle = ToolExecutionPresentation.displayTitle(for: entry.toolName)
                }
                if let res = entry.result, res.durationMilliseconds > 0 {
                    totalDurationMS += res.durationMilliseconds
                }
                let label = ToolExecutionPresentation.displayTitle(for: entry.toolName)
                if countsByTitle[label] == nil {
                    titleOrder.append(label)
                    countsByTitle[label] = 1
                } else {
                    countsByTitle[label, default: 0] += 1
                }
            }
        }

        let breakdownParts: [String] = titleOrder
            .sorted { (countsByTitle[$0] ?? 0) > (countsByTitle[$1] ?? 0) }
            .prefix(3)
            .map { "\($0) \(countsByTitle[$0] ?? 0)" }
        let breakdown = breakdownParts.isEmpty ? nil : breakdownParts.joined(separator: " · ")

        let title: String
        if isActive {
            if let activeToolTitle {
                title = String(localized: "Working · \(activeToolTitle)")
            } else {
                title = String(localized: "Working…")
            }
        } else if errorCount > 0 {
            if totalToolCount == 1 {
                title = String(localized: "1 action failed")
            } else {
                title = String(localized: "\(totalToolCount) actions · \(errorCount) failed")
            }
        } else if totalToolCount > 0 {
            if totalToolCount == 1 {
                title = String(localized: "Completed 1 action")
            } else {
                title = String(localized: "Completed \(totalToolCount) actions")
            }
        } else {
            title = String(localized: "Thought process")
        }

        let durationText: String?
        if !isActive && totalDurationMS > 0 {
            durationText = totalDurationMS >= 1_000
                ? ReasoningPresentation.formatDuration(totalDurationMS)
                : ToolExecutionPresentation.formatDuration(totalDurationMS)
        } else {
            durationText = nil
        }

        return WorkRunPresentation(
            title: title,
            breakdown: breakdown,
            durationText: durationText,
            totalToolCount: totalToolCount,
            errorCount: errorCount,
            runningCount: runningCount,
            isActive: isActive,
            isExpanded: isExpanded
        )
    }
}
