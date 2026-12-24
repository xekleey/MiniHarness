import Foundation

// MARK: - Built-In Subagent Roles & Tool Boundaries

/// First-class built-in subagent role identifiers.
public enum SubagentRole: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    /// Strictly read-only workspace / codebase research & investigation specialist.
    case explore
    /// Full-capability worker (file read/write/edit, shell commands, background processes, MCP).
    case general
    /// Strictly read-only architecture & implementation planning specialist.
    case plan

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .explore: return "Explore"
        case .general: return "General"
        case .plan: return "Plan"
        }
    }

    public var isReadOnly: Bool {
        switch self {
        case .explore, .plan: return true
        case .general: return false
        }
    }
}

/// Declarative tool boundary enforced at BOTH schema export time and runtime registration.
public enum SubagentToolAccess: Sendable, Equatable, Hashable {
    /// Allows strictly `.readOnly` tools, excluding recursive delegation (`subagent`) and `plan_update`.
    case readOnlyOnly
    /// Allows all registered tools (file mutations, shell, processes, MCP) except recursive `subagent` and `plan_update`.
    case allNonSubagent
}

/// Declarative specification for a subagent role: prompt, tool boundary, and step/output ceilings.
public struct SubagentProfile: Sendable, Equatable, Hashable {
    public let role: SubagentRole
    public let displayName: String
    public let summaryDescription: String
    public let systemPrompt: String
    public let toolAccess: SubagentToolAccess
    public let defaultMaxSteps: Int
    public let hardMaxSteps: Int
    public let maxOutputCharacters: Int

    public init(
        role: SubagentRole,
        displayName: String,
        summaryDescription: String,
        systemPrompt: String,
        toolAccess: SubagentToolAccess,
        defaultMaxSteps: Int,
        hardMaxSteps: Int,
        maxOutputCharacters: Int
    ) {
        let clampedHard = max(1, hardMaxSteps)
        self.role = role
        self.displayName = displayName
        self.summaryDescription = summaryDescription
        self.systemPrompt = systemPrompt
        self.toolAccess = toolAccess
        self.hardMaxSteps = clampedHard
        self.defaultMaxSteps = min(max(1, defaultMaxSteps), clampedHard)
        self.maxOutputCharacters = max(256, maxOutputCharacters)
    }
}

/// Catalog of built-in subagent profiles.
public struct SubagentProfileCatalog: Sendable, Equatable {
    private let profilesByRole: [SubagentRole: SubagentProfile]

    public init(profiles: [SubagentProfile] = SubagentProfileCatalog.defaultProfiles) {
        var map: [SubagentRole: SubagentProfile] = [:]
        for profile in profiles {
            map[profile.role] = profile
        }
        self.profilesByRole = map
    }

    public func profile(for role: SubagentRole) -> SubagentProfile {
        if let profile = profilesByRole[role] {
            return profile
        }
        return Self.defaultProfile(for: role)
    }

    public var allProfiles: [SubagentProfile] {
        SubagentRole.allCases.map { profile(for: $0) }
    }

    public static let standard = SubagentProfileCatalog()

    public static let defaultProfiles: [SubagentProfile] = SubagentRole.allCases.map {
        defaultProfile(for: $0)
    }

    public static func defaultProfile(for role: SubagentRole) -> SubagentProfile {
        switch role {
        case .explore:
            return SubagentProfile(
                role: .explore,
                displayName: "Explore",
                summaryDescription: "Fast read-only research agent for searching files, tracing code paths, inspecting logs, and answering workspace questions without modifying any files.",
                systemPrompt: """
                You are an Explore subagent inside MiniHarness operating in strictly READ-ONLY mode.
                Your mission is to investigate the workspace thoroughly using the provided read-only tools and return a concise, verified, factual report to the parent agent.
                Guidelines:
                - Cite exact file paths, symbol names, and line numbers when relevant.
                - Do NOT attempt to modify files or execute shell commands.
                - Keep your final response structured, high-signal, and directly actionable for the parent agent.
                """,
                toolAccess: .readOnlyOnly,
                defaultMaxSteps: 12,
                hardMaxSteps: 24,
                maxOutputCharacters: 8_000
            )

        case .general:
            return SubagentProfile(
                role: .general,
                displayName: "General",
                summaryDescription: "Full-capability worker agent with file read/write/edit, shell command execution, background processes, and MCP tools for self-contained implementation, refactoring, debugging, or verification tasks.",
                systemPrompt: """
                You are a General engineering subagent inside MiniHarness.
                Your mission is to complete the delegated task end-to-end inside the shared workspace using the provided tools, then return a concise verified summary to the parent agent.
                Guidelines:
                - Always read existing files before editing them.
                - Stay strictly scoped to the delegated objective; avoid unrelated edits.
                - Run relevant verification commands when making code or file changes, and report exact outcomes.
                - In your final response, list files created/modified, key decisions, verification results, and any remaining caveats.
                """,
                toolAccess: .allNonSubagent,
                defaultMaxSteps: 20,
                hardMaxSteps: 40,
                maxOutputCharacters: 12_000
            )

        case .plan:
            return SubagentProfile(
                role: .plan,
                displayName: "Plan",
                summaryDescription: "Read-only architecture and planning specialist for analyzing dependencies, evaluating trade-offs, and producing concrete step-by-step implementation plans.",
                systemPrompt: """
                You are a Plan subagent inside MiniHarness operating in strictly READ-ONLY mode.
                Your mission is to inspect the existing codebase and design a clean, concrete, zero-patch implementation plan for the parent agent.
                Guidelines:
                - Inspect actual files before making architectural claims; verify every symbol and boundary.
                - Identify key invariants, edge cases, file-by-file changes, and verification steps.
                - Do NOT modify any files or run shell commands.
                - Deliver a concise, well-structured technical plan ready for execution.
                """,
                toolAccess: .readOnlyOnly,
                defaultMaxSteps: 12,
                hardMaxSteps: 24,
                maxOutputCharacters: 12_000
            )
        }
    }
}
