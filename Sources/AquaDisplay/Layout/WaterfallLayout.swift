import CoreGraphics
import Foundation

// Multi-column shortest-column masonry layout. Because each item is placed into the current
// shortest column, `frames[i].minY` is monotonically non-decreasing; pairing that with
// `prefixMaxBottom` gives exact O(log n + k) 2D overlap queries without missing tall cards.
/// A 2D multi-column shortest-column masonry ``DisplayLayout``.
///
/// Places each item into whichever column currently has the smallest bottom edge, with
/// O(log n + k) spatial overlap queries and an O(k) append fast path for paginated feeds.
public struct WaterfallLayout: DisplayLayout, Sendable {
    public enum Columns: Equatable, Sendable {
        /// Fixed number of equal-width columns (clamped to at least `1`).
        case fixed(Int)
        /// Fits as many equal-width columns as possible where each column is at least
        /// `minimumWidth` points wide.
        case adaptive(minimumWidth: CGFloat)
    }

    public var columns: Columns
    public var columnSpacing: CGFloat
    public var rowSpacing: CGFloat
    public var insets: DisplayEdgeInsets

    public private(set) var viewportWidth: CGFloat = 0
    public private(set) var ids: [String] = []
    public private(set) var groups: [String] = []
    public private(set) var columnCount = 1
    public private(set) var columnWidth: CGFloat = 0
    public private(set) var contentSize: CGSize = .zero

    private var sizes: [CGSize] = []
    private var frames: [CGRect] = []
    private var prefixMaxBottom: [CGFloat] = []
    private var columnBottoms: [CGFloat] = []
    private var selectableSpans: [Int] = []
    private var selectableTree: [Int] = [0]
    private var idIndex: [String: Int] = [:]
    private var groupStarts: [String: Int] = [:]

    public init(
        columns: Columns = .adaptive(minimumWidth: 180),
        columnSpacing: CGFloat = 12,
        rowSpacing: CGFloat = 12,
        insets: DisplayEdgeInsets = DisplayEdgeInsets(all: 12)
    ) {
        self.columns = columns
        self.columnSpacing = max(0, columnSpacing)
        self.rowSpacing = max(0, rowSpacing)
        self.insets = insets
    }

    public var count: Int { ids.count }
    public var isEmpty: Bool { ids.isEmpty }
    public func id(at index: Int) -> String { ids[index] }
    public func index(for id: String) -> Int? { idIndex[id] }
    public func size(at index: Int) -> CGSize { sizes[index] }
    public func frame(forItemAt index: Int) -> CGRect { frames[index] }
    @inline(__always) public func isSelectable(at index: Int) -> Bool { selectableSpans[index] > 0 }

    /// Computes the resolved `(count, width)` column metrics for `viewportWidth`.
    public func columnMetrics(for viewportWidth: CGFloat) -> (count: Int, width: CGFloat) {
        let available = max(0, viewportWidth - insets.leading - insets.trailing)
        let count: Int =
            switch columns {
            case .fixed(let n):
                max(1, n)
            case .adaptive(let minW):
                max(1, Int(floor((available + columnSpacing) / max(1, minW + columnSpacing))))
            }
        let totalSpacing = CGFloat(count - 1) * columnSpacing
        let width = max(0, floor((available - totalSpacing) / CGFloat(count)))
        return (count, width)
    }

    public func constraint(forViewportWidth viewportWidth: CGFloat) -> DisplaySizeConstraint {
        DisplaySizeConstraint(width: columnMetrics(for: viewportWidth).width)
    }

    public mutating func setViewportWidth(_ width: CGFloat) {
        let clamped = max(0, width)
        let metrics = columnMetrics(for: clamped)
        viewportWidth = clamped
        guard metrics.count != columnCount || metrics.width != columnWidth || frames.count != ids.count
        else {
            contentSize.width = clamped
            return
        }
        columnCount = metrics.count
        columnWidth = metrics.width
        rebuildFrames()
    }

    public mutating func replace(
        ids: [String], groups: [String], measured: [String: CGSize] = [:],
        selectableSpans newSpans: [Int]? = nil, estimate: (Int) -> CGSize
    ) {
        let previous = self
        sizes = ids.enumerated().map { position, id in
            if let s = measured[id], s.height.isFinite { return Self.clamped(s) }
            if let old = previous.index(for: id) { return previous.sizes[old] }
            return Self.clamped(estimate(position))
        }
        self.ids = ids
        self.groups = groups
        selectableSpans = newSpans ?? [Int](repeating: 0, count: ids.count)
        let metrics = columnMetrics(for: viewportWidth)
        columnCount = metrics.count
        columnWidth = metrics.width
        rebuildIndex()
        rebuildSelectableTree()
        rebuildFrames()
    }

    public mutating func replaceItems(
        _ range: Range<Int>, ids newIDs: [String], groups newGroups: [String],
        sizes newSizes: [CGSize], selectableSpans newSpans: [Int]? = nil
    ) {
        let clamped = newSizes.map(Self.clamped)
        let spans = newSpans ?? [Int](repeating: 0, count: newIDs.count)
        let isPureAppend = range.isEmpty && range.lowerBound == ids.count

        if isPureAppend, !newIDs.isEmpty {
            let start = ids.count
            ids.append(contentsOf: newIDs)
            groups.append(contentsOf: newGroups)
            sizes.append(contentsOf: clamped)
            selectableSpans.append(contentsOf: spans)
            for i in 0..<newIDs.count {
                let idx = start + i
                if idIndex[newIDs[i]] == nil { idIndex[newIDs[i]] = idx }
                if groupStarts[newGroups[i]] == nil { groupStarts[newGroups[i]] = idx }
            }
            appendSelectableSpans(spans)
            appendFrames(from: start)
            return
        }

        ids.replaceSubrange(range, with: newIDs)
        groups.replaceSubrange(range, with: newGroups)
        sizes.replaceSubrange(range, with: clamped)
        selectableSpans.replaceSubrange(range, with: spans)
        rebuildIndex()
        rebuildSelectableTree()
        rebuildFrames()
    }

    public mutating func setSizes(_ updates: [String: CGSize]) {
        var changed = false
        for (id, s) in updates where s.height.isFinite {
            guard let idx = idIndex[id] else { continue }
            let clamped = Self.clamped(s)
            if sizes[idx] != clamped {
                sizes[idx] = clamped
                changed = true
            }
        }
        if changed { rebuildFrames() }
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

    public func indices(overlapping rect: CGRect) -> [Int] {
        guard !frames.isEmpty, !rect.isNull, !rect.isEmpty else { return [] }
        let lower = firstIndexWithMaxBottomGreater(than: rect.minY)
        guard lower < frames.count else { return [] }
        let upper = firstIndexWithMinYGreaterOrEqual(to: rect.maxY)
        guard lower < upper else { return [] }
        var result: [Int] = []
        result.reserveCapacity(min(64, upper - lower))
        for i in lower..<upper where frames[i].intersects(rect) {
            result.append(i)
        }
        return result
    }

    public func index(at point: CGPoint) -> Int? {
        guard !frames.isEmpty, point.y >= 0, point.y < contentSize.height else { return nil }
        let lower = firstIndexWithMaxBottomGreater(than: point.y)
        guard lower < frames.count else { return nil }
        let upper = firstIndexWithMinYGreater(than: point.y)
        guard lower < upper else { return nil }
        for i in lower..<upper where frames[i].contains(point) {
            return i
        }
        return nil
    }

    public func indexClosest(to point: CGPoint) -> Int? {
        guard !frames.isEmpty else { return nil }
        if let exact = index(at: point) { return exact }
        // Within each column, cards are disjoint and ordered by Y, so the global closest card is
        // either the last card with minY < point.y or the first card with minY >= point.y in some
        // column.
        let upper = firstIndexWithMinYGreaterOrEqual(to: point.y)
        let colCount = max(1, columnCount)
        let stride = columnWidth + columnSpacing
        var bestIdx = 0
        var bestDist = CGFloat.greatestFiniteMagnitude

        func consider(_ i: Int) {
            let d = Self.distanceSquared(from: point, to: frames[i])
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        func column(of index: Int) -> Int {
            guard colCount > 1, stride > 0 else { return 0 }
            let raw = Int(((frames[index].minX - insets.leading) / stride).rounded())
            return min(colCount - 1, max(0, raw))
        }

        var seen = [Bool](repeating: false, count: colCount)
        var remaining = colCount
        var i = upper - 1
        while i >= 0, remaining > 0 {
            let c = column(of: i)
            if !seen[c] {
                seen[c] = true
                remaining -= 1
                consider(i)
            }
            i -= 1
        }

        seen = [Bool](repeating: false, count: colCount)
        remaining = colCount
        i = upper
        while i < frames.count, remaining > 0 {
            let c = column(of: i)
            if !seen[c] {
                seen[c] = true
                remaining -= 1
                consider(i)
            }
            i += 1
        }
        return bestIdx
    }

    public func readingPlace(
        atViewportTop top: CGFloat, includeFallbacks: Bool = true, replacingRange: Range<Int>? = nil
    ) -> ReadingPlace? {
        guard !frames.isEmpty else { return nil }
        let clampedTop = max(0, top)
        let lower = firstIndexWithMaxBottomGreater(than: clampedTop)
        let idx = min(lower, frames.count - 1)
        let itemTop = frames[idx].minY
        let group = groups[idx]
        let start = groupStarts[group] ?? idx
        let fallbackRange: Range<Int> =
            if let r = replacingRange {
                r.contains(idx) ? max(0, r.lowerBound - 1)..<idx : 0..<0
            } else {
                includeFallbacks ? max(0, idx - 16)..<idx : 0..<0
            }
        return ReadingPlace(
            anchorID: ids[idx], offsetIntoItem: clampedTop - itemTop, groupID: group,
            offsetIntoGroup: clampedTop - frames[start].minY,
            idsAbove: Array(ids[fallbackRange]), groupsAbove: Array(groups[fallbackRange]))
    }

    public func offset(for place: ReadingPlace) -> CGFloat? {
        if let idx = index(for: place.anchorID) {
            return frames[idx].minY + min(place.offsetIntoItem, frames[idx].height)
        }
        if let start = groupStarts[place.groupID] {
            return frames[start].minY + max(0, place.offsetIntoGroup)
        }
        for i in place.idsAbove.indices.reversed() {
            if let kept = index(for: place.idsAbove[i]) { return frames[kept].maxY }
            if let start = groupStarts[place.groupsAbove[i]] { return frames[start].maxY }
        }
        return nil
    }

    public func offset(for saved: DisplaySavedPlace) -> CGFloat? {
        if let idx = index(for: saved.anchorID) {
            return frames[idx].minY + min(saved.offsetIntoItem, frames[idx].height)
        }
        if let start = groupStarts[saved.groupID] {
            return frames[start].minY + max(0, saved.offsetIntoGroup)
        }
        return nil
    }

    private func firstIndexWithMaxBottomGreater(than y: CGFloat) -> Int {
        var lo = 0
        var hi = prefixMaxBottom.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if prefixMaxBottom[mid] > y {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        return lo
    }

    private func firstIndexWithMinYGreater(than y: CGFloat) -> Int {
        var lo = 0
        var hi = frames.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if frames[mid].minY > y {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        return lo
    }

    private func firstIndexWithMinYGreaterOrEqual(to y: CGFloat) -> Int {
        var lo = 0
        var hi = frames.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if frames[mid].minY >= y {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        return lo
    }

    private mutating func rebuildFrames() {
        frames.removeAll(keepingCapacity: true)
        prefixMaxBottom.removeAll(keepingCapacity: true)
        frames.reserveCapacity(sizes.count)
        prefixMaxBottom.reserveCapacity(sizes.count)
        columnBottoms = [CGFloat](repeating: insets.top, count: max(1, columnCount))
        guard !sizes.isEmpty else {
            contentSize = CGSize(width: viewportWidth, height: insets.top + insets.bottom)
            return
        }
        appendFrames(from: 0)
    }

    private mutating func appendFrames(from start: Int) {
        if columnBottoms.count != max(1, columnCount) {
            rebuildFrames()
            return
        }
        let colCount = columnBottoms.count
        var runningMaxBottom = prefixMaxBottom.last ?? insets.top
        for i in start..<sizes.count {
            var shortest = 0
            var minY = columnBottoms[0]
            if colCount > 1 {
                for c in 1..<colCount where columnBottoms[c] < minY {
                    minY = columnBottoms[c]
                    shortest = c
                }
            }
            let x = insets.leading + CGFloat(shortest) * (columnWidth + columnSpacing)
            let h = sizes[i].height
            let frame = CGRect(x: x, y: minY, width: columnWidth, height: h)
            frames.append(frame)
            if frame.maxY > runningMaxBottom { runningMaxBottom = frame.maxY }
            prefixMaxBottom.append(runningMaxBottom)
            columnBottoms[shortest] = frame.maxY + rowSpacing
        }
        let tallest = columnBottoms.max() ?? insets.top
        let totalH = max(0, tallest - rowSpacing + insets.bottom)
        contentSize = CGSize(width: viewportWidth, height: totalH)
    }

    private mutating func rebuildIndex() {
        idIndex.removeAll(keepingCapacity: true)
        idIndex.reserveCapacity(ids.count)
        groupStarts.removeAll(keepingCapacity: true)
        for i in ids.indices {
            if idIndex[ids[i]] == nil { idIndex[ids[i]] = i }
            if groupStarts[groups[i]] == nil { groupStarts[groups[i]] = i }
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

    private mutating func appendSelectableSpans(_ newSpans: [Int]) {
        selectableTree.reserveCapacity(selectableTree.count + newSpans.count)
        for span in newSpans {
            var sum = span
            let node = selectableTree.count
            var bit = 1
            while (node & bit) == 0 {
                sum += selectableTree[node - bit]
                bit <<= 1
            }
            selectableTree.append(sum)
        }
    }

    private func prefix(_ count: Int, in bit: [Int]) -> Int {
        var node = min(count, ids.count)
        var sum = 0
        while node > 0 {
            sum += bit[node]
            node -= node & -node
        }
        return sum
    }

    private static func clamped(_ size: CGSize) -> CGSize {
        CGSize(
            width: size.width.isFinite ? max(0, size.width) : 0,
            height: size.height.isFinite ? max(1, size.height) : 1)
    }

    private static func distanceSquared(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}
