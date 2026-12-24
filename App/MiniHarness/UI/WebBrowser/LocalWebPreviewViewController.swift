import Observation
import UIKit
import WebKit

/// Native `UINavigationController` sheet controller for local HTML / SVG previews.
///
/// Uses only system navigation bar chrome (zero custom top bar, zero bottom `UIToolbar`),
/// and hands off the exact same `WKWebView` to `ImmersiveWebPreviewViewController` with zero reload.
@MainActor
final class LocalWebPreviewViewController: UIViewController {
    private let target: LocalWebPreviewTarget
    private let session: LocalWebPreviewSession

    private let progressView = UIProgressView(progressViewStyle: .bar)
    private let noticeStack = UIStackView()
    private let noticeContainer = UIView()
    private let noticeLabel = UILabel()
    private let noticeActionButton = UIButton(type: .system)
    private let noticeDismissButton = UIButton(type: .system)
    private let webViewContainer = UIView()

    private let errorBackdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let errorMessageLabel = UILabel()
    private let errorGoBackButton = UIButton(type: .system)
    private let errorReloadButton = UIButton(type: .system)
    private let errorDismissButton = UIButton(type: .system)

    private var moreBarItem: UIBarButtonItem!
    private var fullscreenBarItem: UIBarButtonItem!
    private var isObserving = true

    init(
        target: LocalWebPreviewTarget,
        session: LocalWebPreviewSession = LocalWebPreviewSession()
    ) {
        self.target = target
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        configureNavigationItem()
        configureChrome()
        installLayoutConstraints()
        attachWebView()

        applySessionState()
        startObservingSession()

        Task { [weak self] in
            guard let self else { return }
            await self.session.open(self.target)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        let sheetDismissing = isBeingDismissed || (navigationController?.isBeingDismissed ?? false)
        if sheetDismissing {
            isObserving = false
            session.teardown()
        }
    }

    // MARK: - Navigation Item

    private func configureNavigationItem() {
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.title = target.displayTitle

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(handleCloseTap)
        )

        fullscreenBarItem = UIBarButtonItem(
            image: UIImage(systemName: "arrow.up.left.and.arrow.down.right"),
            style: .plain,
            target: self,
            action: #selector(handleEnterFullscreenTap)
        )
        fullscreenBarItem.accessibilityLabel = String(localized: "Immersive Fullscreen")

        moreBarItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: makeMoreMenu()
        )
        moreBarItem.accessibilityLabel = String(localized: "Preview options")

        navigationItem.rightBarButtonItems = [moreBarItem, fullscreenBarItem]
    }

    private func makeMoreMenu() -> UIMenu {
        var primaryActions: [UIAction] = [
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
            primaryActions.append(
                UIAction(
                    title: String(localized: "Export"),
                    image: UIImage(systemName: "square.and.arrow.up")
                ) { [weak self] _ in
                    self?.presentShareSheet(for: exportURL)
                }
            )
        }

        var sections: [UIMenuElement] = []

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

        sections.append(UIMenu(options: .displayInline, children: primaryActions))
        return UIMenu(children: sections)
    }

    // MARK: - View Hierarchy

    private func configureChrome() {
        webViewContainer.backgroundColor = .systemBackground
        webViewContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webViewContainer)

        progressView.trackTintColor = .clear
        progressView.progressTintColor = .tintColor
        progressView.isHidden = true
        progressView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progressView)

        noticeStack.axis = .vertical
        noticeStack.spacing = 0
        noticeStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(noticeStack)

        noticeContainer.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.12)
        noticeContainer.isHidden = true
        noticeContainer.translatesAutoresizingMaskIntoConstraints = false
        noticeStack.addArrangedSubview(noticeContainer)

        let noticeIcon = UIImageView(image: UIImage(systemName: "info.circle.fill"))
        noticeIcon.tintColor = .systemOrange
        noticeIcon.contentMode = .scaleAspectFit
        noticeIcon.translatesAutoresizingMaskIntoConstraints = false
        noticeContainer.addSubview(noticeIcon)

        noticeLabel.font = UIFont.systemFont(ofSize: 12.5)
        noticeLabel.textColor = .label
        noticeLabel.numberOfLines = 2
        noticeLabel.translatesAutoresizingMaskIntoConstraints = false
        noticeContainer.addSubview(noticeLabel)

        var actionCfg = UIButton.Configuration.borderedProminent()
        actionCfg.cornerStyle = .capsule
        actionCfg.buttonSize = .mini
        noticeActionButton.configuration = actionCfg
        noticeActionButton.addTarget(self, action: #selector(handleNoticeActionTap), for: .touchUpInside)
        noticeActionButton.translatesAutoresizingMaskIntoConstraints = false
        noticeContainer.addSubview(noticeActionButton)

        var dismissCfg = UIButton.Configuration.plain()
        dismissCfg.image = UIImage(
            systemName: "xmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        )
        dismissCfg.baseForegroundColor = .secondaryLabel
        dismissCfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
        noticeDismissButton.configuration = dismissCfg
        noticeDismissButton.addTarget(self, action: #selector(handleDismissNoticeTap), for: .touchUpInside)
        noticeDismissButton.translatesAutoresizingMaskIntoConstraints = false
        noticeContainer.addSubview(noticeDismissButton)

        NSLayoutConstraint.activate([
            noticeIcon.leadingAnchor.constraint(equalTo: noticeContainer.leadingAnchor, constant: 12),
            noticeIcon.centerYAnchor.constraint(equalTo: noticeContainer.centerYAnchor),
            noticeIcon.widthAnchor.constraint(equalToConstant: 16),
            noticeIcon.heightAnchor.constraint(equalToConstant: 16),

            noticeLabel.leadingAnchor.constraint(equalTo: noticeIcon.trailingAnchor, constant: 8),
            noticeLabel.topAnchor.constraint(equalTo: noticeContainer.topAnchor, constant: 8),
            noticeLabel.bottomAnchor.constraint(equalTo: noticeContainer.bottomAnchor, constant: -8),

            noticeActionButton.leadingAnchor.constraint(greaterThanOrEqualTo: noticeLabel.trailingAnchor, constant: 8),
            noticeActionButton.centerYAnchor.constraint(equalTo: noticeContainer.centerYAnchor),

            noticeDismissButton.leadingAnchor.constraint(equalTo: noticeActionButton.trailingAnchor, constant: 4),
            noticeDismissButton.trailingAnchor.constraint(equalTo: noticeContainer.trailingAnchor, constant: -8),
            noticeDismissButton.centerYAnchor.constraint(equalTo: noticeContainer.centerYAnchor),
        ])

        errorBackdrop.layer.cornerRadius = 18
        errorBackdrop.layer.cornerCurve = .continuous
        errorBackdrop.clipsToBounds = true
        errorBackdrop.isHidden = true
        errorBackdrop.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorBackdrop)

        let errIcon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle"))
        errIcon.tintColor = .systemOrange
        errIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 28, weight: .medium)

        let errTitle = UILabel()
        errTitle.text = String(localized: "Page Failed to Load")
        errTitle.font = UIFont.preferredFont(forTextStyle: .headline)
        errTitle.textColor = .label
        errTitle.textAlignment = .center

        errorMessageLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
        errorMessageLabel.textColor = .secondaryLabel
        errorMessageLabel.textAlignment = .center
        errorMessageLabel.numberOfLines = 4

        var backCfg = UIButton.Configuration.bordered()
        backCfg.title = String(localized: "Go Back")
        backCfg.buttonSize = .small
        errorGoBackButton.configuration = backCfg
        errorGoBackButton.addTarget(self, action: #selector(handleBackTap), for: .touchUpInside)

        var reloadCfg = UIButton.Configuration.filled()
        reloadCfg.title = String(localized: "Reload")
        reloadCfg.buttonSize = .small
        errorReloadButton.configuration = reloadCfg
        errorReloadButton.addTarget(self, action: #selector(handleReloadTap), for: .touchUpInside)

        var errDismissCfg = UIButton.Configuration.plain()
        errDismissCfg.title = String(localized: "Dismiss")
        errDismissCfg.buttonSize = .small
        errorDismissButton.configuration = errDismissCfg
        errorDismissButton.addTarget(self, action: #selector(handleDismissErrorTap), for: .touchUpInside)

        let buttonRow = UIStackView(arrangedSubviews: [errorGoBackButton, errorReloadButton, errorDismissButton])
        buttonRow.axis = .horizontal
        buttonRow.spacing = 8
        buttonRow.alignment = .center

        let cardStack = UIStackView(arrangedSubviews: [errIcon, errTitle, errorMessageLabel, buttonRow])
        cardStack.axis = .vertical
        cardStack.alignment = .center
        cardStack.spacing = 10
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        errorBackdrop.contentView.addSubview(cardStack)

        NSLayoutConstraint.activate([
            cardStack.topAnchor.constraint(equalTo: errorBackdrop.contentView.topAnchor, constant: 20),
            cardStack.bottomAnchor.constraint(equalTo: errorBackdrop.contentView.bottomAnchor, constant: -20),
            cardStack.leadingAnchor.constraint(equalTo: errorBackdrop.contentView.leadingAnchor, constant: 20),
            cardStack.trailingAnchor.constraint(equalTo: errorBackdrop.contentView.trailingAnchor, constant: -20),
        ])
    }

    private func installLayoutConstraints() {
        let safe = view.safeAreaLayoutGuide

        NSLayoutConstraint.activate([
            progressView.topAnchor.constraint(equalTo: safe.topAnchor),
            progressView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progressView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progressView.heightAnchor.constraint(equalToConstant: 2),

            noticeStack.topAnchor.constraint(equalTo: progressView.bottomAnchor),
            noticeStack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            noticeStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            webViewContainer.topAnchor.constraint(equalTo: noticeStack.bottomAnchor),
            webViewContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webViewContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webViewContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            errorBackdrop.centerXAnchor.constraint(equalTo: webViewContainer.centerXAnchor),
            errorBackdrop.centerYAnchor.constraint(equalTo: webViewContainer.centerYAnchor),
            errorBackdrop.leadingAnchor.constraint(greaterThanOrEqualTo: webViewContainer.leadingAnchor, constant: 24),
            errorBackdrop.trailingAnchor.constraint(lessThanOrEqualTo: webViewContainer.trailingAnchor, constant: -24),
            errorBackdrop.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
        ])
    }

    private func attachWebView() {
        let webView = session.webView
        session.presenter = self
        if webView.superview !== webViewContainer {
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = false
            webView.scrollView.contentInsetAdjustmentBehavior = .automatic
            webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = true
            webViewContainer.addSubview(webView)
            NSLayoutConstraint.activate([
                webView.topAnchor.constraint(equalTo: webViewContainer.topAnchor),
                webView.leadingAnchor.constraint(equalTo: webViewContainer.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: webViewContainer.trailingAnchor),
                webView.bottomAnchor.constraint(equalTo: webViewContainer.bottomAnchor),
            ])
        }
    }

    // MARK: - Reactive Observation

    private func startObservingSession() {
        guard isObserving else { return }
        withObservationTracking {
            _ = session.pageTitle
            _ = session.isLoading
            _ = session.estimatedProgress
            _ = session.canGoBack
            _ = session.canGoForward
            _ = session.isDesktopMode
            _ = session.loadError
            _ = session.notice
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.applySessionState()
                self.startObservingSession()
            }
        }
    }

    private func applySessionState() {
        navigationItem.title = session.displayTitle

        let showProgress = session.isLoading && session.estimatedProgress < 1.0
        progressView.isHidden = !showProgress
        if showProgress {
            progressView.setProgress(Float(max(0.05, session.estimatedProgress)), animated: true)
        } else {
            progressView.setProgress(0, animated: false)
        }

        if let notice = session.notice {
            noticeLabel.text = notice.message
            if let actionTitle = notice.actionTitle, notice.actionURL != nil {
                var cfg = noticeActionButton.configuration ?? UIButton.Configuration.borderedProminent()
                cfg.title = actionTitle
                noticeActionButton.configuration = cfg
                noticeActionButton.isHidden = false
            } else {
                noticeActionButton.isHidden = true
            }
            noticeContainer.isHidden = false
        } else {
            noticeContainer.isHidden = true
        }

        if let err = session.loadError {
            errorMessageLabel.text = err
            errorGoBackButton.isHidden = !session.canGoBack
            errorBackdrop.isHidden = false
        } else {
            errorBackdrop.isHidden = true
        }

        moreBarItem.menu = makeMoreMenu()
    }

    // MARK: - Actions

    @objc private func handleCloseTap() {
        isObserving = false
        session.teardown()
        dismiss(animated: true)
    }

    @objc private func handleEnterFullscreenTap() {
        WebPresentationRouter.presentImmersivePreview(
            session: session,
            onExit: { [weak self] in
                self?.attachWebView()
            },
            from: self
        )
    }

    @objc private func handleReloadTap() {
        session.reload()
    }

    @objc private func handleBackTap() {
        session.goBack()
    }

    @objc private func handleNoticeActionTap() {
        guard let url = session.notice?.actionURL else { return }
        session.notice = nil
        UIApplication.shared.open(url)
    }

    @objc private func handleDismissNoticeTap() {
        session.notice = nil
    }

    @objc private func handleDismissErrorTap() {
        session.loadError = nil
    }

    private func presentShareSheet(for url: URL) {
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.barButtonItem = moreBarItem
        }
        present(activity, animated: true)
    }
}
