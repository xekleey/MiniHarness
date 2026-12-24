import Foundation
import Testing
@testable import MiniRuntimeSPI
import MiniRuntimeTesting

@Suite("WorkspaceStorageLayout, GuestPathResolver & AtomicFileWriter")
struct WorkspaceStorageLayoutTests {
    private func makeTempLayout() throws -> (URL, WorkspaceStorageLayout) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-spi-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let layout = WorkspaceStorageLayout(baseDirectory: root)
        try layout.ensureBaseDirectoriesExist()
        return (root, layout)
    }

    @Test("Resolves relative, cross-workspace, and absolute Linux POSIX paths uniformly")
    func resolvesUnifiedPOSIXPaths() throws {
        let (tempDir, layout) = try makeTempLayout()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let context = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: "/workspaces/proj-a")
        let resolver = GuestPathResolver(layout: layout)

        let a = try resolver.resolve("sub/file.txt", in: context)
        let b = try resolver.resolve("/workspaces/proj-a/sub/file.txt", in: context)
        #expect(a.guestPath == "/workspaces/proj-a/sub/file.txt")
        #expect(a.hostURL == b.hostURL)

        // Cross-workspace relative traversal resolves cleanly inside `/workspaces`.
        let cross = try resolver.resolve("../proj-b/README.md", in: context)
        #expect(cross.guestPath == "/workspaces/proj-b/README.md")
        #expect(cross.hostURL?.path.hasSuffix("/workspaces/proj-b/README.md") == true)

        // System paths outside static mounts route to `.guestVirtual`.
        let sys = try resolver.resolve("/etc/hosts", in: context)
        guard case .guestVirtual(let sysPath) = sys else {
            Issue.record("Expected /etc/hosts to resolve as .guestVirtual, got \(sys)")
            return
        }
        #expect(sysPath == "/etc/hosts")

        let tilde = try resolver.resolve("~/.profile", in: context)
        #expect(tilde.guestPath == "/root/.profile")
    }

    @Test("Blocks host-mount symlinks escaping the iOS mount root (existing, dangling, chained, and loops)")
    func blocksHostContainerSymlinkEscapes() throws {
        let (tempDir, layout) = try makeTempLayout()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let context = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: "/workspaces")
        let wsDir = layout.workspacesDirectory
        #expect(!FileManager.default.fileExists(atPath: layout.workspaceDirectory(named: "default").path))
        let resolver = GuestPathResolver(layout: layout)

        // Existing target outside host mount root
        try FileManager.default.createSymbolicLink(
            atPath: wsDir.appendingPathComponent("leak").path,
            withDestinationPath: "/etc"
        )
        #expect {
            _ = try resolver.resolve("leak/hosts", in: context)
        } throws: { error in
            if case RuntimeError.pathEscapeDenied = error { return true }
            return false
        }

        // Dangling symlink outside host mount root
        try FileManager.default.createSymbolicLink(
            atPath: wsDir.appendingPathComponent("dangling_out").path,
            withDestinationPath: "/tmp/miniharness-nonexistent-escape-\(UUID().uuidString)"
        )
        #expect {
            _ = try resolver.resolve("dangling_out", in: context)
        } throws: { error in
            if case RuntimeError.pathEscapeDenied = error { return true }
            return false
        }

        // Chained dangling symlink
        try FileManager.default.createSymbolicLink(
            atPath: wsDir.appendingPathComponent("b").path,
            withDestinationPath: "/etc"
        )
        try FileManager.default.createSymbolicLink(
            atPath: wsDir.appendingPathComponent("a").path,
            withDestinationPath: "b/nonexistent_pwned"
        )
        #expect {
            _ = try resolver.resolve("a", in: context)
        } throws: { error in
            if case RuntimeError.pathEscapeDenied = error { return true }
            return false
        }

        // Symlink loop
        try FileManager.default.createSymbolicLink(
            atPath: wsDir.appendingPathComponent("loopA").path,
            withDestinationPath: "loopB"
        )
        try FileManager.default.createSymbolicLink(
            atPath: wsDir.appendingPathComponent("loopB").path,
            withDestinationPath: "loopA"
        )
        #expect {
            _ = try resolver.resolve("loopA", in: context)
        } throws: { error in
            if case RuntimeError.pathEscapeDenied = error { return true }
            return false
        }
    }

    @Test("Allows internal symlinks across workspaces inside /workspaces mount and removes symlink without deleting target")
    func internalCrossWorkspaceSymlinkBehavior() async throws {
        let (tempDir, layout) = try makeTempLayout()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let context = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: "/workspaces/project")
        let fs = MountedRuntimeFileSystem(context: context, layout: layout)

        try await fs.writeFile(Data("precious".utf8), at: "/workspaces/shared/target.txt")
        let projectDir = layout.workspaceDirectory(named: "project")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: projectDir.appendingPathComponent("alias.txt").path,
            withDestinationPath: "../shared/target.txt"
        )

        let linkStat = try await fs.stat(at: "alias.txt")
        #expect(linkStat.kind == .symbolicLink)
        let readViaLink = try await fs.readFile(at: "alias.txt")
        #expect(String(decoding: readViaLink, as: UTF8.self) == "precious")

        try await fs.removeItem(at: "alias.txt")
        #expect(await fs.exists(at: "alias.txt") == false)
        #expect(await fs.exists(at: "/workspaces/shared/target.txt") == true)
    }

    @Test("AtomicFileWriter writes, replaces, and leaves no stray temp files")
    func atomicFileWriterCleanReplacement() throws {
        let (tempDir, layout) = try makeTempLayout()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let context = RuntimeSessionContext(sessionID: SessionID())
        let fs = MountedRuntimeFileSystem(context: context, layout: layout)

        let targetURL = try #require(try fs.resolveHostURL(for: "nested/config.json"))
        try AtomicFileWriter.write(Data("{\"v\":1}".utf8), to: targetURL)
        try AtomicFileWriter.write(Data("{\"v\":2}".utf8), to: targetURL)

        let readBack = try Data(contentsOf: targetURL)
        #expect(String(decoding: readBack, as: UTF8.self) == "{\"v\":2}")

        let siblings = try FileManager.default.contentsOfDirectory(atPath: targetURL.deletingLastPathComponent().path)
        #expect(siblings == ["config.json"])
    }

    @Test("Clones non-empty session attachments and offloads independently for Fork without touching workspaces")
    func clonesAuxiliaryDirectoriesForFork() throws {
        let (tempDir, layout) = try makeTempLayout()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcID = SessionID()
        let dstID = SessionID()
        try layout.ensureSessionAuxiliaryDirectoriesExist(for: srcID)
        try Data("photo-bytes".utf8).write(to: layout.attachmentsDirectory(for: srcID).appendingPathComponent("img.png"))

        let result = try layout.cloneSessionAuxiliaryDirectories(from: srcID, to: dstID)
        #expect(result.clonedAttachments == true)
        #expect(result.clonedOffloads == false)

        // Removing the source session's auxiliary directories must NOT affect the forked copy.
        layout.removeSessionAuxiliaryDirectories(for: srcID)
        let clonedFile = layout.attachmentsDirectory(for: dstID).appendingPathComponent("img.png")
        #expect(try Data(contentsOf: clonedFile) == Data("photo-bytes".utf8))
    }
}

@Suite("IncrementalUTF8Decoder")
struct IncrementalUTF8DecoderTests {
    @Test("Decodes multi-byte CJK and 4-byte emoji fed one byte at a time")
    func decodesSingleByteChunks() {
        let sample = "Hello 世界! café 🚀🇨🇳 日本語"
        let bytes = Array(sample.utf8)

        var decoder = IncrementalUTF8Decoder()
        var output = ""
        for byte in bytes {
            output.append(decoder.decode([byte]))
        }
        output.append(decoder.finish())

        #expect(output == sample)
        #expect(!decoder.hasPendingBytes)
    }

    @Test("Recovers from invalid byte sequences, overlong encodings, and truncated EOF")
    func handlesMalformedUTF8() {
        var decoder = IncrementalUTF8Decoder()

        let bytes: [UInt8] = [0xC0, 0xAF, 0x41, 0xE4, 0xB8]
        var decoded = decoder.decode(bytes)
        #expect(decoder.hasPendingBytes)
        decoded.append(decoder.finish())
        #expect(!decoder.hasPendingBytes)
        #expect(decoded == "\u{FFFD}\u{FFFD}A\u{FFFD}")
    }
}

@Suite("StateBroadcaster Multicast")
struct StateBroadcasterTests {
    @Test("Delivers initial snapshot and concurrent transitions to all subscribers")
    func multicastDelivery() async {
        let broadcaster = StateBroadcaster<RuntimeState>(initialState: .uninitialized)

        let s1 = broadcaster.subscribe()
        let s2 = broadcaster.subscribe()

        let c1 = Task<[RuntimeState], Never> {
            var collected: [RuntimeState] = []
            for await state in s1 { collected.append(state) }
            return collected
        }
        let c2 = Task<[RuntimeState], Never> {
            var collected: [RuntimeState] = []
            for await state in s2 { collected.append(state) }
            return collected
        }

        try? await Task.sleep(for: .milliseconds(20))
        #expect(broadcaster.subscriberCount == 2)

        broadcaster.send(.booting)
        broadcaster.send(.ready)
        broadcaster.send(.stopped)
        broadcaster.finish()

        let r1 = await c1.value
        let r2 = await c2.value
        let expected: [RuntimeState] = [.uninitialized, .booting, .ready, .stopped]
        #expect(r1 == expected)
        #expect(r2 == expected)
        #expect(broadcaster.subscriberCount == 0)
    }

    @Test("Concurrent send and task cancellation never deadlock and clean up subscribers")
    func concurrentSendAndCancelNoDeadlock() async {
        let broadcaster = StateBroadcaster<Int>(initialState: 0)
        let producer = Task.detached {
            for i in 1...4_000 {
                broadcaster.send(i)
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<150 {
                        let stream = broadcaster.subscribe()
                        let consumer = Task {
                            for await _ in stream {
                                if Task.isCancelled { break }
                            }
                        }
                        await Task.yield()
                        consumer.cancel()
                        await consumer.value
                    }
                }
            }
        }

        await producer.value
        #expect(broadcaster.subscriberCount == 0)
    }
}

@Suite("RuntimeContractTestSuite on InMemoryMockRuntime")
struct MockRuntimeContractTests {
    @Test("InMemoryMockRuntime satisfies all cross-backend SPI contracts")
    func verifiesMockRuntimeContracts() async throws {
        let runtime = InMemoryMockRuntime()
        try await RuntimeContractTestSuite.verifyAll(runtime: runtime)

        await runtime.reclaimMemory(urgency: .critical)
        let reclaims = await runtime.recordedMemoryReclaims()
        #expect(reclaims == [.critical])

        await runtime.shutdown()
        #expect(await runtime.currentState == .stopped)
    }

    @Test("SessionWorkspaceBinding and WorkspaceStorageLayout isolated directory lifecycle, CoW clone, and atomic promotion/rollback")
    func isolatedSessionBindingAndDirectoryLifecycle() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-isolated-spi-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let layout = WorkspaceStorageLayout(baseDirectory: baseDir)
        let ownerID = SessionID()
        let childID = SessionID()
        let forkID = SessionID()

        let parentBinding = SessionWorkspaceBinding.isolated(ownerSessionID: ownerID)
        let childBinding = SessionWorkspaceBinding.isolated(ownerSessionID: ownerID)
        let sharedBinding = SessionWorkspaceBinding.shared(workspaceID: "/workspaces/demo")

        #expect(parentBinding.isIsolated)
        #expect(parentBinding.ownsIsolatedDirectory(for: ownerID))
        #expect(!childBinding.ownsIsolatedDirectory(for: childID))
        #expect(!sharedBinding.isIsolated)
        #expect(sharedBinding.sharedWorkspaceID == "/workspaces/demo")

        // Codable round-trip
        let encoded = try JSONEncoder().encode([parentBinding, sharedBinding])
        let decoded = try JSONDecoder().decode([SessionWorkspaceBinding].self, from: encoded)
        #expect(decoded == [parentBinding, sharedBinding])

        // Parsing & display name never leak raw UUIDs
        let guestRoot = layout.isolatedChatGuestPath(for: ownerID)
        #expect(guestRoot == "/var/harness/chats/\(ownerID.uuidString)")
        let parsedRoot = WorkspaceStorageLayout.parseIsolatedChatPath(guestRoot)
        #expect(parsedRoot?.ownerSessionID == ownerID)
        #expect(parsedRoot?.relativeSubpath == nil)
        let parsedSub = WorkspaceStorageLayout.parseIsolatedChatPath("\(guestRoot)/src/app.py")
        #expect(parsedSub?.ownerSessionID == ownerID)
        #expect(parsedSub?.relativeSubpath == "src/app.py")
        #expect(WorkspaceStorageLayout.parseIsolatedChatPath("/var/harness/chats/not-a-uuid") == nil)
        #expect(WorkspaceStorageLayout.displayName(forWorkingDirectory: guestRoot) == "Session Folder")
        #expect(WorkspaceStorageLayout.displayName(forWorkingDirectory: "\(guestRoot)/src") == "Session Folder/src")

        // Create, write, and CoW clone
        let srcHostDir = try layout.ensureIsolatedChatDirectoryExists(for: ownerID)
        let srcFile = srcHostDir.appendingPathComponent("script.py")
        try Data("print('hello')".utf8).write(to: srcFile)

        let didClone = try layout.cloneIsolatedChatDirectory(from: ownerID, to: forkID)
        #expect(didClone)
        let clonedFile = layout.isolatedChatDirectory(for: forkID).appendingPathComponent("script.py")
        #expect(try String(contentsOf: clonedFile, encoding: .utf8) == "print('hello')")

        // Mutating forked file does not affect source
        try Data("print('forked')".utf8).write(to: clonedFile)
        #expect(try String(contentsOf: srcFile, encoding: .utf8) == "print('hello')")
        layout.removeIsolatedChatDirectory(for: forkID)
        #expect(!FileManager.default.fileExists(atPath: layout.isolatedChatDirectory(for: forkID).path))

        // Atomic promote + rollback + re-promote
        #expect(throws: IsolatedChatPromotionError.invalidWorkspaceName("bad/name")) {
            _ = try layout.promoteIsolatedChatDirectory(for: ownerID, toWorkspaceNamed: "bad/name")
        }
        let existingWorkspace = layout.workspaceDirectory(named: "existing")
        try FileManager.default.createDirectory(at: existingWorkspace, withIntermediateDirectories: true)
        #expect(throws: IsolatedChatPromotionError.workspaceAlreadyExists("existing")) {
            _ = try layout.promoteIsolatedChatDirectory(for: ownerID, toWorkspaceNamed: "existing")
        }

        let promoted = try layout.promoteIsolatedChatDirectory(for: ownerID, toWorkspaceNamed: "my-tool")
        #expect(promoted.folderName == "my-tool")
        #expect(promoted.guestPath == "/workspaces/my-tool")
        #expect(promoted.movedExistingDirectory)
        #expect(!FileManager.default.fileExists(atPath: srcHostDir.path))
        #expect(FileManager.default.fileExists(atPath: promoted.hostURL.appendingPathComponent("script.py").path))

        // Rollback restores original isolated directory cleanly
        layout.rollbackPromotedIsolatedChatDirectory(promoted, backTo: ownerID)
        #expect(FileManager.default.fileExists(atPath: srcFile.path))
        #expect(!FileManager.default.fileExists(atPath: promoted.hostURL.path))
    }

    @Test("RuntimeID positive allowlist routing rejects malformed ssh and unknown IDs")
    func runtimeIDPositiveAllowlistRouting() {
        #expect(RuntimeID.legacyLocalISH.isBuiltInLocal)
        #expect(RuntimeID.localMicroterm.isBuiltInLocal)
        #expect(RuntimeID.legacyLocalISH.route() == .local)
        #expect(RuntimeID.legacyLocalISH.canonicalizedForLocalMigration == .localMicroterm)
        #expect(RuntimeID.localMicroterm.route() == .local)

        let hostUUID = UUID()
        let sshID = RuntimeID.ssh(hostID: hostUUID)
        #expect(!sshID.isBuiltInLocal)
        #expect(sshID.route() == .ssh(hostUUID))

        // Malformed ssh prefix and arbitrary unknown strings MUST fail closed as `.unsupported`
        let malformedSSH = RuntimeID("ssh:not-a-valid-uuid")
        #expect(malformedSSH.route() == .unsupported(malformedSSH))

        let unknownID = RuntimeID("custom-unknown-runtime")
        #expect(unknownID.route() == .unsupported(unknownID))

        // Explicitly allowlisted test/mock local IDs route to `.local`
        let mockLocalID = RuntimeID("in-memory-mock")
        #expect(mockLocalID.route(additionalLocalIDs: [mockLocalID]) == .local)
        #expect(malformedSSH.route(additionalLocalIDs: [mockLocalID]) == .unsupported(malformedSSH))
    }
}
