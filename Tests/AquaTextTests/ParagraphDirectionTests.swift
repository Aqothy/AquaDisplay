import CoreText
import Foundation
import Testing

@testable import AquaText

// Serialized: Core Text framesetters created on several threads at once deadlocked here.
@Suite(.serialized)
struct ParagraphDirectionTests {
    /// Helvetica without a cascade list: direction doesn't depend on glyphs, so Core Text needn't
    /// search other fonts for missing ones.
    static let font = TextFont(
        font: CTFontCreateWithFontDescriptor(
            CTFontDescriptorCreateWithAttributes(
                [kCTFontNameAttribute: "Helvetica", kCTFontCascadeListAttribute: [] as CFArray] as CFDictionary),
            12, nil))

    /// Core Text's direction for the paragraph `text` starts with: natural alignment flushes a
    /// paragraph's lines to its start edge, which is the right edge when it is right-to-left.
    static func coreTextIsRTL(_ text: String) -> Bool {
        let width: CGFloat = 10_000
        let attributed = NSAttributedString(
            string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font.font])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 1_000), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(), path, nil)
        var origin = CGPoint.zero
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 1), &origin)
        return origin.x > width / 2
    }

    /// A selected line break is highlighted after its line, on the left where that runs right to left.
    @Test(arguments: [
        ("שלום עולם\nשלום", true), ("שלום abc עולם\nשלום", true), ("abc def\nabc", false), ("é abc שלום def\nabc", false),
        ("é def\nabc", false), ("שלום é def\nabc", true),
    ])
    func lineBreaksAreHighlightedAfterTheirLine(text: String, isRTL: Bool) throws {
        for width in [50, 300] as [CGFloat] {
            let layout = TextLayoutEngine.layout(StyledText(text, font: .system()), width: width)
            let last = try #require(layout.lines.first { $0.endsWithNewline }).range
            let end = last.upperBound - 1
            for start in last.lowerBound..<end {
                let (line, withBreak) = (layout.selectionRects(for: start..<end), layout.selectionRects(for: start..<(end + 1)))
                try #require(line.count == withBreak.count && !line.isEmpty)
                let (left, right) = (withBreak[0].minX - line[0].minX, (withBreak.map(\.maxX).max() ?? 0) - (line.map(\.maxX).max() ?? 0))
                #expect(isRTL ? left < -3 && abs(right) < 0.01 : abs(left) < 0.01 && right > 3, "\(width) \(start): \(left) \(right)")
            }
        }
    }

    /// Every part of a character finds it, also where the direction changes and its caret is elsewhere on the
    /// line. Beside the text or in the space between lines, a point finds a character of the nearest line.
    @Test(
        arguments: 0..<UInt64(2 * max(1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)))
    func everyPointFindsACharacterOfItsLine(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0xC4A2_0000 ^ seed)
        for _ in 0..<40 {
            let text = (0..<rng.int(in: 1..<14)).map { _ in rng.pick(HardText.pieces) }.joined()
            let layout = TextLayoutEngine.layout(
                StyledText(text, font: .system()), width: CGFloat(rng.int(in: 60..<260)),
                options: TextLayoutOptions(lineSpacing: CGFloat(rng.int(in: 0..<2) * 8)))
            #expect(layout.characterOffset(at: CGPoint(x: 5, y: layout.size.height + 5)) == layout.length - 1)
            for (index, line) in layout.lines.enumerated() where !line.range.isEmpty {
                var characters: [(range: Range<Int>, rect: CGRect)] = []
                var offset = line.range.lowerBound
                while offset < line.range.upperBound {
                    let cluster = try #require(Range(TextLayoutEngine.clusterRange(in: text as NSString, at: offset)))
                    offset = cluster.upperBound
                    let unit = (text as NSString).character(at: cluster.lowerBound)
                    guard !TextLayoutEngine.endsLine(unit), !FontWidthTable.isTrailingIgnorable(unit) else { continue }
                    characters += layout.selectionRects(for: cluster).filter { $0.width > 1 }.map { (cluster, $0) }
                }
                for (range, rect) in characters {
                    for part in [0.1, 0.45, 0.55, 0.9] {
                        let point = CGPoint(x: rect.minX + rect.width * part, y: line.top + line.height / 2)
                        guard characters.count(where: { $0.rect.minX <= point.x && point.x < $0.rect.maxX }) == 1 else { continue }
                        #expect(range.contains(layout.characterOffset(at: point)), "\(text.debugDescription) \(range) at \(part)")
                    }
                }
                for x in [-20, line.x + 1, line.x + line.width + 20] {
                    let inside = layout.characterOffset(at: CGPoint(x: x, y: line.top + line.height / 2))
                    #expect(line.range.contains(inside), "\(text.debugDescription) line \(index) at \(x)")
                    guard index > 0, line.top - layout.lines[index - 1].bottom > 2 else { continue }
                    #expect(layout.characterOffset(at: CGPoint(x: x, y: line.top - 1)) == inside)
                }
            }
        }
    }

    /// Core Text moves a line end, or characters that show nothing, to a line of their own at some widths.
    /// That would show as a blank line.
    @Test(arguments: [
        "بالعالم of a\tb \r\nx", "بالعالم a\tb\r\nx", "a\tשלום \r\nx", "שלום\tעולם \u{200E}\u{200E}\nx", "a\tb \u{FEFF}\r\nx",
        "superlongidentifier0123456789 กู้ \u{FEFF}", "superlongidentifier0123456789 กู้ \u{FEFF}\r\nx",
    ])
    func aLineEndStaysOnItsLine(text: String) {
        let units = Array(text.utf16)
        let prepared = PreparedText(StyledText(text, font: .system(size: 16)))
        for width in stride(from: CGFloat(4), to: 200, by: 0.5) {
            let blank = prepared.fit(width: width).lines.filter {
                PreparedText.visibleEnd(in: units, from: $0.range.lowerBound, to: $0.range.upperBound) == $0.range.lowerBound
            }
            #expect(blank.isEmpty, "\(width) \(blank.map(\.range))")
        }
    }

    /// Each line starts where Core Text's frame puts it, also where a tab the line wrapped at, or a
    /// letter wider than the view, doesn't fit. Left-to-right text differs by design when centered or
    /// trailing: Core Text makes room for a tab at the end, which nobody sees.
    @Test(arguments: [
        "שלום עולם alpha \tindent foo", "שלום\t", "שלום עולם שלום\tעולם שלום", "مرحبا بالعالم «quoted» a\tb c",
    ], [TextAlignment.natural, .leading, .center, .trailing])
    func linesStartWhereCoreTextStartsThem(text: String, alignment: TextAlignment) throws {
        var setting: CTTextAlignment =
            switch alignment {
            case .leading: .left
            case .center: .center
            case .trailing: .right
            case .natural, .justified: .natural
            }
        let style = withUnsafePointer(to: &setting) { value in
            var alignment = CTParagraphStyleSetting(
                spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: value)
            return CTParagraphStyleCreate(&alignment, 1)
        }
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): Self.font.font,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style,
            ])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        for width in [6, 30, 40, 75, 100, 130, 180] as [CGFloat] {
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 10_000), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(), path, nil)
            var origins = [CGPoint](repeating: .zero, count: CFArrayGetCount(CTFrameGetLines(frame)))
            CTFrameGetLineOrigins(frame, CFRange(), &origins)
            let layout = TextLayoutEngine.layout(StyledText(text, font: Self.font, alignment: alignment), width: width)
            #expect(layout.lines.count == origins.count)
            for (line, origin) in zip(layout.lines, origins) {
                #expect(abs(line.x - origin.x) < 0.01, "\(line.range) at width \(width): \(line.x) instead of \(origin.x)")
            }
            #expect(layout.size.width <= width || width == 6 || alignment == .leading || alignment == .center)
        }
    }

    @Test(arguments: [
        "🇸🇦 مرحبا بكم",  // regional indicators are left-to-right
        "؟ what does this mean",  // Arabic question mark: right-to-left
        "׳ quoted",  // Hebrew geresh: right-to-left
        "\u{F8FF} שלום",  // private use
        "😀 مرحبا", "123 مرحبا", "\tمرحبا", "plain", "مرحبا",
        "\u{2067}abc\u{2069} مرحبا",  // text inside an isolate is skipped
        "\u{2066}مرحبا\u{2069} abc", "\u{2068}مرحبا\u{2069} abc",
        "\u{2066}\u{2067}abc\u{2069}def\u{2069} مرحبا",  // nested isolates
        "\u{2067}abc",  // an unterminated isolate runs to the paragraph's end
        "\u{2069}مرحبا abc",  // a PDI without an initiator
        "\u{202B}abc مرحبا", "\u{202E}abc",  // embeddings and overrides are not skipped
        "\u{200F}abc", "\u{061C}abc", "\u{200E}مرحبا",  // RLM, ALM, LRM
        "\u{2028}مرحبا", "\u{000B}مرحبا", "\u{000C}مرحبا",  // line separators don't end a paragraph
        "\u{05B0}abc",  // a combining mark is not strong
    ])
    func paragraphDirectionMatchesCoreText(_ text: String) {
        #expect(TextLayoutEngine.paragraphIsRTL(text as NSString, startingAt: 0) == Self.coreTextIsRTL(text))
    }

    /// The generated table agrees with Core Text at both ends of every run, and the bidi gate lets
    /// through every right-to-left character. Fails when an OS update changes Unicode's classes:
    /// run `scripts/generate-bidi-classes.py` again.
    @Test func paragraphDirectionTableMatchesCoreText() {
        let runs = TextLayoutEngine.strongClassRuns
        let starts = runs.map { $0 >> 2 }
        let boundaries = Set(starts + starts.dropFirst().map { $0 - 1 } + [0x10FFFF])
        // Paragraph separators and isolate controls are not first-strong candidates.
        let skipped: Set<UInt32> = [0x0A, 0x0D, 0x1C, 0x1D, 0x1E, 0x85, 0x2029, 0x2066, 0x2067, 0x2068, 0x2069]
        var mismatches: [String] = []
        for value in boundaries.sorted() where !skipped.contains(value) {
            guard let scalar = Unicode.Scalar(value) else { continue }
            for follower in ["\u{0628}", "a"] {
                let text = String(Character(scalar)) + follower
                if TextLayoutEngine.paragraphIsRTL(text as NSString, startingAt: 0) != Self.coreTextIsRTL(text) {
                    mismatches.append("U+\(String(value, radix: 16, uppercase: true)) before \(follower)")
                }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches.prefix(20))")

        for (index, run) in runs.enumerated() where run & 3 == 1 {
            let end = index + 1 < runs.count ? runs[index + 1] >> 2 : 0x110000
            for value in (run >> 2)..<end {
                guard let scalar = Unicode.Scalar(value) else { continue }
                #expect(
                    String(scalar).utf16.contains(where: TextLayoutEngine.isBiDiCodeUnit),
                    "U+\(String(value, radix: 16, uppercase: true)) is right-to-left but not a bidi unit")
            }
        }
    }
}
