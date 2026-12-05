import CoreGraphics
import Foundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// Cache key identifying the inputs used to produce a ``PreparedEntry``.
///
/// Remains valid while `contentVersion`, constraint (`width`, `maxHeight`), and
/// ``DisplayAppearance/themeVersion`` all match.
public struct LayoutKey: Hashable, Sendable {
    /// Per-item counter incremented whenever ``DisplayItem/isContentEqual(to:)`` returns `false`.
    public let contentVersion: Int
    public let width: CGFloat
    public let maxHeight: CGFloat?
    public let themeVersion: Int

    public var constraint: DisplaySizeConstraint {
        DisplaySizeConstraint(width: width, maxHeight: maxHeight)
    }

    public init(
        contentVersion: Int, width: CGFloat, maxHeight: CGFloat? = nil, themeVersion: Int
    ) {
        self.contentVersion = contentVersion
        self.width = width
        self.maxHeight = maxHeight
        self.themeVersion = themeVersion
    }

    public init(contentVersion: Int, constraint: DisplaySizeConstraint, themeVersion: Int) {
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
    /// Maximum concurrent background layout workers (defaults to `max(2, min(4, cores - 2))`).
    public var concurrency: Int
    public var scrollBehavior: ScrollBehavior

    public init(
        layout: any DisplayLayout = ListLayout(),
        laysOutItems: Bool = true,
        concurrency: Int = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount - 2)),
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
}

/// Platform accessibility motion preference helper.
@MainActor
public enum DisplayMotion {
    /// Whether the user has enabled Reduce Motion in system accessibility settings.
    public static var isReduced: Bool {
        #if os(macOS)
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
            UIAccessibility.isReduceMotionEnabled
        #endif
    }
}
