import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaText

struct TextAttachmentTests {
    /// A shape that shows which way is up, in the color of the text.
    private struct Flag: TextAttachmentDrawing {
        var height: CGFloat = 0.5
        func draw(in rect: CGRect, of context: CGContext, color: CGColor, colors: any TextColorResolving) {
            context.setFillColor(color)
            context.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height * height))
        }
    }

    private static let pieces = [
        "word ", "another ", "(", ") ", ", ", ". ", "-", "“", "” ", "a\u{A0}b", " ", "  ", "longerwordhere ", "12:30 ", "\n", "👩🏽‍💻 ", "שלום ",
        "(עולם) ", "é ", "/",
    ]

    /// The same text for Core Text alone, with run delegates of its own.
    private static func coreTextFrame(_ text: StyledText, width: CGFloat) -> CTFrame {
        let string = NSMutableAttributedString(string: text.text)
        for run in text.runs {
            string.addAttribute(.init(kCTFontAttributeName as String), value: run.font.font, range: NSRange(run.range))
            guard let attachment = run.style.attachment else { continue }
            let room = UnsafeMutablePointer<(CGFloat, CGFloat, CGFloat)>.allocate(capacity: 1)
            room.initialize(to: (attachment.size.height - attachment.descent, attachment.descent, attachment.size.width))
            var callbacks = CTRunDelegateCallbacks(
                version: kCTRunDelegateVersion1, dealloc: { $0.deallocate() },
                getAscent: { $0.load(as: (CGFloat, CGFloat, CGFloat).self).0 },
                getDescent: { $0.load(as: (CGFloat, CGFloat, CGFloat).self).1 },
                getWidth: { $0.load(as: (CGFloat, CGFloat, CGFloat).self).2 })
            string.addAttribute(
                .init(kCTRunDelegateAttributeName as String), value: CTRunDelegateCreate(&callbacks, room) as Any,
                range: NSRange(run.range))
        }
        let framesetter = CTFramesetterCreateWithAttributedString(string)
        return CTFramesetterCreateFrame(
            framesetter, CFRange(), CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 100_000), transform: nil), nil)
    }

    private static func randomText(_ rng: inout TextTestRNG, raises: Bool = false) -> StyledText {
        var text = StyledText()
        for _ in 0..<rng.int(in: 2..<24) {
            if rng.int(in: 0..<3) == 0 {
                let size = CGSize(width: rng.int(in: 1..<90), height: rng.int(in: 1..<60))
                text.append(
                    TextAttachment(size: size, descent: CGFloat(rng.int(in: -5..<20)), text: "a", content: Flag()),
                    font: TextTestFonts.body, style: TextRunStyle(baselineOffset: raises ? rng.pick([0, 0, 6, -6]) : 0))
            } else {
                text.append(rng.pick(pieces), font: TextTestFonts.body)
            }
        }
        return text
    }

    /// Lines break and are as high as Core Text sets them, and each attachment is where Core Text left its room.
    @Test(arguments: 0..<UInt64(4 * fuzzScale))
    func attachmentsAreWhereCoreTextPutsThem(seed: UInt64) {
        var rng = TextTestRNG(seed: seed)
        for _ in 0..<40 {
            let (text, width) = (Self.randomText(&rng), CGFloat(rng.int(in: 95..<400)))
            let layout = TextLayoutEngine.layout(text, width: width)
            let frame = Self.coreTextFrame(text, width: width)
            let lines = CTFrameGetLines(frame) as? [CTLine] ?? []
            var origins = [CGPoint](repeating: .zero, count: lines.count)
            CTFrameGetLineOrigins(frame, CFRange(), &origins)
            let note = "seed \(seed), width \(width), \(text.text.debugDescription) \(text.runs.compactMap(\.style.attachment?.size))"
            let ranges = lines.map { CTLineGetStringRange($0) }.map { $0.location..<($0.location + $0.length) }
            #expect(layout.lines.map(\.range) == ranges, "\(note)")
            guard layout.lines.map(\.range) == ranges else { return }

            #expect(layout.attachments.map(\.offset) == text.runs.filter { $0.style.attachment != nil }.map(\.range.lowerBound))
            let placed = Dictionary(uniqueKeysWithValues: layout.attachments.map { ($0.offset, $0.frame) })
            #expect(placed.count == text.runs.count { $0.style.attachment != nil }, "\(note)")
            for (index, line) in lines.enumerated() {
                let ours = layout.lines[index]
                var (ascent, descent): (CGFloat, CGFloat) = (0, 0)
                CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                #expect(abs(ours.baseline - ours.top - ascent) < 1, "\(note) line \(index)")
                #expect(ours.height >= ascent + descent - 0.01 && ours.height < ascent + descent + 2, "\(note) line \(index)")
                for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
                    let offset = CTRunGetStringRange(run).location
                    guard let frame = placed[offset],
                        let attachment = text.runs[StyledRun.firstIndex(endingAfter: offset, in: text.runs)].style.attachment
                    else { continue }
                    var position = CGPoint.zero
                    CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
                    #expect(abs(frame.minX - (origins[index].x + position.x)) < 0.05, "\(note) offset \(offset)")
                    #expect(frame.size == attachment.size)
                    #expect(abs(frame.maxY - (ours.baseline + attachment.descent)) < 0.01)
                }
            }
        }
    }

    /// Drawn where ``TextLayout/attachments`` says, on lines that are cut, justified, or run from right to left too.
    @Test(arguments: 0..<UInt64(2 * fuzzScale))
    func attachmentsAreDrawnInTheirFrames(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 77 ^ seed)
        for _ in 0..<12 {
            var text = Self.randomText(&rng, raises: true)
            // Long lines with a tab are measured only once they are broken.
            if rng.int(in: 0..<4) == 0 { text.append(String(repeating: "word ", count: 60) + "\t", font: TextTestFonts.body) }
            text.append(" end", font: TextTestFonts.body)
            text.paragraphs = [StyledParagraph(start: 0, alignment: rng.pick([.natural, .center, .justified]))]
            let options = TextLayoutOptions(fixedLineHeight: rng.pick([nil, nil, 22]), maximumNumberOfLines: rng.pick([0, 0, 1, 2]))
            let layout = TextLayoutEngine.layout(text, width: CGFloat(rng.int(in: 95..<300)), options: options)
            let (width, height) = (800, (Int(layout.size.height) + 60) * 2)
            let origin = CGPoint(x: 4, y: 24)
            let ours = try TextTestRender.drawTopDown(
                layout, origin: origin, width: width, height: height, scale: 2, colors: TextTestFonts.blackColors,
                isBlank: rng.int(in: 0..<2) == 0)
            let expected = try TextTestRender.drawByCoreText(
                layout, origin: origin, width: width, height: height, scale: 2, colors: TextTestFonts.blackColors)
            for placed in layout.attachments {
                // Bitmaps have room for what reaches out of its line by the overhang.
                let line = try #require(layout.lines.first { $0.range.contains(placed.offset) })
                let overhang = layout.prepared.overhang
                #expect(placed.frame.minY >= line.top - overhang.above && placed.frame.maxY <= line.bottom + overhang.below)
                #expect(placed.frame.minX >= line.x - overhang.sides && placed.frame.maxX <= line.x + line.width + overhang.sides)
                Flag().draw(in: placed.frame, of: expected, color: TextTestFonts.blackColors.primary, colors: TextTestFonts.blackColors)
            }
            TextTestRender.assertPixelParity(ours, expected)
        }
    }

    /// Core Text draws nothing in the room it leaves.
    @Test func roomForOtherContentStaysEmpty() throws {
        var text = StyledText()
        text.append(TextAttachment(size: CGSize(width: 60, height: 40), centeredIn: TextTestFonts.body), font: TextTestFonts.body)
        let layout = TextLayoutEngine.layout(text, width: 200)
        let drawn = try TextTestRender.drawTopDown(
            layout, origin: .zero, width: 200, height: 100, scale: 2, colors: TextTestFonts.blackColors)
        #expect(TextTestRender.pixels(drawn).allSatisfy { $0 == 0 })
        #expect(layout.attachments.map(\.frame) == [CGRect(x: 0, y: 0, width: 60, height: 40)])
    }

    /// Bands above the first change are kept, so a change of size, or only of what is shown, has to count.
    @Test(arguments: [Flag(height: 1), Flag()])
    private func aChangedAttachmentIsDrawnAgain(content: Flag) {
        func layout(_ content: Flag, _ width: CGFloat) -> TextLayout {
            var text = StyledText("first line\nsecond ", font: TextTestFonts.body)
            text.append(TextAttachment(size: CGSize(width: width, height: 10), content: content), font: TextTestFonts.body)
            return TextLayoutEngine.layout(text, width: 300)
        }
        let (before, after) = (layout(Flag(), 20), layout(content, content == Flag() ? 21 : 20))
        #expect(TextDiff.unchangedHeight(before, layout(Flag(), 20)) == .infinity)
        #expect(TextDiff.unchangedHeight(before, after) <= before.lines[1].top)
    }

    @Test(arguments: 0..<UInt64(2 * fuzzScale))
    func plainTextHasTheWordsOfAttachments(seed: UInt64) {
        var rng = TextTestRNG(seed: 9 ^ seed)
        for _ in 0..<40 {
            // What each character of the text stands for.
            var (text, expected) = (StyledText(), [String]())
            for _ in 0..<rng.int(in: 1..<10) {
                if rng.int(in: 0..<2) == 0 {
                    expected.append(rng.pick(["", "x²", "a cat 🐈", "שלום"]))
                    text.append(TextAttachment(size: .zero, text: expected.last ?? ""), font: TextTestFonts.body)
                } else {
                    let word = rng.pick(["word ", "é", "שלום"])
                    expected += word.unicodeScalars.map { String($0) }
                    text.append(word, font: TextTestFonts.body)
                }
            }
            let start = rng.int(in: 0..<text.length + 1)
            let end = rng.int(in: start..<text.length + 1)
            #expect(text.plainText(in: start..<end) == expected[start..<end].joined())
            #expect(text.plainText() == expected.joined())
        }
    }
}
