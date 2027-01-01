import CoreGraphics
import Foundation
import Synchronization
import Testing

@testable import AquaDisplay
@testable import AquaText

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// A static label whose role and text a test can change under one ID.
/// Drives the platform hosts with the input a reader gives them: the mouse, keys, and menus on
/// macOS, and UIKit's text interaction on iOS.
@MainActor
struct ReaderInputTests {
    /// A click or a tap on a link opens it, unless the app takes it or it does something else.
    @Test
    func aLinkOpensUnlessTheAppTakesIt() async throws {
        let text = NSMutableAttributedString(string: "Read the docs now")
        let docs = try #require(URL(string: "https://a.b/docs"))
        text.addAttribute(.link, value: docs, range: NSRange(location: 9, length: 4))
        let rig = await Self.makeRig([
            TextItem(id: "a", styledText: StyledText(text, font: .system(size: 14)))
        ])
        defer { rig.detach() }
        func point(_ offset: Int) throws -> CGPoint { try Self.point(rig, TextPosition(itemID: "a", offset: offset)) }
        #if os(macOS)
            func tap(_ offset: Int) throws { try Self.press(rig, from: point(offset)) }
        #else
            final class Tap: UITapGestureRecognizer {
                var point = CGPoint.zero
                override func location(in view: UIView?) -> CGPoint { point }
            }
            func tap(_ offset: Int) throws {
                let tap = Tap()
                tap.point = try point(offset)
                rig.view.handleTap(tap)
            }
        #endif
        try tap(2)
        #expect(rig.opened.isEmpty)
        try tap(11)
        #expect(rig.opened == [docs])
        #if os(macOS)
            try Self.press(rig, from: point(10), to: point(12))
            try Self.press(rig, from: point(11), clicks: 2)
            try Self.press(rig, from: point(11), modifiers: .shift)
            #expect(rig.opened == [docs])
            let menu = try #require(rig.view.menu(for: Self.event(.rightMouseDown, at: point(11), in: rig)))
            #expect(menu.items.first?.title == "Open Link")
            menu.performActionForItem(at: 0)
            #expect(rig.opened == [docs, docs])
        #endif
        let before = rig.opened
        rig.view.onTapItem = { _, _ in true }
        try tap(11)
        #expect(rig.opened == before)
    }

    /// Text with links that can't be selected, as an app's own item can be.
    private struct Bubble: SelectableDisplayItem {
        var item: TextItem
        var id: String { item.id }
        var isSelectable: Bool { false }
        func isContentEqual(to other: any DisplayItem) -> Bool { (other as? Self)?.item.isContentEqual(to: item) == true }
        func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
            item.estimatedSize(for: constraint, context: context)
        }
        func prepare(
            for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
        ) -> any DisplayPreparedItem {
            item.prepare(for: constraint, context: context, previous: previous)
        }
        func selectableText(context: DisplayContext) -> String? { nil }
        func selectableUTF16Length(context: DisplayContext) -> Int? { nil }
    }

    /// A link, an image, and any item that the app gives one have a menu, all over and nowhere else.
    @Test
    func anythingCanHaveAMenu() async throws {
        let docs = try #require(URL(string: "https://a.b/docs"))
        var text = StyledText("Read ", font: .system(size: 14))
        text.append("the long docs that go on over two or three lines", font: .system(size: 14), style: TextRunStyle(linkIndex: text.link(docs)))
        text.append(" now", font: .system(size: 14))
        var mine = StyledText("Mine ", font: .system(size: 14))
        mine.append("link", font: .system(size: 14), style: TextRunStyle(linkIndex: mine.link(docs)))
        var bubble = Bubble(item: TextItem(id: "bubble", styledText: mine, insets: DisplayEdgeInsets(horizontal: 8, vertical: 8)))
        (bubble.item.backgroundColor, bubble.item.cornerRadius) = (.secondary, 12)
        let image = ImageItem(
            id: "image", source: .key(DisplayImageKey("x")), sizing: .aspectRatio(2), insets: DisplayEdgeInsets(horizontal: 20, vertical: 10),
            cornerRadius: 5)
        let rig = await Self.makeRig([TextItem(id: "text", styledText: text), bubble, image, TextItem(id: "table", text: "a\tb")])
        defer { rig.detach() }
        let controller = rig.controller
        rig.view.itemMenu = { target in
            guard target.link == nil, target.itemID != "text" else { return [] }
            return [DisplayMenuAction(title: target.itemID + (target.image == nil ? "" : " slot")) {}]
        }
        let link = controller.textRects(5..<53, inItem: "text")
        #expect(link.count > 1)
        let imageFrame = controller.layout.frame(forItemAt: 2).insetBy(dx: 20, dy: 10)
        var (rng, seen) = (TestRNG(seed: 0x3E_0717), Set<String>())
        for _ in 0..<2_000 {
            let point = CGPoint(x: .random(in: 0..<220, using: &rng), y: .random(in: 0..<controller.layout.totalHeight, using: &rng))
            let isLink = controller.link(atDocumentPoint: point) != nil
            let place = controller.menuPlace(at: point)
            let titles = place.map { rig.view.menuActions(on: $0).map(\.title) } ?? []
            if isLink {
                #expect(titles == ["Open Link", "Copy Link"])
                // Also in an item that can't be selected.
                #expect(place?.target.itemID == "bubble" ? place?.rects.count == 1 : place?.rects == link)
                #expect(place?.rects.contains { $0.contains(point) } == true)
            } else if controller.layout.frame(forItemAt: 1).contains(point) {
                #expect(titles == ["bubble"] && place?.cornerRadius == 12)
            } else if imageFrame.contains(point) {
                #expect(titles == ["image slot"] && place?.rects == [imageFrame] && place?.cornerRadius == 5)
            } else {
                let index = controller.layout.index(at: point)
                #expect(titles == (index.map { controller.items[$0].id }.flatMap { $0 == "text" ? nil : [$0] } ?? []))
                #expect(place?.rects == index.map { [controller.layout.frame(forItemAt: $0)] })
            }
            #if os(macOS)
                let menu = rig.view.menu(for: try Self.event(.rightMouseDown, at: point, in: rig))
                #expect(Array((menu?.items ?? []).prefix(titles.count).map(\.title)) == titles)
                // A right click on text also selects the word and has its menu.
                #expect((menu?.items.contains { $0.title == "Look Up" } == true) == controller.isOnText(at: point))
                controller.setSelection(nil)
            #endif
            // UIKit lifts what shows of it, such as some lines of a link.
            let edge = CGFloat.random(in: point.y - 30...point.y, using: &rng)
            let shown = place?.rects(in: CGRect(x: 0, y: edge, width: 220, height: 40)) ?? []
            #expect(place == nil || !shown.isEmpty && shown.allSatisfy { !$0.isEmpty && $0.minY >= edge && $0.maxY <= edge + 40 })
            seen.formUnion(isLink ? ["link in \(place?.target.itemID ?? "")"] : titles)
        }
        #expect(seen == ["link in text", "link in bubble", "bubble", "image", "image slot", "table"], "\(seen)")
        // While new text is laid out, what shows is still there to press.
        let onLink = CGPoint(x: link[0].midX, y: link[0].midY)
        controller.updating {
            controller.updateItems([(0, TextItem(id: "text", text: "Other"))])
            #expect(controller.menuPlace(at: onLink)?.rects == link)
        }
    }

    /// Two taps or clicks on an item that can't be selected select nothing, also not in the item beside it.
    @Test
    func anItemThatCannotBeSelectedSelectsNothingElse() async throws {
        let rig = await Self.makeRig(["a", "b", "c"].map { id in
            let item = TextItem(id: id, text: "some words")
            return id == "b" ? Bubble(item: item) : item
        })
        defer { rig.detach() }
        for (index, x) in [(0, 10.0), (1, 10), (1, 215), (2, 10)] {
            let point = CGPoint(x: x, y: rig.controller.layout.frame(forItemAt: index).midY)
            #if os(macOS)
                try Self.press(rig, from: point, clicks: 2)
                #expect(rig.controller.selectedText() == (index == 1 ? "" : "some"))
                try Self.press(rig, from: point)
            #else
                let input = rig.view.contentView
                #expect(input.interactionShouldBegin(UITextInteraction(for: .nonEditable), at: point) == (index != 1))
            #endif
        }
    }

    #if os(macOS)
        /// Text with a menu of its own still has that of the selection, all over the highlight.
        @Test
        func aHighlightHasItsMenuWhereTheItemHasOneToo() async throws {
            let rig = await Self.makeRig([TextItem(id: "text", text: "One\n\nTwo")])
            defer { rig.detach() }
            rig.view.itemMenu = { _ in [DisplayMenuAction(title: "Reply") {}] }
            rig.controller.selectAll()
            let blank = try #require(rig.controller.caretRect(for: TextPosition(itemID: "text", offset: 4)))
            let menu = rig.view.menu(for: try Self.event(.rightMouseDown, at: CGPoint(x: blank.minX + 1, y: blank.midY), in: rig))
            #expect(menu?.items.map(\.title).contains("Reply") == true && menu?.items.map(\.title).contains("Copy") == true)
        }
    #endif

    /// How much longer the random tests run than while you edit, as `verify.sh` does under Address Sanitizer. On iOS
    /// always, as only these tests drive its view, and none of them run while you edit.
    nonisolated static let scale: Int = {
        #if os(iOS)
            4
        #else
            fuzzScale
        #endif
    }()

    static let words = ["alpha beta gamma delta epsilon zeta eta theta", "one two three", "", "last words here"]

    static func makeRig(_ items: [any DisplayItem]? = nil) async -> HostRig {
        let controller = DisplayController(
            configuration: DisplayConfiguration(layout: ListLayout(horizontalPadding: 10)))
        controller.setItems(items ?? words.enumerated().map { TextItem(id: "i\($0.offset)", text: $0.element) })
        let rig = HostRig(controller: controller, size: CGSize(width: 220, height: 300))
        let error = await rig.settle()
        #expect(error == nil)
        return rig
    }

    static func randomPosition(_ rng: inout TestRNG) -> TextPosition {
        let item = rng.pick([0, 1, 3])
        return TextPosition(itemID: "i\(item)", offset: rng.int(in: 0..<(words[item].utf16.count + 1)))
    }

    static func point(_ rig: HostRig, _ position: TextPosition) throws -> CGPoint {
        let caret = try #require(rig.controller.caretRect(for: position))
        return CGPoint(x: caret.minX, y: caret.midY)
    }

    /// Reds that only a wide display can tell apart stay apart on one, and moving between displays draws them again.
    @Test
    func wideColorsShowOnWideDisplays() async throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let rows = try [0, 0.1, 0.2].enumerated().map { index, green in
            ColorRow(id: "\(index)", color: try #require(CGColor(colorSpace: space, components: [1, green, 0, 1])))
        }
        let rig = await Self.makeRig(rows)
        defer { rig.detach() }
        for isWide in [true, false, true] {
            rig.setWideGamut(isWide)
            #expect(await rig.settle() == nil)
            #expect(Set(rig.firstPixels).count == (isWide ? 3 : 1))
        }
    }

    /// The image a reader sees at a point is the last one drawn there.
    @Test(arguments: 0..<2)
    func findsTheImageUnderAPoint(seed: UInt64) async throws {
        struct Pictures: DisplayItem, Equatable {
            let id: String
            let frames: [CGRect]
            struct Prepared: ImagePreparedItem {
                let size: CGSize
                let slots: [DisplayImageSlot]
                func imageSlots() -> [DisplayImageSlot] { slots }
                func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
            }
            func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
                CGSize(width: constraint.width, height: 200)
            }
            func prepare(
                for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
            ) -> any DisplayPreparedItem {
                Prepared(
                    size: estimatedSize(for: constraint, context: context),
                    slots: frames.enumerated().map {
                        DisplayImageSlot(id: "\($0)", frame: $1, source: .key(PictureProvider.key($0)))
                    })
            }
        }
        var rng = TestRNG(seed: seed)
        let frames = (0..<5).map { _ in
            CGRect(x: rng.int(in: 0..<150), y: rng.int(in: 0..<150), width: rng.int(in: 1..<80), height: rng.int(in: 1..<80))
        }
        let rig = await Self.makeRig([TextItem(id: "text", text: "no images"), Pictures(id: "a", frames: frames)])
        defer { rig.detach() }
        for _ in 0..<200 {
            let point = CGPoint(x: rng.int(in: 0..<200), y: rng.int(in: 0..<200))
            let expected = frames.lastIndex { $0.contains(point) }.map(String.init)
            #expect(rig.controller.imageSlot(inItem: "a", at: point)?.id == expected)
        }
        #expect(rig.controller.imageSlot(inItem: "text", at: .zero) == nil)
        #expect(rig.controller.imageSlot(inItem: "gone", at: .zero) == nil)
    }

    /// By its ID, a program that drives the app, such as a UI test, finds a row.
    @Test func aRowIsFoundByItsID() async {
        let rig = await Self.makeRig([TextItem(id: "a", text: "first"), TextItem(id: "b", text: "second")])
        defer { rig.detach() }
        #if os(macOS)
            let ids = Self.elementsForVoiceOver(rig).map { ($0 as? any NSAccessibilityProtocol)?.accessibilityIdentifier() }
        #else
            let ids = Self.elementsForVoiceOver(rig).map { ($0 as? any UIAccessibilityIdentification)?.accessibilityIdentifier }
        #endif
        #expect(ids == ["a", "b"])
    }

    /// A highlight stays on its text when the text wraps elsewhere.
    @Test
    func aHighlightFollowsItsText() async {
        let rig = await Self.makeRig()
        defer { rig.detach() }
        rig.controller.setSelection(
            DisplaySelection(anchor: TextPosition(itemID: "i0", offset: 6), focus: TextPosition(itemID: "i1", offset: 3)))
        rig.layOut()
        rig.resize(to: CGSize(width: 120, height: 300))
        #expect(await rig.settle() == nil)
        #expect(rig.snapshot().difference(from: rig.reference(), tolerance: 3) == nil)
    }

    /// Every row shows its own overlay and no others do, though the app replaced, moved, or scrolled
    /// away the rows while it filled one.
    @Test(arguments: ["replace", "insert", "scroll"])
    func overlaysBelongToTheirRows(change: String) async {
        final class Provider: DisplayOverlayProvider {
            var change: (() -> Void)?
            var shown: [ObjectIdentifier: (view: DisplayPlatformView, slot: String)] = [:]
            func makeOverlayView(reuseIdentifier: String) -> DisplayPlatformView { DisplayPlatformView() }
            func configureOverlayView(_ view: DisplayPlatformView, for slot: DisplayOverlaySlot) {
                shown[ObjectIdentifier(view)] = (view, slot.id)
                if ["a2", "b2"].contains(slot.id) { change.take()?() }
            }
        }
        func rows(_ name: String) -> [OverlayTestItem] {
            (0..<200).map { OverlayTestItem(id: "\(name)\($0)", label: "", height: 40) }
        }
        let rig = await Self.makeRig(rows("a"))
        defer { rig.detach() }
        let provider = Provider()
        rig.view.overlayProvider = provider
        #expect(await rig.settle() == nil)
        provider.change = { [weak rig] in
            switch change {
            case "replace": rig?.controller.setItems(rows("c"))
            case "insert": rig?.controller.replaceItems(0..<0, with: [GatedItem(id: "header", height: 40)])
            default: rig?.scroll(to: 6_000)
            }
            rig?.layOut()
        }
        if change == "replace" { rig.view.reloadOverlays() } else { rig.controller.setItems(rows("b")) }
        #expect(await rig.settle() == nil)
        let visible = provider.shown.values.filter { !$0.view.isHidden && $0.view.superview != nil }
        #expect(provider.change == nil && visible.count >= 6)
        for (view, slot) in visible {
            let row = rig.controller.layout.index(at: CGPoint(x: view.frame.midX, y: view.frame.midY))
            #expect(row.map { rig.controller.items[$0].id } == slot)
            #expect(abs(view.frame.midY - rig.visibleRect.midY) < 1_000, "\(slot)")
        }
    }

    /// Text streaming into a tall item draws the band it changes and leaves the others alone, also when
    /// what it paints gets narrower or wider.
    @Test
    func streamingDrawsOnlyTheBandThatChanged() async {
        let count = CountedItem.Count()
        let height = DisplayItemLayer.bandHeight * 2
        let rig = await Self.makeRig([CountedItem(id: "a", count: count, height: height)])
        defer { rig.detach() }
        rig.resize(to: CGSize(width: 220, height: height))
        #expect(await rig.settle() == nil)
        #expect(count.drawn.withLock { $0 } >= 2)
        for revision in 1...5 {
            count.drawn.withLock { $0 = 0 }
            rig.controller.updateItems([(0, CountedItem(id: "a", count: count, height: height, revision: revision))])
            #expect(await rig.settle() == nil)
            #expect(count.drawn.withLock { $0 } == 1)
        }
    }

    #if os(macOS)
        static func event(
            _ type: NSEvent.EventType, at point: CGPoint, in rig: HostRig, clicks: Int = 1,
            modifiers: NSEvent.ModifierFlags = []
        ) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: rig.view.convert(point, to: nil), modifierFlags: modifiers, timestamp: 0,
                    windowNumber: rig.window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks,
                    pressure: 1))
        }

        /// Presses at `start`, drags to `end` if given, and releases.
        static func press(
            _ rig: HostRig, from start: CGPoint, to end: CGPoint? = nil, clicks: Int = 1,
            modifiers: NSEvent.ModifierFlags = []
        ) throws {
            rig.window.events = [try event(.leftMouseUp, at: end ?? start, in: rig)]
            if let end { rig.window.events.insert(try event(.leftMouseDragged, at: end, in: rig), at: 0) }
            rig.view.mouseDown(with: try event(.leftMouseDown, at: start, in: rig, clicks: clicks, modifiers: modifiers))
        }

        static func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws
            -> NSEvent
        {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                    context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                    keyCode: code))
        }

        @Test(arguments: 0..<UInt64(4))
        func draggingSelectsBetweenTwoPoints(seed: UInt64) async throws {
            var rng = TestRNG(seed: 0xD4A6_0000 ^ seed)
            let rig = await Self.makeRig()
            defer { rig.detach() }
            let controller = rig.controller
            for _ in 0..<15 {
                let a = try Self.point(rig, Self.randomPosition(&rng))
                let b = try Self.point(rig, Self.randomPosition(&rng))
                guard hypot(a.x - b.x, a.y - b.y) > 4 else { continue }
                // What the points hit, as a wrapped line's end draws at the start of the next.
                let from = try #require(controller.textPosition(atDocumentPoint: a))
                let to = try #require(controller.textPosition(atDocumentPoint: b))
                controller.setSelection(nil)
                try Self.press(rig, from: a, to: b)
                #expect(controller.selection == DisplaySelection(anchor: from, focus: to))
                #expect(controller.dragAnchor == nil)

                // Double-clicking and dragging covers whole words from either side.
                try Self.press(rig, from: a, to: b, clicks: 2)
                let first = try #require(controller.wordRange(around: from))
                let last = try #require(controller.wordRange(around: to))
                let ends = controller.orderedSelection()
                let covered = controller.isBefore(from, to) == true ? (first.anchor, last.focus) : (last.anchor, first.focus)
                #expect(ends.map { controller.items[$0.start.index].id } == covered.0.itemID)
                #expect(ends?.start.offset == covered.0.offset && ends?.end.offset == covered.1.offset)
            }
            // A click clears, and a triple click takes the paragraph.
            try Self.press(rig, from: Self.point(rig, TextPosition(itemID: "i1", offset: 5)))
            #expect(controller.selection == nil)
            try Self.press(rig, from: Self.point(rig, TextPosition(itemID: "i1", offset: 5)), clicks: 3)
            #expect(controller.selectedText() == Self.words[1])
        }

        @Test
        func tappingAnItemTheAppHandlesSelectsNothing() async throws {
            let rig = await Self.makeRig()
            defer { rig.detach() }
            var tapped: [String] = []
            rig.view.onTapItem = { id, _ in
                tapped.append(id)
                return id == "i1"
            }
            try Self.press(rig, from: Self.point(rig, TextPosition(itemID: "i1", offset: 5)), clicks: 2)
            #expect(tapped == ["i1"] && rig.controller.selection == nil)
        }

        @Test
        func theContextMenuActsOnTheWordUnderIt() async throws {
            let rig = await Self.makeRig()
            defer { rig.detach() }
            let controller = rig.controller
            var offered: [String] = []
            rig.view.menuActions = { context in
                offered.append(context.selectedText)
                return [DisplayMenuAction(title: "Quote") { offered.append("quoted") }]
            }
            let caret = try Self.point(rig, TextPosition(itemID: "i1", offset: 5))
            let menu = try #require(rig.view.menu(for: try Self.event(.rightMouseDown, at: caret, in: rig)))
            #expect(controller.selectedText() == "two")
            #expect(menu.items.prefix(3).map(\.title) == ["Look Up", "Copy", "Quote"])
            menu.performActionForItem(at: 2)
            #expect(offered == ["two", "quoted"])
            #expect(menu.items.prefix(2).allSatisfy { rig.view.validateMenuItem($0) })

            // Inside a selection it keeps the selection; off the text there is no menu.
            controller.selectAll()
            let everything = controller.selection
            _ = rig.view.menu(for: try Self.event(.rightMouseDown, at: caret, in: rig))
            #expect(controller.selection == everything)
            controller.setSelection(nil)
            let elsewhere = try Self.event(.rightMouseDown, at: CGPoint(x: 215, y: 290), in: rig)
            #expect(rig.view.menu(for: elsewhere) == nil)
            #expect(!rig.view.validateMenuItem(menu.items[1]))
        }

        /// Right beside the selection, the context menu acts on the word under it, not the selected one.
        @Test
        func theContextMenuTakesTheWordBesideTheSelection() async throws {
            let text = StyledText("日本語を勉強する", font: .system(size: 24))
            let rig = await Self.makeRig([TextItem(id: "a", styledText: text)])
            defer { rig.detach() }
            for (offset, word) in [(3, "を"), (4, "勉強"), (5, "勉強"), (6, "する")] {
                rig.controller.setSelection(DisplaySelection(
                    anchor: TextPosition(itemID: "a", offset: 4), focus: TextPosition(itemID: "a", offset: 6)))
                let caret = try Self.point(rig, TextPosition(itemID: "a", offset: offset))
                _ = rig.view.menu(for: try Self.event(.rightMouseDown, at: CGPoint(x: caret.x + 15, y: caret.y), in: rig))
                #expect(rig.controller.selectedText() == word)
            }
        }

        /// Random clicks, drags, and shift-clicks select what they select in an `NSTextView`, but for one thing: right of a
        /// paragraph's end, a text view takes the paragraph's break too. This view stops at the text, so that pasting a
        /// copied line, a command for one, doesn't add a line.
        @Test(arguments: 0..<UInt64(10 * scale))
        func clicksAndDragsSelectWhatATextViewDoes(seed: UInt64) async throws {
            var rng = TestRNG(seed: 0xC11C_0000 ^ seed)
            // The end nearer to a shift-click moves, which a text view finds by characters and this view by UTF-16
            // units. So emoji are only in the texts without one.
            let hasEmoji = seed.isMultiple(of: 3)
            let words = ["word", "two words.", "Hi! Yes", "日本語を勉強", "it's", hasEmoji ? "é👩‍👩‍👧" : "é", "3.14", "a-b", "(paren)"]
            let paragraphs = (0..<rng.int(in: 2..<5)).map { _ in
                (0..<rng.int(in: 0..<rng.pick([1, 3, 14]))).map { _ in rng.pick(words) }.joined(separator: " ")
            }
            let (text, font) = (paragraphs.joined(separator: "\n") + "!", NSFont.systemFont(ofSize: 16))
            let rig = await Self.makeRig([TextItem(id: "a", styledText: StyledText(text, font: TextFont(font: font)))])
            defer { rig.detach() }
            let entry = try #require(rig.controller.preparedEntry(forItemID: "a")?.content as? TextItem.Prepared)
            let lines = entry.layout.lines
            let origin = rig.controller.layout.frame(forItemAt: 0).origin

            let window = ScriptedWindow(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 900), styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let reference = NSTextView(frame: window.frame)
            reference.isEditable = false
            reference.textContainerInset = .zero
            reference.textContainer?.lineFragmentPadding = 0
            reference.string = text
            reference.font = font
            window.contentView?.addSubview(reference)
            let manager = try #require(reference.layoutManager)
            var starts: [Int] = []
            var middles: [CGFloat] = []
            manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { rect, _, _, glyphs, _ in
                starts.append(manager.characterIndexForGlyph(at: glyphs.location))
                middles.append(rect.midY)
            }
            try #require(starts == lines.map(\.range.lowerBound))

            /// Clicks at places on lines: the middle of the line in either view, as their heights can differ.
            func click(_ places: [(line: Int, x: CGFloat)], count: Int, modifiers: NSEvent.ModifierFlags = []) throws {
                for isReference in [true, false] {
                    let (view, target): (NSView, ScriptedWindow) = isReference ? (reference, window) : (rig.view, rig.window)
                    let events = try (places + [places[places.count - 1]]).enumerated().map { index, place in
                        let line = lines[place.line]
                        let point = isReference
                            ? CGPoint(x: place.x, y: middles[place.line])
                            : CGPoint(x: origin.x + place.x, y: origin.y + line.top + line.height / 2)
                        let type: NSEvent.EventType =
                            index == 0 ? .leftMouseDown : index == places.count ? .leftMouseUp : .leftMouseDragged
                        return try #require(
                            NSEvent.mouseEvent(
                                with: type, location: view.convert(point, to: nil), modifierFlags: modifiers, timestamp: 0,
                                windowNumber: target.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
                    }
                    target.events = Array(events.dropFirst())
                    if isReference { Self.pressAlone(view, with: events[0]) } else { view.mouseDown(with: events[0]) }
                }
            }
            func place() -> (line: Int, x: CGFloat) {
                while true {
                    let index = rng.int(in: 0..<lines.count)
                    let line = lines[index]
                    let x = CGFloat(rng.int(in: 0..<1990)) / 10
                    let carets = [-0.5, 0.5].map { entry.layout.offset(closestTo: CGPoint(x: x + $0, y: line.top + line.height / 2)) }
                    // Halfway through a letter, the views round differently.
                    if carets[0] == carets[1] { return (index, x) }
                }
            }
            for _ in 0..<40 {
                let count = rng.int(in: 1..<4)
                let down = place()
                // This view takes a drag shorter than three points for a click.
                let drags = (0..<rng.int(in: 0..<3)).map { _ in place() }.filter { $0.line != down.line || abs($0.x - down.x) >= 3 }
                var made = [(count, [down] + drags, NSEvent.ModifierFlags())]
                for _ in 0..<(hasEmoji ? 0 : rng.int(in: 0..<3)) { made.append((1, [place()], .shift)) }
                // A text view waits to see if a click on selected text drags it away, which takes a real mouse.
                reference.setSelectedRange(NSRange(location: 0, length: 0))
                rig.controller.setSelection(nil)
                for (count, places, modifiers) in made {
                    try click(places, count: count, modifiers: modifiers)
                    let range = rig.controller.selectedRange(inItemAt: 0) ?? 0..<0
                    let expected = reference.selectedRange()
                    if range.isEmpty && expected.length == 0 || NSRange(range) == expected { continue }
                    let takesBreak = NSMaxRange(expected) > 0 && (text as NSString).character(at: NSMaxRange(expected) - 1) == 0x0A
                    let isBreakAlone = range.isEmpty && expected.length == 1
                    #expect(
                        takesBreak && (isBreakAlone || NSRange(location: range.lowerBound, length: range.count + 1) == expected),
                        "\(made) in \(text.debugDescription)")
                    // They now differ, and so would what a shift-click makes of it.
                    break
                }
            }
        }

        /// Clicks in a run loop of its own: `NSTextView` stops the one it is in, and the main one's end is the tests' end.
        static func pressAlone(_ view: NSView, with event: NSEvent) {
            nonisolated(unsafe) let event = event
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
                MainActor.assumeIsolated { view.mouseDown(with: event) }
                CFRunLoopStop(CFRunLoopGetMain())
            }
            _ = CFRunLoopRunInMode(.defaultMode, 5, false)
        }

        /// A double-click takes the word under it, on either half of a letter and beside invisible characters.
        @Test(arguments: [
            ("hello world mom, it's a wrapped paragraph\nsecond (line) x\n\nlast one", 5),
            ("\u{2068}bar\u{2069} qux \u{200E}foo\u{2060}bar\n\u{FEFF}one \u{200E}two\n\u{2068}three\u{2069} four", 3),
            ("a aGVsbG8gd29ybGQ7IHRoaXMgaXMgYSBrZXk0aGVsbG8gd29ybGQ7IHRoaXMgaXMgYSBrZXk0aGVsbG8gd29ybGQ end", 6),
        ])
        func doubleClicksSelectWhatATextViewDoes(text: String, lines: Int) async throws {
            let font = NSFont.systemFont(ofSize: 16)
            let rig = await Self.makeRig([TextItem(id: "a", styledText: StyledText(text, font: TextFont(font: font)))])
            defer { rig.detach() }
            let reference = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
            reference.textContainerInset = .zero
            reference.textContainer?.lineFragmentPadding = 0
            reference.font = font
            reference.string = text
            let (manager, container) = (try #require(reference.layoutManager), try #require(reference.textContainer))
            var line = 0
            manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { fragment, _, _, glyphs, _ in
                let caret = rig.controller.caretRect(for: TextPosition(itemID: "a", offset: glyphs.location))
                for x in stride(from: CGFloat(1), to: 200, by: 3) {
                    let index = manager.characterIndex(
                        for: CGPoint(x: x, y: fragment.midY), in: container, fractionOfDistanceBetweenInsertionPoints: nil)
                    let word = reference.selectionRange(
                        forProposedRange: NSRange(location: index, length: 0), granularity: .selectByWord)
                    let point = CGPoint(x: x + (caret?.minX ?? 0), y: caret?.midY ?? 0)
                    #expect(throws: Never.self) { try Self.press(rig, from: point, clicks: 2) }
                    #expect(rig.controller.selectedText() == (text as NSString).substring(with: word), "line \(line) at \(x)")
                }
                line += 1
            }
            #expect(line == lines)
        }

        /// Above a line, in the space between it and the one before, a double-click takes its word.
        @Test(arguments: [true, false])
        func doubleClicksBetweenLinesTakeTheLineBelow(isParagraph: Bool) async throws {
            var text = StyledText("first line here\nsecond line here", font: .system())
            text.paragraphs = [StyledParagraph(start: 0), StyledParagraph(start: 16, spacingBefore: 16)]
            let wrapped = TextItem(
                id: "a", text: "alpha beta gamma delta epsilon zeta eta theta iota", options: .init(lineSpacing: 8))
            let rig = await Self.makeRig([isParagraph ? TextItem(id: "a", styledText: text) : wrapped])
            defer { rig.detach() }
            let entry = try #require(rig.controller.preparedEntry(forItemID: "a"))
            let line = try #require((entry.content as? TextItem.Prepared)?.layout.lines[1])
            let start = try #require(rig.controller.caretRect(for: TextPosition(itemID: "a", offset: line.range.lowerBound)))
            let word = rig.controller.wordRange(around: TextPosition(itemID: "a", offset: line.range.lowerBound))
            try Self.press(rig, from: CGPoint(x: start.minX + 3, y: start.minY - 1.5), clicks: 2)
            #expect(rig.controller.hasNonEmptySelection && rig.controller.selection == word)
        }

        /// A double-click selects what it does in a text view: a word, a run of spaces, or a symbol.
        @Test(arguments: 0..<UInt64(10 * scale))
        func doubleClicksSelectWhatATextViewDoes(seed: UInt64) async throws {
            var rng = TestRNG(seed: seed)
            let parts = [
                "word", "  ", " ", "日本語を勉強する", "don't", "foo.bar", "a_b", "3.14", "👩🏽‍💻", "e\u{301}te", "…", "(", "--", "\t",
                "مرحبا", "https://a.b/c?d=e", "ไทยภาษา", "\n", "x",
            ]
            let text = (0..<12).map { _ in rng.pick(parts) }.joined()
            let rig = await Self.makeRig([TextItem(id: "a", text: text)])
            defer { rig.detach() }
            let native = NSTextView()
            native.string = text
            for offset in 0..<text.utf16.count where (text as NSString).character(at: offset) != 0x0A {
                let expected = native.selectionRange(
                    forProposedRange: NSRange(location: offset, length: 0), granularity: .selectByWord)
                let word = try #require(rig.controller.wordRange(around: TextPosition(itemID: "a", offset: offset)))
                #expect(
                    NSRange(location: word.anchor.offset, length: word.focus.offset - word.anchor.offset) == expected,
                    "\(offset) in \(text.debugDescription): \(word.anchor.offset)..<\(word.focus.offset), not \(expected)")
            }
        }

        /// A selection dragged past the side of a block that scrolls sideways, of code or a table, scrolls it, and
        /// reaches its end.
        @Test
        func draggingPastTheSideOfAWideBlockScrollsIt() async throws {
            let code = "start " + String(repeating: "x", count: 200) + " end"
            let cells = (0..<8).map { "cell \($0)" }
            let blocks: [(item: any DisplayItem, end: Int)] = [
                (WideCodeTestItem(id: "a", code: code), code.utf16.count),
                (GridTestItem(id: "a", title: "table", rows: [cells, cells]), cells.joined().utf16.count),
            ]
            for block in blocks {
                let rig = await Self.makeRig([block.item, TextItem(id: "b", text: "below")])
                defer { rig.detach() }
                let anchor = DisplaySelection(caret: TextPosition(itemID: "a", offset: 0))
                let line = try #require(rig.controller.caretRect(for: anchor.anchor)).midY
                let region = try #require(rig.view.scrollableRegions["a"])
                for (x, end) in [(CGFloat(260), block.end), (-40, 0)] {
                    let pointer = try Self.event(.leftMouseDragged, at: CGPoint(x: x, y: line), in: rig)
                    for _ in 0..<500 where rig.controller.selection?.focus.offset != end || x < 0 && region.scrollX > 0 {
                        rig.view.dragTick(anchor, granularity: .character, pointer: pointer)
                    }
                    #expect((rig.controller.selection?.focus.offset ?? 0) == end)
                    #expect(x > 0 ? region.scrollX > 500 : region.scrollX == 0)
                }
            }
        }

        /// A selection dragged down from such a block scrolls the document as from any row, and never the block, not
        /// even once it is out of view.
        @Test
        func draggingDownFromAWideBlockScrollsOnlyTheDocument() async throws {
            let block = WideCodeTestItem(id: "a", code: String(repeating: "x", count: 200))
            let rows = [block] + (0..<40).map { TextItem(id: "\($0)", text: "row") } as [any DisplayItem]
            var tops: [[CGFloat]] = []
            for id in ["a", "0"] {
                let rig = await Self.makeRig(rows)
                defer { rig.detach() }
                let region = try #require(rig.view.scrollableRegions["a"])
                let anchor = DisplaySelection(caret: TextPosition(itemID: id, offset: 0))
                var seen: [CGFloat] = []
                for (x, y) in [(CGFloat(50), CGFloat(330)), (260, 330), (50, 150)] {
                    let pointer = try Self.event(
                        .leftMouseDragged, at: CGPoint(x: x, y: rig.view.visibleRect.minY + y), in: rig)
                    for _ in 0..<4 {
                        rig.view.dragTick(anchor, granularity: .character, pointer: pointer)
                        seen.append(rig.controller.viewportTop)
                        #expect(region.scrollX == 0)
                    }
                }
                tops.append(seen)
            }
            #expect(tops[0] == tops[1] && tops[0].last ?? 0 > 200)
        }

        @Test
        func servicesReceiveTheSelectedText() async {
            let rig = await Self.makeRig()
            defer { rig.detach() }
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            #expect(!rig.view.writeSelection(to: pasteboard, types: [.string]))
            rig.controller.selectAll()
            #expect(rig.view.validRequestor(forSendType: .string, returnType: nil) as? NSView === rig.view)
            #expect(rig.view.writeSelection(to: pasteboard, types: [.string]))
            #expect(pasteboard.string(forType: .string) == rig.controller.selectedText())
        }

        @Test
        func keysScrollAndClear() async throws {
            let rig = await Self.makeRig((0..<60).map { TextItem(id: "r\($0)", text: "row \($0)") })
            defer { rig.detach() }
            let view = rig.view
            #expect(view.viewportTop == 0)
            view.keyDown(with: try Self.key("\u{F701}", code: 125, modifiers: .function))
            #expect(view.viewportTop == 40)
            view.keyDown(with: try Self.key("\u{F700}", code: 126, modifiers: .function))
            #expect(view.viewportTop == 0)
            view.keyDown(with: try Self.key(" ", code: 49))
            // As NSScrollView scrolls by a page.
            #expect(view.viewportTop == rig.scrollView.contentSize.height - rig.scrollView.verticalPageScroll)
            view.keyDown(with: try Self.key(" ", code: 49, modifiers: .shift))
            #expect(view.viewportTop == 0)
            view.doCommand(by: #selector(NSResponder.scrollToEndOfDocument(_:)))
            _ = await rig.settle()
            #expect(rig.controller.isEndVisible)
            view.doCommand(by: #selector(NSResponder.moveToBeginningOfDocument(_:)))
            #expect(view.viewportTop == 0)

            view.selectAll(nil)
            #expect(rig.controller.hasNonEmptySelection)
            view.keyDown(with: try Self.key("\u{1B}", code: 53))
            #expect(rig.controller.selection == nil)
        }

        /// Nothing brings the view back into range after a live scroll that a key took out of it.
        @Test
        func keysStayInRangeDuringALiveScroll() async throws {
            let rig = await Self.makeRig((0..<60).map { TextItem(id: "r\($0)", text: "row \($0)") })
            defer { rig.detach() }
            let end = rig.controller.endTop(try #require(rig.view.viewport))
            for (top, modifiers, expected) in [(end - 20, [], end), (20, NSEvent.ModifierFlags.shift, 0)] {
                rig.scroll(to: top)
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: rig.scrollView)
                rig.view.keyDown(with: try Self.key(" ", code: 49, modifiers: modifiers))
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: rig.scrollView)
                #expect(rig.view.viewportTop == expected)
            }
        }

        /// A pointer that moves over a text finds the address of the link under it, and none beside one.
        @Test
        func theToolTipOfALinkIsItsAddress() async throws {
            let text = NSMutableAttributedString(string: "Read the docs and the guide now")
            for word in ["docs", "guide"] {
                text.addAttribute(.link, value: "https://a.b/\(word)", range: (text.string as NSString).range(of: word))
            }
            let rig = await Self.makeRig([
                TextItem(id: "0", styledText: StyledText(text, font: .system(size: 10)))
            ])
            defer { rig.detach() }
            func move(to point: CGPoint) throws {
                let event = try #require(
                    NSEvent.mouseEvent(
                        with: .mouseMoved, location: rig.view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                        windowNumber: rig.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
                rig.view.mouseMoved(with: event)
            }
            var seen: Set<String> = []
            for x in 1..<210 {
                let point = CGPoint(x: CGFloat(x), y: 6)
                for _ in 0..<2 { try move(to: point) }
                #expect(rig.view.toolTip == rig.controller.link(atDocumentPoint: point)?.absoluteString)
                if let shown = rig.view.toolTip {
                    seen.insert(shown)
                    #expect(rig.view.accessibilityHelp() == nil)
                }
            }
            #expect(seen == ["https://a.b/docs", "https://a.b/guide"])
            // An app's own stays.
            rig.view.toolTip = "Help"
            for x in 1..<210 { try move(to: CGPoint(x: CGFloat(x), y: 6)) }
            #expect(rig.view.toolTip == "Help" && rig.view.accessibilityHelp() == "Help")
        }
    #endif
}
