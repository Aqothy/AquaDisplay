public import CoreGraphics
import Foundation

/// Edge padding in points.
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
