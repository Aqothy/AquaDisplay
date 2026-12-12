import CoreGraphics
import Foundation
import Synchronization

/// Frees `values` on a background thread, since freeing large layouts and bitmaps can take
/// milliseconds. The task must drop the last reference, so callers hand theirs over with `consume`:
/// a reference the caller keeps is released after the task's whenever the caller is descheduled
/// meanwhile, as under load, and then frees `values` on the caller's thread.
func releaseOffMain(_ values: consuming some Collection & Sendable) {
    guard !values.isEmpty else { return }
    Task.detached(priority: .utility) { [values = consume values] in withExtendedLifetime(values) {} }
}

func releaseOffMain(
    _ first: consuming some Collection & Sendable,
    _ second: consuming some Collection & Sendable
) {
    guard !first.isEmpty || !second.isEmpty else { return }
    Task.detached(priority: .utility) { [first = consume first, second = consume second] in
        withExtendedLifetime((first, second)) {}
    }
}

func releaseOffMain(_ value: consuming some Sendable) {
    Task.detached(priority: .utility) { [value = consume value] in withExtendedLifetime(value) {} }
}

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
        let index = itemIndex.index(for: entry.itemID)
        let isCurrent = index.map { entry.key == currentKey(forItemAt: $0) } ?? false
        if !isCurrent, let index, preparedCache[entry.itemID]?.key == currentKey(forItemAt: index) {
            return
        }
        if let old = preparedCache.insert(entry) { releaseOffMain(consume old) }
        // A recorded size stops backfill from measuring the item, so it must be in the layout too.
        if isCurrent, let index {
            measuredItemSizes[entry.itemID] = entry.size
            if layout.size(at: index) != entry.size {
                setSizes([entry.itemID: entry.size])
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

    /// Prepared items are kept from this many screens above the viewport top...
    static let keptScreensAbove: CGFloat = 3
    /// ...to this many screens below it, the viewport's own screen included.
    static let keptScreensBelow: CGFloat = 4

    /// The document band, for a viewport top at `top`, whose prepared items are kept.
    private func keptBand(from top: CGFloat, screen: CGFloat) -> ClosedRange<CGFloat> {
        (top - Self.keptScreensAbove * screen)...(top + Self.keptScreensBelow * screen)
    }

    func isNearViewport(itemAt index: Int) -> Bool {
        let band = keptBand(from: viewportTop, screen: screenHeight)
        let frame = layout.frame(forItemAt: index)
        return frame.maxY >= band.lowerBound && frame.minY <= band.upperBound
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
        let band = keptBand(from: top, screen: screen)
        let minY = max(0, band.lowerBound)
        let keepRect = CGRect(x: 0, y: minY, width: queryWidth, height: max(1, band.upperBound - minY))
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

    /// Returns the cached ``PreparedEntry`` for the item at `index`, or `nil` if not currently cached.
    func preparedEntry(forItemAt index: Int) -> PreparedEntry? {
        preparedCache[items[index].id]
    }

    /// Synchronously expands and prepares any unready items overlapping `visible`.
    ///
    /// Called by platform hosts right before placing layers so fast jumps never flash blank frames.
    func ensureVisibleItemsReady(in visible: CGRect) {
        guard configuration.laysOutItems, itemWidth > 0, !isAwaitingInitialAlignment else { return }
        let indices = layout.indices(overlapping: visible)
        guard !indices.isEmpty, !isPrepared(indices) else { return }

        let expandables = indices.compactMap {
            i -> (index: Int, source: any ExpandableDisplayItem, version: Int)? in
            (items[i] as? any ExpandableDisplayItem).map { (i, $0, itemVersions[i]) }
        }
        if !expandables.isEmpty {
            let ctx = context
            let expandedItems = concurrentMap(expandables.map(\.source)) { $0.expand(context: ctx) }
            let batch = zip(expandables, expandedItems).map { item, built -> ExpandedBatchItem in
                onExpanded?(item.source, built)
                return ExpandedBatchItem(
                    source: item.source, sourceVersion: item.version, items: built, prepared: nil,
                    isBackfill: false)
            }
            applyExpandedItems(batch, shouldSchedule: false)
        }
        let currentMinY = host.map { $0.viewportTop - ($0.viewport?.topInset ?? 0) } ?? visible.minY
        let updatedRect = CGRect(
            x: visible.minX, y: currentMinY, width: visible.width, height: visible.height)
        let visibleIndices = layout.indices(overlapping: updatedRect)
        if !visibleIndices.isEmpty {
            prepareNow(visibleIndices)
        }
    }

    private func prepareNow(_ indices: [Int]) {
        let requests = indices.compactMap { i -> LayoutQueue.PrepareRequest? in
            let item = items[i]
            guard !(item is any ExpandableDisplayItem),
                preparedCache[item.id]?.key != currentKey(forItemAt: i)
            else { return nil }
            return prepareRequest(forItemAt: i)
        }
        guard !requests.isEmpty else { return }
        var sizes: [String: CGSize] = [:]
        sizes.reserveCapacity(requests.count)
        var discarded: [PreparedEntry] = []
        for entry in concurrentMap(requests, { $0.prepare() }) {
            if let old = preparedCache.insert(entry) { discarded.append(old) }
            measuredItemSizes[entry.itemID] = entry.size
            sizes[entry.itemID] = entry.size
        }
        releaseOffMain(consume discarded)
        setSizes(sizes)
        trimPreparedItems()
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
        // Adds to the current generation's scheduled work rather than replacing it.
        let gen = urgentGeneration
        Task { await queue.submit(urgent: jobs, generation: gen) }
    }

    /// Updates ``appearance`` and triggers re-layout if ``DisplayAppearance/themeVersion`` changed,
    /// or re-rasterization only if colors changed while `themeVersion` stayed equal.
    public func setAppearance(_ newAppearance: DisplayAppearance) {
        let versionChanged = appearance.themeVersion != newAppearance.themeVersion
        let visualChanged = appearance !== newAppearance
        appearance = newAppearance
        if versionChanged {
            measuredItemSizes.removeAll()
            if configuration.laysOutItems {
                scheduleWork()
                scheduleBackfill()
            }
            requestPlacement()
        } else if visualChanged {
            requestPlacement()
        }
    }

    /// Updates the caller-defined theme payload and `themeVersion` on ``appearance``.
    ///
    /// Bump `version` whenever `theme` changes item geometry (such as font sizes or spacing).
    public func setTheme(_ theme: (any Sendable)?, version: Int) {
        setAppearance(appearance.replacingTheme(theme, version: version))
    }

    /// Handles platform typography environment changes (such as Dynamic Type or Bold Text).
    ///
    /// Calls ``onEnvironmentChange`` if set, or increments ``DisplayAppearance/themeVersion`` to
    /// re-measure items automatically.
    func environmentDidChange() {
        if let onEnvironmentChange {
            onEnvironmentChange()
            return
        }
        setAppearance(appearance.with(themeVersion: appearance.themeVersion + 1))
    }

    /// Screens the viewport moves from where work was last scheduled before far prepared items are
    /// trimmed.
    static let trimDistanceScreens: CGFloat = 2
    /// Screens the viewport moves from where work was last scheduled before it is scheduled again;
    /// also the height change, while the first screen is awaited, that reschedules it.
    static let rescheduleDistanceScreens: CGFloat = 0.25

    func viewportDidMove() {
        notifyEdgeProximityIfNeeded()
        guard configuration.laysOutItems, let viewport = lastViewport else { return }
        noteActivity()
        let moved = abs(viewportTop - lastScheduledTop)
        if moved > Self.trimDistanceScreens * viewport.visibleHeight { preparedCache.markTrimDue() }
        if moved > Self.rescheduleDistanceScreens * viewport.visibleHeight { scheduleWork() }
    }

    /// Applies a new viewport width, re-preparing visible items when the item constraint changes.
    func setViewportWidth(_ newViewportWidth: CGFloat) {
        let clamped = max(0, newViewportWidth)
        guard clamped != viewportWidth else { return }
        let oldWidth = viewportWidth
        let wasInitial = itemWidth == 0
        viewportWidth = clamped
        layout.setViewportWidth(clamped)
        guard itemWidth > 0 else {
            if !measuredItemSizes.isEmpty { measuredItemSizes.removeAll() }
            return
        }
        if wasInitial {
            applyRememberedSizesIfMatching()
            adjusting { host?.setDocumentHeight(layout.totalHeight) }
            scheduleWork()
            return
        }
        guard layout.invalidatesItemSizes(whenViewportWidthChangesFrom: oldWidth, to: clamped)
        else {
            adjusting { host?.setDocumentHeight(layout.totalHeight) }
            requestPlacement()
            return
        }
        measuredItemSizes.removeAll()
        noteActivity(widthChanged: true)
        if configuration.laysOutItems, !isAwaitingInitialAlignment,
            let viewport = host?.viewport ?? lastViewport
        {
            let rect = CGRect(
                x: 0, y: viewportTop - viewport.topInset, width: viewport.size.width,
                height: viewport.visibleHeight + viewport.topInset)
            let indices = layout.indices(overlapping: rect)
            if !indices.isEmpty { prepareNow(indices) }
        }
        adjusting { host?.setDocumentHeight(layout.totalHeight) }
        scheduleWork()
    }

    /// Whether the host is in a live resize, when every width step would leave offscreen work
    /// stale: placement draws only the visible bands and backfill waits for ``liveResizeDidEnd()``.
    var isLiveResizing: Bool { host?.inLiveResize ?? false }
    var isLiveScrolling: Bool { host?.isLiveScrolling ?? false }
    /// Whether the viewport width is actively changing (either an OS live resize or width steps
    /// since the last display frame). Placement draws only visible bands while true.
    var isResizing: Bool { isLiveResizing || activity.widthChanged }

    /// Records viewport motion, width change, nested scroll, or app-driven item updates so
    /// offscreen backfill yields until a display frame completes with no new changes.
    func noteActivity(widthChanged: Bool = false) {
        guard configuration.laysOutItems, !isAwaitingInitialAlignment else { return }
        if widthChanged { backfill = .needsRebuild }
        guard host?.deliversFrameTicks == true else {
            setBackfillPaused(shouldPauseBackfill)
            if backfill == .needsRebuild, !shouldPauseBackfill { scheduleBackfill() }
            return
        }
        let wasIdle = activity == .idle
        activity = .active(
            quietFramesRemaining: Self.quietFramesToResume,
            widthChanged: widthChanged || activity.widthChanged)
        setBackfillPaused(true)
        if wasIdle { updateFrameUpdates() }
    }

    /// Advances display-frame quiescence: resumes offscreen work once no OS gesture is active and
    /// ``DisplayController/quietFramesToResume`` ticks pass with no new changes.
    func advanceActivityQuiescence() {
        guard !isLiveResizing, !isLiveScrolling else { return }
        switch activity {
        case .idle:
            updateFrameUpdates()
            // Resumes work held by a gesture whose end the host didn't report.
            if queue.isBackfillPaused || !deferredBackfillResults.isEmpty, !shouldPauseBackfill {
                syncBackfillPause()
            }
        case .active(let remaining, let widthChanged) where remaining > 1:
            activity = .active(quietFramesRemaining: remaining - 1, widthChanged: widthChanged)
        case .active(_, let widthChanged):
            activity = .idle
            updateFrameUpdates()
            syncBackfillPause()
            if widthChanged { requestPlacement() }
        }
    }

    /// Runs the offscreen work a live resize held back, at the final width. Hosts call this when
    /// ``DisplayViewportHost/inLiveResize`` turns false.
    public func liveResizeDidEnd() {
        guard !isLiveResizing else { return }
        activity =
            isLiveScrolling
            ? .active(quietFramesRemaining: Self.quietFramesToResume, widthChanged: false)
            : .idle
        updateFrameUpdates()
        syncBackfillPause()
        requestPlacement()
    }

    /// Runs the offscreen work a live scroll held back. Hosts without frame ticks call this when
    /// ``DisplayViewportHost/isLiveScrolling`` turns false.
    public func liveScrollDidEnd() {
        guard !isLiveScrolling else { return }
        if !isLiveResizing, !activity.widthChanged { activity = .idle }
        updateFrameUpdates()
        syncBackfillPause()
    }

    func scrollableRegionDidScroll(itemID: String, scrollX: CGFloat) {
        scrollableRegionOffsets[itemID] = scrollX
        noteActivity()
    }

    /// Any selection, a caret included: the pause is resynced only when a selection comes or goes.
    var shouldPauseBackfill: Bool {
        selection != nil || isLiveResizing || isLiveScrolling || activity != .idle
    }

    /// A gesture can end without telling the controller: a touch that never drags sets
    /// `UIScrollView.isTracking` but never reaches `scrollViewDidEndDragging`
    /// (https://developer.apple.com/documentation/uikit/uiscrollview/istracking). So while a
    /// gesture holds the pause, frames keep coming until ``advanceActivityQuiescence()`` sees it
    /// end.
    func setBackfillPaused(_ paused: Bool) {
        queue.setBackfillPaused(paused)
        if paused, isLiveResizing || isLiveScrolling { updateFrameUpdates() }
    }

    func syncBackfillPause() {
        guard configuration.laysOutItems, !isAwaitingInitialAlignment else { return }
        let paused = shouldPauseBackfill
        setBackfillPaused(paused)
        guard !paused else { return }
        // Callers are often mid-mutation (a selection edit landing inside a splice, or an
        // `updating` batch), so held results are applied on the next frame, not under them.
        if !deferredBackfillResults.isEmpty { scheduleInboxDrain() }
        switch backfill {
        case .needsRebuild:
            scheduleBackfill()
        case .running(hasMore: true)
        where queue.isBackfillIdle && !hasPendingInboxDrain && deferredBackfillResults.isEmpty:
            scheduleBackfill()
        case .running:
            Task { await queue.resumeBackfillIfNeeded() }
        case .idle:
            break
        }
    }

    /// Urgent work covers the viewport and this many screens in the scroll direction...
    static let urgentScreensAhead: CGFloat = 2
    /// ...and this many behind it.
    static let urgentScreensBehind: CGFloat = 0.5

    /// Submits urgent off-main preparation and expansion jobs for items in and near the viewport,
    /// biased toward the active scroll direction.
    func scheduleWork() {
        guard configuration.laysOutItems, itemWidth > 0,
            let viewport = host?.viewport ?? lastViewport
        else { return }
        let screen = max(1, viewport.visibleHeight)
        let top = isAwaitingInitialAlignment ? initialTargetTop(viewport).top : viewportTop
        let downward =
            abs(top - lastScheduledTop) > Self.scrollDirectionThreshold
            ? top > lastScheduledTop : isScrollingDown
        lastScheduledTop = top
        let (above, below) =
            downward
            ? (Self.urgentScreensBehind, Self.urgentScreensAhead) : (Self.urgentScreensAhead, Self.urgentScreensBehind)
        let minY = max(0, top - above * screen)
        let maxY = top + screen + below * screen
        let workRect = CGRect(
            x: 0, y: minY, width: max(1, viewport.size.width), height: max(1, maxY - minY))
        let urgentJobs = layout.indices(overlapping: workRect).compactMap {
            job(for: $0, priority: viewportDistance(ofItemAt: $0, top: top, screen: screen))
        }
        urgentGeneration &+= 1
        let gen = urgentGeneration
        Task { await queue.submit(urgent: urgentJobs, generation: gen) }
        if urgentJobs.isEmpty { checkWarm() }
    }

    func scheduleBackfill() {
        guard configuration.laysOutItems, itemWidth > 0, !isAwaitingInitialAlignment,
            let viewport = host?.viewport ?? lastViewport
        else { return }
        if isResizing {
            backfill = .needsRebuild
            setBackfillPaused(true)
            backfillGeneration &+= 1
            let gen = backfillGeneration
            Task { await queue.setBackfill([], generation: gen) }
            return
        }
        let (screen, top) = (max(1, viewport.visibleHeight), viewportTop)
        let constraint = layout.constraint(forViewportWidth: viewportWidth)
        let themeVersion = appearance.themeVersion
        let ctx = context
        let hasExpandables = expandableCount > 0
        let count = items.count
        let center = layout.anchorIndex(atViewportTop: top, height: screen) ?? 0
        let limit = Self.backfillBatchSize
        // Replaces the queued jobs even when there are none, so jobs for an old width or theme stop.
        // Walks outward from the viewport, stopping at `backfillBatchSize` jobs. Each wave restarts
        // at the viewport, so a late one walks past finished items: O(n), about 1.5 ms at 10,000
        // items, and only while the view is still.
        var jobs: [LayoutQueue.Job] = []
        jobs.reserveCapacity(min(count, limit))
        var hitLimit = false
        func consider(_ i: Int) -> Bool {
            let item = items[i]
            if hasExpandables, let exp = item as? any ExpandableDisplayItem {
                jobs.append(
                    LayoutQueue.Job(
                        id: "expand|\(exp.id)",
                        work: .expandAndPrepare(
                            source: exp, sourceVersion: itemVersions[i], constraint: constraint,
                            context: ctx),
                        priority: viewportDistance(ofItemAt: i, top: top, screen: screen)))
                return jobs.count >= limit
            }
            let id = item.id
            guard measuredItemSizes[id] == nil else { return false }
            let version = itemVersions[i]
            let key = LayoutKey(
                contentVersion: version, constraint: constraint, themeVersion: themeVersion)
            let existing = preparedCache[id]
            guard existing?.key != key else { return false }
            jobs.append(
                LayoutQueue.Job(
                    id: "prepare|\(id)",
                    work: .prepare(
                        LayoutQueue.PrepareRequest(
                            item: item, key: key, context: ctx,
                            previous: previousPrepared(from: existing, for: key))),
                    priority: viewportDistance(ofItemAt: i, top: top, screen: screen)))
            return jobs.count >= limit
        }
        if count > 0 {
            if consider(center) {
                hitLimit = true
            } else {
                let maxDistance = max(center, count - 1 - center)
                for distance in 1...max(1, maxDistance) {
                    let below = center + distance
                    if below < count, consider(below) {
                        hitLimit = true
                        break
                    }
                    let above = center - distance
                    if above >= 0, consider(above) {
                        hitLimit = true
                        break
                    }
                }
            }
        }
        backfill = jobs.isEmpty ? .idle : .running(hasMore: hitLimit)
        setBackfillPaused(shouldPauseBackfill)
        if !jobs.isEmpty { queue.markBackfillPending() }
        backfillGeneration &+= 1
        let gen = backfillGeneration
        Task { await queue.setBackfill(jobs, generation: gen) }
    }

    private func job(for index: Int, priority: Int) -> LayoutQueue.Job? {
        let item = items[index]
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

    /// Drains the inbox and held results on the next display frame, or the next main-actor turn
    /// for a host without frame ticks.
    func scheduleInboxDrain() {
        if host?.deliversFrameTicks == true {
            guard !hasPendingInboxDrain else { return }
            hasPendingInboxDrain = true
            updateFrameUpdates()
        } else {
            Task { @MainActor [weak self] in self?.drainInbox() }
        }
    }

    /// Results held back while paused skip ``updating(_:)``, which would make the host place items.
    func drainInbox() {
        let (results, hasMore) = takeResults()
        guard !results.isEmpty else { return }
        updating { apply(results, hasMore: hasMore) }
    }

    private struct ExpandedBatchItem {
        let source: any ExpandableDisplayItem
        let sourceVersion: Int
        let items: [any DisplayItem]
        /// Prepared content parallel to `items`, when it fits the current constraint and theme.
        let prepared: [any DisplayPreparedItem]?
        let isBackfill: Bool
    }

    private func takeResults() -> (results: [LayoutInbox.Item], hasMore: Bool) {
        let hadPendingDrain = hasPendingInboxDrain
        hasPendingInboxDrain = false
        let maxExpandedItems = isAwaitingInitialAlignment ? Int.max : Self.maxExpandedItemsPerFrame
        let deferBackfill = shouldPauseBackfill
        let resumed = deferBackfill ? [] : deferredBackfillResults.map { ($0, true) }
        if !deferBackfill { deferredBackfillResults = [] }
        var newlyDeferred: [LayoutQueue.Result] = []

        let (results, hasMore) = layoutInbox.state.withLock {
            s -> ([LayoutInbox.Item], Bool) in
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
            return (batch, s.isDrainScheduled)
        }
        deferredBackfillResults.append(contentsOf: newlyDeferred)
        // For a gesture the host didn't report, pausing stops jobs whose results would wait too,
        // and keeps frames coming to resume when it ends.
        if !newlyDeferred.isEmpty, isLiveResizing || isLiveScrolling { setBackfillPaused(true) }
        if hasMore {
            if !isAwaitingInitialAlignment, host?.deliversFrameTicks == true {
                hasPendingInboxDrain = true
            } else {
                Task { @MainActor [weak self] in self?.drainInbox() }
            }
        }
        if hasPendingInboxDrain != hadPendingDrain { updateFrameUpdates() }
        return (results, hasMore)
    }

    private func apply(_ results: [LayoutInbox.Item], hasMore: Bool) {
        var newlyExpanded: [ExpandedBatchItem] = []
        var sizes: [String: CGSize] = [:]
        var heightDeltaSum: CGFloat = 0
        var discarded: [any DisplayPreparedItem] = []
        let expectedConstraint = layout.constraint(forViewportWidth: viewportWidth)
        for (result, isBackfill) in results {
            switch result {
            case .expanded(let expansion):
                guard currentIndex(of: expansion.source, version: expansion.sourceVersion) != nil else {
                    discarded.append(contentsOf: expansion.prepared)
                    continue
                }
                onExpanded?(expansion.source, expansion.items)
                let fits =
                    expansion.constraint == expectedConstraint
                    && expansion.themeVersion == appearance.themeVersion
                if !fits { discarded.append(contentsOf: expansion.prepared) }
                newlyExpanded.append(
                    .init(
                        source: expansion.source, sourceVersion: expansion.sourceVersion,
                        items: expansion.items, prepared: fits ? expansion.prepared : nil,
                        isBackfill: isBackfill))
            case .prepared(let entry):
                guard let i = itemIndex.index(for: entry.itemID), entry.key == currentKey(forItemAt: i)
                else {
                    discarded.append(entry.content)
                    continue
                }
                sizes[entry.itemID] = entry.size
                measuredItemSizes[entry.itemID] = entry.size
                heightDeltaSum += abs(entry.size.height - layout.size(at: i).height)
                if isBackfill && preparedCache.isAtBudget && !isNearViewport(itemAt: i) {
                    discarded.append(entry.content)
                } else if let old = preparedCache.insert(entry) {
                    discarded.append(old.content)
                }
            }
        }
        setSizes(sizes)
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
        if !hasMore, deferredBackfillResults.isEmpty, !shouldPauseBackfill, queue.isBackfillIdle {
            switch backfill {
            case .running(hasMore: true):
                scheduleBackfill()
            case .running(hasMore: false):
                backfill = .idle
            case .idle, .needsRebuild:
                break
            }
        }
        checkWarm()
    }

    // Where an expandable still shows the content a finished expansion was built from. Versions
    // are never reused, so an equal version is that content.
    private func currentIndex(of source: any ExpandableDisplayItem, version: Int) -> Int? {
        guard let i = itemIndex.index(for: source.id), itemVersions[i] == version else { return nil }
        return i
    }

    private func applyExpandedItems(_ expanded: [ExpandedBatchItem], shouldSchedule: Bool) {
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

        var discarded: [any DisplayPreparedItem] = []
        for run in runs.reversed() {
            var replacement: [any DisplayItem] = []
            var sizes: [String: CGSize] = [:]
            var prepared: [String: any DisplayPreparedItem] = [:]
            var projected = preparedCache.bytes
            for i in run {
                guard let batch = byIndex[i] else { continue }
                replacement.append(contentsOf: batch.items)
                guard let contents = batch.prepared else { continue }
                let keep = !batch.isBackfill || isNearViewport(itemAt: i)
                for (child, content) in zip(batch.items, contents) {
                    sizes[child.id] = content.size
                    measuredItemSizes[child.id] = content.size
                    if keep || projected < preparedCache.byteBudget {
                        prepared[child.id] = content
                        projected += content.retainedBytes
                    } else {
                        discarded.append(content)
                    }
                }
            }
            splice(run, with: replacement, sizes: sizes, prepared: prepared)
        }
        if shouldSchedule, !runs.isEmpty { scheduleWork() }
        releaseOffMain(consume discarded)
    }

    func isInitialScreenReady(_ viewport: DisplayViewport) -> Bool {
        guard configuration.laysOutItems else { return true }
        guard itemWidth > 0 else { return false }
        if let start = revealClockStart, start.duration(to: .now) >= Self.revealTimeout { return true }
        if isInitialAlignmentBlocked?(pendingRestorePlace) == true { return false }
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
        notifyEdgeProximityIfNeeded()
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
        guard configuration.laysOutItems, !items.isEmpty, !isAwaitingInitialAlignment,
            let viewport = host?.viewport ?? lastViewport, isPrepared(top: viewportTop, viewport)
        else { return }
        onVisibleItemsReady?()
    }
}
