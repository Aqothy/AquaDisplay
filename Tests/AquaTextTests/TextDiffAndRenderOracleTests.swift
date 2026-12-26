import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaText

/// Pixel-level `TextDiff.unchangedHeight` oracle, `TextRenderer` real-`CGContext` raster + hit-test
/// round-trip oracle, and `PreparedText(code:)` differential oracle.
struct TextDiffAndRenderOracleTests {
    private static let scale: Int = max(
        1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)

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

    /// Painted bounds, dirty bands, and the lines drawn into a band all trust `PreparedText.overhang`.
    @Test(arguments: ["", "Helvetica", "Georgia", "Menlo", "Chalkduster", "PT Mono", "Zapfino", "NotoNastaliqUrdu"])
    func glyphsStayInsideTheOverhang(family: String) throws {
        let font =
            family.isEmpty
            ? TextFont.system(size: 40) : TextFont(font: CTFontCreateWithName(family as CFString, 40, nil))
        let texts = [
            "gjpqy|(){}@", "ÅẤẪǛŮÇŢỵ gjpqy|(){}@", "ЙЁЩґ ΐΆ", "مرحبا لُّغَةٌ ٱللَّٰهِ ﷺ", "یہ پاکستان ججج يِٖ", "ปั๊ม กู้ ที่", "क्षि र्त्स्न्य ॐ", "မြန်မာ ဦး",
            "ភាសាខ្មែរ ស្ត្រី", "日本語、한국어", "👩🏽‍💻 ⌘∑√←", "e\u{301}\u{302}\u{303} Z\u{327}\u{323}", "שָׁלוֹם", "𝔸𝒵∮⎧",
        ]
        let (margin, width) = (CGFloat(100), 1_300)
        for text in texts {
            let styled = StyledText(text, font: font)
            let lowered = StyledText(text, font: font, style: TextRunStyle(baselineOffset: -20))
            let raised = StyledText(text, font: font, style: TextRunStyle(baselineOffset: 20))
            let boxed = StyledText(text, font: font, style: TextRunStyle(
                backgroundColor: .primary, backgroundInsets: TextEdgeInsets(horizontal: 3, vertical: 60)))
            let cases = [
                PreparedText(boxed), PreparedText(boxed, options: TextLayoutOptions(fixedLineHeight: 20)),
                PreparedText(styled), PreparedText(code: text, font: font), PreparedText(lowered),
                PreparedText(styled, options: TextLayoutOptions(fixedLineHeight: 30)),
                PreparedText(styled, options: TextLayoutOptions(fixedLineHeight: 20)),
                PreparedText(lowered, options: TextLayoutOptions(fixedLineHeight: 30)),
                PreparedText(raised, options: TextLayoutOptions(fixedLineHeight: 30)),
            ]
            for prepared in cases {
                let layout = prepared.fit(width: CGFloat(width))
                try #require(layout.lines.count == 1)
                let height = Int(layout.size.height + 2 * margin)
                let context = try TextTestRender.drawTopDown(
                    layout, origin: CGPoint(x: 0, y: margin), width: width, height: height, scale: 1,
                    colors: Self.colors)
                let blank = [UInt8](repeating: 0, count: context.bytesPerRow)
                let pixels = try #require(context.data)
                let isInked = (0..<height).map { memcmp(pixels + $0 * blank.count, blank, blank.count) != 0 }
                let top = CGFloat(try #require(isInked.firstIndex(of: true))) - margin
                let bottom = CGFloat(try #require(isInked.lastIndex(of: true)) + 1) - margin
                #expect(top > -prepared.overhang.above - 1, "\(text) \(prepared.options)")
                #expect(bottom < layout.size.height + prepared.overhang.below + 1, "\(text) \(prepared.options)")
            }
        }
    }

    /// Everything above also draws and keeps what the overhang covers, so plain text must need little of
    /// it, and an edit must allow for the glyphs it adds or removes.
    @Test func onlyTallGlyphsNeedRoom() {
        for font in [TextTestFonts.body, TextTestFonts.code] {
            for text in ["Plain wörds, gjpqy", "let x = 1"] {
                for prepared in [PreparedText(StyledText(text, font: font)), PreparedText(code: text, font: font)] {
                    #expect(max(prepared.overhang.above, prepared.overhang.below) < 6, "\(prepared.overhang)")
                }
            }
            let plain = PreparedText(StyledText("a\nb", font: font)).fit(width: 100)
            let tall = PreparedText(StyledText("a\nกู้", font: font)).fit(width: 100)
            let kept = plain.lines[1].top - tall.prepared.overhang.above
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

        for iteration in 0..<(10 * Self.scale) {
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
    func rendererHitTestCaretAndSelectionRectsOracle(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0xAE4D_0000 ^ seed)
        let fonts: [TextFont] = [
            TextTestFonts.body,
            TextTestFonts.code,
            TextFont(font: CTFontCreateWithName("GeezaPro" as CFString, 15, nil)),
        ]
        let widths: [CGFloat] = [90, 180, 320]
        let url = URL(string: "https://example.com/a")!

        for iteration in 0..<(10 * Self.scale) {
            var styled = StyledText()
            let linkIdx = styled.link(url)
            for j in 0..<rng.int(in: 2..<10) {
                let piece = rng.pick(HardText.pieces)
                styled.append(
                    piece, font: rng.pick(fonts),
                    style: TextRunStyle(
                        color: .primary,
                        backgroundColor: j.isMultiple(of: 3) ? .secondary : nil,
                        isUnderlined: j.isMultiple(of: 2),
                        isStruck: j.isMultiple(of: 4),
                        linkIndex: j == 1 ? linkIdx : nil,
                        baselineOffset: j == 2 ? 2 : 0))
            }
            let maxLines = rng.int(in: 0..<4) == 0 ? 2 : 0
            let wraps = rng.int(in: 0..<4) != 0
            let layout = PreparedText(
                styled, options: TextLayoutOptions(wraps: wraps, maximumNumberOfLines: maxLines)
            ).fit(width: rng.pick(widths))
            let ns = styled.text as NSString
            let ctx = "seed=\(seed) iter=\(iteration) text=\(styled.text.debugDescription)"

            // 1. Render into a real CGContext (exercises fast ASCII, Core Text, decorations under ASan).
            let rw = max(16, min(800, Int(ceil(max(layout.size.width, layout.availableWidth))) + 8))
            let rh = max(16, min(1200, Int(ceil(layout.size.height)) + 8))
            _ = try TextTestRender.drawTopDown(
                layout, origin: .zero, width: rw, height: rh, scale: 1, colors: Self.colors)

            // 2. Caret rect for every grapheme cluster boundary must be finite and non-negative height.
            var pos = 0
            var boundaries: [Int] = [0]
            while pos < ns.length {
                let r = TextLayoutEngine.clusterRange(in: ns, at: pos)
                pos = max(pos + 1, NSMaxRange(r))
                boundaries.append(pos)
            }
            for offset in boundaries {
                if let caret = layout.caretRect(for: offset) {
                    #expect(caret.minX.isFinite && caret.minY.isFinite, "caret NaN at \(offset) \(ctx)")
                    #expect(caret.height > 0 && caret.height.isFinite, "caret height \(caret) \(ctx)")
                }
            }

            // 3. Hit-testing across grid points (including outside bounds) must yield valid offsets.
            let probeXs: [CGFloat] = [-20, 0, layout.availableWidth * 0.25, layout.availableWidth * 0.75, layout.availableWidth + 40]
            let probeYs: [CGFloat] = [-10, 0, layout.size.height * 0.5, layout.size.height + 20]
            for py in probeYs {
                for px in probeXs {
                    let hit = layout.offset(closestTo: CGPoint(x: px, y: py))
                    #expect(hit >= 0 && hit <= ns.length, "hit \(hit) out of range 0...\(ns.length) \(ctx)")
                    _ = layout.link(at: CGPoint(x: px, y: py))
                }
            }

            // 4. Selection rects for random ranges must be finite and non-negative size.
            if boundaries.count >= 2 {
                for _ in 0..<4 {
                    let a = rng.pick(boundaries)
                    let b = rng.pick(boundaries)
                    let range = min(a, b)..<max(a, b)
                    let rects = layout.selectionRects(for: range)
                    for rect in rects {
                        #expect(
                            rect.minX.isFinite && rect.minY.isFinite && rect.width >= 0 && rect.height > 0,
                            "bad selection rect \(rect) for \(range) \(ctx)")
                    }
                }
            }
        }
    }

    @Test(arguments: 0..<3)
    func preparedCodeWideSliceAndColorSpansOracle(seed: UInt64) throws {
        var rng = TextTestRNG(seed: 0xC0DE_0000 ^ seed)
        let tokens = [
            "let x = 42; ", "\tfunc foo(bar: Int) -> String ", "return \"ok\" ",
            "/* 日本語 */ ", "// مرحبا ", "😀 ", "\r\n", "\n", "\r",
        ]

        for iteration in 0..<(8 * Self.scale) {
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
                let width = LineFitter.visibleWidth(of: ctLine)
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
        for _ in 0..<40 {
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
}
