import CoreGraphics
import Foundation
import Testing

import AquaText
@testable import AquaDisplay

@MainActor
struct SelectionEditTests {
    private func makeController(_ items: [any DisplayItem]) -> (DisplayController, FakeDisplayHost) {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                laysOutItems: false, scrollBehavior: ScrollBehavior(anchorEdge: .top, pinsToEnd: false)))
        let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 500, height: 400)))
        controller.setItems(items)
        controller.attach(host)
        return (controller, host)
    }

    private func select(
        _ controller: DisplayController, _ anchor: (String, Int), _ focus: (String, Int)
    ) {
        controller.setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: anchor.0, offset: anchor.1),
                focus: TextPosition(itemID: focus.0, offset: focus.1)))
    }

    @Test func streamingOutsideTheSelectionLeavesTheHostAlone() {
        let (controller, host) = makeController([TestTextItem(id: "a", text: "Alpha beta gamma")])
        select(controller, ("a", 6), ("a", 10))
        controller.updateItems([(0, TestTextItem(id: "a", text: "Alpha beta gamma delta"))])
        #expect(controller.selectedText() == "beta")
        #expect(host.selectedTextWillChangeCount == 0)
    }

    @Test func textStreamedAfterTheSelectionStaysUnselected() {
        // As in a text view or browser, where text appended after a selection is not selected.
        let rows = [
            TestTextItem(id: "m0", text: "Para one", groupID: "m"),
            TestTextItem(id: "m1", text: "Para two", groupID: "m"),
        ]
        let (controller, host) = makeController(rows)
        select(controller, ("m0", 5), ("m1", 8))
        controller.updateItems([(1, TestTextItem(id: "m1", text: "Para two done", groupID: "m"))])
        controller.replaceItems(2..<2, with: [TestTextItem(id: "m2", text: "Para three", groupID: "m")])
        #expect(controller.selectedText() == "one\nPara two")
        controller.selectAll()
        controller.updateItems([(2, TestTextItem(id: "m2", text: "Para three and", groupID: "m"))])
        #expect(controller.selectedText() == "Para one\nPara two done\nPara three")
        #expect(host.selectedTextWillChangeCount == 0)
    }

    @Test func aBatchTellsTheHostOnce() {
        let (controller, host) = makeController([TestTextItem(id: "a", text: "Alpha beta")])
        select(controller, ("a", 10), ("a", 6))  // Backward: the anchor is the end.
        controller.updating {
            controller.updateItems([(0, TestTextItem(id: "a", text: "Alpha bxeta"))])
            controller.updateItems([(0, TestTextItem(id: "a", text: "Alpha bxyeta"))])
            #expect(host.selectedTextDidChangeCount == 0, "did waits for the batch")
        }
        #expect(controller.selectedText() == "bxyeta")
        #expect(controller.selection?.anchor == TextPosition(itemID: "a", offset: 12))
        #expect(host.selectedTextWillChangeCount == 1)
        #expect(host.selectedTextDidChangeCount == 1)
    }

    @Test func insertingInsideTheSelectionNotifiesButInsertingOutsideDoesNot() {
        let (controller, host) = makeController([
            TestTextItem(id: "a", text: "One"), TestTextItem(id: "b", text: "Two"),
            TestTextItem(id: "c", text: "Three"),
        ])
        select(controller, ("a", 0), ("b", 3))
        controller.replaceItems(0..<0, with: [TestTextItem(id: "x", text: "Before")])
        controller.replaceItems(4..<4, with: [TestTextItem(id: "y", text: "After")])
        #expect(host.selectedTextWillChangeCount == 0)

        controller.replaceItems(2..<2, with: [TestTextItem(id: "z", text: "Inside")])
        #expect(controller.selectedText() == "One\nInside\nTwo")
        #expect(host.selectedTextWillChangeCount == 1)

        controller.setItems(controller.items.compactMap { $0 as? TestTextItem }.filter { $0.id != "x" })
        #expect(host.selectedTextWillChangeCount == 1, "a shifted but unchanged span is not a change")
    }

    @Test func mutationsThatKeepTheSelectedTextDoNotNotify() {
        let (controller, host) = makeController([
            TestTextItem(id: "a", text: "One"), TestTextItem(id: "b", text: "Two"),
            TestTextItem(id: "c", text: "Three"),
        ])
        select(controller, ("a", 1), ("c", 2))
        controller.replaceItems(1..<1, with: [TestTextItem(id: "n", text: "Hidden", isSelectable: false)])
        controller.replaceItems(2..<3, with: [TestTextItem(id: "b2", text: "Two")])
        controller.updateItems([(3, TestTextItem(id: "c", text: "Thxee"))])
        controller.updateItems([(1, TestTextItem(id: "n", text: "Still hidden", isSelectable: false))])
        #expect(controller.selectedText() == "ne\nTwo\nTh")
        #expect(host.selectedTextWillChangeCount == 0)

        controller.updateItems([(1, TestTextItem(id: "n", text: "Shown"))])
        #expect(controller.selectedText() == "ne\nShown\nTwo\nTh")
        #expect(host.selectedTextWillChangeCount == 1)
    }

    @Test func splittingTextInsideTheSelectionDoesNotNotify() {
        let (controller, host) = makeController(
            [
                TestTextItem(id: "a", text: "One\nTwo", groupID: "m"),
                TestTextItem(id: "b", text: "Three\nFour", groupID: "m"),
            ])
        select(controller, ("a", 5), ("b", 10))
        // Both halves get new IDs: the endpoints remap to the same text.
        controller.replaceItems(
            0..<1,
            with: [
                TestTextItem(id: "a1", text: "One", groupID: "m"), TestTextItem(id: "a2", text: "Two", groupID: "m"),
            ])
        #expect(controller.selection?.anchor == TextPosition(itemID: "a2", offset: 1))
        // The end stays on its text, now in the split-off tail.
        controller.replaceItems(
            2..<3,
            with: [
                TestTextItem(id: "b", text: "Three", groupID: "m"), TestTextItem(id: "b2", text: "Four", groupID: "m"),
            ])
        #expect(controller.selection?.focus == TextPosition(itemID: "b2", offset: 4))
        #expect(controller.selectedText() == "wo\nThree\nFour")
        #expect(host.selectedTextWillChangeCount == 0)
    }

    @Test func reSplittingUnderReusedIDsKeepsTheSelectionOnItsText() {
        // IDs by position, as when an app names each block of a message by its index.
        let (controller, host) = makeController([
            TestTextItem(id: "m#0", text: "Intro\nList", groupID: "m"),
            TestTextItem(id: "m#1", text: "Body", groupID: "m"),
            TestTextItem(id: "m#2", text: "Outro", groupID: "m"),
        ])
        select(controller, ("m#2", 1), ("m#2", 4))
        controller.replaceItems(
            0..<3,
            with: [
                TestTextItem(id: "m#0", text: "Intro", groupID: "m"),
                TestTextItem(id: "m#1", text: "List", groupID: "m"),
                TestTextItem(id: "m#2", text: "Body", groupID: "m"),
                TestTextItem(id: "m#3", text: "Outro", groupID: "m"),
            ])
        #expect(
            controller.selection
                == DisplaySelection(
                    anchor: TextPosition(itemID: "m#3", offset: 1), focus: TextPosition(itemID: "m#3", offset: 4)))
        #expect(controller.selectedText() == "utr")

        // Merging blocks back keeps the end on its character too, through setItems as well.
        select(controller, ("m#1", 2), ("m#2", 2))
        controller.setItems([
            TestTextItem(id: "m#0", text: "Intro\nList", groupID: "m"),
            TestTextItem(id: "m#1", text: "Body", groupID: "m"), TestTextItem(id: "m#2", text: "Outro", groupID: "m"),
        ])
        #expect(controller.selectedText() == "st\nBo")
        #expect(host.selectedTextWillChangeCount == 0)
    }

    @Test func editsAroundTheSelectionMoveItLikeATextView() {
        let (controller, host) = makeController([TestTextItem(id: "a", text: "abc def ghi")])
        select(controller, ("a", 4), ("a", 7))
        // Text inserted before the selection shifts it; text after leaves it.
        controller.updateItems([(0, TestTextItem(id: "a", text: "XY abc def ghi!"))])
        #expect(controller.selectedText() == "def")
        #expect(host.selectedTextWillChangeCount == 0)

        // An end after a change shifts with it; an end inside one moves to where it begins.
        select(controller, ("a", 5), ("a", 9))
        controller.updateItems([(0, TestTextItem(id: "a", text: "XY abc ZZZf ghi!"))])
        #expect(controller.selectedText() == "c ")
        select(controller, ("a", 7), ("a", 11))
        controller.updateItems([(0, TestTextItem(id: "a", text: "XY abc QQf ghi!"))])
        #expect(controller.selectedText() == "QQf")
        #expect(host.selectedTextWillChangeCount == 2)

        // Text after the end that also ends the kept start is not the end's text.
        controller.setItems([TestTextItem(id: "c", text: "aaXaa")])
        select(controller, ("c", 0), ("c", 4))
        controller.updateItems([(0, TestTextItem(id: "c", text: "aa"))])
        #expect(controller.selectedText() == "aa")

        // Text that fits more than one place moves nothing: the end goes to where the change begins.
        controller.setItems([TestTextItem(id: "b", text: "a b")])
        select(controller, ("b", 2), ("b", 3))
        controller.updateItems([(0, TestTextItem(id: "b", text: "A b and b!"))])
        #expect(controller.selection == nil)
    }

    /// When all the text on one side of a caret is still there after an edit, the caret stays beside
    /// it. Two letters make most edits fit more than one place.
    @Test(arguments: 0..<UInt64(4))
    func aCaretStaysBesideTextThatAnEditKeeps(seed: UInt64) {
        var rng = TestRNG(seed: 0x5E1E_0000 ^ seed)
        func text(_ range: Range<Int>) -> String { String((0..<rng.int(in: range)).map { _ in rng.pick(["a", "b"]) }) }
        for _ in 0..<300 {
            let old = text(1..<9)
            let start = rng.int(in: 0..<(old.count + 1))
            let end = rng.int(in: start..<(old.count + 1))
            let new = old.prefix(start) + text(0..<4) + old.dropFirst(end)
            let caret = rng.int(in: 1..<(old.count + 1))
            let same = zip(old, new).prefix { $0 == $1 }.count
            let shifted = new.count - (old.count - caret)
            let expected: Int
            if same >= caret {
                expected = caret
            } else if shifted >= max(1, same), new.hasSuffix(old.dropFirst(caret - 1)) {
                expected = shifted
            } else {
                continue
            }
            let (controller, _) = makeController([TestTextItem(id: "a", text: old)])
            let position = TextPosition(itemID: "a", offset: caret)
            controller.setSelection(DisplaySelection(anchor: position, focus: position))
            controller.updateItems([(0, TestTextItem(id: "a", text: String(new)))])
            #expect(controller.selection?.focus.offset == expected, "\(old) to \(new), caret \(caret)")
        }
    }

    @Test func changesStartingInsideACharacterOrAtAnItemEdgeLandOnWholeCharacters() {
        // é and è share their first UTF-8 byte; the change begins at the character, not inside it.
        let (controller, _) = makeController([TestTextItem(id: "a", text: "café ok")])
        select(controller, ("a", 2), ("a", 4))
        controller.updateItems([(0, TestTextItem(id: "a", text: "cafè ok!"))])
        #expect(controller.selectedText() == "f")

        // A space that becomes the break between two items: the change begins at the first
        // item's end.
        controller.setItems([TestTextItem(id: "b", text: "One x")])
        select(controller, ("b", 2), ("b", 5))
        controller.replaceItems(0..<1, with: [TestTextItem(id: "b", text: "One"), TestTextItem(id: "c", text: "x x!")])
        #expect(controller.selectedText() == "e")

        // è and é share a lead byte: deleting è starts the change before é, where its text resumes.
        controller.setItems([TestTextItem(id: "d", text: "aèéZ tail")])
        select(controller, ("d", 0), ("d", 3))
        controller.updateItems([(0, TestTextItem(id: "d", text: "aéZ tail!"))])
        #expect(controller.selectedText() == "aé")
    }

    @Test func anEndInAnItemWithoutTextStaysAfterTheTextBeforeIt() {
        let (controller, host) = makeController([
            TestTextItem(id: "a", text: "One"), TestTextItem(id: "n", text: "Note", isSelectable: false),
        ])
        select(controller, ("a", 1), ("n", 4))
        controller.replaceItems(
            1..<2,
            with: [TestTextItem(id: "n", text: "Notes", isSelectable: false), TestTextItem(id: "b", text: "Two")])
        #expect(controller.selection?.focus == TextPosition(itemID: "a", offset: 3))
        #expect(controller.selectedText() == "ne")
        #expect(host.selectedTextWillChangeCount == 0)
    }

    @Test func separateChangesInOneSpliceMoveBoundsSeparately() {
        let (controller, host) = makeController([
            TestTextItem(id: "a", text: "One"), TestTextItem(id: "k", text: "Keep"), TestTextItem(id: "b", text: "Two"),
        ])
        // In an item that stays as it was, a bound stays though text changes on both sides.
        select(controller, ("k", 1), ("k", 3))
        controller.replaceItems(
            0..<3,
            with: [
                TestTextItem(id: "a", text: "Uno"), TestTextItem(id: "k", text: "Keep"),
                TestTextItem(id: "b", text: "Too"),
            ])
        #expect(controller.selectedText() == "ee")
        // A bound in a changed item maps against that change alone: "Too" before it stays, though
        // across the whole splice the text after the first change fits two places.
        select(controller, ("b", 1), ("b", 3))
        controller.replaceItems(
            0..<3,
            with: [
                TestTextItem(id: "a", text: "Eins"), TestTextItem(id: "k", text: "Keep"),
                TestTextItem(id: "b", text: "TooToo"),
            ])
        #expect(
            controller.selection
                == DisplaySelection(
                    anchor: TextPosition(itemID: "b", offset: 1), focus: TextPosition(itemID: "b", offset: 3)))
        #expect(host.selectedTextWillChangeCount == 0)
    }

    @Test func removingTheItemUnderAnEndShrinksTheSelectionToTheTextLeft() {
        let (controller, host) = makeController([
            TestTextItem(id: "a", text: "One"), TestTextItem(id: "b", text: "Two"),
            TestTextItem(id: "c", text: "Three"),
        ])
        select(controller, ("a", 1), ("c", 2))
        controller.setItems([TestTextItem(id: "a", text: "One"), TestTextItem(id: "b", text: "Two")])
        #expect(controller.selectedText() == "ne\nTwo")
        #expect(host.selectedTextWillChangeCount == 1)

        select(controller, ("a", 1), ("b", 2))
        controller.replaceItems(0..<1, with: [])
        #expect(controller.selectedText() == "Tw")
        #expect(host.selectedTextWillChangeCount == 2)
    }

    @Test func aDragAnchorStaysOnItsTextThroughStreaming() {
        let (controller, _) = makeController([
            TestTextItem(id: "m#0", text: "Alpha\nBeta", groupID: "m"),
            TestTextItem(id: "m#1", text: "Gamma", groupID: "m"),
        ])
        controller.dragAnchor = DisplaySelection(caret: TextPosition(itemID: "m#1", offset: 2))
        controller.replaceItems(
            0..<2,
            with: [
                TestTextItem(id: "m#0", text: "Alpha", groupID: "m"),
                TestTextItem(id: "m#1", text: "Beta", groupID: "m"),
                TestTextItem(id: "m#2", text: "Gamma", groupID: "m"),
            ])
        #expect(controller.dragAnchor == DisplaySelection(caret: TextPosition(itemID: "m#2", offset: 2)))
    }

    @Test func aDragGoesOnWhenALogTrimsTheLineItBeganIn() {
        let (controller, _) = makeController([
            TestTextItem(id: "l0", text: "zero"), TestTextItem(id: "l1", text: "one"),
            TestTextItem(id: "l2", text: "two"), TestTextItem(id: "l3", text: "three"),
        ])
        // Mouse down at l0:2, drag to l2:1, then the log drops l0.
        let down = DisplaySelection(caret: TextPosition(itemID: "l0", offset: 2))
        controller.dragAnchor = down
        controller.setSelection(DisplaySelection(anchor: down.anchor, focus: TextPosition(itemID: "l2", offset: 1)))
        controller.replaceItems(0..<1, with: [])
        // Both collapse to where the trimmed text was, as a DOM range does.
        #expect(controller.selection?.anchor == TextPosition(itemID: "l1", offset: 0))
        #expect(controller.dragAnchor == DisplaySelection(caret: TextPosition(itemID: "l1", offset: 0)))
        // The drag extends from the anchor to l3:2, as the macOS host's mouse loop does.
        let anchor = controller.dragAnchor ?? down
        controller.setSelection(DisplaySelection(anchor: anchor.anchor, focus: TextPosition(itemID: "l3", offset: 2)))
        #expect(controller.selectedText() == "one\ntwo\nth")
    }

    @Test func emptyPartsAreSelectedTextToo() {
        let hidden = TestTextItem(id: "n", text: "", isSelectable: false)
        let shown = TestTextItem(id: "n", text: "")
        let (controller, host) = makeController([])
        func notifications(_ mutation: () -> Void) -> Int {
            let before = host.selectedTextWillChangeCount
            mutation()
            return host.selectedTextWillChangeCount - before
        }
        // An empty part appearing or leaving inside the selection adds or removes a separator in
        // the text UIKit reads; Copy drops an empty item, as Chrome drops an empty block.
        controller.setItems([TestTextItem(id: "a", text: "One"), hidden, TestTextItem(id: "c", text: "Three")])
        select(controller, ("a", 1), ("c", 2))
        #expect(notifications { controller.updateItems([(1, shown)]) } == 1)
        #expect(
            controller.text(from: TextPosition(itemID: "a", offset: 1), to: TextPosition(itemID: "c", offset: 2))
                == "ne\n\nTh")
        #expect(controller.selectedText() == "ne\nTh")
        #expect(notifications { controller.updateItems([(1, hidden)]) } == 1)
        #expect(controller.selectedText() == "ne\nTh")

        // An end in a part without text stays beside the text on its side when the part changes.
        select(controller, ("a", 1), ("n", 0))
        #expect(notifications { controller.updateItems([(1, shown)]) } == 0)
        #expect(controller.selectedText() == "ne")
        controller.updateItems([(1, hidden)])
        select(controller, ("n", 0), ("c", 2))
        #expect(notifications { controller.updateItems([(1, shown)]) } == 0)
        #expect(controller.selectedText() == "Th")

        // Two empty parts are a separator on their own.
        controller.setItems([
            TestTextItem(id: "p", text: "", isSelectable: false), TestTextItem(id: "q", text: "", isSelectable: false),
        ])
        select(controller, ("p", 0), ("q", 0))
        #expect(controller.selectedText().isEmpty)
        #expect(
            notifications {
                controller.replaceItems(
                    1..<1, with: [TestTextItem(id: "x", text: ""), TestTextItem(id: "y", text: "")])
            } == 1)
        #expect(controller.selectedText() == "\n")

        // Clearing a selection that held no text changes nothing.
        controller.setItems([TestTextItem(id: "a", text: "One"), hidden])
        select(controller, ("n", 0), ("n", 1))
        #expect(controller.selectedText().isEmpty)
        #expect(notifications { controller.replaceItems(1..<2, with: []) } == 0)
        #expect(controller.selection == nil)
    }

    // A missed change leaves UIKit's text input state stale; an extra one dismisses the edit menu
    // for nothing. So the host hears exactly the mutations that change the selected text.
    @Test(arguments: 0..<12)
    func theHostHearsExactlyTheSelectedTextChanges(seed: Int) {
        var rng = TestRNG(seed: 0x5E1_EC7 &+ UInt64(seed))
        var nextID = 0
        func word() -> String {
            String(repeating: "w", count: rng.int(in: 0..<4)) + "word" + String(rng.int(in: 0..<99))
        }
        func text() -> String { rng.chance(5) ? "" : rng.chance(15) ? word() + "\n" + word() : word() }
        func item(_ group: String, id: String? = nil) -> any DisplayItem {
            defer { nextID += 1 }
            let id = id ?? "i\(nextID)"
            if rng.chance(10) {
                // Its parts render at least a line break, so its source is never empty: Markdown
                // renders an empty source as nothing.
                return LazyPlaceholderItem(
                    id: id, groupID: group, sourceText: word(), expandedParts: [text(), text()])
            }
            return TestTextItem(
                id: id, text: text(), groupID: group, isSelectable: !rng.chance(10),
                copyBreak: rng.chance(50) ? .paragraph : .line)
        }
        func groups(_ count: Int) -> [any DisplayItem] {
            var result: [any DisplayItem] = []
            while result.count < count {
                let group = "g\(nextID)"
                for _ in 0..<rng.int(in: 1..<4) { result.append(item(group)) }
            }
            return result
        }
        func length(_ item: any DisplayItem) -> Int {
            (item as? TestTextItem)?.text.utf16.count ?? (item as? LazyPlaceholderItem)?.sourceText.utf16.count ?? 0
        }
        func isSelectable(_ item: any DisplayItem) -> Bool { (item as? TestTextItem)?.isSelectable ?? true }
        func edited(_ old: any DisplayItem) -> any DisplayItem {
            if let old = old as? TestTextItem {
                return TestTextItem(
                    id: old.id, text: rng.chance(50) ? old.text + " more" : text(), groupID: old.groupID,
                    isSelectable: rng.chance(5) ? !old.isSelectable : old.isSelectable)
            }
            return item(old.groupID, id: old.id)
        }
        func reidentified(_ old: any DisplayItem) -> any DisplayItem {
            defer { nextID += 1 }
            guard let old = old as? TestTextItem else { return item(old.groupID) }
            return TestTextItem(id: "i\(nextID)", text: old.text, groupID: old.groupID, isSelectable: old.isSelectable)
        }
        let (controller, host) = makeController(groups(14))
        /// The selection's text as UIKit's text input reads it, which the host is told about.
        func selectedDocumentText() -> String {
            guard let selection = controller.selection,
                let anchorFirst = controller.isBefore(selection.anchor, selection.focus)
            else { return "" }
            return anchorFirst
                ? controller.text(from: selection.anchor, to: selection.focus)
                : controller.text(from: selection.focus, to: selection.anchor)
        }
        func document() -> String {
            guard let first = controller.firstTextPosition, let last = controller.lastTextPosition else { return "" }
            return controller.text(from: first, to: last)
        }
        /// The selection as offsets into the document, when both ends are in items with text.
        func place() -> [Int]? {
            guard let selection = controller.selection, let first = controller.firstTextPosition,
                [selection.anchor, selection.focus].allSatisfy({ end in
                    controller.items.first { $0.id == end.itemID }.map(isSelectable) ?? false
                })
            else { return nil }
            return [selection.anchor, selection.focus].map { controller.text(from: first, to: $0).utf16.count }
        }

        for step in 0..<400 {
            var current = controller.items
            let selectable = current.indices.filter { isSelectable(current[$0]) }
            guard selectable.count >= 2 else {
                controller.setItems(groups(14))
                continue
            }
            // setSelection takes any positions, so also cover ends in unselectable items and past
            // the text, where the selected text can be empty.
            let unusual = rng.chance(15)
            let candidates = unusual ? Array(current.indices) : selectable
            let a = rng.pick(candidates)
            var f = rng.pick(candidates)
            if rng.chance(40) {
                // Put the end at its group's end, where streaming appends.
                f = selectable.last { current[$0].groupID == current[f].groupID } ?? f
            }
            let (lo, hi) = (min(a, f), max(a, f))
            let slack = unusual ? 3 : 1
            let loOffset = rng.int(in: 0..<(length(current[lo]) + slack))
            let hiOffset = rng.chance(50) ? length(current[hi]) : rng.int(in: 0..<(length(current[hi]) + slack))
            select(controller, (current[lo].id, loOffset), (current[hi].id, hiOffset))
            guard controller.selection?.isEmpty == false else { continue }
            controller.dragAnchor = rng.chance(10) ? controller.selection : nil

            let before = selectedDocumentText()
            let documentBefore = document()
            let placeBefore = place()
            let notified = host.selectedTextWillChangeCount
            switch rng.int(in: 0..<12) {
            case 10:
                // Streaming splits a growing item at a line break into a new item of its group.
                let index = rng.int(in: 0..<current.count)
                guard let old = current[index] as? TestTextItem, let cut = old.text.firstIndex(of: "\n") else { break }
                controller.replaceItems(
                    index..<(index + 1),
                    with: [
                        TestTextItem(id: old.id, text: String(old.text[..<cut]), groupID: old.groupID),
                        TestTextItem(
                            id: "i\(nextID)", text: String(old.text[old.text.index(after: cut)...]),
                            groupID: old.groupID),
                    ])
                nextID += 1
            case 11:
                let index = rng.int(in: 0..<current.count)
                guard index + 1 < current.count, let first = current[index] as? TestTextItem,
                    let second = current[index + 1] as? TestTextItem, first.groupID == second.groupID,
                    first.isSelectable, second.isSelectable
                else { break }
                controller.replaceItems(
                    index..<(index + 2),
                    with: [
                        TestTextItem(
                            id: rng.chance(50) ? first.id : second.id, text: first.text + "\n" + second.text,
                            groupID: first.groupID)
                    ])
            case 0..<4:
                let index = rng.int(in: 0..<current.count)
                controller.updateItems([(index, edited(current[index]))])
            case 4..<9:
                let start = rng.int(in: 0..<(current.count + 1))
                let end = min(current.count, start + rng.int(in: 0..<3))
                let group = start > 0 && rng.chance(60) ? current[start - 1].groupID : "g\(nextID)"
                var replacement: [any DisplayItem] = []
                for old in current[start..<end] where rng.chance(60) {
                    replacement.append(rng.chance(50) ? old : rng.chance(70) ? edited(old) : reidentified(old))
                }
                for _ in 0..<rng.int(in: 0..<3) { replacement.append(item(group)) }
                controller.replaceItems(start..<end, with: replacement)
            default:
                if rng.chance(50) { current.insert(contentsOf: groups(2), at: rng.int(in: 0..<current.count)) }
                if rng.chance(50) { current.remove(at: rng.int(in: 0..<current.count)) }
                if rng.chance(30) {
                    let index = rng.int(in: 0..<current.count)
                    current[index] = edited(current[index])
                }
                controller.setItems(current)
            }
            let after = selectedDocumentText()
            #expect(
                (host.selectedTextWillChangeCount > notified) == (after != before),
                "seed \(seed) step \(step): \(before.debugDescription) → \(after.debugDescription)")
            #expect(host.selectedTextDidChangeCount == host.selectedTextWillChangeCount)
            if let placeBefore, document() == documentBefore {
                #expect(place() == placeBefore, "seed \(seed) step \(step): the text stayed but the selection moved")
            }
            if let anchor = controller.dragAnchor {
                #expect(
                    [anchor.anchor, anchor.focus].allSatisfy { end in controller.items.contains { $0.id == end.itemID }
                    },
                    "seed \(seed) step \(step): the drag anchor left the items")
            }
            controller.dragAnchor = nil
            if current.count > 60 { controller.setItems(groups(14)) }
        }
    }

    /// Carets, highlights, and hits follow text scrolled sideways, and only that.
    @Test
    func scrolledCodeMovesWhatPointsAtIt() throws {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(200)
        let code = WideCodeTestItem(id: "code", code: String(repeating: "let x = 1; ", count: 20))
        controller.setItems([TextItem(id: "text", text: "plain words"), code])
        for i in 0..<2 { controller.storePreparedItem(controller.prepareRequest(forItemAt: i).prepare()) }
        for (id, moves) in [("text", 0.0), ("code", 25.0)] {
            let (start, end) = (TextPosition(itemID: id, offset: 5), TextPosition(itemID: id, offset: 9))
            let caret = try #require(controller.caretRect(for: start))
            let scrolled = try #require(controller.caretRect(for: start, scrollX: { _ in 25 }))
            #expect(scrolled == caret.offsetBy(dx: -moves, dy: 0))
            let point = CGPoint(x: scrolled.minX + 1, y: scrolled.midY)
            #expect(controller.textPosition(atDocumentPoint: point, scrollX: { _ in 25 }) == start)
            let highlight = try #require(controller.columnSelectionRects(from: start, to: end, scrollX: { _ in 25 }).first)
            #expect(abs(highlight.rect.minX - scrolled.minX) < 0.01)
        }
        // Text scrolled out of the block is not highlighted beside it.
        let all = controller.selectionRects(
            from: TextPosition(itemID: "code", offset: 0), to: TextPosition(itemID: "code", offset: 200), scrollX: { _ in 25 })
        #expect(!all.isEmpty && all.allSatisfy { $0.minX >= 0 && $0.maxX <= 200 })
    }

    /// A wrapped line can hold only text that runs against its paragraph's direction. The highlight must
    /// still cover the selected side.
    @Test(arguments: [("Hello there friend مرحبا بالعالم الجميل", 24), ("مرحبا بالعالم الجميل hello there friend", 26)])
    func highlightsCoverTheSelectedSideOfOppositeLines(text: String, middle: Int) throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(layout: ListLayout(horizontalPadding: 30), laysOutItems: false))
        controller.setViewportWidth(190)
        controller.setItems([TextItem(id: "a", text: text), TextItem(id: "b", text: "next")])
        for i in 0..<2 { controller.storePreparedItem(controller.prepareRequest(forItemAt: i).prepare()) }
        let split = TextPosition(itemID: "a", offset: middle)
        let y = try #require(controller.caretRect(for: split)).midY
        for (start, end) in [
            (TextPosition(itemID: "a", offset: 0), split), (split, TextPosition(itemID: "b", offset: 2)),
        ] {
            func covers(_ rects: [CGRect], _ x: CGFloat) -> Bool { rects.contains { $0.contains(CGPoint(x: x, y: y)) } }
            let selected = controller.selectionRects(from: start, to: end).filter { $0.minY < y && $0.maxY > y }
            let bands = controller.columnSelectionRects(from: start, to: end).map(\.rect)
            #expect(!selected.isEmpty && !bands.contains { $0.isEmpty })
            for rect in selected { #expect(covers(bands, rect.midX)) }
            let other = start == split ? middle - 1 : middle + 1
            let caret = try #require(controller.caretRect(for: TextPosition(itemID: "a", offset: other)))
            if caret.midY == y { #expect(!covers(bands, caret.midX)) }
        }
    }

    /// Nothing on a line is highlighted when the selection ends where that line starts.
    @Test(arguments: [19, 40])
    func aLineAfterTheSelectionStaysPlain(end: Int) throws {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(130)
        controller.setItems([TextItem(id: "a", text: "Hello there friend مرحبا بالعالم الجميل مرحبا بالعالم الجميل end")])
        controller.storePreparedItem(controller.prepareRequest(forItemAt: 0).prepare())
        let position = TextPosition(itemID: "a", offset: end)
        let y = try #require(controller.caretRect(for: position)).midY
        let bands = controller.columnSelectionRects(from: TextPosition(itemID: "a", offset: 0), to: position)
        #expect(bands.last?.isEnd == true && bands.last?.rect.width == 0)
        #expect(bands.dropLast().allSatisfy { $0.rect.maxY < y })
    }

    /// A selection from one column to the next covers both, also where each mixes directions.
    @Test func highlightsReachFromColumnToColumn() throws {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(400)
        controller.setItems([ColumnsTestItem(id: "a", columns: ["one שלום two", "three עולם four"], hasHitRects: true)])
        controller.storePreparedItem(controller.prepareRequest(forItemAt: 0).prepare())
        let (start, end) = (TextPosition(itemID: "a", offset: 1), TextPosition(itemID: "a", offset: 27))
        let bands = controller.columnSelectionRects(from: start, to: end)
        let (from, to) = (try #require(controller.caretRect(for: start)), try #require(controller.caretRect(for: end)))
        #expect(bands.count == 1 && bands[0].isStart && bands[0].isEnd)
        #expect(abs(bands[0].rect.minX - from.minX) < 0.01 && abs(bands[0].rect.maxX - to.minX) < 0.01)
    }

    @Test func updatesMoveItemsToTheirNewGroup() {
        let controller = DisplayController()
        controller.setItems((0..<6).map { TestTextItem(id: "i\($0)", text: "text", groupID: "g\($0 / 3)") })
        controller.updateItems([(2, TestTextItem(id: "i2", text: "text", groupID: "g1"))])
        #expect(controller.itemIndex.groupID(at: 2) == "g1")
        #expect(controller.itemIndex.groupStart(for: "g1") == 2)
        // Several at once, also one that is updated twice.
        controller.updateItems(
            [(5, "g2"), (0, "g2"), (0, "g0"), (1, "g1")].map { ($0, TestTextItem(id: "i\($0)", text: "text", groupID: $1)) })
        #expect((0..<6).map { controller.itemIndex.groupID(at: $0) } == ["g0", "g1", "g1", "g1", "g1", "g2"])
    }

    /// Up and down go one line, also where the next line is shorter and wraps.
    @Test(arguments: [
        "The quick brown fox jumps over extraordinarily lazy dogs", "日本語のテキストは、どこでも、改行できます。次の行も。",
        "שלום עולם זה משפטמאודמאודארוך עם מילים", "one 👩🏽‍💻👩🏽‍💻👩🏽‍💻👩🏽‍💻👩🏽‍💻👩🏽‍💻 two\nthree",
    ])
    func verticalMovesGoOneLine(text: String) throws {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        for width in [70, 110, 170] as [CGFloat] {
            controller.setViewportWidth(width)
            controller.setItems([TextItem(id: "a", text: text)])
            controller.storePreparedItem(controller.prepareRequest(forItemAt: 0).prepare())
            let content = try #require(controller.preparedEntry(forItemID: "a")?.content as? any SelectablePreparedItem)
            let lines = content.textSegments[0].layout.lines
            func line(_ offset: Int) throws -> Int {
                let y = try #require(controller.caretRect(for: TextPosition(itemID: "a", offset: offset))).midY
                return try #require(lines.firstIndex { ($0.top...$0.bottom).contains(y - content.textSegments[0].origin.y) })
            }
            for offset in 0...text.utf16.count where !UTF16.isTrailSurrogate(Array(text.utf16 + [0])[offset]) {
                let start = try line(offset)
                for step in [-1, 1] where lines.indices.contains(start + step) {
                    let moved = try #require(
                        controller.positionVertically(from: TextPosition(itemID: "a", offset: offset), lineOffset: step))
                    #expect(try line(moved.offset) == start + step, "\(offset) \(step) at \(width)")
                }
            }
        }
    }

    /// Where two columns touch, a caret at the start of the second stays in it.
    @Test func verticalMovesStayInAColumnThatTouchesAnother() {
        let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
        controller.setViewportWidth(240)
        controller.setItems(["a", "b"].map { ColumnsTestItem(id: $0, columns: ["left cell that wraps", "right"], hasHitRects: true) })
        for index in 0..<2 { controller.storePreparedItem(controller.prepareRequest(forItemAt: index).prepare()) }
        let (above, below) = (TextPosition(itemID: "a", offset: 21), TextPosition(itemID: "b", offset: 21))
        #expect(controller.positionVertically(from: above, lineOffset: 1) == below)
        #expect(controller.positionVertically(from: below, lineOffset: -1) == above)
    }
}
