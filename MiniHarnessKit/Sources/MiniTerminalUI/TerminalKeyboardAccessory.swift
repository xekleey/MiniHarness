#if canImport(UIKit)
import UIKit

/// Latch state for mobile terminal modifier keys (`Ctrl`, `Alt`).
public enum ModifierLatchState: Sendable, Equatable {
    case off
    /// Armed for the next single keystroke, then automatically returns to `.off`.
    case oneShot
    /// Locked on until tapped again (triggered by double-tapping the modifier button).
    case locked

    public var isActive: Bool {
        self != .off
    }
}

/// Native iOS keyboard accessory bar providing essential terminal keys:
/// `Esc`, `Tab`, latchable `Ctrl` & `Alt`, arrow keys, `PgUp`/`PgDn`, common shell symbols,
/// clipboard copy/paste, and keyboard dismiss.
@MainActor
public final class TerminalKeyboardAccessoryView: UIInputView {
    public var onKey: ((TerminalKey, TerminalKeyModifiers) -> Void)?
    public var onCopy: (() -> Void)?
    public var onPaste: (() -> Void)?
    public var onDismissKeyboard: (() -> Void)?
    public var onModifiersChanged: ((TerminalKeyModifiers) -> Void)?

    public private(set) var ctrlState: ModifierLatchState = .off
    public private(set) var altState: ModifierLatchState = .off

    private let scrollView = UIScrollView()
    private let stackView = UIStackView()
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    private var ctrlButton: UIButton?
    private var altButton: UIButton?
    private var lastCtrlTapTime: TimeInterval = 0
    private var lastAltTapTime: TimeInterval = 0

    public var activeModifiers: TerminalKeyModifiers {
        var mods: TerminalKeyModifiers = []
        if ctrlState.isActive { mods.insert(.control) }
        if altState.isActive { mods.insert(.alt) }
        return mods
    }

    public init() {
        let frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        super.init(frame: frame, inputViewStyle: .keyboard)
        autoresizingMask = [.flexibleWidth]
        allowsSelfSizing = true
        setupViewHierarchy()
        buildButtons()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 44)
    }

    /// Consumes any one-shot latched modifiers after a keystroke is dispatched,
    /// leaving `.locked` modifiers active.
    public func consumeOneShotModifiers() -> TerminalKeyModifiers {
        let current = activeModifiers
        var changed = false
        if ctrlState == .oneShot {
            ctrlState = .off
            changed = true
        }
        if altState == .oneShot {
            altState = .off
            changed = true
        }
        if changed {
            updateModifierAppearance()
            onModifiersChanged?(activeModifiers)
        }
        return current
    }

    public func resetModifiers() {
        ctrlState = .off
        altState = .off
        updateModifierAppearance()
        onModifiersChanged?([])
    }

    // MARK: - Layout & Buttons

    private func setupViewHierarchy() {
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = 6
        stackView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stackView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.heightAnchor.constraint(equalToConstant: 44),

            stackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 8),
            stackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -8),
            stackView.topAnchor.constraint(equalTo: scrollView.frameLayoutGuide.topAnchor, constant: 5),
            stackView.bottomAnchor.constraint(equalTo: scrollView.frameLayoutGuide.bottomAnchor, constant: -5),
        ])
    }

    private func buildButtons() {
        addKeyButton(title: "ESC", key: .escape, minWidth: 42)
        addKeyButton(title: "TAB", key: .tab, minWidth: 42)

        let ctrl = makeToolbarButton(title: "CTRL", minWidth: 46)
        ctrl.addTarget(self, action: #selector(handleCtrlTap), for: .touchUpInside)
        stackView.addArrangedSubview(ctrl)
        self.ctrlButton = ctrl

        let alt = makeToolbarButton(title: "ALT", minWidth: 42)
        alt.addTarget(self, action: #selector(handleAltTap), for: .touchUpInside)
        stackView.addArrangedSubview(alt)
        self.altButton = alt

        addKeyButton(title: "←", key: .left, minWidth: 34)
        addKeyButton(title: "↓", key: .down, minWidth: 34)
        addKeyButton(title: "↑", key: .up, minWidth: 34)
        addKeyButton(title: "→", key: .right, minWidth: 34)

        for symbol in ["|", "/", "-", "~", "_", "\\", "`"] {
            addKeyButton(title: symbol, key: .character(symbol), minWidth: 32)
        }

        addKeyButton(title: "HOME", key: .home, minWidth: 48)
        addKeyButton(title: "END", key: .end, minWidth: 42)
        addKeyButton(title: "PGUP", key: .pageUp, minWidth: 48)
        addKeyButton(title: "PGDN", key: .pageDown, minWidth: 48)

        let copyBtn = makeToolbarButton(title: "COPY", minWidth: 48)
        copyBtn.addTarget(self, action: #selector(handleCopyTap), for: .touchUpInside)
        stackView.addArrangedSubview(copyBtn)

        let pasteBtn = makeToolbarButton(title: "PASTE", minWidth: 52)
        pasteBtn.addTarget(self, action: #selector(handlePasteTap), for: .touchUpInside)
        stackView.addArrangedSubview(pasteBtn)

        let hideBtn = makeToolbarButton(title: "⌄", minWidth: 36)
        hideBtn.accessibilityLabel = "Dismiss Keyboard"
        hideBtn.addTarget(self, action: #selector(handleDismissTap), for: .touchUpInside)
        stackView.addArrangedSubview(hideBtn)

        updateModifierAppearance()
    }

    private func addKeyButton(title: String, key: TerminalKey, minWidth: CGFloat) {
        let button = makeToolbarButton(title: title, minWidth: minWidth)
        button.addAction(
            UIAction { [weak self] _ in
                guard let self else { return }
                self.haptic.impactOccurred()
                let mods = self.consumeOneShotModifiers()
                self.onKey?(key, mods)
            },
            for: .touchUpInside
        )
        stackView.addArrangedSubview(button)
    }

    private func makeToolbarButton(title: String, minWidth: CGFloat) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        config.baseBackgroundColor = .secondarySystemFill
        config.baseForegroundColor = .label
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
            return outgoing
        }

        let button = UIButton(configuration: config)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth).isActive = true
        button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return button
    }

    private func updateModifierAppearance() {
        applyLatchStyle(to: ctrlButton, title: "CTRL", state: ctrlState)
        applyLatchStyle(to: altButton, title: "ALT", state: altState)
    }

    private func applyLatchStyle(to button: UIButton?, title: String, state: ModifierLatchState) {
        guard let button, var config = button.configuration else { return }
        switch state {
        case .off:
            config.title = title
            config.baseBackgroundColor = .secondarySystemFill
            config.baseForegroundColor = .label
        case .oneShot:
            config.title = title
            config.baseBackgroundColor = .systemBlue
            config.baseForegroundColor = .white
        case .locked:
            config.title = "\(title)•"
            config.baseBackgroundColor = .systemIndigo
            config.baseForegroundColor = .white
        }
        button.configuration = config
    }

    // MARK: - Actions

    @objc private func handleCtrlTap() {
        haptic.impactOccurred()
        let now = ProcessInfo.processInfo.systemUptime
        let isDoubleTap = (now - lastCtrlTapTime) < 0.32
        lastCtrlTapTime = now

        switch ctrlState {
        case .off:
            ctrlState = .oneShot
        case .oneShot:
            ctrlState = isDoubleTap ? .locked : .off
        case .locked:
            ctrlState = .off
        }
        updateModifierAppearance()
        onModifiersChanged?(activeModifiers)
    }

    @objc private func handleAltTap() {
        haptic.impactOccurred()
        let now = ProcessInfo.processInfo.systemUptime
        let isDoubleTap = (now - lastAltTapTime) < 0.32
        lastAltTapTime = now

        switch altState {
        case .off:
            altState = .oneShot
        case .oneShot:
            altState = isDoubleTap ? .locked : .off
        case .locked:
            altState = .off
        }
        updateModifierAppearance()
        onModifiersChanged?(activeModifiers)
    }

    @objc private func handleCopyTap() {
        haptic.impactOccurred()
        onCopy?()
    }

    @objc private func handlePasteTap() {
        haptic.impactOccurred()
        onPaste?()
    }

    @objc private func handleDismissTap() {
        haptic.impactOccurred()
        onDismissKeyboard?()
    }
}
#endif
