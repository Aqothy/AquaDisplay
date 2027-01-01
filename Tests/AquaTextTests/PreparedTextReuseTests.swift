import CoreGraphics
import CoreText
import Testing

@testable import AquaText

/// What stays measured when a text changes must be what measuring all of it again gives.
struct PreparedTextReuseTests {
    /// A long line in Arabic takes milliseconds to shape, and all bands that show a part of it need that at once.
    @Test func aTextLineIsShapedOnceForAllThreads() {
        let text = PreparedText(StyledText(String(repeating: "مرحبا بالعالم ", count: 140), font: TextTestFonts.body))
        // Other tests push lines out of the one that all share.
        let cache = LineShaper.Cache()
        let shaped = concurrentMap(Array(0..<16)) { _ in
            let shaper = LineShaper.whole(text.textLine(at: 0), of: text, in: cache)
            #expect(shaper.withLine(0..<text.length) { CTLineGetGlyphCount($0) } > 0)
            return shaper
        }
        #expect(shaped.allSatisfy { $0 === shaped[0] })
    }

    /// Drawing some lines in the middle of a paragraph takes no longer if that is 32 times as long, or in Arabic, where
    /// all of it is shaped first, not much longer.
    @Test(arguments: [("Кириллица и текст ", 4_000, 128_000), ("مرحبا بالعالم ", 8_000, 32_000)])
    func linesOfALongParagraphAreDrawnAsFast(word: String, short: Int, long: Int) throws {
        func drawingTime(_ length: Int) throws -> UInt64 {
            try (0..<4).map { _ in
                let text = StyledText(String(repeating: word, count: length / word.utf16.count), font: TextTestFonts.body)
                let layout = TextLayoutEngine.layout(text, width: 600)
                let context = try #require(TextTestRender.bitmapContext(width: 600, height: 256))
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                TextRenderer.draw(
                    layout, at: CGPoint(x: 0, y: -(layout.size.height / 2).rounded()), clip: CGRect(x: 0, y: 0, width: 600, height: 256),
                    colors: TextColorMap.lightFallback, in: context)
                return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
            }.min() ?? 0
        }
        #expect(try drawingTime(long) < 5 * drawingTime(short))
    }

    // One by one, as Core Text can stop for good when every thread for tasks asks for its first font at once.
    @Test(.serialized, arguments: 0..<UInt64(4 * fuzzScale))
    func aChangedTextIsAsMeasuredAnew(seed: UInt64) {
        var rng = TextTestRNG(seed: 0x9E05_0000 ^ seed)
        let (body, bold) = (TextTestFonts.body, TextTestFonts.body.with(bold: true, italic: false))
        for _ in 0..<30 {
            let pieces = rng.pick([
                HardText.pieces, ["word ", "AV. ", "café ", "日本 ", "\n", "\n", "\r\n", "\r", rng.pick(HardText.pieces)],
                ["word ", "مرحبا ", "שלום ", "12 ", "\n", "\n", "\r\n", "\u{2028}"],
            ])
            var parts = (0..<rng.int(in: 1..<40)).map { _ in (rng.pick(pieces), rng.int(in: 0..<8) == 0) }
            let options = TextLayoutOptions(wraps: rng.int(in: 0..<4) != 0)
            let hasParagraphs = rng.int(in: 0..<4) == 0
            let isCode = rng.int(in: 0..<4) == 0
            func styled() -> StyledText {
                var text = StyledText()
                for (part, isBold) in parts { text.append(part, font: isBold ? bold : body) }
                if hasParagraphs, text.length > 9 {
                    text.paragraphs = [StyledParagraph(start: 0), StyledParagraph(start: 7, alignment: .trailing)]
                }
                return text
            }
            func prepared(previous: PreparedText?) -> PreparedText {
                guard isCode else { return PreparedText(styled(), options: options, previous: previous) }
                return PreparedText(code: parts.map(\.0).joined(), font: TextTestFonts.code, previous: previous)
            }
            var last = prepared(previous: nil)
            _ = last.fit(width: 90)
            for _ in 0..<6 {
                switch rng.int(in: 0..<6) {
                case 0 where parts.count > 1: parts.removeLast(rng.int(in: 1..<parts.count))
                case 1: parts[rng.int(in: 0..<parts.count)].1.toggle()
                case 2: parts[rng.int(in: 0..<parts.count)].0 = rng.pick(pieces)
                default: parts += (0..<rng.int(in: 1..<4)).map { _ in (rng.pick(pieces), false) }
                }
                let (next, new) = (prepared(previous: last), prepared(previous: nil))
                let (kept, fresh) = (next.fit(width: 90), new.fit(width: 90))
                #expect(Self.isAsSet(kept, fresh), "\(new.text.debugDescription) after \(last.text.debugDescription)")
                last = next
            }
        }
    }

    /// Text that runs from right to left changes only the text line that it is in.
    @Test func aLineFromRightToLeftLeavesThoseBeforeItAlone() {
        // The last digits of the sum of these widths depend on who adds them up, us or Core Text.
        for tenths in 1..<10 {
            var styled = StyledText()
            styled.append(TextAttachment(size: CGSize(width: 65 + CGFloat(tenths) / 10.1, height: 20)), font: TextTestFonts.body)
            styled.append("「引用」 word\r\n", font: TextTestFonts.body)
            let before = PreparedText(styled).fit(width: 310)
            styled.append("\u{645}\u{631}\u{62D}\u{628}\u{627}", font: TextTestFonts.body)
            #expect(PreparedText(styled).fit(width: 310).lines[0] == before.lines[0])
        }
    }

    /// Core Text gives an emoji a height that differs by a hundredth of a point beside another one.
    private static func isAsSet(_ a: TextLayout, _ b: TextLayout) -> Bool {
        a.lines.elementsEqual(b.lines) {
            $0.range == $1.range && abs($0.width - $1.width) < 0.02 && abs($0.x - $1.x) < 0.02 && $0.height == $1.height
                && abs($0.top - $1.top) < 0.02 && abs($0.baseline - $1.baseline) < 0.02 && $0.endsWithNewline == $1.endsWithNewline
                && $0.paragraphIndex == $1.paragraphIndex && $0.bidiIsRTL == $1.bidiIsRTL && $0.columnWidth == $1.columnWidth
        }
    }
}
