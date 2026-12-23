#if os(macOS)
    import AppKit

    final class DisplayScrollableRegionBodyView: NSView {
        let tiles = ScrollableRegionTiles()

        nonisolated override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            let host = CALayer()
            host.isGeometryFlipped = true
            host.addSublayer(tiles.layer)
            layer = host
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private var documentView: NSView? { enclosingScrollView?.superview }

        override func mouseDown(with event: NSEvent) {
            documentView?.mouseDown(with: event) ?? super.mouseDown(with: event)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            documentView?.menu(for: event)
        }
    }

    // Latches each trackpad gesture to horizontal or vertical on first movement so vertical swipes
    // over horizontally scrollable regions route cleanly to the outer scroll view without mid-gesture axis flipping.
    final class DisplayScrollableRegionView: NSScrollView {
        weak var outerScrollView: NSScrollView?
        private let body = DisplayScrollableRegionBodyView()
        private(set) var itemID: String?
        var onReaderScroll: ((DisplayScrollableRegionView) -> Void)?
        private var isSettingOffset = false
        private var gestureAxis: NSEvent.GestureAxis?

        override init(frame frameRect: NSRect) {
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
            let minX = max(0, contentView.bounds.minX)
            body.tiles.scrolled(to: minX...(minX + contentView.bounds.width))
            if !isSettingOffset { onReaderScroll?(self) }
        }

        /// Shows the reader's offset `x`, or as near to it as fits.
        private func scroll(toX x: CGFloat) {
            guard x != scrollX else { return }  // Leaves a rubber band alone.
            let clamped = min(max(0, x), max(0, body.frame.width - contentView.bounds.width))
            guard abs(contentView.bounds.origin.x - clamped) > ScrollableRegionTiles.minimumScrollChange else { return }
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
            itemID: String, offset: CGFloat, region: DisplayScrollableRegion, frame: CGRect, key: LayoutKey,
            appearance: DisplayAppearance, scale: CGFloat, colorSpace: CGColorSpace, drawn: CGRect,
            visible: CGRect, frameDraws: FrameBandDraws? = nil
        ) {
            self.itemID = itemID
            // AppKit scrolls to what fits the new sizes, which is not the reader scrolling.
            isSettingOffset = true
            if self.frame != frame { self.frame = frame }
            let target = NSRect(
                x: 0, y: 0, width: max(frame.width, region.contentWidth),
                height: region.frame.height)
            let resized = body.frame != target
            if resized { body.frame = target }
            isSettingOffset = false
            scroll(toX: offset)
            let minX = max(0, contentView.bounds.minX)
            body.tiles.show(
                itemID: itemID, region: region, key: key, appearance: appearance, scale: scale,
                colorSpace: colorSpace,
                drawn: drawn, visible: visible,
                columns: minX...(minX + max(frame.width, contentView.bounds.width)),
                frameDraws: frameDraws)
            if resized { reflectScrolledClipView(contentView) }
        }

        func showSelection(_ range: Range<Int>?, color: CGColor) {
            body.tiles.layer.showSelection(range, color: color)
        }

        var scrollX: CGFloat { contentView.bounds.origin.x }

        func releaseOffscreenBands(keeping visible: CGRect) {
            let minX = max(0, contentView.bounds.minX)
            let width = max(frame.width, contentView.bounds.width)
            body.tiles.releaseOffscreen(
                keeping: visible.isNull
                    ? .null
                    : CGRect(x: minX, y: visible.minY, width: width, height: visible.height))
        }

        func resetForReuse() {
            itemID = nil
            onReaderScroll = nil
            gestureAxis = nil
            body.tiles.reset()
            contentView.scroll(to: .zero)
            reflectScrolledClipView(contentView)
        }

        override func scrollWheel(with event: NSEvent) {
            let dx = abs(event.scrollingDeltaX)
            let dy = abs(event.scrollingDeltaY)
            let isGesture = !event.phase.isEmpty || !event.momentumPhase.isEmpty
            if !isGesture {
                if dx > dy {
                    super.scrollWheel(with: event)
                } else {
                    outerScrollView?.scrollWheel(with: event)
                }
                return
            }
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) { gestureAxis = nil }
            if gestureAxis == nil, dx != 0 || dy != 0 {
                gestureAxis = dx > dy ? .horizontal : .vertical
            }
            if gestureAxis == .horizontal {
                super.scrollWheel(with: event)
            } else {
                outerScrollView?.scrollWheel(with: event)
            }
        }
    }
#endif
