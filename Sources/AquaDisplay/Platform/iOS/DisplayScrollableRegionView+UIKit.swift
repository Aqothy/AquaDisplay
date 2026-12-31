#if os(iOS)
    import UIKit

    final class DisplayScrollableRegionView: UIScrollView, UIScrollViewDelegate {
        private let body = UIView()
        let tiles = ScrollableRegionTiles()
        var onReaderScroll: (CGFloat) -> Void = { _ in }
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

        private static let indicatorStripHeight: CGFloat = 12

        // Only the scroll-indicator strip takes touches. UIKit's text interaction claims the others, but only where the text
        // view is hit, so the pan for sideways drags sits on that one.
        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            super.point(inside: point, with: event) && point.y >= bounds.maxY - Self.indicatorStripHeight
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            panGestureRecognizer.view?.removeGestureRecognizer(panGestureRecognizer)
            superview?.superview?.addGestureRecognizer(panGestureRecognizer)
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer)
            -> Bool
        {
            if gestureRecognizer === panGestureRecognizer {
                let now = panGestureRecognizer.location(in: self)
                let moved = panGestureRecognizer.translation(in: self)
                guard !isHidden, bounds.contains(CGPoint(x: now.x - moved.x, y: now.y - moved.y)) else { return false }
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isSettingOffset else { return }
            tiles.draw(columns: visibleColumns)
            onReaderScroll(scrollX)
        }

        /// Shows the reader's offset `x`, or as near to it as fits.
        func scroll(toX x: CGFloat) {
            guard x != scrollX else { return }  // Leaves a rubber band alone.
            let clamped = min(max(0, x), max(0, contentSize.width - bounds.width))
            guard abs(contentOffset.x - clamped) > ScrollableRegionTiles.minimumScrollChange else { return }
            isSettingOffset = true
            // Unlike `contentOffset`, this stops a fling.
            setContentOffset(CGPoint(x: clamped, y: contentOffset.y), animated: false)
            isSettingOffset = false
        }

        func resize(to frame: CGRect, contentWidth: CGFloat) {
            // UIKit scrolls to what fits the new sizes, which is not the reader scrolling.
            isSettingOffset = true
            if self.frame != frame { self.frame = frame }
            let size = CGSize(width: max(frame.width, contentWidth), height: frame.height)
            if contentSize != size {
                contentSize = size
                body.frame = CGRect(origin: .zero, size: size)
            }
            isSettingOffset = false
        }

        var scrollX: CGFloat { contentOffset.x }
        var visibleColumns: ClosedRange<CGFloat> {
            let minX = max(0, scrollX)
            return minX...(minX + bounds.width)
        }
    }
#endif
