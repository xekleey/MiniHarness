import UIKit

/// Pure UIKit 2-line navigation bar title view populated synchronously before
/// `UINavigationController.pushViewController` so titles never flash or pop in mid-push.
@MainActor
final class ChatNavigationTitleView: UIView {
    enum SubtitleIndicator: Equatable {
        case none
        case executingDot
    }

    private let titleLabel = UILabel()
    private let dotView = UIView()
    private let subtitleLabel = UILabel()
    private let subtitleStack = UIStackView()
    private let verticalStack = UIStackView()

    private static let maxContentWidth: CGFloat = 210

    override init(frame: CGRect) {
        super.init(frame: frame)

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 1

        dotView.backgroundColor = tintColor
        dotView.layer.cornerRadius = 2.75
        dotView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 5.5),
            dotView.heightAnchor.constraint(equalToConstant: 5.5),
        ])

        subtitleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.textAlignment = .center
        subtitleLabel.numberOfLines = 1

        subtitleStack.axis = .horizontal
        subtitleStack.alignment = .center
        subtitleStack.spacing = 4
        subtitleStack.addArrangedSubview(dotView)
        subtitleStack.addArrangedSubview(subtitleLabel)

        verticalStack.axis = .vertical
        verticalStack.alignment = .center
        verticalStack.spacing = 1.5
        verticalStack.translatesAutoresizingMaskIntoConstraints = false
        verticalStack.addArrangedSubview(titleLabel)
        verticalStack.addArrangedSubview(subtitleStack)

        addSubview(verticalStack)
        NSLayoutConstraint.activate([
            verticalStack.topAnchor.constraint(equalTo: topAnchor),
            verticalStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            verticalStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            verticalStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            verticalStack.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxContentWidth),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        dotView.backgroundColor = tintColor
    }

    override var intrinsicContentSize: CGSize {
        let fitting = verticalStack.systemLayoutSizeFitting(
            CGSize(width: Self.maxContentWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .fittingSizeLevel,
            verticalFittingPriority: .fittingSizeLevel
        )
        return CGSize(width: min(ceil(fitting.width), Self.maxContentWidth), height: ceil(fitting.height))
    }

    func update(title: String, subtitle: String?, indicator: SubtitleIndicator) {
        let trimmedSubtitle = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasSubtitle = !trimmedSubtitle.isEmpty

        titleLabel.text = title
        titleLabel.font = hasSubtitle
            ? .systemFont(ofSize: 15, weight: .semibold)
            : .systemFont(ofSize: 17, weight: .semibold)
        subtitleLabel.text = hasSubtitle ? trimmedSubtitle : nil
        dotView.isHidden = !hasSubtitle || (indicator != .executingDot)
        subtitleStack.isHidden = !hasSubtitle

        invalidateIntrinsicContentSize()
        let targetSize = intrinsicContentSize
        if abs(bounds.width - targetSize.width) >= 0.5 || abs(bounds.height - targetSize.height) >= 0.5 {
            bounds = CGRect(origin: .zero, size: targetSize)
        }
    }
}
