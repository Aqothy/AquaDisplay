import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import AquaText

#if canImport(AppKit)
    import AppKit
#elseif canImport(UIKit)
    import UIKit
#endif

@MainActor
struct TextFormattingAndBridgeTests {
    // MARK: - Packed Layout Invariant

    @Test func textLineRemainsPackedTo64Bytes() {
        #expect(MemoryLayout<TextLine>.stride == 64)
    }

    // MARK: - TextAlignment

    @Test func paragraphAlignmentPositionsLinesCaretsSelectionAndLinksExactly() throws {
        let font = TextTestFonts.body
        let url = try #require(URL(string: "https://example.com/aligned"))
        let width: CGFloat = 320

        for alignment: TextAlignment in [.leading, .center, .trailing] {
            var styled = StyledText()
            let linkIdx = styled.link(url)
            styled.paragraphs = [StyledParagraph(start: 0, firstLineIndent: 20, alignment: alignment)]
            styled.append("Click ", font: font)
            styled.append("here", font: font, style: TextRunStyle(isUnderlined: true, linkIndex: linkIdx))
            let layout = TextLayoutEngine.layout(styled, width: width)
            let line = try #require(layout.lines.first)

            switch alignment {
            case .leading:
                #expect(abs(line.x - 20) < 0.01)
            case .center:
                let expected = 20 + (width - 20 - line.width) / 2
                #expect(abs(line.x - expected) < 0.01)
            case .trailing:
                let expected = width - line.width
                #expect(abs(line.x - expected) < 0.01)
            case .natural, .justified:
                break
            }

            let startCaret = try #require(layout.caretRect(for: 0))
            #expect(abs(startCaret.minX - line.x) < 0.5)

            let endCaret = try #require(layout.caretRect(for: styled.length))
            #expect(abs(endCaret.minX - (line.x + line.width)) < 1.0)

            #expect(layout.offset(closestTo: CGPoint(x: line.x + 1, y: line.top + 4)) == 0)
            #expect(
                layout.offset(closestTo: CGPoint(x: line.x + line.width + 5, y: line.top + 4))
                    == styled.length)

            let linkRange = 6..<10
            let linkRect = try #require(layout.selectionRects(for: linkRange).first)
            #expect(linkRect.minX > line.x)
            #expect(linkRect.maxX <= line.x + line.width + 1)
            #expect(layout.link(at: CGPoint(x: linkRect.midX, y: linkRect.midY)) == url)
            #expect(layout.link(at: CGPoint(x: max(0, line.x - 4), y: linkRect.midY)) == nil)
        }
    }

    @Test func alignmentRespectsNonWrappingResizeAndNaturalRTL() throws {
        let font = TextTestFonts.body
        let centered = StyledText("Centered", font: font, alignment: .center)
        let narrow = TextLayoutEngine.layout(
            centered, width: 200, options: TextLayoutOptions(wraps: false))
        let wide = narrow.resized(toWidth: 400)
        let wideLine = try #require(wide.lines.first)
        let narrowLine = try #require(narrow.lines.first)
        #expect(wideLine.x > narrowLine.x + 90)

        var rtl = StyledText()
        rtl.paragraphs = [StyledParagraph(start: 0, alignment: .leading)]
        rtl.append("مرحبا بالعالم", font: font)
        let leadingRTL = TextLayoutEngine.layout(rtl, width: 400)
        #expect(try #require(leadingRTL.lines.first).x == 0)

        var naturalRTL = StyledText()
        naturalRTL.paragraphs = [StyledParagraph(start: 0, alignment: .natural)]
        naturalRTL.append("مرحبا بالعالم", font: font)
        let naturalLayout = TextLayoutEngine.layout(naturalRTL, width: 400)
        #expect(try #require(naturalLayout.lines.first).x > 200)
    }

    @Test func centeredAndTrailingAlignmentDrawLikeCoreText() throws {
        let font = TextTestFonts.body
        let text = "Aligned line 123"
        let width: CGFloat = 260
        let scale = 2
        let colors = TextTestFonts.blackColors

        for (alignment, flush): (TextAlignment, CGFloat) in [(.center, 0.5), (.trailing, 1.0)] {
            let styled = StyledText(text, font: font, alignment: alignment)
            let layout = TextLayoutEngine.layout(styled, width: width)
            let line = try #require(layout.lines.first)
            let (pxW, pxH) = (Int(ceil(width) + 8) * scale, Int(ceil(line.height) + 8) * scale)

            let ours = try TextTestRender.drawTopDown(
                layout, origin: CGPoint(x: 4, y: 4), width: pxW, height: pxH, scale: scale,
                colors: colors)

            let reference = try #require(TextTestRender.bitmapContext(width: pxW, height: pxH))
            reference.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            reference.setFillColor(colors.primary)
            let attributed = NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font.font,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String):
                        true,
                ])
            let ctLine = CTLineCreateWithAttributedString(attributed)
            let penOffset = CTLineGetPenOffsetForFlush(ctLine, flush, Double(width))
            reference.textPosition = CGPoint(
                x: 4 + penOffset, y: CGFloat(pxH / scale) - 4 - line.baseline)
            CTLineDraw(ctLine, reference)

            TextTestRender.assertPixelParity(ours, reference)
        }
    }

    // MARK: - maximumNumberOfLines & Truncation

    /// The cut line is shaped from about as much text as it shows, however much follows.
    @Test(arguments: ["The quick brown fox jumps over the lazy dog. ", "שלום עולם זה משפט ארוך למדי. "])
    func truncationShapesOnlyWhatFits(sentence: String) throws {
        let layout = TextLayoutEngine.layout(
            StyledText(String(repeating: sentence, count: 400), font: TextTestFonts.body), width: 300,
            options: TextLayoutOptions(maximumNumberOfLines: 3))
        let line = try #require(layout.lines.last)
        #expect(line.isTruncated && line.width > 200)
        #expect(line.range.count <= 300)
    }

    @Test func maximumNumberOfLinesTruncatesAndExposesIsTruncated() throws {
        let font = TextTestFonts.body
        let longText =
            "The quick brown fox jumps over the lazy dog and keeps running across the meadow."
        let styled = StyledText(longText, font: font)

        let full = TextLayoutEngine.layout(styled, width: 150)
        #expect(full.lines.count >= 4)
        #expect(!full.isTruncated)

        let limited = TextLayoutEngine.layout(
            styled, width: 150, options: TextLayoutOptions(maximumNumberOfLines: 2))
        #expect(limited.lines.count == 2)
        #expect(limited.isTruncated)
        #expect(!limited.lines[0].isTruncated)
        #expect(limited.lines[1].isTruncated)
        #expect(limited.lines[1].width <= 150 + 0.5)

        // When text fits within maximumNumberOfLines, it must not truncate.
        let generous = TextLayoutEngine.layout(
            styled, width: 150, options: TextLayoutOptions(maximumNumberOfLines: 10))
        #expect(!generous.isTruncated)
        #expect(generous.lines.count == full.lines.count)

        // Resizing wider removes truncation automatically via PreparedText reuse.
        let expanded = limited.resized(toWidth: 2_000)
        #expect(expanded.prepared === limited.prepared)
        #expect(!expanded.isTruncated)
        #expect(expanded.lines.count == 1)
    }

    @Test func truncationHandlesHardNewlinesEmptyLinesNarrowWidthsAndCustomTokens() throws {
        let font = TextTestFonts.body

        // Hard newline truncation: line 2 fits on its own but line 3 exists.
        let multi = StyledText("Line 1\nLine 2\nLine 3", font: font)
        let hardTrunc = TextLayoutEngine.layout(
            multi, width: 400, options: TextLayoutOptions(maximumNumberOfLines: 2))
        #expect(hardTrunc.isTruncated)
        #expect(hardTrunc.lines.count == 2)
        #expect(hardTrunc.lines[1].isTruncated)
        #expect(!hardTrunc.lines[1].endsWithNewline)

        // Exact line count with trailing newline does not truncate.
        let exactTwo = StyledText("Line 1\nLine 2\n", font: font)
        let exactLayout = TextLayoutEngine.layout(
            exactTwo, width: 400, options: TextLayoutOptions(maximumNumberOfLines: 2))
        #expect(!exactLayout.isTruncated)
        #expect(exactLayout.lines.count == 2)

        // Empty truncated line ("Line 1\n\nLine 3") never crashes on hit-test, caret, or selection.
        let emptySecond = StyledText("Line 1\n\nLine 3", font: font)
        let emptySecondLayout = TextLayoutEngine.layout(
            emptySecond, width: 400, options: TextLayoutOptions(maximumNumberOfLines: 2))
        #expect(emptySecondLayout.isTruncated)
        #expect(emptySecondLayout.lines.count == 2)
        _ = emptySecondLayout.caretRect(for: 7)
        _ = emptySecondLayout.offset(closestTo: CGPoint(x: 4, y: emptySecondLayout.lines[1].top + 4))
        _ = emptySecondLayout.selectionRects(for: 0..<emptySecond.length)

        // Extremely narrow width narrower than ellipsis itself never crashes.
        let narrow = TextLayoutEngine.layout(
            StyledText("Hello world", font: font), width: 4,
            options: TextLayoutOptions(maximumNumberOfLines: 1))
        #expect(narrow.isTruncated)
        #expect(narrow.lines.count == 1)
        _ = narrow.caretRect(for: 0)
        _ = narrow.caretRect(for: 11)
        _ = narrow.offset(closestTo: CGPoint(x: 2, y: 4))
        _ = narrow.selectionRects(for: 0..<11)

        // Custom truncation token and empty truncation token.
        let custom = TextLayoutEngine.layout(
            StyledText("Alpha beta gamma delta epsilon", font: font), width: 100,
            options: TextLayoutOptions(maximumNumberOfLines: 1, truncationToken: " [more]"))
        #expect(custom.isTruncated)
        #expect(custom.lines[0].width <= 100 + 0.5)

        let emptyTok = TextLayoutEngine.layout(
            StyledText("Alpha beta gamma delta epsilon", font: font), width: 100,
            options: TextLayoutOptions(maximumNumberOfLines: 1, truncationToken: ""))
        #expect(emptyTok.isTruncated)
        #expect(emptyTok.lines[0].width <= 100 + 0.5)

        // Non-wrapping single-line truncation.
        let noWrap = TextLayoutEngine.layout(
            StyledText("A single very long line that does not wrap", font: font), width: 110,
            options: TextLayoutOptions(wraps: false, maximumNumberOfLines: 1))
        #expect(noWrap.isTruncated)
        #expect(noWrap.lines.count == 1)
        #expect(noWrap.lines[0].width <= 110 + 0.5)

        // Multi-unit truncationToken on hard-break, empty, and narrow lines.
        let multiTokenOpts = TextLayoutOptions(maximumNumberOfLines: 2, truncationToken: "...")
        for sample in ["Line 1\nLine 2\nLine 3", "Line 1\n\nLine 3"] {
            let layout = TextLayoutEngine.layout(
                StyledText(sample, font: font), width: 400, options: multiTokenOpts)
            let line = try #require(layout.lines.last)
            #expect(line.isTruncated)
            for offset in 0...sample.utf16.count { _ = layout.caretRect(for: offset) }
            _ = layout.offset(closestTo: CGPoint(x: line.x + line.width, y: line.top + 4))
            _ = layout.selectionRects(for: 0..<sample.utf16.count)
        }
        let tiny = TextLayoutEngine.layout(
            StyledText("a", font: font), width: 4,
            options: TextLayoutOptions(maximumNumberOfLines: 1, truncationToken: "..."))
        _ = tiny.caretRect(for: 0)
        _ = tiny.caretRect(for: 1)
        _ = tiny.offset(closestTo: CGPoint(x: 2, y: 4))

        // Soft-wrap truncation token samples run at the cut, not hidden tail.
        let largeFont = TextFont.system(size: 32)
        var tailStyled = StyledText()
        tailStyled.append("The quick brown fox jumps over the lazy dog ", font: font)
        tailStyled.append(
            "HIDDEN LARGE TAIL", font: largeFont,
            style: TextRunStyle(color: .clear, baselineOffset: 10))
        let tailTrunc = TextLayoutEngine.layout(
            tailStyled, width: 130, options: TextLayoutOptions(maximumNumberOfLines: 1))
        let normalHeight = try #require(
            TextLayoutEngine.layout(StyledText("The quick", font: font), width: 130).lines.first
        ).height
        #expect(try #require(tailTrunc.lines.first).height == normalHeight)

        // Resizing non-wrapping aligned layout from .infinity / .greatestFiniteMagnitude.
        for unconstrained: CGFloat in [.infinity, .greatestFiniteMagnitude] {
            let unb = TextLayoutEngine.layout(
                StyledText("Centered", font: font, alignment: .center),
                width: unconstrained, options: TextLayoutOptions(wraps: false))
            let resized = unb.resized(toWidth: 200)
            #expect(try #require(resized.lines.first).x > 50)
        }
    }

    @Test func truncatedLineDrawsLikeCoreTextAndHitTestsSafely() throws {
        let font = TextTestFonts.body
        let text = "The quick brown fox jumps over the lazy dog"
        let width: CGFloat = 140
        let scale = 2
        let colors = TextTestFonts.blackColors

        let url = try #require(URL(string: "https://example.com/quick"))
        var styled = StyledText()
        let linkIdx = styled.link(url)
        styled.append("The ", font: font)
        styled.append("quick", font: font, style: TextRunStyle(isUnderlined: true, linkIndex: linkIdx))
        styled.append(" brown fox jumps over the lazy dog", font: font)

        let layout = TextLayoutEngine.layout(
            styled, width: width, options: TextLayoutOptions(maximumNumberOfLines: 1))
        let line = try #require(layout.lines.first)
        #expect(layout.isTruncated)
        #expect(line.isTruncated)

        // Verify selection, caret, and link hit-testing on the visible prefix and hidden tail.
        let quickRect = try #require(layout.selectionRects(for: 4..<9).first)
        #expect(layout.link(at: CGPoint(x: quickRect.midX, y: quickRect.midY)) == url)
        #expect(layout.link(at: CGPoint(x: line.x + line.width - 2, y: quickRect.midY)) == nil)

        // Caret and selection across every offset including the hidden tail never crash.
        for offset in 0...styled.length {
            let caret = try #require(layout.caretRect(for: offset))
            #expect(caret.minX >= line.x - 0.5)
            #expect(caret.minX <= line.x + line.width + 1)
        }
        let allRects = layout.selectionRects(for: 0..<styled.length)
        #expect(allRects.count == 1)
        #expect(abs(try #require(allRects.first).width - line.width) < 0.5)
        let tailOnly = layout.selectionRects(for: (styled.length - 3)..<styled.length)
        #expect(tailOnly.count <= 1)

        // Pixel parity against CoreText CTLineCreateTruncatedLine for plain truncated line.
        let plainLayout = TextLayoutEngine.layout(
            StyledText(text, font: font), width: width,
            options: TextLayoutOptions(maximumNumberOfLines: 1))
        let plainLine = try #require(plainLayout.lines.first)
        let (pxW, pxH) = (Int(ceil(width) + 8) * scale, Int(ceil(plainLine.height) + 8) * scale)
        let ours = try TextTestRender.drawTopDown(
            plainLayout, origin: CGPoint(x: 4, y: 4), width: pxW, height: pxH, scale: scale,
            colors: colors)

        let reference = try #require(TextTestRender.bitmapContext(width: pxW, height: pxH))
        reference.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        reference.setFillColor(colors.primary)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font.font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let fullCT = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let tokenCT = CTLineCreateWithAttributedString(
            NSAttributedString(string: "\u{2026}", attributes: attrs))
        let truncCT = try #require(CTLineCreateTruncatedLine(fullCT, Double(width), .end, tokenCT))
        reference.textPosition = CGPoint(
            x: 4, y: CGFloat(pxH / scale) - 4 - plainLine.baseline)
        CTLineDraw(truncCT, reference)

        TextTestRender.assertPixelParity(ours, reference)
    }

    @Test func rtlTruncationDoesNotCrashOnSelectionOrHitTest() throws {
        let font = TextTestFonts.body
        let rtl = StyledText("مرحبا بالعالم هذا نص عربي طويل جداً للاختبار والتأكد من القص", font: font)
        let layout = TextLayoutEngine.layout(
            rtl, width: 120, options: TextLayoutOptions(maximumNumberOfLines: 1))
        #expect(layout.isTruncated)
        let line = try #require(layout.lines.first)
        #expect(line.bidiIsRTL)
        #expect(line.width <= 120 + 0.5)
        for offset in 0...rtl.length {
            _ = layout.caretRect(for: offset)
        }
        #expect(!layout.selectionRects(for: 0..<rtl.length).isEmpty)
        #expect(!layout.selectionRects(for: 0..<5).isEmpty)
        let hit = layout.offset(closestTo: CGPoint(x: line.x + line.width / 2, y: line.top + 4))
        #expect(hit >= 0 && hit <= rtl.length)
    }

    // MARK: - tracking & baselineOffset

    @Test func trackingAndBaselineOffsetMatchCoreText() throws {
        let font = TextTestFonts.body
        let text = "Typography H2O and tracking"

        // Positive and negative tracking match CoreText width and pixels.
        let scale = 2
        let colors = TextTestFonts.blackColors
        for tracking: CGFloat in [2.5, -0.5] {
            let styled = StyledText(text, font: font, style: TextRunStyle(tracking: tracking))
            let prepared = PreparedText(styled)
            let layout = prepared.fit(width: 2_000)
            let line = try #require(layout.lines.first)

            let ctAttrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font.font,
                NSAttributedString.Key(kCTTrackingAttributeName as String): tracking,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ]
            let ctLine = CTLineCreateWithAttributedString(
                NSAttributedString(string: text, attributes: ctAttrs))
            let expectedW = CGFloat(
                CTLineGetTypographicBounds(ctLine, nil, nil, nil)
                    - CTLineGetTrailingWhitespaceWidth(ctLine))
            #expect(abs(line.width - expectedW) < 0.25)

            let (pxW, pxH) = (
                Int(ceil(layout.size.width) + 12) * scale, Int(ceil(line.height) + 8) * scale
            )
            let ours = try TextTestRender.drawTopDown(
                layout, origin: CGPoint(x: 4, y: 4), width: pxW, height: pxH, scale: scale,
                colors: colors)
            let reference = try #require(TextTestRender.bitmapContext(width: pxW, height: pxH))
            reference.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            reference.setFillColor(colors.primary)
            reference.textPosition = CGPoint(x: 4, y: CGFloat(pxH / scale) - 4 - line.baseline)
            CTLineDraw(ctLine, reference)
            TextTestRender.assertPixelParity(ours, reference)
        }

        // Baseline offset raises superscript, grows line height to avoid clipping, and shifts underline.
        var mixed = StyledText()
        mixed.append("E = mc", font: font, style: TextRunStyle(isUnderlined: true))
        mixed.append(
            "2", font: font, style: TextRunStyle(isUnderlined: true, baselineOffset: 6))
        let mixedLayout = TextLayoutEngine.layout(mixed, width: 400)
        let mixedLine = try #require(mixedLayout.lines.first)
        let plainLayout = TextLayoutEngine.layout(StyledText("E = mc2", font: font), width: 400)
        let plainLine = try #require(plainLayout.lines.first)
        #expect(mixedLine.height > plainLine.height)

        let decs = mixedLayout.decorations
        #expect(decs.count == 2)
        #expect(decs[1].rect.minY < decs[0].rect.minY - 5)

        // Pixel parity for mixed baselineOffset against CoreText.
        let (pxW, pxH) = (
            Int(ceil(mixedLayout.size.width) + 12) * scale,
            Int(ceil(mixedLine.height) + 8) * scale
        )
        var noUnderline = StyledText()
        noUnderline.append("E = mc", font: font)
        noUnderline.append("2", font: font, style: TextRunStyle(baselineOffset: 6))
        let noUnderlineLayout = TextLayoutEngine.layout(noUnderline, width: 400)
        let noUnderlineLine = try #require(noUnderlineLayout.lines.first)
        let ours = try TextTestRender.drawTopDown(
            noUnderlineLayout, origin: CGPoint(x: 4, y: 4), width: pxW, height: pxH, scale: scale,
            colors: colors)
        let reference = try #require(TextTestRender.bitmapContext(width: pxW, height: pxH))
        reference.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        reference.setFillColor(colors.primary)
        let refAttr = NSMutableAttributedString(
            string: "E = mc2",
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font.font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ])
        refAttr.addAttribute(
            NSAttributedString.Key(kCTBaselineOffsetAttributeName as String),
            value: 6.0, range: NSRange(location: 6, length: 1))
        let refCT = CTLineCreateWithAttributedString(refAttr)
        reference.textPosition = CGPoint(x: 4, y: CGFloat(pxH / scale) - 4 - noUnderlineLine.baseline)
        CTLineDraw(refCT, reference)
        TextTestRender.assertPixelParity(ours, reference)
    }

    @Test func justifiedAlignmentStretchesWrappedLinesLikeCoreTextAndHitTestsAccurately() throws {
        let font = TextTestFonts.body
        let url = try #require(URL(string: "https://example.com/justified"))
        let width: CGFloat = 220

        var styled = StyledText()
        let linkIdx = styled.link(url)
        styled.paragraphs = [StyledParagraph(start: 0, alignment: .justified)]
        styled.append("Swift layout ", font: font)
        styled.append("engine", font: font, style: TextRunStyle(isUnderlined: true, linkIndex: linkIdx))
        styled.append(" stretches wrapped lines cleanly across the full column width.\nFinal.", font: font)

        let layout = TextLayoutEngine.layout(styled, width: width)
        #expect(layout.lines.count >= 3)
        // Wrapped non-final lines are justified to the full width; hard-break and final lines are not.
        #expect(layout.lines[0].isJustified)
        #expect(abs(layout.lines[0].width - width) < 0.01)
        #expect(layout.lines[0].x == 0)
        #expect(!layout.lines[layout.lines.count - 2].isJustified)
        #expect(layout.lines[layout.lines.count - 2].endsWithNewline)
        #expect(!layout.lines[layout.lines.count - 1].isJustified)

        // Link hit-testing on justified line uses the stretched glyph positions.
        let linkRange = 13..<19
        let linkRect = try #require(layout.selectionRects(for: linkRange).first)
        #expect(layout.link(at: CGPoint(x: linkRect.midX, y: linkRect.midY)) == url)
        #expect(layout.link(at: CGPoint(x: 2, y: linkRect.midY)) == nil)

        // CoreText pixel parity on the first justified line (plain text without underline).
        let plainText =
            "Swift layout engine stretches wrapped lines cleanly across the full column width."
        let plainJustified = TextLayoutEngine.layout(
            StyledText(plainText, font: font, alignment: .justified), width: width)
        let firstLine = try #require(plainJustified.lines.first)
        #expect(firstLine.isJustified)

        let scale = 2
        let colors = TextTestFonts.blackColors
        let (pxW, pxH) = (Int(ceil(width) + 8) * scale, Int(ceil(firstLine.height) + 8) * scale)
        let singleLineLayout = TextLayout(
            prepared: plainJustified.prepared, availableWidth: width,
            size: CGSize(width: width, height: firstLine.height), lines: [firstLine])
        let ours = try TextTestRender.drawTopDown(
            singleLineLayout, origin: CGPoint(x: 4, y: 4), width: pxW, height: pxH, scale: scale,
            colors: colors)

        let reference = try #require(TextTestRender.bitmapContext(width: pxW, height: pxH))
        reference.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        reference.setFillColor(colors.primary)
        let sub = (plainText as NSString).substring(
            with: NSRange(location: firstLine.range.lowerBound, length: firstLine.range.count))
        let baseCT = CTLineCreateWithAttributedString(
            NSAttributedString(
                string: sub,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font.font,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String):
                        true,
                ]))
        let justCT = try #require(CTLineCreateJustifiedLine(baseCT, 1.0, Double(width)))
        reference.textPosition = CGPoint(
            x: 4, y: CGFloat(pxH / scale) - 4 - firstLine.baseline)
        CTLineDraw(justCT, reference)
        TextTestRender.assertPixelParity(ours, reference)
    }

    @Test func bridgedDynamicSystemColorsAdaptBetweenLightAndDarkOffMain() async throws {
        let font = TextTestFonts.body
        let bridged: StyledText = await Task.detached {
            #if canImport(AppKit)
                let labelColor: Any = NSColor.labelColor
                let staticColor: Any = NSColor(srgbRed: 0.9, green: 0.1, blue: 0.2, alpha: 1)
            #else
                let labelColor: Any = UIColor.label
                let staticColor: Any = UIColor(red: 0.9, green: 0.1, blue: 0.2, alpha: 1)
            #endif
            let para = NSMutableParagraphStyle()
            para.alignment = .justified
            let attr = NSMutableAttributedString()
            attr.append(
                NSAttributedString(
                    string: "Adaptive ",
                    attributes: [.foregroundColor: labelColor, .paragraphStyle: para]))
            attr.append(
                NSAttributedString(
                    string: "Static",
                    attributes: [.foregroundColor: staticColor, .paragraphStyle: para]))
            return StyledText(attributedString: attr, defaultFont: font)
        }.value

        #expect(bridged.paragraphs.first?.alignment == .justified)
        #expect(bridged.runs.count == 2)

        let dynamicColor = bridged.runs[0].style.color
        if case .dynamic(let light, let dark) = dynamicColor {
            #expect(light.red < 0.2 && light.green < 0.2 && light.blue < 0.2)
            #expect(dark.red > 0.8 && dark.green > 0.8 && dark.blue > 0.8)
        } else {
            Issue.record("Expected dynamic TextColor for system label color")
        }

        let resolvedLight = try #require(TextColorMap.lightFallback.resolve(dynamicColor))
        let resolvedDark = try #require(TextColorMap.darkFallback.resolve(dynamicColor))
        #expect(resolvedLight.components?[0] ?? 1 < 0.2)
        #expect(resolvedDark.components?[0] ?? 0 > 0.8)

        if case .rgba = bridged.runs[1].style.color {
            // Static colors stay compact .rgba instead of .dynamic.
        } else {
            Issue.record("Expected static .rgba TextColor for non-dynamic color")
        }
    }

    // MARK: - NSAttributedString & AttributedString Bridges

    @Test func nsAttributedStringBridgeMapsAllStandardAttributes() throws {
        let defaultFont = TextTestFonts.body
        let boldFont = defaultFont.with(bold: true, italic: false)
        let url = try #require(URL(string: "https://example.com/bridge"))

        let result = NSMutableAttributedString()

        let para0 = NSMutableParagraphStyle()
        para0.alignment = .center
        para0.paragraphSpacing = 10
        result.append(
            NSAttributedString(
                string: "Title\n",
                attributes: [
                    .font: boldFont.font,
                    .paragraphStyle: para0,
                    .tracking: 1.5,
                ]))

        let para1 = NSMutableParagraphStyle()
        para1.alignment = .right
        para1.firstLineHeadIndent = 12
        para1.headIndent = 6
        para1.paragraphSpacingBefore = 4
        para1.defaultTabInterval = 36

        #if canImport(AppKit)
            let fg: Any = NSColor(srgbRed: 0.2, green: 0.4, blue: 0.8, alpha: 1)
            let bg: Any = NSColor(srgbRed: 1, green: 1, blue: 0, alpha: 0.5)
        #else
            let fg: Any = UIColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
            let bg: Any = UIColor(red: 1, green: 1, blue: 0, alpha: 0.5)
        #endif

        result.append(
            NSAttributedString(
                string: "Link",
                attributes: [
                    .foregroundColor: fg,
                    .backgroundColor: bg,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .link: url,
                    .baselineOffset: 3.0,
                    .paragraphStyle: para1,
                ]))
        result.append(
            NSAttributedString(
                string: " plain",
                attributes: [
                    .paragraphStyle: para1
                ]))

        let styled = StyledText(
            attributedString: result, defaultFont: defaultFont, defaultColor: .secondary)

        #expect(styled.text == "Title\nLink plain")
        #expect(styled.links == [url])
        #expect(styled.paragraphs.count == 2)
        #expect(styled.paragraphs[0].alignment == .center)
        #expect(styled.paragraphs[1].start == 6)
        #expect(styled.paragraphs[1].alignment == .trailing)
        #expect(styled.paragraphs[1].firstLineIndent == 12)
        #expect(styled.paragraphs[1].headIndent == 6)
        #expect(styled.paragraphs[1].spacingBefore == 14)

        #expect(styled.runs.count == 3)
        #expect(styled.runs[0].font == boldFont)
        #expect(styled.runs[0].style.color == .secondary)
        #expect(styled.runs[0].style.tracking == 1.5)

        let linkRun = styled.runs[1]
        #expect(linkRun.font == defaultFont)
        #expect(linkRun.style.isUnderlined)
        #expect(linkRun.style.isStruck)
        #expect(linkRun.style.linkIndex == 0)
        #expect(linkRun.style.baselineOffset == 3.0)
        #expect(linkRun.style.backgroundCornerRadius == 0)
        #expect(linkRun.style.backgroundInsets == .zero)
        #expect(linkRun.tabInterval == 36)
        if case .rgba(let r, let g, let b, let a) = linkRun.style.color {
            #expect(abs(r - 0.2) < 0.02)
            #expect(abs(g - 0.4) < 0.02)
            #expect(abs(b - 0.8) < 0.02)
            #expect(abs(a - 1.0) < 0.02)
        } else {
            Issue.record("Expected RGBA foreground color")
        }
        #expect(linkRun.style.backgroundColor != nil)

        #expect(styled.runs[2].style.color == .secondary)
    }

    @Test func swiftAttributedStringBridgeMapsMarkdownIntentsAndLinks() throws {
        let defaultFont = TextTestFonts.body
        let md = try AttributedString(
            markdown: "**Bold** *Italic* ~~Gone~~ [Site](https://example.com)")
        let styled = StyledText(attributedString: md, defaultFont: defaultFont)

        #expect(styled.text == "Bold Italic Gone Site")
        #expect(styled.links == [try #require(URL(string: "https://example.com"))])
        #expect(styled.runs.contains { $0.font == defaultFont.with(bold: true, italic: false) })
        #expect(styled.runs.contains { $0.font == defaultFont.with(bold: false, italic: true) })
        #expect(styled.runs.contains { $0.style.isStruck })
        #expect(styled.runs.contains { $0.style.linkIndex == 0 })
    }

    /// Colors that sRGB has stay exactly what they were, and others keep what sRGB would cut off.
    @Test func attributedColorsKeepTheirGamut() throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        func bridged(_ color: CGColor) throws -> CGColor {
            let attributed = NSAttributedString(
                string: "x", attributes: [NSAttributedString.Key(kCTForegroundColorAttributeName as String): color])
            let style = try #require(StyledText(attributedString: attributed, defaultFont: TextTestFonts.body).runs.first).style
            return try #require(TextColorMap.lightFallback.resolve(style.color))
        }
        for red in stride(from: 0, through: 1, by: 0.05) {
            let color = CGColor(srgbRed: red, green: 0.3, blue: 1 - red, alpha: 0.7)
            for (a, b) in zip(try #require(try bridged(color).components), try #require(color.components)) {
                #expect(Float(a) == Float(b))
            }
            let wide = try #require(CGColor(colorSpace: p3, components: [red, 1, 1 - red, 1]))
            let back = try #require(try bridged(wide).converted(to: p3, intent: .defaultIntent, options: nil))
            for (a, b) in zip(try #require(back.components), try #require(wide.components)) { #expect(abs(a - b) < 0.002) }
        }
    }
}
