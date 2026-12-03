import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaText

@MainActor
struct TextEngineAndRendererTests {
    private static func context(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static func pixels(_ context: CGContext) -> [UInt8] {
        guard let data = context.data else { return [] }
        let count = context.bytesPerRow * context.height
        return Array(
            UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: count))
    }

    private static func drawTopDown(
        _ layout: TextLayout, origin: CGPoint, width: Int, height: Int, scale: Int,
        colors: any TextColorResolving
    ) throws -> CGContext {
        let ctx = try #require(Self.context(width: width, height: height))
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.translateBy(x: 0, y: CGFloat(height) / CGFloat(scale))
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let clip = CGRect(
            x: 0, y: 0, width: CGFloat(width) / CGFloat(scale),
            height: CGFloat(height) / CGFloat(scale))
        TextRenderer.draw(layout, at: origin, clip: clip, colors: colors, in: ctx)
        return ctx
    }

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

        let ours = try Self.drawTopDown(
            layout, origin: CGPoint(x: 4, y: 4), width: width, height: height, scale: scale,
            colors: colors)

        let reference = try #require(Self.context(width: width, height: height))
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

        let a = Self.pixels(ours)
        let b = Self.pixels(reference)
        #expect(a.count == b.count)
        let differing = zip(a, b).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 24 ? 1 : 0) }
        #expect(
            Double(differing) / Double(max(1, a.count)) < 0.002,
            "\(differing) of \(a.count) bytes differ")
        #expect(a.contains { $0 != 0 })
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

        let ours = try Self.drawTopDown(
            layout, origin: CGPoint(x: 4, y: 4), width: width, height: height, scale: scale,
            colors: colors)

        let reference = try #require(Self.context(width: width, height: height))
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

        let a = Self.pixels(ours)
        let b = Self.pixels(reference)
        #expect(a.count == b.count)
        let differing = zip(a, b).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 24 ? 1 : 0) }
        #expect(
            Double(differing) / Double(max(1, a.count)) < 0.002,
            "\(differing) of \(a.count) bytes differ")
        #expect(a.contains { $0 != 0 })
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
        let ctx = try Self.drawTopDown(
            clearLayout, origin: .zero, width: 100, height: 40, scale: 1,
            colors: TextTestFonts.blackColors)
        #expect(!Self.pixels(ctx).contains { $0 != 0 })
    }
}
