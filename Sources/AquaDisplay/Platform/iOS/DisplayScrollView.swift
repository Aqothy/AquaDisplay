#if os(iOS)
    import UIKit

    public final class DisplayScrollView: UIScrollView, UIScrollViewDelegate, DisplayViewportHost,
        DisplayItemMounterDelegate
    {
        public let controller: DisplayController
        public var menuActions: ((DisplaySelectionContext) -> [DisplayMenuAction])? {
            get { contentView.menuActions }
            set { contentView.menuActions = newValue }
        }
        public var overlayProvider: (any DisplayOverlayProvider)? {
            didSet { overlayProviderDidChange(previous: oldValue) }
        }
        public var onTapItem: ((String, CGPoint) -> Bool)? {
            get { contentView.onTapItem }
            set { contentView.onTapItem = newValue }
        }

        private struct MountedOverlay {
            var slot: DisplayOverlaySlot
            let view: DisplayPlatformView
        }

        let contentView = DisplayTextInputView()
        private let itemsView = UIView()
        private let scrollableRegionsView = PassthroughView()
        let mounter: DisplayItemMounter
        private var hasResolvedAppearance = false
        private var updateLink: UIUpdateLink?
        private var needsFrames = false
        private var isContentVisible = false
        private var laidOutSize = CGSize.zero
        var scrollableRegions: [String: DisplayScrollableRegionScroller] = [:]
        private var scrollableRegionPool: [DisplayScrollableRegionScroller] = []
        private var mountedOverlays: [String: [MountedOverlay]] = [:]
        private var overlayPool: [String: [DisplayPlatformView]] = [:]
        let tapDelegate = DisplayTapGestureDelegate()
        private var keyboardTransition: KeyboardTransition?
        private var lastNotifiedSelectionRects: [CGRect] = []

        private struct KeyboardTransition {
            let end: CFTimeInterval
            let options: UIView.AnimationOptions
        }

        public var textInputView: UIView & UITextInput { contentView }

        public var tracksPlacementMetrics: Bool {
            get { mounter.tracksPlacementMetrics }
            set { mounter.tracksPlacementMetrics = newValue }
        }

        public var placementMetrics: DisplayPlacementMetrics { mounter.placementMetrics }

        public var scrollableRegionViews: [String: DisplayPlatformScrollView] { scrollableRegions }

        public init(controller: DisplayController) {
            self.controller = controller
            mounter = DisplayItemMounter(container: itemsView.layer)
            mounter.drawsSelection = false
            super.init(frame: .zero)
            mounter.delegate = self
            delegate = self
            contentView.controller = controller
            contentView.columnX = { [weak self] in self?.columnX ?? 0 }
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
            contentView.alpha = 0
            addSubview(contentView)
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
                UITraitAccessibilityContrast.self,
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

        public override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                updateLink?.isEnabled = false
                updateLink = nil
                controller.detach(self)
                releaseSurfaces(keeping: .null)
                return
            }
            updateAppearance()
            controller.attach(self)
            updateFrameLink()
        }

        @objc private func releaseOffscreenMemory() {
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
            drainOverlayPool()
            BandRasterizer.drainSurfacePool()
        }

        private func updateAppearance() {
            let base = DisplayAppearance.system(for: traitCollection)
            let resolved = controller.resolveAppearance(base)
            hasResolvedAppearance = true
            mounter.selectionColor = resolved.selectionColor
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

        public override func adjustedContentInsetDidChange() {
            super.adjustedContentInsetDidChange()
            controller.viewportDidChange()
            setNeedsLayout()
        }

        // Allow vertical drags starting on overlay controls to scroll instead of sticking on UIControl.
        public override func touchesShouldCancel(in view: UIView) -> Bool {
            if view is UIControl { return true }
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
            keyboardTransition = KeyboardTransition(
                end: CACurrentMediaTime() + duration,
                options: UIView.AnimationOptions(rawValue: curve << 16))
        }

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
                setNeedsLayout()
            } else {
                reloadOverlays()
            }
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
            }
        }

        // Assigning contentOffset preserves active drag/deceleration; setContentOffset would cancel it.
        public func setViewportTop(_ top: CGFloat) {
            var y = top - adjustedContentInset.top
            if !isTracking, !isDecelerating {
                let maximum = max(
                    -adjustedContentInset.top,
                    contentSize.height + adjustedContentInset.bottom - bounds.height)
                y = min(max(y, -adjustedContentInset.top), maximum)
            }
            let aligned = (y * scale).rounded() / scale
            guard abs(contentOffset.y - aligned) > 0.01 else { return }
            contentOffset = CGPoint(x: contentOffset.x, y: aligned)
        }

        public func setContentVisible(_ visible: Bool) {
            isContentVisible = visible
            contentView.alpha = visible ? 1 : 0
        }

        public func setNeedsItemPlacement() {
            mounter.invalidate()
            setNeedsLayout()
        }

        public func setNeedsFrameUpdates(_ needed: Bool) {
            needsFrames = needed
            updateFrameLink()
        }

        public func setNeedsSelectionDisplay() {
            lastNotifiedSelectionRects = currentSelectionRects()
            selectionDidChange()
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
                columnX: columnX, scrollX: { scrollableRegions[$0]?.scrollX ?? 0 }, fullWidth: true)
        }

        private func notifySelectionGeometryIfChanged() {
            guard controller.selection != nil, !isTracking, !isDecelerating else { return }
            let current = currentSelectionRects()
            guard current != lastNotifiedSelectionRects else { return }
            lastNotifiedSelectionRects = current
            contentView.selectionGeometryDidChange()
        }

        public var animatesJumps: Bool { window != nil }

        public func stopDeceleration() {
            guard !isTracking else { return }
            setContentOffset(contentOffset, animated: false)
        }

        private func updateFrameLink() {
            let active = needsFrames && window?.windowScene != nil
            if active, updateLink == nil {
                let link = UIUpdateLink(view: self)
                link.addAction(target: self, selector: #selector(frameDidTick))
                updateLink = link
            }
            updateLink?.isEnabled = active
            updateLink?.requiresContinuousUpdates = active
        }

        @objc private func frameDidTick() {
            controller.frameDidTick()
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
            guard hasResolvedAppearance, controller.columnWidth > 0 else { return }
            if isContentVisible {
                controller.ensureVisibleItemsReady(in: visibleRect)
            }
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
                scroller.onHorizontalScroll = { [weak self] in
                    self?.notifySelectionGeometryIfChanged()
                }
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

        private func scrollableRegionDidScroll(_ scroller: DisplayScrollableRegionScroller) {
            guard let itemID = scroller.itemID else { return }
            controller.scrollableRegionOffsets[itemID] = scroller.scrollX
            controller.pauseBackfillBriefly(rebuildAfter: false)
        }

        func showScrollableRegionSelection(
            itemID: String, range: Range<Int>?, color: CGColor
        ) {
            scrollableRegions[itemID]?.showSelection(range, color: color)
        }

        func removeScrollableRegion(itemID: String) {
            guard let scroller = scrollableRegions.removeValue(forKey: itemID) else { return }
            scroller.resetForReuse()
            scroller.isHidden = true
            if scrollableRegionPool.count < 8 {
                scrollableRegionPool.append(scroller)
            } else {
                discard(scroller)
            }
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
                    contentView.addSubview(view)
                }
                if view.superview == nil { contentView.addSubview(view) }
                view.isHidden = false
                let frame = slot.frame.offsetBy(dx: origin.x, dy: origin.y)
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

        public var columnX: CGFloat {
            max(0, ((bounds.width - controller.columnWidth) / 2).rounded(.down))
        }
    }

    private final class PassthroughView: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let hit = super.hitTest(point, with: event)
            return hit === self ? nil : hit
        }
    }

    // Separate delegate object so UIScrollView doesn't conform to UIGestureRecognizerDelegate and
    // intercept its own panGestureRecognizer on UIControls.
    final class DisplayTapGestureDelegate: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch
        ) -> Bool {
            !(touch.view is UIControl)
        }
    }

    extension DisplayScrollView {
        func installInteractions() {
            let selection = UITextInteraction(for: .nonEditable)
            selection.textInput = contentView
            selection.delegate = contentView
            addInteraction(selection)
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = tapDelegate
            for gesture in selection.gesturesForFailureRequirements {
                tap.require(toFail: gesture)
            }
            addGestureRecognizer(tap)
        }

        @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
            let point = recognizer.location(in: contentView)
            if let hit = controller.itemID(atDocumentPoint: point, columnX: columnX),
                onTapItem?(hit.id, hit.localPoint) == true
            {
                return
            }
            if let url = controller.link(
                atDocumentPoint: point, columnX: columnX,
                scrollX: { scrollableRegions[$0]?.scrollX ?? 0 })
            {
                UIApplication.shared.open(url)
            } else if controller.selection != nil {
                controller.setSelection(nil)
            }
        }

        func selectionDidChange() {
            guard !contentView.isApplyingSystemSelection else { return }
            contentView.selectionGeometryDidChange()
        }
    }
#endif
