import CoreGraphics
import Foundation
import ImageIO
@testable import MiniAgentCore
import MiniRuntimeSPI
import MiniRuntimeTesting
import PDFKit
import SQLite3
import Testing
import UniformTypeIdentifiers
import os

// MARK: - Test Helpers (Real PNG / PDF Generators & Counting Byte Source)

private enum MultimodalTestFixtures {
    static func makeSolidPNG(width: Int, height: Int, alpha: CGFloat = 1.0) -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo: UInt32 = alpha < 1.0
            ? CGImageAlphaInfo.premultipliedLast.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        ctx.setFillColor(red: 0.15, green: 0.45, blue: 0.85, alpha: alpha)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 0.95, green: 0.30, blue: 0.20, alpha: alpha)
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        let cgImage = ctx.makeImage()!

        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cgImage, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    static func makeSimplePDF(text: String) -> Data {
        let mutable = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = CGDataConsumer(data: mutable)!
        let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        ctx.beginPDFPage(nil)
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(mediaBox)
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let attr = NSAttributedString(
            string: text,
            attributes: [.font: font]
        )
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textPosition = CGPoint(x: 24, y: 720)
        CTLineDraw(line, ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        return mutable as Data
    }

    static func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-multimodal-tests-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

private final class CountingByteSource: AttachmentByteSource, Sendable {
    private let files: OSAllocatedUnfairLock<[String: Data]>
    private let readCounts: OSAllocatedUnfairLock<[String: Int]>

    init(files: [String: Data]) {
        self.files = OSAllocatedUnfairLock(initialState: files)
        self.readCounts = OSAllocatedUnfairLock(initialState: [:])
    }

    func setData(_ data: Data, for path: String) {
        files.withLock { $0[path] = data }
    }

    func readCount(for path: String) -> Int {
        readCounts.withLock { $0[path] ?? 0 }
    }

    func readBytes(at path: String, maxBytes: Int) async throws -> Data {
        readCounts.withLock { $0[path, default: 0] += 1 }
        guard let data = files.withLock({ $0[path] }) else {
            throw AttachmentByteSourceError.fileNotFound(path: path)
        }
        if data.count > maxBytes {
            throw AttachmentByteSourceError.fileTooLarge(
                path: path,
                actualBytes: Int64(data.count),
                maxBytes: Int64(maxBytes)
            )
        }
        return data
    }
}

// MARK: - Multimodal Architecture Test Suite

@Suite("Multimodal Ingest, Cache, Providers, Tools, PureChat & ACP")
struct MultimodalPipelineTests {

    @Test("AttachmentIngestor normalizes oversized opaque PNG to <=1568px JPEG and preserves small alpha PNG")
    func imageNormalizationAndMagicSniffing() throws {
        // 1. Oversized opaque PNG (2400x1600) -> downsampled to <=1568px preserving 3:2 ratio, JPEG output.
        let largeOpaque = MultimodalTestFixtures.makeSolidPNG(width: 2_400, height: 1_600, alpha: 1.0)
        // Deliberately use wrong `.txt` extension to verify magic-byte sniffing wins over extension.
        let desc = AttachmentIngestor.inspect(data: largeOpaque, path: "/tmp/disguised.txt")
        #expect(desc.kind == .image)
        #expect(desc.mimeType == "image/png")
        #expect(desc.pixelWidth == 2_400)
        #expect(desc.pixelHeight == 1_600)
        #expect(desc.sha256 != nil)

        let normalized = try AttachmentIngestor.normalizeImage(from: largeOpaque, profile: .standard, sourcePath: desc.path)
        #expect(normalized.mimeType == "image/jpeg")
        #expect((normalized.width ?? 0) == 1_568)
        #expect((normalized.height ?? 0) >= 1_040 && (normalized.height ?? 0) <= 1_050)
        #expect(!normalized.dataBase64.isEmpty)

        // 2. Small alpha PNG (128x128) -> preserves PNG transparency.
        let smallAlpha = MultimodalTestFixtures.makeSolidPNG(width: 128, height: 128, alpha: 0.5)
        let alphaNormalized = try AttachmentIngestor.normalizeImage(from: smallAlpha, profile: .standard)
        #expect(alphaNormalized.mimeType == "image/png")
        #expect(alphaNormalized.width == 128)
        #expect(alphaNormalized.height == 128)
    }

    @Test("ContentAddressedMediaCache achieves zero re-reads on cache hit, byte-stable base64, and detects overwritten disk files")
    func contentAddressedCacheAndStalenessCheck() async throws {
        let dir = try MultimodalTestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgA = MultimodalTestFixtures.makeSolidPNG(width: 400, height: 300)
        let imgB = MultimodalTestFixtures.makeSolidPNG(width: 300, height: 400)
        let path = "/var/harness/attachments/s1/chart.png"
        let descriptorA = AttachmentIngestor.inspect(data: imgA, path: path)

        let byteSource = CountingByteSource(files: [path: imgA])
        let cache = ContentAddressedMediaCache(
            configuration: ContentAddressedMediaCache.Configuration(diskDirectory: dir)
        )
        let pipeline = MultimodalContextPipeline(mediaCache: cache)

        // First materialization reads byte source once and populates disk+memory cache.
        let first = await pipeline.materialize(
            entries: [.userTurn(text: "Check chart", attachments: [descriptorA])],
            mode: .agentWorkspace(),
            policy: MultimodalPolicy(capabilities: .standardMultimodal),
            byteSource: byteSource
        )
        #expect(byteSource.readCount(for: path) == 1)

        // Second materialization hits cache with ZERO byteSource reads and byte-identical base64.
        let second = await pipeline.materialize(
            entries: [.userTurn(text: "Check chart", attachments: [descriptorA])],
            mode: .agentWorkspace(),
            policy: MultimodalPolicy(capabilities: .standardMultimodal),
            byteSource: byteSource
        )
        #expect(byteSource.readCount(for: path) == 1)
        #expect(first == second)

        // If cache is cleared and the file at `path` was overwritten in-place with different content (`imgB`),
        // SHA-256 verification must refuse to inject the mismatched image into the earlier turn.
        await cache.clearAll()
        byteSource.setData(imgB, for: path)

        let third = await pipeline.materialize(
            entries: [.userTurn(text: "Check chart", attachments: [descriptorA])],
            mode: .agentWorkspace(),
            policy: MultimodalPolicy(capabilities: .standardMultimodal),
            byteSource: byteSource
        )
        let hasImageBlock = third.flatMap(\.blocks).contains {
            if case .image = $0 { return true }
            return false
        }
        let allText = third.flatMap(\.blocks).compactMap { block -> String? in
            if case .text(let s) = block { return s }
            return nil
        }.joined(separator: "\n")
        #expect(!hasImageBlock)
        #expect(allText.contains("was later modified"))
    }

    @Test("All three LLM providers encode user media & tool images cleanly, and OpenAI Chat coalesces tool-image proxy with volatile tail")
    func threeProviderWireSerialization() throws {
        let sampleImage = LLMImageContent(
            mimeType: "image/jpeg",
            dataBase64: "AAAA",
            width: 640,
            height: 480,
            sourcePath: "/workspaces/app/plot.jpg"
        )
        let samplePDF = LLMDocumentContent(
            filename: "spec.pdf",
            mimeType: "application/pdf",
            dataBase64: "JVBERi0=",
            extractedTextFallback: "Fallback PDF text",
            sourcePath: "/var/harness/attachments/s1/spec.pdf"
        )
        let call = ToolCallRecord(callID: "call_1", toolName: "fs_read", argumentsJSON: #"{"path":"plot.jpg"}"#)
        let toolBlock = LLMToolResultBlock(
            callID: "call_1",
            toolName: "fs_read",
            isError: false,
            parts: [.text("Image file: plot.jpg"), .image(sampleImage)]
        )

        let messages: [LLMMessage] = [
            .user(parts: [.text("Analyze these"), .image(sampleImage), .document(samplePDF)]),
            .assistant(text: "", toolCalls: [call]),
            .toolResultBlocks([toolBlock], cacheControl: .ephemeral),
            .user("<runtime_context>\nworking_directory: /workspaces/app\n</runtime_context>"),
        ]

        let request = LLMRequest(
            sessionID: SessionID(),
            epochIndex: 0,
            modelID: "test-model",
            systemBlocks: [LLMSystemBlock(text: "System", cacheControl: .ephemeral)],
            tools: [],
            messages: messages,
            staticPrefixFingerprint: "fp"
        )

        // 1. Anthropic Messages API: user has image+document; tool_result has array content [text, image].
        let anthConfig = LLMEndpointConfiguration(
            providerID: "anth",
            protocolKind: .anthropicMessages,
            baseURL: URL(string: "https://api.anthropic.com")!,
            modelID: "claude-sonnet-4-5",
            apiKeySecretKey: "k"
        )
        let anthData = try AnthropicProvider.buildRequestBodyData(request: request, configuration: anthConfig)
        let anthJSON = try JSONDecoder().decode(JSONValue.self, from: anthData)
        guard case .object(let anthRoot) = anthJSON,
              case .array(let anthMsgs) = anthRoot["messages"] else {
            Issue.record("Expected Anthropic messages array")
            return
        }
        // User turn 0 carries text + image + document.
        if case .object(let m0) = anthMsgs[0], case .array(let blocks0) = m0["content"] {
            let types = blocks0.compactMap { b -> String? in
                if case .object(let o) = b, case .string(let t) = o["type"] { return t }
                return nil
            }
            #expect(types == ["text", "image", "document"])
        } else {
            Issue.record("Expected Anthropic user content blocks")
        }
        // Merged tool_result + trailing user turn 2 has tool_result with array content containing image + cache_control.
        if case .object(let m2) = anthMsgs[2], case .array(let blocks2) = m2["content"],
           case .object(let toolResultObj) = blocks2[0],
           case .array(let toolParts) = toolResultObj["content"] {
            #expect(toolResultObj["type"] == .string("tool_result"))
            #expect(toolResultObj["cache_control"] != nil)
            #expect(toolParts.count == 2)
        } else {
            Issue.record("Expected Anthropic multimodal tool_result array")
        }

        // 2. OpenAI Responses API: input_image + input_file + function_call_output array.
        let respConfig = LLMEndpointConfiguration(
            providerID: "resp",
            protocolKind: .openAIResponses,
            baseURL: URL(string: "https://api.openai.com")!,
            modelID: "gpt-4o",
            apiKeySecretKey: "k"
        )
        let respData = try OpenAIResponsesProvider.buildRequestBodyData(request: request, configuration: respConfig)
        let respJSON = try JSONDecoder().decode(JSONValue.self, from: respData)
        guard case .object(let respRoot) = respJSON,
              case .array(let respInput) = respRoot["input"] else {
            Issue.record("Expected Responses input array")
            return
        }
        if case .object(let firstMsg) = respInput[0], case .array(let content0) = firstMsg["content"] {
            let types = content0.compactMap { b -> String? in
                if case .object(let o) = b, case .string(let t) = o["type"] { return t }
                return nil
            }
            #expect(types == ["input_text", "input_image", "input_file"])
        } else {
            Issue.record("Expected Responses user input parts")
        }
        let fnOutput = respInput.first { item in
            if case .object(let o) = item, o["type"] == .string("function_call_output") { return true }
            return false
        }
        if case .object(let fnObj) = fnOutput, case .array(let outArr) = fnObj["output"] {
            #expect(outArr.count == 2)
        } else {
            Issue.record("Expected Responses function_call_output array with input_image")
        }

        // 3. OpenAI Chat Completions API: tool message stays strictly string; tool image + trailing volatile tail
        //    coalesce into ONE single `role: "user"` message (never two consecutive user messages!).
        let chatConfig = LLMEndpointConfiguration(
            providerID: "chat",
            protocolKind: .openAIChatCompletions,
            baseURL: URL(string: "https://api.openai.com")!,
            modelID: "gpt-4o",
            apiKeySecretKey: "k"
        )
        let chatData = try OpenAICompatibleProvider.buildRequestBodyData(request: request, configuration: chatConfig)
        let chatJSON = try JSONDecoder().decode(JSONValue.self, from: chatData)
        guard case .object(let chatRoot) = chatJSON,
              case .array(let chatMsgs) = chatRoot["messages"] else {
            Issue.record("Expected Chat Completions messages array")
            return
        }
        let roles = chatMsgs.compactMap { m -> String? in
            if case .object(let o) = m, case .string(let r) = o["role"] { return r }
            return nil
        }
        #expect(roles == ["system", "user", "assistant", "tool", "user"])

        // Verify role: "tool" content is strictly string.
        if case .object(let toolMsg) = chatMsgs[3] {
            if case .string(let s) = toolMsg["content"] {
                #expect(s.contains("Image file: plot.jpg"))
            } else {
                Issue.record("OpenAI Chat tool message content must remain a string")
            }
        }
        // Verify trailing coalesced user message contains BOTH the injected image_url AND `<runtime_context>`.
        if case .object(let tailUser) = chatMsgs[4], case .array(let parts) = tailUser["content"] {
            let hasImageURL = parts.contains { part in
                if case .object(let o) = part, o["type"] == .string("image_url") { return true }
                return false
            }
            let hasRuntimeTail = parts.contains { part in
                if case .object(let o) = part, case .string(let t) = o["text"], t.contains("<runtime_context>") {
                    return true
                }
                return false
            }
            #expect(hasImageURL)
            #expect(hasRuntimeTail)
        } else {
            Issue.record("Expected coalesced trailing multimodal user message in Chat Completions")
        }
    }

    @Test("FSReadTool visually reads images while rejecting non-image binary files, and ContextEngine triggers discrete visual Epoch Compaction")
    func fsReadImageAndDiscreteVisualCompaction() async throws {
        let dir = try MultimodalTestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let layout = WorkspaceStorageLayout(baseDirectory: dir)
        try layout.ensureBaseDirectoriesExist()
        let runtime = InMemoryMockRuntime()
        try await runtime.boot()

        let store = try SessionStore(databaseURL: dir.appendingPathComponent("sessions.sqlite"))
        let planStore = PlanStore(sessionStore: store)
        let processRegistry = BackgroundProcessRegistry()
        let hookPipeline = AgentHookPipeline()
        let fileEditGuard = FileEditGuard(layout: layout)
        let session = try await store.createSession(title: "Vision Test")
        let runtimeCtx = RuntimeSessionContext(sessionID: session.sessionID, workingDirectory: "/workspaces/default")
        let fs = runtime.fileSystem(for: runtimeCtx)

        let png1 = MultimodalTestFixtures.makeSolidPNG(width: 200, height: 100)
        let png2 = MultimodalTestFixtures.makeSolidPNG(width: 220, height: 110)
        let png3 = MultimodalTestFixtures.makeSolidPNG(width: 240, height: 120)
        try await fs.writeFile(png1, at: "/workspaces/default/a.png", createIntermediateDirectories: true)
        try await fs.writeFile(png2, at: "/workspaces/default/b.png", createIntermediateDirectories: true)
        try await fs.writeFile(png3, at: "/workspaces/default/c.png", createIntermediateDirectories: true)
        try await fs.writeFile(Data([0x00, 0x01, 0x02, 0x03]), at: "/workspaces/default/raw.bin", createIntermediateDirectories: true)

        // 1. FSReadTool returns structured AttachmentDescriptor for PNG and rejects non-image `.bin`.
        let fsRead = FSReadTool()
        let invCtx = ToolInvocationContext(
            sessionID: session.sessionID,
            turnID: UUID(),
            callID: "c_img",
            runtimeContext: runtimeCtx,
            runtime: runtime,
            fileSystem: fs,
            sessionStore: store,
            fileEditGuard: fileEditGuard,
            planStore: planStore,
            processRegistry: processRegistry
        )
        let imgPayload = try await fsRead.execute(argumentsJSON: #"{"path":"a.png"}"#, context: invCtx)
        #expect(imgPayload.attachments.count == 1)
        #expect(imgPayload.attachments[0].kind == .image)
        #expect(imgPayload.attachments[0].pixelWidth == 200)
        #expect(imgPayload.attachments[0].pixelHeight == 100)
        #expect(imgPayload.attachments[0].sha256 != nil)

        do {
            _ = try await fsRead.execute(argumentsJSON: #"{"path":"raw.bin"}"#, context: invCtx)
            Issue.record("Expected binary_file error for raw.bin")
        } catch let err as ModelRecoverableError {
            #expect(err.code == "binary_file")
        }

        // 2. ContextEngine triggers discrete Epoch Compaction when images exceed `maxImagesPerEpoch = 2`.
        let d1 = AttachmentIngestor.inspect(data: png1, path: "/workspaces/default/a.png")
        let d2 = AttachmentIngestor.inspect(data: png2, path: "/workspaces/default/b.png")
        let d3 = AttachmentIngestor.inspect(data: png3, path: "/workspaces/default/c.png")

        _ = try await store.append(.userTurn(UserTurnEvent(text: "Turn 1", attachments: [d1])), to: session.sessionID)
        _ = try await store.append(.assistantTurn(AssistantTurnEvent(text: "Saw 1", modelID: "m", finishReason: .stop)), to: session.sessionID)
        _ = try await store.append(.userTurn(UserTurnEvent(text: "Turn 2", attachments: [d2])), to: session.sessionID)
        _ = try await store.append(.assistantTurn(AssistantTurnEvent(text: "Saw 2", modelID: "m", finishReason: .stop)), to: session.sessionID)
        _ = try await store.append(.userTurn(UserTurnEvent(text: "Turn 3", attachments: [d3])), to: session.sessionID)

        let contextEngine = ContextEngine(
            sessionStore: store,
            planStore: planStore,
            processRegistry: processRegistry,
            hookPipeline: hookPipeline,
            configuration: ContextEngineConfiguration(
                contextWindowTokens: 128_000,
                autoCompactionEnabled: true,
                maxImagesPerEpoch: 2
            )
        )

        let assembly = try await contextEngine.assembleRequest(
            sessionID: session.sessionID,
            turnID: UUID(),
            modelID: "m",
            baseSystemPrompt: "System",
            runtimeDescriptor: runtime.descriptor,
            tools: [],
            workingDirectory: "/workspaces/default",
            fileSystem: fs,
            providerCapabilities: .standardMultimodal
        )
        #expect(assembly.compactionPerformed != nil)
        #expect(assembly.epochIndex == 1)
        // Only the preserved latest turn's image remains materialized after discrete compaction.
        let imageBlocks = assembly.request.messages.flatMap(\.blocks).filter {
            if case .image = $0 { return true }
            return false
        }
        #expect(imageBlocks.count == 1)

        // 3. When `supportsVision == false`, images degrade cleanly to text notices.
        let textOnlyAssembly = try await contextEngine.assembleRequest(
            sessionID: session.sessionID,
            turnID: UUID(),
            modelID: "deepseek-chat",
            baseSystemPrompt: "System",
            runtimeDescriptor: runtime.descriptor,
            tools: [],
            workingDirectory: "/workspaces/default",
            fileSystem: fs,
            providerCapabilities: .textOnly
        )
        let textOnlyImages = textOnlyAssembly.request.messages.flatMap(\.blocks).filter {
            if case .image = $0 { return true }
            return false
        }
        #expect(textOnlyImages.isEmpty)
    }

    @Test("PureChatStore migrates legacy schema without attachments_json, supports multimodal PureChatEngine, and rewrites URIs on fork")
    func pureChatMigrationMultimodalAndFork() async throws {
        let dir = try MultimodalTestFixtures.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("pure_chats.sqlite")
        // 1. Create a pre-multimodal database WITHOUT `attachments_json` column to verify idempotent ALTER TABLE migration.
        var rawHandle: OpaquePointer?
        #expect(sqlite3_open_v2(dbURL.path, &rawHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let createLegacySQL = """
            CREATE TABLE pure_chats (
                chat_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                status TEXT NOT NULL DEFAULT 'idle',
                latest_sequence INTEGER NOT NULL DEFAULT 0,
                active_leaf_id TEXT,
                turn_count INTEGER NOT NULL DEFAULT 0,
                last_message_preview TEXT NOT NULL DEFAULT '',
                total_input_tokens INTEGER NOT NULL DEFAULT 0,
                total_output_tokens INTEGER NOT NULL DEFAULT 0,
                total_cached_input_tokens INTEGER NOT NULL DEFAULT 0,
                system_prompt TEXT
            );
            CREATE TABLE pure_chat_messages (
                chat_id TEXT NOT NULL,
                sequence INTEGER NOT NULL,
                message_id TEXT NOT NULL UNIQUE,
                parent_id TEXT,
                role TEXT NOT NULL,
                text TEXT NOT NULL,
                reasoning TEXT,
                reasoning_signature TEXT,
                tool_calls_json TEXT,
                tool_results_json TEXT,
                usage_json TEXT,
                model_id TEXT,
                finish_reason TEXT,
                timestamp REAL NOT NULL,
                PRIMARY KEY (chat_id, sequence)
            );
            CREATE TABLE pure_chat_branch_selections (
                chat_id TEXT NOT NULL,
                parent_key TEXT NOT NULL,
                selected_child_id TEXT NOT NULL,
                PRIMARY KEY (chat_id, parent_key)
            );
            """
        #expect(sqlite3_exec(rawHandle, createLegacySQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close_v2(rawHandle)

        let layout = WorkspaceStorageLayout(baseDirectory: dir)
        let store = try PureChatStore(databaseURL: dbURL)
        let chat = try await store.createChat(title: "Visual Pure Chat")

        // Write an image and a Swift text file into sandbox-isolated `pure_chat_attachments/<chatID>/`.
        let attDir = try layout.ensurePureChatAttachmentsDirectoryExists(for: chat.id.rawValue)
        let pngData = MultimodalTestFixtures.makeSolidPNG(width: 160, height: 120)
        let imgURL = attDir.appendingPathComponent("diagram.png")
        try pngData.write(to: imgURL)
        let imgURI = layout.pureChatAttachmentURI(for: chat.id.rawValue, filename: "diagram.png")
        let imgDesc = AttachmentIngestor.inspect(data: pngData, path: imgURI, filename: "diagram.png")

        let codeData = Data("func greet() -> String { \"hello multimodal\" }\n".utf8)
        let codeURL = attDir.appendingPathComponent("hello.swift")
        try codeData.write(to: codeURL)
        let codeURI = layout.pureChatAttachmentURI(for: chat.id.rawValue, filename: "hello.swift")
        let codeDesc = AttachmentIngestor.inspect(data: codeData, path: codeURI, filename: "hello.swift")

        let mockProvider = MockLLMProvider()
        mockProvider.enqueueText("Looks good!")
        let engine = PureChatEngine(
            chatID: chat.id,
            llmProvider: mockProvider,
            store: store,
            storageLayout: layout
        )

        // Send attachment-only turn (empty text!) to verify both preview generation and inline materialization.
        _ = try await engine.sendPrompt("", attachments: [imgDesc, codeDesc])

        let captured = mockProvider.recordedRequests
        #expect(captured.count == 1)
        let userBlocks = captured[0].messages.first?.blocks ?? []
        let hasImage = userBlocks.contains {
            if case .image(let img) = $0 { return img.width == 160 && img.height == 120 }
            return false
        }
        let userText = userBlocks.compactMap { block -> String? in
            if case .text(let s) = block { return s }
            return nil
        }.joined(separator: "\n")
        #expect(hasImage)
        #expect(userText.contains("<attached_file name=\"hello.swift\""))
        #expect(userText.contains("hello multimodal"))

        // Fork chat and verify `purechat-attachment://<oldID>/` URI is rewritten to `<newID>` while preserving sha256.
        let msgs = try await store.activePathMessages(for: chat.id)
        let forkedID = PureChatID()
        let cloned = try layout.clonePureChatAttachments(from: chat.id.rawValue, to: forkedID.rawValue)
        #expect(cloned)
        _ = try await store.forkChat(from: chat.id, throughMessageID: msgs.last!.id, newChatID: forkedID)
        let forkedMsgs = try await store.activePathMessages(for: forkedID)
        let forkedUser = forkedMsgs.first(where: { $0.role == .user })
        #expect(forkedUser?.attachments.count == 2)
        #expect(forkedUser?.attachments[0].path == layout.pureChatAttachmentURI(for: forkedID.rawValue, filename: "diagram.png"))
        #expect(forkedUser?.attachments[0].sha256 == imgDesc.sha256)

        // Verify URI traversal / symlink escape rejection.
        do {
            _ = try layout.resolvePureChatAttachmentHostURL(for: "purechat-attachment://\(chat.id.uuidString)/../escape.txt")
            Issue.record("Expected pathEscapeDenied for traversal URI")
        } catch let err as RuntimeError {
            if case .pathEscapeDenied = err { } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
    }

    @Test("PDF text extraction works for text PDFs and DirectACPAgentDriver emits ACP v1 image block + resource_link")
    func pdfExtractionAndACPMultimodalBlocks() async throws {
        // 1. PDF extraction fallback for OpenAI Chat Completions (supportsNativePDF == false).
        let pdfBytes = MultimodalTestFixtures.makeSimplePDF(text: "MiniHarness Multimodal Architecture Specification v3")
        let pdfPath = "/var/harness/attachments/s1/arch.pdf"
        let pdfDesc = AttachmentIngestor.inspect(data: pdfBytes, path: pdfPath)
        #expect(pdfDesc.kind == .pdf)
        #expect(pdfDesc.pageCount == 1)

        let byteSource = CountingByteSource(files: [pdfPath: pdfBytes])
        let pipeline = MultimodalContextPipeline()
        let chatCaps = LLMProviderCapabilities(supportsVision: true, supportsNativePDF: false, supportsToolResultImages: false)
        let chatMsgs = await pipeline.materialize(
            entries: [.userTurn(text: "Summarize", attachments: [pdfDesc])],
            mode: .pureChat(),
            policy: MultimodalPolicy(capabilities: chatCaps),
            byteSource: byteSource
        )
        let chatText = chatMsgs.flatMap(\.blocks).compactMap { b -> String? in
            if case .text(let s) = b { return s }
            return nil
        }.joined(separator: "\n")
        #expect(chatText.contains("<attached_pdf"))
        #expect(chatText.contains("Multimodal Architecture Specification"))

        // 1b. Scanned (image-only) PDF automatically rasterizes pages into `.image` blocks for Chat Completions with vision.
        let scannedPDF = MultimodalTestFixtures.makeSimplePDF(text: "")
        let scannedPath = "/var/harness/attachments/s1/scan.pdf"
        let scannedDesc = AttachmentIngestor.inspect(data: scannedPDF, path: scannedPath)
        byteSource.setData(scannedPDF, for: scannedPath)
        let scannedMsgs = await pipeline.materialize(
            entries: [.userTurn(text: "Read scan", attachments: [scannedDesc])],
            mode: .pureChat(),
            policy: MultimodalPolicy(capabilities: chatCaps),
            byteSource: byteSource
        )
        let scannedHasImage = scannedMsgs.flatMap(\.blocks).contains {
            if case .image = $0 { return true }
            return false
        }
        #expect(scannedHasImage)

        // 2. DirectACPAgentDriver emits standard ACP v1 `image` ContentBlock + `resource_link` with mimeType.
        let pngBytes = MultimodalTestFixtures.makeSolidPNG(width: 120, height: 80)
        let imgPath = "/srv/work/screenshot.png"
        let imgDesc = AttachmentIngestor.inspect(data: pngBytes, path: imgPath)
        byteSource.setData(pngBytes, for: imgPath)

        let acpBlocks = await DirectACPAgentDriver.buildPromptBlocks(
            text: "Inspect screenshot",
            attachments: [imgDesc],
            mediaCache: ContentAddressedMediaCache(),
            byteSource: byteSource
        )
        let blockTypes = acpBlocks.compactMap { b -> String? in
            if case .object(let o) = b, case .string(let t) = o["type"] { return t }
            return nil
        }
        #expect(blockTypes == ["text", "image", "resource_link"])
    }

    @Test("UserTurnEvent decodes legacy bare-string attachments array seamlessly")
    func legacyUserTurnEventBackwardCompatibility() throws {
        let legacyJSON = #"{"text":"Old turn","attachments":["/var/harness/attachments/s1/old.png"]}"#
        let decoded = try JSONDecoder().decode(UserTurnEvent.self, from: Data(legacyJSON.utf8))
        #expect(decoded.text == "Old turn")
        #expect(decoded.attachments.count == 1)
        #expect(decoded.attachments[0].path == "/var/harness/attachments/s1/old.png")
        #expect(decoded.attachments[0].kind == .image)
        #expect(decoded.attachments[0].mimeType == "image/png")
    }
}
