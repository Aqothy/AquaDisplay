#if os(macOS)
    import AppKit

    final class CanvasWideBlockBodyView: NSView {
        private let itemLayer = CanvasItemLayer()

        nonisolated override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            let host = CALayer()
            host.isGeometryFlipped = true
            host.addSublayer(itemLayer)
            layer = host
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private var lastDrawnY: CGRect = .null
        private var lastVisibleY: CGRect = .null
        private var lastContentWidth: CGFloat = 0
        private var lastHorizontalDrawnX: CGFloat = .nan
        private var lastHorizontalDrawnSpan: ClosedRange<CGFloat>?

        func show(
            itemID: String, region: CanvasScrollableRegion, key: LayoutKey, palette: TextPalette, scale: CGFloat,
            colorSpace: CGColorSpace, drawn: CGRect, visible: CGRect,
            horizontalVisible: ClosedRange<CGFloat>, streamed: DrawnBands?
        ) {
            let height = region.frame.height
            let entry = PreparedEntry(itemID: itemID, key: key, content: region.content)
            let target = CGRect(x: 0, y: 0, width: region.contentWidth, height: height)
            if itemLayer.frame != target { itemLayer.frame = target }
            itemLayer.show(
                itemID: itemID, entry: entry, palette: palette, drawsScrollableRegion: true, scale: scale,
                colorSpace: colorSpace, drawn: streamed)
            lastDrawnY = drawn
            lastVisibleY = visible
            lastContentWidth = region.contentWidth
            updateTiles(horizontalVisible: horizontalVisible)
        }

        func updateHorizontalViewport(_ horizontalVisible: ClosedRange<CGFloat>) {
            guard lastContentWidth > 0, !lastDrawnY.isNull else { return }
            let needsUpdate: Bool
            if let span = lastHorizontalDrawnSpan {
                needsUpdate =
                    horizontalVisible.lowerBound < span.lowerBound
                    || horizontalVisible.upperBound > span.upperBound
                    || abs(horizontalVisible.lowerBound - lastHorizontalDrawnX) > CanvasItemLayer.bandWidth / 4
            } else {
                needsUpdate = true
            }
            guard needsUpdate else { return }
            updateTiles(horizontalVisible: horizontalVisible)
        }

        private func updateTiles(horizontalVisible: ClosedRange<CGFloat>) {
            let overscan = CanvasItemLayer.bandWidth
            let drawMinX = max(0, horizontalVisible.lowerBound - overscan)
            let drawMaxX = min(lastContentWidth, horizontalVisible.upperBound + overscan)
            let drawWidth = max(0, drawMaxX - drawMinX)
            lastHorizontalDrawnX = horizontalVisible.lowerBound
            lastHorizontalDrawnSpan = drawMinX...drawMaxX
            let drawRect = CGRect(x: drawMinX, y: lastDrawnY.minY, width: drawWidth, height: lastDrawnY.height)
            let visibleRect =
                lastVisibleY.isNull
                ? .null
                : CGRect(
                    x: horizontalVisible.lowerBound, y: lastVisibleY.minY,
                    width: max(0, horizontalVisible.upperBound - horizontalVisible.lowerBound),
                    height: lastVisibleY.height)
            itemLayer.drawBands(in: drawRect, visible: visibleRect)
            let releaseMarginY = lastVisibleY.isNull ? 512 : max(512, lastVisibleY.height)
            itemLayer.releaseBands(outside: drawRect.insetBy(dx: -CanvasItemLayer.bandWidth, dy: -releaseMarginY))
        }

        private var documentView: NSView? { enclosingScrollView?.superview }

        override func mouseDown(with event: NSEvent) {
            documentView?.mouseDown(with: event) ?? super.mouseDown(with: event)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            documentView?.menu(for: event)
        }

        func showSelection(_ range: Range<Int>?, color: CGColor) {
            itemLayer.showSelection(range, color: color)
        }

        func resetForReuse() {
            lastDrawnY = .null
            lastVisibleY = .null
            lastContentWidth = 0
            lastHorizontalDrawnX = .nan
            lastHorizontalDrawnSpan = nil
            itemLayer.resetForReuse()
        }
    }

    // Latches each trackpad gesture to horizontal or vertical on first movement so vertical swipes
    // over wide blocks route cleanly to the outer scroll view without mid-gesture axis flipping.
    public final class CanvasWideBlockScrollView: NSScrollView {
        public weak var outerScrollView: NSScrollView?
        private let body = CanvasWideBlockBodyView()
        public private(set) var itemID: String?
        var onReaderScroll: ((CanvasWideBlockScrollView) -> Void)?
        private var isSettingOffset = false
        private var gestureAxis: NSEvent.GestureAxis?

        public override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            drawsBackground = false
            borderType = .noBorder
            hasHorizontalScroller = true
            hasVerticalScroller = false
            autohidesScrollers = true
            horizontalScrollElasticity = .automatic
            verticalScrollElasticity = .none
            documentView = body
            contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(horizontalClipDidScroll),
                name: NSView.boundsDidChangeNotification, object: contentView)
        }

        @objc private func horizontalClipDidScroll() {
            let bounds = contentView.bounds
            let minX = max(0, bounds.minX)
            let maxX = max(minX, minX + bounds.width)
            body.updateHorizontalViewport(minX...maxX)
            if !isSettingOffset { onReaderScroll?(self) }
        }

        func scroll(toX x: CGFloat) {
            let clamped = min(max(0, x), max(0, body.frame.width - contentView.bounds.width))
            guard abs(contentView.bounds.origin.x - clamped) > 0.5 else { return }
            isSettingOffset = true
            contentView.scroll(to: NSPoint(x: clamped, y: contentView.bounds.origin.y))
            reflectScrolledClipView(contentView)
            isSettingOffset = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func show(
            itemID: String, offset: CGFloat, region: CanvasScrollableRegion, key: LayoutKey,
            palette: TextPalette, scale: CGFloat, colorSpace: CGColorSpace, drawn: CGRect,
            visible: CGRect, streamed: DrawnBands?
        ) {
            let isNewItem = self.itemID != itemID
            self.itemID = itemID
            let target = NSRect(x: 0, y: 0, width: max(frame.width, region.contentWidth), height: region.frame.height)
            let resized = body.frame != target
            if resized { body.frame = target }
            if isNewItem { scroll(toX: offset) }
            let visMinX = max(0, contentView.bounds.minX)
            let visWidth = max(frame.width, contentView.bounds.width)
            body.show(
                itemID: itemID, region: region, key: key, palette: palette, scale: scale, colorSpace: colorSpace,
                drawn: drawn, visible: visible,
                horizontalVisible: visMinX...(visMinX + visWidth), streamed: streamed)
            if resized { reflectScrolledClipView(contentView) }
        }

        func showSelection(_ range: Range<Int>?, color: CGColor) {
            body.showSelection(range, color: color)
        }

        public var scrollX: CGFloat { contentView.bounds.origin.x }

        func resetForReuse() {
            itemID = nil
            onReaderScroll = nil
            gestureAxis = nil
            body.resetForReuse()
            contentView.scroll(to: .zero)
            reflectScrolledClipView(contentView)
        }

        public override func scrollWheel(with event: NSEvent) {
            let dx = abs(event.scrollingDeltaX)
            let dy = abs(event.scrollingDeltaY)
            let isGesture = !event.phase.isEmpty || !event.momentumPhase.isEmpty
            if !isGesture {
                if dx > dy { super.scrollWheel(with: event) } else { outerScrollView?.scrollWheel(with: event) }
                return
            }
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) { gestureAxis = nil }
            if gestureAxis == nil, dx != 0 || dy != 0 { gestureAxis = dx > dy ? .horizontal : .vertical }
            if gestureAxis == .horizontal {
                super.scrollWheel(with: event)
            } else {
                outerScrollView?.scrollWheel(with: event)
            }
        }
    }
#endif
