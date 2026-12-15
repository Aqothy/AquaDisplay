import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaText

@MainActor
struct TextEngineAndRendererTests {

    @Test(arguments: [
        "Plain ASCII prose with AVToWaVe kerning and numbers 0123456789.",
        "Plain ASCII prose with AVToWaVe kerning, 12:34, and numbers 0123456789.",
        "Plain prose, café, and «quotes» — 123",
        "Emoji 👩🏽‍💻 🎉 and flags 🇨🇦 in a line",
    ])
    func glyphRunsDrawLikeCoreText(text: String) throws {
        let font = TextTestFonts.body
        var styled = StyledText()
        styled.paragraphs = [StyledParagraph(start: 0)]
        styled.append(text, font: font, style: TextRunStyle())
        let layout = TextLayoutEngine.layout(styled, width: 2_000, options: TextLayoutOptions())
        let line = try #require(layout.lines.first)
        let scale = 2
        let (width, height) = (
            Int(ceil(layout.size.width) + 8) * scale, Int(ceil(line.height) + 8) * scale
        )
        let colors = TextTestFonts.blackColors

        let ours = try TextTestRender.drawTopDown(
            layout, origin: CGPoint(x: 4, y: 4), width: width, height: height, scale: scale,
            colors: colors)

        let reference = try #require(TextTestRender.bitmapContext(width: width, height: height))
        reference.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        reference.setFillColor(colors.primary)
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font.font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ])
        let ctLine = CTLineCreateWithAttributedString(attributed)
        reference.textPosition = CGPoint(x: 4, y: CGFloat(height / scale) - 4 - line.baseline)
        CTLineDraw(ctLine, reference)
        TextTestRender.assertPixelParity(ours, reference)
    }

    @Test(arguments: [
        "func greet(_ name: String) -> String { return \"Hello, \\(name)!\" }",
        "\tlet x = 1\t// tabbed code line",
    ])
    func slicedASCIICodeDrawsLikeCoreText(code: String) throws {
        let codeFont = TextTestFonts.code
        let tabInterval = TextTestFonts.codeTabInterval
        let prepared = PreparedText(
            code: code, font: codeFont, lineHeight: codeFont.lineHeight + 4,
            tabInterval: tabInterval)
        let layout = prepared.fit(width: 200)
        let line = try #require(layout.lines.first)
        #expect(line.fastASCIIByteRange != nil)
        let scale = 2
        let (width, height) = (
            Int(ceil(layout.size.width) + 16) * scale, Int(ceil(line.height) + 8) * scale
        )
        let colors = TextTestFonts.blackColors

        let ours = try TextTestRender.drawTopDown(
            layout, origin: CGPoint(x: 4, y: 4), width: width, height: height, scale: scale,
            colors: colors)

        let reference = try #require(TextTestRender.bitmapContext(width: width, height: height))
        reference.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        reference.setFillColor(colors.primary)
        let tab = CTTextTabCreate(.left, Double(tabInterval), nil)
        let stops = [tab] as CFArray
        var defaultTab = tabInterval
        var settings = [
            CTParagraphStyleSetting(
                spec: .tabStops, valueSize: MemoryLayout<CFArray>.size,
                value: withUnsafePointer(to: stops) { $0 }),
            CTParagraphStyleSetting(
                spec: .defaultTabInterval, valueSize: MemoryLayout<CGFloat>.size,
                value: withUnsafePointer(to: &defaultTab) { $0 }),
        ]
        let paraStyle = CTParagraphStyleCreate(&settings, settings.count)
        let attributed = NSAttributedString(
            string: code,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): codeFont.font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paraStyle,
            ])
        let ctLine = CTLineCreateWithAttributedString(attributed)
        reference.textPosition = CGPoint(x: 4, y: CGFloat(height / scale) - 4 - line.baseline)
        CTLineDraw(ctLine, reference)
        TextTestRender.assertPixelParity(ours, reference)
    }

    @Test func rtlParagraphAlignsRightAndLinksHitTestExactly() throws {
        let font = TextTestFonts.body
        let url = try #require(URL(string: "https://example.com/docs"))
        var styled = StyledText()
        let linkIndex = styled.link(url)
        styled.append("مرحبا بالعالم ", font: font, style: TextRunStyle())
        styled.append(
            "Docs", font: font,
            style: TextRunStyle(isUnderlined: true, linkIndex: linkIndex))
        let layout = TextLayoutEngine.layout(
            styled, width: 400, options: TextLayoutOptions(lineSpacing: 2))
        let line = try #require(layout.lines.first)
        #expect(line.bidiIsRTL)
        #expect(line.x > 200)

        let linkRange = (styled.text as NSString).range(of: "Docs")
        let rects = layout.selectionRects(
            for: linkRange.location..<(linkRange.location + linkRange.length))
        let rect = try #require(rects.first)
        #expect(layout.link(at: CGPoint(x: rect.midX, y: rect.midY)) == url)
        #expect(layout.link(at: CGPoint(x: 2, y: rect.midY)) == nil)
    }

    @Test func incrementalPreparedTextMatchesFreshBuildAndDiff() {
        let font = TextTestFonts.body
        let base = String(repeating: "streaming paragraph words with punctuation, ", count: 120)
        let s1 = StyledText(base, font: font)
        let opts = TextLayoutOptions(lineSpacing: 2)
        let p1 = PreparedText(s1, options: opts)
        let l1 = p1.fit(width: 480)

        let s2 = StyledText(base + "and one more appended sentence.", font: font)
        let p2Incremental = PreparedText(s2, options: opts, previous: p1)
        let p2Fresh = PreparedText(s2, options: opts)
        let l2Inc = p2Incremental.fit(width: 480)
        let l2Fresh = p2Fresh.fit(width: 480)

        #expect(l2Inc.lines == l2Fresh.lines)
        #expect(l2Inc.size == l2Fresh.size)
        let unchanged = TextDiff.unchangedHeight(l1, l2Inc)
        #expect(unchanged > l1.size.height - 60)
        #expect(TextDiff.unchangedHeight(l2Inc, l2Inc) == .infinity)
    }

    @Test func arithmeticResizeReusesPreparedText() {
        let styled = StyledText(
            String(repeating: "Swift 6.2 off-main layout engine ", count: 60),
            font: TextTestFonts.body)
        let wide = TextLayoutEngine.layout(
            styled, width: 640, options: TextLayoutOptions(lineSpacing: 2))
        let narrow = wide.resized(toWidth: 280)
        #expect(narrow.prepared === wide.prepared)
        #expect(narrow.lines.count > wide.lines.count)
        #expect(narrow.size.height > wide.size.height)
    }

    @Test func clippedRunsReuseUnchangedPrefixParagraphs() {
        let font = TextTestFonts.body
        let opts = TextLayoutOptions(lineSpacing: 2)
        func build(_ texts: [String]) -> StyledText {
            var st = StyledText()
            for (idx, t) in texts.enumerated() {
                st.paragraphs.append(
                    StyledParagraph(start: st.length, spacingBefore: idx == 0 ? 0 : 6))
                st.append(idx + 1 < texts.count ? t + "\n" : t, font: font)
            }
            return st
        }
        let paras = (0..<12).map { "Paragraph \($0) - café note with merged run." }
        let p1 = PreparedText(build(paras), options: opts)
        var grown = paras
        grown[grown.count - 1] += " appended tail!"
        let p2 = PreparedText(build(grown), options: opts, previous: p1)
        let p2Fresh = PreparedText(build(grown), options: opts)

        #expect(p2.paragraphs.count == p1.paragraphs.count)
        for i in 0..<(paras.count - 1) {
            #expect(p2.paragraphs[i].segments == p1.paragraphs[i].segments)
        }
        #expect(p2.fit(width: 320).lines == p2Fresh.fit(width: 320).lines)
    }

    @Test func mixedNonASCIIMatchesCoreTextLineBreaks() {
        let font = TextTestFonts.body
        let opts = TextLayoutOptions(lineSpacing: 2)
        let samples = [
            "\u{FEFF}Performance analysis across documents with AVToWaVe kerning and clean wrapping.",
            "“The quick brown fox”—said the engineer—can’t beat 12:34 café naïve résumé über Straße! "
                + String(
                    repeating: "Pure ASCII words between sparse — Unicode tokens like 🧪 and café. ",
                    count: 6),
            "English prose mixing 한국어 and 日本語 words with ASCII spacing and emoji 👩🏽‍💻 flags 🇨🇦 in one paragraph.",
        ]
        for sample in samples {
            let st = StyledText(sample, font: font)
            let prepared = PreparedText(st, options: opts)
            let ns = st.text as NSString
            let attr = StyledText.attributedSlice(of: ns, range: 0..<st.length, runs: st.runs)
            let ts = CTTypesetterCreateWithAttributedString(attr)
            for width: CGFloat in [220, 358, 600] {
                let layout = prepared.fit(width: width)
                var ctRanges: [Range<Int>] = []
                var start = 0
                while start < st.length {
                    let count = max(1, CTTypesetterSuggestLineBreak(ts, start, Double(width)))
                    ctRanges.append(start..<(start + count))
                    start += count
                }
                #expect(layout.lines.map(\.range) == ctRanges)
            }
        }
    }

    @Test func spacesOverflowingAfterAnOverwideWordKeepTheirHardBreak() throws {
        let word = String(repeating: "x", count: 40) + String(repeating: " ", count: 60)
        let styled = StyledText(word + "\nnext", font: TextTestFonts.body)
        let layout = TextLayoutEngine.layout(styled, width: 100, options: TextLayoutOptions())
        let line = try #require(layout.lines.first { $0.range.contains(word.count) })
        #expect(line.range.upperBound == word.count + 1)
        #expect(line.endsWithNewline)
        let rect = try #require(layout.selectionRects(for: line.range).first)
        #expect(rect.width > line.width)
    }

    @Test func longNonWrappingLineKeepsItsFullWidth() throws {
        let font = TextTestFonts.body
        let long = String(repeating: "word ", count: 1_999) + "word"
        let styled = StyledText(long + "\nnext", font: font)
        let layout = TextLayoutEngine.layout(
            styled, width: 300, options: TextLayoutOptions(lineSpacing: 0, wraps: false))
        #expect(
            layout.lines.map(\.range) == [0..<(long.count + 1), (long.count + 1)..<styled.length])
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(
                string: long,
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font.font]))
        let expected = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        #expect(abs(layout.size.width - expected) <= 1)
        #expect(abs(try #require(layout.lines.first).width - expected) <= 1)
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
        // detects ligatures when present, and keeps the cache bounded past 128 fonts.
        let monoTable = FontWidthTable.table(for: TextTestFonts.code)
        #expect(!monoTable.hasASCIIKerning)
        #expect(monoTable.asciiKern.isEmpty)
        #expect(!monoTable.hasASCIILigatures)
        #expect(!FontWidthTable.table(for: font).hasASCIILigatures)
        let ligFont = TextFont(font: CTFontCreateWithName("HoeflerText-Regular" as CFString, 15, nil))
        #expect(FontWidthTable.table(for: ligFont).hasASCIILigatures)
        for i in 0..<140 {
            let f = TextFont.system(size: 8 + CGFloat(i) * 0.25)
            #expect(FontWidthTable.table(for: f).asciiWidths[0x41] > 0)
        }
    }

    /// Fonts with default ASCII ligatures (fi, fl, Zapfino's contextual forms) are measured as
    /// Core Text draws them, not glyph by glyph from the width table.
    @Test func asciiLigatureFontsMeasureAsCoreTextDraws() {
        let text = String(
            repeating: "Office affluent waffles fit five fluffy fjords; the effect is difficult to fix. ",
            count: 4)
        for name in ["Zapfino", "Didot", "Futura-Medium"] {
            let font = TextFont(font: CTFontCreateWithName(name as CFString, 15, nil))
            #expect(FontWidthTable.table(for: font).hasASCIILigatures, "\(name) has no ASCII ligatures")
            let st = StyledText(text, font: font)
            let prepared = PreparedText(st)
            let attr = StyledText.attributedSlice(
                of: st.text as NSString, range: 0..<st.length, runs: st.runs)
            let ts = CTTypesetterCreateWithAttributedString(attr)
            for width: CGFloat in [180, 333, 640] {
                var ctRanges: [Range<Int>] = []
                var start = 0
                while start < st.length {
                    let count = max(1, CTTypesetterSuggestLineBreak(ts, start, Double(width)))
                    ctRanges.append(start..<(start + count))
                    start += count
                }
                #expect(prepared.fit(width: width).lines.map(\.range) == ctRanges, "\(name) at \(width)")
            }
        }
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
}
