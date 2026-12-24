import Foundation
import MiniRuntimeSPI

// MARK: - Search Provider & Configuration Types

/// Supported built-in search backends (pure Swift HTTP, zero WebKit dependency).
public enum WebSearchProviderKind: String, Sendable, Codable, CaseIterable, Hashable, Identifiable {
    case duckDuckGoFallback = "duckduckgo"
    case tavily
    case exa
    case brave
    case serper
    case searXNG = "searxng"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .duckDuckGoFallback: return "DuckDuckGo (No Key)"
        case .tavily: return "Tavily"
        case .exa: return "Exa"
        case .brave: return "Brave Search"
        case .serper: return "Serper (Google)"
        case .searXNG: return "SearXNG (Self-Hosted)"
        }
    }

    public var requiresAPIKey: Bool {
        switch self {
        case .duckDuckGoFallback, .searXNG:
            return false
        case .tavily, .exa, .brave, .serper:
            return true
        }
    }

    /// Canonical `SecretVault` key name used to store this provider's API key in Keychain.
    public var secretKeyName: String? {
        switch self {
        case .duckDuckGoFallback, .searXNG:
            return nil
        case .tavily:
            return "web_search.tavily.api_key"
        case .exa:
            return "web_search.exa.api_key"
        case .brave:
            return "web_search.brave.api_key"
        case .serper:
            return "web_search.serper.api_key"
        }
    }
}

/// User-Agent profile for the in-app WebView browser.
public enum WebBrowserUserAgentProfile: String, Sendable, Codable, CaseIterable, Hashable, Identifiable {
    case desktopSafari = "desktop_safari"
    case mobileSafari = "mobile_safari"
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .desktopSafari: return "Desktop Safari"
        case .mobileSafari: return "Mobile Safari"
        case .custom: return "Custom"
        }
    }

    public var userAgentString: String? {
        switch self {
        case .desktopSafari:
            return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        case .mobileSafari:
            return "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        case .custom:
            return nil
        }
    }

    public var defaultViewportSize: (width: Int, height: Int) {
        switch self {
        case .desktopSafari: return (1280, 800)
        case .mobileSafari, .custom: return (390, 844)
        }
    }

    public static func parse(_ raw: String?) -> WebBrowserUserAgentProfile? {
        guard let raw else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        switch key {
        case "desktop", "desktop_safari": return .desktopSafari
        case "mobile", "mobile_safari": return .mobileSafari
        case "custom": return .custom
        default: return nil
        }
    }
}

/// Immutable snapshot of built-in Web & Browser tool settings consumed by `MiniAgentCore`
/// and platform backends.
public struct WebToolsRuntimeSettings: Sendable, Codable, Equatable, Hashable {
    public var webSearchEnabled: Bool
    public var webFetchEnabled: Bool
    public var browserUseEnabled: Bool
    public var searchProvider: WebSearchProviderKind
    public var allowDuckDuckGoFallback: Bool
    public var searXNGBaseURL: String
    public var allowLoopbackAccess: Bool
    public var defaultUserAgent: WebBrowserUserAgentProfile
    public var customUserAgent: String
    public var persistBrowserSessionCookies: Bool

    public init(
        webSearchEnabled: Bool = true,
        webFetchEnabled: Bool = true,
        browserUseEnabled: Bool = true,
        searchProvider: WebSearchProviderKind = .duckDuckGoFallback,
        allowDuckDuckGoFallback: Bool = true,
        searXNGBaseURL: String = "",
        allowLoopbackAccess: Bool = false,
        defaultUserAgent: WebBrowserUserAgentProfile = .desktopSafari,
        customUserAgent: String = "",
        persistBrowserSessionCookies: Bool = false
    ) {
        self.webSearchEnabled = webSearchEnabled
        self.webFetchEnabled = webFetchEnabled
        self.browserUseEnabled = browserUseEnabled
        self.searchProvider = searchProvider
        self.allowDuckDuckGoFallback = allowDuckDuckGoFallback
        self.searXNGBaseURL = searXNGBaseURL
        self.allowLoopbackAccess = allowLoopbackAccess
        self.defaultUserAgent = defaultUserAgent
        self.customUserAgent = customUserAgent
        self.persistBrowserSessionCookies = persistBrowserSessionCookies
    }

    public static let `default` = WebToolsRuntimeSettings()
}

/// Closure/protocol provider returning the latest runtime web tool settings snapshot.
public protocol WebToolsSettingsProviding: Sendable {
    func currentWebToolsSettings() -> WebToolsRuntimeSettings
}

public struct StaticWebToolsSettingsProvider: WebToolsSettingsProviding, Sendable {
    private let settings: WebToolsRuntimeSettings

    public init(_ settings: WebToolsRuntimeSettings = .default) {
        self.settings = settings
    }

    public func currentWebToolsSettings() -> WebToolsRuntimeSettings {
        settings
    }
}

// MARK: - Web Search SPI

public enum WebSearchRecency: String, Sendable, Codable, CaseIterable, Hashable {
    case day
    case week
    case month
    case year
}

public struct WebSearchRequest: Sendable, Equatable, Hashable {
    public let query: String
    public let maxResults: Int
    public let includeDomains: [String]
    public let excludeDomains: [String]
    public let recency: WebSearchRecency?

    public init(
        query: String,
        maxResults: Int = 5,
        includeDomains: [String] = [],
        excludeDomains: [String] = [],
        recency: WebSearchRecency? = nil
    ) {
        self.query = query
        self.maxResults = min(max(1, maxResults), 10)
        self.includeDomains = includeDomains
        self.excludeDomains = excludeDomains
        self.recency = recency
    }
}

public struct WebSearchResultItem: Sendable, Codable, Equatable, Hashable {
    public let title: String
    public let url: String
    public let snippet: String
    public let publishedDate: String?

    public init(
        title: String,
        url: String,
        snippet: String,
        publishedDate: String? = nil
    ) {
        self.title = title
        self.url = url
        self.snippet = snippet
        self.publishedDate = publishedDate
    }
}

public struct WebSearchResponse: Sendable, Equatable, Hashable {
    public let provider: WebSearchProviderKind
    public let query: String
    public let items: [WebSearchResultItem]
    public let answerSummary: String?
    public let notice: String?

    public init(
        provider: WebSearchProviderKind,
        query: String,
        items: [WebSearchResultItem],
        answerSummary: String? = nil,
        notice: String? = nil
    ) {
        self.provider = provider
        self.query = query
        self.items = items
        self.answerSummary = answerSummary
        self.notice = notice
    }
}

public protocol WebSearchBackend: Sendable {
    func search(_ request: WebSearchRequest) async throws -> WebSearchResponse
}

// MARK: - Web Fetch SPI

public enum WebFetchMode: String, Sendable, Codable, CaseIterable, Hashable {
    case markdown
    case text
    case raw
}

public struct WebFetchRequest: Sendable, Equatable, Hashable {
    public let url: URL
    public let mode: WebFetchMode
    public let maxCharacters: Int
    public let allowLoopback: Bool

    public init(
        url: URL,
        mode: WebFetchMode = .markdown,
        maxCharacters: Int = 15_000,
        allowLoopback: Bool = false
    ) {
        self.url = url
        self.mode = mode
        self.maxCharacters = min(max(512, maxCharacters), 64_000)
        self.allowLoopback = allowLoopback
    }
}

public struct WebFetchResponse: Sendable, Equatable, Hashable {
    public let finalURL: String
    public let statusCode: Int
    public let contentType: String
    public let title: String?
    public let body: String
    public let wasTruncated: Bool
    public let looksLikeClientRenderedSPA: Bool
    public let renderedWithBrowser: Bool

    public init(
        finalURL: String,
        statusCode: Int,
        contentType: String,
        title: String?,
        body: String,
        wasTruncated: Bool = false,
        looksLikeClientRenderedSPA: Bool = false,
        renderedWithBrowser: Bool = false
    ) {
        self.finalURL = finalURL
        self.statusCode = statusCode
        self.contentType = contentType
        self.title = title
        self.body = body
        self.wasTruncated = wasTruncated
        self.looksLikeClientRenderedSPA = looksLikeClientRenderedSPA
        self.renderedWithBrowser = renderedWithBrowser
    }
}

public protocol WebFetchBackend: Sendable {
    func fetch(_ request: WebFetchRequest) async throws -> WebFetchResponse
}

// MARK: - WebView Browser SPI (Strong-Typed Orthogonal Operations)

/// Canonical action names exposed by `browser_use`.
public enum WebBrowserAction: String, Sendable, Codable, CaseIterable, Hashable {
    case read
    case snapshot
    case navigate
    case back
    case forward
    case reload
    case wait
    case click
    case type
    case select
    case pressKey = "press_key"
    case hover
    case scroll
    case screenshot
    case eval
    case listTabs = "list_tabs"
    case newTab = "new_tab"
    case closeTab = "close_tab"
    case getCookies = "get_cookies"
    case setCookies = "set_cookies"
    case configure

    /// Resolves canonical names and backward-compatible aliases (`get_readable`, `execute_js`,
    /// `wait_for_dom_stable`, `set_viewport`, `set_user_agent`).
    public static func parse(_ raw: String) -> WebBrowserAction? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        if let exact = WebBrowserAction(rawValue: normalized) {
            return exact
        }
        switch normalized {
        case "get_readable": return .read
        case "execute_js": return .eval
        case "wait_for_dom_stable": return .wait
        case "set_viewport", "set_user_agent": return .configure
        default: return nil
        }
    }
}

public enum WebBrowserScrollDirection: String, Sendable, Codable, CaseIterable, Hashable {
    case up
    case down
}

public enum WebBrowserSnapshotScope: String, Sendable, Codable, CaseIterable, Hashable {
    case viewport
    case full
}

public enum WebBrowserTarget: Sendable, Equatable, Hashable {
    case ref(String)
    case selector(String)
    case point(x: Int, y: Int)

    public var displayLabel: String {
        switch self {
        case .ref(let ref): return "@\(ref.replacingOccurrences(of: "^@", with: "", options: .regularExpression))"
        case .selector(let sel): return sel
        case .point(let x, let y): return "(\(x), \(y))"
        }
    }
}

public enum WebBrowserWaitCondition: Sendable, Equatable, Hashable {
    case selector(String)
    case text(String)
    case domIdle
}

public struct WebBrowserCookieInput: Sendable, Codable, Equatable, Hashable {
    public let name: String
    public let value: String
    public let domain: String?
    public let path: String?
    public let secure: Bool?
    public let httpOnly: Bool?
    public let expiresUnixSeconds: Double?

    public init(
        name: String,
        value: String,
        domain: String? = nil,
        path: String? = nil,
        secure: Bool? = nil,
        httpOnly: Bool? = nil,
        expiresUnixSeconds: Double? = nil
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.secure = secure
        self.httpOnly = httpOnly
        self.expiresUnixSeconds = expiresUnixSeconds
    }
}

/// Strongly-typed browser command replacing loosely coupled optional-field request bags.
public enum WebBrowserOperation: Sendable, Equatable, Hashable {
    case read(maxChars: Int? = nil)
    case snapshot(scope: WebBrowserSnapshotScope = .viewport)
    case navigate(url: String)
    case back
    case forward
    case reload
    case wait(condition: WebBrowserWaitCondition, timeoutSeconds: Int? = nil)
    case click(target: WebBrowserTarget)
    case type(target: WebBrowserTarget, text: String, clear: Bool = true, submit: Bool = false)
    case select(target: WebBrowserTarget, value: String? = nil, label: String? = nil)
    case pressKey(key: String, target: WebBrowserTarget? = nil)
    case hover(target: WebBrowserTarget)
    case scroll(direction: WebBrowserScrollDirection = .down, amount: Int? = nil, target: WebBrowserTarget? = nil)
    case screenshot(fullPage: Bool = false)
    case eval(script: String)
    case listTabs
    case newTab(url: String? = nil)
    case closeTab
    case getCookies(keywords: [String]? = nil, fuzzy: Bool = true)
    case setCookies([WebBrowserCookieInput])
    case configure(userAgent: String? = nil, viewportWidth: Int? = nil, viewportHeight: Int? = nil, resetViewport: Bool = false)

    public var action: WebBrowserAction {
        switch self {
        case .read: return .read
        case .snapshot: return .snapshot
        case .navigate: return .navigate
        case .back: return .back
        case .forward: return .forward
        case .reload: return .reload
        case .wait: return .wait
        case .click: return .click
        case .type: return .type
        case .select: return .select
        case .pressKey: return .pressKey
        case .hover: return .hover
        case .scroll: return .scroll
        case .screenshot: return .screenshot
        case .eval: return .eval
        case .listTabs: return .listTabs
        case .newTab: return .newTab
        case .closeTab: return .closeTab
        case .getCookies: return .getCookies
        case .setCookies: return .setCookies
        case .configure: return .configure
        }
    }

    public var targetURLForValidation: String? {
        switch self {
        case .navigate(let url):
            return url
        case .newTab(let url):
            return url
        default:
            return nil
        }
    }

    public var wrapsUntrustedPageContent: Bool {
        switch self {
        case .read, .snapshot, .eval:
            return true
        default:
            return false
        }
    }
}

public struct WebBrowserRequest: Sendable, Equatable, Hashable {
    public let sessionID: SessionID
    public let tabID: Int?
    public let operation: WebBrowserOperation
    public let allowLoopback: Bool

    public init(
        sessionID: SessionID,
        tabID: Int? = nil,
        operation: WebBrowserOperation,
        allowLoopback: Bool = false
    ) {
        self.sessionID = sessionID
        self.tabID = tabID
        self.operation = operation
        self.allowLoopback = allowLoopback
    }

    public var action: WebBrowserAction { operation.action }
}

public struct WebBrowserResponse: Sendable, Equatable, Hashable {
    public let text: String
    public let success: Bool
    public let errorCode: String?
    public let tabID: Int?
    public let pageURL: String?
    public let pageTitle: String?
    public let httpStatusCode: Int?
    public let navigated: Bool
    public let interceptedDialogs: [String]
    public let savedArtifactPath: String?
    public let savedCookieEnvPath: String?
    /// Raw JPEG bytes captured by `screenshot` when the caller/executor persists via SessionFileSystem.
    public let screenshotJPEGData: Data?
    /// Optional shell-exportable cookie file contents (never echoed into LLM text; written and registered with `Redactor`).
    public let cookieEnvScriptContent: String?
    public let cookieSecretValues: [String]
    /// Structured data exposed cleanly to CLI consumers (eliminating nested JSON-in-string escaping).
    public let structuredData: JSONValue?
    public let metadata: [String: String]

    public init(
        text: String,
        success: Bool = true,
        errorCode: String? = nil,
        tabID: Int? = nil,
        pageURL: String? = nil,
        pageTitle: String? = nil,
        httpStatusCode: Int? = nil,
        navigated: Bool = false,
        interceptedDialogs: [String] = [],
        savedArtifactPath: String? = nil,
        savedCookieEnvPath: String? = nil,
        screenshotJPEGData: Data? = nil,
        cookieEnvScriptContent: String? = nil,
        cookieSecretValues: [String] = [],
        structuredData: JSONValue? = nil,
        metadata: [String: String] = [:]
    ) {
        self.text = text
        self.success = success
        self.errorCode = errorCode
        self.tabID = tabID
        self.pageURL = pageURL
        self.pageTitle = pageTitle
        self.httpStatusCode = httpStatusCode
        self.navigated = navigated
        self.interceptedDialogs = interceptedDialogs
        self.savedArtifactPath = savedArtifactPath
        self.savedCookieEnvPath = savedCookieEnvPath
        self.screenshotJPEGData = screenshotJPEGData
        self.cookieEnvScriptContent = cookieEnvScriptContent
        self.cookieSecretValues = cookieSecretValues
        self.structuredData = structuredData
        self.metadata = metadata
    }
}

public protocol WebBrowserBackend: Sendable {
    func execute(_ request: WebBrowserRequest) async throws -> WebBrowserResponse

    /// Renders a URL via an isolated, one-shot browser tab (never mutating interactive session tabs)
    /// and returns clean Readability Markdown for `web_fetch` SPA escalation.
    func renderReadable(
        sessionID: SessionID,
        url: URL,
        allowLoopback: Bool,
        maxCharacters: Int
    ) async throws -> WebFetchResponse
}

public extension WebBrowserBackend {
    func renderReadable(
        sessionID: SessionID,
        url: URL,
        allowLoopback: Bool,
        maxCharacters: Int
    ) async throws -> WebFetchResponse {
        let nav = try await execute(
            WebBrowserRequest(
                sessionID: sessionID,
                operation: .navigate(url: url.absoluteString),
                allowLoopback: allowLoopback
            )
        )
        guard nav.success else {
            throw ModelRecoverableError(
                code: nav.errorCode ?? "browser_render_failed",
                message: nav.text
            )
        }
        let read = try await execute(
            WebBrowserRequest(
                sessionID: sessionID,
                tabID: nav.tabID,
                operation: .read(maxChars: maxCharacters),
                allowLoopback: allowLoopback
            )
        )
        guard read.success else {
            throw ModelRecoverableError(
                code: read.errorCode ?? "browser_extract_failed",
                message: read.text
            )
        }
        return WebFetchResponse(
            finalURL: read.pageURL ?? nav.pageURL ?? url.absoluteString,
            statusCode: nav.httpStatusCode ?? 200,
            contentType: "text/html (rendered)",
            title: read.pageTitle ?? nav.pageTitle,
            body: read.text,
            wasTruncated: read.text.contains("[Truncated at "),
            looksLikeClientRenderedSPA: false,
            renderedWithBrowser: true
        )
    }
}

// MARK: - Shared Cookie & Keyword Codec (Single Source of Truth)

public enum BrowserCookieCodecError: Error, Sendable, Equatable, LocalizedError {
    case emptyPayload
    case invalidUTF8
    case invalidJSON(String)
    case invalidFormat(String)

    public var errorDescription: String? {
        switch self {
        case .emptyPayload:
            return "Empty cookies payload."
        case .invalidUTF8:
            return "Cookies payload is not valid UTF-8."
        case .invalidJSON(let detail):
            return "Invalid cookies JSON: \(detail)"
        case .invalidFormat(let detail):
            return detail
        }
    }
}

public enum BrowserCookieCodec: Sendable {
    private struct CookieJSONItem: Decodable {
        let name: String
        let value: String
        let domain: String?
        let path: String?
        let secure: Bool?
        let http_only: Bool?
        let httpOnly: Bool?
        let expires: Double?
        let expirationDate: Double?
    }

    public static func parseKeywords(_ value: JSONValue?) -> [String]? {
        guard let value else { return nil }
        switch value {
        case .string(let s):
            let tokens = s
                .replacingOccurrences(of: ",", with: " ")
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
            return tokens.isEmpty ? nil : tokens
        case .array(let arr):
            let tokens = arr.compactMap { item -> String? in
                if case .string(let s) = item {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }
                return nil
            }
            return tokens.isEmpty ? nil : tokens
        default:
            return nil
        }
    }

    public static func parseJSONValue(_ value: JSONValue?) throws -> [WebBrowserCookieInput]? {
        guard let value else { return nil }
        switch value {
        case .string(let raw):
            return try parseString(raw)
        case .array:
            let data = try JSONEncoder().encode(value)
            return try parseString(String(decoding: data, as: UTF8.self))
        default:
            throw BrowserCookieCodecError.invalidFormat(
                "Expected a JSON array (or JSON-encoded string / Netscape cookies.txt) of cookie objects."
            )
        }
    }

    /// Parses either a JSON array of cookie objects or a Netscape `cookies.txt` file (TAB-separated).
    public static func parseString(_ raw: String) throws -> [WebBrowserCookieInput] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BrowserCookieCodecError.emptyPayload
        }

        if trimmed.hasPrefix("[") {
            guard let data = trimmed.data(using: .utf8) else {
                throw BrowserCookieCodecError.invalidUTF8
            }
            do {
                let items = try JSONDecoder().decode([CookieJSONItem].self, from: data)
                return items.map {
                    WebBrowserCookieInput(
                        name: $0.name,
                        value: $0.value,
                        domain: $0.domain,
                        path: $0.path,
                        secure: $0.secure,
                        httpOnly: $0.http_only ?? $0.httpOnly,
                        expiresUnixSeconds: $0.expires ?? $0.expirationDate
                    )
                }
            } catch {
                throw BrowserCookieCodecError.invalidJSON(error.localizedDescription)
            }
        }

        // Netscape cookies.txt: domain \t flag \t path \t secure \t expiration \t name \t value
        var results: [WebBrowserCookieInput] = []
        for rawLine in trimmed.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            var httpOnly = false
            if line.hasPrefix("#HttpOnly_") {
                httpOnly = true
                line = String(line.dropFirst("#HttpOnly_".count))
            } else if line.hasPrefix("#") {
                continue
            }
            let fields = line.components(separatedBy: "\t")
            guard fields.count >= 7 else { continue }
            let domain = fields[0].trimmingCharacters(in: .whitespaces)
            let path = fields[2].trimmingCharacters(in: .whitespaces)
            let secure = fields[3].trimmingCharacters(in: .whitespaces).uppercased() == "TRUE"
            let expiresVal = Double(fields[4].trimmingCharacters(in: .whitespaces))
            let expires = (expiresVal ?? 0) > 0 ? expiresVal : nil
            let name = fields[5]
            let value = fields[6...].joined(separator: "\t")
            guard !name.isEmpty else { continue }
            results.append(
                WebBrowserCookieInput(
                    name: name,
                    value: value,
                    domain: domain.isEmpty ? nil : domain,
                    path: path.isEmpty ? "/" : path,
                    secure: secure,
                    httpOnly: httpOnly,
                    expiresUnixSeconds: expires
                )
            )
        }
        guard !results.isEmpty else {
            throw BrowserCookieCodecError.invalidFormat(
                "No valid cookies found in JSON array or Netscape cookies.txt format."
            )
        }
        return results
    }
}
