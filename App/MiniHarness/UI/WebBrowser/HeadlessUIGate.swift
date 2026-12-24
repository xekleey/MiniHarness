import Foundation
import UIKit
import WebKit

// MARK: - Pure Headless UI Guard Rules (Unit-Testable Without UIKit)

enum HeadlessUIKind: String, CaseIterable, Sendable {
    case keyboard
    case httpAuth = "http_auth"
    case lockdownNotice = "lockdown_notice"
    case jsDialog = "js_dialog"
    case print
}

struct HeadlessUILogThrottle: Sendable {
    static let windowSeconds: TimeInterval = 10
    private var lastByKey: [String: (at: TimeInterval, suppressed: Int)] = [:]

    mutating func admit(_ key: String, now: TimeInterval) -> Int? {
        if var existing = lastByKey[key], now - existing.at < Self.windowSeconds {
            existing.suppressed += 1
            lastByKey[key] = existing
            return nil
        }
        let priorSuppressed = lastByKey[key]?.suppressed ?? 0
        lastByKey[key] = (now, 0)
        return priorSuppressed
    }
}

enum HeadlessUIRule: Sendable {
    static let credentialMethods: Set<String> = [
        NSURLAuthenticationMethodHTTPBasic,
        NSURLAuthenticationMethodHTTPDigest,
        NSURLAuthenticationMethodNTLM,
    ]

    /// Cancels credential prompts while headless; preserves default TLS server-trust handling
    /// and restores interactive credential prompts in visible sheets.
    static func authDisposition(
        method: String,
        headless: Bool
    ) -> URLSession.AuthChallengeDisposition {
        if headless && credentialMethods.contains(method) {
            return .cancelAuthenticationChallenge
        }
        return .performDefaultHandling
    }

    static func touchUIEnabled(headless: Bool) -> Bool {
        !headless
    }

    static func originLabel(_ host: String?) -> String {
        guard let host, !host.isEmpty else { return "-" }
        return host
    }
}

// MARK: - Headless UI Gate & AgentTabWebView

@MainActor
enum HeadlessUIGate {
    private static var throttle = HeadlessUILogThrottle()

    /// Returns true whenever the webView is NOT in a fullscreen interactive container
    /// (both hidden `.globalAnchor` and non-interactive floating PiP `.preview` suppress
    /// keyboard presentation, link previews, and system HTTP credential alerts).
    static func isHeadless(_ webView: WKWebView) -> Bool {
        WebViewPlacement.shared.isHeadless(webView)
    }

    static func suppress(
        _ kind: HeadlessUIKind,
        in webView: WKWebView
    ) -> Bool {
        guard isHeadless(webView) else { return false }
        let key = "\(kind.rawValue)|\(HeadlessUIRule.originLabel(webView.url?.host))"
        _ = throttle.admit(key, now: Date().timeIntervalSinceReferenceDate)
        return true
    }

    /// Synchronizes WebKit touch/selection affordances whenever a tab moves between
    /// the hidden window anchor and a visible sheet container.
    static func apply(_ webView: WKWebView, headless: Bool) {
        let interactive = HeadlessUIRule.touchUIEnabled(headless: headless)
        if webView.allowsLinkPreview != interactive {
            webView.allowsLinkPreview = interactive
        }
        let prefs = webView.configuration.preferences
        if prefs.isTextInteractionEnabled != interactive {
            prefs.isTextInteractionEnabled = interactive
        }
        if headless {
            webView.endEditing(true)
        }
    }
}

/// Subclass of `WKWebView` that refuses first-responder acquisition while headless so page
/// `autofocus` or agent `callAsyncJavaScript` clicks never raise the iOS software keyboard
/// over the chat composer. DOM focus and programmatic typing continue to work normally.
final class AgentTabWebView: WKWebView {
    override var canBecomeFirstResponder: Bool {
        if HeadlessUIGate.isHeadless(self) {
            return false
        }
        return super.canBecomeFirstResponder
    }

    override func becomeFirstResponder() -> Bool {
        if HeadlessUIGate.suppress(.keyboard, in: self) {
            return false
        }
        return super.becomeFirstResponder()
    }
}
