public import AquaText
import CoreGraphics
import Foundation

#if os(macOS)
    public import AppKit
    public typealias DisplayPlatformView = NSView
    public typealias DisplayPlatformScrollView = NSScrollView
#else
    public import UIKit
    public typealias DisplayPlatformView = UIView
    public typealias DisplayPlatformScrollView = UIScrollView
#endif

public struct DisplayMenuAction {
    public let title: String
    public let systemImage: String?
    public let action: @MainActor () -> Void

    public init(title: String, systemImage: String? = nil, action: @escaping @MainActor () -> Void)
    {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }
}

public struct DisplayOverlaySlot: Sendable {
    public let id: String
    public let reuseIdentifier: String
    public let frame: CGRect
    public let payload: any Sendable

    public init(id: String, reuseIdentifier: String, frame: CGRect, payload: any Sendable) {
        self.id = id
        self.reuseIdentifier = reuseIdentifier
        self.frame = frame
        self.payload = payload
    }
}

@MainActor
public protocol DisplayOverlayProvider: AnyObject {
    func makeOverlayView(reuseIdentifier: String) -> DisplayPlatformView
    func configureOverlayView(_ view: DisplayPlatformView, for slot: DisplayOverlaySlot)
    func prepareOverlayViewForReuse(_ view: DisplayPlatformView, reuseIdentifier: String)
}

extension DisplayOverlayProvider {
    public func prepareOverlayViewForReuse(_ view: DisplayPlatformView, reuseIdentifier: String) {}
}

public struct DisplayBackgroundShape: Equatable, Sendable {
    public var frame: CGRect
    public var fill: TextColor
    public var cornerRadius: CGFloat
    public var borderWidth: CGFloat
    public var borderColor: TextColor?

    public init(
        frame: CGRect,
        fill: TextColor,
        cornerRadius: CGFloat = 0,
        borderWidth: CGFloat = 0,
        borderColor: TextColor? = nil
    ) {
        self.frame = frame
        self.fill = fill
        self.cornerRadius = cornerRadius
        self.borderWidth = borderWidth
        self.borderColor = borderColor
    }
}

public struct DisplayScrollableRegion: Sendable {
    public let content: any DisplayPreparedItem
    public let frame: CGRect
    public let contentWidth: CGFloat

    public init(content: any DisplayPreparedItem, frame: CGRect, contentWidth: CGFloat) {
        self.content = content
        self.frame = frame
        self.contentWidth = contentWidth
    }
}

public struct DisplayAccessibilityDescriptor: Equatable, Sendable {
    public enum Role: Equatable, Sendable {
        case staticText
        case disclosure(isExpanded: Bool)
    }

    public let label: String
    public let role: Role

    public init(label: String, role: Role = .staticText) {
        self.label = label
        self.role = role
    }
}

public protocol DisplayItem: Sendable {
    var id: String { get }
    var groupID: String { get }
    var selectionGroupID: String? { get }
    func isContentEqual(to other: any DisplayItem) -> Bool
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext,
        previous: (any DisplayPreparedItem)?
    ) -> any DisplayPreparedItem
}

extension DisplayItem {
    public var groupID: String { id }
    public var selectionGroupID: String? { nil }
}

extension DisplayItem where Self: Equatable {
    public func isContentEqual(to other: any DisplayItem) -> Bool {
        guard let other = other as? Self else { return false }
        return self == other
    }
}

public protocol SelectableDisplayItem: DisplayItem {
    var isSelectable: Bool { get }
    func selectableUTF16Length(context: DisplayContext) -> Int?
    func selectableText(context: DisplayContext) -> String?
}

extension SelectableDisplayItem {
    public var isSelectable: Bool { true }
}

public protocol ExpandableDisplayItem: DisplayItem {
    func expand(context: DisplayContext) -> [any DisplayItem]
    func renderedSelectableText(context: DisplayContext) -> String?
}

extension ExpandableDisplayItem {
    public func renderedSelectableText(context: DisplayContext) -> String? { nil }
}

public protocol AccessibleDisplayItem: DisplayItem {
    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor?
}
