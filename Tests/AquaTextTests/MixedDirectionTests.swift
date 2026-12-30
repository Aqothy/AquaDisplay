import CoreGraphics
import Foundation
import Testing

@testable import AquaText

#if canImport(AppKit)
    import AppKit
#else
    import UIKit
#endif

/// Where carets are on lines that mix directions, and what a point there finds, compared with Apple's text views.
@MainActor
struct MixedDirectionTests {
    private static let width: CGFloat = 220

    #if canImport(AppKit)
        /// Its carets are on whole points.
        private static let tolerance: CGFloat = 1
        private static func isElsewhereOnIOS(_: Int, in _: TextLine) -> Bool { false }
        private typealias NativeFont = NSFont
        /// `NSTextView`, with the text system that says where its carets are.
        @MainActor private final class Native {
            private let view = NSTextView(usingTextLayoutManager: false)
            /// Where each line starts, and its middle.
            private(set) var lines: [(start: Int, middle: CGFloat)] = []

            init(_ text: String, font: NSFont, rightAligned: [Range<Int>]) {
                view.frame = CGRect(x: 0, y: 0, width: width, height: 2_000)
                view.textContainerInset = .zero
                view.textContainer?.lineFragmentPadding = 0
                view.string = text
                view.font = font
                // By itself it does so only where the system's language is written from the right.
                for range in rightAligned { view.setAlignment(.right, range: NSRange(range)) }
                guard let manager = view.layoutManager, let container = view.textContainer else { return }
                manager.ensureLayout(for: container)
                manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { rect, _, _, glyphs, _ in
                    self.lines.append((manager.characterIndexForGlyph(at: glyphs.location), rect.midY))
                }
            }

            func offset(at point: CGPoint) -> Int { view.characterIndexForInsertion(at: point) }

            func caret(_ offset: Int) -> CGFloat? {
                var positions = [CGFloat](repeating: 0, count: view.string.utf16.count + 1)
                var offsets = [Int](repeating: 0, count: positions.count)
                let count = view.layoutManager?.getLineFragmentInsertionPoints(
                    forCharacterAt: offset, alternatePositions: false, inDisplayOrder: false, positions: &positions, characterIndexes: &offsets)
                return offsets.prefix(count ?? 0).firstIndex(of: offset).map { positions[$0] }
            }
        }
    #else
        /// Its carets are centered on their place, on a whole pixel.
        private static let tolerance: CGFloat = 1.5
        /// `UITextView` puts the caret before a line break after the last word, also where that is inside the line, and
        /// that at a wrapped line's start before its first word.
        private static func isElsewhereOnIOS(_ offset: Int, in line: TextLine) -> Bool {
            line.endsWithNewline && offset == line.range.upperBound - 1 || !line.isParagraphStart && offset == line.range.lowerBound
        }
        private typealias NativeFont = UIFont
        @MainActor private final class Native {
            private let view = UITextView(usingTextLayoutManager: true)
            private(set) var lines: [(start: Int, middle: CGFloat)] = []

            init(_ text: String, font: UIFont, rightAligned: [Range<Int>]) {
                view.frame = CGRect(x: 0, y: 0, width: width, height: 2_000)
                view.textContainerInset = .zero
                view.textContainer.lineFragmentPadding = 0
                view.text = text
                view.font = font
                view.layoutIfNeeded()
                for offset in 0..<text.utf16.count {
                    guard let rect = rect(offset), rect.midY > (lines.last?.middle ?? -1) + 4 else { continue }
                    lines.append((offset, rect.midY))
                }
            }

            private func rect(_ offset: Int) -> CGRect? {
                view.position(from: view.beginningOfDocument, offset: offset).map(view.caretRect)
            }

            func offset(at point: CGPoint) -> Int {
                view.closestPosition(to: point).map { view.offset(from: view.beginningOfDocument, to: $0) } ?? -1
            }

            func caret(_ offset: Int) -> CGFloat? { rect(offset)?.minX }
        }
    #endif

    /// Apple's text views leave no stripe between selected lines and paragraphs, however far apart they are.
    @Test(arguments: [0, 3, 4.5, 20] as [CGFloat], [0, 6, 30] as [CGFloat])
    func theSpaceBetweenSelectedLinesIsHighlighted(lineSpacing: CGFloat, paragraphSpacing: CGFloat) throws {
        let style = NSMutableParagraphStyle()
        (style.lineSpacing, style.paragraphSpacing, style.paragraphSpacingBefore) = (lineSpacing, paragraphSpacing, paragraphSpacing / 2)
        let text = NSAttributedString(
            string: "several words that need more than one line\nshort\n\nand more words, also for two lines or so",
            attributes: [.font: NativeFont.systemFont(ofSize: 15), .paragraphStyle: style])
        let selected = NSRange(location: 5, length: text.length - 10)
        func gaps(_ rects: [CGRect]) -> CGFloat {
            var (end, gaps) = (rects.map(\.minY).min() ?? 0, 0.0 as CGFloat)
            for rect in rects.sorted(by: { $0.minY < $1.minY }) { (end, gaps) = (max(end, rect.maxY), gaps + max(0, rect.minY - end)) }
            return gaps
        }
        #if canImport(AppKit)
            let view = NSTextView(usingTextLayoutManager: false)
            view.frame = CGRect(x: 0, y: 0, width: Self.width, height: 2_000)
            view.textStorage?.setAttributedString(text)
            let (manager, container) = (try #require(view.layoutManager), try #require(view.textContainer))
            manager.ensureLayout(for: container)
            var native: [CGRect] = []
            manager.enumerateEnclosingRects(forGlyphRange: selected, withinSelectedGlyphRange: selected, in: container) { rect, _ in
                native.append(rect)
            }
        #else
            let view = UITextView(frame: CGRect(x: 0, y: 0, width: Self.width, height: 2_000))
            view.attributedText = text
            view.selectedRange = selected
            let native = view.selectionRects(for: try #require(view.selectedTextRange)).map(\.rect).filter { $0.width > 0 }
        #endif
        #expect(!native.isEmpty && gaps(native) < 0.5)
        let rects = TextLayoutEngine.layout(StyledText(attributedString: text, defaultFont: .system()), width: Self.width)
            .selectionRects(for: selected.location..<NSMaxRange(selected))
        #expect(rects.count > 4 && gaps(rects) == 0)
    }

    /// What decides the order of a line can be far away, such as the other bracket or the next letter.
    @Test(arguments: 0..<UInt64(4))
    func linesAreInTheOrderOfTheirWholeParagraph(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0x0DE5_0000 ^ seed)
        let words = ["word", "שלום", "مرحبا", "(", ")", "[", "]", "12.5%", "-", "a:b", "\u{2067}", "\u{2069}", "\u{200F}"]
        for _ in 0..<(3 * fuzzScale) {
            let text = (0..<rng.int(in: 1..<30)).map { _ in
                rng.pick(words) + String(repeating: rng.pick([" ", " 1", ". "]), count: rng.pick([1, 1, 2, 200]))
                    + (rng.int(in: 0..<12) == 0 ? "\n" : "")
            }.joined()
            let layout = TextLayoutEngine.layout(StyledText(text, font: TextTestFonts.body), width: Self.width)
            let whole = CTTypesetterCreateWithAttributedString(
                NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): TextTestFonts.body.font]))
            for (index, line) in layout.lines.enumerated() where !line.range.isEmpty {
                let ours = layout.shapedLine(at: index).runs.flatMap { $0.isRightToLeft ? $0.range.reversed() : Array($0.range) }
                let set = CTTypesetterCreateLine(whole, CFRange(location: line.range.lowerBound, length: line.range.count))
                let theirs = (CTLineGetGlyphRuns(set) as? [CTRun] ?? []).flatMap { run in
                    let range = Range(NSRange(location: CTRunGetStringRange(run).location, length: CTRunGetStringRange(run).length)) ?? 0..<0
                    return CTRunGetStatus(run).contains(.rightToLeft) ? range.reversed() : Array(range)
                }
                let last = line.endsWithNewline ? line.range.upperBound - 1 : line.range.upperBound
                #expect(ours.filter { $0 < last } == theirs.filter { $0 < last }, "\(line.range) of \(text.debugDescription)")
            }
        }
    }

    /// Text that is shaped to measure it stays for drawing. It has to be what shaping it for that alone gives, also where
    /// a paragraph's style ends inside the text that decides a line's order, and whatever line is drawn first.
    @Test(arguments: 0..<UInt64(4))
    func measuredTextIsDrawnAsIfShapedForIt(seed: UInt64) {
        var rng = TextTestRNG(seed: 0x5A4E_0000 ^ seed)
        for _ in 0..<(10 * fuzzScale) {
            var text = StyledText((0..<rng.int(in: 2..<20)).map { _ in rng.pick(HardText.pieces) }.joined(), font: TextTestFonts.body)
            if rng.int(in: 0..<2) == 0, text.length > 1 {
                text.paragraphs = [StyledParagraph(start: 0), StyledParagraph(start: rng.int(in: 1..<text.length))]
            }
            let layout = PreparedText(text).fit(width: Self.width)
            let backwards = PreparedText(text).fit(width: Self.width)
            func glyphs(_ line: TextLine, isMeasured: Bool, in layout: TextLayout) -> [(CGGlyph, CGFloat)] {
                var shaper = LineShaper(layout)
                defer { shaper.finish() }
                // Measuring doesn't need the styles, so text with them was shaped apart.
                return (CTLineGetGlyphRuns(shaper.shape(line, includeStyleIndex: !isMeasured).line) as? [CTRun] ?? []).flatMap { run in
                    var glyphs = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
                    var positions = [CGPoint](repeating: .zero, count: glyphs.count)
                    CTRunGetGlyphs(run, CFRange(), &glyphs)
                    CTRunGetPositions(run, CFRange(), &positions)
                    return Array(zip(glyphs, positions.map(\.x)))
                }
            }
            let shapedBackwards = Array(backwards.lines.reversed().map { glyphs($0, isMeasured: false, in: backwards) }.reversed())
            for (index, line) in layout.lines.enumerated() where !line.range.isEmpty {
                let measured = glyphs(line, isMeasured: true, in: layout)
                #expect(
                    [glyphs(line, isMeasured: false, in: layout), shapedBackwards[index]].allSatisfy { shaped in
                        measured.elementsEqual(shaped) { $0.0 == $1.0 && abs($0.1 - $1.1) < 0.05 }
                    },
                    "\(line.range) of \(text.text.debugDescription), paragraphs from \(text.paragraphs.map(\.start))")
            }
        }
    }

    /// A paragraph stays shaped after it was drawn, with the colors that it had.
    @Test func shapedParagraphsAreNotDrawnInOldColors() throws {
        let layout = TextLayoutEngine.layout(StyledText("שלום word 日本", font: TextTestFonts.body), width: Self.width)
        for (channel, color) in [CGColor(red: 1, green: 0, blue: 0, alpha: 1), CGColor(red: 0, green: 0, blue: 1, alpha: 1)].enumerated() {
            for _ in 0..<2 {
                let context = try TextTestRender.drawTopDown(
                    layout, origin: .zero, width: 400, height: 60, scale: 2,
                    colors: TextColorMap(primary: color, secondary: color, tertiary: color))
                let pixels = TextTestRender.pixels(context)
                func isDrawn(_ byte: Int) -> Bool { stride(from: byte, to: pixels.count, by: 4).contains { pixels[$0] > 128 } }
                #expect(isDrawn(channel * 2) && !isDrawn(2 - channel * 2))
            }
        }
    }

    /// A character of several parts, such as a flag or a letter with vowel signs, has one caret, and no point finds
    /// a place inside it.
    @Test(arguments: 0..<UInt64(4))
    func noCaretIsInsideACharacter(seed: UInt64) {
        var rng = TextTestRNG(seed: 0xC1_0000 ^ seed)
        let pieces = HardText.pieces + ["🏴‍☠️", "✌️", "#️⃣ ", "का ", "অপার্টমেন্ট ", "שָׁלוֹם "]
        for _ in 0..<(10 * fuzzScale) {
            let text = (0..<rng.int(in: 1..<16)).map { _ in rng.pick(pieces) }.joined()
            let layout = TextLayoutEngine.layout(StyledText(text, font: TextTestFonts.body), width: Self.width)
            func isInside(_ offset: Int) -> Bool { offset < layout.length && !TextLayoutEngine.startsCluster(text as NSString, at: offset) }
            for (index, line) in layout.lines.enumerated() {
                let carets = layout.shapedLine(at: index).caretOffsets
                for offset in line.range.dropFirst() where isInside(offset) {
                    let local = offset - line.range.lowerBound
                    #expect(carets[local] == carets[local - 1], "caret \(offset) of \(line.range) in \(text.debugDescription)")
                }
                for x in stride(from: CGFloat(0), to: Self.width, by: 3) {
                    let offset = layout.offset(closestTo: CGPoint(x: x, y: line.top + line.height / 2))
                    #expect(!isInside(offset), "\(offset) at \(x) of \(line.range) in \(text.debugDescription)")
                }
            }
        }
    }

    /// A number inside right-to-left text runs against it. In a left-to-right paragraph, `NSTextView` then finds places
    /// up to a word away from the point, so there ours need only be as near as those.
    @Test(arguments: 0..<UInt64(4), [false, true])
    func caretsAndPointsMatchTheTextView(seed: UInt64, hasNumbers: Bool) throws {
        var rng = TextTestRNG(seed: 0x0FF5_0000 ^ seed)
        let font = NativeFont.systemFont(ofSize: 16)
        let words = ["word", "Hi!", "a-b", "(b)", "שלום", "עולם", "ה-ו", "مرحبا", "é", "日本"] + (hasNumbers ? ["12:30", "(12)", "3.", "ה-3"] : [])
        var compared = 0
        for _ in 0..<(10 * fuzzScale) {
            let text = (0..<rng.int(in: 1..<12)).map { _ in rng.pick(words) + (rng.int(in: 0..<8) == 0 ? "\n" : " ") }.joined() + "."
            let layout = TextLayoutEngine.layout(StyledText(text, font: TextFont(font: font)), width: Self.width)
            let native = Native(text, font: font, rightAligned: layout.lines.filter(\.bidiIsRTL).map(\.range))
            // Beside right-to-left text, a text view can also wrap a line whose last space doesn't fit.
            guard native.lines.map(\.start) == layout.lines.map(\.range.lowerBound) else { continue }
            for (line, middle) in zip(layout.lines, native.lines.map(\.middle)) {
                compared += 1
                func caret(_ offset: Int) throws -> CGFloat { try #require(layout.caretRect(for: offset)).minX }
                for offset in line.range where !Self.isElsewhereOnIOS(offset, in: line) {
                    let (ours, theirs) = (try caret(offset), try #require(native.caret(offset)))
                    #expect(abs(ours - theirs) < Self.tolerance, "caret \(offset) at \(ours), not \(theirs), of \(line.range) in \(text.debugDescription)")
                }
                for x in stride(from: CGFloat(0.3), to: Self.width, by: 2.7) {
                    let near = [x, x - 0.6, x + 0.6].map { layout.offset(closestTo: CGPoint(x: $0, y: line.top + line.height / 2)) }
                    let (ours, theirs) = (near[0], native.offset(at: CGPoint(x: x, y: middle)))
                    // The end of a wrapped line is also the next one's start, so a text view can stop before its last space.
                    let isPastWrap = !line.endsWithNewline && abs(ours - theirs) == 1 && max(ours, theirs) == line.range.upperBound
                    // Right of a number that starts a right-to-left line, `NSTextView` goes to the line above.
                    let isLineAbove = theirs == line.range.lowerBound - 1 && ours == line.range.lowerBound
                    let isAsNear = try hasNumbers && line.range.contains(theirs) && abs(caret(ours) - x) <= abs(caret(theirs) - x) + 0.6
                    // Where two places meet, `NSTextView` can go to the line's end for a tenth of a point.
                    func agreesBeside() -> Bool { [x - 0.3, x + 0.3].contains { near.contains(native.offset(at: CGPoint(x: $0, y: middle))) } }
                    #expect(near.contains(theirs) || isPastWrap || isLineAbove || isAsNear || agreesBeside(), "\(ours), not \(theirs), at \(x) of \(line.range) in \(text.debugDescription)")
                }
            }
        }
        #expect(compared > 5)
    }
}
