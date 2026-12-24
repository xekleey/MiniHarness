import Observation
import UIKit
import WebKit

/// Edge-to-edge immersive fullscreen preview host modeled on OpenMinis's `MinisSafariView`.
///
/// Adopts the caller's existing `LocalWebPreviewSession.webView` with zero reload and exposes
/// a single bottom-right circular Liquid Glass `···` menu button.
@MainActor
final class ImmersiveWebPreviewViewController: UIViewController {
    private let session: LocalWebPreviewSession
    private let onExit: () -> Void

    private let menuContainer = UIView()
    private let menuButton = UIButton(type: .system)
    private let errorBackdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let errorMessageLabel = UILabel()
    private let errorReloadButton = UIButton(type: .system)
    private let errorDismissButton = UIButton(type: .system)

    private var isObserving = true
    private var hasNotifiedExit = false

    override var prefersStatusBarHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { [.bottom] }

    init(
        session: LocalWebPreviewSession,
        onExit: @escaping () -> Void
    ) {
        self.session = session
        self.onExit = onExit
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        adoptWebView()
        configureErrorOverlay()
        configureFloatingMenuButton()

        applySessionState()
        startObservingSession()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed {
            finishExitIfNeeded()
        }
    }

    // MARK: - View Construction

    private func adoptWebView() {
        let webView = session.webView
        session.presenter = self
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func configureErrorOverlay() {
        errorBackdrop.layer.cornerRadius = 18
        errorBackdrop.layer.cornerCurve = .continuous
        errorBackdrop.clipsToBounds = true
        errorBackdrop.isHidden = true
        errorBackdrop.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorBackdrop)

        let icon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle"))
        icon.tintColor = .systemOrange
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 28, weight: .medium)

        let titleLabel = UILabel()
        titleLabel.text = String(localized: "Page Failed to Load")
        titleLabel.font = UIFont.preferredFont(forTextStyle: .headline)
        titleLabel.textColor = .label
        titleLabel.textAlignment = .center

        errorMessageLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
        errorMessageLabel.textColor = .secondaryLabel
        errorMessageLabel.textAlignment = .center
        errorMessageLabel.numberOfLines = 4

        var reloadCfg = UIButton.Configuration.filled()
        reloadCfg.title = String(localized: "Reload")
        reloadCfg.buttonSize = .small
        errorReloadButton.configuration = reloadCfg
        errorReloadButton.addTarget(self, action: #selector(handleReloadTap), for: .touchUpInside)

        var dismissCfg = UIButton.Configuration.plain()
        dismissCfg.title = String(localized: "Dismiss")
        dismissCfg.buttonSize = .small
        errorDismissButton.configuration = dismissCfg
        errorDismissButton.addTarget(self, action: #selector(handleDismissErrorTap), for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [errorReloadButton, errorDismissButton])
        row.axis = .horizontal
        row.spacing = 8

        let stack = UIStackView(arrangedSubviews: [icon, titleLabel, errorMessageLabel, row])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        errorBackdrop.contentView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: errorBackdrop.contentView.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: errorBackdrop.contentView.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: errorBackdrop.contentView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: errorBackdrop.contentView.trailingAnchor, constant: -20),

            errorBackdrop.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorBackdrop.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorBackdrop.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            errorBackdrop.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            errorBackdrop.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])
    }

    private func configureFloatingMenuButton() {
        menuContainer.translatesAutoresizingMaskIntoConstraints = false
        menuContainer.layer.shadowColor = UIColor.black.cgColor
        menuContainer.layer.shadowOpacity = 0.22
        menuContainer.layer.shadowRadius = 10
        menuContainer.layer.shadowOffset = CGSize(width: 0, height: 3)
        view.addSubview(menuContainer)

        let glass = UIGlassEffect(style: .regular)
        let backgroundView = UIVisualEffectView(effect: glass)
        backgroundView.translatesAutoresizingMaskIntoConstraints = false
        backgroundView.isUserInteractionEnabled = false
        backgroundView.layer.cornerRadius = 22
        backgroundView.clipsToBounds = true
        menuContainer.addSubview(backgroundView)

        var cfg = UIButton.Configuration.plain()
        cfg.image = UIImage(
            systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        )
        cfg.baseForegroundColor = .label
        menuButton.configuration = cfg
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.menu = makeFloatingMenu()
        menuButton.accessibilityLabel = String(localized: "Preview options")
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        menuContainer.addSubview(menuButton)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            menuContainer.widthAnchor.constraint(equalToConstant: 44),
            menuContainer.heightAnchor.constraint(equalToConstant: 44),
            menuContainer.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -18),
            menuContainer.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -18),

            backgroundView.topAnchor.constraint(equalTo: menuContainer.topAnchor),
            backgroundView.leadingAnchor.constraint(equalTo: menuContainer.leadingAnchor),
            backgroundView.trailingAnchor.constraint(equalTo: menuContainer.trailingAnchor),
            backgroundView.bottomAnchor.constraint(equalTo: menuContainer.bottomAnchor),

            menuButton.topAnchor.constraint(equalTo: menuContainer.topAnchor),
            menuButton.leadingAnchor.constraint(equalTo: menuContainer.leadingAnchor),
            menuButton.trailingAnchor.constraint(equalTo: menuContainer.trailingAnchor),
            menuButton.bottomAnchor.constraint(equalTo: menuContainer.bottomAnchor),
        ])
    }

    private func makeFloatingMenu() -> UIMenu {
        let exitAction = UIAction(
            title: String(localized: "Exit Fullscreen"),
            image: UIImage(systemName: "arrow.down.right.and.arrow.up.left")
        ) { [weak self] _ in
            self?.exitFullscreen()
        }

        var pageActions: [UIAction] = [
            UIAction(
                title: session.isLoading ? String(localized: "Stop") : String(localized: "Reload"),
                image: UIImage(systemName: session.isLoading ? "xmark" : "arrow.clockwise")
            ) { [weak self] _ in
                guard let self else { return }
                if self.session.isLoading {
                    self.session.stopLoading()
                } else {
                    self.session.reload()
                }
            },
            UIAction(
                title: session.isDesktopMode
                    ? String(localized: "Request Mobile Website")
                    : String(localized: "Request Desktop Website"),
                image: UIImage(systemName: session.isDesktopMode ? "iphone" : "desktopcomputer")
            ) { [weak self] _ in
                self?.session.toggleDesktopMode()
            },
        ]

        if let exportURL = session.exportURL {
            pageActions.append(
                UIAction(
                    title: String(localized: "Export"),
                    image: UIImage(systemName: "square.and.arrow.up")
                ) { [weak self] _ in
                    self?.presentShareSheet(for: exportURL)
                }
            )
        }

        var sections: [UIMenuElement] = [
            UIMenu(options: .displayInline, children: [exitAction]),
        ]

        if session.canGoBack || session.canGoForward {
            let backAction = UIAction(
                title: String(localized: "Back"),
                image: UIImage(systemName: "chevron.backward"),
                attributes: session.canGoBack ? [] : [.disabled]
            ) { [weak self] _ in
                self?.session.goBack()
            }
            let forwardAction = UIAction(
                title: String(localized: "Forward"),
                image: UIImage(systemName: "chevron.forward"),
                attributes: session.canGoForward ? [] : [.disabled]
            ) { [weak self] _ in
                self?.session.goForward()
            }
            sections.append(UIMenu(options: .displayInline, children: [backAction, forwardAction]))
        }

        sections.append(UIMenu(options: .displayInline, children: pageActions))
        return UIMenu(children: sections)
    }

    // MARK: - Reactive Observation

    private func startObservingSession() {
        guard isObserving else { return }
        withObservationTracking {
            _ = session.isLoading
            _ = session.canGoBack
            _ = session.canGoForward
            _ = session.isDesktopMode
            _ = session.loadError
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.applySessionState()
                self.startObservingSession()
            }
        }
    }

    private func applySessionState() {
        if let err = session.loadError {
            errorMessageLabel.text = err
            errorBackdrop.isHidden = false
        } else {
            errorBackdrop.isHidden = true
        }
        menuButton.menu = makeFloatingMenu()
    }

    // MARK: - Exit & Actions

    private func exitFullscreen() {
        isObserving = false
        dismiss(animated: true) { [weak self] in
            self?.finishExitIfNeeded()
        }
    }

    private func finishExitIfNeeded() {
        guard !hasNotifiedExit else { return }
        hasNotifiedExit = true
        isObserving = false
        session.webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        session.webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = true
        onExit()
    }

    @objc private func handleReloadTap() {
        session.reload()
    }

    @objc private func handleDismissErrorTap() {
        session.loadError = nil
    }

    private func presentShareSheet(for url: URL) {
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = menuButton
            popover.sourceRect = menuButton.bounds
        }
        present(activity, animated: true)
    }
}
