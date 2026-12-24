import Foundation
import MiniRuntimeSPI
import os

/// Persistent user-configured environment variable applied globally across local execution runtimes.
struct LocalEnvironmentEntry: Codable, Sendable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var value: String
    var isEnabled: Bool
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        value: String,
        isEnabled: Bool = true,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.value = value
        self.isEnabled = isEnabled
        self.updatedAt = updatedAt
    }
}

enum LocalEnvironmentError: Error, Sendable, Equatable, LocalizedError {
    case invalidName(String)
    case blockedName(String)
    case nulByteInValue(name: String)
    case duplicateName(String)

    var errorDescription: String? {
        switch self {
        case .invalidName(let name):
            return String(localized: "Invalid environment variable name '\(name)'.")
        case .blockedName(let name):
            return String(localized: "'\(name)' is reserved by the runtime and cannot be overridden.")
        case .nulByteInValue(let name):
            return String(localized: "Value for '\(name)' contains an invalid NUL byte.")
        case .duplicateName(let name):
            return String(localized: "Environment variable '\(name)' already exists.")
        }
    }
}

/// Thread-safe JSON store and single-source-of-truth environment resolver for local execution runtimes
/// (`RuntimeMicroterm`, interactive PTYs, and local stdio MCP servers).
///
/// Uses lock-backed synchronous reads so runtime adapters can resolve process environments without async hops.
final class LocalEnvironmentStore: @unchecked Sendable {
    private struct PersistedFile: Codable {
        var schemaVersion: Int = 1
        var entries: [LocalEnvironmentEntry] = []
    }

    /// Baseline POSIX defaults shared by all local Linux kernels before runtime-specific tuning.
    static let commonDefaultEnvironment: [String: String] = [
        "HOME": "/root",
        "USER": "root",
        "TERM": "xterm-256color",
        "LANG": "C.UTF-8",
        "LC_ALL": "C.UTF-8",
    ]

    let storageURL: URL

    private let lock = OSAllocatedUnfairLock()
    private var cachedEntries: [LocalEnvironmentEntry]
    private let broadcaster: StateBroadcaster<[LocalEnvironmentEntry]>
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()

    init(storageURL: URL) {
        let resolvedURL = storageURL.standardizedFileURL
        self.storageURL = resolvedURL
        let loaded = Self.loadFromDisk(url: resolvedURL)
        self.cachedEntries = loaded
        self.broadcaster = StateBroadcaster(initialState: loaded)
    }

    static func defaultStorageURL(baseDirectory: URL) -> URL {
        baseDirectory
            .standardizedFileURL
            .appendingPathComponent("Config", isDirectory: true)
            .appendingPathComponent("container_environment.json", isDirectory: false)
    }

    var entries: [LocalEnvironmentEntry] {
        lock.withLock { cachedEntries }
    }

    var enabledCount: Int {
        lock.withLock { cachedEntries.filter(\.isEnabled).count }
    }

    /// Validated map of all currently enabled `KEY=VALUE` pairs for local Linux process injection.
    var enabledEnvironment: [String: String] {
        lock.withLock {
            var env: [String: String] = [:]
            for entry in cachedEntries where entry.isEnabled {
                guard POSIXEnvironmentValidator.isValidKey(entry.name),
                      !POSIXEnvironmentValidator.isBlockedKey(entry.name),
                      !entry.value.contains("\0") else {
                    continue
                }
                env[entry.name] = entry.value
            }
            return env
        }
    }

    /// Deterministic environment merge:
    /// `commonDefaultEnvironment < runtimeDefaults < enabledEnvironment (if included) < overrides`.
    ///
    /// Invalid, blocked, or NUL-containing entries in `overrides` are dropped.
    func resolveEnvironment(
        runtimeDefaults: [String: String],
        overrides: [String: String] = [:],
        includeUserEntries: Bool = true
    ) -> [String: String] {
        var env = Self.commonDefaultEnvironment
        for (key, value) in runtimeDefaults {
            env[key] = value
        }
        if includeUserEntries {
            for (key, value) in enabledEnvironment {
                env[key] = value
            }
        }
        for (key, value) in overrides {
            guard POSIXEnvironmentValidator.isValidKey(key),
                  !POSIXEnvironmentValidator.isBlockedKey(key),
                  !value.contains("\0") else {
                continue
            }
            env[key] = value
        }
        return env
    }

    /// Formats a resolved environment dictionary into sorted `KEY=VALUE` strings for `execve`.
    static func formatEnvp(_ environment: [String: String]) -> [String] {
        environment.keys.sorted().map { "\($0)=\(environment[$0]!)" }
    }

    /// Wraps `value` in strict POSIX single quotes (`'` -> `'\''`).
    static func shellQuote(_ value: String) -> String {
        if value.isEmpty { return "''" }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Builds an interactive login-shell launch command that preserves `resolvedPATH` after
    /// `/etc/profile` resets `PATH` for root, without mutating guest rootfs files, while still
    /// allowing user dotfiles (`~/.bash_profile`, `~/.bash_login`, `~/.profile`) to override it.
    static func loginShellCommand(
        dialect: ShellDialect,
        resolvedPATH: String?
    ) -> [String] {
        guard let resolvedPATH, !resolvedPATH.isEmpty else {
            return switch dialect {
            case .bash: ["/bin/bash", "-l"]
            case .zsh: ["/bin/zsh", "-l"]
            case .busyboxAsh, .posixSh: ["/bin/sh", "-l"]
            }
        }
        let quotedPATH = shellQuote(resolvedPATH)
        switch dialect {
        case .bash:
            return [
                "/bin/bash",
                "-c",
                "[ -f /etc/profile ] && . /etc/profile; export PATH=\(quotedPATH); "
                    + "if [ -f \"$HOME/.bash_profile\" ]; then . \"$HOME/.bash_profile\"; "
                    + "elif [ -f \"$HOME/.bash_login\" ]; then . \"$HOME/.bash_login\"; "
                    + "elif [ -f \"$HOME/.profile\" ]; then . \"$HOME/.profile\"; fi; "
                    + "exec /bin/bash -i",
            ]
        case .busyboxAsh, .posixSh, .zsh:
            let shellBin = dialect == .zsh ? "/bin/zsh" : "/bin/sh"
            return [
                shellBin,
                "-c",
                "[ -f /etc/profile ] && . /etc/profile; export PATH=\(quotedPATH); "
                    + "[ -f \"$HOME/.profile\" ] && . \"$HOME/.profile\"; "
                    + "exec \(shellBin) -i",
            ]
        }
    }

    func subscribe() -> AsyncStream<[LocalEnvironmentEntry]> {
        broadcaster.subscribe()
    }

    @discardableResult
    func upsert(
        name rawName: String,
        value: String,
        isEnabled: Bool = true,
        existingID: UUID? = nil
    ) throws -> LocalEnvironmentEntry {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try POSIXEnvironmentValidator.validate(name: name, value: value)
        } catch POSIXEnvironmentError.invalidName {
            throw LocalEnvironmentError.invalidName(name)
        } catch POSIXEnvironmentError.blockedName {
            throw LocalEnvironmentError.blockedName(name)
        } catch POSIXEnvironmentError.nulByteInValue {
            throw LocalEnvironmentError.nulByteInValue(name: name)
        }

        let (savedEntry, updatedList): (LocalEnvironmentEntry, [LocalEnvironmentEntry]) = try lock.withLock {
            var next = cachedEntries
            if next.contains(where: { $0.name == name && $0.id != existingID }) {
                throw LocalEnvironmentError.duplicateName(name)
            }

            let entry = LocalEnvironmentEntry(
                id: existingID ?? UUID(),
                name: name,
                value: value,
                isEnabled: isEnabled,
                updatedAt: Date()
            )
            if let existingID, let idx = next.firstIndex(where: { $0.id == existingID }) {
                next[idx] = entry
            } else {
                next.append(entry)
            }
            next.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            try persistLocked(next)
            cachedEntries = next
            return (entry, next)
        }

        broadcaster.send(updatedList)
        return savedEntry
    }

    func setEnabled(_ enabled: Bool, for id: UUID) throws {
        let updatedList: [LocalEnvironmentEntry]? = try lock.withLock {
            guard let idx = cachedEntries.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            guard cachedEntries[idx].isEnabled != enabled else {
                return nil
            }
            var next = cachedEntries
            next[idx].isEnabled = enabled
            next[idx].updatedAt = Date()
            try persistLocked(next)
            cachedEntries = next
            return next
        }
        if let updatedList {
            broadcaster.send(updatedList)
        }
    }

    func delete(id: UUID) throws {
        let updatedList: [LocalEnvironmentEntry]? = try lock.withLock {
            guard cachedEntries.contains(where: { $0.id == id }) else {
                return nil
            }
            var next = cachedEntries
            next.removeAll { $0.id == id }
            try persistLocked(next)
            cachedEntries = next
            return next
        }
        if let updatedList {
            broadcaster.send(updatedList)
        }
    }

    // MARK: - Persistence

    private func persistLocked(_ entries: [LocalEnvironmentEntry]) throws {
        let payload = PersistedFile(schemaVersion: 1, entries: entries)
        let data = try encoder.encode(payload)
        try AtomicFileWriter.write(data, to: storageURL, createIntermediateDirectories: true)
    }

    private static func loadFromDisk(url: URL) -> [LocalEnvironmentEntry] {
        guard let data = try? Data(contentsOf: url) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(PersistedFile.self, from: data) else {
            return []
        }
        return decoded.entries
            .filter {
                POSIXEnvironmentValidator.isValidKey($0.name)
                    && !POSIXEnvironmentValidator.isBlockedKey($0.name)
                    && !$0.value.contains("\0")
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
