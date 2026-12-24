import Foundation
import os
import SwiftUI
import UIKit
import Testing
@testable import MiniHarness
import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import MiniTerminalUI

// MARK: - Deterministic Test Doubles (Tests Target Only)

private final class ScriptedLLMProvider: LLMProvider, @unchecked Sendable {
    let providerID = "test-scripted-llm"
    let defaultModelID = "test-model-v1"
    let contextWindowTokens = 32_000

    private let lock = NSLock()
    private var scripts: [[LLMStreamEvent]]

    init(scripts: [[LLMStreamEvent]]) {
        self.scripts = scripts
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        if request.staticPrefixFingerprint == "session-title-v1" {
            let promptText = request.messages.flatMap { message -> [String] in
                guard message.role == .user else { return [] }
                return message.blocks.compactMap { block in
                    guard case .text(let text) = block else { return nil }
                    return text
                }
            }.joined(separator: "\n")
            let generatedTitle: String = {
                if let range = promptText.range(of: "User:\n") {
                    let after = promptText[range.upperBound...]
                    let firstLine = after.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first
                        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                    if !firstLine.isEmpty {
                        return firstLine
                    }
                }
                return "Generated Title"
            }()
            return AsyncThrowingStream { continuation in
                continuation.yield(.textDelta(generatedTitle))
                continuation.yield(.finishReason(.stop))
                continuation.finish()
            }
        }
        let nextScript: [LLMStreamEvent] = lock.withLock {
            guard !scripts.isEmpty else { return [] }
            return scripts.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            for event in nextScript {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }
}

private actor TestInMemorySecretVault: SecretVault {
    private var storage: [String: String] = [:]

    func setSecret(_ value: String, forKey key: String) async throws {
        let valid = try SecretKeyValidator.validate(key)
        guard !value.isEmpty else { throw SecretVaultError.emptyValue }
        storage[valid] = value
    }

    func secret(forKey key: String) async throws -> String? {
        let valid = try SecretKeyValidator.validate(key)
        return storage[valid]
    }

    func deleteSecret(forKey key: String) async throws {
        let valid = try SecretKeyValidator.validate(key)
        storage.removeValue(forKey: valid)
    }

    func allKeys() async throws -> [String] {
        storage.keys.sorted()
    }

    func allSecretValues() async throws -> [String] {
        Array(storage.values)
    }
}

private final class SnapshotableMockRuntimeWrapper: ExecutionRuntime, SnapshotableRuntime, @unchecked Sendable {
    private let inner: InMemoryMockRuntime
    private let lock = NSLock()
    private var _resetCount: Int = 0

    var resetCount: Int { lock.withLock { _resetCount } }

    init(baseDirectory: URL) {
        self.inner = InMemoryMockRuntime(storageBaseDirectory: baseDirectory)
    }

    var descriptor: RuntimeDescriptor { inner.descriptor }
    var currentState: RuntimeState { get async { await inner.currentState } }
    func subscribeState() -> AsyncStream<RuntimeState> { inner.subscribeState() }
    func prepare() async throws { try await inner.prepare() }
    func boot() async throws { try await inner.boot() }
    func suspend() async { await inner.suspend() }
    func resume() async throws { try await inner.resume() }
    func shutdown() async { await inner.shutdown() }
    func reclaimMemory(urgency: MemoryUrgency) async { await inner.reclaimMemory(urgency: urgency) }
    func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
        try await inner.spawn(request, in: context)
    }
    func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
        inner.fileSystem(for: context)
    }
    func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
        await inner.sessionStoragePaths(for: sessionID)
    }
    func releaseSession(_ sessionID: SessionID) async { await inner.releaseSession(sessionID) }

    func resetSystemEnvironmentPreservingUserData() async throws {
        lock.withLock { _resetCount += 1 }
    }

    func currentSnapshotInfo() async -> RuntimeSnapshotInfo? {
        RuntimeSnapshotInfo(
            id: "snap-v1",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            summary: "Alpine 3.21.3 test snapshot"
        )
    }
}

// MARK: - Stage 7 Presentation Layer Tests

@Suite("Stage 7 Production iOS Presentation Layer")
struct PresentationLayerTests {

    @Test("ThrottledStreamCoalescer collapses rapid bursts while preserving final state and priority bypass")
    func coalescesBurstsAndGuaranteesFinalValue() async {
        struct Tick: Sendable, Equatable {
            let index: Int
            let critical: Bool
        }

        let upstream = AsyncStream<Tick> { continuation in
            Task {
                for i in 0..<150 {
                    continuation.yield(Tick(index: i, critical: i == 75))
                    if i == 75 {
                        try? await Task.sleep(for: .milliseconds(2))
                    }
                }
                continuation.finish()
            }
        }

        let throttled = ThrottledStreamCoalescer.coalesce(
            upstream,
            window: .milliseconds(24),
            shouldEmitImmediately: { next, _ in next.critical }
        )

        var received: [Tick] = []
        for await item in throttled {
            received.append(item)
        }

        #expect(!received.isEmpty)
        #expect(received.count < 25)
        #expect(received.first == Tick(index: 0, critical: false))
        #expect(received.contains(Tick(index: 75, critical: true)))
        #expect(received.last == Tick(index: 149, critical: false))
    }

    @Test("ResourceURLResolver classifies media/files, extracts POSIX and legacy paths, and blocks host container symlink escapes")
    func resolvesAndClassifiesHarnessResources() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-res-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let layout = WorkspaceStorageLayout(baseDirectory: tempBase)
        try layout.ensureBaseDirectoriesExist()
        let sid = SessionID()
        let workspaceDir = layout.workspaceDirectory(named: "demo")
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        let ctx = RuntimeSessionContext(sessionID: sid, workingDirectory: "/workspaces/demo")
        let resolver = ResourceURLResolver(layout: layout)

        let swiftFile = workspaceDir.appendingPathComponent("App.swift")
        let pngFile = workspaceDir.appendingPathComponent("diagram.png")
        let mp4File = workspaceDir.appendingPathComponent("demo.mp4")
        let m4aFile = workspaceDir.appendingPathComponent("clip.m4a")
        let pdfFile = workspaceDir.appendingPathComponent("spec.pdf")

        try Data("print(\"hi\")\n".utf8).write(to: swiftFile)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: pngFile)
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: mp4File)
        try Data([0x00, 0x00, 0x00, 0x10]).write(to: m4aFile)
        try Data("%PDF-1.4".utf8).write(to: pdfFile)

        let resolvedSwift = try resolver.resolve(path: "/workspaces/demo/App.swift", in: ctx)
        #expect(resolvedSwift.exists)
        #expect(resolvedSwift.kind == .codeOrText(languageHint: "swift"))

        #expect(try resolver.resolve(path: "diagram.png", in: ctx).kind == .image)
        #expect(try resolver.resolve(path: "/workspaces/demo/demo.mp4", in: ctx).kind == .video)
        #expect(try resolver.resolve(path: "clip.m4a", in: ctx).kind == .audio)
        #expect(try resolver.resolve(path: "/workspaces/demo/spec.pdf", in: ctx).kind == .document)

        // Symlink escape outside host mount root must be blocked.
        let escapeLink = workspaceDir.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: "/etc/hosts")
        #expect(throws: Error.self) {
            _ = try resolver.resolve(path: "/workspaces/demo/escape.txt", in: ctx)
        }

        // Markdown extraction deduplicates, trims trailing punctuation, and skips bare workspace folders.
        let nestedDir = workspaceDir.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

        let markdown = """
        Working in /workspaces/demo and /workspaces/demo/subdir/.
        See [output](/workspaces/demo/App.swift) and diagram /workspaces/other/diagram.png.
        Full log: `/var/harness/offloads/s1/call-1.log`, duplicate /workspaces/demo/App.swift!
        Also see /workspaces/demo/subdir and /workspaces/demo/missing.txt.
        """
        let extracted = ResourceURLResolver.extractResourcePaths(from: markdown)
        #expect(extracted == [
            "/workspaces/demo/App.swift",
            "/workspaces/other/diagram.png",
            "/var/harness/offloads/s1/call-1.log",
            "/workspaces/demo/subdir",
            "/workspaces/demo/missing.txt",
        ])

        // Resolved previewable file paths strictly exclude directories and nonexistent files.
        let previewable = resolver.extractPreviewableFilePaths(from: markdown, in: ctx)
        #expect(previewable == ["/workspaces/demo/App.swift"])
    }

    @Test("LLMProfileStore persists non-secret metadata only, syncs Redactor, and rejects missing API keys explicitly")
    func verifiesLLMProfileStoreAndConfigurableProvider() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-profiles-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let vault = TestInMemorySecretVault()
        let redactor = try Redactor()
        let jsonURL = tempBase.appendingPathComponent("llm_profiles.json")

        let store = try LLMProfileStore(storageURL: jsonURL, secretVault: vault, redactor: redactor)
        // Fresh v2 store starts clean with zero zombie default templates.
        let initialSnap = await store.snapshot()
        #expect(initialSnap.profiles.isEmpty)
        #expect(initialSnap.activeSelection == nil)

        let model = LLMModelConfig(
            id: "my-model-2026",
            displayName: "My Model",
            contextWindowTokens: 200_000,
            maxOutputTokens: 16_384,
            reasoning: ModelReasoningConfig(
                isSupported: true,
                supportedLevels: [.low, .medium, .high],
                activeLevel: .high
            )
        )
        let customProfile = LLMProviderProfile(
            displayName: "Local Gateway",
            protocolKind: .openAIChatCompletions,
            baseURLString: "https://gateway.example.com",
            apiKeySecretKey: "llm.gateway.api_key",
            models: [model]
        )
        _ = try await store.upsertProfile(customProfile, setActive: true)

        let secretValue = "sk-custom-super-secret-value-987654321"
        try await store.setAPIKey(secretValue, for: customProfile)

        // Disk JSON must contain profile + per-model metadata and ZERO secret material.
        let diskJSON = try String(contentsOf: jsonURL, encoding: .utf8)
        #expect(diskJSON.contains("gateway.example.com"))
        #expect(diskJSON.contains("my-model-2026"))
        #expect(!diskJSON.contains(secretValue))

        // Redactor must immediately scrub the stored secret.
        #expect(!redactor.redact("Authorization: \(secretValue)").contains(secretValue))

        // ConfigurableLLMProvider fails explicitly with FatalTurnError when API key is deleted.
        let provider = ConfigurableLLMProvider(secretVault: vault, redactor: redactor)
        let endpoint = try customProfile.makeEndpointConfiguration(for: "my-model-2026")
        #expect(endpoint.contextWindowTokens == 200_000)
        #expect(endpoint.reasoning == .effort(.high))
        provider.updateConfiguration(endpoint: endpoint, hasAPIKey: false)

        let dummyRequest = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: endpoint.modelID,
            systemBlocks: [],
            tools: [],
            toolCacheControl: nil,
            messages: [.user("hi")],
            staticPrefixFingerprint: "fp"
        )

        var caughtCode: String?
        do {
            for try await _ in provider.stream(dummyRequest) {}
        } catch let fatal as FatalTurnError {
            caughtCode = fatal.code
        }
        #expect(caughtCode == "llm_api_key_missing")

        // Invalid URL is explicitly rejected.
        let badProfile = LLMProviderProfile(
            displayName: "Bad",
            protocolKind: .anthropicMessages,
            baseURLString: "ftp://invalid-scheme",
            apiKeySecretKey: "llm.bad.key",
            models: [LLMModelConfig(id: "claude")]
        )
        #expect(throws: LLMProfileError.invalidBaseURL("ftp://invalid-scheme")) {
            _ = try badProfile.makeEndpointConfiguration(for: "claude")
        }
    }

    @Test("WorkspaceStore drives end-to-end prompt, plan, approval resolution, and unified FileBrowserViewModel")
    @MainActor
    func verifiesWorkspaceStoreEndToEndWorkflow() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-ws-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let vault = TestInMemorySecretVault()
        let runtime = SnapshotableMockRuntimeWrapper(baseDirectory: tempBase)
        try await runtime.boot()

        // Scripted turn:
        // Step 1: agent updates PlanStore + writes a workspace file.
        // Step 2: agent replies with final summary referencing /workspaces/default/hello.txt.
        let scriptedLLM = ScriptedLLMProvider(scripts: [
            [
                .reasoningDelta(index: 0, origin: .openAIChatCompletions, text: "Planning the workspace edit."),
                .toolCallDelta(LLMToolCallDelta(
                    index: 0,
                    callID: "call-plan",
                    toolName: "plan_update",
                    argumentsDelta: #"{"action":"set","goal":"Create greeting file","steps":[{"id":"s1","title":"Write hello.txt","status":"inProgress"}]}"#
                )),
                .toolCallDelta(LLMToolCallDelta(
                    index: 1,
                    callID: "call-write",
                    toolName: "fs_write",
                    argumentsDelta: #"{"path":"/workspaces/hello.txt","content":"Hello Stage 7!\n"}"#
                )),
                .usage(TokenUsage(inputTokens: 120, outputTokens: 45, cachedInputTokens: 60)),
                .finishReason(.toolCalls),
            ],
            [
                .textDelta("Created "),
                .textDelta("/workspaces/hello.txt successfully."),
                .usage(TokenUsage(inputTokens: 160, outputTokens: 20, cachedInputTokens: 120)),
                .finishReason(.stop),
            ],
        ])

        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: vault,
            runtime: runtime,
            overrideLLMProvider: scriptedLLM,
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

        let store = WorkspaceStore(container: container)
        await store.start()
        defer { store.stop() }

        let initialSessionID = try #require(store.selectedSessionID)
        await store.renameSession(initialSessionID, title: "Stage 7 Session")
        #expect(store.sessions.first?.title == "Stage 7 Session")

        // Send prompt — executes autonomously under deterministic guardrails (zero manual approval prompt).
        let accepted = await store.sendPrompt("Please create hello.txt")
        #expect(accepted)

        // Wait for orchestrator to finish turn and project back into activeSessionDetail.
        var completed = false
        for _ in 0..<120 {
            if let detail = store.activeSessionDetail,
               detail.phase == .idle,
               detail.projection.turnCount == 1,
               detail.timelineItems.contains(where: {
                   if case .assistantMessage(_, _, _, _, _, let text, _, _, _, _, _, _, false, _, _, _) = $0 {
                       return text.contains("hello.txt")
                   }
                   return false
               }) {
                completed = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(completed)

        let detail = try #require(store.activeSessionDetail)
        #expect(detail.activePlan?.goal == "Create greeting file")
        #expect(detail.cacheMetrics.totalSteps >= 2)

        // Verify unified FileBrowserViewModel reads and previews the created workspace file.
        let filesVM = FileBrowserViewModel(
            container: container,
            initialDirectory: detail.workingDirectory,
            sessionID: initialSessionID
        )
        await filesVM.reloadDirectory()
        #expect(filesVM.entries.contains(where: { $0.name == "hello.txt" }))
        await filesVM.openPreview(forPath: "\(detail.workingDirectory)/hello.txt")
        let preview = try #require(filesVM.selectedPreviewResource)
        #expect(preview.exists)

        // SettingsAndDiagnosticsViewModel reloads cleanly with structured rootfs reset state.
        let settingsVM = SettingsAndDiagnosticsViewModel(container: container, workspaceStore: store)
        await settingsVM.reloadAll()
        #expect(!settingsVM.didResetRootfsWhileBooted)

        await runtime.shutdown()
        await container.shutdown()
    }

    @Test("WorkspaceStore surfaces explicit errors when runtime or LLM is unavailable (zero silent fallbacks)")
    @MainActor
    func surfacesExplicitErrorsWithoutRuntimeOrLLM() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-no-rt-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let vault = TestInMemorySecretVault()
        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: vault,
            runtime: nil,
            runtimeUnavailableReason: "Local ARM64 runtime unavailable on x86_64",
            overrideLLMProvider: nil,
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

        let store = WorkspaceStore(container: container)
        await store.start()
        defer { store.stop() }

        #expect(store.globalStatus.runtimeDescriptor == nil)
        #expect(store.globalStatus.isLLMConfigured == false)

        let sent = await store.sendPrompt("hello")
        #expect(sent == false)
        #expect(store.activeErrorBanner?.contains("x86_64") == true)

        let sid = try #require(store.selectedSessionID)
        let terminalVM = InteractiveTerminalViewModel(container: container, sessionID: sid)
        #expect(terminalVM.supportsInteractivePTY == false)
        #expect(terminalVM.unavailableReason?.contains("x86_64") == true)
        await container.shutdown()
    }

    @Test("Audit regressions: monotonic coalescer ordering, shared-secret redactor parity, concurrent orchestrator dedup, and attachment deduplication")
    @MainActor
    func verifiesAuditRegressions() async throws {
        // 1. ThrottledStreamCoalescer strict monotonic ordering under rapid mixed timer + bypass ticks.
        let orderedUpstream = AsyncStream<Int> { continuation in
            Task {
                for i in 0..<200 {
                    continuation.yield(i)
                    if i % 17 == 0 {
                        try? await Task.sleep(for: .milliseconds(3))
                    }
                }
                continuation.finish()
            }
        }
        let coalesced = ThrottledStreamCoalescer.coalesce(
            orderedUpstream,
            window: .milliseconds(5),
            shouldEmitImmediately: { next, _ in next % 29 == 0 }
        )
        var lastSeen = -1
        for await value in coalesced {
            #expect(value > lastSeen)
            lastSeen = value
        }
        #expect(lastSeen == 199)

        // 1b. Concurrent yield/flush and task cancellation must never AB-BA deadlock on StatusRecordLock.
        let stressBroadcaster = StateBroadcaster<Int>(initialState: 0)
        let producer = Task.detached {
            for i in 1...4_000 {
                stressBroadcaster.send(i)
            }
        }
        for _ in 0..<250 {
            let stream = ThrottledStreamCoalescer.coalesce(
                stressBroadcaster.subscribe(),
                window: .milliseconds(2),
                shouldEmitImmediately: { next, prev in next != prev }
            )
            let consumer = Task {
                for await _ in stream {
                    if Task.isCancelled { break }
                }
            }
            await Task.yield()
            consumer.cancel()
            await consumer.value
        }
        await producer.value
        #expect(stressBroadcaster.subscriberCount == 0)

        // 2. Shared-secret Redactor parity when two Keychain keys hold the same value.
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-audit-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let vault = TestInMemorySecretVault()
        let redactor = try Redactor()
        let store = try LLMProfileStore(
            storageURL: tempBase.appendingPathComponent("profiles.json"),
            secretVault: vault,
            redactor: redactor
        )
        let sharedSecret = "custom-shared-gateway-token-999888777"
        let profileA = LLMProviderProfile(
            displayName: "Gateway A",
            protocolKind: .openAIChatCompletions,
            baseURLString: "https://a.example.com/v1",
            models: [LLMModelConfig(id: "gpt-4o")]
        )
        let profileB = LLMProviderProfile(
            displayName: "Gateway B",
            protocolKind: .openAIChatCompletions,
            baseURLString: "https://b.example.com/v1",
            models: [LLMModelConfig(id: "gpt-4o")]
        )
        _ = try await store.upsertProfile(profileA)
        _ = try await store.upsertProfile(profileB)
        try await store.setAPIKey(sharedSecret, for: profileA)
        try await store.setAPIKey(sharedSecret, for: profileB)
        try await store.deleteAPIKey(for: profileA)
        // profileB still holds sharedSecret, so diagnostic Redactor MUST still scrub it!
        #expect(!redactor.redact("token=\(sharedSecret)").contains(sharedSecret))
        try await store.deleteAPIKey(for: profileB)
        #expect(redactor.redact("token=\(sharedSecret)").contains(sharedSecret))

        // 3. Concurrent AppContainer.orchestrator(for:) deduplication + attachment collision avoidance.
        let runtime = SnapshotableMockRuntimeWrapper(baseDirectory: tempBase)
        try await runtime.boot()
        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: vault,
            runtime: runtime,
            attachFatalSignalRecorder: false
        )
        let wsStore = WorkspaceStore(container: container)
        await wsStore.start()
        defer { wsStore.stop() }

        let sid = try #require(wsStore.selectedSessionID)
        async let o1 = container.orchestrator(for: sid)
        async let o2 = container.orchestrator(for: sid)
        let (first, second) = try await (o1, o2)
        #expect(first === second)

        // Two-phase staging + commit: staging two files with identical filenames preserves both
        // under deduplicated guest paths on send, and canceling a staged item deletes its temp file cleanly.
        let srcFile = tempBase.appendingPathComponent("note.txt")
        try Data("first".utf8).write(to: srcFile)
        let staged1 = try await ComposerAttachmentStager.stageSecurityScopedFile(from: srcFile, mediaCache: container.mediaCache)
        try Data("second".utf8).write(to: srcFile)
        let staged2 = try await ComposerAttachmentStager.stageSecurityScopedFile(from: srcFile, mediaCache: container.mediaCache)
        let stagedCancelled = try await ComposerAttachmentStager.stageSecurityScopedFile(from: srcFile, mediaCache: container.mediaCache)
        ComposerAttachmentStager.cleanup(stagedCancelled)
        #expect(!FileManager.default.fileExists(atPath: stagedCancelled.tempFileURL.path))

        // Before sending, nothing is written to the session's guest attachment directory (zero orphan files!).
        let fs = container.sessionFileSystem(for: sid)
        #expect(await !fs.exists(at: container.storageLayout.attachmentGuestPath(for: sid, filename: "note.txt")))

        // Commit on send (via ScriptedLLMProvider-backed container) deduplicates both files cleanly.
        let mockLLM = ScriptedLLMProvider(scripts: [
            [.textDelta("Noted"), .usage(TokenUsage(inputTokens: 20, outputTokens: 5)), .finishReason(.stop)],
        ])
        let commitBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-commit-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: commitBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: commitBase) }
        let commitRuntime = SnapshotableMockRuntimeWrapper(baseDirectory: commitBase)
        try await commitRuntime.boot()
        let commitContainer = try AppContainer(
            baseDirectory: commitBase,
            secretVault: vault,
            runtime: commitRuntime,
            overrideLLMProvider: mockLLM,
            attachFatalSignalRecorder: false
        )
        let commitStore = WorkspaceStore(container: commitContainer)
        await commitStore.start()
        defer { commitStore.stop() }
        let commitSID = try #require(commitStore.selectedSessionID)
        let accepted = await commitStore.sendPrompt("Check both notes", stagedAttachments: [staged1, staged2])
        #expect(accepted)
        ComposerAttachmentStager.cleanupAll([staged1, staged2])

        for _ in 0..<80 {
            let eventsNow = (try? await commitContainer.sessionStore.activePathEvents(for: commitSID)) ?? []
            if eventsNow.contains(where: { if case .userTurn = $0.payload { return true } else { return false } }) {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        let committedEvents = try await commitContainer.sessionStore.activePathEvents(for: commitSID)
        let userTurn = committedEvents.compactMap { env -> UserTurnEvent? in
            if case .userTurn(let u) = env.payload { return u }
            return nil
        }.first
        let committedPaths = try #require(userTurn?.attachmentPaths)
        #expect(committedPaths.count == 2)
        #expect(committedPaths[0] != committedPaths[1])
        let commitFS = commitContainer.sessionFileSystem(for: commitSID)
        #expect(String(data: try await commitFS.readFile(at: committedPaths[0]), encoding: .utf8) == "first")
        #expect(String(data: try await commitFS.readFile(at: committedPaths[1]), encoding: .utf8) == "second")

        await commitRuntime.shutdown()
        await commitContainer.shutdown()
        await runtime.shutdown()
        await container.shutdown()
    }

    @Test("MarkdownBlockCompiler parses headings, lists, quotes, thematic breaks, fenced code blocks, and unclosed streaming fences")
    @MainActor
    func markdownBlockParserCoverage() {
        let sample = """
        # Summary

        - First item

        2. Second item

        > Important note

        ---

        ```swift
        let x = 42
        print(x)
        ```

        ```python
        def streaming_partial():
        """
        let blocks = MarkdownBlockCompiler.shared.compileSync(
            raw: sample,
            idPrefix: "test",
            baseURL: nil,
            cacheResult: false
        )

        var sawHeading = false
        var sawUnorderedList = false
        var sawOrderedList = false
        var sawBlockQuote = false
        var sawThematicBreak = false
        var codeLanguages: [String] = []
        var sawPartialPython = false

        for block in blocks {
            switch block {
            case .richText(_, _, .heading(let level)) where level == 1:
                sawHeading = true
            case .richText(_, _, .listItem(_, let marker)) where marker == "•":
                sawUnorderedList = true
            case .richText(_, _, .listItem(_, let marker)) where marker.hasSuffix("."):
                sawOrderedList = true
            case .richText(_, _, .blockQuote):
                sawBlockQuote = true
            case .thematicBreak:
                sawThematicBreak = true
            case .codeBlock(_, let language, let code, _, _):
                if let language {
                    codeLanguages.append(language)
                }
                if code.contains("def streaming_partial():") {
                    sawPartialPython = true
                }
            default:
                break
            }
        }

        #expect(sawHeading)
        #expect(sawUnorderedList)
        #expect(sawOrderedList)
        #expect(sawBlockQuote)
        #expect(sawThematicBreak)
        #expect(codeLanguages.contains("swift"))
        #expect(codeLanguages.contains("python"))
        #expect(sawPartialPython)
    }

    @Test("PlatformCoordinator broadcasts background suspension and memory reclaim to multiple local runtimes")
    func multiRuntimePlatformGovernanceBroadcast() async throws {
        let base1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-plat-multi-1-\(UUID().uuidString.lowercased())", isDirectory: true)
        let base2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-plat-multi-2-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: base1)
            try? FileManager.default.removeItem(at: base2)
        }

        let r1 = InMemoryMockRuntime(
            storageBaseDirectory: base1,
            descriptor: RuntimeDescriptor(id: "local-a", displayName: "Local A", architecture: "aarch64", osSummary: "Linux A", shellDialect: .busyboxAsh, capabilities: [])
        )
        let r2 = InMemoryMockRuntime(
            storageBaseDirectory: base2,
            descriptor: RuntimeDescriptor(id: "local-b", displayName: "Local B", architecture: "aarch64", osSummary: "Linux B", shellDialect: .bash, capabilities: [])
        )
        try await r1.boot()
        try await r2.boot()

        let redactor = try Redactor()
        let coordinator = PlatformCoordinator(
            redactor: redactor,
            diagnosticsDirectory: base1.appendingPathComponent("diag", isDirectory: true),
            attachFatalSignalRecorder: false
        )
        await coordinator.attachRuntime(r1)
        await coordinator.attachRuntime(r2)

        await coordinator.handleSceneDidEnterBackground()
        #expect(await r1.currentState == RuntimeState.suspended)
        #expect(await r2.currentState == RuntimeState.suspended)

        await coordinator.handleSceneWillEnterForeground()
        #expect(await r1.currentState == RuntimeState.ready)
        #expect(await r2.currentState == RuntimeState.ready)

        await coordinator.detachRuntime("local-b", fallbackPrimary: r1)
        await coordinator.handleSceneDidEnterBackground()
        #expect(await r1.currentState == RuntimeState.suspended)
        #expect(await r2.currentState == RuntimeState.ready)

        await r1.shutdown()
        await r2.shutdown()
    }

    @Test("LLMProfileStore supports independent per-model configs, context settings, and /models metadata discovery")
    func verifiesMultiModelManagementAndCatalogDiscovery() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-multimodel-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let vault = TestInMemorySecretVault()
        let redactor = try Redactor()
        let jsonURL = tempBase.appendingPathComponent("profiles.json")

        let store = try LLMProfileStore(storageURL: jsonURL, secretVault: vault, redactor: redactor)
        var relay = LLMProviderProfile.makeTemplate(.custom)
        relay.displayName = "Custom Endpoint"
        relay.baseURLString = "https://api.example.com/v1"
        _ = try await store.upsertProfile(relay, setActive: true)

        // Add two models under the SAME relay with completely independent context windows and reasoning configs!
        let deepSeek = LLMModelConfig(
            id: "deepseek-flash",
            contextWindowTokens: 64_000,
            maxOutputTokens: 8_192,
            reasoning: .unsupported
        )
        let claudeViaRelay = LLMModelConfig(
            id: "claude-sonnet-4",
            displayName: "Sonnet 4",
            contextWindowTokens: 200_000,
            maxOutputTokens: 16_384,
            reasoning: ModelReasoningConfig(
                isSupported: true,
                supportedLevels: [.low, .medium, .high, .xhigh],
                activeLevel: .high
            )
        )
        _ = try await store.upsertModel(deepSeek, in: relay.id, selectNow: true)
        _ = try await store.upsertModel(claudeViaRelay, in: relay.id, selectNow: false)

        // Switching active model switches context window & reasoning independently without clobbering the other model.
        let activeFirst = try #require(await store.activeModelContext())
        #expect(activeFirst.model.id == "deepseek-flash")
        #expect(activeFirst.model.contextWindowTokens == 64_000)
        #expect(!activeFirst.model.reasoning.isSupported)

        _ = try await store.selectActiveModel(profileID: relay.id, modelID: "claude-sonnet-4")
        let activeSecond = try #require(await store.activeModelContext())
        #expect(activeSecond.model.id == "claude-sonnet-4")
        #expect(activeSecond.model.contextWindowTokens == 200_000)
        #expect(activeSecond.model.reasoning.activeLevel == .high)

        // Updating active model's window (via Provider config upsert) & reasoning level mutates ONLY claude-sonnet-4.
        var editedClaude = claudeViaRelay
        editedClaude.contextWindowTokens = 400_000
        editedClaude.isCustomized = true
        _ = try await store.upsertModel(editedClaude, in: relay.id)
        _ = try await store.updateActiveModelReasoningLevel(.xhigh)
        let snapAfterUpdate = await store.snapshot()
        let updatedRelay = try #require(snapAfterUpdate.profiles.first(where: { $0.id == relay.id }))
        #expect(updatedRelay.modelConfig(for: "claude-sonnet-4")?.contextWindowTokens == 400_000)
        #expect(updatedRelay.modelConfig(for: "claude-sonnet-4")?.reasoning.activeLevel == .xhigh)
        #expect(updatedRelay.modelConfig(for: "deepseek-flash")?.contextWindowTokens == 64_000)

        // Disabling the active model hides it non-destructively (preserving 400K + xhigh) and reconciles active selection.
        _ = try await store.setModelEnabled("claude-sonnet-4", enabled: false, in: relay.id)
        let afterDisable = try #require(await store.activeModelContext())
        #expect(afterDisable.model.id == "deepseek-flash")
        let snapDisabled = await store.snapshot()
        let disabledClaude = try #require(snapDisabled.profiles.first(where: { $0.id == relay.id })?.modelConfig(for: "claude-sonnet-4"))
        #expect(disabledClaude.isEnabled == false)
        #expect(disabledClaude.contextWindowTokens == 400_000)
        #expect(disabledClaude.reasoning.activeLevel == .xhigh)

        // Re-enabling restores visibility with all custom settings intact.
        _ = try await store.setModelEnabled("claude-sonnet-4", enabled: true, in: relay.id)
        let reEnabledClaude = try #require((await store.snapshot()).profiles.first(where: { $0.id == relay.id })?.modelConfig(for: "claude-sonnet-4"))
        #expect(reEnabledClaude.isEnabled == true)
        #expect(reEnabledClaude.contextWindowTokens == 400_000)

        // Removing the model cleanly reconciles back to deepseek-flash.
        _ = try await store.selectActiveModel(profileID: relay.id, modelID: "claude-sonnet-4")
        _ = try await store.removeModel("claude-sonnet-4", from: relay.id)
        let afterRemove = try #require(await store.activeModelContext())
        #expect(afterRemove.model.id == "deepseek-flash")

        // Unified single-list merge: API-discovered models merge directly into profile.models.
        var freshRelay = LLMProviderProfile.makeTemplate(.custom)
        freshRelay.displayName = "Fresh Relay"
        freshRelay.baseURLString = "https://relay.example.com/v1"
        _ = try await store.upsertProfile(freshRelay)
        let catalog = ModelCatalogDefaults.builtInCatalog
        let mergeResult = try await store.mergeDiscoveredModels(
            [
                DiscoveredModelMetadata(id: "gpt-4o"),
                DiscoveredModelMetadata(id: "o3"),
                DiscoveredModelMetadata(id: "text-embedding-3-large"),
            ],
            for: freshRelay.id,
            catalog: catalog
        )
        #expect(mergeResult.totalDiscovered == 3)
        #expect(mergeResult.newlyAddedCount == 3)
        // Small chat catalog auto-enables chat models (`gpt-4o`, `o3`) while leaving non-chat embeddings disabled!
        #expect(mergeResult.autoEnabledCount == 2)
        let mergedFresh = try #require(mergeResult.snapshot.profiles.first(where: { $0.id == freshRelay.id }))
        #expect(mergedFresh.models.count == 3)
        #expect(mergedFresh.modelConfig(for: "gpt-4o")?.isEnabled == true)
        #expect(mergedFresh.modelConfig(for: "o3")?.isEnabled == true)
        #expect(mergedFresh.modelConfig(for: "o3")?.reasoning.isSupported == true)
        #expect(mergedFresh.modelConfig(for: "text-embedding-3-large")?.isEnabled == false)

        // Persisted ContextManagementSettings survive reload.
        _ = try await store.updateContextSettings(
            ContextManagementSettings(autoCompactionEnabled: false, compactionHighWatermarkRatio: 0.85)
        )
        let reloaded = try LLMProfileStore(storageURL: jsonURL, secretVault: vault, redactor: redactor)
        let reloadedSnap = await reloaded.snapshot()
        #expect(!reloadedSnap.contextSettings.autoCompactionEnabled)
        #expect(reloadedSnap.contextSettings.highWatermarkPercent == 85)

        // Verify /models endpoint resolution for bare host, /v1, /v1beta/openai, and /api/v3.
        #expect(
            LLMModelDiscoveryClient.modelsEndpointURL(for: URL(string: "https://api.openai.com")!).absoluteString
                == "https://api.openai.com/v1/models"
        )
        #expect(
            LLMModelDiscoveryClient.modelsEndpointURL(for: URL(string: "https://openrouter.ai/api/v1")!).absoluteString
                == "https://openrouter.ai/api/v1/models"
        )
        #expect(
            LLMModelDiscoveryClient.modelsEndpointURL(for: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")!).absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/openai/models"
        )

        // Verify /models metadata parsing preserves context_length and max_completion_tokens.
        let payload = Data("""
        {"data":[
            {"id":"anthropic/claude-sonnet-4","name":"Claude Sonnet 4","context_length":200000,"top_provider":{"max_completion_tokens":16384}},
            {"id":"deepseek-flash","context_window":131072,"max_output_tokens":8192},
            {"id":"deepseek-flash"}
        ]}
        """.utf8)
        let parsed = try LLMModelDiscoveryClient.parseDiscoveredModels(from: payload)
        #expect(parsed.count == 2)
        #expect(parsed[0].id == "anthropic/claude-sonnet-4")
        #expect(parsed[0].contextWindowTokens == 200_000)
        #expect(parsed[0].maxOutputTokens == 16_384)
        #expect(parsed[1].id == "deepseek-flash")
        #expect(parsed[1].contextWindowTokens == 131_072)
        #expect(parsed[1].maxOutputTokens == 8_192)
    }

    @Test("App String Catalog compiles both English and Simplified Chinese localizations with valid format arguments")
    func verifiesEnglishAndChineseStringCatalog() throws {
        let appBundle = Bundle.main
        #expect(appBundle.localizations.contains("en"))
        #expect(appBundle.localizations.contains("zh-Hans"))

        let enPath = try #require(appBundle.path(forResource: "en", ofType: "lproj"))
        let zhPath = try #require(appBundle.path(forResource: "zh-Hans", ofType: "lproj"))
        let enBundle = try #require(Bundle(path: enPath))
        let zhBundle = try #require(Bundle(path: zhPath))

        #expect(enBundle.localizedString(forKey: "Workspaces", value: nil, table: nil) == "Workspaces")
        #expect(zhBundle.localizedString(forKey: "Workspaces", value: nil, table: nil) == "工作区")
        #expect(zhBundle.localizedString(forKey: "Settings", value: nil, table: nil) == "设置")
        #expect(zhBundle.localizedString(forKey: "Search", value: nil, table: nil) == "搜索")
        #expect(zhBundle.localizedString(forKey: "Providers & Models", value: nil, table: nil) == "服务商与模型")
        #expect(zhBundle.localizedString(forKey: "Language", value: nil, table: nil) == "语言")
        #expect(zhBundle.localizedString(forKey: "Remote SSH", value: nil, table: nil) == "远程 SSH")
        #expect(zhBundle.localizedString(forKey: "SSH Hosts", value: nil, table: nil) == "SSH 主机")
        #expect(zhBundle.localizedString(forKey: "Remote ACP Agents", value: nil, table: nil) == "远程 ACP 代理")
        #expect(zhBundle.localizedString(forKey: "Add SSH Workspace", value: nil, table: nil) == "添加 SSH 工作区")
        #expect(zhBundle.localizedString(forKey: "Trust SSH Host Key?", value: nil, table: nil) == "信任此 SSH 主机密钥？")

        // Positional format specifiers (%2$@ / %1$lld) must format cleanly without argument-type mismatch.
        let zhDiscoveredTemplate = zhBundle.localizedString(
            forKey: "Discovered %lld models from '%@'.",
            value: nil,
            table: nil
        )
        let formattedZh = String(format: zhDiscoveredTemplate, 12, "OpenAI")
        #expect(formattedZh == "从「OpenAI」发现 12 个可用模型。")

        let zhMissingKeyTemplate = zhBundle.localizedString(
            forKey: "API key '%@' for provider '%@' is not stored in Keychain. Open Settings to configure it.",
            value: nil,
            table: nil
        )
        let formattedMissing = String(format: zhMissingKeyTemplate, "llm.openai.key", "OpenAI")
        #expect(formattedMissing.contains("OpenAI"))
        #expect(formattedMissing.contains("llm.openai.key"))
    }

    @MainActor
    @Test("PolicyEngine enforces deterministic hard guardrails without interactive approval prompts")
    func verifiesDeterministicHardGuardrailsInAppContainer() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-hard-guardrails-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: TestInMemorySecretVault(),
            runtime: nil,
            attachFatalSignalRecorder: false
        )
        let sid = SessionID()
        let allowed = await container.policyEngine.evaluate(
            .toolInvocation(
                toolName: "fs_write",
                riskLevel: .medium,
                summary: "Write app.swift",
                scopeKey: "fs_write:/workspaces/default/app.swift",
                targetPaths: ["/workspaces/default/app.swift"],
                workingDirectory: "/workspaces/default",
                homeDirectory: "/root"
            ),
            sessionID: sid,
            workspaceBinding: .shared(workspaceID: "/workspaces/default")
        )
        if case .allow = allowed {
            // Expected autonomous allow.
        } else {
            Issue.record("Expected fs_write to be allowed autonomously, got \(allowed)")
        }

        let denied = await container.policyEngine.evaluate(
            .shellCommand(
                toolName: "shell_exec",
                command: "rm -rf /",
                workingDirectory: "/workspaces/default",
                homeDirectory: "/root"
            ),
            sessionID: sid,
            workspaceBinding: .shared(workspaceID: "/workspaces/default")
        )
        if case .deny = denied {
            // Expected deterministic guardrail denial.
        } else {
            Issue.record("Expected rm -rf / to be deterministically denied, got \(denied)")
        }

        await container.shutdown()
    }

    @MainActor
    @Test("Workspaces and chats are decoupled: multiple chats share a folder, deleting a chat preserves files, and renaming updates bound chats")
    func verifiesWorkspaceDecouplingAndCrossWorkspaceAccess() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-ws-decouple-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
        try await runtime.boot()
        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: TestInMemorySecretVault(),
            runtime: runtime,
            policyConfiguration: PolicyConfiguration(),
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)
        let store = WorkspaceStore(container: container)
        await store.start()
        defer { store.stop() }

        // 0. Fresh storage starts with zero auto-created `default` workspace folder.
        #expect(store.localFolders.isEmpty)

        // 1. Create two distinct workspace folders.
        let alpha = try #require(store.createWorkspace(named: "alpha"))
        let beta = try #require(store.createWorkspace(named: "beta"))
        #expect(alpha.guestPath == "/workspaces/alpha")
        #expect(beta.guestPath == "/workspaces/beta")

        // 2. Bind two chats to the SAME workspace folder (`alpha`).
        let chat1 = try #require(await store.createNewSession(title: "Alpha Chat 1", workingDirectory: alpha.guestPath))
        let chat2 = try #require(await store.createNewSession(title: "Alpha Chat 2", workingDirectory: alpha.guestPath))
        #expect(chat1.workingDirectory == "/workspaces/alpha")
        #expect(chat2.workingDirectory == "/workspaces/alpha")

        // 3. Write from chat1 into alpha, cross-workspace into beta, and into `/tmp`.
        let fs1 = container.sessionFileSystem(for: chat1.sessionID, workingDirectory: chat1.workingDirectory)
        try await fs1.writeFile(Data("alpha-code".utf8), at: "main.swift")
        try await fs1.writeFile(Data("beta-from-alpha".utf8), at: "../beta/shared.txt")
        try await fs1.writeFile(Data("sys-tmp".utf8), at: "/tmp/note.txt")

        // chat2 immediately sees the exact same file in `alpha`, plus `beta` and `/tmp`.
        let fs2 = container.sessionFileSystem(for: chat2.sessionID, workingDirectory: chat2.workingDirectory)
        #expect(String(decoding: try await fs2.readFile(at: "main.swift"), as: UTF8.self) == "alpha-code")
        #expect(String(decoding: try await fs2.readFile(at: "/workspaces/beta/shared.txt"), as: UTF8.self) == "beta-from-alpha")
        #expect(String(decoding: try await fs2.readFile(at: "/tmp/note.txt"), as: UTF8.self) == "sys-tmp")

        // 4. Deleting chat1 MUST NOT delete the `alpha` workspace folder or its files!
        await store.deleteSession(chat1.sessionID)
        #expect(FileManager.default.fileExists(atPath: alpha.hostURL.appendingPathComponent("main.swift").path))
        #expect(String(decoding: try await fs2.readFile(at: "main.swift"), as: UTF8.self) == "alpha-code")

        // 5. Renaming workspace folder `alpha` -> `alpha-v2` updates chat2's bound workingDirectory.
        let renamed = try #require(await store.renameWorkspace(named: "alpha", to: "alpha-v2"))
        #expect(renamed.guestPath == "/workspaces/alpha-v2")
        let updatedChat2 = try #require(try await container.sessionStore.projection(for: chat2.sessionID))
        #expect(updatedChat2.workingDirectory == "/workspaces/alpha-v2")

        // 6. Deleting workspace folder `alpha-v2` safely falls bound idle chats back to `/workspaces`.
        let deletedWS = await store.deleteWorkspace(named: "alpha-v2")
        #expect(deletedWS)
        let fallenBackChat2 = try #require(try await container.sessionStore.projection(for: chat2.sessionID))
        #expect(fallenBackChat2.workingDirectory == WorkspaceStorageLayout.workspacesGuestRoot)
        #expect(fallenBackChat2.sharedWorkspaceID == nil)

        await runtime.shutdown()
        await container.shutdown()
    }

    @Test("WorkspaceSessionGroup organizes chats by folder, retains empty workspaces, preserves custom paths, and sorts active/recent first")
    @MainActor
    func verifiesWorkspaceSessionGroupingAndStandaloneFilesBrowser() async throws {
        let now = Date()
        let wsDefault = WorkspaceFolder(
            name: "default",
            guestPath: "/workspaces/default",
            hostURL: URL(fileURLWithPath: "/tmp/workspaces/default"),
            modifiedAt: now
        )
        let wsAlpha = WorkspaceFolder(
            name: "alpha",
            guestPath: "/workspaces/alpha",
            hostURL: URL(fileURLWithPath: "/tmp/workspaces/alpha"),
            modifiedAt: now
        )
        let wsEmpty = WorkspaceFolder(
            name: "empty-lab",
            guestPath: "/workspaces/empty-lab",
            hostURL: URL(fileURLWithPath: "/tmp/workspaces/empty-lab"),
            modifiedAt: now
        )

        let idleDefaultChat = SessionProjection(
            sessionID: SessionID(),
            title: "Older Default Chat",
            createdAt: now.addingTimeInterval(-300),
            updatedAt: now.addingTimeInterval(-200),
            status: .idle,
            workingDirectory: "/workspaces/default"
        )
        let nestedAlphaChat = SessionProjection(
            sessionID: SessionID(),
            title: "Running Nested Alpha Chat",
            createdAt: now.addingTimeInterval(-120),
            updatedAt: now.addingTimeInterval(-100),
            status: .running,
            workingDirectory: "/workspaces/alpha/services/api"
        )
        let customPathChat = SessionProjection(
            sessionID: SessionID(),
            title: "Custom /tmp Investigation",
            createdAt: now.addingTimeInterval(-50),
            updatedAt: now.addingTimeInterval(-10),
            status: .idle,
            workingDirectory: "/tmp/scratch-lab"
        )

        let groups = WorkspaceSessionGroup.buildGroups(
            workspaces: [wsDefault, wsAlpha, wsEmpty],
            sessions: [idleDefaultChat, nestedAlphaChat, customPathChat]
        )

        // Expected order:
        // 1. `alpha` (hasActiveExecution == true)
        // 2. `/tmp/scratch-lab` (most recently updated idle group)
        // 3. `default` (older idle group)
        // 4. `empty-lab` (empty workspace remains visible at bottom)
        #expect(groups.map(\.id) == [
            "/workspaces/alpha",
            "/tmp/scratch-lab",
            "/workspaces/default",
            "/workspaces/empty-lab",
        ])
        #expect(groups[0].hasActiveExecution == true)
        #expect(groups[0].sessions.map(\.sessionID) == [nestedAlphaChat.sessionID])
        #expect(nestedAlphaChat.nestedSubpath(under: "/workspaces/alpha") == "services/api")
        #expect(idleDefaultChat.nestedSubpath(under: "/workspaces/default") == nil)
        #expect(groups[1].isCustomPath == true)
        #expect(groups[3].sessions.isEmpty)

        // Verify unified FileBrowserViewModel can browse a workspace without any Chat sessionID.
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-standalone-files-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
        try await runtime.boot()
        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: TestInMemorySecretVault(),
            runtime: runtime,
            policyConfiguration: PolicyConfiguration(),
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

        let folder = try container.workspaceDirectoryStore.createWorkspace(named: "solo-project")
        try Data("hello standalone".utf8).write(to: folder.hostURL.appendingPathComponent("README.md"))

        let standaloneFilesVM = FileBrowserViewModel(
            container: container,
            initialDirectory: folder.guestPath,
            sessionID: nil
        )
        await standaloneFilesVM.reloadDirectory()
        #expect(standaloneFilesVM.entries.map(\.name) == ["README.md"])

        await runtime.shutdown()
        await container.shutdown()
    }

    @Test("PureChatViewModel and PureChatTimeGroup stay completely decoupled from WorkspaceStore and Linux runtimes")
    @MainActor
    func verifiesIndependentPureChatSliceWithoutRuntime() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 15, minute: 0))!

        let today = PureChatSummary(
            id: PureChatID(),
            title: "Today Chat",
            createdAt: now.addingTimeInterval(-600),
            updatedAt: now.addingTimeInterval(-60)
        )
        let yesterday = PureChatSummary(
            id: PureChatID(),
            title: "Yesterday Chat",
            createdAt: now.addingTimeInterval(-90_000),
            updatedAt: now.addingTimeInterval(-86_400)
        )
        let earlier = PureChatSummary(
            id: PureChatID(),
            title: "Older Chat",
            createdAt: now.addingTimeInterval(-4_000_000),
            updatedAt: now.addingTimeInterval(-3_500_000)
        )

        let groups = PureChatTimeGroup.buildGroups(
            chats: [earlier, yesterday, today],
            now: now,
            calendar: calendar
        )
        #expect(groups.map(\.bucket) == [.today, .yesterday, .earlier])
        #expect(groups[0].chats.map(\.id) == [today.id])
        #expect(groups[1].chats.map(\.id) == [yesterday.id])
        #expect(groups[2].chats.map(\.id) == [earlier.id])

        // Verify PureChatViewModel works cleanly with NO Linux runtime attached and zero WorkspaceStore overlap.
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-pure-chat-slice-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: TestInMemorySecretVault(),
            runtime: nil,
            runtimeUnavailableReason: "No Linux runtime in test",
            policyConfiguration: PolicyConfiguration(),
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

        let pureChatVM = PureChatViewModel(container: container)
        let workspaceStore = WorkspaceStore(container: container)
        await pureChatVM.start()
        await workspaceStore.start(autoBootRuntime: false, deferRuntimeBootUntilWorkspaceAccess: true)
        defer {
            pureChatVM.stop()
            workspaceStore.stop()
        }

        let created = try #require(await pureChatVM.createChat(title: "Isolated Pure Chat"))
        #expect(pureChatVM.chats.map(\.id) == [created.id])
        #expect(pureChatVM.activeDetail?.summary.id == created.id)
        #expect(pureChatVM.activeErrorBanner == nil)
        // WorkspaceStore remains 100% isolated from PureChatStore.
        #expect(workspaceStore.sessions.isEmpty)

        await pureChatVM.renameChat(created.id, title: "Renamed Pure Chat")
        #expect(pureChatVM.activeDetail?.summary.title == "Renamed Pure Chat")

        await pureChatVM.deleteChat(created.id)
        #expect(pureChatVM.chats.isEmpty)
        #expect(pureChatVM.activeDetail == nil)

        await container.shutdown()
    }

    @Test("ConversationTree projection attaches branch steppers onto user bubbles and multi-step tool turns, adjusts block heights, and forks Workspace sessions with independent attachments")
    @MainActor
    func verifiesTreeProjectionBlockHeightsAndWorkspaceFork() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-tree-presentation-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
        try await runtime.boot()
        let scriptedLLM = ScriptedLLMProvider(scripts: [
            [.textDelta("Initial Pure Answer"), .finishReason(.stop)],
            [.textDelta("Regenerated Pure Answer"), .finishReason(.stop)],
            [.textDelta("Edited Pure Answer"), .finishReason(.stop)],
        ])
        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: TestInMemorySecretVault(),
            runtime: runtime,
            overrideLLMProvider: scriptedLLM,
            policyConfiguration: PolicyConfiguration(),
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

        // 1. Multi-step Agent tool turn projection: intermediate empty-text assistantTurn(toolCalls)
        // must propagate its attempt siblingInfo onto the final visible assistant reply!
        let project = try container.workspaceDirectoryStore.createWorkspace(named: "tree-lab")
        let session = try await container.createSession(title: "Agent Tree UI", workingDirectory: project.guestPath)
        let sid = session.sessionID

        try container.storageLayout.ensureSessionAuxiliaryDirectoriesExist(for: sid)
        let srcAttachmentURL = container.storageLayout.attachmentsDirectory(for: sid).appendingPathComponent("diagram.png")
        try Data("png-bytes".utf8).write(to: srcAttachmentURL)
        let srcAttachmentGuest = container.storageLayout.attachmentGuestPath(for: sid, filename: "diagram.png")

        let (u1, _) = try await container.sessionStore.append(
            .userTurn(UserTurnEvent(text: "Analyze diagram", attachmentPaths: [srcAttachmentGuest])),
            to: sid
        )
        let call = ToolCallRecord(callID: "call-1", toolName: "fs_read", argumentsJSON: #"{"path":"README.md"}"#)
        _ = try await container.sessionStore.append(
            .assistantTurn(AssistantTurnEvent(text: "", toolCalls: [call], modelID: "m1", finishReason: .toolCalls)),
            to: sid
        )
        _ = try await container.sessionStore.append(.toolCallBatch(ToolCallBatchEvent(calls: [call])), to: sid)
        _ = try await container.sessionStore.append(.toolResultBatch(ToolResultBatchEvent(results: [
            ToolResultRecord(callID: "call-1", toolName: "fs_read", output: "readme", isError: false),
        ])), to: sid)
        let (a1Final, _) = try await container.sessionStore.append(
            .assistantTurn(AssistantTurnEvent(text: "Attempt 1 final answer", modelID: "m1", finishReason: .stop)),
            to: sid
        )
        // Regenerate under u1 -> Attempt 2
        let (a2Direct, _) = try await container.sessionStore.append(
            .assistantTurn(AssistantTurnEvent(text: "Attempt 2 direct answer", modelID: "m1", finishReason: .stop)),
            to: sid,
            parentID: .explicit(u1.id)
        )

        // Switch back to Attempt 1 (via a1Final) and project!
        let (_, treeAttempt1) = try await container.sessionStore.switchBranch(to: a1Final.id, in: sid)
        let itemsAttempt1 = SessionTimelineProjector.buildPersistedConversationItems(tree: treeAttempt1)
        let visibleAssistants = itemsAttempt1.compactMap { item -> (String, BranchSiblingInfo?)? in
            if case .assistantMessage(_, _, _, _, _, let text, _, _, _, _, _, _, false, _, let branch, _) = item, !text.isEmpty {
                return (text, branch)
            }
            return nil
        }
        #expect(visibleAssistants.count == 1)
        #expect(visibleAssistants[0].0 == "Attempt 1 final answer")
        #expect(visibleAssistants[0].1?.displayIndex == 1)
        #expect(visibleAssistants[0].1?.totalCount == 2)
        #expect(visibleAssistants[0].1?.nextSiblingID == a2Direct.id)

        // 2. ChatBlockHeightCalculator accounts for branch stepper height cleanly.
        let sampleBranch = try #require(visibleAssistants[0].1)
        let plainUserBlock = ChatDisplayBlock(
            id: "u-plain",
            messageID: "u1",
            topSpacing: 0,
            kind: .userBubble(nodeID: u1.id, text: "Hello", attachments: [], branchInfo: nil, isUnansweredLeaf: false, isInteractive: true, supportsBranching: true)
        )
        let branchedUserBlock = ChatDisplayBlock(
            id: "u-branch",
            messageID: "u1",
            topSpacing: 0,
            kind: .userBubble(nodeID: u1.id, text: "Hello", attachments: [], branchInfo: sampleBranch, isUnansweredLeaf: false, isInteractive: true, supportsBranching: true)
        )
        let plainH = ChatBlockHeightCalculator.height(for: plainUserBlock, contentWidth: 340)
        let branchedH = ChatBlockHeightCalculator.height(for: branchedUserBlock, contentWidth: 340)
        #expect(branchedH == plainH + ChatBlockMetrics.branchStepperTopSpacing + ChatBlockMetrics.branchStepperHeight)

        // 3. AppContainer.forkSession shares the same workspace directory, clones attachments via APFS CoW,
        // and deleting the source session never breaks the forked session's attachment file.
        let forked = try await container.forkSession(from: sid, throughEventID: a1Final.id)
        #expect(forked.workingDirectory == project.guestPath)
        let forkedEvents = try await container.sessionStore.activePathEvents(for: forked.sessionID)
        let forkedAttachmentURL = container.storageLayout.attachmentsDirectory(for: forked.sessionID).appendingPathComponent("diagram.png")
        #expect(FileManager.default.fileExists(atPath: forkedAttachmentURL.path))
        if case .userTurn(let forkedUser) = forkedEvents.first?.payload {
            #expect(forkedUser.attachmentPaths == [container.storageLayout.attachmentGuestPath(for: forked.sessionID, filename: "diagram.png")])
        } else {
            Issue.record("Expected forked userTurn at index 0")
        }
        try await container.deleteSession(sid)
        #expect(FileManager.default.fileExists(atPath: forkedAttachmentURL.path))
        #expect(FileManager.default.fileExists(atPath: project.hostURL.path))

        // 4. End-to-end PureChatViewModel edit, regenerate, switchBranch, and fork.
        let pureVM = PureChatViewModel(container: container)
        await pureVM.start()
        defer { pureVM.stop() }
        let chatID = pureVM.beginDraftChat()
        #expect(await pureVM.sendPrompt("First prompt"))
        for _ in 0..<80 {
            if pureVM.activeDetail?.phase == .idle, pureVM.activeDetail?.messages.count == 2 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let uMsg = try #require(pureVM.activeDetail?.messages.first)
        let aMsg = try #require(pureVM.activeDetail?.messages.last)

        #expect(await pureVM.regenerateMessage(fromMessageID: aMsg.id))
        for _ in 0..<80 {
            if pureVM.activeDetail?.phase == .idle,
               pureVM.activeDetail?.messages.last?.text == "Regenerated Pure Answer" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(pureVM.activeDetail?.messages.last?.text == "Regenerated Pure Answer")

        #expect(await pureVM.editMessage(targetMessageID: uMsg.id, newText: "First prompt edited"))
        for _ in 0..<80 {
            if pureVM.activeDetail?.phase == .idle,
               pureVM.activeDetail?.messages.last?.text == "Edited Pure Answer" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(pureVM.activeDetail?.messages.first?.text == "First prompt edited")

        await pureVM.switchBranch(to: uMsg.id)
        #expect(pureVM.activeDetail?.messages.last?.text == "Regenerated Pure Answer")

        let forkedPureID = try #require(await pureVM.forkMessage(throughMessageID: uMsg.id))
        #expect(forkedPureID != chatID)
        let forkedPureMsgs = try await container.pureChatStore.activePathMessages(for: forkedPureID)
        #expect(forkedPureMsgs.map(\.text) == ["First prompt"])

        await runtime.shutdown()
        await container.shutdown()
    }

    @MainActor
    @Test("UIKit RootTabBarController hosts all 4 native tabs and transitions tab bar synchronously via hidesBottomBarWhenPushed")
    func verifiesUIKitRootTabBarShellTransitions() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-uikit-root-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: TestInMemorySecretVault(),
            runtime: runtime,
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)
        let pureChat = try await container.createPureChat(title: "UIKit Pure Chat")
        let workspaceSession = try await container.createSession(title: "UIKit Workspace Chat")

        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let window = scene.windows.first else {
            Issue.record("No active window in simulator test host")
            return
        }
        let originalRoot = window.rootViewController
        defer { window.rootViewController = originalRoot }

        // Mount pure UIKit RootTabBarController directly as UIWindow.rootViewController (production architecture)
        let tbc = RootTabBarController(container: container, autoBootstrapOnAppear: false)
        window.rootViewController = tbc
        window.makeKeyAndVisible()
        defer { tbc.stop() }
        try await Task.sleep(for: .milliseconds(400))

        #expect(tbc.tabs.count == 4)
        #expect(tbc.tabs.last is UISearchTab)
        #expect(tbc.tabBar.isHidden == false)
        #expect(tbc.isTabBarHidden == false)

        // 1. Chats tab: push PureChatDetailViewController -> hidesBottomBarWhenPushed = true + pre-populated nav bar at t=0ms
        let chatsNav = try #require(tbc.tabs[0].viewController as? UINavigationController)
        tbc.openPureChat(pureChat.id)
        let pureDetailVC = try #require(chatsNav.topViewController as? PureChatDetailViewController)
        #expect(pureDetailVC.chatID == pureChat.id)
        #expect(pureDetailVC.navigationItem.titleView != nil)
        #expect(pureDetailVC.navigationItem.rightBarButtonItems?.count == 1)
        try await Task.sleep(for: .milliseconds(600))

        #expect(chatsNav.viewControllers.count == 2)
        #expect(chatsNav.topViewController?.hidesBottomBarWhenPushed == true)
        #expect(tbc.tabBar.isHidden == true)

        // 2. Switch to Settings tab while Chats detail is open -> UIKit automatically shows tab bar
        tbc.openSettings(subpage: .providers)
        try await Task.sleep(for: .milliseconds(300))
        #expect(tbc.selectedTab === tbc.tabs[2])
        #expect(tbc.coordinator.settingsNavPath == [.providers])
        #expect(tbc.tabBar.isHidden == false)

        // 3. Switch back to Chats tab -> UIKit automatically re-hides tab bar
        tbc.selectAppTab(.pureChats)
        try await Task.sleep(for: .milliseconds(300))
        #expect(tbc.tabBar.isHidden == true)

        // 4. Pop Chats detail -> UIKit restores tab bar IMMEDIATELY during pop (+80ms) with fade-in on iOS 26+
        chatsNav.popViewController(animated: true)
        try await Task.sleep(for: .milliseconds(80))
        #expect(tbc.tabBar.isHidden == false)
        if #available(iOS 26.0, *) {
            #expect(tbc.tabBar.layer.animationKeys()?.contains("opacity") == true)
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(chatsNav.viewControllers.count == 1)
        #expect(tbc.tabBar.isHidden == false)
        #expect(tbc.tabBar.alpha == 1.0)

        // 5. Workspaces tab: open workspace session -> pre-populated nav bar + hidesBottomBarWhenPushed & fade-in pop
        let workNav = try #require(tbc.tabs[1].viewController as? UINavigationController)
        tbc.openWorkspaceSession(workspaceSession.sessionID)
        let workspaceDetailVC = try #require(workNav.topViewController as? WorkspaceDetailViewController)
        #expect(workspaceDetailVC.sessionID == workspaceSession.sessionID)
        #expect(workspaceDetailVC.navigationItem.titleView != nil)
        #expect(workspaceDetailVC.navigationItem.rightBarButtonItems?.count == 1)
        try await Task.sleep(for: .milliseconds(600))

        #expect(workNav.viewControllers.count == 2)
        #expect(workNav.topViewController?.hidesBottomBarWhenPushed == true)
        #expect(tbc.tabBar.isHidden == true)

        workNav.popViewController(animated: true)
        try await Task.sleep(for: .milliseconds(80))
        #expect(tbc.tabBar.isHidden == false)
        if #available(iOS 26.0, *) {
            #expect(tbc.tabBar.layer.animationKeys()?.contains("opacity") == true)
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(workNav.viewControllers.count == 1)
        #expect(tbc.tabBar.isHidden == false)
        #expect(tbc.tabBar.alpha == 1.0)

        // 6. Draft Pure Chat discarded automatically when popped back to root
        tbc.createAndOpenPureChat()
        #expect(tbc.coordinator.pureChatViewModel.draftChat != nil)
        try await Task.sleep(for: .milliseconds(500))
        chatsNav.popViewController(animated: false)
        try await Task.sleep(for: .milliseconds(200))
        #expect(tbc.coordinator.pureChatViewModel.draftChat == nil)

        // 7. Search tab: verify UISearchTab + UISearchController wiring
        tbc.selectAppTab(.search)
        try await Task.sleep(for: .milliseconds(400))
        let searchNav = try #require(tbc.tabs[3].viewController as? UINavigationController)
        #expect(searchNav.topViewController?.navigationItem.searchController != nil)

        await container.shutdown()
    }

    @MainActor
    @Test("Lazy draft creation defers persistence until first message across Pure Chat and Workspaces")
    func verifiesLazyDraftCreationAcrossPureChatAndWorkspaces() async throws {
        // 1. Unconfigured LLM must NOT materialize drafts on failed send or discard.
        do {
            let tempBase = FileManager.default.temporaryDirectory
                .appendingPathComponent("miniharness-draft-unconfigured-\(UUID().uuidString.lowercased())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempBase) }

            let runtime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
            try await runtime.boot()
            let container = try AppContainer(
                baseDirectory: tempBase,
                secretVault: TestInMemorySecretVault(),
                runtime: runtime,
                overrideLLMProvider: nil,
                policyConfiguration: PolicyConfiguration(),
                attachFatalSignalRecorder: false
            )
            await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

            let pureChatVM = PureChatViewModel(container: container)
            let store = WorkspaceStore(container: container)
            await pureChatVM.start()
            await store.start(autoBootRuntime: false, deferRuntimeBootUntilWorkspaceAccess: true)
            defer {
                pureChatVM.stop()
                store.stop()
            }

            // Pure Chat draft: begin -> failed send (no LLM) -> discard => zero DB rows.
            let pureDraftID = pureChatVM.beginDraftChat()
            #expect(pureChatVM.isDraftChat(pureDraftID))
            #expect(pureChatVM.chats.isEmpty)
            #expect(try await container.pureChatStore.listChats().isEmpty)
            #expect(pureChatVM.activeDetail?.summary.id == pureDraftID)

            let pureAccepted = await pureChatVM.sendPrompt("Hello without key")
            #expect(!pureAccepted)
            #expect(pureChatVM.isDraftChat(pureDraftID))
            #expect(try await container.pureChatStore.listChats().isEmpty)

            pureChatVM.discardDraftChat()
            #expect(pureChatVM.draftChat == nil)
            #expect(pureChatVM.selectedChatID == nil)
            #expect(pureChatVM.activeDetail == nil)

            // Work draft: begin -> discard => zero DB rows & workspace folder preserved.
            let project = try #require(store.createWorkspace(named: "draft-work-lab"))
            let workDraftID = await store.beginDraftSession(workingDirectory: project.guestPath)
            #expect(store.isDraftSession(workDraftID))
            #expect(store.activeSessionDetail?.workingDirectory == project.guestPath)
            #expect(try await container.sessionStore.listSessions().isEmpty)

            store.discardDraftSession()
            #expect(store.draftSession == nil)
            #expect(try await container.sessionStore.listSessions().isEmpty)
            #expect(FileManager.default.fileExists(atPath: project.hostURL.path))

            await runtime.shutdown()
            await container.shutdown()
        }

        // 2. Configured LLM materializes Pure Chat and Work drafts in-place on first send.
        do {
            let tempBase = FileManager.default.temporaryDirectory
                .appendingPathComponent("miniharness-draft-materialize-\(UUID().uuidString.lowercased())", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempBase) }

            let runtime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
            try await runtime.boot()
            let scriptedLLM = ScriptedLLMProvider(scripts: [
                [.textDelta("Pure reply"), .finishReason(.stop)],
                [.textDelta("Work reply"), .finishReason(.stop)],
            ])
            let container = try AppContainer(
                baseDirectory: tempBase,
                secretVault: TestInMemorySecretVault(),
                runtime: runtime,
                overrideLLMProvider: scriptedLLM,
                policyConfiguration: PolicyConfiguration(),
                attachFatalSignalRecorder: false
            )
            await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

            let pureChatVM = PureChatViewModel(container: container)
            let store = WorkspaceStore(container: container)
            await pureChatVM.start()
            await store.start(autoBootRuntime: false, deferRuntimeBootUntilWorkspaceAccess: true)
            defer {
                pureChatVM.stop()
                store.stop()
            }

            @MainActor
            final class ValidIDWatcher {
                private let checkContainsID: @MainActor () -> Bool
                private var isActive = true
                private(set) var everMissing = false

                init(checkContainsID: @escaping @MainActor () -> Bool) {
                    self.checkContainsID = checkContainsID
                    startObserving()
                }

                func stop() {
                    isActive = false
                }

                private func startObserving() {
                    guard isActive else { return }
                    withObservationTracking {
                        if !checkContainsID() {
                            everMissing = true
                        }
                    } onChange: { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.isActive else { return }
                            if !self.checkContainsID() {
                                self.everMissing = true
                            }
                            self.startObserving()
                        }
                    }
                }
            }

            // 2a. Pure Chat materializes with same ID and auto-title on send without ever dropping out of valid IDs.
            let pureDraftID = pureChatVM.beginDraftChat()
            #expect(pureChatVM.chats.isEmpty)
            let pureWatcher = ValidIDWatcher {
                let ids = Set(pureChatVM.chats.map(\.id) + (pureChatVM.draftChat.map { [$0.id] } ?? []))
                return ids.contains(pureDraftID)
            }
            let sentPure = await pureChatVM.sendPrompt("Explain Swift actors")
            pureWatcher.stop()
            #expect(sentPure)
            #expect(!pureWatcher.everMissing)
            #expect(!pureChatVM.isDraftChat(pureDraftID))
            #expect(pureChatVM.selectedChatID == pureDraftID)
            #expect(pureChatVM.chats.map(\.id) == [pureDraftID])

            var pureCompleted = false
            for _ in 0..<80 {
                if let detail = pureChatVM.activeDetail,
                   detail.phase == .idle,
                   detail.messages.contains(where: { $0.role == .assistant && $0.text.contains("Pure reply") }),
                   pureChatVM.chats.first?.title == "Explain Swift actors" {
                    pureCompleted = true
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(pureCompleted)
            #expect(pureChatVM.chats.first?.title == "Explain Swift actors")
            #expect(pureChatVM.chats.first?.titleSource == .auto)

            // 2b. Workspace draft materializes in target workspace with same ID and auto-title on send without dropping out of valid IDs.
            let workspace = try #require(store.createWorkspace(named: "backend-api"))
            let workDraftID = await store.beginDraftSession(workingDirectory: workspace.guestPath)
            #expect(store.sessions.isEmpty)
            let workWatcher = ValidIDWatcher {
                let ids = Set(store.sessions.map(\.sessionID) + (store.draftSession.map { [$0.sessionID] } ?? []))
                return ids.contains(workDraftID)
            }
            let sentWork = await store.sendPrompt("Inspect backend routes")
            workWatcher.stop()
            #expect(sentWork)
            #expect(!workWatcher.everMissing)
            #expect(!store.isDraftSession(workDraftID))
            #expect(store.selectedSessionID == workDraftID)
            let createdWork = try #require(store.sessions.first(where: { $0.sessionID == workDraftID }))
            #expect(createdWork.workingDirectory == workspace.guestPath)

            var workCompleted = false
            for _ in 0..<80 {
                if let detail = store.activeSessionDetail,
                   detail.projection.sessionID == workDraftID,
                   detail.phase == .idle,
                   detail.projection.turnCount >= 1,
                   store.sessions.first(where: { $0.sessionID == workDraftID })?.title == "Inspect backend routes" {
                    workCompleted = true
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(workCompleted)
            let finalizedWork = try #require(store.sessions.first(where: { $0.sessionID == workDraftID }))
            #expect(finalizedWork.title == "Inspect backend routes")
            #expect(finalizedWork.titleSource == .auto)

            await runtime.shutdown()
            await container.shutdown()
        }
    }

    @Test("TerminalSessionManager resolves terminals synchronously, enforces LRU, coalesces single-flight connect, and validates workingDirectory")
    @MainActor
    func terminalSessionManagerAndSingleFlightConnect() async throws {
        final class FakePTYSession: PTYSession, @unchecked Sendable {
            let id = UUID()
            let sessionID: SessionID
            let outputStream: AsyncThrowingStream<Data, Error>
            private let continuation: AsyncThrowingStream<Data, Error>.Continuation
            private let closedBox = OSAllocatedUnfairLock<Bool>(initialState: false)

            init(sessionID: SessionID) {
                self.sessionID = sessionID
                var cont: AsyncThrowingStream<Data, Error>.Continuation!
                self.outputStream = AsyncThrowingStream { cont = $0 }
                self.continuation = cont
            }

            var isClosed: Bool { closedBox.withLock { $0 } }

            func write(_ data: Data) async throws {}
            func resize(to size: PTYSize) async throws {}
            func close() async {
                let shouldFinish = closedBox.withLock { closed -> Bool in
                    guard !closed else { return false }
                    closed = true
                    return true
                }
                if shouldFinish {
                    continuation.finish()
                }
            }
        }

        actor FakeInteractiveRuntime: ExecutionRuntime, InteractiveTerminalRuntime {
            nonisolated let descriptor = RuntimeDescriptor(
                id: "fake-pty-ish",
                displayName: "Fake iSH",
                architecture: "arm64",
                osSummary: "Alpine",
                shellDialect: .busyboxAsh,
                capabilities: [.interactivePTY, .backgroundProcesses]
            )
            private let inner: InMemoryMockRuntime
            private(set) var openPTYCallCount = 0
            private(set) var openedPTYs: [FakePTYSession] = []
            var openDelay: Duration = .milliseconds(40)

            init(baseDirectory: URL) {
                self.inner = InMemoryMockRuntime(storageBaseDirectory: baseDirectory)
            }

            var currentState: RuntimeState { get async { await inner.currentState } }
            nonisolated func subscribeState() -> AsyncStream<RuntimeState> { inner.subscribeState() }
            func prepare() async throws { try await inner.prepare() }
            func boot() async throws { try await inner.boot() }
            func suspend() async {}
            func resume() async throws {}
            func shutdown() async { await inner.shutdown() }
            func reclaimMemory(urgency: MemoryUrgency) async { await inner.reclaimMemory(urgency: urgency) }
            func releaseSession(_ sessionID: SessionID) async { await inner.releaseSession(sessionID) }
            func spawn(_ request: ExecRequest, in context: RuntimeSessionContext) async throws -> any RunningExecution {
                try await inner.spawn(request, in: context)
            }
            nonisolated func fileSystem(for context: RuntimeSessionContext) -> any SessionFileSystem {
                inner.fileSystem(for: context)
            }
            func sessionStoragePaths(for sessionID: SessionID) async -> SessionStoragePaths {
                await inner.sessionStoragePaths(for: sessionID)
            }

            func openPTY(
                in context: RuntimeSessionContext,
                size: PTYSize,
                command: [String]?,
                environment: [String: String]
            ) async throws -> any PTYSession {
                openPTYCallCount += 1
                if openDelay > .zero {
                    try? await Task.sleep(for: openDelay)
                }
                let pty = FakePTYSession(sessionID: context.sessionID)
                openedPTYs.append(pty)
                return pty
            }
        }

        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-term-mgr-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let runtime = FakeInteractiveRuntime(baseDirectory: tempBase)
        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: TestInMemorySecretVault(),
            runtime: runtime,
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

        let manager = TerminalSessionManager(container: container, maxCachedSessionTerminals: 2)
        let s1 = SessionID()
        let s2 = SessionID()
        let s3 = SessionID()

        // 1. Synchronous lookup never returns nil and reuses same instance per session.
        let vm1 = manager.sessionTerminal(for: s1, workingDirectory: "/workspaces/default")
        let vm1Again = manager.sessionTerminal(for: s1, workingDirectory: "/workspaces/default")
        #expect(vm1 === vm1Again)

        // 2. Single-flight connectIfNeeded() coalesces concurrent calls into exactly 1 openPTY call.
        async let c1: Void = vm1.connectIfNeeded()
        async let c2: Void = vm1.connectIfNeeded()
        _ = await (c1, c2)
        #expect(vm1.phase.isConnected)
        #expect(await runtime.openPTYCallCount == 1)

        // 3. LRU eviction (capacity = 2) cleanly closes the oldest terminal.
        let vm2 = manager.sessionTerminal(for: s2, workingDirectory: "/workspaces/default")
        await vm2.connectIfNeeded()
        #expect(vm2.phase.isConnected)
        _ = manager.sessionTerminal(for: s3, workingDirectory: "/workspaces/default")
        #expect(manager.sessionTerminals[s1] == nil)
        #expect(manager.sessionTerminals[s2] != nil)
        #expect(manager.sessionTerminals[s3] != nil)
        // Wait briefly for async eviction cleanup to close s1's PTY.
        try await Task.sleep(for: .milliseconds(50))
        #expect(vm1.phase == .closed)

        // 4. Non-existent guest VFS working directory reports explicit error instead of silent fallback.
        let badDirVM = manager.makeEphemeralTerminal(workingDirectory: "/nonexistent/guest/folder")
        await badDirVM.connectIfNeeded()
        if case .failed(let msg) = badDirVM.phase {
            #expect(msg.contains("/nonexistent/guest/folder"))
        } else {
            Issue.record("Expected failed phase for missing guest working directory, got \(badDirVM.phase)")
        }

        // 5. Cleanup cancels in-flight openPTY and closes the resulting PTY immediately (zero leak).
        let cancelVM = manager.makeEphemeralTerminal(workingDirectory: "/workspaces/default")
        let connectTask = Task { await cancelVM.connectIfNeeded() }
        try await Task.sleep(for: .milliseconds(10))
        await cancelVM.cleanup()
        await connectTask.value
        #expect(cancelVM.phase == .closed)
        let lastPTY = await runtime.openedPTYs.last
        #expect(lastPTY?.isClosed == true)

        manager.closeAll()
        await container.shutdown()
    }

    @MainActor
    @Test("Cold launch hydrates chats, sessions, workspaces, and active model synchronously on Frame 0 without eager workspace session binding")
    func verifiesColdLaunchSynchronousFrameZeroHydration() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-cold-launch-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let vault = TestInMemorySecretVault()

        // 1. Seed persisted state across PureChatStore, SessionStore, WorkspaceDirectoryStore, and LLMProfileStore.
        let seededChatID: PureChatID
        let seededSessionID: SessionID
        do {
            let seedRuntime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
            let seedContainer = try AppContainer(
                baseDirectory: tempBase,
                secretVault: vault,
                runtime: seedRuntime,
                attachFatalSignalRecorder: false
            )
            await seedContainer.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

            let chat = try await seedContainer.createPureChat(title: "Instant First Screen Chat")
            seededChatID = chat.id

            let customWorkspace = try seedContainer.workspaceDirectoryStore.createWorkspace(named: "demo-app")
            let session = try await seedContainer.createSession(
                title: "Persisted Agent Session",
                workingDirectory: customWorkspace.guestPath
            )
            seededSessionID = session.sessionID

            let profile = LLMProviderProfile(
                displayName: "Primary Provider",
                protocolKind: .openAIChatCompletions,
                baseURLString: "https://api.example.com/v1",
                models: [
                    LLMModelConfig(
                        id: "gpt-5",
                        displayName: "GPT-5",
                        contextWindowTokens: 200_000,
                        maxOutputTokens: 16_384,
                        isEnabled: true
                    ),
                ]
            )
            _ = try await seedContainer.profileStore.upsertProfile(
                profile,
                preferredActiveModelID: "gpt-5",
                setActive: true
            )

            await seedContainer.shutdown()
        }

        // 2. Simulate cold relaunch: construct AppContainer + AppSessionCoordinator WITHOUT calling bootstrap() or start().
        let relaunchRuntime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
        let relaunchContainer = try AppContainer(
            baseDirectory: tempBase,
            secretVault: vault,
            runtime: relaunchRuntime,
            attachFatalSignalRecorder: false
        )
        let coordinator = AppSessionCoordinator(container: relaunchContainer)
        defer { coordinator.stop() }

        // Frame 0 assertions (strictly synchronous before any async Task runs):
        #expect(coordinator.pureChatViewModel.chats.map(\.id) == [seededChatID])
        #expect(coordinator.pureChatViewModel.chats.first?.title == "Instant First Screen Chat")
        #expect(coordinator.workspaceStore.sessions.map(\.sessionID) == [seededSessionID])
        #expect(coordinator.workspaceStore.workspaces.contains(where: { $0.name == "demo-app" }))
        #expect(coordinator.workspaceStore.availableLLMProfiles.count == 1)
        #expect(coordinator.workspaceStore.globalStatus.activeProfileName == "Primary Provider")
        #expect(coordinator.workspaceStore.globalStatus.activeModelDisplayName == "GPT-5")
        #expect(coordinator.workspaceStore.globalStatus.activeContextWindowTokens == 200_000)

        // 3. Deferred launch on Chats tab must NOT eagerly select or instantiate an AgentOrchestrator
        //    for an unopened workspace session.
        await coordinator.start(
            autoBootstrapOnAppear: false,
            debugRPCPort: nil,
            deferRuntimeBootUntilWorkspaceAccess: true
        )
        #expect(coordinator.workspaceStore.selectedSessionID == nil)
        #expect(relaunchContainer.existingOrchestrator(for: seededSessionID) == nil)
        #expect(coordinator.pureChatViewModel.chats.map(\.id) == [seededChatID])

        await relaunchContainer.shutdown()
    }

    @MainActor
    @Test("Subagent settings persist concurrency cap & role routing, resolve per-role models, and compute 62pt subagent card height")
    func verifiesSubagentSettingsRoutingAndCardPresentation() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-subagent-ui-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let vault = TestInMemorySecretVault()
        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: vault,
            runtime: nil,
            attachFatalSignalRecorder: false
        )
        let settingsVM = SettingsAndDiagnosticsViewModel(container: container)

        // 1. Add two models in LLMProfileStore and save API key.
        let profile = LLMProviderProfile(
            displayName: "Anthropic",
            protocolKind: .anthropicMessages,
            baseURLString: "https://api.anthropic.com",
            models: [
                LLMModelConfig(id: "claude-sonnet-4", displayName: "Claude Sonnet 4", contextWindowTokens: 200_000, maxOutputTokens: 8_192, isEnabled: true),
                LLMModelConfig(id: "claude-haiku-4", displayName: "Claude Haiku 4", contextWindowTokens: 200_000, maxOutputTokens: 8_192, isEnabled: true),
            ]
        )
        _ = try await container.profileStore.upsertProfile(
            profile,
            preferredActiveModelID: "claude-sonnet-4",
            setActive: true
        )
        try await container.profileStore.setAPIKey("sk-ant-test-key-1234567890", for: profile)
        await container.refreshActiveLLMProviderConfiguration()

        // 2. Update concurrency cap & bind `explore` role to `claude-haiku-4`.
        await settingsVM.updateMaxConcurrentSubagents(5)
        await settingsVM.updateSubagentModelOverride(
            ActiveModelSelection(profileID: profile.id, modelID: "claude-haiku-4"),
            for: .explore
        )
        #expect(settingsVM.subagentSettings.maxConcurrentSubagents == 5)
        #expect(await container.subagentCoordinator.currentMaxConcurrentSubagents() == 5)

        // 3. Verify AppSubagentModelResolver routes `explore` -> haiku and `general` -> inherited sonnet.
        let resolver = AppSubagentModelResolver(
            settingsStore: container.subagentSettingsStore,
            profileStore: container.profileStore,
            defaultProvider: container.llmProvider
        )
        let exploreRoute = await resolver.resolveModelRoute(for: .explore, parentSessionID: SessionID())
        let generalRoute = await resolver.resolveModelRoute(for: .general, parentSessionID: SessionID())
        #expect(exploreRoute.modelID == "claude-haiku-4")
        #expect(generalRoute.modelID == "claude-sonnet-4")

        // 4. Verify persistence across store reopen.
        let reopenedStore = SubagentSettingsStore(storageURL: container.subagentSettingsStore.storageURL)
        #expect(reopenedStore.currentSnapshot.maxConcurrentSubagents == 5)
        #expect(reopenedStore.currentSnapshot.modelOverride(for: .explore)?.modelID == "claude-haiku-4")

        // 5. Verify ChatBlockHeightCalculator uses 54pt for `subagent` capsules vs 40pt for standard tool capsules with 8pt spacing.
        let standardEntry = ToolExecutionDisplayItem(callID: "t1", toolName: "fs_read", argumentsJSON: #"{"path":"a.swift"}"#, result: nil)
        let subagentEntry = ToolExecutionDisplayItem(
            callID: "s1",
            toolName: SubagentTool.toolName,
            argumentsJSON: #"{"role":"explore","description":"Find auth flow","prompt":"Search"}"#,
            result: nil
        )
        let mixedBlock = ChatDisplayBlock(
            id: "mixed-tools",
            messageID: "m1",
            topSpacing: 0,
            kind: .toolGroup(entries: [standardEntry, subagentEntry])
        )
        let measured = ChatBlockHeightCalculator.height(for: mixedBlock, contentWidth: 340)
        #expect(measured == ceil(ChatBlockMetrics.toolCapsuleHeight + ChatBlockMetrics.subagentCapsuleHeight + ChatBlockMetrics.toolCapsuleSpacing))

        // 6. Verify SubagentProgressChannel delivers updates to observers cleanly.
        let channel = SubagentProgressChannel()
        var receivedCount = 0
        let token = channel.observe { map in
            if map["s1"]?.stepsCompleted == 2 {
                receivedCount += 1
            }
        }
        let snap = SubagentRunSnapshot(
            childSessionID: SessionID(),
            parentSessionID: SessionID(),
            parentTurnID: nil,
            parentCallID: "s1",
            role: .explore,
            title: "Find auth flow",
            modelID: "claude-haiku-4",
            status: .running,
            stepsCompleted: 2,
            maxSteps: 12,
            activeToolName: "fs_grep",
            activeToolSummary: "refreshToken"
        )
        channel.publish(["s1": snap])
        #expect(receivedCount == 1)
        channel.removeObserver(token)

        await container.shutdown()
    }

    @MainActor
    @Test("SessionDriverRegistry guarantees single-flight driver instantiation and SSH session does not pollute local globalStatus")
    func sessionDriverSingleFlightAndGlobalRuntimeIsolation() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-singleflight-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
        try await runtime.boot()

        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: TestInMemorySecretVault(),
            runtime: runtime,
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

        // 1. Concurrent driver(for:) calls MUST return the exact same instance (single-flight).
        let session = try await container.createSession(title: "Single Flight Test")
        async let d1 = container.driver(for: session.sessionID)
        async let d2 = container.driver(for: session.sessionID)
        let (firstDriver, secondDriver) = try await (d1, d2)
        #expect(ObjectIdentifier(firstDriver) == ObjectIdentifier(secondDriver))

        // 2. Switching WorkspaceStore to an SSH draft MUST keep globalStatus anchored to local Linux runtime.
        let store = WorkspaceStore(container: container)
        await store.start()
        defer { store.stop() }

        let localDescriptorID = store.globalStatus.runtimeDescriptor?.id
        #expect(localDescriptorID == runtime.descriptor.id)
        #expect(store.globalStatus.runtimeState.isReady)

        let sshHostID = SSHHostID()
        let hostProfile = SSHHostProfile(
            id: sshHostID,
            displayName: "Remote Dev",
            hostname: "10.1.2.3",
            port: 22,
            username: "ubuntu",
            authMethod: .password(secretKey: SSHHostProfile.defaultPasswordSecretKey(for: sshHostID))
        )
        _ = try await container.sshConfigStore.upsertHost(hostProfile, secretValue: "pw")

        // Verify LocalEnvironmentStore stores plain KEY=VALUE pairs independently of Keychain credentials.
        let envEntry = try container.localEnvironmentStore.upsert(name: "NODE_ENV", value: "production")
        #expect(envEntry.name == "NODE_ENV")
        #expect(container.localEnvironmentStore.enabledEnvironment == ["NODE_ENV": "production"])
        #expect(throws: LocalEnvironmentError.duplicateName("NODE_ENV")) {
            try container.localEnvironmentStore.upsert(name: "NODE_ENV", value: "staging")
        }
        #expect(throws: LocalEnvironmentError.blockedName("LD_PRELOAD")) {
            try container.localEnvironmentStore.upsert(name: "LD_PRELOAD", value: "/tmp/x.so")
        }
        #expect(throws: LocalEnvironmentError.invalidName("llm.provider.api_key")) {
            try container.localEnvironmentStore.upsert(name: "llm.provider.api_key", value: "nope")
        }
        let reloadedEnvStore = LocalEnvironmentStore(storageURL: container.localEnvironmentStore.storageURL)
        #expect(reloadedEnvStore.enabledEnvironment == ["NODE_ENV": "production"])
        #expect(await container.toolExecutionEngine.redactor == nil)
        #expect(await container.sessionStore.redactor == nil)
        #expect(await container.pureChatStore.redactor == nil)

        let acpProfile = ACPAgentProfile(displayName: "OpenCode", command: ["opencode", "acp"])
        try await container.sshConfigStore.upsertACPAgent(acpProfile, for: sshHostID)

        _ = await store.beginDraftSession(
            title: "Remote ACP Draft",
            runtimeID: .ssh(hostID: sshHostID),
            workingDirectory: "~",
            agentDriverID: acpProfile.driverID
        )

        #expect(store.acpAgents(for: sshHostID) == [acpProfile])
        #expect(store.agentDriverDisplayName(for: acpProfile.driverID) == "OpenCode")

        // Local runtime state in globalStatus MUST remain untouched!
        #expect(store.globalStatus.runtimeDescriptor?.id == runtime.descriptor.id)
        #expect(store.globalStatus.runtimeState.isReady)

        // Active session detail carries its own SSH state + external ACP capabilities (no Built-In LLM required!).
        let detail = try #require(store.activeSessionDetail)
        #expect(detail.projection.activeRuntimeID == .ssh(hostID: sshHostID))
        #expect(!detail.driverCapabilities.contains(.managesLocalLLMConfig))
        #expect(!detail.driverCapabilities.contains(.supportsConversationBranching))
        #expect(detail.sessionRuntimeUnavailableReason == nil)

        // Verify ShellArgumentTokenizer preserves quoted CLI arguments cleanly.
        let tokenized = ShellArgumentTokenizer.tokenize(#"opencode acp --model "claude 3.7" --flag 'a b'"#)
        #expect(tokenized == ["opencode", "acp", "--model", "claude 3.7", "--flag", "a b"])
        #expect(ShellArgumentTokenizer.tokenize(ShellArgumentTokenizer.format(tokenized)) == tokenized)

        await container.shutdown()
    }

    @Test("PureChat two-phase multimodal attachments, ResourceURLResolver URI resolution, and LLMModelConfig supportsVision")
    @MainActor
    func pureChatMultimodalStagingAndVisionConfig() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-purechat-mm-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let vault = TestInMemorySecretVault()
        let mockLLM = ScriptedLLMProvider(scripts: [
            [.textDelta("I see your file!"), .usage(TokenUsage(inputTokens: 30, outputTokens: 10)), .finishReason(.stop)],
        ])
        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: vault,
            runtime: nil,
            overrideLLMProvider: mockLLM,
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

        // 1. Model supportsVision heuristics & explicit override round-trip.
        #expect(ModelMetadataCatalog.inferDefaultSupportsVision(forModelID: "claude-sonnet-4-5") == true)
        #expect(ModelMetadataCatalog.inferDefaultSupportsVision(forModelID: "deepseek/deepseek-reasoner") == false)
        #expect(ModelMetadataCatalog.inferDefaultSupportsVision(forModelID: "my-custom-proxy-model") == true)

        let textOnlyModel = LLMModelConfig(id: "custom-model", supportsVision: false)
        let profile = LLMProviderProfile(
            displayName: "Relay",
            protocolKind: .openAIChatCompletions,
            baseURLString: "https://relay.example.com/v1",
            models: [textOnlyModel]
        )
        let endpoint = try profile.makeEndpointConfiguration(for: "custom-model")
        #expect(endpoint.supportsVision == false)
        #expect(endpoint.effectiveCapabilities.supportsVision == false)
        #expect(endpoint.effectiveCapabilities.supportsNativePDF == false)

        // 2. PureChat two-phase staging -> commit -> ResourceURLResolver -> delete cleanup.
        let sampleCode = tempBase.appendingPathComponent("snippet.swift")
        try Data("let answer = 42\n".utf8).write(to: sampleCode)
        let staged = try await ComposerAttachmentStager.stageSecurityScopedFile(
            from: sampleCode,
            mediaCache: container.mediaCache
        )
        #expect(staged.kind == AttachmentKind.text)
        #expect(staged.draftDescriptor.sha256 != nil)

        let pureVM = PureChatViewModel(container: container)
        await pureVM.start()
        defer { pureVM.stop() }
        let chatID = pureVM.beginDraftChat()
        let sent = await pureVM.sendPrompt("", stagedAttachments: [staged])
        #expect(sent)
        ComposerAttachmentStager.cleanup(staged)

        for _ in 0..<80 {
            if pureVM.activeDetail?.phase == .idle, (pureVM.activeDetail?.messages.count ?? 0) >= 2 { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let userMsg = try #require(pureVM.activeDetail?.messages.first(where: { $0.role == .user }))
        #expect(userMsg.attachments.count == 1)
        let uri = userMsg.attachments[0].path
        #expect(uri.hasPrefix("\(WorkspaceStorageLayout.pureChatAttachmentScheme)://\(chatID.uuidString)/"))

        let resolver = ResourceURLResolver(layout: container.storageLayout)
        let resolved = try resolver.resolve(
            path: uri,
            in: RuntimeSessionContext(sessionID: SessionID(chatID.rawValue), workingDirectory: "/")
        )
        #expect(resolved.exists)
        #expect(resolved.fileName == "snippet.swift")

        try await container.deletePureChat(chatID)
        #expect(!FileManager.default.fileExists(atPath: resolved.hostURL.path))

        await container.shutdown()
    }

    @MainActor
    @Test("Isolated single-session folder lifecycle: fail-closed validation, CoW fork, delete cleanup, atomic Save as Workspace promotion, FileBrowser scoping, and zero UUID leakage")
    func verifiesIsolatedSessionFullLifecycleAndUIProjections() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-isolated-e2e-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let runtime = InMemoryMockRuntime(storageBaseDirectory: tempBase)
        try await runtime.prepare()
        try await runtime.boot()

        let container = try AppContainer(
            baseDirectory: tempBase,
            secretVault: TestInMemorySecretVault(),
            runtime: runtime,
            policyConfiguration: PolicyConfiguration(),
            attachFatalSignalRecorder: false
        )
        await container.bootstrap(startPlatformServices: false, installFatalSignalHandlers: false)

        // 1. Fail-closed: isolated sessions MUST reject remote SSH or external ACP drivers.
        let badID = SessionID()
        await #expect(throws: AppContainerError.self) {
            _ = try await container.createSession(
                id: badID,
                title: "Bad Remote Isolated",
                runtimeID: .ssh(hostID: UUID()),
                workingDirectory: WorkspaceStorageLayout.isolatedChatGuestPath(for: badID),
                workspaceBinding: .isolated(ownerSessionID: badID),
                agentDriverID: .builtIn
            )
        }
        await #expect(throws: AppContainerError.self) {
            _ = try await container.createSession(
                id: badID,
                title: "Bad ACP Isolated",
                runtimeID: .defaultLocal,
                workingDirectory: WorkspaceStorageLayout.isolatedChatGuestPath(for: badID),
                workspaceBinding: .isolated(ownerSessionID: badID),
                agentDriverID: .acp(profileID: UUID())
            )
        }

        // 2. Create isolated session + shared session, verify clean segregation in projections.
        let engineeringFolder = try container.workspaceDirectoryStore.createWorkspace(named: "engineering")
        let iso = try await container.createIsolatedSession(title: "Data Plotter")
        let shared = try await container.createSession(
            title: "Shared Engineering",
            workingDirectory: engineeringFolder.guestPath,
            workspaceBinding: .shared(workspaceID: Workspace.localWorkspaceID(folderName: engineeringFolder.name))
        )

        #expect(iso.isIsolatedSession)
        #expect(iso.ownsIsolatedDirectory)
        let isoHostDir = container.storageLayout.isolatedChatDirectory(for: iso.sessionID)
        #expect(FileManager.default.fileExists(atPath: isoHostDir.path))

        // Write HTML + nested asset inside isolated session directory.
        let subDir = isoHostDir.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let indexURL = subDir.appendingPathComponent("index.html")
        try Data("<h1>Isolated Preview</h1>".utf8).write(to: indexURL)

        // Verify ResourceURLResolver webPreviewReadAccessRoot and bare-directory filtering.
        let resolver = ResourceURLResolver(layout: container.storageLayout)
        let isoRootGuest = WorkspaceStorageLayout.isolatedChatGuestPath(for: iso.sessionID)
        let resolvedHTML = try resolver.resolve(
            path: "\(isoRootGuest)/site/index.html",
            in: RuntimeSessionContext(sessionID: iso.sessionID, workingDirectory: isoRootGuest)
        )
        #expect(resolvedHTML.exists)
        #expect(resolvedHTML.isWebPreviewable)
        #expect(resolvedHTML.webPreviewReadAccessRoot.standardizedFileURL == isoHostDir.standardizedFileURL)
        #expect(ResourceURLResolver.extractResourcePaths(from: "Dir is \(isoRootGuest) and file is \(isoRootGuest)/site/index.html") == ["\(isoRootGuest)/site/index.html"])

        // Verify WorkspaceSessionGroup strictly excludes isolated sessions, while IsolatedSessionTimeGroup includes only them.
        let workspaces = try container.allWorkspaces()
        let workspaceGroups = WorkspaceSessionGroup.buildGroups(workspaces: workspaces, sessions: [iso, shared])
        let allWorkspaceSessionIDs = Set(workspaceGroups.flatMap(\.sessions).map(\.sessionID))
        #expect(allWorkspaceSessionIDs == [shared.sessionID])

        let isolatedGroups = IsolatedSessionTimeGroup.buildGroups(sessions: [iso, shared])
        #expect(isolatedGroups.flatMap(\.sessions).map(\.sessionID) == [iso.sessionID])

        // Verify WorkspacePathFormatter never leaks raw UUIDs.
        let formattedRoot = WorkspacePathFormatter.displayLabel(
            for: isoRootGuest,
            binding: iso.workspaceBinding,
            runtimeID: .defaultLocal
        )
        let formattedSub = WorkspacePathFormatter.displayLabel(
            for: "\(isoRootGuest)/site",
            binding: iso.workspaceBinding,
            runtimeID: .defaultLocal
        )
        #expect(!formattedRoot.contains(iso.sessionID.uuidString))
        #expect(!formattedSub.contains(iso.sessionID.uuidString))
        #expect(formattedSub.hasSuffix("/site"))
        #expect(WorkspacePathFormatter.suggestedWorkspaceName(fromSessionTitle: "Data Plotter", existingNames: ["default", "Data-Plotter"]) == "Data-Plotter-2")

        // 3. FileBrowserViewModel locks navigation & breadcrumbs strictly inside isolated folder.
        let browserVM = FileBrowserViewModel(
            container: container,
            runtimeID: .defaultLocal,
            initialDirectory: isoRootGuest,
            sessionID: iso.sessionID,
            workspaceBinding: iso.workspaceBinding,
            isolatedRootDisplayName: WorkspacePathFormatter.isolatedFolderLocalizedTitle
        )
        #expect(browserVM.isIsolatedScoped)
        #expect(!browserVM.canNavigateUp)
        #expect(browserVM.isProtectedPath(isoRootGuest))
        #expect(browserVM.isProtectedPath(WorkspaceStorageLayout.isolatedChatsGuestRoot))
        #expect(browserVM.pathBreadcrumbs.count == 1)
        #expect(!browserVM.pathBreadcrumbs[0].label.contains(iso.sessionID.uuidString))

        await browserVM.navigate(to: "/workspaces")
        #expect(browserVM.currentGuestPath == isoRootGuest)
        #expect(browserVM.errorMessage != nil)

        await browserVM.navigate(to: "\(isoRootGuest)/site")
        #expect(browserVM.currentGuestPath == "\(isoRootGuest)/site")
        #expect(browserVM.canNavigateUp)
        #expect(browserVM.pathBreadcrumbs.count == 2)
        await browserVM.navigateUp()
        #expect(browserVM.currentGuestPath == isoRootGuest)
        #expect(!browserVM.canNavigateUp)

        // 4. Fork isolated session clones directory via APFS CoW and isolates deletions.
        _ = try await container.sessionStore.append(
            .userTurn(UserTurnEvent(text: "Build site")),
            to: iso.sessionID
        )
        let (asstEnv, _) = try await container.sessionStore.append(
            .assistantTurn(AssistantTurnEvent(
                text: "Built \(isoRootGuest)/site/index.html",
                modelID: "mock",
                finishReason: .stop
            )),
            to: iso.sessionID
        )

        let forked = try await container.forkSession(from: iso.sessionID, throughEventID: asstEnv.id)
        #expect(forked.workspaceBinding == .isolated(ownerSessionID: forked.sessionID))
        let forkedIndex = container.storageLayout.isolatedChatDirectory(for: forked.sessionID)
            .appendingPathComponent("site/index.html")
        #expect(FileManager.default.fileExists(atPath: forkedIndex.path))

        // Deleting forked session removes ONLY forked directory, leaving source intact.
        try await container.deleteSession(forked.sessionID)
        #expect(!FileManager.default.fileExists(atPath: container.storageLayout.isolatedChatDirectory(for: forked.sessionID).path))
        #expect(FileManager.default.fileExists(atPath: indexURL.path))

        // 5. Promote isolated session atomically via WorkspaceStore.
        let store = WorkspaceStore(container: container)
        await store.start(autoBootRuntime: false, deferRuntimeBootUntilWorkspaceAccess: true)
        defer { store.stop() }
        let promotedFolder = await store.promoteIsolatedSession(iso.sessionID, toWorkspaceNamed: "data-plotter")
        let folder = try #require(promotedFolder)
        #expect(folder.guestPath == "/workspaces/data-plotter")
        #expect(!FileManager.default.fileExists(atPath: isoHostDir.path))
        #expect(FileManager.default.fileExists(atPath: folder.hostURL.appendingPathComponent("site/index.html").path))

        let promotedProjection = try #require(try await container.sessionStore.projection(for: iso.sessionID))
        #expect(promotedProjection.workspaceBinding == .shared(workspaceID: Workspace.localWorkspaceID(folderName: "data-plotter")))
        #expect(promotedProjection.workingDirectory == "/workspaces/data-plotter")

        // Deleting a promoted shared session MUST NOT delete `/workspaces/data-plotter`.
        try await container.deleteSession(iso.sessionID)
        #expect(FileManager.default.fileExists(atPath: folder.hostURL.appendingPathComponent("site/index.html").path))

        await runtime.shutdown()
        await container.shutdown()
    }

    @MainActor
    @Test("MaxWidthCapLayout hugs short model labels and caps long ones without greedy expansion")
    func maxWidthCapLayoutHugsContentAndCapsOverflow() {
        func measuredCapsuleWidth(label: String, maxWidth: CGFloat = 185, proposedContainerWidth: CGFloat = 320) -> CGFloat {
            let capsule = HStack(spacing: 4.5) {
                Text(label)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .fitMaxWidth(maxWidth)

            let host = UIHostingController(rootView: capsule)
            return host.sizeThatFits(in: CGSize(width: proposedContainerWidth, height: 32)).width
        }

        let shortWidth = measuredCapsuleWidth(label: "o3")
        let mediumWidth = measuredCapsuleWidth(label: "Gemini 2.5 Pro")
        let longWidth = measuredCapsuleWidth(label: "anthropic/claude-sonnet-4-5-20250929-extended-thinking")
        let narrowContainerWidth = measuredCapsuleWidth(
            label: "anthropic/claude-sonnet-4-5-20250929-extended-thinking",
            maxWidth: 185,
            proposedContainerWidth: 120
        )

        #expect(shortWidth < 80, "Short model label should hug content instead of expanding to 185pt (got \(shortWidth))")
        #expect(mediumWidth > shortWidth + 25, "Medium model label should grow with label width (\(shortWidth) -> \(mediumWidth))")
        #expect(mediumWidth < 185, "Medium model label should remain narrower than maxWidth cap (got \(mediumWidth))")
        #expect(longWidth <= 185.5 && longWidth >= 175, "Long model label should cap cleanly at maxWidth (got \(longWidth))")
        #expect(narrowContainerWidth <= 120.5, "Long model label should shrink to available space when narrower than maxWidth (got \(narrowContainerWidth))")
    }

    @MainActor
    @Test("ChatComposerBar keeps compact bottom toolbar height and prioritizes input area")
    func chatComposerBarCompactToolbarSizing() {
        let composer = ChatComposerBar(
            phase: .idle,
            isRuntimeReadyForSubmit: true,
            isLLMConfigured: true,
            activeModelDisplayName: "Claude Sonnet 4.5",
            reasoningConfig: ModelReasoningConfig(
                isSupported: true,
                supportedLevels: [.low, .medium, .high],
                activeLevel: .medium
            ),
            contextSettings: ContextManagementSettings(),
            contextUsage: ContextUsageSnapshot(usedTokens: 42_000, contextWindowTokens: 200_000),
            cacheMetrics: .zero,
            hasCompactableHistory: true,
            isCompactingContext: false,
            onSendPrompt: { _, _ in true },
            onCancelTurn: {},
            onSelectReasoningLevel: { _ in },
            onUpdateContextSettings: { _ in },
            onCompactContextNow: { false },
            onOpenModelPicker: {}
        )

        let host = UIHostingController(rootView: composer)
        let measured = host.sizeThatFits(in: CGSize(width: 393, height: 300))
        #expect(measured.height <= 122, "Composer bar should remain compact with input-first vertical budget (got \(measured.height))")
        #expect(measured.height >= 96, "Composer bar should preserve comfortable 2-line input height (got \(measured.height))")
    }

    @MainActor
    @Test("ComposerDraftStore preserves unsent drafts per conversation in memory, keeps in-flight submitting boxes, and cleans up removed temp files")
    func composerDraftStoreLifecycle() throws {
        let store = ComposerDraftStore<SessionID>()
        let s1 = SessionID()
        let s2 = SessionID()

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-draft-test-\(UUID().uuidString).txt")
        try Data("draft payload".utf8).write(to: tempFile)
        let staged = StagedComposerAttachment(
            id: UUID(),
            tempFileURL: tempFile,
            draftDescriptor: AttachmentDescriptor(
                path: tempFile.path,
                filename: "note.txt",
                mimeType: "text/plain",
                kind: .text,
                byteCount: 13
            )
        )

        // Draft persists across repeated box lookups (simulating pop & re-push).
        let box1 = store.box(for: s1)
        box1.draft = ComposerDraft(text: "Half-written prompt", attachments: [staged], mcpResources: [])
        #expect(store.box(for: s1) === box1)
        #expect(store.draft(for: s1).text == "Half-written prompt")
        #expect(store.draft(for: s1).attachments.count == 1)

        // Unrelated conversation stays isolated and empty box prunes cleanly when not submitting.
        let box2 = store.box(for: s2)
        #expect(box2.draft.isEmpty)
        store.removeIfEmpty(for: s2)
        #expect(store.count == 1)

        // Empty box with in-flight submit stays retained so rejected send can restore into the same box.
        let box3 = store.box(for: s2)
        box3.isSubmitting = true
        store.removeIfEmpty(for: s2)
        #expect(store.box(for: s2) === box3)
        box3.isSubmitting = false
        store.removeIfEmpty(for: s2)
        #expect(store.count == 1)

        // Removing a conversation discards its draft entry.
        store.remove(for: s1)
        #expect(store.count == 0)
        #expect(store.draft(for: s1).isEmpty)
    }

    @MainActor
    @Test("Consecutive tool calls use explicit ToolExecutionState lifecycle and disable Liquid Glass touch reactivity")
    func consecutiveToolCallsSpinnerAndNonInteractiveGlass() {
        // 1. LLMStreamAccumulator: only the tool call actively receiving deltas is `.running`; earlier calls are `.queued`.
        var accumulator = LLMStreamAccumulator()
        accumulator.apply(.toolCallDelta(LLMToolCallDelta(index: 0, callID: "s1", toolName: "read_file", argumentsDelta: "{\"path\":\"a.swift\"}")))
        #expect(accumulator.currentToolStatesSnapshot() == ["s1": .running])
        accumulator.apply(.toolCallDelta(LLMToolCallDelta(index: 1, callID: "s2", toolName: "shell_exec", argumentsDelta: "{\"command\":\"ls\"}")))
        #expect(accumulator.currentToolStatesSnapshot() == ["s1": .queued, "s2": .running])

        // 2. ACPUpdateProjector: maps ACPToolCallStatus 1-to-1 to ToolExecutionState.
        var projector = ACPUpdateProjector(turnID: UUID())
        projector.apply(.toolCall(ACPToolCallSnapshot(
            toolCallId: "acp-1",
            title: "Read",
            kind: "read",
            status: .inProgress,
            rawInputJSON: "{\"path\":\"a.swift\"}",
            rawOutputText: nil
        )))
        projector.apply(.toolCallUpdate(
            toolCallId: "acp-1",
            title: nil,
            status: .completed,
            rawInputJSON: nil,
            rawOutputText: "ok"
        ))
        projector.apply(.toolCall(ACPToolCallSnapshot(
            toolCallId: "acp-2",
            title: "Edit",
            kind: "edit",
            status: .inProgress,
            rawInputJSON: "{\"path\":\"a.swift\"}",
            rawOutputText: nil
        )))
        projector.apply(.toolCall(ACPToolCallSnapshot(
            toolCallId: "acp-3",
            title: "Shell",
            kind: "bash",
            status: .pending,
            rawInputJSON: "{\"command\":\"swift test\"}",
            rawOutputText: nil
        )))

        let acpStreaming = projector.streamingState
        #expect(acpStreaming.toolStates["acp-2"] == .running)
        #expect(acpStreaming.toolStates["acp-3"] == .queued)
        if case .completed = acpStreaming.toolStates["acp-1"] {
            // expected
        } else {
            Issue.record("Expected acp-1 to be .completed")
        }

        let acpItem = SessionTimelineProjector.buildStreamingItem(from: acpStreaming)!
        let acpBlocks = ChatTimelineBlockBuilder.blocks(
            for: acpItem,
            compiledMarkdown: [],
            baseDirectoryURL: nil,
            canRetry: false,
            isReasoningExpanded: false,
            isFirstInTranscript: true,
            isLastInTranscript: true,
            streamingToolStates: acpStreaming.toolStates
        )
        guard case .toolGroup(let acpEntries) = acpBlocks.first?.kind else {
            Issue.record("Expected toolGroup block for ACP streaming tools")
            return
        }
        #expect(acpEntries.count == 3)
        #expect(!acpEntries[0].isPending && !acpEntries[0].isRunning)
        #expect(acpEntries[1].isRunning)
        #expect(acpEntries[2].isPending && !acpEntries[2].isRunning)

        // 3. Built-in persisted batch with explicit live ToolExecutionState transitions.
        let calls = [
            ToolCallRecord(callID: "c1", toolName: "shell_exec", argumentsJSON: "{\"command\":\"echo 1\"}"),
            ToolCallRecord(callID: "c2", toolName: "shell_exec", argumentsJSON: "{\"command\":\"echo 2\"}"),
            ToolCallRecord(callID: "c3", toolName: "shell_exec", argumentsJSON: "{\"command\":\"echo 3\"}"),
        ]
        let batchEvent = SessionEventEnvelope(
            sequence: 1,
            id: UUID(),
            parentID: nil,
            sessionID: SessionID(UUID()),
            turnID: UUID(),
            timestamp: Date(),
            payload: .toolCallBatch(ToolCallBatchEvent(calls: calls))
        )
        let liveDone = ToolResultRecord(
            callID: "c1",
            toolName: "shell_exec",
            output: "1",
            isError: false,
            durationMilliseconds: 18
        )
        let projected = SessionTimelineProjector.buildPersistedConversationItems(
            events: [batchEvent],
            liveToolStates: [
                "c1": .completed(liveDone),
                "c2": .running,
                "c3": .queued,
            ]
        )
        guard case .agentWorkRun(_, _, _, _, let workSteps, _) = projected.first,
              let batchEntries = workSteps.first?.toolEntries else {
            Issue.record("Expected agentWorkRun with persisted batch entries")
            return
        }
        #expect(batchEntries.map(\.isRunning) == [false, true, false])
        #expect(batchEntries[0].result?.durationMilliseconds == 18)

        // 4. UIKit ToolGroupBlockCell: only 1 spinner animates, and iOS 26 UIGlassEffect.isInteractive is false.
        let cell = ToolGroupBlockCell(frame: CGRect(x: 0, y: 0, width: 340, height: 180))
        cell.configure(entries: batchEntries, onInspect: { _ in })
        cell.layoutIfNeeded()

        func allDescendants(of view: UIView) -> [UIView] {
            view.subviews + view.subviews.flatMap { allDescendants(of: $0) }
        }
        let descendants = allDescendants(of: cell.contentView)
        let animatingSpinners = descendants.compactMap { $0 as? UIActivityIndicatorView }.filter(\.isAnimating)
        #expect(animatingSpinners.count == 1, "Expected exactly 1 animating spinner, got \(animatingSpinners.count)")

        if #available(iOS 26.0, *) {
            let glassEffects = descendants
                .compactMap { ($0 as? UIVisualEffectView)?.effect as? UIGlassEffect }
            #expect(!glassEffects.isEmpty, "Expected UIGlassEffect on iOS 26 tool capsules")
            #expect(glassEffects.allSatisfy { !$0.isInteractive }, "Tool capsule Liquid Glass must disable interactive touch reaction")
        }

        // Tool capsules must not embed a full-bleed UIButton that intercepts UICollectionView vertical scroll dragging.
        let embeddedButtons = descendants.compactMap { $0 as? UIButton }
        #expect(embeddedButtons.isEmpty, "ToolGroupBlockCell should use tap gesture rather than UIButton so vertical scroll drags never get swallowed")

        // 5. ReasoningFoldBlockCell: expanded thought process renders cleanly without a vertical rail line
        //    and without a full-width UIButton blocking vertical scrolling.
        let reasoningCell = ReasoningFoldBlockCell(frame: CGRect(x: 0, y: 0, width: 340, height: 120))
        reasoningCell.configure(text: "Step 1: inspect layout\nStep 2: remove rail", isStreaming: false, isExpanded: true, onToggle: {})
        reasoningCell.layoutIfNeeded()
        let reasoningDescendants = allDescendants(of: reasoningCell.contentView)
        let reasoningTextViews = reasoningDescendants.compactMap { $0 as? UITextView }
        #expect(reasoningTextViews.count == 1)
        #expect(reasoningTextViews[0].frame.minX == 0, "Expanded reasoning body should align flush without rail inset")
        #expect(reasoningDescendants.compactMap { $0 as? UIButton }.isEmpty, "ReasoningFoldBlockCell header should not embed a UIButton that blocks scroll dragging")
        let railCandidates = reasoningCell.contentView.subviews.filter { view in
            !(view is UILabel) && !(view is UITextView) && view.gestureRecognizers?.isEmpty != false && !view.isHidden
        }
        #expect(railCandidates.isEmpty, "ReasoningFoldBlockCell should not render a vertical rail view")

        // 6. WorkRunSummaryBlockCell & WorkRunHeaderBlockCell: zero UIButtons, Liquid Glass isInteractive == false.
        let summaryPresentation = WorkRunPresentation.make(steps: workSteps, isActive: false, isExpanded: false)
        let summaryCell = WorkRunSummaryBlockCell(frame: CGRect(x: 0, y: 0, width: 340, height: ChatBlockMetrics.workRunSummaryHeight))
        summaryCell.configure(presentation: summaryPresentation, onToggle: {})
        summaryCell.layoutIfNeeded()
        let summaryDescendants = allDescendants(of: summaryCell.contentView)
        #expect(summaryDescendants.compactMap { $0 as? UIButton }.isEmpty, "WorkRunSummaryBlockCell must not embed UIButton")
        if #available(iOS 26.0, *) {
            let summaryGlass = summaryDescendants.compactMap { ($0 as? UIVisualEffectView)?.effect as? UIGlassEffect }
            #expect(!summaryGlass.isEmpty, "Expected UIGlassEffect on WorkRunSummaryBlockCell")
            #expect(summaryGlass.allSatisfy { !$0.isInteractive })
        }

        let headerCell = WorkRunHeaderBlockCell(frame: CGRect(x: 0, y: 0, width: 340, height: ChatBlockMetrics.workRunHeaderHeight))
        headerCell.configure(presentation: summaryPresentation, onToggle: {})
        headerCell.layoutIfNeeded()
        #expect(allDescendants(of: headerCell.contentView).compactMap { $0 as? UIButton }.isEmpty, "WorkRunHeaderBlockCell must not embed UIButton")

        // 7. Interleaved reasoning + tool steps group into ONE stable agentWorkRun with atomic steps,
        //    and mid-turn narration suppresses full assistantFooter.
        let turnID = UUID()
        let sid = SessionID()
        let now = Date()
        let interleavedEvents: [SessionEventEnvelope] = [
            SessionEventEnvelope(sequence: 1, id: UUID(), parentID: nil, sessionID: sid, turnID: turnID, timestamp: now, payload: .userTurn(UserTurnEvent(text: "Build headers"))),
            SessionEventEnvelope(sequence: 2, id: UUID(), parentID: nil, sessionID: sid, turnID: turnID, timestamp: now, payload: .assistantTurn(AssistantTurnEvent(text: "Starting now.", reasoning: "Plan headers", reasoningDurationMilliseconds: 1_500, toolCalls: [ToolCallRecord(callID: "t1", toolName: "write_file", argumentsJSON: #"{"path":"A.h"}"#)], usage: TokenUsage(inputTokens: 100, outputTokens: 20), modelID: "m", finishReason: .toolCalls))),
            SessionEventEnvelope(sequence: 3, id: UUID(), parentID: nil, sessionID: sid, turnID: turnID, timestamp: now, payload: .toolCallBatch(ToolCallBatchEvent(calls: [ToolCallRecord(callID: "t1", toolName: "write_file", argumentsJSON: #"{"path":"A.h"}"#)]))),
            SessionEventEnvelope(sequence: 4, id: UUID(), parentID: nil, sessionID: sid, turnID: turnID, timestamp: now, payload: .toolResultBatch(ToolResultBatchEvent(results: [ToolResultRecord(callID: "t1", toolName: "write_file", output: "ok", isError: false, durationMilliseconds: 15)]))),
            SessionEventEnvelope(sequence: 5, id: UUID(), parentID: nil, sessionID: sid, turnID: turnID, timestamp: now, payload: .assistantTurn(AssistantTurnEvent(text: "", reasoning: "Next write B.h", reasoningDurationMilliseconds: 2_200, toolCalls: [ToolCallRecord(callID: "t2", toolName: "write_file", argumentsJSON: #"{"path":"B.h"}"#)], usage: TokenUsage(inputTokens: 150, outputTokens: 25), modelID: "m", finishReason: .toolCalls))),
            SessionEventEnvelope(sequence: 6, id: UUID(), parentID: nil, sessionID: sid, turnID: turnID, timestamp: now, payload: .toolCallBatch(ToolCallBatchEvent(calls: [ToolCallRecord(callID: "t2", toolName: "write_file", argumentsJSON: #"{"path":"B.h"}"#)]))),
            SessionEventEnvelope(sequence: 7, id: UUID(), parentID: nil, sessionID: sid, turnID: turnID, timestamp: now, payload: .toolResultBatch(ToolResultBatchEvent(results: [ToolResultRecord(callID: "t2", toolName: "write_file", output: "ok", isError: false, durationMilliseconds: 22)]))),
            SessionEventEnvelope(sequence: 8, id: UUID(), parentID: nil, sessionID: sid, turnID: turnID, timestamp: now, payload: .assistantTurn(AssistantTurnEvent(text: "All done!", reasoning: nil, toolCalls: [], usage: TokenUsage(inputTokens: 200, outputTokens: 10), modelID: "m", finishReason: .stop))),
        ]
        let interleavedTimeline = SessionTimelineProjector.buildPersistedConversationItems(events: interleavedEvents)
        #expect(interleavedTimeline.count == 4) // user, narration, agentWorkRun(2 steps), final answer
        if case .agentWorkRun(_, let runTurnID, _, _, let steps, let hasFollowing) = interleavedTimeline[2] {
            #expect(runTurnID == turnID)
            #expect(steps.count == 2)
            #expect(steps[0].reasoning == nil) // narration emitted separately
            #expect(steps[0].toolEntries.count == 1)
            #expect(steps[1].reasoning == "Next write B.h")
            #expect(steps[1].reasoningDurationMilliseconds == 2_200)
            #expect(steps[1].toolEntries.count == 1)
            #expect(hasFollowing == true)
        } else {
            Issue.record("Expected unified .agentWorkRun grouping both tool steps")
        }

        // Verify mid-turn narration omits assistantFooter while terminal answer renders it.
        let built = ChatTimelineBlockBuilder.buildSequence(
            items: interleavedTimeline,
            compiledMarkdownByID: [:],
            baseDirectoryURL: nil,
            canRetry: true
        )
        let footers = built.blocks.filter {
            if case .assistantFooter = $0.kind { return true }
            return false
        }
        #expect(footers.count == 1)
        #expect(footers[0].messageID == interleavedTimeline[3].id)
    }

    @Test("LocalEnvironmentStore resolves precedence, isolates internal commands, formats envp, builds login shell commands, and updates Settings count without an active runtime")
    @MainActor
    func localEnvironmentResolutionAndSettingsBinding() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-local-env-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let envStore = LocalEnvironmentStore(
            storageURL: LocalEnvironmentStore.defaultStorageURL(baseDirectory: dir)
        )
        #expect(envStore.storageURL.lastPathComponent == "container_environment.json")

        let pathEntry = try envStore.upsert(name: "PATH", value: "/opt/custom/bin:/usr/bin:/bin")
        let termEntry = try envStore.upsert(name: "TERM", value: "screen-256color")
        _ = try envStore.upsert(name: "FOO", value: "global")
        _ = try envStore.upsert(name: "DISABLED_VAR", value: "hidden", isEnabled: false)

        // 1. Precedence: commonDefaultEnvironment < runtimeDefaults < enabledEnvironment < overrides
        let resolved = envStore.resolveEnvironment(
            runtimeDefaults: [
                "PATH": "/var/harness/bin:/usr/bin:/bin",
                "GOMAXPROCS": "2",
            ],
            overrides: [
                "FOO": "override",
                "COLORTERM": "truecolor",
                "bad-key": "drop",
                "LD_PRELOAD": "/tmp/evil.so",
                "NUL_VAL": "abc\0def",
            ],
            includeUserEntries: true
        )
        #expect(resolved["HOME"] == "/root")
        #expect(resolved["USER"] == "root")
        #expect(resolved["LANG"] == "C.UTF-8")
        #expect(resolved["LC_ALL"] == "C.UTF-8")
        #expect(resolved["GOMAXPROCS"] == "2")
        #expect(resolved["PATH"] == "/opt/custom/bin:/usr/bin:/bin")
        #expect(resolved["TERM"] == "screen-256color")
        #expect(resolved["FOO"] == "override")
        #expect(resolved["COLORTERM"] == "truecolor")
        #expect(resolved["DISABLED_VAR"] == nil)
        #expect(resolved["bad-key"] == nil)
        #expect(resolved["LD_PRELOAD"] == nil)
        #expect(resolved["NUL_VAL"] == nil)

        // 2. Internal command isolation excludes user-configured entries completely.
        let isolated = envStore.resolveEnvironment(
            runtimeDefaults: ["PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"],
            overrides: [:],
            includeUserEntries: false
        )
        #expect(isolated["PATH"] == "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
        #expect(isolated["TERM"] == "xterm-256color")
        #expect(isolated["FOO"] == nil)

        // 3. formatEnvp sorts deterministically by key.
        let envp = LocalEnvironmentStore.formatEnvp(["Z_KEY": "2", "A_KEY": "1"])
        #expect(envp == ["A_KEY=1", "Z_KEY=2"])

        // 4. loginShellCommand handles empty PATH and POSIX single-quote escaping per dialect.
        #expect(LocalEnvironmentStore.loginShellCommand(dialect: .bash, resolvedPATH: nil) == ["/bin/bash", "-l"])
        #expect(LocalEnvironmentStore.loginShellCommand(dialect: .busyboxAsh, resolvedPATH: "") == ["/bin/sh", "-l"])
        #expect(LocalEnvironmentStore.loginShellCommand(dialect: .zsh, resolvedPATH: nil) == ["/bin/zsh", "-l"])

        let bashCmd = LocalEnvironmentStore.loginShellCommand(
            dialect: .bash,
            resolvedPATH: "/opt/o'ne/bin:/usr/bin"
        )
        #expect(bashCmd.count == 3)
        #expect(bashCmd[0] == "/bin/bash")
        #expect(bashCmd[1] == "-c")
        #expect(bashCmd[2].contains("export PATH='/opt/o'\\''ne/bin:/usr/bin'"))
        #expect(bashCmd[2].hasSuffix("exec /bin/bash -i"))

        let ashCmd = LocalEnvironmentStore.loginShellCommand(
            dialect: .busyboxAsh,
            resolvedPATH: "/var/harness/bin:/usr/bin"
        )
        #expect(ashCmd.count == 3)
        #expect(ashCmd[0] == "/bin/sh")
        #expect(ashCmd[1] == "-c")
        #expect(ashCmd[2].contains("export PATH='/var/harness/bin:/usr/bin'"))
        #expect(ashCmd[2].hasSuffix("exec /bin/sh -i"))

        // 5. SettingsAndDiagnosticsViewModel tracks live enabled count even when runtime is nil.
        let container = try AppContainer(
            baseDirectory: dir,
            secretVault: TestInMemorySecretVault(),
            runtime: nil,
            attachFatalSignalRecorder: false,
            localEnvironmentStore: envStore
        )
        let settingsVM = SettingsAndDiagnosticsViewModel(container: container)
        #expect(settingsVM.enabledLocalEnvironmentCount == 3)

        try envStore.setEnabled(false, for: termEntry.id)
        try envStore.delete(id: pathEntry.id)
        for _ in 0..<20 where settingsVM.enabledLocalEnvironmentCount != 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(settingsVM.enabledLocalEnvironmentCount == 1)

        await container.shutdown()
    }
}
