import Foundation
import os

// MARK: - Pure Swift Lightweight Web Fetch Backend

/// Lightweight HTTP page fetcher with SSRF-validated redirect handling, bounded body download,
/// pure-Swift HTML-to-Markdown cleaning, and client-rendered SPA shell detection.
public final class URLSessionWebFetchBackend: WebFetchBackend, @unchecked Sendable {
    public typealias RawFetcher = @Sendable (URLRequest, Bool) async throws -> RawFetchResult

    public struct RawFetchResult: Sendable, Equatable {
        public let finalURL: String
        public let statusCode: Int
        public let contentType: String
        public let data: Data
        public let wasByteCapped: Bool

        public init(
            finalURL: String,
            statusCode: Int,
            contentType: String,
            data: Data,
            wasByteCapped: Bool = false
        ) {
            self.finalURL = finalURL
            self.statusCode = statusCode
            self.contentType = contentType
            self.data = data
            self.wasByteCapped = wasByteCapped
        }
    }

    private let maxDownloadBytes: Int
    private let timeoutSeconds: TimeInterval
    private let isVerifiedTailnetPeer: (@Sendable (String) -> Bool)?
    private let rawFetcher: RawFetcher

    public init(
        maxDownloadBytes: Int = 2 * 1024 * 1024,
        timeoutSeconds: TimeInterval = 20,
        isVerifiedTailnetPeer: (@Sendable (String) -> Bool)? = nil,
        tailscaleSessionConfigurationProvider: (@Sendable (URL) -> URLSessionConfiguration?)? = nil,
        rawFetcher: RawFetcher? = nil
    ) {
        let clampedBytes = max(4_096, maxDownloadBytes)
        let clampedTimeout = max(3, timeoutSeconds)
        self.maxDownloadBytes = clampedBytes
        self.timeoutSeconds = clampedTimeout
        self.isVerifiedTailnetPeer = isVerifiedTailnetPeer
        self.rawFetcher = rawFetcher ?? { request, allowLoopback in
            try await Self.performURLSessionFetch(
                request: request,
                allowLoopback: allowLoopback,
                maxBytes: clampedBytes,
                isVerifiedTailnetPeer: isVerifiedTailnetPeer,
                tailscaleSessionConfigurationProvider: tailscaleSessionConfigurationProvider
            )
        }
    }

    public func fetch(_ request: WebFetchRequest) async throws -> WebFetchResponse {
        let validatedURL: URL
        do {
            validatedURL = try WebURLValidator.validate(
                url: request.url,
                allowLoopback: request.allowLoopback,
                isVerifiedTailnetPeer: isVerifiedTailnetPeer
            )
        } catch let error as WebURLValidationError {
            throw error.asModelRecoverableError()
        }

        var urlRequest = URLRequest(url: validatedURL)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = timeoutSeconds
        urlRequest.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        urlRequest.setValue(
            "text/markdown, text/html;q=0.9, application/xhtml+xml;q=0.8, text/plain;q=0.7, application/json;q=0.6, */*;q=0.1",
            forHTTPHeaderField: "Accept"
        )

        let raw: RawFetchResult
        do {
            raw = try await rawFetcher(urlRequest, request.allowLoopback)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as WebURLValidationError {
            throw error.asModelRecoverableError()
        } catch let error as ModelRecoverableError {
            throw error
        } catch {
            throw ModelRecoverableError(
                code: "fetch_network_error",
                message: "Failed to fetch '\(validatedURL.absoluteString)': \(error.localizedDescription)",
                recoveryHint: "Check URL spelling or retry with browser_use if the site blocks direct HTTP clients."
            )
        }

        guard (200..<300).contains(raw.statusCode) else {
            let hint: String
            if raw.statusCode == 403 || raw.statusCode == 429 || raw.statusCode == 503 {
                hint = "The server rejected the direct HTTP request (possibly anti-bot protection). Try web_fetch with render_js=true or browser_use."
            } else {
                hint = "Verify the URL exists and is publicly reachable."
            }
            throw ModelRecoverableError(
                code: "fetch_http_\(raw.statusCode)",
                message: "HTTP \(raw.statusCode) while fetching '\(raw.finalURL)'.",
                recoveryHint: hint
            )
        }

        let normalizedCT = raw.contentType.lowercased()
        let isHTML = normalizedCT.contains("text/html") || normalizedCT.contains("application/xhtml")
        let isTextual = isHTML
            || normalizedCT.hasPrefix("text/")
            || normalizedCT.contains("json")
            || normalizedCT.contains("xml")
            || normalizedCT.contains("javascript")
            || normalizedCT.contains("yaml")
            || normalizedCT.isEmpty

        guard isTextual else {
            return WebFetchResponse(
                finalURL: raw.finalURL,
                statusCode: raw.statusCode,
                contentType: raw.contentType,
                title: nil,
                body: "[Binary response omitted: content-type='\(raw.contentType)', bytes=\(raw.data.count). Use shell_exec (curl) or browser_use if you need to download this asset.]",
                wasTruncated: false,
                looksLikeClientRenderedSPA: false,
                renderedWithBrowser: false
            )
        }

        let decodedString = Self.decodeText(raw.data, contentType: raw.contentType)
        let title: String?
        let cleanedBody: String
        let looksLikeSPA: Bool

        if isHTML {
            title = HTMLMarkdownCleaner.extractTitle(from: decodedString)
            switch request.mode {
            case .raw:
                cleanedBody = decodedString
                looksLikeSPA = false
            case .text:
                cleanedBody = HTMLMarkdownCleaner.htmlToPlainText(decodedString)
                looksLikeSPA = HTMLMarkdownCleaner.detectClientRenderedSPA(rawHTML: decodedString, extractedText: cleanedBody)
            case .markdown:
                cleanedBody = HTMLMarkdownCleaner.htmlToMarkdown(decodedString, baseURL: URL(string: raw.finalURL))
                looksLikeSPA = HTMLMarkdownCleaner.detectClientRenderedSPA(rawHTML: decodedString, extractedText: cleanedBody)
            }
        } else {
            title = nil
            cleanedBody = decodedString.trimmingCharacters(in: .whitespacesAndNewlines)
            looksLikeSPA = false
        }

        let finalBody: String
        let truncated: Bool
        if cleanedBody.count > request.maxCharacters {
            finalBody = String(cleanedBody.prefix(request.maxCharacters)) + "\n\n[Truncated at \(request.maxCharacters) characters]"
            truncated = true
        } else {
            finalBody = cleanedBody
            truncated = raw.wasByteCapped
        }

        return WebFetchResponse(
            finalURL: raw.finalURL,
            statusCode: raw.statusCode,
            contentType: raw.contentType,
            title: title,
            body: finalBody,
            wasTruncated: truncated,
            looksLikeClientRenderedSPA: looksLikeSPA,
            renderedWithBrowser: false
        )
    }

    // MARK: - Redirect-Safe URLSession Implementation

    private static func performURLSessionFetch(
        request: URLRequest,
        allowLoopback: Bool,
        maxBytes: Int,
        isVerifiedTailnetPeer: (@Sendable (String) -> Bool)?,
        tailscaleSessionConfigurationProvider: (@Sendable (URL) -> URLSessionConfiguration?)?
    ) async throws -> RawFetchResult {
        try Task.checkCancellation()

        let tailscaleConfig = request.url.flatMap { tailscaleSessionConfigurationProvider?($0) }
        let startedOnTailnet = (tailscaleConfig != nil)
        let delegate = SafeRedirectFetchDelegate(
            allowLoopback: allowLoopback,
            maxBytes: maxBytes,
            startedOnTailnet: startedOnTailnet,
            isVerifiedTailnetPeer: isVerifiedTailnetPeer
        )
        let config = (tailscaleConfig?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)

        return try await withTaskCancellationHandler {
            try await delegate.start(task: task, session: session)
        } onCancel: {
            delegate.cancel()
        }
    }

    private static func decodeText(_ data: Data, contentType: String) -> String {
        let lower = contentType.lowercased()
        if lower.contains("iso-8859-1") || lower.contains("latin1"),
           let latin = String(data: data, encoding: .isoLatin1) {
            return latin
        }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class SafeRedirectFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var task: URLSessionDataTask?
        var session: URLSession?
        var continuation: CheckedContinuation<URLSessionWebFetchBackend.RawFetchResult, Error>?
        var response: HTTPURLResponse?
        var collected = Data()
        var wasByteCapped: Bool = false
        var redirectError: Error?
        var finished: Bool = false
        var cancelled: Bool = false
    }

    private let allowLoopback: Bool
    private let maxBytes: Int
    private let startedOnTailnet: Bool
    private let isVerifiedTailnetPeer: (@Sendable (String) -> Bool)?
    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(
        allowLoopback: Bool,
        maxBytes: Int,
        startedOnTailnet: Bool,
        isVerifiedTailnetPeer: (@Sendable (String) -> Bool)?
    ) {
        self.allowLoopback = allowLoopback
        self.maxBytes = maxBytes
        self.startedOnTailnet = startedOnTailnet
        self.isVerifiedTailnetPeer = isVerifiedTailnetPeer
    }

    func start(
        task: URLSessionDataTask,
        session: URLSession
    ) async throws -> URLSessionWebFetchBackend.RawFetchResult {
        try await withCheckedThrowingContinuation { continuation in
            let shouldCancel = lock.withLock { state -> Bool in
                state.task = task
                state.session = session
                if state.cancelled {
                    state.finished = true
                    return true
                }
                state.continuation = continuation
                return false
            }
            if shouldCancel {
                task.cancel()
                session.invalidateAndCancel()
                continuation.resume(throwing: CancellationError())
                return
            }
            task.resume()
        }
    }

    func cancel() {
        let action: (URLSessionDataTask?, URLSession?, CheckedContinuation<URLSessionWebFetchBackend.RawFetchResult, Error>?) = lock.withLock { state in
            state.cancelled = true
            guard !state.finished else { return (nil, nil, nil) }
            state.finished = true
            let cont = state.continuation
            state.continuation = nil
            return (state.task, state.session, cont)
        }
        action.0?.cancel()
        action.1?.invalidateAndCancel()
        action.2?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let targetURL = request.url else {
            completionHandler(nil)
            return
        }
        do {
            let validated = try WebURLValidator.validate(
                url: targetURL,
                allowLoopback: allowLoopback,
                isVerifiedTailnetPeer: isVerifiedTailnetPeer
            )
            let hopHost = validated.host?.lowercased() ?? ""
            let hopIsTailnet = isVerifiedTailnetPeer?(hopHost) ?? false
            // Reject cross-boundary redirects (Tailnet <-> public) rather than reusing a mismatched proxy session.
            if hopIsTailnet != startedOnTailnet {
                throw WebURLValidationError.blockedPrivateNetwork(
                    host: hopHost.isEmpty ? targetURL.absoluteString : hopHost,
                    reason: "cross-boundary redirect between Tailnet and public network"
                )
            }
            completionHandler(request)
        } catch {
            lock.withLock { state in
                state.redirectError = error
            }
            completionHandler(nil)
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        lock.withLock { state in
            state.response = http
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let hitCap = lock.withLock { state -> Bool in
            let remaining = maxBytes - state.collected.count
            guard remaining > 0 else {
                state.wasByteCapped = true
                return true
            }
            if data.count <= remaining {
                state.collected.append(data)
                return false
            } else {
                state.collected.append(data.prefix(remaining))
                state.wasByteCapped = true
                return true
            }
        }
        if hitCap {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let snapshot: (
            cont: CheckedContinuation<URLSessionWebFetchBackend.RawFetchResult, Error>?,
            session: URLSession?,
            result: Result<URLSessionWebFetchBackend.RawFetchResult, Error>
        ) = lock.withLock { state in
            guard !state.finished else { return (nil, nil, .failure(CancellationError())) }
            state.finished = true
            let cont = state.continuation
            state.continuation = nil

            if let redirectError = state.redirectError {
                return (cont, state.session, .failure(redirectError))
            }

            if let http = state.response, state.wasByteCapped {
                let result = URLSessionWebFetchBackend.RawFetchResult(
                    finalURL: http.url?.absoluteString ?? task.originalRequest?.url?.absoluteString ?? "",
                    statusCode: http.statusCode,
                    contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "",
                    data: state.collected,
                    wasByteCapped: true
                )
                return (cont, state.session, .success(result))
            }

            if let error {
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    return (cont, state.session, .failure(CancellationError()))
                }
                return (cont, state.session, .failure(error))
            }

            guard let http = state.response else {
                return (cont, state.session, .failure(
                    ModelRecoverableError(code: "empty_http_response", message: "Server closed connection without an HTTP response.")
                ))
            }

            let result = URLSessionWebFetchBackend.RawFetchResult(
                finalURL: http.url?.absoluteString ?? task.originalRequest?.url?.absoluteString ?? "",
                statusCode: http.statusCode,
                contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "",
                data: state.collected,
                wasByteCapped: state.wasByteCapped
            )
            return (cont, state.session, .success(result))
        }

        snapshot.session?.finishTasksAndInvalidate()
        snapshot.cont?.resume(with: snapshot.result)
    }
}

// MARK: - Pure Swift HTML -> Markdown / Text Cleaner & SPA Detector

public enum HTMLMarkdownCleaner: Sendable {
    // Precompiled static regexes (avoid per-request NSRegularExpression compilation on large HTML pages).
    private static let titleRegex = compile(#"<title[^>]*>(.*?)</title>"#, [.caseInsensitive, .dotMatchesLineSeparators])
    private static let commentRegex = compile(#"<!--.*?-->"#, [.dotMatchesLineSeparators])
    private static let nonContentBlockRegexes: [NSRegularExpression] = [
        "script", "style", "noscript", "template", "svg", "iframe", "nav", "footer", "aside",
    ].compactMap { compile(#"<\#($0)\b[^>]*>.*?</\#($0)>"#, [.caseInsensitive, .dotMatchesLineSeparators]) }
    private static let headerBlockRegex = compile(#"<header\b[^>]*>.*?</header>"#, [.caseInsensitive, .dotMatchesLineSeparators])
    private static let preCodeRegex = compile(#"<pre[^>]*>\s*<code[^>]*>(.*?)</code>\s*</pre>"#, [.caseInsensitive, .dotMatchesLineSeparators])
    private static let inlineCodeRegex = compile(#"<code[^>]*>(.*?)</code>"#, [.caseInsensitive, .dotMatchesLineSeparators])
    private static let headingRegexes: [(Int, NSRegularExpression)] = (1...6).compactMap { level in
        compile(#"<h\#(level)[^>]*>(.*?)</h\#(level)>"#, [.caseInsensitive, .dotMatchesLineSeparators]).map { (level, $0) }
    }
    private static let linkRegex = compile(#"<a[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#, [.caseInsensitive, .dotMatchesLineSeparators])
    private static let listItemRegex = compile(#"<li[^>]*>(.*?)</li>"#, [.caseInsensitive, .dotMatchesLineSeparators])
    private static let markdownBreakRegex = compile(#"<(?:/p|/div|/section|/article|/blockquote|/tr|br\s*/?|hr\s*/?)[^>]*>"#, [.caseInsensitive])
    private static let plainTextBreakRegex = compile(#"<(?:/p|/div|/li|/h[1-6]|/tr|br\s*/?)[^>]*>"#, [.caseInsensitive])
    private static let stripTagsRegex = compile(#"<[^>]+>"#, [.dotMatchesLineSeparators])
    private static let numericEntityRegex = compile(#"&#(x?[0-9a-fA-F]+);"#, [])
    private static let whitespaceCollapseRegex = compile(#"\s+"#, [])
    private static let horizontalSpaceRegex = compile(#"[ \t]+"#, [])

    private static func compile(_ pattern: String, _ options: NSRegularExpression.Options) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    public static func extractTitle(from html: String) -> String? {
        guard let regex = titleRegex else { return nil }
        let ns = html as NSString
        guard let match = regex.firstMatch(in: html, range: NSRange(location: 0, length: min(ns.length, 65_536))),
              match.numberOfRanges >= 2 else {
            return nil
        }
        let cleaned = stripTagsAndDecode(ns.substring(with: match.range(at: 1)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func htmlToMarkdown(_ html: String, baseURL: URL? = nil) -> String {
        var working = removeNonContentBlocks(html)

        // Preserve fenced code blocks before stripping tags.
        working = replaceRegex(working, regex: preCodeRegex) { groups in
            let code = decodeEntities(stripTagsOnly(groups[1])).trimmingCharacters(in: .newlines)
            return "\n```\n\(code)\n```\n"
        }

        // Inline code
        working = replaceRegex(working, regex: inlineCodeRegex) { groups in
            let code = decodeEntities(stripTagsOnly(groups[1])).trimmingCharacters(in: .whitespacesAndNewlines)
            return code.isEmpty ? "" : "`\(code)`"
        }

        // Headings h1..h6
        for (level, regex) in headingRegexes {
            let prefix = String(repeating: "#", count: level)
            working = replaceRegex(working, regex: regex) { groups in
                let text = stripTagsAndDecode(groups[1])
                return text.isEmpty ? "" : "\n\n\(prefix) \(text)\n\n"
            }
        }

        // Links <a href="...">text</a>
        working = replaceRegex(working, regex: linkRegex) { groups in
            let rawHref = decodeEntities(groups[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let label = stripTagsAndDecode(groups[2])
            guard !label.isEmpty else { return "" }
            if rawHref.isEmpty || rawHref.hasPrefix("#") || rawHref.lowercased().hasPrefix("javascript:") {
                return label
            }
            let resolved: String
            if let baseURL, let abs = URL(string: rawHref, relativeTo: baseURL)?.absoluteURL.absoluteString {
                resolved = abs
            } else {
                resolved = rawHref
            }
            return "[\(label)](\(resolved))"
        }

        // List items
        working = replaceRegex(working, regex: listItemRegex) { groups in
            let item = stripTagsAndDecode(groups[1])
            return item.isEmpty ? "" : "\n- \(item)"
        }

        // Block breaks
        working = replaceSimple(working, regex: markdownBreakRegex, with: "\n")
        working = stripTagsOnly(working)
        working = decodeEntities(working)
        return normalizeWhitespace(working)
    }

    public static func htmlToPlainText(_ html: String) -> String {
        var working = removeNonContentBlocks(html)
        working = replaceSimple(working, regex: plainTextBreakRegex, with: "\n")
        working = stripTagsOnly(working)
        working = decodeEntities(working)
        return normalizeWhitespace(working)
    }

    /// Detects pages that delivered a client-rendered JavaScript shell with little or no static main content.
    public static func detectClientRenderedSPA(rawHTML: String, extractedText: String) -> Bool {
        // Measure body text after stripping header chrome so verbose banners/footers don't hide an empty SPA mount.
        let bodyWithoutHeader = replaceSimple(removeNonContentBlocks(rawHTML), regex: headerBlockRegex, with: "")
        let mainText = decodeEntities(stripTagsOnly(bodyWithoutHeader))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLength = min(extractedText.trimmingCharacters(in: .whitespacesAndNewlines).count, mainText.count)
        if effectiveLength >= 320 {
            return false
        }
        let lower = rawHTML.lowercased()
        let hasJSBootSignals = lower.contains("<script")
            && (
                lower.contains("id=\"root\"")
                    || lower.contains("id='root'")
                    || lower.contains("id=\"app\"")
                    || lower.contains("id='app'")
                    || lower.contains("id=\"__next\"")
                    || lower.contains("id=\"__nuxt\"")
                    || lower.contains("enable javascript")
                    || lower.contains("requires javascript")
                    || lower.contains("you need to enable javascript")
                    || (effectiveLength < 120 && rawHTML.count > 4_000)
            )
        return hasJSBootSignals
    }

    public static func stripTagsAndDecode(_ raw: String) -> String {
        let decoded = decodeEntities(stripTagsOnly(raw))
        return replaceSimple(decoded, regex: whitespaceCollapseRegex, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func decodeEntities(_ input: String) -> String {
        var text = input
        let named: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&mdash;", "—"),
            ("&ndash;", "–"),
            ("&hellip;", "…"),
            ("&copy;", "©"),
        ]
        for (entity, replacement) in named {
            if text.contains(entity) {
                text = text.replacingOccurrences(of: entity, with: replacement)
            }
        }
        if text.contains("&#") {
            text = replaceRegex(text, regex: numericEntityRegex) { groups in
                let token = groups[1]
                let codePoint: UInt32?
                if token.lowercased().hasPrefix("x") {
                    codePoint = UInt32(token.dropFirst(), radix: 16)
                } else {
                    codePoint = UInt32(token, radix: 10)
                }
                if let cp = codePoint, let scalar = UnicodeScalar(cp) {
                    return String(scalar)
                }
                return groups[0]
            }
        }
        return text
    }

    private static func removeNonContentBlocks(_ html: String) -> String {
        var working = replaceSimple(html, regex: commentRegex, with: "")
        for regex in nonContentBlockRegexes {
            working = replaceSimple(working, regex: regex, with: "")
        }
        return working
    }

    private static func stripTagsOnly(_ input: String) -> String {
        replaceSimple(input, regex: stripTagsRegex, with: "")
    }

    private static func normalizeWhitespace(_ input: String) -> String {
        let lines = input
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { line -> String in
                if line.hasPrefix("```") || line.hasPrefix("    ") {
                    return line
                }
                return replaceSimple(line, regex: horizontalSpaceRegex, with: " ")
                    .trimmingCharacters(in: .whitespaces)
            }

        var output: [String] = []
        var consecutiveEmpty = 0
        for line in lines {
            if line.isEmpty {
                consecutiveEmpty += 1
                if consecutiveEmpty <= 1 && !output.isEmpty {
                    output.append("")
                }
            } else {
                consecutiveEmpty = 0
                output.append(line)
            }
        }
        while output.last == "" {
            output.removeLast()
        }
        return output.joined(separator: "\n")
    }

    private static func replaceSimple(
        _ input: String,
        regex: NSRegularExpression?,
        with replacement: String
    ) -> String {
        guard let regex else { return input }
        let range = NSRange(location: 0, length: (input as NSString).length)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: replacement)
    }

    private static func replaceRegex(
        _ input: String,
        regex: NSRegularExpression?,
        transform: ([String]) -> String
    ) -> String {
        guard let regex else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }

        var result = ""
        result.reserveCapacity(input.count)
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            var groups: [String] = []
            groups.reserveCapacity(match.numberOfRanges)
            for i in 0..<match.numberOfRanges {
                let r = match.range(at: i)
                groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
            }
            result += transform(groups)
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            result += ns.substring(from: cursor)
        }
        return result
    }
}
