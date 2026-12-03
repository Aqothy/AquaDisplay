#if os(macOS)
    import AppKit
    import QuartzCore

    // Layer-hosting NSView (layer set before wantsLayer) so AppKit doesn't synchronize sublayers with subviews.
    final class CanvasRowsView: NSView {
        let rowsLayer = CALayer()

        nonisolated override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            rowsLayer.isGeometryFlipped = true
            rowsLayer.actions = ["sublayers": NSNull(), "bounds": NSNull(), "position": NSNull()]
            layer = rowsLayer
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    // Opted into AppKit responsive scrolling (no scrollWheel or draw overrides).
    public final class CanvasDocumentView: NSView, CanvasViewportHost, CanvasItemMounterDelegate {
        public let controller: CanvasController
        public var menuActions: ((CanvasSelectionContext) -> [CanvasMenuAction])?
        public var accessoryMenu: ((String) -> CanvasMenu?)? {
            didSet {
                guard (oldValue == nil) != (accessoryMenu == nil) else { return }
                for button in accessoryButtons.values.joined() {
                    if case .menu = button.accessory { button.isHidden = accessoryMenu == nil }
                }
            }
        }
        public var onResolveCopy: ((String) -> String)?
        public var onTapItem: ((String, CGPoint) -> Bool)?
        public var canvasAccessibilityLabel: String = "Canvas"

        private final class AccessoriesContainerView: NSView {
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

        private var accessoryButtons: [String: [CanvasAccessoryButton]] = [:]
        private var accessoryPool: [CanvasAccessoryButton] = []
        private let rowsView = CanvasRowsView()
        private let accessoriesView = AccessoriesContainerView()
        public let mounter: CanvasItemMounter
        public private(set) var wideBlocks: [String: CanvasWideBlockScrollView] = [:]
        private var wideBlockPool: [CanvasWideBlockScrollView] = []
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

        public init(controller: CanvasController) {
            self.controller = controller
            mounter = CanvasItemMounter(container: rowsView.rowsLayer)
            super.init(frame: .zero)
            mounter.delegate = self
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            addSubview(rowsView)
            addSubview(accessoriesView)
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
            window?.colorSpace?.cgColorSpace ?? CanvasItemLayer.colorSpace
        }

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let clip else {
                controller.detach(self)
                displayLink?.invalidate()
                displayLink = nil
                mounter.releaseOffscreen(keeping: .null)
                for scroller in wideBlockPool { scroller.removeFromSuperview() }
                wideBlockPool.removeAll()
                for button in accessoryPool { button.removeFromSuperview() }
                accessoryPool.removeAll()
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
            attachRowsLayer()
        }

        private func attachRowsLayer() {
            if rowsView.frame != bounds { rowsView.frame = bounds }
            let colW = controller.columnWidth
            let colX = max(0, ((bounds.width - colW) / 2).rounded(.down))
            let accFrame = NSRect(
                x: colX, y: 0, width: max(colW, bounds.width - colX), height: bounds.height)
            if accessoriesView.frame != accFrame { accessoriesView.frame = accFrame }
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

        // MARK: CanvasViewportHost

        public var viewport: CanvasViewport? {
            guard let clip, clip.bounds.width > 0, clip.bounds.height > 0 else { return nil }
            return CanvasViewport(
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
            attachRowsLayer()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            mounter.place(
                controller, visible: clip.documentVisibleRect, documentWidth: bounds.width,
                appearance: controller.appearance,
                scale: scale, colorSpace: colorSpace, showsContent: isContentVisible)
        }

        // MARK: CanvasItemMounterDelegate

        public func showScrollableRegion(
            itemID: String, region: CanvasScrollableRegion, key: LayoutKey, origin: CGPoint,
            drawn: CGRect,
            visible: CGRect
        ) {
            let scroller =
                wideBlocks[itemID] ?? wideBlockPool.popLast() ?? CanvasWideBlockScrollView()
            if wideBlocks[itemID] == nil {
                wideBlocks[itemID] = scroller
                scroller.outerScrollView = enclosingScrollView
                if scroller.superview == nil {
                    addSubview(scroller, positioned: .below, relativeTo: accessoriesView)
                }
                scroller.isHidden = false
                scroller.onReaderScroll = { [weak self] in self?.wideBlockDidScroll($0) }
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

        private func wideBlockDidScroll(_ scroller: CanvasWideBlockScrollView) {
            guard let itemID = scroller.itemID else { return }
            controller.scrollableRegionOffsets[itemID] = scroller.scrollX
            controller.pauseBackfillBriefly(rebuildAfter: false)
        }

        public func showScrollableRegionSelection(
            itemID: String, range: Range<Int>?, color: CGColor
        ) {
            wideBlocks[itemID]?.showSelection(range, color: color)
        }

        public func showAccessories(itemID: String, accessories: [CanvasAccessory], origin: CGPoint)
        {
            var buttons = accessoryButtons[itemID] ?? []
            while buttons.count > accessories.count { recycle(buttons.removeLast()) }
            while buttons.count < accessories.count {
                let kind = accessories[buttons.count].kind
                let button: CanvasAccessoryButton
                if let match = accessoryPool.lastIndex(where: { $0.matchesKind(of: kind) }) {
                    button = accessoryPool.remove(at: match)
                } else {
                    button = accessoryPool.popLast() ?? CanvasAccessoryButton()
                }
                if button.superview == nil { accessoriesView.addSubview(button) }
                buttons.append(button)
            }
            for (button, accessory) in zip(buttons, accessories) {
                if case .menu = accessory.kind {
                    button.isHidden = accessoryMenu == nil
                } else {
                    button.isHidden = false
                }
                let frame = accessory.frame.offsetBy(
                    dx: origin.x - accessoriesView.frame.minX, dy: origin.y)
                if button.frame != frame { button.frame = frame }
                button.show(accessory.kind)
                button.onResolveCopy = { [weak self] id in self?.onResolveCopy?(id) ?? "" }
                button.onMenu = { [weak self] id, button in
                    guard let menu = self?.accessoryMenu?(id) else { return }
                    NSMenu(menu).popUp(
                        positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 2), in: button)
                }
            }
            accessoryButtons[itemID] = buttons
        }

        public func removeAccessories(itemID: String) {
            for button in accessoryButtons.removeValue(forKey: itemID) ?? [] { recycle(button) }
        }

        // Keep pooled controls attached and hidden so scroll recycling does not trigger SwiftUI host re-layout.
        private func recycle(_ button: CanvasAccessoryButton) {
            button.resetForReuse()
            button.isHidden = true
            if accessoryPool.count < 16 {
                accessoryPool.append(button)
            } else {
                button.removeFromSuperview()
            }
        }

        public func removeScrollableRegion(itemID: String) {
            guard let scroller = wideBlocks.removeValue(forKey: itemID) else { return }
            scroller.resetForReuse()
            scroller.isHidden = true
            if wideBlockPool.count < 8 {
                wideBlockPool.append(scroller)
            } else {
                scroller.removeFromSuperview()
            }
        }
    }

    final class CanvasAccessibilityElement: NSAccessibilityElement {
        var onPress: (@MainActor () -> Void)?

        override func accessibilityPerformPress() -> Bool {
            guard let onPress else { return false }
            MainActor.assumeIsolated { onPress() }
            return true
        }
    }

    extension CanvasDocumentView {
        public override func isAccessibilityElement() -> Bool { false }

        public override func accessibilityRole() -> NSAccessibility.Role? { .group }

        public override func accessibilityLabel() -> String? { canvasAccessibilityLabel }

        public override func accessibilityChildren() -> [Any]? {
            guard let window, let clip = enclosingScrollView?.contentView else {
                return super.accessibilityChildren()
            }
            let visible = clip.documentVisibleRect
            let items = controller.accessibleItems(
                minY: visible.minY - visible.height, maxY: visible.maxY + visible.height,
                columnX: columnX)
            var children: [Any] = items.map { item in
                let element = CanvasAccessibilityElement()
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
