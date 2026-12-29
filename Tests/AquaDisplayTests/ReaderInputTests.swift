import CoreGraphics
import Foundation
import Synchronization
import Testing

@testable import AquaDisplay
@testable import AquaText

#if os(macOS)
    import AppKit
    private typealias PlatformFont = NSFont
#else
    import UIKit
    private typealias PlatformFont = UIFont
#endif

/// A static label whose role and text a test can change under one ID.
private struct RoleItem: AccessibleDisplayItem, Equatable {
    let id: String
    let descriptor: DisplayAccessibilityDescriptor

    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? { descriptor }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 20)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem { EmptyPreparedItem(width: constraint.width, height: 20) }
}

/// A message with buttons at its end.
private struct ChatRow: AccessibleDisplayItem, Equatable {
    let id: String
    /// At a width of 200. Narrower, it is taller, as text is.
    let height: CGFloat
    let buttons: Int
    var buttonIDs: [String] { (0..<buttons).map { "\(id), button \($0)" } }

    struct Prepared: OverlayPreparedItem {
        let size: CGSize
        let slots: [DisplayOverlaySlot]
        func overlaySlots() -> [DisplayOverlaySlot] { slots }
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
    }

    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
        DisplayAccessibilityDescriptor(label: id)
    }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 60)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        // Never lower than its buttons, which would then start above it and be read first.
        let height = max(20, (height * 200 / constraint.width).rounded())
        return Prepared(
            size: CGSize(width: constraint.width, height: height),
            slots: buttonIDs.enumerated().map { index, id in
                DisplayOverlaySlot(
                    id: id, reuseIdentifier: "button",
                    frame: CGRect(x: CGFloat(index) * 40, y: height - 16, width: 30, height: 14), payload: id)
            })
    }
}

/// A button that says its slot.
private final class Buttons: DisplayOverlayProvider {
    func makeOverlayView(reuseIdentifier: String) -> DisplayPlatformView {
        #if os(macOS)
            NSButton()
        #else
            UIButton()
        #endif
    }
    func configureOverlayView(_ view: DisplayPlatformView, for slot: DisplayOverlaySlot) {
        #if os(macOS)
            (view as? NSButton)?.title = slot.id
        #else
            view.accessibilityLabel = slot.id
        #endif
    }
}

/// A row that is taller in a narrower view, and with each version of the theme.
private struct GrowingRow: DisplayItem, Equatable {
    let id: String
    var estimate: CGFloat = 50
    var group: String?
    var groupID: String { group ?? id }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: estimate)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        EmptyPreparedItem(
            width: constraint.width, height: (40_000 / constraint.width).rounded() + CGFloat(context.appearance.themeVersion * 60))
    }
}

/// A placeholder for three rows, which are much taller.
private struct GrowingRows: ExpandableDisplayItem, Equatable {
    let id: String
    let estimate: CGFloat

    func expand(context: DisplayContext) -> [any DisplayItem] {
        (0..<3).map { GrowingRow(id: "\(id).\($0)", estimate: estimate, group: id) }
    }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: estimate)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        EmptyPreparedItem(width: constraint.width, height: estimate)
    }
}

/// An item that counts how often it is prepared and drawn. Each revision changes its last 10 points.
private struct CountedItem: DisplayItem {
    final class Count: Sendable {
        /// How often each item was.
        let prepared = Mutex<[String: Int]>([:])
        let drawn = Mutex(0)
    }

    struct Prepared: DisplayPreparedItem {
        let size: CGSize
        let count: Count
        let revision: Int

        func paintedBounds(in itemSize: CGSize) -> CGRect {
            CGRect(x: 0, y: 0, width: itemSize.width - CGFloat(revision), height: itemSize.height)
        }
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            count.drawn.withLock { $0 += 1 }
        }
        func unchangedHeight(from previous: any DisplayPreparedItem) -> CGFloat { size.height - 10 }
    }

    let id: String
    let count: Count
    var height: CGFloat = 20
    var revision = 0

    func isContentEqual(to other: any DisplayItem) -> Bool { (other as? CountedItem)?.revision == revision }
    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: height)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        count.prepared.withLock { $0[id, default: 0] += 1 }
        return Prepared(size: CGSize(width: constraint.width, height: height), count: count, revision: revision)
    }
}

/// A row of one color, drawn into its bitmap as text is.
private struct ColorRow: DisplayItem, Equatable {
    let id: String
    let color: CGColor

    struct Prepared: DisplayPreparedItem {
        let size: CGSize
        let color: CGColor
        func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {
            context.setFillColor(color)
            context.fill(clip)
        }
    }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 40)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        Prepared(size: estimatedSize(for: constraint, context: context), color: color)
    }
}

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
            TextItem(id: "a", styledText: StyledText(attributedString: text, defaultFont: .system(size: 14)))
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

    /// How much longer the random tests run than while you edit, as `verify.sh` does under Address Sanitizer. On iOS
    /// always, as only these tests drive its view, and none of them run while you edit.
    nonisolated private static let scale: Int = {
        #if os(iOS)
            4
        #else
            max(1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)
        #endif
    }()

    private static let words = ["alpha beta gamma delta epsilon zeta eta theta", "one two three", "", "last words here"]

    private static func makeRig(_ items: [any DisplayItem]? = nil) async -> HostRig {
        let controller = DisplayController(
            configuration: DisplayConfiguration(layout: ListLayout(horizontalPadding: 10)))
        controller.setItems(items ?? words.enumerated().map { TextItem(id: "i\($0.offset)", text: $0.element) })
        let rig = HostRig(controller: controller, size: CGSize(width: 220, height: 300))
        let error = await rig.settle()
        #expect(error == nil)
        return rig
    }

    private static func randomPosition(_ rng: inout TestRNG) -> TextPosition {
        let item = rng.pick([0, 1, 3])
        return TextPosition(itemID: "i\(item)", offset: rng.int(in: 0..<(words[item].utf16.count + 1)))
    }

    private static func point(_ rig: HostRig, _ position: TextPosition) throws -> CGPoint {
        let caret = try #require(rig.controller.caretRect(for: position))
        return CGPoint(x: caret.minX, y: caret.midY)
    }

    #if os(macOS)
        private static func event(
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
        private static func press(
            _ rig: HostRig, from start: CGPoint, to end: CGPoint? = nil, clicks: Int = 1,
            modifiers: NSEvent.ModifierFlags = []
        ) throws {
            rig.window.events = [try event(.leftMouseUp, at: end ?? start, in: rig)]
            if let end { rig.window.events.insert(try event(.leftMouseDragged, at: end, in: rig), at: 0) }
            rig.view.mouseDown(with: try event(.leftMouseDown, at: start, in: rig, clicks: clicks, modifiers: modifiers))
        }

        private static func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws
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
        private static func pressAlone(_ view: NSView, with event: NSEvent) {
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
            #expect(view.viewportTop == 270)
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

        /// VoiceOver keeps its place only while the element it is on exists. As in a table view it must, however the list
        /// scrolls and grows, and so must those beside it, so that it goes on from there. Their drawings must not.
        @Test(arguments: 0..<4 * scale)
        func voiceOverKeepsItsPlace(seed: Int) async throws {
            var rng = TestRNG(seed: UInt64(seed))
            func row(_ index: Int) -> ChatRow {
                ChatRow(id: "row \(index)", height: rng.pick([20, 45, 130, 300, 900]), buttons: rng.pick([0, 0, 1, 2]))
            }
            var rows = (0..<30).map(row)
            let rig = await Self.makeRig(rows)
            defer { rig.detach() }
            rig.view.overlayHost.isVoiceOverOn = { true }
            rig.view.overlayProvider = Buttons()
            rig.scroll(to: CGFloat(rng.int(in: 0..<3_000)))
            _ = await rig.settle()
            let shown = Self.elementsForVoiceOver(rig).filter {
                let frame = (($0 as? any NSAccessibilityProtocol)?.accessibilityFrame() ?? .null)
                return rig.window.contentRect(forFrameRect: rig.window.frame).intersects(frame)
            }
            let resting = rng.pick(shown)
            let label = Self.label(of: resting)
            for _ in 0..<12 {
                switch rng.int(in: 0..<6) {
                case 0:
                    rows.append(row(rows.count))
                    rig.controller.setItems(rows)
                case 3:
                    // Not its own, whose buttons may no longer be there.
                    let index = rng.int(in: 0..<rows.count)
                    guard !label.hasPrefix(rows[index].id) else { break }
                    rows[index] = row(index)
                    rig.controller.setItems(rows)
                case 4: rig.resize(to: CGSize(width: CGFloat(rng.int(in: 200..<400)), height: 300))
                case 1: rig.controller.jumpToEnd()
                case 2: rig.view.releaseOffscreenMemory()
                default: rig.scroll(to: CGFloat(rng.int(in: 0..<8_000)))
                }
                #expect(await rig.settle() == nil)
                let elements = Self.elementsForVoiceOver(rig)
                let labels = elements.map(Self.label)
                let place = try #require(elements.firstIndex { $0 === resting }, "it left \(label)")
                #expect(labels[place] == label)
                // Rows further away have their buttons once they are reached. None has those of an earlier version.
                let row = try #require(rows.firstIndex { ([$0.id] + $0.buttonIDs).contains(label) })
                let own = [rows[row].id] + rows[row].buttonIDs
                let top = try #require(labels.firstIndex(of: own[0]))
                #expect(labels[top...].prefix(own.count) == own[...])
                let ids = Set(rows.map(\.id))
                #expect(labels[..<top].last(where: ids.contains) == (row > 0 ? rows[row - 1].id : nil))
                #expect(labels[(top + own.count)...].first == (row + 1 < rows.count ? rows[row + 1].id : nil))
                #expect(Set(labels).isSubset(of: rows.flatMap { [$0.id] + $0.buttonIDs }))
                let kept = rig.visibleRect.insetBy(dx: 0, dy: -4 * rig.visibleRect.height)
                #expect(rig.bandFrames.allSatisfy(kept.intersects))
            }
            rig.view.overlayHost.isVoiceOverOn = { false }
            rig.scroll(to: 0)
            _ = await rig.settle()
            rig.scroll(to: 8_000)
            _ = await rig.settle()
            #expect(!Self.elementsForVoiceOver(rig).contains { Self.label(of: $0) == "row 0" })
        }

        /// Rows that stay for VoiceOver get other heights with another width. Nothing of them may cover those in view, and
        /// back in view each has its buttons where they belong.
        @Test(arguments: 0..<UInt64(3 * scale))
        func rowsKeptForVoiceOverCoverNoOthers(seed: UInt64) async {
            var rng = TestRNG(seed: seed)
            let rows = (0..<16).map { ChatRow(id: "row \($0)", height: rng.pick([60, 900, 1_500]), buttons: 2) }
            let rig = await Self.makeRig(rows)
            defer { rig.detach() }
            rig.view.overlayHost.isVoiceOverOn = { true }
            rig.view.overlayProvider = Buttons()
            let layout = { rig.controller.layout }
            var buttonsSeen = 0
            func check() {
                for (id, frame) in rig.shownItemFrames where frame.intersects(rig.visibleRect) {
                    #expect(rig.controller.itemIndex.index(for: id).map(layout().frame(forItemAt:)) == frame)
                }
                for case let button as NSButton in rig.view.subviews.flatMap(\.subviews) where button.frame.intersects(rig.visibleRect) {
                    let row = rows.firstIndex { $0.buttonIDs.contains(button.title) }
                    #expect(row.map { layout().frame(forItemAt: $0).maxY - 16 } == button.frame.minY, "\(button.title)")
                    buttonsSeen += 1
                }
            }
            for width in [220, 440, 220, CGFloat(rng.int(in: 200..<700))] {
                rig.resize(to: CGSize(width: width, height: 300))
                #expect(await rig.settle() == nil)
                check()
                let isDown = rng.chance(50)
                for step in 0...12 {
                    let part = CGFloat(isDown ? step : 12 - step) / 12
                    rig.scroll(to: (part * (layout().totalHeight - 300)).rounded())
                    #expect(await rig.settle() == nil)
                    check()
                }
                // Next to a button, where one of another row would show.
                let row = rng.int(in: 1..<rows.count)
                rig.scroll(to: max(0, layout().frame(forItemAt: row).maxY - 150).rounded())
                #expect(await rig.settle() == nil)
                check()
            }
            #expect(buttonsSeen > 0)
        }

        /// A pointer that moves over a text finds the address of the link under it, and none beside one.
        @Test
        func theToolTipOfALinkIsItsAddress() async throws {
            let text = NSMutableAttributedString(string: "Read the docs and the guide now")
            for word in ["docs", "guide"] {
                text.addAttribute(.link, value: "https://a.b/\(word)", range: (text.string as NSString).range(of: word))
            }
            let rig = await Self.makeRig([
                TextItem(id: "0", styledText: StyledText(attributedString: text, defaultFont: .system(size: 10)))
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

        /// An app's label can say more than the text, and a client can ask for any range: only what is shown has a frame of its own.
        @Test func onlyShownCharactersHaveAFrame() async throws {
            let rig = await Self.makeRig([
                TextItem(id: "0", text: "hello world"),
                TextItem(id: "1", text: "hello world", accessibilityLabel: "Assistant: hello world"),
            ])
            defer { rig.detach() }
            let rows = Self.elements(rig)
            let (plain, labeled) = (try #require(rows.first), try #require(rows.last))
            let prefix = 11
            for location in 0..<30 {
                for length in 0..<30 {
                    let frame = labeled.accessibilityFrame(for: NSRange(location: location, length: length))
                    let shown = NSIntersectionRange(
                        NSRange(location: location, length: length), NSRange(location: prefix, length: 11))
                    let expected =
                        shown.length == 0
                        ? .zero : plain.accessibilityFrame(for: NSRange(location: shown.location - prefix, length: shown.length))
                    #expect(frame.width == expected.width && frame.minX == expected.minX, "\(location), \(length)")
                }
            }
            for index in [-1, 22, .max] {
                #expect(labeled.accessibilityRange(for: index).length == 0)
                #expect(labeled.accessibilityStyleRange(for: index).length == 0)
            }
            #expect(labeled.accessibilityFrame(for: NSRange(location: .max, length: 1)) == .zero)
        }

        private static func elements(_ rig: HostRig) -> [DisplayAccessibilityElement] {
            (rig.view.accessibilityChildren() ?? []).compactMap { $0 as? DisplayAccessibilityElement }
        }

        private static func spoken(_ element: DisplayAccessibilityElement) -> [String] {
            [element.accessibilityRole()?.rawValue, element.accessibilityLabel()].compactMap { $0 }
                + [element.accessibilityValue().map { "\($0)" } ?? ""]
        }

        /// The links of a text and their addresses, as Apple's text view gives them.
        private static func applesLinks(_ text: NSAttributedString) -> [String] {
            (textView(text).accessibilityChildren() ?? []).compactMap { $0 as? any NSAccessibilityProtocol }
                .filter { $0.accessibilityRole() == .link }.map(name(ofLink:))
        }

        private static func textView(_ text: NSAttributedString) -> NSTextView {
            let view = NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 1_000))
            view.isEditable = false
            view.textStorage?.setAttributedString(text)
            return view
        }

        /// Where the links are in a text, by which VoiceOver opens the one it is on.
        private static func marks(_ element: any NSAccessibilityProtocol) -> [NSRange] {
            let all = NSRange(location: 0, length: (element.accessibilityValue() as? String ?? "").utf16.count)
            var found: [NSRange] = []
            element.accessibilityAttributedString(for: all)?
                .enumerateAttribute(.accessibilityLink, in: all) { link, range, _ in
                    if link != nil { found.append(range) }
                }
            return found
        }

        /// Each link VoiceOver finds in the rows, where it is, and what a press on it does.
        private static func links(_ rig: HostRig) -> [(name: String, frame: CGRect, press: () -> Void)] {
            elements(rig).flatMap(\.links).map { link in
                let frame = rig.view.convert(rig.window.convertFromScreen(link.accessibilityFrame()), from: nil)
                return (name(ofLink: link), frame, { _ = link.accessibilityPerformPress() })
            }
        }

        private static func address(ofLink link: any NSAccessibilityProtocol) -> String {
            link.accessibilityURL()?.absoluteString ?? ""
        }

        private static func name(ofLink link: any NSAccessibilityProtocol) -> String {
            "\(link.accessibilityLabel() ?? "") \(address(ofLink: link))"
        }
    #else
        private static func position(_ position: TextPosition) -> DisplayTextPosition { DisplayTextPosition(position) }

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
                        let unit = input.rangeEnclosingPosition(from, with: granularity, inDirection: direction)
                        if let unit = unit as? DisplayTextRange {
                            #expect(unit.from.position.itemID == a.itemID && unit.to.position.itemID == a.itemID)
                            #expect(input.compare(unit.from, to: from) != .orderedDescending)
                            #expect(input.compare(unit.to, to: from) != .orderedAscending)
                        }
                        let edge = input.position(from: from, toBoundary: granularity, inDirection: direction)
                        if let edge = edge as? DisplayTextPosition { #expect(edge.position.itemID == a.itemID) }
                        // At the item's own end in this direction, a word or sentence always stops.
                        let isBackward = direction == .storage(.backward)
                        if a.offset == (isBackward ? 0 : controller.selectableLength(ofItemAt: index)) {
                            #expect(input.isPosition(from, atBoundary: granularity, inDirection: direction))
                            #expect(!input.isPosition(from, withinTextUnit: granularity, inDirection: direction))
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

        /// It keeps the rows it was given, and would stop reading at the last of them.
        @Test
        func voiceOverIsToldOfOtherRows() async {
            let rig = await Self.makeRig((0..<200).map { TextItem(id: "r\($0)", text: "row \($0)") })
            defer { rig.detach() }
            let content = rig.view.contentView
            var told = 0
            content.onAccessibleElementsChange = { told += 1 }
            func scroll(to top: CGFloat) {
                rig.view.contentOffset.y = top
                rig.view.layoutIfNeeded()
            }
            func lastRow() -> String? { (content.accessibilityElements?.last as? DisplayAccessibilityRow)?.accessibilityLabel }
            scroll(to: 400)
            #expect(told == 0, "nobody has asked for rows")
            let last = lastRow()
            rig.controller.updateItems([(25, TextItem(id: "r25", text: "row 25, edited"))])
            _ = await rig.settle()
            #expect(told == 0, "the rows are the same")
            scroll(to: 1_600)
            #expect(told == 1)
            #expect(lastRow() != last)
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

        private final class InputDelegate: NSObject, UITextInputDelegate {
            var calls: [String] = []
            func selectionWillChange(_ textInput: (any UITextInput)?) { calls.append("selectionWillChange") }
            func selectionDidChange(_ textInput: (any UITextInput)?) { calls.append("selectionDidChange") }
            func textWillChange(_ textInput: (any UITextInput)?) { calls.append("textWillChange") }
            func textDidChange(_ textInput: (any UITextInput)?) { calls.append("textDidChange") }
            @available(iOS 18.4, *)
            func conversationContext(_ context: UIConversationContext?, didChange textInput: (any UITextInput)?) {}
        }

        /// A handle that UIKit moves, at a place in the list.
        private final class Handle: UIGestureRecognizer {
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

        private final class HandleInteraction: UITextInteraction {
            let handle = Handle()
            override var gesturesForFailureRequirements: [UIGestureRecognizer] { [handle] }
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
            let shown = try #require(controller.strictTextPosition(atDocumentPoint: CGPoint(x: 20, y: rig.view.contentOffset.y + 150)))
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

        /// VoiceOver doesn't look inside an element.
        private static func elements(_ rig: HostRig) -> [DisplayAccessibilityRow] {
            guard !rig.view.contentView.isAccessibilityElement else { return [] }
            rig.view.contentView.invalidateAccessibilityElements()
            return (rig.view.contentView.accessibilityElements ?? []).compactMap { $0 as? DisplayAccessibilityRow }
        }

        private static func spoken(_ element: DisplayAccessibilityRow) -> [String] {
            ["\(element.accessibilityTraits.rawValue)"]
                + [element.accessibilityLabel, element.accessibilityValue].compactMap { $0 }
        }

        /// The links of a text. Apple's text view has a rotor to compare with only while VoiceOver is on.
        private static func applesLinks(_ text: NSAttributedString) -> [String] {
            var found: [String] = []
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { link, range, _ in
                if let link = link as? URL { found.append("\((text.string as NSString).substring(with: range)) \(link)") }
            }
            return found
        }

        /// What VoiceOver gets to with the rotor for links, from the top until there is no other.
        private static func rotorLinks(_ view: UIView) -> [NSObject] {
            guard let rotor = view.accessibilityCustomRotors?.first(where: { $0.systemRotorType == .link }) else { return [] }
            let search = UIAccessibilityCustomRotorSearchPredicate()
            search.searchDirection = .next
            var found: [NSObject] = []
            while let next = rotor.itemSearchBlock(search), let link = next.targetElement as? NSObject,
                !found.contains(link), found.count < 1_000
            {
                found.append(link)
                search.currentItem = next
            }
            return found
        }

        private static func links(_ rig: HostRig) -> [(name: String, frame: CGRect, press: () -> Void)] {
            rotorLinks(rig.view.contentView).compactMap { $0 as? DisplayAccessibilityRow }.map { link in
                (name(ofLink: link), link.accessibilityFrameInContainerSpace, { _ = link.accessibilityActivate() })
            }
        }

        private static func address(ofLink link: DisplayAccessibilityRow) -> String { link.url?.absoluteString ?? "" }

        private static func name(ofLink link: DisplayAccessibilityRow) -> String {
            "\(link.accessibilityLabel ?? "") \(address(ofLink: link))"
        }

        /// Backward too, from any row or link, and a row that is only one link opens it.
        @Test
        func theLinkRotorGoesBothWays() async throws {
            let link = StyledText(
                attributedString: NSAttributedString(string: "go", attributes: [.link: "https://a.b"]),
                defaultFont: .system())
            let rig = await Self.makeRig([
                TextItem(id: "0", text: "none"), TextItem(id: "1", styledText: link), TextItem(id: "2", text: "none"),
                TextItem(id: "3", styledText: link),
            ])
            defer { rig.detach() }
            var tapped: [String] = []
            rig.view.onTapItem = { id, _ in
                tapped.append(id)
                return true
            }
            let rows = Self.elements(rig)
            let links = rows.flatMap(\.links)
            #expect(links.count == 2)
            let rotor = try #require(rig.view.contentView.accessibilityCustomRotors?.first)
            func go(_ direction: UIAccessibilityCustomRotor.Direction, from element: NSObject) -> NSObject? {
                let search = UIAccessibilityCustomRotorSearchPredicate()
                search.searchDirection = direction
                search.currentItem = UIAccessibilityCustomRotorItemResult(targetElement: element, targetRange: nil)
                return rotor.itemSearchBlock(search)?.targetElement as? NSObject
            }
            #expect(go(.next, from: rows[0]) === links[0] && go(.next, from: rows[1]) === links[0])
            #expect(go(.next, from: links[0]) === links[1] && go(.next, from: rows[2]) === links[1])
            #expect(go(.next, from: links[1]) == nil && go(.previous, from: links[0]) == nil)
            #expect(go(.previous, from: links[1]) === links[0] && go(.previous, from: rows[3]) === links[0])
            #expect(!rows[0].accessibilityActivate() && rows[1].accessibilityActivate() && tapped == ["1"])
            // From something inside a button, which isn't listed, and to a link of the app's own.
            let (button, inside) = (UIView(), UIView())
            button.frame = rig.controller.layout.frame(forItemAt: 2)
            inside.frame = button.bounds
            button.addSubview(inside)
            rig.view.contentView.overlaysView?.addSubview(button)
            _ = Self.elements(rig)
            #expect(go(.next, from: inside) === links[1] && go(.previous, from: inside) === links[0])
            button.accessibilityTraits = .link
            #expect(go(.next, from: links[0]) === button)
            rig.controller.setItems([TextItem(id: "0", text: "none")])
            _ = await rig.settle()
            _ = Self.elements(rig)
            #expect(rig.view.contentView.accessibilityCustomRotors == nil)
        }
    #endif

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

    /// A view that comes back narrower or wider shows the line the reader was on, as one resized in place does.
    @Test(arguments: 0..<UInt64(5 * scale))
    func comingBackAtAnotherWidthKeepsTheLine(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let words = (0..<900).map { "w\($0)" }.joined(separator: " ")
        let rig = await Self.makeRig((0..<6).map { TextItem(id: "i\($0)", text: words) })
        defer { rig.detach() }
        rig.scroll(to: rig.controller.layout.totalHeight * CGFloat(rng.int(in: 5..<80)) / 100)
        #expect(await rig.settle() == nil)
        let line = CGPoint(x: 10, y: rig.controller.viewportTop + 1)
        let before = try #require(rig.controller.textPosition(atDocumentPoint: line))
        let width = rng.pick([CGFloat(130), 180, 300, 500])
        rig.detach()
        rig.resize(to: CGSize(width: width, height: 300))
        rig.attach()
        for _ in 0..<2 {
            let top = rig.controller.viewportTop
            let caret = try #require(rig.controller.caretRect(for: before))
            #expect(caret.minY <= top + 1 && top < caret.maxY, "\(before) is at \(caret), the view at \(top)")
            #expect(await rig.settle() == nil)
        }
    }

    /// Scrolling to an item shows its top, or as near as the end allows, however wrong the heights above it still are, and
    /// scrolling to the end shows that. So it does when the view is folded before or on the way.
    @Test(arguments: 0..<UInt64(5 * scale))
    func scrollingToAnItemShowsItsTop(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: rng.chance(50) ? .bottomPinned : .default))
        let tail = LazyPlaceholderItem(
            id: "tail", groupID: "tail", sourceText: "", expandedParts: (0..<20).map { "part \($0)" }, estimated: 10)
        let estimate = rng.pick([50, 800] as [CGFloat])
        controller.setItems((0..<400).map { GrowingRow(id: "\($0)", estimate: estimate) } + (rng.chance(50) ? [tail] : []))
        // Before it has a view, before the first screen is shown, or later.
        let when = rng.int(in: 0..<3)
        let first = rng.int(in: 0..<400)
        if when == 0 { controller.scrollToItem("\(first)") }
        let rig = HostRig(controller: controller, size: CGSize(width: 220, height: 300))
        defer { rig.detach() }
        if when == 1 { controller.scrollToItem("\(first)") }
        #expect(await rig.settle() == nil)
        if when == 2 { controller.scrollToItem("\(first)") }
        for target in [first, rng.int(in: 0..<400), nil, rng.int(in: 390..<400), 0, 399, 0, nil] {
            let folds = rng.int(in: 0..<4)
            if folds == 0 { rig.resize(to: CGSize(width: 220, height: 0)) }
            if let target, target != first { controller.scrollToItem("\(target)", offset: 7) }
            if target == nil { controller.jumpToEnd() }
            if folds == 1 { rig.resize(to: CGSize(width: 220, height: 0)) }
            if folds < 2 { rig.resize(to: CGSize(width: 220, height: 300)) }
            #expect(await rig.settle() == nil)
            let end = controller.endTop(try #require(rig.view.viewport))
            let top = target.map { controller.layout.frame(forItemAt: $0).minY + ($0 == first ? 0 : 7) } ?? end
            #expect(abs(controller.viewportTop - min(top, end)) < 1, "to \(target ?? -1), asked at \(when), folds \(folds): \(controller.viewportTop) for \(top), end \(end)")
            #expect(controller.isFollowing == (controller.configuration.scrollBehavior.pinsToEnd && controller.isEndVisible))
        }
        let place = controller.viewportTop
        controller.scrollToItem("gone")
        #expect(controller.viewportTop == place)
    }

    /// `scrollToItem` with `.top`, `.center`, and `.bottom` converges on the aligned item even when
    /// initial height estimates are far off, when it or items around it open into others, and whether
    /// called before attach, before reveal, or after.
    @Test(arguments: 0..<24)
    func scrollingToAnItemHonorsAlignment(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let alignments: [DisplayScrollAlignment] = [.top, .center, .bottom]
        let controller = DisplayController(
            configuration: DisplayConfiguration(scrollBehavior: rng.chance(50) ? .bottomPinned : .default))
        let estimate = rng.pick([40, 500] as [CGFloat])
        let hasGroups = rng.chance(50)
        controller.setItems(
            (0..<200).map { index -> any DisplayItem in
                guard hasGroups, index % 3 == 1 else { return GrowingRow(id: "\(index)", estimate: estimate) }
                return GrowingRows(id: "\(index)", estimate: estimate)
            })
        let when = rng.int(in: 0..<3)
        let first = rng.int(in: 0..<200)
        let firstAlignment = rng.pick(alignments)
        if when == 0 { controller.scrollToItem("\(first)", alignment: firstAlignment) }
        let rig = HostRig(controller: controller, size: CGSize(width: 220, height: 300))
        defer { rig.detach() }
        if when == 1 { controller.scrollToItem("\(first)", alignment: firstAlignment) }
        #expect(await rig.settle() == nil)
        if when == 2 { controller.scrollToItem("\(first)", alignment: firstAlignment) }
        #expect(await rig.settle() == nil)

        func expectedTop(for target: Int, alignment: DisplayScrollAlignment, offset: CGFloat, viewport: DisplayViewport)
            -> CGFloat
        {
            let frame = controller.items.indices.filter { controller.items[$0].groupID == "\(target)" }
                .reduce(CGRect.null) { $0.union(controller.layout.frame(forItemAt: $1)) }
            // Where the middle of rows that don't fit in the view is depends on some that weren't laid out yet.
            if alignment == .center, frame.height > viewport.visibleHeight,
                frame.contains(CGPoint(x: 1, y: controller.viewportTop + viewport.visibleHeight / 2))
            {
                return controller.viewportTop
            }
            let base: CGFloat =
                switch alignment {
                case .top: frame.minY
                case .center: frame.midY - viewport.visibleHeight / 2
                case .bottom: frame.maxY - viewport.visibleHeight
                }
            return min(max(0, base + offset), controller.endTop(viewport))
        }

        let initialViewport = try #require(rig.view.viewport)
        #expect(abs(controller.viewportTop - expectedTop(for: first, alignment: firstAlignment, offset: 0, viewport: initialViewport)) < 1)

        for alignment in alignments {
            // The ID of a placeholder is gone once it opened.
            let target = rng.pick((0..<200).filter { controller.index(forItemID: "\($0)") != nil })
            let offset = CGFloat(rng.int(in: -12..<13))
            controller.scrollToItem("\(target)", alignment: alignment, offset: offset)
            #expect(await rig.settle() == nil)
            let viewport = try #require(rig.view.viewport)
            let expected = expectedTop(for: target, alignment: alignment, offset: offset, viewport: viewport)
            #expect(
                abs(controller.viewportTop - expected) < 1,
                "target \(target) alignment \(alignment) offset \(offset): \(controller.viewportTop) vs \(expected)")
        }
    }

    /// A jump made before the first screen decides where that opens, and moves the reader no more after that.
    @Test(arguments: [nil, "100"], [ScrollBehavior.default, .bottomPinned])
    func aJumpBeforeTheFirstScreenHappensOnce(target: String?, behavior: ScrollBehavior) async throws {
        let controller = DisplayController(configuration: DisplayConfiguration(scrollBehavior: behavior))
        controller.setItems((0..<200).map { GrowingRow(id: "\($0)", estimate: 50) })
        if let target { controller.scrollToItem(target) } else { controller.jumpToEnd() }
        let rig = HostRig(controller: controller, size: CGSize(width: 220, height: 300))
        defer { rig.detach() }
        #expect(await rig.settle() == nil)
        #expect(controller.viewportTop > 1000)
        rig.scroll(to: 40)
        let place = controller.savedPlace()
        rig.resize(to: CGSize(width: 220, height: 280))
        #expect(await rig.settle() == nil)
        #expect(controller.savedPlace() == place)
        #expect(!controller.isFollowing)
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

    /// Reads a chat as VoiceOver does at its worst: it keeps the list it was given until it is told of another, and
    /// scrolls no further than it must. Every row must follow the one before it, and its buttons must follow the row.
    @Test(arguments: 0..<3 * scale)
    func voiceOverReadsEveryRowAndButton(seed: Int) async {
        var rng = TestRNG(seed: UInt64(seed))
        let rows = (0..<60).map {
            ChatRow(id: "row \($0)", height: rng.pick([20, 45, 130, 700]), buttons: rng.pick([0, 0, 1, 2]))
        }
        let rig = await Self.makeRig(rows)
        defer { rig.detach() }
        #if os(macOS)
            rig.view.overlayHost.isVoiceOverOn = { seed.isMultiple(of: 2) }
        #endif
        rig.view.overlayProvider = Buttons()
        _ = await rig.settle()

        var given: [NSObject]?
        #if os(iOS)
            rig.view.contentView.onAccessibleElementsChange = { given = nil }
        #endif
        var current: NSObject?
        var read: [String] = []
        while read.count < 1_000 {
            let elements = given ?? Self.elementsForVoiceOver(rig)
            #if os(iOS)
                given = elements
            #endif
            let next = current.map { current in elements.firstIndex { $0 === current }.map { $0 + 1 } ?? elements.count } ?? 0
            guard next < elements.count else { break }
            current = elements[next]
            read.append(Self.label(of: elements[next]))
            guard let row = rows.firstIndex(where: { ([$0.id] + $0.buttonIDs).contains(read[read.count - 1]) }) else { break }
            let frame = rig.controller.layout.frame(forItemAt: row)
            let isButton = read[read.count - 1] != rows[row].id
            let top = rig.controller.viewportTop
            let shown = isButton ? max(top, frame.maxY - 300) : min(max(top, min(frame.minY, frame.maxY - 300)), frame.minY)
            if shown != top { rig.scroll(to: shown) }
            rig.layOut()
        }
        #expect(read == rows.flatMap { [$0.id] + $0.buttonIDs })
    }

    /// VoiceOver must find the same links in a text as in Apple's text view, where they are drawn, and open them.
    @Test(arguments: 0..<UInt64(5 * scale))
    func voiceOverFindsTheLinksThatApplesTextViewHas(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let texts = (0..<5).map { _ in
            let text = NSMutableAttributedString()
            for part in 0..<rng.int(in: 1..<12) {
                let word = rng.pick(["word ", "two words ", "é👩‍👩‍👧 ", "日本語", "שלום ", "a long piece of text that wraps "])
                let bold = rng.chance(30)
                var style: [NSAttributedString.Key: Any] = [
                    .font: PlatformFont.systemFont(ofSize: 14, weight: bold ? .bold : .regular)
                ]
                if rng.chance(40) { style[.link] = URL(string: "https://example.com/\(rng.chance(50) ? 0 : part)") }
                text.append(NSAttributedString(string: word, attributes: style))
            }
            return text
        }
        let rig = await Self.makeRig(
            texts.enumerated().map {
                TextItem(id: "\($0)", styledText: StyledText(attributedString: $1, defaultFont: .system(size: 14)))
            })
        defer { rig.detach() }
        var opened: [URL] = []
        rig.view.onTapItem = { id, point in
            let origin = rig.controller.itemIndex.index(for: id).map { rig.controller.layout.frame(forItemAt: $0).origin }
            let there = CGPoint(x: point.x + (origin?.x ?? 0), y: point.y + (origin?.y ?? 0))
            if let url = rig.controller.link(atDocumentPoint: there) { opened.append(url) }
            return true
        }
        let links = Self.links(rig)
        #expect(links.map(\.name) == texts.flatMap(Self.applesLinks))
        #if os(macOS)
            for (row, text) in zip(Self.elements(rig), texts) {
                #expect(Self.marks(row) == Self.marks(Self.textView(text)))
                let press = #selector((any NSAccessibilityProtocol).accessibilityPerformPress)
                #expect(!row.isAccessibilitySelectorAllowed(press))
                #expect(row.links.allSatisfy { $0.isAccessibilitySelectorAllowed(press) })
                // What else VoiceOver asks a text, which the row must answer to have its links pressed.
                #expect(row.accessibilityNumberOfCharacters() == text.length)
                for (link, place) in zip(row.links, row.linkPlaces) {
                    #expect(row.accessibilityFrame(for: place) == link.accessibilityFrame())
                    #expect(row.accessibilityStyleRange(for: place.location) == place)
                    #expect(row.accessibilityString(for: place) == link.accessibilityLabel())
                }
                for index in 0..<text.length {
                    let character = row.accessibilityRange(for: index)
                    #expect(character == (text.string as NSString).rangeOfComposedCharacterSequence(at: index))
                    // A space at the end of a line hangs over it.
                    let isSpace = row.accessibilityString(for: character) == " "
                    let area = row.accessibilityFrame().insetBy(dx: isSpace ? -10 : -1, dy: -1)
                    #expect(area.contains(row.accessibilityFrame(for: character)))
                    #expect(row.accessibilityFrame(for: character) != row.accessibilityFrame())
                }
            }
        #endif
        for link in links {
            link.press()
            let url = try #require(opened.last)
            // In every link, a point that shows it, by looking at each.
            let points = stride(from: link.frame.minY + 1, to: link.frame.maxY, by: 3).lazy.flatMap { y in
                stride(from: link.frame.minX + 1, to: link.frame.maxX, by: 2).lazy.map { CGPoint(x: $0, y: y) }
            }
            #expect(points.contains { rig.controller.link(atDocumentPoint: $0) == url })
            #expect(link.name.hasSuffix(url.absoluteString))
        }
        #expect(opened.count == links.count)
        #expect(rig.opened.isEmpty)

        // One that the app leaves opens.
        let takes = rig.view.onTapItem
        rig.view.onTapItem = { _, _ in false }
        for link in links { link.press() }
        #expect(rig.opened == opened)
        rig.view.onTapItem = takes

        // Changed, a row has the links of its new text once that is prepared, and none until then. A link that VoiceOver
        // may be on never becomes another.
        func show(_ texts: [NSAttributedString]) {
            rig.controller.setItems(
                [GatedItem(id: "top", height: 300)]
                    + texts.enumerated().map {
                        TextItem(id: "\($0)", styledText: StyledText(attributedString: $1, defaultFont: .system(size: 14)))
                    })
        }
        // Below the view, and in it, where rows are prepared at once.
        for top in [0, 300] as [CGFloat] {
            show(texts)
            #expect(await rig.settle() == nil)
            rig.scroll(to: top)
            #expect(await rig.settle() == nil)
            let old = Self.elements(rig).flatMap(\.links).map { ($0, Self.address(ofLink: $0)) }
            let changed = texts.map { _ in rng.pick(texts) }
            show(changed)
            for isPrepared in [false, true] {
                if isPrepared { _ = await rig.settle() }
                for (row, text) in zip(Self.elements(rig), changed) where isPrepared || !row.links.isEmpty {
                    #expect(row.links.map(Self.name(ofLink:)) == Self.applesLinks(text))
                    #if os(macOS)
                        #expect(Self.marks(row) == Self.marks(Self.textView(text)))
                    #endif
                }
                for (link, address) in old { #expect(Self.address(ofLink: link) == address) }
            }
        }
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

    private static func elementsForVoiceOver(_ rig: HostRig) -> [NSObject] {
        #if os(macOS)
            (rig.view.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }
        #else
            (rig.view.contentView.accessibilityElements ?? []).compactMap { $0 as? NSObject }
        #endif
    }

    private static func label(of element: NSObject) -> String {
        #if os(macOS)
            let element = element as? any NSAccessibilityProtocol
            return element?.accessibilityTitle() ?? element?.accessibilityValue() as? String ?? ""
        #else
            return element.accessibilityLabel ?? ""
        #endif
    }

    @Test
    func memoryWarningsDropItemsFarFromTheView() async {
        let rig = await Self.makeRig((0..<400).map { TextItem(id: "r\($0)", text: "row \($0)") })
        defer { rig.detach() }
        let controller = rig.controller
        rig.scroll(to: 6_000)
        _ = await rig.settle()
        controller.storePreparedItem(controller.prepareRequest(forItemAt: 0).prepare())
        #expect(controller.preparedEntry(forItemID: "r0") != nil)
        rig.releaseMemory()
        #expect(controller.preparedEntry(forItemID: "r0") == nil)
        let visible = controller.layout.indices(overlapping: rig.visibleRect)
        #expect(visible.allSatisfy { controller.preparedEntry(forItemAt: $0) != nil })
        #expect(rig.snapshot().structure.contains { $0.hasPrefix("item") })
    }

    /// Old rows dropped from the start, up to one that is partly on screen, leave the reader at the first
    /// row that stays. Rows put in their place count as what was read.
    @Test(arguments: [0, 1, 100])
    func droppingTheStartKeepsWhatStays(added: Int) async {
        let count = CountedItem.Count()
        let rows = (0..<200).map { CountedItem(id: "r\($0)", count: count) }
        let new = (0..<added).map { CountedItem(id: "new\($0)", count: count) }
        for replacesAll in [false, true] {
            let rig = await Self.makeRig(rows)
            defer { rig.detach() }
            rig.scroll(to: 990)
            _ = await rig.settle()
            if replacesAll { rig.controller.setItems(new + rows[50...]) } else { rig.controller.replaceItems(0..<50, with: new) }
            #expect(await rig.settle() == nil)
            #expect(rig.visibleRect.minY == min(990, CGFloat(added) * 20))
        }
    }

    /// A reload while the view is away can put the edge of a new row at its top. The list must not take
    /// that row, which the reader never saw, for the place to keep once the row gets its real height.
    @Test func aRowThatPeeksInAfterAReloadDoesNotTakeThePlace() async throws {
        let controller = DisplayController(
            configuration: DisplayConfiguration(
                layout: WaterfallLayout(columns: .fixed(1), rowSpacing: 6, insets: DisplayEdgeInsets(all: 10))))
        let rig = HostRig(controller: controller, size: CGSize(width: 420, height: 420))
        defer { rig.detach() }
        let rows = (0..<40).map { TestTextItem(id: "r\($0)", text: "row \($0)") }
        controller.setItems(rows)
        #expect(await rig.settle() == nil)
        let sizes = rows.indices.map { (rows[$0].id, controller.layout.size(at: $0)) }
        rig.detach()
        controller.setItems([])
        controller.setItems(
            [TestTextItem(id: "new", text: String(repeating: "much taller than its estimate ", count: 40))] + rows,
            measuredSizes: Dictionary(uniqueKeysWithValues: sizes))
        rig.attach()
        #expect(await rig.settle() == nil)
        #expect(abs(controller.layout.frame(forItemAt: 1).minY - controller.viewportTop - 10) < 1)
    }

    #if os(macOS)
        /// Rows shorter than their estimates can bring one into view that was too far away to be measured. The
        /// place saved then is the one the view keeps once that row has its real height. UIKit measures all of them
        /// later, in one pass.
        @Test
        func thePlaceSavedAfterAnEditIsTheOneKept() async throws {
            let count = CountedItem.Count()
            let tall = (0..<10).map { TestTextItem(id: "t\($0)", text: String(repeating: "much taller than its estimate ", count: 40)) }
            let short = (0..<3).map { TextItem(id: "s\($0)", text: String(repeating: "i", count: 200)) }
            let rig = await Self.makeRig(tall + (0..<400).map { CountedItem(id: "r\($0)", count: count) })
            defer { rig.detach() }
            rig.scroll(to: rig.controller.layout.totalHeight - 400)
            #expect(await rig.settle() == nil)
            rig.controller.setItems(tall + short)
            let place = try #require(rig.controller.savedPlace())
            #expect(await rig.settle() == nil)
            #expect(rig.controller.offset(for: place) == rig.controller.viewportTop)
        }
    #endif

    /// A wide view can show all of a code block, or more of its end than the reader had scrolled to. Narrow
    /// again, the block is back where the reader left it, whether or not it was in view meanwhile.
    @Test(arguments: [false, true])
    func aCodeBlockKeepsItsOffsetThroughAResize(leavesView: Bool) async {
        let count = CountedItem.Count()
        let code = WideCodeTestItem(id: "code", code: String(repeating: "x", count: 60))
        let rig = await Self.makeRig([code] + (0..<200).map { CountedItem(id: "r\($0)", count: count) })
        defer { rig.detach() }
        rig.scrollCode(to: 200)
        if leavesView { rig.scroll(to: 3_000) }
        #expect(await rig.settle() == nil)
        rig.resize(to: CGSize(width: 420, height: 300))
        rig.scroll(to: 0)
        #expect(await rig.settle() == nil)
        #expect((rig.view.scrollableRegions["code"]?.scrollX ?? 200) < 200)
        rig.resize(to: CGSize(width: 220, height: 300))
        #expect(await rig.settle() == nil)
        #expect(rig.view.scrollableRegions["code"]?.scrollX == 200)
    }

    /// A view keeps its place while it is folded shut, out of its window, or moved to another one,
    /// whatever changes meanwhile.
    @Test(arguments: ["folded", "detached", "moved"])
    func aViewThatComesBackKeepsItsPlace(way: String) async {
        let count = CountedItem.Count()
        let rig = await Self.makeRig((0..<200).map { CountedItem(id: "r\($0)", count: count) })
        defer { rig.detach() }
        rig.scroll(to: 990)
        _ = await rig.settle()
        let size = rig.visibleRect.size
        switch way {
        case "folded": rig.resize(to: CGSize(width: size.width, height: 0))
        case "detached": rig.detach()
        default: rig.moveToNewWindow()
        }
        rig.controller.replaceItems(0..<0, with: (0..<30).map { CountedItem(id: "new\($0)", count: count) })
        #expect(rig.controller.savedPlace()?.anchorID == "r49")
        switch way {
        case "folded": rig.resize(to: size)
        case "detached": rig.attach()
        default: break
        }
        #expect(await rig.settle() == nil)
        #expect(rig.visibleRect.minY == 1_590)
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

    /// A view that gets taller prepares the screens around it as if it had opened that tall.
    @Test
    func aTallerViewPreparesMore() async {
        let count = CountedItem.Count()
        let rig = await Self.makeRig((0..<400).map { CountedItem(id: "r\($0)", count: count) })
        defer { rig.detach() }
        func ready() -> Int { rig.controller.items.count { rig.controller.preparedEntry(forItemID: $0.id) != nil } }
        let width = rig.visibleRect.width
        rig.resize(to: CGSize(width: width, height: 100))
        #expect(await rig.settle() == nil)
        rig.resize(to: CGSize(width: width, height: 900))
        #expect(await rig.settle() == nil)
        #expect(ready() >= 45 * 3)
        // A small step plans nothing anew.
        rig.scroll(to: 2_000)
        #expect(await rig.settle() == nil)
        let planned = rig.controller.lastScheduledTop
        rig.scroll(to: 2_010)
        #expect(await rig.settle() == nil)
        #expect(rig.controller.viewportTop == 2_010 && rig.controller.lastScheduledTop == planned)
    }

    /// A row above that turns out much taller than its estimate doesn't push away what is shown, also in a
    /// list too short to scroll to it at first.
    @Test
    func rowsStayWhenOneAboveIsMeasured() async {
        let rig = await Self.makeRig()
        defer { rig.detach() }
        let tall = TextItem(id: "tall", text: (0..<120).map { "Line \($0)" }.joined(separator: "\n"))
        rig.controller.replaceItems(0..<0, with: [tall])
        #expect(await rig.settle() == nil)
        #expect(rig.controller.layout.frame(forItemAt: 0).height > 1_500)
        #expect(rig.visibleRect.contains(rig.controller.layout.frame(forItemAt: 1)))
    }

    /// Sizes from another width or theme are estimates too, so a row above that is measured again doesn't
    /// push away what is shown.
    @Test(arguments: [true, false])
    func rowsStayWhenOneAboveIsMeasuredAgain(isResize: Bool) async {
        let rig = await Self.makeRig((0..<60).map { GrowingRow(id: "r\($0)") })
        defer { rig.detach() }
        let controller = rig.controller
        rig.scroll(to: controller.layout.frame(forItemAt: 30).minY)
        #expect(await rig.settle() == nil)
        // Offscreen work is applied between turns, so the rows above keep their old sizes until then.
        if isResize {
            rig.resize(to: CGSize(width: 150, height: 300))
        } else {
            controller.setTheme("wide", version: controller.appearance.themeVersion + 1)
            rig.layOut()
        }
        let shown = controller.layout.indices(overlapping: rig.visibleRect)[0]
        #expect(controller.preparedEntry(forItemAt: shown - 1).map { $0.key != controller.currentKey(forItemAt: shown - 1) } == true)
        rig.scroll(to: controller.layout.frame(forItemAt: shown).minY - 100)
        rig.layOut()
        #expect(abs(controller.layout.frame(forItemAt: shown).minY - rig.visibleRect.minY - 100) < 1)
    }

    /// A row the reader sees keeps its place when it is measured for a new theme, whichever comes first.
    @Test(arguments: [[30], [30, 31], [31]])
    func rowsInViewStayWhenTheyAreMeasuredAgain(stored: [Int]) async {
        let rig = await Self.makeRig((0..<60).map { GrowingRow(id: "r\($0)") })
        defer { rig.detach() }
        let controller = rig.controller
        rig.scroll(to: controller.layout.frame(forItemAt: 30).minY)
        #expect(await rig.settle() == nil)
        controller.updating {
            controller.setTheme("wide", version: controller.appearance.themeVersion + 1)
            for index in stored { controller.storePreparedItem(controller.prepareRequest(forItemAt: index).prepare()) }
        }
        #expect(await rig.settle() == nil)
        #expect(abs(controller.layout.frame(forItemAt: 30).minY - rig.visibleRect.minY) < 1)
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

    /// Opening and jumping around a long document prepares only what is near the view, and a document at
    /// rest does nothing. Which rows doesn't depend on the machine. How often does a little: the frame prepares
    /// what is in view without waiting for the queue, and the queue what no frame has put in place yet.
    @Test
    func workStaysNearTheView() async {
        let count = CountedItem.Count()
        let rig = await Self.makeRig((0..<50_000).map { CountedItem(id: "r\($0)", count: count) })
        defer { rig.detach() }
        func taken() -> [String: Int] { count.prepared.withLock { exchange(&$0, with: [:]) } }
        let rowsPerScreen = Int(rig.visibleRect.height / 20)
        let limit = rowsPerScreen * 7 + 1
        func check(_ taken: [String: Int]) {
            #expect((rowsPerScreen...limit).contains(taken.count))
            #expect(taken.values.reduce(0, +) <= limit * 3)
        }
        check(taken())
        for top in [500_000, 499_000, 200_000, 990_000] as [CGFloat] {
            rig.scroll(to: top)
            #expect(await rig.settle() == nil)
            check(taken())
        }
        #expect(!rig.controller.desiredFrameUpdates)
        rig.scroll(to: 989_990)
        #expect(await rig.settle() == nil)
        #expect(taken().values.reduce(0, +) <= 2)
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

    /// VoiceOver elements are reused by item ID, so nothing from an earlier role may be read out.
    @Test
    func accessibilityFollowsAnItemsRole() async {
        let roles: [DisplayAccessibilityDescriptor.Role] = [
            .disclosure(isExpanded: true), .staticText, .image, .heading(level: 2), .staticText,
            .disclosure(isExpanded: false), .heading(level: 3), .image,
        ]
        func item(_ step: Int) -> RoleItem {
            RoleItem(id: "a", descriptor: DisplayAccessibilityDescriptor(label: "step \(step)", role: roles[step]))
        }
        let rig = await Self.makeRig([item(0)])
        defer { rig.detach() }
        _ = Self.elements(rig)
        for step in roles.indices.dropFirst() {
            rig.controller.setItems([item(step)])
            _ = await rig.settle()
            let reused = Self.elements(rig).map(Self.spoken)
            let fresh = await Self.makeRig([item(step)])
            #expect(reused == Self.elements(fresh).map(Self.spoken))
            fresh.detach()
        }
    }
}
