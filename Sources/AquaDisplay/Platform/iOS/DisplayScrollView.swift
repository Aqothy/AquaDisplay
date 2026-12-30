#if os(iOS)
    public import UIKit

    /// Native UIKit scroll host for a ``DisplayController``.
    ///
    /// Manages tiled `IOSurface` item layers, pooled overlay views, nested horizontal scroll
    /// regions, system Light/Dark and Dynamic Type trait changes, memory-warning surface eviction,
    /// and native non-editable `UITextInteraction` cross-item selection.
    public final class DisplayScrollView: UIScrollView, UIScrollViewDelegate, DisplayViewportHost,
        DisplayItemMounterDelegate
    {
        public let controller: DisplayController
        public var menuActions: ((DisplaySelectionContext) -> [DisplayMenuAction])? {
            get { contentView.menuActions }
            set { contentView.menuActions = newValue }
        }
        public var overlayProvider: (any DisplayOverlayProvider)? {
            get { overlayHost.provider }
            set {
                if overlayHost.setProvider(newValue) {
                    mounter.invalidateOverlays()
                    setNeedsLayout()
                }
            }
        }
        /// Optional asynchronous image loader for ``ImagePreparedItem`` slots.
        public var imageProvider: (any DisplayImageProvider)? {
            get { mounter.imageProvider }
            set {
                if mounter.setImageProvider(newValue) {
                    setNeedsLayout()
                }
            }
        }
        /// Optional tap handler receiving `(itemID, itemLocalPoint)`. Return `true` to consume the tap.
        public var onTapItem: ((String, CGPoint) -> Bool)? {
            get { contentView.onTapItem }
            set { contentView.onTapItem = newValue }
        }
        /// Opens a link that the reader taps, unless ``onTapItem`` takes the tap. ``DisplayView`` sets SwiftUI's `openURL`.
        public var openURL: @MainActor (URL) -> Void = { UIApplication.shared.open($0) }

        let contentView = DisplayTextInputView()
        private let itemsView = UIView()
        private let scrollableRegionsView = PassthroughView()
        private let overlaysView = PassthroughView()
        private let overlayHost: DisplayOverlayHost
        let mounter: DisplayItemMounter
        private var hasResolvedAppearance = false
        private var updateLink: UIUpdateLink?
        private var needsFrames = false
        private var wasLiveScrolling = false
        private static let offsetTolerance: CGFloat = 0.01
        private var isContentVisible = false
        private var laidOutSize = CGSize.zero
        var scrollableRegions: [String: DisplayScrollableRegionScroller] = [:]
        private var scrollableRegionPool: [DisplayScrollableRegionScroller] = []
        let tapDelegate = DisplayTapGestureDelegate()
        private var keyboardTransition: KeyboardTransition?
        private var lastNotifiedSelectionRects: [CGRect] = []
        private var edgeScroller: SelectionEdgeScroller?

        private struct KeyboardTransition {
            let end: CFTimeInterval
            let options: UIView.AnimationOptions
        }

        /// Enables recording diagnostic counters into ``placementMetrics`` on each placement pass.
        public var tracksPlacementMetrics: Bool {
            get { mounter.tracksPlacementMetrics }
            set { mounter.tracksPlacementMetrics = newValue }
        }

        public var placementMetrics: DisplayPlacementMetrics { mounter.placementMetrics }

        /// Active nested horizontal scroll views keyed by owning item ID.
        public var scrollableRegionViews: [String: DisplayPlatformScrollView] { scrollableRegions }

        public init(controller: DisplayController) {
            self.controller = controller
            overlayHost = DisplayOverlayHost(container: overlaysView)
            mounter = DisplayItemMounter(container: itemsView.layer)
            mounter.drawsSelection = false
            super.init(frame: .zero)
            mounter.delegate = self
            delegate = self
            contentView.controller = controller
            contentView.overlaysView = overlaysView
            tapDelegate.overlaysView = overlaysView
            contentView.onOpenLink = { [weak self] in self?.openLink($0, at: $1) }
            contentView.scrollX = { [weak self] itemID in
                self?.scrollableRegions[itemID]?.scrollX ?? 0
            }
            alwaysBounceVertical = true
            showsHorizontalScrollIndicator = false
            keyboardDismissMode = .interactive
            contentInsetAdjustmentBehavior = .never
            automaticallyAdjustsScrollIndicatorInsets = false
            backgroundColor = .clear
            itemsView.isUserInteractionEnabled = false
            contentView.addSubview(itemsView)
            contentView.addSubview(scrollableRegionsView)
            contentView.addSubview(overlaysView)
            contentView.alpha = 0
            addSubview(contentView)
            NotificationCenter.default.addObserver(
                contentView, selector: #selector(DisplayTextInputView.voiceOverMoved),
                name: UIAccessibility.elementFocusedNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(keyboardWillChangeFrame(_:)),
                name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
            for name in [
                UIApplication.didReceiveMemoryWarningNotification,
                UIApplication.didEnterBackgroundNotification,
            ] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(releaseOffscreenMemory), name: name, object: nil)
            }
            registerForTraitChanges([
                UITraitUserInterfaceStyle.self, UITraitDisplayScale.self,
                UITraitAccessibilityContrast.self, UITraitDisplayGamut.self,
            ]) { (view: DisplayScrollView, _) in
                view.updateAppearance()
            }
            registerForTraitChanges([
                UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self,
            ]) { (view: DisplayScrollView, _) in
                view.controller.environmentDidChange()
            }
            installInteractions()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        public var scale: CGFloat { max(1, traitCollection.displayScale) }
        public var colorSpace: CGColorSpace {
            DisplayRasterizer.colorSpace(isWideGamut: traitCollection.displayGamut == .P3)
        }
        public var deliversFrameTicks: Bool { window?.windowScene != nil }
        public var isLiveScrolling: Bool { isTracking || isDecelerating }

        /// Whether the user is resizing the window (iPadOS 26 and later). Read live from the
        /// scene so the view cannot stay stuck in resize mode if a KVO notification is missed.
        public var inLiveResize: Bool {
            if #available(iOS 26, *) {
                return window?.windowScene?.effectiveGeometry.isInteractivelyResizing ?? false
            }
            return false
        }
        private var lastObservedLiveResize = false
        private var sceneGeometryObservation: NSKeyValueObservation?

        public override func didMoveToWindow() {
            super.didMoveToWindow()
            observeSceneGeometry()
            guard window != nil else {
                wasLiveScrolling = false
                updateLink?.isEnabled = false
                updateLink = nil
                controller.detach(self)
                releaseSurfaces(keeping: .null)
                mounter.imageHost.tearDown()
                return
            }
            updateAppearance()
            controller.attach(self)
            updateFrameLink()
        }

        @objc func releaseOffscreenMemory() {
            releaseSurfaces(keeping: visibleRect)
            controller.dropFarPreparedItems(from: viewportTop, screen: bounds.height)
        }

        private func releaseSurfaces(keeping visible: CGRect) {
            mounter.releaseOffscreen(keeping: visible)
            for scroller in scrollableRegions.values {
                let localVisible =
                    visible.isNull
                    ? .null : visible.offsetBy(dx: -scroller.frame.minX, dy: -scroller.frame.minY)
                scroller.releaseOffscreenBands(keeping: localVisible)
            }
            for scroller in scrollableRegionPool { discard(scroller) }
            scrollableRegionPool.removeAll()
            overlayHost.drainPool()
            contentView.invalidateAccessibilityElements()
            DisplayBandLayer.discardRetiredSurfaces()
            BandRasterizer.drainSurfacePool()
        }

        private func updateAppearance() {
            let base = DisplayAppearance.system(for: traitCollection)
            let resolved = controller.resolveAppearance(base)
            hasResolvedAppearance = true
            controller.setAppearance(resolved)
            mounter.invalidate()
            setNeedsLayout()
        }

        public override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != laidOutSize {
                laidOutSize = bounds.size
                matchContentWidth()
                controller.viewportDidChange()
            }
            placeItemsIfNeeded()
        }

        public func scrollViewDidScroll(_ scrollView: UIScrollView) {
            controller.viewportDidChange()
            placeItemsIfNeeded()
        }

        public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { controller.liveScrollDidEnd() }
        }

        public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            controller.liveScrollDidEnd()
        }

        public override func adjustedContentInsetDidChange() {
            super.adjustedContentInsetDidChange()
            controller.viewportDidChange()
            setNeedsLayout()
        }

        // Allow vertical drags starting on overlay controls to scroll instead of sticking on controls.
        public override func touchesShouldCancel(in view: UIView) -> Bool {
            if view is UIControl || view.isDescendant(of: overlaysView) { return true }
            return super.touchesShouldCancel(in: view)
        }

        @objc private func keyboardWillChangeFrame(_ notification: Notification) {
            guard
                let duration = notification.userInfo?[
                    UIResponder.keyboardAnimationDurationUserInfoKey]
                    as? TimeInterval, duration > 0,
                let curve = notification.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey]
                    as? UInt
            else {
                keyboardTransition = nil
                return
            }
            // UIView.AnimationOptions stores the curve shifted left 16 bits.
            keyboardTransition = KeyboardTransition(
                end: CACurrentMediaTime() + duration,
                options: UIView.AnimationOptions(rawValue: curve << 16))
        }

        /// Updates `contentInset` and `verticalScrollIndicatorInsets`, animating alongside an active
        /// keyboard frame transition when one is in flight.
        public func setViewportInsets(_ insets: UIEdgeInsets) {
            guard contentInset != insets else { return }
            let change = {
                self.contentInset = insets
                self.verticalScrollIndicatorInsets = insets
            }
            let now = CACurrentMediaTime()
            if window != nil, let transition = keyboardTransition, transition.end > now {
                UIView.animate(
                    withDuration: transition.end - now, delay: 0,
                    options: [transition.options, .beginFromCurrentState, .allowUserInteraction],
                    animations: change)
            } else {
                UIView.performWithoutAnimation(change)
            }
        }

        /// Re-runs ``DisplayOverlayProvider/configureOverlayView(_:for:)`` on every currently
        /// mounted overlay view without remounting or re-laying out items.
        public func reloadOverlays() {
            overlayHost.reload()
        }

        // MARK: DisplayViewportHost

        public var viewport: DisplayViewport? {
            guard bounds.width > 0, bounds.height > 0 else { return nil }
            return DisplayViewport(
                size: bounds.size, topInset: adjustedContentInset.top,
                bottomInset: adjustedContentInset.bottom)
        }

        public var viewportTop: CGFloat { contentOffset.y + adjustedContentInset.top }

        public func setDocumentHeight(_ height: CGFloat) {
            noteLiveScrollIfActive()
            let size = CGSize(width: bounds.width, height: height)
            if contentSize != size { contentSize = size }
            matchContentWidth()
        }

        private func matchContentWidth() {
            let frame = CGRect(x: 0, y: 0, width: bounds.width, height: contentSize.height)
            if contentView.frame != frame {
                contentView.frame = frame
                itemsView.frame = contentView.bounds
                scrollableRegionsView.frame = contentView.bounds
                overlaysView.frame = contentView.bounds
            }
        }

        private func restingOffset(_ y: CGFloat) -> CGFloat {
            let minimum = -adjustedContentInset.top
            let maximum = contentSize.height + adjustedContentInset.bottom - bounds.height
            return min(max(y, minimum), max(minimum, maximum))
        }

        // Assigning contentOffset preserves active drag/deceleration; setContentOffset would cancel it.
        // While a finger is down or a deceleration runs, UIKit owns the range (rubber-banding).
        public func setViewportTop(_ top: CGFloat) {
            noteLiveScrollIfActive()
            var y = top - adjustedContentInset.top
            if !isTracking, !isDecelerating { y = restingOffset(y) }
            let aligned = (y * scale).rounded() / scale
            guard abs(contentOffset.y - aligned) > Self.offsetTolerance else { return }
            contentOffset = CGPoint(x: contentOffset.x, y: aligned)
        }

        public func setContentVisible(_ visible: Bool) {
            isContentVisible = visible
            contentView.alpha = visible ? 1 : 0
        }

        public func setNeedsItemPlacement() {
            mounter.invalidate()
            setNeedsLayout()
            prepareItemsInView()
        }

        /// Without waiting for the layout pass, before which the queue would lay them out too.
        private func prepareItemsInView() {
            guard hasResolvedAppearance, isContentVisible else { return }
            controller.ensureVisibleItemsReady(in: visibleRect)
        }

        public func setNeedsFrameUpdates(_ needed: Bool) {
            needsFrames = needed
            updateFrameLink()
        }

        public func setNeedsSelectionDisplay() {
            lastNotifiedSelectionRects = currentSelectionRects()
            if !contentView.isApplyingSystemSelection { contentView.selectionGeometryDidChange() }
        }

        public func selectedTextWillChange() {
            contentView.inputDelegate?.textWillChange(contentView)
        }

        public func selectedTextDidChange() {
            contentView.inputDelegate?.textDidChange(contentView)
            lastNotifiedSelectionRects = currentSelectionRects()
        }

        private func currentSelectionRects() -> [CGRect] {
            controller.currentSelectionRects(
                scrollX: { scrollableRegions[$0]?.scrollX ?? 0 }, fullWidth: true)
        }

        private func notifySelectionGeometryIfChanged() {
            guard controller.selection != nil, !isLiveScrolling else { return }
            let current = currentSelectionRects()
            guard current != lastNotifiedSelectionRects else { return }
            lastNotifiedSelectionRects = current
            contentView.selectionGeometryDidChange()
        }

        public func stopDeceleration() {
            guard !isTracking else { return }
            setContentOffset(contentOffset, animated: false)
        }

        private func updateFrameLink() {
            let active = (needsFrames || wasLiveScrolling) && window?.windowScene != nil
            if active, updateLink == nil {
                let link = UIUpdateLink(view: self)
                link.addAction(target: self, selector: #selector(frameDidTick))
                updateLink = link
            }
            updateLink?.isEnabled = active
            updateLink?.requiresContinuousUpdates = active
        }

        private func noteLiveScrollIfActive() {
            guard isLiveScrolling, !wasLiveScrolling else { return }
            wasLiveScrolling = true
            updateFrameLink()
        }

        @objc private func frameDidTick() {
            settleAfterLiveScroll()
            controller.frameDidTick()
        }

        /// UIKit brings an out-of-range offset back after a drag or a deceleration (including the
        /// bounce after catching one), but not after a touch that never dragged, which content can
        /// shrink under. On the first frame after such a touch, animates back into range the way
        /// UIKit would. The selection highlight stays put during both, and moves to its text here.
        private func settleAfterLiveScroll() {
            let previous = wasLiveScrolling
            wasLiveScrolling = isLiveScrolling
            if previous != wasLiveScrolling { updateFrameLink() }
            guard previous, !isLiveScrolling else { return }
            notifySelectionGeometryIfChanged()
            let settled = restingOffset(contentOffset.y)
            guard abs(settled - contentOffset.y) > 0.5 / scale else { return }
            setContentOffset(CGPoint(x: contentOffset.x, y: settled), animated: true)
        }

        private func placeItemsIfNeeded() {
            guard !controller.isUpdating else {
                setNeedsLayout()
                return
            }
            guard mounter.needsPlacement(visible: visibleRect) else { return }
            placeItems()
        }

        private var visibleRect: CGRect {
            CGRect(x: 0, y: contentOffset.y, width: bounds.width, height: bounds.height)
        }

        private func placeItems() {
            guard hasResolvedAppearance, controller.itemWidth > 0 else { return }
            prepareItemsInView()
            matchContentWidth()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            UIView.performWithoutAnimation {
                mounter.place(
                    controller, visible: visibleRect, documentWidth: bounds.width,
                    appearance: controller.appearance,
                    scale: scale,
                    colorSpace: colorSpace, showsContent: isContentVisible)
            }
            contentView.invalidateAccessibilityElements()
            notifySelectionGeometryIfChanged()
        }

        // MARK: DisplayItemMounterDelegate

        func showScrollableRegion(
            itemID: String, region: DisplayScrollableRegion, key: LayoutKey, origin: CGPoint,
            drawn: CGRect,
            visible: CGRect
        ) {
            let scroller =
                scrollableRegions[itemID] ?? scrollableRegionPool.popLast()
                ?? makeScrollableRegionScroller()
            if scrollableRegions[itemID] == nil {
                scrollableRegions[itemID] = scroller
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

        // UIKit's text interaction claims touches only when the hit view is contentView or above it,
        // so the scroller's pan sits on contentView while the scroller passes body touches through.
        private func makeScrollableRegionScroller() -> DisplayScrollableRegionScroller {
            let scroller = DisplayScrollableRegionScroller()
            scrollableRegionsView.addSubview(scroller)
            contentView.addGestureRecognizer(scroller.panGestureRecognizer)
            return scroller
        }

        private func discard(_ scroller: DisplayScrollableRegionScroller) {
            contentView.removeGestureRecognizer(scroller.panGestureRecognizer)
            scroller.removeFromSuperview()
        }

        // UIKit tells the scene, not its views, when a resize starts and ends; observing
        // `effectiveGeometry` is the documented way to follow it from elsewhere (it is KVO compliant,
        // https://developer.apple.com/documentation/uikit/uiwindowscene/effectivegeometry).
        private func observeSceneGeometry() {
            sceneGeometryObservation = nil
            lastObservedLiveResize = false
            guard #available(iOS 26, *), let scene = window?.windowScene else { return }
            sceneGeometryObservation = scene.observe(\.effectiveGeometry, options: .initial) { [weak self] scene, _ in
                MainActor.assumeIsolated {
                    self?.sceneResizingDidChange(scene.effectiveGeometry.isInteractivelyResizing)
                }
            }
        }

        private func sceneResizingDidChange(_ resizing: Bool) {
            guard resizing != lastObservedLiveResize else { return }
            lastObservedLiveResize = resizing
            if !resizing { controller.liveResizeDidEnd() }
        }

        private func scrollableRegionDidScroll(_ scroller: DisplayScrollableRegionScroller) {
            notifySelectionGeometryIfChanged()
            guard let itemID = scroller.itemID else { return }
            controller.scrollableRegionDidScroll(itemID: itemID, scrollX: scroller.scrollX)
        }

        func removeScrollableRegion(itemID: String) {
            guard let scroller = scrollableRegions.removeValue(forKey: itemID) else { return }
            scroller.resetForReuse()
            scroller.isHidden = true
            if scrollableRegionPool.count < ScrollableRegionTiles.maxPooledScrollers {
                scrollableRegionPool.append(scroller)
            } else {
                discard(scroller)
            }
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
    }

    private final class PassthroughView: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let hit = super.hitTest(point, with: event)
            return hit === self ? nil : hit
        }
    }

    // Separate delegate object so UIScrollView doesn't conform to UIGestureRecognizerDelegate and
    // intercept its own panGestureRecognizer on overlay views.
    final class DisplayTapGestureDelegate: NSObject, UIGestureRecognizerDelegate {
        weak var overlaysView: UIView?

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch
        ) -> Bool {
            if let overlaysView, touch.view?.isDescendant(of: overlaysView) == true {
                return false
            }
            guard let list = gestureRecognizer.view as? DisplayScrollView else { return false }
            // A touch that stops the list or a code block is no tap.
            let isStop = list.isDecelerating || list.scrollableRegions.values.contains {
                $0.isDecelerating && $0.bounds.contains(touch.location(in: $0))
            }
            return !isStop && !(touch.view is UIControl)
        }

        /// UIKit's own taps, which show the menu, would keep this one from its app. And this one, while it waits, would keep
        /// the next touch from scrolling.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            other is UITapGestureRecognizer || other is UIPanGestureRecognizer
        }

        /// On text, a tap waits for UIKit's double tap, which selects a word instead, as links in Apple's text view do.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer
        ) -> Bool {
            guard let tap = gestureRecognizer as? UITapGestureRecognizer, let list = tap.view as? DisplayScrollView,
                let other = other as? UITapGestureRecognizer, other.numberOfTapsRequired > tap.numberOfTapsRequired
            else { return false }
            let item = list.controller.layout.index(at: gestureRecognizer.location(in: list.contentView))
            return item.map(list.controller.isSelectable(at:)) ?? false
        }
    }

    extension DisplayScrollView {
        func installInteractions() {
            let selection = UITextInteraction(for: .nonEditable)
            selection.textInput = contentView
            selection.delegate = contentView
            // Not to the scroll view, whose scrolling UIKit's text gestures would stop for a moment after each tap.
            contentView.addInteraction(selection)
            edgeScroller = SelectionEdgeScroller(self, following: selection)
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = tapDelegate
            addGestureRecognizer(tap)
        }

        /// As a tap there would: the app may take it.
        private func openLink(_ url: URL, at point: CGPoint) {
            if let hit = controller.itemID(atDocumentPoint: point), onTapItem?(hit.id, hit.localPoint) == true { return }
            openURL(url)
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            let point = recognizer.location(in: contentView)
            let link = controller.link(atDocumentPoint: point, scrollX: { scrollableRegions[$0]?.scrollX ?? 0 })
            // UIKit shows or hides the menu there.
            if link == nil, controller.hasSelectionRect(near: point, scrollX: { scrollableRegions[$0]?.scrollX ?? 0 }) { return }
            if let hit = controller.itemID(atDocumentPoint: point),
                onTapItem?(hit.id, hit.localPoint) == true
            {
                return
            }
            if let link {
                openURL(link)
            } else if controller.selection != nil {
                controller.setSelection(nil)
            }
        }
    }
#endif
