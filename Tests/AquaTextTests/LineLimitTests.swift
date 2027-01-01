import CoreText
import Foundation
import Testing

@testable import AquaText

@Suite(.serialized)
struct LineLimitTests {
    private func line(_ text: String) -> CTLine {
        let key = NSAttributedString.Key(kCTFontAttributeName as String)
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [key: TextTestFonts.body.font]))
    }

    /// The last line shows as much as where Core Text cuts the rest of the text line, and those above it stay.
    @Test(arguments: 0..<20 as Range<UInt64>)
    func cutTextShowsAsMuchAsCoreTextCuts(seed: UInt64) throws {
        var rng = TextTestRNG(seed: seed)
        for _ in 0..<10 * fuzzScale {
            let string = (0..<rng.int(in: 2..<30)).map { _ in rng.pick(HardText.pieces) }.joined()
            let (width, count) = (CGFloat(rng.int(in: 60..<400)), rng.int(in: 1..<5))
            let whole = TextLayoutEngine.layout(StyledText(string, font: TextTestFonts.body), width: width)
            let cut = whole.cut(toLines: count)
            guard whole.lines.count > count else {
                #expect(cut.string == string)
                continue
            }
            let note = Comment("seed \(seed), \(count) lines \(width) wide: \(string.debugDescription)")
            #expect(cut.lines.count == count, note)
            #expect(cut.string.hasSuffix("…") && string.utf16.starts(with: cut.string.utf16.dropLast()), note)
            #expect(cut.lines.prefix(count - 1).map(\.range) == whole.lines.prefix(count - 1).map(\.range), note)

            let start = whole.lines[count - 1].range.lowerBound
            let end = whole.lines[(count - 1)...].first(where: \.endsWithNewline)?.range.upperBound ?? whole.prepared.length
            var rest = Array(string.utf16)[start..<end]
            // Core Text would cut the line as if they were more room.
            while let last = rest.last, FontTable.isInvisibleAtLineEnd(last) { rest.removeLast() }
            let all = line(String(decoding: rest, as: UTF16.self))
            guard CTLineGetTypographicBounds(all, nil, nil, nil) > width else { continue }
            let theirs = try #require(CTLineCreateTruncatedLine(all, width, .end, line("…")), note)
            let ours = line(String(decoding: cut.string.utf16.dropFirst(start), as: UTF16.self))
            let widths = [ours, theirs].map { CTLineGetTypographicBounds($0, nil, nil, nil) }
            // Each kerns the "…" in its own way, so there can be a letter more or less.
            #expect(abs(widths[0] - widths[1]) < 16, note)
        }
    }

    @Test func whatIsCutOffTakesItsStyleWithIt() throws {
        let link = try #require(URL(string: "https://a.b"))
        var text = StyledText("a\n\n", font: TextTestFonts.body)
        text.append(TextAttachment(size: CGSize(width: 30, height: 10), text: "image"), font: TextTestFonts.body)
        text.append("\n", font: TextTestFonts.body)
        text.append("link\nb", font: TextTestFonts.body, style: TextRunStyle(linkIndex: text.link(link)))
        text.paragraphs = [StyledParagraph(start: 0), StyledParagraph(start: 5, alignment: .center)]
        let whole = TextLayoutEngine.layout(text, width: 100)
        let cuts = (1...5).map { whole.cut(toLines: $0) }
        #expect(cuts.map(\.string) == ["a…", "a\n…", "a\n\n\u{FFFC}…", "a\n\n\u{FFFC}\nlink…", text.text])
        #expect(cuts.map(\.attachments.count) == [0, 0, 1, 1, 1])
        #expect(cuts.map(\.prepared.paragraphs.count) == [1, 1, 1, 2, 2])
        #expect(cuts.map { $0.prepared.runs.last?.style.linkIndex } == [nil, nil, nil, 0, 0])
        // Not even "…" fits.
        #expect(whole.resized(toWidth: 1).cut(toLines: 1).lines.count == 1)
        #expect(whole.cut(toLines: 0).string == text.text)

        // A second paragraph starting without a line break before it doesn't pull "…" onto a second line.
        var adjacent = StyledText("ab", font: TextTestFonts.body)
        adjacent.paragraphs = [StyledParagraph(start: 0), StyledParagraph(start: 1, spacingBefore: 12)]
        let cutAdjacent = TextLayoutEngine.layout(adjacent, width: 100).cut(toLines: 1)
        #expect(cutAdjacent.string == "a…")
        #expect(cutAdjacent.lines.count == 1)
        #expect(cutAdjacent.prepared.paragraphs.count == 1)

        // Alone on the first line of a paragraph, "…" is where that paragraph puts it.
        var centered = StyledText("a\n\nb", font: TextTestFonts.body)
        centered.paragraphs = [StyledParagraph(start: 0), StyledParagraph(start: 2, alignment: .center)]
        var expected = StyledText("a\n…", font: TextTestFonts.body)
        expected.paragraphs = centered.paragraphs
        let cutCentered = TextLayoutEngine.layout(centered, width: 100).cut(toLines: 2)
        #expect(cutCentered.string == "a\n…")
        #expect(cutCentered.lines.map(\.x) == TextLayoutEngine.layout(expected, width: 100).lines.map(\.x))
    }
}
