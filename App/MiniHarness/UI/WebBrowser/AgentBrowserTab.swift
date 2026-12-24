import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import Observation
import UIKit
import WebKit

/// Single live `WKWebView` tab owned by a `BrowserTabPool` (or created transiently for one-shot
/// `web_fetch` SPA rendering).
///
/// Enforces:
/// - Per-tab FIFO serialization via `AsyncSerialGate` (no `@MainActor` re-entrancy races).
/// - Every navigation hop (including redirects) validated by `WebURLValidator`.
/// - Zero `WKScriptMessageHandler` registered on the page.
/// - Automatic headless UI suppression via `AgentTabWebView` + `HeadlessUIGate`.
/// - Pre-injected `MozillaReadability.js` + `BrowserDOMEngine.js` in `WKContentWorld.defaultClient`.
/// - Accurate main-frame HTTP status tracking & intercepted JS dialog draining.
@MainActor
@Observable
final class AgentBrowserTab: NSObject, Identifiable {
    let id: Int
    let sessionID: SessionID
    let webView: AgentTabWebView

    private(set) var currentURL: String = ""
    private(set) var pageTitle: String = ""
    private(set) var lastHTTPStatusCode: Int?
    private(set) var isLoading: Bool = false
    private(set) var estimatedProgress: Double = 0
    private(set) var canGoBack: Bool = false
    private(set) var canGoForward: Bool = false
    private(set) var userAgentProfile: WebBrowserUserAgentProfile
    private(set) var customUserAgent: String
    private(set) var viewportOverride: CGSize?
    private(set) var interceptedDialogs: [String] = []
    private(set) var lastLoadError: String?

    var inUse: Bool = false
    var lastActivityDate: Date = Date()
    var allowLoopback: Bool

    private let serialGate = AsyncSerialGate()
    private var kvoObservations: [NSKeyValueObservation] = []
    private var pendingNavigationContinuation: CheckedContinuation<Void, Error>?
    private var pendingNavigationTimeoutTask: Task<Void, Never>?
    private var didWebContentCrash: Bool = false

    init(
        id: Int,
        sessionID: SessionID,
        userAgentProfile: WebBrowserUserAgentProfile,
        customUserAgent: String,
        allowLoopback: Bool,
        websiteDataStore: WKWebsiteDataStore
    ) {
        self.id = id
        self.sessionID = sessionID
        self.userAgentProfile = userAgentProfile
        self.customUserAgent = customUserAgent
        self.allowLoopback = allowLoopback

        let config = WKWebViewConfiguration()
        config.websiteDataStore = websiteDataStore
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        // Zero WKScriptMessageHandler: untrusted web pages can never invoke native Swift APIs.
        let controller = WKUserContentController()
        for script in BrowserUseJS.makeUserScripts() {
            controller.addUserScript(script)
        }
        config.userContentController = controller

        let initialViewport = userAgentProfile.defaultViewportSize
        let size = CGSize(width: initialViewport.width, height: initialViewport.height)
        let view = AgentTabWebView(frame: CGRect(origin: .zero, size: size), configuration: config)
        view.allowsBackForwardNavigationGestures = true
        view.backgroundColor = .systemBackground
        #if DEBUG
        view.isInspectable = true
        #endif
        self.webView = view

        super.init()

        view.navigationDelegate = self
        view.uiDelegate = self
        applyUserAgent(profile: userAgentProfile, custom: customUserAgent)
        installKVOObservers()

        WebViewPlacement.shared.registerTab(
            view,
            sessionID: sessionID.uuidString,
            logicalViewport: size
        )
    }

    var effectiveLogicalViewport: CGSize {
        if let override = viewportOverride {
            return override
        }
        let defaultSize = userAgentProfile.defaultViewportSize
        return CGSize(width: defaultSize.width, height: defaultSize.height)
    }

    /// Runs a compound tab operation strictly serialized against all other async work on this tab.
    func withExclusiveAccess<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        try await serialGate.withLock(operation)
    }

    func tearDown() {
        let closedError = ModelRecoverableError(
            code: "tab_closed",
            message: "Browser tab \(id) was closed."
        )
        serialGate.invalidate(with: closedError)
        cancelPendingNavigation(with: closedError)
        kvoObservations.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        WebViewPlacement.shared.unregisterTab(webView)
    }

    func drainInterceptedDialogs() -> [String] {
        guard !interceptedDialogs.isEmpty else { return [] }
        let copy = interceptedDialogs
        interceptedDialogs.removeAll()
        return copy
    }

    // MARK: - User Agent & Viewport

    func applyUserAgent(profile: WebBrowserUserAgentProfile, custom: String? = nil) {
        self.userAgentProfile = profile
        if let custom {
            self.customUserAgent = custom
        }
        let resolvedUA: String?
        switch profile {
        case .desktopSafari, .mobileSafari:
            resolvedUA = profile.userAgentString
        case .custom:
            let trimmed = self.customUserAgent.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedUA = trimmed.isEmpty ? WebBrowserUserAgentProfile.desktopSafari.userAgentString : trimmed
        }
        webView.customUserAgent = resolvedUA
        if viewportOverride == nil {
            WebViewPlacement.shared.updateLogicalViewport(effectiveLogicalViewport, for: webView)
        }
    }

    @discardableResult
    func setViewport(width: Int, height: Int) -> (appliedImmediately: Bool, actualSize: CGSize) {
        let clampedW = min(max(width, 240), 2560)
        let clampedH = min(max(height, 240), 2560)
        let size = CGSize(width: clampedW, height: clampedH)
        viewportOverride = size
        let applied = WebViewPlacement.shared.updateLogicalViewport(size, for: webView)
        let actual = applied ? size : webView.bounds.size
        return (applied, actual)
    }

    @discardableResult
    func resetViewport() -> (appliedImmediately: Bool, actualSize: CGSize) {
        viewportOverride = nil
        let target = effectiveLogicalViewport
        let applied = WebViewPlacement.shared.updateLogicalViewport(target, for: webView)
        let actual = applied ? target : webView.bounds.size
        return (applied, actual)
    }

    // MARK: - Serialized Navigation APIs

    func navigate(to url: URL, timeoutSeconds: TimeInterval = 25) async throws {
        try await withExclusiveAccess {
            try await self.navigateUnlocked(to: url, timeoutSeconds: timeoutSeconds)
        }
    }

    func loadHTML(_ html: String, baseURL: URL? = nil, timeoutSeconds: TimeInterval = 15) async throws {
        try await withExclusiveAccess {
            try await self.loadHTMLUnlocked(html, baseURL: baseURL, timeoutSeconds: timeoutSeconds)
        }
    }

    func goBack() async throws {
        try await withExclusiveAccess {
            try await self.goBackUnlocked()
        }
    }

    func goForward() async throws {
        try await withExclusiveAccess {
            try await self.goForwardUnlocked()
        }
    }

    func reload() async {
        _ = try? await withExclusiveAccess {
            try await self.reloadUnlocked()
        }
    }

    func loadInteractiveURL(_ rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let validated = try? WebURLValidator.validate(rawURL: candidate, allowLoopback: allowLoopback) else {
            lastLoadError = "URL blocked by security policy."
            return
        }
        lastLoadError = nil
        lastHTTPStatusCode = nil
        webView.load(URLRequest(url: validated))
    }

    // MARK: - Unlocked Navigation Primitives (Caller Must Hold `withExclusiveAccess`)

    func navigateUnlocked(to url: URL, timeoutSeconds: TimeInterval = 25) async throws {
        lastHTTPStatusCode = nil
        try await awaitNavigationUnlocked(
            timeoutSeconds: timeoutSeconds,
            timeoutDescription: "loading '\(url.absoluteString)'"
        ) {
            let request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: timeoutSeconds)
            self.webView.load(request)
        }
        try? await Task.sleep(for: .milliseconds(180))
        refreshMetadataFromWebView()
    }

    func loadHTMLUnlocked(_ html: String, baseURL: URL? = nil, timeoutSeconds: TimeInterval = 15) async throws {
        lastHTTPStatusCode = 200
        try await awaitNavigationUnlocked(
            timeoutSeconds: timeoutSeconds,
            timeoutDescription: "loading inline HTML"
        ) {
            self.webView.loadHTMLString(html, baseURL: baseURL)
        }
        refreshMetadataFromWebView()
    }

    func goBackUnlocked(timeoutSeconds: TimeInterval = 20) async throws {
        guard webView.canGoBack else {
            throw ModelRecoverableError(code: "cannot_go_back", message: "No previous page in tab history.")
        }
        lastHTTPStatusCode = nil
        try await awaitNavigationUnlocked(
            timeoutSeconds: timeoutSeconds,
            timeoutDescription: "navigating back"
        ) {
            self.webView.goBack()
        }
        refreshMetadataFromWebView()
    }

    func goForwardUnlocked(timeoutSeconds: TimeInterval = 20) async throws {
        guard webView.canGoForward else {
            throw ModelRecoverableError(code: "cannot_go_forward", message: "No forward page in tab history.")
        }
        lastHTTPStatusCode = nil
        try await awaitNavigationUnlocked(
            timeoutSeconds: timeoutSeconds,
            timeoutDescription: "navigating forward"
        ) {
            self.webView.goForward()
        }
        refreshMetadataFromWebView()
    }

    func reloadUnlocked(timeoutSeconds: TimeInterval = 25) async throws {
        lastHTTPStatusCode = nil
        try await awaitNavigationUnlocked(
            timeoutSeconds: timeoutSeconds,
            timeoutDescription: "reloading page"
        ) {
            self.webView.reload()
        }
        refreshMetadataFromWebView()
    }

    /// Observes a short settle window after `click` or `type(submit: true)`. If the action
    /// initiated a main-frame navigation (`webView.isLoading == true`), awaits completion instead
    /// of returning mid-flight with a stale DOM.
    func awaitNavigationIfTriggeredUnlocked(
        priorURL: String,
        probeMilliseconds: Int = 160,
        timeoutSeconds: TimeInterval = 15
    ) async -> Bool {
        try? await Task.sleep(for: .milliseconds(probeMilliseconds))
        refreshMetadataFromWebView()

        if webView.isLoading {
            try? await awaitNavigationUnlocked(
                timeoutSeconds: timeoutSeconds,
                timeoutDescription: "waiting for triggered navigation",
                trigger: nil
            )
            try? await Task.sleep(for: .milliseconds(150))
            refreshMetadataFromWebView()
            return true
        }
        return currentURL != priorURL
    }

    private func awaitNavigationUnlocked(
        timeoutSeconds: TimeInterval,
        timeoutDescription: String,
        trigger: (@MainActor () -> Void)?
    ) async throws {
        try Task.checkCancellation()
        lastActivityDate = Date()
        lastLoadError = nil
        didWebContentCrash = false
        cancelPendingNavigation(with: CancellationError())

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.pendingNavigationContinuation = continuation
                trigger?()

                // If observing an already-finished navigation (trigger == nil), resolve immediately.
                if trigger == nil && !self.webView.isLoading {
                    self.resolvePendingNavigation(with: .success(()))
                    return
                }

                self.pendingNavigationTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(timeoutSeconds))
                    guard let self, !Task.isCancelled, self.pendingNavigationContinuation != nil else { return }
                    if self.webView.estimatedProgress >= 0.85 {
                        self.resolvePendingNavigation(with: .success(()))
                    } else {
                        self.webView.stopLoading()
                        self.resolvePendingNavigation(
                            with: .failure(
                                ModelRecoverableError(
                                    code: "browser_navigation_timeout",
                                    message: "Timed out after \(Int(timeoutSeconds))s \(timeoutDescription)."
                                )
                            )
                        )
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.webView.stopLoading()
                self?.cancelPendingNavigation(with: CancellationError())
            }
        }
    }

    // MARK: - Isolated JS Evaluation

    func callIsolatedJS(
        _ functionBody: String,
        arguments: [String: Any] = [:]
    ) async throws -> Any? {
        try await withExclusiveAccess {
            try await self.callIsolatedJSUnlocked(functionBody, arguments: arguments)
        }
    }

    func callEngineJSUnlocked(
        _ functionBody: String,
        arguments: [String: Any] = [:]
    ) async throws -> Any? {
        try await ensureEngineInstalledUnlocked()
        return try await callIsolatedJSUnlocked(functionBody, arguments: arguments)
    }

    func callIsolatedJSUnlocked(
        _ functionBody: String,
        arguments: [String: Any] = [:]
    ) async throws -> Any? {
        lastActivityDate = Date()
        if didWebContentCrash, let url = URL(string: currentURL), !currentURL.isEmpty {
            try await navigateUnlocked(to: url)
        }
        do {
            return try await webView.callAsyncJavaScript(
                functionBody,
                arguments: arguments,
                in: nil,
                contentWorld: .defaultClient
            )
        } catch {
            throw ModelRecoverableError(
                code: "browser_js_error",
                message: "JavaScript evaluation failed: \(error.localizedDescription)"
            )
        }
    }

    private func ensureEngineInstalledUnlocked() async throws {
        let ready = try? await webView.callAsyncJavaScript(
            "return Boolean(globalThis.__mhBrowser && typeof globalThis.Readability === 'function');",
            arguments: [:],
            in: nil,
            contentWorld: .defaultClient
        ) as? Bool
        if ready == true {
            return
        }
        _ = try await callIsolatedJSUnlocked(BrowserUseJS.ensureEngineBody)
    }

    // MARK: - Screenshot (Pixel-Budget Guarded)

    func captureScreenshotJPEG(fullPage: Bool) async throws -> (data: Data, width: Int, height: Int, truncated: Bool) {
        try await withExclusiveAccess {
            try await self.captureScreenshotJPEGUnlocked(fullPage: fullPage)
        }
    }

    func captureScreenshotJPEGUnlocked(fullPage: Bool) async throws -> (data: Data, width: Int, height: Int, truncated: Bool) {
        lastActivityDate = Date()
        let maxFullPageHeight: CGFloat = 8_192
        let snapshotConfig = WKSnapshotConfiguration()
        var truncated = false

        if fullPage {
            let heightResult = try? await callIsolatedJSUnlocked(
                "return Math.max(document.documentElement?.scrollHeight || 0, document.body?.scrollHeight || 0);"
            )
            let rawHeight = (heightResult as? NSNumber).map { CGFloat($0.doubleValue) } ?? effectiveLogicalViewport.height
            let targetHeight = min(max(rawHeight, effectiveLogicalViewport.height), maxFullPageHeight)
            truncated = rawHeight > maxFullPageHeight
            snapshotConfig.rect = CGRect(
                x: 0,
                y: 0,
                width: effectiveLogicalViewport.width,
                height: targetHeight
            )
        }

        let image: UIImage = try await withCheckedThrowingContinuation { continuation in
            webView.takeSnapshot(with: snapshotConfig) { img, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let img {
                    continuation.resume(returning: img)
                } else {
                    continuation.resume(
                        throwing: ModelRecoverableError(code: "screenshot_failed", message: "WebKit returned an empty snapshot.")
                    )
                }
            }
        }

        guard let jpegData = image.jpegData(compressionQuality: 0.78) else {
            throw ModelRecoverableError(code: "screenshot_encode_failed", message: "Failed to encode screenshot as JPEG.")
        }
        return (
            data: jpegData,
            width: Int(image.size.width * image.scale),
            height: Int(image.size.height * image.scale),
            truncated: truncated
        )
    }

    // MARK: - Native Cookie Store (Supports HttpOnly)

    func exportCookiesForCurrentHost(
        keywords: [String]?,
        fuzzy: Bool
    ) async -> (summary: String, envScript: String, secretValues: [String], names: [String]) {
        let allCookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let host = URL(string: currentURL)?.host?.lowercased() ?? ""
        let matched = allCookies.filter { cookie in
            guard Self.cookieDomain(cookie.domain, matchesHost: host) else { return false }
            guard let keywords, !keywords.isEmpty else { return true }
            let nameLower = cookie.name.lowercased()
            if fuzzy {
                return keywords.allSatisfy { nameLower.contains($0.lowercased()) }
            } else {
                return keywords.contains { nameLower == $0.lowercased() }
            }
        }

        guard !matched.isEmpty else {
            return ("No matching cookies found for '\(host.isEmpty ? "current page" : host)'.", "", [], [])
        }

        var summaryLines = ["Matched \(matched.count) cookie(s) for '\(host)' (raw values redacted from chat):"]
        var envLines = ["# Auto-generated by MiniHarness browser_use get_cookies for \(host)"]
        var cookieHeaderPairs: [String] = []
        var secrets: [String] = []
        var names: [String] = []

        for cookie in matched {
            names.append(cookie.name)
            let flags = [
                cookie.isSecure ? "Secure" : nil,
                cookie.isHTTPOnly ? "HttpOnly" : nil,
            ].compactMap { $0 }.joined(separator: ", ")
            summaryLines.append("- \(cookie.name) (domain=\(cookie.domain), path=\(cookie.path)\(flags.isEmpty ? "" : ", \(flags)"))")

            let envName = "COOKIE_" + cookie.name
                .uppercased()
                .map { ($0.isLetter || $0.isNumber) ? String($0) : "_" }
                .joined()
            let escapedVal = cookie.value.replacingOccurrences(of: "'", with: "'\"'\"'")
            envLines.append("export \(envName)='\(escapedVal)'")
            cookieHeaderPairs.append("\(cookie.name)=\(cookie.value)")
            if cookie.value.count >= 6 {
                secrets.append(cookie.value)
            }
        }
        let headerJoined = cookieHeaderPairs.joined(separator: "; ").replacingOccurrences(of: "'", with: "'\"'\"'")
        envLines.append("export COOKIE_HEADER='\(headerJoined)'")

        return (
            summary: summaryLines.joined(separator: "\n"),
            envScript: envLines.joined(separator: "\n") + "\n",
            secretValues: secrets,
            names: names
        )
    }

    func setCookies(_ inputs: [WebBrowserCookieInput]) async -> Int {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let defaultHost = URL(string: currentURL)?.host ?? ""
        var written = 0
        for item in inputs {
            let trimmedDomain = item.domain?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let domain = trimmedDomain.isEmpty ? defaultHost : trimmedDomain
            guard !domain.isEmpty else { continue }
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: item.name,
                .value: item.value,
                .domain: domain,
                .path: item.path ?? "/",
            ]
            if item.secure == true {
                props[.secure] = "TRUE"
            }
            if item.httpOnly == true {
                props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
            }
            if let exp = item.expiresUnixSeconds {
                props[.expires] = Date(timeIntervalSince1970: exp)
            }
            if let cookie = HTTPCookie(properties: props) {
                await store.setCookie(cookie)
                written += 1
            }
        }
        return written
    }

    // MARK: - Private Helpers

    private func installKVOObservers() {
        kvoObservations = [
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    self?.pageTitle = view.title ?? ""
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    self?.currentURL = view.url?.absoluteString ?? ""
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    self?.isLoading = view.isLoading
                }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    self?.estimatedProgress = view.estimatedProgress
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    self?.canGoBack = view.canGoBack
                }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    self?.canGoForward = view.canGoForward
                }
            },
        ]
    }

    private func refreshMetadataFromWebView() {
        currentURL = webView.url?.absoluteString ?? currentURL
        pageTitle = webView.title ?? pageTitle
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    private func resolvePendingNavigation(with result: Result<Void, Error>) {
        pendingNavigationTimeoutTask?.cancel()
        pendingNavigationTimeoutTask = nil
        guard let cont = pendingNavigationContinuation else { return }
        pendingNavigationContinuation = nil
        cont.resume(with: result)
    }

    private func cancelPendingNavigation(with error: Error) {
        resolvePendingNavigation(with: .failure(error))
    }

    private static func cookieDomain(_ rawDomain: String, matchesHost host: String) -> Bool {
        guard !host.isEmpty else { return true }
        let normalized = rawDomain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == normalized || host.hasSuffix(".\(normalized)")
    }
}

// MARK: - WKNavigationDelegate & WKUIDelegate

extension AgentBrowserTab: WKNavigationDelegate, WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "about" || scheme == "blob" {
            decisionHandler(.allow)
            return
        }
        do {
            _ = try WebURLValidator.validate(url: url, allowLoopback: allowLoopback)
            decisionHandler(.allow)
        } catch let validationError as WebURLValidationError {
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            if isMainFrame {
                lastLoadError = validationError.localizedDescription
                resolvePendingNavigation(with: .failure(validationError.asModelRecoverableError()))
            }
            decisionHandler(.cancel)
        } catch {
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            if isMainFrame {
                lastLoadError = error.localizedDescription
                resolvePendingNavigation(
                    with: .failure(
                        ModelRecoverableError(
                            code: "browser_navigation_blocked",
                            message: error.localizedDescription
                        )
                    )
                )
            }
            decisionHandler(.cancel)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        if navigationResponse.isForMainFrame,
           let http = navigationResponse.response as? HTTPURLResponse {
            lastHTTPStatusCode = http.statusCode
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        refreshMetadataFromWebView()
        resolvePendingNavigation(with: .success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        handleNavigationFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        handleNavigationFailure(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        didWebContentCrash = true
        cancelPendingNavigation(
            with: ModelRecoverableError(
                code: "browser_webcontent_terminated",
                message: "WebKit WebContent process terminated due to memory pressure. Retry the navigation."
            )
        )
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let headless = HeadlessUIGate.isHeadless(webView)
        let disposition = HeadlessUIRule.authDisposition(
            method: challenge.protectionSpace.authenticationMethod,
            headless: headless
        )
        if disposition == .cancelAuthenticationChallenge {
            _ = HeadlessUIGate.suppress(.httpAuth, in: webView)
        }
        completionHandler(disposition, nil)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url,
           (try? WebURLValidator.validate(url: url, allowLoopback: allowLoopback)) != nil {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable () -> Void
    ) {
        interceptedDialogs.append("alert: \"\(message.prefix(200))\" (acknowledged)")
        if interceptedDialogs.count > 10 { interceptedDialogs.removeFirst() }
        _ = HeadlessUIGate.suppress(.jsDialog, in: webView)
        completionHandler()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        interceptedDialogs.append("confirm: \"\(message.prefix(200))\" (auto-dismissed: false)")
        if interceptedDialogs.count > 10 { interceptedDialogs.removeFirst() }
        _ = HeadlessUIGate.suppress(.jsDialog, in: webView)
        completionHandler(false)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        interceptedDialogs.append("prompt: \"\(prompt.prefix(200))\" (auto-dismissed: null)")
        if interceptedDialogs.count > 10 { interceptedDialogs.removeFirst() }
        _ = HeadlessUIGate.suppress(.jsDialog, in: webView)
        completionHandler(nil)
    }

    private func handleNavigationFailure(_ error: Error) {
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled || (nsError.domain == "WebKitErrorDomain" && nsError.code == 102) {
            return
        }
        lastLoadError = error.localizedDescription
        resolvePendingNavigation(
            with: .failure(
                ModelRecoverableError(
                    code: "browser_navigation_failed",
                    message: "Failed to load webpage: \(error.localizedDescription)"
                )
            )
        )
    }
}
