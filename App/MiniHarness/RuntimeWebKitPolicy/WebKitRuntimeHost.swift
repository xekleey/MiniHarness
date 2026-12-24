import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif
#if canImport(WebKit)
import WebKit
#endif

/// Protocol-agnostic `@MainActor` host managing an isolated `WKWebView` WebContent process
/// for WebAssembly-backed local Linux runtimes.
///
/// Key iOS reliability invariants:
/// 1. Uses `WKWebsiteDataStore.nonPersistent()` so zero hidden WebKit cache/OPFS/IndexedDB
///    artifacts leak outside the runtime's explicit `<AppSupport>/MiniHarness/<engine>/` storage.
/// 2. Attaches to an active `UIWindow` as a non-interactive `1x1` view (`alpha = 0.01`, never
///    `isHidden = true`) to prevent foreground WebKit throttling, with Scene/Window observers
///    covering cold starts before a key window exists.
/// 3. Performs bounded JS worker termination confirmation on `teardown()` and immediately
///    forwards `webViewWebContentProcessDidTerminate(_:)` so the owning adapter runs `failGeneration`.
@MainActor
final class WebKitRuntimeHost: NSObject {
    #if canImport(WebKit)
    private var webView: WKWebView?
    #endif
    private let terminateHookJS: String
    private var onProcessTerminated: (@Sendable (String) -> Void)?
    private var onDiagnostic: (@Sendable (String) -> Void)?
    private var sceneObservers: [NSObjectProtocol] = []
    private var backgroundLeaseTask: Task<Void, Never>?
    private var backgroundLeaseGeneration: UInt64 = 0

    init(terminateHookJS: String = "globalThis.__miniharnessTerminateRuntimeWorker?.()") {
        self.terminateHookJS = terminateHookJS
        super.init()
    }

    func launch(
        hostPageURL: URL,
        onDiagnostic: (@Sendable (String) -> Void)? = nil,
        onProcessTerminated: @escaping @Sendable (String) -> Void
    ) {
        teardownSynchronously()
        self.onDiagnostic = onDiagnostic
        self.onProcessTerminated = onProcessTerminated

        #if canImport(WebKit)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let contentController = WKUserContentController()
        contentController.add(WeakScriptMessageHandler(self), name: "mhDiag")
        config.userContentController = contentController

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        view.navigationDelegate = self
        view.alpha = 0.01
        view.isOpaque = false
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true

        self.webView = view
        #if canImport(UIKit)
        attachToActiveWindowIfNeeded(view)
        installWindowAttachmentObservers()
        #endif

        var request = URLRequest(url: hostPageURL)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        view.load(request)
        #endif
    }

    /// Ensures the hosted `WKWebView` is attached to an active `UIWindow` and returns whether an active window was found.
    @discardableResult
    func ensureAttachedToActiveWindow() -> Bool {
        #if canImport(UIKit) && canImport(WebKit)
        guard let view = webView else { return false }
        return attachToActiveWindowIfNeeded(view)
        #else
        return false
        #endif
    }

    /// Evaluates a JavaScript snippet in the hosted `WKWebView` on the main actor.
    @discardableResult
    func evaluateJavaScript(_ script: String) async throws -> String? {
        #if canImport(WebKit)
        guard let view = webView else { return nil }
        return try await withCheckedThrowingContinuation { continuation in
            view.evaluateJavaScript(script) { value, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let value {
                    continuation.resume(returning: String(describing: value))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        #else
        return nil
        #endif
    }

    /// Maintains overlapping `callAsyncJavaScript` promises while the host app is protected by
    /// iOS 26 `BGContinuedProcessingTask`. Holding an active `WebPageProxy::runJavaScriptInFrameInScriptWorld`
    /// `ProcessThrottler::Activity` token keeps `com.apple.WebKit.WebContent` unfrozen in background
    /// without touching `AVAudioSession`, Control Center, or Picture-in-Picture.
    func startBackgroundExecutionLease(
        leaseMilliseconds: Int = 10_000,
        overlapInterval: Duration = .seconds(7)
    ) {
        #if canImport(WebKit)
        guard webView != nil, backgroundLeaseTask == nil else { return }
        backgroundLeaseGeneration &+= 1
        let gen = backgroundLeaseGeneration
        onDiagnostic?("[bg-lease] started (gen=\(gen), lease=\(leaseMilliseconds)ms)")
        backgroundLeaseTask = Task { @MainActor [weak self] in
            var seq = 0
            while !Task.isCancelled {
                guard let self, self.backgroundLeaseGeneration == gen, let view = self.webView else { break }
                seq &+= 1
                let currentSeq = seq
                let started = ContinuousClock.now
                Task { @MainActor [weak self, weak view] in
                    guard let view else { return }
                    do {
                        _ = try await view.callAsyncJavaScript(
                            """
                            return await new Promise((resolve) => {
                              setTimeout(() => resolve(true), leaseMs);
                            });
                            """,
                            arguments: ["leaseMs": leaseMilliseconds],
                            in: nil,
                            contentWorld: .page
                        )
                        guard let self, self.backgroundLeaseGeneration == gen else { return }
                        let hostDt = started.duration(to: ContinuousClock.now)
                        let hostMs = Int(hostDt.components.seconds * 1000 + hostDt.components.attoseconds / 1_000_000_000_000_000)
                        if hostMs > leaseMilliseconds + 5_000 {
                            self.onDiagnostic?("[bg-lease] stall detected (gen=\(gen), seq=\(currentSeq), hostDtMs=\(hostMs))")
                        }
                    } catch {
                        guard let self, self.backgroundLeaseGeneration == gen else { return }
                        self.onDiagnostic?("[bg-lease] error (gen=\(gen), seq=\(currentSeq)): \(error.localizedDescription)")
                    }
                }
                do {
                    try await Task.sleep(for: overlapInterval)
                } catch {
                    break
                }
            }
        }
        #endif
    }

    func stopBackgroundExecutionLease() {
        backgroundLeaseGeneration &+= 1
        guard let task = backgroundLeaseTask else { return }
        backgroundLeaseTask = nil
        task.cancel()
        onDiagnostic?("[bg-lease] stopped")
    }

    /// Gracefully requests Worker termination with a bounded host-side deadline, then tears down
    /// the `WKWebView`, observers, and all Swift references.
    func teardown(workerTerminateDeadline: Duration = .milliseconds(400)) async {
        stopBackgroundExecutionLease()
        onProcessTerminated = nil
        onDiagnostic = nil
        removeSceneObservers()

        #if canImport(WebKit)
        guard let view = webView else { return }
        view.navigationDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "mhDiag")

        let hook = terminateHookJS
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let resumeOnce: @Sendable () -> Void = {
                let shouldResume = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }

            let timer = Task {
                try? await Task.sleep(for: workerTerminateDeadline)
                resumeOnce()
            }

            view.evaluateJavaScript(hook) { _, _ in
                timer.cancel()
                resumeOnce()
            }
        }

        view.stopLoading()
        view.removeFromSuperview()
        self.webView = nil
        #endif
    }

    func teardownSynchronously() {
        stopBackgroundExecutionLease()
        onProcessTerminated = nil
        onDiagnostic = nil
        removeSceneObservers()
        #if canImport(WebKit)
        if let view = webView {
            view.navigationDelegate = nil
            view.configuration.userContentController.removeScriptMessageHandler(forName: "mhDiag")
            view.evaluateJavaScript(terminateHookJS, completionHandler: nil)
            view.stopLoading()
            view.removeFromSuperview()
            self.webView = nil
        }
        #endif
    }

    #if canImport(UIKit) && canImport(WebKit)
    @discardableResult
    private func attachToActiveWindowIfNeeded(_ view: WKWebView) -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeWindow = scenes
            .flatMap(\.windows)
            .first(where: { $0.isKeyWindow })
            ?? scenes
                .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
                .flatMap(\.windows)
                .first
            ?? scenes.flatMap(\.windows).first

        guard let window = activeWindow else { return false }
        if view.superview !== window {
            view.removeFromSuperview()
            view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            window.addSubview(view)
        }
        return true
    }

    private func installWindowAttachmentObservers() {
        removeSceneObservers()
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIScene.didActivateNotification,
            UIWindow.didBecomeKeyNotification,
            UIApplication.didBecomeActiveNotification,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let view = self.webView else { return }
                    self.attachToActiveWindowIfNeeded(view)
                }
            }
            sceneObservers.append(token)
        }
    }
    #endif

    private func removeSceneObservers() {
        let center = NotificationCenter.default
        for token in sceneObservers {
            center.removeObserver(token)
        }
        sceneObservers.removeAll()
    }
}

#if canImport(WebKit)
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WebKitRuntimeHost?
    init(_ target: WebKitRuntimeHost) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.handleDiagnosticMessage(message.body)
    }
}

extension WebKitRuntimeHost {
    fileprivate func handleDiagnosticMessage(_ body: Any) {
        let text = String(describing: body)
        onDiagnostic?(text)
    }
}

extension WebKitRuntimeHost: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            guard let self, self.webView === webView else { return }
            self.onDiagnostic?("host.html didFinish navigation")
        }
    }
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor [weak self] in
            guard let self, self.webView === webView else { return }
            let handler = self.onProcessTerminated
            handler?("WebKit WebContent process terminated unexpectedly (Jetsam or system reclaim).")
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.webView === webView else { return }
            let handler = self.onProcessTerminated
            handler?("Runtime host page navigation failed: \(error.localizedDescription)")
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.webView === webView else { return }
            let handler = self.onProcessTerminated
            handler?("Runtime host page provisional load failed: \(error.localizedDescription)")
        }
    }
}
#endif
