import MiniAgentCore
import MiniRuntimeSPI
import UIKit

// MARK: - Subtle Apple-Intelligence-Style Shimmering Label

private final class AppleShimmerLabel: UILabel {
    private let shimmerLayer = CAGradientLayer()
    private var isShimmerActive: Bool = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureShimmer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureShimmer()
    }

    private func configureShimmer() {
        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmerLayer.colors = [
            UIColor.white.withAlphaComponent(0.45).cgColor,
            UIColor.white.withAlphaComponent(1.0).cgColor,
            UIColor.white.withAlphaComponent(0.45).cgColor,
        ]
        shimmerLayer.locations = [0.0, 0.5, 1.0]
    }

    func setShimmering(_ active: Bool) {
        guard isShimmerActive != active else { return }
        isShimmerActive = active
        if active {
            layer.mask = shimmerLayer
            updateShimmerFrame()
            startAnimationIfNeeded()
        } else {
            shimmerLayer.removeAllAnimations()
            layer.mask = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if isShimmerActive {
            updateShimmerFrame()
        }
    }

    private func updateShimmerFrame() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shimmerLayer.frame = CGRect(
            x: -bounds.width,
            y: 0,
            width: bounds.width * 3,
            height: bounds.height
        )
        CATransaction.commit()
    }

    private func startAnimationIfNeeded() {
        guard shimmerLayer.animation(forKey: "appleShimmer") == nil else { return }
        let anim = CABasicAnimation(keyPath: "locations")
        anim.fromValue = [-0.6, -0.3, 0.0]
        anim.toValue = [1.0, 1.3, 1.6]
        anim.duration = 1.65
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.repeatCount = .infinity
        shimmerLayer.add(anim, forKey: "appleShimmer")
    }
}

// MARK: - Async Background Thumbnail Cache for Pure UIKit Attachment Strips

@MainActor
private final class TranscriptThumbnailCache {
    static let shared = TranscriptThumbnailCache()

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        return cache
    }()

    func cachedImage(for url: URL) -> UIImage? {
        cache.object(forKey: url.path as NSString)
    }

    func loadThumbnail(for url: URL, maxDimension: CGFloat, displayScale: CGFloat) async -> UIImage? {
        let key = url.path as NSString
        if let existing = cache.object(forKey: key) {
            return existing
        }
        let scale = max(1.0, displayScale)
        let decoded = await ComposerAttachmentStager.loadThumbnail(
            from: url,
            maxPixelDimension: maxDimension * scale
        )
        if let decoded {
            cache.setObject(decoded, forKey: key)
        }
        return decoded
    }
}

// MARK: - Pure UIKit Horizontal Resource Attachment Strip

private final class ChatResourceStripUIView: UIView {
    private let scrollView = UIScrollView()
    private let stackView = UIStackView()
    private var loadTasks: [Task<Void, Never>] = []
    private var resolvedItems: [ResolvedHarnessResource] = []
    private var onOpenResource: ((ResolvedHarnessResource) -> Void)?
    private var alignTrailing: Bool = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        addSubview(scrollView)

        stackView.axis = .horizontal
        stackView.spacing = 8
        stackView.alignment = .center
        scrollView.addSubview(stackView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func reset() {
        for task in loadTasks { task.cancel() }
        loadTasks.removeAll()
        resolvedItems.removeAll()
        onOpenResource = nil
        for view in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    func configure(
        paths: [String],
        resolver: ResourceURLResolver,
        sessionID: SessionID,
        workingDirectory: String,
        alignTrailing: Bool,
        onOpenResource: @escaping (ResolvedHarnessResource) -> Void
    ) {
        reset()
        self.alignTrailing = alignTrailing
        self.onOpenResource = onOpenResource

        let ctx = RuntimeSessionContext(sessionID: sessionID, workingDirectory: workingDirectory)
        let resources: [ResolvedHarnessResource] = paths.map { path in
            if let local = try? resolver.resolve(path: path, in: ctx) {
                return local
            }
            return ResolvedHarnessResource.remote(guestPath: path)
        }
        self.resolvedItems = resources

        for (index, res) in resources.enumerated() {
            let chip = makeChipButton(for: res, index: index)
            stackView.addArrangedSubview(chip)
        }
        setNeedsLayout()
    }

    private func makeChipButton(for resource: ResolvedHarnessResource, index: Int) -> UIView {
        let container = UIButton(type: .custom)
        container.tag = index
        container.backgroundColor = ChatTranscriptTheme.cardFill
        container.layer.cornerRadius = 13
        container.layer.cornerCurve = .continuous
        container.layer.borderWidth = 0.5
        container.layer.borderColor = ChatTranscriptTheme.cardBorder.cgColor
        container.clipsToBounds = true
        container.addTarget(self, action: #selector(handleChipTap(_:)), for: .touchUpInside)

        if case .image = resource.kind, resource.exists {
            let imageView = UIImageView()
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.frame = CGRect(x: 0, y: 0, width: 64, height: 64)
            imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(imageView)

            if let cached = TranscriptThumbnailCache.shared.cachedImage(for: resource.hostURL) {
                imageView.image = cached
            } else {
                let url = resource.hostURL
                let scale = traitCollection.displayScale > 0
                    ? traitCollection.displayScale
                    : (window?.windowScene?.screen.scale ?? 2.0)
                let task = Task { @MainActor [weak imageView] in
                    let img = await TranscriptThumbnailCache.shared.loadThumbnail(
                        for: url,
                        maxDimension: 64,
                        displayScale: scale
                    )
                    if !Task.isCancelled {
                        imageView?.image = img
                    }
                }
                loadTasks.append(task)
            }
            container.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                container.widthAnchor.constraint(equalToConstant: 64),
                container.heightAnchor.constraint(equalToConstant: 64),
            ])
        } else {
            let icon = UIImageView(image: UIImage(systemName: resource.kind.systemImageName))
            icon.tintColor = ChatTranscriptTheme.secondaryText
            icon.contentMode = .scaleAspectFit
            icon.translatesAutoresizingMaskIntoConstraints = false

            let label = UILabel()
            label.text = resource.fileName
            label.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .medium)
            label.textColor = ChatTranscriptTheme.primaryText
            label.lineBreakMode = .byTruncatingMiddle
            label.translatesAutoresizingMaskIntoConstraints = false

            container.addSubview(icon)
            container.addSubview(label)
            container.translatesAutoresizingMaskIntoConstraints = false

            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 11),
                icon.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
                label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -11),
                label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                label.widthAnchor.constraint(lessThanOrEqualToConstant: 160),
                container.heightAnchor.constraint(equalToConstant: 42),
            ])
        }
        return container
    }

    @objc private func handleChipTap(_ sender: UIButton) {
        guard sender.tag >= 0 && sender.tag < resolvedItems.count else { return }
        onOpenResource?(resolvedItems[sender.tag])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        let fitted = stackView.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let contentW = max(fitted.width, 0)
        let xOrigin: CGFloat = (alignTrailing && contentW < bounds.width)
            ? (bounds.width - contentW)
            : 0
        stackView.frame = CGRect(
            x: xOrigin,
            y: max(0, (bounds.height - fitted.height) / 2),
            width: contentW,
            height: fitted.height
        )
        scrollView.contentSize = CGSize(width: max(bounds.width, contentW), height: bounds.height)
        scrollView.isScrollEnabled = contentW > bounds.width + 1
    }
}

// MARK: - Compact Pure UIKit Branch Stepper (< 2 / 3 >)

final class ChatBranchStepperView: UIView {
    private let prevButton = UIButton(type: .system)
    private let countLabel = UILabel()
    private let nextButton = UIButton(type: .system)

    private var branchInfo: BranchSiblingInfo?
    private var onSwitchBranch: ((UUID) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = ChatTranscriptTheme.footerStepperFill
        layer.cornerRadius = ChatBlockMetrics.branchStepperHeight / 2
        layer.cornerCurve = .continuous

        let symConfig = UIImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        prevButton.setImage(UIImage(systemName: "chevron.left", withConfiguration: symConfig), for: .normal)
        prevButton.tintColor = ChatTranscriptTheme.footerIconTint
        prevButton.accessibilityLabel = String(localized: "Previous branch")
        prevButton.addTarget(self, action: #selector(handlePrev), for: .touchUpInside)
        addSubview(prevButton)

        countLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        countLabel.textColor = ChatTranscriptTheme.secondaryText
        countLabel.textAlignment = .center
        addSubview(countLabel)

        nextButton.setImage(UIImage(systemName: "chevron.right", withConfiguration: symConfig), for: .normal)
        nextButton.tintColor = ChatTranscriptTheme.footerIconTint
        nextButton.accessibilityLabel = String(localized: "Next branch")
        nextButton.addTarget(self, action: #selector(handleNext), for: .touchUpInside)
        addSubview(nextButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func reset() {
        branchInfo = nil
        onSwitchBranch = nil
    }

    func configure(
        branchInfo: BranchSiblingInfo,
        isInteractive: Bool,
        onSwitchBranch: @escaping (UUID) -> Void
    ) {
        self.branchInfo = branchInfo
        self.onSwitchBranch = onSwitchBranch

        countLabel.text = "\(branchInfo.displayIndex) / \(branchInfo.totalCount)"
        prevButton.isEnabled = isInteractive && branchInfo.hasPrevious
        nextButton.isEnabled = isInteractive && branchInfo.hasNext
        prevButton.alpha = prevButton.isEnabled ? 1.0 : 0.28
        nextButton.alpha = nextButton.isEnabled ? 1.0 : 0.28
        setNeedsLayout()
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let labelW = ceil(countLabel.sizeThatFits(CGSize(width: 90, height: 28)).width)
        return CGSize(width: 26 + labelW + 8 + 26, height: ChatBlockMetrics.branchStepperHeight)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height
        layer.cornerRadius = h / 2
        let btnW: CGFloat = 26
        let labelW = max(16, bounds.width - btnW * 2)
        prevButton.frame = CGRect(x: 0, y: 0, width: btnW, height: h)
        countLabel.frame = CGRect(x: btnW, y: 0, width: labelW, height: h)
        nextButton.frame = CGRect(x: btnW + labelW, y: 0, width: btnW, height: h)
    }

    @objc private func handlePrev() {
        guard let target = branchInfo?.previousSiblingID else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onSwitchBranch?(target)
    }

    @objc private func handleNext() {
        guard let target = branchInfo?.nextSiblingID else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onSwitchBranch?(target)
    }
}

// MARK: - 6. UserBubbleBlockCell (Apple Messages-Style System Blue Liquid Glass)

final class UserBubbleBlockCell: UICollectionViewCell, UIContextMenuInteractionDelegate {
    static let reuseID = "UserBubbleBlockCell"

    private let attachmentStrip = ChatResourceStripUIView()
    private let bubbleContainer = UIView()
    private let glassView: UIVisualEffectView
    private let textView = ChatSelectableTextView()
    private let branchStepper = ChatBranchStepperView()

    private var nodeID: UUID?
    private var rawText: String = ""
    private var attachments: [AttachmentDescriptor] = []
    private var hasAttachments: Bool = false
    private var hasBranchStepper: Bool = false
    private var isUnansweredLeaf: Bool = false
    private var isInteractive: Bool = true
    private var supportsBranching: Bool = true
    private var onEdit: ((UUID, String, [AttachmentDescriptor]) -> Void)?
    private var onRegenerate: ((UUID) -> Void)?
    private var onFork: ((UUID) -> Void)?

    override init(frame: CGRect) {
        let glass = UIGlassEffect(style: .regular)
        glass.tintColor = ChatTranscriptTheme.userBubbleTint
        let effectView = UIVisualEffectView(effect: glass)
        effectView.layer.cornerRadius = ChatTranscriptTheme.bubbleCornerRadius
        effectView.layer.cornerCurve = .continuous
        effectView.clipsToBounds = true
        self.glassView = effectView

        super.init(frame: frame)
        contentView.backgroundColor = .clear

        attachmentStrip.isHidden = true
        contentView.addSubview(attachmentStrip)

        bubbleContainer.backgroundColor = .clear
        contentView.addSubview(bubbleContainer)

        branchStepper.isHidden = true
        contentView.addSubview(branchStepper)

        textView.tintColor = .white
        textView.linkTextAttributes = [
            .foregroundColor: UIColor.white,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]

        bubbleContainer.addSubview(glassView)
        glassView.contentView.addSubview(textView)

        bubbleContainer.addInteraction(UIContextMenuInteraction(delegate: self))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        attachmentStrip.reset()
        attachmentStrip.isHidden = true
        branchStepper.reset()
        branchStepper.isHidden = true
        nodeID = nil
        attachments = []
        onEdit = nil
        onRegenerate = nil
        onFork = nil
    }

    func configure(
        nodeID: UUID,
        text: String,
        attachments: [AttachmentDescriptor],
        branchInfo: BranchSiblingInfo?,
        isUnansweredLeaf: Bool,
        isInteractive: Bool,
        supportsBranching: Bool = true,
        resolver: ResourceURLResolver,
        sessionID: SessionID,
        workingDirectory: String,
        onOpenResource: @escaping (ResolvedHarnessResource) -> Void,
        onEdit: @escaping (UUID, String, [AttachmentDescriptor]) -> Void,
        onRegenerate: @escaping (UUID) -> Void,
        onFork: @escaping (UUID) -> Void,
        onSwitchBranch: @escaping (UUID) -> Void
    ) {
        self.nodeID = nodeID
        self.rawText = text
        self.attachments = attachments
        self.hasAttachments = !attachments.isEmpty
        self.hasBranchStepper = supportsBranching && (branchInfo != nil)
        self.isUnansweredLeaf = isUnansweredLeaf
        self.isInteractive = isInteractive
        self.supportsBranching = supportsBranching
        self.onEdit = onEdit
        self.onRegenerate = onRegenerate
        self.onFork = onFork

        if hasAttachments {
            attachmentStrip.isHidden = false
            attachmentStrip.configure(
                paths: attachments.map(\.path),
                resolver: resolver,
                sessionID: sessionID,
                workingDirectory: workingDirectory,
                alignTrailing: true,
                onOpenResource: onOpenResource
            )
        } else {
            attachmentStrip.isHidden = true
        }

        bubbleContainer.isHidden = text.isEmpty
        if !text.isEmpty {
            textView.attributedText = ChatBlockHeightCalculator.userBubbleAttributedText(text)
        }

        if let branchInfo {
            branchStepper.isHidden = false
            branchStepper.configure(
                branchInfo: branchInfo,
                isInteractive: isInteractive,
                onSwitchBranch: onSwitchBranch
            )
        } else {
            branchStepper.isHidden = true
        }

        setNeedsLayout()
        layoutIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        var y: CGFloat = 0

        if hasAttachments {
            attachmentStrip.frame = CGRect(
                x: 0,
                y: y,
                width: bounds.width,
                height: ChatBlockMetrics.attachmentStripHeight
            )
            y += ChatBlockMetrics.attachmentStripHeight + ChatBlockMetrics.attachmentStripSpacing
        }

        let stepperReserve: CGFloat = hasBranchStepper
            ? (ChatBlockMetrics.branchStepperTopSpacing + ChatBlockMetrics.branchStepperHeight)
            : 0

        if !rawText.isEmpty {
            let maxBubbleW = max(80, bounds.width - ChatBlockMetrics.userBubbleMinLeading)
            let maxTextW = max(40, maxBubbleW - ChatBlockMetrics.userBubbleHPad * 2)
            let measured = CoreTextMeasure.size(
                for: ChatBlockHeightCalculator.userBubbleAttributedText(rawText),
                maxWidth: maxTextW
            )
            let bubbleW = min(maxBubbleW, ceil(measured.width) + ChatBlockMetrics.userBubbleHPad * 2 + 2)
            let bubbleH = max(24, bounds.height - y - stepperReserve)
            let bubbleFrame = CGRect(x: bounds.width - bubbleW, y: y, width: bubbleW, height: bubbleH)

            bubbleContainer.frame = bubbleFrame
            glassView.frame = bubbleContainer.bounds
            textView.frame = CGRect(
                x: ChatBlockMetrics.userBubbleHPad,
                y: ChatBlockMetrics.userBubbleVPad,
                width: max(1, bubbleW - ChatBlockMetrics.userBubbleHPad * 2),
                height: max(1, bubbleH - ChatBlockMetrics.userBubbleVPad * 2)
            )
            y = bubbleFrame.maxY
        }

        if hasBranchStepper {
            let size = branchStepper.sizeThatFits(CGSize(width: bounds.width, height: ChatBlockMetrics.branchStepperHeight))
            branchStepper.frame = CGRect(
                x: max(0, bounds.width - size.width),
                y: y + ChatBlockMetrics.branchStepperTopSpacing,
                width: size.width,
                height: ChatBlockMetrics.branchStepperHeight
            )
        }
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return UIMenu(children: []) }
            var actions: [UIAction] = [
                UIAction(
                    title: String(localized: "Copy"),
                    image: UIImage(systemName: "doc.on.doc")
                ) { [weak self] _ in
                    guard let text = self?.rawText else { return }
                    UIPasteboard.general.string = text
                },
            ]

            if self.supportsBranching, let nodeID = self.nodeID {
                let disabledAttrs: UIMenuElement.Attributes = self.isInteractive ? [] : [.disabled]
                actions.append(
                    UIAction(
                        title: String(localized: "Edit"),
                        image: UIImage(systemName: "pencil"),
                        attributes: disabledAttrs
                    ) { [weak self] _ in
                        guard let self else { return }
                        self.onEdit?(nodeID, self.rawText, self.attachments)
                    }
                )
                if self.isUnansweredLeaf {
                    actions.append(
                        UIAction(
                            title: String(localized: "Generate Reply"),
                            image: UIImage(systemName: "arrow.clockwise"),
                            attributes: disabledAttrs
                        ) { [weak self] _ in
                            self?.onRegenerate?(nodeID)
                        }
                    )
                }
                actions.append(
                    UIAction(
                        title: String(localized: "Fork"),
                        image: UIImage(systemName: "arrow.triangle.branch"),
                        attributes: disabledAttrs
                    ) { [weak self] _ in
                        self?.onFork?(nodeID)
                    }
                )
            }
            return UIMenu(children: actions)
        }
    }
}

// MARK: - 7. ReasoningFoldBlockCell (Borderless Apple Editorial Disclosure + Shimmer)

final class ReasoningFoldBlockCell: UICollectionViewCell {
    static let reuseID = "ReasoningFoldBlockCell"

    private let headerView = UIView()
    private let leadingIcon = UIImageView()
    private let titleLabel = AppleShimmerLabel()
    private let summaryLabel = UILabel()
    private let chevronIcon = UIImageView()
    private let previewLabel = UILabel()
    private let bodyTextView = ChatSelectableTextView()
    private lazy var headerTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleToggle))

    private var isStreamingState: Bool = false
    private var isExpandedState: Bool = false
    private var hasSummary: Bool = false
    private var hasPreview: Bool = false
    private var onToggle: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear

        headerView.backgroundColor = .clear
        headerView.isAccessibilityElement = true
        headerView.accessibilityTraits = .button
        headerTapGesture.cancelsTouchesInView = false
        headerView.addGestureRecognizer(headerTapGesture)
        contentView.addSubview(headerView)

        leadingIcon.contentMode = .scaleAspectFit
        leadingIcon.isUserInteractionEnabled = false
        headerView.addSubview(leadingIcon)

        titleLabel.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
        titleLabel.textColor = ChatTranscriptTheme.secondaryText
        titleLabel.isUserInteractionEnabled = false
        headerView.addSubview(titleLabel)

        summaryLabel.font = UIFont.systemFont(ofSize: 12.5, weight: .regular)
        summaryLabel.textColor = ChatTranscriptTheme.tertiaryText
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.numberOfLines = 1
        summaryLabel.isUserInteractionEnabled = false
        summaryLabel.isHidden = true
        headerView.addSubview(summaryLabel)

        chevronIcon.image = UIImage(
            systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        )
        chevronIcon.tintColor = ChatTranscriptTheme.tertiaryText
        chevronIcon.contentMode = .scaleAspectFit
        chevronIcon.isUserInteractionEnabled = false
        headerView.addSubview(chevronIcon)

        previewLabel.font = UIFont.systemFont(ofSize: 13.0, weight: .regular)
        previewLabel.textColor = ChatTranscriptTheme.tertiaryText
        previewLabel.lineBreakMode = .byTruncatingHead
        previewLabel.numberOfLines = 1
        contentView.addSubview(previewLabel)

        contentView.addSubview(bodyTextView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        titleLabel.setShimmering(false)
        leadingIcon.layer.removeAllAnimations()
        summaryLabel.isHidden = true
        summaryLabel.text = nil
        hasSummary = false
        onToggle = nil
    }

    func configure(
        text: String,
        durationMilliseconds: Int64? = nil,
        isStreaming: Bool,
        isExpanded: Bool,
        onToggle: @escaping () -> Void
    ) {
        self.isStreamingState = isStreaming
        self.isExpandedState = isExpanded
        self.onToggle = onToggle

        let presentation = ReasoningPresentation.make(
            text: text,
            durationMilliseconds: durationMilliseconds,
            isStreaming: isStreaming
        )

        titleLabel.text = presentation.title
        titleLabel.textColor = isStreaming ? ChatTranscriptTheme.primaryText.withAlphaComponent(0.78) : ChatTranscriptTheme.secondaryText
        titleLabel.setShimmering(isStreaming)

        if !isStreaming && !isExpanded, let summary = presentation.summary, !summary.isEmpty {
            summaryLabel.text = "· \(summary)"
            summaryLabel.isHidden = false
            hasSummary = true
            headerView.accessibilityLabel = "\(presentation.title), \(summary)"
        } else {
            summaryLabel.text = nil
            summaryLabel.isHidden = true
            hasSummary = false
            headerView.accessibilityLabel = presentation.title
        }

        let symbolName = isStreaming ? "sparkle" : "text.alignleft"
        leadingIcon.image = UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        )
        leadingIcon.tintColor = isStreaming ? UIColor.systemBlue : ChatTranscriptTheme.tertiaryText

        if isStreaming {
            startIconPulseIfNeeded()
        } else {
            leadingIcon.layer.removeAllAnimations()
        }

        chevronIcon.transform = isExpanded ? CGAffineTransform(rotationAngle: .pi / 2) : .identity

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isStreaming && !isExpanded, let previewText = presentation.summary, !previewText.isEmpty {
            previewLabel.text = previewText
            previewLabel.isHidden = false
            hasPreview = true
        } else {
            previewLabel.isHidden = true
            hasPreview = false
        }

        if isExpanded && !trimmed.isEmpty {
            bodyTextView.isHidden = false
            bodyTextView.attributedText = ChatBlockHeightCalculator.reasoningBodyAttributedText(text)
        } else {
            bodyTextView.isHidden = true
        }

        setNeedsLayout()
        layoutIfNeeded()
    }

    private func startIconPulseIfNeeded() {
        guard leadingIcon.layer.animation(forKey: "sparklePulse") == nil else { return }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 0.42
        anim.toValue = 1.0
        anim.duration = 0.9
        anim.autoreverses = true
        anim.repeatCount = .infinity
        leadingIcon.layer.add(anim, forKey: "sparklePulse")
    }

    @objc private func handleToggle() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onToggle?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        let headerH = ChatBlockMetrics.reasoningHeaderHeight

        headerView.frame = CGRect(x: 0, y: 0, width: b.width, height: headerH)
        leadingIcon.frame = CGRect(x: 0, y: (headerH - 14) / 2, width: 14, height: 14)

        let chevronReserve: CGFloat = 16
        let maxContentW = max(20, b.width - 20 - chevronReserve)
        let titleW = min(maxContentW, ceil(titleLabel.sizeThatFits(CGSize(width: maxContentW, height: headerH)).width))
        titleLabel.frame = CGRect(x: 20, y: 0, width: titleW, height: headerH)

        if hasSummary && !summaryLabel.isHidden {
            let summaryX = titleLabel.frame.maxX + 5
            let availableForSummary = max(0, (b.width - chevronReserve) - summaryX)
            if availableForSummary > 28 {
                let desiredW = ceil(summaryLabel.sizeThatFits(CGSize(width: availableForSummary, height: headerH)).width)
                let summaryW = min(availableForSummary, desiredW)
                summaryLabel.frame = CGRect(x: summaryX, y: 0, width: summaryW, height: headerH)
                chevronIcon.frame = CGRect(x: summaryLabel.frame.maxX + 5, y: (headerH - 12) / 2, width: 11, height: 12)
            } else {
                summaryLabel.frame = .zero
                chevronIcon.frame = CGRect(x: titleLabel.frame.maxX + 5, y: (headerH - 12) / 2, width: 11, height: 12)
            }
        } else {
            chevronIcon.frame = CGRect(x: titleLabel.frame.maxX + 5, y: (headerH - 12) / 2, width: 11, height: 12)
        }

        if hasPreview {
            previewLabel.frame = CGRect(
                x: 20,
                y: headerH + 3,
                width: max(1, b.width - 20),
                height: ChatBlockMetrics.reasoningPreviewHeight
            )
        }

        if isExpandedState && !bodyTextView.isHidden {
            let bodyY = headerH + 6
            let bodyH = max(1, b.height - bodyY - 4)
            bodyTextView.frame = CGRect(
                x: ChatBlockMetrics.reasoningBodyLeadingInset,
                y: bodyY,
                width: max(1, b.width - ChatBlockMetrics.reasoningBodyLeadingInset),
                height: bodyH
            )
        }
    }
}

// MARK: - 8. AssistantFooterBlockCell (Apple Editorial Action Bar + Borderless Footnote Metadata)

/// Tactile, generously sized Apple toolbar icon button with soft circular press halo and SF Symbol transitions.
private final class FooterIconButton: UIButton {
    private let plateView = UIView()
    private let symbolView = UIImageView()
    private var persistentPlateTint: UIColor?
    private var opticalYOffset: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false

        plateView.backgroundColor = .clear
        plateView.alpha = 0
        plateView.layer.cornerCurve = .continuous
        plateView.isUserInteractionEnabled = false
        addSubview(plateView)

        symbolView.contentMode = .center
        symbolView.isUserInteractionEnabled = false
        addSubview(symbolView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSymbol(
        name: String,
        pointSize: CGFloat = 16.0,
        weight: UIImage.SymbolWeight = .regular,
        tint: UIColor = ChatTranscriptTheme.footerIconTint,
        plateTint: UIColor? = nil,
        opticalYOffset: CGFloat = 0,
        animated: Bool = false
    ) {
        self.persistentPlateTint = plateTint
        self.opticalYOffset = opticalYOffset

        let config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight, scale: .medium)
        let image = UIImage(systemName: name, withConfiguration: config)
        symbolView.tintColor = tint

        if animated, let image {
            symbolView.setSymbolImage(image, contentTransition: .replace)
        } else {
            symbolView.image = image
        }

        updateVisualState(animated: animated)
        setNeedsLayout()
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            updateVisualState(animated: true)
        }
    }

    private func updateVisualState(animated: Bool) {
        let targetPlateColor = persistentPlateTint ?? ChatTranscriptTheme.footerIconHighlightFill
        let targetPlateAlpha: CGFloat = (isHighlighted || persistentPlateTint != nil) ? 1.0 : 0.0
        let targetScale: CGFloat = isHighlighted ? 0.88 : 1.0

        let apply = {
            self.plateView.backgroundColor = targetPlateColor
            self.plateView.alpha = targetPlateAlpha
            self.symbolView.transform = CGAffineTransform(scaleX: targetScale, y: targetScale)
        }

        if animated {
            UIView.animate(
                withDuration: isHighlighted ? 0.10 : 0.22,
                delay: 0,
                usingSpringWithDamping: 0.78,
                initialSpringVelocity: 0.4,
                options: [.allowUserInteraction, .beginFromCurrentState],
                animations: apply
            )
        } else {
            apply()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let plateSize: CGFloat = min(bounds.width, bounds.height, 34)
        plateView.frame = CGRect(
            x: (bounds.width - plateSize) / 2,
            y: (bounds.height - plateSize) / 2,
            width: plateSize,
            height: plateSize
        )
        plateView.layer.cornerRadius = plateSize / 2

        let savedTransform = symbolView.transform
        symbolView.transform = .identity
        symbolView.frame = CGRect(
            x: 0,
            y: opticalYOffset,
            width: bounds.width,
            height: bounds.height
        )
        symbolView.transform = savedTransform
    }
}

final class AssistantFooterBlockCell: UICollectionViewCell {
    static let reuseID = "AssistantFooterBlockCell"

    private let pulseDot = UIView()
    private let resourceStrip = ChatResourceStripUIView()
    private let truncationRow = UIView()
    private let truncationLabel = UILabel()
    private let continueButton = UIButton(type: .system)
    private let footerContainer = UIView()
    private let copyButton = FooterIconButton(type: .custom)
    private let speakButton = FooterIconButton(type: .custom)
    private let regenerateButton = FooterIconButton(type: .custom)
    private let forkButton = FooterIconButton(type: .custom)
    private let shareButton = FooterIconButton(type: .custom)
    private let branchStepper = ChatBranchStepperView()
    private let metaLabel = UILabel()

    private(set) var nodeID: UUID?
    private var fullText: String = ""
    private var currentModelID: String?
    private var currentUsage: TokenUsage?
    private var lastAppliedSingleRowWide: Bool?
    private var showPulseDot = false
    private var showResources = false
    private var showTruncationBanner = false
    private var showFooterBar = false
    private var showBranchStepper = false
    private var hasTelemetry = false
    private var isSpeaking = false
    private var onToggleSpeak: ((UUID, String) -> Void)?
    private var onShare: ((String, UIView) -> Void)?
    private var onRegenerate: ((UUID) -> Void)?
    private var onContinue: ((UUID) -> Void)?
    private var onFork: ((UUID) -> Void)?
    private var resetCopyWorkItem: DispatchWorkItem?

    // Internal test inspection accessors (zero runtime cost)
    var visibleActionButtonFrames: [CGRect] {
        [copyButton, speakButton, regenerateButton, forkButton, shareButton]
            .filter { !$0.isHidden }
            .map { $0.convert($0.bounds, to: contentView) }
    }
    var visibleBranchStepperFrame: CGRect? {
        guard !branchStepper.isHidden else { return nil }
        return branchStepper.convert(branchStepper.bounds, to: contentView)
    }
    var visibleMetadataFrame: CGRect? {
        guard !metaLabel.isHidden else { return nil }
        return metaLabel.convert(metaLabel.bounds, to: contentView)
    }
    var displayedMetadataText: String? {
        guard !metaLabel.isHidden else { return nil }
        return metaLabel.attributedText?.string
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        clipsToBounds = false
        contentView.clipsToBounds = false

        pulseDot.backgroundColor = .systemBlue
        pulseDot.layer.cornerRadius = 4
        pulseDot.isHidden = true
        contentView.addSubview(pulseDot)

        resourceStrip.isHidden = true
        contentView.addSubview(resourceStrip)

        truncationRow.isHidden = true
        truncationRow.backgroundColor = ChatTranscriptTheme.cardFill
        truncationRow.layer.cornerRadius = 11
        truncationRow.layer.cornerCurve = .continuous
        truncationRow.layer.borderWidth = 0.5
        truncationRow.layer.borderColor = ChatTranscriptTheme.cardBorder.cgColor
        contentView.addSubview(truncationRow)

        truncationLabel.text = String(localized: "Output reached token limit")
        truncationLabel.font = UIFont.systemFont(ofSize: 12.5, weight: .medium)
        truncationLabel.textColor = ChatTranscriptTheme.secondaryText
        truncationRow.addSubview(truncationLabel)

        var continueCfg = UIButton.Configuration.filled()
        continueCfg.title = TurnRecoveryAction.continueGeneration.localizedLabel
        continueCfg.cornerStyle = .capsule
        continueCfg.baseBackgroundColor = UIColor.tintColor.withAlphaComponent(0.14)
        continueCfg.baseForegroundColor = .tintColor
        continueCfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 11, bottom: 4, trailing: 11)
        continueCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
            return out
        }
        continueButton.configuration = continueCfg
        continueButton.addTarget(self, action: #selector(handleContinue), for: .touchUpInside)
        truncationRow.addSubview(continueButton)

        footerContainer.isHidden = true
        footerContainer.clipsToBounds = false
        contentView.addSubview(footerContainer)

        configureCopyIcon(copied: false, animated: false)
        copyButton.accessibilityLabel = String(localized: "Copy response")
        copyButton.addTarget(self, action: #selector(handleCopy), for: .touchUpInside)
        footerContainer.addSubview(copyButton)

        configureSpeakIcon(speaking: false, animated: false)
        speakButton.addTarget(self, action: #selector(handleToggleSpeak), for: .touchUpInside)
        footerContainer.addSubview(speakButton)

        regenerateButton.setSymbol(name: "arrow.clockwise")
        regenerateButton.accessibilityLabel = String(localized: "Regenerate")
        regenerateButton.addTarget(self, action: #selector(handleRegenerate), for: .touchUpInside)
        footerContainer.addSubview(regenerateButton)

        forkButton.setSymbol(name: "arrow.triangle.branch")
        forkButton.accessibilityLabel = String(localized: "Fork")
        forkButton.addTarget(self, action: #selector(handleFork), for: .touchUpInside)
        footerContainer.addSubview(forkButton)

        shareButton.setSymbol(name: "square.and.arrow.up", pointSize: 15.5, weight: .regular, opticalYOffset: -0.75)
        shareButton.accessibilityLabel = String(localized: "Share response")
        shareButton.addTarget(self, action: #selector(handleShare), for: .touchUpInside)
        footerContainer.addSubview(shareButton)

        branchStepper.isHidden = true
        footerContainer.addSubview(branchStepper)

        metaLabel.isHidden = true
        metaLabel.numberOfLines = 0
        footerContainer.addSubview(metaLabel)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: AssistantFooterBlockCell, _) in
            self.truncationRow.layer.borderColor = ChatTranscriptTheme.cardBorder.cgColor
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetCopyWorkItem?.cancel()
        resetCopyWorkItem = nil
        configureCopyIcon(copied: false, animated: false)
        configureSpeakIcon(speaking: false, animated: false)
        isSpeaking = false
        pulseDot.layer.removeAllAnimations()
        resourceStrip.reset()
        branchStepper.reset()
        branchStepper.isHidden = true
        metaLabel.attributedText = nil
        metaLabel.isHidden = true
        currentModelID = nil
        currentUsage = nil
        lastAppliedSingleRowWide = nil
        hasTelemetry = false
        nodeID = nil
        showTruncationBanner = false
        truncationRow.isHidden = true
        onToggleSpeak = nil
        onShare = nil
        onRegenerate = nil
        onContinue = nil
        onFork = nil
    }

    func updateSpeakingState(speakingMessageID: UUID?) {
        let shouldSpeak = (nodeID != nil && nodeID == speakingMessageID)
        guard isSpeaking != shouldSpeak else { return }
        isSpeaking = shouldSpeak
        configureSpeakIcon(speaking: shouldSpeak, animated: true)
    }

    func configure(
        nodeID: UUID?,
        fullText: String,
        modelID: String?,
        usage: TokenUsage?,
        finishReason: AssistantFinishReason? = nil,
        isLatestOnActivePath: Bool = false,
        isStreaming: Bool,
        isInteractive: Bool,
        supportsBranching: Bool = true,
        isSpeaking: Bool = false,
        embeddedResources: [String],
        branchInfo: BranchSiblingInfo?,
        resolver: ResourceURLResolver,
        sessionID: SessionID,
        workingDirectory: String,
        onOpenResource: @escaping (ResolvedHarnessResource) -> Void,
        onToggleSpeak: ((UUID, String) -> Void)? = nil,
        onShare: @escaping (String, UIView) -> Void,
        onRegenerate: @escaping (UUID) -> Void,
        onContinue: ((UUID) -> Void)? = nil,
        onFork: @escaping (UUID) -> Void,
        onSwitchBranch: @escaping (UUID) -> Void
    ) {
        self.nodeID = nodeID
        self.fullText = fullText
        self.currentModelID = modelID
        self.currentUsage = usage
        self.lastAppliedSingleRowWide = nil
        self.isSpeaking = isSpeaking
        self.onToggleSpeak = onToggleSpeak
        self.onShare = onShare
        self.onRegenerate = onRegenerate
        self.onContinue = onContinue
        self.onFork = onFork
        self.showPulseDot = isStreaming
        self.showResources = !embeddedResources.isEmpty
        self.showTruncationBanner = !isStreaming && finishReason == .maxTokens && isLatestOnActivePath && isInteractive && nodeID != nil
        let effectiveBranch = supportsBranching ? branchInfo : nil
        self.showBranchStepper = !isStreaming && effectiveBranch != nil
        self.showFooterBar = !isStreaming && (!fullText.isEmpty || effectiveBranch != nil)
        self.hasTelemetry = showFooterBar && ChatBlockMetrics.hasAssistantTelemetry(modelID: modelID, usage: usage)

        truncationRow.isHidden = !showTruncationBanner

        pulseDot.isHidden = !showPulseDot
        if showPulseDot {
            startPulseAnimation()
        } else {
            pulseDot.layer.removeAllAnimations()
        }

        resourceStrip.isHidden = !showResources
        if showResources {
            resourceStrip.configure(
                paths: embeddedResources,
                resolver: resolver,
                sessionID: sessionID,
                workingDirectory: workingDirectory,
                alignTrailing: false,
                onOpenResource: onOpenResource
            )
        }

        footerContainer.isHidden = !showFooterBar
        if showFooterBar {
            let hasText = !fullText.isEmpty
            copyButton.isHidden = !hasText
            speakButton.isHidden = !hasText || onToggleSpeak == nil
            configureSpeakIcon(speaking: isSpeaking, animated: false)
            shareButton.isHidden = !hasText

            let hasBranchActions = supportsBranching && (nodeID != nil)
            regenerateButton.isHidden = !hasBranchActions
            forkButton.isHidden = !hasBranchActions
            regenerateButton.isEnabled = isInteractive
            forkButton.isEnabled = isInteractive
            regenerateButton.alpha = isInteractive ? 1.0 : 0.32
            forkButton.alpha = isInteractive ? 1.0 : 0.32

            if let effectiveBranch {
                branchStepper.isHidden = false
                branchStepper.configure(
                    branchInfo: effectiveBranch,
                    isInteractive: isInteractive,
                    onSwitchBranch: onSwitchBranch
                )
            } else {
                branchStepper.isHidden = true
            }

            metaLabel.isHidden = !hasTelemetry
            if !hasTelemetry {
                metaLabel.attributedText = nil
            }
        }

        setNeedsLayout()
        layoutIfNeeded()
    }

    private func applyMetadataStyleIfNeeded(isSingleRowWide: Bool) {
        guard hasTelemetry else { return }
        guard lastAppliedSingleRowWide != isSingleRowWide else { return }
        lastAppliedSingleRowWide = isSingleRowWide
        metaLabel.numberOfLines = isSingleRowWide ? 1 : 0
        metaLabel.attributedText = ChatBlockHeightCalculator.assistantTelemetryAttributedText(
            modelID: currentModelID,
            usage: currentUsage,
            alignment: isSingleRowWide ? .right : .natural
        )
    }

    private func startPulseAnimation() {
        guard pulseDot.layer.animation(forKey: "pulse") == nil else { return }
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.25
        opacity.toValue = 0.92

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.82
        scale.toValue = 1.08

        let group = CAAnimationGroup()
        group.animations = [opacity, scale]
        group.duration = 0.85
        group.autoreverses = true
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulseDot.layer.add(group, forKey: "pulse")
    }

    @objc private func handleCopy() {
        UIPasteboard.general.string = fullText
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        configureCopyIcon(copied: true, animated: true)
        resetCopyWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.configureCopyIcon(copied: false, animated: true)
        }
        resetCopyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    @objc private func handleToggleSpeak() {
        guard !fullText.isEmpty else { return }
        let targetID = nodeID ?? UUID()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onToggleSpeak?(targetID, fullText)
    }

    @objc private func handleShare() {
        guard !fullText.isEmpty else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onShare?(fullText, shareButton)
    }

    @objc private func handleRegenerate() {
        guard let nodeID else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onRegenerate?(nodeID)
    }

    @objc private func handleContinue() {
        guard let nodeID else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onContinue?(nodeID)
    }

    @objc private func handleFork() {
        guard let nodeID else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onFork?(nodeID)
    }

    private func configureCopyIcon(copied: Bool, animated: Bool) {
        copyButton.setSymbol(
            name: copied ? "checkmark" : "doc.on.doc",
            pointSize: copied ? 15.0 : 16.0,
            weight: copied ? .semibold : .regular,
            tint: copied ? .systemGreen : ChatTranscriptTheme.footerIconTint,
            plateTint: copied ? UIColor.systemGreen.withAlphaComponent(0.14) : nil,
            animated: animated
        )
    }

    private func configureSpeakIcon(speaking: Bool, animated: Bool) {
        speakButton.setSymbol(
            name: speaking ? "stop.fill" : "speaker.wave.2",
            pointSize: speaking ? 12.5 : 16.0,
            weight: speaking ? .bold : .regular,
            tint: speaking ? .systemBlue : ChatTranscriptTheme.footerIconTint,
            plateTint: speaking ? UIColor.systemBlue.withAlphaComponent(0.14) : nil,
            animated: animated
        )
        speakButton.accessibilityLabel = speaking
            ? String(localized: "Stop reading aloud")
            : String(localized: "Read aloud")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        var y: CGFloat = 0

        if showPulseDot {
            pulseDot.frame = CGRect(x: 1, y: y + 4, width: 8, height: 8)
            y += ChatBlockMetrics.footerPulseHeight + 8
        }

        if showResources {
            resourceStrip.frame = CGRect(x: 0, y: y, width: bounds.width, height: ChatBlockMetrics.attachmentStripHeight)
            y += ChatBlockMetrics.attachmentStripHeight + 8
        }

        if showTruncationBanner {
            let rowH: CGFloat = 34
            truncationRow.frame = CGRect(x: 0, y: y, width: bounds.width, height: rowH)
            let btnSize = continueButton.sizeThatFits(CGSize(width: 110, height: 24))
            let btnW = ceil(btnSize.width)
            let btnH: CGFloat = 24
            continueButton.frame = CGRect(x: bounds.width - 10 - btnW, y: (rowH - btnH) / 2, width: btnW, height: btnH)
            truncationLabel.frame = CGRect(x: 12, y: 0, width: max(1, continueButton.frame.minX - 20), height: rowH)
            y += rowH + 8
        }

        if showFooterBar {
            let actionRowH = ChatBlockMetrics.footerActionRowHeight
            let isSingleRowWide = bounds.width >= ChatBlockMetrics.footerSingleRowMinWidth
            applyMetadataStyleIfNeeded(isSingleRowWide: isSingleRowWide)

            let footerH = max(actionRowH, bounds.height - y)
            footerContainer.frame = CGRect(x: 0, y: y, width: bounds.width, height: footerH)

            // Generous 36x36 Apple toolbar buttons with leading glyph optically flush with prose.
            let btnW: CGFloat = 36
            let btnGap: CGFloat = 4
            var x: CGFloat = -10
            var placedAnyButton = false

            for button in [copyButton, speakButton, regenerateButton, forkButton, shareButton] where !button.isHidden {
                button.frame = CGRect(x: x, y: 0, width: btnW, height: actionRowH)
                x += btnW + btnGap
                placedAnyButton = true
            }
            let actionsMaxX = placedAnyButton ? (x - btnGap) : 0

            if isSingleRowWide {
                var leftEnd = actionsMaxX
                if showBranchStepper {
                    let stepperSize = branchStepper.sizeThatFits(CGSize(width: 120, height: actionRowH))
                    let stepperX = placedAnyButton ? (actionsMaxX + 10) : 0
                    let stepperY = (actionRowH - stepperSize.height) / 2
                    branchStepper.frame = CGRect(x: stepperX, y: stepperY, width: stepperSize.width, height: stepperSize.height)
                    leftEnd = branchStepper.frame.maxX
                }

                if hasTelemetry {
                    let metaX = leftEnd + 16
                    metaLabel.frame = CGRect(
                        x: metaX,
                        y: 0,
                        width: max(0, bounds.width - metaX),
                        height: actionRowH
                    )
                }
            } else {
                if showBranchStepper {
                    let stepperSize = branchStepper.sizeThatFits(CGSize(width: 120, height: actionRowH))
                    let stepperY = (actionRowH - stepperSize.height) / 2
                    let stepperX = max(actionsMaxX + 8, bounds.width - stepperSize.width)
                    branchStepper.frame = CGRect(
                        x: stepperX,
                        y: stepperY,
                        width: min(stepperSize.width, max(0, bounds.width - stepperX)),
                        height: stepperSize.height
                    )
                }

                if hasTelemetry {
                    let metaY = actionRowH + ChatBlockMetrics.footerRowSpacing
                    let metaH = max(18, footerH - metaY)
                    metaLabel.frame = CGRect(
                        x: 0,
                        y: metaY,
                        width: bounds.width,
                        height: metaH
                    )
                }
            }
        }
    }
}

// MARK: - 9. ToolGroupBlockCell (Full-Width Liquid Glass Tool Capsules)

/// Shared non-interactive Liquid Glass capsule effect used across tool and work-run summary pills.
@MainActor
private enum TranscriptLiquidGlass {
    static func makeCapsuleEffect(isError: Bool) -> UIGlassEffect {
        let glass = UIGlassEffect(style: .regular)
        // Transcript capsules live inside a scrollable collection view; disable interactive
        // Liquid Glass touch bounce/shimmer so scrolling and tapping remain calm.
        glass.isInteractive = false
        glass.tintColor = isError
            ? ChatTranscriptTheme.toolCapsuleErrorGlassTint
            : ChatTranscriptTheme.toolCapsuleGlassTint
        return glass
    }
}

/// Reusable pure-frame Liquid Glass capsule representing one tool execution
/// (single-line standard tool pill or two-line subagent pill) matching the transcript message width.
///
/// Performance invariants:
/// - Owns a single persistent `UIVisualEffectView(effect: UIGlassEffect)` created once in `init`.
/// - Never uses Auto Layout or rebuilds subviews during streaming updates or cell reuse.
/// - Re-assigns `UIGlassEffect` only when the error tint state actually flips.
private final class ToolCapsuleItemView: UIView {
    private let glassEffectView: UIVisualEffectView
    private var surfaceContainer: UIView {
        glassEffectView.contentView
    }

    private let badgeView = UIView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let summaryLabel = UILabel()
    private let subtitleLabel = UILabel()

    private let spinner = UIActivityIndicatorView(style: .medium)
    private let durationLabel = UILabel()
    private let errorIconView = UIImageView()
    private let chevronView = UIImageView()
    private lazy var tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap))

    private var isSubagentMode: Bool = false
    private var isRunningState: Bool = false
    private var isErrorState: Bool = false
    private var hasDuration: Bool = false
    private var appliedGlassErrorState: Bool?
    private var onTap: (() -> Void)?

    private static let standardTitleFont = UIFont.systemFont(ofSize: 13.5, weight: .medium)
    private static let standardSummaryFont = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let subagentRoleFont = UIFont.systemFont(ofSize: 11.5, weight: .semibold)
    private static let subagentDescFont = UIFont.systemFont(ofSize: 13.5, weight: .medium)
    private static let subagentSubtitleFont = UIFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    private static let durationFont = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    override init(frame: CGRect) {
        let glass = Self.makeGlassEffect(isError: false)
        let effectView = UIVisualEffectView(effect: glass)
        effectView.cornerConfiguration = .capsule()
        effectView.clipsToBounds = false
        self.glassEffectView = effectView
        self.appliedGlassErrorState = false

        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        addSubview(glassEffectView)

        let host = surfaceContainer

        badgeView.isUserInteractionEnabled = false
        host.addSubview(badgeView)

        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false
        badgeView.addSubview(iconView)

        titleLabel.isUserInteractionEnabled = false
        titleLabel.lineBreakMode = .byTruncatingTail
        host.addSubview(titleLabel)

        summaryLabel.isUserInteractionEnabled = false
        host.addSubview(summaryLabel)

        subtitleLabel.font = Self.subagentSubtitleFont
        subtitleLabel.textColor = ChatTranscriptTheme.secondaryText
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.isUserInteractionEnabled = false
        subtitleLabel.isHidden = true
        host.addSubview(subtitleLabel)

        spinner.transform = CGAffineTransform(scaleX: 0.65, y: 0.65)
        spinner.hidesWhenStopped = true
        spinner.isUserInteractionEnabled = false
        host.addSubview(spinner)

        durationLabel.font = Self.durationFont
        durationLabel.textColor = ChatTranscriptTheme.tertiaryText
        durationLabel.isUserInteractionEnabled = false
        durationLabel.isHidden = true
        host.addSubview(durationLabel)

        errorIconView.image = UIImage(
            systemName: "exclamationmark.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        )
        errorIconView.tintColor = .systemRed
        errorIconView.contentMode = .scaleAspectFit
        errorIconView.isUserInteractionEnabled = false
        errorIconView.isHidden = true
        host.addSubview(errorIconView)

        chevronView.image = UIImage(
            systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        )
        chevronView.tintColor = ChatTranscriptTheme.tertiaryText.withAlphaComponent(0.75)
        chevronView.contentMode = .scaleAspectFit
        chevronView.isUserInteractionEnabled = false
        host.addSubview(chevronView)

        isAccessibilityElement = true
        accessibilityTraits = .button
        tapGesture.cancelsTouchesInView = false
        addGestureRecognizer(tapGesture)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ToolCapsuleItemView, _) in
            self.refreshSurfaceAppearance(forceGlassReload: true)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func makeGlassEffect(isError: Bool) -> UIGlassEffect {
        TranscriptLiquidGlass.makeCapsuleEffect(isError: isError)
    }

    func prepareForPoolReuse() {
        spinner.stopAnimating()
        onTap = nil
        alpha = 1.0
    }

    func configure(
        entry: ToolExecutionDisplayItem,
        snapshot: SubagentRunSnapshot?,
        onTap: @escaping () -> Void
    ) {
        self.onTap = onTap
        let isSubagent = (entry.toolName == SubagentTool.toolName)
        let isCancelled = (entry.result?.errorCode == "tool_cancelled")
        let presentation = ToolExecutionPresentation.make(for: entry)
        let effectiveTint: UIColor = if entry.isError {
            .systemRed
        } else if isCancelled {
            ChatTranscriptTheme.secondaryText
        } else {
            presentation.tint
        }

        isSubagentMode = isSubagent
        isRunningState = entry.isRunning
        isErrorState = entry.isError

        refreshSurfaceAppearance(forceGlassReload: false)

        // Badge & Icon (tinted non-glass disc inside glass capsule — zero glass-on-glass)
        badgeView.backgroundColor = effectiveTint.withAlphaComponent(isSubagent ? 0.14 : 0.12)
        iconView.image = UIImage(
            systemName: isCancelled ? "stop.circle" : presentation.iconName,
            withConfiguration: UIImage.SymbolConfiguration(
                pointSize: isSubagent ? 12.5 : 11.5,
                weight: isSubagent ? .semibold : .medium
            )
        )
        iconView.tintColor = effectiveTint

        if isSubagent {
            titleLabel.font = Self.subagentRoleFont
            titleLabel.textColor = effectiveTint
            titleLabel.text = presentation.title

            summaryLabel.font = Self.subagentDescFont
            summaryLabel.textColor = ChatTranscriptTheme.primaryText
            summaryLabel.lineBreakMode = .byTruncatingTail
            summaryLabel.text = presentation.summary
            summaryLabel.isHidden = (presentation.summary?.isEmpty ?? true)

            subtitleLabel.text = ToolExecutionPresentation.subagentSubtitleText(for: entry, snapshot: snapshot)
            subtitleLabel.isHidden = false
        } else {
            titleLabel.font = Self.standardTitleFont
            titleLabel.textColor = ChatTranscriptTheme.primaryText
            titleLabel.text = presentation.title

            summaryLabel.font = Self.standardSummaryFont
            summaryLabel.textColor = ChatTranscriptTheme.secondaryText
            summaryLabel.lineBreakMode = .byTruncatingMiddle
            summaryLabel.text = presentation.summary
            summaryLabel.isHidden = (presentation.summary?.isEmpty ?? true)

            subtitleLabel.text = nil
            subtitleLabel.isHidden = true
        }

        switch entry.state {
        case .running:
            spinner.startAnimating()
            durationLabel.isHidden = true
            hasDuration = false
            errorIconView.isHidden = true
            chevronView.isHidden = !isSubagent
        case .queued:
            spinner.stopAnimating()
            durationLabel.isHidden = true
            hasDuration = false
            errorIconView.isHidden = true
            chevronView.isHidden = !isSubagent
        case .completed(let result):
            spinner.stopAnimating()
            if isCancelled {
                durationLabel.text = String(localized: "Stopped")
                durationLabel.isHidden = false
                hasDuration = true
            } else {
                durationLabel.text = ToolExecutionPresentation.formatDuration(result.durationMilliseconds)
                durationLabel.isHidden = false
                hasDuration = true
            }
            errorIconView.isHidden = !result.isError
            chevronView.isHidden = false
        }

        if let summary = presentation.summary, !summary.isEmpty {
            accessibilityLabel = "\(presentation.title), \(summary)"
        } else {
            accessibilityLabel = presentation.title
        }

        setNeedsLayout()
    }

    func updateSummaryInPlace(_ summary: String?) {
        let shouldHide = (summary?.isEmpty ?? true)
        guard summaryLabel.text != summary || summaryLabel.isHidden != shouldHide else {
            return
        }
        summaryLabel.text = summary
        summaryLabel.isHidden = shouldHide
    }

    func updateSubagentSubtitleInPlace(_ subtitle: String) {
        guard isSubagentMode, subtitleLabel.text != subtitle else {
            return
        }
        subtitleLabel.text = subtitle
    }

    private func refreshSurfaceAppearance(forceGlassReload: Bool) {
        if forceGlassReload || appliedGlassErrorState != isErrorState {
            appliedGlassErrorState = isErrorState
            glassEffectView.effect = Self.makeGlassEffect(isError: isErrorState)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = bounds
        guard b.width > 1, b.height > 1 else { return }

        glassEffectView.frame = b

        let hostBounds = surfaceContainer.bounds

        let trailingPad: CGFloat = isSubagentMode ? 14 : 12
        var trailingMinX = hostBounds.width - trailingPad

        func placeTrailing(_ view: UIView, size: CGSize) {
            let x = trailingMinX - size.width
            let y = floor((hostBounds.height - size.height) / 2)
            view.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
            trailingMinX = x - 5
        }

        if !chevronView.isHidden {
            placeTrailing(chevronView, size: CGSize(width: 9, height: 11))
        }
        if !errorIconView.isHidden {
            placeTrailing(errorIconView, size: CGSize(width: 12, height: 12))
        }
        if hasDuration && !durationLabel.isHidden {
            let durW = ceil(durationLabel.sizeThatFits(CGSize(width: 72, height: 16)).width)
            placeTrailing(durationLabel, size: CGSize(width: durW, height: 16))
        }
        if isRunningState {
            let spinnerSize = CGSize(width: 14, height: 14)
            let x = trailingMinX - spinnerSize.width
            let y = floor((hostBounds.height - spinnerSize.height) / 2)
            spinner.center = CGPoint(x: x + spinnerSize.width / 2, y: y + spinnerSize.height / 2)
            trailingMinX = x - 5
        }

        // Convert trailing spacing back into right boundary of the content area.
        let trailingBoundary = trailingMinX + 5

        if isSubagentMode {
            let leadingPad: CGFloat = 11
            let badgeSize: CGFloat = 28
            badgeView.frame = CGRect(
                x: leadingPad,
                y: floor((hostBounds.height - badgeSize) / 2),
                width: badgeSize,
                height: badgeSize
            )
            badgeView.layer.cornerRadius = badgeSize / 2
            iconView.frame = CGRect(x: 7, y: 7, width: 14, height: 14)

            let textX = badgeView.frame.maxX + 9
            let textMaxW = max(1, trailingBoundary - 10 - textX)
            let topH: CGFloat = 17
            let subH: CGFloat = 15
            let lineGap: CGFloat = 2
            let totalTextH = topH + lineGap + subH
            let topY = floor((hostBounds.height - totalTextH) / 2)

            let roleW = min(textMaxW, ceil(titleLabel.sizeThatFits(CGSize(width: textMaxW, height: topH)).width))
            titleLabel.frame = CGRect(x: textX, y: topY, width: roleW, height: topH)

            let descX = titleLabel.frame.maxX + 6
            let descW = max(0, textX + textMaxW - descX)
            summaryLabel.frame = CGRect(x: descX, y: topY, width: descW, height: topH)

            subtitleLabel.frame = CGRect(x: textX, y: topY + topH + lineGap, width: textMaxW, height: subH)
        } else {
            let leadingPad: CGFloat = 9
            let badgeSize: CGFloat = 24
            badgeView.frame = CGRect(
                x: leadingPad,
                y: floor((hostBounds.height - badgeSize) / 2),
                width: badgeSize,
                height: badgeSize
            )
            badgeView.layer.cornerRadius = badgeSize / 2
            iconView.frame = CGRect(x: 5.5, y: 5.5, width: 13, height: 13)

            let contentX = badgeView.frame.maxX + 8
            let contentMaxW = max(1, trailingBoundary - 8 - contentX)

            let naturalTitleW = ceil(titleLabel.sizeThatFits(CGSize(width: contentMaxW, height: 20)).width)
            let titleW = min(contentMaxW, naturalTitleW)
            titleLabel.frame = CGRect(
                x: contentX,
                y: floor((hostBounds.height - 20) / 2),
                width: titleW,
                height: 20
            )

            let summaryX = titleLabel.frame.maxX + 6
            let summaryW = max(0, contentX + contentMaxW - summaryX)
            summaryLabel.frame = CGRect(
                x: summaryX,
                y: floor((hostBounds.height - 18) / 2),
                width: summaryW,
                height: 18
            )
        }
    }

    @objc private func handleTap() {
        onTap?()
    }
}

final class ToolGroupBlockCell: UICollectionViewCell {
    static let reuseID = "ToolGroupBlockCell"

    private struct RowStructureKey: Equatable {
        enum LifecyclePhase: Equatable {
            case queued
            case running
            case completed
        }

        let callID: String
        let toolName: String
        let phase: LifecyclePhase
        let isError: Bool
        let durationMS: Int64?

        init(entry: ToolExecutionDisplayItem) {
            self.callID = entry.callID
            self.toolName = entry.toolName
            switch entry.state {
            case .queued:
                self.phase = .queued
                self.isError = false
                self.durationMS = nil
            case .running:
                self.phase = .running
                self.isError = false
                self.durationMS = nil
            case .completed(let result):
                self.phase = .completed
                self.isError = result.isError
                self.durationMS = result.durationMilliseconds
            }
        }
    }

    private let containerGlassView: UIVisualEffectView
    private var capsuleHostView: UIView {
        containerGlassView.contentView
    }

    private var capsulePool: [ToolCapsuleItemView] = []
    private var entries: [ToolExecutionDisplayItem] = []
    private var subagentSnapshots: [String: SubagentRunSnapshot] = [:]
    private var renderedRowKeys: [RowStructureKey] = []
    private var capsuleIndexBySubagentCallID: [String: Int] = [:]
    private var onInspect: ((ToolExecutionDisplayItem) -> Void)?

    /// Exposed for unit tests to verify full-width capsule geometry.
    var visibleCapsuleFrames: [CGRect] {
        capsulePool.prefix(entries.count).map(\.frame)
    }

    override init(frame: CGRect) {
        // Single shared glass container merges all sibling capsules into ONE GPU backdrop pass
        // while spacing = 0 keeps every capsule visually distinct without merging edges.
        let containerEffect = UIGlassContainerEffect()
        containerEffect.spacing = 0
        let effectView = UIVisualEffectView(effect: containerEffect)
        effectView.clipsToBounds = false
        effectView.contentView.clipsToBounds = false
        self.containerGlassView = effectView

        super.init(frame: frame)
        clipsToBounds = false
        contentView.backgroundColor = .clear
        contentView.clipsToBounds = false
        contentView.addSubview(containerGlassView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        renderedRowKeys = []
        entries = []
        subagentSnapshots = [:]
        capsuleIndexBySubagentCallID.removeAll(keepingCapacity: true)
        onInspect = nil
        for capsule in capsulePool {
            capsule.prepareForPoolReuse()
            capsule.isHidden = true
        }
    }

    func updateSubagentSnapshots(_ snapshots: [String: SubagentRunSnapshot]) {
        self.subagentSnapshots = snapshots
        guard !capsuleIndexBySubagentCallID.isEmpty else { return }

        for (callID, idx) in capsuleIndexBySubagentCallID {
            guard idx < entries.count, idx < capsulePool.count else { continue }
            let subtitle = ToolExecutionPresentation.subagentSubtitleText(
                for: entries[idx],
                snapshot: snapshots[callID]
            )
            capsulePool[idx].updateSubagentSubtitleInPlace(subtitle)
        }
    }

    func configure(
        entries: [ToolExecutionDisplayItem],
        subagentSnapshots: [String: SubagentRunSnapshot] = [:],
        onInspect: @escaping (ToolExecutionDisplayItem) -> Void
    ) {
        self.entries = entries
        self.subagentSnapshots = subagentSnapshots
        self.onInspect = onInspect

        let nextKeys = entries.map(RowStructureKey.init(entry:))

        // Fast path: when only streaming argumentsJSON or live subagent progress changed for identical
        // row structure, update text in place with zero view churn, relayout, or spinner stutter.
        if nextKeys == renderedRowKeys && entries.count <= capsulePool.count {
            for (idx, entry) in entries.enumerated() {
                let capsule = capsulePool[idx]
                let summary = ToolExecutionPresentation.make(for: entry).summary
                capsule.updateSummaryInPlace(summary)
                if entry.toolName == SubagentTool.toolName {
                    let subtitle = ToolExecutionPresentation.subagentSubtitleText(
                        for: entry,
                        snapshot: subagentSnapshots[entry.callID]
                    )
                    capsule.updateSubagentSubtitleInPlace(subtitle)
                }
            }
            return
        }

        renderedRowKeys = nextKeys
        capsuleIndexBySubagentCallID.removeAll(keepingCapacity: true)

        ensurePoolCapacity(entries.count)

        for (idx, entry) in entries.enumerated() {
            let capsule = capsulePool[idx]
            capsule.isHidden = false
            capsule.configure(
                entry: entry,
                snapshot: subagentSnapshots[entry.callID]
            ) { [weak self] in
                guard let self, idx < self.entries.count else { return }
                self.onInspect?(self.entries[idx])
            }
            if entry.toolName == SubagentTool.toolName {
                capsuleIndexBySubagentCallID[entry.callID] = idx
            }
        }

        if entries.count < capsulePool.count {
            for idx in entries.count..<capsulePool.count {
                capsulePool[idx].prepareForPoolReuse()
                capsulePool[idx].isHidden = true
            }
        }

        setNeedsLayout()
        layoutIfNeeded()
    }

    private func ensurePoolCapacity(_ needed: Int) {
        guard needed > capsulePool.count else { return }
        let host = capsuleHostView
        for _ in capsulePool.count..<needed {
            let capsule = ToolCapsuleItemView()
            capsule.isHidden = true
            host.addSubview(capsule)
            capsulePool.append(capsule)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        containerGlassView.frame = contentView.bounds
        layoutCapsules()
    }

    private func layoutCapsules() {
        let contentWidth = capsuleHostView.bounds.width
        guard contentWidth > 0 else { return }

        var y: CGFloat = 0
        for (idx, entry) in entries.enumerated() {
            guard idx < capsulePool.count else { break }
            let capsule = capsulePool[idx]
            let height = ChatBlockMetrics.rowHeight(for: entry)
            let nextFrame = CGRect(x: 0, y: y, width: contentWidth, height: height)
            if capsule.frame != nextFrame {
                capsule.frame = nextFrame
            }
            capsule.layoutIfNeeded()
            y += height + ChatBlockMetrics.toolCapsuleSpacing
        }
    }

    // MARK: - Presentation Forwarding Helpers (Single Source: ToolExecutionPresentation)

    static func displayTitle(for toolName: String) -> String {
        ToolExecutionPresentation.displayTitle(for: toolName)
    }

    static func extractTopLevelArguments(from rawJSON: String) -> [String: Any] {
        ToolExecutionPresentation.extractTopLevelArguments(from: rawJSON)
    }

    static func presentationSummary(for entry: ToolExecutionDisplayItem) -> String? {
        ToolExecutionPresentation.make(for: entry).summary
    }
}

// MARK: - 9b. WorkRunHeaderBlockCell (Borderless Editorial Disclosure for Expanded Work Runs)

final class WorkRunHeaderBlockCell: UICollectionViewCell {
    static let reuseID = "WorkRunHeaderBlockCell"

    private let headerView = UIView()
    private let leadingIcon = UIImageView()
    private let titleLabel = AppleShimmerLabel()
    private let metaLabel = UILabel()
    private let chevronIcon = UIImageView()
    private lazy var tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleToggle))

    private var hasMeta: Bool = false
    private var onToggle: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear

        headerView.backgroundColor = .clear
        headerView.isAccessibilityElement = true
        headerView.accessibilityTraits = .button
        tapGesture.cancelsTouchesInView = false
        headerView.addGestureRecognizer(tapGesture)
        contentView.addSubview(headerView)

        leadingIcon.contentMode = .scaleAspectFit
        leadingIcon.isUserInteractionEnabled = false
        headerView.addSubview(leadingIcon)

        titleLabel.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
        titleLabel.textColor = ChatTranscriptTheme.secondaryText
        titleLabel.isUserInteractionEnabled = false
        headerView.addSubview(titleLabel)

        metaLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        metaLabel.textColor = ChatTranscriptTheme.tertiaryText
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.isUserInteractionEnabled = false
        metaLabel.isHidden = true
        headerView.addSubview(metaLabel)

        chevronIcon.image = UIImage(
            systemName: "chevron.down",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        )
        chevronIcon.tintColor = ChatTranscriptTheme.tertiaryText
        chevronIcon.contentMode = .scaleAspectFit
        chevronIcon.isUserInteractionEnabled = false
        headerView.addSubview(chevronIcon)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        titleLabel.setShimmering(false)
        leadingIcon.layer.removeAllAnimations()
        metaLabel.isHidden = true
        metaLabel.text = nil
        hasMeta = false
        onToggle = nil
    }

    func configure(presentation: WorkRunPresentation, onToggle: @escaping () -> Void) {
        self.onToggle = onToggle

        titleLabel.text = presentation.title
        titleLabel.textColor = presentation.hasError
            ? .systemRed
            : (presentation.isActive ? ChatTranscriptTheme.primaryText.withAlphaComponent(0.82) : ChatTranscriptTheme.secondaryText)
        titleLabel.setShimmering(presentation.isActive)

        let symbolName: String
        let symbolTint: UIColor
        if presentation.hasError {
            symbolName = "exclamationmark.circle.fill"
            symbolTint = .systemRed
        } else if presentation.isActive {
            symbolName = "sparkles"
            symbolTint = .systemBlue
        } else {
            symbolName = "checkmark.circle"
            symbolTint = ChatTranscriptTheme.tertiaryText
        }
        leadingIcon.image = UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        )
        leadingIcon.tintColor = symbolTint

        if presentation.isActive && !presentation.hasError {
            if leadingIcon.layer.animation(forKey: "workPulse") == nil {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 0.45
                anim.toValue = 1.0
                anim.duration = 0.95
                anim.autoreverses = true
                anim.repeatCount = .infinity
                leadingIcon.layer.add(anim, forKey: "workPulse")
            }
        } else {
            leadingIcon.layer.removeAllAnimations()
        }

        let metaParts = [presentation.breakdown, presentation.durationText].compactMap { $0 }.filter { !$0.isEmpty }
        if !metaParts.isEmpty {
            metaLabel.text = "· \(metaParts.joined(separator: " · "))"
            metaLabel.isHidden = false
            hasMeta = true
            headerView.accessibilityLabel = "\(presentation.title), \(metaParts.joined(separator: ", "))"
        } else {
            metaLabel.text = nil
            metaLabel.isHidden = true
            hasMeta = false
            headerView.accessibilityLabel = presentation.title
        }

        setNeedsLayout()
        layoutIfNeeded()
    }

    @objc private func handleToggle() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onToggle?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        let h = ChatBlockMetrics.workRunHeaderHeight
        headerView.frame = CGRect(x: 0, y: 0, width: b.width, height: h)
        leadingIcon.frame = CGRect(x: 0, y: (h - 14) / 2, width: 14, height: 14)

        let chevronReserve: CGFloat = 16
        let maxW = max(20, b.width - 20 - chevronReserve)
        let titleW = min(maxW, ceil(titleLabel.sizeThatFits(CGSize(width: maxW, height: h)).width))
        titleLabel.frame = CGRect(x: 20, y: 0, width: titleW, height: h)

        if hasMeta && !metaLabel.isHidden {
            let metaX = titleLabel.frame.maxX + 5
            let availW = max(0, (b.width - chevronReserve) - metaX)
            if availW > 24 {
                let desiredW = ceil(metaLabel.sizeThatFits(CGSize(width: availW, height: h)).width)
                let metaW = min(availW, desiredW)
                metaLabel.frame = CGRect(x: metaX, y: 0, width: metaW, height: h)
                chevronIcon.frame = CGRect(x: metaLabel.frame.maxX + 5, y: (h - 11) / 2, width: 11, height: 11)
            } else {
                metaLabel.frame = .zero
                chevronIcon.frame = CGRect(x: titleLabel.frame.maxX + 5, y: (h - 11) / 2, width: 11, height: 11)
            }
        } else {
            chevronIcon.frame = CGRect(x: titleLabel.frame.maxX + 5, y: (h - 11) / 2, width: 11, height: 11)
        }
    }
}

// MARK: - 9c. WorkRunSummaryBlockCell (Full-Width Liquid Glass Collapsed Summary Capsule)

final class WorkRunSummaryBlockCell: UICollectionViewCell {
    static let reuseID = "WorkRunSummaryBlockCell"

    private let glassEffectView: UIVisualEffectView
    private var surfaceContainer: UIView { glassEffectView.contentView }

    private let badgeView = UIView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let breakdownLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let durationLabel = UILabel()
    private let chevronView = UIImageView()
    private lazy var tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleToggle))

    private var appliedGlassErrorState: Bool?
    private var isRunningState: Bool = false
    private var hasDuration: Bool = false
    private var onToggle: (() -> Void)?

    override init(frame: CGRect) {
        let glass = Self.makeGlassEffect(isError: false)
        let effectView = UIVisualEffectView(effect: glass)
        effectView.cornerConfiguration = .capsule()
        effectView.clipsToBounds = false
        self.glassEffectView = effectView
        self.appliedGlassErrorState = false

        super.init(frame: frame)
        clipsToBounds = false
        contentView.backgroundColor = .clear
        contentView.clipsToBounds = false
        contentView.addSubview(glassEffectView)

        let host = surfaceContainer

        badgeView.isUserInteractionEnabled = false
        host.addSubview(badgeView)

        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false
        badgeView.addSubview(iconView)

        titleLabel.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
        titleLabel.textColor = ChatTranscriptTheme.primaryText
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isUserInteractionEnabled = false
        host.addSubview(titleLabel)

        breakdownLabel.font = UIFont.systemFont(ofSize: 12, weight: .regular)
        breakdownLabel.textColor = ChatTranscriptTheme.secondaryText
        breakdownLabel.lineBreakMode = .byTruncatingTail
        breakdownLabel.isUserInteractionEnabled = false
        breakdownLabel.isHidden = true
        host.addSubview(breakdownLabel)

        spinner.transform = CGAffineTransform(scaleX: 0.65, y: 0.65)
        spinner.hidesWhenStopped = true
        spinner.isUserInteractionEnabled = false
        host.addSubview(spinner)

        durationLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        durationLabel.textColor = ChatTranscriptTheme.tertiaryText
        durationLabel.isUserInteractionEnabled = false
        durationLabel.isHidden = true
        host.addSubview(durationLabel)

        chevronView.image = UIImage(
            systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        )
        chevronView.tintColor = ChatTranscriptTheme.tertiaryText.withAlphaComponent(0.75)
        chevronView.contentMode = .scaleAspectFit
        chevronView.isUserInteractionEnabled = false
        host.addSubview(chevronView)

        isAccessibilityElement = true
        accessibilityTraits = .button
        tapGesture.cancelsTouchesInView = false
        addGestureRecognizer(tapGesture)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: WorkRunSummaryBlockCell, _) in
            self.refreshSurfaceAppearance(isError: self.appliedGlassErrorState ?? false, forceReload: true)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func makeGlassEffect(isError: Bool) -> UIGlassEffect {
        TranscriptLiquidGlass.makeCapsuleEffect(isError: isError)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        spinner.stopAnimating()
        onToggle = nil
    }

    func configure(presentation: WorkRunPresentation, onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
        self.isRunningState = presentation.isActive

        refreshSurfaceAppearance(isError: presentation.hasError, forceReload: false)

        let effectiveTint: UIColor = if presentation.hasError {
            .systemRed
        } else if presentation.isActive {
            .systemBlue
        } else {
            ChatTranscriptTheme.secondaryText
        }
        badgeView.backgroundColor = effectiveTint.withAlphaComponent(0.12)

        let symbolName: String = if presentation.hasError {
            "exclamationmark.circle.fill"
        } else if presentation.isActive {
            "sparkles"
        } else {
            "checklist"
        }
        iconView.image = UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        )
        iconView.tintColor = effectiveTint

        titleLabel.text = presentation.title
        if let breakdown = presentation.breakdown, !breakdown.isEmpty {
            breakdownLabel.text = breakdown
            breakdownLabel.isHidden = false
            accessibilityLabel = "\(presentation.title), \(breakdown)"
        } else {
            breakdownLabel.text = nil
            breakdownLabel.isHidden = true
            accessibilityLabel = presentation.title
        }

        if presentation.isActive {
            spinner.startAnimating()
            durationLabel.isHidden = true
            hasDuration = false
        } else {
            spinner.stopAnimating()
            if let dur = presentation.durationText, !dur.isEmpty {
                durationLabel.text = dur
                durationLabel.isHidden = false
                hasDuration = true
            } else {
                durationLabel.text = nil
                durationLabel.isHidden = true
                hasDuration = false
            }
        }

        setNeedsLayout()
        layoutIfNeeded()
    }

    private func refreshSurfaceAppearance(isError: Bool, forceReload: Bool) {
        if forceReload || appliedGlassErrorState != isError {
            appliedGlassErrorState = isError
            glassEffectView.effect = Self.makeGlassEffect(isError: isError)
        }
    }

    @objc private func handleToggle() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onToggle?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        guard b.width > 1, b.height > 1 else { return }
        glassEffectView.frame = b

        let hostBounds = surfaceContainer.bounds
        var trailingMinX = hostBounds.width - 12

        func placeTrailing(_ view: UIView, size: CGSize) {
            let x = trailingMinX - size.width
            let y = floor((hostBounds.height - size.height) / 2)
            view.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
            trailingMinX = x - 5
        }

        placeTrailing(chevronView, size: CGSize(width: 9, height: 11))
        if hasDuration && !durationLabel.isHidden {
            let durW = ceil(durationLabel.sizeThatFits(CGSize(width: 72, height: 16)).width)
            placeTrailing(durationLabel, size: CGSize(width: durW, height: 16))
        }
        if isRunningState {
            let x = trailingMinX - 14
            let y = floor((hostBounds.height - 14) / 2)
            spinner.center = CGPoint(x: x + 7, y: y + 7)
            trailingMinX = x - 5
        }

        let trailingBoundary = trailingMinX + 5
        let badgeSize: CGFloat = 24
        badgeView.frame = CGRect(
            x: 9,
            y: floor((hostBounds.height - badgeSize) / 2),
            width: badgeSize,
            height: badgeSize
        )
        badgeView.layer.cornerRadius = badgeSize / 2
        iconView.frame = CGRect(x: 5.5, y: 5.5, width: 13, height: 13)

        let contentX = badgeView.frame.maxX + 8
        let contentMaxW = max(1, trailingBoundary - 8 - contentX)
        let titleW = min(contentMaxW, ceil(titleLabel.sizeThatFits(CGSize(width: contentMaxW, height: 20)).width))
        titleLabel.frame = CGRect(x: contentX, y: floor((hostBounds.height - 20) / 2), width: titleW, height: 20)

        let breakdownX = titleLabel.frame.maxX + 7
        let breakdownW = max(0, contentX + contentMaxW - breakdownX)
        breakdownLabel.frame = CGRect(x: breakdownX, y: floor((hostBounds.height - 18) / 2), width: breakdownW, height: 18)
    }
}

// MARK: - 10. CenteredNoticeBlockCell (Understated Apple Pill Capsule)

final class CenteredNoticeBlockCell: UICollectionViewCell {
    static let reuseID = "CenteredNoticeBlockCell"

    private let pillView = UIView()
    private let iconView = UIImageView()
    private let textLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear

        pillView.backgroundColor = UIColor.quaternarySystemFill
        pillView.layer.cornerRadius = 13
        pillView.layer.cornerCurve = .continuous
        contentView.addSubview(pillView)

        iconView.contentMode = .scaleAspectFit
        pillView.addSubview(iconView)

        textLabel.font = UIFont.systemFont(ofSize: 12, weight: .medium)
        textLabel.textColor = ChatTranscriptTheme.secondaryText
        textLabel.textAlignment = .center
        textLabel.lineBreakMode = .byTruncatingTail
        pillView.addSubview(textLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(icon: String, tint: UIColor, text: String) {
        iconView.image = UIImage(
            systemName: icon,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        )
        iconView.tintColor = tint
        textLabel.text = text
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        let maxTextW = max(40, b.width - 56)
        let textSize = textLabel.sizeThatFits(CGSize(width: maxTextW, height: b.height))
        let textW = min(maxTextW, ceil(textSize.width))
        let iconW: CGFloat = 12
        let pillH: CGFloat = 26
        let pillW = min(b.width, iconW + 6 + textW + 24)
        let pillX = (b.width - pillW) / 2
        let pillY = (b.height - pillH) / 2

        pillView.frame = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        iconView.frame = CGRect(x: 11, y: (pillH - 12) / 2, width: iconW, height: 12)
        textLabel.frame = CGRect(x: 11 + iconW + 6, y: 0, width: max(1, pillW - 22 - iconW - 6), height: pillH)
    }
}

// MARK: - 12. TurnStatusNoticeBlockCell (Structured Error Card + Calm Inline Stop Strip)

final class TurnStatusNoticeBlockCell: UICollectionViewCell {
    static let reuseID = "TurnStatusNoticeBlockCell"

    private let cardView = UIView()
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let summaryTextView = ChatSelectableTextView()
    private let diagnosticContainer = UIView()
    private let diagnosticTextView = ChatSelectableTextView()
    private let copyDiagnosticButton = UIButton(type: .system)
    private let primaryActionButton = UIButton(type: .system)
    private let secondaryActionButton = UIButton(type: .system)
    private let detailsToggleButton = UIButton(type: .system)
    private let branchStepper = ChatBranchStepperView()

    private var presentation: TurnNoticePresentation?
    private var isDetailExpanded: Bool = false
    private var hasBranchStepper: Bool = false
    private var onAction: ((TurnRecoveryAction) -> Void)?
    private var onToggleDetails: (() -> Void)?
    private var resetCopyWorkItem: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear

        cardView.layer.cornerRadius = ChatTranscriptTheme.cardCornerRadius
        cardView.layer.cornerCurve = .continuous
        cardView.layer.borderWidth = 0.5
        contentView.addSubview(cardView)

        iconView.contentMode = .scaleAspectFit
        cardView.addSubview(iconView)

        titleLabel.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.numberOfLines = 0
        cardView.addSubview(titleLabel)

        cardView.addSubview(summaryTextView)

        diagnosticContainer.isHidden = true
        diagnosticContainer.backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.55)
        diagnosticContainer.layer.cornerRadius = 10
        diagnosticContainer.layer.cornerCurve = .continuous
        cardView.addSubview(diagnosticContainer)

        diagnosticContainer.addSubview(diagnosticTextView)

        copyDiagnosticButton.setImage(
            UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)),
            for: .normal
        )
        copyDiagnosticButton.tintColor = ChatTranscriptTheme.secondaryText
        copyDiagnosticButton.accessibilityLabel = String(localized: "Copy error details")
        copyDiagnosticButton.addTarget(self, action: #selector(handleCopyDiagnostic), for: .touchUpInside)
        diagnosticContainer.addSubview(copyDiagnosticButton)

        primaryActionButton.addTarget(self, action: #selector(handlePrimaryAction), for: .touchUpInside)
        cardView.addSubview(primaryActionButton)

        secondaryActionButton.addTarget(self, action: #selector(handleSecondaryAction), for: .touchUpInside)
        cardView.addSubview(secondaryActionButton)

        detailsToggleButton.addTarget(self, action: #selector(handleToggleDetails), for: .touchUpInside)
        cardView.addSubview(detailsToggleButton)

        branchStepper.isHidden = true
        contentView.addSubview(branchStepper)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetCopyWorkItem?.cancel()
        resetCopyWorkItem = nil
        branchStepper.reset()
        branchStepper.isHidden = true
        diagnosticContainer.isHidden = true
        onAction = nil
        onToggleDetails = nil
        presentation = nil
    }

    func configure(
        presentation: TurnNoticePresentation,
        isExpanded: Bool,
        branchInfo: BranchSiblingInfo?,
        isInteractive: Bool,
        onAction: @escaping (TurnRecoveryAction) -> Void,
        onToggleDetails: @escaping () -> Void,
        onSwitchBranch: @escaping (UUID) -> Void
    ) {
        self.presentation = presentation
        self.isDetailExpanded = isExpanded
        self.hasBranchStepper = (branchInfo != nil)
        self.onAction = onAction
        self.onToggleDetails = onToggleDetails

        let isError = (presentation.style == .error)
        let isCancelled = (presentation.style == .cancelled)

        let accent: UIColor = isError ? .systemRed : ChatTranscriptTheme.secondaryText
        cardView.backgroundColor = isError
            ? UIColor.systemRed.withAlphaComponent(0.08)
            : ChatTranscriptTheme.cardFill
        cardView.layer.borderColor = isError
            ? UIColor.systemRed.withAlphaComponent(0.20).cgColor
            : ChatTranscriptTheme.cardBorder.cgColor

        iconView.image = UIImage(
            systemName: presentation.iconName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: isCancelled ? 14 : 16, weight: .medium)
        )
        iconView.tintColor = accent

        titleLabel.text = presentation.title
        titleLabel.font = UIFont.systemFont(ofSize: isCancelled ? 13 : 14, weight: isCancelled ? .medium : .semibold)
        titleLabel.textColor = isError ? .systemRed : (isCancelled ? ChatTranscriptTheme.secondaryText : ChatTranscriptTheme.primaryText)

        summaryTextView.isHidden = presentation.summary.isEmpty
        if !presentation.summary.isEmpty {
            summaryTextView.attributedText = NSAttributedString(
                string: presentation.summary,
                attributes: [
                    .font: UIFont.systemFont(ofSize: 13),
                    .foregroundColor: ChatTranscriptTheme.secondaryText,
                ]
            )
        }

        if isExpanded, let diag = presentation.diagnosticDetail, !diag.isEmpty {
            diagnosticContainer.isHidden = false
            diagnosticTextView.attributedText = NSAttributedString(
                string: diag,
                attributes: [
                    .font: UIFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
                    .foregroundColor: ChatTranscriptTheme.secondaryText,
                ]
            )
        } else {
            diagnosticContainer.isHidden = true
        }

        if let primary = presentation.primaryAction {
            primaryActionButton.isHidden = false
            primaryActionButton.configuration = Self.makeActionButtonConfig(
                title: primary.localizedLabel,
                tint: isError ? .systemRed : .tintColor,
                emphasized: true
            )
        } else {
            primaryActionButton.isHidden = true
        }

        if let secondary = presentation.secondaryAction {
            secondaryActionButton.isHidden = false
            secondaryActionButton.configuration = Self.makeActionButtonConfig(
                title: secondary.localizedLabel,
                tint: ChatTranscriptTheme.secondaryText,
                emphasized: false
            )
        } else {
            secondaryActionButton.isHidden = true
        }

        if presentation.diagnosticDetail != nil {
            detailsToggleButton.isHidden = false
            var toggleCfg = UIButton.Configuration.plain()
            toggleCfg.title = isExpanded ? String(localized: "Hide Details") : String(localized: "Details")
            toggleCfg.baseForegroundColor = ChatTranscriptTheme.secondaryText
            toggleCfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
            toggleCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = UIFont.systemFont(ofSize: 12, weight: .medium)
                return out
            }
            detailsToggleButton.configuration = toggleCfg
        } else {
            detailsToggleButton.isHidden = true
        }

        if let branchInfo {
            branchStepper.isHidden = false
            branchStepper.configure(
                branchInfo: branchInfo,
                isInteractive: isInteractive,
                onSwitchBranch: onSwitchBranch
            )
        } else {
            branchStepper.isHidden = true
        }

        setNeedsLayout()
    }

    private static func makeActionButtonConfig(
        title: String,
        tint: UIColor,
        emphasized: Bool
    ) -> UIButton.Configuration {
        var cfg = UIButton.Configuration.filled()
        cfg.title = title
        cfg.cornerStyle = .capsule
        cfg.baseBackgroundColor = emphasized
            ? tint.withAlphaComponent(0.14)
            : UIColor.secondarySystemFill.withAlphaComponent(0.75)
        cfg.baseForegroundColor = emphasized ? tint : ChatTranscriptTheme.primaryText
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
            return out
        }
        return cfg
    }

    @objc private func handlePrimaryAction() {
        guard let action = presentation?.primaryAction else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onAction?(action)
    }

    @objc private func handleSecondaryAction() {
        guard let action = presentation?.secondaryAction else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onAction?(action)
    }

    @objc private func handleToggleDetails() {
        onToggleDetails?()
    }

    @objc private func handleCopyDiagnostic() {
        guard let diag = presentation?.diagnosticDetail, !diag.isEmpty else { return }
        UIPasteboard.general.string = diag
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        copyDiagnosticButton.setImage(
            UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)),
            for: .normal
        )
        copyDiagnosticButton.tintColor = .systemGreen
        resetCopyWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.copyDiagnosticButton.setImage(
                UIImage(systemName: "doc.on.doc", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)),
                for: .normal
            )
            self?.copyDiagnosticButton.tintColor = ChatTranscriptTheme.secondaryText
        }
        resetCopyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        let stepperReserve: CGFloat = hasBranchStepper
            ? (ChatBlockMetrics.branchStepperTopSpacing + ChatBlockMetrics.branchStepperHeight)
            : 0
        let cardH = max(36, b.height - stepperReserve)
        cardView.frame = CGRect(x: 0, y: 0, width: b.width, height: cardH)

        if presentation?.style == .cancelled {
            iconView.frame = CGRect(x: 12, y: (cardH - 16) / 2, width: 16, height: 16)
            var trailingX = b.width - 10
            let btnH: CGFloat = 26
            if !secondaryActionButton.isHidden {
                let sz = secondaryActionButton.sizeThatFits(CGSize(width: 110, height: btnH))
                let w = ceil(sz.width)
                secondaryActionButton.frame = CGRect(x: trailingX - w, y: (cardH - btnH) / 2, width: w, height: btnH)
                trailingX -= (w + 6)
            }
            if !primaryActionButton.isHidden {
                let sz = primaryActionButton.sizeThatFits(CGSize(width: 110, height: btnH))
                let w = ceil(sz.width)
                primaryActionButton.frame = CGRect(x: trailingX - w, y: (cardH - btnH) / 2, width: w, height: btnH)
                trailingX -= (w + 6)
            }
            titleLabel.frame = CGRect(x: 34, y: 0, width: max(1, trailingX - 38), height: cardH)
            summaryTextView.frame = .zero
            diagnosticContainer.frame = .zero
            detailsToggleButton.frame = .zero
        } else {
            iconView.frame = CGRect(x: 14, y: 14, width: 18, height: 18)
            let textX: CGFloat = 41
            let textW = max(1, b.width - textX - 14)

            let titleH = ceil(
                CoreTextMeasure.height(
                    for: NSAttributedString(
                        string: presentation?.title ?? "",
                        attributes: [.font: UIFont.systemFont(ofSize: 14, weight: .semibold)]
                    ),
                    width: textW
                )
            )
            titleLabel.frame = CGRect(x: textX, y: 14, width: textW, height: max(18, titleH))
            var y = titleLabel.frame.maxY

            if !summaryTextView.isHidden, let summary = presentation?.summary {
                let summaryH = ceil(
                    CoreTextMeasure.height(
                        for: NSAttributedString(
                            string: summary,
                            attributes: [.font: UIFont.systemFont(ofSize: 13)]
                        ),
                        width: textW
                    )
                )
                summaryTextView.frame = CGRect(x: textX, y: y + 4, width: textW, height: max(16, summaryH))
                y = summaryTextView.frame.maxY
            } else {
                summaryTextView.frame = .zero
            }

            if !diagnosticContainer.isHidden, let diag = presentation?.diagnosticDetail {
                let containerW = max(1, b.width - 28)
                let diagTextW = max(1, containerW - 36)
                let diagH = ceil(
                    CoreTextMeasure.height(
                        for: NSAttributedString(
                            string: diag,
                            attributes: [.font: UIFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)]
                        ),
                        width: diagTextW
                    )
                )
                let containerH = diagH + 18
                diagnosticContainer.frame = CGRect(x: 14, y: y + 10, width: containerW, height: containerH)
                diagnosticTextView.frame = CGRect(x: 10, y: 9, width: diagTextW, height: diagH)
                copyDiagnosticButton.frame = CGRect(x: containerW - 28, y: 6, width: 24, height: 24)
                y = diagnosticContainer.frame.maxY
            } else {
                diagnosticContainer.frame = .zero
            }

            let hasActions = !primaryActionButton.isHidden || !secondaryActionButton.isHidden || !detailsToggleButton.isHidden
            if hasActions {
                let actionY = y + 12
                let actionH: CGFloat = 28
                var leadingX: CGFloat = 14
                if !primaryActionButton.isHidden {
                    let sz = primaryActionButton.sizeThatFits(CGSize(width: 160, height: actionH))
                    let w = ceil(sz.width)
                    primaryActionButton.frame = CGRect(x: leadingX, y: actionY, width: w, height: actionH)
                    leadingX += w + 8
                }
                if !secondaryActionButton.isHidden {
                    let sz = secondaryActionButton.sizeThatFits(CGSize(width: 140, height: actionH))
                    let w = ceil(sz.width)
                    secondaryActionButton.frame = CGRect(x: leadingX, y: actionY, width: w, height: actionH)
                    leadingX += w + 8
                }
                if !detailsToggleButton.isHidden {
                    let sz = detailsToggleButton.sizeThatFits(CGSize(width: 110, height: actionH))
                    let w = ceil(sz.width)
                    detailsToggleButton.frame = CGRect(x: max(leadingX, b.width - 14 - w), y: actionY, width: w, height: actionH)
                }
            }
        }

        if hasBranchStepper {
            let size = branchStepper.sizeThatFits(CGSize(width: b.width, height: ChatBlockMetrics.branchStepperHeight))
            branchStepper.frame = CGRect(
                x: 0,
                y: cardH + ChatBlockMetrics.branchStepperTopSpacing,
                width: size.width,
                height: ChatBlockMetrics.branchStepperHeight
            )
        }
    }
}

// MARK: - 13. LiveStatusBlockCell (Thinking / Retrying Countdown / Stopping / Paused)

final class LiveStatusBlockCell: UICollectionViewCell {
    static let reuseID = "LiveStatusBlockCell"

    private let typingContainer = UIView()
    private let orbHalo = UIView()
    private let orbCore = UIView()
    private let thinkingLabel = AppleShimmerLabel()

    private let pausedCard = UIView()
    private let pauseIcon = UIImageView()
    private let pauseLabel = UILabel()
    private let resumeButton = UIButton(type: .system)

    private var onResume: (() -> Void)?
    private var retryCountdownTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear

        contentView.addSubview(typingContainer)

        orbHalo.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.22)
        orbHalo.layer.cornerRadius = 7
        typingContainer.addSubview(orbHalo)

        orbCore.backgroundColor = .systemBlue
        orbCore.layer.cornerRadius = 3.5
        typingContainer.addSubview(orbCore)

        thinkingLabel.text = String(localized: "Thinking…")
        thinkingLabel.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
        thinkingLabel.textColor = ChatTranscriptTheme.secondaryText
        typingContainer.addSubview(thinkingLabel)

        pausedCard.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.08)
        pausedCard.layer.cornerRadius = ChatTranscriptTheme.cardCornerRadius
        pausedCard.layer.cornerCurve = .continuous
        pausedCard.layer.borderWidth = 0.5
        pausedCard.layer.borderColor = UIColor.systemOrange.withAlphaComponent(0.22).cgColor
        contentView.addSubview(pausedCard)

        pauseIcon.image = UIImage(
            systemName: "pause.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16)
        )
        pauseIcon.tintColor = .systemOrange
        pausedCard.addSubview(pauseIcon)

        pauseLabel.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
        pauseLabel.textColor = ChatTranscriptTheme.secondaryText
        pauseLabel.lineBreakMode = .byTruncatingTail
        pausedCard.addSubview(pauseLabel)

        var cfg = UIButton.Configuration.filled()
        cfg.title = String(localized: "Resume")
        cfg.cornerStyle = .capsule
        cfg.baseBackgroundColor = UIColor.systemOrange.withAlphaComponent(0.15)
        cfg.baseForegroundColor = .systemOrange
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
            return out
        }
        resumeButton.configuration = cfg
        resumeButton.addTarget(self, action: #selector(handleResume), for: .touchUpInside)
        pausedCard.addSubview(resumeButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        stopThinkingAnimation()
        retryCountdownTask?.cancel()
        retryCountdownTask = nil
        onResume = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            retryCountdownTask?.cancel()
            retryCountdownTask = nil
        }
    }

    func configure(state: ChatLiveStatusState, onResume: @escaping () -> Void) {
        self.onResume = onResume
        retryCountdownTask?.cancel()
        retryCountdownTask = nil

        switch state {
        case .typing:
            typingContainer.isHidden = false
            pausedCard.isHidden = true
            orbCore.backgroundColor = .systemBlue
            orbHalo.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.22)
            thinkingLabel.text = String(localized: "Thinking…")
            startThinkingAnimation()

        case .retrying(let retry):
            typingContainer.isHidden = false
            pausedCard.isHidden = true
            orbCore.backgroundColor = .systemOrange
            orbHalo.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.24)
            let initialSeconds = Int(ceil(Double(retry.delayMilliseconds) / 1_000.0))
            thinkingLabel.text = retry.localizedStatusLine(remainingSeconds: initialSeconds)
            startThinkingAnimation()
            if initialSeconds > 0 {
                retryCountdownTask = Task { @MainActor [weak self] in
                    var remaining = initialSeconds
                    while remaining > 0 && !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        guard !Task.isCancelled, let self else { return }
                        remaining = max(0, remaining - 1)
                        self.thinkingLabel.text = retry.localizedStatusLine(remainingSeconds: remaining)
                    }
                }
            }

        case .stopping:
            typingContainer.isHidden = false
            pausedCard.isHidden = true
            orbCore.backgroundColor = ChatTranscriptTheme.secondaryText
            orbHalo.backgroundColor = ChatTranscriptTheme.secondaryText.withAlphaComponent(0.20)
            thinkingLabel.text = String(localized: "Stopping…")
            startThinkingAnimation()

        case .paused(let reason):
            typingContainer.isHidden = true
            pausedCard.isHidden = false
            stopThinkingAnimation()
            pauseLabel.text = String(localized: "Paused: \(reason)")
        }
        setNeedsLayout()
    }

    private func startThinkingAnimation() {
        thinkingLabel.setShimmering(true)
        if orbHalo.layer.animation(forKey: "orbBreath") == nil {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.72
            scale.toValue = 1.28

            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = 0.65
            opacity.toValue = 0.15

            let group = CAAnimationGroup()
            group.animations = [scale, opacity]
            group.duration = 1.35
            group.autoreverses = true
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            orbHalo.layer.add(group, forKey: "orbBreath")
        }
    }

    private func stopThinkingAnimation() {
        thinkingLabel.setShimmering(false)
        orbHalo.layer.removeAllAnimations()
    }

    @objc private func handleResume() {
        onResume?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        typingContainer.frame = b
        let midY = b.height / 2

        orbHalo.frame = CGRect(x: 0, y: midY - 7, width: 14, height: 14)
        orbCore.frame = CGRect(x: 3.5, y: midY - 3.5, width: 7, height: 7)
        thinkingLabel.frame = CGRect(x: 20, y: 0, width: max(1, b.width - 20), height: b.height)

        pausedCard.frame = b
        pauseIcon.frame = CGRect(x: 14, y: (b.height - 18) / 2, width: 18, height: 18)
        let btnSize = resumeButton.sizeThatFits(CGSize(width: 96, height: 28))
        let btnW = ceil(btnSize.width)
        let btnH: CGFloat = 28
        resumeButton.frame = CGRect(x: b.width - 14 - btnW, y: (b.height - btnH) / 2, width: btnW, height: btnH)
        pauseLabel.frame = CGRect(x: 41, y: 0, width: max(1, resumeButton.frame.minX - 51), height: b.height)
    }
}
