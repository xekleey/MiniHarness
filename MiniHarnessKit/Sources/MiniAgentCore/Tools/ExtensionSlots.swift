import Foundation
import MiniRuntimeSPI

// MARK: - ToolPlugin Extension Slot

/// Zero-intrusion declarative plugin bundle contributing tools and optional lifecycle hooks
/// into `ToolRegistry` and `AgentHookPipeline` without modifying `MiniAgentCore`.
public protocol ToolPlugin: Sendable {
    var id: String { get }
    var displayName: String { get }
    var version: String { get }
    var tools: [any AgentTool] { get }
    var hooks: [any AgentHook] { get }

    func onRegister() async throws
    func onUnregister() async
}

public extension ToolPlugin {
    var hooks: [any AgentHook] { [] }
    func onRegister() async throws {}
    func onUnregister() async {}
}

// MARK: - SkillLoader Extension Slot

public struct SkillDescriptor: Sendable, Codable, Equatable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let description: String
    public let instructionsMarkdown: String
    public let sourceURI: String?

    public init(
        id: String,
        name: String,
        description: String,
        instructionsMarkdown: String,
        sourceURI: String? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.instructionsMarkdown = instructionsMarkdown
        self.sourceURI = sourceURI
    }
}

/// Extension slot for loading declarative skill packages (e.g., `SKILL.md` bundles)
/// without coupling `MiniAgentCore` to any specific filesystem layout or external catalog.
public protocol SkillLoader: Sendable {
    func loadSkills() async throws -> [SkillDescriptor]
    func skill(named name: String) async throws -> SkillDescriptor?
}
