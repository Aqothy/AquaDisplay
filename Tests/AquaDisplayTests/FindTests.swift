import AquaText
import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaDisplay

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

@MainActor
final class FindTests {
    private var host = FakeDisplayHost()

    private func makeList(_ items: [any DisplayItem]) -> DisplayController {
        let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .default))
        controller.setItems(items)
        host.viewport = DisplayViewport(size: CGSize(width: 600, height: 200))
        controller.attach(host)
        return controller
    }

    private func expectInView(_ controller: DisplayController, _ location: SourceLocation = #_sourceLocation) {
        let rect = controller.activeFindMatch.flatMap(controller.rect)
        let view = CGRect(x: 0, y: host.viewportTop, width: 10_000, height: host.viewport?.visibleHeight ?? 0)
        #expect(rect.map(view.contains) == true, sourceLocation: location)
    }

    @Test func findsWhatAppleFinds() {
        func ranges(_ query: String, _ text: String, isCaseSensitive: Bool = false) -> [Range<Int>] {
            TextSearch.ranges(of: query, in: DisplayController.ReadText(text, runs: []), isCaseSensitive: isCaseSensitive)
        }
        #expect(ranges("aa", "aaaaa") == [0..<2, 2..<4])
        #expect(ranges("a", "xAa") == [1..<2, 2..<3])
        #expect(ranges("a", "xAa", isCaseSensitive: true) == [2..<3])
        #expect(ranges("חיפוש", "בדיקה של חיפוש בעברית") == [9..<14])
        #expect(ranges("café", "caf\u{00E9} and cafe\u{0301}") == [0..<4, 9..<14])
        #expect(ranges("hello", "😀hello😀HELLO") == [2..<7, 9..<14])
    }

    /// The same matches before and after placeholders expand, compared with a plain search of each item's text.
    @Test(arguments: 0..<20) func findsTheSameBeforeAndAfterItemsExpand(seed: UInt64) async {
        var rng = SystemRandomNumberGenerator()
        func words() -> String {
            (0..<Int.random(in: 1...30, using: &rng)).map { _ in ["needle", "hay", "né", "😀", "Needle\n"].randomElement(using: &rng) ?? "" }
                .joined(separator: " ")
        }
        var texts: [(id: String, text: String)] = []
        let items = (0..<40).map { index -> any DisplayItem in
            let parts = (0..<Int.random(in: 1...4, using: &rng)).map { _ in words() }
            guard Bool.random(using: &rng) else {
                texts.append(("\(index)", parts[0]))
                return TextItem(id: "\(index)", text: parts[0])
            }
            texts += parts.enumerated().map { ("group\(index)#\($0)", $1) }
            return LazyPlaceholderItem(id: "\(index)", groupID: "group\(index)", sourceText: "", expandedParts: parts)
        }
        let expected = texts.flatMap { id, text in
            text.ranges(of: /needle/.ignoresCase()).map { "\(id) \(NSRange($0, in: text))" }
        }
        let controller = makeList(items)
        for _ in 0..<2 {
            await controller.search(for: "needle").value
            #expect(controller.findMatches.map { "\($0.itemID) \(NSRange($0.range))" } == expected)
            for _ in expected {
                controller.stepFindMatch(forward: true)
                expectInView(controller)
            }
        }
    }

    @Test func startsInViewAndGoesRound() async {
        let controller = makeList((0..<80).map { TextItem(id: "\($0)", text: $0.isMultiple(of: 10) ? "needle" : "hay") })
        controller.scrollToItem("38")
        let top = host.viewportTop
        await controller.search(for: "needle").value
        #expect(controller.activeFindMatch?.itemID == "40")
        #expect(host.viewportTop == top)
        // None is in view, so it goes on to the next.
        controller.scrollToItem("41")
        await controller.search(for: "needle").value
        #expect(controller.activeFindMatch?.itemID == "50")
        expectInView(controller)
        for id in ["60", "70", "0", "10"] {
            controller.stepFindMatch(forward: true)
            #expect(controller.activeFindMatch?.itemID == id)
            expectInView(controller)
        }
        controller.stepFindMatch(forward: false)
        controller.stepFindMatch(forward: false)
        #expect(controller.activeFindMatch?.itemID == "70")
        // At the end of a chat, the last one is nearer than the first.
        controller.jumpToEnd()
        await controller.search(for: "needle").value
        #expect(controller.activeFindMatch?.itemID == "70")
        let end = host.viewportTop
        for query in ["", "nothing"] {
            await controller.search(for: query).value
            #expect(controller.activeFindMatch == nil)
            #expect(host.viewportTop == end)
        }
    }

    @Test func showsAMatchUnderTheFindBar() async throws {
        let text = String(repeating: "hay ", count: 14) + "needle"
        let controller = makeList((0..<60).map { TextItem(id: "\($0)", text: $0 == 30 ? text : "hay") })
        controller.scrollToItem("30")
        await controller.search(for: "needle").value
        let rect = try #require(controller.activeFindMatch.flatMap(controller.rect))
        #expect(rect.minX > 300)
        #expect(abs(rect.midY - host.viewportTop - 100) < 2)
    }

    @Test(arguments: [false, true]) func eachLetterSearchesFromWhereTheReaderWas(atEnd: Bool) async {
        let texts = ["need", "hay", "needle", "hay", "nee", "hay", "needless"].map { $0 + "\n" + String(repeating: "hay\n", count: 20) }
        let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .bottomPinned))
        controller.setItems((texts + [String(repeating: "hay\n", count: 20)]).enumerated().map { TextItem(id: "\($0)", text: $1) })
        host.viewport = DisplayViewport(size: CGSize(width: 600, height: 200))
        controller.attach(host)
        if !atEnd { controller.scrollToItem("1") }
        let top = host.viewportTop
        // At the end, the last match is the nearest.
        for (query, id) in [("needl", atEnd ? "6" : "2"), ("needless", "6"), ("needl", atEnd ? "6" : "2"), ("needlex", nil), ("nee", atEnd ? "6" : "2")] {
            await controller.search(for: query).value
            #expect(controller.activeFindMatch?.itemID == id)
            if id != nil { expectInView(controller) }
        }
        await controller.search(for: "").value
        #expect(host.viewportTop == top)
        #expect(controller.isFollowing == atEnd)
        // The reader went on from there, so it stays.
        await controller.search(for: "nee").value
        controller.stepFindMatch(forward: false)
        let (match, stepped) = (controller.activeFindMatch?.itemID, host.viewportTop)
        for query in ["ne", "nee", ""] {
            await controller.search(for: query).value
            #expect(query.isEmpty || controller.activeFindMatch?.itemID == match)
            #expect(host.viewportTop == stepped)
        }
    }

    @Test func goesToALineOfATallItemAtEachWidth() async {
        let lines = (0..<200).map { "line \($0) has words that take more room in a narrow view" + ($0.isMultiple(of: 50) ? " needle" : "") }
        let controller = makeList(
            [TextItem(id: "tall", text: lines.joined(separator: "\n"))] + (0..<200).map { TextItem(id: "\($0)", text: "hay") }
                + [TextItem(id: "last", text: "needle")])
        controller.scrollToItem("tall", offset: controller.layout.size(at: 0).height / 2)
        await controller.search(for: "needle").value
        #expect((2...3).contains(controller.find.activeIndex))
        expectInView(controller)
        controller.scrollToItem("last")
        // The tall item is out of view, and laid out for the old width.
        host.viewport = DisplayViewport(size: CGSize(width: 320, height: 200))
        controller.viewportDidChange()
        await controller.search(for: "needle").value
        for _ in controller.findMatches {
            controller.stepFindMatch(forward: false)
            expectInView(controller)
        }
    }

    /// Matches are where Core Text draws their glyphs, but for the kerning between two odd characters that a match ends
    /// between, which is up to 1.84 points at these sizes.
    @Test(arguments: 0..<20) func highlightsWhereTheTextIsDrawn(seed: Int) {
        let words = ["AV", "To", "office", " ", "  ", "W.", "10:30", "é", "e\u{301}", "—", "it’s", "“x”", "…", "漢字", "😀", "🇨🇦", "\n", "नमस्ते"]
        var (styled, ranges) = (StyledText(), [Range<Int>]())
        for _ in 0..<40 {
            // The font draws two dashes as one glyph.
            guard let word = words.randomElement(), !styled.text.hasSuffix(word) else { continue }
            let start = styled.length
            styled.append(word, font: .system(size: [13, 15, 22].randomElement() ?? 15))
            if word != "\n", Bool.random() { ranges.append(start..<styled.length) }
        }
        let layout = TextLayoutEngine.layout(styled, width: .random(in: 80...400))
        let text = styled.text as NSString
        let typesetter = CTTypesetterCreateWithAttributedString(StyledText.attributedSlice(of: text, range: 0..<text.length, runs: styled.runs))
        let expected = ranges.flatMap { range in
            layout.lines.filter { $0.range.overlaps(range) }.map { line -> (x: CGFloat, width: CGFloat) in
                let drawn = CTTypesetterCreateLine(typesetter, CFRange(location: line.range.lowerBound, length: line.range.count))
                var (x, width) = (line.x, CGFloat(0))
                for run in CTLineGetGlyphRuns(drawn) as? [CTRun] ?? [] {
                    let count = CTRunGetGlyphCount(run)
                    var (indices, advances) = ([CFIndex](repeating: 0, count: count), [CGSize](repeating: .zero, count: count))
                    CTRunGetStringIndices(run, CFRange(), &indices)
                    CTRunGetAdvances(run, CFRange(), &advances)
                    for (index, advance) in zip(indices, advances) {
                        if index < range.lowerBound { x += advance.width } else if index < range.upperBound { width += advance.width }
                    }
                }
                return (x, width)
            }
        }
        let rects = layout.highlightRects(for: ranges)
        #expect(rects.count == expected.count)
        for (rect, expected) in zip(rects, expected) {
            #expect(abs(rect.minX - expected.x) < 2 && abs(rect.width - expected.width) < 2, "\(styled.text.debugDescription)")
        }
    }

    @Test func scrollsWideCodeSideways() async throws {
        let controller = makeList([WideCodeTestItem(id: "wide", code: "needle" + String(repeating: "a", count: 200) + "needle")])
        await controller.search(for: "needle").value
        #expect(controller.scrollableRegionOffsets["wide"] == nil)
        controller.stepFindMatch(forward: true)
        let (rect, x) = (try #require(controller.activeFindMatch.flatMap(controller.rect)), try #require(controller.scrollableRegionOffsets["wide"]))
        #expect(x <= rect.minX && rect.maxX <= x + 600)
        controller.stepFindMatch(forward: true)
        #expect(controller.scrollableRegionOffsets["wide"] == 0)
    }

    @Test func findsTheWordsOfAttachments() async {
        struct Chip: TextAttachmentDrawing {
            func draw(in rect: CGRect, of context: CGContext, color: CGColor, colors: any TextColorResolving) {}
        }
        let font = TextFont.system(size: 15)
        var styled = StyledText("Read ", font: font)
        styled.append(TextAttachment(size: CGSize(width: 56, height: 18), centeredIn: font, text: "Reuters", content: Chip()), font: font)
        styled.append(" today", font: font)
        let controller = makeList([TextItem(id: "chip", styledText: styled)])
        await controller.search(for: "reuters").value
        #expect(controller.findMatches.map(\.range) == [5..<6])
        #expect(controller.activeFindMatch.flatMap(controller.rect).map { abs($0.width - 56) < 1 } == true)
        await controller.search(for: "today").value
        #expect(controller.findMatches.map(\.range) == [7..<12])
        // Both are the chip.
        await controller.search(for: "r").value
        #expect(controller.findMatches.map(\.range) == [0..<1, 5..<6])
    }

    @Test func findsTextThatCannotBeSelectedButNoImages() async {
        struct Disclosure: AccessibleDisplayItem, Equatable {
            let id: String
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: 32)
            }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem {
                EmptyPreparedItem(width: constraint.width, height: 32)
            }
            func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
                DisplayAccessibilityDescriptor(label: "Thought about needle", role: .disclosure(isExpanded: false))
            }
        }
        var bubble = TextItem(id: "bubble", text: "My needle")
        bubble.isSelectable = false
        let controller = makeList([
            bubble, Disclosure(id: "thinking"),
            ImageItem(id: "image", source: .key(DisplayImageKey("k")), sizing: .aspectRatio(1.5), accessibilityLabel: "A needle"),
        ])
        await controller.search(for: "needle").value
        #expect(controller.findMatches.map(\.itemID) == ["bubble", "thinking"])
        #expect(controller.findMatches.compactMap(controller.rect).map { $0.width < 100 } == [true, false])
    }

    @Test func staysAtItsMatchWhileItemsChange() async throws {
        let controller = makeList([TextItem(id: "a", text: "needle needle"), TextItem(id: "live", text: "")] + (0..<20).map { TextItem(id: "\($0)", text: "hay") })
        await controller.search(for: "needle").value
        controller.stepFindMatch(forward: true)
        for count in 1...50 {
            controller.updateItems([(1, TextItem(id: "live", text: String(repeating: "needle ", count: count)))])
            await Task.yield()
        }
        try await TestImageHelpers.waitUntil { controller.findMatches.count == 52 }
        controller.replaceItems(0..<0, with: [TextItem(id: "older", text: "needle")])
        try await TestImageHelpers.waitUntil { controller.findMatches.count == 53 }
        #expect(controller.activeFindMatch?.itemID == "a")
        #expect(controller.find.activeIndex == 2)
        #expect(host.viewportTop == controller.layout.frame(forItemAt: 1).minY)
        controller.replaceItems(1..<2, with: [])
        try await TestImageHelpers.waitUntil { controller.findMatches.count == 51 }
        #expect(controller.activeFindMatch != nil)
    }

    @Test func anotherViewOfTheListShowsNoMatches() async {
        let controller = makeList([TextItem(id: "a", text: "needle")])
        await controller.search(for: "needle").value
        let other = FakeDisplayHost()
        controller.attach(other)
        #expect(controller.host === other)
        #expect(controller.findMatches.isEmpty)
    }
}

#if os(macOS)
    @Suite(.serialized)
    @MainActor
    struct FindBarTests {
        private let pasteboard = NSPasteboard(name: .find)

        private func show(_ items: [any DisplayItem]) async throws -> (window: NSWindow, document: DisplayDocumentView) {
            let size = NSSize(width: 600, height: 320)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            let scrollView = NSScrollView(frame: NSRect(origin: .zero, size: size))
            let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: .default))
            controller.waitsForLayouts()
            controller.setItems(items)
            let document = DisplayDocumentView(controller: controller)
            document.mounter.overlayHost.isVoiceOverOn = { false }
            scrollView.documentView = document
            window.isReleasedWhenClosed = false
            window.contentView = scrollView
            window.layoutIfNeeded()
            try await TestImageHelpers.waitUntil { !controller.isAwaitingInitialAlignment }
            return (window, document)
        }

        private func search(_ document: DisplayDocumentView, for query: String) {
            pasteboard.clearContents()
            pasteboard.setString(query, forType: .string)
            document.controller.presentFind()
        }

        private func menuItem(_ action: NSTextFinder.Action) -> NSMenuItem {
            let item = NSMenuItem(title: "", action: #selector(DisplayDocumentView.performTextFinderAction(_:)), keyEquivalent: "")
            item.tag = action.rawValue
            return item
        }

        private func press(_ key: String, in document: DisplayDocumentView) throws -> Bool {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: key,
                    charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
            return document.performKeyEquivalent(with: event)
        }

        @Test func barFindsGoesOnAndCloses() async throws {
            let (window, document) = try await show((0..<60).map { TextItem(id: "\($0)", text: $0 == 5 ? "needle" : $0 == 45 ? "NEEDLE" : "hay") })
            let controller = document.controller
            #expect(document.validateMenuItem(menuItem(.showFindInterface)))
            #expect(!document.validateMenuItem(menuItem(.replace)))
            search(document, for: "needle")
            let bar = try #require(document.findBar)
            try await TestImageHelpers.waitUntil { bar.countLabel.stringValue == "1/2" }
            window.layoutIfNeeded()
            #expect(bar.frame.size == CGSize(width: 320, height: 36))
            #expect(bar.superview?.bounds.contains(bar.frame) == true)
            // The text stays where it is when the field gets the focus again.
            func textFrame() -> NSRect? { bar.searchField.currentEditor()?.superview.map { $0.convert($0.bounds, to: bar) } }
            let text = textFrame()
            window.makeFirstResponder(document)
            bar.searchField.selectText(nil)
            #expect(text != nil && textFrame() == text)
            let matches = document.mounter.mounted["5"]?.layer.sublayers?.compactMap { ($0 as? CAShapeLayer)?.path }
            #expect(matches?.count == 1)

            document.performTextFinderAction(menuItem(.nextMatch))
            #expect(bar.countLabel.stringValue == "2/2")
            #expect(bar.countLabel.cell?.accessibilityValue() as? String == "2 of 2")
            #expect(document.viewportTop > 0)
            bar.caseButton.performClick(nil)
            try await TestImageHelpers.waitUntil { bar.countLabel.stringValue == "1/1" }
            #expect(controller.activeFindMatch?.itemID == "5")
            let top = document.viewportTop
            bar.search(for: "nothing")
            try await TestImageHelpers.waitUntil { bar.countLabel.stringValue == "0/0" }
            #expect(bar.countLabel.cell?.accessibilityValue() as? String == "No results")
            #expect(document.viewportTop == top)
            #expect(pasteboard.string(forType: .string) == "nothing")

            window.makeFirstResponder(document)
            document.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            #expect(!document.isFindBarVisible)
            #expect(controller.find.query.isEmpty)
        }

        @Test func commandFWorksFromOtherViewsThatDoNotFindThemselves() async throws {
            let (window, document) = try await show([TextItem(id: "a", text: "needle")])
            let (field, editor) = (NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24)), NSTextView())
            editor.usesFindBar = true
            for view in [field, editor] { window.contentView?.addSubview(view) }
            for (view, finds) in [(nil, true), (field, true), (document, true), (editor, false)] as [(NSView?, Bool)] {
                window.makeFirstResponder(view)
                #expect(try press("f", in: document) == finds)
                #expect(document.isFindBarVisible == finds)
                document.controller.dismissFind()
            }
            // Closing the bar leaves the focus where the reader went from it.
            document.controller.presentFind()
            window.makeFirstResponder(field)
            document.controller.dismissFind()
            #expect(field.currentEditor() != nil)
        }

        @Test func selectionAndOtherAppsSetTheQuery() async throws {
            let (window, document) = try await show(["a", "b", "c"].map { TextItem(id: $0, text: "Alpha Bravo Charlie") })
            defer { withExtendedLifetime(window) {} }
            let controller = document.controller
            search(document, for: "Alpha")
            controller.dismissFind()
            func select(_ start: (String, Int), _ end: (String, Int)) {
                window.makeFirstResponder(document)
                controller.setSelection(
                    DisplaySelection(anchor: TextPosition(itemID: end.0, offset: end.1), focus: TextPosition(itemID: start.0, offset: start.1)))
            }
            for key in ["f", "e"] {
                select(("b", 6), ("b", 11))
                #expect(try press(key, in: document))
                try await TestImageHelpers.waitUntil { document.findBar?.countLabel.stringValue == "2/3" }
                #expect(pasteboard.string(forType: .string) == "Bravo")
                #expect(try press("g", in: document))
                #expect(controller.activeFindMatch?.itemID == "c")
                controller.dismissFind()
            }
            // One over several lines isn't searched for.
            select(("a", 6), ("b", 5))
            #expect(try press("f", in: document))
            #expect(document.findBar?.searchField.stringValue == "Bravo")
            // Nor is an old one, once the reader types.
            select(("a", 0), ("a", 5))
            document.findBar?.search(for: "Charlie")
            document.findBar?.searchField.selectText(nil)
            #expect(try press("f", in: document))
            #expect(document.findBar?.searchField.stringValue == "Charlie")
            controller.dismissFind()
            controller.setSelection(nil)
            search(document, for: "Charlie")
            try await TestImageHelpers.waitUntil { controller.activeFindMatch?.range == 12..<19 }
        }
    }
#endif
