import CoreGraphics
import Foundation

// Fenwick trees over whole-point item heights and selectable UTF-16 spans give O(log n)
// offset/hit/span queries, while a bounded splice shift log avoids O(n) dictionary rehashes.
public struct ListLayout: Sendable {
    public private(set) var ids: [String] = []
    public private(set) var groups: [String] = []
    public private(set) var heights: [CGFloat] = []
    public private(set) var totalHeight: CGFloat = 0

    private struct Edit: Sendable {
        let oldEnd: Int
        let delta: Int
    }

    private struct IndexEntry: Sendable {
        let index: Int
        let epoch: Int
    }

    private static let maxPendingEdits = 64

    private var tree: [CGFloat] = [0]
    private var selectableSpans: [Int] = []
    private var selectableTree: [Int] = [0]
    private var indices: [String: IndexEntry] = [:]
    private var groupStarts: [String: IndexEntry] = [:]
    private var edits: [Edit] = []
    private var hasDuplicateIDs = false
    private var hasNonContiguousGroups = false

    public init() {}

    public var count: Int { ids.count }
    public var isEmpty: Bool { ids.isEmpty }

    var pendingEditCount: Int { edits.count }
    var hasScatteredGroups: Bool { hasNonContiguousGroups }

    public func id(at index: Int) -> String { ids[index] }
    public func height(at index: Int) -> CGFloat { heights[index] }

    public func index(for id: String) -> Int? {
        guard let entry = indices[id] else { return nil }
        return resolve(entry)
    }

    private func groupStart(for group: String) -> Int? {
        guard let entry = groupStarts[group] else { return nil }
        return resolve(entry)
    }

    @inline(__always)
    private func resolve(_ entry: IndexEntry) -> Int {
        var idx = entry.index
        var epoch = entry.epoch
        let count = edits.count
        while epoch < count {
            let edit = edits[epoch]
            if idx >= edit.oldEnd {
                idx += edit.delta
            }
            epoch += 1
        }
        return idx
    }

    public mutating func replace(
        ids: [String],
        groups: [String],
        measured: [String: CGFloat] = [:],
        selectableSpans newSpans: [Int]? = nil,
        estimate: (Int) -> CGFloat
    ) {
        let oldHeights = heights
        var previous: [String: Int] = [:]
        previous.reserveCapacity(self.ids.count)
        for (id, entry) in indices {
            previous[id] = resolve(entry)
        }
        self.ids = ids
        self.groups = groups.count == ids.count ? groups : ids
        heights = []
        heights.reserveCapacity(ids.count)
        for (index, id) in ids.enumerated() {
            if let height = measured[id], height.isFinite {
                heights.append(Self.clamped(height))
            } else if let old = previous[id] {
                heights.append(oldHeights[old])
            } else {
                heights.append(Self.clamped(estimate(index)))
            }
        }
        selectableSpans =
            if let newSpans, newSpans.count == ids.count { newSpans } else { [Int](repeating: 0, count: ids.count) }
        rebuildIndex()
        rebuildTree()
        rebuildSelectableTree()
    }

    public mutating func replaceItems(
        _ range: Range<Int>,
        ids newIDs: [String],
        groups newGroups: [String],
        heights newHeights: [CGFloat],
        selectableSpans newSpans: [Int]? = nil
    ) {
        let start = range.lowerBound
        let oldEnd = range.upperBound
        let delta = newIDs.count - range.count
        let newEnd = start + newIDs.count
        let clampedHeights = newHeights.map(Self.clamped)
        let mustRebuild = hasDuplicateIDs || hasNonContiguousGroups || edits.count >= Self.maxPendingEdits

        if !mustRebuild {
            for index in range {
                indices[ids[index]] = nil
                let group = groups[index]
                if let existing = groupStart(for: group), range.contains(existing) {
                    groupStarts[group] = nil
                }
            }
        }

        ids.replaceSubrange(range, with: newIDs)
        groups.replaceSubrange(range, with: newGroups)
        let resolvedSpans =
            if let newSpans, newSpans.count == newIDs.count { newSpans } else { [Int](repeating: 0, count: newIDs.count) }
        if delta == 0 {
            for offset in 0..<clampedHeights.count {
                setHeight(clampedHeights[offset], at: start + offset)
                setSelectableSpan(resolvedSpans[offset], at: start + offset)
            }
        } else {
            heights.replaceSubrange(range, with: clampedHeights)
            selectableSpans.replaceSubrange(range, with: resolvedSpans)
            updateTreeAfterReplace(start: start)
            updateSelectableTreeAfterReplace(start: start)
        }

        if mustRebuild {
            rebuildIndex()
            return
        }

        if delta != 0 {
            edits.append(Edit(oldEnd: oldEnd, delta: delta))
        }
        let epoch = edits.count

        for index in start..<newEnd {
            let id = ids[index]
            if let existing = self.index(for: id) {
                hasDuplicateIDs = true
                if index < existing { indices[id] = IndexEntry(index: index, epoch: epoch) }
            } else {
                indices[id] = IndexEntry(index: index, epoch: epoch)
            }
            let group = groups[index]
            if let existing = groupStart(for: group) {
                if index < existing {
                    hasNonContiguousGroups = true
                    groupStarts[group] = IndexEntry(index: index, epoch: epoch)
                } else if index > 0, groups[index - 1] != group {
                    hasNonContiguousGroups = true
                }
            } else {
                groupStarts[group] = IndexEntry(index: index, epoch: epoch)
            }
        }
        // Only the item immediately after the splice can be the surviving tail of a contiguous group
        // whose first item was removed.
        if newEnd < groups.count {
            let tailGroup = groups[newEnd]
            if let existing = groupStart(for: tailGroup) {
                if existing < newEnd, newEnd > 0, groups[newEnd - 1] != tailGroup {
                    hasNonContiguousGroups = true
                }
            } else {
                groupStarts[tailGroup] = IndexEntry(index: newEnd, epoch: epoch)
            }
        }
    }

    private mutating func updateTreeAfterReplace(start: Int) {
        guard ids.count - start <= 64 else {
            rebuildTree()
            return
        }
        tree.removeSubrange((start + 1)...)
        let base = prefix(start)
        var running = base
        var suffixPrefixes: [CGFloat] = []
        suffixPrefixes.reserveCapacity(ids.count - start)
        for index in start..<ids.count {
            running += heights[index]
            suffixPrefixes.append(running)
            let node = index + 1
            let from = node - (node & -node)
            let before = from >= start ? (from == start ? base : suffixPrefixes[from - start - 1]) : prefix(from)
            tree.append(running - before)
        }
        totalHeight = running
    }

    public mutating func setHeights(_ updates: [String: CGFloat]) {
        for (id, height) in updates {
            guard height.isFinite, let index = index(for: id) else { continue }
            setHeight(height, at: index)
        }
    }

    private mutating func setHeight(_ height: CGFloat, at index: Int) {
        let height = Self.clamped(height)
        let delta = height - heights[index]
        guard delta != 0 else { return }
        heights[index] = height
        totalHeight += delta
        var node = index + 1
        while node < tree.count {
            tree[node] += delta
            node += node & -node
        }
    }

    public func offset(at index: Int) -> CGFloat { prefix(index) }

    public func span(at index: Int) -> (minY: CGFloat, height: CGFloat) {
        (prefix(index), heights[index])
    }

    public func index(at y: CGFloat) -> Int? {
        guard !ids.isEmpty else { return nil }
        var position = 0
        var remaining = y
        var step = 1
        while step * 2 <= ids.count { step *= 2 }
        while step > 0 {
            let next = position + step
            if next <= ids.count, tree[next] <= remaining {
                position = next
                remaining -= tree[next]
            }
            step /= 2
        }
        return min(position, ids.count - 1)
    }

    public func indices(overlapping minY: CGFloat, _ maxY: CGFloat) -> ClosedRange<Int>? {
        guard let first = index(at: minY), let last = index(at: max(minY, maxY - 0.001)) else {
            return nil
        }
        return first...max(first, last)
    }

    public func readingPlace(
        atViewportTop top: CGFloat, includeFallbacks: Bool = true, replacingRange: Range<Int>? = nil
    ) -> ReadingPlace? {
        guard let index = index(at: max(0, top)) else { return nil }
        let itemTop = prefix(index)
        let group = groups[index]
        let start = groupStart(for: group) ?? index
        let idsAbove: [String]
        let groupsAbove: [String]
        if let range = replacingRange {
            if range.contains(index) {
                let fallbackStart = max(0, range.lowerBound - 1)
                idsAbove = Array(ids[fallbackStart..<index])
                groupsAbove = Array(groups[fallbackStart..<index])
            } else {
                idsAbove = []
                groupsAbove = []
            }
        } else if includeFallbacks {
            idsAbove = Array(ids[..<index])
            groupsAbove = Array(groups[..<index])
        } else {
            idsAbove = []
            groupsAbove = []
        }
        return ReadingPlace(
            anchorID: ids[index],
            offsetIntoItem: top - itemTop,
            groupID: group,
            offsetIntoGroup: itemTop - prefix(start) + top - itemTop,
            idsAbove: idsAbove,
            groupsAbove: groupsAbove)
    }

    public func offset(for place: ReadingPlace) -> CGFloat? {
        if let index = index(for: place.anchorID) {
            return prefix(index) + min(place.offsetIntoItem, heights[index])
        }
        if let start = groupStart(for: place.groupID) {
            let startY = prefix(start)
            return startY + min(place.offsetIntoGroup, groupEnd(from: start) - startY)
        }
        for index in place.idsAbove.indices.reversed() {
            if let kept = self.index(for: place.idsAbove[index]) { return prefix(kept + 1) }
            if let start = groupStart(for: place.groupsAbove[index]) { return groupEnd(from: start) }
        }
        return nil
    }

    public func offset(for saved: CanvasSavedPlace) -> CGFloat? {
        if let index = index(for: saved.anchorID) {
            return prefix(index) + min(saved.offsetIntoItem, heights[index])
        }
        if let start = groupStart(for: saved.groupID) {
            let startY = prefix(start)
            // Stay strictly inside the group so an under-estimated expandable placeholder still overlaps the viewport.
            let span = groupEnd(from: start) - startY
            return startY + min(saved.offsetIntoGroup, max(0, span - 1))
        }
        return nil
    }

    private static func clamped(_ height: CGFloat) -> CGFloat {
        height.isFinite ? max(1, height) : 1
    }

    private func prefix(_ count: Int) -> CGFloat {
        var node = min(count, ids.count)
        var sum: CGFloat = 0
        while node > 0 {
            sum += tree[node]
            node -= node & -node
        }
        return sum
    }

    private func groupEnd(from start: Int) -> CGFloat {
        var end = start + 1
        while end < groups.count, groups[end] == groups[start] { end += 1 }
        return prefix(end)
    }

    private mutating func rebuildIndex() {
        edits.removeAll(keepingCapacity: true)
        indices.removeAll(keepingCapacity: true)
        indices.reserveCapacity(ids.count)
        groupStarts.removeAll(keepingCapacity: true)
        groupStarts.reserveCapacity(groups.count)
        hasDuplicateIDs = false
        hasNonContiguousGroups = false
        for index in ids.indices {
            let id = ids[index]
            if indices[id] == nil {
                indices[id] = IndexEntry(index: index, epoch: 0)
            } else {
                hasDuplicateIDs = true
            }
            let group = groups[index]
            if groupStarts[group] == nil {
                groupStarts[group] = IndexEntry(index: index, epoch: 0)
            } else if index > 0, groups[index - 1] != group {
                hasNonContiguousGroups = true
            }
        }
    }

    private mutating func rebuildTree() {
        let count = heights.count
        tree.removeAll(keepingCapacity: true)
        tree.reserveCapacity(count + 1)
        tree.append(0)
        guard count > 0 else {
            totalHeight = 0
            return
        }
        tree.append(contentsOf: heights)
        var sum: CGFloat = 0
        for node in 1...count {
            sum += heights[node - 1]
            let parent = node + (node & -node)
            if parent <= count { tree[parent] += tree[node] }
        }
        totalHeight = sum
    }

    public mutating func setSelectableSpan(_ span: Int, at index: Int) {
        guard selectableSpans.indices.contains(index) else { return }
        let clamped = max(0, span)
        let delta = clamped - selectableSpans[index]
        guard delta != 0 else { return }
        selectableSpans[index] = clamped
        var node = index + 1
        while node < selectableTree.count {
            selectableTree[node] += delta
            node += node & -node
        }
    }

    public func selectableSpan(in range: Range<Int>) -> Int {
        let lo = max(0, min(range.lowerBound, ids.count))
        let hi = max(lo, min(range.upperBound, ids.count))
        guard lo < hi else { return 0 }
        return selectablePrefix(hi) - selectablePrefix(lo)
    }

    private func selectablePrefix(_ count: Int) -> Int {
        var node = min(count, ids.count)
        var sum = 0
        while node > 0 {
            sum += selectableTree[node]
            node -= node & -node
        }
        return sum
    }

    private mutating func updateSelectableTreeAfterReplace(start: Int) {
        guard ids.count - start <= 64 else {
            rebuildSelectableTree()
            return
        }
        selectableTree.removeSubrange((start + 1)...)
        let base = selectablePrefix(start)
        var running = base
        var suffixPrefixes: [Int] = []
        suffixPrefixes.reserveCapacity(ids.count - start)
        for index in start..<ids.count {
            running += selectableSpans[index]
            suffixPrefixes.append(running)
            let node = index + 1
            let from = node - (node & -node)
            let before =
                from >= start ? (from == start ? base : suffixPrefixes[from - start - 1]) : selectablePrefix(from)
            selectableTree.append(running - before)
        }
    }

    private mutating func rebuildSelectableTree() {
        let count = selectableSpans.count
        selectableTree.removeAll(keepingCapacity: true)
        selectableTree.reserveCapacity(count + 1)
        selectableTree.append(0)
        guard count > 0 else { return }
        selectableTree.append(contentsOf: selectableSpans)
        for node in 1...count {
            let parent = node + (node & -node)
            if parent <= count { selectableTree[parent] += selectableTree[node] }
        }
    }
}
