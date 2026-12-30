public import CoreGraphics
import Foundation

/// Edge padding in points for layouts and items.
///
/// ``leading`` is the left edge and ``trailing`` the right one, also in an interface from right to left.
public struct DisplayEdgeInsets: Equatable, Hashable, Sendable {
    public var top: CGFloat
    public var leading: CGFloat
    public var bottom: CGFloat
    public var trailing: CGFloat

    public init(top: CGFloat = 0, leading: CGFloat = 0, bottom: CGFloat = 0, trailing: CGFloat = 0) {
        self.top = top
        self.leading = leading
        self.bottom = bottom
        self.trailing = trailing
    }

    public init(all inset: CGFloat) {
        self.top = inset
        self.leading = inset
        self.bottom = inset
        self.trailing = inset
    }

    public init(horizontal: CGFloat = 0, vertical: CGFloat = 0) {
        self.top = vertical
        self.leading = horizontal
        self.bottom = vertical
        self.trailing = horizontal
    }

    public static let zero = DisplayEdgeInsets()
}

/// Sizing constraint passed to ``DisplayItem/estimatedSize(for:context:)`` and
/// ``DisplayItem/prepare(for:context:previous:)``.
public struct DisplaySizeConstraint: Hashable, Sendable {
    public var width: CGFloat
    /// Optional maximum height in points, or `nil` when height is unconstrained.
    public var maxHeight: CGFloat?

    /// Creates a size constraint, clamping negative `width` values to `0`.
    public init(width: CGFloat, maxHeight: CGFloat? = nil) {
        self.width = max(0, width)
        self.maxHeight = maxHeight
    }
}

/// Item geometry for a ``DisplayController``: maps item sizes to document-space frames and answers
/// spatial queries.
///
/// A layout only sees sizes by item index; the controller owns item identity, grouping, selection,
/// and scroll anchoring, so a custom layout implements placement and lookup and nothing else.
/// `AquaDisplay` ships ``ListLayout``, a single vertical column.
///
/// Layouts are value types the controller mutates in place. Frames must lie within
/// ``contentSize`` and keep the same index order as the sizes the controller passed in.
public protocol DisplayLayout: Sendable {
    /// Number of items whose sizes the layout holds.
    var count: Int { get }
    /// Total document size in points.
    var contentSize: CGSize { get }

    /// Size constraint items are prepared against when the viewport is `viewportWidth` points wide.
    func constraint(forViewportWidth viewportWidth: CGFloat) -> DisplaySizeConstraint
    /// Returns whether changing the viewport width from `oldWidth` to `newWidth` requires
    /// re-preparing items.
    ///
    /// Defaults to checking whether ``constraint(forViewportWidth:)`` changed. For example,
    /// ``ListLayout`` returns `false` when resizing wider than `maxWidth + 2 * horizontalPadding`
    /// because only horizontal centering shifts.
    func invalidatesItemSizes(whenViewportWidthChangesFrom oldWidth: CGFloat, to newWidth: CGFloat)
        -> Bool
    mutating func setViewportWidth(_ width: CGFloat)

    /// Replaces the sizes in `range` with `sizes`, which may have a different count (insert,
    /// delete, append, or `0..<count` to replace everything).
    mutating func replaceSizes(in range: Range<Int>, with sizes: [CGSize])
    /// Updates sizes at existing indices.
    ///
    /// The default implementation calls ``replaceSizes(in:with:)`` once per update; override it when
    /// a batch can be applied more cheaply.
    mutating func setSizes(_ updates: [(index: Int, size: CGSize)])
    /// The size last set for the item at `index`, after any clamping the layout applies.
    func size(at index: Int) -> CGSize

    func frame(forItemAt index: Int) -> CGRect
    /// Indices of items whose frames intersect `rect`, in ascending order.
    func indices(overlapping rect: CGRect) -> [Int]
    /// Returns the item whose frame contains `point`, or `nil` if `point` is in empty space.
    ///
    /// The default implementation filters ``indices(overlapping:)`` around `point`.
    func index(at point: CGPoint) -> Int?
    /// Returns the item closest to `point`, or `nil` only when empty.
    func indexClosest(to point: CGPoint) -> Int?
}

extension DisplayLayout {
    var totalHeight: CGFloat { contentSize.height }

    public func invalidatesItemSizes(
        whenViewportWidthChangesFrom oldWidth: CGFloat, to newWidth: CGFloat
    ) -> Bool {
        constraint(forViewportWidth: oldWidth) != constraint(forViewportWidth: newWidth)
    }

    public mutating func setSizes(_ updates: [(index: Int, size: CGSize)]) {
        for update in updates {
            replaceSizes(in: update.index..<(update.index + 1), with: [update.size])
        }
    }

    public func index(at point: CGPoint) -> Int? {
        indices(overlapping: CGRect(origin: point, size: CGSize(width: 1, height: 1)))
            .first { frame(forItemAt: $0).contains(point) }
    }
}
