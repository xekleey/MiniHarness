import SafariServices
import SwiftUI
import UIKit

/// Central `@MainActor` router enforcing MiniHarness's native hybrid web architecture:
/// - External websites & local Linux dev servers (`http://` / `https://`) -> `SFSafariViewController`
/// - Manual URL / `localhost` port launch -> compact native `WebAddressLauncherSheet` -> `SFSafariViewController`
/// - Local HTML / SVG previews -> native `UINavigationController` sheet + edge-to-edge immersive fullscreen
@MainActor
enum WebPresentationRouter {
    static func openURL(
        _ url: URL,
        from presenter: UIViewController? = nil
    ) {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = resolveTopPresenter(from: presenter) else {
            return
        }

        let configuration = SFSafariViewController.Configuration()
        configuration.entersReaderIfAvailable = false
        configuration.barCollapsingEnabled = true

        let safari = SFSafariViewController(url: url, configuration: configuration)
        safari.dismissButtonStyle = .close
        safari.modalPresentationStyle = .pageSheet
        host.present(safari, animated: true)
    }

    static func presentAddressLauncher(from presenter: UIViewController? = nil) {
        guard let host = resolveTopPresenter(from: presenter) else { return }

        weak var presentedLauncher: UIViewController?
        let sheetView = WebAddressLauncherSheet(
            onOpenURL: { [weak host] url in
                guard let launcher = presentedLauncher else {
                    Self.openURL(url, from: host)
                    return
                }
                launcher.dismiss(animated: true) {
                    Self.openURL(url, from: host)
                }
            },
            onCancel: {
                presentedLauncher?.dismiss(animated: true)
            }
        )

        let hosting = UIHostingController(rootView: sheetView)
        hosting.modalPresentationStyle = .pageSheet
        if let sheet = hosting.sheetPresentationController {
            sheet.detents = [.medium()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        presentedLauncher = hosting
        host.present(hosting, animated: true)
    }

    static func presentLocalPreview(
        _ target: LocalWebPreviewTarget,
        from presenter: UIViewController? = nil
    ) {
        guard let host = resolveTopPresenter(from: presenter) else { return }

        let controller = LocalWebPreviewViewController(target: target)
        let nav = UINavigationController(rootViewController: controller)
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = false
        }
        host.present(nav, animated: true)
    }

    static func presentImmersivePreview(
        session: LocalWebPreviewSession,
        onExit: @escaping () -> Void,
        from presenter: UIViewController? = nil
    ) {
        guard let host = resolveTopPresenter(from: presenter) else { return }

        let immersive = ImmersiveWebPreviewViewController(
            session: session,
            onExit: onExit
        )
        immersive.modalPresentationStyle = .fullScreen
        immersive.modalTransitionStyle = .crossDissolve
        host.present(immersive, animated: true)
    }

    private static func resolveTopPresenter(from presenter: UIViewController?) -> UIViewController? {
        guard var top = presenter ?? findTopmostPresenter() else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    static func findTopmostPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeWindow = scenes
            .first(where: { $0.activationState == .foregroundActive })?
            .windows
            .first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first

        guard var top = activeWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}
