import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import Testing

@Suite("PolicyEngine Deterministic Hard Guardrails")
struct PolicyEngineTests {
    @Test("Allows non-catastrophic reads, writes, and shell commands autonomously while hard-denying catastrophic self-destruction")
    func deterministicGuardrailsForShellAndTools() async {
        let engine = PolicyEngine()
        let sid = SessionID()
        let cwd = "/workspaces/default"

        func eval(_ cmd: String, home: String = "/root") async -> PolicyDecision {
            await engine.evaluate(
                .shellCommand(toolName: "shell_exec", command: cmd, workingDirectory: cwd, homeDirectory: home),
                sessionID: sid,
                workspaceBinding: .shared(workspaceID: "/workspaces/default")
            )
        }

        // Allowed normal development operations across pipelines, subcommands, and git.
        #expect((await eval("ls -la | grep swift | wc -l")).isAllowed)
        #expect((await eval("git status && git diff && echo ok > out.txt")).isAllowed)
        #expect((await eval("rm -rf build/tmp && npm test")).isAllowed)
        #expect((await eval("cat ~/project/README.md", home: "/home/ubuntu")).isAllowed)
        #expect((await eval("echo ok > /dev/null")).isAllowed)

        // Hard-denied catastrophic commands, including nested in compound chains and subshells.
        let rootWipe = await eval("echo ok && rm -rf /")
        if case .deny(let risk, _, _) = rootWipe {
            #expect(risk == .critical)
        } else {
            Issue.record("Expected critical deny for 'echo ok && rm -rf /', got \(rootWipe)")
        }

        let shWrappedWipe = await eval(#"sh -c "rm -rf /*""#)
        if case .deny(let risk, _, _) = shWrappedWipe {
            #expect(risk == .critical)
        } else {
            Issue.record("Expected critical deny for wrapped rm -rf /*, got \(shWrappedWipe)")
        }

        let forkBomb = await eval(":(){ :|:& };:")
        if case .deny(let risk, _, _) = forkBomb {
            #expect(risk == .critical)
        } else {
            Issue.record("Expected critical deny for fork bomb, got \(forkBomb)")
        }

        let rawDevRedir = await eval("echo wipe > /dev/sda")
        if case .deny(let risk, _, _) = rawDevRedir {
            #expect(risk == .critical)
        } else {
            Issue.record("Expected critical deny for redirection to /dev/sda, got \(rawDevRedir)")
        }

        let ddRawDisk = await eval("dd if=/dev/zero of=/dev/nvme0n1 bs=1M")
        if case .deny(let risk, _, _) = ddRawDisk {
            #expect(risk == .critical)
        } else {
            Issue.record("Expected critical deny for dd to raw device, got \(ddRawDisk)")
        }

        let mkfsCmd = await eval("mkfs.ext4 /dev/sda1")
        if case .deny(let risk, _, _) = mkfsCmd {
            #expect(risk == .critical)
        } else {
            Issue.record("Expected critical deny for mkfs, got \(mkfsCmd)")
        }

        let chmodRoot = await eval("chmod -R 777 /")
        if case .deny(let risk, _, _) = chmodRoot {
            #expect(risk == .critical)
        } else {
            Issue.record("Expected critical deny for chmod on /, got \(chmodRoot)")
        }
    }

    @Test("Enforces isolated chat boundaries for owners, subagents, shared sessions, and container root")
    func crossSessionIsolationAndHomeExpansion() async {
        let engine = PolicyEngine()
        let ownSession = SessionID()
        let subagentSession = SessionID()
        let otherSession = SessionID()
        let ownBinding = SessionWorkspaceBinding.isolated(ownerSessionID: ownSession)
        let subagentBinding = SessionWorkspaceBinding.isolated(ownerSessionID: ownSession)
        let sharedBinding = SessionWorkspaceBinding.shared(workspaceID: "/workspaces/default")

        // Own isolated chat dir is allowed.
        let ownDecision = await engine.evaluate(
            .toolInvocation(
                toolName: "fs_write",
                riskLevel: .medium,
                summary: "write own isolated chat",
                scopeKey: "tool:fs_write",
                targetPaths: ["/var/harness/chats/\(ownSession.uuidString)/notes.md"],
                workingDirectory: "/var/harness/chats/\(ownSession.uuidString)"
            ),
            sessionID: ownSession,
            workspaceBinding: ownBinding
        )
        #expect(ownDecision.isAllowed)

        // Subagent inheriting parent's ownerSessionID is allowed to read/write parent's isolated folder.
        let subagentWrite = await engine.evaluate(
            .toolInvocation(
                toolName: "fs_write",
                riskLevel: .medium,
                summary: "subagent writes parent isolated folder",
                scopeKey: "tool:fs_write",
                targetPaths: ["/var/harness/chats/\(ownSession.uuidString)/report.md"],
                workingDirectory: "/var/harness/chats/\(ownSession.uuidString)"
            ),
            sessionID: subagentSession,
            workspaceBinding: subagentBinding
        )
        #expect(subagentWrite.isAllowed)

        // Another session's isolated chat dir is hard-denied (both read and write).
        let otherRead = await engine.evaluate(
            .toolInvocation(
                toolName: "fs_read",
                riskLevel: .low,
                summary: "read other isolated chat",
                scopeKey: "tool:fs_read",
                targetPaths: ["/var/harness/chats/\(otherSession.uuidString)/secret.txt"],
                workingDirectory: "/var/harness/chats/\(ownSession.uuidString)"
            ),
            sessionID: ownSession,
            workspaceBinding: ownBinding
        )
        #expect(!otherRead.isAllowed)

        let otherShell = await engine.evaluate(
            .shellCommand(
                toolName: "shell_exec",
                command: "rm -rf /var/harness/chats/\(otherSession.uuidString)",
                workingDirectory: "/var/harness/chats/\(ownSession.uuidString)"
            ),
            sessionID: ownSession,
            workspaceBinding: ownBinding
        )
        #expect(!otherShell.isAllowed)

        // Shared session cannot read or write ANY isolated session folder.
        let sharedReadingIsolated = await engine.evaluate(
            .toolInvocation(
                toolName: "fs_read",
                riskLevel: .low,
                summary: "shared session reads isolated dir",
                scopeKey: "tool:fs_read",
                targetPaths: ["/var/harness/chats/\(ownSession.uuidString)/notes.md"],
                workingDirectory: "/workspaces/default"
            ),
            sessionID: otherSession,
            workspaceBinding: sharedBinding
        )
        #expect(!sharedReadingIsolated.isAllowed)

        // BOTH reading and mutating `/var/harness/chats` container root are hard-denied (prevents UUID enumeration).
        let listChatsRoot = await engine.evaluate(
            .shellCommand(
                toolName: "shell_exec",
                command: "ls ..",
                workingDirectory: "/var/harness/chats/\(ownSession.uuidString)"
            ),
            sessionID: ownSession,
            workspaceBinding: ownBinding
        )
        #expect(!listChatsRoot.isAllowed)

        let mutateChatsRoot = await engine.evaluate(
            .toolInvocation(
                toolName: "fs_write",
                riskLevel: .medium,
                summary: "remove chats root",
                scopeKey: "tool:fs_write",
                targetPaths: ["/var/harness/chats"],
                workingDirectory: "/workspaces/default"
            ),
            sessionID: ownSession,
            workspaceBinding: sharedBinding
        )
        #expect(!mutateChatsRoot.isAllowed)

        // Tilde resolution respects explicit remote `homeDirectory`.
        #expect(PolicyEngine.resolveLexicalPath("~", workingDirectory: "/tmp", homeDirectory: "/home/ubuntu") == "/home/ubuntu")
        #expect(PolicyEngine.resolveLexicalPath("~/app/main.swift", workingDirectory: "/tmp", homeDirectory: "/Users/dev") == "/Users/dev/app/main.swift")
    }
}
