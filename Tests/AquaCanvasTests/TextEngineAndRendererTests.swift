import CoreGraphics
import CoreText
import Foundation
import IOSurface
import Testing

@testable import AquaCanvas

@MainActor
struct TextEngineAndRendererTests {
    private struct DirectTextPrepared: CanvasPreparedItem {
        let layout: TextLayout
        let origin: CGPoint
        var height: CGFloat { max(1, ceil(origin.y + layout.size.height)) }
        func draw(
            in context: CGContext, clip: CGRect, palette: TextPalette, drawsScrollableRegion: Bool
        ) {
            TextRenderer.draw(layout, at: origin, clip: clip, palette: palette, in: context)
        }
    }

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

    @Test(arguments: [
        "Plain ASCII prose with AVToWaVe kerning and numbers 0123456789.",
        "Plain ASCII prose with AVToWaVe kerning, 12:34, and numbers 0123456789.",
        "Plain prose, café, and «quotes» — 123",
        "Emoji 👩🏽‍💻 🎉 and flags 🇨🇦 in a line",
    ])
    func glyphRunsDrawLikeCoreText(text: String) throws {
        let font =
            CTFontCreateUIFontForLanguage(.system, 15, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, 15, nil)
        var styled = StyledText()
        styled.paragraphs = [StyledParagraph(start: 0)]
        styled.append(text, font: CanvasFont(font: font), style: TextRunStyle())
        let layout = TextLayoutEngine.layout(styled, width: 2_000, options: .init(lineSpacing: 0))
        let line = try #require(layout.lines.first)
        let scale = 2
        let (width, height) = (
            Int(ceil(layout.size.width) + 8) * scale, Int(ceil(line.height) + 8) * scale
        )
        let palette = TextPalette.testPalette

        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmap = try #require(
            BandRasterizer.bitmap(
                BandRaster(
                    content: DirectTextPrepared(layout: layout, origin: CGPoint(x: 4, y: 4)),
                    palette: palette,
                    drawsScrollableRegion: true,
                    rect: CGRect(
                        x: 0, y: 0, width: CGFloat(width / scale), height: CGFloat(height / scale)),
                    scale: CGFloat(scale),
                    colorSpace: sRGB)))
        let surface = bitmap.surface
        surface.lock(options: .readOnly, seed: nil)
        let band = try #require(
            CGContext(
                data: surface.baseAddress, width: surface.width, height: surface.height,
                bitsPerComponent: 8,
                bytesPerRow: surface.bytesPerRow, space: sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            )?.makeImage()?.cropping(to: CGRect(x: 0, y: 0, width: width, height: height)))
        surface.unlock(options: .readOnly, seed: nil)
        let ours = try #require(Self.context(width: width, height: height))
        ours.draw(band, in: CGRect(x: 0, y: 0, width: width, height: height))

        let reference = try #require(Self.context(width: width, height: height))
        reference.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        reference.setFillColor(palette.primary)
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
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
        let style = TextStyle.current()
        let prepared = PreparedText(code: code, style: style)
        let layout = prepared.fit(width: 200)
        let line = try #require(layout.lines.first)
        #expect(line.fastASCIIByteRange != nil)
        let scale = 2
        let (width, height) = (
            Int(ceil(layout.size.width) + 16) * scale, Int(ceil(line.height) + 8) * scale
        )
        let palette = TextPalette.testPalette

        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmap = try #require(
            BandRasterizer.bitmap(
                BandRaster(
                    content: DirectTextPrepared(layout: layout, origin: CGPoint(x: 4, y: 4)),
                    palette: palette,
                    drawsScrollableRegion: true,
                    rect: CGRect(
                        x: 0, y: 0, width: CGFloat(width / scale), height: CGFloat(height / scale)),
                    scale: CGFloat(scale),
                    colorSpace: sRGB)))
        let surface = bitmap.surface
        surface.lock(options: .readOnly, seed: nil)
        let band = try #require(
            CGContext(
                data: surface.baseAddress, width: surface.width, height: surface.height,
                bitsPerComponent: 8,
                bytesPerRow: surface.bytesPerRow, space: sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            )?.makeImage()?.cropping(to: CGRect(x: 0, y: 0, width: width, height: height)))
        surface.unlock(options: .readOnly, seed: nil)
        let ours = try #require(Self.context(width: width, height: height))
        ours.draw(band, in: CGRect(x: 0, y: 0, width: width, height: height))

        let reference = try #require(Self.context(width: width, height: height))
        reference.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        reference.setFillColor(palette.primary)
        let tabInterval = layout.prepared.codeTabInterval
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
        let codeFont = style.font(.code).font
        let attributed = NSAttributedString(
            string: code,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): codeFont,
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
        let style = TextStyle.current()
        let url = try #require(URL(string: "https://example.com/docs"))
        var styled = StyledText()
        let linkIndex = styled.link(url)
        styled.append("مرحبا بالعالم ", font: style.font(.body), style: TextRunStyle())
        styled.append(
            "Docs", font: style.font(.body),
            style: TextRunStyle(isUnderlined: true, linkIndex: linkIndex))
        let layout = TextLayoutEngine.layout(styled, width: 400, options: .init(lineSpacing: 2))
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
        let style = TextStyle.current()
        let base = String(repeating: "streaming paragraph words with punctuation, ", count: 120)
        var s1 = StyledText()
        s1.append(base, font: style.font(.body), style: TextRunStyle())
        let opts = TextLayoutEngine.Options(lineSpacing: 2)
        let p1 = PreparedText(s1, options: opts)
        let l1 = p1.fit(width: 480)

        var s2 = StyledText()
        s2.append(
            base + "and one more appended sentence.", font: style.font(.body), style: TextRunStyle()
        )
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
        let style = TextStyle.current()
        var styled = StyledText()
        styled.append(
            String(repeating: "Swift 6.2 off-main layout engine ", count: 60),
            font: style.font(.body), style: TextRunStyle())
        let wide = TextLayoutEngine.layout(styled, width: 640, options: .init(lineSpacing: 2))
        let narrow = wide.resized(toWidth: 280)
        #expect(narrow.prepared === wide.prepared)
        #expect(narrow.lines.count > wide.lines.count)
        #expect(narrow.size.height > wide.size.height)
    }

    @Test func clippedRunsReuseUnchangedPrefixParagraphs() {
        let style = TextStyle.current()
        let opts = TextLayoutEngine.Options(lineSpacing: 2)
        func build(_ texts: [String]) -> StyledText {
            var st = StyledText()
            for (idx, t) in texts.enumerated() {
                st.paragraphs.append(
                    StyledParagraph(start: st.length, spacingBefore: idx == 0 ? 0 : 6))
                st.append(
                    idx + 1 < texts.count ? t + "\n" : t, font: style.font(.body),
                    style: TextRunStyle())
            }
            return st
        }
        let paras = (0..<12).map { "Paragraph \($0) — café note with merged run." }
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
        let style = TextStyle.current()
        let opts = TextLayoutEngine.Options(lineSpacing: 2)
        let samples = [
            "\u{FEFF}Performance analysis across documents with AVToWaVe kerning and clean wrapping.",
            "“The quick brown fox”—said the engineer—can’t beat 12:34 café naïve résumé über Straße! "
                + String(
                    repeating: "Pure ASCII words between sparse — Unicode tokens like 🧪 and café. ",
                    count: 6),
            "English prose mixing 한국어 and 日本語 words with ASCII spacing and emoji 👩🏽‍💻 flags 🇨🇦 in one paragraph.",
        ]
        for sample in samples {
            var st = StyledText()
            st.append(sample, font: style.font(.body), style: TextRunStyle())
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
        var styled = StyledText()
        let word = String(repeating: "x", count: 40) + String(repeating: " ", count: 60)
        styled.append(word + "\nnext", font: TextStyle.current().font(.body), style: TextRunStyle())
        let layout = TextLayoutEngine.layout(styled, width: 100, options: .init(lineSpacing: 0))
        let line = try #require(layout.lines.first { $0.range.contains(word.count) })
        #expect(line.range.upperBound == word.count + 1)
        #expect(line.endsWithNewline)
        // A selected hard break shows as extra width past the text.
        let rect = try #require(layout.selectionRects(for: line.range).first)
        #expect(rect.width > line.width)
    }

    @Test func longNonWrappingLineKeepsItsFullWidth() throws {
        let font = TextStyle.current().font(.body)
        let long = String(repeating: "word ", count: 1_999) + "word"
        var styled = StyledText()
        styled.append(long + "\nnext", font: font, style: TextRunStyle())
        let layout = TextLayoutEngine.layout(
            styled, width: 300, options: .init(lineSpacing: 0, wraps: false))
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

    @Test func recycledSurfacePoolDrawsCleanPixelsWithoutGhosting() throws {
        BandRasterizer.drainSurfacePool()
        let style = TextStyle.current()
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let palette = TextPalette.testPalette
        let bandRect = CGRect(x: 0, y: 0, width: 320, height: 120)

        func makeRaster(_ text: String) -> BandRaster {
            var st = StyledText()
            st.append(text, font: style.font(.body), style: TextRunStyle())
            let layout = TextLayoutEngine.layout(st, width: 300, options: .init(lineSpacing: 2))
            return BandRaster(
                content: DirectTextPrepared(layout: layout, origin: CGPoint(x: 8, y: 8)),
                palette: palette, drawsScrollableRegion: true, rect: bandRect, scale: 2,
                colorSpace: sRGB)
        }

        func readBytes(_ surface: IOSurface) -> [UInt8] {
            surface.lock(options: .readOnly, seed: nil)
            defer { surface.unlock(options: .readOnly, seed: nil) }
            let count = surface.bytesPerRow * surface.height
            return Array(
                UnsafeBufferPointer(
                    start: surface.baseAddress.assumingMemoryBound(to: UInt8.self), count: count))
        }

        // First draw dense multi-line text, then recycle the bitmap back into the pool.
        let dense = try #require(
            BandRasterizer.bitmap(
                makeRaster(String(repeating: "Dense filled text across every line. ", count: 12))))
        let recycledID = dense.surface.surfaceID
        BandRasterizer.recycle([dense])

        // Next draw short text at the exact same size: must reuse the surface and match a fresh draw byte-for-byte.
        let shortRaster = makeRaster("Hi")
        let reused = try #require(BandRasterizer.bitmap(shortRaster))
        #expect(reused.surface.surfaceID == recycledID)

        BandRasterizer.drainSurfacePool()
        let fresh = try #require(BandRasterizer.bitmap(shortRaster))
        #expect(readBytes(reused.surface) == readBytes(fresh.surface))
    }
}
