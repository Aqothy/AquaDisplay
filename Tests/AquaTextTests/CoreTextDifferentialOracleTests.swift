import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaText

/// Random text in many scripts, fonts, and options, compared with what Core Text does with it.
struct CoreTextDifferentialOracleTests {
    private static let corpusPieces: [String] = [
        "alpha ", "beta-gamma ", "12:34 ", "$(.5) ", "AVToWaVe ", "office fluffy ",
        "日本語の文章。", "「引用」", "Кириллица ",
        "بِسْمِ اللَّهِ الرَّحْمَٰنِ الرَّحِيمِ ", "الْحَمْدُ،لِلَّهِ،رَبِّ،الْعَالَمِينَ ", "مرحبا بالعالم ",
        "שָׁלוֹם עוֹלָם ", "שלום ", "हिन्दी ", "ภาษาไทยไม่มีช่องว่าง",
        "👩🏽‍💻 ", "🇨🇦🇯🇵 ", "café ", "e\u{301}\u{302} ",
        "a\tb ", "\tindent ", "     ", "word\u{200E} ", "soft\u{00AD}hyphen ",
        "non\u{00A0}breaking ", "narrow\u{202F}nbsp ", "zero\u{200B}width ",
        "superlongunbrokenidentifier0123456789 ", "— ", "«quoted» ", "(paren) ",
    ]

    private static let oracleFonts: [TextFont] = {
        let base: [TextFont] = [
            TextTestFonts.body,
            TextTestFonts.body.with(bold: true, italic: false),
            TextTestFonts.code,
        ]
        let named = ["Georgia", "Futura-Medium", "Didot", "GeezaPro"].map {
            TextFont(font: CTFontCreateWithName($0 as CFString, 15, nil))
        }
        return base + named
    }()

    private static func randomStyled(
        _ rng: inout TextTestRNG,
        includeLineEndings: Bool,
        allowCustomShaping: Bool,
        allowDecorations: Bool
    ) -> StyledText {
        var styled = StyledText()
        let count = rng.int(in: 2..<14)
        let asciiOnly = rng.int(in: 0..<4) == 0
        let asciiPieces = corpusPieces.filter { $0.utf8.allSatisfy { $0 < 0x80 } }
        let lineEndings = ["\n", "\r\n", "\r", "\u{2028}"]

        for _ in 0..<count {
            var piece = rng.pick(asciiOnly ? asciiPieces : corpusPieces)
            if includeLineEndings, rng.int(in: 0..<6) == 0 {
                piece += rng.pick(lineEndings)
            }
            let font = rng.pick(oracleFonts)
            let tracking: CGFloat = allowCustomShaping && rng.int(in: 0..<10) == 0 ? 0.5 : 0
            let baselineOffset: CGFloat =
                allowCustomShaping && rng.int(in: 0..<10) == 0 ? (rng.int(in: 0..<2) == 0 ? 4 : -3) : 0
            let underlined = allowDecorations && rng.int(in: 0..<6) == 0
            let struck = allowDecorations && rng.int(in: 0..<8) == 0
            let bg: TextColor? = allowDecorations && rng.int(in: 0..<8) == 0 ? .secondary : nil
            if rng.int(in: 0..<8) == 0 {
                let size = CGSize(width: rng.int(in: 0..<120), height: rng.int(in: 0..<50))
                styled.append(
                    TextAttachment(size: size, descent: CGFloat(rng.int(in: -8..<20))), font: font,
                    style: TextRunStyle(tracking: tracking, baselineOffset: baselineOffset))
            }
            styled.append(
                piece, font: font,
                style: TextRunStyle(
                    backgroundColor: bg, isUnderlined: underlined, isStruck: struck,
                    tracking: tracking, baselineOffset: baselineOffset))
        }
        return styled
    }

    private static func splitParagraphs(_ ns: NSString, includeLineSeparator: Bool = false) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        var i = 0
        while i < ns.length {
            let u = ns.character(at: i)
            if u == 0x0A || u == 0x2029 || (includeLineSeparator && u == 0x2028) {
                ranges.append(start..<(i + 1))
                start = i + 1
                i += 1
            } else if u == 0x0D {
                let end = (i + 1 < ns.length && ns.character(at: i + 1) == 0x0A) ? i + 2 : i + 1
                ranges.append(start..<end)
                start = end
                i = end
            } else {
                i += 1
            }
        }
        if start < ns.length { ranges.append(start..<ns.length) }
        return ranges
    }

    @Test(arguments: 0..<4)
    func fullGeometryAlignmentTruncationAndResizeOracle(seed: UInt64) {
        var rng = TextTestRNG(seed: 0x0AAC_1000 ^ seed)
        let widths: [CGFloat] = [85, 160, 310, 540]
        let alignments: [TextAlignment] = [.natural, .leading, .center, .trailing, .justified]
        let iterations = 16 * fuzzScale

        for _ in 0..<iterations {
            var styled = Self.randomStyled(
                &rng, includeLineEndings: true, allowCustomShaping: true, allowDecorations: false)
            let alignment = rng.pick(alignments)
            styled.paragraphs = [StyledParagraph(start: 0, alignment: alignment)]
            let wraps = rng.int(in: 0..<5) != 0
            let maxLines = rng.int(in: 0..<4) == 0 ? rng.int(in: 1..<4) : 0
            let options = TextLayoutOptions(
                lineSpacing: rng.int(in: 0..<2) == 0 ? 0 : 2,
                wraps: wraps,
                maximumNumberOfLines: maxLines)
            let prepared = PreparedText(styled, options: options)

            for width in widths {
                let layout = prepared.fit(width: width)
                let ctx = "seed=\(seed) w=\(width) wraps=\(wraps) maxLines=\(maxLines) align=\(alignment) text=\(styled.text.debugDescription)"

                // 1. Structural & bounds invariants.
                if maxLines > 0 {
                    #expect(layout.lines.count <= maxLines, "\(ctx)")
                }
                var cursor = 0
                var prevTop: CGFloat = -1
                for (li, line) in layout.lines.enumerated() {
                    #expect(line.range.lowerBound == cursor, "\(ctx) line \(li)")
                    if !line.isTruncated {
                        #expect(line.range.upperBound > line.range.lowerBound, "\(ctx) line \(li)")
                    }
                    #expect(line.height > 0 && line.height.isFinite, "\(ctx) line \(li)")
                    #expect(line.width >= 0 && line.width.isFinite, "\(ctx) line \(li)")
                    #expect(line.x.isFinite, "\(ctx) line \(li)")
                    #expect(line.top >= prevTop - 0.001, "\(ctx) line \(li)")
                    prevTop = line.top
                    cursor = line.range.upperBound

                    // Truncated line must never overflow availableWidth (catches trailing-space budget bug).
                    if line.isTruncated {
                        let msg = "truncated overflow \(line.width) > \(width): \(ctx)"
                        #expect(line.width <= width + 0.75, "\(msg)")
                    }
                    // Alignment x-origin invariant against current line's bidiIsRTL.
                    if wraps, !line.isJustified, line.width <= width {
                        let expectedX: CGFloat =
                            switch alignment {
                            case .leading: 0
                            case .trailing: max(0, width - line.width)
                            case .center: max(0, (width - line.width) / 2)
                            case .natural, .justified: line.bidiIsRTL ? max(0, width - line.width) : 0
                            }
                        let msg = "x=\(line.x) expected=\(expectedX) rtl=\(line.bidiIsRTL) \(ctx)"
                        #expect(abs(line.x - expectedX) <= 0.1, "\(msg)")
                    }
                }
                if !layout.isTruncated {
                    let msg = "coverage gap \(cursor) != \(styled.length): \(ctx)"
                    #expect(cursor == styled.length, "\(msg)")
                }

                // 2. resized(toWidth:) must match fresh fit(width:) bit-for-bit.
                let altWidth = rng.pick(widths)
                let resized = layout.resized(toWidth: altWidth)
                let freshAlt = prepared.fit(width: altWidth)
                #expect(resized.lines == freshAlt.lines, "resized mismatch \(ctx)")
                #expect(resized.size == freshAlt.size, "resized size mismatch \(ctx)")
            }

            // 3. Incremental PreparedText(previous:) must match fresh preparation exactly.
            var grown = styled
            grown.append(rng.pick([" appended", "\nsecond", "\r\nمرحبا"]), font: TextTestFonts.body)
            let incremental = PreparedText(grown, options: options, previous: prepared)
            let freshGrown = PreparedText(grown, options: options)
            let w = rng.pick(widths)
            #expect(incremental.fit(width: w).lines == freshGrown.fit(width: w).lines)
        }
    }

    /// Words are measured apart, but a space is kerned with the word after it, and takes its font when the
    /// text's own font lacks the letters on both sides.
    @Test(arguments: ["Arial", "Times New Roman", "Helvetica", "PingFang SC"])
    func mixedLinesAreAsWideAsCoreTextSetsThem(family: String) {
        let font = CTFontCreateWithName(family as CFString, 15, nil)
        let long = "é" + String(repeating: "a", count: 2_000)
        for text in ["À café AVTo ÉA P. W À", "é To Ye A é Ä. Ö, T Ü", "日本 AVTo 日本 TA", "“A” T’A V 👩🏽‍💻 A", long + " A", long + "é" + long] {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font]))
            let width = PreparedText(StyledText(text, font: TextFont(font: font))).fit(width: 100_000).lines[0].width
            #expect(abs(CTLineGetTypographicBounds(line, nil, nil, nil) - width) < 0.05, "\(text.prefix(30))")
        }
    }

    /// Core Text kerns text that changes only its color, in all ways lines are measured and drawn.
    @Test(arguments: ["Arial", "Times New Roman", "Helvetica", ""])
    func colorsLeaveKerningAlone(family: String) throws {
        let font = family.isEmpty ? TextTestFonts.body : TextFont(font: CTFontCreateWithName(family as CFString, 15, nil))
        for (separator, isLong, underlines) in [
            (" ", false, false), (" ", true, false), ("\t", false, false), (" é ", false, false), ("é ", false, false),
            (" ", false, true),
        ] {
            let words = ["You", "RT", ":AV", "Are", "V", "ery", "T", "ruly", "AV", "A", "To"]
            var (styled, plain) = (StyledText(), StyledText())
            for i in 0..<(isLong ? 900 : 18) {
                let piece = words[i % words.count] + (i % 3 == 1 ? "" : separator)
                styled.append(piece, font: font, style: TextRunStyle(
                    color: i.isMultiple(of: 2) ? .primary : .secondary, isUnderlined: underlines && i.isMultiple(of: 3)))
                plain.append(piece, font: font)
            }
            for width in [130, 600, 100_000] as [CGFloat] {
                let (ours, expected) = (TextLayoutEngine.layout(styled, width: width), TextLayoutEngine.layout(plain, width: width))
                #expect(ours.lines.map(\.range) == expected.lines.map(\.range), "\(separator) \(width)")
                for line in ours.lines.prefix(3) {
                    let slice = StyledText.attributedSlice(of: styled.text as NSString, range: line.range, runs: styled.runs)
                    let set = CTLineCreateWithAttributedString(slice)
                    let shown = CTLineGetTypographicBounds(set, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(set)
                    #expect(separator == "\t" || abs(shown - line.width) < 0.05, "\(separator) \(width)")
                }
            }
            if underlines { continue }
            #expect(TextLayoutEngine.layout(styled, width: 130).lines == TextLayoutEngine.layout(plain, width: 130).lines)
            // One color for both runs draws what one run does.
            let colors = TextColorMap(primary: TextTestFonts.blackColors.primary, secondary: TextTestFonts.blackColors.primary, tertiary: TextTestFonts.blackColors.primary)
            let drawn = try [styled, plain].map {
                try TextTestRender.drawTopDown(
                    TextLayoutEngine.layout($0, width: 600), origin: .zero, width: 1_200, height: 60, scale: 2, colors: colors)
            }
            TextTestRender.assertPixelParity(drawn[0], drawn[1])
        }
    }

    private static func expectDrawnLikeCoreText(_ layout: TextLayout, width: Int, height: Int) throws {
        let colors = TextColorMap(
            primary: CGColor(gray: 0, alpha: 1), secondary: CGColor(srgbRed: 0.9, green: 0.7, blue: 0.2, alpha: 1),
            tertiary: CGColor(srgbRed: 0.1, green: 0.3, blue: 0.8, alpha: 1))
        TextTestRender.assertPixelParity(
            try TextTestRender.drawTopDown(layout, origin: .zero, width: width, height: height, scale: 2, colors: colors),
            try TextTestRender.drawByCoreText(layout, origin: .zero, width: width, height: height, scale: 2, colors: colors))
    }

    /// Backgrounds, underlines, and strikethroughs around words of any font, on lines we draw ourselves and on others.
    @Test(arguments: 0..<4)
    func randomDecoratedTextIsDrawnLikeCoreText(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0xDEC0_1000 ^ seed)
        let pieces = ["word ", "AVA", "fi", " ", "  ", "f(x)", "10:45", "T.", "\tcol", "a,b;c ", "\n", "\r\n", "é ", "— "]
        for _ in 0..<(12 * fuzzScale) {
            var styled = StyledText("start ", font: TextTestFonts.body)
            for _ in 0..<rng.int(in: 2..<12) {
                // Seldom more than one odd piece, so that most lines are plain letters.
                let piece = rng.int(in: 0..<3) == 0 ? rng.pick(pieces) : rng.pick(Array(pieces.prefix(8)))
                styled.append(
                    piece, font: rng.pick(Self.oracleFonts),
                    style: TextRunStyle(
                        color: rng.pick([.primary, .primary, .tertiary, .clear]),
                        backgroundColor: rng.int(in: 0..<3) == 0 ? .secondary : nil,
                        backgroundCornerRadius: rng.pick([0, 4]), isUnderlined: rng.int(in: 0..<4) == 0,
                        isStruck: rng.int(in: 0..<5) == 0))
            }
            let layout = TextLayoutEngine.layout(styled, width: rng.pick([60, 140, 400]))
            try Self.expectDrawnLikeCoreText(layout, width: 820, height: (Int(layout.size.height) + 8) * 2)
        }
    }

    /// Core Text doesn't kern where the font, its size, or the tracking changes, in any paragraph and on any
    /// of its lines.
    @Test(arguments: ["Arial", "Times New Roman", ""], [" ", "\t", " é "])
    func kerningStopsWhereTheShapeChanges(family: String, separator: String) throws {
        func font(_ size: CGFloat) -> TextFont {
            family.isEmpty ? .system(size: size) : TextFont(font: CTFontCreateWithName(family as CFString, size, nil))
        }
        let shapes: [(TextFont, TextRunStyle)] = [
            (font(15), TextRunStyle()), (font(19), TextRunStyle()), (font(15), TextRunStyle()),
            (font(15), TextRunStyle(color: .secondary)), (font(15), TextRunStyle(tracking: 2)),
            (font(15), TextRunStyle(color: .secondary, tracking: 2)), (font(15), TextRunStyle(baselineOffset: 3)),
        ]
        // Every run ends in the middle of a pair. A colon between digits is raised, but not beside other text.
        let lines = [
            ["AV", "AV", "A", "V", separator, "AV", "A", "VAV"], ["AVA", "10:45", separator, "RT", ":AV", "A", "VA"],
            [":4A", "VAV", separator, "A", "V4:", "5A"],
        ]
        for count in [2, shapes.count] {
            var styled = StyledText()
            for (i, piece) in (0..<9).flatMap({ lines[$0 % 3] + ["\n"] }).enumerated() {
                let (font, style) = shapes[i % count]
                styled.append(piece, font: font, style: style)
            }
            let starts = [0] + styled.text.utf16.enumerated().filter { $1 == 0x0A }.map { $0.offset + 1 }.dropLast()
            styled.paragraphs = starts.map { StyledParagraph(start: $0) }
            for width in [40, 130, 100_000] as [CGFloat] {
                let layout = TextLayoutEngine.layout(styled, width: width)
                let typesetters = starts.map { start in
                    let end = starts.first { $0 > start } ?? styled.length
                    return CTTypesetterCreateWithAttributedString(
                        StyledText.attributedSlice(of: styled.text as NSString, range: start..<end, runs: styled.runs))
                }
                for line in layout.lines {
                    let paragraph = try #require(starts.lastIndex { $0 <= line.range.lowerBound })
                    let (start, end) = (starts[paragraph], (starts + [styled.length])[paragraph + 1] - 1)
                    // Core Text kerns the last letter with a line break, some of our paths don't.
                    let shown = [line.range, line.range.clamped(to: start..<end)].map { range in
                        let set = CTTypesetterCreateLine(
                            typesetters[paragraph], CFRange(location: range.lowerBound - start, length: range.count))
                        return CTLineGetTypographicBounds(set, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(set)
                    }
                    #expect(shown.contains { abs($0 - line.width) < 0.05 }, "\(count) \(width) \(line.range) \(shown) \(line.width)")
                }
                try Self.expectDrawnLikeCoreText(layout, width: 1_200, height: 300)
            }
        }
    }

    /// Core Text narrows the space of some fonts, also before text in another font, where nothing kerns it.
    @Test func spacesAreAsWideAsCoreTextSetsThem() throws {
        var styled = StyledText("a ", font: TextFont(font: CTFontCreateWithName("EuphemiaUCAS" as CFString, 40, nil)))
        styled.append("b", font: TextTestFonts.body)
        let line = try #require(PreparedText(styled).fit(width: 400).lines.first)
        let text = StyledText.attributedSlice(of: styled.text as NSString, range: line.range, runs: styled.runs)
        #expect(abs(line.width - CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil)) < 0.001)
    }

    /// The system font raises a colon between digits and capitals, and spaces it differently.
    @Test(arguments: [12.0, 17, 28], [false, true])
    func colonsAreRaisedAndSpacedLikeCoreText(size: Double, isBold: Bool) throws {
        let font = TextFont(font: try #require(CTFontCreateUIFontForLanguage(isBold ? .emphasizedSystem : .system, size, nil)))
        let words = ["7:47", "ID:42", "RE:CAP", "T:A", "3:A", "a:b", "A:b", "1:", ":5", "11:11:11", "A:B:C", "a\tA:47:B"]
        let texts = words + [" ", "\t", ""].map { words.joined(separator: $0) } + [words.joined(separator: " ") + " 1:é"]
        for text in texts {
            let styled = StyledText(text, font: font)
            for width in [30, 90, 100_000] as [CGFloat] {
                let layout = TextLayoutEngine.layout(styled, width: width)
                let typesetter = CTTypesetterCreateWithAttributedString(
                    StyledText.attributedSlice(of: text as NSString, range: 0..<styled.length, runs: styled.runs))
                var start = 0
                for line in layout.lines {
                    let count = CTTypesetterSuggestLineBreak(typesetter, start, Double(width))
                    #expect(line.range == start..<(start + count), "\(text) \(width)")
                    let set = CTTypesetterCreateLine(typesetter, CFRange(location: line.range.lowerBound, length: line.range.count))
                    let shown = CTLineGetTypographicBounds(set, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(set)
                    start += count
                    // Core Text shapes a word again where a line cuts it beside a colon. We only measure it.
                    let cutsWord = start < styled.length && !" \t".utf16.contains((text as NSString).character(at: start - 1))
                    #expect(abs(shown - line.width) < (cutsWord ? 0.08 * size : 0.05), "\(text) \(line.range) \(shown) \(line.width)")
                }
                try Self.expectDrawnLikeCoreText(
                    layout, width: Int(min(800, layout.size.width + 4)) * 2, height: Int(layout.size.height) * 2)
            }
        }
    }

    /// Where a line has room for one letter only, the space after it doesn't need a line of its own. A taller
    /// space raises the line, and a taller letter that didn't fit doesn't.
    @Test func lettersWiderThanTheColumnTakeTheirSpaces() {
        let font = TextFont.system(size: 40)
        for text in ["a b c", "1 W 2", "WWW  W"] {
            let styled = StyledText(text, font: font)
            let typesetter = CTTypesetterCreateWithAttributedString(
                StyledText.attributedSlice(of: text as NSString, range: 0..<styled.length, runs: styled.runs))
            for width in [6, 15, 30] as [CGFloat] {
                var ends: [Int] = []
                while (ends.last ?? 0) < styled.length {
                    ends.append((ends.last ?? 0) + CTTypesetterSuggestLineBreak(typesetter, ends.last ?? 0, Double(width)))
                }
                let lines = TextLayoutEngine.layout(styled, width: width).lines
                #expect(lines.map(\.range.upperBound) == ends, "\(text) \(width)")
            }
        }
        for (next, end, isTall) in [("GHI", 4, false), (" GHI", 5, true)] {
            var styled = StyledText("mmmm", font: .system(size: 12))
            styled.append(next, font: font)
            let line = TextLayoutEngine.layout(styled, width: 25).lines[1]
            #expect(line.range == 2..<end && (line.height > 40) == isTall, "\(next) \(line)")
        }
    }

    /// We measure and break a long paragraph a piece at a time, which must not show where the pieces meet. Core Text breaks
    /// Thai and Khmer by a dictionary, and picks fonts and spaces punctuation by what is beside it.
    ///
    /// With Chinese among the languages of the device, it also narrows the punctuation that ends a line. But in a paragraph with
    /// marks such as a byte order mark, it does so only in some parts. So there, a line is also right if Core Text sets it so
    /// in the text beside it.
    @Test(arguments: 0..<UInt64(4))
    func longParagraphsAreSetLikeCoreTextSetsThemWhole(seed: UInt64) {
        var rng = TextTestRNG(seed: 0x10_4600 ^ seed)
        let sentences = [
            "ภาษาไทยเป็นภาษาที่มีระดับเสียงของคำแน่นอน", "ការសរសេរភាសាខ្មែរមិនដកឃ្លាទេ", "日本語の文章は、「単語」の間に空白がない。",
            "ພາສາລາວເປັນພາສາທາງການ", "👨‍👩‍👧👩🏽‍💻🇨🇦", String(repeating: "longword", count: 40),
        ]
        let pieces = [sentences[Int(seed)]] + sentences + HardText.pieces.filter { !$0.contains(where: \.isNewline) }
        for _ in 0..<fuzzScale {
            var text = ""
            while text.utf16.count < 6_000 { text += rng.pick(pieces) }
            let styled = StyledText(text, font: TextTestFonts.body)
            let isRTL = TextLayoutEngine.paragraphIsRTL(text as NSString, startingAt: 0)
            func typesetter(_ range: Range<Int>) -> CTTypesetter {
                CTTypesetterCreateWithAttributedString(
                    StyledText.attributedSlice(
                        of: text as NSString, range: range, runs: styled.runs,
                        baseWritingDirection: isRTL ? .rightToLeft : .leftToRight))
            }
            let whole = typesetter(0..<styled.length)
            let width = CGFloat(rng.int(in: 80..<700))
            for line in TextLayoutEngine.layout(styled, width: width).lines {
                func isSet(by typesetter: CTTypesetter, from start: Int) -> Bool {
                    let count = CTTypesetterSuggestLineBreak(typesetter, start, Double(width))
                    let widths = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count)).visibleWidths(isRTL: isRTL)
                    return line.range.count == count && widths.contains { abs($0 - line.width) < 0.05 }
                }
                let shown = (text as NSString).substring(with: NSRange(line.range)).trimmingCharacters(in: .whitespaces)
                let nearby = line.range.lowerBound..<min(styled.length, line.range.upperBound + 64)
                #expect(
                    isSet(by: whole, from: line.range.lowerBound)
                        || (shown.last.map("、。」".contains) ?? false) && isSet(by: typesetter(nearby), from: 0),
                    "\(width) \(line) of \(text.debugDescription)")
            }
        }
    }

    /// However little of it shows, or however much.
    @Test func linesAreCutLikeCoreTextCutsThemWhole() throws {
        let font = TextTestFonts.body
        for unit in ["i", "word ", "日本", "a" + String(repeating: "\u{301}", count: 60), "ab" + String(repeating: "\u{200B}", count: 20)] {
            let text = String(repeating: unit, count: 6_000 / unit.utf16.count) + "x"
            let attributes: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font.font]
            let whole = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
            for wraps in [true, false] {
                let prepared = PreparedText(StyledText(text + "\nmore", font: font), options: .init(wraps: wraps, maximumNumberOfLines: 1))
                for width in [40, 300, 3_000] as [CGFloat] {
                    let cut = CTLineCreateTruncatedLine(whole, Double(width), .end, token) ?? whole
                    let isCut = CTLineGetTypographicBounds(whole, nil, nil, nil) > Double(width)
                    let expected = CTLineGetTypographicBounds(isCut ? cut : whole, nil, nil, nil) + (isCut ? 0 : CTLineGetTypographicBounds(token, nil, nil, nil))
                    #expect(abs(prepared.fit(width: width).lines[0].width - expected) < 0.05, "\(unit) \(wraps) \(width)")
                }
                let line = prepared.fit(width: TextLayoutEngine.unboundedWidth).lines[0]
                #expect(line.range.count == text.utf16.count, "\(unit) \(wraps)")
            }
        }
    }

    /// Measured words are remembered for their font, which a word in two fonts has not.
    @Test func aWordInTwoFontsIsNotRemembered() {
        let (small, large) = (TextFont.system(size: 13), TextFont.system(size: 31))
        var styled = StyledText("First\n", font: small)
        styled.append("ñandú", font: small)
        styled.append("ñandú", font: large)
        styled.paragraphs = [StyledParagraph(start: 0), StyledParagraph(start: 6)]
        let mixed = PreparedText(styled).fit(width: 1_000).lines[1].width
        let plain = PreparedText(StyledText("ñandúñandú", font: small)).fit(width: 1_000).lines[0].width
        #expect(mixed > plain * 1.5)
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: "ñandúñandú", attributes: [.init(kCTFontAttributeName as String): small.font]))
        #expect(abs(CTLineGetTypographicBounds(line, nil, nil, nil) - plain) < 0.05)
    }

    /// The parts of a long text are laid out at once, which must not show, even if the text repeats itself, so that the lines
    /// of its parts never meet, or if a word is longer than a part.
    @Test(arguments: 0..<UInt64(4))
    func partsLaidOutAtOnceMakeTheSameLines(seed: UInt64) {
        var rng = TextTestRNG(seed: seed)
        let words = [
            "the ", "model-backed ", "AVATAR ", "12:45 ", "a\u{A0}b ", "“curly”—dash ", "日本語。", "👩🏽‍💻 ", "ภาษาไทย ", "مرحبا ", "שלום 12 ", "\n",
            "\r\n", "\u{2028}", "aB3x9Q_kaB3x9Q_kaB3x9Q_kaB3x9Q_kaB3x9Q_k",
        ]
        for _ in 0..<(40 * fuzzScale) {
            var text = StyledText()
            let (own, repeats) = ((0..<rng.int(in: 1..<8)).map { _ in rng.pick(words) }, rng.int(in: 0..<3) == 0)
            let fonts = [rng.pick([TextTestFonts.body, .system(size: 28)]), TextTestFonts.code]
            for _ in 0..<rng.int(in: 1..<60) {
                for word in repeats ? own : [rng.pick(own)] {
                    text.append(word, font: fonts[rng.int(in: 0..<10) == 0 ? 1 : 0], style: TextRunStyle(isUnderlined: rng.int(in: 0..<10) == 0))
                }
            }
            let prepared = PreparedText(text, options: TextLayoutOptions(lineSpacing: rng.pick([0, 2.5]), wraps: rng.int(in: 0..<10) > 0))
            let width = CGFloat(rng.int(in: 30..<400))
            var (whole, parts) = (LineBreaker(prepared, width: width), LineBreaker(prepared, width: width))
            whole.addLines(partLength: 1 << 40)
            parts.addLines(partLength: rng.int(in: 10..<300))
            #expect(whole.lines.count == parts.lines.count)
            // Core Text's sums differ in the last digit if it is given more or less of the text.
            let differing = zip(whole.lines, parts.lines).first {
                ($0.range, $0.top, $0.baseline, $0.height, $0.bidiIsRTL) != ($1.range, $1.top, $1.baseline, $1.height, $1.bidiIsRTL)
                    || abs($0.width - $1.width) > 1e-9 || abs($0.x - $1.x) > 1e-9
            }
            #expect(differing == nil, "\(text.text.debugDescription), width \(width)")
        }
    }

    /// Text as models write it, whose letters are mostly added up: Core Text ends each line there too and sets it as large.
    @Test(arguments: 0..<UInt64(4))
    func linesOfAddedUpLettersAreThoseOfCoreText(seed: UInt64) {
        var rng = TextTestRNG(seed: seed)
        let words = [
            "the", "features.", "To", "AVATAR", "Yes,", "offline", "model-backed", "**Auto-approve**", "12:45", "v2:3", "}", "}", "})", "]", "{",
            "[", "\"name\":", "\"!go\",", "(./tools/permissions.md),", "https://example.com/a?b=c", "it’s", "“curly”—dash", "café", "…", "--flag",
            "a/b", "$5", "100%", "=", "// note", "aB3x9Q_kaB3x9Q_kaB3x9Q_kaB3x9Q_k", " ", "XML", "code", "server", "first",
            "T:AV", "TA”—AVATAR", "x → y", "👍", "👩🏽‍💻🚀", "Привет,", "日本語。", "한국어", "กู้", "हिन्दी",
        ]
        let fonts =
            [13, 15, 28].map { TextFont.system(size: $0) }
            + ["Times New Roman", "Arial", "Georgia", "Zapfino", "Menlo"].map { TextFont(font: CTFontCreateWithName($0 as CFString, 15, nil)) }
        for _ in 0..<(10 * fuzzScale) {
            var text = StyledText()
            var font = rng.pick(fonts)
            for _ in 0..<rng.int(in: 1..<60) {
                if rng.int(in: 0..<12) == 0 { font = rng.pick(fonts) }
                text.append(rng.pick(words) + rng.pick([" ", " ", " ", " ", " ", " ", "\n", ""]), font: font)
            }
            let (string, prepared) = (text.text as NSString, PreparedText(text))
            let paragraphs = Self.splitParagraphs(string).map { range in
                (range, CTTypesetterCreateWithAttributedString(StyledText.attributedSlice(of: string, range: range, runs: text.runs)))
            }
            for _ in 0..<4 {
                let width = CGFloat(rng.int(in: 40..<500))
                let lines = prepared.fit(width: width).lines
                var expected: [(range: Range<Int>, line: CTLine)] = []
                for (range, typesetter) in paragraphs {
                    var start = 0
                    while start < range.count {
                        let length = CTTypesetterSuggestLineBreak(typesetter, start, width)
                        let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: length))
                        expected.append((range.lowerBound + start..<range.lowerBound + start + length, line))
                        start += length
                    }
                }
                #expect(lines.map(\.range) == expected.map(\.range), "width \(width), \(text.text.debugDescription)")
                for (line, expected) in zip(lines, expected) where line.range == expected.range {
                    let isAsLarge =
                        abs(line.width - LineBreaker.visibleWidth(of: expected.line)) < 0.02
                        && line.height == LineBreaker.metrics(of: expected.line).lineHeight
                    #expect(isAsLarge, "\(string.substring(with: NSRange(line.range)).debugDescription), width \(width)")
                }
            }
        }
    }

    /// Also if the last word only just fits.
    @Test func aReturnStaysWithItsLineFeed() {
        for text in ["of office fluffy \r\nalpha", "office\r\nalpha", "a  \r\n\r\nb"] {
            let prepared = PreparedText(StyledText(text, font: .system(size: 15)))
            for width in stride(from: 5, to: 150, by: 0.25) {
                let starts = prepared.fit(width: width).lines.map { (text as NSString).character(at: $0.range.lowerBound) }
                #expect(!starts.contains(0x0A), "\(text.debugDescription), width \(width)")
            }
        }
    }

    @Test(arguments: 0..<3)
    func coreTextLineHeightAndBreakParityOracle(seed: UInt64) {
        var rng = TextTestRNG(seed: 0xC07E_5000 ^ seed)
        let widths: [CGFloat] = [95, 190, 380]
        let iterations = 15 * fuzzScale

        for _ in 0..<iterations {
            // Focus on single-paragraph and multi-paragraph non-custom-shaping lines where Core Text
            // CTTypesetter gives an exact ground truth for range, visible width, and line height.
            let styled = Self.randomStyled(
                &rng, includeLineEndings: true, allowCustomShaping: false, allowDecorations: false)
            let wraps = rng.int(in: 0..<3) != 0
            let prepared = PreparedText(styled, options: TextLayoutOptions(wraps: wraps))
            let ns = styled.text as NSString
            let (paragraphs, paraRanges) = (Self.splitParagraphs(ns), Self.splitParagraphs(ns, includeLineSeparator: !wraps))

            for width in widths {
                let layout = prepared.fit(width: width)
                let ctx = "seed=\(seed) w=\(width) wraps=\(wraps) text=\(styled.text.debugDescription)"
                var lineCursor = 0
                for para in paraRanges {
                    let attr = StyledText.attributedSlice(
                        of: ns, range: para, runs: styled.runs, baseWritingDirection: nil)
                    var expected: [(range: Range<Int>, widths: [CGFloat], height: CGFloat)] = []
                    if wraps {
                        let paraIsRTL = TextLayoutEngine.paragraphIsRTL(ns, startingAt: para.lowerBound)
                        let ts = CTTypesetterCreateWithAttributedString(attr)
                        var off = 0
                        while off < para.count {
                            let len = CTTypesetterSuggestLineBreak(ts, off, Double(width))
                            guard len > 0 else { break }
                            let ctLine = CTTypesetterCreateLine(ts, CFRange(location: off, length: len))
                            let m = LineBreaker.metrics(of: ctLine)
                            let h = ceil(CGFloat(m.ascent) + CGFloat(m.descent) + CGFloat(m.leading))
                            let range = (para.lowerBound + off)..<(para.lowerBound + off + len)
                            expected.append((range, ctLine.visibleWidths(isRTL: paraIsRTL), h))
                            off += len
                        }
                    } else {
                        let lineIsRTL =
                            lineCursor < layout.lines.count && layout.lines[lineCursor].bidiIsRTL
                        let baseDir: CTWritingDirection? =
                            lineCursor < layout.lines.count
                            ? (lineIsRTL ? .rightToLeft : .leftToRight)
                            : nil
                        // The fonts of a line can depend on the line before a line separator.
                        let whole = paragraphs.first { $0.contains(para.lowerBound) } ?? para
                        let noWrapAttr = StyledText.attributedSlice(
                            of: ns, range: whole, runs: styled.runs, baseWritingDirection: baseDir)
                        let ctLine = CTTypesetterCreateLine(
                            CTTypesetterCreateWithAttributedString(noWrapAttr),
                            CFRange(location: para.lowerBound - whole.lowerBound, length: para.count))
                        let m = LineBreaker.metrics(of: ctLine)
                        let h = ceil(CGFloat(m.ascent) + CGFloat(m.descent) + CGFloat(m.leading))
                        expected.append((para, ctLine.visibleWidths(isRTL: lineIsRTL), h))
                    }
                    let actual = Array(layout.lines.dropFirst(lineCursor).prefix(expected.count))
                    #expect(actual.map(\.range) == expected.map(\.range), "break mismatch \(ctx)")
                    for (a, e) in zip(actual, expected) where a.range == e.range {
                        let sub = ns.substring(with: NSRange(location: a.range.lowerBound, length: a.range.count))
                        let wMsg = "line \(a.range) \(sub.debugDescription) rtl=\(a.bidiIsRTL) width \(a.width) vs \(e.widths) \(ctx)"
                        let hMsg = "line \(a.range) \(sub.debugDescription) height \(a.height) vs \(e.height) \(ctx)"
                        #expect(e.widths.contains { abs(a.width - max(0, $0)) <= 0.05 }, "\(wMsg)")
                        #expect(abs(a.height - e.height) <= 1.0, "\(hMsg)")
                    }
                    lineCursor += actual.count
                }
            }
        }
    }

    @Test(arguments: 0..<3)
    func decorationsSelectionCaretsLinksAndCodeTabsOracle(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0xDEC0_2000 ^ seed)
        let url = try #require(URL(string: "https://example.com/oracle"))

        // 1. Decorations & hit-testing on decorated multi-script text (Arabic harakat, Hebrew niqqud, BiDi, CRLF, RTL trailing tab).
        let tricky = [
            "بِسْمِ اللَّهِ الرَّحْمَٰنِ الرَّحِيمِ",
            "الْحَمْدُ،لِلَّهِ،رَبِّ،الْعَالَمِينَ",
            "שָׁלוֹם עוֹלָם שָׁלוֹם",
            "مرحبا\t",
            "שלום\t",
            "Hello مرحبا 123\r\nשָׁלוֹם world",
            "Alpha\r\nBeta\rGamma\u{2028}Delta",
        ]
        for sample in tricky {
            var styled = StyledText()
            let linkIdx = styled.link(url)
            styled.append(
                sample, font: TextTestFonts.body,
                style: TextRunStyle(isUnderlined: true, isStruck: true, linkIndex: linkIdx))
            let prepared = PreparedText(styled)
            for width in [CGFloat(120), 260, 420] {
                let layout = prepared.fit(width: width)
                let ns = sample as NSString
                for (i, line) in layout.lines.enumerated() {
                    let decs = layout.decorations(forLineAt: i)
                    let underlines = decs.filter { $0.kind == .underline }
                    #expect(!underlines.isEmpty)
                    let ctLine = layout.shaped(line)
                    let ctEndX =
                        TextLayoutEngine.visualStartX(of: ctLine, lineX: line.x, isRTL: line.bidiIsRTL)
                        + CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
                    for u in underlines {
                        #expect(u.rect.width >= 0 && u.rect.minY.isFinite)
                        #expect(u.rect.maxX <= ctEndX + 0.5)
                        if line.bidiIsRTL, sample.contains("\t") || sample.contains(" ") {
                            #expect(u.rect.maxX <= width + 0.5, "RTL decoration overflowed width in \(sample.debugDescription)")
                        }
                    }
                    // Every caret and hit-test offset must respect grapheme cluster boundaries (including CRLF GB3).
                    for probeX in [line.x - 10, line.x, line.x + line.width / 2, line.x + line.width + 10] {
                        let off = layout.offset(closestTo: CGPoint(x: probeX, y: line.top + line.height / 2))
                        #expect(off >= 0 && off <= ns.length)
                        if off > 0, off < ns.length {
                            #expect(TextLayoutEngine.startsCluster(ns, at: off), "split cluster at \(off) in \(sample.debugDescription)")
                        }
                    }
                    // Link hit inside visible center of each non-whitespace line must resolve.
                    if line.width > 4 {
                        #expect(
                            layout.link(at: CGPoint(x: line.x + line.width / 2, y: line.top + line.height / 2))
                                == url)
                    }
                }
            }
        }

        // 1b. Justified LTR link hit-testing must match rendered underline bounds (not stretched inter-word space).
        var justified = StyledText()
        let jLink = justified.link(url)
        justified.append("Hello ", font: TextTestFonts.body)
        justified.append("world", font: TextTestFonts.body, style: TextRunStyle(isUnderlined: true, linkIndex: jLink))
        justified.append(" alpha beta gamma delta epsilon zeta eta theta iota", font: TextTestFonts.body)
        justified.paragraphs = [StyledParagraph(start: 0, alignment: .justified)]
        let jLayout = PreparedText(justified).fit(width: 240)
        #expect(jLayout.lines.count >= 2)
        let jLine0 = jLayout.lines[0]
        let jUnderlines = jLayout.decorations(forLineAt: 0).filter { $0.kind == .underline }
        #expect(jUnderlines.count == 1)
        let jRect = jUnderlines[0].rect
        let jMidY = jLine0.top + jLine0.height / 2
        #expect(jLayout.link(at: CGPoint(x: jRect.midX, y: jMidY)) == url)
        #expect(jLayout.link(at: CGPoint(x: jRect.minX - 2, y: jMidY)) == nil)
        #expect(jLayout.link(at: CGPoint(x: jRect.maxX + 2, y: jMidY)) == nil)

        // 1c. Truncation with >1 UTF-16 unit per point (dense zero-width spaces) must not drop visible text.
        let zwspPrefix = String(repeating: "\u{200B}", count: 140)
        let zwspLayout = TextLayoutEngine.layout(
            StyledText(zwspPrefix + "Hello world\nLine 2", font: TextTestFonts.body),
            width: 130, options: TextLayoutOptions(maximumNumberOfLines: 1))
        #expect(zwspLayout.isTruncated)
        #expect(zwspLayout.lines.count == 1)
        #expect(zwspLayout.lines[0].width > 50 && zwspLayout.lines[0].width <= 130.75)
        // Also on a line that isn't its paragraph's first.
        let joined = "Hello there wide x" + String(repeating: "\u{2060}", count: 140) + "Hello world and more"
        let second = TextLayoutEngine.layout(
            StyledText("One\n" + joined, font: TextTestFonts.body),
            width: 130, options: TextLayoutOptions(maximumNumberOfLines: 3)
        ).lines
        #expect(second.count == 3 && second[2].range.lowerBound == 21 && second[2].isTruncated)
        #expect(second[2].width > 50 && second[2].width <= 130.75)
        let mixed = zwspPrefix + "שלום"
        let mixedLine = TextLayoutEngine.layout(
            StyledText(mixed + "\nLine 2", font: TextTestFonts.body),
            width: 130, options: TextLayoutOptions(maximumNumberOfLines: 1)
        ).lines[0]
        #expect(mixedLine.range == 0..<mixed.utf16.count && mixedLine.width > 20)
        for text in ["\nLine 2", "\nשלום"] {
            let line = TextLayoutEngine.layout(
                StyledText(text, font: TextTestFonts.body), width: 130,
                options: TextLayoutOptions(maximumNumberOfLines: 1)
            ).lines[0]
            #expect(line.range == 0..<0 && line.isTruncated)
        }

        // 2. Code mode tabInterval <= 0 resolves to single-character advance identically across ASCII & non-ASCII.
        for tabInterval in [CGFloat(-8), 0, TextTestFonts.codeTabInterval] {
            let codeSamples = [
                "\tlet x = 1\t// ascii",
                "\tlet s = \"café\tمرحبا\"\t// non-ascii",
            ]
            for code in codeSamples {
                let prepared = PreparedText(
                    code: code, font: TextTestFonts.code, tabInterval: tabInterval)
                let layout = prepared.fit(width: 600)
                #expect(layout.lines.count == 1)
                let line = layout.lines[0]
                let endCaret = try #require(layout.caretRect(for: code.utf16.count))
                #expect(abs(endCaret.minX - (line.x + line.width)) <= 0.1)
                // Random interior carets are monotonic for pure ASCII code.
                if code.utf8.allSatisfy({ $0 < 0x80 }) {
                    var prevX: CGFloat = -1
                    for off in 0...code.utf16.count {
                        let x = try #require(layout.caretRect(for: off)).minX
                        #expect(x >= prevX - 0.01)
                        prevX = x
                    }
                }
            }
        }

        // 3. Random pixel parity against direct CTLineDraw across scripts, CRLF, alignment, and truncation.
        let pixelCases = 4 * fuzzScale
        for _ in 0..<pixelCases {
            var styled = Self.randomStyled(
                &rng, includeLineEndings: true, allowCustomShaping: false, allowDecorations: false)
            let alignment = rng.pick([TextAlignment.natural, .leading, .center, .trailing])
            styled.paragraphs = [StyledParagraph(start: 0, alignment: alignment)]
            let maxLines = rng.int(in: 0..<3) == 0 ? 2 : 0
            let layout = PreparedText(
                styled, options: TextLayoutOptions(maximumNumberOfLines: maxLines)
            ).fit(width: 240)
            guard !layout.lines.isEmpty, layout.size.width > 0, layout.size.height > 0 else { continue }
            let scale = 2
            let w = Int(ceil(max(240, layout.size.width)) + 16) * scale
            let h = Int(ceil(layout.size.height) + 16) * scale
            let colors = TextTestFonts.blackColors
            let ours = try TextTestRender.drawTopDown(
                layout, origin: CGPoint(x: 8, y: 8), width: w, height: h, scale: scale, colors: colors)
            let ref = try #require(TextTestRender.bitmapContext(width: w, height: h))
            ref.translateBy(x: 0, y: CGFloat(h))
            ref.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            ref.translateBy(x: 8, y: 8)
            for line in layout.lines {
                let ctLine = layout.shaped(line, colors: colors)
                ref.saveGState()
                ref.scaleBy(x: 1, y: -1)
                ref.textMatrix = .identity
                ref.textPosition = CGPoint(x: line.x, y: -line.baseline)
                CTLineDraw(ctLine, ref)
                ref.restoreGState()
            }
            if TextTestRender.pixels(ref).contains(where: { $0 != 0 }) {
                TextTestRender.assertPixelParity(ours, ref)
            }
        }
    }
}
