import Foundation
import Observation
import UIKit
import WebKit
import os

/// Non-blocking informational or action banner displayed above a local HTML/SVG preview.
struct LocalWebPreviewNotice: Equatable, Sendable {
    let message: String
    let actionTitle: String?
    let actionURL: URL?
}

/// Single-owner `@MainActor @Observable` engine managing one `WKWebView` instance and its
/// `LocalWebPreviewServer` loopback mount.
///
/// The owned `webView` can be smoothly re-parented across sheet / embedded / immersive fullscreen
/// hosts without reloading the document or losing DOM/scroll state.
@MainActor
@Observable
final class LocalWebPreviewSession: NSObject {
    let webView: WKWebView

    private(set) var pageTitle: String = ""
    private(set) var isLoading: Bool = false
    private(set) var estimatedProgress: Double = 0
    private(set) var canGoBack: Bool = false
    private(set) var canGoForward: Bool = false
    private(set) var isDesktopMode: Bool = false
    var loadError: String?
    var notice: LocalWebPreviewNotice?

    /// Active view controller used to present native JS `alert`/`confirm`/`prompt` sheets
    /// and `SFSafariViewController` handoffs for external links.
    weak var presenter: UIViewController?

    private let previewServer: LocalWebPreviewServer
    private let activeMountTokenLock = OSAllocatedUnfairLock<String?>(initialState: nil)
    private var activeTarget: LocalWebPreviewTarget?
    private var mountedPreview: MountedWebPreview?
    private var lastRequestedURL: URL?
    private var didTerminateWebContent: Bool = false
    private var isTornDown: Bool = false
    private var kvoObservations: [NSKeyValueObservation] = []

    init(previewServer: LocalWebPreviewServer = .shared) {
        self.previewServer = previewServer

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        // Zero WKScriptMessageHandler: web content can never invoke native Swift or Linux APIs.

        let view = WKWebView(frame: .zero, configuration: config)
        view.allowsBackForwardNavigationGestures = true
        // Adaptive canvas prevents bright white flashes on load/overscroll in Dark Mode while
        // keeping unstyled light-only HTML pages readable (WebKit still paints default page canvas).
        view.isOpaque = true
        view.backgroundColor = .systemBackground
        view.scrollView.backgroundColor = .systemBackground
        view.underPageBackgroundColor = .systemBackground
        #if DEBUG
        view.isInspectable = true
        #endif
        self.webView = view

        super.init()

        view.navigationDelegate = self
        view.uiDelegate = self
        installObservers()
    }

    deinit {
        if let token = activeMountTokenLock.withLock({ token -> String? in
            let current = token
            token = nil
            return current
        }) {
            previewServer.unmount(token: token)
        }
    }

    // MARK: - Derived State

    var exportURL: URL? {
        activeTarget?.exportURL
    }

    var fallbackTitle: String {
        activeTarget?.displayTitle ?? String(localized: "Preview")
    }

    var displayTitle: String {
        let trimmed = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallbackTitle : trimmed
    }

    // MARK: - Commands

    func openIfNeeded(_ target: LocalWebPreviewTarget) async {
        guard activeTarget != target else { return }
        await open(target)
    }

    func open(_ target: LocalWebPreviewTarget) async {
        guard !isTornDown else { return }
        activeTarget = target
        loadError = nil
        notice = nil
        didTerminateWebContent = false
        pageTitle = target.displayTitle

        unmountActivePreview()

        do {
            let mounted: MountedWebPreview
            switch target {
            case .localFile(let fileURL, let rootDirectory, _):
                mounted = try await previewServer.mountLocalFile(
                    fileURL: fileURL,
                    rootDirectory: rootDirectory
                )
            case .inlineDocument(_, let kind, let source, let workspaceRoot):
                mounted = try await previewServer.mountInlineDocument(
                    source: source,
                    kind: kind,
                    workspaceRoot: workspaceRoot
                )
            }

            guard !isTornDown else {
                previewServer.unmount(token: mounted.token)
                return
            }
            mountedPreview = mounted
            activeMountTokenLock.withLock { $0 = mounted.token }
            loadLocalURL(mounted.entryURL)
        } catch {
            loadError = error.localizedDescription
        }
    }

    func reload() {
        loadError = nil
        notice = nil
        if didTerminateWebContent || webView.url == nil {
            didTerminateWebContent = false
            if let fallback = webView.url ?? lastRequestedURL ?? mountedPreview?.entryURL {
                loadLocalURL(fallback)
            }
            return
        }
        webView.reloadFromOrigin()
    }

    func stopLoading() {
        webView.stopLoading()
    }

    func goBack() {
        guard webView.canGoBack else { return }
        loadError = nil
        notice = nil
        webView.goBack()
    }

    func goForward() {
        guard webView.canGoForward else { return }
        loadError = nil
        notice = nil
        webView.goForward()
    }

    func toggleDesktopMode() {
        isDesktopMode.toggle()
        webView.configuration.defaultWebpagePreferences.preferredContentMode = isDesktopMode ? .desktop : .mobile
        reload()
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        kvoObservations.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        presenter = nil
        unmountActivePreview()
    }

    // MARK: - Private Helpers

    private func loadLocalURL(_ url: URL) {
        lastRequestedURL = url
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        webView.load(request)
    }

    private func unmountActivePreview() {
        mountedPreview = nil
        if let token = activeMountTokenLock.withLock({ token -> String? in
            let current = token
            token = nil
            return current
        }) {
            previewServer.unmount(token: token)
        }
    }

    private func installObservers() {
        kvoObservations = [
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    let rawTitle = self.webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !rawTitle.isEmpty {
                        self.pageTitle = rawTitle
                    }
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.isLoading = self.webView.isLoading
                }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.estimatedProgress = self.webView.estimatedProgress
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.canGoBack = self.webView.canGoBack
                }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.canGoForward = self.webView.canGoForward
                }
            },
        ]
    }
}

// MARK: - WKNavigationDelegate

extension LocalWebPreviewSession: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        preferences.preferredContentMode = isDesktopMode ? .desktop : .mobile

        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let isNewWindowTarget = (navigationAction.targetFrame == nil)

        guard isMainFrame, let targetURL = navigationAction.request.url else {
            decisionHandler(.allow, preferences)
            return
        }

        switch WebNavigationPolicy.decidePreviewMainFrameNavigation(
            url: targetURL,
            previewOrigin: mountedPreview?.originURL
        ) {
        case .allow:
            notice = nil
            if isNewWindowTarget {
                let request = navigationAction.request
                decisionHandler(.cancel, preferences)
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.lastRequestedURL = targetURL
                    self.webView.load(request)
                }
            } else {
                lastRequestedURL = targetURL
                decisionHandler(.allow, preferences)
            }

        case .openInSafariViewController(let externalURL):
            notice = nil
            decisionHandler(.cancel, preferences)
            WebPresentationRouter.openURL(externalURL, from: presenter)

        case .openSystemExternal(let systemURL):
            notice = LocalWebPreviewNotice(
                message: String(localized: "External link: \(systemURL.absoluteString)"),
                actionTitle: String(localized: "Open"),
                actionURL: systemURL
            )
            decisionHandler(.cancel, preferences)

        case .block(let reason):
            notice = LocalWebPreviewNotice(message: reason, actionTitle: nil, actionURL: nil)
            decisionHandler(.cancel, preferences)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        guard navigationResponse.isForMainFrame else {
            decisionHandler(.allow)
            return
        }

        if navigationResponse.canShowMIMEType {
            decisionHandler(.allow)
            return
        }

        notice = LocalWebPreviewNotice(
            message: String(localized: "This file type cannot be displayed directly in preview."),
            actionTitle: nil,
            actionURL: nil
        )
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loadError = nil
        didTerminateWebContent = false
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        guard !WebNavigationPolicy.isBenignNavigationCancellation(error) else { return }
        loadError = error.localizedDescription
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        guard !WebNavigationPolicy.isBenignNavigationCancellation(error) else { return }
        loadError = error.localizedDescription
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        didTerminateWebContent = true
        loadError = String(localized: "Web content process was terminated by the system. Tap Reload to restore.")
    }
}

// MARK: - WKUIDelegate

extension LocalWebPreviewSession: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil,
              let url = navigationAction.request.url else {
            return nil
        }

        switch WebNavigationPolicy.decidePreviewMainFrameNavigation(
            url: url,
            previewOrigin: mountedPreview?.originURL
        ) {
        case .allow:
            let request = navigationAction.request
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.lastRequestedURL = url
                self.webView.load(request)
            }
        case .openInSafariViewController(let externalURL):
            WebPresentationRouter.openURL(externalURL, from: presenter)
        case .openSystemExternal(let systemURL):
            notice = LocalWebPreviewNotice(
                message: String(localized: "External link: \(systemURL.absoluteString)"),
                actionTitle: String(localized: "Open"),
                actionURL: systemURL
            )
        case .block(let reason):
            notice = LocalWebPreviewNotice(message: reason, actionTitle: nil, actionURL: nil)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable () -> Void
    ) {
        guard let presenter else {
            completionHandler()
            return
        }
        let alert = UIAlertController(
            title: displayTitle,
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in
            completionHandler()
        })
        presenter.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        guard let presenter else {
            completionHandler(false)
            return
        }
        let alert = UIAlertController(
            title: displayTitle,
            message: message,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
            completionHandler(false)
        })
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in
            completionHandler(true)
        })
        presenter.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        guard let presenter else {
            completionHandler(nil)
            return
        }
        let alert = UIAlertController(
            title: displayTitle,
            message: prompt,
            preferredStyle: .alert
        )
        alert.addTextField { textField in
            textField.text = defaultText
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
            completionHandler(nil)
        })
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { [weak alert] _ in
            completionHandler(alert?.textFields?.first?.text)
        })
        presenter.present(alert, animated: true)
    }
}
