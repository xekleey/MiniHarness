import Foundation
import MiniRuntimeSPI

// MARK: - Canonical Built-in Web Tool Names

public enum BuiltInWebToolName {
    public static let webSearch = "web_search"
    public static let webFetch = "web_fetch"
    public static let browserUse = "browser_use"

    public static let pluginID = "miniharness.builtin.web"
}

// MARK: - web_search

public struct WebSearchTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let query: String
        let max_results: Int?
        let include_domains: [String]?
        let exclude_domains: [String]?
        let recency: WebSearchRecency?
    }

    private let backend: any WebSearchBackend
    private let settingsProvider: any WebToolsSettingsProviding

    public let definition = ToolDefinition(
        name: BuiltInWebToolName.webSearch,
        description: "Search the web for up-to-date documentation, release notes, error messages, and reference URLs. Returns concise titles, URLs, and snippets. Prefer web_search before web_fetch or browser_use when you do not yet have a target URL.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "query": .object([
                    "type": .string("string"),
                    "description": .string("Search query string."),
                ]),
                "max_results": .object([
                    "type": .string("integer"),
                    "description": .string("Maximum number of results to return (1-10, default 5)."),
                ]),
                "include_domains": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string("Optional allowlist of domains to restrict search results (e.g. ['developer.apple.com', 'swift.org'])."),
                ]),
                "exclude_domains": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string("Optional domains to exclude from search results."),
                ]),
                "recency": .object([
                    "type": .string("string"),
                    "enum": .array(WebSearchRecency.allCases.map { .string($0.rawValue) }),
                    "description": .string("Optional freshness filter: day, week, month, or year."),
                ]),
            ],
            required: ["query"]
        ),
        concurrencyTrait: .readOnly,
        defaultRiskLevel: .low
    )

    public init(
        backend: any WebSearchBackend,
        settingsProvider: any WebToolsSettingsProviding = StaticWebToolsSettingsProvider()
    ) {
        self.backend = backend
        self.settingsProvider = settingsProvider
    }

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let settings = settingsProvider.currentWebToolsSettings()
        guard settings.webSearchEnabled else {
            throw ModelRecoverableError(
                code: "tool_disabled",
                message: "The web_search tool is disabled in Settings > Web & Browser Tools. Inform the user they can re-enable it there; do not retry."
            )
        }

        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        await context.emitProgress(.statusMessage(callID: context.callID, message: "Searching: \(args.query)"))

        let request = WebSearchRequest(
            query: args.query,
            maxResults: args.max_results ?? 5,
            includeDomains: args.include_domains ?? [],
            excludeDomains: args.exclude_domains ?? [],
            recency: args.recency
        )
        let response = try await backend.search(request)

        var lines: [String] = []
        lines.append("Provider: \(response.provider.displayName)")
        lines.append("Query: \(response.query)")
        if let notice = response.notice, !notice.isEmpty {
            lines.append("Notice: \(notice)")
        }
        if let answer = response.answerSummary, !answer.isEmpty {
            lines.append("")
            lines.append("Summary:")
            lines.append(answer)
        }
        lines.append("")
        if response.items.isEmpty {
            lines.append("No results found.")
        } else {
            lines.append("Results (\(response.items.count)):")
            for (idx, item) in response.items.enumerated() {
                var header = "\(idx + 1). \(item.title)"
                if let date = item.publishedDate, !date.isEmpty {
                    header += " (\(date))"
                }
                lines.append(header)
                lines.append("   URL: \(item.url)")
                if !item.snippet.isEmpty {
                    lines.append("   Snippet: \(item.snippet)")
                }
            }
        }

        let wrapped = WebURLValidator.wrapUntrustedContent(
            sourceURL: "search://\(response.provider.rawValue)",
            title: "Web Search: \(response.query)",
            body: lines.joined(separator: "\n")
        )
        return ToolOutputPayload(
            text: wrapped,
            metadata: [
                "provider": response.provider.rawValue,
                "result_count": String(response.items.count),
            ]
        )
    }
}

// MARK: - web_fetch

public struct WebFetchTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let url: String
        let mode: WebFetchMode?
        let render_js: Bool?
        let max_chars: Int?
    }

    private let fetchBackend: any WebFetchBackend
    private let browserBackend: (any WebBrowserBackend)?
    private let settingsProvider: any WebToolsSettingsProviding

    public let definition = ToolDefinition(
        name: BuiltInWebToolName.webFetch,
        description: "Fetch an HTTP(S) webpage and return clean Markdown or text. Fast and lightweight with zero browser overhead for static docs, articles, APIs, and raw files. Automatically renders via an isolated one-shot WebView when render_js=true or when a client-rendered SPA shell is detected (never disturbing open interactive tabs).",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "url": .object([
                    "type": .string("string"),
                    "description": .string("Target http:// or https:// URL to fetch."),
                ]),
                "mode": .object([
                    "type": .string("string"),
                    "enum": .array(WebFetchMode.allCases.map { .string($0.rawValue) }),
                    "description": .string("Output format: 'markdown' (default), 'text', or 'raw'."),
                ]),
                "render_js": .object([
                    "type": .string("boolean"),
                    "description": .string("Set true to render JavaScript via an isolated one-shot WebView before extracting readable content."),
                ]),
                "max_chars": .object([
                    "type": .string("integer"),
                    "description": .string("Maximum characters to return (512-64000, default 15000)."),
                ]),
            ],
            required: ["url"]
        ),
        concurrencyTrait: .readOnly,
        defaultRiskLevel: .low
    )

    public init(
        fetchBackend: any WebFetchBackend = URLSessionWebFetchBackend(),
        browserBackend: (any WebBrowserBackend)? = nil,
        settingsProvider: any WebToolsSettingsProviding = StaticWebToolsSettingsProvider()
    ) {
        self.fetchBackend = fetchBackend
        self.browserBackend = browserBackend
        self.settingsProvider = settingsProvider
    }

    public func policySubject(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) throws -> PolicySubject {
        let rawURL = (try? ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name).url)
        return .toolInvocation(
            toolName: definition.name,
            riskLevel: definition.defaultRiskLevel,
            summary: rawURL.map { "web_fetch -> \($0)" } ?? "web_fetch",
            scopeKey: "tool:\(definition.name)",
            targetPaths: [],
            workingDirectory: context.runtimeContext.workingDirectory,
            workspaceRoot: context.workspaceRoot,
            homeDirectory: context.runtime.descriptor.homeDirectory,
            externalURL: rawURL
        )
    }

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let settings = settingsProvider.currentWebToolsSettings()
        guard settings.webFetchEnabled else {
            throw ModelRecoverableError(
                code: "tool_disabled",
                message: "The web_fetch tool is disabled in Settings > Web & Browser Tools. Inform the user they can re-enable it there; do not retry."
            )
        }

        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        let validatedURL: URL
        do {
            validatedURL = try WebURLValidator.validate(rawURL: args.url, allowLoopback: settings.allowLoopbackAccess)
        } catch let error as WebURLValidationError {
            throw error.asModelRecoverableError()
        }

        let maxChars = min(max(512, args.max_chars ?? 15_000), 64_000)
        let mode = args.mode ?? .markdown
        let wantsJS = args.render_js ?? false

        await context.emitProgress(.statusMessage(callID: context.callID, message: "Fetching \(validatedURL.host ?? validatedURL.absoluteString)"))

        let response: WebFetchResponse
        if wantsJS {
            guard settings.browserUseEnabled, let browserBackend else {
                throw ModelRecoverableError(
                    code: "browser_unavailable",
                    message: "render_js=true requested, but the in-app WebView browser is disabled or unavailable.",
                    recoveryHint: "Retry web_fetch with render_js=false or enable In-App Browser in Settings > Web & Browser Tools."
                )
            }
            response = try await browserBackend.renderReadable(
                sessionID: context.sessionID,
                url: validatedURL,
                allowLoopback: settings.allowLoopbackAccess,
                maxCharacters: maxChars
            )
        } else {
            let direct = try await fetchBackend.fetch(
                WebFetchRequest(
                    url: validatedURL,
                    mode: mode,
                    maxCharacters: maxChars,
                    allowLoopback: settings.allowLoopbackAccess
                )
            )
            if direct.looksLikeClientRenderedSPA,
               settings.browserUseEnabled,
               let browserBackend {
                await context.emitProgress(.statusMessage(callID: context.callID, message: "SPA detected; rendering with isolated WebView…"))
                if let rendered = try? await browserBackend.renderReadable(
                    sessionID: context.sessionID,
                    url: validatedURL,
                    allowLoopback: settings.allowLoopbackAccess,
                    maxCharacters: maxChars
                ) {
                    response = rendered
                } else {
                    response = direct
                }
            } else {
                response = direct
            }
        }

        var headerLines: [String] = [
            "URL: \(response.finalURL)",
            "Status: \(response.statusCode) | Content-Type: \(response.contentType)\(response.renderedWithBrowser ? " | Rendered: WebView" : "")",
        ]
        if let title = response.title, !title.isEmpty {
            headerLines.append("Title: \(title)")
        }
        if response.looksLikeClientRenderedSPA && !response.renderedWithBrowser {
            headerLines.append("Note: This page appears to require client-side JavaScript rendering. Retry with browser_use or render_js=true.")
        }

        let contentBlock = WebURLValidator.wrapUntrustedContent(
            sourceURL: response.finalURL,
            title: response.title,
            body: response.body
        )
        return ToolOutputPayload(
            text: headerLines.joined(separator: "\n") + "\n\n" + contentBlock,
            metadata: [
                "final_url": response.finalURL,
                "status_code": String(response.statusCode),
                "rendered_with_browser": response.renderedWithBrowser ? "true" : "false",
            ]
        )
    }
}

// MARK: - browser_use

public struct BrowserUseTool: AgentTool, Sendable {
    private struct Arguments: Decodable {
        let action: String
        let tab_id: Int?
        let url: String?
        let scope: WebBrowserSnapshotScope?
        let max_chars: Int?
        let ref: String?
        let selector: String?
        let text: String?
        let clear: Bool?
        let submit: Bool?
        let value: String?
        let label: String?
        let key: String?
        let coordinate_x: Int?
        let coordinate_y: Int?
        let direction: WebBrowserScrollDirection?
        let amount: Int?
        let wait_selector: String?
        let wait_text: String?
        let timeout: Int?
        let script: String?
        let user_agent: String?
        let viewport_width: Int?
        let viewport_height: Int?
        let reset: Bool?
        let full_page: Bool?
        let keywords: JSONValue?
        let fuzzy: Bool?
        let cookies: JSONValue?
    }

    private let backend: any WebBrowserBackend
    private let settingsProvider: any WebToolsSettingsProviding

    public let definition = ToolDefinition(
        name: BuiltInWebToolName.browserUse,
        description: "Control the in-app multi-tab WKWebView browser for JavaScript apps, interactive workflows, authenticated pages (with user Take Over), and local/SSH port-forwarded web apps. Two clear page views: 'read' (Mozilla Readability Markdown for articles/docs) and 'snapshot' (viewport-first semantic tree with memory-backed @ref handles like 'e1', Shadow DOM & modal aware). Use 'click', 'type', 'select', 'press_key', 'hover', 'scroll', 'wait', or 'eval' (isolated JS escape hatch). Every response includes tab_id, HTTP status, navigation changes, and any intercepted JS dialogs.",
        parametersSchema: JSONValue.objectSchema(
            properties: [
                "action": .object([
                    "type": .string("string"),
                    "enum": .array(WebBrowserAction.allCases.map { .string($0.rawValue) }),
                    "description": .string("Browser action to execute."),
                ]),
                "tab_id": .object([
                    "type": .string("integer"),
                    "description": .string("Optional target tab ID (defaults to active tab; see list_tabs)."),
                ]),
                "url": .object([
                    "type": .string("string"),
                    "description": .string("Target http:// or https:// URL (for navigate or new_tab)."),
                ]),
                "scope": .object([
                    "type": .string("string"),
                    "enum": .array(WebBrowserSnapshotScope.allCases.map { .string($0.rawValue) }),
                    "description": .string("For snapshot: 'viewport' (default, fast & occlusion-filtered) or 'full' (entire document)."),
                ]),
                "max_chars": .object([
                    "type": .string("integer"),
                    "description": .string("Optional character cap for 'read' (default 20000)."),
                ]),
                "ref": .object([
                    "type": .string("string"),
                    "description": .string("Element ref from the latest snapshot (e.g. 'e1') for click, type, select, hover, press_key, or scroll."),
                ]),
                "selector": .object([
                    "type": .string("string"),
                    "description": .string("CSS selector fallback for click, type, select, hover, press_key, scroll container, or wait."),
                ]),
                "text": .object([
                    "type": .string("string"),
                    "description": .string("Text to enter (for type) or text substring to wait for (for wait)."),
                ]),
                "clear": .object([
                    "type": .string("boolean"),
                    "description": .string("For type: clear existing field value before typing (default true)."),
                ]),
                "submit": .object([
                    "type": .string("boolean"),
                    "description": .string("For type: press Enter / submit form after typing and await any triggered navigation."),
                ]),
                "value": .object([
                    "type": .string("string"),
                    "description": .string("For select: option value attribute to select."),
                ]),
                "label": .object([
                    "type": .string("string"),
                    "description": .string("For select: visible option text to select."),
                ]),
                "key": .object([
                    "type": .string("string"),
                    "description": .string("For press_key: key name such as 'Enter', 'Escape', 'Tab', 'Backspace', 'ArrowDown', 'ArrowUp', 'Space'."),
                ]),
                "coordinate_x": .object([
                    "type": .string("integer"),
                    "description": .string("Viewport X coordinate fallback for click."),
                ]),
                "coordinate_y": .object([
                    "type": .string("integer"),
                    "description": .string("Viewport Y coordinate fallback for click."),
                ]),
                "direction": .object([
                    "type": .string("string"),
                    "enum": .array(WebBrowserScrollDirection.allCases.map { .string($0.rawValue) }),
                    "description": .string("Scroll direction ('up' or 'down', default 'down')."),
                ]),
                "amount": .object([
                    "type": .string("integer"),
                    "description": .string("Scroll distance in CSS pixels (default 550)."),
                ]),
                "wait_selector": .object([
                    "type": .string("string"),
                    "description": .string("For wait: CSS selector to wait until visible."),
                ]),
                "wait_text": .object([
                    "type": .string("string"),
                    "description": .string("For wait: visible page text substring to wait for."),
                ]),
                "timeout": .object([
                    "type": .string("integer"),
                    "description": .string("Timeout in seconds for wait (default 10, max 30)."),
                ]),
                "script": .object([
                    "type": .string("string"),
                    "description": .string("Async JavaScript body for eval (supports top-level return & await inside isolated content world)."),
                ]),
                "user_agent": .object([
                    "type": .string("string"),
                    "enum": .array([.string("desktop_safari"), .string("mobile_safari")]),
                    "description": .string("For configure: switch tab User-Agent profile."),
                ]),
                "viewport_width": .object([
                    "type": .string("integer"),
                    "description": .string("For configure: logical viewport width in CSS pixels."),
                ]),
                "viewport_height": .object([
                    "type": .string("integer"),
                    "description": .string("For configure: logical viewport height in CSS pixels."),
                ]),
                "reset": .object([
                    "type": .string("boolean"),
                    "description": .string("For configure: reset viewport to the default size for the active User-Agent."),
                ]),
                "full_page": .object([
                    "type": .string("boolean"),
                    "description": .string("For screenshot: capture the full scrollable page (capped at 8192px)."),
                ]),
                "keywords": .object([
                    "type": .string("string"),
                    "description": .string("Optional space/comma-separated cookie name keywords for get_cookies."),
                ]),
                "fuzzy": .object([
                    "type": .string("boolean"),
                    "description": .string("For get_cookies: fuzzy substring match (default true) vs exact match."),
                ]),
                "cookies": .object([
                    "type": .string("string"),
                    "description": .string("For set_cookies: JSON array (or JSON string / Netscape cookies.txt) of cookie objects."),
                ]),
            ],
            required: ["action"]
        ),
        concurrencyTrait: .exclusive,
        defaultRiskLevel: .medium
    )

    public init(
        backend: any WebBrowserBackend,
        settingsProvider: any WebToolsSettingsProviding = StaticWebToolsSettingsProvider()
    ) {
        self.backend = backend
        self.settingsProvider = settingsProvider
    }

    public func policySubject(
        argumentsJSON: String,
        context: ToolInvocationContext
    ) throws -> PolicySubject {
        let decoded = try? ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        let resolvedAction = decoded.flatMap { WebBrowserAction.parse($0.action) }
        let actionLabel = resolvedAction?.rawValue ?? decoded?.action ?? "action"
        let rawURL = decoded?.url
        let summary = rawURL.map { "browser_use.\(actionLabel) -> \($0)" } ?? "browser_use.\(actionLabel)"
        return .toolInvocation(
            toolName: definition.name,
            riskLevel: definition.defaultRiskLevel,
            summary: summary,
            scopeKey: "tool:\(definition.name):\(actionLabel)",
            targetPaths: [],
            workingDirectory: context.runtimeContext.workingDirectory,
            workspaceRoot: context.workspaceRoot,
            homeDirectory: context.runtime.descriptor.homeDirectory,
            externalURL: rawURL
        )
    }

    public func execute(argumentsJSON: String, context: ToolInvocationContext) async throws -> ToolOutputPayload {
        let settings = settingsProvider.currentWebToolsSettings()
        guard settings.browserUseEnabled else {
            throw ModelRecoverableError(
                code: "tool_disabled",
                message: "The browser_use tool is disabled in Settings > Web & Browser Tools. Inform the user they can re-enable it there; do not retry."
            )
        }

        let args = try ToolArgumentDecoder.decode(Arguments.self, from: argumentsJSON, toolName: definition.name)
        let operation = try Self.buildOperation(from: args)

        if let rawURL = operation.targetURLForValidation,
           !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                _ = try WebURLValidator.validate(rawURL: rawURL, allowLoopback: settings.allowLoopbackAccess)
            } catch let error as WebURLValidationError {
                throw error.asModelRecoverableError()
            }
        }

        await context.emitProgress(
            .statusMessage(
                callID: context.callID,
                message: "Browser: \(operation.action.rawValue)\(operation.targetURLForValidation.map { " \($0)" } ?? "")"
            )
        )

        let request = WebBrowserRequest(
            sessionID: context.sessionID,
            tabID: args.tab_id,
            operation: operation,
            allowLoopback: settings.allowLoopbackAccess
        )
        let response = try await backend.execute(request)

        // Persist artifacts if the backend/executor returned raw payload instead of already writing them.
        let storagePaths = await context.runtime.sessionStoragePaths(for: context.sessionID)
        var artifactPaths: [String] = []
        var toolAttachments: [AttachmentDescriptor] = []
        var extraNotes: [String] = []

        if let saved = response.savedArtifactPath, !saved.isEmpty {
            artifactPaths.append(saved)
            extraNotes.append("Screenshot saved to: \(saved)")
            if let jpegData = response.screenshotJPEGData, !jpegData.isEmpty {
                toolAttachments.append(AttachmentIngestor.inspect(data: jpegData, path: saved))
            } else if let diskData = try? await context.fileSystem.readFile(at: saved),
                      AttachmentIngestor.isSupportedImageData(diskData, filename: saved) {
                toolAttachments.append(AttachmentIngestor.inspect(data: diskData, path: saved))
            } else {
                let inferred = AttachmentDescriptor.inferredFromLegacyPath(saved)
                if inferred.kind == .image {
                    toolAttachments.append(inferred)
                }
            }
        } else if let jpegData = response.screenshotJPEGData, !jpegData.isEmpty {
            let timestampMS = Int64(Date().timeIntervalSince1970 * 1000)
            let filename = "browser_\(timestampMS).jpg"
            let targetPath = "\(storagePaths.attachmentsDirectory)/\(filename)"
            try? await context.fileSystem.createDirectory(at: storagePaths.attachmentsDirectory, withIntermediateDirectories: true)
            try await context.fileSystem.writeFile(jpegData, at: targetPath)
            artifactPaths.append(targetPath)
            toolAttachments.append(AttachmentIngestor.inspect(data: jpegData, path: targetPath))
            extraNotes.append("Screenshot saved to: \(targetPath) (\(jpegData.count) bytes)")
        }

        for secret in response.cookieSecretValues where secret.count >= 6 {
            context.redactor?.registerSecret(secret)
        }
        if let savedEnv = response.savedCookieEnvPath, !savedEnv.isEmpty {
            artifactPaths.append(savedEnv)
            extraNotes.append("Cookie env script saved to: \(savedEnv)\nReuse in shell_exec via: . \(savedEnv) && curl ...")
        } else if let cookieScript = response.cookieEnvScriptContent, !cookieScript.isEmpty {
            let timestampMS = Int64(Date().timeIntervalSince1970 * 1000)
            let targetPath = "\(storagePaths.offloadsDirectory)/env_cookies_\(timestampMS).sh"
            try? await context.fileSystem.createDirectory(at: storagePaths.offloadsDirectory, withIntermediateDirectories: true)
            try await context.fileSystem.writeFile(Data(cookieScript.utf8), at: targetPath)
            artifactPaths.append(targetPath)
            extraNotes.append("Cookie env script saved to: \(targetPath)\nReuse in shell_exec via: . \(targetPath) && curl ...")
        }

        if !response.success {
            throw ModelRecoverableError(
                code: response.errorCode ?? "browser_action_failed",
                message: response.text
            )
        }

        var headerParts: [String] = []
        if let tabID = response.tabID {
            headerParts.append("Tab: \(tabID)")
        }
        if let status = response.httpStatusCode {
            headerParts.append("HTTP: \(status)")
        }
        if let title = response.pageTitle, !title.isEmpty {
            headerParts.append("Title: \(title)")
        }
        if let pageURL = response.pageURL, !pageURL.isEmpty {
            headerParts.append("URL: \(pageURL)")
        }
        if response.navigated {
            headerParts.append("Navigated")
        }

        var bodyParts: [String] = []
        if !headerParts.isEmpty {
            bodyParts.append(headerParts.joined(separator: " | "))
        }
        if !response.interceptedDialogs.isEmpty {
            let dialogLines = response.interceptedDialogs.map { "- \($0)" }.joined(separator: "\n")
            bodyParts.append("Intercepted JS dialogs:\n\(dialogLines)")
        }
        if !extraNotes.isEmpty {
            bodyParts.append(extraNotes.joined(separator: "\n"))
        }

        if !response.text.isEmpty {
            if operation.wrapsUntrustedPageContent {
                bodyParts.append(
                    WebURLValidator.wrapUntrustedContent(
                        sourceURL: response.pageURL ?? operation.targetURLForValidation ?? "browser://tab/\(response.tabID ?? 0)",
                        title: response.pageTitle,
                        body: response.text
                    )
                )
            } else {
                bodyParts.append(response.text)
            }
        }

        var metadata = response.metadata
        if let tabID = response.tabID {
            metadata["tab_id"] = String(tabID)
        }
        if let status = response.httpStatusCode {
            metadata["http_status"] = String(status)
        }
        if let pageURL = response.pageURL {
            metadata["page_url"] = pageURL
        }
        if let pageTitle = response.pageTitle {
            metadata["page_title"] = pageTitle
        }

        return ToolOutputPayload(
            text: bodyParts.joined(separator: "\n\n"),
            isError: false,
            errorCode: nil,
            artifactPaths: artifactPaths,
            metadata: metadata,
            attachments: toolAttachments
        )
    }

    private static func buildOperation(from args: Arguments) throws -> WebBrowserOperation {
        guard let action = WebBrowserAction.parse(args.action) else {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "Unsupported browser_use action '\(args.action)'. Allowed: \(WebBrowserAction.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }

        switch action {
        case .read:
            return .read(maxChars: args.max_chars)

        case .snapshot:
            return .snapshot(scope: args.scope ?? .viewport)

        case .navigate:
            guard let rawURL = args.url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty else {
                throw ModelRecoverableError(code: "invalid_arguments", message: "Missing required 'url' for action='navigate'.")
            }
            return .navigate(url: rawURL)

        case .back:
            return .back
        case .forward:
            return .forward
        case .reload:
            return .reload

        case .wait:
            let condition: WebBrowserWaitCondition
            if let sel = nonEmpty(args.wait_selector) ?? nonEmpty(args.selector) {
                condition = .selector(sel)
            } else if let txt = nonEmpty(args.wait_text) ?? nonEmpty(args.text) {
                condition = .text(txt)
            } else {
                condition = .domIdle
            }
            return .wait(condition: condition, timeoutSeconds: args.timeout)

        case .click:
            guard let target = resolveTarget(args, allowPoint: true) else {
                throw ModelRecoverableError(
                    code: "invalid_arguments",
                    message: "Action 'click' requires 'ref', 'selector', or ('coordinate_x' and 'coordinate_y')."
                )
            }
            return .click(target: target)

        case .type:
            guard let target = resolveTarget(args, allowPoint: false) else {
                throw ModelRecoverableError(code: "invalid_arguments", message: "Action 'type' requires 'ref' or 'selector'.")
            }
            guard let text = args.text else {
                throw ModelRecoverableError(code: "invalid_arguments", message: "Action 'type' requires 'text'.")
            }
            return .type(target: target, text: text, clear: args.clear ?? true, submit: args.submit ?? false)

        case .select:
            guard let target = resolveTarget(args, allowPoint: false) else {
                throw ModelRecoverableError(code: "invalid_arguments", message: "Action 'select' requires 'ref' or 'selector'.")
            }
            let value = nonEmpty(args.value)
            let label = nonEmpty(args.label) ?? nonEmpty(args.text)
            guard value != nil || label != nil else {
                throw ModelRecoverableError(code: "invalid_arguments", message: "Action 'select' requires 'value' or 'label'.")
            }
            return .select(target: target, value: value, label: label)

        case .pressKey:
            guard let key = nonEmpty(args.key) else {
                throw ModelRecoverableError(code: "invalid_arguments", message: "Action 'press_key' requires 'key' (e.g. 'Enter', 'Escape', 'Tab').")
            }
            return .pressKey(key: key, target: resolveTarget(args, allowPoint: false))

        case .hover:
            guard let target = resolveTarget(args, allowPoint: false) else {
                throw ModelRecoverableError(code: "invalid_arguments", message: "Action 'hover' requires 'ref' or 'selector'.")
            }
            return .hover(target: target)

        case .scroll:
            return .scroll(
                direction: args.direction ?? .down,
                amount: args.amount,
                target: resolveTarget(args, allowPoint: false)
            )

        case .screenshot:
            return .screenshot(fullPage: args.full_page ?? false)

        case .eval:
            guard let script = nonEmpty(args.script) else {
                throw ModelRecoverableError(code: "invalid_arguments", message: "Action 'eval' requires non-empty 'script'.")
            }
            return .eval(script: script)

        case .listTabs:
            return .listTabs
        case .newTab:
            return .newTab(url: nonEmpty(args.url))
        case .closeTab:
            return .closeTab

        case .getCookies:
            return .getCookies(
                keywords: BrowserCookieCodec.parseKeywords(args.keywords),
                fuzzy: args.fuzzy ?? true
            )

        case .setCookies:
            do {
                guard let cookies = try BrowserCookieCodec.parseJSONValue(args.cookies), !cookies.isEmpty else {
                    throw ModelRecoverableError(code: "invalid_arguments", message: "Action 'set_cookies' requires non-empty 'cookies'.")
                }
                return .setCookies(cookies)
            } catch let error as BrowserCookieCodecError {
                throw ModelRecoverableError(code: "invalid_arguments", message: error.localizedDescription)
            }

        case .configure:
            let hasUA = nonEmpty(args.user_agent) != nil
            let hasViewport = args.viewport_width != nil || args.viewport_height != nil
            let reset = args.reset ?? false
            guard hasUA || hasViewport || reset else {
                throw ModelRecoverableError(
                    code: "invalid_arguments",
                    message: "Action 'configure' requires 'user_agent', ('viewport_width' and 'viewport_height'), or 'reset=true'."
                )
            }
            if hasViewport && (args.viewport_width == nil || args.viewport_height == nil) {
                throw ModelRecoverableError(
                    code: "invalid_arguments",
                    message: "Provide both 'viewport_width' and 'viewport_height' when resizing viewport."
                )
            }
            return .configure(
                userAgent: nonEmpty(args.user_agent),
                viewportWidth: args.viewport_width,
                viewportHeight: args.viewport_height,
                resetViewport: reset
            )
        }
    }

    private static func resolveTarget(_ args: Arguments, allowPoint: Bool) -> WebBrowserTarget? {
        if let ref = nonEmpty(args.ref) {
            return .ref(ref)
        }
        if let sel = nonEmpty(args.selector) {
            return .selector(sel)
        }
        if allowPoint, let x = args.coordinate_x, let y = args.coordinate_y {
            return .point(x: x, y: y)
        }
        return nil
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

// MARK: - BuiltInWebToolPlugin

/// Declarative `ToolPlugin` contributing the currently enabled subset of built-in web tools
/// (`web_search`, `web_fetch`, `browser_use`) to `ToolRegistry` without coupling `MiniAgentCore`
/// to UIKit or WebKit.
public struct BuiltInWebToolPlugin: ToolPlugin, Sendable {
    public let id: String = BuiltInWebToolName.pluginID
    public let displayName: String = "Built-in Web & Browser Tools"
    public let version: String = "2.0.0"
    public let tools: [any AgentTool]

    public init(
        settings: WebToolsRuntimeSettings,
        settingsProvider: any WebToolsSettingsProviding,
        searchBackend: (any WebSearchBackend)? = nil,
        fetchBackend: (any WebFetchBackend)? = nil,
        browserBackend: (any WebBrowserBackend)? = nil
    ) {
        var enabledTools: [any AgentTool] = []
        if settings.webSearchEnabled, let searchBackend {
            enabledTools.append(WebSearchTool(backend: searchBackend, settingsProvider: settingsProvider))
        }
        if settings.webFetchEnabled, let fetchBackend {
            enabledTools.append(
                WebFetchTool(
                    fetchBackend: fetchBackend,
                    browserBackend: browserBackend,
                    settingsProvider: settingsProvider
                )
            )
        }
        if settings.browserUseEnabled, let browserBackend {
            enabledTools.append(BrowserUseTool(backend: browserBackend, settingsProvider: settingsProvider))
        }
        self.tools = enabledTools
    }
}

public extension ToolRegistry {
    /// Atomically replaces the registered `BuiltInWebToolPlugin` to match the latest switches.
    /// Disabled tools are removed from both `allDefinitions()` and `StaticPrefixBuilder`.
    func syncBuiltInWebTools(
        settings: WebToolsRuntimeSettings,
        settingsProvider: any WebToolsSettingsProviding,
        searchBackend: (any WebSearchBackend)? = nil,
        fetchBackend: (any WebFetchBackend)? = nil,
        browserBackend: (any WebBrowserBackend)? = nil
    ) async throws {
        if registeredPluginIDs().contains(BuiltInWebToolName.pluginID) {
            try await unregisterPlugin(id: BuiltInWebToolName.pluginID)
        }
        let plugin = BuiltInWebToolPlugin(
            settings: settings,
            settingsProvider: settingsProvider,
            searchBackend: searchBackend,
            fetchBackend: fetchBackend,
            browserBackend: browserBackend
        )
        if !plugin.tools.isEmpty {
            try await registerPlugin(plugin)
        }
    }
}
