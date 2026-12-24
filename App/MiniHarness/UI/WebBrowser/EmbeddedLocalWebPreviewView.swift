import Observation
import SwiftUI
import UIKit
import WebKit

/// Chromeless embedded UIKit `WKWebView` host used inside `ResourcePreviewSheet`'s Preview mode.
///
/// Zero bottom toolbar and zero custom header bar; controls live cleanly in the parent SwiftUI
/// `NavigationStack` toolbar, and `reattachToken` re-adopts the same `WKWebView` after exiting
/// `ImmersiveWebPreviewViewController` with zero reload.
struct EmbeddedLocalWebPreviewView: UIViewControllerRepresentable {
    let session: LocalWebPreviewSession
    let reattachToken: Int

    func makeUIViewController(context: Context) -> EmbeddedLocalWebPreviewController {
        EmbeddedLocalWebPreviewController(session: session)
    }

    func updateUIViewController(_ uiViewController: EmbeddedLocalWebPreviewController, context: Context) {
        uiViewController.ensureWebViewAttached(forToken: reattachToken)
    }
}

@MainActor
final class EmbeddedLocalWebPreviewController: UIViewController {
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

    private var lastReattachToken: Int = -1
    private var isObserving = true

    init(session: LocalWebPreviewSession) {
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

        configureChrome()
        installConstraints()
        attachWebView()

        applySessionState()
        startObservingSession()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil {
            isObserving = false
        }
    }

    func ensureWebViewAttached(forToken token: Int) {
        guard isViewLoaded else { return }
        if token != lastReattachToken || session.webView.superview !== webViewContainer {
            lastReattachToken = token
            attachWebView()
        }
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
        noticeStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(noticeStack)

        noticeContainer.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.12)
        noticeContainer.isHidden = true
        noticeContainer.translatesAutoresizingMaskIntoConstraints = false
        noticeStack.addArrangedSubview(noticeContainer)

        let noticeIcon = UIImageView(image: UIImage(systemName: "info.circle.fill"))
        noticeIcon.tintColor = .systemOrange
        noticeIcon.translatesAutoresizingMaskIntoConstraints = false
        noticeContainer.addSubview(noticeIcon)

        noticeLabel.font = UIFont.systemFont(ofSize: 12)
        noticeLabel.textColor = .label
        noticeLabel.numberOfLines = 2
        noticeLabel.translatesAutoresizingMaskIntoConstraints = false
        noticeContainer.addSubview(noticeLabel)

        var actionCfg = UIButton.Configuration.borderedProminent()
        actionCfg.cornerStyle = .capsule
        actionCfg.buttonSize = .mini
        noticeActionButton.configuration = actionCfg
        noticeActionButton.addTarget(self, action: #selector(handleNoticeAction), for: .touchUpInside)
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
        noticeDismissButton.addTarget(self, action: #selector(handleDismissNotice), for: .touchUpInside)
        noticeDismissButton.translatesAutoresizingMaskIntoConstraints = false
        noticeContainer.addSubview(noticeDismissButton)

        NSLayoutConstraint.activate([
            noticeIcon.leadingAnchor.constraint(equalTo: noticeContainer.leadingAnchor, constant: 12),
            noticeIcon.centerYAnchor.constraint(equalTo: noticeContainer.centerYAnchor),
            noticeIcon.widthAnchor.constraint(equalToConstant: 15),
            noticeIcon.heightAnchor.constraint(equalToConstant: 15),

            noticeLabel.leadingAnchor.constraint(equalTo: noticeIcon.trailingAnchor, constant: 8),
            noticeLabel.topAnchor.constraint(equalTo: noticeContainer.topAnchor, constant: 8),
            noticeLabel.bottomAnchor.constraint(equalTo: noticeContainer.bottomAnchor, constant: -8),

            noticeActionButton.leadingAnchor.constraint(greaterThanOrEqualTo: noticeLabel.trailingAnchor, constant: 8),
            noticeActionButton.centerYAnchor.constraint(equalTo: noticeContainer.centerYAnchor),

            noticeDismissButton.leadingAnchor.constraint(equalTo: noticeActionButton.trailingAnchor, constant: 4),
            noticeDismissButton.trailingAnchor.constraint(equalTo: noticeContainer.trailingAnchor, constant: -8),
            noticeDismissButton.centerYAnchor.constraint(equalTo: noticeContainer.centerYAnchor),
        ])

        errorBackdrop.layer.cornerRadius = 16
        errorBackdrop.layer.cornerCurve = .continuous
        errorBackdrop.clipsToBounds = true
        errorBackdrop.isHidden = true
        errorBackdrop.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorBackdrop)

        let errIcon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle"))
        errIcon.tintColor = .systemOrange
        errIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 26, weight: .medium)

        let errTitle = UILabel()
        errTitle.text = String(localized: "Page Failed to Load")
        errTitle.font = UIFont.preferredFont(forTextStyle: .headline)
        errTitle.textAlignment = .center

        errorMessageLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
        errorMessageLabel.textColor = .secondaryLabel
        errorMessageLabel.textAlignment = .center
        errorMessageLabel.numberOfLines = 4

        var backCfg = UIButton.Configuration.bordered()
        backCfg.title = String(localized: "Go Back")
        backCfg.buttonSize = .small
        errorGoBackButton.configuration = backCfg
        errorGoBackButton.addTarget(self, action: #selector(handleBack), for: .touchUpInside)

        var reloadCfg = UIButton.Configuration.filled()
        reloadCfg.title = String(localized: "Reload")
        reloadCfg.buttonSize = .small
        errorReloadButton.configuration = reloadCfg
        errorReloadButton.addTarget(self, action: #selector(handleReload), for: .touchUpInside)

        var errDismissCfg = UIButton.Configuration.plain()
        errDismissCfg.title = String(localized: "Dismiss")
        errDismissCfg.buttonSize = .small
        errorDismissButton.configuration = errDismissCfg
        errorDismissButton.addTarget(self, action: #selector(handleDismissError), for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [errorGoBackButton, errorReloadButton, errorDismissButton])
        row.axis = .horizontal
        row.spacing = 8

        let stack = UIStackView(arrangedSubviews: [errIcon, errTitle, errorMessageLabel, row])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        errorBackdrop.contentView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: errorBackdrop.contentView.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: errorBackdrop.contentView.bottomAnchor, constant: -18),
            stack.leadingAnchor.constraint(equalTo: errorBackdrop.contentView.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: errorBackdrop.contentView.trailingAnchor, constant: -18),
        ])
    }

    private func installConstraints() {
        NSLayoutConstraint.activate([
            progressView.topAnchor.constraint(equalTo: view.topAnchor),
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
            errorBackdrop.leadingAnchor.constraint(greaterThanOrEqualTo: webViewContainer.leadingAnchor, constant: 20),
            errorBackdrop.trailingAnchor.constraint(lessThanOrEqualTo: webViewContainer.trailingAnchor, constant: -20),
            errorBackdrop.widthAnchor.constraint(lessThanOrEqualToConstant: 340),
        ])
    }

    private func startObservingSession() {
        guard isObserving else { return }
        withObservationTracking {
            _ = session.isLoading
            _ = session.estimatedProgress
            _ = session.canGoBack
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
        let showProgress = session.isLoading && session.estimatedProgress < 1.0
        progressView.isHidden = !showProgress
        if showProgress {
            progressView.setProgress(Float(max(0.05, session.estimatedProgress)), animated: true)
        } else {
            progressView.setProgress(0, animated: false)
        }

        if let notice = session.notice {
            noticeLabel.text = notice.message
            if let title = notice.actionTitle, notice.actionURL != nil {
                var cfg = noticeActionButton.configuration ?? UIButton.Configuration.borderedProminent()
                cfg.title = title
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
    }

    @objc private func handleBack() { session.goBack() }
    @objc private func handleReload() { session.reload() }
    @objc private func handleNoticeAction() {
        guard let url = session.notice?.actionURL else { return }
        session.notice = nil
        UIApplication.shared.open(url)
    }
    @objc private func handleDismissNotice() { session.notice = nil }
    @objc private func handleDismissError() { session.loadError = nil }
}
