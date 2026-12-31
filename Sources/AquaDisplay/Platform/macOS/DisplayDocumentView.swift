#if os(macOS)
    public import AppKit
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
    /// Native AppKit document view for hosting a ``DisplayController`` inside an `NSScrollView`.
    ///
    /// Participates in AppKit responsive scrolling (`isCompatibleWithResponsiveScrolling == true`),
    /// manages tiled `IOSurface` item layers, pooled overlay views, nested horizontal scroll
    /// regions, VoiceOver children, Services, Look Up, Share, and cross-item text selection.
    public final class DisplayDocumentView: NSView, DisplayViewportHost, DisplayItemMounterDelegate {
        public let controller: DisplayController
        public var menuActions: ((DisplaySelectionContext) -> [DisplayMenuAction])?
        public var overlayProvider: (any DisplayOverlayProvider)? {
            get { overlayHost.provider }
            set {
                if overlayHost.setProvider(newValue) {
                    mounter.invalidateOverlays()
                    needsLayout = true
                }
            }
        }
        /// Optional asynchronous image loader for ``ImagePreparedItem`` slots.
        public var imageProvider: (any DisplayImageProvider)? {
            get { mounter.imageProvider }
            set {
                if mounter.setImageProvider(newValue) {
                    needsLayout = true
                }
            }
        }
        /// Optional click handler receiving `(itemID, itemLocalPoint)`. Return `true` to consume
        /// the click and skip selection or link opening.
        public var onTapItem: ((String, CGPoint) -> Bool)?
        /// Opens a link that the reader clicks, unless ``onTapItem`` takes the click. ``DisplayView`` sets SwiftUI's `openURL`.
        public var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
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

        private let itemsView = DisplayItemsView()
        private let overlaysView = OverlaysContainerView()
        let overlayHost: DisplayOverlayHost
        let mounter: DisplayItemMounter
        var scrollableRegions: [String: DisplayScrollableRegionView] = [:]
        private var scrollableRegionPool: [DisplayScrollableRegionView] = []
        /// The address of the link under the mouse, while that is the tool tip.
        var linkToolTip: String?
        private var hasResolvedAppearance = false
        private var displayLink: CADisplayLink?
        private var memoryPressureSource: (any DispatchSourceMemoryPressure)?
        private var needsFrames = false
        private(set) var isWindowOccluded = false
        var isDisplayLinkPaused: Bool { displayLink?.isPaused ?? true }
        public private(set) var isLiveScrolling = false
        private var isScrollerTracking = false
        // Overridable by tests because synthetic events cannot set NSApplication.currentEvent.
        var currentEvent: @MainActor () -> NSEvent? = { NSApplication.shared.currentEvent }
        private var isContentVisible = false
        private var isPlacingItems = false
        private var accessibilityElementsByID: [String: DisplayAccessibilityElement] = [:]
        /// Where the last click was, what it selected, and in what units, for a shift-click to go on from.
        var lastClick: (position: TextPosition, selection: DisplaySelection?, granularity: Granularity)?
        var didHandleKeyCommand = false

        private static let registerServicesSendTypes: Void = {
            NSApp?.registerServicesMenuSendTypes([.string], returnTypes: [])
        }()

        nonisolated public override var isFlipped: Bool { true }
        public override static var isCompatibleWithResponsiveScrolling: Bool { true }
        public override var wantsUpdateLayer: Bool { true }

        /// Enables recording diagnostic counters into ``placementMetrics`` on each placement pass.
        public var tracksPlacementMetrics: Bool {
            get { mounter.tracksPlacementMetrics }
            set { mounter.tracksPlacementMetrics = newValue }
        }

        public var placementMetrics: DisplayPlacementMetrics { mounter.placementMetrics }

        /// Active nested horizontal scroll views keyed by owning item ID.
        public var scrollableRegionViews: [String: DisplayPlatformScrollView] { scrollableRegions }

        /// Creates a document view bound to `controller` for assignment to `NSScrollView.documentView`.
        public init(controller: DisplayController) {
            self.controller = controller
            overlayHost = DisplayOverlayHost(container: overlaysView)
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
        public var scale: CGFloat { max(1, window?.backingScaleFactor ?? 2) }
        public var maximumFramesPerSecond: Int { window?.screen?.maximumFramesPerSecond ?? 60 }
        /// Display P3 or sRGB, whichever is as wide as the display's own space. Core Animation reads the space of every
        /// band it is given on the main thread, which takes 50 times longer for a display's profile than for a name.
        public var colorSpace: CGColorSpace {
            DisplayRasterizer.colorSpace(isWideGamut: window?.colorSpace?.cgColorSpace?.isWideGamutRGB == true)
        }
        public var deliversFrameTicks: Bool { displayLink != nil }

        public override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            controller.liveResizeDidEnd()
        }

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let clip else {
                isLiveScrolling = false
                isScrollerTracking = false
                isWindowOccluded = false
                controller.detach(self)
                displayLink?.invalidate()
                displayLink = nil
                memoryPressureSource?.cancel()
                memoryPressureSource = nil
                releaseSurfaces(keeping: .null)
                mounter.imageHost.tearDown()
                accessibilityElementsByID.removeAll()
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
            if let scrollView = enclosingScrollView {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(liveScrollWillStart(_:)),
                    name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
                NotificationCenter.default.addObserver(
                    self, selector: #selector(liveScrollDidEnd),
                    name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
            }
            updateAppearance()
            if let window {
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                    NotificationCenter.default.addObserver(
                        self, selector: #selector(windowKeyStateDidChange), name: name,
                        object: window)
                }
                NotificationCenter.default.addObserver(
                    self, selector: #selector(windowOcclusionStateDidChange),
                    name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            displayLink?.invalidate()
            let link = displayLink(target: self, selector: #selector(frameDidTick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
            memoryPressureSource?.cancel()
            let pressure = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical], queue: .main)
            pressure.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else {
                        pressure.cancel()
                        return
                    }
                    self.releaseOffscreenMemory()
                }
            }
            pressure.resume()
            memoryPressureSource = pressure
            _ = Self.registerServicesSendTypes
            isWindowOccluded = false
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
        private var resolvedSystemSelectionColor: CGColor?

        private func updateAppearance() {
            let name = effectiveAppearance.name
            let increasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let base = DisplayAppearance.system(for: effectiveAppearance)
            guard
                name != resolvedAppearanceName || increasedContrast != resolvedIncreasedContrast
                    || base.selectionColor != resolvedSystemSelectionColor
                    || !hasResolvedAppearance
            else {
                return
            }
            resolvedAppearanceName = name
            resolvedIncreasedContrast = increasedContrast
            resolvedSystemSelectionColor = base.selectionColor
            hasResolvedAppearance = true
            let resolved = controller.resolveAppearance(base)
            controller.setAppearance(resolved)
            updateSelectionColor()
            mounter.invalidate()
            placeItemsIfNeeded()
        }

        @objc private func windowOcclusionStateDidChange() {
            guard let window, let clip else { return }
            let occluded = !window.occlusionState.contains(.visible)
            guard occluded != isWindowOccluded else { return }
            isWindowOccluded = occluded
            updateFrameLink()
            if occluded {
                releaseSurfaces(keeping: clip.documentVisibleRect)
            } else {
                placeItemsIfNeeded()
            }
        }

        func releaseOffscreenMemory() {
            guard let clip else { return }
            releaseSurfaces(keeping: clip.documentVisibleRect)
            controller.dropFarPreparedItems(from: viewportTop, screen: clip.bounds.height)
        }

        private func releaseSurfaces(keeping visible: CGRect) {
            mounter.releaseOffscreen(keeping: visible)
            for scroller in scrollableRegions.values {
                let localVisible =
                    visible.isNull
                    ? .null : visible.offsetBy(dx: -scroller.frame.minX, dy: -scroller.frame.minY)
                scroller.releaseOffscreenBands(keeping: localVisible)
            }
            for scroller in scrollableRegionPool { scroller.removeFromSuperview() }
            scrollableRegionPool.removeAll()
            overlayHost.drainPool()
            DisplayBandLayer.discardRetiredSurfaces()
            BandRasterizer.drainSurfacePool()
        }

        @objc private func liveScrollWillStart(_ notification: Notification) {
            isLiveScrolling = true
            controller.noteActivity()
            // Works around an AppKit bug: when a click in a scroller's track is still animating
            // its page scroll as the press ends, AppKit hands `didEndLiveScroll` to the animation,
            // which never posts it, so the view would stay live-scrolling. A scroller tracks a
            // press in a nested event-tracking loop with its pressed part set, and a default-mode
            // perform runs only once that loop has returned, so it ends the live scroll then.
            // Harmless if AppKit posts the end itself: the perform then finds nothing to end.
            // A scroller keeps the part it tracked after a knob drag, so a gesture's live scroll,
            // which AppKit starts as it handles a scroll event, never counts as tracking one.
            let scrollView = notification.object as? NSScrollView
            isScrollerTracking =
                currentEvent()?.type != .scrollWheel
                && [scrollView?.verticalScroller, scrollView?.horizontalScroller]
                    .contains { ($0?.hitPart ?? .noPart) != .noPart }
            guard isScrollerTracking else { return }
            perform(#selector(scrollerTrackingDidReturn), with: nil, afterDelay: 0, inModes: [.default])
        }

        @objc private func scrollerTrackingDidReturn() {
            if isScrollerTracking { liveScrollDidEnd() }
        }

        @objc private func liveScrollDidEnd() {
            isLiveScrolling = false
            isScrollerTracking = false
            controller.liveScrollDidEnd()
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
            if overlaysView.frame != bounds { overlaysView.frame = bounds }
        }

        public override func layout() {
            super.layout()
            placeItemsIfNeeded()
        }

        public override func prepareContent(in rect: NSRect) {
            mounter.prepare(rect)
            // AppKit asks for content before it says that the view scrolled.
            clipDidChange()
            super.prepareContent(in: rect)
        }

        /// Re-runs ``DisplayOverlayProvider/configureOverlayView(_:for:)`` on every currently
        /// mounted overlay view without remounting or re-laying out items.
        public func reloadOverlays() {
            overlayHost.reload()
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
            // A live scroll's rubber band holds the bounds past the document's edges, where the
            // controller keeps them while content changes; the UIKit host keeps them the same way.
            var origin = isLiveScrolling ? proposed.origin : clip.constrainBoundsRect(proposed).origin
            origin.y = (origin.y * scale).rounded() / scale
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
            // AppKit lays views out on its display cycle, but Core Animation commits the scroll
            // and document size changes that came with this request at the end of this run loop
            // pass. Placing now keeps the item layers in the same commit, as UIKit's layout does.
            if !isPlacingItems { placeItemsIfNeeded() }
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
            displayLink?.isPaused = !needsFrames || isWindowOccluded
        }

        @objc private func frameDidTick(_ link: CADisplayLink) {
            if needsFrames, !isWindowOccluded { controller.frameDidTick() }
        }

        private func placeItemsIfNeeded() {
            guard !isWindowOccluded, !controller.isUpdating else {
                needsLayout = true
                return
            }
            guard let clip, mounter.needsPlacement(visible: clip.documentVisibleRect) else {
                return
            }
            placeItems()
        }

        private func placeItems() {
            guard let clip, hasResolvedAppearance, controller.itemWidth > 0 else { return }
            // Preparing visible items can resize them, which requests placement again.
            isPlacingItems = true
            defer { isPlacingItems = false }
            if isContentVisible {
                controller.ensureVisibleItemsReady(in: clip.documentVisibleRect, within: controller.layoutBudget)
            }
            attachItemsLayer()
            updateSelectionColor()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            mounter.keepsPlaceForVoiceOver = overlayHost.isVoiceOverOn()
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
            let localDrawn = drawn.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let localVisible =
                visible.isNull ? .null : visible.offsetBy(dx: -frame.minX, dy: -frame.minY)
            scroller.show(
                itemID: itemID, offset: controller.scrollableRegionOffsets[itemID] ?? 0,
                region: region, frame: frame, key: key,
                appearance: controller.appearance, scale: scale, colorSpace: colorSpace,
                drawn: localDrawn, visible: localVisible, frameDraws: mounter.activeFrameDraws)
        }

        private func scrollableRegionDidScroll(_ scroller: DisplayScrollableRegionView) {
            guard let itemID = scroller.itemID else { return }
            controller.scrollableRegionDidScroll(itemID: itemID, scrollX: scroller.scrollX)
        }

        func showScrollableRegionSelection(
            itemID: String, range: Range<Int>?, color: CGColor
        ) {
            scrollableRegions[itemID]?.showSelection(range, color: color)
        }

        func showOverlays(itemID: String, slots: [DisplayOverlaySlot], origin: CGPoint) {
            overlayHost.show(itemID: itemID, slots: slots, origin: origin)
        }

        func moveOverlays(itemID: String, origin: CGPoint, bottom: CGFloat) {
            overlayHost.move(itemID: itemID, origin: origin, bottom: bottom)
        }

        func removeOverlays(itemID: String) {
            overlayHost.remove(itemID: itemID)
        }

        func removeScrollableRegion(itemID: String) {
            guard let scroller = scrollableRegions.removeValue(forKey: itemID) else { return }
            scroller.resetForReuse()
            scroller.isHidden = true
            if scrollableRegionPool.count < ScrollableRegionTiles.maxPooledScrollers {
                scrollableRegionPool.append(scroller)
            } else {
                scroller.removeFromSuperview()
            }
        }
    }

    final class DisplayAccessibilityElement: NSAccessibilityElement, NSAccessibilityElementProtocol {
        var onPress: (@MainActor () -> Void)?
        var screenFrame: (@MainActor () -> NSRect?)?
        var onScrollToVisible: (@MainActor () -> Void)?
        private(set) var links: [DisplayAccessibilityElement] = []

        /// VoiceOver may be on one, and must open the address it said, so each stays with its address.
        func setLinks(to urls: [URL]) {
            guard links.map({ $0.accessibilityURL() }) != urls else { return }
            links = urls.map { url in
                if let old = links.firstIndex(where: { $0.accessibilityURL() == url }) { return links.remove(at: old) }
                let link = DisplayAccessibilityElement()
                link.setAccessibilityURL(url)
                return link
            }
            setAccessibilityChildren(links)
        }

        /// Where the links are in the value, or empty if an app's label leaves out the text they are in.
        var linkPlaces: [NSRange] = []

        /// The value with its links marked, by which VoiceOver opens the one it is on.
        override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
            guard let text = accessibilityValue() as? String else { return super.accessibilityAttributedString(for: range) }
            let marked = NSMutableAttributedString(string: text)
            for (link, place) in zip(links, linkPlaces) { marked.addAttribute(.accessibilityLink, value: link, range: place) }
            return marked.attributedSubstring(from: NSIntersectionRange(range, NSRange(location: 0, length: marked.length)))
        }

        /// Where characters of the value are on screen. Without this, and the answers below, all of which Apple's text gives,
        /// VoiceOver doesn't always press the link it is on.
        var frameOfRange: (@MainActor (NSRange) -> NSRect?)?

        private var text: NSString { (accessibilityValue() as? String ?? "") as NSString }

        override func accessibilityNumberOfCharacters() -> Int { text.length }

        override func accessibilityVisibleCharacterRange() -> NSRange { NSRange(location: 0, length: text.length) }

        override func accessibilityString(for range: NSRange) -> String? {
            accessibilityAttributedString(for: range)?.string
        }

        override func accessibilityFrame(for range: NSRange) -> NSRect {
            guard let frameOfRange else { return accessibilityFrame() }
            return MainActor.assumeIsolated { frameOfRange(range) } ?? accessibilityFrame()
        }

        override func accessibilityRange(for index: Int) -> NSRange {
            (0..<text.length).contains(index)
                ? text.rangeOfComposedCharacterSequence(at: index) : NSRange(location: index, length: 0)
        }

        override func accessibilityStyleRange(for index: Int) -> NSRange {
            let all = NSRange(location: 0, length: text.length)
            guard (0..<all.length).contains(index), let marked = accessibilityAttributedString(for: all) else {
                return NSRange(location: index, length: 0)
            }
            var range = NSRange()
            marked.attribute(.accessibilityLink, at: index, longestEffectiveRange: &range, in: all)
            return range
        }

        static let scrollToVisible = NSAccessibility.Action(rawValue: "AXScrollToVisible")

        override func accessibilityIdentifier() -> String {
            super.accessibilityIdentifier() ?? ""
        }

        override func accessibilityFrame() -> NSRect {
            guard let screenFrame else { return super.accessibilityFrame() }
            return MainActor.assumeIsolated { screenFrame() } ?? super.accessibilityFrame()
        }

        override func accessibilityPerformPress() -> Bool {
            guard let onPress else { return false }
            MainActor.assumeIsolated { onPress() }
            return true
        }

        /// Text offers no press, as Apple's doesn't.
        override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
            if selector == #selector(accessibilityPerformPress) { return onPress != nil }
            return super.isAccessibilitySelectorAllowed(selector)
        }

        // AppKit routes AXScrollToVisible only through these older action methods.
        override func accessibilityActionNames() -> [NSAccessibility.Action] {
            (onPress != nil ? [.press] : []) + [Self.scrollToVisible]
        }

        override func accessibilityPerformAction(_ action: NSAccessibility.Action) {
            if action == .press {
                _ = accessibilityPerformPress()
            } else if action == Self.scrollToVisible, let onScrollToVisible {
                MainActor.assumeIsolated { onScrollToVisible() }
            }
        }
    }

    extension DisplayDocumentView {
        /// An element of its own, as a table view is, so that any scroll view it is in reports the whole document as its
        /// contents. VoiceOver scrolls by those to show an element that can't scroll itself into view, such as a host's
        /// button overlay; an ignored view's contents are the elements it lists, which are only those near the view.
        public override func isAccessibilityElement() -> Bool { true }

        public override func accessibilityRole() -> NSAccessibility.Role? { .group }

        public override func accessibilityLabel() -> String? { displayAccessibilityLabel }

        /// The tool tip, by default, but a link's is not about the whole list.
        public override func accessibilityHelp() -> String? { linkToolTip == nil ? super.accessibilityHelp() : nil }

        /// The items near the visible rect and their overlays in reading order, as the UIKit host lists them. VoiceOver
        /// scrolls each element into view as it reaches it, which moves this window along. VoiceOver stays on an item that
        /// scrolls away, as in a table view, and goes on from there, so for it those lately near the view are listed too.
        public override func accessibilityChildren() -> [Any]? {
            guard let clip = enclosingScrollView?.contentView else { return super.accessibilityChildren() }
            let visible = clip.documentVisibleRect
            let items = controller.accessibleItems(
                around: CGRect(x: 0, y: visible.minY, width: bounds.width, height: visible.height),
                and: mounter.keepsPlaceForVoiceOver ? Array(mounter.mountedIDs) : [])
            var kept: [String: DisplayAccessibilityElement] = [:]
            kept.reserveCapacity(items.count)
            var ordered: [(origin: CGPoint, element: Any)] = items.map { item in
                let element = accessibilityElementsByID[item.id] ?? DisplayAccessibilityElement()
                element.setAccessibilityParent(self)
                element.setAccessibilityIdentifier(item.id)
                element.screenFrame = { [weak self, id = item.id] in self?.screenFrame(ofItem: id) }
                element.onScrollToVisible = { [weak self, id = item.id] in
                    self?.scrollItemToVisible(id)
                }
                element.setAccessibilityLabel(item.label)
                element.setAccessibilityValue(nil)
                element.onPress = nil
                switch item.role {
                case .disclosure(let isExpanded):
                    element.setAccessibilityRole(.disclosureTriangle)
                    element.setAccessibilityValue(isExpanded ? 1 : 0)
                    element.onPress = { [weak self] in _ = self?.onTapItem?(item.id, .zero) }
                case .staticText:
                    element.setAccessibilityRole(.staticText)
                    element.setAccessibilityLabel(nil)
                    element.setAccessibilityValue(item.label)
                case .image:
                    element.setAccessibilityRole(.image)
                case .heading(let level):
                    element.setAccessibilityRole(.init(rawValue: "AXHeading"))
                    element.setAccessibilityValue(level)
                }
                describeText(of: element, item)
                kept[item.id] = element
                return (frameBesideOverlays(ofItemAt: item.index).origin, element)
            }
            accessibilityElementsByID = kept
            // Overlays of the listed items only: views mounted for items further away would put controls from elsewhere
            // in the document into the reading order. The text in a scrollable region is read with its item.
            let span = items.reduce(CGRect.null) { $0.union($1.frame) }
            for view in overlaysView.subviews where !view.isHidden && span.intersects(view.frame) {
                // An `NSButton` says that it is larger than that, and so would come before the row it is in.
                ordered += NSAccessibility.unignoredChildren(from: [view]).map { (view.frame.origin, $0) }
            }
            return ordered.sorted { ($0.origin.y, $0.origin.x) < ($1.origin.y, $1.origin.x) }.map(\.element)
        }

        /// As a text view does: inside the text, with the address. And where its characters are.
        private func describeText(of element: DisplayAccessibilityElement, _ item: DisplayController.AccessibleItem) {
            let links = controller.links(inItemAt: item.index)
            element.setLinks(to: links.map(\.url))
            element.linkPlaces = []
            element.frameOfRange = nil
            let read = controller.currentSelectablePrepared(id: item.id, at: item.index).map(DisplayController.ReadText.init)
            let text = (item.label as NSString).range(of: read?.text ?? "")
            if let read, text.length > 0 {
                element.frameOfRange = { [weak self, id = item.id] range in
                    let shown = NSIntersectionRange(range, text)
                    guard shown.length > 0 else { return .zero }
                    let own = read.ownRange(of: NSRange(location: shown.location - text.location, length: shown.length))
                    return self?.screenFrame(ofText: own, inItem: id)
                }
                element.linkPlaces = links.map {
                    let place = read.range(of: $0.range)
                    return NSRange(location: text.location + place.location, length: place.length)
                }
            }
            for (child, link) in zip(element.links, links) {
                child.setAccessibilityParent(element)
                child.setAccessibilityRole(.link)
                child.setAccessibilitySubrole(.init(rawValue: "AXTextLink"))
                child.setAccessibilityLabel(link.text)
                child.screenFrame = { [weak self, id = item.id] in
                    self?.screenFrame(ofText: link.range, inItem: id) ?? self?.screenFrame(ofItem: id)
                }
                child.onScrollToVisible = element.onScrollToVisible
                child.onPress = { [weak self, id = item.id] in
                    guard let self else { return }
                    let rects = controller.textRects(link.range, inItem: id, scrollX: regionScrollX)
                    openLink(link.url, at: rects.first.map { CGPoint(x: $0.midX, y: $0.midY) })
                }
            }
        }

        private func screenFrame(ofText range: Range<Int>, inItem id: String) -> NSRect? {
            let rects = controller.textRects(range, inItem: id, scrollX: regionScrollX)
            guard let window, !rects.isEmpty else { return nil }
            return window.convertToScreen(convert(rects.reduce(.null) { $0.union($1) }, to: nil))
        }

        private func screenFrame(ofItem id: String) -> NSRect? {
            guard let window, let index = controller.itemIndex.index(for: id) else { return nil }
            return window.convertToScreen(convert(frameBesideOverlays(ofItemAt: index), to: nil))
        }

        /// The largest part of an item above, below, or between its overlays. VoiceOver goes by where elements are, and
        /// reads what is inside one before it: buttons came before their row, and from a row taller than the view it
        /// went back to them. A view in the text comes after the words before it, so the part is above or left of that.
        private func frameBesideOverlays(ofItemAt index: Int) -> CGRect {
            let frame = controller.layout.frame(forItemAt: index)
            let content = controller.preparedEntry(forItemAt: index)?.content as? any OverlayPreparedItem
            let overlays = (content?.overlaySlots() ?? []).sorted { $0.frame.minY < $1.frame.minY }
            var part = CGRect.zero
            func consider(from top: CGFloat, to bottom: CGFloat, width: CGFloat) {
                guard (bottom - top) * width > part.width * part.height else { return }
                part = CGRect(x: 0, y: top, width: width, height: bottom - top)
            }
            var top: CGFloat = 0
            for overlay in overlays {
                let (start, end) = (overlay.frame.minY, overlay.frame.maxY)
                consider(from: top, to: start, width: frame.width)
                if overlay.isInText {
                    let left = overlays.filter { $0.frame.minY < end && $0.frame.maxY > start }.map(\.frame.minX).min()
                    consider(from: start, to: end, width: left ?? 0)
                    if !part.isEmpty { break }
                }
                top = max(top, end)
            }
            if part.isEmpty || !overlays.contains(where: \.isInText) { consider(from: top, to: frame.height, width: frame.width) }
            return part.isEmpty ? frame : part.offsetBy(dx: frame.minX, dy: frame.minY)
        }

        private func scrollItemToVisible(_ id: String) {
            guard let index = controller.itemIndex.index(for: id),
                let visible = enclosingScrollView?.contentView.documentVisibleRect
            else { return }
            var frame = controller.layout.frame(forItemAt: index)
            frame.size.height = min(frame.height, visible.height)
            guard !visible.contains(frame), scrollToVisible(frame) else { return }
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }
#endif
