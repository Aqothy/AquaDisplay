public import CoreGraphics
import Foundation

/// Places items below each other in one column.
///
/// Optionally constrains content to ``maxWidth`` and centers the column horizontally with at least
/// ``horizontalPadding`` on each side. Resizing a window wider than
/// `maxWidth + 2 * horizontalPadding` shifts ``columnX`` without re-preparing items.
public struct ListLayout: Sendable {
    /// Optional maximum column width in points (`nil` fills the padded viewport).
    public var maxWidth: CGFloat?
    /// Minimum margin applied on both the left and right sides, in points.
    public var horizontalPadding: CGFloat
    public private(set) var viewportWidth: CGFloat = 0

    private var heights: [CGFloat] = []
    /// Where each item starts, and last where the document ends. A change adds up again only what is below it, so an item
    /// that streams in at the end costs nothing, and one at the top of 100,000 items 0.2 ms.
    private var tops: [CGFloat] = [0]

    public init(maxWidth: CGFloat? = nil, horizontalPadding: CGFloat = 0) {
        self.maxWidth = maxWidth
        self.horizontalPadding = max(0, horizontalPadding)
    }

    public var count: Int { heights.count }
    /// The height of the whole document in points.
    public var totalHeight: CGFloat { tops[count] }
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
        CGRect(x: columnX, y: tops[index], width: columnWidth, height: heights[index])
    }

    public mutating func replaceSizes(in range: Range<Int>, with sizes: [CGSize]) {
        heights.replaceSubrange(range, with: sizes.map { Self.clamped($0.height) })
        addUp(from: range.lowerBound)
    }

    public mutating func setSizes(_ updates: [(index: Int, size: CGSize)]) {
        guard let first = updates.map(\.index).min() else { return }
        for update in updates { heights[update.index] = Self.clamped(update.size.height) }
        addUp(from: first)
    }

    private mutating func addUp(from first: Int) {
        tops.removeSubrange((first + 1)...)
        tops.reserveCapacity(count + 1)
        var top = tops[first]
        for height in heights[first...] {
            top += height
            tops.append(top)
        }
    }

    public func indices(overlapping rect: CGRect) -> [Int] {
        guard !rect.isNull, !rect.isEmpty, !heights.isEmpty else { return [] }
        let minY = max(0, rect.minY)
        let maxY = rect.maxY
        guard maxY > 0, minY < totalHeight else { return [] }
        let first = index(atY: minY)
        let last = index(atY: max(minY, maxY.nextDown))
        return Array(first...max(first, last))
    }

    public func index(at point: CGPoint) -> Int? {
        guard point.y >= 0, point.y < totalHeight,
            point.x >= columnX, point.x <= columnX + columnWidth
        else { return nil }
        return index(atY: point.y)
    }

    public func indexClosest(to point: CGPoint) -> Int? {
        guard !heights.isEmpty else { return nil }
        return index(atY: max(0, point.y))
    }

    /// Item covering vertical offset `y`, clamped to the last item past the end. Requires a
    /// non-empty layout.
    private func index(atY y: CGFloat) -> Int {
        var (low, high) = (0, count - 1)
        while low < high {
            let middle = (low + high + 1) / 2
            if tops[middle] <= y { low = middle } else { high = middle - 1 }
        }
        return low
    }

    private static func clamped(_ height: CGFloat) -> CGFloat {
        height.isFinite ? max(1, height) : 1
    }
}
