import Foundation
import MiniRuntimeSPI

/// `GuestVFSDelegate` bridging non-mounted Debian 13 rootfs paths (`/tmp`, `/etc`, `/root`, `/usr`, etc.)
/// into the running Microterm Linux guest.
///
/// Metadata and mutation paths (`stat`, `mkdir`, `remove`, `rename`) execute directly via native
/// `miniharness-guestd` Linux syscalls over MHRC Control RPC; streaming reads/writes and tar
/// archives execute cleanly over GNU coreutils (`/bin/bash`).
/// Mounted paths (`/workspaces` and `/var/harness`) bypass this bridge entirely via `MountedRuntimeFileSystem`.
struct MicrotermGuestVFSBridge: GuestVFSDelegate, Sendable {
    typealias RPCCaller = @Sendable (_ method: String, _ params: [String: any Sendable]) async throws -> Data
    typealias CommandRunner = @Sendable (_ executable: String, _ arguments: [String], _ stdin: Data?) async throws -> (exitCode: Int32, stdout: Data, stderr: Data)

    private let callRPC: RPCCaller
    private let runCommand: CommandRunner

    init(callRPC: @escaping RPCCaller, runCommand: @escaping CommandRunner) {
        self.callRPC = callRPC
        self.runCommand = runCommand
    }

    func readFile(at guestPath: String) async throws -> Data {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        let q = Self.shellQuote(normalized)
        let script = """
        if [ ! -e \(q) ]; then exit 44; fi
        if [ -d \(q) ]; then exit 45; fi
        if [ ! -f \(q) ]; then exit 46; fi
        exec /bin/cat -- \(q)
        """
        let res = try await runCommand("/bin/bash", ["-c", script], nil)
        switch res.exitCode {
        case 0: return res.stdout
        case 44: throw RuntimeError.fileNotFound(path: normalized)
        case 45: throw RuntimeError.isDirectory(path: normalized)
        default:
            throw RuntimeError.ioFailure(
                operation: "readFile",
                path: normalized,
                reason: Self.stderrSummary(res.stderr, exitCode: res.exitCode)
            )
        }
    }

    func writeFile(_ data: Data, at guestPath: String, createIntermediateDirectories: Bool) async throws {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        let q = Self.shellQuote(normalized)
        let parentCmd = createIntermediateDirectories ? "mkdir -p -- \"$(dirname -- \(q))\" && " : ""
        let script = """
        if [ -d \(q) ]; then exit 45; fi
        \(parentCmd)tmp=\(q).mh-tmp.$$
        cat > "$tmp" && mv -f -- "$tmp" \(q)
        """
        let res = try await runCommand("/bin/bash", ["-c", script], data)
        if res.exitCode == 45 {
            throw RuntimeError.isDirectory(path: normalized)
        }
        guard res.exitCode == 0 else {
            throw RuntimeError.ioFailure(
                operation: "writeFile",
                path: normalized,
                reason: Self.stderrSummary(res.stderr, exitCode: res.exitCode)
            )
        }
    }

    func removeItem(at guestPath: String) async throws {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        guard normalized != "/" else {
            throw RuntimeError.pathEscapeDenied(path: normalized, reason: "Refusing to remove root '/'.")
        }
        do {
            _ = try await callRPC("vfs.remove", ["path": normalized])
            return
        } catch MicrotermTransportError.remoteError(let code, _) where code == "ERRNO" {
            // Directory may be non-empty; remove recursively via GNU rm
            let q = Self.shellQuote(normalized)
            let script = """
            if [ ! -e \(q) ] && [ ! -L \(q) ]; then exit 44; fi
            exec /bin/rm -rf -- \(q)
            """
            let res = try await runCommand("/bin/bash", ["-c", script], nil)
            if res.exitCode == 44 {
                throw RuntimeError.fileNotFound(path: normalized)
            }
            guard res.exitCode == 0 else {
                throw RuntimeError.ioFailure(
                    operation: "removeItem",
                    path: normalized,
                    reason: Self.stderrSummary(res.stderr, exitCode: res.exitCode)
                )
            }
        }
    }

    func createDirectory(at guestPath: String, withIntermediateDirectories: Bool) async throws {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        if !withIntermediateDirectories {
            _ = try await callRPC("vfs.mkdir", ["path": normalized])
            return
        }
        let q = Self.shellQuote(normalized)
        let res = try await runCommand("/bin/bash", ["-c", "exec /bin/mkdir -p -- \(q)"], nil)
        guard res.exitCode == 0 else {
            throw RuntimeError.ioFailure(
                operation: "createDirectory",
                path: normalized,
                reason: Self.stderrSummary(res.stderr, exitCode: res.exitCode)
            )
        }
    }

    func listDirectory(at guestPath: String) async throws -> [FileEntry] {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        let q = Self.shellQuote(normalized)
        let script = """
        if [ ! -e \(q) ]; then exit 44; fi
        if [ ! -d \(q) ]; then exit 47; fi
        cd -- \(q) || exit 47
        exec /usr/bin/find . -maxdepth 1 -mindepth 1 -printf '%y\\t%s\\t%T@\\t%m\\t%f\\n'
        """
        let res = try await runCommand("/bin/bash", ["-c", script], nil)
        switch res.exitCode {
        case 0: break
        case 44: throw RuntimeError.fileNotFound(path: normalized)
        case 47: throw RuntimeError.notDirectory(path: normalized)
        default:
            throw RuntimeError.ioFailure(
                operation: "listDirectory",
                path: normalized,
                reason: Self.stderrSummary(res.stderr, exitCode: res.exitCode)
            )
        }

        let text = String(decoding: res.stdout, as: UTF8.self)
        var entries: [FileEntry] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count == 5 else { continue }
            let kind: FileEntryKind
            switch parts[0] {
            case "d": kind = .directory
            case "l": kind = .symbolicLink
            case "f": kind = .regularFile
            default: kind = .other
            }
            let size = UInt64(parts[1]) ?? 0
            let mtimeSec = Double(parts[2])
            let perms = UInt16(parts[3], radix: 8) ?? 0o644
            let name = String(parts[4])
            let childPath = normalized == "/" ? "/\(name)" : "\(normalized)/\(name)"
            entries.append(
                FileEntry(
                    name: name,
                    guestPath: childPath,
                    stat: FileStat(
                        kind: kind,
                        size: size,
                        modifiedAt: mtimeSec.map { Date(timeIntervalSince1970: $0) },
                        permissions: perms
                    )
                )
            )
        }
        entries.sort { $0.name < $1.name }
        return entries
    }

    func stat(at guestPath: String) async throws -> FileStat {
        try await stat(at: guestPath, followLinks: false)
    }

    func stat(at guestPath: String, followLinks: Bool) async throws -> FileStat {
        let normalized = GuestPathResolver.normalizeLexicalAbsolutePath(guestPath)
        let data: Data
        do {
            data = try await callRPC("vfs.stat", ["path": normalized, "followLinks": followLinks ? 1 : 0])
        } catch MicrotermTransportError.remoteError(let code, _) where code == "ERRNO" {
            throw RuntimeError.fileNotFound(path: normalized)
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kindStr = obj["kind"] as? String else {
            throw RuntimeError.ioFailure(operation: "stat", path: normalized, reason: "Malformed vfs.stat response.")
        }
        let kind: FileEntryKind
        switch kindStr {
        case "dir": kind = .directory
        case "symlink": kind = .symbolicLink
        case "file": kind = .regularFile
        default: kind = .other
        }
        let size = (obj["size"] as? NSNumber)?.uint64Value ?? 0
        let mtime = (obj["mtime"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        let perms = (obj["mode"] as? NSNumber)?.uint16Value ?? 0o644
        return FileStat(kind: kind, size: size, modifiedAt: mtime, permissions: perms)
    }

    func exists(at guestPath: String) async -> Bool {
        (try? await stat(at: guestPath, followLinks: false)) != nil
    }

    func moveItem(from sourceGuestPath: String, to destinationGuestPath: String) async throws {
        let src = GuestPathResolver.normalizeLexicalAbsolutePath(sourceGuestPath)
        let dst = GuestPathResolver.normalizeLexicalAbsolutePath(destinationGuestPath)
        _ = try await callRPC("vfs.rename", ["from": src, "to": dst])
    }

    // MARK: - /root Home Backup & /tmp Cleanup Helpers (Debian GNU Coreutils)

    func exportRootHomeTar() async throws -> (tarData: Data, fileCount: Int, totalBytes: Int64, permissions: [String: UInt16]) {
        let statScript = """
        if [ ! -d /root ]; then exit 0; fi
        cd /root || exit 0
        exec /usr/bin/find . -mindepth 1 \\( -type f -o -type l \\) -printf '%s\\t%m\\t%P\\n'
        """
        let statRes = try await runCommand("/bin/bash", ["-c", statScript], nil)
        var fileCount = 0
        var totalBytes: Int64 = 0
        var permissions: [String: UInt16] = [:]
        for line in String(decoding: statRes.stdout, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            fileCount += 1
            totalBytes += Int64(parts[0]) ?? 0
            let perm = UInt16(parts[1], radix: 8) ?? 0o644
            if perm != 0o644 {
                permissions[String(parts[2])] = perm
            }
        }

        let tarRes = try await runCommand("/bin/bash", ["-c", "mkdir -p /root && exec /bin/tar -cf - -C /root ."], nil)
        guard tarRes.exitCode == 0 else {
            throw RuntimeError.ioFailure(
                operation: "backupRootHome",
                path: "/root",
                reason: Self.stderrSummary(tarRes.stderr, exitCode: tarRes.exitCode)
            )
        }
        return (tarRes.stdout, fileCount, totalBytes, permissions)
    }

    func importRootHomeTar(_ tarData: Data) async throws {
        let res = try await runCommand("/bin/bash", ["-c", "mkdir -p /root && exec /bin/tar -xf - -C /root"], tarData)
        guard res.exitCode == 0 else {
            throw RuntimeError.ioFailure(
                operation: "restoreRootHome",
                path: "/root",
                reason: Self.stderrSummary(res.stderr, exitCode: res.exitCode)
            )
        }
    }

    func clearGuestTmp() async throws -> Int64 {
        let script = """
        before=$(/usr/bin/du -sb /tmp 2>/dev/null | /usr/bin/awk '{print $1}')
        /usr/bin/find /tmp -xdev -mindepth 1 ! -type d ! -type s ! -type p -delete 2>/dev/null || true
        /usr/bin/find /tmp -xdev -mindepth 1 -depth -type d -empty -delete 2>/dev/null || true
        after=$(/usr/bin/du -sb /tmp 2>/dev/null | /usr/bin/awk '{print $1}')
        printf '%s\t%s\n' "${before:-0}" "${after:-0}"
        """
        let res = try await runCommand("/bin/bash", ["-c", script], nil)
        let text = String(decoding: res.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: "\t")
        let before = parts.first.flatMap { Int64($0) } ?? 0
        let after = parts.count > 1 ? (Int64(parts[1]) ?? 0) : 0
        return max(0, before - after)
    }

    static func shellQuote(_ value: String) -> String {
        if value.isEmpty { return "''" }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func stderrSummary(_ data: Data, exitCode: Int32) -> String {
        let msg = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? "exit code \(exitCode)" : msg
    }
}
