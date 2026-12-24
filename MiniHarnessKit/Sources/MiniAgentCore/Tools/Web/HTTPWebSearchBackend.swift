import Foundation
import MiniRuntimeSPI
import os

// MARK: - Pure Swift Multi-Provider Web Search Backend

/// Pure Swift HTTP web search backend supporting Tavily, Exa, Brave Search, Serper,
/// self-hosted SearXNG, and a zero-key DuckDuckGo HTML fallback.
///
/// Uses `LLMHTTPTransport` so production uses `URLSessionHTTPTransport` while unit tests
/// run 100% offline with deterministic mocked HTTP responses.
public actor HTTPWebSearchBackend: WebSearchBackend {
    private struct CacheKey: Hashable {
        let provider: WebSearchProviderKind
        let query: String
        let maxResults: Int
        let includeDomains: [String]
        let excludeDomains: [String]
        let recency: WebSearchRecency?
        let searXNGBaseURL: String
    }

    private struct CacheEntry {
        let response: WebSearchResponse
        let expiresAt: Date
    }

    private let settingsProvider: any WebToolsSettingsProviding
    private let secretVault: (any SecretVault)?
    private let transport: any LLMHTTPTransport
    private let cacheTTLSeconds: TimeInterval
    private let nowProvider: @Sendable () -> Date
    private var cache: [CacheKey: CacheEntry] = [:]

    public init(
        settingsProvider: any WebToolsSettingsProviding,
        secretVault: (any SecretVault)? = nil,
        transport: any LLMHTTPTransport = URLSessionHTTPTransport(),
        cacheTTLSeconds: TimeInterval = 120,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.settingsProvider = settingsProvider
        self.secretVault = secretVault
        self.transport = transport
        self.cacheTTLSeconds = max(0, cacheTTLSeconds)
        self.nowProvider = nowProvider
    }

    public func search(_ request: WebSearchRequest) async throws -> WebSearchResponse {
        let trimmedQuery = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            throw ModelRecoverableError(
                code: "invalid_arguments",
                message: "Search query must not be empty.",
                recoveryHint: "Provide a concise search query string."
            )
        }

        let settings = settingsProvider.currentWebToolsSettings()
        let effectiveProvider = try await resolveProvider(for: settings)
        let normalizedRequest = WebSearchRequest(
            query: trimmedQuery,
            maxResults: request.maxResults,
            includeDomains: request.includeDomains.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            excludeDomains: request.excludeDomains.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            recency: request.recency
        )

        let cacheKey = CacheKey(
            provider: effectiveProvider.provider,
            query: normalizedRequest.query,
            maxResults: normalizedRequest.maxResults,
            includeDomains: normalizedRequest.includeDomains,
            excludeDomains: normalizedRequest.excludeDomains,
            recency: normalizedRequest.recency,
            searXNGBaseURL: settings.searXNGBaseURL
        )

        let now = nowProvider()
        if cacheTTLSeconds > 0, let entry = cache[cacheKey], entry.expiresAt > now {
            return entry.response
        }

        let response: WebSearchResponse
        switch effectiveProvider.provider {
        case .tavily:
            response = try await searchTavily(normalizedRequest, apiKey: effectiveProvider.apiKey ?? "")
        case .exa:
            response = try await searchExa(normalizedRequest, apiKey: effectiveProvider.apiKey ?? "")
        case .brave:
            response = try await searchBrave(normalizedRequest, apiKey: effectiveProvider.apiKey ?? "")
        case .serper:
            response = try await searchSerper(normalizedRequest, apiKey: effectiveProvider.apiKey ?? "")
        case .searXNG:
            response = try await searchSearXNG(
                normalizedRequest,
                baseURLString: settings.searXNGBaseURL,
                allowLoopback: settings.allowLoopbackAccess
            )
        case .duckDuckGoFallback:
            response = try await searchDuckDuckGo(
                normalizedRequest,
                fallbackNotice: effectiveProvider.fallbackNotice
            )
        }

        if cacheTTLSeconds > 0 {
            pruneExpiredCache(now: now)
            cache[cacheKey] = CacheEntry(
                response: response,
                expiresAt: now.addingTimeInterval(cacheTTLSeconds)
            )
        }
        return response
    }

    public func clearCache() {
        cache.removeAll()
    }

    // MARK: - Provider Resolution

    private struct ResolvedProvider {
        let provider: WebSearchProviderKind
        let apiKey: String?
        let fallbackNotice: String?
    }

    private func resolveProvider(for settings: WebToolsRuntimeSettings) async throws -> ResolvedProvider {
        let configured = settings.searchProvider

        if configured == .searXNG {
            let trimmed = settings.searXNGBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return ResolvedProvider(provider: .searXNG, apiKey: nil, fallbackNotice: nil)
            }
            if settings.allowDuckDuckGoFallback {
                return ResolvedProvider(
                    provider: .duckDuckGoFallback,
                    apiKey: nil,
                    fallbackNotice: "SearXNG base URL is not configured; fell back to DuckDuckGo."
                )
            }
            throw ModelRecoverableError(
                code: "search_not_configured",
                message: "SearXNG is selected as the search provider, but no SearXNG Base URL is configured.",
                recoveryHint: "Configure a SearXNG URL or select another search provider in Settings > Web & Browser Tools."
            )
        }

        if let secretKey = configured.secretKeyName {
            if let key = try await secretVault?.secret(forKey: secretKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !key.isEmpty {
                return ResolvedProvider(provider: configured, apiKey: key, fallbackNotice: nil)
            }
            if settings.allowDuckDuckGoFallback {
                return ResolvedProvider(
                    provider: .duckDuckGoFallback,
                    apiKey: nil,
                    fallbackNotice: "\(configured.displayName) API key is not configured; fell back to DuckDuckGo."
                )
            }
            throw ModelRecoverableError(
                code: "search_api_key_missing",
                message: "\(configured.displayName) API key is missing from Keychain.",
                recoveryHint: "Add your \(configured.displayName) API key or enable DuckDuckGo fallback in Settings > Web & Browser Tools."
            )
        }

        return ResolvedProvider(provider: .duckDuckGoFallback, apiKey: nil, fallbackNotice: nil)
    }

    // MARK: - Tavily

    private func searchTavily(_ request: WebSearchRequest, apiKey: String) async throws -> WebSearchResponse {
        var payload: [String: Any] = [
            "api_key": apiKey,
            "query": request.query,
            "max_results": request.maxResults,
            "search_depth": "basic",
            "include_answer": true,
        ]
        if !request.includeDomains.isEmpty {
            payload["include_domains"] = request.includeDomains
        }
        if !request.excludeDomains.isEmpty {
            payload["exclude_domains"] = request.excludeDomains
        }
        if let recency = request.recency {
            payload["time_range"] = recency.rawValue
        }

        var urlRequest = URLRequest(url: URL(string: "https://api.tavily.com/search")!)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 20
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await executeHTTP(urlRequest, providerName: "Tavily")
        let decoded = try decodeJSONObject(data, providerName: "Tavily")
        let answer = (decoded["answer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawResults = (decoded["results"] as? [[String: Any]]) ?? []
        let items = rawResults.prefix(request.maxResults).compactMap { item -> WebSearchResultItem? in
            guard let url = item["url"] as? String, !url.isEmpty else { return nil }
            let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? url
            let content = (item["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let published = item["published_date"] as? String
            return WebSearchResultItem(title: title, url: url, snippet: content, publishedDate: published)
        }
        return WebSearchResponse(
            provider: .tavily,
            query: request.query,
            items: items,
            answerSummary: answer?.isEmpty == true ? nil : answer
        )
    }

    // MARK: - Exa

    private func searchExa(_ request: WebSearchRequest, apiKey: String) async throws -> WebSearchResponse {
        var payload: [String: Any] = [
            "query": request.query,
            "numResults": request.maxResults,
            "type": "auto",
            "contents": [
                "highlights": [
                    "numSentences": 3,
                    "highlightsPerUrl": 2,
                ],
            ],
        ]
        if !request.includeDomains.isEmpty {
            payload["includeDomains"] = request.includeDomains
        }
        if !request.excludeDomains.isEmpty {
            payload["excludeDomains"] = request.excludeDomains
        }
        if let recency = request.recency {
            payload["startPublishedDate"] = Self.isoStartDate(for: recency, now: nowProvider())
        }

        var urlRequest = URLRequest(url: URL(string: "https://api.exa.ai/search")!)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 20
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await executeHTTP(urlRequest, providerName: "Exa")
        let decoded = try decodeJSONObject(data, providerName: "Exa")
        let rawResults = (decoded["results"] as? [[String: Any]]) ?? []
        let items = rawResults.prefix(request.maxResults).compactMap { item -> WebSearchResultItem? in
            guard let url = item["url"] as? String, !url.isEmpty else { return nil }
            let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? url
            let highlights = (item["highlights"] as? [String])?.joined(separator: " … ")
            let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = (highlights?.isEmpty == false ? highlights : text) ?? ""
            let published = item["publishedDate"] as? String
            return WebSearchResultItem(title: title, url: url, snippet: String(snippet.prefix(600)), publishedDate: published)
        }
        return WebSearchResponse(provider: .exa, query: request.query, items: items)
    }

    // MARK: - Brave Search

    private func searchBrave(_ request: WebSearchRequest, apiKey: String) async throws -> WebSearchResponse {
        var components = URLComponents(string: "https://api.search.brave.com/res/v1/web/search")!
        let query = Self.applyDomainOperators(to: request.query, include: request.includeDomains, exclude: request.excludeDomains)
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "count", value: String(request.maxResults)),
        ]
        if let recency = request.recency {
            let freshness: String
            switch recency {
            case .day: freshness = "pd"
            case .week: freshness = "pw"
            case .month: freshness = "pm"
            case .year: freshness = "py"
            }
            queryItems.append(URLQueryItem(name: "freshness", value: freshness))
        }
        components.queryItems = queryItems
        guard let requestURL = components.url else {
            throw ModelRecoverableError(code: "invalid_search_url", message: "Failed to construct Brave Search request URL.")
        }

        var urlRequest = URLRequest(url: requestURL)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = 20
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "X-Subscription-Token")

        let data = try await executeHTTP(urlRequest, providerName: "Brave Search")
        let decoded = try decodeJSONObject(data, providerName: "Brave Search")
        let web = decoded["web"] as? [String: Any]
        let rawResults = (web?["results"] as? [[String: Any]]) ?? []
        let items = rawResults.prefix(request.maxResults).compactMap { item -> WebSearchResultItem? in
            guard let url = item["url"] as? String, !url.isEmpty else { return nil }
            let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? url
            let desc = (item["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let age = item["age"] as? String
            return WebSearchResultItem(title: title, url: url, snippet: desc, publishedDate: age)
        }
        return WebSearchResponse(provider: .brave, query: request.query, items: items)
    }

    // MARK: - Serper (Google SERP)

    private func searchSerper(_ request: WebSearchRequest, apiKey: String) async throws -> WebSearchResponse {
        let query = Self.applyDomainOperators(to: request.query, include: request.includeDomains, exclude: request.excludeDomains)
        var payload: [String: Any] = [
            "q": query,
            "num": request.maxResults,
        ]
        if let recency = request.recency {
            switch recency {
            case .day: payload["tbs"] = "qdr:d"
            case .week: payload["tbs"] = "qdr:w"
            case .month: payload["tbs"] = "qdr:m"
            case .year: payload["tbs"] = "qdr:y"
            }
        }

        var urlRequest = URLRequest(url: URL(string: "https://google.serper.dev/search")!)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 20
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "X-API-KEY")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data = try await executeHTTP(urlRequest, providerName: "Serper")
        let decoded = try decodeJSONObject(data, providerName: "Serper")
        let answerBox = decoded["answerBox"] as? [String: Any]
        let answer = (answerBox?["answer"] as? String) ?? (answerBox?["snippet"] as? String)
        let organic = (decoded["organic"] as? [[String: Any]]) ?? []
        let items = organic.prefix(request.maxResults).compactMap { item -> WebSearchResultItem? in
            guard let url = item["link"] as? String, !url.isEmpty else { return nil }
            let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? url
            let snippet = (item["snippet"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let date = item["date"] as? String
            return WebSearchResultItem(title: title, url: url, snippet: snippet, publishedDate: date)
        }
        return WebSearchResponse(
            provider: .serper,
            query: request.query,
            items: items,
            answerSummary: answer
        )
    }

    // MARK: - SearXNG (Self-Hosted)

    private func searchSearXNG(
        _ request: WebSearchRequest,
        baseURLString: String,
        allowLoopback: Bool
    ) async throws -> WebSearchResponse {
        let baseURL: URL
        do {
            baseURL = try WebURLValidator.validate(rawURL: baseURLString, allowLoopback: allowLoopback)
        } catch let error as WebURLValidationError {
            throw error.asModelRecoverableError()
        }

        var searchURL = baseURL
        if !searchURL.path.hasSuffix("/search") {
            searchURL = searchURL.appendingPathComponent("search")
        }
        guard var components = URLComponents(url: searchURL, resolvingAgainstBaseURL: true) else {
            throw ModelRecoverableError(code: "invalid_searxng_url", message: "Invalid SearXNG base URL '\(baseURLString)'.")
        }
        let query = Self.applyDomainOperators(to: request.query, include: request.includeDomains, exclude: request.excludeDomains)
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "format", value: "json"),
        ]
        if let recency = request.recency {
            queryItems.append(URLQueryItem(name: "time_range", value: recency.rawValue))
        }
        components.queryItems = queryItems
        guard let requestURL = components.url else {
            throw ModelRecoverableError(code: "invalid_searxng_url", message: "Failed to construct SearXNG request URL.")
        }

        var urlRequest = URLRequest(url: requestURL)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = 20
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("MiniHarness/1.0", forHTTPHeaderField: "User-Agent")

        let data = try await executeHTTP(urlRequest, providerName: "SearXNG")
        let decoded = try decodeJSONObject(data, providerName: "SearXNG")
        let rawResults = (decoded["results"] as? [[String: Any]]) ?? []
        let items = rawResults.prefix(request.maxResults).compactMap { item -> WebSearchResultItem? in
            guard let url = item["url"] as? String, !url.isEmpty else { return nil }
            let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? url
            let content = (item["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let published = item["publishedDate"] as? String
            return WebSearchResultItem(title: title, url: url, snippet: content, publishedDate: published)
        }
        return WebSearchResponse(provider: .searXNG, query: request.query, items: items)
    }

    // MARK: - DuckDuckGo HTML Fallback (Zero-Key)

    private func searchDuckDuckGo(
        _ request: WebSearchRequest,
        fallbackNotice: String?
    ) async throws -> WebSearchResponse {
        let query = Self.applyDomainOperators(to: request.query, include: request.includeDomains, exclude: request.excludeDomains)
        var components = URLComponents(string: "https://html.duckduckgo.com/html/")!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let requestURL = components.url else {
            throw ModelRecoverableError(code: "invalid_search_url", message: "Failed to construct DuckDuckGo search request URL.")
        }

        var urlRequest = URLRequest(url: requestURL)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = 20
        urlRequest.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        urlRequest.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        let data = try await executeHTTP(urlRequest, providerName: "DuckDuckGo")
        let html = String(decoding: data, as: UTF8.self)
        if html.localizedCaseInsensitiveContains("anomaly-modal") || html.localizedCaseInsensitiveContains("bot challenge") {
            throw ModelRecoverableError(
                code: "search_rate_limited",
                message: "DuckDuckGo fallback triggered an anti-bot rate limit.",
                recoveryHint: "Configure Tavily, Exa, Brave Search, Serper, or SearXNG in Settings > Web & Browser Tools for reliable search."
            )
        }

        let items = Self.parseDuckDuckGoHTML(html, maxResults: request.maxResults)
        return WebSearchResponse(
            provider: .duckDuckGoFallback,
            query: request.query,
            items: items,
            notice: fallbackNotice
        )
    }

    // MARK: - HTML Parsing & Query Helpers

    internal static func parseDuckDuckGoHTML(_ html: String, maxResults: Int) -> [WebSearchResultItem] {
        // Match result title anchors: <a ... class="result__a" href="...">Title</a>
        let linkPattern = #"<a[^>]*class="[^"]*result__a[^"]*"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#
        let snippetPattern = #"<(?:a|div)[^>]*class="[^"]*result__snippet[^"]*"[^>]*>(.*?)</(?:a|div)>"#

        guard let linkRegex = try? NSRegularExpression(pattern: linkPattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let snippetRegex = try? NSRegularExpression(pattern: snippetPattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return []
        }

        let nsHTML = html as NSString
        let fullRange = NSRange(location: 0, length: nsHTML.length)
        let linkMatches = linkRegex.matches(in: html, range: fullRange)
        let snippetMatches = snippetRegex.matches(in: html, range: fullRange)

        var results: [WebSearchResultItem] = []
        results.reserveCapacity(min(maxResults, linkMatches.count))

        for (index, match) in linkMatches.enumerated() {
            if results.count >= maxResults { break }
            guard match.numberOfRanges >= 3 else { continue }
            let rawHref = HTMLMarkdownCleaner.decodeEntities(nsHTML.substring(with: match.range(at: 1)))
            let resolvedURL = unwrapDuckDuckGoURL(rawHref)
            guard !resolvedURL.isEmpty else { continue }

            let rawTitle = nsHTML.substring(with: match.range(at: 2))
            let title = HTMLMarkdownCleaner.stripTagsAndDecode(rawTitle)

            var snippet = ""
            if index < snippetMatches.count, snippetMatches[index].numberOfRanges >= 2 {
                snippet = HTMLMarkdownCleaner.stripTagsAndDecode(nsHTML.substring(with: snippetMatches[index].range(at: 1)))
            }

            results.append(
                WebSearchResultItem(
                    title: title.isEmpty ? resolvedURL : title,
                    url: resolvedURL,
                    snippet: snippet
                )
            )
        }
        return results
    }

    internal static func unwrapDuckDuckGoURL(_ rawHref: String) -> String {
        let normalized = rawHref.hasPrefix("//") ? "https:\(rawHref)" : rawHref
        if let components = URLComponents(string: normalized),
           let uddg = components.queryItems?.first(where: { $0.name == "uddg" })?.value,
           !uddg.isEmpty {
            return uddg
        }
        return normalized
    }

    internal static func applyDomainOperators(
        to query: String,
        include: [String],
        exclude: [String]
    ) -> String {
        var parts = [query]
        if include.count == 1 {
            parts.append("site:\(include[0])")
        } else if include.count > 1 {
            let group = include.map { "site:\($0)" }.joined(separator: " OR ")
            parts.append("(\(group))")
        }
        for domain in exclude {
            parts.append("-site:\(domain)")
        }
        return parts.joined(separator: " ")
    }

    private static func isoStartDate(for recency: WebSearchRecency, now: Date) -> String {
        let seconds: TimeInterval
        switch recency {
        case .day: seconds = 86_400
        case .week: seconds = 86_400 * 7
        case .month: seconds = 86_400 * 30
        case .year: seconds = 86_400 * 365
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: now.addingTimeInterval(-seconds))
    }

    // MARK: - HTTP Execution Helpers

    private func executeHTTP(_ request: URLRequest, providerName: String) async throws -> Data {
        let response: LLMHTTPStreamResponse
        do {
            response = try await transport.stream(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ModelRecoverableError(
                code: "search_network_error",
                message: "\(providerName) search request failed: \(error.localizedDescription)",
                recoveryHint: "Check network connectivity or try a simpler query."
            )
        }

        var collected = Data()
        let maxBytes = 1_048_576
        do {
            for try await chunk in response.bodyChunks {
                let remaining = maxBytes - collected.count
                guard remaining > 0 else { break }
                if chunk.count <= remaining {
                    collected.append(chunk)
                } else {
                    collected.append(chunk.prefix(remaining))
                    break
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ModelRecoverableError(
                code: "search_stream_error",
                message: "Interrupted while reading \(providerName) search response: \(error.localizedDescription)"
            )
        }

        guard (200..<300).contains(response.statusCode) else {
            let preview = String(decoding: collected.prefix(500), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let hint: String
            if response.statusCode == 401 || response.statusCode == 403 {
                hint = "Verify the \(providerName) API key in Settings > Web & Browser Tools."
            } else if response.statusCode == 429 {
                hint = "Rate limit exceeded on \(providerName). Wait briefly or switch search providers in Settings."
            } else {
                hint = "Retry with a shorter query or switch search provider."
            }
            throw ModelRecoverableError(
                code: "search_http_\(response.statusCode)",
                message: "\(providerName) returned HTTP \(response.statusCode)\(preview.isEmpty ? "" : ": \(preview)")",
                recoveryHint: hint
            )
        }

        return collected
    }

    private func decodeJSONObject(_ data: Data, providerName: String) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ModelRecoverableError(
                code: "search_invalid_json",
                message: "\(providerName) returned an unexpected non-JSON response."
            )
        }
        return object
    }

    private func pruneExpiredCache(now: Date) {
        cache = cache.filter { $0.value.expiresAt > now }
        if cache.count > 64 {
            cache.removeAll()
        }
    }
}
