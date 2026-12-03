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

public enum CanvasFill: Hashable, Sendable {
    case accentSurface
    case surfaceBackground
    case surfaceBorder
    case inlineCodeBackground
    case warning
    case error
    case separator
    case rgba(red: Float, green: Float, blue: Float, alpha: Float)

    public func resolve(with palette: TextPalette) -> CGColor {
        switch self {
        case .accentSurface: palette.accentSurface
        case .surfaceBackground: palette.surfaceBackground
        case .surfaceBorder: palette.surfaceBorder
        case .inlineCodeBackground: palette.inlineCodeBackground
        case .warning: palette.warning
        case .error: palette.error
        case .separator: palette.separator
        case .rgba(let r, let g, let b, let a):
            CGColor(srgbRed: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(a))
        }
    }
}

public struct CanvasBackgroundShape: Equatable, Sendable {
    public var frame: CGRect
    public var fill: CanvasFill
    public var cornerRadius: CGFloat
    public var borderWidth: CGFloat
    public var borderColor: CanvasFill?

    public init(
        frame: CGRect,
        fill: CanvasFill,
        cornerRadius: CGFloat = 0,
        borderWidth: CGFloat = 0,
        borderColor: CanvasFill? = nil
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
    func estimatedHeight(width: CGFloat, style: TextStyle) -> CGFloat
    func prepare(width: CGFloat, style: TextStyle, previous: (any CanvasPreparedItem)?)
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
    func selectableUTF16Length(style: TextStyle) -> Int?
    func selectableText(style: TextStyle) -> String?
}

extension SelectableCanvasItem {
    public var isSelectable: Bool { true }
}

public protocol ExpandableCanvasItem: CanvasItem {
    func expand(style: TextStyle) -> [any CanvasItem]
    func renderedSelectableText(style: TextStyle) -> String?
}

extension ExpandableCanvasItem {
    public func renderedSelectableText(style: TextStyle) -> String? { nil }
}

public protocol AccessibleCanvasItem: CanvasItem {
    func accessibilityDescriptor(style: TextStyle) -> CanvasAccessibilityDescriptor?
}
