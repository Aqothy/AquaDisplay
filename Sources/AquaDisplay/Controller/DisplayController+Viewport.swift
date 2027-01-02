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
            waitsForAll = true
            host.setContentVisible(!isAwaitingInitialAlignment)
            adjusting { host.setDocumentHeight(layout.totalHeight) }
            if let viewport = host.viewport { fit(viewport) }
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
        hold?.cancel()
        hold = nil
        endAhead = nil
        layoutAhead?.cancel()
        layoutAhead = nil
        rest?.cancel()
        rest = nil
        clearFind()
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
        guard viewport == lastViewport else {
            noteMove()
            return fit(viewport)
        }
        let top = host.viewportTop
        let from = baselineTop
        guard abs(top - from) > halfPixel else { return }
        noteMove()
        find.origin = nil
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

    /// A view moves once in each frame.
    private func noteMove() {
        frameBegan = .now()
        moves.add(1, ordering: .relaxed)
    }

    /// Keeps where the document ended when the reader turned toward it, from when that item's real height is known.
    private func noteEndAhead() {
        if endAhead == nil { endAhead = items.last.map { ($0.id, $0.groupID, nil) } }
        guard let end = endAhead, end.height == nil, let index = itemIndex.index(for: end.itemID),
            preparedCache[end.itemID] != nil || measuredItemSizes[end.itemID] != nil
        else { return }
        endAhead?.height = layout.size(at: index).height
    }

    /// Hosts call this when ``DisplayViewportHost/isLiveScrolling`` turns false. The list follows the end again if the
    /// gesture reached where that was, even if more streamed in since.
    public func liveScrollDidEnd() {
        guard !isLiveScrolling, endAhead != nil else { return }
        noteEndAhead()
        defer { endAhead = nil }
        guard follow != .off, !isFollowing, !isAwaitingInitialAlignment, !hasNonEmptySelection, let viewport = host?.viewport,
            let last = endAhead,
            let end = itemIndex.index(for: last.itemID).map({ layout.frame(forItemAt: $0).minY + (last.height ?? .infinity) })
                ?? extent(ofGroup: last.groupID)?.bottom,
            min(end - viewport.visibleHeight, endTop(viewport)) - viewportTop <= ScrollFollowPolicy.nearEndDistance
        else { return }
        onReaderScroll?(.reachedEnd)
        if isNearEnd(top: viewportTop, viewport) { follow.note(.reachedEnd) } else { jumpToEnd() }
    }

    /// Shows the same place in `viewport`: the end if the list follows it, or else the line at the top.
    private func fit(_ viewport: DisplayViewport) {
        updating {
            let last = lastViewport
            lastViewport = viewport
            let line =
                viewport.size.width != viewportWidth && !isFollowingEnd
                ? linePlace(atViewportTop: baselineTop, height: (last ?? viewport).visibleHeight) : nil
            setViewportWidth(viewport.size.width)
            if isAwaitingInitialAlignment {
                move(to: top(of: firstPlace, visibleHeight: viewport.visibleHeight) ?? 0)
            } else if let jump = unseenJump, top(of: jump, visibleHeight: viewport.visibleHeight) != nil {
                go(to: jump)
            } else if isFollowingEnd
                || follow != .off && last.map({ viewport.bottomInset != $0.bottomInset && isNearEnd(top: baselineTop, $0) }) == true
            {
                move(to: endTop(viewport))
            } else {
                move(to: line.flatMap(topOfLine) ?? baselineTop)
            }
            // An item that isn't there may still come before the first screen.
            if !isAwaitingInitialAlignment { unseenJump = nil }
            viewportDidMove()
        }
    }

    /// Keeps the line at the top of the view there through `change`, which lays out the items in view again.
    func keepingLine(_ change: () -> Void) {
        let line = isFollowingEnd || isAwaitingInitialAlignment ? nil : linePlace(atViewportTop: viewportTop, height: anchoredHeight)
        change()
        guard let top = line.flatMap(topOfLine) else { return }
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
                move(to: self.top(of: firstPlace, visibleHeight: viewport.visibleHeight) ?? 0)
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
            let kept = place.flatMap { offset(for: $0) }
            // If every item around it went, the next view shows it once they are back.
            if unseenJump == nil, kept == nil { unseenJump = place.map { .item($0.item, nil) } }
            baselineTop = unseenJump.flatMap(topWithoutView) ?? kept ?? top
        }
        alignInitialIfPossible()
        requestPlacement()
    }

    /// Somewhere to go.
    enum Place {
        case top, end
        /// Without an alignment, one that the reader left.
        case item(DisplaySavedPlace, DisplayScrollAlignment?)
    }

    /// Scrolls to the bottom of the document and resumes end-following when
    /// ``ScrollBehavior/pinsToEnd`` is enabled.
    public func jumpToEnd() {
        follow.note(.reachedEnd)
        go(to: .end)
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
        let place = DisplaySavedPlace(anchorID: id, offsetIntoItem: offset, groupID: items[index].groupID, offsetIntoGroup: 0)
        go(to: .item(place, alignment))
    }

    /// Schedules `saved` to be restored when initial alignment completes.
    ///
    /// Has no effect after initial alignment has already completed.
    public func restoreSavedPlace(_ saved: DisplaySavedPlace) {
        if isAwaitingInitialAlignment { unseenJump = .item(saved, nil) }
    }

    /// Goes to `place`, or once there is a view to show it in.
    func go(to place: Place) {
        endAhead = nil
        find.origin = nil
        unseenJump = place
        guard let host, let viewport = host.viewport else {
            baselineTop = topWithoutView(of: place) ?? baselineTop
            return
        }
        host.stopDeceleration()
        guard !isAwaitingInitialAlignment else {
            move(to: top(of: firstPlace, visibleHeight: viewport.visibleHeight) ?? 0)
            return alignInitialIfPossible()
        }
        unseenJump = nil
        arrive(at: place, viewport)
        if case .item(_, _?) = place { follow.note(isEndVisible ? .reachedEnd : .awayFromEnd) }
        requestPlacement()
        viewportDidMove()
    }

    /// Goes to `place` and prepares what is in view there, until that no longer moves it.
    private func arrive(at place: Place, _ viewport: DisplayViewport) {
        var target: CGFloat {
            top(of: place, visibleHeight: viewport.visibleHeight).map { min($0, endTop(viewport)) } ?? viewportTop
        }
        var state: (CGFloat, CGFloat, CGFloat) { (target, viewportTop, layout.totalHeight) }
        waitsForAll = true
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

    /// The last point of the last item is at the end of a view of any height.
    private func topWithoutView(of place: Place) -> CGFloat? {
        if case .end = place { top(of: place, visibleHeight: 1) } else { top(of: place, visibleHeight: anchoredHeight) }
    }

    /// The viewport top that shows `place`, or `nil` if its item and group are gone.
    private func top(of place: Place, visibleHeight: CGFloat) -> CGFloat? {
        switch place {
        case .top: return 0
        case .end: return max(0, layout.totalHeight - visibleHeight)
        case .item(let saved, nil): return offset(for: saved).map { max(0, $0) }
        case .item(let item, let alignment?):
            guard let (top, bottom) = extent(of: item) else { return nil }
            let base =
                switch alignment {
                case .top: top
                case .center: (top + bottom - visibleHeight) / 2
                case .bottom: bottom - visibleHeight
                }
            return max(0, base + item.offsetIntoItem)
        }
    }

    private var pendingRestore: DisplaySavedPlace? {
        if case .item(let place, _) = unseenJump { place } else { nil }
    }

    /// What the first screen shows.
    private var firstPlace: Place {
        if let jump = unseenJump, top(of: jump, visibleHeight: 0) != nil { return jump }
        return configuration.scrollBehavior.anchorEdge == .bottom || isFollowingEnd ? .end : .top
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
        guard updateDepth == 0, isAwaitingInitialAlignment, let host, let viewport = host.viewport,
            viewport.visibleHeight > 0, itemWidth > 0, !items.isEmpty
        else { return }
        if !isHoldOver, isInitialAlignmentBlocked?(pendingRestore) == true {
            guard hold == nil else { return }
            hold = Task { [weak self, revealTimeout] in
                try? await Task.sleep(for: revealTimeout)
                guard !Task.isCancelled else { return }
                self?.isHoldOver = true
                self?.alignInitialIfPossible()
            }
            return
        }
        hold?.cancel()
        let place = firstPlace
        (isAwaitingInitialAlignment, unseenJump) = (false, nil)
        arrive(at: place, viewport)
        if case .item = place, !isEndVisible { follow.note(.awayFromEnd) }
        host.setContentVisible(true)
        requestPlacement()
        requestWork()
        onDidShow?()
        onVisibleItemsReady?()
        loadPagesIfNeeded(viewportMoved: true)
    }
}
