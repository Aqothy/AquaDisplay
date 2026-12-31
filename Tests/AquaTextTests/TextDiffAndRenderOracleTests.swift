import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaText

/// Pixel-level `TextDiff.unchangedHeight` oracle, `TextRenderer` real-`CGContext` raster + hit-test
/// round-trip oracle, and `PreparedText(code:)` differential oracle.
struct TextDiffAndRenderOracleTests {
    private static let colors: TextColorMap = {
        let primary = CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1)
        let secondary = CGColor(srgbRed: 0.15, green: 0.45, blue: 0.85, alpha: 1)
        let tertiary = CGColor(srgbRed: 0.85, green: 0.25, blue: 0.2, alpha: 1)
        return TextColorMap(primary: primary, secondary: secondary, tertiary: tertiary)
    }()

    private static func makeStyled(
        from chunks: [(text: String, font: TextFont, style: TextRunStyle)],
        alignment: TextAlignment = .natural
    ) -> StyledText {
        var styled = StyledText()
        for chunk in chunks {
            styled.append(chunk.text, font: chunk.font, style: chunk.style)
        }
        styled.paragraphs = [StyledParagraph(start: 0, alignment: alignment)]
        return styled
    }

    /// A font whose accents rise well above its ascent.
    private static let tall = TextFont(font: CTFontCreateWithName("Helvetica" as CFString, 17, nil))

    /// Text is drawn in bands. Stacked, they must be the same picture as one drawing of everything,
    /// wherever they meet: ink that leaves its line's box must not be cut off.
    @Test(arguments: [("Åse Ấy ậ gjp ", 17.0), ("مرحبا إلى لُّغَةٌ ", 24), ("ปั๊ม กู้ Ệ ", 34)])
    func bandsStackIntoTheWholePicture(text: String, size: Double) throws {
        let font = TextFont(font: CTFontCreateWithName("Helvetica" as CFString, size, nil))
        var styled = StyledText(String(repeating: text, count: 30) + "\n", font: font)
        styled.append(  // Its background reaches into the lines around it.
            "note", font: font,
            style: TextRunStyle(backgroundColor: .secondary, backgroundInsets: TextEdgeInsets(horizontal: 3, vertical: 14)))
        styled.append("\n" + text, font: font)
        try Self.expectBandsStack(TextLayoutEngine.layout(styled, width: 200), bands: [7, 25, 31, 50])
    }

    /// Lines of long paragraphs are only measured when they wrap, so what raised text needs in a low line
    /// can't come from them.
    @Test(arguments: [("nn", 6.0, 18.0), ("nn", -5, 20), ("ÅTH", 10, 18), ("gjp", -10, 18)])
    func raisedTextInALongLineIsDrawnWhole(text: String, offset: Double, lineHeight: Double) throws {
        let font = TextFont.system(size: 15)
        for background in [nil, .secondary] as [TextColor?] {
            var styled = StyledText(String(repeating: "word ", count: 60), font: font)
            styled.append(text, font: font, style: TextRunStyle(backgroundColor: background, baselineOffset: offset))
            styled.append("g", font: font, style: TextRunStyle(baselineOffset: -offset))
            styled.append("\nlast line", font: font)
            styled.paragraphs = [StyledParagraph(start: 0)]
            let layout = TextLayoutEngine.layout(
                styled, width: 200, options: TextLayoutOptions(fixedLineHeight: lineHeight))
            try Self.expectBandsStack(layout, bands: Array(200..<230))
        }
    }

    private static func expectBandsStack(_ layout: TextLayout, bands: [Int]) throws {
        let (width, height) = (200, Int(ceil(layout.size.height)))
        func rows(_ top: Int, _ count: Int) throws -> [UInt8] {
            let context = try TextTestRender.drawTopDown(
                layout, origin: CGPoint(x: 0, y: -top), width: width, height: count, scale: 1, colors: Self.colors)
            return TextTestRender.pixels(context)
        }
        let whole = try rows(0, height)
        #expect(whole.contains { $0 != 0 })
        for band in bands {
            var stacked: [UInt8] = []
            for top in stride(from: 0, to: height, by: band) { stacked += try rows(top, min(band, height - top)) }
            // Core Graphics rounds the edge of a background differently from one clip to the next.
            let isSame = stacked.count == whole.count && TextTestRender.differing(stacked, whole, tolerance: 1) == 0
            #expect(isSame, "bands of \(band)")
        }
    }

    /// Clips without an end draw everything, also of a long code line whose hidden columns are skipped.
    @Test(arguments: ["", "\t"])
    func anInfiniteClipDrawsEverything(indent: String) throws {
        let code = PreparedText(code: indent + String(repeating: "x", count: 300), font: .monospaced(size: 4)).fit(width: 100)
        let drawn = try [CGRect.infinite, CGRect(x: 0, y: 0, width: 1_200, height: 20)].map { clip in
            let context = try #require(TextTestRender.bitmapContext(width: 1_200, height: 20))
            TextRenderer.draw(code, at: .zero, clip: clip, colors: Self.colors, in: context)
            return TextTestRender.pixels(context)
        }
        #expect(drawn[0] == drawn[1] && drawn[0].contains { $0 != 0 })
    }

    /// Painted bounds, dirty bands, and the lines drawn into a band all trust `TextLayout.overhang`.
    @Test(arguments: [
        "", "Helvetica", "Georgia", "Menlo", "Chalkduster", "PT Mono", "Zapfino", "NotoNastaliqUrdu", "Georgia-Italic",
        "TimesNewRomanPS-ItalicMT", "SnellRoundhand", "Papyrus",
    ])
    func glyphsStayInsideTheOverhang(family: String) throws {
        let font =
            family.isEmpty
            ? TextFont.system(size: 40) : TextFont(font: CTFontCreateWithName(family as CFString, 40, nil))
        let texts = [
            "gjpqy|(){}@", "judge of", "j", "f", "ÅẤẪǛŮÇŢỵ gjpqy|(){}@", "ЙЁЩґ ΐΆ", "مرحبا لُّغَةٌ ٱللَّٰهِ ﷺ", "یہ پاکستان ججج يِٖ", "ปั๊ม กู้ ที่", "क्षि र्त्स्न्य ॐ", "မြန်မာ ဦး",
            "ភាសាខ្មែរ ស្ត្រី", "日本語、한국어", "👩🏽‍💻 ⌘∑√←", "e\u{301}\u{302}\u{303} Z\u{327}\u{323}", "שָׁלוֹם", "𝔸𝒵∮⎧",
        ]
        let (margin, width) = (CGFloat(100), 1_600)
        for text in texts {
            let styled = StyledText(text, font: font)
            let lowered = StyledText(text, font: font, style: TextRunStyle(baselineOffset: -20))
            let raised = StyledText(text, font: font, style: TextRunStyle(baselineOffset: 20))
            let boxed = StyledText(text, font: font, style: TextRunStyle(
                backgroundColor: .primary, backgroundInsets: TextEdgeInsets(horizontal: 30, vertical: 60)))
            let cases = [
                PreparedText(boxed), PreparedText(boxed, options: TextLayoutOptions(fixedLineHeight: 20)),
                PreparedText(styled), PreparedText(code: text, font: font), PreparedText(lowered),
                PreparedText(styled, options: TextLayoutOptions(fixedLineHeight: 30)),
                PreparedText(styled, options: TextLayoutOptions(fixedLineHeight: 20)),
                PreparedText(lowered, options: TextLayoutOptions(fixedLineHeight: 30)),
                PreparedText(raised, options: TextLayoutOptions(fixedLineHeight: 30)),
            ]
            for prepared in cases {
                let layout = prepared.fit(width: CGFloat(width) - 2 * margin)
                try #require(layout.lines.count == 1)
                let height = Int(layout.size.height + 2 * margin)
                /// The rows with ink, or the columns.
                func inked(_ acrossX: Bool) throws -> (first: CGFloat, last: CGFloat) {
                    let (columns, rows) = acrossX ? (height, width) : (width, height)
                    let context = try #require(TextTestRender.topDownContext(width: columns, height: rows, scale: 1))
                    if acrossX { context.concatenate(CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)) }
                    TextRenderer.draw(
                        layout, at: CGPoint(x: margin, y: margin), clip: CGRect(x: 0, y: 0, width: width, height: height),
                        colors: Self.colors, in: context)
                    let blank = [UInt8](repeating: 0, count: context.bytesPerRow)
                    let pixels = try #require(context.data)
                    let isInked = (0..<rows).map { memcmp(pixels + $0 * blank.count, blank, blank.count) != 0 }
                    let (first, last) = (isInked.firstIndex(of: true), isInked.lastIndex(of: true))
                    return (CGFloat(try #require(first, "\(text)")) - margin, CGFloat(try #require(last)) + 1 - margin)
                }
                let (top, bottom) = try inked(false)
                #expect(top > -layout.overhang.above - 1, "\(text) \(prepared.options)")
                #expect(bottom < layout.size.height + layout.overhang.below + 1, "\(text) \(prepared.options)")
                let (left, right) = try inked(true)
                #expect(left > layout.minX - layout.overhang.sides - 1, "\(text) \(prepared.options)")
                #expect(right < layout.size.width + layout.overhang.sides + 1, "\(text) \(prepared.options)")
            }
        }
    }

    /// Everything above also draws and keeps what the overhang covers, so plain text must need little of
    /// it, and an edit must allow for the glyphs it adds or removes.
    @Test func onlyTallGlyphsNeedRoom() {
        for font in [TextTestFonts.body, TextTestFonts.code] {
            for text in ["Plain wörds, gjpqy", "let x = 1"] {
                for prepared in [PreparedText(StyledText(text, font: font)), PreparedText(code: text, font: font)] {
                    let overhang = prepared.fit(width: 400).overhang
                    #expect(max(overhang.above, overhang.below) < 6, "\(overhang)")
                }
            }
            let plain = PreparedText(StyledText("a\nb", font: font)).fit(width: 100)
            let tall = PreparedText(StyledText("a\nกู้", font: font)).fit(width: 100)
            let kept = plain.lines[1].top - tall.overhang.above
            #expect(TextDiff.unchangedHeight(plain, tall) == kept)
            #expect(TextDiff.unchangedHeight(tall, plain) == kept)
            let shorter = PreparedText(StyledText("a\n", font: font)).fit(width: 100)
            #expect(TextDiff.unchangedHeight(shorter, tall) == kept)
        }
    }

    /// A background drawn beside an empty line is drawn whatever else the paragraph holds.
    @Test func emptyLinesKeepTheirBackground() throws {
        let font = TextTestFonts.body
        let style = TextRunStyle(backgroundColor: .primary, backgroundInsets: TextEdgeInsets(horizontal: 2, vertical: 6))
        let drawn = try ["x", "ب"].map { last in
            var styled = StyledText("\r\n", font: font)
            styled.append("\n", font: font, style: style)
            styled.append(last, font: font)
            styled.paragraphs = [StyledParagraph(start: 0)]
            let layout = TextLayoutEngine.layout(styled, width: 100)
            let empty = Int(layout.lines[2].top - 8)
            return try TextTestRender.pixels(TextTestRender.drawTopDown(
                layout, origin: CGPoint(x: 10, y: 0), width: 100, height: empty, scale: 1, colors: Self.colors))
        }
        #expect(drawn[0].contains { $0 != 0 })
        #expect(drawn[0] == drawn[1])
    }

    @Test func textThatALineLimitHidesChangesNothing() {
        let layouts = ["left out", "never shown"].map {
            TextLayoutEngine.layout(
                StyledText(String(repeating: "visible ", count: 40) + $0, font: TextTestFonts.body), width: 200,
                options: TextLayoutOptions(maximumNumberOfLines: 2))
        }
        #expect(TextDiff.unchangedHeight(layouts[0], layouts[1]) == .infinity)
    }

    /// What is appended to text that mixes directions can turn all of its paragraph around, and nothing above that.
    @Test func appendedTextTurnsItsParagraphAround() {
        let above = "שלום word\n"
        func layout(_ appended: String) -> TextLayout {
            let text = above + "שלום word (" + String(repeating: "more words ", count: 20) + appended
            return TextLayoutEngine.layout(StyledText(text, font: TextTestFonts.body), width: 200)
        }
        let (before, after) = (layout(""), layout("שלום)"))
        #expect(before.caretRect(for: above.utf16.count + 11) != after.caretRect(for: above.utf16.count + 11))
        #expect(TextDiff.unchangedHeight(before, after) == before.lines[1].top - after.overhang.above)
    }

    @Test(arguments: 0..<3)
    func textDiffUnchangedHeightMatchesActualRenderedPixels(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0xD1FF_0000 ^ seed)
        let fonts: [TextFont] = [
            TextTestFonts.body,
            TextTestFonts.body.with(bold: true, italic: false),
            TextTestFonts.code,
            Self.tall,
        ]
        let palette: [TextColor] = [.primary, .secondary, .tertiary]
        let widths: [CGFloat] = [140, 220, 320]
        let alignments: [TextAlignment] = [.natural, .leading, .center, .trailing, .justified]

        for iteration in 0..<(10 * fuzzScale) {
            // A line limit cuts most of a short text, and its first lines are often empty.
            let limit = rng.pick([0, 0, 1, 2, 3])
            let chunkCount = rng.int(in: limit == 0 ? 4..<12 : 1..<6)
            var chunks: [(text: String, font: TextFont, style: TextRunStyle)] = []
            for _ in 0..<chunkCount {
                let text = limit > 0 && rng.int(in: 0..<3) == 0 ? "\n" : rng.pick(HardText.pieces)
                let font = rng.pick(fonts)
                let style = TextRunStyle(
                    color: rng.pick(palette),
                    backgroundColor: rng.int(in: 0..<6) == 0 ? .tertiary : nil,
                    isUnderlined: rng.int(in: 0..<6) == 0,
                    isStruck: rng.int(in: 0..<8) == 0)
                chunks.append((text, font, style))
            }

            let align = rng.pick(alignments)
            let beforeStyled = Self.makeStyled(from: chunks, alignment: align)
            let wBefore = rng.pick(widths)
            let optionsBefore = TextLayoutOptions(
                lineSpacing: rng.int(in: 0..<2) == 0 ? 0 : 2, wraps: true, maximumNumberOfLines: limit)
            let beforeLayout = PreparedText(beforeStyled, options: optionsBefore).fit(width: wBefore)

            // Apply a realistic mutation: streaming append, middle edit, style-only tweak, or width change.
            var afterChunks = chunks
            var wAfter = wBefore
            var optionsAfter = optionsBefore
            switch rng.int(in: 0..<6) {
            case 0:
                afterChunks.append((rng.pick(HardText.pieces), rng.pick(fonts), TextRunStyle()))
            case 1 where !afterChunks.isEmpty:
                let idx = rng.int(in: 0..<afterChunks.count)
                afterChunks[idx].text = rng.pick(HardText.pieces)
            case 2 where !afterChunks.isEmpty:
                let idx = rng.int(in: 0..<afterChunks.count)
                afterChunks[idx].style.color = rng.pick(palette)
                afterChunks[idx].style.isUnderlined.toggle()
            case 3 where !afterChunks.isEmpty:
                let idx = rng.int(in: 0..<afterChunks.count)
                afterChunks[idx].style.backgroundColor =
                    afterChunks[idx].style.backgroundColor == nil ? .secondary : nil
            case 4:
                wAfter = rng.pick(widths)
            default:
                optionsAfter.lineSpacing += 1
            }

            let afterStyled = Self.makeStyled(from: afterChunks, alignment: align)
            let afterLayout = PreparedText(
                afterStyled, options: optionsAfter, previous: beforeLayout.prepared
            ).fit(width: wAfter)

            let unchanged = TextDiff.unchangedHeight(beforeLayout, afterLayout)
            let canvasW = Int(ceil(max(wBefore, wAfter, beforeLayout.size.width, afterLayout.size.width))) + 8
            // With room above, as the padding of an item, where the first line's ink can rise to.
            let top = 40
            let canvasH = top + Int(ceil(max(beforeLayout.size.height, afterLayout.size.height))) + 4
            guard canvasW > 0, canvasH > 0, canvasW <= 800, canvasH <= 1200 else { continue }

            let scale = 2
            let ctxBefore = try TextTestRender.drawTopDown(
                beforeLayout, origin: CGPoint(x: 0, y: top), width: canvasW * scale, height: canvasH * scale,
                scale: scale, colors: Self.colors)
            let ctxAfter = try TextTestRender.drawTopDown(
                afterLayout, origin: CGPoint(x: 0, y: top), width: canvasW * scale, height: canvasH * scale,
                scale: scale, colors: Self.colors)

            let pxBefore = TextTestRender.pixels(ctxBefore)
            let pxAfter = TextTestRender.pixels(ctxAfter)
            let rowBytes = ctxBefore.bytesPerRow
            let maxCheckY =
                unchanged.isInfinite
                ? canvasH * scale
                : min(canvasH * scale, Int(floor((CGFloat(top) + unchanged) * CGFloat(scale))))
            guard maxCheckY > 0 else { continue }

            // Core Graphics bitmap memory starts at the top visual row (row 0) under our top-down CTM.
            let checked = maxCheckY * rowBytes
            let mismatchedBytes = TextTestRender.differing(
                Array(pxBefore.prefix(checked)), Array(pxAfter.prefix(checked)), tolerance: 4)
            #expect(
                mismatchedBytes == 0,
                "TextDiff.unchangedHeight=\(unchanged) over-reported pixel invariance (\(mismatchedBytes) bytes differ in top \(maxCheckY)px): seed=\(seed) iter=\(iteration)"
            )
        }
    }

    @Test(arguments: 0..<3)
    func preparedCodeWideSliceAndColorSpansOracle(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0xC0DE_0000 ^ seed)
        let tokens = [
            "let x = 42; ", "\tfunc foo(bar: Int) -> String ", "return \"ok\" ",
            "/* 日本語 */ ", "// مرحبا ", "😀 ", "\r\n", "\n", "\r",
        ]

        for iteration in 0..<(8 * fuzzScale) {
            var code = ""
            // Include at least one very wide ASCII line (>300 chars) to exercise `visibleASCIICodeSlice`.
            if iteration.isMultiple(of: 2) {
                code += String(repeating: "abcdef0123456789\t", count: 24) + "\n"
            }
            for _ in 0..<rng.int(in: 3..<16) {
                code += rng.pick(tokens)
            }
            let totalUTF16 = code.utf16.count
            var spans: [TextColorSpan] = []
            var cursor = 0
            while cursor < totalUTF16, spans.count < 8 {
                let start = cursor + rng.int(in: 0..<min(12, totalUTF16 - cursor))
                let end = min(totalUTF16, start + rng.int(in: 1..<16))
                if start < end {
                    spans.append(TextColorSpan(range: start..<end, color: .secondary))
                }
                // Occasionally inject an out-of-order span to verify graceful skipping.
                if rng.int(in: 0..<5) == 0, start > 2 {
                    spans.append(TextColorSpan(range: 0..<2, color: .tertiary))
                }
                cursor = end
            }

            let tabInterval: CGFloat = rng.int(in: 0..<2) == 0 ? 0 : TextTestFonts.codeTabInterval
            let prepared = PreparedText(
                code: code, font: TextTestFonts.code, tabInterval: tabInterval, colorSpans: spans)
            let layout = prepared.fit(width: 240)

            // Every line must cover the full UTF-16 range contiguously without gaps.
            var expectedStart = 0
            for line in layout.lines {
                #expect(line.range.lowerBound == expectedStart, "code gap seed=\(seed) iter=\(iteration)")
                #expect(line.width >= 0 && line.width.isFinite)
                #expect(line.height > 0 && line.height.isFinite)
                expectedStart = line.range.upperBound
            }
            #expect(expectedStart == totalUTF16)

            // Render a clipped window in the middle of the wide line (exercises horizontal slicing).
            let ctx = try #require(TextTestRender.bitmapContext(width: 260, height: 180))
            ctx.scaleBy(x: 1, y: -1)
            ctx.translateBy(x: 0, y: -180)
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            TextRenderer.draw(
                layout, at: CGPoint(x: -180, y: 0),
                clip: CGRect(x: 0, y: 0, width: 260, height: 180),
                colors: Self.colors, in: ctx)

            // Hit-testing on wide code lines must always stay in bounds.
            for x: CGFloat in [-10, 0, 120, 900, 3000] {
                let hit = layout.offset(closestTo: CGPoint(x: x, y: 8))
                #expect(hit >= 0 && hit <= totalUTF16)
            }
        }
    }

    /// Code breaks where Foundation says lines end, and is as wide as Core Text draws it, in fonts that kern too.
    @Test(arguments: 0..<UInt64(12))
    func codeLinesMatchFoundationAndCoreText(seed: UInt64) {
        var rng = TextTestRNG(seed: 0xC0DE_0000 ^ seed)
        let pieces = [
            "AVToWaVe", "Tr.", "office", "12:30", "let x = 1", " ", "  ", "\t", "\r", "\n", "\r\n", "\u{2028}", "\u{2029}",
            "café", "日本語", "👩🏽‍💻",
        ]
        let fonts = [TextTestFonts.code, TextTestFonts.body] + ["Helvetica", "TimesNewRomanPSMT", "HoeflerText-Regular"].map {
            TextFont(font: CTFontCreateWithName($0 as CFString, 14, nil))
        }
        for _ in 0..<40 {
            let code = (0..<rng.int(in: 0..<30)).map { _ in rng.pick(pieces) }.joined()
            let prepared = PreparedText(code: code, font: rng.pick(fonts), tabInterval: rng.pick([0, 30]))
            let lines = prepared.fit(width: 240).lines
            let ns = code as NSString
            var expected: [Range<Int>] = []
            while (expected.last?.upperBound ?? 0) < ns.length {
                let range = ns.lineRange(for: NSRange(location: expected.last?.upperBound ?? 0, length: 0))
                expected.append(range.location..<NSMaxRange(range))
            }
            #expect(lines.map(\.range) == expected, "\(code.debugDescription)")
            for line in lines {
                let ctLine = CTLineCreateWithAttributedString(
                    StyledText.attributedSlice(of: ns, range: line.range, runs: prepared.runs))
                let width = LineBreaker.visibleWidth(of: ctLine)
                #expect(abs(Double(line.width) - width) < 0.1, "\(ns.substring(with: NSRange(line.range)).debugDescription)")
            }
        }
    }

    /// The faster way to draw on nothing gives the picture that the usual one does.
    @Test(arguments: 0..<UInt64(8))
    func textOnABlankContextLooksTheSame(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0xB1A2_0000 ^ seed)
        // Opaque text is the same even where its lines overlap. Translucent text is darker there, drawn the usual way.
        let isOpaque = seed.isMultiple(of: 2)
        func color(alpha: Double) -> CGColor {
            CGColor(
                srgbRed: rng.pick([0, 0.6]), green: rng.pick([0, 0.4]), blue: rng.pick([0, 1]), alpha: isOpaque ? 1 : alpha)
        }
        let colors = TextColorMap(primary: color(alpha: 0.85), secondary: color(alpha: 0.5), tertiary: color(alpha: 0.25))
        let emoji = TextFont(font: CTFontCreateWithName("AppleColorEmoji" as CFString, 15, nil))
        var drawn = 0
        for _ in 0..<6 {
            var text = StyledText()
            // Lines of ASCII draw in a way of their own.
            let pieces = rng.pick([HardText.pieces, HardText.pieces.filter { $0.utf8.allSatisfy { $0 < 0x80 } }])
            let fonts = [TextTestFonts.body, TextTestFonts.body, TextTestFonts.code, rng.pick([TextTestFonts.code, emoji])]
            let isDecorated = rng.int(in: 0..<2) == 0
            for _ in 0..<rng.int(in: 1..<20) {
                var style = TextRunStyle(color: rng.pick([.primary, .primary, .secondary, .tertiary]))
                if isDecorated, rng.int(in: 0..<4) == 0 { style.backgroundColor = .tertiary }
                text.append(rng.pick(pieces), font: rng.pick(fonts), style: style)
            }
            let layout = TextLayoutEngine.layout(
                text, width: 260, options: TextLayoutOptions(fixedLineHeight: isOpaque ? 8 : nil))
            let height = min(200, Int(layout.size.height) + 30)
            func picture(isBlank: Bool) throws -> [UInt8] {
                TextTestRender.pixels(
                    try TextTestRender.drawTopDown(
                        layout, origin: CGPoint(x: 10, y: 10), width: 280, height: height, scale: 1, colors: colors,
                        isBlank: isBlank))
            }
            // While other threads draw, Core Graphics now and then puts a word a fraction of a pixel aside, drawn either
            // way (seen on a simulator). What the flag does would show every time.
            var differing = Int.max
            for _ in 0..<3 where differing > 0 {
                let usual = try picture(isBlank: false)
                if usual.contains(where: { $0 != 0 }) { drawn += 1 }
                differing = TextTestRender.differing(usual, try picture(isBlank: true), tolerance: 2)
            }
            #expect(differing <= (isOpaque ? 0 : 24))
        }
        #expect(drawn >= 5)
    }

    /// Sizes no one means to pass, but a view being laid out can: nothing may crash.
    @Test(arguments: 0..<UInt64(6))
    func anySizeCanBeLaidOutAndDrawn(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0x517E_0000 ^ seed)
        let widths: [CGFloat] = [
            -1e9, -100, 0, .leastNonzeroMagnitude, 0.5, 7, 200, 1e18, .greatestFiniteMagnitude, .infinity, -.infinity, .nan,
        ]
        let clips = [
            .infinite, .null, .zero, CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10),
            CGRect(x: -1e18, y: -1e18, width: 2e18, height: 2e18), CGRect(x: 0, y: 0, width: 200, height: CGFloat.infinity),
        ]
        let pieces = ["word ", "日本語", "\t", "\n", "\r\n", "👩‍👩‍👧", "שלום ", "e\u{301}", "\u{2028}", "\u{200B}", "\u{FFFC}"]
        let context = try #require(
            CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for _ in 0..<(10 * fuzzScale) {
            let text = (0..<rng.int(in: 0..<12)).map { _ in rng.pick(pieces) }.joined()
            for prepared in [
                PreparedText(StyledText(text, font: .system(size: 14))), PreparedText(code: text, font: .system(size: 12)),
            ] {
                var layout = prepared.fit(width: rng.pick(widths))
                for _ in 0..<8 {
                    layout = layout.resized(toWidth: rng.pick(widths))
                    TextRenderer.draw(layout, at: .zero, clip: rng.pick(clips), colors: TextTestFonts.blackColors, in: context)
                    for x in [CGFloat.nan, .infinity, 3] {
                        let offset = layout.offset(closestTo: CGPoint(x: x, y: 5))
                        #expect((0...layout.length).contains(offset))
                    }
                }
            }
        }
    }

    /// Lines that are drawn without shaping them again have the glyphs that Core Text draws, in the same places. The longer
    /// runs try every font of the system, but measuring one takes a while in a debug build.
    @Test(arguments: 0..<UInt64(8))
    func lettersAreSetAsCoreTextSetsThem(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0x1E77_E250 ^ seed)
        let installed = try #require(CTFontManagerCopyAvailablePostScriptNames() as? [String])
        let names = fuzzScale > 1 ? installed : ["EuphemiaUCAS", "HelveticaNeue", "Georgia"]
        let ascii = (0x20..<0x7F).map { String(UnicodeScalar(UInt8($0))) }
        let words = ["office ", "AVToWaVe ", "Tr. ", "12:30 ", "a->b ", "!== ", "www. ", "1/2 ", "10x10 ", "the quick brown fox ", "\n"]
        var drawn = 0
        for _ in 0..<3 * fuzzScale {
            let size = fuzzScale > 1 ? CGFloat(rng.int(in: 9..<30)) : 15
            var fonts = [TextFont.system(size: size), TextTestFonts.code]
            fonts += (0..<2).map { _ in TextFont(font: CTFontCreateWithName(rng.pick(names) as CFString, size, nil)) }
            var styled = StyledText()
            for _ in 0..<12 {
                let text = (0..<rng.int(in: 1..<12)).map { _ in rng.pick(rng.int(in: 0..<2) == 0 ? ascii : words) }.joined()
                let color: TextColor = rng.pick([.primary, .secondary])
                styled.append(text, font: rng.pick(fonts), style: TextRunStyle(color: color, isUnderlined: rng.int(in: 0..<4) == 0))
            }
            let layout = PreparedText(styled).fit(width: 300)
            for line in layout.lines {
                guard let letters = Letters(line.range, of: line, x: line.x, in: layout.prepared) else { continue }
                let runs = (CTLineGetGlyphRuns(layout.shaped(line, colors: Self.colors)) as? [CTRun] ?? [])
                let expected = runs.flatMap { run -> [(font: CTFont, glyph: CGGlyph, x: CGFloat)] in
                    let count = CTRunGetGlyphCount(run)
                    var (glyphs, positions) = ([CGGlyph](repeating: 0, count: count), [CGPoint](repeating: .zero, count: count))
                    var indices = [CFIndex](repeating: 0, count: count)
                    CTRunGetGlyphs(run, CFRange(), &glyphs)
                    CTRunGetPositions(run, CFRange(), &positions)
                    CTRunGetStringIndices(run, CFRange(), &indices)
                    guard let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { return [] }
                    let ctFont = unsafeDowncast(font as AnyObject, to: CTFont.self)
                    return (0..<count).compactMap { i in
                        let unit = layout.prepared.string.character(at: line.range.lowerBound + indices[i])
                        guard unit > 0x20 else { return nil }
                        return (ctFont, glyphs[i], line.x + positions[i].x)
                    }
                }
                let ours = letters.runs.flatMap { run in zip(run.glyphs, run.positions).map { (run.font, $0, $1.x) } }
                let text = "\(layout.prepared.string.substring(with: NSRange(line.range)).debugDescription) \(letters.runs.map(\.font))"
                try #require(ours.count == expected.count, "\(text)")
                let other = zip(ours, expected).first { !CFEqual($0.0, $1.font) || $0.1 != $1.glyph || abs($0.2 - $1.x) > 1e-6 }
                #expect(other == nil, "\(text)")
                drawn += 1
            }
        }
        #expect(drawn > 5)
    }
}
