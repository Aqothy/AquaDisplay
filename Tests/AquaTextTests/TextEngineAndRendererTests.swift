import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaText

struct TextEngineAndRendererTests {
    /// Long lines are shaped in pieces, which must not show: no line has room for the next word, and
    /// none splits a character. (Core Text itself misjudges lines this long when given all of the text.)
    @Test(arguments: [
        ("word ", 40.0), ("word ", 400), ("word ", 60_000), ("字", 400), ("👨‍👩‍👧‍👦", 400), ("e\u{301}", 400),
        ("e" + String(repeating: "\u{301}", count: 60), 400),
    ] as [(String, Double)])
    func longStyledLinesAreFull(unit: String, width: Double) {
        let text = "\t" + String(repeating: unit, count: 13_000 / unit.utf16.count)
        let styled = StyledText(text, font: TextTestFonts.body)
        let lines = PreparedText(styled).fit(width: width).lines
        #expect(lines.last?.range.upperBound == text.utf16.count)
        for line in lines.dropLast() where line.width > 0 {
            #expect((line.range.upperBound - 1).isMultiple(of: unit.utf16.count))
            let longer = CTLineCreateWithAttributedString(
                StyledText.attributedSlice(
                    of: text as NSString, range: line.range.lowerBound..<(line.range.upperBound + unit.utf16.count),
                    runs: styled.runs))
            #expect(line.width <= width && LineFitter.visibleWidth(of: longer) > width, "\(line.range)")
        }
    }

    /// The highlight covers each selected character once and no other. The selections include one of
    /// more than 512 lines, whose middle is a single rectangle.
    @Test(arguments: ["plain words and more ", "mixed שלום עולם text ", "你好世界 wide "])
    func highlightCoversExactlyTheSelectedCharacters(unit: String) throws {
        let text = String(repeating: unit, count: 540)
        let layout = TextLayoutEngine.layout(
            StyledText(text, font: TextTestFonts.body), width: 105, options: TextLayoutOptions())
        #expect(layout.lines.count > 520)
        let units = Array(text.utf16)
        func isRTL(_ offset: Int) -> Bool { (0x590..<0x600).contains(units[offset]) }
        let last = units.count - 5
        let mid = last / 2
        var samples: [(offset: Int, middle: CGPoint)] = []
        for offset in 1..<(units.count - 2)
        where offset < 220 || offset > units.count - 60 || abs(offset - mid) < 30 || offset.isMultiple(of: 37) {
            guard (offset - 1...offset + 1).allSatisfy({ units[$0] != 32 && isRTL($0) == isRTL(offset) }) else {
                continue
            }
            let from = try #require(layout.caretRect(for: offset))
            let to = try #require(layout.caretRect(for: offset + 1))
            guard from.minY == to.minY else { continue }
            samples.append((offset, CGPoint(x: (from.minX + to.minX) / 2, y: from.midY)))
        }
        for range in [3..<last, 3..<9, 40..<200, mid..<last] {
            let rects = layout.selectionRects(for: range)
            // Beside a change of direction a caret has two places, so only characters inside a run count.
            for (offset, middle) in samples {
                #expect(
                    rects.count { $0.contains(middle) } == (range.contains(offset) ? 1 : 0),
                    "\(offset) in \(range)")
            }
        }
    }

    /// Every line starts where the one above ends, plus the spacing its paragraph and options ask for.
    @Test(arguments: [90.0, 200, 2_000])
    func linesStackWithTheirSpacing(width: Double) throws {
        var styled = StyledText()
        for (n, text) in ["one two three four five\n", "naïve 日本語 words here\n", "\n", "last few words"].enumerated() {
            styled.paragraphs.append(StyledParagraph(start: styled.length, spacingBefore: CGFloat(n * 7)))
            styled.append(text, font: n == 1 ? TextTestFonts.body.with(bold: true, italic: false) : TextTestFonts.body)
        }
        let layout = TextLayoutEngine.layout(styled, width: width, options: TextLayoutOptions(lineSpacing: 3))
        #expect(layout.lines.first?.top == 0)
        for (above, line) in zip(layout.lines, layout.lines.dropFirst()) {
            let spacing = line.isParagraphStart ? styled.paragraphs[line.paragraphIndex].spacingBefore : 0
            #expect(abs(line.top - (above.top + above.height + 3 + spacing)) < 0.01)
        }
        let last = try #require(layout.lines.last)
        #expect(abs(layout.size.height - (last.top + last.height)) <= 1)
    }

    @Test func styledTextIsEqualOnlyWhenEverythingIs() {
        let font = TextTestFonts.body
        let text = StyledText("same", font: font)
        #expect(text == StyledText("same", font: font))
        #expect(text != StyledText("some", font: font))
        #expect(text != StyledText("same", font: font.with(bold: true, italic: false)))
        var indented = text
        indented.paragraphs = [StyledParagraph(start: 0, headIndent: 4)]
        #expect(text != indented)
    }

    @Test func inlineBackgroundAndClearTextWorkGenerically() throws {
        let font = TextTestFonts.body
        let pillToken = TextColorToken(rawValue: 42)
        var styled = StyledText()
        styled.append("plain ", font: font)
        styled.append(
            "badge", font: font,
            style: TextRunStyle(
                color: .primary, backgroundColor: .token(pillToken), backgroundCornerRadius: 6))
        let layout = TextLayoutEngine.layout(styled, width: 400)
        let decorations = layout.decorations
        #expect(decorations.count == 1)
        #expect(decorations.first?.kind == .background(cornerRadius: 6))
        #expect(decorations.first?.color == .token(pillToken))
        let (pill, line) = (try #require(decorations.first).rect, try #require(layout.lines.first))
        #expect(pill.minY >= line.top - 1 && pill.maxY <= line.bottom + 1 && pill.height > font.lineHeight - 2)

        // Clear text stays selectable/measurable but draws zero opaque pixels.
        let clearStyled = StyledText("---", font: font, style: TextRunStyle(color: .clear))
        let clearLayout = TextLayoutEngine.layout(clearStyled, width: 200)
        let ctx = try TextTestRender.drawTopDown(
            clearLayout, origin: .zero, width: 100, height: 40, scale: 1,
            colors: TextTestFonts.blackColors)
        #expect(!TextTestRender.pixels(ctx).contains { $0 != 0 })
    }

    @Test func edgeCasesRunSliceReuseColoredWideCodeBiDiCaretAndBridge() throws {
        let font = TextTestFonts.body
        let bold = font.with(bold: true, italic: false)

        // 1. Stale Paragraph.runSlice when an earlier paragraph's run count shrinks.
        var s1 = StyledText()
        s1.paragraphs = [StyledParagraph(start: 0), StyledParagraph(start: 10)]
        s1.append("aaa", font: font)
        s1.append("bbb", font: bold)
        s1.append("ccc\n", font: font)
        s1.append("Supercalifragilisticexpialidocious", font: font)
        let p1 = PreparedText(s1)
        var s2 = StyledText()
        s2.paragraphs = [StyledParagraph(start: 0), StyledParagraph(start: 10)]
        s2.append("aaabbbccc\n", font: font)
        s2.append("Supercalifragilisticexpialidocious", font: font)
        let p2 = PreparedText(s2, previous: p1)
        #expect(p2.fit(width: 20).lines.count > 1)
        #expect(PreparedText(s2, previous: p2).paragraphs.count == 2)

        // 2. Colored wide ASCII code keeps fastASCIIByteRange and survives infinite clip / NaN hit.
        let code = String(repeating: "x", count: 600)
        let codeLayout = PreparedText(
            code: code, font: TextTestFonts.code,
            colorSpans: [TextColorSpan(range: 0..<10, color: .secondary)]
        ).fit(width: .infinity)
        #expect(codeLayout.lines.first?.fastASCIIByteRange != nil)
        #expect(codeLayout.offset(closestTo: CGPoint(x: CGFloat.nan, y: 0)) == 0)
        #expect(codeLayout.offset(closestTo: CGPoint(x: CGFloat.infinity, y: 0)) == code.utf16.count)
        let ctx = try TextTestRender.drawTopDown(
            codeLayout, origin: .zero, width: 100, height: 30, scale: 1,
            colors: TextTestFonts.blackColors)
        TextRenderer.draw(
            codeLayout, at: .zero, clip: .infinite, colors: TextTestFonts.blackColors, in: ctx)

        // 3. Multi-paragraph BiDi aligns each paragraph naturally; truncated RTL end caret sits on left edge.
        var bidiText = StyledText("Hello\nשלום עולם", font: font)
        bidiText.paragraphs = [StyledParagraph(start: 0), StyledParagraph(start: 6)]
        let bidi = TextLayoutEngine.layout(bidiText, width: 300)
        #expect(bidi.lines.count == 2)
        #expect(bidi.lines[0].x == 0)
        #expect(bidi.lines[1].x > 100)
        let rtlTrunc = TextLayoutEngine.layout(
            StyledText("שלום עולם זה משפט ארוך מאוד", font: font), width: 55,
            options: TextLayoutOptions(maximumNumberOfLines: 1))
        let startX = try #require(rtlTrunc.caretRect(for: 0)).minX
        let endX = try #require(rtlTrunc.caretRect(for: rtlTrunc.length)).minX
        #expect(endX < startX)

        // 4. fixedLineHeight ignores lineSpacing as documented.
        let lines = StyledText("A\nB\nC", font: font)
        let h0 = TextLayoutEngine.layout(
            lines, width: 200, options: TextLayoutOptions(lineSpacing: 0, fixedLineHeight: 20)
        ).size.height
        let h10 = TextLayoutEngine.layout(
            lines, width: 200, options: TextLayoutOptions(lineSpacing: 10, fixedLineHeight: 20)
        ).size.height
        #expect(h0 == h10)

        // 5. NSAttributedString bridge keeps surrogate pairs intact and rejects NaN tracking.
        let emoji = "Hello 🚀 world"
        let ns = NSMutableAttributedString(string: emoji)
        ns.addAttribute(
            NSAttributedString.Key(kCTTrackingAttributeName as String),
            value: NSNumber(value: Double.nan), range: NSRange(location: 0, length: 7))
        ns.addAttribute(
            NSAttributedString.Key(kCTTrackingAttributeName as String),
            value: NSNumber(value: 0.5), range: NSRange(location: 7, length: ns.length - 7))
        let bridged = StyledText(attributedString: ns, defaultFont: font)
        #expect(bridged.text == emoji)
        #expect(bridged.runs.allSatisfy { $0.style.tracking.isFinite })

        // 6. Monospace FontWidthTable skips the 64 KB kerning buffer, keeps standard fonts on fast path,
        // detects ligatures when present, and measures the same after more than 128 fonts emptied the cache.
        let monoTable = FontWidthTable.table(for: TextTestFonts.code)
        #expect(!monoTable.hasASCIIKerning)
        #expect(monoTable.asciiKern.isEmpty)
        #expect(!monoTable.hasASCIILigatures)
        #expect(!FontWidthTable.table(for: font).hasASCIILigatures)
        let ligFont = TextFont(font: CTFontCreateWithName("HoeflerText-Regular" as CFString, 15, nil))
        #expect(FontWidthTable.table(for: ligFont).hasASCIILigatures)
        for i in 0..<140 {
            let other = TextFont.monospaced(size: 8 + CGFloat(i) * 0.25)
            #expect(FontWidthTable.table(for: other).asciiWidths[0x41] > 0)
        }
        #expect(FontWidthTable.table(for: TextTestFonts.code).asciiWidths == monoTable.asciiWidths)
    }

    @Test func nonSFFontWidthTableKerningMatchesCoreText() {
        for name in ["Helvetica", "Georgia", "Avenir-Book", "TimesNewRomanPSMT"] {
            let ct = CTFontCreateWithName(name as CFString, 15, nil)
            let table = FontWidthTable.table(for: ct)
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(
                    string: "AV",
                    attributes: [NSAttributedString.Key(kCTFontAttributeName as String): ct]))
            let expected = CTLineGetTypographicBounds(line, nil, nil, nil)
            let actual =
                Double(table.asciiWidths[0x41]) + Double(table.asciiWidths[0x56])
                + (table.hasASCIIKerning ? Double(table.asciiKern[0x41 * 128 + 0x56]) : 0)
            #expect(abs(actual - expected) < 0.01, "Kerning mismatch for \(name)")
        }
    }

    @Test func overwideNonASCIIRunAcrossMultipleWindowsMatchesCoreText() {
        let samples = [
            String(repeating: "a", count: 6_000) + "👍🏽",
            "intro " + String(repeating: "a", count: 4_500) + "👍🏽 trailing words",
            String(repeating: "مرحبا", count: 900) + "\n" + String(repeating: "x", count: 2_500) + "é",
        ]
        for text in samples {
            let st = StyledText(text, font: .system(size: 15))
            let prepared = PreparedText(st)
            let layout = prepared.fit(width: 300)
            #expect(layout.lines.first?.range.lowerBound == 0)
            #expect(layout.lines.last?.range.upperBound == st.length)
            for (prev, next) in zip(layout.lines, layout.lines.dropFirst()) {
                #expect(prev.range.upperBound == next.range.lowerBound)
            }
            let capped = PreparedText(st, options: TextLayoutOptions(maximumNumberOfLines: 3)).fit(
                width: 300)
            #expect(capped.lines.count == 3)
            #expect(capped.isTruncated)
        }
    }

    @Test func streamingNonASCIITrailingParagraphMatchesFreshPreparedText() {
        func paragraphs(of text: String) -> [StyledParagraph] {
            var paras: [StyledParagraph] = [StyledParagraph(start: 0)]
            let ns = text as NSString
            for i in 0..<(ns.length - 1) where ns.character(at: i) == 0x0A {
                paras.append(StyledParagraph(start: i + 1))
            }
            return paras
        }
        let prefix =
            "“Intro” with smart quotes and café —\n"
            + (0..<200).map { "Paragraph \($0) with plain text." }.joined(separator: "\n") + "\n"
        var base = StyledText(prefix + "tail", font: .system(size: 15))
        base.paragraphs = paragraphs(of: base.text)
        let prev = PreparedText(base)
        for suffix in [
            " appended ASCII words",
            " appended café 👍🏽 مرحبا",
            "\nnew ASCII paragraph",
            "\nnew café paragraph 🎉",
        ] {
            var next = StyledText(prefix + "tail" + suffix, font: .system(size: 15))
            next.paragraphs = paragraphs(of: next.text)
            let incremental = PreparedText(next, previous: prev).fit(width: 320)
            let fresh = PreparedText(next).fit(width: 320)
            #expect(incremental.lines.map(\.range) == fresh.lines.map(\.range))
            #expect(incremental.size == fresh.size)
        }
    }

    @Test func tabbedColoredCodeAndWideTabbedSlicesMatchCoreText() throws {
        let font = TextFont.monospaced(size: 13)
        let tabInterval: CGFloat = 32
        let colors = TextTestFonts.blackColors
        func drawRef(_ layout: TextLayout, origin: CGPoint, width: Int, height: Int) throws -> CGContext {
            let ctx = try #require(TextTestRender.bitmapContext(width: width, height: height))
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            ctx.translateBy(x: origin.x, y: origin.y)
            let ns = layout.prepared.text as NSString
            for line in layout.lines {
                let attr = StyledText.attributedSlice(
                    of: ns, range: line.range, runs: layout.prepared.runs, colors: colors)
                let ct = CTLineCreateWithAttributedString(attr)
                ctx.saveGState()
                ctx.scaleBy(x: 1, y: -1)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: line.x, y: -line.baseline)
                CTLineDraw(ct, ctx)
                ctx.restoreGState()
            }
            return ctx
        }

        let shortCode = "\tlet x = 1\n\t\treturn x + 2\t// end"
        let spans = [
            TextColorSpan(range: 1..<4, color: .secondary),
            TextColorSpan(range: 13..<19, color: .tertiary),
        ]
        let shortLayout = PreparedText(
            code: shortCode, font: font, tabInterval: tabInterval, colorSpans: spans
        ).fit(width: 400)
        TextTestRender.assertPixelParity(
            try TextTestRender.drawTopDown(
                shortLayout, origin: .zero, width: 400, height: 60, scale: 1, colors: colors),
            try drawRef(shortLayout, origin: .zero, width: 400, height: 60))

        let wideCode = "\t\t" + String(repeating: "abcd\t", count: 80) + "END"
        let wideLayout = PreparedText(code: wideCode, font: font, tabInterval: tabInterval).fit(
            width: .infinity)
        for x: CGFloat in [0, 200, 1_200, 2_400] {
            let origin = CGPoint(x: -x, y: 0)
            TextTestRender.assertPixelParity(
                try TextTestRender.drawTopDown(
                    wideLayout, origin: origin, width: 320, height: 40, scale: 1, colors: colors),
                try drawRef(wideLayout, origin: origin, width: 320, height: 40))
        }

        // Mixed tab intervals on one line must fall back to Core Text identically.
        var mixed = StyledText()
        mixed.append("prefix ", font: font, tabInterval: 0)
        mixed.append("\tindented", font: font, tabInterval: tabInterval)
        let mixedLayout = PreparedText(mixed).fit(width: 400)
        TextTestRender.assertPixelParity(
            try TextTestRender.drawTopDown(
                mixedLayout, origin: .zero, width: 400, height: 40, scale: 1, colors: colors),
            try drawRef(mixedLayout, origin: .zero, width: 400, height: 40))
    }

    @Test func tabbedCodeHitTestCaretAndBridgedNSStringMatchExpectedGeometry() throws {
        let font = TextFont.monospaced(size: 13)
        let tabInterval: CGFloat = 32
        let raw = "\t\tabc\tdef\t"
        let units = Array(raw.utf16)
        let bridged = NSString(characters: units, length: units.count) as String
        for sample in [raw, bridged] {
            let layout = PreparedText(code: sample, font: font, tabInterval: tabInterval).fit(
                width: .infinity)
            let adv = try #require(layout.prepared.codeFontTable).uniformASCIIAdvance
            // Verify every caret X matches tab-stop arithmetic and round-trips through offset(closestTo:).
            var expectedX: CGFloat = 0
            for (i, byte) in raw.utf8.enumerated() {
                let caret = try #require(layout.caretRect(for: i))
                #expect(abs(caret.minX - expectedX) < 0.01)
                #expect(layout.offset(closestTo: CGPoint(x: expectedX, y: caret.midY)) == i)
                expectedX =
                    byte == 0x09
                    ? FontWidthTable.nextTabX(after: expectedX, tabInterval: tabInterval)
                    : expectedX + adv
            }
            let endCaret = try #require(layout.caretRect(for: raw.utf16.count))
            #expect(abs(endCaret.minX - expectedX) < 0.01)
            #expect(layout.offset(closestTo: CGPoint(x: -50, y: 4)) == 0)
            #expect(layout.offset(closestTo: CGPoint(x: CGFloat.nan, y: 4)) == 0)
            #expect(layout.offset(closestTo: CGPoint(x: CGFloat.infinity, y: 4)) == raw.utf16.count)
            #expect(layout.offset(closestTo: CGPoint(x: -CGFloat.infinity, y: 4)) == 0)
        }
    }

    @Test func setTabIntervalBinarySearchAndMultiParagraphTrailingAppend() {
        let body = TextFont.system(size: 15)
        let bold = body.with(bold: true, italic: false)
        var styled = StyledText()
        // 5 runs: [0..4), [4..8), [8..12), [12..16), [16..20)
        for i in 0..<5 {
            styled.append("r\(i)__", font: i.isMultiple(of: 2) ? body : bold)
        }
        // Partial overlap at start/end must only modify completely contained runs [4..8) and [8..12).
        styled.setTabInterval(24, in: NSRange(location: 2, length: 12))
        #expect(styled.runs.map(\.tabInterval) == [0, 24, 24, 0, 0])
        // Out-of-range and empty ranges must be no-ops.
        styled.setTabInterval(48, in: NSRange(location: 100, length: 10))
        styled.setTabInterval(48, in: NSRange(location: 0, length: 0))
        #expect(styled.runs.map(\.tabInterval) == [0, 24, 24, 0, 0])

        // Multi-paragraph trailing append on >4 KB non-ASCII document matches fresh PreparedText.
        var base = StyledText("“Intro” café\n" + String(repeating: "Line of prose text.\n", count: 260), font: body)
        var paras: [StyledParagraph] = [StyledParagraph(start: 0)]
        let baseNS = base.text as NSString
        for i in 0..<baseNS.length where baseNS.character(at: i) == 0x0A && i + 1 < baseNS.length {
            paras.append(StyledParagraph(start: i + 1))
        }
        base.paragraphs = paras
        let prev = PreparedText(base)

        var grown = base
        var grownParas = paras
        for k in 0..<6 {
            grownParas.append(StyledParagraph(start: grown.length))
            grown.append("Appended \(k) “quote” 👍🏽\n", font: k.isMultiple(of: 2) ? body : bold)
        }
        grown.paragraphs = grownParas
        let incremental = PreparedText(grown, previous: prev).fit(width: 320)
        let fresh = PreparedText(grown).fit(width: 320)
        #expect(incremental.lines.map(\.range) == fresh.lines.map(\.range))
        #expect(incremental.size == fresh.size)
    }

    @Test func multiLineBiDiResizePreservesPerLineDirectionAcrossWidths() {
        for text in [
            "مرحبا بالعالم Hello world 123\nEnglish line with عربي inside\nשלום עולם!\nPlain line",
            "English first\nمرحبا بالعالم\nBack to LTR",
        ] {
            let prepared = PreparedText(StyledText(text, font: TextTestFonts.body))
            for width: CGFloat in [120, 220, 400, 800] {
                let layout = prepared.fit(width: width)
                let ns = text as NSString
                var expectedRTL = TextLayoutEngine.paragraphIsRTL(ns, startingAt: 0)
                for line in layout.lines {
                    #expect(line.bidiIsRTL == expectedRTL, "width \(width) range \(line.range)")
                    let expectedX = expectedRTL ? max(0, width - line.width) : 0
                    #expect(abs(line.x - expectedX) < 0.01, "width \(width) range \(line.range)")
                    if line.endsWithNewline, line.range.upperBound < ns.length,
                        TextLayoutEngine.isBiDiParagraphSeparator(
                            ns.character(at: line.range.upperBound - 1))
                    {
                        expectedRTL = TextLayoutEngine.paragraphIsRTL(
                            ns, startingAt: line.range.upperBound)
                    }
                }
            }
        }
    }

    @Test func defaultTabIntervalCodeMatchesCoreTextGeometryAndRendering() throws {
        let font = TextFont.monospaced(size: 13)
        let code = "\thello\n\t日本語\n\t\tlet x = 1"
        let layout = PreparedText(code: code, font: font).fit(width: .infinity)
        let adv = try #require(layout.prepared.codeFontTable).uniformASCIIAdvance
        let asciiLine = layout.lines[0]
        let nonASCIILine = layout.lines[1]
        let ctLine0 = TextLayoutEngine.shapedCTLine(
            for: layout.prepared, line: asciiLine, layoutWidth: .infinity, colors: nil,
            includeStyleIndex: false)
        #expect(abs(asciiLine.width - CGFloat(LineFitter.visibleWidth(of: ctLine0))) < 0.05)
        let caret1 = try #require(layout.caretRect(for: 1))
        #expect(abs(caret1.minX - adv) < 0.05)
        #expect(layout.offset(closestTo: CGPoint(x: adv, y: caret1.midY)) == 1)
        // Non-ASCII line's leading tab must align with the ASCII line's leading tab.
        let nonASCIICaret1 = try #require(layout.caretRect(for: nonASCIILine.range.lowerBound + 1))
        #expect(abs(nonASCIICaret1.minX - caret1.minX) < 0.05)

        let scale = 2
        let width = Int(ceil(layout.size.width) + 16) * scale
        let height = Int(ceil(layout.size.height) + 16) * scale
        let colors = TextTestFonts.blackColors
        let ours = try TextTestRender.drawTopDown(
            layout, origin: CGPoint(x: 8, y: 8), width: width, height: height, scale: scale,
            colors: colors)
        let ref = try #require(TextTestRender.bitmapContext(width: width, height: height))
        ref.translateBy(x: 0, y: CGFloat(height))
        ref.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        ref.translateBy(x: 8, y: 8)
        for line in layout.lines {
            let ct = TextLayoutEngine.shapedCTLine(
                for: layout.prepared, line: line, layoutWidth: .infinity, colors: colors,
                includeStyleIndex: false)
            ref.saveGState()
            ref.scaleBy(x: 1, y: -1)
            ref.textMatrix = .identity
            ref.textPosition = CGPoint(x: line.x, y: -line.baseline)
            CTLineDraw(ct, ref)
            ref.restoreGState()
        }
        TextTestRender.assertPixelParity(ours, ref)
    }

    @Test func crlfProseUsesArithmeticPathAndDrawsLikeCoreText() throws {
        let crlf = "First line with AVToWaVe kerning.\r\nSecond wrapping line that is long enough to wrap across multiple lines cleanly.\r\n\r\nStandalone CR\rEnd."
        let prepared = PreparedText(StyledText(crlf, font: TextTestFonts.body))
        #expect(prepared.paragraphs.count == 1)
        #expect(!prepared.paragraphs[0].segments.isEmpty)

        // Multi-run where \r and \n straddle a run boundary.
        var splitRuns = StyledText()
        splitRuns.append("Alpha\r", font: TextTestFonts.body)
        splitRuns.append("\nBeta", font: TextTestFonts.body.with(bold: true, italic: false))
        let splitPrepared = PreparedText(splitRuns)
        let splitLayout = splitPrepared.fit(width: 400)
        #expect(splitLayout.lines.count == 2)
        #expect(splitLayout.lines[0].range == 0..<7)
        #expect(splitLayout.lines[0].endsWithNewline)
        #expect(splitLayout.lines[1].range == 7..<11)

        // Sparse non-ASCII CRLF stays on the arithmetic segment path too.
        let mixedCRLF = "Hello café world with enough plain ASCII prose to stay sparse.\r\nSecond résumé line.\r\n"
        let mixedPrepared = PreparedText(StyledText(mixedCRLF, font: TextTestFonts.body))
        #expect(!mixedPrepared.paragraphs[0].segments.isEmpty)

        // Pixel parity against CTLineDraw for CRLF prose.
        let layout = prepared.fit(width: 260)
        let scale = 2
        let width = Int(ceil(layout.size.width) + 16) * scale
        let height = Int(ceil(layout.size.height) + 16) * scale
        let colors = TextTestFonts.blackColors
        let ours = try TextTestRender.drawTopDown(
            layout, origin: CGPoint(x: 8, y: 8), width: width, height: height, scale: scale,
            colors: colors)
        let ref = try #require(TextTestRender.bitmapContext(width: width, height: height))
        ref.translateBy(x: 0, y: CGFloat(height))
        ref.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        ref.translateBy(x: 8, y: 8)
        for line in layout.lines {
            let ctLine = TextLayoutEngine.shapedCTLine(
                for: layout.prepared, line: line, layoutWidth: layout.availableWidth,
                colors: colors, includeStyleIndex: false)
            ref.saveGState()
            ref.scaleBy(x: 1, y: -1)
            ref.textMatrix = .identity
            ref.textPosition = CGPoint(x: line.x, y: -line.baseline)
            CTLineDraw(ctLine, ref)
            ref.restoreGState()
        }
        TextTestRender.assertPixelParity(ours, ref)
    }

    @Test func longWordTakesLittleMemory() {
        let word = String(repeating: "aGVsbG8+", count: 10_000)
        let prepared = PreparedText(StyledText(word, font: TextTestFonts.body))
        #expect(prepared.fit(width: 200).lines.count > 1_000)
        #expect(prepared.retainedBytes < 2 * word.utf8.count)
    }

    /// Beyond their text, a few long lines of code take as little as a few short ones.
    @Test(arguments: [1, 7, 200]) func longCodeLinesTakeLittleMemory(lines: Int) {
        let code = Array(repeating: String(repeating: "x", count: 100_000 / lines), count: lines)
            .joined(separator: "\n")
        let prepared = PreparedText(code: code, font: TextTestFonts.body)
        #expect(prepared.codeLines?.count == lines)
        #expect(prepared.retainedBytes - code.utf8.count < 500 + 100 * lines)
    }

    /// Spaces and invisible characters after a word stay on its line, however little room that has. On their own
    /// they would show as a blank one.
    @Test(arguments: ["alpha beta", "é superlongunbrokenidentifier0123456789", "superlongunbrokenidentifiér"], [" ", " \u{FEFF}", "   \u{2028}", " \u{A0}", "\u{A0} \u{A0} "])
    func whatFollowsAWordAddsNoBlankLine(word: String, end: String) {
        let prepared = PreparedText(StyledText(word + end, font: TextTestFonts.body))
        for width in stride(from: CGFloat(20), to: 200, by: 0.25) {
            #expect(prepared.fit(width: width).lines.allSatisfy { $0.width > 0 && $0.width <= width }, "width \(width)")
        }
    }

    @Test func crlfGraphemeClustersAndOverwideASCIITrailingSpaces() {
        let crlf = "a\r\nb" as NSString
        #expect(!TextLayoutEngine.startsCluster(crlf, at: 2))
        #expect(TextLayoutEngine.clusterRange(in: crlf, at: 1) == NSRange(location: 1, length: 2))
        #expect(TextLayoutEngine.clusterRange(in: crlf, at: 2) == NSRange(location: 1, length: 2))

        // Overwide ASCII break right after a non-primary trailing-space segment excludes spaces from line.width.
        let spaced = StyledText("(          word", font: TextTestFonts.body)
        let openW = TextLayoutEngine.layout(StyledText("(", font: TextTestFonts.body), width: 400).lines[0].width
        let prefixW = TextLayoutEngine.layout(StyledText("(          w", font: TextTestFonts.body), width: 400).lines[0].width
        let wrapped = TextLayoutEngine.layout(spaced, width: prefixW - 2)
        #expect(wrapped.lines.count == 2)
        #expect(abs(wrapped.lines[0].width - openW) < 0.05)

        // Multi-line BiDi CRLF and U+2028 match standalone per-line shaping without cross-line bleed.
        let multi = "مرحبا\r\nعالم\r\nHello 123\u{2028}مرحبا"
        let multiLayout = TextLayoutEngine.layout(StyledText(multi, font: TextTestFonts.body), width: 400)
        #expect(multiLayout.lines.count == 4)
        #expect(multiLayout.offset(closestTo: CGPoint(x: 0, y: multiLayout.lines[0].top + 4)) == 5)
    }

    @Test func wrappedRTLSelectionRectsAndLinksExcludeTrailingWhitespaceShift() throws {
        var styled = StyledText()
        let url = try #require(URL(string: "https://example.com/rtl"))
        let linkIdx = styled.link(url)
        styled.append("שלום", font: TextTestFonts.body, style: TextRunStyle(linkIndex: linkIdx))
        styled.append(" עולם", font: TextTestFonts.body)

        let wordW = TextLayoutEngine.layout(StyledText("שלום", font: TextTestFonts.body), width: 400).lines[0].width
        let layoutWidth = ceil(wordW) + 12
        let layout = TextLayoutEngine.layout(styled, width: layoutWidth)
        #expect(layout.lines.count == 2)
        let line0 = layout.lines[0]

        // Selecting "שלום" (excluding the trailing space) must align exactly with [line0.x, line0.x + line0.width].
        let rects = layout.selectionRects(for: 0..<4)
        #expect(rects.count == 1)
        #expect(abs(rects[0].minX - line0.x) < 0.1)
        #expect(abs(rects[0].maxX - (line0.x + line0.width)) < 0.1)

        // Link hitbox must cover the left edge of "שלום" and reject points past the right edge.
        let midY = line0.top + line0.height / 2
        #expect(layout.link(at: CGPoint(x: line0.x + 1, y: midY)) == url)
        #expect(layout.link(at: CGPoint(x: line0.x + line0.width + 1, y: midY)) == nil)

        // Trailing ignorable before space still lets the space overhang line 0 as Core Text does.
        let withLRM = StyledText("Hi Hello\u{200E} world", font: TextTestFonts.body)
        let fitW = TextLayoutEngine.layout(StyledText("Hi Hello", font: TextTestFonts.body), width: 400).lines[0].width
        let lrmLayout = TextLayoutEngine.layout(withLRM, width: fitW + 0.5)
        #expect(lrmLayout.lines.count == 2)
        #expect(lrmLayout.lines[0].range == 0..<10)
    }

    @Test func gposCombiningMarksDoNotInflateMetricsOrMisalignDecorations() {
        let arabic = "بِسْمِ اللَّهِ الرَّحْمَٰنِ الرَّحِيمِ"
        let wrapped = TextLayoutEngine.layout(StyledText(arabic, font: TextTestFonts.body), width: 400)
        let noWrap = TextLayoutEngine.layout(
            StyledText(arabic, font: TextTestFonts.body), width: 400,
            options: TextLayoutOptions(wraps: false))
        #expect(wrapped.lines.count == 1)
        #expect(noWrap.lines.count == 1)
        #expect(abs(wrapped.lines[0].height - noWrap.lines[0].height) < 0.01)

        // Real baselineOffset still expands line height on the Core Text path.
        var shifted = StyledText()
        shifted.append("x", font: TextTestFonts.body)
        shifted.append("2", font: TextTestFonts.body, style: TextRunStyle(baselineOffset: 8))
        let shiftedLayout = TextLayoutEngine.layout(
            shifted, width: 400, options: TextLayoutOptions(wraps: false))
        let plainLayout = TextLayoutEngine.layout(
            StyledText("x2", font: TextTestFonts.body), width: 400,
            options: TextLayoutOptions(wraps: false))
        #expect(shiftedLayout.lines[0].height > plainLayout.lines[0].height + 4)

        // Inline underlines on vocalized Arabic and Hebrew stay contiguous, in bounds, and level within a word.
        let singleWordArabic = "بِسْمِاللَّهِالرَّحْمَٰنِالرَّحِيمِ"
        let singleWordLayout = TextLayoutEngine.layout(
            StyledText(singleWordArabic, font: TextTestFonts.body, style: TextRunStyle(isUnderlined: true)),
            width: 400)
        let singleWordUnderlines = singleWordLayout.decorations(forLineAt: 0).filter { $0.kind == .underline }
        #expect(singleWordUnderlines.count > 1)
        for dec in singleWordUnderlines {
            #expect(abs(dec.rect.minY - singleWordUnderlines[0].rect.minY) < 0.01)
        }
        for sample in [arabic, "שָׁלוֹם עוֹלָם"] {
            let layout = TextLayoutEngine.layout(
                StyledText(sample, font: TextTestFonts.body, style: TextRunStyle(isUnderlined: true)),
                width: 400)
            let line = layout.lines[0]
            let underlines = layout.decorations(forLineAt: 0).filter { $0.kind == .underline }
            #expect(!underlines.isEmpty)
            for dec in underlines {
                #expect(dec.rect.minX >= line.x - 0.1)
                #expect(dec.rect.maxX <= line.x + line.width + 0.1)
            }
            for i in 1..<underlines.count {
                #expect(abs(underlines[i].rect.minX - underlines[i - 1].rect.maxX) < 0.1)
            }
        }
    }
}
