#if os(iOS)
    import UIKit

    final class DisplayScrollableRegionScroller: UIScrollView, UIScrollViewDelegate {
        private let body = UIView()
        private let tiles = ScrollableRegionTiles()
        private(set) var itemID: String?
        var onHorizontalScroll: (() -> Void)?
        var onReaderScroll: ((DisplayScrollableRegionScroller) -> Void)?
        private var isSettingOffset = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            delegate = self
            alwaysBounceVertical = false
            alwaysBounceHorizontal = false
            isDirectionalLockEnabled = true
            showsVerticalScrollIndicator = false
            scrollsToTop = false
            backgroundColor = .clear
            body.isUserInteractionEnabled = false
            body.layer.addSublayer(tiles.layer)
            addSubview(body)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        // Only the bottom 12 pt scroll-indicator strip takes touches so the body passes touches to
        // DisplayTextInputView for UIKit text selection; horizontal drags arrive via panGestureRecognizer
        // attached to DisplayTextInputView.
        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            super.point(inside: point, with: event) && point.y >= bounds.maxY - 12
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer)
            -> Bool
        {
            if gestureRecognizer === panGestureRecognizer {
                guard itemID != nil, !isHidden else { return false }
                let now = panGestureRecognizer.location(in: self)
                let moved = panGestureRecognizer.translation(in: self)
                guard bounds.contains(CGPoint(x: now.x - moved.x, y: now.y - moved.y)) else {
                    return false
                }
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            tiles.scrolled(to: visibleColumns)
            if !isSettingOffset {
                onHorizontalScroll?()
                onReaderScroll?(self)
            }
        }

        func scroll(toX x: CGFloat) {
            let clamped = min(max(0, x), max(0, contentSize.width - bounds.width))
            guard abs(contentOffset.x - clamped) > 0.5 else { return }
            isSettingOffset = true
            contentOffset = CGPoint(x: clamped, y: contentOffset.y)
            isSettingOffset = false
        }

        func show(
            itemID: String, offset: CGFloat, region: DisplayScrollableRegion, key: LayoutKey,
            appearance: DisplayAppearance, scale: CGFloat, colorSpace: CGColorSpace, drawn: CGRect,
            visible: CGRect, frameDraws: FrameBandDraws? = nil
        ) {
            let isNewItem = self.itemID != itemID
            self.itemID = itemID
            let height = region.frame.height
            let targetSize = CGSize(width: max(bounds.width, region.contentWidth), height: height)
            if contentSize != targetSize {
                isSettingOffset = true
                contentSize = targetSize
                isSettingOffset = false
                body.frame = CGRect(origin: .zero, size: targetSize)
            }
            if isNewItem { scroll(toX: offset) }
            tiles.show(
                itemID: itemID, region: region, key: key, appearance: appearance, scale: scale,
                colorSpace: colorSpace,
                drawn: drawn, visible: visible, columns: visibleColumns, frameDraws: frameDraws)
        }

        private var visibleColumns: ClosedRange<CGFloat> {
            let minX = max(0, contentOffset.x)
            return minX...(minX + max(bounds.width, frame.width))
        }

        func showSelection(_ range: Range<Int>?, color: CGColor) {
            tiles.layer.showSelection(range, color: color)
        }

        func releaseOffscreenBands(keeping visible: CGRect) {
            let columns = visibleColumns
            tiles.releaseOffscreen(
                keeping: CGRect(
                    x: columns.lowerBound, y: visible.minY,
                    width: columns.upperBound - columns.lowerBound,
                    height: visible.height))
        }

        var scrollX: CGFloat { contentOffset.x }

        func resetForReuse() {
            itemID = nil
            onReaderScroll = nil
            onHorizontalScroll = nil
            tiles.reset()
            isSettingOffset = true
            setContentOffset(.zero, animated: false)
            isSettingOffset = false
        }
    }
#endif
