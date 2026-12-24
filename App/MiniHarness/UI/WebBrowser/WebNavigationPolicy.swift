import Foundation

/// Pure, unit-testable navigation policy for `LocalWebPreviewSession`.
///
/// Architectural invariants:
/// - All local HTML/SVG previews are served via `LocalWebPreviewServer` (`http://127.0.0.1:<port>/s/<token>/...`),
///   so `file://` navigation is unconditionally forbidden.
/// - Same-origin local preview navigation and inline schemes (`about`, `data`, `blob`) remain inside `WKWebView`.
/// - External `http(s)://` main-frame navigations hand off cleanly to `SFSafariViewController`.
/// - Safe system handoff schemes (`mailto`, `tel`, `sms`) open via the OS.
/// - Zero `WKScriptMessageHandler` is ever registered on `WKWebView`.
enum WebNavigationPolicy: Sendable {
    enum Decision: Equatable, Sendable {
        case allow
        case openInSafariViewController(URL)
        case openSystemExternal(URL)
        case block(reason: String)
    }

    static func decidePreviewMainFrameNavigation(
        url: URL,
        previewOrigin: URL?
    ) -> Decision {
        let scheme = (url.scheme ?? "").lowercased()
        switch scheme {
        case "http", "https":
            if let previewOrigin,
               url.absoluteString.hasPrefix(previewOrigin.absoluteString) {
                return .allow
            }
            return .openInSafariViewController(url)

        case "about", "data", "blob":
            return .allow

        case "mailto", "tel", "sms":
            return .openSystemExternal(url)

        case "file":
            return .block(reason: String(localized: "Direct local file access is disabled. Open workspace files through preview."))

        default:
            let displayScheme = scheme.isEmpty ? "unknown" : scheme
            return .block(reason: String(localized: "Blocked unsupported URL scheme: \(displayScheme)"))
        }
    }

    /// Identifies expected navigation cancellations (user abort, redirect supersede, or policy cancellation)
    /// that must not display an error overlay over the active preview.
    static func isBenignNavigationCancellation(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        // WKErrorCode / WebKitErrorFrameLoadInterruptedByPolicyChange (102)
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return true
        }
        return false
    }
}
