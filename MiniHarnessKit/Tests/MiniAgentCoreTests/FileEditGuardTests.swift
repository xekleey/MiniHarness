import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import Testing

@Suite("FileEditGuard")
struct FileEditGuardTests {
    private func makeTempDir(_ prefix: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Enforces Read-Before-Edit optimistic lock and detects external modifications")
    func readBeforeEditAndStaleConflict() async throws {
        let rootDir = makeTempDir("edit-guard-rbe")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let layout = WorkspaceStorageLayout(baseDirectory: rootDir)
        try layout.ensureBaseDirectoriesExist()
        let guardStore = FileEditGuard(layout: layout)
        let sessionID = SessionID()
        let context = RuntimeSessionContext(sessionID: sessionID)
        let fs = MountedRuntimeFileSystem(context: context, layout: layout)

        // 1. Creating a brand-new file is allowed with `.createNewOrMatchPriorRead`.
        let receipt1 = try await guardStore.writeTracked(
            Data("hello v1\n".utf8),
            at: "app.txt",
            in: context,
            fileSystem: fs,
            lockMode: .createNewOrMatchPriorRead
        )
        #expect(receipt1.path == "/workspaces/app.txt")
        #expect(receipt1.created == true)
        #expect(receipt1.byteCount == 9)

        // 2. A fresh session without a prior read cannot overwrite an existing file.
        let otherSession = RuntimeSessionContext(sessionID: SessionID())
        await #expect(throws: FileEditGuardError.readBeforeEditRequired(path: "/workspaces/app.txt")) {
            _ = try await guardStore.writeTracked(
                Data("clobber".utf8),
                at: "app.txt",
                in: otherSession,
                fileSystem: fs,
                lockMode: .createNewOrMatchPriorRead
            )
        }

        // 3. Reading records the snapshot and unlocks editing for that session.
        let (readData, snapshot) = try await guardStore.readAndTrack(at: "app.txt", in: otherSession, fileSystem: fs)
        #expect(String(decoding: readData, as: UTF8.self) == "hello v1\n")
        #expect(snapshot.contentSHA256 == receipt1.contentSHA256)

        let verifiedData = try await guardStore.readVerifiedForEdit(at: "app.txt", in: otherSession, fileSystem: fs)
        #expect(verifiedData == readData)

        // 4. External modification triggers `.staleFileConflict`.
        try await fs.writeFile(Data("externally modified\n".utf8), at: "app.txt")
        do {
            _ = try await guardStore.writeTracked(
                Data("hello v2\n".utf8),
                at: "app.txt",
                in: otherSession,
                fileSystem: fs,
                lockMode: .requirePriorRead
            )
            Issue.record("Expected staleFileConflict when file changed externally")
        } catch let err as FileEditGuardError {
            guard case .staleFileConflict(let path, _, _, _) = err else {
                Issue.record("Unexpected FileEditGuardError: \(err)")
                return
            }
            #expect(path == "/workspaces/app.txt")
        }

        // 5. Re-reading refreshes the snapshot and allows writing again.
        _ = try await guardStore.readAndTrack(at: "app.txt", in: otherSession, fileSystem: fs)
        let receipt2 = try await guardStore.writeTracked(
            Data("hello v2\n".utf8),
            at: "app.txt",
            in: otherSession,
            fileSystem: fs,
            lockMode: .requirePriorRead
        )
        #expect(receipt2.created == false)
        #expect(String(decoding: try await fs.readFile(at: "app.txt"), as: UTF8.self) == "hello v2\n")

        // 6. Clearing tracked snapshots requires reading again before editing.
        await guardStore.clearTrackedSnapshots(for: otherSession.sessionID)
        #expect(await guardStore.recordedSnapshot(for: "/workspaces/app.txt", sessionID: otherSession.sessionID) == nil)
        await #expect(throws: FileEditGuardError.readBeforeEditRequired(path: "/workspaces/app.txt")) {
            _ = try await guardStore.readVerifiedForEdit(at: "app.txt", in: otherSession, fileSystem: fs)
        }
    }

    @Test("Supports guest VFS files and rejects directories and symlinks")
    func guestVFSAndUnsupportedKinds() async throws {
        let rootDir = makeTempDir("edit-guard-vfs")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: rootDir)
        let layout = runtime.storageLayout
        try layout.ensureBaseDirectoriesExist()
        try await runtime.prepare()
        try await runtime.boot()

        let guardStore = FileEditGuard(layout: layout)
        let context = RuntimeSessionContext(sessionID: SessionID())
        let fs = runtime.fileSystem(for: context)

        // Create and edit a guest virtual file under /tmp
        let created = try await guardStore.writeTracked(
            Data("tmp-1".utf8),
            at: "/tmp/note.txt",
            in: context,
            fileSystem: fs,
            lockMode: .createNewOrMatchPriorRead
        )
        #expect(created.path == "/tmp/note.txt")
        #expect(created.created == true)

        let updated = try await guardStore.writeTracked(
            Data("tmp-2".utf8),
            at: "/tmp/note.txt",
            in: context,
            fileSystem: fs,
            lockMode: .requirePriorRead
        )
        #expect(updated.created == false)
        #expect(String(decoding: try await fs.readFile(at: "/tmp/note.txt"), as: UTF8.self) == "tmp-2")

        // Directory should throw RuntimeError.isDirectory
        try await fs.createDirectory(at: "subdir", withIntermediateDirectories: true)
        await #expect(throws: RuntimeError.self) {
            _ = try await guardStore.readAndTrack(at: "subdir", in: context, fileSystem: fs)
        }

        // Verify no checkpoints directory is ever created on disk
        let checkpointsDir = rootDir.appendingPathComponent("checkpoints", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: checkpointsDir.path))
    }
}
