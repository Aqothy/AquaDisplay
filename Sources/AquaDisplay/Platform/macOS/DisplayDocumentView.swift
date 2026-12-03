#if os(macOS)
    import AppKit
    import QuartzCore

    // Layer-hosting NSView (layer set before wantsLayer) so AppKit doesn't synchronize sublayers with subviews.
    final class DisplayItemsView: NSView {
        let itemsLayer = CALayer()

        nonisolated override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            itemsLayer.isGeometryFlipped = true
            itemsLayer.actions = ["sublayers": NSNull(), "bounds": NSNull(), "position": NSNull()]
            layer = itemsLayer
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    // Opted into AppKit responsive scrolling (no scrollWheel or draw overrides).
    public final class DisplayDocumentView: NSView, DisplayViewportHost, DisplayItemMounterDelegate {
        public let controller: DisplayController
        public var menuActions: ((DisplaySelectionContext) -> [DisplayMenuAction])?
        public var overlayProvider: (any DisplayOverlayProvider)? {
            didSet { overlayProviderDidChange(previous: oldValue) }
        }
        public var onTapItem: ((String, CGPoint) -> Bool)?
        public var displayAccessibilityLabel: String = "Content"

        private final class OverlaysContainerView: NSView {
            nonisolated override var isFlipped: Bool { true }
            override var wantsUpdateLayer: Bool { true }

            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                wantsLayer = true
                layerContentsRedrawPolicy = .never
            }

            @available(*, unavailable)
            required init?(coder: NSCoder) {
                fatalError("init(coder:) has not been implemented")
            }

            override func updateLayer() {}

            override func hitTest(_ point: NSPoint) -> NSView? {
                let hit = super.hitTest(point)
                return hit === self ? nil : hit
            }
        }

        private struct MountedOverlay {
            var slot: DisplayOverlaySlot
            let view: DisplayPlatformView
        }

        private var mountedOverlays: [String: [MountedOverlay]] = [:]
        private var overlayPool: [String: [DisplayPlatformView]] = [:]
        private let itemsView = DisplayItemsView()
        private let overlaysView = OverlaysContainerView()
        let mounter: DisplayItemMounter
        var scrollableRegions: [String: DisplayScrollableRegionView] = [:]
        private var scrollableRegionPool: [DisplayScrollableRegionView] = []
        private var hasResolvedAppearance = false
        private var displayLink: CADisplayLink?
        private var needsFrames = false
        private var isContentVisible = false
        var didHandleKeyCommand = false

        private static let registerServicesSendTypes: Void = {
            NSApp?.registerServicesMenuSendTypes([.string], returnTypes: [])
        }()

        nonisolated public override var isFlipped: Bool { true }
        public override static var isCompatibleWithResponsiveScrolling: Bool { true }
        public override var wantsUpdateLayer: Bool { true }

        public var tracksPlacementMetrics: Bool {
            get { mounter.tracksPlacementMetrics }
            set { mounter.tracksPlacementMetrics = newValue }
        }

        public var placementMetrics: DisplayPlacementMetrics { mounter.placementMetrics }

        public var scrollableRegionViews: [String: DisplayPlatformScrollView] { scrollableRegions }

        public init(controller: DisplayController) {
            self.controller = controller
            mounter = DisplayItemMounter(container: itemsView.itemsLayer)
            super.init(frame: .zero)
            mounter.delegate = self
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            addSubview(itemsView)
            addSubview(overlaysView)
            alphaValue = 0
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        public override func updateLayer() {}

        private var clip: NSClipView? { enclosingScrollView?.contentView }
        public var scale: CGFloat { window?.backingScaleFactor ?? 2 }
        public var colorSpace: CGColorSpace {
            window?.colorSpace?.cgColorSpace ?? DisplayRasterizer.defaultColorSpace
        }

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let clip else {
                controller.detach(self)
                displayLink?.invalidate()
                displayLink = nil
                mounter.releaseOffscreen(keeping: .null)
                for scroller in scrollableRegionPool { scroller.removeFromSuperview() }
                scrollableRegionPool.removeAll()
                drainOverlayPool()
                BandRasterizer.drainSurfacePool()
                return
            }
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(clipDidChange), name: NSView.boundsDidChangeNotification,
                object: clip)
            NotificationCenter.default.addObserver(
                self, selector: #selector(clipDidChange), name: NSView.frameDidChangeNotification,
                object: clip)
            updateAppearance()
            if let window {
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                    NotificationCenter.default.addObserver(
                        self, selector: #selector(windowKeyStateDidChange), name: name,
                        object: window)
                }
            }
            displayLink?.invalidate()
            let link = displayLink(target: self, selector: #selector(frameDidTick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
            _ = Self.registerServicesSendTypes
            controller.attach(self)
            updateFrameLink()
        }

        public override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateAppearance()
        }

        public override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            mounter.invalidate()
            placeItemsIfNeeded()
        }

        private var resolvedAppearanceName: NSAppearance.Name?
        private var resolvedIncreasedContrast = false

        private func updateAppearance() {
            let name = effectiveAppearance.name
            let increasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            guard
                name != resolvedAppearanceName || increasedContrast != resolvedIncreasedContrast
                    || !hasResolvedAppearance
            else {
                return
            }
            resolvedAppearanceName = name
            resolvedIncreasedContrast = increasedContrast
            hasResolvedAppearance = true
            let base = DisplayAppearance.system(for: effectiveAppearance)
            let resolved = controller.resolveAppearance(base)
            controller.setAppearance(resolved)
            updateSelectionColor()
            mounter.invalidate()
            placeItemsIfNeeded()
        }

        @objc private func clipDidChange() {
            matchClipWidth()
            controller.viewportDidChange()
            placeItemsIfNeeded()
        }

        private func matchClipWidth() {
            guard let scrollView = enclosingScrollView else { return }
            let width = scrollView.contentSize.width
            if frame.width != width { setFrameSize(NSSize(width: width, height: frame.height)) }
            if scrollView.contentView.bounds.origin.x != 0 {
                scrollView.contentView.scroll(
                    to: NSPoint(x: 0, y: scrollView.contentView.bounds.origin.y))
            }
        }

        public override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            attachItemsLayer()
        }

        private func attachItemsLayer() {
            if itemsView.frame != bounds { itemsView.frame = bounds }
            let colW = controller.columnWidth
            let colX = max(0, ((bounds.width - colW) / 2).rounded(.down))
            let overlayFrame = NSRect(
                x: colX, y: 0, width: max(colW, bounds.width - colX), height: bounds.height)
            if overlaysView.frame != overlayFrame { overlaysView.frame = overlayFrame }
        }

        public override func layout() {
            super.layout()
            placeItemsIfNeeded()
        }

        public override func prepareContent(in rect: NSRect) {
            mounter.prepare(rect)
            placeItemsIfNeeded()
            super.prepareContent(in: rect)
        }

        public func reloadOverlays() {
            guard let provider = overlayProvider else {
                removeAllMountedOverlays(using: nil)
                return
            }
            for mounted in mountedOverlays.values {
                for entry in mounted {
                    entry.view.isHidden = false
                    provider.configureOverlayView(entry.view, for: entry.slot)
                }
            }
        }

        private func overlayProviderDidChange(previous: (any DisplayOverlayProvider)?) {
            if overlayProvider == nil {
                removeAllMountedOverlays(using: previous)
                return
            }
            if previous == nil {
                mounter.invalidate()
                needsLayout = true
            } else {
                reloadOverlays()
            }
        }

        // MARK: DisplayViewportHost

        public var viewport: DisplayViewport? {
            guard let clip, clip.bounds.width > 0, clip.bounds.height > 0 else { return nil }
            return DisplayViewport(
                size: clip.bounds.size, topInset: clip.contentInsets.top,
                bottomInset: clip.contentInsets.bottom)
        }

        public var viewportTop: CGFloat {
            guard let clip else { return 0 }
            return clip.bounds.minY + clip.contentInsets.top
        }

        public func setDocumentHeight(_ height: CGFloat) {
            let width = enclosingScrollView?.contentSize.width ?? frame.width
            if frame.size != NSSize(width: width, height: height) {
                setFrameSize(NSSize(width: width, height: height))
            }
        }

        public func setViewportTop(_ top: CGFloat) {
            guard let scrollView = enclosingScrollView else { return }
            let clip = scrollView.contentView
            var proposed = clip.bounds
            proposed.origin = NSPoint(x: 0, y: top - clip.contentInsets.top)
            let origin = clip.constrainBoundsRect(proposed).origin
            guard origin != clip.bounds.origin else { return }
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }

        public func setContentVisible(_ visible: Bool) {
            isContentVisible = visible
            alphaValue = visible ? 1 : 0
        }

        public func setNeedsItemPlacement() {
            mounter.invalidate()
            needsLayout = true
        }

        public func setNeedsSelectionDisplay() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            mounter.showSelection(controller)
            CATransaction.commit()
        }

        public func setNeedsFrameUpdates(_ needed: Bool) {
            needsFrames = needed
            updateFrameLink()
        }

        private func updateFrameLink() {
            displayLink?.isPaused = !needsFrames
        }

        @objc private func frameDidTick(_ link: CADisplayLink) {
            if needsFrames { controller.frameDidTick() }
        }

        private func placeItemsIfNeeded() {
            guard !controller.isUpdating else {
                needsLayout = true
                return
            }
            guard let clip, mounter.needsPlacement(visible: clip.documentVisibleRect) else {
                return
            }
            placeItems()
        }

        private func placeItems() {
            guard let clip, hasResolvedAppearance, controller.columnWidth > 0 else { return }
            if isContentVisible {
                controller.ensureVisibleItemsReady(in: clip.documentVisibleRect)
            }
            attachItemsLayer()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            mounter.place(
                controller, visible: clip.documentVisibleRect, documentWidth: bounds.width,
                appearance: controller.appearance,
                scale: scale, colorSpace: colorSpace, showsContent: isContentVisible)
        }

        // MARK: DisplayItemMounterDelegate

        func showScrollableRegion(
            itemID: String, region: DisplayScrollableRegion, key: LayoutKey, origin: CGPoint,
            drawn: CGRect,
            visible: CGRect
        ) {
            let scroller =
                scrollableRegions[itemID] ?? scrollableRegionPool.popLast()
                ?? DisplayScrollableRegionView()
            if scrollableRegions[itemID] == nil {
                scrollableRegions[itemID] = scroller
                scroller.outerScrollView = enclosingScrollView
                if scroller.superview == nil {
                    addSubview(scroller, positioned: .below, relativeTo: overlaysView)
                }
                scroller.isHidden = false
                scroller.onReaderScroll = { [weak self] in self?.scrollableRegionDidScroll($0) }
            }
            let frame = region.frame.offsetBy(dx: origin.x, dy: origin.y)
            if scroller.frame != frame { scroller.frame = frame }
            guard hasResolvedAppearance else { return }
            let localDrawn = drawn.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let localVisible =
                visible.isNull ? .null : visible.offsetBy(dx: -frame.minX, dy: -frame.minY)
            scroller.show(
                itemID: itemID, offset: controller.scrollableRegionOffsets[itemID] ?? 0,
                region: region, key: key,
                appearance: controller.appearance, scale: scale, colorSpace: colorSpace,
                drawn: localDrawn, visible: localVisible, frameDraws: mounter.activeFrameDraws)
        }

        private func scrollableRegionDidScroll(_ scroller: DisplayScrollableRegionView) {
            guard let itemID = scroller.itemID else { return }
            controller.scrollableRegionOffsets[itemID] = scroller.scrollX
            controller.pauseBackfillBriefly(rebuildAfter: false)
        }

        func showScrollableRegionSelection(
            itemID: String, range: Range<Int>?, color: CGColor
        ) {
            scrollableRegions[itemID]?.showSelection(range, color: color)
        }

        func showOverlays(itemID: String, slots: [DisplayOverlaySlot], origin: CGPoint) {
            guard let provider = overlayProvider else {
                removeOverlays(itemID: itemID)
                return
            }
            var existing = mountedOverlays[itemID] ?? []
            var next: [MountedOverlay] = []
            next.reserveCapacity(slots.count)
            for slot in slots {
                let view: DisplayPlatformView
                if let match = existing.firstIndex(where: {
                    $0.slot.id == slot.id && $0.slot.reuseIdentifier == slot.reuseIdentifier
                }) ?? existing.firstIndex(where: {
                    $0.slot.reuseIdentifier == slot.reuseIdentifier
                }) {
                    view = existing.remove(at: match).view
                } else if let pooled = overlayPool[slot.reuseIdentifier]?.popLast() {
                    view = pooled
                } else {
                    view = provider.makeOverlayView(reuseIdentifier: slot.reuseIdentifier)
                    overlaysView.addSubview(view)
                }
                if view.superview == nil { overlaysView.addSubview(view) }
                view.isHidden = false
                let frame = slot.frame.offsetBy(
                    dx: origin.x - overlaysView.frame.minX, dy: origin.y)
                if view.frame != frame { view.frame = frame }
                provider.configureOverlayView(view, for: slot)
                next.append(MountedOverlay(slot: slot, view: view))
            }
            for unused in existing {
                recycleOverlay(
                    unused.view, reuseIdentifier: unused.slot.reuseIdentifier, provider: provider)
            }
            mountedOverlays[itemID] = next
        }

        func removeOverlays(itemID: String) {
            for mounted in mountedOverlays.removeValue(forKey: itemID) ?? [] {
                recycleOverlay(
                    mounted.view, reuseIdentifier: mounted.slot.reuseIdentifier,
                    provider: overlayProvider)
            }
        }

        private func removeAllMountedOverlays(using provider: (any DisplayOverlayProvider)?) {
            for mounted in mountedOverlays.values.joined() {
                recycleOverlay(
                    mounted.view, reuseIdentifier: mounted.slot.reuseIdentifier, provider: provider)
            }
            mountedOverlays.removeAll()
        }

        // Keep pooled controls attached and hidden so scroll recycling does not trigger SwiftUI host re-layout.
        private func recycleOverlay(
            _ view: DisplayPlatformView, reuseIdentifier: String,
            provider: (any DisplayOverlayProvider)?
        ) {
            provider?.prepareOverlayViewForReuse(view, reuseIdentifier: reuseIdentifier)
            view.isHidden = true
            var bucket = overlayPool[reuseIdentifier] ?? []
            if bucket.count < 16 {
                bucket.append(view)
                overlayPool[reuseIdentifier] = bucket
            } else {
                view.removeFromSuperview()
            }
        }

        private func drainOverlayPool() {
            for views in overlayPool.values {
                for view in views { view.removeFromSuperview() }
            }
            overlayPool.removeAll()
        }

        func removeScrollableRegion(itemID: String) {
            guard let scroller = scrollableRegions.removeValue(forKey: itemID) else { return }
            scroller.resetForReuse()
            scroller.isHidden = true
            if scrollableRegionPool.count < 8 {
                scrollableRegionPool.append(scroller)
            } else {
                scroller.removeFromSuperview()
            }
        }
    }

    final class DisplayAccessibilityElement: NSAccessibilityElement {
        var onPress: (@MainActor () -> Void)?

        override func accessibilityPerformPress() -> Bool {
            guard let onPress else { return false }
            MainActor.assumeIsolated { onPress() }
            return true
        }
    }

    extension DisplayDocumentView {
        public override func isAccessibilityElement() -> Bool { false }

        public override func accessibilityRole() -> NSAccessibility.Role? { .group }

        public override func accessibilityLabel() -> String? { displayAccessibilityLabel }

        public override func accessibilityChildren() -> [Any]? {
            guard let window, let clip = enclosingScrollView?.contentView else {
                return super.accessibilityChildren()
            }
            let visible = clip.documentVisibleRect
            let items = controller.accessibleItems(
                minY: visible.minY - visible.height, maxY: visible.maxY + visible.height,
                columnX: columnX)
            var children: [Any] = items.map { item in
                let element = DisplayAccessibilityElement()
                element.setAccessibilityParent(self)
                element.setAccessibilityFrame(window.convertToScreen(convert(item.frame, to: nil)))
                switch item.role {
                case .disclosure(let isExpanded):
                    element.setAccessibilityRole(.disclosureTriangle)
                    element.setAccessibilityLabel(item.label)
                    element.setAccessibilityValue(isExpanded ? 1 : 0)
                    element.onPress = { [weak self] in _ = self?.onTapItem?(item.id, .zero) }
                case .staticText:
                    element.setAccessibilityRole(.staticText)
                    element.setAccessibilityValue(item.label)
                }
                return element
            }
            children += super.accessibilityChildren() ?? []
            return children
        }
    }
#endif
