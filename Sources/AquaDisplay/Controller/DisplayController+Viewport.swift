public import CoreGraphics
import Synchronization

/// Where the view is, and who moves it: the host it is attached to, the reader, changes to the items, and jumps.
extension DisplayController {
    /// Binds a platform ``DisplayViewportHost`` to this controller and syncs document height,
    /// initial alignment, and background layout work.
    ///
    /// A host attached before is detached first. SwiftUI adds a view's replacement before it removes the
    /// view, and AppKit and UIKit move a view between windows without taking it out in between.
    public func attach(_ host: any DisplayViewportHost) {
        if let previous = self.host { detach(previous) }
        updating {
            self.host = host
            lastViewport = nil
            host.setContentVisible(!isAwaitingInitialAlignment)
            adjusting { host.setDocumentHeight(layout.totalHeight) }
            if let viewport = host.viewport { viewportBecameAvailable(viewport) }
            alignInitialIfPossible()
            requestWork()
            requestPlacement()
            host.setNeedsFrameUpdates(needsFrameUpdates)
        }
    }

    /// Unbinds `host`, notifies ``onDetach``, and drops the layouts of items far from the view.
    public func detach(_ host: any DisplayViewportHost) {
        guard self.host === host else { return }
        baselineTop = viewportTop
        onDetach?(isAwaitingInitialAlignment ? nil : savedPlace())
        dropFarPreparedItems()
        reveal?.timeout?.cancel()
        reveal?.timeout = nil
        endAhead = nil
        layoutAhead?.cancel()
        layoutAhead = nil
        rest?.cancel()
        rest = nil
        host.setNeedsFrameUpdates(false)
        if self.host === host { self.host = nil }
    }

    /// Notifies the controller that ``host``'s viewport size, insets, or scroll offset changed.
    ///
    /// Called by `DisplayDocumentView` and `DisplayScrollView` on scroll, resize, and inset
    /// changes. Handles character-anchored width resize, follow-state transitions, and scheduling
    /// visible layout work.
    public func viewportDidChange() {
        guard let host, !isAdjusting else { return }
        guard let viewport = host.viewport else {
            lastViewport?.size.height = 0  // However tall it opens again, that is a new height.
            return
        }
        let top = host.viewportTop
        guard let last = lastViewport else {
            updating {
                viewportBecameAvailable(viewport)
                alignInitialIfPossible()
            }
            return
        }
        if viewport != last {
            updating {
                lastViewport = viewport
                let widthChanged = viewport.size.width != last.size.width
                let resizeAnchor =
                    widthChanged && !isFollowingEnd && !isAwaitingInitialAlignment
                    ? LineAnchor(atViewportTop: baselineTop, height: last.visibleHeight, in: self) : nil
                if widthChanged { setViewportWidth(viewport.size.width) }
                if isAwaitingInitialAlignment {
                    move(to: initialTargetTop(viewport).top)
                } else if makeUnseenJump() {
                    // It moved the view.
                } else if isFollowingEnd
                    || (follow != .off
                        && viewport.bottomInset != last.bottomInset
                        && isNearEnd(top: baselineTop, last))
                {
                    move(to: endTop(viewport))
                } else if let restoredTop = resizeAnchor?.viewportTop(in: self) {
                    move(to: restoredTop)
                } else {
                    move(to: baselineTop)
                }
                alignInitialIfPossible()
                viewportDidMove()
            }
            return
        }
        let from = baselineTop
        guard abs(top - from) > halfPixel else { return }
        // From past the end the rubber band returns to the end, but AppKit's settles on the end
        // as it was a frame earlier, short of an end the document has grown past since: that is
        // not the reader leaving the end, so the view goes to the end in the same pass.
        if isFollowingEnd, liveStretch(at: from) > 0, top < endTop(viewport) {
            move(to: endTop(viewport))
            viewportDidMove()
            return
        }
        baselineTop = top
        if abs(top - from) > Self.scrollDirectionThreshold { isScrollingDown = top > from }
        if !isAwaitingInitialAlignment, !items.isEmpty,
            let scroll = ScrollFollowPolicy.readerScroll(
                from: from, to: top, endTop: endTop(viewport),
                // Near the end, a finger that shakes would else keep getting pulled there.
                isNearBottom: isLiveScrolling ? top >= endTop(viewport) - halfPixel : isNearEnd(top: top, viewport),
                tolerance: halfPixel)
        {
            follow.note(scroll)
            if isLiveScrolling, top > from { noteEndAhead() } else { endAhead = nil }
            onReaderScroll?(scroll)
        }
        updateEndVisibility()
        viewportDidMove(jumped: abs(top - from) > viewport.visibleHeight)
    }

    /// Keeps where the document ended when the reader turned toward it, from when that item's real height is known.
    private func noteEndAhead() {
        if endAhead == nil, let last = items.last {
            endAhead = ReadingPlace(
                anchorID: last.id, offsetIntoItem: .infinity, groupID: last.groupID, offsetIntoGroup: .infinity,
                viewportTop: 0)
        }
        guard let place = endAhead, place.offsetIntoItem == .infinity, let index = itemIndex.index(for: place.anchorID),
            preparedCache[place.anchorID] != nil || measuredItemSizes[place.anchorID] != nil
        else { return }
        endAhead?.offsetIntoItem = layout.size(at: index).height
    }

    /// Hosts call this when ``DisplayViewportHost/isLiveScrolling`` turns false. The list follows the end again if the
    /// gesture reached where that was, even if more streamed in since.
    public func liveScrollDidEnd() {
        guard !isLiveScrolling, endAhead != nil else { return }
        noteEndAhead()
        defer { endAhead = nil }
        guard follow != .off, !isFollowing, !isAwaitingInitialAlignment, !hasNonEmptySelection, let viewport = host?.viewport,
            let end = endAhead.flatMap({ offset(for: $0) }),
            min(end - viewport.visibleHeight, endTop(viewport)) - viewportTop <= ScrollFollowPolicy.nearEndDistance
        else { return }
        onReaderScroll?(.reachedEnd)
        if isNearEnd(top: viewportTop, viewport) { follow.note(.reachedEnd) } else { jumpToEnd() }
    }

    private func viewportBecameAvailable(_ viewport: DisplayViewport) {
        updating {
            lastViewport = viewport
            let wasAwaiting = isAwaitingInitialAlignment
            let (top, place) = (baselineTop, readingPlace(atViewportTop: baselineTop))
            let widthChanged = viewportWidth != viewport.size.width
            let resizeAnchor =
                widthChanged && !wasAwaiting
                ? LineAnchor(atViewportTop: baselineTop, height: anchoredHeight, in: self) : nil
            if widthChanged { setViewportWidth(viewport.size.width) }
            if !isAwaitingInitialAlignment {
                if !makeUnseenJump(), !wasAwaiting {
                    move(
                        to: isFollowingEnd
                            ? endTop(viewport)
                            : resizeAnchor?.viewportTop(in: self) ?? place.flatMap { offset(for: $0) } ?? top)
                }
            } else if !items.isEmpty {
                move(to: initialTargetTop(viewport).top)
            } else {
                baselineTop = host?.viewportTop ?? 0
                updateEndVisibility()
            }
            viewportDidMove()
        }
    }

    /// Keeps the line at the top of the view there through `change`, which lays out the items in view again.
    func keepingLine(_ change: () -> Void) {
        let line =
            isFollowingEnd || isAwaitingInitialAlignment
            ? nil : LineAnchor(atViewportTop: viewportTop, height: anchoredHeight, in: self)
        change()
        guard let top = line?.viewportTop(in: self) else { return }
        baselineTop = top
        move(to: top)
    }

    func changeGeometry(replacing range: Range<Int> = 0..<0, unseen: Set<Int> = [], _ change: () -> Void) {
        let follows = isFollowingEnd
        let top = viewportTop
        let oldHeight = layout.totalHeight
        // A live scroll's rubber band holds the viewport past an edge, and the gesture's next
        // event puts it as far past that edge again: moving it in between shows each line twice.
        let stretch = liveStretch(at: top)
        let place =
            follows || stretch != 0 ? nil : readingPlace(atViewportTop: top, replacing: range, isUnseen: unseen.contains)
        change()
        // A new line can be higher than the stretch. UIKit forgets how far a finger went once the view isn't past the end.
        if stretch > 0, layout.totalHeight > oldHeight, let viewport = host?.viewport { move(to: endTop(viewport) + stretch) }
        adjusting { host?.setDocumentHeight(layout.totalHeight) }
        if let viewport = host?.viewport {
            if isAwaitingInitialAlignment {
                move(to: initialTargetTop(viewport).top)
            } else if stretch != 0 {
                move(to: stretch < 0 ? top : endTop(viewport) + stretch)
            } else if follows {
                move(to: endTop(viewport))
            } else {
                let target = place.flatMap { offset(for: $0) } ?? top
                // Hosts keep a live scroll's position past an edge, which only a stretch needs.
                move(to: isLiveScrolling ? min(max(target, 0), endTop(viewport)) : target)
            }
        } else {
            let place = lostPlace ?? place
            let target = place.flatMap { offset(for: $0) }
            baselineTop = target ?? top
            if target == nil { lostPlace = place }
        }
        alignInitialIfPossible()
        requestPlacement()
    }

    /// Scrolls to the bottom of the document and resumes end-following when
    /// ``ScrollBehavior/pinsToEnd`` is enabled.
    public func jumpToEnd() {
        reveal?.pendingRestore = nil
        reveal?.opensAtEnd = true
        endAhead = nil
        follow.note(.reachedEnd)
        unseenJump = nil
        guard let host, let viewport = host.viewport else {
            // In the last point of the last item, the end of a view of any height.
            baselineTop = max(0, layout.totalHeight - 1)
            if !isAwaitingInitialAlignment { unseenJump = .end }
            return
        }
        host.stopDeceleration()
        if isAwaitingInitialAlignment {
            move(to: endTop(viewport))
            alignInitialIfPossible()
        } else {
            arriveAtEnd(viewport)
            requestPlacement()
            viewportDidMove()
        }
    }

    /// Goes to the end. The real heights of the items there decide where that is, and can bring others into view.
    private func arriveAtEnd(_ viewport: DisplayViewport) {
        var height: CGFloat
        repeat {
            height = layout.totalHeight
            move(to: endTop(viewport))
            ensureVisibleItemsReady(in: viewRect(viewport))
        } while layout.totalHeight != height
    }

    /// Scrolls so that the item with `id` is aligned in the viewport according to `alignment` (as
    /// near as the document's edges allow), shifted by `offset` points. Does nothing if no item has
    /// that `id`.
    ///
    /// It stays there while the items around it get their real heights. Before the first screen is shown, that screen
    /// opens there.
    public func scrollToItem(
        _ id: String, alignment: DisplayScrollAlignment = .top, offset: CGFloat = 0
    ) {
        guard let index = itemIndex.index(for: id) else { return }
        let place = DisplaySavedPlace(
            anchorID: id, offsetIntoItem: offset, groupID: items[index].groupID, offsetIntoGroup: 0)
        reveal?.opensAtEnd = false
        reveal?.pendingAlignment = alignment
        reveal?.pendingRestore = place
        endAhead = nil
        unseenJump = nil
        guard let host, let viewport = host.viewport else {
            baselineTop = scrollTop(for: place, alignment: alignment, visibleHeight: anchoredHeight) ?? baselineTop
            if !isAwaitingInitialAlignment {
                unseenJump = .item(id, alignment: alignment, offset: offset)
            }
            return
        }
        host.stopDeceleration()
        arrive(at: place, alignment: alignment, viewport)
        if isAwaitingInitialAlignment {
            alignInitialIfPossible()
        } else {
            follow.note(isEndVisible ? .reachedEnd : .awayFromEnd)
            requestPlacement()
            viewportDidMove()
        }
    }

    /// Goes to `place` and prepares what is in view there, until that no longer moves it.
    private func arrive(at place: DisplaySavedPlace, alignment: DisplayScrollAlignment?, _ viewport: DisplayViewport) {
        var target: CGFloat {
            scrollTop(for: place, alignment: alignment, visibleHeight: viewport.visibleHeight)
                .map { min($0, endTop(viewport)) } ?? viewportTop
        }
        var state: (CGFloat, CGFloat, CGFloat) { (target, viewportTop, layout.totalHeight) }
        // The end that the list follows would take it back there each time something is prepared.
        let followed = follow
        follow = .off
        defer { follow = followed }
        updating {
            var before: (CGFloat, CGFloat, CGFloat)
            repeat {
                move(to: target)
                before = state
                ensureVisibleItemsReady(in: viewRect(viewport))
            } while state != before
        }
    }

    /// The viewport top that shows `place`, or `nil` if its item and group are gone. Without an `alignment`, the
    /// place is one that the reader left.
    private func scrollTop(
        for place: DisplaySavedPlace, alignment: DisplayScrollAlignment?, visibleHeight: CGFloat
    ) -> CGFloat? {
        guard let alignment else { return offset(for: place).map { max(0, $0) } }
        guard let (top, bottom) = extent(of: place) else { return nil }
        let base =
            switch alignment {
            case .top: top
            case .center: (top + bottom - visibleHeight) / 2
            case .bottom: bottom - visibleHeight
            }
        return max(0, base + place.offsetIntoItem)
    }

    enum UnseenJump {
        case end
        case item(String, alignment: DisplayScrollAlignment, offset: CGFloat)
    }

    /// Makes the jump that had no viewport. Returns `false` if there is none, or its item is gone.
    private func makeUnseenJump() -> Bool {
        defer { unseenJump = nil }
        switch unseenJump {
        case nil: return false
        case .end: jumpToEnd()
        case .item(let id, let alignment, let offset):
            guard itemIndex.index(for: id) != nil else { return false }
            scrollToItem(id, alignment: alignment, offset: offset)
        }
        return true
    }

    /// Temporarily pauses end-following while an item expands in place, automatically resuming once
    /// the document end becomes visible again.
    public func noteExpansion() { follow.noteExpansion() }
    /// Current unobscured viewport top offset in document coordinates.
    public var viewportTop: CGFloat {
        if let host, host.viewport != nil { host.viewportTop } else { baselineTop }
    }
    /// Returns the maximum vertical scroll offset (`max(0, totalHeight - visibleHeight)`) for `viewport`.
    func endTop(_ viewport: DisplayViewport) -> CGFloat {
        max(0, layout.totalHeight - viewport.visibleHeight)
    }

    /// How far a live scroll holds `top` past the scrollable range: negative above it, and zero
    /// inside it or when not live scrolling.
    private func liveStretch(at top: CGFloat) -> CGFloat {
        guard let host, host.isLiveScrolling, let viewport = host.viewport else { return 0 }
        let stretch = top - min(max(top, 0), endTop(viewport))
        return abs(stretch) > halfPixel ? stretch : 0
    }

    /// Less than this is the host aligning to pixels. A slow drag moves by one pixel for each frame.
    private var halfPixel: CGFloat { 0.5 / max(1, host?.scale ?? 1) }

    private func isNearEnd(top: CGFloat, _ viewport: DisplayViewport) -> Bool {
        layout.totalHeight - (top + viewport.visibleHeight) <= ScrollFollowPolicy.nearEndDistance
    }

    /// The only place that moves the view. Call ``viewportDidMove(jumped:)`` and ``requestPlacement()`` after it, once
    /// the items are where they belong.
    private func move(to top: CGFloat) {
        guard let host else { return }
        adjusting { host.setViewportTop(top) }
        baselineTop = host.viewportTop
        lastViewport = host.viewport
        updateEndVisibility()
    }

    func adjusting(_ body: () -> Void) {
        let was = isAdjusting
        isAdjusting = true
        body()
        isAdjusting = was
    }

    /// `viewportMoved` when that may have brought an edge near or taken it away, and not a change to the items.
    func loadPagesIfNeeded(viewportMoved: Bool) {
        if olderPages.load != nil {
            olderPages.loadIfNeeded(viewportMoved: viewportMoved, isNear: { [weak self] in self?.isNearLeadingEdge == true }) {
                [weak self] in self?.replaceItems(0..<0, with: $0)
            }
        }
        if newerPages.load != nil {
            newerPages.loadIfNeeded(viewportMoved: viewportMoved, isNear: { [weak self] in self?.isNearTrailingEdge == true }) {
                [weak self] in
                guard let self else { return }
                replaceItems(items.count..<items.count, with: $0)
            }
        }
    }

    private var isNearLeadingEdge: Bool { isNearEdge { _ in viewportTop } }
    private var isNearTrailingEdge: Bool { isNearEdge { layout.totalHeight - viewportTop - $0.visibleHeight } }

    private func isNearEdge(_ distance: (DisplayViewport) -> CGFloat) -> Bool {
        guard !isAwaitingInitialAlignment, let viewport = lastViewport else { return false }
        return distance(viewport) < max(Self.edgeMinimumDistance, viewport.visibleHeight)
    }

    func initialTargetTop(_ viewport: DisplayViewport) -> (top: CGFloat, restored: Bool) {
        if let reveal, let place = reveal.pendingRestore,
            let top = scrollTop(for: place, alignment: reveal.pendingAlignment, visibleHeight: viewport.visibleHeight)
        {
            return (min(top, endTop(viewport)), true)
        }
        return (reveal?.opensAtEnd == true || configuration.scrollBehavior.anchorEdge == .bottom ? endTop(viewport) : 0, false)
    }

    private func updateEndVisibility() {
        guard let host, let viewport = host.viewport, !items.isEmpty, !isAwaitingInitialAlignment
        else {
            if !isEndVisible { isEndVisible = true }
            return
        }
        let visible = isNearEnd(top: host.viewportTop, viewport)
        if isEndVisible != visible { isEndVisible = visible }
        follow.noteEndVisible(visible)
    }

    /// Shows the first screen, laid out, unless the app holds it back.
    func alignInitialIfPossible() {
        // An update ends first: opening placeholders here would move the items that it still has to change.
        guard updateDepth == 0, let reveal, let host, let viewport = host.viewport,
            viewport.visibleHeight > 0, itemWidth > 0, !items.isEmpty
        else { return }
        if !reveal.isDue, isInitialAlignmentBlocked?(reveal.pendingRestore) == true {
            guard reveal.timeout == nil else { return }
            self.reveal?.timeout = Task { [weak self, revealTimeout] in
                try? await Task.sleep(for: revealTimeout)
                guard !Task.isCancelled else { return }
                self?.reveal?.isDue = true
                self?.alignInitialIfPossible()
            }
            return
        }
        let target = initialTargetTop(viewport)
        reveal.timeout?.cancel()
        self.reveal = nil
        if target.restored, let place = reveal.pendingRestore {
            arrive(at: place, alignment: reveal.pendingAlignment, viewport)
            if !isEndVisible { follow.note(.awayFromEnd) }
        } else if target.top > 0 {
            arriveAtEnd(viewport)
        } else {
            move(to: 0)
            ensureVisibleItemsReady(in: viewRect(viewport))
            if isFollowingEnd { arriveAtEnd(viewport) }
        }
        host.setContentVisible(true)
        requestPlacement()
        requestWork()
        onDidShow?()
        onVisibleItemsReady?()
        loadPagesIfNeeded(viewportMoved: true)
    }
}
