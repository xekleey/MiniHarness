import UIKit

/// Synchronous, deterministic, O(log N) vertical block layout for `ChatTranscriptViewController`.
///
/// Key invariants:
/// - Every cell receives its exact `frame` from pre-computed `ChatBlockLayoutCache` metrics on Frame 1
///   (zero `.estimated(...)`, zero `preferredLayoutAttributesFitting`, zero multi-pass height jumps).
/// - `layoutAttributesForElements(in:)` uses binary search over sorted Y coordinates: O(log N + K)
///   even in 5,000-block conversations.
/// - `updateItemHeightInPlace(at:to:)` updates a single streaming tail block in O(1) without recomputing
///   hundreds of settled history attributes.
@MainActor
protocol ChatTranscriptLayoutDelegate: AnyObject {
    func transcriptLayout(
        _ layout: ChatTranscriptLayout,
        metricsForItemAt index: Int,
        contentWidth: CGFloat
    ) -> (topSpacing: CGFloat, height: CGFloat)
}

@MainActor
final class ChatTranscriptLayout: UICollectionViewLayout {
    weak var delegate: ChatTranscriptLayoutDelegate?

    private var cachedAttributes: [UICollectionViewLayoutAttributes] = []
    private var totalContentHeight: CGFloat = 0
    private var preparedWidth: CGFloat = 0
    private var preparedItemCount: Int = 0
    private var needsFullRebuild: Bool = true

    var contentWidth: CGFloat {
        guard let collectionView else { return 0 }
        return max(0, collectionView.bounds.width - ChatTranscriptTheme.horizontalPadding * 2)
    }

    override var collectionViewContentSize: CGSize {
        guard let collectionView else { return .zero }
        return CGSize(width: collectionView.bounds.width, height: totalContentHeight)
    }

    override func invalidateLayout() {
        needsFullRebuild = true
        super.invalidateLayout()
    }

    override func prepare() {
        super.prepare()
        guard let collectionView, let delegate else { return }

        let width = collectionView.bounds.width
        let itemCount = collectionView.numberOfItems(inSection: 0)
        guard width > 0 else { return }

        if !needsFullRebuild && abs(width - preparedWidth) < 0.5 && itemCount == preparedItemCount {
            return
        }

        preparedWidth = width
        preparedItemCount = itemCount
        needsFullRebuild = false

        let innerWidth = max(0, width - ChatTranscriptTheme.horizontalPadding * 2)
        cachedAttributes.removeAll(keepingCapacity: true)
        cachedAttributes.reserveCapacity(itemCount)

        var currentY: CGFloat = ChatTranscriptTheme.topContentPadding

        for index in 0..<itemCount {
            let (topSpacing, itemHeight) = delegate.transcriptLayout(
                self,
                metricsForItemAt: index,
                contentWidth: innerWidth
            )
            currentY += topSpacing
            let attrs = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
            attrs.frame = CGRect(
                x: ChatTranscriptTheme.horizontalPadding,
                y: currentY,
                width: innerWidth,
                height: max(1, itemHeight)
            )
            cachedAttributes.append(attrs)
            currentY += max(1, itemHeight)
        }

        totalContentHeight = itemCount > 0
            ? (currentY + ChatTranscriptTheme.bottomContentPadding)
            : 0
    }

    /// O(1) incremental height update for a streaming tail item (and shifting only the 0–1 footer item
    /// below it). Returns the vertical content height delta (`newTotalHeight - oldTotalHeight`).
    @discardableResult
    func updateItemHeightInPlace(at index: Int, newHeight: CGFloat) -> CGFloat {
        guard index >= 0 && index < cachedAttributes.count else { return 0 }
        let clampedHeight = max(1, newHeight)
        let target = cachedAttributes[index]
        let delta = clampedHeight - target.frame.height
        guard abs(delta) >= 0.5 else { return 0 }

        target.frame.size.height = clampedHeight

        if index + 1 < cachedAttributes.count {
            for trailing in (index + 1)..<cachedAttributes.count {
                cachedAttributes[trailing].frame.origin.y += delta
            }
        }
        totalContentHeight += delta

        let invalidation = UICollectionViewLayoutInvalidationContext()
        var affected: [IndexPath] = []
        affected.reserveCapacity(cachedAttributes.count - index)
        for idx in index..<cachedAttributes.count {
            affected.append(IndexPath(item: idx, section: 0))
        }
        invalidation.invalidateItems(at: affected)
        invalidation.contentSizeAdjustment = CGSize(width: 0, height: delta)
        super.invalidateLayout(with: invalidation)
        return delta
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, indexPath.item >= 0, indexPath.item < cachedAttributes.count else {
            return nil
        }
        return cachedAttributes[indexPath.item]
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !cachedAttributes.isEmpty else { return [] }

        // Binary search for the first attribute whose maxY >= rect.minY.
        var low = 0
        var high = cachedAttributes.count - 1
        var firstVisible = cachedAttributes.count

        while low <= high {
            let mid = (low + high) >> 1
            if cachedAttributes[mid].frame.maxY >= rect.minY {
                firstVisible = mid
                high = mid - 1
            } else {
                low = mid + 1
            }
        }

        guard firstVisible < cachedAttributes.count else { return [] }

        var visible: [UICollectionViewLayoutAttributes] = []
        for idx in firstVisible..<cachedAttributes.count {
            let attrs = cachedAttributes[idx]
            if attrs.frame.minY > rect.maxY {
                break
            }
            visible.append(attrs)
        }
        return visible
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        guard let collectionView else { return false }
        return abs(newBounds.width - collectionView.bounds.width) >= 0.5
    }
}
