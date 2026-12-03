import CoreGraphics
import Foundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

public struct LayoutKey: Hashable, Sendable {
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

public struct DisplayConfiguration: Sendable {
    public var layout: any DisplayLayout
    public var laysOutItems: Bool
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

public struct DisplayPlacementMetrics: Sendable {
    public var staleVisibleItems = 0
    public var visibleWidthLag: CGFloat = 0
    public var misplacedItems = 0

    public init() {}
}

@MainActor
public enum DisplayMotion {
    public static var isReduced: Bool {
        #if os(macOS)
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
            UIAccessibility.isReduceMotionEnabled
        #endif
    }
}
