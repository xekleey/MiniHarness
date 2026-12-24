import SwiftUI
import UIKit
import WebKit

/// Shared zero-reload `UIViewRepresentable` host managed by `WebViewPlacement`.
///
/// Supports both:
/// - `.preview`: floating real-time PiP card (`CGAffineTransform` width-fit top-aligned scaling,
///   preserving logical DOM viewport and suppressing keyboard/touch).
/// - `.interactive`: fullscreen interactive browser (fills host bounds via AutoLayout with full
///   touch & keyboard support).
struct AgentWebViewSlotContainer: UIViewRepresentable {
    let webView: WKWebView
    var mode: WebViewSlotMode = .interactive

    func makeCoordinator() -> Coordinator {
        Coordinator(slotID: WebViewPlacement.shared.allocateSlotID())
    }

    func makeUIView(context: Context) -> PlacementSlotHostView {
        let host = PlacementSlotHostView()
        host.clipsToBounds = true
        host.backgroundColor = .systemBackground
        host.onWindowChange = { [weak coordinator = context.coordinator] inWindow in
            guard let coordinator, let wv = coordinator.attachedWebView else { return }
            WebViewPlacement.shared.updateSlotInWindow(wv, slotID: coordinator.slotID, inWindow: inWindow)
        }
        host.onBoundsChange = { [weak coordinator = context.coordinator] size in
            guard let coordinator, let wv = coordinator.attachedWebView else { return }
            if coordinator.mode == .preview {
                WebViewPlacement.shared.updatePreviewHostLayout(wv, slotID: coordinator.slotID, hostSize: size)
            }
        }
        context.coordinator.attach(webView: webView, to: host, mode: mode)
        return host
    }

    func updateUIView(_ uiView: PlacementSlotHostView, context: Context) {
        context.coordinator.attach(webView: webView, to: uiView, mode: mode)
        if mode == .preview, uiView.bounds.width > 0, uiView.bounds.height > 0 {
            WebViewPlacement.shared.updatePreviewHostLayout(
                webView,
                slotID: context.coordinator.slotID,
                hostSize: uiView.bounds.size
            )
        }
    }

    static func dismantleUIView(_ uiView: PlacementSlotHostView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        let slotID: Int
        weak var attachedWebView: WKWebView?
        var mode: WebViewSlotMode = .interactive

        init(slotID: Int) {
            self.slotID = slotID
        }

        func attach(webView: WKWebView, to host: UIView, mode: WebViewSlotMode) {
            if let prior = attachedWebView, prior !== webView {
                WebViewPlacement.shared.detach(prior, from: slotID)
            }
            attachedWebView = webView
            self.mode = mode
            WebViewPlacement.shared.attach(
                webView,
                to: host,
                slotID: slotID,
                mode: mode,
                inWindow: host.window != nil
            )
        }

        func detach() {
            if let prior = attachedWebView {
                WebViewPlacement.shared.detach(prior, from: slotID)
                attachedWebView = nil
            }
        }
    }
}

final class PlacementSlotHostView: UIView {
    var onWindowChange: ((Bool) -> Void)?
    var onBoundsChange: ((CGSize) -> Void)?
    private var lastReportedSize: CGSize = .zero

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?(window != nil)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        if size != lastReportedSize, size.width > 0, size.height > 0 {
            lastReportedSize = size
            onBoundsChange?(size)
        }
    }
}
