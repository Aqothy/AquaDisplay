import CoreGraphics
import Foundation
import Synchronization

// Freeing large layouts can take milliseconds, so a detached task drops the last reference.
func releaseOffMain(_ values: some Collection & Sendable) {
    guard !values.isEmpty else { return }
    Task.detached(priority: .utility) { withExtendedLifetime(values) {} }
}

extension DisplayController {
    public func currentKey(forItemAt index: Int) -> LayoutKey {
        LayoutKey(
            contentVersion: itemVersions[index], width: columnWidth,
            themeVersion: appearance.themeVersion)
    }

    public func storePreparedItem(_ entry: PreparedEntry) {
        insertPreparedItem(entry)
        measuredItemHeights[entry.itemID] = entry.height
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

    func isNearViewport(itemAt index: Int) -> Bool {
        let screen = screenHeight
        let (minY, height) = layout.span(at: index)
        return minY + height >= viewportTop - 3 * screen && minY <= viewportTop + 4 * screen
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
            guard let index = layout.index(for: id) else {
                far.append(id)
                continue
            }
            let (minY, height) = layout.span(at: index)
            let distance = max(keepMin - (minY + height), minY - keepMax)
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
        if let range = layout.indices(
            overlapping: max(0, top - 3 * screen), top + 4 * screen)
        {
            keptIDs += items[range].map(\.id)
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

    public func preparedEntry(forItemID id: String) -> PreparedEntry? {
        preparedItems[id]
    }

    public func preparedEntry(forItemAt index: Int) -> PreparedEntry? {
        preparedItems[items[index].id]
    }

    public func ensureVisibleItemsReady(in visible: CGRect) {
        guard configuration.laysOutItems, columnWidth > 0, !isAwaitingInitialAlignment,
            let range = layout.indices(overlapping: max(0, visible.minY), visible.maxY),
            !isPrepared(range)
        else { return }

        let expandables = range.compactMap {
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
        if let visibleRange = layout.indices(
            overlapping: max(0, currentMinY), currentMinY + visible.height)
        {
            prepareNow(visibleRange)
        }
    }

    private func prepareNow(_ range: ClosedRange<Int>) {
        let requests = range.compactMap { i -> LayoutQueue.PrepareRequest? in
            let item = items[i]
            guard !(item is any ExpandableDisplayItem),
                preparedItems[item.id]?.key != currentKey(forItemAt: i)
            else { return nil }
            return prepareRequest(forItemAt: i)
        }
        guard !requests.isEmpty else { return }
        var heights: [String: CGFloat] = [:]
        heights.reserveCapacity(requests.count)
        for entry in concurrentMap(requests, { $0.prepare() }) {
            storePreparedItem(entry)
            heights[entry.itemID] = entry.height
        }
        setHeights(heights)
        trimPreparedItems()
    }

    private func viewportDistance(ofItemAt index: Int, top: CGFloat, screen: CGFloat) -> Int {
        let (minY, height) = layout.span(at: index)
        if minY + height < top { return Int(top - (minY + height)) }
        return minY > top + screen ? Int(minY - (top + screen)) : 0
    }

    func prefetch(_ indices: [Int]) {
        guard configuration.laysOutItems, columnWidth > 0 else { return }
        let (top, screen) = (viewportTop, screenHeight)
        let jobs = indices.compactMap {
            job(for: $0, priority: viewportDistance(ofItemAt: $0, top: top, screen: screen))
        }
        guard !jobs.isEmpty else { return }
        let gen = urgentGeneration
        Task { await queue.submit(urgent: jobs, generation: gen, replacingUrgent: false) }
    }

    public func setAppearance(_ newAppearance: DisplayAppearance) {
        let versionChanged = appearance.themeVersion != newAppearance.themeVersion
        let visualChanged = appearance !== newAppearance
        appearance = newAppearance
        if versionChanged {
            measuredItemHeights.removeAll()
            if configuration.laysOutItems {
                scheduleWork()
                scheduleBackfill()
            }
            host?.setNeedsItemPlacement()
        } else if visualChanged {
            host?.setNeedsItemPlacement()
        }
    }

    public func setTheme(_ theme: (any Sendable)?, version: Int) {
        setAppearance(appearance.with(theme: theme, themeVersion: version))
    }

    public func environmentDidChange() {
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

    func widthDidChange(_ viewportWidth: CGFloat) {
        let width = columnWidth(for: viewportWidth)
        guard width != columnWidth else { return }
        let wasInitial = columnWidth == 0
        columnWidth = width
        if wasInitial {
            applyRememberedSizesIfMatching()
        } else {
            measuredItemHeights.removeAll()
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
                let viewport = host?.viewport ?? lastViewport,
                let range = layout.indices(
                    overlapping: max(0, viewportTop - viewport.topInset),
                    viewportTop + viewport.visibleHeight)
            {
                prepareNow(range)
            }
        }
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

    public func pauseBackfillBriefly(rebuildAfter: Bool = false) {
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

    public func scheduleWork() {
        guard configuration.laysOutItems, columnWidth > 0,
            let viewport = host?.viewport ?? lastViewport
        else { return }
        let screen = max(1, viewport.visibleHeight)
        let top = isAwaitingInitialAlignment ? initialTargetTop(viewport).top : viewportTop
        let downward = abs(top - lastScheduledTop) > 4 ? top > lastScheduledTop : isScrollingDown
        lastScheduledTop = top
        let (minY, maxY) = (
            top - (downward ? 0.5 : 2.0) * screen, top + screen + (downward ? 2.0 : 0.5) * screen
        )
        let urgentJobs =
            layout.indices(overlapping: max(0, minY), maxY)?.compactMap {
                job(for: $0, priority: viewportDistance(ofItemAt: $0, top: top, screen: screen))
            } ?? []
        urgentGeneration &+= 1
        let gen = urgentGeneration
        Task { await queue.submit(urgent: urgentJobs, generation: gen, replacingUrgent: true) }
        if urgentJobs.isEmpty { checkWarm() }
    }

    func scheduleBackfill() {
        guard configuration.laysOutItems, columnWidth > 0, !isAwaitingInitialAlignment,
            let viewport = host?.viewport ?? lastViewport
        else { return }
        let (screen, top) = (max(1, viewport.visibleHeight), viewportTop)
        var jobs: [LayoutQueue.Job] = []
        for i in items.indices {
            let item = items[i]
            guard
                item is any ExpandableDisplayItem
                    || (preparedItems[item.id]?.key != currentKey(forItemAt: i)
                        && measuredItemHeights[item.id] == nil),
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
            return .init(
                id: "expand|\(exp.id)",
                work: .expandAndPrepare(
                    source: exp, sourceVersion: itemVersions[index], width: columnWidth,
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
        var heights: [String: CGFloat] = [:]
        var heightDeltaSum: CGFloat = 0
        var discarded: [PreparedEntry] = []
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
                        $0.key.width == columnWidth && $0.key.themeVersion == appearance.themeVersion
                    } == true
                if !match { discarded.append(contentsOf: entries) }
                newlyExpanded.append(
                    .init(
                        source: source, sourceVersion: ver, items: built,
                        entries: match ? entries : nil, isBackfill: isBackfill))
            case .prepared(let entry):
                guard let i = layout.index(for: entry.itemID), entry.key == currentKey(forItemAt: i)
                else {
                    discarded.append(entry)
                    continue
                }
                heights[entry.itemID] = entry.height
                measuredItemHeights[entry.itemID] = entry.height
                heightDeltaSum += abs(entry.height - layout.height(at: i))
                if isBackfill && preparedBytes >= Self.preparedByteBudget
                    && !isNearViewport(itemAt: i)
                {
                    discarded.append(entry)
                } else {
                    insertPreparedItem(entry)
                }
            }
        }
        setHeights(heights)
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
        guard let i = layout.index(for: source.id), itemVersions[i] == version,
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
            var heights: [String: CGFloat] = [:]
            var prebuilt: [String: PreparedEntry] = [:]
            var projected = preparedBytes
            for i in run {
                guard let batch = byIndex[i] else { continue }
                replacement.append(contentsOf: batch.items)
                guard let entries = batch.entries else { continue }
                let keep = !batch.isBackfill || isNearViewport(itemAt: i)
                for (child, entry) in zip(batch.items, entries) {
                    heights[child.id] = entry.height
                    measuredItemHeights[child.id] = entry.height
                    if keep || projected < Self.preparedByteBudget {
                        prebuilt[child.id] = entry
                        projected += entry.content.retainedBytes
                    } else {
                        discarded.append(entry)
                    }
                }
            }
            replaceItems(
                run, with: replacement, heights: heights, prebuilt: prebuilt,
                shouldSchedule: shouldSchedule)
        }
        releaseOffMain(discarded)
    }

    func isInitialScreenReady(_ viewport: DisplayViewport) -> Bool {
        guard configuration.laysOutItems else { return true }
        guard columnWidth > 0 else { return false }
        if openStarted.duration(to: .now) > .seconds(1) { return true }
        if isInitialAlignmentBlocked?() == true { return false }
        return isPrepared(top: initialTargetTop(viewport).top, viewport)
    }

    private func isPrepared(top: CGFloat, _ viewport: DisplayViewport) -> Bool {
        layout.indices(overlapping: max(0, top - viewport.topInset), top + viewport.visibleHeight)
            .map(isPrepared) ?? true
    }

    private func isPrepared(_ range: ClosedRange<Int>) -> Bool {
        range.allSatisfy {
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
        onWarm?()
    }
}
