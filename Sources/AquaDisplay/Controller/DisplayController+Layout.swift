import AquaText
import CoreGraphics
import Foundation
import Synchronization

/// Runs `body` on a background thread with the only reference to `value`, as freeing it can take milliseconds. The
/// task takes it out of a box: it can be done before this thread, if descheduled, drops a value that it captured.
func offMain<Value: Sendable>(_ value: consuming Value, _ body: @escaping @Sendable (Value) -> Void) {
    let box = OffMainBox(consume value)
    Task.detached(priority: .utility) {
        if let value = box.value.withLock({ exchange(&$0, with: nil) }) { body(value) }
    }
}

private final class OffMainBox<Value: Sendable>: Sendable {
    let value: Mutex<Value?>
    init(_ value: consuming Value) { self.value = Mutex(consume value) }
}

/// Frees `values` on a background thread. Callers hand their reference over with `consume`.
func releaseOffMain(_ values: consuming some Collection & Sendable) {
    if !values.isEmpty { offMain(consume values) { _ in } }
}

func releaseOffMain(_ first: consuming some Collection & Sendable, _ second: consuming some Collection & Sendable) {
    releaseOffMain(consume first)
    releaseOffMain(consume second)
}

func releaseOffMain(_ value: consuming some Sendable) { offMain(consume value) { _ in } }

extension DisplayController {
    /// Returns the expected ``LayoutKey`` for the item at `index` under the current width and theme version.
    public func currentKey(forItemAt index: Int) -> LayoutKey {
        LayoutKey(
            contentVersion: itemVersions[index],
            constraint: layout.constraint(forViewportWidth: viewportWidth),
            themeVersion: appearance.themeVersion)
    }

    /// Caches an entry the app prepared itself, for example in a streaming worker, and sizes its item.
    ///
    /// Take the key from ``currentKey(forItemAt:)`` when preparing starts, and prepare for its
    /// ``LayoutKey/constraint``. If the item, the width, or the theme changes before the entry is
    /// stored, the entry is no longer current: it doesn't size the item, and a controller that lays
    /// out items prepares it again. Offscreen background preparation yields while updates arrive,
    /// and the initial reveal happens as soon as the visible items are prepared.
    public func storePreparedItem(_ entry: PreparedEntry) {
        guard let index = itemIndex.index(for: entry.itemID) else { return }
        let expectedKey = currentKey(forItemAt: index)
        let isCurrent = entry.key == expectedKey
        if !isCurrent, preparedCache[entry.itemID]?.key == expectedKey {
            return
        }
        let old = preparedCache.insert(entry)
        let unseen: Set<Int> = isUnseen(old, before: entry) ? [index] : []
        if let old { releaseOffMain(consume old) }
        // Keep recorded sizes and layout in sync with a current prepared entry.
        if isCurrent {
            measuredItemSizes[entry.itemID] = entry.size
            if layout.size(at: index) != entry.size {
                setSizes([(index, entry.size)], unseen: unseen)
            } else {
                requestPlacement()
            }
        }
        trimPreparedItems()
        if isAwaitingInitialAlignment {
            alignInitialIfPossible()
        } else {
            noteActivity()
        }
    }

    private var screenHeight: CGFloat {
        max(1, (host?.viewport ?? lastViewport)?.visibleHeight ?? Self.fallbackScreenHeight)
    }

    private var queryWidth: CGFloat {
        max(1, viewportWidth > 0 ? viewportWidth : ((host?.viewport ?? lastViewport)?.size.width ?? 1))
    }

    static let keptScreensAbove: CGFloat = 3
    static let keptScreensBelow: CGFloat = 4

    private func keptBand(from top: CGFloat, screen: CGFloat) -> ClosedRange<CGFloat> {
        (top - Self.keptScreensAbove * screen)...(top + Self.keptScreensBelow * screen)
    }

    private func keptRect(from top: CGFloat, screen: CGFloat, width: CGFloat) -> CGRect {
        let band = keptBand(from: top, screen: screen)
        let minY = max(0, band.lowerBound)
        return CGRect(x: 0, y: minY, width: max(1, width), height: max(1, band.upperBound - minY))
    }

    func trimPreparedItems() {
        let keepRange = keptBand(from: viewportTop, screen: screenHeight)
        let protectedIDs = (selection?.anchor.itemID, selection?.focus.itemID)
        let evicted = preparedCache.trim(protecting: protectedIDs, keepRange: keepRange) { id in
            itemIndex.index(for: id).map { layout.frame(forItemAt: $0) }
        }
        releaseOffMain(consume evicted)
    }

    // On detach or a memory warning, keeps only the visible window and the selection's ends: O(log n + k),
    // swapping the old dictionary out whole instead of scanning it.
    func dropFarPreparedItems(from top: CGFloat, screen: CGFloat) {
        guard !preparedCache.isEmpty else { return }
        var keptIDs = [selection?.anchor.itemID, selection?.focus.itemID].compactMap { $0 }
        let keepRect = keptRect(from: top, screen: screen, width: queryWidth)
        for index in layout.indices(overlapping: keepRect) {
            keptIDs.append(items[index].id)
        }
        let old = preparedCache.dropFar(keeping: keptIDs)
        releaseOffMain(consume old)
    }

    private func previousPrepared(from entry: PreparedEntry?, for key: LayoutKey)
        -> DisplayPreviousPrepared?
    {
        guard let entry, entry.key.themeVersion == key.themeVersion else { return nil }
        return entry.key.contentVersion == key.contentVersion
            ? .resized(entry.content) : .updated(entry.content)
    }

    func prepareRequest(forItemAt index: Int) -> LayoutQueue.PrepareRequest {
        let item = items[index]
        let key = currentKey(forItemAt: index)
        return LayoutQueue.PrepareRequest(
            item: item, key: key, context: context,
            previous: previousPrepared(from: preparedCache[item.id], for: key))
    }

    /// Returns the cached ``PreparedEntry`` for `id`, or `nil` if not currently cached.
    public func preparedEntry(forItemID id: String) -> PreparedEntry? {
        preparedCache[id]
    }

    func preparedEntry(forItemAt index: Int) -> PreparedEntry? {
        preparedCache[items[index].id]
    }

    /// What a frame waits for its layout.
    var layoutBudget: FrameBudget { budget(\.layout) }
    /// What a frame waits for its drawing.
    var drawingBudget: FrameBudget { budget(\.drawing) }

    /// Shared by all placements of a frame, as one can cause others.
    private func budget(_ part: WritableKeyPath<FrameBudgets, FrameBudget?>) -> FrameBudget {
        guard isLiveScrolling else { return .unlimited }
        if let budget = frameBudgets[keyPath: part] { return budget }
        let budget = FrameBudget.seconds(frameShare / Double(host?.maximumFramesPerSecond ?? 60))
        frameBudgets[keyPath: part] = budget
        // Runs once the frame is done.
        Task { frameBudgets[keyPath: part] = nil }
        return budget
    }

    /// Lays out what is in view before it is shown. What takes longer than `budget` is shown later. Without one, waits for
    /// all, even for what an earlier frame didn't wait for.
    func ensureVisibleItemsReady(in visible: CGRect, within budget: FrameBudget? = nil) {
        guard configuration.laysOutItems, itemWidth > 0, !isAwaitingInitialAlignment else { return }
        defer { shownFor = (layout.constraint(forViewportWidth: viewportWidth), appearance.themeVersion) }
        let indices = layout.indices(overlapping: visible)
        guard !indices.isEmpty, !isPrepared(indices) else { return }

        let expandables = indices.compactMap { i -> (source: any ExpandableDisplayItem, version: Int)? in
            guard budget == nil || !lateItems.contains(items[i].id) else { return nil }
            return (items[i] as? any ExpandableDisplayItem).map { ($0, itemVersions[i]) }
        }
        if !expandables.isEmpty {
            let expanded = (budget ?? .unlimited).map(expandables) { [context] in
                ExpandedBatchItem(
                    source: $0.source, sourceVersion: $0.version, items: $0.source.expand(context: context), prepared: nil)
            } late: { [weak self] late in
                Task { @MainActor in
                    self?.showLate(late.source.id) { $0.applyExpandedItems([late], shouldSchedule: false) }
                }
            }
            for (expandable, result) in zip(expandables, expanded) where result == nil { lateItems.insert(expandable.source.id) }
            applyExpandedItems(expanded.compactMap(\.self), shouldSchedule: false)
        }
        let currentMinY = host.map { $0.viewportTop - ($0.viewport?.topInset ?? 0) } ?? visible.minY
        let updatedRect = CGRect(
            x: visible.minX, y: currentMinY, width: visible.width, height: visible.height)
        let visibleIndices = layout.indices(overlapping: updatedRect)
        if !visibleIndices.isEmpty {
            prepareNow(visibleIndices, within: budget)
        }
    }

    /// `show` is for what a frame didn't wait for, which can be out of date by now.
    private func showLate(_ itemID: String, _ show: (DisplayController) -> Void) {
        lateItems.remove(itemID)
        show(self)
        requestPlacement()
    }

    /// Lays out the items in view without waiting for the queue.
    func prepareItemsInView() {
        guard configuration.laysOutItems, let viewport = host?.viewport ?? lastViewport else { return }
        prepareNow(layout.indices(overlapping: viewRect(viewport)))
    }

    func viewRect(_ viewport: DisplayViewport) -> CGRect {
        CGRect(
            x: 0, y: viewportTop - viewport.topInset, width: viewport.size.width,
            height: viewport.visibleHeight + viewport.topInset)
    }

    private func prepareNow(_ indices: [Int], within budget: FrameBudget? = nil) {
        var targets: [(index: Int, request: LayoutQueue.PrepareRequest)] = []
        for i in indices {
            let item = items[i]
            guard !(item is any ExpandableDisplayItem),
                preparedCache[item.id]?.key != currentKey(forItemAt: i), budget == nil || !lateItems.contains(item.id)
            else { continue }
            targets.append((i, prepareRequest(forItemAt: i)))
        }
        guard !targets.isEmpty else { return }
        let prepared = (budget ?? .unlimited).map(targets) {
            $0.request.prepare()
        } late: { [weak self] late in
            Task { @MainActor in self?.showLate(late.itemID) { $0.storePreparedItem(late) } }
        }
        var updates: [(index: Int, size: CGSize)] = []
        var unseen: Set<Int> = []
        updates.reserveCapacity(prepared.count)
        var discarded: [PreparedEntry] = []
        for (target, entry) in zip(targets, prepared) {
            guard let entry else {
                lateItems.insert(target.request.item.id)
                continue
            }
            let old = preparedCache.insert(entry)
            if isUnseen(old, before: entry) { unseen.insert(target.index) }
            if let old { discarded.append(old) }
            measuredItemSizes[entry.itemID] = entry.size
            updates.append((target.index, entry.size))
        }
        releaseOffMain(consume discarded)
        setSizes(updates, unseen: unseen)
        trimPreparedItems()
    }

    /// Whether `entry` replaces a size that the reader never saw: a guess, by the item or the app, or from
    /// before the width or theme that the items in view were last prepared for.
    private func isUnseen(_ old: PreparedEntry?, before entry: PreparedEntry) -> Bool {
        guard let old else { return measuredItemSizes[entry.itemID] != entry.size }
        return entry.key.constraint == shownFor?.constraint && entry.key.themeVersion == shownFor?.themeVersion
            && (old.key.constraint != entry.key.constraint || old.key.themeVersion != entry.key.themeVersion)
    }

    private func viewportDistance(ofItemAt index: Int, top: CGFloat, screen: CGFloat) -> Int {
        let frame = layout.frame(forItemAt: index)
        if frame.maxY < top { return Int(top - frame.maxY) }
        return frame.minY > top + screen ? Int(frame.minY - (top + screen)) : 0
    }

    func prefetch(_ indices: [Int]) {
        guard configuration.laysOutItems, itemWidth > 0 else { return }
        let (top, screen) = (viewportTop, screenHeight)
        let jobs = indices.compactMap {
            job(for: $0, priority: viewportDistance(ofItemAt: $0, top: top, screen: screen))
        }
        guard !jobs.isEmpty else { return }
        queue.enqueueUrgent(jobs, generation: urgentGeneration)
    }

    /// Updates ``appearance`` and triggers re-layout if ``DisplayAppearance/themeVersion`` changed,
    /// or re-rasterization only if colors changed while `themeVersion` stayed equal.
    public func setAppearance(_ newAppearance: DisplayAppearance) {
        guard appearance.themeVersion != newAppearance.themeVersion else {
            let visualChanged = appearance !== newAppearance
            appearance = newAppearance
            if visualChanged { requestPlacement() }
            return
        }
        updating {
            keepingLine {
                editSelection {
                    appearance = newAppearance
                    selectableSpans.forget(after: 0)
                }
                clearMeasuredItemSizes()
                applyRememberedSizesIfMatching()
                if !isAwaitingInitialAlignment { prepareItemsInView() }
            }
            if configuration.laysOutItems {
                scheduleWork()
                backfill = .needsRebuild
                syncBackfillPause()
            }
            requestPlacement()
        }
    }

    /// Updates the caller-defined theme payload and `themeVersion` on ``appearance``.
    ///
    /// Bump `version` whenever `theme` changes item geometry (such as font sizes or spacing).
    public func setTheme(_ theme: (any Sendable)?, version: Int) {
        setAppearance(appearance.replacingTheme(theme, version: version))
    }

    func environmentDidChange() {
        if let onEnvironmentChange {
            onEnvironmentChange()
            return
        }
        setAppearance(appearance.with(themeVersion: appearance.themeVersion + 1))
    }

    static let rescheduleDistanceScreens: CGFloat = 0.25

    func viewportDidMove(jumped: Bool? = nil) {
        loadPagesIfNeeded(viewportMoved: true)
        guard configuration.laysOutItems, let viewport = lastViewport else { return }
        // A taller view reaches past the prepared screens just as one that scrolled does.
        let moved = max(abs(viewportTop - lastScheduledTop), viewport.visibleHeight - lastScheduledHeight)
        let shouldReschedule = moved > Self.rescheduleDistanceScreens * viewport.visibleHeight
        if shouldReschedule { backfill = .needsRebuild }
        noteActivity(jumped: jumped)
        if shouldReschedule { scheduleWork() }
    }

    func setViewportWidth(_ newViewportWidth: CGFloat) {
        let clamped = max(0, newViewportWidth)
        guard clamped != viewportWidth else { return }
        let oldWidth = viewportWidth
        let wasInitial = itemWidth == 0 && isAwaitingInitialAlignment
        viewportWidth = clamped
        layout.setViewportWidth(clamped)
        guard itemWidth > 0 else {
            if !measuredItemSizes.isEmpty { clearMeasuredItemSizes() }
            return
        }
        if wasInitial {
            applyRememberedSizesIfMatching()
            adjusting { host?.setDocumentHeight(layout.totalHeight) }
            scheduleWork()
            return
        }
        guard layout.columnWidth(for: oldWidth) != layout.columnWidth(for: clamped)
        else {
            adjusting { host?.setDocumentHeight(layout.totalHeight) }
            requestPlacement()
            return
        }
        clearMeasuredItemSizes()
        resetLiveScrollCredit()
        // What was prepared at this width before is current again, so nothing will measure it.
        let constraint = layout.constraint(forViewportWidth: viewportWidth)
        for entry in preparedCache.entries.values where entry.key.constraint == constraint {
            guard let i = itemIndex.index(for: entry.itemID), entry.key == currentKey(forItemAt: i) else { continue }
            measuredItemSizes[entry.itemID] = entry.size
        }
        if isLiveResizing { liveResizeChangedWidth = true }
        noteActivity(widthChanged: true)
        if !isAwaitingInitialAlignment { prepareItemsInView() }
        adjusting { host?.setDocumentHeight(layout.totalHeight) }
        scheduleWork()
    }

    var isLiveResizing: Bool { host?.inLiveResize ?? false }
    var isLiveWidthResizing: Bool { isLiveResizing && liveResizeChangedWidth }
    var isLiveScrolling: Bool { host?.isLiveScrolling ?? false }
    var isResizing: Bool { isLiveWidthResizing || activity.widthChanged }
    var drawsOnlyVisible: Bool { isLiveWidthResizing || activity.drawsOnlyVisible }

    func noteActivity(widthChanged: Bool = false, jumped: Bool? = nil) {
        guard configuration.laysOutItems, !isAwaitingInitialAlignment else { return }
        if widthChanged { backfill = .needsRebuild }
        guard host?.deliversFrameTicks == true else {
            setBackfillPaused(shouldPauseBackfill)
            if backfill == .needsRebuild, !shouldPauseBackfill { scheduleBackfill() }
            return
        }
        activity = .active(
            quietFramesRemaining: Self.quietFramesToResume,
            widthChanged: widthChanged || activity.widthChanged, jumped: jumped ?? activity.jumped)
        setBackfillPaused(true)
    }

    func advanceActivityQuiescence() {
        if !isLiveResizing { liveResizeChangedWidth = false }
        guard !isLiveWidthResizing, !isLiveScrolling else { return }
        settleLiveScrollCredit()
        switch activity {
        case .idle:
            // Resumes work held by a gesture whose end the host didn't report.
            if isBackfillHeldForNothing { syncBackfillPause() }
            updateFrameUpdates()
        case .active(let remaining, let widthChanged, let jumped) where remaining > 1:
            activity = .active(quietFramesRemaining: remaining - 1, widthChanged: widthChanged, jumped: jumped)
        case .active:
            endActivity()
        }
    }

    private func endActivity() {
        let waited = activity.drawsOnlyVisible
        activity = .idle
        resumeOffscreenWork(waited: waited)
    }

    /// `waited` if nothing beyond the view was laid out or drawn so far.
    private func resumeOffscreenWork(waited: Bool) {
        syncBackfillPause()
        updateFrameUpdates()
        guard waited else { return }
        scheduleWork()
        requestPlacement()
    }

    /// Runs the offscreen work a live resize held back, at the final width. Hosts call this when
    /// ``DisplayViewportHost/inLiveResize`` turns false.
    public func liveResizeDidEnd() {
        guard !isLiveResizing else { return }
        let waited = liveResizeChangedWidth || activity.drawsOnlyVisible
        liveResizeChangedWidth = false
        activity =
            isLiveScrolling
            ? .active(quietFramesRemaining: Self.quietFramesToResume, widthChanged: false, jumped: activity.jumped)
            : .idle
        resumeOffscreenWork(waited: waited)
    }

    /// Runs the offscreen work a live scroll held back. Hosts without frame ticks call this when
    /// ``DisplayViewportHost/isLiveScrolling`` turns false.
    public func liveScrollDidEnd() {
        guard !isLiveScrolling else { return }
        settleLiveScrollCredit()
        if isLiveWidthResizing || activity.widthChanged { resumeOffscreenWork(waited: false) } else { endActivity() }
    }

    /// Follows the end again if the gesture that just stopped passed where it would be without what streamed in.
    private func settleLiveScrollCredit() {
        let credit = liveScrollCredit
        guard credit != .init() else { return }
        resetLiveScrollCredit()
        guard follow != .off, !isFollowing, !isAwaitingInitialAlignment,
            !hasNonEmptySelection, !items.isEmpty, let viewport = host?.viewport,
            credit.shouldReattach(top: viewportTop, endTop: endTop(viewport))
        else { return }
        onReaderScroll?(.reachedEnd)
        if credit.growth > 0 { jumpToEnd() } else { follow.note(.reachedEnd) }
    }

    func scrollableRegionDidScroll(itemID: String, scrollX: CGFloat) {
        // A removed item's region stays mounted, and can still be decelerating, until the next placement.
        guard itemIndex.index(for: itemID) != nil else { return }
        scrollableRegionOffsets[itemID] = scrollX
        noteActivity()
    }

    /// Any selection, a caret included: the pause is resynced only when a selection comes or goes.
    var shouldPauseBackfill: Bool {
        selection != nil || isLiveWidthResizing || isLiveScrolling || activity != .idle
    }

    /// A gesture can end without telling the controller: a touch that never drags sets
    /// `UIScrollView.isTracking` but never reaches `scrollViewDidEndDragging`
    /// (https://developer.apple.com/documentation/uikit/uiscrollview/istracking). So frames keep
    /// coming while a gesture holds the pause, and after it until ``advanceActivityQuiescence()``
    /// lifts the pause.
    var isBackfillHeldForNothing: Bool {
        configuration.laysOutItems && queue.isBackfillPaused && !shouldPauseBackfill
    }

    func setBackfillPaused(_ paused: Bool) {
        queue.setBackfillPaused(paused)
        updateFrameUpdatesIfNeeded()
    }

    func syncBackfillPause() {
        guard configuration.laysOutItems, !isAwaitingInitialAlignment else { return }
        let paused = shouldPauseBackfill
        setBackfillPaused(paused)
        guard !paused else { return }
        // Callers are often mid-mutation (a selection edit landing inside a splice, or an
        // `updating` batch), so held results are applied on the next frame, not under them.
        let hasPendingCompletion =
            !deferredBackfillResults.isEmpty
            || (backfill == .running
                && layoutInbox.state.withLock { $0.finishedBackfillGeneration == backfillGeneration })
        if hasPendingCompletion { scheduleInboxDrain() }
        switch backfill {
        case .needsRebuild:
            scheduleBackfill()
        case .running:
            queue.enqueueResumeBackfill()
        case .idle:
            break
        }
    }

    static let urgentScreensAhead: CGFloat = 2
    static let urgentScreensBehind: CGFloat = 0.5

    func scheduleWork() {
        guard configuration.laysOutItems, itemWidth > 0,
            let viewport = host?.viewport ?? lastViewport
        else { return }
        let screen = max(1, viewport.visibleHeight)
        let top = isAwaitingInitialAlignment ? initialTargetTop(viewport).top : viewportTop
        let downward =
            abs(top - lastScheduledTop) > Self.scrollDirectionThreshold
            ? top > lastScheduledTop : isScrollingDown
        (lastScheduledTop, lastScheduledHeight) = (top, viewport.visibleHeight)
        let (above, below) =
            downward
            ? (Self.urgentScreensBehind, Self.urgentScreensAhead) : (Self.urgentScreensAhead, Self.urgentScreensBehind)
        let minY = max(0, top - above * screen)
        let maxY = top + screen + below * screen
        let workRect = CGRect(
            x: 0, y: minY, width: max(1, viewport.size.width), height: max(1, maxY - minY))
        // The frame itself lays out the rows in view, so there is nothing to do for one that wants no others.
        let indices = drawsOnlyVisible ? [] : layout.indices(overlapping: workRect)
        let urgentJobs = indices.compactMap {
            job(for: $0, priority: viewportDistance(ofItemAt: $0, top: top, screen: screen))
        }
        urgentGeneration &+= 1
        queue.enqueueUrgent(urgentJobs, generation: urgentGeneration)
        if urgentJobs.isEmpty { checkWarm() }
    }

    func scheduleBackfill() {
        guard configuration.laysOutItems, !isAwaitingInitialAlignment else { return }
        if updateDepth > 0 {
            deferredUpdates.insert(.backfill)
            return
        }
        guard itemWidth > 0, let viewport = host?.viewport ?? lastViewport else {
            backfill = .needsRebuild
            return
        }
        if isResizing {
            backfill = .needsRebuild
            setBackfillPaused(true)
            backfillGeneration &+= 1
            queue.enqueueBackfill([], generation: backfillGeneration)
            return
        }
        let (screen, top) = (max(1, viewport.visibleHeight), viewportTop)
        let rect = keptRect(from: top, screen: screen, width: viewport.size.width)
        let jobs = layout.indices(overlapping: rect).compactMap {
            job(for: $0, priority: viewportDistance(ofItemAt: $0, top: top, screen: screen))
        }
        backfill = jobs.isEmpty ? .idle : .running
        setBackfillPaused(shouldPauseBackfill)
        backfillGeneration &+= 1
        queue.enqueueBackfill(jobs, generation: backfillGeneration)
    }

    private func job(for index: Int, priority: Int) -> LayoutQueue.Job? {
        let item = items[index]
        guard !lateItems.contains(item.id) else { return nil }
        if let exp = item as? any ExpandableDisplayItem {
            let constraint = layout.constraint(forViewportWidth: viewportWidth)
            return .init(
                id: "expand|\(exp.id)",
                work: .expandAndPrepare(
                    source: exp, sourceVersion: itemVersions[index], constraint: constraint,
                    context: context), priority: priority)
        }
        guard preparedCache[item.id]?.key != currentKey(forItemAt: index) else { return nil }
        return .init(
            id: "prepare|\(item.id)", work: .prepare(prepareRequest(forItemAt: index)),
            priority: priority)
    }

    func scheduleInboxDrain() {
        if host?.deliversFrameTicks == true {
            guard !hasPendingInboxDrain else { return }
            hasPendingInboxDrain = true
            updateFrameUpdates()
        } else {
            Task { @MainActor [weak self] in self?.drainInbox() }
        }
    }

    // Skips `updating(_:)` when all results are held back so paused frames don't trigger placement.
    func drainInbox() {
        let (results, hasMore, finishedBackfillGeneration) = takeResults()
        guard !results.isEmpty else {
            if let finishedBackfillGeneration {
                completeBackfillIfNeeded(
                    hasMore: hasMore, finishedBackfillGeneration: finishedBackfillGeneration)
            }
            return
        }
        updating {
            apply(
                results, hasMore: hasMore,
                finishedBackfillGeneration: finishedBackfillGeneration)
        }
    }

    private struct ExpandedBatchItem: Sendable {
        let source: any ExpandableDisplayItem
        let sourceVersion: Int
        let items: [any DisplayItem]
        let prepared: [any DisplayPreparedItem]?
    }

    private func takeResults() -> (
        results: [LayoutInbox.Item], hasMore: Bool, finishedBackfillGeneration: Int?
    ) {
        hasPendingInboxDrain = false
        let maxExpandedItems = isAwaitingInitialAlignment ? Int.max : Self.maxExpandedItemsPerFrame
        let deferBackfill = shouldPauseBackfill
        let resumed = deferBackfill ? [] : deferredBackfillResults.map { ($0, true) }
        if !deferBackfill { deferredBackfillResults = [] }
        var newlyDeferred: [LayoutQueue.Result] = []

        let (results, hasMore, finishedGen) = layoutInbox.state.withLock {
            s -> ([LayoutInbox.Item], Bool, Int?) in
            s.items.insert(contentsOf: resumed, at: 0)
            if deferBackfill {
                newlyDeferred = s.items.filter(\.isBackfill).map(\.result)
                s.items.removeAll(where: \.isBackfill)
            }
            var expandedItems = 0
            var split = 0
            for item in s.items {
                if case .expanded(let expansion) = item.result {
                    let count = max(1, expansion.items.count)
                    if expandedItems > 0, expandedItems + count > maxExpandedItems { break }
                    expandedItems += count
                }
                split += 1
            }
            let batch = Array(s.items[..<split])
            s.items.removeFirst(split)
            s.isDrainScheduled = !s.items.isEmpty
            let finished: Int? =
                if !deferBackfill && !s.isDrainScheduled {
                    s.finishedBackfillGeneration.take()
                } else {
                    nil
                }
            return (batch, s.isDrainScheduled, finished)
        }
        deferredBackfillResults.append(contentsOf: newlyDeferred)
        // For a gesture the host didn't report, pausing stops jobs whose results would wait too,
        // and keeps frames coming to resume when it ends.
        if deferBackfill { setBackfillPaused(true) }
        if hasMore {
            if !isAwaitingInitialAlignment, host?.deliversFrameTicks == true {
                hasPendingInboxDrain = true
            } else {
                Task { @MainActor [weak self] in self?.drainInbox() }
            }
        }
        updateFrameUpdatesIfNeeded()
        return (results, hasMore, finishedGen)
    }

    private func apply(
        _ results: [LayoutInbox.Item], hasMore: Bool, finishedBackfillGeneration: Int?
    ) {
        var newlyExpanded: [ExpandedBatchItem] = []
        var sizeUpdates: [(index: Int, size: CGSize)] = []
        var unseen: Set<Int> = []
        sizeUpdates.reserveCapacity(results.count)
        var heightDeltaSum: CGFloat = 0
        var netHeightDelta: CGFloat = 0
        var discarded: [any DisplayPreparedItem] = []
        let expectedConstraint = layout.constraint(forViewportWidth: viewportWidth)
        for (result, _) in results {
            switch result {
            case .expanded(let expansion):
                guard currentIndex(of: expansion.source, version: expansion.sourceVersion) != nil else {
                    discarded.append(contentsOf: expansion.prepared)
                    continue
                }
                let fits =
                    expansion.constraint == expectedConstraint
                    && expansion.themeVersion == appearance.themeVersion
                if !fits { discarded.append(contentsOf: expansion.prepared) }
                newlyExpanded.append(
                    .init(
                        source: expansion.source, sourceVersion: expansion.sourceVersion,
                        items: expansion.items, prepared: fits ? expansion.prepared : nil))
            case .prepared(let entry):
                guard let i = itemIndex.index(for: entry.itemID), entry.key == currentKey(forItemAt: i)
                else {
                    discarded.append(entry.content)
                    continue
                }
                sizeUpdates.append((i, entry.size))
                let delta = entry.size.height - layout.size(at: i).height
                heightDeltaSum += abs(delta)
                netHeightDelta += delta
                let old = preparedCache.insert(entry)
                if isUnseen(old, before: entry) { unseen.insert(i) }
                measuredItemSizes[entry.itemID] = entry.size
                if let old { discarded.append(old.content) }
            }
        }
        setSizes(sizeUpdates, unseen: unseen)
        if !newlyExpanded.isEmpty {
            applyExpandedItems(newlyExpanded, shouldSchedule: isAwaitingInitialAlignment)
        }
        releaseOffMain(consume discarded)
        trimPreparedItems()
        if isAwaitingInitialAlignment, newlyExpanded.isEmpty,
            let viewport = host?.viewport ?? lastViewport,
            heightDeltaSum >= Self.rescheduleDistanceScreens * viewport.visibleHeight
        {
            scheduleWork()
        }
        // Shrinking or expanding items can pull additional unprepared items into `keptBand`.
        if !isAwaitingInitialAlignment, !newlyExpanded.isEmpty || netHeightDelta < 0 {
            let wasIdle = backfill == .idle
            backfill = .needsRebuild
            if wasIdle, !shouldPauseBackfill { scheduleBackfill() }
        }
        completeBackfillIfNeeded(
            hasMore: hasMore, finishedBackfillGeneration: finishedBackfillGeneration)
        checkWarm()
    }

    private func completeBackfillIfNeeded(hasMore: Bool, finishedBackfillGeneration: Int?) {
        guard !hasMore, deferredBackfillResults.isEmpty, !shouldPauseBackfill,
            finishedBackfillGeneration == backfillGeneration
        else { return }
        switch backfill {
        case .needsRebuild:
            scheduleBackfill()
        case .running:
            backfill = .idle
        case .idle:
            break
        }
    }

    // Where an expandable still shows the content a finished expansion was built from. Versions
    // are never reused, so an equal version is that content.
    private func currentIndex(of source: any ExpandableDisplayItem, version: Int) -> Int? {
        guard let i = itemIndex.index(for: source.id), itemVersions[i] == version else { return nil }
        return i
    }

    private func applyExpandedItems(_ expanded: [ExpandedBatchItem], shouldSchedule: Bool) {
        // Scrolling can ask for an expansion again while its first result waits, and a callback can change
        // the list, or the theme and width its items were prepared for.
        let (width, themeVersion) = (itemWidth, appearance.themeVersion)
        var told: Set<String> = []
        for item in expanded
        where currentIndex(of: item.source, version: item.sourceVersion) != nil && told.insert(item.source.id).inserted {
            onExpanded?(item.source, item.items)
        }
        let fits = width == itemWidth && themeVersion == appearance.themeVersion
        var byIndex: [Int: ExpandedBatchItem] = [:]
        for item in expanded {
            guard let i = currentIndex(of: item.source, version: item.sourceVersion) else {
                continue
            }
            byIndex[i] = item
        }
        var runs: [Range<Int>] = []
        for i in byIndex.keys.sorted() {
            if let last = runs.last, last.upperBound == i {
                runs[runs.count - 1] = last.lowerBound..<(i + 1)
            } else {
                runs.append(i..<(i + 1))
            }
        }

        updating {
            for run in runs.reversed() {
                var replacement: [any DisplayItem] = []
                var sizes: [String: CGSize] = [:]
                var prepared: [String: any DisplayPreparedItem] = [:]
                for i in run {
                    guard let batch = byIndex[i] else { continue }
                    replacement.append(contentsOf: batch.items)
                    guard fits, let contents = batch.prepared else { continue }
                    for (child, content) in zip(batch.items, contents) {
                        sizes[child.id] = content.size
                        measuredItemSizes[child.id] = content.size
                        prepared[child.id] = content
                    }
                }
                let isGrowth = run.allSatisfy(isNewSinceCredit(at:))
                splice(run, with: replacement, sizes: sizes, prepared: prepared, isGrowth: isGrowth)
            }
        }
        if shouldSchedule, !runs.isEmpty { scheduleWork() }
    }

    func isInitialScreenReady(_ viewport: DisplayViewport) -> Bool {
        guard configuration.laysOutItems else { return true }
        guard itemWidth > 0 else { return false }
        if let start = reveal?.clockStart, start.duration(to: .now) >= revealTimeout { return true }
        if isInitialAlignmentBlocked?(reveal?.pendingRestore) == true { return false }
        return isPrepared(top: initialTargetTop(viewport).top, viewport)
    }

    private func isPrepared(top: CGFloat, _ viewport: DisplayViewport) -> Bool {
        let minY = max(0, top - viewport.topInset)
        let rect = CGRect(
            x: 0, y: minY, width: max(1, viewport.size.width),
            height: max(1, top + viewport.visibleHeight - minY))
        return isPrepared(layout.indices(overlapping: rect))
    }

    private func isPrepared(_ indices: [Int]) -> Bool {
        indices.allSatisfy {
            !(items[$0] is any ExpandableDisplayItem)
                && preparedCache[items[$0].id]?.key == currentKey(forItemAt: $0)
        }
    }

    func displayDidShow() {
        onDidShow?()
        loadPagesIfNeeded(viewportMoved: true)
        if isResizing {
            backfill = .needsRebuild
            setBackfillPaused(true)
            updateFrameUpdates()
        } else {
            scheduleBackfill()
        }
        checkWarm()
    }

    func checkWarm() {
        guard onVisibleItemsReady != nil, configuration.laysOutItems, !items.isEmpty,
            !isAwaitingInitialAlignment,
            let viewport = host?.viewport ?? lastViewport, isPrepared(top: viewportTop, viewport)
        else { return }
        onVisibleItemsReady?()
    }
}
