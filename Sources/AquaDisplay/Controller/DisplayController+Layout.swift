import CoreGraphics
import Foundation
import Synchronization

// Freeing large layouts can take milliseconds, so a detached task drops the last reference.
func releaseOffMain(_ values: some Collection & Sendable) {
    guard !values.isEmpty else { return }
    Task.detached(priority: .utility) { withExtendedLifetime(values) {} }
}

extension DisplayController {
    /// Returns the expected ``LayoutKey`` for the item at `index` under the current width and theme version.
    public func currentKey(forItemAt index: Int) -> LayoutKey {
        LayoutKey(
            contentVersion: itemVersions[index],
            constraint: layout.constraint(forViewportWidth: viewportWidth),
            themeVersion: appearance.themeVersion)
    }

    /// Inserts a pre-built ``PreparedEntry`` (keyed with ``currentKey(forItemAt:)``) into the
    /// controller's cache and records its measured size.
    ///
    /// Use this when the app prepares items itself, for example in a streaming worker. Offscreen
    /// background preparation pauses briefly so these updates get CPU priority, and the initial
    /// reveal happens as soon as the visible items are prepared.
    public func storePreparedItem(_ entry: PreparedEntry) {
        insertPreparedItem(entry)
        measuredItemSizes[entry.itemID] = entry.size
        if isAwaitingInitialAlignment {
            alignInitialIfPossible()
        } else {
            pauseBackfillBriefly()
        }
    }

    func insertPreparedItem(_ entry: PreparedEntry) {
        if let old = preparedItems.updateValue(entry, forKey: entry.itemID) {
            preparedBytes -= old.content.retainedBytes
        }
        preparedBytes += entry.content.retainedBytes
    }

    @discardableResult
    func removePreparedItem(for itemID: String) -> PreparedEntry? {
        let old = preparedItems.removeValue(forKey: itemID)
        preparedBytes -= old?.content.retainedBytes ?? 0
        return old
    }

    private var screenHeight: CGFloat {
        max(1, (host?.viewport ?? lastViewport)?.visibleHeight ?? 800)
    }

    private var queryWidth: CGFloat {
        max(1, viewportWidth > 0 ? viewportWidth : ((host?.viewport ?? lastViewport)?.size.width ?? 1))
    }

    func isNearViewport(itemAt index: Int) -> Bool {
        let screen = screenHeight
        let frame = layout.frame(forItemAt: index)
        return frame.maxY >= viewportTop - 3 * screen && frame.minY <= viewportTop + 4 * screen
    }

    func trimPreparedItems() {
        guard preparedBytes > nextTrimBytes else { return }
        let screen = screenHeight
        let (keepMin, keepMax) = (viewportTop - 3 * screen, viewportTop + 4 * screen)
        let (selAnchor, selFocus) = (selection?.anchor.itemID, selection?.focus.itemID)
        var far: [String] = []
        var mid: [String] = []
        var near: [String] = []
        for id in preparedItems.keys where id != selAnchor && id != selFocus {
            guard let index = itemIndex.index(for: id) else {
                far.append(id)
                continue
            }
            let frame = layout.frame(forItemAt: index)
            let distance = max(keepMin - frame.maxY, frame.minY - keepMax)
            if distance > 9 * screen {
                far.append(id)
            } else if distance > 3 * screen {
                mid.append(id)
            } else if distance > 0 {
                near.append(id)
            }
        }
        let target = (Self.preparedByteBudget * 3) / 4
        var evicted: [PreparedEntry] = []
        for bucket in [far, mid, near] {
            for id in bucket where preparedBytes > target {
                if let old = removePreparedItem(for: id) { evicted.append(old) }
            }
        }
        nextTrimBytes = max(Self.preparedByteBudget, preparedBytes + 8 * 1024 * 1024)
        releaseOffMain(evicted)
    }

    // On detach or a memory warning, keeps only the visible window and the selection's ends: O(log n + k),
    // swapping the old dictionary out whole instead of scanning it.
    func dropFarPreparedItems(from top: CGFloat, screen: CGFloat) {
        guard preparedBytes > 0 else { return }
        var keptIDs = [selection?.anchor.itemID, selection?.focus.itemID].compactMap { $0 }
        let minY = max(0, top - 3 * screen)
        let keepRect = CGRect(
            x: 0, y: minY, width: queryWidth, height: max(1, top + 4 * screen - minY))
        for index in layout.indices(overlapping: keepRect) {
            keptIDs.append(items[index].id)
        }
        let old = preparedItems
        preparedItems = [:]
        preparedBytes = 0
        for id in keptIDs {
            if let entry = old[id] { insertPreparedItem(entry) }
        }
        nextTrimBytes = Self.preparedByteBudget
        releaseOffMain(old)
    }

    func prepareRequest(forItemAt index: Int) -> LayoutQueue.PrepareRequest {
        let item = items[index]
        let key = currentKey(forItemAt: index)
        let prev = preparedItems[item.id].flatMap {
            ($0.key.contentVersion == key.contentVersion && $0.key.themeVersion == key.themeVersion)
                ? $0.content : nil
        }
        return LayoutQueue.PrepareRequest(item: item, key: key, context: context, previous: prev)
    }

    /// Returns the cached ``PreparedEntry`` for `id`, or `nil` if not currently cached.
    public func preparedEntry(forItemID id: String) -> PreparedEntry? {
        preparedItems[id]
    }

    /// Returns the cached ``PreparedEntry`` for the item at `index`, or `nil` if not currently cached.
    func preparedEntry(forItemAt index: Int) -> PreparedEntry? {
        preparedItems[items[index].id]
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
                    source: item.source, sourceVersion: item.version, items: built, entries: nil,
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
                preparedItems[item.id]?.key != currentKey(forItemAt: i)
            else { return nil }
            return prepareRequest(forItemAt: i)
        }
        guard !requests.isEmpty else { return }
        var sizes: [String: CGSize] = [:]
        sizes.reserveCapacity(requests.count)
        for entry in concurrentMap(requests, { $0.prepare() }) {
            storePreparedItem(entry)
            sizes[entry.itemID] = entry.size
        }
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
        let gen = urgentGeneration
        Task { await queue.submit(urgent: jobs, generation: gen, replacingUrgent: false) }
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
            host?.setNeedsItemPlacement()
        } else if visualChanged {
            host?.setNeedsItemPlacement()
        }
    }

    /// Updates the caller-defined theme payload and `themeVersion` on ``appearance``.
    ///
    /// Bump `version` whenever `theme` changes item geometry (such as font sizes or spacing).
    public func setTheme(_ theme: (any Sendable)?, version: Int) {
        setAppearance(appearance.with(theme: theme, themeVersion: version))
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

    func viewportDidMove() {
        notifyEdgeProximityIfNeeded()
        guard configuration.laysOutItems, let viewport = lastViewport else { return }
        pauseBackfillBriefly(rebuildAfter: false)
        let moved = abs(viewportTop - lastScheduledTop)
        if moved > 2 * viewport.visibleHeight { nextTrimBytes = Self.preparedByteBudget }
        if moved > viewport.visibleHeight / 4 { scheduleWork() }
    }

    /// Applies a new viewport width, re-preparing visible items when the item constraint changes.
    func setViewportWidth(_ newViewportWidth: CGFloat) {
        let clamped = max(0, newViewportWidth)
        guard clamped != viewportWidth else { return }
        let oldWidth = viewportWidth
        let wasInitial = itemWidth == 0
        viewportWidth = clamped
        layout.setViewportWidth(clamped)
        guard itemWidth > 0 else { return }
        if wasInitial {
            applyRememberedSizesIfMatching()
            adjusting { host?.setDocumentHeight(layout.totalHeight) }
            scheduleWork()
            return
        }
        guard layout.invalidatesItemSizes(whenViewportWidthChangesFrom: oldWidth, to: clamped)
        else {
            adjusting { host?.setDocumentHeight(layout.totalHeight) }
            host?.setNeedsItemPlacement()
            return
        }
        measuredItemSizes.removeAll()
        pauseBackfillBriefly(rebuildAfter: true)
        isResizing = true
        resizeSettleTask?.cancel()
        resizeSettleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.isResizing = false
            self.host?.setNeedsItemPlacement()
        }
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

    var shouldPauseBackfill: Bool { isBackfillTemporarilyPaused || hasValidSelection }

    func syncBackfillPause() {
        guard configuration.laysOutItems, !isAwaitingInitialAlignment else { return }
        let paused = shouldPauseBackfill
        queue.setBackfillPaused(paused)
        guard !paused else { return }
        if needsBackfillRebuild {
            needsBackfillRebuild = false
            scheduleBackfill()
        } else {
            Task { await queue.resumeBackfillIfNeeded() }
        }
        if !deferredBackfillResults.isEmpty { drainInbox() }
    }

    // Pauses low-priority offscreen backfill for 250 ms so scrolling, resizing, or app-driven
    // updates get full CPU priority. `rebuildAfter` refreshes backfill queues once the pause ends
    // because layout constraints changed.
    func pauseBackfillBriefly(rebuildAfter: Bool = false) {
        guard configuration.laysOutItems, !isAwaitingInitialAlignment else { return }
        isBackfillTemporarilyPaused = true
        if rebuildAfter { needsBackfillRebuild = true }
        syncBackfillPause()
        backfillResumeTask?.cancel()
        backfillResumeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.host != nil else { return }
            self.isBackfillTemporarilyPaused = false
            self.syncBackfillPause()
        }
    }

    /// Submits urgent off-main preparation and expansion jobs for items in and near the viewport,
    /// biased toward the active scroll direction.
    func scheduleWork() {
        guard configuration.laysOutItems, itemWidth > 0,
            let viewport = host?.viewport ?? lastViewport
        else { return }
        let screen = max(1, viewport.visibleHeight)
        let top = isAwaitingInitialAlignment ? initialTargetTop(viewport).top : viewportTop
        let downward = abs(top - lastScheduledTop) > 4 ? top > lastScheduledTop : isScrollingDown
        lastScheduledTop = top
        let minY = max(0, top - (downward ? 0.5 : 2.0) * screen)
        let maxY = top + screen + (downward ? 2.0 : 0.5) * screen
        let workRect = CGRect(
            x: 0, y: minY, width: max(1, viewport.size.width), height: max(1, maxY - minY))
        let urgentJobs = layout.indices(overlapping: workRect).compactMap {
            job(for: $0, priority: viewportDistance(ofItemAt: $0, top: top, screen: screen))
        }
        urgentGeneration &+= 1
        let gen = urgentGeneration
        Task { await queue.submit(urgent: urgentJobs, generation: gen, replacingUrgent: true) }
        if urgentJobs.isEmpty { checkWarm() }
    }

    func scheduleBackfill() {
        guard configuration.laysOutItems, itemWidth > 0, !isAwaitingInitialAlignment,
            let viewport = host?.viewport ?? lastViewport
        else { return }
        let (screen, top) = (max(1, viewport.visibleHeight), viewportTop)
        var jobs: [LayoutQueue.Job] = []
        for i in items.indices {
            let item = items[i]
            guard
                item is any ExpandableDisplayItem
                    || (preparedItems[item.id]?.key != currentKey(forItemAt: i)
                        && measuredItemSizes[item.id] == nil),
                let j = job(
                    for: i, priority: viewportDistance(ofItemAt: i, top: top, screen: screen))
            else { continue }
            jobs.append(j)
        }
        guard !jobs.isEmpty else { return }
        queue.setBackfillPaused(shouldPauseBackfill)
        Task { await queue.setBackfill(jobs) }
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
        guard preparedItems[item.id]?.key != currentKey(forItemAt: index) else { return nil }
        return .init(
            id: "prepare|\(item.id)", work: .prepare(prepareRequest(forItemAt: index)),
            priority: priority)
    }

    func drainInbox() { updating { drainResults() } }

    private struct ExpandedBatchItem {
        let source: any ExpandableDisplayItem
        let sourceVersion: Int
        let items: [any DisplayItem]
        let entries: [PreparedEntry]?
        let isBackfill: Bool
    }

    private func drainResults() {
        let maxExpanded = isAwaitingInitialAlignment ? Int.max : 4
        let deferBackfill = selection != nil
        let resumed = deferBackfill ? [] : deferredBackfillResults.map { ($0, true) }
        if !deferBackfill { deferredBackfillResults = [] }
        var newlyDeferred: [LayoutQueue.Result] = []

        let (results, hasMore) = layoutInbox.state.withLock {
            s -> ([(result: LayoutQueue.Result, isBackfill: Bool)], Bool) in
            s.items.insert(contentsOf: resumed, at: 0)
            if deferBackfill {
                newlyDeferred = s.items.filter(\.isBackfill).map(\.result)
                s.items.removeAll(where: \.isBackfill)
            }
            var expandedCount = 0
            var split = 0
            for item in s.items {
                if case .expanded = item.result {
                    if expandedCount >= maxExpanded { break }
                    expandedCount += 1
                }
                split += 1
            }
            let batch = Array(s.items[..<split])
            s.items.removeFirst(split)
            s.isDrainScheduled = !s.items.isEmpty
            return (batch, s.isDrainScheduled)
        }
        deferredBackfillResults.append(contentsOf: newlyDeferred)
        if hasMore { Task { @MainActor [weak self] in self?.drainInbox() } }
        guard !results.isEmpty else { return }

        var newlyExpanded: [ExpandedBatchItem] = []
        var sizes: [String: CGSize] = [:]
        var heightDeltaSum: CGFloat = 0
        var discarded: [PreparedEntry] = []
        let expectedConstraint = layout.constraint(forViewportWidth: viewportWidth)
        for (result, isBackfill) in results {
            switch result {
            case .expanded(let source, let ver, let built, let entries):
                guard currentIndex(of: source, version: ver) != nil else {
                    discarded.append(contentsOf: entries)
                    continue
                }
                onExpanded?(source, built)
                let match =
                    entries.first.map {
                        $0.key.constraint == expectedConstraint
                            && $0.key.themeVersion == appearance.themeVersion
                    } == true
                if !match { discarded.append(contentsOf: entries) }
                newlyExpanded.append(
                    .init(
                        source: source, sourceVersion: ver, items: built,
                        entries: match ? entries : nil, isBackfill: isBackfill))
            case .prepared(let entry):
                guard let i = itemIndex.index(for: entry.itemID), entry.key == currentKey(forItemAt: i)
                else {
                    discarded.append(entry)
                    continue
                }
                sizes[entry.itemID] = entry.size
                measuredItemSizes[entry.itemID] = entry.size
                heightDeltaSum += abs(entry.size.height - layout.size(at: i).height)
                if isBackfill && preparedBytes >= Self.preparedByteBudget
                    && !isNearViewport(itemAt: i)
                {
                    discarded.append(entry)
                } else {
                    insertPreparedItem(entry)
                }
            }
        }
        setSizes(sizes)
        if !newlyExpanded.isEmpty {
            applyExpandedItems(newlyExpanded, shouldSchedule: isAwaitingInitialAlignment)
        }
        releaseOffMain(discarded)
        trimPreparedItems()
        if isAwaitingInitialAlignment, newlyExpanded.isEmpty,
            let viewport = host?.viewport ?? lastViewport,
            heightDeltaSum >= viewport.visibleHeight / 4
        {
            scheduleWork()
        }
        checkWarm()
    }

    // Where an expandable still shows the content a finished expansion was built from.
    private func currentIndex(of source: any ExpandableDisplayItem, version: Int) -> Int? {
        guard let i = itemIndex.index(for: source.id), itemVersions[i] == version,
            items[i].isContentEqual(to: source)
        else { return nil }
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

        var discarded: [PreparedEntry] = []
        for run in runs.reversed() {
            var replacement: [any DisplayItem] = []
            var sizes: [String: CGSize] = [:]
            var prebuilt: [String: PreparedEntry] = [:]
            var projected = preparedBytes
            for i in run {
                guard let batch = byIndex[i] else { continue }
                replacement.append(contentsOf: batch.items)
                guard let entries = batch.entries else { continue }
                let keep = !batch.isBackfill || isNearViewport(itemAt: i)
                for (child, entry) in zip(batch.items, entries) {
                    sizes[child.id] = entry.size
                    measuredItemSizes[child.id] = entry.size
                    if keep || projected < Self.preparedByteBudget {
                        prebuilt[child.id] = entry
                        projected += entry.content.retainedBytes
                    } else {
                        discarded.append(entry)
                    }
                }
            }
            splice(run, with: replacement, sizes: sizes, prebuilt: prebuilt)
        }
        if shouldSchedule, !runs.isEmpty { scheduleWork() }
        releaseOffMain(discarded)
    }

    func isInitialScreenReady(_ viewport: DisplayViewport) -> Bool {
        guard configuration.laysOutItems else { return true }
        guard itemWidth > 0 else { return false }
        if let start = revealClockStart, start.duration(to: .now) > .seconds(1) { return true }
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
                && preparedItems[items[$0].id]?.key == currentKey(forItemAt: $0)
        }
    }

    func displayDidShow() {
        onDidShow?()
        notifyEdgeProximityIfNeeded()
        scheduleBackfill()
        checkWarm()
    }

    func checkWarm() {
        guard configuration.laysOutItems, !items.isEmpty, !isAwaitingInitialAlignment,
            let viewport = host?.viewport ?? lastViewport, isPrepared(top: viewportTop, viewport)
        else { return }
        onVisibleItemsReady?()
    }
}
