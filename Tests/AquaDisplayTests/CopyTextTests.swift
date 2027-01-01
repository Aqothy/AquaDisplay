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
        let slice = text[
            utf16.index(
                utf16.startIndex, offsetBy: range.lowerBound)..<utf16.index(
                    utf16.startIndex, offsetBy: range.upperBound)]
        return slice.replacingOccurrences(of: "\n", with: "\n\n")
    }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 20)
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext,
        previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        TestTextItem(id: id, text: text).prepare(for: constraint, context: context, previous: previous)
    }
}

/// An unparsed Markdown document, its source longer than its text.
private struct DocumentPlaceholder: ExpandableDisplayItem, SelectableDisplayItem, Equatable {
    let id: String
    let parts: [TestTextItem]

    init(id: String, parts: [TestTextItem]) {
        self.id = id
        self.parts = parts
    }

    init(id: String, heading: String, paragraphs: [String]) {
        self.init(
            id: id,
            parts: [TestTextItem(id: "\(id)#h", text: heading, groupID: id)]
                + paragraphs.enumerated().map {
                    TestTextItem(id: "\(id)#\($0)", text: $1, groupID: id, copyBreak: .paragraph)
                })
    }

    private var source: String { "# " + parts.map(\.text).joined(separator: "\n\n") }

    func expand(context: DisplayContext) -> [any DisplayItem] { parts }
    func selectableUTF16Length(context: DisplayContext) -> Int? { source.utf16.count }
    func selectableText(context: DisplayContext) -> String? { source }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 80)
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext,
        previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        EmptyPreparedItem(width: constraint.width, height: 80)
    }
}

@MainActor
struct CopyTextTests {
    private func makeController(_ items: [any DisplayItem]) -> DisplayController {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setItems(items)
        return controller
    }

    /// What an app doesn't let the reader select is in no text either, also before it is expanded.
    @Test func aPlaceholderThatCannotBeSelectedHasNoText() {
        struct Steps: ExpandableDisplayItem {
            let id = "steps"
            func isContentEqual(to other: any DisplayItem) -> Bool { true }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize { .zero }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem { EmptyPreparedItem(width: 0, height: 0) }
            func expand(context: DisplayContext) -> [any DisplayItem] { [TestTextItem(id: "step", text: "hidden")] }
        }
        let controller = DisplayController()
        controller.setItems([TestTextItem(id: "a", text: "one"), Steps(), TestTextItem(id: "b", text: "two")])
        let (start, end) = (TextPosition(itemID: "a", offset: 0), TextPosition(itemID: "b", offset: 3))
        #expect(controller.text(from: start, to: end) == "one\ntwo")
    }

    @Test func copyingSetsParagraphsApartWithBlankLinesLikeChrome() {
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
        // A blank line follows a paragraph and a line break any other block, as Chrome copies a
        // `<p>`, `<h1>`, `<ul>` and `<pre>`; an item without selectable text adds nothing.
        #expect(
            controller.selectedText()
                == "Title\nFirst paragraph.\n\nSecond paragraph.\n\n• one\n• two\nlet x = 1\nDone.")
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

    @Test func copyStartingAtTheEndOfAParagraphTakesOneLineBreak() {
        // Chrome emits nothing for a block until it has copied text, then a line break entering
        // the next block.
        let controller = makeController([
            TestTextItem(id: "a", text: "One", copyBreak: .paragraph), TestTextItem(id: "b", text: "Two"),
        ])
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: "a", offset: 3), focus: TextPosition(itemID: "b", offset: 2)))
        #expect(controller.selectedText() == "\nTw")
    }

    @Test func emptyItemsCopyNothing() {
        // As Chrome copies `<div>One</div><div></div><div>Two</div>` and the same with `<p>`.
        for copyBreak in [CopyBreak.line, .paragraph] {
            let controller = makeController([
                TestTextItem(id: "a", text: "One", copyBreak: copyBreak),
                TestTextItem(id: "e", text: "", copyBreak: copyBreak),
                TestTextItem(id: "b", text: "Two", copyBreak: copyBreak),
            ])
            controller.selectAll()
            #expect(controller.selectedText() == (copyBreak == .line ? "One\nTwo" : "One\n\nTwo"))
        }
    }

    @Test func anUnexpandedPlaceholderCopiesAsItsItems() {
        let document = DocumentPlaceholder(id: "d", heading: "Title", paragraphs: ["First.", "Second."])
        let before = [TestTextItem(id: "c", text: "let x = 1")]
        let after = [TestTextItem(id: "z", text: "Done.", copyBreak: .paragraph)]
        let unexpanded = makeController(before + [document] + after)
        let expanded = makeController(before + document.expand(context: unexpanded.context) + after)
        unexpanded.selectAll()
        expanded.selectAll()
        #expect(unexpanded.selectedText() == "let x = 1\nTitle\nFirst.\n\nSecond.\n\nDone.")
        #expect(unexpanded.selectedText() == expanded.selectedText())
        // From inside the item before it to inside the item after it.
        for controller in [unexpanded, expanded] {
            controller.setSelection(
                DisplaySelection(
                    anchor: TextPosition(itemID: "c", offset: 4), focus: TextPosition(itemID: "z", offset: 2)))
        }
        #expect(unexpanded.selectedText() == "x = 1\nTitle\nFirst.\n\nSecond.\n\nDo")
        #expect(unexpanded.selectedText() == expanded.selectedText())
    }

    @Test func parallelUnexpandedPlaceholdersCopyIdenticallyToExpanded() {
        let placeholders: [DocumentPlaceholder] = (0..<6).map { i in
            DocumentPlaceholder(id: "d\(i)", heading: "Title \(i)", paragraphs: ["First \(i).", "Second \(i)."])
        }
        let unexpanded = makeController(placeholders)
        let expanded = makeController(placeholders.flatMap { $0.expand(context: unexpanded.context) })
        unexpanded.selectAll()
        expanded.selectAll()
        #expect(unexpanded.selectedText() == expanded.selectedText())
        #expect(unexpanded.selectedText().contains("First 3.\n\nSecond 3.\n\nTitle 4"))
    }

    @Test func placeholdersWithEmptyPartsOrLineBreaksCopyIdenticallyToExpanded() {
        var rng = TestRNG(seed: 0xC091_A550)
        let texts = ["", "a", "ab", "\n", "a\n", "\na", "\n\n", "line\ntwo"]
        for trial in 0..<250 {
            let documents = (0..<rng.int(in: 1..<6)).map { d in
                DocumentPlaceholder(
                    id: "d\(d)",
                    parts: (0..<rng.int(in: 1..<5)).map {
                        TestTextItem(
                            id: "d\(d)#\($0)", text: rng.pick(texts), groupID: "d\(d)",
                            copyBreak: rng.chance(50) ? .paragraph : .line)
                    })
            }
            let unexpanded = makeController(documents.flatMap { rng.chance(50) ? [$0] : $0.parts as [any DisplayItem] })
            let expanded = makeController(documents.flatMap(\.parts))
            unexpanded.selectAll()
            expanded.selectAll()
            #expect(unexpanded.selectedText() == expanded.selectedText(), "trial \(trial)")
        }
    }
}
