#if os(iOS)
    import UIKit

    public final class CanvasWideBlockScroller: UIScrollView, UIScrollViewDelegate {
        private let body = UIView()
        private let itemLayer = CanvasItemLayer()
        public private(set) var itemID: String?
        private var lastDrawnY: CGRect = .null
        private var lastVisibleY: CGRect = .null
        private var lastContentWidth: CGFloat = 0
        private var lastHorizontalDrawnX: CGFloat = .nan
        private var lastHorizontalDrawnSpan: ClosedRange<CGFloat>?
        var onHorizontalScroll: (() -> Void)?
        var onReaderScroll: ((CanvasWideBlockScroller) -> Void)?
        private var isSettingOffset = false

        public override init(frame: CGRect) {
            super.init(frame: frame)
            delegate = self
            alwaysBounceVertical = false
            alwaysBounceHorizontal = false
            isDirectionalLockEnabled = true
            showsVerticalScrollIndicator = false
            scrollsToTop = false
            backgroundColor = .clear
            body.isUserInteractionEnabled = false
            body.layer.addSublayer(itemLayer)
            addSubview(body)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        // Only the bottom 12 pt scroll-indicator strip takes touches so the body passes touches to
        // CanvasTextInputView for UIKit text selection; horizontal drags arrive via panGestureRecognizer
        // attached to CanvasTextInputView.
        public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            super.point(inside: point, with: event) && point.y >= bounds.maxY - 12
        }

        public override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === panGestureRecognizer {
                guard itemID != nil, !isHidden else { return false }
                let now = panGestureRecognizer.location(in: self)
                let moved = panGestureRecognizer.translation(in: self)
                guard bounds.contains(CGPoint(x: now.x - moved.x, y: now.y - moved.y)) else { return false }
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }

        public func scrollViewDidScroll(_ scrollView: UIScrollView) {
            updateHorizontalTilesIfNeeded()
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
            itemID: String, offset: CGFloat, region: CanvasScrollableRegion, key: LayoutKey,
            palette: TextPalette, scale: CGFloat, colorSpace: CGColorSpace, drawn: CGRect,
            visible: CGRect, streamed: DrawnBands?
        ) {
            let isNewItem = self.itemID != itemID
            self.itemID = itemID
            let height = region.frame.height
            let targetSize = CGSize(width: max(bounds.width, region.contentWidth), height: height)
            if contentSize != targetSize {
                contentSize = targetSize
                body.frame = CGRect(origin: .zero, size: targetSize)
            }
            if isNewItem { scroll(toX: offset) }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let layerFrame = CGRect(x: 0, y: 0, width: region.contentWidth, height: height)
            if itemLayer.frame != layerFrame { itemLayer.frame = layerFrame }
            itemLayer.show(
                itemID: itemID, entry: PreparedEntry(itemID: itemID, key: key, content: region.content),
                palette: palette, drawsScrollableRegion: true, scale: scale, colorSpace: colorSpace, drawn: streamed)
            lastDrawnY = drawn
            lastVisibleY = visible
            lastContentWidth = region.contentWidth
            updateTiles()
            CATransaction.commit()
        }

        private func updateHorizontalTilesIfNeeded() {
            guard lastContentWidth > 0, !lastDrawnY.isNull else { return }
            let visMinX = max(0, contentOffset.x)
            let visMaxX = visMinX + bounds.width
            let needsUpdate: Bool
            if let span = lastHorizontalDrawnSpan {
                needsUpdate =
                    visMinX < span.lowerBound || visMaxX > span.upperBound
                    || abs(visMinX - lastHorizontalDrawnX) > CanvasItemLayer.bandWidth / 4
            } else {
                needsUpdate = true
            }
            guard needsUpdate else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            updateTiles()
            CATransaction.commit()
        }

        private func updateTiles() {
            let visMinX = max(0, contentOffset.x)
            let visWidth = max(bounds.width, frame.width)
            let overscan = CanvasItemLayer.bandWidth
            let drawMinX = max(0, visMinX - overscan)
            let drawMaxX = min(lastContentWidth, visMinX + visWidth + overscan)
            let drawWidth = max(0, drawMaxX - drawMinX)
            lastHorizontalDrawnX = visMinX
            lastHorizontalDrawnSpan = drawMinX...drawMaxX
            let drawRect = CGRect(x: drawMinX, y: lastDrawnY.minY, width: drawWidth, height: lastDrawnY.height)
            let visibleRect =
                lastVisibleY.isNull
                ? .null
                : CGRect(x: visMinX, y: lastVisibleY.minY, width: visWidth, height: lastVisibleY.height)
            itemLayer.drawBands(in: drawRect, visible: visibleRect)
            let releaseMarginY = lastVisibleY.isNull ? 512 : max(512, lastVisibleY.height)
            itemLayer.releaseBands(outside: drawRect.insetBy(dx: -CanvasItemLayer.bandWidth, dy: -releaseMarginY))
        }

        func showSelection(_ range: Range<Int>?, color: CGColor) {
            itemLayer.showSelection(range, color: color)
        }

        func releaseOffscreenBands(keeping visible: CGRect) {
            let visMinX = max(0, contentOffset.x)
            itemLayer.releaseBands(
                outside: CGRect(x: visMinX, y: visible.minY, width: max(bounds.width, frame.width), height: visible.height))
            lastHorizontalDrawnX = .nan
            lastHorizontalDrawnSpan = nil
        }

        public var scrollX: CGFloat { contentOffset.x }

        func resetForReuse() {
            itemID = nil
            onReaderScroll = nil
            onHorizontalScroll = nil
            lastDrawnY = .null
            lastVisibleY = .null
            lastContentWidth = 0
            lastHorizontalDrawnX = .nan
            lastHorizontalDrawnSpan = nil
            setContentOffset(.zero, animated: false)
            itemLayer.resetForReuse()
        }
    }
#endif
