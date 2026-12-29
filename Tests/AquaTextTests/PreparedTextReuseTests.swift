import CoreGraphics
import Testing

@testable import AquaText

/// What stays measured when a text changes must be what measuring all of it again gives.
struct PreparedTextReuseTests {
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
            for _ in 0..<6 {
                switch rng.int(in: 0..<6) {
                case 0 where parts.count > 1: parts.removeLast(rng.int(in: 1..<parts.count))
                case 1: parts[rng.int(in: 0..<parts.count)].1.toggle()
                case 2: parts[rng.int(in: 0..<parts.count)].0 = rng.pick(pieces)
                default: parts += (0..<rng.int(in: 1..<4)).map { _ in (rng.pick(pieces), false) }
                }
                let (next, new) = (prepared(previous: last), prepared(previous: nil))
                #expect(next.paragraphs.count == new.paragraphs.count)
                for (a, b) in zip(next.paragraphs, new.paragraphs) {
                    #expect(a.range == b.range && a.runSlice == b.runSlice && a.isRTL == b.isRTL)
                    #expect(Self.isAsMeasured(a, b), "\(new.text.debugDescription) after \(last.text.debugDescription)")
                }
                last = next
            }
        }
    }
    private static func isAsMeasured(_ a: PreparedText.Paragraph, _ b: PreparedText.Paragraph) -> Bool {
        a.segments.elementsEqual(b.segments) {
            $0.end == $1.end && $0.totalWidth == $1.totalWidth && $0.visibleWidth == $1.visibleWidth
                && $0.metricsAndFlags >> 13 == $1.metricsAndFlags >> 13 && isAsHigh(a.metrics(of: $0), b.metrics(of: $1))
        }
            && a.hardLines.elementsEqual(b.hardLines) {
                $0.start == $1.start && $0.end == $1.end && $0.visibleWidth == $1.visibleWidth && $0.columnWidth == $1.columnWidth
                    && $0.isHardBreak == $1.isHardBreak && $0.bidiIsRTL == $1.bidiIsRTL && isAsHigh($0.metrics, $1.metrics)
            }
    }

    /// Core Text gives an emoji a height that differs by a hundredth of a point beside another one.
    private static func isAsHigh(_ a: LineFontMetrics, _ b: LineFontMetrics) -> Bool {
        abs(a.ascent - b.ascent) < 0.02 && abs(a.descent - b.descent) < 0.02 && abs(a.leading - b.leading) < 0.02
    }
}
