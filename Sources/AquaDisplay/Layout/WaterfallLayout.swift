public import CoreGraphics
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
    public private(set) var columnCount = 1
    public private(set) var columnWidth: CGFloat = 0
    public private(set) var contentSize: CGSize = .zero

    private var sizes: [CGSize] = []
    private var frames: [CGRect] = []
    private var prefixMaxBottom: [CGFloat] = []
    private var columnBottoms: [CGFloat] = []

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

    public var count: Int { sizes.count }
    public func size(at index: Int) -> CGSize { sizes[index] }
    public func frame(forItemAt index: Int) -> CGRect { frames[index] }

    /// Computes the resolved `(count, width)` column metrics for `viewportWidth`.
    public func columnMetrics(for viewportWidth: CGFloat) -> (count: Int, width: CGFloat) {
        let available =
            viewportWidth.isFinite ? max(0, viewportWidth - insets.leading - insets.trailing) : 0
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
        let clamped = width.isFinite ? max(0, width) : 0
        let metrics = columnMetrics(for: clamped)
        viewportWidth = clamped
        guard metrics.count != columnCount || metrics.width != columnWidth || frames.count != sizes.count
        else {
            contentSize.width = clamped
            return
        }
        columnCount = metrics.count
        columnWidth = metrics.width
        rebuildFrames()
    }

    public mutating func replaceSizes(in range: Range<Int>, with newSizes: [CGSize]) {
        let clamped = newSizes.map(Self.clamped)
        if range.isEmpty, range.lowerBound == sizes.count {
            let start = sizes.count
            sizes.append(contentsOf: clamped)
            appendFrames(from: start)
            return
        }
        if clamped.count == range.count, sizes[range].elementsEqual(clamped) { return }
        sizes.replaceSubrange(range, with: clamped)
        rebuildFrames(from: range.lowerBound)
    }

    public mutating func setSizes(_ updates: [(index: Int, size: CGSize)]) {
        var firstChanged = sizes.count
        for update in updates {
            let clamped = Self.clamped(update.size)
            if sizes[update.index] != clamped {
                sizes[update.index] = clamped
                if update.index < firstChanged { firstChanged = update.index }
            }
        }
        if firstChanged < sizes.count { rebuildFrames(from: firstChanged) }
    }

    public func indices(overlapping rect: CGRect) -> [Int] {
        guard !frames.isEmpty, !rect.isNull, !rect.isEmpty else { return [] }
        // Read bounds once: `CGRect.minY`/`maxY` call into CoreGraphics on every search probe.
        let minY = rect.minY
        let lower = firstIndex { prefixMaxBottom[$0] > minY }
        guard lower < frames.count else { return [] }
        let maxY = rect.maxY
        let upper = firstIndex { frames[$0].minY >= maxY }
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
        let lower = firstIndex { prefixMaxBottom[$0] > point.y }
        guard lower < frames.count else { return nil }
        let upper = firstIndex { frames[$0].minY > point.y }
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
        let upper = firstIndex { frames[$0].minY >= point.y }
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

        func considerNearestPerColumn(from start: Int, step: Int) {
            var seen = [Bool](repeating: false, count: colCount)
            var remaining = colCount
            var i = start
            while i >= 0, i < frames.count, remaining > 0 {
                let c = column(of: i)
                if !seen[c] {
                    seen[c] = true
                    remaining -= 1
                    consider(i)
                }
                i += step
            }
        }
        considerNearestPerColumn(from: upper - 1, step: -1)
        considerNearestPerColumn(from: upper, step: 1)
        return bestIdx
    }

    /// Binary-searches `frames.indices` for the first index where monotonic `isPast` holds.
    private func firstIndex(where isPast: (Int) -> Bool) -> Int {
        var lo = 0
        var hi = frames.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if isPast(mid) {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        return lo
    }

    private mutating func rebuildFrames(from start: Int) {
        let colCount = max(1, columnCount)
        let stride = columnWidth + columnSpacing
        guard start > 0, start <= frames.count, !sizes.isEmpty,
            columnBottoms.count == colCount,
            colCount == 1 || stride > 0
        else {
            rebuildFrames()
            return
        }
        // Cards before `start` keep their frames; recover each column's bottom from the last card
        // placed in that column prior to `start`.
        columnBottoms = [CGFloat](repeating: insets.top, count: colCount)
        var seen = [Bool](repeating: false, count: colCount)
        var remaining = colCount
        var i = start - 1
        while i >= 0, remaining > 0 {
            let col =
                colCount == 1
                ? 0
                : min(colCount - 1, max(0, Int(((frames[i].minX - insets.leading) / stride).rounded())))
            if !seen[col] {
                seen[col] = true
                remaining -= 1
                columnBottoms[col] = frames[i].maxY + rowSpacing
            }
            i -= 1
        }
        frames.removeSubrange(start..<frames.count)
        prefixMaxBottom.removeSubrange(start..<prefixMaxBottom.count)
        appendFrames(from: start)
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
        guard !sizes.isEmpty else {
            contentSize = CGSize(width: viewportWidth, height: insets.top + insets.bottom)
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
