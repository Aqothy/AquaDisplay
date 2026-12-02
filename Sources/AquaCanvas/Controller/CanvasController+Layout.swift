import CoreGraphics
import Foundation
import QuartzCore
import Synchronization

extension CanvasController {
    public func currentKey(forItemAt index: Int) -> LayoutKey {
        LayoutKey(contentVersion: itemVersions[index], width: columnWidth, styleVersion: style.version)
    }

    public func storePreparedItem(_ entry: PreparedEntry) {
        preparedItems[entry.itemID] = entry
    }

    public func removePreparedItem(for itemID: String) {
        preparedItems.removeValue(forKey: itemID)
    }

    func prepareRequest(forItemAt index: Int) -> LayoutQueue.PrepareRequest {
        let item = items[index]
        let key = currentKey(forItemAt: index)
        let previous: (any CanvasPreparedItem)?
        if let current = preparedItems[item.id], current.key.contentVersion == key.contentVersion,
            current.key.styleVersion == key.styleVersion
        {
            previous = current.content
        } else {
            previous = nil
        }
        return LayoutQueue.PrepareRequest(item: item, key: key, style: style, previous: previous)
    }

    public func preparedEntry(forItemAt index: Int) -> PreparedEntry? {
        preparedItems[items[index].id]
    }

    public func ensureVisibleItemsReady(in visible: CGRect) {
        guard configuration.laysOutItems, columnWidth > 0, !isAwaitingInitialAlignment,
            let range = layout.indices(overlapping: max(0, visible.minY), visible.maxY), !isPrepared(range)
        else { return }

        var expandables: [(index: Int, source: any ExpandableCanvasItem, version: Int)] = []
        for index in range {
            if let expandable = items[index] as? any ExpandableCanvasItem {
                expandables.append((index, expandable, itemVersions[index]))
            }
        }
        if !expandables.isEmpty {
            let style = self.style
            let expandedItems = concurrentMap(expandables.map(\.source)) { $0.expand(style: style) }
            var expandedBatch: [ExpandedBatchItem] = []
            expandedBatch.reserveCapacity(expandables.count)
            for (offset, item) in expandables.enumerated() {
                let builtItems = expandedItems[offset]
                onExpanded?(item.source, builtItems)
                expandedBatch.append(
                    ExpandedBatchItem(
                        source: item.source, sourceVersion: item.version, items: builtItems, entries: nil))
            }
            applyExpandedItems(expandedBatch, shouldSchedule: false)
        }

        let currentMinY = host.map { $0.viewportTop - ($0.viewport?.topInset ?? 0) } ?? visible.minY
        guard let visibleRange = layout.indices(overlapping: max(0, currentMinY), currentMinY + visible.height) else {
            return
        }
        prepareNow(visibleRange)
    }

    // Lays out the stale items here (spread over cores), for rows that must show this frame.
    private func prepareNow(_ range: ClosedRange<Int>) {
        let requests = range.compactMap { index -> LayoutQueue.PrepareRequest? in
            let item = items[index]
            guard !(item is any ExpandableCanvasItem), preparedItems[item.id]?.key != currentKey(forItemAt: index)
            else { return nil }
            return prepareRequest(forItemAt: index)
        }
        guard !requests.isEmpty else { return }
        var heights: [String: CGFloat] = [:]
        heights.reserveCapacity(requests.count)
        for entry in concurrentMap(requests, Self.prepare) {
            storePreparedItem(entry)
            heights[entry.itemID] = entry.height
            measuredItemHeights[entry.itemID] = entry.height
        }
        setHeights(heights)
    }

    private nonisolated static func prepare(_ request: LayoutQueue.PrepareRequest) -> PreparedEntry {
        PreparedEntry(
            itemID: request.item.id, key: request.key,
            content: request.item.prepare(width: request.key.width, style: request.style, previous: request.previous))
    }

    private func viewportDistance(ofItemAt index: Int, top: CGFloat, screen: CGFloat) -> Int {
        let frame = layout.span(at: index)
        if frame.minY + frame.height < top { return Int(top - (frame.minY + frame.height)) }
        if frame.minY > top + screen { return Int(frame.minY - (top + screen)) }
        return 0
    }

    public func prefetch(_ indices: [Int]) {
        guard configuration.laysOutItems, columnWidth > 0 else { return }
        let top = viewportTop
        let screen = max(1, (host?.viewport ?? lastViewport)?.visibleHeight ?? 800)
        let jobs = indices.compactMap { index -> LayoutQueue.Job? in
            job(for: index, priority: viewportDistance(ofItemAt: index, top: top, screen: screen))
        }
        guard !jobs.isEmpty else { return }
        let generation = urgentGeneration
        Task { await queue.submit(urgent: jobs, generation: generation, replacingUrgent: false) }
    }

    public func setPalette(_ palette: TextPalette) {
        let themeChanged = self.palette?.isDark != palette.isDark
        self.palette = palette
        guard themeChanged else { return }
        host?.setNeedsItemPlacement()
    }

    public func updateStyle() {
        let style = TextStyle.current()
        guard style.version != self.style.version else { return }
        self.style = style
        measuredItemHeights.removeAll()
        guard configuration.laysOutItems else { return }
        scheduleWork()
        scheduleBackfill()
        host?.setNeedsItemPlacement()
    }

    func viewportDidMove() {
        notifyEdgeProximityIfNeeded()
        guard configuration.laysOutItems, let viewport = lastViewport else { return }
        pauseBackfillBriefly(rebuildAfter: false)
        if abs(viewportTop - lastScheduledTop) > viewport.visibleHeight / 4 { scheduleWork() }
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
                    overlapping: max(0, viewportTop - viewport.topInset), viewportTop + viewport.visibleHeight)
            {
                prepareNow(range)
            }
        }
        scheduleWork()
    }

    // Pause backfill while interacting or selecting so off-screen height shifts cannot move
    // document coordinates under an active selection highlight or dismiss UIKit's edit menu.
    var shouldPauseBackfill: Bool {
        isBackfillTemporarilyPaused || hasValidSelection
    }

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
        if !deferredBackfillResults.isEmpty {
            drainInbox()
        }
    }

    public func pauseBackfillBriefly(rebuildAfter: Bool) {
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
        guard configuration.laysOutItems, columnWidth > 0, let viewport = host?.viewport ?? lastViewport else { return }
        let screen = max(1, viewport.visibleHeight)
        let top = isAwaitingInitialAlignment ? initialTargetTop(viewport).top : viewportTop
        let downward: Bool
        if abs(top - lastScheduledTop) > 4 {
            downward = top > lastScheduledTop
        } else {
            downward = isScrollingDown
        }
        lastScheduledTop = top
        let minY = top - (downward ? 0.5 : 2.0) * screen
        let maxY = top + screen + (downward ? 2.0 : 0.5) * screen
        var urgentJobs: [LayoutQueue.Job] = []
        if let range = layout.indices(overlapping: max(0, minY), maxY) {
            for index in range {
                let distance = viewportDistance(ofItemAt: index, top: top, screen: screen)
                if let job = job(for: index, priority: distance) {
                    urgentJobs.append(job)
                }
            }
        }
        urgentGeneration &+= 1
        let generation = urgentGeneration
        Task {
            await queue.submit(urgent: urgentJobs, generation: generation, replacingUrgent: true)
        }
        if urgentJobs.isEmpty { checkWarm() }
    }

    public func scheduleBackfill() {
        guard configuration.laysOutItems, columnWidth > 0, !isAwaitingInitialAlignment,
            let viewport = host?.viewport ?? lastViewport
        else { return }
        let screen = max(1, viewport.visibleHeight)
        let top = viewportTop
        var backfillJobs: [LayoutQueue.Job] = []
        for index in items.indices {
            let item = items[index]
            if item is any ExpandableCanvasItem || preparedItems[item.id]?.key != currentKey(forItemAt: index) {
                let distance = viewportDistance(ofItemAt: index, top: top, screen: screen)
                if let job = job(for: index, priority: distance) {
                    backfillJobs.append(job)
                }
            }
        }
        guard !backfillJobs.isEmpty else { return }
        queue.setBackfillPaused(shouldPauseBackfill)
        Task { await queue.setBackfill(backfillJobs) }
    }

    private func job(for index: Int, priority: Int) -> LayoutQueue.Job? {
        let item = items[index]
        if let expandable = item as? any ExpandableCanvasItem {
            return LayoutQueue.Job(
                id: "expand|\(expandable.id)",
                work: .expandAndPrepare(
                    source: expandable, sourceVersion: itemVersions[index], width: columnWidth, style: style),
                priority: priority)
        }
        guard preparedItems[item.id]?.key != currentKey(forItemAt: index) else { return nil }
        return LayoutQueue.Job(
            id: "prepare|\(item.id)", work: .prepare(prepareRequest(forItemAt: index)), priority: priority)
    }

    // MARK: Results

    func drainInbox() {
        updating { drainResults() }
    }

    private struct ExpandedBatchItem {
        let source: any ExpandableCanvasItem
        let sourceVersion: Int
        let items: [any CanvasItem]
        let entries: [PreparedEntry]?
    }

    private func drainResults() {
        let maxExpandedPerDrain = isAwaitingInitialAlignment ? Int.max : 4
        let deferBackfill = selection != nil
        let resumedBackfill: [(result: LayoutQueue.Result, isBackfill: Bool)]
        if !deferBackfill, !deferredBackfillResults.isEmpty {
            resumedBackfill = deferredBackfillResults.map { ($0, true) }
            deferredBackfillResults.removeAll(keepingCapacity: true)
        } else {
            resumedBackfill = []
        }
        var newlyDeferred: [LayoutQueue.Result] = []
        let (results, hasMore) = layoutInbox.state.withLock { state -> ([LayoutQueue.Result], Bool) in
            if !resumedBackfill.isEmpty {
                state.items.insert(contentsOf: resumedBackfill, at: 0)
            }
            if deferBackfill {
                var urgentItems: [(result: LayoutQueue.Result, isBackfill: Bool)] = []
                urgentItems.reserveCapacity(state.items.count)
                for item in state.items {
                    if item.isBackfill {
                        newlyDeferred.append(item.result)
                    } else {
                        urgentItems.append(item)
                    }
                }
                state.items = urgentItems
            }
            if state.items.count <= maxExpandedPerDrain {
                state.isDrainScheduled = false
                let all = state.items.map(\.result)
                state.items.removeAll(keepingCapacity: true)
                return (all, false)
            }
            var expandedCount = 0
            var splitIndex = 0
            for item in state.items {
                if case .expanded = item.result {
                    if expandedCount >= maxExpandedPerDrain { break }
                    expandedCount += 1
                }
                splitIndex += 1
            }
            if splitIndex >= state.items.count {
                state.isDrainScheduled = false
                let all = state.items.map(\.result)
                state.items.removeAll(keepingCapacity: true)
                return (all, false)
            }
            let batch = state.items[..<splitIndex].map(\.result)
            state.items.removeFirst(splitIndex)
            return (batch, true)
        }
        if !newlyDeferred.isEmpty {
            deferredBackfillResults.append(contentsOf: newlyDeferred)
        }
        if hasMore {
            Task { @MainActor [weak self] in self?.drainInbox() }
        }
        guard !results.isEmpty else { return }
        var newlyExpanded: [ExpandedBatchItem] = []
        var heights: [String: CGFloat] = [:]
        var heightDeltaSum: CGFloat = 0
        for result in results {
            switch result {
            case .expanded(let source, let sourceVersion, let builtItems, let entries):
                guard let index = layout.index(for: source.id), items.indices.contains(index),
                    items[index].id == source.id, itemVersions[index] == sourceVersion,
                    items[index].isContentEqual(to: source)
                else { continue }
                onExpanded?(source, builtItems)
                let matchingEntries =
                    !entries.isEmpty
                    && entries.first.map { $0.key.width == columnWidth && $0.key.styleVersion == style.version } == true
                newlyExpanded.append(
                    ExpandedBatchItem(
                        source: source, sourceVersion: sourceVersion, items: builtItems,
                        entries: matchingEntries ? entries : nil))
            case .prepared(let entry):
                guard let index = layout.index(for: entry.itemID), entry.key == currentKey(forItemAt: index) else {
                    continue
                }
                heights[entry.itemID] = entry.height
                measuredItemHeights[entry.itemID] = entry.height
                heightDeltaSum += abs(entry.height - layout.height(at: index))
                storePreparedItem(entry)
            }
        }
        setHeights(heights)
        if !newlyExpanded.isEmpty {
            applyExpandedItems(newlyExpanded, shouldSchedule: isAwaitingInitialAlignment)
        }
        if isAwaitingInitialAlignment, newlyExpanded.isEmpty, let viewport = host?.viewport ?? lastViewport,
            heightDeltaSum >= viewport.visibleHeight / 4
        {
            scheduleWork()
        }
        checkWarm()
    }

    private func applyExpandedItems(_ expanded: [ExpandedBatchItem], shouldSchedule: Bool = false) {
        var byIndex: [Int: ExpandedBatchItem] = [:]
        for item in expanded {
            guard let index = layout.index(for: item.source.id), items.indices.contains(index),
                items[index].id == item.source.id, itemVersions[index] == item.sourceVersion,
                items[index].isContentEqual(to: item.source)
            else { continue }
            byIndex[index] = item
        }
        guard !byIndex.isEmpty else { return }
        let sortedIndices = byIndex.keys.sorted()
        var runs: [ClosedRange<Int>] = []
        var runStart = sortedIndices[0]
        var runEnd = sortedIndices[0]
        for idx in sortedIndices.dropFirst() {
            if idx == runEnd + 1 {
                runEnd = idx
            } else {
                runs.append(runStart...runEnd)
                runStart = idx
                runEnd = idx
            }
        }
        runs.append(runStart...runEnd)

        for run in runs.reversed() {
            var replacementItems: [any CanvasItem] = []
            var prebuilt: [String: PreparedEntry] = [:]
            for index in run {
                guard let batch = byIndex[index] else { continue }
                replacementItems.append(contentsOf: batch.items)
                guard let entries = batch.entries else { continue }
                prebuilt.reserveCapacity(prebuilt.count + entries.count)
                for (child, entry) in zip(batch.items, entries) { prebuilt[child.id] = entry }
            }
            replaceItems(
                run.lowerBound..<(run.upperBound + 1), with: replacementItems, prebuilt: prebuilt,
                shouldSchedule: shouldSchedule)
        }
    }

    public func isInitialScreenReady(_ viewport: CanvasViewport) -> Bool {
        guard configuration.laysOutItems else { return true }
        guard columnWidth > 0 else { return false }
        if openStarted.duration(to: .now) > .seconds(1) { return true }
        if isInitialAlignmentBlocked?() == true { return false }
        return isPrepared(top: initialTargetTop(viewport).top, viewport)
    }

    // Whether every item on the screen at `top` is laid out for the current width and style.
    private func isPrepared(top: CGFloat, _ viewport: CanvasViewport) -> Bool {
        layout.indices(overlapping: max(0, top - viewport.topInset), top + viewport.visibleHeight).map(isPrepared) ?? true
    }

    private func isPrepared(_ range: ClosedRange<Int>) -> Bool {
        range.allSatisfy { index in
            !(items[index] is any ExpandableCanvasItem) && preparedItems[items[index].id]?.key == currentKey(forItemAt: index)
        }
    }

    func canvasDidShow() {
        onDidShow?()
        notifyEdgeProximityIfNeeded()
        scheduleBackfill()
        checkWarm()
    }

    public func checkWarm() {
        guard configuration.laysOutItems, !items.isEmpty, !isAwaitingInitialAlignment,
            let viewport = host?.viewport ?? lastViewport
        else { return }
        if isPrepared(top: viewportTop, viewport) { onWarm?() }
    }
}
