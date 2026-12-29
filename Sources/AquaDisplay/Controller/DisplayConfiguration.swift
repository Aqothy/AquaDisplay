public import CoreGraphics
import Foundation

/// Identifies what a ``PreparedEntry`` was made from: one content of an item, an item constraint,
/// and a theme version.
///
/// The controller makes keys: ``DisplayController/currentKey(forItemAt:)`` returns the key an entry
/// needs to be current. Each content gets a version that is never reused, so equal keys always
/// mean the same content.
public struct LayoutKey: Hashable, Sendable {
    /// Version of the item's content, assigned by the controller: a new value whenever the item is
    /// added or ``DisplayItem/isContentEqual(to:)`` returns `false`.
    let contentVersion: Int
    public let width: CGFloat
    public let maxHeight: CGFloat?
    public let themeVersion: Int

    public var constraint: DisplaySizeConstraint {
        DisplaySizeConstraint(width: width, maxHeight: maxHeight)
    }

    init(contentVersion: Int, width: CGFloat, maxHeight: CGFloat? = nil, themeVersion: Int) {
        self.contentVersion = contentVersion
        self.width = width
        self.maxHeight = maxHeight
        self.themeVersion = themeVersion
    }

    init(contentVersion: Int, constraint: DisplaySizeConstraint, themeVersion: Int) {
        self.contentVersion = contentVersion
        self.width = constraint.width
        self.maxHeight = constraint.maxHeight
        self.themeVersion = themeVersion
    }
}

/// A cached ``DisplayPreparedItem`` paired with its item ID and ``LayoutKey``.
public struct PreparedEntry: Sendable {
    public let itemID: String
    public let key: LayoutKey
    public let size: CGSize
    public let content: any DisplayPreparedItem

    public var height: CGFloat { size.height }

    public init(itemID: String, key: LayoutKey, content: any DisplayPreparedItem) {
        self.itemID = itemID
        self.key = key
        self.size = content.size
        self.content = content
    }
}

/// Static configuration passed when creating a ``DisplayController``.
public struct DisplayConfiguration: Sendable {
    /// Initial layout engine (defaults to ``ListLayout``). Can be swapped later via
    /// ``DisplayController/setLayout(_:)``.
    public var layout: any DisplayLayout
    /// Whether the controller runs its background layout queue to prepare and expand items.
    ///
    /// Set to `false` only in geometry-only harnesses that push pre-measured sizes directly.
    public var laysOutItems: Bool
    /// Maximum concurrent background layout workers (defaults to ``defaultConcurrency``).
    public var concurrency: Int
    /// All but two cores, which stay free for the main thread and the render server, from 2 to 4.
    public static let defaultConcurrency = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount - 2))
    public var scrollBehavior: ScrollBehavior

    public init(
        layout: any DisplayLayout = ListLayout(),
        laysOutItems: Bool = true,
        concurrency: Int = defaultConcurrency,
        scrollBehavior: ScrollBehavior = .default
    ) {
        self.layout = layout
        self.laysOutItems = laysOutItems
        self.concurrency = concurrency
        self.scrollBehavior = scrollBehavior
    }
}

/// Diagnostic counters recorded during visible item placement when `tracksPlacementMetrics` is
/// enabled on `DisplayDocumentView` or `DisplayScrollView`.
public struct DisplayPlacementMetrics: Sendable {
    /// Count of visible placements where an item had no up-to-date ``PreparedEntry`` yet.
    public var staleVisibleItems = 0
    /// Maximum width mismatch in points observed between a mounted visible item and the current
    /// layout constraint during resize.
    public var visibleWidthLag: CGFloat = 0
    /// Count of mounted visible items whose layer frame did not match the layout frame.
    public var misplacedItems = 0

    public init() {}

    /// Notes a visible item that the layout has at `height`, for a constraint of `width`.
    mutating func note(_ entry: PreparedEntry, height: CGFloat, width: CGFloat) {
        if entry.key.width != width {
            staleVisibleItems += 1
            visibleWidthLag = max(visibleWidthLag, abs(entry.key.width - width))
        }
        if entry.height != height { misplacedItems += 1 }
    }
}
