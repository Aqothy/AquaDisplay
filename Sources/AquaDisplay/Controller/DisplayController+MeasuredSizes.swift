import CoreGraphics
import Foundation

/// Sizes the app stored, so that a list opens again as tall as it was.
extension DisplayController {
    func clearMeasuredItemSizes(replacingWith replacement: [String: CGSize] = [:]) {
        let old = measuredItemSizes
        measuredItemSizes = replacement
        if old.count > 256 { releaseOffMain(consume old) }
    }

    /// Seeds previously recorded item and group sizes so offscreen items use exact heights before
    /// background backfill runs.
    ///
    /// Applied while the active ``itemWidth`` and ``DisplayAppearance/themeVersion`` match `sizes`: now,
    /// when the first viewport arrives, when the theme changes, and to items added later. An item already
    /// prepared keeps its size until it is prepared again, and a remembered size stops applying once its
    /// item's content changes.
    public func seedMeasuredSizes(_ sizes: DisplayMeasuredSizes) {
        rememberedSizes = sizes
        applyRememberedSizesIfMatching()
    }

    func forgetSizes(of item: any DisplayItem) {
        measuredItemSizes.removeValue(forKey: item.id)
        rememberedSizes?.itemSizes.removeValue(forKey: item.id)
        rememberedSizes?.groupSizes.removeValue(forKey: item.groupID)
    }

    func applyRememberedSizesIfMatching() {
        guard !items.isEmpty, let remembered = rememberedSizes(matching: itemWidth) else { return }
        let hasPrepared = !preparedCache.isEmpty
        let hasMeasured = !measuredItemSizes.isEmpty
        let hasGroups = !remembered.groupSizes.isEmpty
        var updates: [(index: Int, size: CGSize)] = []
        updates.reserveCapacity(min(items.count, remembered.itemSizes.count + remembered.groupSizes.count))
        for i in items.indices {
            let item = items[i]
            let id = item.id
            if hasPrepared, preparedCache[id] != nil { continue }
            if hasMeasured, measuredItemSizes[id] != nil { continue }
            if let size = remembered.itemSizes[id]
                ?? (hasGroups && item is any ExpandableDisplayItem ? remembered.groupSizes[item.groupID] : nil),
                size.height.isFinite
            {
                updates.append((i, size))
            }
        }
        setSizes(updates)
    }

    func rememberedSizes(matching width: CGFloat) -> DisplayMeasuredSizes? {
        guard let remembered = rememberedSizes, width > 0, remembered.width == width,
            remembered.themeVersion == appearance.themeVersion
        else { return nil }
        return remembered
    }

    /// Captures state on the main actor and returns a `Sendable` closure that builds a
    /// ``DisplayMeasuredSizes`` snapshot off the main thread.
    ///
    /// Use this when persisting large lists during app backgrounding or tab switching so
    /// aggregating group totals does not stall the main thread.
    public func measuredSizesBuilder(
        excludingItemIDs: Set<String> = [], excludingGroupIDs: Set<String> = []
    ) -> @Sendable () -> DisplayMeasuredSizes? {
        let (width, themeVersion, snapshotItems, measured, remembered) = (
            itemWidth, appearance.themeVersion, items, measuredItemSizes, rememberedSizes
        )
        return {
            guard width > 0 else { return nil }
            let base = remembered.flatMap {
                $0.width == width && $0.themeVersion == themeVersion ? $0 : nil
            }
            var itemSizes = base?.itemSizes ?? [:]
            var groupSizes = base?.groupSizes ?? [:]
            for (id, s) in measured where !excludingItemIDs.contains(id) { itemSizes[id] = s }
            for id in excludingItemIDs { itemSizes.removeValue(forKey: id) }
            for g in excludingGroupIDs { groupSizes.removeValue(forKey: g) }
            guard !itemSizes.isEmpty || !groupSizes.isEmpty else { return nil }
            var totals: [String: (sum: CGFloat, complete: Bool)] = [:]
            for item in snapshotItems
            where !excludingGroupIDs.contains(item.groupID) && !(item is any ExpandableDisplayItem) {
                var e = totals[item.groupID] ?? (0, true)
                if let s = itemSizes[item.id] { e.sum += s.height } else { e.complete = false }
                totals[item.groupID] = e
            }
            for (g, e) in totals where e.complete && e.sum > 0 {
                groupSizes[g] = CGSize(width: width, height: e.sum)
            }
            return DisplayMeasuredSizes(
                width: width, themeVersion: themeVersion, itemSizes: itemSizes,
                groupSizes: groupSizes)
        }
    }

    /// Synchronously builds a ``DisplayMeasuredSizes`` snapshot for the current width and theme
    /// version, or returns `nil` if no measured sizes exist yet.
    public func snapshotMeasuredSizes(
        excludingItemIDs: Set<String> = [], excludingGroupIDs: Set<String> = []
    ) -> DisplayMeasuredSizes? {
        measuredSizesBuilder(
            excludingItemIDs: excludingItemIDs, excludingGroupIDs: excludingGroupIDs)()
    }
}
