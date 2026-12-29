public import CoreGraphics
import Foundation

/// Changes to the items and their sizes.
extension DisplayController {
    /// Position of the item with `id` in ``items``, or `nil` if there is none.
    ///
    /// When IDs repeat, returns the first occurrence.
    public func index(forItemID id: String) -> Int? { itemIndex.index(for: id) }

    /// Replaces the full item list while preserving cached prepared items and scroll anchoring for
    /// items whose ID and content did not change.
    ///
    /// Its cost grows with the whole list. To stream into a row use ``updateItems(_:sizes:prepared:)``, and to add or
    /// remove rows ``replaceItems(_:with:sizes:prepared:)``.
    ///
    /// Pass `measuredSizes` when you already know exact item sizes for the current constraint.
    /// Removed items have their cached prepared entries released off the main thread.
    public func setItems(_ newItems: [any DisplayItem], measuredSizes: [String: CGSize] = [:]) {
        updating {
            let ids = newItems.map(\.id)
            let oldIndices = itemIndex.indices(of: ids)
            var matchedPrefix = 0
            var hasChangedContent = false
            let versions = newItems.indices.map { n in
                guard let i = oldIndices[n] else { return nextContentVersion() }
                if i == matchedPrefix { matchedPrefix += 1 }
                if items[i].isContentEqual(to: newItems[n]) { return itemVersions[i] }
                hasChangedContent = true
                forgetSizes(of: items[i])
                return nextContentVersion()
            }
            if oldIndices.allSatisfy({ $0 == nil }) {
                olderPages.reset()
                newerPages.reset()
            }
            beginSelectionEdit { _ in
                let (oldCount, newCount) = (items.count, newItems.count)
                var prefix = 0
                while prefix < min(oldCount, newCount), oldIndices[prefix] == prefix,
                    versions[prefix] == itemVersions[prefix]
                {
                    prefix += 1
                }
                var suffix = 0
                while suffix < min(oldCount, newCount) - prefix,
                    oldIndices[newCount - 1 - suffix] == oldCount - 1 - suffix,
                    versions[newCount - 1 - suffix] == itemVersions[oldCount - 1 - suffix]
                {
                    suffix += 1
                }
                return PendingSplice(
                    range: prefix..<(oldCount - suffix),
                    items: Array(newItems[prefix..<(newCount - suffix)]))
            }
            var dropped: [PreparedEntry] = []
            if matchedPrefix < items.count, !preparedCache.isEmpty || !measuredItemSizes.isEmpty {
                if ids.isEmpty {
                    let cleared = preparedCache.takeAll()
                    releaseOffMain(consume cleared)
                    clearMeasuredItemSizes()
                    resetLiveScrollCredit()
                } else {
                    let newIDs = Set(ids)
                    dropped = preparedCache.removeAll(notIn: newIDs)
                    // Evicted items keep a measured size without a prepared entry.
                    for id in measuredItemSizes.keys where !newIDs.contains(id) {
                        measuredItemSizes.removeValue(forKey: id)
                    }
                }
            }
            var oldItems: [any DisplayItem] = []
            changeGeometry {
                let constraint = layout.constraint(forViewportWidth: effectiveViewportWidth)
                let remembered = rememberedSizes(matching: itemWidth)
                let ctx = context
                // A local: reading the class property per element costs an access check each time.
                let oldLayout = layout
                var known = 0
                let sizes = ids.indices.map { n in
                    if let size = measuredSizes[ids[n]], size.height.isFinite {
                        known += 1
                        return size
                    }
                    if let old = oldIndices[n] { return oldLayout.size(at: old) }
                    let item = newItems[n]
                    return measuredItemSizes[item.id] ?? remembered?.size(for: item)
                        ?? item.estimatedSize(for: constraint, context: ctx)
                }
                oldItems = items
                items = newItems
                itemVersions = versions
                let hasCustomGroups = zip(newItems, ids).contains { $0.groupID != $1 }
                itemIndex.replaceAll(ids: ids, groups: hasCustomGroups ? newItems.map(\.groupID) : nil)
                // Sharing the app's dictionary is free, but copying it takes milliseconds for a long list.
                if known == measuredSizes.count, !itemIndex.hasDuplicateIDs,
                    measuredItemSizes.isEmpty || known == ids.count
                {
                    measuredItemSizes = measuredSizes
                } else {
                    for (id, size) in measuredSizes where size.height.isFinite && itemIndex.index(for: id) != nil {
                        measuredItemSizes[id] = size
                    }
                }
                selectableSpans.forget(after: 0)
                layout.replaceSizes(in: 0..<layout.count, with: sizes)
            }
            finishSelectionEdit()
            let oldCount = oldItems.count
            if matchedPrefix < oldCount, !scrollableRegionOffsets.isEmpty {
                scrollableRegionOffsets = scrollableRegionOffsets.filter {
                    itemIndex.index(for: $0.key) != nil
                }
            }
            releaseOffMain(consume dropped, consume oldItems)
            if selection != nil, orderedSelection() == nil { setSelection(nil) }
            if configuration.laysOutItems, !isAwaitingInitialAlignment,
                hasChangedContent || matchedPrefix < oldCount || newItems.count != oldCount
            {
                backfill = .needsRebuild
                syncBackfillPause()
            }
            requestWork()
        }
    }

    /// Updates item sizes in ``layout`` while keeping the viewport anchored to the current reading place.
    ///
    /// Unknown IDs and non-finite heights are ignored.
    public func setSizes(_ sizes: [String: CGSize]) {
        setSizes(indexed(sizes))
    }

    /// `unseen` are the items whose sizes so far the reader never saw.
    func setSizes(_ updates: [(index: Int, size: CGSize)], unseen: Set<Int> = []) {
        updating {
            let guessed = isLiveScrolling ? unseen.filter { !isNewSinceCredit(at: $0) } : []
            guard !guessed.isEmpty else { return setSizes(updates, unseen: unseen, isGrowth: true) }
            setSizes(updates.filter { guessed.contains($0.index) }, unseen: unseen, isGrowth: false)
            setSizes(updates.filter { !guessed.contains($0.index) }, unseen: unseen, isGrowth: true)
        }
    }

    private func setSizes(_ updates: [(index: Int, size: CGSize)], unseen: Set<Int>, isGrowth: Bool) {
        guard !updates.isEmpty else { return }
        let skipPlacement = areUpdatesBelowKeptBand(updates)
        changeGeometry(preservesIDs: true, unseen: unseen, isGrowth: isGrowth, skipsPlacement: skipPlacement) {
            layout.setSizes(updates)
        }
    }

    func resetLiveScrollCredit() {
        liveScrollCredit = .init()
        creditedVersion = lastContentVersion
    }

    /// Whether the item came or changed since the credit was last empty. The first real size of any other only
    /// corrects a guess, so the document didn't grow by it.
    func isNewSinceCredit(at index: Int) -> Bool { itemVersions[index] > creditedVersion }

    private func keptBandBottom() -> CGFloat? {
        guard !isAwaitingInitialAlignment, !isFollowingEnd,
            let viewport = host?.viewport,
            layout is ListLayout || layout is WaterfallLayout
        else { return nil }
        return viewportTop + viewport.visibleHeight + Self.keptScreensBelow * viewport.visibleHeight
    }

    private func areUpdatesBelowKeptBand(_ updates: [(index: Int, size: CGSize)]) -> Bool {
        guard let keepBottom = keptBandBottom() else { return false }
        for update in updates where layout.frame(forItemAt: update.index).minY <= keepBottom {
            return false
        }
        return true
    }

    private func areItemUpdatesBelowKeptBand(
        _ updates: [(index: Int, item: any DisplayItem)]
    ) -> Bool {
        guard let keepBottom = keptBandBottom() else { return false }
        for (index, item) in updates
        where items.indices.contains(index) && items[index].id == item.id {
            if layout.frame(forItemAt: index).minY <= keepBottom { return false }
        }
        return true
    }

    // A loop, not `compactMap`: a main-actor closure pays a runtime executor check per call, and
    // this runs on every streaming size update.
    private func indexed(_ sizes: [String: CGSize]) -> [(index: Int, size: CGSize)] {
        var updates: [(index: Int, size: CGSize)] = []
        updates.reserveCapacity(sizes.count)
        for (id, size) in sizes where size.height.isFinite {
            if let index = itemIndex.index(for: id) { updates.append((index, size)) }
        }
        return updates
    }

    /// Splices `replacement` into `range` of ``items`` while anchoring scroll position and keeping
    /// any selection on its text.
    ///
    /// - Parameters:
    ///   - range: Index range in ``items`` to replace (use `items.count..<items.count` to append).
    ///   - replacement: New items to insert.
    ///   - sizes: Optional known sizes keyed by item ID.
    ///   - prepared: Optional prepared items already built for the current width and theme, keyed
    ///     by item ID. The controller stamps their post-splice ``LayoutKey``, caches them, and uses
    ///     them for selection edits without falling back to un-prepared text builders.
    public func replaceItems(
        _ range: Range<Int>, with replacement: [any DisplayItem],
        sizes: [String: CGSize] = [:], prepared: [String: any DisplayPreparedItem] = [:]
    ) {
        updating {
            splice(range, with: replacement, sizes: sizes, prepared: prepared)
            if replacement.contains(where: { prepared[$0.id] == nil }) { backfill = .needsRebuild }
            noteActivity()
            requestWork()
        }
    }

    func splice(
        _ range: Range<Int>, with replacement: [any DisplayItem],
        sizes: [String: CGSize], prepared: [String: any DisplayPreparedItem], isGrowth: Bool = true
    ) {
        beginSelectionEdit { _ in PendingSplice(range: range, items: replacement, prepared: prepared) }
        var old: [String: (item: any DisplayItem, version: Int, size: CGSize)] = [:]
        old.reserveCapacity(range.count)
        for i in range { old[items[i].id] = (items[i], itemVersions[i], layout.size(at: i)) }
        let defaultConstraint = layout.constraint(forViewportWidth: effectiveViewportWidth)
        let hasMatchingRemembered = rememberedSizes(matching: itemWidth) != nil
        var newVersions: [Int] = []
        newVersions.reserveCapacity(replacement.count)
        var newSizes: [CGSize] = []
        newSizes.reserveCapacity(replacement.count)
        var discardedEntries: [PreparedEntry] = []

        for item in replacement {
            let id = item.id
            let previous = old[id]
            let sameContent = previous.map { $0.item.isContentEqual(to: item) } ?? false
            let version: Int
            if let previous, sameContent {
                version = previous.version
            } else {
                if let previous { forgetSizes(of: previous.item) }
                version = nextContentVersion()
            }
            newVersions.append(version)
            let preparedContent = prepared[id]
            if let preparedContent, let replaced = keep(preparedContent, for: id, version: version) {
                discardedEntries.append(replaced)
            }
            let resolved =
                sizes[id] ?? preparedContent?.size ?? (sameContent ? previous?.size : nil)
                ?? measuredItemSizes[id] ?? (hasMatchingRemembered ? rememberedSizes?.size(for: item) : nil)
            newSizes.append(
                resolved ?? item.estimatedSize(for: defaultConstraint, context: context))
        }

        if !old.isEmpty {
            let kept = Set(replacement.lazy.map(\.id))
            for id in old.keys where !kept.contains(id) {
                if let dropped = preparedCache.remove(id) { discardedEntries.append(dropped) }
                measuredItemSizes.removeValue(forKey: id)
                scrollableRegionOffsets.removeValue(forKey: id)
            }
        }
        changeGeometry(replacingRange: range, isGrowth: isGrowth) {
            items.replaceSubrange(range, with: replacement)
            itemVersions.replaceSubrange(range, with: newVersions)
            itemIndex.replace(range, ids: replacement.map(\.id), groups: replacement.map(\.groupID))
            selectableSpans.forget(after: range.lowerBound)
            layout.replaceSizes(in: range, with: newSizes)
        }
        // Nor do what they were replaced with, when that gets its real sizes.
        if !isGrowth { creditedVersion = lastContentVersion }
        finishSelectionEdit()
        releaseOffMain(consume discardedEntries, consume old)
        if !prepared.isEmpty { trimPreparedItems() }
        if selection != nil, orderedSelection() == nil { setSelection(nil) }
    }

    /// Updates existing items in place by index without modifying item IDs or rebuilding the
    /// layout index.
    ///
    /// Entries whose `index` is out of bounds or whose `item.id` does not match `items[index].id`
    /// are ignored. Changed items given neither a finite size nor a prepared item, and changed
    /// placeholders, are scheduled for preparation. When `prepared` holds an item's prepared output
    /// for the current width and theme, the controller stamps its post-update ``LayoutKey``, caches
    /// it, and avoids falling back to un-prepared text builders during selection edits.
    public func updateItems(
        _ updates: [(index: Int, item: any DisplayItem)], sizes: [String: CGSize] = [:],
        prepared: [String: any DisplayPreparedItem] = [:]
    ) {
        updating {
            var resolvedSizes = sizes
            var needsPreparation = false
            var discardedEntries: [PreparedEntry] = []
            var discardedItems: [any DisplayItem] = []

            let skipPlacement =
                areItemUpdatesBelowKeptBand(updates)
                && (sizes.isEmpty || areUpdatesBelowKeptBand(indexed(sizes)))
            changeGeometry(preservesIDs: true, skipsPlacement: skipPlacement) {
                let tracksSelection = selection != nil || dragAnchor != nil
                let batches =
                    tracksSelection
                    ? Self.contiguousUpdateRuns(updates, matching: items)
                    : [updates]
                for batch in batches {
                    if tracksSelection, let first = batch.first, let last = batch.last {
                        let range = first.index..<(last.index + 1)
                        beginSelectionEdit { window in
                            range.upperBound > window.lowerBound
                                && range.lowerBound <= window.upperBound
                                ? PendingSplice(
                                    range: range, items: batch.map(\.item), prepared: prepared)
                                : nil
                        }
                    }
                    var groups: [Int: String] = [:]
                    for (index, item) in batch
                    where items.indices.contains(index) && items[index].id == item.id {
                        let changed = !items[index].isContentEqual(to: item)
                        let preparedContent = prepared[item.id]
                        if changed {
                            itemVersions[index] = nextContentVersion()
                            forgetSizes(of: items[index])
                            // A placeholder still needs expanding whatever its size.
                            let hasSize = sizes[item.id]?.height.isFinite == true
                            if preparedContent == nil, !hasSize || item is any ExpandableDisplayItem {
                                needsPreparation = true
                            }
                            discardedItems.append(items[index])
                        }
                        items[index] = item
                        if let preparedContent {
                            if let replaced = keep(preparedContent, for: item.id, version: itemVersions[index]) {
                                discardedEntries.append(replaced)
                            }
                            resolvedSizes[item.id] = preparedContent.size
                        }
                        groups[index] = itemIndex.groupID(at: index) == item.groupID ? nil : item.groupID
                        if changed { selectableSpans.forget(after: index) }
                    }
                    itemIndex.setGroups(groups)
                    if tracksSelection { finishSelectionEdit() }
                }
                layout.setSizes(indexed(resolvedSizes))
            }
            releaseOffMain(consume discardedEntries, consume discardedItems)
            if !prepared.isEmpty { trimPreparedItems() }
            if needsPreparation {
                backfill = .needsRebuild
                if !skipPlacement { requestWork() }
            }
            noteActivity()
        }
    }

    /// Caches `content`, which the app prepared for the current width and theme, and returns the entry it replaces.
    private func keep(_ content: any DisplayPreparedItem, for id: String, version: Int) -> PreparedEntry? {
        guard viewportWidth > 0 else { return nil }
        let key = LayoutKey(
            contentVersion: version, constraint: layout.constraint(forViewportWidth: viewportWidth),
            themeVersion: appearance.themeVersion)
        measuredItemSizes[id] = content.size
        return preparedCache.insert(PreparedEntry(itemID: id, key: key, content: content))
    }

    private static func contiguousUpdateRuns(
        _ updates: [(index: Int, item: any DisplayItem)], matching items: [any DisplayItem]
    ) -> [[(index: Int, item: any DisplayItem)]] {
        var byIndex: [Int: any DisplayItem] = [:]
        byIndex.reserveCapacity(updates.count)
        for (index, item) in updates
        where items.indices.contains(index) && items[index].id == item.id {
            byIndex[index] = item
        }
        guard byIndex.count > 1 else {
            return byIndex.first.map { [[(index: $0.key, item: $0.value)]] } ?? []
        }
        var runs: [[(index: Int, item: any DisplayItem)]] = []
        for index in byIndex.keys.sorted() {
            guard let item = byIndex[index] else { continue }
            if let last = runs.last?.last, last.index + 1 == index {
                runs[runs.count - 1].append((index, item))
            } else {
                runs.append([(index, item)])
            }
        }
        return runs
    }

    private func nextContentVersion() -> Int {
        lastContentVersion &+= 1
        return lastContentVersion
    }

    func isSelectable(_ item: any DisplayItem) -> Bool {
        (item as? any SelectableDisplayItem)?.isSelectable ?? false
    }

    func isSelectable(at index: Int) -> Bool { isSelectable(items[index]) }

    func selectableSpan(in range: Range<Int>) -> Int {
        selectableSpans.sum(in: range) { selectableSpan(of: items[$0]) }
    }

    /// Its length, and 1 for the break to the next item.
    private func selectableSpan(of item: any DisplayItem) -> Int {
        guard let item = item as? any SelectableDisplayItem, item.isSelectable else { return 0 }
        return 1 + (item.selectableUTF16Length(context: context) ?? 0)
    }
}
