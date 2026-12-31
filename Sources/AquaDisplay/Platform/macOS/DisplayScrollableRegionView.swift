#if os(macOS)
    import AppKit

    private final class RegionBodyView: NSView {
        nonisolated override var isFlipped: Bool { true }

        private var documentView: DisplayDocumentView? { enclosingScrollView?.superview?.superview as? DisplayDocumentView }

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
        let tiles = ScrollableRegionTiles()
        private let body = RegionBodyView()
        var onReaderScroll: (CGFloat) -> Void = { _ in }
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
            let host = CALayer()
            host.isGeometryFlipped = true
            host.addSublayer(tiles.layer)
            body.layer = host
            body.wantsLayer = true
            documentView = body
            contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(horizontalClipDidScroll),
                name: NSView.boundsDidChangeNotification, object: contentView)
        }

        private var outerScrollView: NSScrollView? { superview?.enclosingScrollView }
        var scrollX: CGFloat { contentView.bounds.origin.x }
        var visibleColumns: ClosedRange<CGFloat> {
            let minX = max(0, scrollX)
            return minX...(minX + max(frame.width, contentView.bounds.width))
        }

        @objc private func horizontalClipDidScroll() {
            guard !isSettingOffset else { return }
            tiles.draw(columns: visibleColumns)
            onReaderScroll(scrollX)
        }

        /// Shows the reader's offset `x`, or as near to it as fits.
        func scroll(toX x: CGFloat) {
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

        func resize(to frame: CGRect, contentWidth: CGFloat) {
            // AppKit scrolls to what fits the new sizes, which is not the reader scrolling.
            isSettingOffset = true
            if self.frame != frame { self.frame = frame }
            let target = NSRect(x: 0, y: 0, width: max(frame.width, contentWidth), height: frame.height)
            if body.frame != target {
                body.frame = target
                reflectScrolledClipView(contentView)
            }
            isSettingOffset = false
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
