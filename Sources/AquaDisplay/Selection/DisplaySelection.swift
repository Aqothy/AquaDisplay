import CoreGraphics
import Foundation

/// A model-space character position inside a ``DisplayController``.
///
/// Addressing selection by `(itemID, offset)` rather than screen coordinates lets selection survive
/// virtualization, offscreen eviction, and live width changes.
public struct TextPosition: Hashable, Sendable {
    public let itemID: String
    /// UTF-16 code unit offset within the item's selectable text.
    public let offset: Int

    public init(itemID: String, offset: Int) {
        self.itemID = itemID
        self.offset = offset
    }
}

/// An active text selection or collapsed caret spanning one or more selectable items.
///
/// ``anchor`` is where the selection started and ``focus`` is the moving end. ``anchor`` may come
/// before or after ``focus`` in document order. Use ``DisplayController/orderedSelection()`` when
/// you need endpoints sorted in document order.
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

/// Snapshot of the current selection passed to custom `menuActions` providers.
public struct DisplaySelectionContext: Sendable {
    /// The selected text as Copy puts it on the pasteboard (see
    /// ``DisplayController/selectedText()``).
    public let selectedText: String
    public let selection: DisplaySelection
    public let itemIDs: [String]
    /// Deduplicated ``DisplayItem/groupID`` values in document order across selected items.
    public let groupIDs: [String]
    /// Deduplicated non-`nil` ``DisplayItem/selectionGroupID`` values in document order.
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
