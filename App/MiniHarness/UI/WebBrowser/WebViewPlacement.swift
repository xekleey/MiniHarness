import Foundation
import UIKit
import WebKit

// MARK: - Pure Placement State Machine (Unit-Testable Without UIKit)

/// Presentation mode of a visible UI container hosting an agent `WKWebView`.
enum WebViewSlotMode: Equatable, Hashable, Sendable {
    /// Floating PiP real-time preview: keeps logical viewport bounds and scales visually via
    /// `CGAffineTransform`, while continuing to suppress touch/keyboard/HTTP-auth prompts.
    case preview
    /// Fullscreen interactive browser: fills host bounds with full touch & keyboard support.
    case interactive
}

/// Destination container for an agent `WKWebView`.
enum WebViewContainerTarget: Hashable, Sendable {
    /// Detached from any window (closed/evicted tabs).
    case none
    /// Hidden 1x1 clipped window anchor keeping `[webView window] != nil` so WebKit never
    /// throttles or suspends active foreground agent tabs.
    case globalAnchor
    /// Visible UI slot (floating PiP `.preview` or fullscreen `.interactive`).
    case slot(Int, mode: WebViewSlotMode)

    /// True only when the user is actively viewing the fullscreen interactive browser.
    var isInteractive: Bool {
        if case .slot(_, mode: .interactive) = self {
            return true
        }
        return false
    }

    /// True whenever keyboard, touch affordances, and system credential prompts must stay suppressed
    /// (both hidden `.globalAnchor` and non-interactive floating `.preview`).
    var isHeadless: Bool {
        !isInteractive
    }
}

/// Pure geometry helper computing width-fit, top-aligned `CGAffineTransform` placement so a live
/// `WKWebView` renders smoothly inside a compact PiP preview host without changing DOM layout.
struct WebViewPreviewLayout: Equatable, Sendable {
    let scale: CGFloat
    let bounds: CGRect
    let center: CGPoint

    static func compute(logicalSize: CGSize, hostSize: CGSize) -> WebViewPreviewLayout {
        let safeLogicalW = max(logicalSize.width, 1)
        let safeLogicalH = max(logicalSize.height, 1)
        let safeHostW = max(hostSize.width, 1)
        let scale = safeHostW / safeLogicalW
        let bounds = CGRect(x: 0, y: 0, width: safeLogicalW, height: safeLogicalH)
        let center = CGPoint(x: safeHostW / 2, y: (safeLogicalH * scale) / 2)
        return WebViewPreviewLayout(scale: scale, bounds: bounds, center: center)
    }
}

/// Pure deterministic placement planner modeled on OpenMinis's `WebViewPlacementPlan`.
/// Tracks live agent tabs and visible UI claims so a single `WKWebView` moves seamlessly
/// between the hidden window anchor, floating real-time PiP preview, and fullscreen browser
/// with zero document reload.
struct WebViewPlacementPlan: Equatable, Sendable {
    struct Claim: Equatable, Sendable {
        let slotID: Int
        let mode: WebViewSlotMode
        var inWindow: Bool
        let sequence: Int
    }

    struct Entry: Equatable, Sendable {
        var sessionID: String
        var alive: Bool
        var claims: [Claim]
    }

    private(set) var entries: [String: Entry] = [:]
    private(set) var deletedSessions: Set<String> = []
    private var nextSequence: Int = 0

    mutating func registerTab(_ webKey: String, sessionID: String) {
        if var existing = entries[webKey] {
            existing.sessionID = sessionID
            existing.alive = true
            entries[webKey] = existing
        } else {
            entries[webKey] = Entry(sessionID: sessionID, alive: true, claims: [])
        }
    }

    mutating func tabGone(_ webKey: String) {
        guard var existing = entries[webKey] else { return }
        existing.alive = false
        if existing.claims.isEmpty {
            entries.removeValue(forKey: webKey)
        } else {
            entries[webKey] = existing
        }
    }

    mutating func sessionDeleted(_ sessionID: String) {
        var hasLingeringClaims = false
        for (key, var entry) in entries where entry.sessionID == sessionID {
            entry.alive = false
            if entry.claims.isEmpty {
                entries.removeValue(forKey: key)
            } else {
                hasLingeringClaims = true
                entries[key] = entry
            }
        }
        if hasLingeringClaims {
            deletedSessions.insert(sessionID)
        } else {
            deletedSessions.remove(sessionID)
        }
    }

    mutating func claim(
        _ webKey: String,
        slotID: Int,
        mode: WebViewSlotMode = .interactive,
        inWindow: Bool
    ) {
        var entry = entries[webKey] ?? Entry(sessionID: "", alive: false, claims: [])
        if let idx = entry.claims.firstIndex(where: { $0.slotID == slotID }) {
            if entry.claims[idx].mode == mode {
                entry.claims[idx].inWindow = inWindow
            } else {
                nextSequence += 1
                entry.claims[idx] = Claim(slotID: slotID, mode: mode, inWindow: inWindow, sequence: nextSequence)
            }
        } else {
            nextSequence += 1
            entry.claims.append(Claim(slotID: slotID, mode: mode, inWindow: inWindow, sequence: nextSequence))
        }
        entries[webKey] = entry
    }

    mutating func setSlotInWindow(_ webKey: String, slotID: Int, inWindow: Bool) {
        guard var entry = entries[webKey],
              let idx = entry.claims.firstIndex(where: { $0.slotID == slotID }) else {
            return
        }
        entry.claims[idx].inWindow = inWindow
        entries[webKey] = entry
    }

    mutating func release(_ webKey: String, slotID: Int) {
        guard var entry = entries[webKey] else { return }
        let sessionID = entry.sessionID
        entry.claims.removeAll { $0.slotID == slotID }
        if !entry.alive && entry.claims.isEmpty {
            entries.removeValue(forKey: webKey)
            let stillReferenced = entries.values.contains { $0.sessionID == sessionID }
            if !stillReferenced {
                deletedSessions.remove(sessionID)
            }
        } else {
            entries[webKey] = entry
        }
    }

    func target(for webKey: String) -> WebViewContainerTarget {
        guard let entry = entries[webKey] else {
            return .none
        }
        let visibleClaims = entry.claims.filter(\.inWindow)
        // Fullscreen interactive slot strictly supersedes floating PiP preview.
        if let interactiveClaim = visibleClaims
            .filter({ $0.mode == .interactive })
            .max(by: { $0.sequence < $1.sequence }) {
            return .slot(interactiveClaim.slotID, mode: .interactive)
        }
        if let previewClaim = visibleClaims
            .filter({ $0.mode == .preview })
            .max(by: { $0.sequence < $1.sequence }) {
            return .slot(previewClaim.slotID, mode: .preview)
        }
        if entry.alive && !deletedSessions.contains(entry.sessionID) {
            return .globalAnchor
        }
        return .none
    }

    func isInteractive(_ webKey: String) -> Bool {
        target(for: webKey).isInteractive
    }

    func isHeadless(_ webKey: String) -> Bool {
        target(for: webKey).isHeadless
    }
}

// MARK: - Single-Owner UIKit Placement Coordinator

/// Single owner moving every agent `WKWebView` between the hidden 1x1 window anchor,
/// real-time Transform-scaled floating PiP preview, and fullscreen interactive browser.
@MainActor
final class WebViewPlacement {
    static let shared = WebViewPlacement()

    private struct WeakWebView {
        weak var webView: WKWebView?
    }

    private struct WeakHost {
        weak var view: UIView?
    }

    private var plan = WebViewPlacementPlan()
    private var webViews: [String: WeakWebView] = [:]
    private var logicalViewports: [String: CGSize] = [:]
    private var slotHosts: [Int: WeakHost] = [:]
    private var nextSlotID: Int = 1
    private var anchorView: UIView?

    private init() {}

    func allocateSlotID() -> Int {
        defer { nextSlotID += 1 }
        return nextSlotID
    }

    func registerTab(
        _ webView: WKWebView,
        sessionID: String,
        logicalViewport: CGSize
    ) {
        let key = Self.key(for: webView)
        webViews[key] = WeakWebView(webView: webView)
        logicalViewports[key] = logicalViewport
        plan.registerTab(key, sessionID: sessionID)
        applyPlacement(for: key)
    }

    @discardableResult
    func updateLogicalViewport(_ size: CGSize, for webView: WKWebView) -> Bool {
        let key = Self.key(for: webView)
        logicalViewports[key] = size
        let target = plan.target(for: key)
        switch target {
        case .globalAnchor:
            webView.transform = .identity
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.frame = CGRect(origin: .zero, size: size)
            return true
        case .slot(let slotID, mode: .preview):
            if let host = slotHosts[slotID]?.view, host.bounds.width > 0 {
                applyPreviewGeometry(webView, logicalSize: size, hostSize: host.bounds.size)
            }
            return true
        case .slot(_, mode: .interactive):
            return false
        case .none:
            return true
        }
    }

    func unregisterTab(_ webView: WKWebView) {
        let key = Self.key(for: webView)
        plan.tabGone(key)
        applyPlacement(for: key)
        if plan.target(for: key) == .none {
            webViews.removeValue(forKey: key)
            logicalViewports.removeValue(forKey: key)
        }
    }

    func sessionDeleted(_ sessionID: String) {
        let affectedKeys = plan.entries.filter { $0.value.sessionID == sessionID }.map(\.key)
        plan.sessionDeleted(sessionID)
        for key in affectedKeys {
            applyPlacement(for: key)
            if plan.target(for: key) == .none {
                webViews.removeValue(forKey: key)
                logicalViewports.removeValue(forKey: key)
            }
        }
    }

    func attach(
        _ webView: WKWebView,
        to hostView: UIView,
        slotID: Int,
        mode: WebViewSlotMode = .interactive,
        inWindow: Bool
    ) {
        let key = Self.key(for: webView)
        webViews[key] = WeakWebView(webView: webView)
        slotHosts[slotID] = WeakHost(view: hostView)
        plan.claim(key, slotID: slotID, mode: mode, inWindow: inWindow)
        applyPlacement(for: key)
    }

    func updateSlotInWindow(_ webView: WKWebView, slotID: Int, inWindow: Bool) {
        let key = Self.key(for: webView)
        plan.setSlotInWindow(key, slotID: slotID, inWindow: inWindow)
        applyPlacement(for: key)
    }

    func updatePreviewHostLayout(_ webView: WKWebView, slotID: Int, hostSize: CGSize) {
        guard hostSize.width > 0, hostSize.height > 0 else { return }
        let key = Self.key(for: webView)
        guard case .slot(slotID, mode: .preview) = plan.target(for: key) else { return }
        let logicalSize = logicalViewports[key] ?? CGSize(width: 1280, height: 800)
        applyPreviewGeometry(webView, logicalSize: logicalSize, hostSize: hostSize)
    }

    func detach(_ webView: WKWebView, from slotID: Int) {
        let key = Self.key(for: webView)
        slotHosts.removeValue(forKey: slotID)
        plan.release(key, slotID: slotID)
        applyPlacement(for: key)
    }

    func isInteractive(_ webView: WKWebView) -> Bool {
        plan.isInteractive(Self.key(for: webView))
    }

    func isHeadless(_ webView: WKWebView) -> Bool {
        plan.isHeadless(Self.key(for: webView))
    }

    private func applyPlacement(for key: String) {
        guard let webView = webViews[key]?.webView else {
            webViews.removeValue(forKey: key)
            logicalViewports.removeValue(forKey: key)
            return
        }

        let target = plan.target(for: key)
        switch target {
        case .none:
            webView.transform = .identity
            webView.isUserInteractionEnabled = false
            webView.removeFromSuperview()
            HeadlessUIGate.apply(webView, headless: true)

        case .globalAnchor:
            if let anchor = ensureGlobalAnchorView() {
                if webView.superview !== anchor {
                    webView.removeFromSuperview()
                    webView.translatesAutoresizingMaskIntoConstraints = true
                    webView.autoresizingMask = []
                    webView.transform = .identity
                    anchor.addSubview(webView)
                } else if webView.transform != .identity {
                    webView.transform = .identity
                }
                webView.isUserInteractionEnabled = false
                let size = logicalViewports[key] ?? CGSize(width: 1280, height: 800)
                if webView.frame.size != size || webView.frame.origin != .zero {
                    webView.frame = CGRect(origin: .zero, size: size)
                }
            }
            HeadlessUIGate.apply(webView, headless: true)

        case .slot(let slotID, mode: .preview):
            guard let host = slotHosts[slotID]?.view else { return }
            host.clipsToBounds = true
            if webView.superview !== host {
                webView.removeFromSuperview()
                webView.translatesAutoresizingMaskIntoConstraints = true
                webView.autoresizingMask = []
                webView.transform = .identity
                host.addSubview(webView)
            }
            webView.isUserInteractionEnabled = false
            let logicalSize = logicalViewports[key] ?? CGSize(width: 1280, height: 800)
            let hostSize = host.bounds.size.width > 0 ? host.bounds.size : CGSize(width: 176, height: 112)
            applyPreviewGeometry(webView, logicalSize: logicalSize, hostSize: hostSize)
            HeadlessUIGate.apply(webView, headless: true)

        case .slot(let slotID, mode: .interactive):
            guard let host = slotHosts[slotID]?.view else { return }
            if webView.superview !== host || webView.transform != .identity || webView.translatesAutoresizingMaskIntoConstraints {
                webView.removeFromSuperview()
                webView.transform = .identity
                webView.translatesAutoresizingMaskIntoConstraints = false
                host.addSubview(webView)
                NSLayoutConstraint.activate([
                    webView.topAnchor.constraint(equalTo: host.topAnchor),
                    webView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                    webView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                    webView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
                ])
            }
            webView.isUserInteractionEnabled = true
            HeadlessUIGate.apply(webView, headless: false)
        }
    }

    private func applyPreviewGeometry(
        _ webView: WKWebView,
        logicalSize: CGSize,
        hostSize: CGSize
    ) {
        let layout = WebViewPreviewLayout.compute(logicalSize: logicalSize, hostSize: hostSize)
        let targetTransform = CGAffineTransform(scaleX: layout.scale, y: layout.scale)
        if webView.bounds.size != layout.bounds.size {
            webView.transform = .identity
            webView.bounds = layout.bounds
        }
        if webView.transform != targetTransform {
            webView.transform = targetTransform
        }
        if webView.center != layout.center {
            webView.center = layout.center
        }
    }

    private func ensureGlobalAnchorView() -> UIView? {
        guard let window = activeKeyWindow() else {
            return anchorView
        }
        if let existing = anchorView {
            if existing.superview !== window {
                existing.removeFromSuperview()
                window.insertSubview(existing, at: 0)
            }
            return existing
        }
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        host.clipsToBounds = true
        host.alpha = 0.01
        host.isUserInteractionEnabled = false
        host.accessibilityElementsHidden = true
        window.insertSubview(host, at: 0)
        self.anchorView = host
        return host
    }

    private func activeKeyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first
    }

    private static func key(for webView: WKWebView) -> String {
        String(UInt(bitPattern: ObjectIdentifier(webView)))
    }
}
