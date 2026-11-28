import CoreGraphics
import Foundation

public struct TextPosition: Hashable, Sendable {
    public let itemID: String
    public let offset: Int

    public init(itemID: String, offset: Int) {
        self.itemID = itemID
        self.offset = offset
    }
}

public struct TextSegment: Sendable {
    public let layout: TextLayout
    public let origin: CGPoint
    public let start: Int
    public let hitRect: CGRect?

    public init(layout: TextLayout, origin: CGPoint, start: Int, hitRect: CGRect? = nil) {
        self.layout = layout
        self.origin = origin
        self.start = start
        self.hitRect = hitRect
    }

    public var end: Int { start + layout.string.utf16.count }
}

public struct CanvasSelection: Hashable, Sendable {
    public var anchor: TextPosition
    public var focus: TextPosition

    public init(anchor: TextPosition, focus: TextPosition) {
        self.anchor = anchor
        self.focus = focus
    }

    public init(caret: TextPosition) {
        self.init(anchor: caret, focus: caret)
    }

    public var isEmpty: Bool { anchor == focus }
}

public struct CanvasSelectionContext: Sendable {
    public let selectedText: String
    public let selection: CanvasSelection
    public let itemIDs: [String]
    public let groupIDs: [String]
    public let selectionGroupIDs: [String]

    public init(
        selectedText: String,
        selection: CanvasSelection,
        itemIDs: [String],
        groupIDs: [String],
        selectionGroupIDs: [String]
    ) {
        self.selectedText = selectedText
        self.selection = selection
        self.itemIDs = itemIDs
        self.groupIDs = groupIDs
        self.selectionGroupIDs = selectionGroupIDs
    }
}
