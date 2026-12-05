import CoreGraphics
import Foundation

/// Edge padding in points for layouts and items.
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

/// Virtualized 1D or 2D item geometry engine owned by a ``DisplayController``.
///
/// A `DisplayLayout` maps item indices to 2D document-space `CGRect` frames, answers spatial
/// overlap and hit-test queries, tracks selectable UTF-16 spans, and computes scroll anchors across
/// incremental updates. `AquaDisplay` ships ``ListLayout`` (1D vertical list) and
/// ``WaterfallLayout`` (2D multi-column masonry).
public protocol DisplayLayout: Sendable {
    var viewportWidth: CGFloat { get }
    var contentSize: CGSize { get }
    var count: Int { get }
    var isEmpty: Bool { get }
    var ids: [String] { get }

    mutating func setViewportWidth(_ width: CGFloat)
    /// Returns whether changing the viewport width from `oldWidth` to `newWidth` requires
    /// re-preparing items.
    ///
    /// Defaults to checking whether ``constraint(forViewportWidth:)`` changed. For example,
    /// ``ListLayout`` returns `false` when resizing wider than `maxWidth + 2 * horizontalPadding`
    /// because only horizontal centering shifts.
    func invalidatesItemSizes(whenViewportWidthChangesFrom oldWidth: CGFloat, to newWidth: CGFloat)
        -> Bool

    func constraint(forViewportWidth viewportWidth: CGFloat) -> DisplaySizeConstraint

    func id(at index: Int) -> String
    func index(for id: String) -> Int?
    func size(at index: Int) -> CGSize
    func frame(forItemAt index: Int) -> CGRect
    func isSelectable(at index: Int) -> Bool
    /// Sum of selectable UTF-16 spans over `range`, used for cross-item text distances and buffer sizing.
    func selectableSpan(in range: Range<Int>) -> Int

    func indices(overlapping rect: CGRect) -> [Int]
    /// Returns the item whose frame contains `point`, or `nil` if `point` is in empty space.
    func index(at point: CGPoint) -> Int?
    /// Returns the item closest to `point`, or `nil` only when empty.
    func indexClosest(to point: CGPoint) -> Int?

    /// Replaces the entire layout contents, reusing `measured` sizes or previous sizes for matching
    /// IDs and calling `estimate(index)` for newly inserted items.
    mutating func replace(
        ids: [String], groups: [String], measured: [String: CGSize],
        selectableSpans: [Int]?, estimate: (Int) -> CGSize)
    mutating func replaceItems(
        _ range: Range<Int>, ids: [String], groups: [String],
        sizes: [CGSize], selectableSpans: [Int]?)
    /// Updates stored sizes for matching keys in `updates`, ignoring unknown IDs and non-finite heights.
    mutating func setSizes(_ updates: [String: CGSize])
    mutating func setSelectableSpan(_ span: Int, at index: Int)

    /// Captures a scroll anchor at document y-coordinate `top`.
    ///
    /// Pass `includeFallbacks: true` to record fallback IDs above the anchor in case it is removed.
    /// Pass `replacingRange` when splicing to narrow fallback capture to that range.
    func readingPlace(
        atViewportTop top: CGFloat, includeFallbacks: Bool, replacingRange: Range<Int>?
    ) -> ReadingPlace?
    func offset(for place: ReadingPlace) -> CGFloat?
    func offset(for saved: DisplaySavedPlace) -> CGFloat?
}

extension DisplayLayout {
    public var totalHeight: CGFloat { contentSize.height }

    public func invalidatesItemSizes(
        whenViewportWidthChangesFrom oldWidth: CGFloat, to newWidth: CGFloat
    ) -> Bool {
        constraint(forViewportWidth: oldWidth) != constraint(forViewportWidth: newWidth)
    }

    /// Captures a scroll anchor at `top` with fallback IDs enabled.
    public func readingPlace(atViewportTop top: CGFloat) -> ReadingPlace? {
        readingPlace(atViewportTop: top, includeFallbacks: true, replacingRange: nil)
    }
}
