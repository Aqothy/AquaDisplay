public import CoreGraphics
import Foundation

// A Fenwick tree over item heights gives O(log n) offset and hit queries with O(log n) point
// updates, so an item resizing every frame while streaming never rebuilds the column.
/// A single-column vertical ``DisplayLayout``.
///
/// Optionally constrains content to ``maxWidth`` and centers the column horizontally with at least
/// ``horizontalPadding`` on each side. Resizing a window wider than
/// `maxWidth + 2 * horizontalPadding` shifts ``columnX`` without re-preparing items.
public struct ListLayout: DisplayLayout, Sendable {
    /// Optional maximum column width in points (`nil` fills the padded viewport).
    public var maxWidth: CGFloat?
    /// Minimum margin applied on both the left and right sides, in points.
    public var horizontalPadding: CGFloat
    public private(set) var viewportWidth: CGFloat = 0

    private var heights: [CGFloat] = []
    private var height: CGFloat = 0
    private var tree: [CGFloat] = [0]

    public init(maxWidth: CGFloat? = nil, horizontalPadding: CGFloat = 0) {
        self.maxWidth = maxWidth
        self.horizontalPadding = max(0, horizontalPadding)
    }

    public var count: Int { heights.count }
    public var contentSize: CGSize { CGSize(width: viewportWidth, height: height) }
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

    public func size(at index: Int) -> CGSize { CGSize(width: columnWidth, height: heights[index]) }

    public func frame(forItemAt index: Int) -> CGRect {
        CGRect(x: columnX, y: prefix(index), width: columnWidth, height: heights[index])
    }

    public mutating func replaceSizes(in range: Range<Int>, with sizes: [CGSize]) {
        let clamped = sizes.map { Self.clamped($0.height) }
        if range.count == clamped.count, range.count < heights.count {
            for i in 0..<clamped.count { setHeight(clamped[i], at: range.lowerBound + i) }
        } else if range.isEmpty, range.lowerBound == heights.count {
            let start = heights.count
            heights.append(contentsOf: clamped)
            rebuildTree(from: start, knownPrefixSum: height)
        } else if range.count == heights.count {
            heights = clamped
            rebuildTree()
        } else {
            heights.replaceSubrange(range, with: clamped)
            rebuildTree(from: range.lowerBound)
        }
    }

    public mutating func setSizes(_ updates: [(index: Int, size: CGSize)]) {
        guard !updates.isEmpty else { return }
        // Batch updates touching a large fraction of items are faster as one linear rebuild than
        // many scattered O(log n) Fenwick updates.
        if updates.count * 8 >= heights.count {
            for update in updates { heights[update.index] = Self.clamped(update.size.height) }
            rebuildTree()
            return
        }
        for update in updates { setHeight(Self.clamped(update.size.height), at: update.index) }
    }

    public func indices(overlapping rect: CGRect) -> [Int] {
        guard !rect.isNull, !rect.isEmpty, !heights.isEmpty else { return [] }
        let minY = max(0, rect.minY)
        let maxY = rect.maxY
        guard maxY > 0, minY < height else { return [] }
        let first = index(atY: minY)
        let last = index(atY: max(minY, maxY - 0.001))
        return Array(first...max(first, last))
    }

    public func index(at point: CGPoint) -> Int? {
        guard point.y >= 0, point.y < height,
            point.x >= columnX, point.x <= columnX + columnWidth
        else { return nil }
        return index(atY: point.y)
    }

    public func indexClosest(to point: CGPoint) -> Int? {
        guard !heights.isEmpty else { return nil }
        return index(atY: min(max(0, point.y), max(0, height - 0.001)))
    }

    /// Item covering vertical offset `y`, clamped to the last item past the end. Requires a
    /// non-empty layout.
    private func index(atY y: CGFloat) -> Int {
        var pos = 0
        var rem = y
        var step = 1
        while step * 2 <= heights.count { step *= 2 }
        while step > 0 {
            let next = pos + step
            if next <= heights.count, tree[next] <= rem {
                pos = next
                rem -= tree[next]
            }
            step /= 2
        }
        return min(pos, heights.count - 1)
    }

    private mutating func setHeight(_ newHeight: CGFloat, at index: Int) {
        let delta = newHeight - heights[index]
        guard delta != 0 else { return }
        heights[index] = newHeight
        height += delta
        var node = index + 1
        while node < tree.count {
            tree[node] += delta
            node += node & -node
        }
    }

    private static func clamped(_ height: CGFloat) -> CGFloat {
        height.isFinite ? max(1, height) : 1
    }

    private func prefix(_ count: Int) -> CGFloat {
        var node = min(count, heights.count)
        var sum: CGFloat = 0
        while node > 0 {
            sum += tree[node]
            node -= node & -node
        }
        return sum
    }

    private mutating func rebuildTree() {
        let count = heights.count
        tree.removeAll(keepingCapacity: true)
        tree.reserveCapacity(count + 1)
        tree.append(0)
        tree.append(contentsOf: heights)
        var sum: CGFloat = 0
        for node in stride(from: 1, through: count, by: 1) {
            sum += heights[node - 1]
            let parent = node + (node & -node)
            if parent <= count { tree[parent] += tree[node] }
        }
        height = sum
    }

    private mutating func rebuildTree(from start: Int, knownPrefixSum: CGFloat? = nil) {
        if start == 0 {
            rebuildTree()
            return
        }
        // Fenwick nodes 1...start depend only on heights[0..<start] and stay valid across splices
        // at or after `start`.
        let keepTreeCount = min(tree.count, start + 1)
        if keepTreeCount < tree.count { tree.removeSubrange(keepTreeCount..<tree.count) }
        tree.reserveCapacity(heights.count + 1)
        var sum = knownPrefixSum ?? prefix(start)
        for index in start..<heights.count {
            let newHeight = heights[index]
            sum += newHeight
            var nodeSum = newHeight
            let node = index + 1
            var bit = 1
            while (node & bit) == 0 {
                nodeSum += tree[node - bit]
                bit <<= 1
            }
            tree.append(nodeSum)
        }
        height = sum
    }
}
