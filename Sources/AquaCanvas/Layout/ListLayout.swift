import CoreGraphics
import Foundation

// Fenwick trees over whole-point item heights and selectable UTF-16 spans give O(log n)
// offset/hit/span queries.
public struct ListLayout: Sendable {
    public private(set) var ids: [String] = []
    public private(set) var groups: [String] = []
    public private(set) var heights: [CGFloat] = []
    public private(set) var totalHeight: CGFloat = 0

    private var tree: [CGFloat] = [0]
    private var selectableSpans: [Int] = []
    private var selectableTree: [Int] = [0]
    private var indices: [String: Int] = [:]
    private var groupStarts: [String: Int] = [:]

    public init() {}

    public var count: Int { ids.count }
    public var isEmpty: Bool { ids.isEmpty }

    public func id(at index: Int) -> String { ids[index] }
    public func height(at index: Int) -> CGFloat { heights[index] }

    @inline(__always)
    public func isSelectable(at index: Int) -> Bool { selectableSpans[index] > 0 }

    public func index(for id: String) -> Int? { indices[id] }

    private func groupStart(for group: String) -> Int? { groupStarts[group] }

    public mutating func replace(
        ids: [String],
        groups: [String],
        measured: [String: CGFloat] = [:],
        selectableSpans newSpans: [Int]? = nil,
        estimate: (Int) -> CGFloat
    ) {
        let oldHeights = heights
        let previous = indices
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
        let delta = newIDs.count - range.count
        let clampedHeights = newHeights.map(Self.clamped)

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
            rebuildTree()
            rebuildSelectableTree()
        }
        rebuildIndex()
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
        indices.removeAll(keepingCapacity: true)
        indices.reserveCapacity(ids.count)
        groupStarts.removeAll(keepingCapacity: true)
        var lastGroup: String?
        for index in ids.indices {
            let id = ids[index]
            if indices[id] == nil { indices[id] = index }
            let group = groups[index]
            if group != lastGroup {
                lastGroup = group
                if groupStarts[group] == nil { groupStarts[group] = index }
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
