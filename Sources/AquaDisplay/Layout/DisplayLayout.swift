import CoreGraphics
import Foundation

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

public struct DisplaySizeConstraint: Hashable, Sendable {
    public var width: CGFloat
    public var maxHeight: CGFloat?

    public init(width: CGFloat, maxHeight: CGFloat? = nil) {
        self.width = max(0, width)
        self.maxHeight = maxHeight
    }
}

public protocol DisplayLayout: Sendable {
    var viewportWidth: CGFloat { get }
    var contentSize: CGSize { get }
    var count: Int { get }
    var isEmpty: Bool { get }
    var ids: [String] { get }

    mutating func setViewportWidth(_ width: CGFloat)
    func invalidatesItemSizes(whenViewportWidthChangesFrom oldWidth: CGFloat, to newWidth: CGFloat)
        -> Bool

    func constraint(forViewportWidth viewportWidth: CGFloat) -> DisplaySizeConstraint

    func id(at index: Int) -> String
    func index(for id: String) -> Int?
    func size(at index: Int) -> CGSize
    func frame(forItemAt index: Int) -> CGRect
    func isSelectable(at index: Int) -> Bool
    func selectableSpan(in range: Range<Int>) -> Int

    func indices(overlapping rect: CGRect) -> [Int]
    func index(at point: CGPoint) -> Int?
    func indexClosest(to point: CGPoint) -> Int?

    mutating func replace(
        ids: [String], groups: [String], measured: [String: CGSize],
        selectableSpans: [Int]?, estimate: (Int) -> CGSize)
    mutating func replaceItems(
        _ range: Range<Int>, ids: [String], groups: [String],
        sizes: [CGSize], selectableSpans: [Int]?)
    mutating func setSizes(_ updates: [String: CGSize])
    mutating func setSelectableSpan(_ span: Int, at index: Int)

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

    public func readingPlace(atViewportTop top: CGFloat) -> ReadingPlace? {
        readingPlace(atViewportTop: top, includeFallbacks: true, replacingRange: nil)
    }
}
