import Foundation
import MiniAgentCore
import MiniRuntimeSPI
import WebKit

/// Production iOS `WebBrowserBackend` driving an injected `BrowserTabPoolRegistry` + `WKWebView`.
/// Strictly isolated in `App/MiniHarness/` so `MiniAgentCore` stays zero-WebKit pure Swift 6.
///
/// Concurrency invariants:
/// - Interactive operations run strictly serialized per-tab via `AgentBrowserTab.withExclusiveAccess`.
/// - `renderReadable(...)` (used by concurrent `.readOnly` `web_fetch` SPA escalation) runs inside
///   a one-shot ephemeral `AgentBrowserTab` bounded by a small concurrency limiter so parallel fetches
///   cannot bypass iOS memory budgets or mutate open interactive session tabs.
final class WKWebViewBrowserBackend: WebBrowserBackend, Sendable {
    private let registry: BrowserTabPoolRegistry
    private let settingsProvider: any WebToolsSettingsProviding
    private let ephemeralRenderLimiter = EphemeralRenderLimiter(maxConcurrent: 2)

    init(
        registry: BrowserTabPoolRegistry,
        settingsProvider: any WebToolsSettingsProviding
    ) {
        self.registry = registry
        self.settingsProvider = settingsProvider
    }

    func execute(_ request: WebBrowserRequest) async throws -> WebBrowserResponse {
        let pool = await MainActor.run {
            registry.pool(
                for: request.sessionID,
                settingsProvider: settingsProvider
            )
        }
        return try await pool.executeRequest(request, registry: registry)
    }

    /// Renders a URL in an isolated, one-shot ephemeral `AgentBrowserTab` so concurrent `web_fetch`
    /// calls can never collide with each other or overwrite an active interactive browser session.
    func renderReadable(
        sessionID: SessionID,
        url: URL,
        allowLoopback: Bool,
        maxCharacters: Int
    ) async throws -> WebFetchResponse {
        try await renderReadableOnMainActor(
            url: url,
            allowLoopback: allowLoopback,
            maxCharacters: maxCharacters
        )
    }

    @MainActor
    private func renderReadableOnMainActor(
        url: URL,
        allowLoopback: Bool,
        maxCharacters: Int
    ) async throws -> WebFetchResponse {
        try await ephemeralRenderLimiter.withPermit {
            let settings = settingsProvider.currentWebToolsSettings()
            let ephemeralSessionID = SessionID()
            let tab = AgentBrowserTab(
                id: -1,
                sessionID: ephemeralSessionID,
                userAgentProfile: settings.defaultUserAgent,
                customUserAgent: settings.customUserAgent,
                allowLoopback: allowLoopback,
                websiteDataStore: .nonPersistent()
            )
            defer {
                tab.tearDown()
                WebViewPlacement.shared.sessionDeleted(ephemeralSessionID.uuidString)
            }

            try await tab.navigateUnlocked(to: url, timeoutSeconds: 20)
            // Short idle settle window (max 3s) for client-side SPA hydration.
            _ = try? await tab.callEngineJSUnlocked(
                BrowserUseJS.waitBody,
                arguments: ["kind": "dom_idle", "value": "", "timeoutSeconds": 3]
            )
            let raw = try await tab.callEngineJSUnlocked(
                BrowserUseJS.readBody,
                arguments: ["maxChars": maxCharacters]
            )
            let dict = Self.parseJSONDict(raw)
            let md = (dict["markdown"] as? String) ?? ""
            let title = (dict["title"] as? String) ?? tab.pageTitle
            let finalURL = (dict["url"] as? String) ?? tab.currentURL
            let truncated = (dict["truncated"] as? Bool) ?? false

            return WebFetchResponse(
                finalURL: finalURL.isEmpty ? url.absoluteString : finalURL,
                statusCode: tab.lastHTTPStatusCode ?? 200,
                contentType: "text/html (rendered)",
                title: title.isEmpty ? nil : title,
                body: md.isEmpty ? "(page rendered empty readable content)" : md,
                wasTruncated: truncated,
                looksLikeClientRenderedSPA: false,
                renderedWithBrowser: true
            )
        }
    }

    fileprivate static func parseJSONDict(_ raw: Any?) -> [String: Any] {
        guard let str = raw as? String,
              let data = str.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    fileprivate static func toJSONValue(_ any: Any?) -> JSONValue? {
        guard let any else { return nil }
        if any is NSNull { return .null }
        if let b = any as? Bool { return .bool(b) }
        if let n = any as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            }
            if floor(n.doubleValue) == n.doubleValue {
                return .integer(n.int64Value)
            }
            return .number(n.doubleValue)
        }
        if let s = any as? String { return .string(s) }
        if let arr = any as? [Any] { return .array(arr.compactMap { toJSONValue($0) }) }
        if let dict = any as? [String: Any] {
            var out: [String: JSONValue] = [:]
            for (k, v) in dict {
                if let converted = toJSONValue(v) {
                    out[k] = converted
                }
            }
            return .object(out)
        }
        return .string(String(describing: any))
    }
}

// MARK: - MainActor Strong-Typed Operation Dispatcher

@MainActor
private extension BrowserTabPool {
    func executeRequest(
        _ request: WebBrowserRequest,
        registry: BrowserTabPoolRegistry
    ) async throws -> WebBrowserResponse {
        if isTakeoverActive && request.operation != .listTabs {
            throw ModelRecoverableError(
                code: "browser_user_takeover_active",
                message: "The user currently has manual control of the in-app browser (Take Over active). Wait until they tap Hand Back or close the Live Browser sheet."
            )
        }

        // Pool-level operations (not targeting an existing tab)
        switch request.operation {
        case .listTabs:
            let items: [JSONValue] = tabs.map { tab in
                .object([
                    "tab_id": .integer(Int64(tab.id)),
                    "active": .bool(tab.id == selectedTabID),
                    "title": .string(tab.pageTitle),
                    "url": .string(tab.currentURL.isEmpty ? "about:blank" : tab.currentURL),
                    "http_status": tab.lastHTTPStatusCode.map { .integer(Int64($0)) } ?? .null,
                ])
            }
            let text: String
            if tabs.isEmpty {
                text = "No open browser tabs in this session."
            } else {
                text = tabs.map { tab in
                    let activeMarker = (tab.id == selectedTabID) ? " [active]" : ""
                    let title = tab.pageTitle.isEmpty ? "(untitled)" : tab.pageTitle
                    let url = tab.currentURL.isEmpty ? "about:blank" : tab.currentURL
                    return "- tab_id=\(tab.id)\(activeMarker): \(title) — \(url)"
                }.joined(separator: "\n")
            }
            return WebBrowserResponse(
                text: text,
                success: true,
                tabID: selectedTabID,
                pageURL: activeTab?.currentURL,
                pageTitle: activeTab?.pageTitle,
                httpStatusCode: activeTab?.lastHTTPStatusCode,
                structuredData: .object(["tabs": .array(items)])
            )

        case .newTab(let rawURL):
            let targetURL: URL?
            if let rawURL, !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                targetURL = try WebURLValidator.validate(rawURL: rawURL, allowLoopback: request.allowLoopback)
            } else {
                targetURL = nil
            }
            let tab = try createTab()
            if let targetURL {
                return try await tab.withExclusiveAccess {
                    tab.inUse = true
                    self.setAgentActivity("Opening \(targetURL.host ?? targetURL.absoluteString)…")
                    defer {
                        tab.inUse = false
                        self.setAgentActivity(nil)
                        registry.refreshLiveTabCount()
                    }
                    try await tab.navigateUnlocked(to: targetURL)
                    let dialogs = tab.drainInterceptedDialogs()
                    return WebBrowserResponse(
                        text: "Opened tab \(tab.id) at \(tab.currentURL).",
                        success: true,
                        tabID: tab.id,
                        pageURL: tab.currentURL,
                        pageTitle: tab.pageTitle,
                        httpStatusCode: tab.lastHTTPStatusCode,
                        navigated: true,
                        interceptedDialogs: dialogs
                    )
                }
            }
            return WebBrowserResponse(
                text: "Opened empty tab \(tab.id).",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle
            )

        case .closeTab:
            let targetID = request.tabID ?? selectedTabID
            guard let targetID, closeTab(id: targetID) else {
                return WebBrowserResponse(
                    text: "Tab \(targetID.map(String.init) ?? "(none)") not found.",
                    success: false,
                    errorCode: "tab_not_found"
                )
            }
            return WebBrowserResponse(
                text: "Closed tab \(targetID).",
                success: true,
                tabID: selectedTabID,
                pageURL: activeTab?.currentURL,
                pageTitle: activeTab?.pageTitle
            )

        default:
            break
        }

        let tab = try resolveOrCreateTab(requestedID: request.tabID)
        return try await tab.withExclusiveAccess {
            tab.allowLoopback = request.allowLoopback
            tab.inUse = true
            tab.lastActivityDate = Date()
            self.setAgentActivity(Self.activityLabel(for: request.operation))
            registry.refreshLiveTabCount()
            defer {
                tab.inUse = false
                tab.lastActivityDate = Date()
                self.setAgentActivity(nil)
                registry.refreshLiveTabCount()
            }
            return try await self.dispatchTabOperation(request.operation, on: tab, allowLoopback: request.allowLoopback)
        }
    }

    private func dispatchTabOperation(
        _ operation: WebBrowserOperation,
        on tab: AgentBrowserTab,
        allowLoopback: Bool
    ) async throws -> WebBrowserResponse {
        switch operation {
        case .navigate(let rawURL):
            let url = try WebURLValidator.validate(rawURL: rawURL, allowLoopback: allowLoopback)
            try await tab.navigateUnlocked(to: url)
            let dialogs = tab.drainInterceptedDialogs()
            let statusNote = tab.lastHTTPStatusCode.map { " (HTTP \($0))" } ?? ""
            return WebBrowserResponse(
                text: "Navigated to \(tab.currentURL)\(statusNote).",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                navigated: true,
                interceptedDialogs: dialogs
            )

        case .read(let maxChars):
            let limit = min(max(512, maxChars ?? 20_000), 64_000)
            let raw = try await tab.callEngineJSUnlocked(
                BrowserUseJS.readBody,
                arguments: ["maxChars": limit]
            )
            let dict = WKWebViewBrowserBackend.parseJSONDict(raw)
            let md = (dict["markdown"] as? String) ?? ""
            let title = (dict["title"] as? String) ?? tab.pageTitle
            let url = (dict["url"] as? String) ?? tab.currentURL
            let source = (dict["source"] as? String) ?? "unknown"
            let dialogs = tab.drainInterceptedDialogs()
            return WebBrowserResponse(
                text: md.isEmpty ? "(page returned empty readable content; try snapshot or wait)" : md,
                success: true,
                tabID: tab.id,
                pageURL: url,
                pageTitle: title,
                httpStatusCode: tab.lastHTTPStatusCode,
                interceptedDialogs: dialogs,
                metadata: ["extractor": source]
            )

        case .snapshot(let scope):
            let raw = try await tab.callEngineJSUnlocked(
                BrowserUseJS.snapshotBody,
                arguments: ["scope": scope.rawValue]
            )
            let dict = WKWebViewBrowserBackend.parseJSONDict(raw)
            let snapshot = (dict["snapshot"] as? String) ?? ""
            let title = (dict["title"] as? String) ?? tab.pageTitle
            let url = (dict["url"] as? String) ?? tab.currentURL
            let refCount = (dict["refCount"] as? Int) ?? 0
            let hasModal = (dict["hasModal"] as? Bool) ?? false
            let dialogs = tab.drainInterceptedDialogs()
            return WebBrowserResponse(
                text: snapshot,
                success: true,
                tabID: tab.id,
                pageURL: url,
                pageTitle: title,
                httpStatusCode: tab.lastHTTPStatusCode,
                interceptedDialogs: dialogs,
                structuredData: .object([
                    "scope": .string(scope.rawValue),
                    "ref_count": .integer(Int64(refCount)),
                    "has_modal": .bool(hasModal),
                ])
            )

        case .wait(let condition, let timeoutSeconds):
            let kind: String
            let value: String
            switch condition {
            case .selector(let sel):
                kind = "selector"
                value = sel
            case .text(let txt):
                kind = "text"
                value = txt
            case .domIdle:
                kind = "dom_idle"
                value = ""
            }
            let raw = try await tab.callEngineJSUnlocked(
                BrowserUseJS.waitBody,
                arguments: [
                    "kind": kind,
                    "value": value,
                    "timeoutSeconds": timeoutSeconds ?? 10,
                ]
            )
            let dict = WKWebViewBrowserBackend.parseJSONDict(raw)
            let matched = (dict["matched"] as? Bool) ?? false
            let elapsed = (dict["elapsedMs"] as? Int) ?? 0
            let dialogs = tab.drainInterceptedDialogs()
            if !matched && kind != "dom_idle" {
                return WebBrowserResponse(
                    text: (dict["error"] as? String) ?? "Timed out waiting for \(kind).",
                    success: false,
                    errorCode: (dict["errorCode"] as? String) ?? "wait_timeout",
                    tabID: tab.id,
                    pageURL: tab.currentURL,
                    pageTitle: tab.pageTitle,
                    httpStatusCode: tab.lastHTTPStatusCode,
                    interceptedDialogs: dialogs
                )
            }
            let summary = matched
                ? "Condition '\(kind)' satisfied in \(elapsed)ms."
                : "DOM remained active until \(elapsed)ms timeout."
            return WebBrowserResponse(
                text: summary,
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                interceptedDialogs: dialogs,
                structuredData: WKWebViewBrowserBackend.toJSONValue(dict)
            )

        case .click(let target):
            let priorURL = tab.currentURL
            let args = Self.targetJSArguments(target, includeCoords: true)
            let raw = try await tab.callEngineJSUnlocked(BrowserUseJS.clickBody, arguments: args)
            let dict = WKWebViewBrowserBackend.parseJSONDict(raw)
            guard (dict["ok"] as? Bool) ?? false else {
                return WebBrowserResponse(
                    text: (dict["error"] as? String) ?? "Click target not found.",
                    success: false,
                    errorCode: (dict["errorCode"] as? String) ?? "element_not_found",
                    tabID: tab.id,
                    pageURL: tab.currentURL,
                    pageTitle: tab.pageTitle,
                    httpStatusCode: tab.lastHTTPStatusCode,
                    interceptedDialogs: tab.drainInterceptedDialogs()
                )
            }
            let navigated = await tab.awaitNavigationIfTriggeredUnlocked(priorURL: priorURL)
            let dialogs = tab.drainInterceptedDialogs()
            let tag = (dict["tag"] as? String) ?? "element"
            let label = (dict["label"] as? String) ?? ""
            let navNote = navigated ? " -> navigated to \(tab.currentURL)" : ""
            return WebBrowserResponse(
                text: "Clicked <\(tag)>\(label.isEmpty ? "" : " \"\(label)\"")\(navNote).",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                navigated: navigated,
                interceptedDialogs: dialogs
            )

        case .type(let target, let text, let clear, let submit):
            let priorURL = tab.currentURL
            var args = Self.targetJSArguments(target, includeCoords: false)
            args["text"] = text
            args["clear"] = clear
            args["submit"] = submit
            let raw = try await tab.callEngineJSUnlocked(BrowserUseJS.typeBody, arguments: args)
            let dict = WKWebViewBrowserBackend.parseJSONDict(raw)
            guard (dict["ok"] as? Bool) ?? false else {
                return WebBrowserResponse(
                    text: (dict["error"] as? String) ?? "Input target not found.",
                    success: false,
                    errorCode: (dict["errorCode"] as? String) ?? "element_not_found",
                    tabID: tab.id,
                    pageURL: tab.currentURL,
                    pageTitle: tab.pageTitle,
                    httpStatusCode: tab.lastHTTPStatusCode,
                    interceptedDialogs: tab.drainInterceptedDialogs()
                )
            }
            let navigated = submit ? await tab.awaitNavigationIfTriggeredUnlocked(priorURL: priorURL) : false
            let dialogs = tab.drainInterceptedDialogs()
            let navNote = navigated ? " -> navigated to \(tab.currentURL)" : ""
            return WebBrowserResponse(
                text: "Typed \(text.count) character(s)\(submit ? " and submitted" : "")\(navNote).",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                navigated: navigated,
                interceptedDialogs: dialogs
            )

        case .select(let target, let value, let label):
            var args = Self.targetJSArguments(target, includeCoords: false)
            args["value"] = value ?? ""
            args["label"] = label ?? ""
            let raw = try await tab.callEngineJSUnlocked(BrowserUseJS.selectBody, arguments: args)
            let dict = WKWebViewBrowserBackend.parseJSONDict(raw)
            guard (dict["ok"] as? Bool) ?? false else {
                return WebBrowserResponse(
                    text: (dict["error"] as? String) ?? "Failed to select option.",
                    success: false,
                    errorCode: (dict["errorCode"] as? String) ?? "option_not_found",
                    tabID: tab.id,
                    pageURL: tab.currentURL,
                    pageTitle: tab.pageTitle,
                    httpStatusCode: tab.lastHTTPStatusCode,
                    interceptedDialogs: tab.drainInterceptedDialogs()
                )
            }
            let selectedLabel = (dict["label"] as? String) ?? ""
            let selectedValue = (dict["value"] as? String) ?? ""
            return WebBrowserResponse(
                text: "Selected option \"\(selectedLabel)\" (value=\(selectedValue)).",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                interceptedDialogs: tab.drainInterceptedDialogs(),
                structuredData: WKWebViewBrowserBackend.toJSONValue(dict)
            )

        case .pressKey(let key, let target):
            let priorURL = tab.currentURL
            var args: [String: Any] = ["key": key, "ref": "", "selector": ""]
            if let target {
                for (k, v) in Self.targetJSArguments(target, includeCoords: false) {
                    args[k] = v
                }
            }
            let raw = try await tab.callEngineJSUnlocked(BrowserUseJS.pressKeyBody, arguments: args)
            let dict = WKWebViewBrowserBackend.parseJSONDict(raw)
            guard (dict["ok"] as? Bool) ?? false else {
                return WebBrowserResponse(
                    text: (dict["error"] as? String) ?? "Target not found for press_key.",
                    success: false,
                    errorCode: (dict["errorCode"] as? String) ?? "element_not_found",
                    tabID: tab.id,
                    pageURL: tab.currentURL,
                    pageTitle: tab.pageTitle,
                    httpStatusCode: tab.lastHTTPStatusCode,
                    interceptedDialogs: tab.drainInterceptedDialogs()
                )
            }
            let navigated = key.lowercased() == "enter"
                ? await tab.awaitNavigationIfTriggeredUnlocked(priorURL: priorURL)
                : false
            return WebBrowserResponse(
                text: "Pressed key '\((dict["key"] as? String) ?? key)'.",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                navigated: navigated,
                interceptedDialogs: tab.drainInterceptedDialogs()
            )

        case .hover(let target):
            let args = Self.targetJSArguments(target, includeCoords: false)
            let raw = try await tab.callEngineJSUnlocked(BrowserUseJS.hoverBody, arguments: args)
            let dict = WKWebViewBrowserBackend.parseJSONDict(raw)
            guard (dict["ok"] as? Bool) ?? false else {
                return WebBrowserResponse(
                    text: (dict["error"] as? String) ?? "Hover target not found.",
                    success: false,
                    errorCode: (dict["errorCode"] as? String) ?? "element_not_found",
                    tabID: tab.id,
                    pageURL: tab.currentURL,
                    pageTitle: tab.pageTitle,
                    httpStatusCode: tab.lastHTTPStatusCode,
                    interceptedDialogs: tab.drainInterceptedDialogs()
                )
            }
            return WebBrowserResponse(
                text: "Hovered over <\((dict["tag"] as? String) ?? "element")>.",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                interceptedDialogs: tab.drainInterceptedDialogs()
            )

        case .scroll(let direction, let amount, let target):
            var args: [String: Any] = [
                "direction": direction.rawValue,
                "amount": amount ?? 550,
                "ref": "",
                "selector": "",
            ]
            if let target {
                for (k, v) in Self.targetJSArguments(target, includeCoords: false) {
                    args[k] = v
                }
            }
            let raw = try await tab.callEngineJSUnlocked(BrowserUseJS.scrollBody, arguments: args)
            let dict = WKWebViewBrowserBackend.parseJSONDict(raw)
            guard (dict["ok"] as? Bool) ?? true else {
                return WebBrowserResponse(
                    text: (dict["error"] as? String) ?? "Scroll target not found.",
                    success: false,
                    errorCode: (dict["errorCode"] as? String) ?? "element_not_found",
                    tabID: tab.id,
                    pageURL: tab.currentURL,
                    pageTitle: tab.pageTitle,
                    httpStatusCode: tab.lastHTTPStatusCode
                )
            }
            let top = (dict["scrollTop"] as? Int) ?? 0
            let total = (dict["scrollHeight"] as? Int) ?? 0
            return WebBrowserResponse(
                text: "Scrolled \(direction.rawValue) (scrollY=\(top)/\(total)).",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                interceptedDialogs: tab.drainInterceptedDialogs(),
                structuredData: WKWebViewBrowserBackend.toJSONValue(dict)
            )

        case .back:
            try await tab.goBackUnlocked()
            return WebBrowserResponse(
                text: "Navigated back to \(tab.currentURL).",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                navigated: true,
                interceptedDialogs: tab.drainInterceptedDialogs()
            )

        case .forward:
            try await tab.goForwardUnlocked()
            return WebBrowserResponse(
                text: "Navigated forward to \(tab.currentURL).",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                navigated: true,
                interceptedDialogs: tab.drainInterceptedDialogs()
            )

        case .reload:
            try await tab.reloadUnlocked()
            return WebBrowserResponse(
                text: "Reloaded \(tab.currentURL).",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                navigated: true,
                interceptedDialogs: tab.drainInterceptedDialogs()
            )

        case .screenshot(let fullPage):
            let shot = try await tab.captureScreenshotJPEGUnlocked(fullPage: fullPage)
            return WebBrowserResponse(
                text: "Captured screenshot (\(shot.width)x\(shot.height) px\(shot.truncated ? ", truncated at 8192px cap" : "")).",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                interceptedDialogs: tab.drainInterceptedDialogs(),
                screenshotJPEGData: shot.data,
                structuredData: .object([
                    "width": .integer(Int64(shot.width)),
                    "height": .integer(Int64(shot.height)),
                    "truncated": .bool(shot.truncated),
                ])
            )

        case .eval(let script):
            let raw = try await tab.callEngineJSUnlocked(BrowserUseJS.wrappedEvalJS(script))
            let dict = WKWebViewBrowserBackend.parseJSONDict(raw)
            let resultValue = WKWebViewBrowserBackend.toJSONValue(dict["result"])
            let displayText: String
            if let str = dict["result"] as? String {
                displayText = str
            } else if let resultObj = dict["result"],
                      JSONSerialization.isValidJSONObject(resultObj),
                      let data = try? JSONSerialization.data(withJSONObject: resultObj, options: [.sortedKeys]),
                      let jsonStr = String(data: data, encoding: .utf8) {
                displayText = jsonStr
            } else if let rawStr = raw as? String {
                displayText = rawStr
            } else {
                displayText = "null"
            }
            return WebBrowserResponse(
                text: displayText,
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                interceptedDialogs: tab.drainInterceptedDialogs(),
                structuredData: resultValue.map { .object(["result": $0]) }
            )

        case .getCookies(let keywords, let fuzzy):
            let exported = await tab.exportCookiesForCurrentHost(keywords: keywords, fuzzy: fuzzy)
            return WebBrowserResponse(
                text: exported.summary,
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                cookieEnvScriptContent: exported.envScript.isEmpty ? nil : exported.envScript,
                cookieSecretValues: exported.secretValues,
                structuredData: .object([
                    "cookie_names": .array(exported.names.map { .string($0) }),
                    "count": .integer(Int64(exported.names.count)),
                ])
            )

        case .setCookies(let cookies):
            let count = await tab.setCookies(cookies)
            return WebBrowserResponse(
                text: "Stored \(count) cookie(s) in WebKit cookie store.",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode,
                structuredData: .object(["stored_count": .integer(Int64(count))])
            )

        case .configure(let userAgent, let viewportWidth, let viewportHeight, let resetViewport):
            var notes: [String] = []
            if let userAgent {
                guard let profile = WebBrowserUserAgentProfile.parse(userAgent), profile != .custom else {
                    throw ModelRecoverableError(
                        code: "invalid_arguments",
                        message: "Unsupported user_agent '\(userAgent)'. Use 'desktop_safari' or 'mobile_safari'."
                    )
                }
                tab.applyUserAgent(profile: profile)
                notes.append("User-Agent set to \(profile.displayName)")
            }
            if resetViewport {
                let res = tab.resetViewport()
                let size = tab.effectiveLogicalViewport
                if res.appliedImmediately {
                    notes.append("Viewport reset to \(Int(size.width))x\(Int(size.height))")
                } else {
                    notes.append("Viewport reset saved (\(Int(size.width))x\(Int(size.height))); currently matching visible fullscreen browser (\(Int(res.actualSize.width))x\(Int(res.actualSize.height)))")
                }
            } else if let w = viewportWidth, let h = viewportHeight {
                let res = tab.setViewport(width: w, height: h)
                let target = tab.effectiveLogicalViewport
                if res.appliedImmediately {
                    notes.append("Viewport set to \(Int(target.width))x\(Int(target.height))")
                } else {
                    notes.append("Viewport preference saved (\(Int(target.width))x\(Int(target.height))), will apply when not fullscreen; currently matching visible fullscreen browser (\(Int(res.actualSize.width))x\(Int(res.actualSize.height)))")
                }
            }
            return WebBrowserResponse(
                text: notes.joined(separator: "; ") + ".",
                success: true,
                tabID: tab.id,
                pageURL: tab.currentURL,
                pageTitle: tab.pageTitle,
                httpStatusCode: tab.lastHTTPStatusCode
            )

        case .listTabs, .newTab, .closeTab:
            return WebBrowserResponse(text: "", success: true, tabID: tab.id)
        }
    }

    private static func targetJSArguments(_ target: WebBrowserTarget, includeCoords: Bool) -> [String: Any] {
        var args: [String: Any] = ["ref": "", "selector": ""]
        if includeCoords {
            args["coordX"] = NSNull()
            args["coordY"] = NSNull()
        }
        switch target {
        case .ref(let ref):
            args["ref"] = ref
        case .selector(let sel):
            args["selector"] = sel
        case .point(let x, let y):
            if includeCoords {
                args["coordX"] = x
                args["coordY"] = y
            }
        }
        return args
    }

    private static func activityLabel(for operation: WebBrowserOperation) -> String {
        switch operation {
        case .navigate(let url): return "Navigating to \(url)…"
        case .read: return "Reading page Markdown…"
        case .snapshot: return "Inspecting page structure…"
        case .click(let t): return "Clicking \(t.displayLabel)…"
        case .type(let t, _, _, _): return "Typing into \(t.displayLabel)…"
        case .select(let t, _, _): return "Selecting option in \(t.displayLabel)…"
        case .pressKey(let k, _): return "Pressing \(k)…"
        case .hover(let t): return "Hovering \(t.displayLabel)…"
        case .scroll: return "Scrolling page…"
        case .wait: return "Waiting for page condition…"
        case .screenshot: return "Capturing screenshot…"
        default: return "Running \(operation.action.rawValue)…"
        }
    }
}

// MARK: - Bounded Concurrency Limiter for One-Shot Ephemeral SPA Renders

/// Bounds concurrent `web_fetch` SPA-escalation `WKWebView` instances so parallel `.readOnly`
/// fetches never exhaust iOS WebContent VM limits.
@MainActor
private final class EphemeralRenderLimiter {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let maxConcurrent: Int
    private var activeCount: Int = 0
    private var waiters: [Waiter] = []

    nonisolated init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func withPermit<T>(_ operation: @MainActor () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if self.activeCount < self.maxConcurrent {
                    self.activeCount += 1
                    continuation.resume(returning: ())
                } else {
                    self.waiters.append(Waiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: waiterID)
            }
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: ())
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: index)
        removed.continuation.resume(throwing: CancellationError())
    }
}
