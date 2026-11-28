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
    public let styleVersion: Int

    public init(contentVersion: Int, width: CGFloat, styleVersion: Int) {
        self.contentVersion = contentVersion
        self.width = width
        self.styleVersion = styleVersion
    }
}

public struct PreparedEntry: Sendable {
    public let itemID: String
    public let key: LayoutKey
    public let height: CGFloat
    public let content: any CanvasPreparedItem

    public init(itemID: String, key: LayoutKey, content: any CanvasPreparedItem) {
        self.itemID = itemID
        self.key = key
        self.height = content.height
        self.content = content
    }
}

public struct CanvasConfiguration: Sendable {
    public var laysOutItems: Bool
    public var concurrency: Int
    public var scrollBehavior: ScrollBehavior

    public init(
        laysOutItems: Bool = true,
        concurrency: Int = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount - 2)),
        scrollBehavior: ScrollBehavior = .default
    ) {
        self.laysOutItems = laysOutItems
        self.concurrency = concurrency
        self.scrollBehavior = scrollBehavior
    }
}

public struct CanvasPlacementMetrics: Sendable {
    public var staleVisibleItems = 0
    public var visibleWidthLag: CGFloat = 0
    public var misplacedItems = 0

    public init() {}
}

@MainActor
public enum CanvasMotion {
    public static var isReduced: Bool {
        #if os(macOS)
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
            UIAccessibility.isReduceMotionEnabled
        #endif
    }
}
