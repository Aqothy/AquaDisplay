import CoreGraphics
import Foundation

// Fenwick trees over item heights and selectable UTF-16 spans give O(log n) offset/hit/span queries,
// with an O(1) splice shift log to avoid rehashing all IDs on mid-list edits.
/// A single-column vertical ``DisplayLayout`` backed by Fenwick trees for O(log n) offset,
/// overlap, and selectable-span queries.
///
/// Optionally constrains content to ``maxWidth`` and centers the column horizontally with at least
/// ``horizontalPadding`` on each side. Resizing a window wider than
/// `maxWidth + 2 * horizontalPadding` shifts ``columnX`` without re-preparing items.
public struct ListLayout: DisplayLayout, Sendable {
    private struct Edit: Sendable { let start, removed, added: Int }
    private struct Entry: Sendable { let index, epoch: Int }

    /// Optional maximum column width in points (`nil` fills the padded viewport).
    public var maxWidth: CGFloat?
    /// Minimum margin applied on both the left and right sides, in points.
    public var horizontalPadding: CGFloat
    public private(set) var viewportWidth: CGFloat = 0
    public private(set) var ids: [String] = []
    public private(set) var groups: [String] = []
    /// Clamped item heights in points (each at least `1`).
    public private(set) var heights: [CGFloat] = []
    public private(set) var totalHeight: CGFloat = 0

    private var tree: [CGFloat] = [0]
    private var selectableSpans: [Int] = []
    private var selectableTree: [Int] = [0]
    private var indices: [String: Entry] = [:]
    private var groupStarts: [String: Entry] = [:]
    private var edits: [Edit] = []
    private var hasDuplicateIDs = false
    private var hasScatteredGroups = false

    public init(maxWidth: CGFloat? = nil, horizontalPadding: CGFloat = 0) {
        self.maxWidth = maxWidth
        self.horizontalPadding = max(0, horizontalPadding)
    }

    public var contentSize: CGSize { CGSize(width: viewportWidth, height: totalHeight) }
    public var columnWidth: CGFloat { columnWidth(for: viewportWidth) }
    /// Leading x-coordinate of the centered column in points.
    public var columnX: CGFloat {
        max(0, ((viewportWidth - columnWidth) / 2).rounded(.down))
    }

    public func columnWidth(for viewportWidth: CGFloat) -> CGFloat {
        let available = max(0, viewportWidth - horizontalPadding * 2)
        return (maxWidth.map { min($0, available) } ?? available).rounded(.down)
    }

    public mutating func setViewportWidth(_ width: CGFloat) {
        viewportWidth = max(0, width)
    }

    public func constraint(forViewportWidth viewportWidth: CGFloat) -> DisplaySizeConstraint {
        DisplaySizeConstraint(width: columnWidth(for: viewportWidth))
    }

    public var count: Int { ids.count }
    public var isEmpty: Bool { ids.isEmpty }
    public func id(at index: Int) -> String { ids[index] }
    public func height(at index: Int) -> CGFloat { heights[index] }
    public func size(at index: Int) -> CGSize { CGSize(width: columnWidth, height: heights[index]) }

    public func frame(forItemAt index: Int) -> CGRect {
        CGRect(x: columnX, y: prefix(index, in: tree), width: columnWidth, height: heights[index])
    }

    @inline(__always) public func isSelectable(at index: Int) -> Bool { selectableSpans[index] > 0 }
    public func index(for id: String) -> Int? { indices[id].flatMap(resolve) }
    private func groupStart(for group: String) -> Int? { groupStarts[group].flatMap(resolve) }

    private func resolve(_ entry: Entry) -> Int? {
        var pos = entry.index
        for edit in edits[entry.epoch...] where pos >= edit.start {
            if pos < edit.start + edit.removed { return nil }
            pos += edit.added - edit.removed
        }
        return pos
    }

    public mutating func replace(
        ids: [String], groups: [String], measured: [String: CGSize] = [:],
        selectableSpans newSpans: [Int]? = nil, estimate: (Int) -> CGSize
    ) {
        // A snapshot: looking up through `self` while rebuilding it is measurably slower.
        let previous = self
        heights = ids.enumerated().map { position, id in
            if let s = measured[id], s.height.isFinite { return Self.clamped(s.height) }
            if let old = previous.index(for: id) { return previous.heights[old] }
            return Self.clamped(estimate(position).height)
        }
        self.ids = ids
        self.groups = groups
        selectableSpans = newSpans ?? [Int](repeating: 0, count: ids.count)
        rebuildIndex()
        rebuildTrees()
    }

    public mutating func replaceItems(
        _ range: Range<Int>, ids newIDs: [String], groups newGroups: [String],
        sizes newSizes: [CGSize], selectableSpans newSpans: [Int]? = nil
    ) {
        let start = range.lowerBound
        let oldCount = ids.count
        let delta = newIDs.count - range.count
        let clamped = newSizes.map { Self.clamped($0.height) }
        let spans = newSpans ?? [Int](repeating: 0, count: newIDs.count)

        if delta == 0 {
            var unchanged = true
            for i in 0..<newIDs.count {
                if ids[start + i] != newIDs[i] || groups[start + i] != newGroups[i] {
                    unchanged = false
                }
                setHeight(clamped[i], at: start + i)
                setSelectableSpan(spans[i], at: start + i)
            }
            if unchanged { return }
        }

        // Copied: slices would share the arrays being spliced and trigger COW.
        let removedIDs = Array(ids[range])
        let removedGroups = Array(groups[range])
        ids.replaceSubrange(range, with: newIDs)
        groups.replaceSubrange(range, with: newGroups)
        if delta != 0 {
            if range.isEmpty && start == oldCount {
                appendToTrees(heights: clamped, spans: spans)
            } else {
                heights.replaceSubrange(range, with: clamped)
                selectableSpans.replaceSubrange(range, with: spans)
                rebuildTrees()
            }
        }
        if edits.count >= 128 {
            rebuildIndex()
            return
        }
        edits.append(Edit(start: start, removed: range.count, added: newIDs.count))
        let epoch = edits.count

        for oldID in removedIDs where index(for: oldID) == nil {
            let next = hasDuplicateIDs ? ids.firstIndex(of: oldID) : nil
            indices[oldID] = next.map { Entry(index: $0, epoch: epoch) }
        }
        let after = start + newGroups.count
        if start > 0, after < groups.count, groups[start - 1] == groups[after],
            newGroups.contains(where: { $0 != groups[after] })
        {
            hasScatteredGroups = true
        }
        var lastGroup: String?
        for oldGroup in removedGroups where oldGroup != lastGroup {
            lastGroup = oldGroup
            guard groupStart(for: oldGroup) == nil else { continue }
            let next =
                hasScatteredGroups
                ? groups.firstIndex(of: oldGroup)
                : after < groups.count && groups[after] == oldGroup ? after : nil
            groupStarts[oldGroup] = next.map { Entry(index: $0, epoch: epoch) }
        }
        for i in 0..<newIDs.count {
            let pos = start + i
            let id = newIDs[i]
            if let existing = index(for: id) {
                if existing != pos {
                    hasDuplicateIDs = true
                    if pos < existing { indices[id] = Entry(index: pos, epoch: epoch) }
                }
            } else {
                indices[id] = Entry(index: pos, epoch: epoch)
            }
        }
        lastGroup = nil
        for i in 0..<newGroups.count where newGroups[i] != lastGroup {
            let group = newGroups[i]
            lastGroup = group
            let pos = start + i
            if let existing = groupStart(for: group) {
                if pos < existing {
                    if groups[pos..<existing].contains(where: { $0 != group }) {
                        hasScatteredGroups = true
                    }
                    groupStarts[group] = Entry(index: pos, epoch: epoch)
                } else if pos > existing, pos > 0, groups[pos - 1] != group {
                    hasScatteredGroups = true
                }
            } else {
                groupStarts[group] = Entry(index: pos, epoch: epoch)
            }
        }
    }

    public mutating func setSizes(_ updates: [String: CGSize]) {
        for (id, s) in updates where s.height.isFinite {
            if let idx = index(for: id) { setHeight(s.height, at: idx) }
        }
    }

    /// Updates heights by item ID in O(log n) per changed item.
    public mutating func setHeights(_ updates: [String: CGFloat]) {
        for (id, h) in updates where h.isFinite {
            if let idx = index(for: id) { setHeight(h, at: idx) }
        }
    }

    private mutating func setHeight(_ height: CGFloat, at index: Int) {
        let clamped = Self.clamped(height)
        let delta = clamped - heights[index]
        guard delta != 0 else { return }
        heights[index] = clamped
        totalHeight += delta
        var node = index + 1
        while node < tree.count {
            tree[node] += delta
            node += node & -node
        }
    }

    /// Returns the top y-offset of the item at `index` in O(log n) time.
    public func offset(at index: Int) -> CGFloat { prefix(index, in: tree) }
    /// Returns `(minY, height)` for the item at `index` in O(log n) time.
    public func span(at index: Int) -> (minY: CGFloat, height: CGFloat) {
        (prefix(index, in: tree), heights[index])
    }

    /// Returns the item index covering vertical offset `y` (clamped to the last item if past the
    /// end), or `nil` when empty.
    public func index(at y: CGFloat) -> Int? {
        guard !ids.isEmpty else { return nil }
        var pos = 0
        var rem = y
        var step = 1
        while step * 2 <= ids.count { step *= 2 }
        while step > 0 {
            let next = pos + step
            if next <= ids.count, tree[next] <= rem {
                pos = next
                rem -= tree[next]
            }
            step /= 2
        }
        return min(pos, ids.count - 1)
    }

    /// Returns the closed index range of items overlapping the vertical interval `minY..<maxY`, or
    /// `nil` if no items intersect it.
    public func indices(overlapping minY: CGFloat, _ maxY: CGFloat) -> ClosedRange<Int>? {
        guard !ids.isEmpty, maxY > 0, minY < totalHeight,
            let first = index(at: max(0, minY)),
            let last = index(at: max(max(0, minY), maxY - 0.001))
        else { return nil }
        return first...max(first, last)
    }

    public func indices(overlapping rect: CGRect) -> [Int] {
        guard !rect.isNull, !rect.isEmpty,
            let range = indices(overlapping: rect.minY, rect.maxY)
        else { return [] }
        return Array(range)
    }

    public func index(at point: CGPoint) -> Int? {
        guard point.y >= 0, point.y < totalHeight,
            point.x >= columnX, point.x <= columnX + columnWidth
        else { return nil }
        return index(at: point.y)
    }

    public func indexClosest(to point: CGPoint) -> Int? {
        guard !ids.isEmpty else { return nil }
        return index(at: min(max(0, point.y), max(0, totalHeight - 0.001)))
    }

    public func readingPlace(
        atViewportTop top: CGFloat, includeFallbacks: Bool = true, replacingRange: Range<Int>? = nil
    ) -> ReadingPlace? {
        guard let idx = index(at: max(0, top)) else { return nil }
        let itemTop = offset(at: idx)
        let group = groups[idx]
        let start = groupStart(for: group) ?? idx
        let fallbackRange: Range<Int> =
            if let r = replacingRange {
                r.contains(idx) ? max(0, r.lowerBound - 1)..<idx : 0..<0
            } else {
                includeFallbacks ? 0..<idx : 0..<0
            }
        return ReadingPlace(
            anchorID: ids[idx], offsetIntoItem: top - itemTop, groupID: group,
            offsetIntoGroup: top - offset(at: start),
            idsAbove: Array(ids[fallbackRange]), groupsAbove: Array(groups[fallbackRange]))
    }

    public func offset(for place: ReadingPlace) -> CGFloat? {
        if let idx = index(for: place.anchorID) {
            return offset(at: idx) + min(place.offsetIntoItem, heights[idx])
        }
        if let start = groupStart(for: place.groupID) {
            let startY = offset(at: start)
            return startY + min(place.offsetIntoGroup, groupEnd(from: start) - startY)
        }
        for i in place.idsAbove.indices.reversed() {
            if let kept = index(for: place.idsAbove[i]) { return offset(at: kept + 1) }
            if let start = groupStart(for: place.groupsAbove[i]) { return groupEnd(from: start) }
        }
        return nil
    }

    public func offset(for saved: DisplaySavedPlace) -> CGFloat? {
        if let idx = index(for: saved.anchorID) {
            return offset(at: idx) + min(saved.offsetIntoItem, heights[idx])
        }
        if let start = groupStart(for: saved.groupID) {
            let startY = offset(at: start)
            // Stay strictly inside the group so an under-estimated expandable placeholder overlaps the viewport.
            return startY + min(saved.offsetIntoGroup, max(0, groupEnd(from: start) - startY - 1))
        }
        return nil
    }

    public mutating func setSelectableSpan(_ span: Int, at index: Int) {
        let delta = span - selectableSpans[index]
        guard delta != 0 else { return }
        selectableSpans[index] += delta
        var node = index + 1
        while node < selectableTree.count {
            selectableTree[node] += delta
            node += node & -node
        }
    }

    public func selectableSpan(in range: Range<Int>) -> Int {
        prefix(range.upperBound, in: selectableTree) - prefix(range.lowerBound, in: selectableTree)
    }

    private static func clamped(_ height: CGFloat) -> CGFloat {
        height.isFinite ? max(1, height) : 1
    }

    private func prefix<T: AdditiveArithmetic>(_ count: Int, in bit: [T]) -> T {
        var node = min(count, ids.count)
        var sum = T.zero
        while node > 0 {
            sum += bit[node]
            node -= node & -node
        }
        return sum
    }

    private func groupEnd(from start: Int) -> CGFloat {
        var end = start + 1
        while end < groups.count, groups[end] == groups[start] { end += 1 }
        return offset(at: end)
    }

    private mutating func rebuildIndex() {
        edits.removeAll(keepingCapacity: true)
        indices.removeAll(keepingCapacity: true)
        indices.reserveCapacity(ids.count)
        groupStarts.removeAll(keepingCapacity: true)
        hasDuplicateIDs = false
        hasScatteredGroups = false
        var lastGroup: String?
        for i in ids.indices {
            if indices[ids[i]] == nil {
                indices[ids[i]] = Entry(index: i, epoch: 0)
            } else {
                hasDuplicateIDs = true
            }
            if groups[i] != lastGroup {
                lastGroup = groups[i]
                if groupStarts[groups[i]] == nil {
                    groupStarts[groups[i]] = Entry(index: i, epoch: 0)
                } else {
                    hasScatteredGroups = true
                }
            }
        }
    }

    private mutating func rebuildTrees() {
        let count = heights.count
        tree.removeAll(keepingCapacity: true)
        selectableTree.removeAll(keepingCapacity: true)
        tree.reserveCapacity(count + 1)
        selectableTree.reserveCapacity(count + 1)
        tree.append(0)
        selectableTree.append(0)
        guard count > 0 else {
            totalHeight = 0
            return
        }
        tree.append(contentsOf: heights)
        selectableTree.append(contentsOf: selectableSpans)
        var sum: CGFloat = 0
        for node in 1...count {
            sum += heights[node - 1]
            let parent = node + (node & -node)
            if parent <= count {
                tree[parent] += tree[node]
                selectableTree[parent] += selectableTree[node]
            }
        }
        totalHeight = sum
    }

    private mutating func appendToTrees(heights newHeights: [CGFloat], spans newSpans: [Int]) {
        heights.append(contentsOf: newHeights)
        selectableSpans.append(contentsOf: newSpans)
        tree.reserveCapacity(tree.count + newHeights.count)
        selectableTree.reserveCapacity(selectableTree.count + newSpans.count)
        for i in 0..<newHeights.count {
            var sumH = newHeights[i]
            totalHeight += sumH
            var sumS = newSpans[i]
            let node = tree.count
            var bit = 1
            while (node & bit) == 0 {
                sumH += tree[node - bit]
                sumS += selectableTree[node - bit]
                bit <<= 1
            }
            tree.append(sumH)
            selectableTree.append(sumS)
        }
    }
}
