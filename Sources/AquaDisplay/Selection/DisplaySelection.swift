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

public struct DisplaySelection: Hashable, Sendable {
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

public struct DisplaySelectionContext: Sendable {
    public let selectedText: String
    public let selection: DisplaySelection
    public let itemIDs: [String]
    public let groupIDs: [String]
    public let selectionGroupIDs: [String]

    public init(
        selectedText: String,
        selection: DisplaySelection,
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
