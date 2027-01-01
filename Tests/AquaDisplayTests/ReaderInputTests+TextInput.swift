import Foundation
import Testing

@testable import AquaDisplay
@testable import AquaText

#if os(iOS)
    import UIKit
#endif

/// UIKit's text interaction on iOS: the handles, and what the input system asks.
extension ReaderInputTests {
    #if os(iOS)
        static func position(_ position: TextPosition) -> DisplayTextPosition { DisplayTextPosition(position) }

        @Test(arguments: 0..<UInt64(4))
        func textInputAgreesWithTheController(seed: UInt64) async throws {
            var rng = TestRNG(seed: 0x1047_0000 ^ seed)
            let rig = await Self.makeRig()
            defer { rig.detach() }
            let (controller, input) = (rig.controller, rig.view.contentView)
            for _ in 0..<40 {
                let (a, b) = (Self.randomPosition(&rng), Self.randomPosition(&rng))
                let (from, to) = (Self.position(a), Self.position(b))
                let distance = controller.offset(from: a, to: b)
                #expect(input.offset(from: from, to: to) == distance)
                #expect(input.compare(from, to: to).rawValue == -distance.signum())
                let moved = input.position(from: from, offset: distance) as? DisplayTextPosition
                #expect(moved?.position == b)

                // A range is in document order whichever end comes first.
                let range = try #require(input.textRange(from: from, to: to) as? DisplayTextRange)
                #expect(controller.offset(from: range.from.position, to: range.to.position) == abs(distance))
                #expect(input.text(in: range)?.utf16.count == abs(distance))
                input.selectedTextRange = range
                #expect(controller.hasNonEmptySelection == (distance != 0))
                #expect((input.selectedTextRange as? DisplayTextRange)?.from.position == (distance == 0 ? nil : range.from.position))
                let rects = input.selectionRects(for: range)
                #expect(rects.filter(\.containsStart).count == 1 && rects.filter(\.containsEnd).count == 1)
                #expect(input.firstRect(for: range) == rects.first?.rect)

                // Words and sentences stay inside their item.
                let index = try #require(controller.index(forItemID: a.itemID))
                for granularity in [UITextGranularity.word, .sentence] {
                    for direction in [UITextDirection.storage(.forward), .storage(.backward)] {
                        let unit = input.tokenizer.rangeEnclosingPosition(from, with: granularity, inDirection: direction)
                        if let unit = unit as? DisplayTextRange {
                            #expect(unit.from.position.itemID == a.itemID && unit.to.position.itemID == a.itemID)
                            #expect(input.compare(unit.from, to: from) != .orderedDescending)
                            #expect(input.compare(unit.to, to: from) != .orderedAscending)
                        }
                        let edge = input.tokenizer.position(from: from, toBoundary: granularity, inDirection: direction)
                        if let edge = edge as? DisplayTextPosition { #expect(edge.position.itemID == a.itemID) }
                        // At the item's own end in this direction, a word or sentence always stops.
                        let isBackward = direction == .storage(.backward)
                        if a.offset == (isBackward ? 0 : controller.selectableLength(ofItemAt: index)) {
                            #expect(input.tokenizer.isPosition(from, atBoundary: granularity, inDirection: direction))
                            #expect(!input.tokenizer.isPosition(from, withinTextUnit: granularity, inDirection: direction))
                        }
                    }
                }
                // A handle dragged out of its range stops at the nearer end.
                let caret = try #require(controller.caretRect(for: Self.randomPosition(&rng)))
                let point = CGPoint(x: caret.minX, y: caret.midY)
                let hit = try #require(controller.textPosition(atDocumentPoint: point))
                let clamped = input.closestPosition(to: point, within: range) as? DisplayTextPosition
                let (low, high) = (range.from.position, range.to.position)
                let nearest = controller.isBefore(hit, low) == true ? low : controller.isBefore(high, hit) == true ? high : hit
                #expect(clamped?.position == nearest)
            }
        }

        /// Where the handles go, and what is left and right of a caret, in paragraphs of either direction.
        @Test(arguments: 0..<UInt64(3 * scale))
        func handlesAndDirectionsMatchUITextView(seed: UInt64) async throws {
            var rng = TestRNG(seed: 0x0D1E_0000 ^ seed)
            let (font, words) = (UIFont.systemFont(ofSize: 16), ["word", "Hi!", "a-b", "é", "日本", "שלום", "עולם", "ה-ו", "مرحبا"])
            for _ in 0..<6 {
                // `UITextView` goes by the direction of the first paragraph everywhere, so here all have the same.
                let start = rng.pick(["a", "ש"])
                let text = start + (0..<rng.int(in: 1..<14)).map { _ in rng.pick(words) + (rng.int(in: 0..<8) == 0 ? "\n" + start : " ") }.joined() + "."
                let native = UITextView(frame: CGRect(x: 0, y: 0, width: 220, height: 2_000))
                native.textContainerInset = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
                native.textContainer.lineFragmentPadding = 0
                (native.text, native.font) = (text, font)
                native.textLayoutManager.map { $0.ensureLayout(for: $0.documentRange) }
                let rig = await Self.makeRig([TextItem(id: "a", text: text, font: TextFont(font: font))])
                defer { rig.detach() }
                let input = rig.view.contentView
                func theirs(_ offset: Int) throws -> UITextPosition { try #require(native.position(from: native.beginningOfDocument, offset: offset)) }
                func ours(_ offset: Int) -> UITextPosition { Self.position(TextPosition(itemID: "a", offset: offset)) }
                func offset(_ position: UITextPosition?, in view: any UITextInput) -> Int? {
                    position.map { view.offset(from: view.beginningOfDocument, to: $0) }
                }
                // Beside right-to-left text, `UITextView` can also wrap a line whose last space doesn't fit.
                let isWrappedAlike = try (0..<text.utf16.count).allSatisfy {
                    abs(native.caretRect(for: try theirs($0)).midY - input.caretRect(for: ours($0)).midY) < 10
                }
                guard isWrappedAlike else { continue }
                // A touch past the end of a wrapped line stays on that line.
                for _ in 0..<12 {
                    let line = input.caretRect(for: ours(rng.int(in: 0..<text.utf16.count))).midY
                    let point = CGPoint(x: CGFloat(rng.int(in: 0..<220)), y: line)
                    let (mine, apples) = (try #require(input.closestPosition(to: point)), try #require(native.closestPosition(to: point)))
                    let isClose = abs(input.caretRect(for: mine).midY - native.caretRect(for: apples).midY) < 10
                    #expect(isClose, "caret for a touch at \(point) in \(text.debugDescription)")
                }
                for _ in 0..<12 {
                    let ends = [rng.int(in: 0..<text.utf16.count), rng.int(in: 0..<text.utf16.count)].sorted()
                    guard ends[0] < ends[1] else { continue }
                    func handles(_ rects: [UITextSelectionRect]) throws -> [CGPoint] {
                        let first = try #require(rects.first { $0.containsStart })
                        let last = try #require(rects.first { $0.containsEnd })
                        return [
                            CGPoint(x: first.writingDirection == .rightToLeft ? first.rect.maxX : first.rect.minX, y: first.rect.midY),
                            CGPoint(x: last.writingDirection == .rightToLeft ? last.rect.minX : last.rect.maxX, y: last.rect.midY),
                        ]
                    }
                    let mine = try handles(input.selectionRects(for: try #require(input.textRange(from: ours(ends[0]), to: ours(ends[1])))))
                    let (from, to) = (try theirs(ends[0]), try theirs(ends[1]))
                    let range = try #require(native.textRange(from: from, to: to))
                    let apples = try handles(native.selectionRects(for: range))
                    let isClose = zip(mine, apples).allSatisfy { abs($0.x - $1.x) < 1.5 && abs($0.y - $1.y) < 10 }
                    #expect(isClose, "\(mine), not \(apples), for \(ends) of \(text.debugDescription)")
                    let at = ends[0]
                    for direction in [UITextLayoutDirection.left, .right] {
                        let moved = offset(input.position(from: ours(at), in: direction, offset: 1), in: input)
                        // At the end of the text, `UITextView` stays.
                        #expect(try (moved ?? at) == offset(native.position(from: theirs(at), in: direction, offset: 1), in: native))
                        let word = offset(input.tokenizer.position(from: ours(at), toBoundary: .word, inDirection: .layout(direction)), in: input)
                        let expected = offset(
                            native.tokenizer.position(from: try theirs(at), toBoundary: .word, inDirection: .layout(direction)), in: native)
                        #expect(word == expected, "\(direction.rawValue) from \(at) in \(text.debugDescription)")
                    }
                }
            }
        }

        /// A character is under both of its halves, also where the caret after it is nearer.
        @Test
        func pointsFindTheCharacterUnderThem() async throws {
            let rig = await Self.makeRig()
            defer { rig.detach() }
            let input = rig.view.contentView
            for offset in 0..<Self.words[1].utf16.count {
                let position = TextPosition(itemID: "i1", offset: offset)
                let character = try #require(rig.controller.characterRange(around: position))
                let rect = try #require(rig.controller.selectionRects(from: character.anchor, to: character.focus).first)
                for part in [0.25, 0.75] {
                    let point = CGPoint(x: rect.minX + rect.width * part, y: rect.midY)
                    let found = try #require(input.characterRange(at: point) as? DisplayTextRange)
                    #expect(found.from.position == position && found.to.position.offset == offset + 1)
                }
            }
        }

        /// The highlight stays while a finger is down, and goes to its text after.
        @Test
        func theHighlightFollowsItsTextAfterATouch() async throws {
            final class Delegate: NSObject, UITextInputDelegate {
                var changes = 0
                func selectionWillChange(_ textInput: (any UITextInput)?) {}
                func selectionDidChange(_ textInput: (any UITextInput)?) { changes += 1 }
                func textWillChange(_ textInput: (any UITextInput)?) {}
                func textDidChange(_ textInput: (any UITextInput)?) {}
                @available(iOS 18.4, *)
                func conversationContext(_ context: UIConversationContext?, didChange textInput: (any UITextInput)?) {}
            }
            let rig = await Self.makeRig()
            defer { rig.detach() }
            rig.controller.setSelection(DisplaySelection(
                anchor: TextPosition(itemID: "i3", offset: 0), focus: TextPosition(itemID: "i3", offset: 4)))
            let delegate = Delegate()
            rig.view.contentView.inputDelegate = delegate
            // UIKit sets this for real touches only.
            let getter = try #require(class_getInstanceMethod(UIScrollView.self, #selector(getter: UIScrollView.isTracking)))
            let touched: @convention(block) (AnyObject) -> Bool = { [view = rig.view] in $0 === view }
            let original = method_setImplementation(getter, imp_implementationWithBlock(touched))
            rig.controller.updateItems([(0, TextItem(id: "i0", text: Self.words[0] + Self.words[0] + Self.words[0]))])
            rig.layOut()
            let during = delegate.changes
            method_setImplementation(getter, original)
            rig.view.perform(NSSelectorFromString("frameDidTick"))
            #expect(during == 0 && delegate.changes == 1)
        }

        @Test
        func handlesReachItemsWithoutText() async throws {
            let rig = await Self.makeRig(["", "words", ""].enumerated().map { TextItem(id: "i\($0.offset)", text: $0.element) })
            defer { rig.detach() }
            let input = rig.view.contentView
            let all = try #require(input.textRange(from: input.beginningOfDocument, to: input.endOfDocument))
            let rects = input.selectionRects(for: all)
            #expect(rects.first?.containsStart == true && rects.last?.containsEnd == true)
            #expect(!input.caretRect(for: input.endOfDocument).isNull)
            let down = input.position(from: input.beginningOfDocument, in: .down, offset: 1) as? DisplayTextPosition
            #expect(down?.position.itemID == "i1")
        }

        @Test
        func editsTellTheInputDelegateInPairs() async {
            let rig = await Self.makeRig()
            defer { rig.detach() }
            let delegate = InputDelegate()
            rig.view.contentView.inputDelegate = delegate
            rig.controller.setSelection(
                DisplaySelection(anchor: .init(itemID: "i1", offset: 0), focus: .init(itemID: "i1", offset: 7)))
            delegate.calls = []
            rig.controller.updateItems([(1, TextItem(id: "i1", text: "1 2 3"))])
            _ = await rig.settle()
            #expect(delegate.calls.filter { $0.hasPrefix("text") } == ["textWillChange", "textDidChange"])
        }

        /// UIKit only asks where the highlight is when it is told that it moved.
        @Test
        func theHighlightMovesWithCodeThatScrollsSideways() async {
            let rig = await Self.makeRig([WideCodeTestItem(id: "code", code: String(repeating: "x", count: 200))])
            defer { rig.detach() }
            rig.controller.setSelection(
                DisplaySelection(anchor: .init(itemID: "code", offset: 10), focus: .init(itemID: "code", offset: 14)))
            let delegate = InputDelegate()
            rig.view.contentView.inputDelegate = delegate
            for x in [30.0, 50] {
                delegate.calls = []
                rig.scrollCode(to: x)
                #expect(delegate.calls == ["selectionWillChange", "selectionDidChange"], "\(x)")
            }
        }

        /// Beside the selection of a view that is being edited, a long press places a cursor instead of selecting a word.
        @Test func aFocusedListIsNotBeingEdited() async throws {
            let rig = await Self.makeRig()
            defer { rig.detach() }
            let native = UITextView()
            native.isEditable = false
            rig.view.addSubview(native)
            for view in [native, rig.view.contentView] {
                try #require(view.becomeFirstResponder())
                #expect(view.value(forKey: "isEditing") as? Bool == false, "\(type(of: view))")
            }
        }

        @Test
        func leavingTheWindowClearsTheSelection() async {
            let rig = await Self.makeRig()
            defer { rig.detach() }
            rig.controller.selectAll()
            #expect(rig.controller.selection != nil)
            rig.detach()
            #expect(rig.controller.selection == nil)
        }

        final class InputDelegate: NSObject, UITextInputDelegate {
            var calls: [String] = []
            func selectionWillChange(_ textInput: (any UITextInput)?) { calls.append("selectionWillChange") }
            func selectionDidChange(_ textInput: (any UITextInput)?) { calls.append("selectionDidChange") }
            func textWillChange(_ textInput: (any UITextInput)?) { calls.append("textWillChange") }
            func textDidChange(_ textInput: (any UITextInput)?) { calls.append("textDidChange") }
            @available(iOS 18.4, *)
            func conversationContext(_ context: UIConversationContext?, didChange textInput: (any UITextInput)?) {}
        }

        /// A handle that UIKit moves, at a place in the list.
        final class Handle: UIGestureRecognizer {
            var place = CGPoint.zero
            private var phase = UIGestureRecognizer.State.possible
            private var action: (target: NSObject, selector: Selector)?

            override var state: UIGestureRecognizer.State {
                get { phase }
                set { phase = newValue }
            }

            override func addTarget(_ target: Any, action: Selector) {
                self.action = (target as? NSObject).map { ($0, action) }
            }

            override func location(in view: UIView?) -> CGPoint {
                guard let view, let list = self.view else { return place }
                return list.convert(CGPoint(x: place.x, y: list.bounds.minY + place.y), to: view)
            }

            func send(_ state: UIGestureRecognizer.State) {
                phase = state
                if let action { action.target.perform(action.selector, with: self) }
            }
        }

        final class HandleInteraction: UITextInteraction {
            let handle = Handle()
            override var gesturesForFailureRequirements: [UIGestureRecognizer] { [handle] }
        }

        /// The end of a wrapped line has the offset at which the next line starts, but its handle is where the line ends.
        @Test
        func handleAtTheEndOfAWrappedLineIsTheOneThatMoves() async throws {
            let rig = await Self.makeRig([TextItem(id: "a", text: String(repeating: "word ", count: 40))])
            defer { rig.detach() }
            let interaction = HandleInteraction()
            interaction.handle.name = "UITextInteractionNameRangeAdjustment"
            rig.view.addGestureRecognizer(interaction.handle)
            let scroller = SelectionEdgeScroller(rig.view, following: interaction)
            let input = rig.view.contentView
            let wrap = try #require((1..<200).first { input.caretRect(for: Self.position(TextPosition(itemID: "a", offset: $0))).minY > 10 })
            let (start, end) = (TextPosition(itemID: "a", offset: wrap - 5), TextPosition(itemID: "a", offset: wrap))
            rig.controller.setSelection(DisplaySelection(anchor: start, focus: end))
            let line = try #require(input.selectionRects(for: DisplayTextRange(from: start, to: end)).first?.rect)
            interaction.handle.place = CGPoint(x: line.maxX, y: line.midY)
            interaction.handle.send(.began)
            #expect(rig.controller.dragAnchor?.anchor == start)
            interaction.handle.send(.ended)
            withExtendedLifetime(scroller) {}
        }

        /// Held at an edge, either handle selects from the other one to the finger, as far as the list goes and no
        /// farther, also while a reply streams in and the list follows it.
        @Test(arguments: [true, false], [true, false])
        func heldHandleScrolls(goesDown: Bool, isPinned: Bool) async throws {
            let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: isPinned ? .bottomPinned : .default))
            func row(_ index: Int) -> TextItem { TextItem(id: "r\(index)", text: "Row \(index) of the list") }
            controller.setItems((0..<60).map(row))
            let rig = HostRig(controller: controller, size: CGSize(width: 220, height: 300))
            defer { rig.detach() }
            rig.setInsets((top: 30, bottom: 20))
            #expect(await rig.settle() == nil)
            if !isPinned { rig.scroll(to: goesDown ? 100 : 700) }

            let interaction = HandleInteraction()
            interaction.handle.name = "UITextInteractionNameRangeAdjustment"
            rig.view.addGestureRecognizer(interaction.handle)
            let scroller = SelectionEdgeScroller(rig.view, following: interaction)
            let shown = try #require(controller.textPosition(atDocumentPoint: CGPoint(x: 20, y: rig.view.contentOffset.y + 150)))
            let (start, end) = (TextPosition(itemID: shown.itemID, offset: 0), TextPosition(itemID: shown.itemID, offset: 5))
            controller.setSelection(DisplaySelection(anchor: start, focus: end))
            let caret = try #require(controller.caretRect(for: goesDown ? end : start))
            interaction.handle.place = CGPoint(x: caret.midX, y: caret.midY - rig.view.contentOffset.y)
            interaction.handle.send(.began)

            // Away from the edges it stays.
            let top = rig.view.contentOffset.y
            interaction.handle.place.y = 150
            try await Task.sleep(for: .milliseconds(100))
            #expect(rig.view.contentOffset.y == top)

            interaction.handle.place.y = goesDown ? 290 : 10
            for index in 60..<90 {
                controller.replaceItems(index..<index, with: [row(index)])
                try await Task.sleep(for: .milliseconds(10))
            }
            func isAtLimit() -> Bool {
                let insets = rig.view.adjustedContentInset
                let limit = goesDown ? rig.view.contentSize.height + insets.bottom - rig.view.bounds.height : -insets.top
                return abs(rig.view.contentOffset.y - limit) < 1
            }
            for _ in 0..<500 where !isAtLimit() { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(100))
            #expect(isAtLimit())
            let selection = try #require(controller.selection)
            #expect(selection.anchor == (goesDown ? start : end))
            let finger = controller.textPosition(atDocumentPoint: interaction.handle.location(in: rig.view.contentView))
            #expect(selection.focus == finger)

            interaction.handle.send(.cancelled)
            #expect(controller.dragAnchor == nil)
            rig.scroll(to: 200)
            let rested = rig.view.contentOffset.y
            try await Task.sleep(for: .milliseconds(100))
            #expect(rig.view.contentOffset.y == rested)
            withExtendedLifetime(scroller) {}
        }
    #endif
}
