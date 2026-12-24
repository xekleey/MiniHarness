import Foundation
import MiniRuntimeSPI

/// Live volatile runtime snapshot injected strictly at the tail of the latest turn
/// (never written back into the static System Prompt prefix).
public struct VolatileRuntimeState: Sendable, Equatable {
    public let workingDirectory: String
    public let workspaceBinding: SessionWorkspaceBinding
    public let activePlan: SessionPlan?
    public let activeProcesses: [BackgroundProcessSummary]
    public let ephemeralNotices: [String]

    public init(
        workingDirectory: String,
        workspaceBinding: SessionWorkspaceBinding = .shared(workspaceID: nil),
        activePlan: SessionPlan? = nil,
        activeProcesses: [BackgroundProcessSummary] = [],
        ephemeralNotices: [String] = []
    ) {
        self.workingDirectory = workingDirectory
        self.workspaceBinding = workspaceBinding
        self.activePlan = activePlan
        self.activeProcesses = activeProcesses
        self.ephemeralNotices = ephemeralNotices
    }
}

/// Renders volatile runtime state into a compact deterministic tail block and attaches it
/// strictly at the end of the outgoing message list without mutating static prefix or earlier history.
public struct VolatileTailInjector: Sendable {
    public init() {}

    public func renderTailBlock(for state: VolatileRuntimeState) -> String {
        var sections: [String] = [
            "<runtime_context>",
            "working_directory: \(state.workingDirectory)",
        ]
        if case .isolated(let ownerSessionID) = state.workspaceBinding {
            let root = WorkspaceStorageLayout.isolatedChatGuestPath(for: ownerSessionID)
            sections.append("workspace_scope: isolated_session (root: \(root))")
        }

        if let plan = state.activePlan {
            sections.append("")
            sections.append(plan.renderForContextTail())
        }

        if !state.activeProcesses.isEmpty {
            sections.append("")
            sections.append("### Active Background Processes")
            let sorted = state.activeProcesses.sorted { lhs, rhs in
                if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
                return lhs.handle.id.uuidString < rhs.handle.id.uuidString
            }
            for proc in sorted {
                let statusLabel: String = switch proc.status {
                case .running:
                    "running"
                case .exited(let code, let sig):
                    if let sig { "exited(code=\(code), signal=\(sig))" } else { "exited(code=\(code))" }
                case .failed(let reason):
                    "failed(\(reason))"
                }
                sections.append(
                    "- id=`\(proc.handle.id.uuidString.lowercased())` status=\(statusLabel) cwd=`\(proc.workingDirectory)` bytes=\(proc.totalLogBytes) cmd=`\(proc.command)`"
                )
            }
        }

        let cleanNotices = state.ephemeralNotices
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanNotices.isEmpty {
            sections.append("")
            sections.append("### Runtime Notices")
            for notice in cleanNotices {
                sections.append("- \(notice)")
            }
        }

        sections.append("</runtime_context>")
        return sections.joined(separator: "\n")
    }

    /// Injects the rendered volatile tail at the very end of `messages`, never modifying earlier turns.
    public func inject(
        _ state: VolatileRuntimeState,
        into messages: [LLMMessage]
    ) -> [LLMMessage] {
        let tailText = renderTailBlock(for: state)
        var updated = messages

        // Append into the trailing `.user` message ONLY when it does not carry a cache breakpoint;
        // if it is cache-pinned (e.g. an Epoch Compaction handoff), keep it immutable and append a new trailing message.
        if let last = updated.last, last.role == .user, last.cacheControl == nil {
            var blocks = last.blocks
            blocks.append(.text(tailText))
            updated[updated.count - 1] = LLMMessage(
                role: .user,
                blocks: blocks,
                cacheControl: nil
            )
            return updated
        }

        // If the conversation ends with `.tool` results (or is empty), append as a dedicated trailing `.user`
        // runtime-context message so tool_result schema and earlier turns stay strictly intact.
        updated.append(LLMMessage(role: .user, blocks: [.text(tailText)], cacheControl: nil))
        return updated
    }
}
