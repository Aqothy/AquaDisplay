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
            // Most changes leave most of a list as it is, so only what is between its unchanged ends is replaced.
            @MainActor func isSame(_ old: Int, _ new: Int) -> Bool {
                let (id, item) = (itemIndex.ids[old], newItems[new])
                return id == item.id && itemIndex.groupID(at: old) == item.groupID && items[old].isContentEqual(to: item)
                    && (measuredSizes[id].map { $0.height == layout.size(at: old).height } ?? true)
            }
            let (count, newCount) = (items.count, newItems.count)
            let shared = min(count, newCount)
            var (prefix, suffix) = (0, 0)
            while prefix < shared, isSame(prefix, prefix) { prefix += 1 }
            while suffix < shared - prefix, isSame(count - 1 - suffix, newCount - 1 - suffix) { suffix += 1 }
            let range = prefix..<(count - suffix)
            let replacement = Array(newItems[prefix..<(newCount - suffix)])
            if newItems.isEmpty {
                releaseOffMain(preparedCache.takeAll())
                clearMeasuredItemSizes()
                resetLiveScrollCredit()
            }
            if !range.isEmpty || !replacement.isEmpty {
                let removed = splice(range, with: replacement, sizes: measuredSizes, prepared: [:], keepsSizes: true)
                if removed == count {
                    olderPages.reset()
                    newerPages.reset()
                }
                if configuration.laysOutItems, !isAwaitingInitialAlignment {
                    backfill = .needsRebuild
                    syncBackfillPause()
                }
            }
            // An app can keep more in an item than what is compared.
            let old = items
            items = newItems
            releaseOffMain(consume old)
            if !measuredSizes.isEmpty { noteMeasuredSizes(measuredSizes) }
            requestWork()
        }
    }

    private func noteMeasuredSizes(_ sizes: [String: CGSize]) {
        // Sharing the app's dictionary is free, but copying it takes milliseconds for a long list.
        if measuredItemSizes.isEmpty || sizes.count == items.count, sizes.allSatisfy({ $1.height.isFinite && itemIndex.index(for: $0) != nil }) {
            measuredItemSizes = sizes
        } else {
            for (id, size) in sizes where size.height.isFinite && itemIndex.index(for: id) != nil { measuredItemSizes[id] = size }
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
        changeGeometry(preservesIDs: true, unseen: unseen, isGrowth: isGrowth) {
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

    private func indexed(_ sizes: [String: CGSize]) -> [(index: Int, size: CGSize)] {
        sizes.compactMap { id, size in
            guard size.height.isFinite, let index = itemIndex.index(for: id) else { return nil }
            return (index, size)
        }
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

    /// With `keepsSizes`, items that change keep theirs until they are measured again. Returns how many are gone.
    @discardableResult func splice(
        _ range: Range<Int>, with replacement: [any DisplayItem],
        sizes: [String: CGSize], prepared: [String: any DisplayPreparedItem], keepsSizes: Bool = false, isGrowth: Bool = true
    ) -> Int {
        beginSelectionEdit { _ in PendingSplice(range: range, items: replacement, prepared: prepared) }
        let old = Array(items[range])
        let defaultConstraint = layout.constraint(forViewportWidth: effectiveViewportWidth)
        let hasMatchingRemembered = rememberedSizes(matching: itemWidth) != nil
        var newVersions: [Int] = []
        newVersions.reserveCapacity(replacement.count)
        var newSizes: [CGSize] = []
        newSizes.reserveCapacity(replacement.count)
        var discardedEntries: [PreparedEntry] = []

        for item in replacement {
            let id = item.id
            let previous = itemIndex.index(for: id).flatMap { range.contains($0) ? $0 : nil }
            let sameContent = previous.map { items[$0].isContentEqual(to: item) } ?? false
            let version: Int
            if let previous, sameContent {
                version = itemVersions[previous]
            } else {
                if let previous { forgetSizes(of: items[previous]) }
                version = nextContentVersion()
            }
            newVersions.append(version)
            let preparedContent = prepared[id]
            if let preparedContent, let replaced = keep(preparedContent, for: id, version: version) {
                discardedEntries.append(replaced)
            }
            let resolved =
                sizes[id].flatMap { $0.height.isFinite ? $0 : nil } ?? preparedContent?.size
                ?? (sameContent || keepsSizes ? previous.map { layout.size(at: $0) } : nil)
                ?? measuredItemSizes[id] ?? (hasMatchingRemembered ? rememberedSizes?.size(for: item) : nil)
            newSizes.append(
                resolved ?? item.estimatedSize(for: defaultConstraint, context: context))
        }

        changeGeometry(replacingRange: range, isGrowth: isGrowth) {
            items.replaceSubrange(range, with: replacement)
            itemVersions.replaceSubrange(range, with: newVersions)
            let (ids, groups) = (replacement.map(\.id), replacement.map(\.groupID))
            if range.count == itemIndex.count {
                itemIndex.replaceAll(ids: ids, groups: groups)
            } else {
                itemIndex.replace(range, ids: ids, groups: groups)
            }
            selectableSpans.forget(after: range.lowerBound)
            layout.replaceSizes(in: range, with: newSizes)
        }
        var removed = 0
        for item in old where itemIndex.index(for: item.id) == nil {
            removed += 1
            if let dropped = preparedCache.remove(item.id) { discardedEntries.append(dropped) }
            if !measuredItemSizes.isEmpty { measuredItemSizes.removeValue(forKey: item.id) }
            if !scrollableRegionOffsets.isEmpty { scrollableRegionOffsets.removeValue(forKey: item.id) }
        }
        // Nor do what they were replaced with, when that gets its real sizes.
        if !isGrowth { creditedVersion = lastContentVersion }
        finishSelectionEdit()
        releaseOffMain(consume discardedEntries, consume old)
        if !prepared.isEmpty { trimPreparedItems() }
        if selection != nil, orderedSelection() == nil { setSelection(nil) }
        return removed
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

            changeGeometry(preservesIDs: true) {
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
                requestWork()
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
