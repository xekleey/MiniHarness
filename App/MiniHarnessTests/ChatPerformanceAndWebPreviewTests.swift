import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import Testing
import UIKit
@testable import MiniHarness

@Suite("Chat Performance & Web Preview Tests")
struct ChatPerformanceAndWebPreviewTests {
    @Test("MarkdownBlockCompiler parses GFM tables, short separators, <br>, syntax highlighting, and HTML/SVG blocks")
    @MainActor
    func parsesTablesAndDetectsHTMLSVG() {
        let compiler = MarkdownBlockCompiler.shared
        compiler.removeAll()

        let md = """
        # Summary

        | Feature | Status | Notes |
        | - | :---: | ---: |
        | UICollectionView | Ready | 120Hz<br>Zero jitter |
        | WebPreview | `a | b` | External HTTP(S) |

        Inline `<br>` stays literal.

        ```html
        <!DOCTYPE html>
        <html><body><h1>Hello</h1><br/></body></html>
        ```
        """

        let blocks = compiler.compileSync(raw: md, idPrefix: "msg-1", baseURL: nil, cacheResult: true)

        // Verify heading, GFM table with alignments, paragraph, and HTML code block.
        let tableModel = blocks.compactMap { block -> CompiledTableModel? in
            if case .table(_, let model) = block { return model }
            return nil
        }.first
        #expect(tableModel != nil)
        #expect(tableModel?.columns == [.left, .center, .right])
        #expect(tableModel?.headerCells.count == 3)
        #expect(tableModel?.bodyRows.count == 2)
        #expect(tableModel?.bodyRows[0][2].string.contains("120Hz\nZero jitter") == true)

        // Verify deterministic TableColumnPlanner calculates valid layout for both narrow & wide viewports.
        if let tableModel {
            let planned = TableColumnPlanner.plan(for: tableModel, containerWidth: 340)
            #expect(planned.columnWidths.count == 3)
            #expect(planned.totalHeight > 60)
        }

        // Inline code preserves literal `<br>`
        let paragraphTexts = blocks.compactMap { block -> String? in
            if case .richText(_, let text, .paragraph) = block { return text.string }
            return nil
        }
        #expect(paragraphTexts.contains { $0.contains("Inline <br> stays literal.") })

        // Code block detects HTML preview & preserves literal `<br/>`
        let htmlBlock = blocks.compactMap { block -> (String?, String, CodeBlockPreviewDetector.Kind?)? in
            if case .codeBlock(_, let lang, let code, _, let previewKind) = block {
                return (lang, code, previewKind)
            }
            return nil
        }.first
        #expect(htmlBlock?.0 == "html")
        #expect(htmlBlock?.1.contains("<br/>") == true)
        #expect(htmlBlock?.2 == .html)

        // Language tag detection
        #expect(CodeBlockPreviewDetector.detect(language: "html", code: "<div>Hi</div>") == .html)
        #expect(CodeBlockPreviewDetector.detect(language: "HTM", code: "<p>Test</p>") == .html)
        #expect(CodeBlockPreviewDetector.detect(language: "svg", code: "<svg></svg>") == .svg)

        // Content prefix detection without language tag
        #expect(CodeBlockPreviewDetector.detect(language: nil, code: "<!doctype html><html><body>hi</body></html>") == .html)
        #expect(CodeBlockPreviewDetector.detect(language: nil, code: "<svg viewBox=\"0 0 100 100\"><circle cx=\"50\" cy=\"50\" r=\"40\"/></svg>") == .svg)

        // Non-web code stays nil
        #expect(CodeBlockPreviewDetector.detect(language: "swift", code: "let x = 1") == nil)
        #expect(CodeBlockPreviewDetector.detect(language: nil, code: "print('hello')") == nil)
    }

    @Test("MarkdownBlockCompiler caches documents, splits streaming blocks incrementally, and isolates LiveStreamChannel")
    @MainActor
    func cachesMarkdownDocumentsAndIncrementalStreaming() {
        let compiler = MarkdownBlockCompiler.shared
        compiler.removeAll()

        let doc = "First **bold** paragraph with $E = mc^2$.\n\nSecond `code` paragraph."
        let first = compiler.compileSync(raw: doc, idPrefix: "doc", baseURL: nil, cacheResult: true)
        let second = compiler.compileSync(raw: doc, idPrefix: "doc", baseURL: nil, cacheResult: true)
        #expect(first == second)
        #expect(first.count == 2)

        // StreamingMarkdownSplitter freezes completed chunks and keeps open code fences intact
        let streamingMD = """
        First paragraph done.

        ```swift
        let a = 1
        ```

        ```python
        def in_progress():
            return 42
        """
        let split = StreamingMarkdownSplitter.split(streamingMD)
        #expect(split.committedChunks.count == 2)
        #expect(split.committedChunks[0] == "First paragraph done.")
        #expect(split.committedChunks[1].contains("let a = 1"))
        #expect(split.activeTailChunk.contains("def in_progress():"))

        // CodeSyntaxHighlighter preserves full text and applies syntax colors
        let highlighted = CodeSyntaxHighlighter.highlight(code: "let value = 42 // note", language: "swift")
        #expect(highlighted.string == "let value = 42 // note")

        // LiveStreamChannel delivers updates cleanly to observers
        let channel = LiveStreamChannel()
        var receivedCount = 0
        let token = channel.observe { _ in receivedCount += 1 }
        defer { channel.removeObserver(token) }

        let sessionID = SessionID()
        let delta = StreamingTurnState(
            turnID: UUID(),
            stepIndex: 0,
            accumulatedText: "Streaming token",
            accumulatedReasoning: "",
            activeToolCalls: [],
            latestUsage: nil
        )
        if let item = SessionTimelineProjector.buildStreamingItem(from: delta, timestamp: Date()) {
            let snap = LiveStreamChannel.Snapshot(
                sessionID: sessionID,
                turnID: delta.turnID,
                stepIndex: 0,
                startedAt: Date(),
                item: item,
                latestUsage: nil
            )
            channel.publish(snap)
            channel.publish(snap) // duplicate suppressed
            #expect(receivedCount == 1)
            channel.publish(nil)
            #expect(receivedCount == 2)
        } else {
            Issue.record("Expected streaming item")
        }

        // Document normalizer wraps standalone SVG & fragments while leaving full HTML untouched
        let wrappedSVG = WebDocumentNormalizer.normalize(source: "<svg><circle r=\"10\"/></svg>", kind: .svg)
        #expect(wrappedSVG.contains("<!DOCTYPE html>"))
        #expect(wrappedSVG.contains("<svg><circle r=\"10\"/></svg>"))
        #expect(wrappedSVG.contains("svg:not([width])"))

        let wrappedFragment = WebDocumentNormalizer.normalize(source: "<h1>Fragment</h1>", kind: .html)
        #expect(wrappedFragment.contains("<!DOCTYPE html>"))
        #expect(wrappedFragment.contains("viewport"))
        #expect(wrappedFragment.contains("<h1>Fragment</h1>"))

        let fullHTML = "<!DOCTYPE html><html><body>OK</body></html>"
        #expect(WebDocumentNormalizer.normalize(source: fullHTML, kind: .html) == fullHTML)
    }

    @Test("SessionTimelineProjector isolates persisted items from streaming deltas")
    @MainActor
    func isolatesPersistedItemsFromStreaming() throws {
        let sessionID = SessionID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let events: [SessionEventEnvelope] = [
            SessionEventEnvelope(
                sequence: 1,
                id: UUID(),
                sessionID: sessionID,
                turnID: nil,
                timestamp: t0,
                payload: .userTurn(UserTurnEvent(text: "Build an animation", attachments: []))
            ),
            SessionEventEnvelope(
                sequence: 2,
                id: UUID(),
                sessionID: sessionID,
                turnID: nil,
                timestamp: t0.addingTimeInterval(2),
                payload: .assistantTurn(
                    AssistantTurnEvent(
                        text: "Sure, creating demo.html",
                        reasoning: nil,
                        toolCalls: [],
                        usage: nil,
                        modelID: "gpt-4o",
                        finishReason: .stop
                    )
                )
            ),
        ]

        let persisted1 = SessionTimelineProjector.buildPersistedConversationItems(events: events)
        let persisted2 = SessionTimelineProjector.buildPersistedConversationItems(events: events)
        #expect(persisted1 == persisted2)
        #expect(persisted1.count == 2)

        let turnID = UUID()
        let fixedStart = t0.addingTimeInterval(10)
        let delta1 = StreamingTurnState(
            turnID: turnID,
            stepIndex: 0,
            accumulatedText: "Hello",
            accumulatedReasoning: "",
            activeToolCalls: [],
            latestUsage: nil
        )
        let delta2 = StreamingTurnState(
            turnID: turnID,
            stepIndex: 0,
            accumulatedText: "Hello world",
            accumulatedReasoning: "",
            activeToolCalls: [],
            latestUsage: nil
        )

        let streamItem1 = SessionTimelineProjector.buildStreamingItem(from: delta1, timestamp: fixedStart)
        let streamItem2 = SessionTimelineProjector.buildStreamingItem(from: delta2, timestamp: fixedStart)
        #expect(streamItem1 != nil)
        #expect(streamItem2 != nil)
        #expect(streamItem1?.id == streamItem2?.id)
        #expect(streamItem1 != streamItem2)

        // Empty StreamingTurnState must NEVER fabricate a ghost streaming assistant message.
        let emptyStream = StreamingTurnState(turnID: turnID, stepIndex: 0)
        #expect(SessionTimelineProjector.buildStreamingItem(from: emptyStream, timestamp: fixedStart) == nil)

        // Streaming tool calls render directly as live `.toolGroup` cards (zero "Preparing..." placeholder)
        // and extract live path/command summaries even from incomplete streaming JSON.
        let streamingWrite = StreamingTurnState(
            turnID: turnID,
            stepIndex: 0,
            accumulatedText: "",
            accumulatedReasoning: "",
            activeToolCalls: [
                ToolCallRecord(
                    callID: "c_write",
                    toolName: "write_file",
                    argumentsJSON: #"{"path":"/workspaces/demo/app.py","content":"import sys\nprint(\"hi"#
                ),
                ToolCallRecord(
                    callID: "c_shell",
                    toolName: "shell_exec",
                    argumentsJSON: #"{"command":"ls -la /workspaces"#
                ),
            ],
            latestUsage: nil
        )
        let streamToolItem = try #require(SessionTimelineProjector.buildStreamingItem(from: streamingWrite, timestamp: fixedStart))
        let toolBlocks = ChatTimelineBlockBuilder.blocks(
            for: streamToolItem,
            compiledMarkdown: [],
            baseDirectoryURL: nil,
            canRetry: false,
            isReasoningExpanded: false,
            isFirstInTranscript: false
        )
        #expect(toolBlocks.count == 1)
        if case .toolGroup(let entries) = toolBlocks.first?.kind {
            #expect(entries.count == 2)
            #expect(entries[0].isPending)
            #expect(entries[1].isPending)
            #expect(ToolGroupBlockCell.displayTitle(for: entries[0].toolName) == String(localized: "Write"))
            #expect(ToolGroupBlockCell.presentationSummary(for: entries[0]) == "demo/app.py")
            #expect(ToolGroupBlockCell.displayTitle(for: entries[1].toolName) == String(localized: "Shell"))
            #expect(ToolGroupBlockCell.presentationSummary(for: entries[1]) == "$ ls -la /workspaces")
        } else {
            Issue.record("Expected direct .toolGroup block for streaming tool calls")
        }
    }

    @Test("ResourceURLResolver classifies .html, .htm, and .svg as web-previewable with scoped read root")
    func classifiesWebPreviewableResources() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-web-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let layout = WorkspaceStorageLayout(baseDirectory: tempRoot)
        try layout.ensureBaseDirectoriesExist()

        let demoDir = layout.workspacesDirectory
            .appendingPathComponent("demo", isDirectory: true)
            .appendingPathComponent("public", isDirectory: true)
        try FileManager.default.createDirectory(at: demoDir, withIntermediateDirectories: true)

        let htmlFile = demoDir.appendingPathComponent("index.html")
        let svgFile = demoDir.appendingPathComponent("chart.svg")
        let swiftFile = demoDir.appendingPathComponent("App.swift")
        try "<h1>Hi</h1>".write(to: htmlFile, atomically: true, encoding: .utf8)
        try "<svg></svg>".write(to: svgFile, atomically: true, encoding: .utf8)
        try "let a = 1".write(to: swiftFile, atomically: true, encoding: .utf8)

        let resolver = ResourceURLResolver(layout: layout)
        let ctx = RuntimeSessionContext(sessionID: SessionID(), workingDirectory: "/workspaces/demo")

        let resolvedHTML = try resolver.resolve(path: "/workspaces/demo/public/index.html", in: ctx)
        let resolvedSVG = try resolver.resolve(path: "/workspaces/demo/public/chart.svg", in: ctx)
        let resolvedSwift = try resolver.resolve(path: "/workspaces/demo/public/App.swift", in: ctx)

        #expect(resolvedHTML.isWebPreviewable)
        #expect(resolvedSVG.isWebPreviewable)
        #expect(!resolvedSwift.isWebPreviewable)
        #expect(resolvedSVG.kind == ResolvedResourceKind.codeOrText(languageHint: "svg"))

        let expectedWorkspaceRoot = layout.workspacesDirectory
            .appendingPathComponent("demo", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        #expect(resolvedHTML.webPreviewReadAccessRoot.resolvingSymlinksInPath().standardizedFileURL.path == expectedWorkspaceRoot)
    }

    @Test("WebAddressParser normalizes domains, localhost ports, and rejects invalid/unsupported inputs")
    func parsesBrowserAddresses() {
        #expect(WebAddressParser.parse("localhost:3000") == .url(URL(string: "http://localhost:3000")!))
        #expect(WebAddressParser.parse("127.0.0.1:8080/api?q=1") == .url(URL(string: "http://127.0.0.1:8080/api?q=1")!))
        #expect(WebAddressParser.parse("example.com") == .url(URL(string: "https://example.com")!))
        #expect(WebAddressParser.parse("https://apple.com/ios") == .url(URL(string: "https://apple.com/ios")!))
        #expect(WebAddressParser.parse("http://neverssl.com") == .url(URL(string: "http://neverssl.com")!))
        #expect(WebAddressParser.parse("mybox.local:5173") == .url(URL(string: "http://mybox.local:5173")!))

        if case .invalid = WebAddressParser.parse("") {} else {
            Issue.record("Expected empty address to be rejected")
        }
        if case .invalid = WebAddressParser.parse("file:///etc/passwd") {} else {
            Issue.record("Expected file:// URL to be rejected")
        }
        if case .invalid = WebAddressParser.parse("javascript:alert(1)") {} else {
            Issue.record("Expected javascript: URL to be rejected")
        }
        if case .invalid = WebAddressParser.parse("hello world") {} else {
            Issue.record("Expected space-containing input to be rejected")
        }
    }

    @Test("WebNavigationPolicy allows same-origin local preview, routes external HTTP(S) to SFSafariViewController, forbids file://, and filters benign cancellations")
    func enforcesNavigationPolicy() {
        let previewOrigin = URL(string: "http://127.0.0.1:49152/s/abc123/")!
        let localSibling = URL(string: "http://127.0.0.1:49152/s/abc123/sub/page.html")!
        let otherMount = URL(string: "http://127.0.0.1:49152/s/other/")!
        let externalHTTPS = URL(string: "https://example.com/docs")!
        let externalLocalhost = URL(string: "http://localhost:8080")!

        // Same-origin local preview and inline schemes stay inside WKWebView
        #expect(WebNavigationPolicy.decidePreviewMainFrameNavigation(url: localSibling, previewOrigin: previewOrigin) == .allow)
        #expect(WebNavigationPolicy.decidePreviewMainFrameNavigation(url: URL(string: "about:blank")!, previewOrigin: previewOrigin) == .allow)
        #expect(WebNavigationPolicy.decidePreviewMainFrameNavigation(url: URL(string: "data:text/html,<h1>hi</h1>")!, previewOrigin: previewOrigin) == .allow)
        #expect(WebNavigationPolicy.decidePreviewMainFrameNavigation(url: URL(string: "blob:http://127.0.0.1:49152/id")!, previewOrigin: previewOrigin) == .allow)

        // External HTTP(S) and out-of-origin URLs hand off cleanly to SFSafariViewController
        #expect(WebNavigationPolicy.decidePreviewMainFrameNavigation(url: externalHTTPS, previewOrigin: previewOrigin) == .openInSafariViewController(externalHTTPS))
        #expect(WebNavigationPolicy.decidePreviewMainFrameNavigation(url: externalLocalhost, previewOrigin: previewOrigin) == .openInSafariViewController(externalLocalhost))
        #expect(WebNavigationPolicy.decidePreviewMainFrameNavigation(url: otherMount, previewOrigin: previewOrigin) == .openInSafariViewController(otherMount))
        #expect(WebNavigationPolicy.decidePreviewMainFrameNavigation(url: externalHTTPS, previewOrigin: nil) == .openInSafariViewController(externalHTTPS))

        // Direct file:// navigation is unconditionally blocked (local previews go via LocalWebPreviewServer)
        if case .block = WebNavigationPolicy.decidePreviewMainFrameNavigation(url: URL(fileURLWithPath: "/tmp/index.html"), previewOrigin: previewOrigin) {
            // expected
        } else {
            Issue.record("Expected file:// URL to be blocked")
        }

        // System handoff schemes
        let telURL = URL(string: "tel:1234567890")!
        #expect(WebNavigationPolicy.decidePreviewMainFrameNavigation(url: telURL, previewOrigin: previewOrigin) == .openSystemExternal(telURL))
        let mailURL = URL(string: "mailto:dev@example.com")!
        #expect(WebNavigationPolicy.decidePreviewMainFrameNavigation(url: mailURL, previewOrigin: previewOrigin) == .openSystemExternal(mailURL))

        // Unknown / privileged schemes blocked
        if case .block = WebNavigationPolicy.decidePreviewMainFrameNavigation(url: URL(string: "itms-apps://itunes.apple.com")!, previewOrigin: previewOrigin) {
            // expected
        } else {
            Issue.record("Expected itms-apps:// scheme to be blocked")
        }

        // Benign cancellation filtering (-999 and WebKit 102)
        let cancelErr = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        let policyErr = NSError(domain: "WebKitErrorDomain", code: 102)
        let realErr = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        #expect(WebNavigationPolicy.isBenignNavigationCancellation(cancelErr))
        #expect(WebNavigationPolicy.isBenignNavigationCancellation(policyErr))
        #expect(!WebNavigationPolicy.isBenignNavigationCancellation(realErr))
    }

    @Test("LocalWebPreviewServer serves mounted workspace files, inline HTML + relative assets, and enforces root isolation")
    func servesLocalAndInlinePreviewsOverLoopbackHTTP() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-loopback-preview-\(UUID().uuidString)", isDirectory: true)
        let appDir = tempRoot.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let indexHTML = appDir.appendingPathComponent("index.html")
        let appJS = appDir.appendingPathComponent("app.mjs")
        let secretOutside = tempRoot.appendingPathComponent("secret.txt")
        try "<!DOCTYPE html><html><body>Hello Loopback</body></html>".write(to: indexHTML, atomically: true, encoding: .utf8)
        try "export const ok = 42;".write(to: appJS, atomically: true, encoding: .utf8)
        try "TOP_SECRET".write(to: secretOutside, atomically: true, encoding: .utf8)

        let server = LocalWebPreviewServer()
        defer { server.stop() }

        // 1. Mount local workspace directory & fetch entry + ES module asset
        let mounted = try await server.mountLocalFile(fileURL: indexHTML, rootDirectory: appDir)
        let (htmlData, htmlResp) = try await URLSession.shared.data(from: mounted.entryURL)
        let httpHTML = try #require(htmlResp as? HTTPURLResponse)
        #expect(httpHTML.statusCode == 200)
        #expect(httpHTML.value(forHTTPHeaderField: "Content-Type")?.contains("text/html") == true)
        #expect(httpHTML.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(String(data: htmlData, encoding: .utf8)?.contains("Hello Loopback") == true)

        let jsURL = mounted.originURL.appendingPathComponent("app.mjs")
        let (jsData, jsResp) = try await URLSession.shared.data(from: jsURL)
        let httpJS = try #require(jsResp as? HTTPURLResponse)
        #expect(httpJS.statusCode == 200)
        #expect(httpJS.value(forHTTPHeaderField: "Content-Type")?.contains("javascript") == true)
        #expect(String(data: jsData, encoding: .utf8) == "export const ok = 42;")

        // 2. HEAD request returns headers with empty body
        var headReq = URLRequest(url: jsURL)
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await URLSession.shared.data(for: headReq)
        let httpHead = try #require(headResp as? HTTPURLResponse)
        #expect(httpHead.statusCode == 200)
        #expect(headData.isEmpty)

        // 3. Path traversal (`..`) outside root is rejected (403)
        let escapeURL = URL(string: "\(mounted.originURL.absoluteString)%2e%2e/secret.txt")!
        let (_, escapeResp) = try await URLSession.shared.data(from: escapeURL)
        let httpEscape = try #require(escapeResp as? HTTPURLResponse)
        #expect(httpEscape.statusCode == 403)

        // 4. Inline HTML document mounts cleanly and resolves relative workspace assets
        let inlineMounted = try await server.mountInlineDocument(
            source: "<div>Inline Snippet</div>",
            kind: .html,
            workspaceRoot: appDir
        )
        let (inlineData, inlineResp) = try await URLSession.shared.data(from: inlineMounted.entryURL)
        let httpInline = try #require(inlineResp as? HTTPURLResponse)
        #expect(httpInline.statusCode == 200)
        let inlineBody = String(data: inlineData, encoding: .utf8) ?? ""
        #expect(inlineBody.contains("<!DOCTYPE html>"))
        #expect(inlineBody.contains("Inline Snippet"))

        let relativeFromInline = inlineMounted.originURL.appendingPathComponent("app.mjs")
        let (relData, relResp) = try await URLSession.shared.data(from: relativeFromInline)
        #expect((relResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: relData, encoding: .utf8) == "export const ok = 42;")

        // 5. Mounted local .svg reads live from disk on reload
        let chartSVG = appDir.appendingPathComponent("chart.svg")
        try "<svg><circle r=\"5\"/></svg>".write(to: chartSVG, atomically: true, encoding: .utf8)
        let mountedSVG = try await server.mountLocalFile(fileURL: chartSVG, rootDirectory: appDir)
        let (svgData1, svgResp1) = try await URLSession.shared.data(from: mountedSVG.entryURL)
        #expect((svgResp1 as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: svgData1, encoding: .utf8)?.contains("r=\"5\"") == true)

        try "<svg><circle r=\"99\"/></svg>".write(to: chartSVG, atomically: true, encoding: .utf8)
        let (svgData2, svgResp2) = try await URLSession.shared.data(from: mountedSVG.entryURL)
        #expect((svgResp2 as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: svgData2, encoding: .utf8)?.contains("r=\"99\"") == true)
        server.unmount(token: mountedSVG.token)

        // 6. Unmount revokes access (404)
        server.unmount(token: mounted.token)
        let (_, revokedResp) = try await URLSession.shared.data(from: mounted.entryURL)
        #expect((revokedResp as? HTTPURLResponse)?.statusCode == 404)
    }

    @Test("ModelCatalogDefaults, ModelMetadataCatalogStore, ModelReasoningConfig, and ContextUsageSnapshot track per-model windows and custom thresholds")
    func validatesReasoningPresetAndContextRingMath() async throws {
        // Verify bundled LiteLLM model_prices_and_context_window.json loads cleanly with multi-tier matching.
        let builtIn = ModelCatalogDefaults.builtInCatalog
        #expect(builtIn.entryCount > 1_000)
        #expect(builtIn.lookup(modelID: "deepseek-reasoner")?.entry.supportsReasoning == true)
        #expect(builtIn.lookup(modelID: "gemini-2.5-pro")?.entry.effectiveContextWindowTokens == 1_048_576)
        #expect(builtIn.lookup(modelID: "openai/gpt-4o:free")?.entry.effectiveContextWindowTokens == 128_000)
        #expect(builtIn.isLikelyNonChatModel("text-embedding-3-large") == true)
        #expect(builtIn.isLikelyNonChatModel("whisper-1") == true)
        #expect(builtIn.isLikelyNonChatModel("gpt-5") == false)

        let openAIModel = ModelCatalogDefaults.makeDefaultConfig(
            id: "gpt-5.2-codex",
            protocolKind: .openAIResponses
        )
        #expect(openAIModel.contextWindowTokens == 272_000)
        #expect(openAIModel.reasoning.isSupported)
        #expect(openAIModel.reasoning.selectableLevels.contains(.high))

        var anthropicModel = ModelCatalogDefaults.makeDefaultConfig(
            id: "claude-opus-4-6",
            protocolKind: .anthropicMessages
        )
        #expect(anthropicModel.contextWindowTokens == 1_000_000)
        #expect(anthropicModel.reasoning.isSupported)
        #expect(anthropicModel.reasoning.selectableLevels == [.off, .low, .medium, .high, .max])
        anthropicModel.reasoning.activeLevel = .high
        #expect(anthropicModel.reasoning.wireDirective == .effort(.high))

        let plainChatModel = ModelCatalogDefaults.makeDefaultConfig(
            id: "gpt-4o",
            protocolKind: .openAIChatCompletions
        )
        #expect(plainChatModel.contextWindowTokens == 128_000)
        #expect(!plainChatModel.reasoning.isSupported)
        #expect(plainChatModel.reasoning.wireDirective == .disabled)

        // Verify Gemini native template + discovery URL & parsing.
        let geminiTemplate = LLMProviderProfile.makeTemplate(.gemini)
        #expect(geminiTemplate.protocolKind == .geminiGenerateContent)
        #expect(geminiTemplate.baseURLString == "https://generativelanguage.googleapis.com")
        #expect(
            LLMModelDiscoveryClient.modelsEndpointURL(
                for: URL(string: "https://generativelanguage.googleapis.com")!,
                protocolKind: .geminiGenerateContent
            ).absoluteString == "https://generativelanguage.googleapis.com/v1beta/models"
        )
        let geminiDiscoveryJSON = Data("""
        {
            "models": [
                {
                    "name": "models/gemini-2.5-pro",
                    "displayName": "Gemini 2.5 Pro",
                    "inputTokenLimit": 1048576,
                    "outputTokenLimit": 65536,
                    "supportedGenerationMethods": ["generateContent", "countTokens"]
                },
                {
                    "name": "models/text-embedding-004",
                    "displayName": "Embedding",
                    "supportedGenerationMethods": ["embedContent"]
                }
            ]
        }
        """.utf8)
        let discoveredGemini = try LLMModelDiscoveryClient.parseDiscoveredModels(
            from: geminiDiscoveryJSON,
            protocolKind: .geminiGenerateContent
        )
        #expect(discoveredGemini.count == 1)
        #expect(discoveredGemini[0].id == "gemini-2.5-pro")
        #expect(discoveredGemini[0].displayName == "Gemini 2.5 Pro")
        #expect(discoveredGemini[0].contextWindowTokens == 1_048_576)
        #expect(discoveredGemini[0].maxOutputTokens == 65_536)

        // Verify user-side catalog update persistence, invalid JSON rejection, and restore-to-built-in.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-catalog-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let catalogStore = ModelMetadataCatalogStore(configDirectory: tempDir)
        let initialStatus = await catalogStore.status()
        #expect(initialStatus.isUsingUserOverride == false)
        #expect(initialStatus.entryCount > 1_000)

        let customCatalogJSON = Data("""
        {
            "sample_spec": {"max_tokens": 100},
            "custom-mega-reasoner": {
                "max_input_tokens": 512000,
                "max_output_tokens": 32768,
                "mode": "chat",
                "litellm_provider": "openai",
                "supports_reasoning": true,
                "reasoning_effort_levels": ["low", "medium", "high", "max"],
                "default_reasoning_effort": "high"
            }
        }
        """.utf8)
        let updatedStatus = try await catalogStore.importFromLocalData(customCatalogJSON, sourceLabel: "custom.json")
        #expect(updatedStatus.isUsingUserOverride == true)
        #expect(updatedStatus.entryCount == 1)

        // Reloading store picks up persisted user override automatically.
        let reloadedStore = ModelMetadataCatalogStore(configDirectory: tempDir)
        let reloadedCatalog = await reloadedStore.currentCatalog()
        let customConfig = reloadedCatalog.makeDefaultConfig(id: "custom-mega-reasoner", protocolKind: .openAIChatCompletions)
        #expect(customConfig.contextWindowTokens == 512_000)
        #expect(customConfig.maxOutputTokens == 32_768)
        #expect(customConfig.reasoning.selectableLevels == [.off, .low, .medium, .high, .max])
        #expect(customConfig.reasoning.activeLevel == .high)

        // Invalid JSON update is rejected without clobbering the active override.
        await #expect(throws: ModelCatalogError.self) {
            _ = try await reloadedStore.importFromLocalData(Data("not json".utf8), sourceLabel: "broken.json")
        }
        #expect(await reloadedStore.currentCatalog().entryCount == 1)

        // Restoring built-in snapshot deletes user override and restores bundled catalog.
        let restoredStatus = try await reloadedStore.restoreBuiltInSnapshot()
        #expect(restoredStatus.isUsingUserOverride == false)
        #expect(restoredStatus.entryCount > 1_000)

        let snap = ContextUsageSnapshot(
            usedTokens: 50_000,
            contextWindowTokens: 200_000,
            autoCompactionEnabled: true,
            compactionHighWatermarkRatio: 0.78
        )
        #expect(snap.percent == 25)
        #expect(snap.remainingTokens == 150_000)
        #expect(snap.tokensUntilCompaction == 106_000)
        #expect(ContextUsageSnapshot.formatCompactTokens(50_000) == "50K")
        #expect(ContextUsageSnapshot.formatCompactTokens(200_000) == "200K")
        #expect(ContextUsageSnapshot.formatCompactTokens(1_500_000) == "1.5M")
        #expect(ContextUsageSnapshot.formatPresetBadge(1_000_000) == "1M")

        // Verify ContextUsageSnapshot segment distribution sums strictly to usedTokens
        let sessionID = SessionID()
        let projection = SessionProjection(
            sessionID: sessionID,
            title: "Demo",
            createdAt: Date(),
            updatedAt: Date(),
            status: .idle,
            activeRuntimeID: RuntimeID("local.ish"),
            workingDirectory: "/workspaces/default",
            latestSequence: 3,
            latestCompactionEpoch: 0
        )
        let persisted: [ConversationTimelineItem] = [
            .userMessage(
                nodeID: UUID(),
                sequence: 1,
                turnID: nil,
                timestamp: Date(),
                text: String(repeating: "a", count: 400),
                attachments: [],
                branchInfo: nil,
                isUnansweredLeaf: false
            ),
            .agentWorkRun(
                id: "work-2",
                turnID: nil,
                sequence: 2,
                timestamp: Date(),
                steps: [
                    AgentWorkStep(
                        id: "step-2",
                        toolEntries: [
                            ToolExecutionDisplayItem(
                                callID: "c1",
                                toolName: "shell",
                                argumentsJSON: "{\"cmd\":\"ls\"}",
                                result: ToolResultRecord(callID: "c1", toolName: "shell", output: String(repeating: "b", count: 800), isError: false)
                            )
                        ]
                    )
                ],
                hasFollowingAssistantText: true
            ),
            .assistantMessage(
                id: "a1",
                nodeID: UUID(),
                sequence: 3,
                turnID: nil,
                timestamp: Date(),
                text: String(repeating: "c", count: 400),
                reasoning: nil,
                toolCalls: [],
                usage: TokenUsage(inputTokens: 1_800, outputTokens: 200, cachedInputTokens: 1_200),
                modelID: "claude-sonnet-4-20250514",
                finishReason: AssistantFinishReason.stop,
                isStreaming: false,
                embeddedResources: [],
                branchInfo: nil
            ),
        ]
        let detail = SessionDetailProjection(
            projection: projection,
            persistedTimelineItems: persisted,
            activePlan: nil,
            phase: .idle,
            queuedPrompts: [],
            isQueueHeld: false,
            workingDirectory: "/workspaces/default",
            epochIndex: 0,
            cacheMetrics: SessionCacheMetrics(
                totalSteps: 2,
                prefixStableSteps: 2,
                prefixInvalidations: 0,
                totalInputTokens: 1_800,
                totalCachedInputTokens: 1_200,
                totalOutputTokens: 200,
                compactionCount: 0
            )
        )

        let usage = detail.contextUsage(windowTokens: 20_000)
        #expect(usage.usedTokens == 2_000)
        #expect(usage.percent == 10)
        #expect(usage.segments.count == 4)
        #expect(usage.segments.reduce(0) { $0 + $1.tokens } == 2_000)
    }

    @Test("ToolExecutionPresentation maps built-in, web, subagent, MCP, and streaming partial JSON consistently")
    func unifiedToolPresentationMapping() {
        let webSearch = ToolExecutionDisplayItem(
            callID: "w1",
            toolName: BuiltInWebToolName.webSearch,
            argumentsJSON: #"{"query":"iOS 26 UIGlassContainerEffect"}"#,
            result: nil
        )
        let webSearchPres = ToolExecutionPresentation.make(for: webSearch)
        #expect(webSearchPres.iconName == "globe.americas")
        #expect(webSearchPres.title == String(localized: "Web Search"))
        #expect(webSearchPres.summary == "iOS 26 UIGlassContainerEffect")

        let webFetch = ToolExecutionDisplayItem(
            callID: "w2",
            toolName: BuiltInWebToolName.webFetch,
            argumentsJSON: #"{"url":"https://developer.apple.com/documentation/uikit"}"#,
            result: nil
        )
        let webFetchPres = ToolExecutionPresentation.make(for: webFetch)
        #expect(webFetchPres.iconName == "arrow.down.doc")
        #expect(webFetchPres.summary == "developer.apple.com")

        let browser = ToolExecutionDisplayItem(
            callID: "w3",
            toolName: BuiltInWebToolName.browserUse,
            argumentsJSON: #"{"action":"navigate","url":"https://example.com"}"#,
            result: nil
        )
        let browserPres = ToolExecutionPresentation.make(for: browser)
        #expect(browserPres.iconName == "safari")
        #expect(browserPres.summary == "navigate · https://example.com")

        let partial = ToolExecutionDisplayItem(
            callID: "p1",
            toolName: "read_file",
            argumentsJSON: #"{"path":"/workspaces/src/App.swi"#,
            result: nil
        )
        #expect(ToolExecutionPresentation.make(for: partial).summary == "src/App.swi")
    }

    @Test("ChatBlockHeightCalculator computes exact deterministic heights for independent tool capsules")
    @MainActor
    func toolCapsuleGroupDeterministicHeights() {
        let e1 = ToolExecutionDisplayItem(callID: "c1", toolName: "list_dir", argumentsJSON: #"{"path":"."}"#, result: nil)
        let e2 = ToolExecutionDisplayItem(callID: "c2", toolName: "read_file", argumentsJSON: #"{"path":"README.md"}"#, result: nil)
        let e3 = ToolExecutionDisplayItem(callID: "c3", toolName: "shell_exec", argumentsJSON: #"{"command":"ls"}"#, result: nil)
        let sub = ToolExecutionDisplayItem(
            callID: "s1",
            toolName: SubagentTool.toolName,
            argumentsJSON: #"{"role":"explore","description":"Scan UI"}"#,
            result: nil
        )

        let singleBlock = ChatDisplayBlock(id: "t-single", messageID: "m1", topSpacing: 0, kind: .toolGroup(entries: [e1]))
        #expect(ChatBlockHeightCalculator.height(for: singleBlock, contentWidth: 350) == ChatBlockMetrics.toolCapsuleHeight)

        let tripleBlock = ChatDisplayBlock(id: "t-triple", messageID: "m1", topSpacing: 0, kind: .toolGroup(entries: [e1, e2, e3]))
        #expect(
            ChatBlockHeightCalculator.height(for: tripleBlock, contentWidth: 350)
                == ChatBlockMetrics.toolCapsuleHeight * 3 + ChatBlockMetrics.toolCapsuleSpacing * 2
        )

        let mixedBlock = ChatDisplayBlock(id: "t-mixed", messageID: "m1", topSpacing: 0, kind: .toolGroup(entries: [e1, sub, e2]))
        #expect(
            ChatBlockHeightCalculator.height(for: mixedBlock, contentWidth: 350)
                == ChatBlockMetrics.toolCapsuleHeight * 2
                    + ChatBlockMetrics.subagentCapsuleHeight
                    + ChatBlockMetrics.toolCapsuleSpacing * 2
        )
    }

    @Test("ToolGroupBlockCell lays out uniform full-width capsules matching message width with 8pt vertical spacing")
    @MainActor
    func toolGroupCellIndependentCapsuleGeometry() {
        let shortEntry = ToolExecutionDisplayItem(
            callID: "c-short",
            toolName: "list_dir",
            argumentsJSON: #"{"path":"."}"#,
            result: ToolResultRecord(callID: "c-short", toolName: "list_dir", output: "ok", isError: false, durationMilliseconds: 12)
        )
        let longEntry = ToolExecutionDisplayItem(
            callID: "c-long",
            toolName: "shell_exec",
            argumentsJSON: #"{"command":"find /workspaces/MiniHarness/App/MiniHarness/UI -type f -name '*.swift' | xargs grep -n UIGlassContainerEffect"}"#,
            result: ToolResultRecord(callID: "c-long", toolName: "shell_exec", output: "ok", isError: false, durationMilliseconds: 420)
        )
        let subEntry = ToolExecutionDisplayItem(
            callID: "c-sub",
            toolName: SubagentTool.toolName,
            argumentsJSON: #"{"role":"explore","description":"Inspect layout"}"#,
            result: nil
        )

        let block = ChatDisplayBlock(
            id: "geom",
            messageID: "m1",
            topSpacing: 0,
            kind: .toolGroup(entries: [shortEntry, longEntry, subEntry])
        )
        let contentWidth: CGFloat = 350
        let totalHeight = ChatBlockHeightCalculator.height(for: block, contentWidth: contentWidth)

        let cell = ToolGroupBlockCell(frame: CGRect(x: 0, y: 0, width: contentWidth, height: totalHeight))
        cell.configure(entries: [shortEntry, longEntry, subEntry], onInspect: { _ in })
        cell.layoutIfNeeded()

        let frames = cell.visibleCapsuleFrames
        #expect(frames.count == 3)

        // Capsule 0: short tool spans full message contentWidth, left-aligned at x = 0.
        #expect(frames[0].minX == 0)
        #expect(frames[0].minY == 0)
        #expect(frames[0].height == ChatBlockMetrics.toolCapsuleHeight)
        #expect(frames[0].width == contentWidth)

        // Capsule 1: long command matches identical full contentWidth with exact 8pt vertical gap.
        #expect(frames[1].minX == 0)
        #expect(frames[1].minY == frames[0].maxY + ChatBlockMetrics.toolCapsuleSpacing)
        #expect(frames[1].height == ChatBlockMetrics.toolCapsuleHeight)
        #expect(frames[1].width == contentWidth)

        // Capsule 2: subagent capsule sits 8pt below Capsule 1 with identical full contentWidth.
        #expect(frames[2].minX == 0)
        #expect(frames[2].minY == frames[1].maxY + ChatBlockMetrics.toolCapsuleSpacing)
        #expect(frames[2].height == ChatBlockMetrics.subagentCapsuleHeight)
        #expect(frames[2].width == contentWidth)

        // Fast-path streaming updates keep full capsule width and height completely stable.
        let streamingStart = ToolExecutionDisplayItem(callID: "s-live", toolName: "read_file", argumentsJSON: #"{"path":"a"}"#, result: nil)
        let streamingExpanded = ToolExecutionDisplayItem(callID: "s-live", toolName: "read_file", argumentsJSON: #"{"path":"App/MiniHarness/UI/Transcript/Cells/ChatMessageChromeCells.swift"}"#, result: nil)
        let liveCell = ToolGroupBlockCell(frame: CGRect(x: 0, y: 0, width: contentWidth, height: ChatBlockMetrics.toolCapsuleHeight))
        liveCell.configure(entries: [streamingStart], onInspect: { _ in })
        liveCell.layoutIfNeeded()
        #expect(liveCell.visibleCapsuleFrames[0].width == contentWidth)

        liveCell.configure(entries: [streamingExpanded], onInspect: { _ in })
        #expect(liveCell.visibleCapsuleFrames[0].width == contentWidth)
        #expect(liveCell.visibleCapsuleFrames[0].height == ChatBlockMetrics.toolCapsuleHeight)
    }

    @Test("Gestalt spacing grammar, streaming/persisted parity, WorkRun auto-collapse policy, and ReasoningPresentation extraction")
    @MainActor
    func workRunSpacingCollapseAndReasoningSummary() {
        // 1. ReasoningPresentation headline extraction & duration formatting
        #expect(ReasoningPresentation.formatDuration(450) == "<1s")
        #expect(ReasoningPresentation.formatDuration(3_200) == "3s")
        #expect(ReasoningPresentation.formatDuration(75_000) == "1m 15s")

        let boldText = "**Plan header layout**\nCheck CGGeometry first.\n**Verify imports**\nLooks good."
        #expect(ReasoningPresentation.extractSummary(from: boldText, preferLatest: false) == "Plan header layout")
        #expect(ReasoningPresentation.extractSummary(from: boldText, preferLatest: true) == "Verify imports")

        let headingText = "### Inspect build flags\nChecking arm64 flags."
        #expect(ReasoningPresentation.extractSummary(from: headingText, preferLatest: false) == "Inspect build flags")

        let plainText = "- Read Foundation.h first\n- Then update UIKit.h"
        #expect(ReasoningPresentation.extractSummary(from: plainText, preferLatest: false) == "Read Foundation.h first")

        let codeDirectiveText = "#include <UIKit/UIKit.h>\n**Note:** verify imports before linking.\n### Build phase"
        #expect(ReasoningPresentation.extractSummary(from: codeDirectiveText, preferLatest: false) == "Build phase")
        let noHeadingDirective = "#include <UIKit/UIKit.h>\n**Note:** verify imports before linking."
        #expect(ReasoningPresentation.extractSummary(from: noHeadingDirective, preferLatest: false) == "#include <UIKit/UIKit.h>")

        let presWithDur = ReasoningPresentation.make(text: boldText, durationMilliseconds: 4_000, isStreaming: false)
        #expect(presWithDur.durationText == "4s")
        #expect(presWithDur.title.contains("4s"))
        #expect(presWithDur.summary == "Plan header layout")

        let presLegacy = ReasoningPresentation.make(text: boldText, durationMilliseconds: nil, isStreaming: false)
        #expect(presLegacy.durationText == nil)
        #expect(!presLegacy.title.isEmpty)
        #expect(presLegacy.summary == "Plan header layout")

        // 2. Asymmetric spacing grammar & streaming/persisted parity
        let t1 = UUID()
        let t2 = UUID()
        var ctx = TranscriptSpacingContext.start
        ctx = TranscriptSpacingContext(previousTurnID: t1, previousRole: .workRunHeader)
        #expect(ctx.spacingBefore(role: .reasoningFold, turnID: t1) == ChatTranscriptTheme.workRunHeaderToStepSpacing)

        ctx = TranscriptSpacingContext(previousTurnID: t1, previousRole: .reasoningFold)
        #expect(ctx.spacingBefore(role: .toolGroup, turnID: t1) == ChatTranscriptTheme.reasoningToToolSpacing)

        ctx = TranscriptSpacingContext(previousTurnID: t1, previousRole: .toolGroup)
        #expect(ctx.spacingBefore(role: .reasoningFold, turnID: t1) == ChatTranscriptTheme.workRunStepSpacing)
        #expect(ctx.spacingBefore(role: .liveStatus, turnID: t1) == ChatTranscriptTheme.intraTurnLiveStatusSpacing)
        #expect(ctx.spacingBefore(role: .assistantProse, turnID: t1) == ChatTranscriptTheme.intraTurnPhaseSpacing)
        #expect(ctx.spacingBefore(role: .userBubble, turnID: t2) == ChatTranscriptTheme.turnSpacing)

        // 3. WorkRunPresentation collapse policy
        let okTool = ToolExecutionDisplayItem(
            callID: "ok1",
            toolName: "write_file",
            argumentsJSON: #"{"path":"a.h"}"#,
            result: ToolResultRecord(callID: "ok1", toolName: "write_file", output: "ok", isError: false, durationMilliseconds: 20)
        )
        let errTool = ToolExecutionDisplayItem(
            callID: "err1",
            toolName: "shell_exec",
            argumentsJSON: #"{"command":"clang"}"#,
            result: ToolResultRecord(callID: "err1", toolName: "shell_exec", output: "fail", isError: true, durationMilliseconds: 30)
        )
        let twoSteps = [
            AgentWorkStep(id: "s1", reasoning: "Think 1", reasoningDurationMilliseconds: 1_200, toolEntries: [okTool]),
            AgentWorkStep(id: "s2", reasoning: "Think 2", reasoningDurationMilliseconds: 1_800, toolEntries: [okTool]),
        ]
        #expect(WorkRunPresentation.defaultIsCollapsed(steps: twoSteps, hasFollowingAssistantText: true, isActive: true) == false)
        #expect(WorkRunPresentation.defaultIsCollapsed(steps: twoSteps, hasFollowingAssistantText: false, isActive: false) == false)
        #expect(WorkRunPresentation.defaultIsCollapsed(steps: twoSteps, hasFollowingAssistantText: true, isActive: false) == true)

        let errorSteps = [
            AgentWorkStep(id: "s1", reasoning: "Think 1", toolEntries: [okTool]),
            AgentWorkStep(id: "s2", reasoning: "Think 2", toolEntries: [errTool]),
        ]
        #expect(WorkRunPresentation.defaultIsCollapsed(steps: errorSteps, hasFollowingAssistantText: true, isActive: false) == false)

        // Single tool without reasoning stays bare (not collapsible)
        let singleTool = [AgentWorkStep(id: "solo", toolEntries: [okTool])]
        #expect(WorkRunPresentation.isCollapsible(steps: singleTool, hasFollowingAssistantText: true, isActive: false) == false)

        // Expanded work run verifies exact intra-step 6pt / inter-step 12pt / header-to-step 8pt spacing
        let workItem = ConversationTimelineItem.agentWorkRun(
            id: "w1",
            turnID: t1,
            sequence: 1,
            timestamp: Date(),
            steps: twoSteps,
            hasFollowingAssistantText: false
        )
        let expandedBlocks = ChatTimelineBlockBuilder.buildSequence(
            items: [workItem],
            compiledMarkdownByID: [:],
            baseDirectoryURL: nil,
            canRetry: false,
            activeTurnID: t1
        ).blocks
        #expect(expandedBlocks.count == 5) // header, r1, t1, r2, t2
        #expect(expandedBlocks[1].topSpacing == ChatTranscriptTheme.workRunHeaderToStepSpacing)
        #expect(expandedBlocks[2].topSpacing == ChatTranscriptTheme.reasoningToToolSpacing)
        #expect(expandedBlocks[3].topSpacing == ChatTranscriptTheme.workRunStepSpacing)
        #expect(expandedBlocks[4].topSpacing == ChatTranscriptTheme.reasoningToToolSpacing)

        // 4. Streaming reasoning + tool call follows identical 6pt intra-step coupling & 12pt inter-step spacing
        let streamingStep = StreamingTurnState(
            turnID: t1,
            stepIndex: 3,
            accumulatedText: "",
            accumulatedReasoning: "**Streaming step**\nWriting next header",
            reasoningDurationMilliseconds: 900,
            activeToolCalls: [ToolCallRecord(callID: "s3-t", toolName: "write_file", argumentsJSON: #"{"path":"c.h"}"#)],
            toolStates: ["s3-t": .running]
        )
        let streamItem = SessionTimelineProjector.buildStreamingItem(from: streamingStep)!
        let streamBlocks = ChatTimelineBlockBuilder.blocks(
            for: streamItem,
            compiledMarkdown: [],
            baseDirectoryURL: nil,
            canRetry: false,
            isReasoningExpanded: false,
            isFirstInTranscript: false,
            previousContext: TranscriptSpacingContext(previousTurnID: t1, previousRole: .toolGroup)
        )
        #expect(streamBlocks.count == 2)
        #expect(streamBlocks[0].topSpacing == ChatTranscriptTheme.workRunStepSpacing)
        #expect(streamBlocks[1].topSpacing == ChatTranscriptTheme.reasoningToToolSpacing)

        // 5. Codex P2 fix: persistedReasoningTargetID handles assistantMessage, new agentWorkRun, and appended step in existing run.
        let step1 = AgentWorkStep(id: "step-1", reasoning: "First thought", toolEntries: [okTool])
        let step2 = AgentWorkStep(id: "step-2", reasoning: "Second thought", toolEntries: [okTool])
        let step3NoReason = AgentWorkStep(id: "step-3", reasoning: nil, toolEntries: [okTool])
        let run1 = ConversationTimelineItem.agentWorkRun(id: "work-step-1", turnID: t1, sequence: 1, timestamp: Date(), steps: [step1], hasFollowingAssistantText: false)
        let run2 = ConversationTimelineItem.agentWorkRun(id: "work-step-1", turnID: t1, sequence: 1, timestamp: Date(), steps: [step1, step2], hasFollowingAssistantText: false)
        let run3 = ConversationTimelineItem.agentWorkRun(id: "work-step-1", turnID: t1, sequence: 1, timestamp: Date(), steps: [step1, step2, step3NoReason], hasFollowingAssistantText: false)
        #expect(ChatTranscriptViewController.persistedReasoningTargetID(oldLast: nil, newLast: run1) == "step-1")
        #expect(ChatTranscriptViewController.persistedReasoningTargetID(oldLast: run1, newLast: run2) == "step-2")
        #expect(ChatTranscriptViewController.persistedReasoningTargetID(oldLast: run2, newLast: run3) == nil)
        let standaloneAssistant = ConversationTimelineItem.assistantMessage(
            id: "assistant-1", nodeID: UUID(), sequence: 2, turnID: t1, timestamp: Date(),
            text: "Done", reasoning: "Summary", reasoningDurationMilliseconds: 1_200,
            toolCalls: [], usage: nil, modelID: "m", finishReason: .stop, isStreaming: false,
            embeddedResources: [], branchInfo: nil
        )
        #expect(ChatTranscriptViewController.persistedReasoningTargetID(oldLast: run2, newLast: standaloneAssistant) == "assistant-1")

        // 6. Codex P2 fix: PureChatViewModel groups multi-wave tool calls into ONE collapsible agentWorkRun with hasFollowingAssistantText == true.
        let chatID = PureChatID()
        let uID = UUID()
        let a1ID = UUID()
        let tr1ID = UUID()
        let a2ID = UUID()
        let tr2ID = UUID()
        let aFinalID = UUID()
        let pureMsgs: [PureChatMessage] = [
            PureChatMessage(id: uID, parentID: nil, chatID: chatID, sequence: 1, role: .user, text: "Search twice"),
            PureChatMessage(
                id: a1ID, parentID: uID, chatID: chatID, sequence: 2, role: .assistant, text: "",
                reasoningBlocks: [LLMReasoningBlock(origin: nil, kind: .thought, text: "First wave")],
                toolCalls: [ToolCallRecord(callID: "p1", toolName: "web_search", argumentsJSON: #"{"query":"a"}"#)],
                finishReason: .toolCalls
            ),
            PureChatMessage(
                id: tr1ID, parentID: a1ID, chatID: chatID, sequence: 3, role: .tool, text: "",
                toolResults: [ToolResultRecord(callID: "p1", toolName: "web_search", output: "r1", isError: false, durationMilliseconds: 40)]
            ),
            PureChatMessage(
                id: a2ID, parentID: tr1ID, chatID: chatID, sequence: 4, role: .assistant, text: "",
                reasoningBlocks: [LLMReasoningBlock(origin: nil, kind: .thought, text: "Second wave")],
                toolCalls: [ToolCallRecord(callID: "p2", toolName: "web_search", argumentsJSON: #"{"query":"b"}"#)],
                finishReason: .toolCalls
            ),
            PureChatMessage(
                id: tr2ID, parentID: a2ID, chatID: chatID, sequence: 5, role: .tool, text: "",
                toolResults: [ToolResultRecord(callID: "p2", toolName: "web_search", output: "r2", isError: false, durationMilliseconds: 50)]
            ),
            PureChatMessage(
                id: aFinalID, parentID: tr2ID, chatID: chatID, sequence: 6, role: .assistant, text: "Here is the summary.",
                finishReason: .stop
            ),
        ]
        let pureTree = ConversationTree<PureChatMessage>(nodes: pureMsgs, activeLeafID: aFinalID)
        let pureItems = PureChatDetailProjection.buildTimelineItems(from: pureTree)
        #expect(pureItems.count == 3) // user, grouped agentWorkRun(2 steps), final answer
        if case .agentWorkRun(_, _, _, _, let steps, let hasFollowing) = pureItems[1] {
            #expect(steps.count == 2)
            #expect(steps[0].reasoning == "First wave")
            #expect(steps[1].reasoning == "Second wave")
            #expect(hasFollowing == true)
            #expect(WorkRunPresentation.defaultIsCollapsed(steps: steps, hasFollowingAssistantText: hasFollowing, isActive: false) == true)
            #expect(steps[0].id == "pure-assistant-\(a1ID.uuidString)")
            #expect(steps[1].id == "pure-assistant-\(a2ID.uuidString)")
        } else {
            Issue.record("Expected grouped collapsible .agentWorkRun for PureChat multi-wave tool calls")
        }
        // Pure Chat assigns a synthetic turnID per user message so work-run -> final prose gets 14pt intra-turn spacing.
        let pureBlocks = ChatTimelineBlockBuilder.buildSequence(
            items: pureItems,
            compiledMarkdownByID: [:],
            baseDirectoryURL: nil,
            canRetry: false
        ).blocks
        #expect(pureBlocks.count >= 2)
        if case .workRunSummary = pureBlocks[1].kind {
            #expect(pureBlocks[1].topSpacing == ChatTranscriptTheme.turnSpacing)
        } else {
            Issue.record("Expected collapsed workRunSummary in PureChat")
        }
        if pureItems.count == 3 {
            #expect(pureItems[1].turnID == uID)
            #expect(pureItems[2].turnID == uID)
        }
    }

    // MARK: - Structured Error Presentation, Stop Strip, Live Retry & Timeline Projection Tests

    @Test("SessionTimelineProjector marks isLatestOnActivePath strictly on terminal turn and TurnNoticePresentation resolves category-aware actions")
    func timelineProjectionAndTurnNoticePresentation() {
        let sessionID = SessionID()
        let u1ID = UUID()
        let fail1ID = UUID()
        let u2ID = UUID()
        let partial2ID = UUID()
        let cancel2ID = UUID()
        let now = Date()

        let t1 = UUID()
        let t2 = UUID()
        let events: [SessionEventEnvelope] = [
            SessionEventEnvelope(
                sequence: 1,
                id: u1ID,
                parentID: nil,
                sessionID: sessionID,
                turnID: t1,
                timestamp: now,
                payload: .userTurn(UserTurnEvent(text: "First prompt"))
            ),
            SessionEventEnvelope(
                sequence: 2,
                id: fail1ID,
                parentID: u1ID,
                sessionID: sessionID,
                turnID: t1,
                timestamp: now.addingTimeInterval(1),
                payload: .turnFailed(
                    TurnFailedEvent(
                        domain: .fatalTurn,
                        category: .authentication,
                        code: "http_401",
                        message: "Invalid API key",
                        httpStatusCode: 401,
                        isRetryable: false
                    )
                )
            ),
            SessionEventEnvelope(
                sequence: 3,
                id: u2ID,
                parentID: fail1ID,
                sessionID: sessionID,
                turnID: t2,
                timestamp: now.addingTimeInterval(2),
                payload: .userTurn(UserTurnEvent(text: "Second prompt"))
            ),
            SessionEventEnvelope(
                sequence: 4,
                id: partial2ID,
                parentID: u2ID,
                sessionID: sessionID,
                turnID: t2,
                timestamp: now.addingTimeInterval(3),
                payload: .assistantTurn(
                    AssistantTurnEvent(
                        text: "Partial answer before stop",
                        modelID: "test-model",
                        finishReason: .cancelled
                    )
                )
            ),
            SessionEventEnvelope(
                sequence: 5,
                id: cancel2ID,
                parentID: partial2ID,
                sessionID: sessionID,
                turnID: t2,
                timestamp: now.addingTimeInterval(4),
                payload: .turnCancelled(TurnCancelledEvent(reason: "User pressed stop"))
            ),
        ]

        let items = SessionTimelineProjector.buildPersistedConversationItems(events: events)
        let notices = items.compactMap { item -> (UUID?, TurnStatusNoticeKind, Bool, Bool)? in
            if case .turnStatusNotice(let nodeID, _, _, let kind, let isLatest, let hasPartial, _) = item {
                return (nodeID, kind, isLatest, hasPartial)
            }
            return nil
        }
        #expect(notices.count == 2)

        // Historical turn #1 failure is NOT latest on active path -> receives NO primary action!
        #expect(notices[0].0 == fail1ID)
        #expect(notices[0].2 == false)
        let historicalPres = TurnNoticePresentation.build(
            kind: notices[0].1,
            isLatestOnActivePath: notices[0].2,
            hasPartialAssistantOutput: notices[0].3,
            isInteractive: true,
            supportsCompaction: true,
            supportsLocalLLMConfig: true
        )
        #expect(historicalPres.style == .error)
        #expect(historicalPres.primaryAction == nil)
        #expect(historicalPres.secondaryAction == nil)
        #expect(historicalPres.diagnosticDetail?.contains("401") == true)

        // Terminal turn #2 cancellation IS latest and has partial output -> Continue + Retry.
        #expect(notices[1].0 == cancel2ID)
        #expect(notices[1].2 == true)
        #expect(notices[1].3 == true)
        let terminalCancelPres = TurnNoticePresentation.build(
            kind: notices[1].1,
            isLatestOnActivePath: notices[1].2,
            hasPartialAssistantOutput: notices[1].3,
            isInteractive: true,
            supportsCompaction: true,
            supportsLocalLLMConfig: true
        )
        #expect(terminalCancelPres.style == .cancelled)
        #expect(terminalCancelPres.primaryAction == TurnRecoveryAction.continueGeneration)
        #expect(terminalCancelPres.secondaryAction == TurnRecoveryAction.retry)

        // Post-dispatch ACP cancel MUST NOT offer duplicate-prompt `.retry`; only `.continueGeneration`.
        let acpDispatchedCancelPres = TurnNoticePresentation.build(
            kind: .cancelled(TurnCancelledEvent(reason: "Stopped", remotePromptDispatched: true)),
            isLatestOnActivePath: true,
            hasPartialAssistantOutput: true,
            isInteractive: true,
            supportsCompaction: false,
            supportsLocalLLMConfig: false
        )
        #expect(acpDispatchedCancelPres.primaryAction == TurnRecoveryAction.continueGeneration)
        #expect(acpDispatchedCancelPres.secondaryAction == nil)

        // Post-dispatch ACP transport error offers `.continueGeneration` + `.resetACPSession` (never duplicate `.retry`).
        let acpDispatchedErrPres = TurnNoticePresentation.build(
            kind: .failed(
                TurnFailedEvent(
                    domain: .transientInfra,
                    category: .acpSessionError,
                    code: "acp_transport_closed",
                    message: "Subprocess exited",
                    remotePromptDispatched: true
                )
            ),
            isLatestOnActivePath: true,
            hasPartialAssistantOutput: false,
            isInteractive: true,
            supportsCompaction: false,
            supportsLocalLLMConfig: false
        )
        #expect(acpDispatchedErrPres.primaryAction == TurnRecoveryAction.continueGeneration)
        #expect(acpDispatchedErrPres.secondaryAction == TurnRecoveryAction.resetACPSession)

        // Category-specific action routing when latest & interactive:
        let authPres = TurnNoticePresentation.build(
            kind: .failed(TurnFailedEvent(domain: .fatalTurn, category: .authentication, code: "http_401", message: "Unauthorized", httpStatusCode: 401, isRetryable: false)),
            isLatestOnActivePath: true,
            hasPartialAssistantOutput: false,
            isInteractive: true,
            supportsCompaction: true,
            supportsLocalLLMConfig: true
        )
        #expect(authPres.primaryAction == TurnRecoveryAction.openProviderSettings)
        #expect(authPres.secondaryAction == TurnRecoveryAction.retry)

        let overflowPres = TurnNoticePresentation.build(
            kind: .failed(TurnFailedEvent(domain: .fatalTurn, category: .contextOverflow, code: "context_length_exceeded", message: "Too long", httpStatusCode: 400, isRetryable: false)),
            isLatestOnActivePath: true,
            hasPartialAssistantOutput: false,
            isInteractive: true,
            supportsCompaction: true,
            supportsLocalLLMConfig: true
        )
        #expect(overflowPres.primaryAction == TurnRecoveryAction.compactAndRetry)

        let interruptedPres = TurnNoticePresentation.build(
            kind: .failed(TurnFailedEvent(domain: .transientInfra, category: .streamInterrupted, code: "conn_lost", message: "Socket dropped", httpStatusCode: nil, isRetryable: true)),
            isLatestOnActivePath: true,
            hasPartialAssistantOutput: true,
            isInteractive: true,
            supportsCompaction: true,
            supportsLocalLLMConfig: true
        )
        #expect(interruptedPres.primaryAction == TurnRecoveryAction.continueGeneration)
        #expect(interruptedPres.secondaryAction == TurnRecoveryAction.retry)
    }

    @Test("TurnStatusNoticeBlockCell height expands deterministically for diagnostics, cancelled strip is compact, and LiveStatusBlockCell renders retrying/stopping")
    @MainActor
    func turnStatusAndLiveStatusBlockHeightsAndRendering() {
        let width: CGFloat = 350
        let authFailure = TurnFailedEvent(
            domain: .fatalTurn,
            category: .authentication,
            code: "http_401",
            message: "Invalid API key sk-redacted",
            httpStatusCode: 401,
            isRetryable: false
        )
        let errorPres = TurnNoticePresentation.build(
            kind: .failed(authFailure),
            isLatestOnActivePath: true,
            hasPartialAssistantOutput: false,
            isInteractive: true,
            supportsCompaction: true,
            supportsLocalLLMConfig: true
        )
        let collapsedBlock = ChatDisplayBlock(
            id: "err-collapsed",
            messageID: "m-err",
            topSpacing: 0,
            kind: .turnStatusNotice(
                noticeID: "n1",
                nodeID: UUID(),
                presentation: errorPres,
                isExpanded: false,
                branchInfo: nil,
                isInteractive: true
            )
        )
        let expandedBlock = ChatDisplayBlock(
            id: "err-expanded",
            messageID: "m-err",
            topSpacing: 0,
            kind: .turnStatusNotice(
                noticeID: "n1",
                nodeID: UUID(),
                presentation: errorPres,
                isExpanded: true,
                branchInfo: nil,
                isInteractive: true
            )
        )
        let cancelPres = TurnNoticePresentation.build(
            kind: .cancelled(TurnCancelledEvent(reason: "User pressed stop")),
            isLatestOnActivePath: true,
            hasPartialAssistantOutput: true,
            isInteractive: true,
            supportsCompaction: true,
            supportsLocalLLMConfig: true
        )
        let cancelBlock = ChatDisplayBlock(
            id: "cancel-strip",
            messageID: "m-cancel",
            topSpacing: 0,
            kind: .turnStatusNotice(
                noticeID: "n2",
                nodeID: UUID(),
                presentation: cancelPres,
                isExpanded: false,
                branchInfo: nil,
                isInteractive: true
            )
        )

        let collapsedH = ChatBlockHeightCalculator.height(for: collapsedBlock, contentWidth: width)
        let expandedH = ChatBlockHeightCalculator.height(for: expandedBlock, contentWidth: width)
        let cancelH = ChatBlockHeightCalculator.height(for: cancelBlock, contentWidth: width)

        #expect(collapsedH > 0)
        #expect(expandedH > collapsedH)
        #expect(cancelH > 0 && cancelH < collapsedH)

        // Verify live status heights for `.retrying` and `.stopping`.
        let retryStatus = RetryStatus(attempt: 2, maxAttempts: 4, delayMilliseconds: 2_000, category: .rateLimited, reason: "429")
        let retryBlock = ChatDisplayBlock(id: "live-retry", messageID: "live", topSpacing: 0, kind: .liveStatus(state: .retrying(retryStatus)))
        let stoppingBlock = ChatDisplayBlock(id: "live-stop", messageID: "live", topSpacing: 0, kind: .liveStatus(state: .stopping))
        #expect(ChatBlockHeightCalculator.height(for: retryBlock, contentWidth: width) > 0)
        #expect(ChatBlockHeightCalculator.height(for: stoppingBlock, contentWidth: width) > 0)

        // Verify neutral tool_cancelled ToolExecutionDisplayItem semantics.
        let cancelledTool = ToolExecutionDisplayItem(
            callID: "c-stop",
            toolName: "shell_exec",
            argumentsJSON: #"{"command":"sleep 10"}"#,
            result: ToolResultRecord(callID: "c-stop", toolName: "shell_exec", output: "[Cancelled by user]", isError: false, errorCode: "tool_cancelled", durationMilliseconds: 0)
        )
        #expect(cancelledTool.result?.errorCode == "tool_cancelled")
        #expect(cancelledTool.isError == false)
    }

    @Test("AssistantFooterBlockCell adapts between two-row narrow layout and single-row wide layout with clean telemetry formatting")
    @MainActor
    func assistantFooterAdaptiveLayoutAndTelemetry() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniharness-footer-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let layout = WorkspaceStorageLayout(baseDirectory: tempRoot)
        try layout.ensureBaseDirectoriesExist()
        let resolver = ResourceURLResolver(layout: layout)
        let sessionID = SessionID()
        let nodeID = UUID()
        let prevID = UUID()
        let nextID = UUID()
        let branch = BranchSiblingInfo(
            parentID: nil,
            activeChildID: nodeID,
            siblingIDs: [prevID, nodeID, nextID],
            activeIndex: 1
        )
        let usage = TokenUsage(inputTokens: 12_400, outputTokens: 850, cachedInputTokens: 9_200)

        let blockWithTelemetry = ChatDisplayBlock(
            id: "footer-full",
            messageID: "m1",
            topSpacing: 0,
            kind: .assistantFooter(
                messageID: "m1",
                nodeID: nodeID,
                fullText: "Completed response.",
                modelID: "anthropic/claude-sonnet-4-20250514",
                usage: usage,
                finishReason: AssistantFinishReason.stop,
                isLatestOnActivePath: true,
                isStreaming: false,
                isInteractive: true,
                supportsBranching: true,
                embeddedResources: [],
                branchInfo: branch
            )
        )
        let blockWithoutTelemetry = ChatDisplayBlock(
            id: "footer-plain",
            messageID: "m2",
            topSpacing: 0,
            kind: .assistantFooter(
                messageID: "m2",
                nodeID: nodeID,
                fullText: "Completed response.",
                modelID: nil,
                usage: nil,
                finishReason: AssistantFinishReason.stop,
                isLatestOnActivePath: true,
                isStreaming: false,
                isInteractive: true,
                supportsBranching: true,
                embeddedResources: [],
                branchInfo: nil
            )
        )

        // 1. Deterministic height checks across narrow (iPhone) vs wide (iPad) widths.
        let narrowWidth: CGFloat = 350
        let wideWidth: CGFloat = 640
        let narrowTelemetryH = ChatBlockHeightCalculator.height(for: blockWithTelemetry, contentWidth: narrowWidth)
        let wideTelemetryH = ChatBlockHeightCalculator.height(for: blockWithTelemetry, contentWidth: wideWidth)
        let plainH = ChatBlockHeightCalculator.height(for: blockWithoutTelemetry, contentWidth: narrowWidth)

        #expect(plainH == ChatBlockMetrics.footerActionRowHeight)
        #expect(wideTelemetryH == ChatBlockMetrics.footerActionRowHeight)
        #expect(narrowTelemetryH >= ChatBlockMetrics.footerActionRowHeight + ChatBlockMetrics.footerRowSpacing + 18)

        // 2. Narrow iPhone cell places generous 36x36 actions + trailing branch stepper on Row 1 and borderless footnote metadata on Row 2.
        let narrowCell = AssistantFooterBlockCell(frame: CGRect(x: 0, y: 0, width: narrowWidth, height: narrowTelemetryH))
        narrowCell.configure(
            nodeID: nodeID,
            fullText: "Completed response.",
            modelID: "anthropic/claude-sonnet-4-20250514",
            usage: usage,
            finishReason: AssistantFinishReason.stop,
            isLatestOnActivePath: true,
            isStreaming: false,
            isInteractive: true,
            supportsBranching: true,
            isSpeaking: false,
            embeddedResources: [],
            branchInfo: branch,
            resolver: resolver,
            sessionID: sessionID,
            workingDirectory: "/",
            onOpenResource: { _ in },
            onToggleSpeak: { _, _ in },
            onShare: { _, _ in },
            onRegenerate: { _ in },
            onContinue: { _ in },
            onFork: { _ in },
            onSwitchBranch: { _ in }
        )

        #expect(narrowCell.visibleActionButtonFrames.count == 5)
        let firstAction = try #require(narrowCell.visibleActionButtonFrames.first)
        #expect(firstAction.width == 36)
        #expect(firstAction.height == ChatBlockMetrics.footerActionRowHeight)
        let narrowStepper = try #require(narrowCell.visibleBranchStepperFrame)
        let narrowMeta = try #require(narrowCell.visibleMetadataFrame)
        let lastNarrowAction = try #require(narrowCell.visibleActionButtonFrames.last)

        #expect(narrowStepper.minX >= lastNarrowAction.maxX)
        #expect(narrowStepper.maxX <= narrowWidth + 0.5)
        #expect(narrowMeta.minX == 0)
        #expect(narrowMeta.minY == ChatBlockMetrics.footerActionRowHeight + ChatBlockMetrics.footerRowSpacing)
        #expect(narrowMeta.maxY <= narrowTelemetryH + 0.5)
        #expect(narrowMeta.width <= narrowWidth + 0.5)

        // Verify clean formatted footnote copy.
        let metaText = try #require(narrowCell.displayedMetadataText)
        #expect(metaText.contains("claude-sonnet-4-20250514"))
        #expect(metaText.contains("↑12.4K  ↓850"))
        #expect(metaText.contains("74%"))

        // 3. Wide iPad cell keeps actions, stepper, and right-aligned metadata on a single non-overlapping row.
        let wideCell = AssistantFooterBlockCell(frame: CGRect(x: 0, y: 0, width: wideWidth, height: wideTelemetryH))
        wideCell.configure(
            nodeID: nodeID,
            fullText: "Completed response.",
            modelID: "anthropic/claude-sonnet-4-20250514",
            usage: usage,
            finishReason: AssistantFinishReason.stop,
            isLatestOnActivePath: true,
            isStreaming: false,
            isInteractive: true,
            supportsBranching: true,
            isSpeaking: false,
            embeddedResources: [],
            branchInfo: branch,
            resolver: resolver,
            sessionID: sessionID,
            workingDirectory: "/",
            onOpenResource: { _ in },
            onToggleSpeak: { _, _ in },
            onShare: { _, _ in },
            onRegenerate: { _ in },
            onContinue: { _ in },
            onFork: { _ in },
            onSwitchBranch: { _ in }
        )

        let wideStepper = try #require(wideCell.visibleBranchStepperFrame)
        let wideMeta = try #require(wideCell.visibleMetadataFrame)
        #expect(wideMeta.minX >= wideStepper.maxX + 15.5)
        #expect(wideMeta.maxX <= wideWidth + 0.5)
        #expect(wideMeta.maxY <= wideTelemetryH + 0.5)
    }
}
