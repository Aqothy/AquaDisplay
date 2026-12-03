public import AquaText
import CoreGraphics
import Foundation

public struct CanvasMenu: Sendable {
    public struct Item: Sendable {
        public let title: String
        public var systemImage: String?
        public var action: (@MainActor @Sendable () -> Void)?
        public var children: [Item]

        public init(
            title: String,
            systemImage: String? = nil,
            action: (@MainActor @Sendable () -> Void)? = nil,
            children: [Item] = []
        ) {
            self.title = title
            self.systemImage = systemImage
            self.action = action
            self.children = children
        }
    }

    public let items: [Item]

    public init(items: [Item]) {
        self.items = items
    }
}

public struct CanvasMenuAction {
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

public struct CanvasAccessory: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case copy(text: String, label: String)
        case lazyCopy(id: String, label: String)
        case menu(id: String, systemImage: String, label: String)
    }

    public let kind: Kind
    public let frame: CGRect

    public static let defaultSize: CGFloat = 24

    public init(kind: Kind, frame: CGRect) {
        self.kind = kind
        self.frame = frame
    }
}

public struct CanvasBackgroundShape: Equatable, Sendable {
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

public struct CanvasScrollableRegion: Sendable {
    public let content: any CanvasPreparedItem
    public let frame: CGRect
    public let contentWidth: CGFloat

    public init(content: any CanvasPreparedItem, frame: CGRect, contentWidth: CGFloat) {
        self.content = content
        self.frame = frame
        self.contentWidth = contentWidth
    }
}

public struct CanvasAccessibilityDescriptor: Equatable, Sendable {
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

public protocol CanvasItem: Sendable {
    var id: String { get }
    var groupID: String { get }
    var selectionGroupID: String? { get }
    func isContentEqual(to other: any CanvasItem) -> Bool
    func estimatedHeight(width: CGFloat, context: DisplayContext) -> CGFloat
    func prepare(width: CGFloat, context: DisplayContext, previous: (any CanvasPreparedItem)?)
        -> any CanvasPreparedItem
}

extension CanvasItem {
    public var groupID: String { id }
    public var selectionGroupID: String? { nil }
}

extension CanvasItem where Self: Equatable {
    public func isContentEqual(to other: any CanvasItem) -> Bool {
        guard let other = other as? Self else { return false }
        return self == other
    }
}

public protocol SelectableCanvasItem: CanvasItem {
    var isSelectable: Bool { get }
    func selectableUTF16Length(context: DisplayContext) -> Int?
    func selectableText(context: DisplayContext) -> String?
}

extension SelectableCanvasItem {
    public var isSelectable: Bool { true }
}

public protocol ExpandableCanvasItem: CanvasItem {
    func expand(context: DisplayContext) -> [any CanvasItem]
    func renderedSelectableText(context: DisplayContext) -> String?
}

extension ExpandableCanvasItem {
    public func renderedSelectableText(context: DisplayContext) -> String? { nil }
}

public protocol AccessibleCanvasItem: CanvasItem {
    func accessibilityDescriptor(context: DisplayContext) -> CanvasAccessibilityDescriptor?
}
