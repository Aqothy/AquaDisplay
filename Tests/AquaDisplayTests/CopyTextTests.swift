import CoreGraphics
import Foundation
import Testing

@testable import AquaDisplay

/// An item whose line breaks separate paragraphs, as a message of several Markdown paragraphs.
private struct ParagraphsItem: SelectableDisplayItem, Equatable {
    let id: String
    let text: String

    var copyBreak: CopyBreak { .paragraph }

    func selectableUTF16Length(context: DisplayContext) -> Int? { text.utf16.count }
    func selectableText(context: DisplayContext) -> String? { text }

    func copiedText(_ range: Range<Int>, of text: String, context: DisplayContext) -> String {
        let utf16 = text.utf16
        let slice = text[utf16.index(utf16.startIndex, offsetBy: range.lowerBound)..<utf16.index(
            utf16.startIndex, offsetBy: range.upperBound)]
        return slice.replacingOccurrences(of: "\n", with: "\n\n")
    }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 20)
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: (any DisplayPreparedItem)?
    ) -> any DisplayPreparedItem {
        TestTextItem(id: id, text: text).prepare(for: constraint, context: context, previous: previous)
    }
}

@MainActor
struct CopyTextTests {
    private func makeController(_ items: [any DisplayItem]) -> DisplayController {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setItems(items)
        return controller
    }

    @Test func copyingSetsParagraphsApartWithBlankLinesLikeABrowser() {
        let controller = makeController([
            TestTextItem(id: "h", text: "Title"),
            TestTextItem(id: "p1", text: "First paragraph.", copyBreak: .paragraph),
            TestTextItem(id: "p2", text: "Second paragraph.", copyBreak: .paragraph),
            TestTextItem(id: "l", text: "• one\n• two"),
            TestTextItem(id: "c", text: "let x = 1"),
            TestTextItem(id: "tool", text: "Tool card", isSelectable: false),
            TestTextItem(id: "p3", text: "Done.", copyBreak: .paragraph),
        ])
        controller.selectAll()
        // A heading next to a paragraph takes the paragraph's blank line; two blocks take a line
        // break; an item without selectable text adds nothing.
        #expect(
            controller.selectedText()
                == "Title\n\nFirst paragraph.\n\nSecond paragraph.\n\n• one\n• two\nlet x = 1\n\nDone.")
        // UIKit's text input counts positions in the text with one break per item.
        #expect(
            controller.text(from: TextPosition(itemID: "h", offset: 0), to: TextPosition(itemID: "p3", offset: 5))
                == "Title\nFirst paragraph.\nSecond paragraph.\n• one\n• two\nlet x = 1\nDone.")
    }

    @Test func itemsCopyTheirOwnParagraphs() {
        let controller = makeController([
            ParagraphsItem(id: "m", text: "One\nTwo\nThree"), TestTextItem(id: "n", text: "Next"),
        ])
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "m", offset: 1), focus: TextPosition(itemID: "n", offset: 2)))
        #expect(controller.selectedText() == "ne\n\nTwo\n\nThree\n\nNe")
        #expect(controller.selectionContext()?.selectedText == controller.selectedText())
        // A selection inside one item copies only that item's slice.
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "m", offset: 5), focus: TextPosition(itemID: "m", offset: 9)))
        #expect(controller.selectedText() == "wo\n\nT")
    }
}
