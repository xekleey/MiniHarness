import Foundation
import MiniRuntimeSPI

// MARK: - ToolRegistry Errors

public enum ToolRegistryError: Error, Sendable, Equatable, LocalizedError {
    case invalidToolName(String)
    case duplicateToolName(String)
    case invalidPluginID(String)
    case duplicatePluginID(String)
    case pluginNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidToolName(let name):
            return "Invalid tool name '\(name)': must be non-empty and contain no whitespace."
        case .duplicateToolName(let name):
            return "Tool '\(name)' is already registered."
        case .invalidPluginID(let id):
            return "Invalid plugin identifier '\(id)'."
        case .duplicatePluginID(let id):
            return "Plugin '\(id)' is already registered."
        case .pluginNotFound(let id):
            return "Plugin '\(id)' is not registered."
        }
    }
}

// MARK: - ToolRegistry

/// Central registry for built-in core tools, `ToolPlugin` bundles, and `MCPTransport` adapters.
///
/// Guarantees:
/// - Rejects duplicate tool names and duplicate plugin IDs explicitly (zero silent overwrites).
/// - Exports `allDefinitions()` in deterministic sorted name order for KV-Cache prefix stability.
/// - Atomic plugin registration rolls back cleanly if any tool name collides or `onRegister()` throws.
public actor ToolRegistry {
    private struct RegisteredPlugin {
        let plugin: any ToolPlugin
        let toolNames: [String]
        let hookIDs: [String]
    }

    private var toolsByName: [String: any AgentTool] = [:]
    private var pluginsByID: [String: RegisteredPlugin] = [:]
    private var mcpToolNamesByServerID: [MCPServerID: [String]] = [:]
    private var mcpResourceMetaToolNames: [String] = []
    private let hookPipeline: AgentHookPipeline?

    public init(hookPipeline: AgentHookPipeline? = nil) {
        self.hookPipeline = hookPipeline
    }

    public func register(_ tool: any AgentTool) throws {
        let name = try Self.validateToolName(tool.definition.name)
        guard toolsByName[name] == nil else {
            throw ToolRegistryError.duplicateToolName(name)
        }
        toolsByName[name] = tool
    }

    public func register(_ tools: [any AgentTool]) throws {
        // Pre-validate entire batch before mutating state so registration is atomic.
        var batchNames = Set<String>()
        for tool in tools {
            let name = try Self.validateToolName(tool.definition.name)
            guard toolsByName[name] == nil, batchNames.insert(name).inserted else {
                throw ToolRegistryError.duplicateToolName(name)
            }
        }
        for tool in tools {
            toolsByName[tool.definition.name] = tool
        }
    }

    @discardableResult
    public func unregister(toolNamed name: String) -> Bool {
        toolsByName.removeValue(forKey: name) != nil
    }

    /// Registers a `ToolPlugin` atomically, including its tools and optional lifecycle hooks.
    public func registerPlugin(_ plugin: any ToolPlugin) async throws {
        let pluginID = plugin.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pluginID.isEmpty, pluginID == plugin.id else {
            throw ToolRegistryError.invalidPluginID(plugin.id)
        }
        guard pluginsByID[pluginID] == nil else {
            throw ToolRegistryError.duplicatePluginID(pluginID)
        }

        // Pre-validate every tool name before calling `onRegister()`.
        var batchNames = Set<String>()
        for tool in plugin.tools {
            let name = try Self.validateToolName(tool.definition.name)
            guard toolsByName[name] == nil, batchNames.insert(name).inserted else {
                throw ToolRegistryError.duplicateToolName(name)
            }
        }

        try await plugin.onRegister()

        // Re-verify after suspension point so concurrent registrations cannot silently collide.
        for tool in plugin.tools {
            guard toolsByName[tool.definition.name] == nil else {
                await plugin.onUnregister()
                throw ToolRegistryError.duplicateToolName(tool.definition.name)
            }
        }
        guard pluginsByID[pluginID] == nil else {
            await plugin.onUnregister()
            throw ToolRegistryError.duplicatePluginID(pluginID)
        }

        for tool in plugin.tools {
            toolsByName[tool.definition.name] = tool
        }

        var hookIDs: [String] = []
        if let hookPipeline {
            for hook in plugin.hooks {
                await hookPipeline.register(hook)
                hookIDs.append(hook.hookID)
            }
        }

        pluginsByID[pluginID] = RegisteredPlugin(
            plugin: plugin,
            toolNames: plugin.tools.map(\.definition.name),
            hookIDs: hookIDs
        )
    }

    public func unregisterPlugin(id: String) async throws {
        guard let registered = pluginsByID.removeValue(forKey: id) else {
            throw ToolRegistryError.pluginNotFound(id)
        }
        for name in registered.toolNames {
            toolsByName.removeValue(forKey: name)
        }
        if let hookPipeline {
            for hookID in registered.hookIDs {
                await hookPipeline.unregister(hookID: hookID)
            }
        }
        await registered.plugin.onUnregister()
    }

    /// Atomically replaces all tools owned by `serverID` (validating zero collisions against core/plugin/other-server tools first).
    @discardableResult
    public func replaceMCPTools(
        forServerID serverID: MCPServerID,
        tools: [any AgentTool]
    ) throws -> [String] {
        let existingOwned = Set(mcpToolNamesByServerID[serverID] ?? [])
        var batchNames = Set<String>()
        for tool in tools {
            let name = try Self.validateToolName(tool.definition.name)
            guard batchNames.insert(name).inserted else {
                throw ToolRegistryError.duplicateToolName(name)
            }
            if toolsByName[name] != nil && !existingOwned.contains(name) {
                throw ToolRegistryError.duplicateToolName(name)
            }
        }

        for oldName in existingOwned {
            toolsByName.removeValue(forKey: oldName)
        }
        var registeredNames: [String] = []
        registeredNames.reserveCapacity(tools.count)
        for tool in tools {
            let name = tool.definition.name
            toolsByName[name] = tool
            registeredNames.append(name)
        }
        if registeredNames.isEmpty {
            mcpToolNamesByServerID.removeValue(forKey: serverID)
        } else {
            mcpToolNamesByServerID[serverID] = registeredNames
        }
        return registeredNames
    }

    /// Unregisters all tools currently owned by `serverID`.
    public func unregisterMCPTools(forServerID serverID: MCPServerID) {
        guard let owned = mcpToolNamesByServerID.removeValue(forKey: serverID) else { return }
        for name in owned {
            toolsByName.removeValue(forKey: name)
        }
    }

    /// Atomically replaces the built-in MCP resource meta-tools (`mcp_list_resources`, `mcp_read_resource`),
    /// enabling them only when at least one resource-capable MCP server is connected.
    public func setMCPResourceMetaTools(_ tools: [any AgentTool]) throws {
        let existingOwned = Set(mcpResourceMetaToolNames)
        var batchNames = Set<String>()
        for tool in tools {
            let name = try Self.validateToolName(tool.definition.name)
            guard batchNames.insert(name).inserted else {
                throw ToolRegistryError.duplicateToolName(name)
            }
            if toolsByName[name] != nil && !existingOwned.contains(name) {
                throw ToolRegistryError.duplicateToolName(name)
            }
        }
        for oldName in existingOwned {
            toolsByName.removeValue(forKey: oldName)
        }
        var nextNames: [String] = []
        for tool in tools {
            toolsByName[tool.definition.name] = tool
            nextNames.append(tool.definition.name)
        }
        mcpResourceMetaToolNames = nextNames
    }

    public func tool(named name: String) -> (any AgentTool)? {
        toolsByName[name]
    }

    public func registeredPluginIDs() -> [String] {
        pluginsByID.keys.sorted()
    }

    /// Deterministically sorted tool definitions for KV-Cache-stable LLM request construction.
    public func allDefinitions() -> [ToolDefinition] {
        toolsByName.values
            .map(\.definition)
            .sorted { $0.name < $1.name }
    }

    /// Convenience helper registering the built-in core toolset (`fs_*`, `shell_exec`, `process_*`, `plan_update`).
    public func registerCoreTools(
        bashProvisioner: OnDemandBashProvisioner = OnDemandBashProvisioner()
    ) throws {
        try register([
            FSReadTool(),
            FSWriteTool(),
            FSEditTool(),
            FSListTool(),
            FSGrepTool(),
            ShellExecTool(bashProvisioner: bashProvisioner),
            ProcessSpawnTool(),
            ProcessPollTool(),
            ProcessKillTool(),
            PlanUpdateTool(),
        ])
    }

    /// Registers the unified `subagent` delegation tool backed by `coordinator`.
    public func registerSubagentTool(coordinator: SubagentCoordinator) throws {
        try register(SubagentTool(coordinator: coordinator))
    }

    private static func validateToolName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == raw, !raw.contains(where: \.isWhitespace) else {
            throw ToolRegistryError.invalidToolName(raw)
        }
        return raw
    }
}
