import Foundation
import MiniRuntimeSPI

/// Remote `SessionFileSystem` backed by a single multiplexed `SSHSFTPClient`.
/// Routes connection startup through `SSHRuntimeAdapter.boot()` and dynamically reads the
/// probed remote `$HOME` so pre-boot FS instances never freeze stale defaults.
struct SSHSessionFileSystem: SessionFileSystem, Sendable {
    let runtimeID: RuntimeID
    let context: RuntimeSessionContext
    private let homeDirectoryProvider: @Sendable () -> String
    private let ensureBooted: @Sendable () async throws -> Void
    private let connectionManager: SSHConnectionManager

    init(
        runtimeID: RuntimeID,
        context: RuntimeSessionContext,
        homeDirectory: String,
        connectionManager: SSHConnectionManager,
        homeDirectoryProvider: (@Sendable () -> String)? = nil,
        ensureBooted: (@Sendable () async throws -> Void)? = nil
    ) {
        let fallbackHome = GuestPathResolver.normalizeLexicalAbsolutePath(homeDirectory)
        self.runtimeID = runtimeID
        self.context = context
        self.homeDirectoryProvider = homeDirectoryProvider ?? { fallbackHome }
        self.ensureBooted = ensureBooted ?? { _ = try await connectionManager.ensureConnected() }
        self.connectionManager = connectionManager
    }

    var homeDirectory: String {
        GuestPathResolver.normalizeLexicalAbsolutePath(homeDirectoryProvider())
    }

    func canonicalGuestPath(for path: String) throws -> String {
        let resolver = GuestPathResolver(mountTable: RuntimeMountTable(entries: []))
        return try resolver.normalizeGuestPath(path, in: context, homeDirectory: homeDirectory)
    }

    func resolveHostURL(for path: String) throws -> URL? {
        _ = try canonicalGuestPath(for: path)
        return nil
    }

    private func readyClient() async throws -> SSHSFTPClient {
        try await ensureBooted()
        return try await connectionManager.ensureSFTPClient()
    }

    func readFile(at path: String) async throws -> Data {
        let client = try await readyClient()
        let canonical = try canonicalGuestPath(for: path)
        return try await client.readFile(at: canonical)
    }

    func writeFile(_ data: Data, at path: String, createIntermediateDirectories: Bool) async throws {
        let client = try await readyClient()
        let canonical = try canonicalGuestPath(for: path)
        try await client.writeFile(data, at: canonical, createIntermediateDirectories: createIntermediateDirectories)
    }

    func removeItem(at path: String) async throws {
        let client = try await readyClient()
        let canonical = try canonicalGuestPath(for: path)
        try await client.removeItem(at: canonical)
    }

    func createDirectory(at path: String, withIntermediateDirectories: Bool) async throws {
        let client = try await readyClient()
        let canonical = try canonicalGuestPath(for: path)
        try await client.createDirectory(at: canonical, withIntermediateDirectories: withIntermediateDirectories)
    }

    func listDirectory(at path: String) async throws -> [FileEntry] {
        let client = try await readyClient()
        let canonical = try canonicalGuestPath(for: path)
        return try await client.listDirectory(at: canonical)
    }

    func stat(at path: String) async throws -> FileStat {
        try await stat(at: path, followLinks: false)
    }

    func stat(at path: String, followLinks: Bool) async throws -> FileStat {
        let client = try await readyClient()
        let canonical = try canonicalGuestPath(for: path)
        return try await client.stat(at: canonical, followLinks: followLinks)
    }

    func exists(at path: String) async -> Bool {
        guard let client = try? await readyClient(),
              let canonical = try? canonicalGuestPath(for: path) else {
            return false
        }
        return await client.exists(at: canonical)
    }

    func moveItem(from sourcePath: String, to destinationPath: String) async throws {
        let client = try await readyClient()
        let src = try canonicalGuestPath(for: sourcePath)
        let dst = try canonicalGuestPath(for: destinationPath)
        try await client.renameItem(from: src, to: dst)
    }
}
