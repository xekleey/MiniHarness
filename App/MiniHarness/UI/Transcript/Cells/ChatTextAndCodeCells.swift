import UIKit

// MARK: - Shared Non-Scrolling Selectable UITextView (TextKit 2 + Rounded Inline Code Pills)

final class ChatSelectableTextView: UITextView {
    private let inlineCodePillLayer = CAShapeLayer()
    private var hasInlineCodePills: Bool = false

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        configureDefaults()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureDefaults()
    }

    override var attributedText: NSAttributedString! {
        didSet {
            detectInlineCodePills()
            setNeedsLayout()
        }
    }

    private func configureDefaults() {
        backgroundColor = .clear
        isEditable = false
        isSelectable = true
        isScrollEnabled = false
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        adjustsFontForContentSizeCategory = false
        dataDetectorTypes = []
        linkTextAttributes = [
            .foregroundColor: ChatTranscriptTheme.link,
        ]

        inlineCodePillLayer.fillColor = ChatTranscriptTheme.inlineCodeBackground.resolvedColor(with: traitCollection).cgColor
        inlineCodePillLayer.zPosition = -1
        layer.insertSublayer(inlineCodePillLayer, at: 0)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ChatSelectableTextView, _) in
            self.inlineCodePillLayer.fillColor = ChatTranscriptTheme.inlineCodeBackground
                .resolvedColor(with: self.traitCollection).cgColor
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateInlineCodePillPath()
    }

    private func detectInlineCodePills() {
        guard let attr = attributedText, attr.length > 0 else {
            hasInlineCodePills = false
            inlineCodePillLayer.path = nil
            return
        }
        var found = false
        attr.enumerateAttribute(
            ChatTranscriptTheme.inlineCodePillKey,
            in: NSRange(location: 0, length: attr.length),
            options: []
        ) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        hasInlineCodePills = found
        if !found {
            inlineCodePillLayer.path = nil
        }
    }

    private func updateInlineCodePillPath() {
        guard hasInlineCodePills,
              let attr = attributedText,
              attr.length > 0,
              bounds.width > 1,
              bounds.height > 1 else {
            inlineCodePillLayer.path = nil
            return
        }

        let combined = UIBezierPath()
        let cornerRadius = ChatTranscriptTheme.inlineCodeCornerRadius

        if let textLayoutManager, let contentManager = textLayoutManager.textContentManager {
            textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
            let docStart = contentManager.documentRange.location

            attr.enumerateAttribute(
                ChatTranscriptTheme.inlineCodePillKey,
                in: NSRange(location: 0, length: attr.length),
                options: []
            ) { value, nsRange, _ in
                guard value != nil,
                      let startLoc = contentManager.location(docStart, offsetBy: nsRange.location),
                      let endLoc = contentManager.location(startLoc, offsetBy: nsRange.length),
                      let textRange = NSTextRange(location: startLoc, end: endLoc) else {
                    return
                }

                let runFont = attr.attribute(.font, at: nsRange.location, effectiveRange: nil) as? UIFont
                let targetLineHeight = runFont.map { ceil($0.lineHeight) + 3.0 }

                textLayoutManager.enumerateTextSegments(
                    in: textRange,
                    type: .selection,
                    options: [.rangeNotRequired]
                ) { _, frame, _, _ in
                    guard frame.width > 0.5, frame.height > 0.5 else { return true }
                    let pillH = min(frame.height, targetLineHeight ?? frame.height)
                    let minX = max(0, frame.minX - 2.5)
                    let expanded = CGRect(
                        x: minX,
                        y: max(0, frame.minY + 0.5),
                        width: min(self.bounds.width - minX, frame.width + 5.0),
                        height: max(12, pillH)
                    )
                    combined.append(UIBezierPath(roundedRect: expanded, cornerRadius: cornerRadius))
                    return true
                }
            }
        }

        inlineCodePillLayer.frame = bounds
        inlineCodePillLayer.fillColor = ChatTranscriptTheme.inlineCodeBackground
            .resolvedColor(with: traitCollection).cgColor
        inlineCodePillLayer.path = combined.isEmpty ? nil : combined.cgPath
    }

    /// Returns `true` when `point` (in receiver coordinates) hits an attributed `.link` run.
    func isLink(at point: CGPoint) -> Bool {
        guard let attr = attributedText, attr.length > 0 else { return false }
        guard let position = closestPosition(to: point) else { return false }
        let offset = self.offset(from: beginningOfDocument, to: position)
        guard offset >= 0, offset < attr.length else { return false }
        if attr.attribute(.link, at: offset, effectiveRange: nil) != nil {
            return true
        }
        if offset > 0, attr.attribute(.link, at: offset - 1, effectiveRange: nil) != nil {
            return true
        }
        return false
    }
}

// MARK: - 1. MarkdownTextBlockCell (Paragraph, Heading, List Item, BlockQuote)

final class MarkdownTextBlockCell: UICollectionViewCell, UITextViewDelegate {
    static let reuseID = "MarkdownTextBlockCell"

    private let textView = ChatSelectableTextView()
    private let markerLabel = UILabel()
    private var quoteBars: [UIView] = []
    private var currentStyle: RichTextBlockStyle = .paragraph
    private var onOpenURL: ((URL) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        textView.delegate = self

        markerLabel.textAlignment = .right
        markerLabel.isHidden = true

        contentView.addSubview(markerLabel)
        contentView.addSubview(textView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onOpenURL = nil
        markerLabel.isHidden = true
        for bar in quoteBars { bar.isHidden = true }
    }

    func configure(
        text: ImmutableAttributedText,
        style: RichTextBlockStyle,
        onOpenURL: @escaping (URL) -> Void
    ) {
        self.onOpenURL = onOpenURL
        self.currentStyle = style
        textView.attributedText = text.storage

        switch style {
        case .paragraph, .heading:
            markerLabel.isHidden = true
            for bar in quoteBars { bar.isHidden = true }

        case .listItem(_, let marker):
            for bar in quoteBars { bar.isHidden = true }
            let isOrdered = marker.last == "."
            markerLabel.font = isOrdered
                ? UIFont.monospacedDigitSystemFont(ofSize: 15.0, weight: .medium)
                : UIFont.systemFont(ofSize: 16.5, weight: .semibold)
            markerLabel.textColor = isOrdered
                ? ChatTranscriptTheme.secondaryText
                : ChatTranscriptTheme.tertiaryText
            markerLabel.text = marker
            markerLabel.isHidden = false

        case .blockQuote(let depth):
            markerLabel.isHidden = true
            let clamped = max(1, min(depth, 4))
            while quoteBars.count < clamped {
                let bar = UIView()
                bar.layer.cornerRadius = ChatBlockMetrics.quoteBarWidth / 2
                bar.layer.cornerCurve = .continuous
                contentView.addSubview(bar)
                quoteBars.append(bar)
            }
            for (idx, bar) in quoteBars.enumerated() {
                bar.isHidden = idx >= clamped
                bar.backgroundColor = idx == 0
                    ? ChatTranscriptTheme.quoteBar
                    : ChatTranscriptTheme.quoteBarNested
            }
        }

        setNeedsLayout()
        layoutIfNeeded()
    }

    /// Zero-flicker in-place streaming update (no re-dequeue, no animation).
    func updateInPlace(text: ImmutableAttributedText) {
        textView.attributedText = text.storage
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let leadingInset = ChatBlockHeightCalculator.richTextLeadingInset(for: currentStyle)

        switch currentStyle {
        case .paragraph, .heading:
            textView.frame = bounds

        case .listItem(let indentLevel, _):
            let indent = CGFloat(indentLevel) * ChatBlockMetrics.listIndentStep
            markerLabel.frame = CGRect(
                x: indent,
                y: 0,
                width: ChatBlockMetrics.listMarkerWidth - 7,
                height: 22
            )
            textView.frame = CGRect(
                x: leadingInset,
                y: 0,
                width: max(1, bounds.width - leadingInset),
                height: bounds.height
            )

        case .blockQuote(let depth):
            let clamped = max(1, min(depth, 4))
            let step = ChatBlockMetrics.quoteBarWidth + ChatBlockMetrics.quoteTextLeading
            for idx in 0..<min(clamped, quoteBars.count) {
                quoteBars[idx].frame = CGRect(
                    x: CGFloat(idx) * step,
                    y: 2,
                    width: ChatBlockMetrics.quoteBarWidth,
                    height: max(16, bounds.height - 4)
                )
            }
            textView.frame = CGRect(
                x: leadingInset,
                y: 2,
                width: max(1, bounds.width - leadingInset),
                height: max(1, bounds.height - 4)
            )
        }
    }

    func textView(
        _ textView: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
    ) -> UIAction? {
        if case .link(let url) = textItem.content {
            return UIAction { [weak self] _ in
                self?.onOpenURL?(url)
            }
        }
        return defaultAction
    }
}

// MARK: - 2. CodeBlockCell (Apple DocC / Xcode Clean Elevated Surface + Trailing Scroll Fade)

final class CodeBlockCell: UICollectionViewCell, UIScrollViewDelegate {
    static let reuseID = "CodeBlockCell"

    private let cardView = UIView()
    private let headerView = UIView()
    private let languageLabel = UILabel()
    private let previewButton = UIButton(type: .system)
    private let copyButton = UIButton(type: .system)
    private let dividerView = UIView()
    private let horizontalScrollView = UIScrollView()
    private let codeTextView = ChatSelectableTextView()
    private let trailingFadeLayer = CAGradientLayer()

    private var rawCode: String = ""
    private var previewKind: CodeBlockPreviewDetector.Kind?
    private var baseDirectoryURL: URL?
    private var onPreviewWeb: ((LocalWebPreviewTarget) -> Void)?
    private var resetCopyWorkItem: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear

        cardView.backgroundColor = ChatTranscriptTheme.codeBlockFill
        cardView.layer.cornerRadius = ChatTranscriptTheme.cardCornerRadius
        cardView.layer.cornerCurve = .continuous
        cardView.layer.borderWidth = 0.5
        cardView.layer.borderColor = ChatTranscriptTheme.cardBorder.cgColor
        cardView.clipsToBounds = true
        contentView.addSubview(cardView)

        headerView.backgroundColor = .clear
        cardView.addSubview(headerView)

        languageLabel.font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
        languageLabel.textColor = ChatTranscriptTheme.secondaryText
        headerView.addSubview(languageLabel)

        var previewCfg = UIButton.Configuration.filled()
        previewCfg.title = String(localized: "Preview")
        previewCfg.image = UIImage(
            systemName: "play.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        )
        previewCfg.imagePadding = 4.5
        previewCfg.cornerStyle = .capsule
        previewCfg.baseBackgroundColor = UIColor.systemBlue.withAlphaComponent(0.12)
        previewCfg.baseForegroundColor = .systemBlue
        previewCfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        previewCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 11.5, weight: .semibold)
            return out
        }
        previewButton.configuration = previewCfg
        previewButton.addTarget(self, action: #selector(handlePreviewTap), for: .touchUpInside)
        headerView.addSubview(previewButton)

        configureCopyButton(copied: false)
        copyButton.addTarget(self, action: #selector(handleCopyTap), for: .touchUpInside)
        headerView.addSubview(copyButton)

        dividerView.backgroundColor = ChatTranscriptTheme.subtleSeparator
        cardView.addSubview(dividerView)

        horizontalScrollView.showsHorizontalScrollIndicator = false
        horizontalScrollView.showsVerticalScrollIndicator = false
        horizontalScrollView.alwaysBounceVertical = false
        horizontalScrollView.bounces = true
        horizontalScrollView.delegate = self
        cardView.addSubview(horizontalScrollView)

        codeTextView.textContainer.lineBreakMode = .byClipping
        horizontalScrollView.addSubview(codeTextView)

        trailingFadeLayer.startPoint = CGPoint(x: 0, y: 0.5)
        trailingFadeLayer.endPoint = CGPoint(x: 1, y: 0.5)
        trailingFadeLayer.isHidden = true
        cardView.layer.addSublayer(trailingFadeLayer)
        updateTrailingFadeColors()

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: CodeBlockCell, _) in
            self.cardView.layer.borderColor = ChatTranscriptTheme.cardBorder.cgColor
            self.updateTrailingFadeColors()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        resetCopyWorkItem?.cancel()
        resetCopyWorkItem = nil
        configureCopyButton(copied: false)
        onPreviewWeb = nil
        horizontalScrollView.contentOffset = .zero
        trailingFadeLayer.isHidden = true
    }

    func configure(
        language: String?,
        code: String,
        highlightedCode: ImmutableAttributedText,
        previewKind: CodeBlockPreviewDetector.Kind?,
        baseDirectoryURL: URL?,
        isStreaming: Bool,
        onPreviewWeb: ((LocalWebPreviewTarget) -> Void)?
    ) {
        self.rawCode = code
        self.previewKind = previewKind
        self.baseDirectoryURL = baseDirectoryURL
        self.onPreviewWeb = onPreviewWeb

        languageLabel.text = ChatTranscriptTheme.displayLanguageName(for: language)
        previewButton.isHidden = isStreaming || previewKind == nil || onPreviewWeb == nil
        copyButton.isHidden = isStreaming

        codeTextView.attributedText = highlightedCode.storage
        setNeedsLayout()
        layoutIfNeeded()
    }

    func updateInPlace(code: String, highlightedCode: ImmutableAttributedText) {
        self.rawCode = code
        codeTextView.attributedText = highlightedCode.storage
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        cardView.frame = bounds

        let headerH = ChatBlockMetrics.codeHeaderHeight
        headerView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: headerH)

        var rightX = bounds.width - 12
        if !copyButton.isHidden {
            let size = copyButton.sizeThatFits(CGSize(width: 120, height: 28))
            let w = ceil(size.width)
            let h: CGFloat = 26
            copyButton.frame = CGRect(x: rightX - w, y: (headerH - h) / 2, width: w, height: h)
            rightX -= (w + 4)
        }
        if !previewButton.isHidden {
            let size = previewButton.sizeThatFits(CGSize(width: 120, height: 28))
            let w = ceil(size.width)
            let h: CGFloat = 24
            previewButton.frame = CGRect(x: rightX - w, y: (headerH - h) / 2, width: w, height: h)
            rightX -= (w + 8)
        }

        languageLabel.frame = CGRect(
            x: 16,
            y: 0,
            width: max(40, rightX - 20),
            height: headerH
        )

        dividerView.frame = CGRect(
            x: 16,
            y: headerH,
            width: max(0, bounds.width - 32),
            height: ChatBlockMetrics.codeDividerHeight
        )

        let bodyY = headerH + ChatBlockMetrics.codeDividerHeight
        let bodyH = max(1, bounds.height - bodyY)
        horizontalScrollView.frame = CGRect(x: 0, y: bodyY, width: bounds.width, height: bodyH)

        let pad = ChatBlockMetrics.codeContentPadding
        let measured = codeTextView.sizeThatFits(CGSize(width: 100_000, height: 100_000))
        let innerW = max(bounds.width - pad * 2, ceil(measured.width))
        let innerH = max(bodyH - pad * 2, ceil(measured.height))
        codeTextView.frame = CGRect(x: pad, y: pad, width: innerW, height: innerH)
        horizontalScrollView.contentSize = CGSize(width: innerW + pad * 2, height: bodyH)

        trailingFadeLayer.frame = CGRect(x: bounds.width - 24, y: bodyY, width: 24, height: bodyH)
        updateTrailingFadeVisibility()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateTrailingFadeVisibility()
    }

    private func updateTrailingFadeColors() {
        let base = ChatTranscriptTheme.codeBlockFill.resolvedColor(with: traitCollection)
        trailingFadeLayer.colors = [
            base.withAlphaComponent(0).cgColor,
            base.cgColor,
        ]
    }

    private func updateTrailingFadeVisibility() {
        let maxOffset = horizontalScrollView.contentSize.width - horizontalScrollView.bounds.width
        let hasMoreRight = maxOffset > 8 && horizontalScrollView.contentOffset.x < (maxOffset - 6)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trailingFadeLayer.isHidden = !hasMoreRight
        CATransaction.commit()
    }

    @objc private func handleCopyTap() {
        UIPasteboard.general.string = rawCode
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        configureCopyButton(copied: true)
        resetCopyWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.configureCopyButton(copied: false)
        }
        resetCopyWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    @objc private func handlePreviewTap() {
        guard let previewKind, let onPreviewWeb else { return }
        let inlineKind: LocalWebPreviewTarget.InlineKind = (previewKind == .svg) ? .svg : .html
        let target = LocalWebPreviewTarget.inlineDocument(
            id: "\(previewKind.rawValue)-\(rawCode.hashValue)",
            kind: inlineKind,
            source: rawCode,
            workspaceRoot: baseDirectoryURL
        )
        onPreviewWeb(target)
    }

    private func configureCopyButton(copied: Bool) {
        var cfg = UIButton.Configuration.plain()
        cfg.title = copied ? String(localized: "Copied") : String(localized: "Copy")
        cfg.image = UIImage(
            systemName: copied ? "checkmark" : "doc.on.doc",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
        )
        cfg.imagePadding = 4.5
        cfg.baseForegroundColor = copied ? .systemGreen : ChatTranscriptTheme.secondaryText
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 6)
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12, weight: .medium)
            return out
        }
        copyButton.configuration = cfg
    }
}

// MARK: - 3. TableBlockCell (Apple HIG Horizontal-Only Hairline Table + Scroll Fade)

final class TableBlockCell: UICollectionViewCell, UIScrollViewDelegate {
    static let reuseID = "TableBlockCell"

    private let cardView = UIView()
    private let scrollView = UIScrollView()
    private let gridView = ChatTableGridView()
    private let trailingFadeLayer = CAGradientLayer()
    private var headerHeight: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear

        cardView.backgroundColor = ChatTranscriptTheme.tableBackground
        cardView.layer.cornerRadius = ChatTranscriptTheme.cardCornerRadius
        cardView.layer.cornerCurve = .continuous
        cardView.layer.borderWidth = 0.5
        cardView.layer.borderColor = ChatTranscriptTheme.tableBorder.cgColor
        cardView.clipsToBounds = true
        contentView.addSubview(cardView)

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = false
        scrollView.bounces = true
        scrollView.delegate = self
        cardView.addSubview(scrollView)

        scrollView.addSubview(gridView)

        trailingFadeLayer.startPoint = CGPoint(x: 0, y: 0.5)
        trailingFadeLayer.endPoint = CGPoint(x: 1, y: 0.5)
        trailingFadeLayer.isHidden = true
        cardView.layer.addSublayer(trailingFadeLayer)
        updateTrailingFadeColors()

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: TableBlockCell, _) in
            self.cardView.layer.borderColor = ChatTranscriptTheme.tableBorder.cgColor
            self.updateTrailingFadeColors()
            self.gridView.setNeedsDisplay()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        scrollView.contentOffset = .zero
        trailingFadeLayer.isHidden = true
    }

    func configure(
        model: CompiledTableModel,
        plannedLayout: PlannedTableLayout,
        onOpenURL: @escaping (URL) -> Void
    ) {
        headerHeight = plannedLayout.headerHeight
        gridView.configure(model: model, layout: plannedLayout, onOpenURL: onOpenURL)
        setNeedsLayout()
        layoutIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        cardView.frame = bounds
        scrollView.frame = bounds

        let contentW = max(bounds.width, gridView.plannedContentWidth)
        let contentH = bounds.height
        gridView.frame = CGRect(x: 0, y: 0, width: contentW, height: contentH)
        scrollView.contentSize = CGSize(width: contentW, height: contentH)
        scrollView.isScrollEnabled = contentW > bounds.width + 1

        let fadeY = headerHeight > 0 ? headerHeight + TableColumnPlanner.dividerWidth : 0
        trailingFadeLayer.frame = CGRect(
            x: bounds.width - 24,
            y: fadeY,
            width: 24,
            height: max(0, bounds.height - fadeY)
        )
        updateTrailingFadeVisibility()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateTrailingFadeVisibility()
    }

    private func updateTrailingFadeColors() {
        let base = ChatTranscriptTheme.tableBackground.resolvedColor(with: traitCollection)
        trailingFadeLayer.colors = [
            base.withAlphaComponent(0).cgColor,
            base.cgColor,
        ]
    }

    private func updateTrailingFadeVisibility() {
        let maxOffset = scrollView.contentSize.width - scrollView.bounds.width
        let hasMoreRight = maxOffset > 8 && scrollView.contentOffset.x < (maxOffset - 6)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trailingFadeLayer.isHidden = !hasMoreRight
        CATransaction.commit()
    }
}

private final class ChatTableGridView: UIView, UITextViewDelegate {
    private var model: CompiledTableModel?
    private var layout: PlannedTableLayout?
    private var cellViews: [ChatSelectableTextView] = []
    private var onOpenURL: ((URL) -> Void)?

    var plannedContentWidth: CGFloat {
        layout?.contentWidth ?? 0
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = ChatTranscriptTheme.tableBackground
        isOpaque = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        model: CompiledTableModel,
        layout: PlannedTableLayout,
        onOpenURL: @escaping (URL) -> Void
    ) {
        self.model = model
        self.layout = layout
        self.onOpenURL = onOpenURL

        let colCount = layout.columnWidths.count
        let totalCells = ((model.headerCells.isEmpty ? 0 : 1) + model.bodyRows.count) * colCount

        while cellViews.count < totalCells {
            let tv = ChatSelectableTextView()
            tv.delegate = self
            addSubview(tv)
            cellViews.append(tv)
        }
        for idx in totalCells..<cellViews.count {
            cellViews[idx].isHidden = true
        }

        var cursor = 0
        if !model.headerCells.isEmpty {
            for col in 0..<colCount {
                let tv = cellViews[cursor]
                tv.isHidden = false
                tv.attributedText = col < model.headerCells.count ? model.headerCells[col].storage : nil
                cursor += 1
            }
        }
        for row in model.bodyRows {
            for col in 0..<colCount {
                let tv = cellViews[cursor]
                tv.isHidden = false
                tv.attributedText = col < row.count ? row[col].storage : nil
                cursor += 1
            }
        }

        setNeedsLayout()
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let model, let layout else { return }

        let colWidths = layout.columnWidths
        let colCount = colWidths.count
        let divider = TableColumnPlanner.dividerWidth
        let hPad = TableColumnPlanner.cellHorizontalPadding

        var cursor = 0
        var y: CGFloat = 0

        if !model.headerCells.isEmpty {
            let rowH = layout.headerHeight
            let vPad = TableColumnPlanner.headerVerticalPadding
            var x: CGFloat = 0
            for col in 0..<colCount {
                let w = colWidths[col]
                if cursor < cellViews.count {
                    cellViews[cursor].frame = CGRect(
                        x: x + hPad,
                        y: y + vPad,
                        width: max(1, w - hPad * 2),
                        height: max(1, rowH - vPad * 2)
                    )
                    cursor += 1
                }
                x += w + divider
            }
            y += rowH + divider
        }

        for (rowIdx, _) in model.bodyRows.enumerated() {
            let rowH = rowIdx < layout.bodyRowHeights.count ? layout.bodyRowHeights[rowIdx] : 38
            let vPad = TableColumnPlanner.bodyVerticalPadding
            var x: CGFloat = 0
            for col in 0..<colCount {
                let w = colWidths[col]
                if cursor < cellViews.count {
                    cellViews[cursor].frame = CGRect(
                        x: x + hPad,
                        y: y + vPad,
                        width: max(1, w - hPad * 2),
                        height: max(1, rowH - vPad * 2)
                    )
                    cursor += 1
                }
                x += w + divider
            }
            y += rowH + divider
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), let model, let layout else { return }

        let divider = TableColumnPlanner.dividerWidth
        let width = bounds.width

        // Clean elevated table surface (Apple HIG: horizontal-only hairlines, zero vertical jail bars)
        ctx.setFillColor(ChatTranscriptTheme.tableBackground.resolvedColor(with: traitCollection).cgColor)
        ctx.fill(bounds)

        var y: CGFloat = 0

        if !model.headerCells.isEmpty && layout.headerHeight > 0 {
            ctx.setFillColor(ChatTranscriptTheme.tableHeaderBackground.resolvedColor(with: traitCollection).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: layout.headerHeight))
            y += layout.headerHeight
        }

        let hairlineColor = ChatTranscriptTheme.tableBorder.resolvedColor(with: traitCollection).cgColor
        let rowInset: CGFloat = TableColumnPlanner.cellHorizontalPadding

        for (rowIdx, rowH) in layout.bodyRowHeights.enumerated() {
            if y > 0 {
                ctx.setFillColor(hairlineColor)
                // Full-width separator directly under the header band; gently inset between body rows.
                let isHeaderBoundary = (!model.headerCells.isEmpty && rowIdx == 0)
                let xStart: CGFloat = isHeaderBoundary ? 0 : rowInset
                let lineW = max(0, width - xStart * 2)
                ctx.fill(CGRect(x: xStart, y: y, width: lineW, height: divider))
                y += divider
            }
            y += rowH
        }
    }

    func textView(
        _ textView: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
    ) -> UIAction? {
        if case .link(let url) = textItem.content {
            return UIAction { [weak self] _ in
                self?.onOpenURL?(url)
            }
        }
        return defaultAction
    }
}

// MARK: - 4. MathBlockCell (SwiftUIMath Cached Retina Template Image + Calm Elevated Surface)

final class MathBlockCell: UICollectionViewCell, UIContextMenuInteractionDelegate {
    static let reuseID = "MathBlockCell"

    private let cardView = UIView()
    private let scrollView = UIScrollView()
    private let formulaImageView = UIImageView()
    private var latexSource: String = ""
    private var formulaSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear

        cardView.backgroundColor = ChatTranscriptTheme.mathSurfaceFill
        cardView.layer.cornerRadius = ChatTranscriptTheme.cardCornerRadius
        cardView.layer.cornerCurve = .continuous
        cardView.layer.borderWidth = 0.5
        cardView.layer.borderColor = ChatTranscriptTheme.cardBorder.cgColor
        cardView.clipsToBounds = true
        contentView.addSubview(cardView)

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = false
        cardView.addSubview(scrollView)

        formulaImageView.contentMode = .scaleAspectFit
        formulaImageView.tintColor = ChatTranscriptTheme.primaryText
        scrollView.addSubview(formulaImageView)

        cardView.addInteraction(UIContextMenuInteraction(delegate: self))

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: MathBlockCell, _) in
            self.cardView.layer.borderColor = ChatTranscriptTheme.cardBorder.cgColor
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        scrollView.contentOffset = .zero
        formulaImageView.image = nil
    }

    func configure(latex: String, size: CGSize) {
        self.latexSource = latex
        let scale: CGFloat? = traitCollection.displayScale > 0
            ? traitCollection.displayScale
            : window?.windowScene?.screen.scale
        if let rendered = MathFormulaRasterizer.shared.render(
            latex: latex,
            style: .display,
            fontSize: 19,
            displayScale: scale
        ) {
            formulaImageView.image = rendered.image
            formulaSize = rendered.size
        } else {
            formulaImageView.image = nil
            formulaSize = size
        }
        setNeedsLayout()
        layoutIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        cardView.frame = bounds
        scrollView.frame = bounds

        let hPad = ChatBlockMetrics.mathHorizontalPadding
        let contentW = max(bounds.width, formulaSize.width + hPad * 2)
        let imgX = max(hPad, (contentW - formulaSize.width) / 2)
        let imgY = max(ChatBlockMetrics.mathVerticalPadding, (bounds.height - formulaSize.height) / 2)
        formulaImageView.frame = CGRect(x: imgX, y: imgY, width: formulaSize.width, height: formulaSize.height)
        scrollView.contentSize = CGSize(width: contentW, height: bounds.height)
        scrollView.isScrollEnabled = contentW > bounds.width + 1
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            let copy = UIAction(
                title: String(localized: "Copy LaTeX"),
                image: UIImage(systemName: "doc.on.doc")
            ) { _ in
                guard let latex = self?.latexSource else { return }
                UIPasteboard.general.string = latex
            }
            return UIMenu(children: [copy])
        }
    }
}

// MARK: - 5. ThematicBreakBlockCell (Graceful Faded Apple Hairline)

final class ThematicBreakBlockCell: UICollectionViewCell {
    static let reuseID = "ThematicBreakBlockCell"

    private let gradientLayer = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        gradientLayer.locations = [0, 0.12, 0.88, 1]
        contentView.layer.addSublayer(gradientLayer)
        updateColors()

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ThematicBreakBlockCell, _) in
            self.updateColors()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateColors() {
        let mid = ChatTranscriptTheme.divider.resolvedColor(with: traitCollection)
        let clear = mid.withAlphaComponent(0)
        gradientLayer.colors = [clear.cgColor, mid.cgColor, mid.cgColor, clear.cgColor]
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = CGRect(x: 0, y: (b.height - 0.5) / 2, width: b.width, height: 0.5)
        CATransaction.commit()
    }
}
