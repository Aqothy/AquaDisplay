public import CoreGraphics
import CoreText
import Foundation

/// Core Graphics renderer for ``TextLayout``.
public enum TextRenderer {
    private static let slicedLineMinimumLength = 256
    private static let sliceMargin = 8

    /// Draws the lines of `layout` that intersect `clip` into a top-down Core Graphics context.
    ///
    /// Pass a flipped (top-down) `CGContext` where `y` increases downward. Only lines that can paint
    /// inside `clip` are shaped and painted. Pure-ASCII prose lines without ligatures or inline
    /// decorations bypass Core Text line shaping and draw glyphs directly from cached glyph widths.
    ///
    /// - Parameters:
    ///   - layout: The laid-out text to paint.
    ///   - origin: Top-left point of `layout` in `context`'s coordinate space.
    ///   - clip: Visible rectangle in `context`'s coordinate space used to cull offscreen lines
    ///     and horizontally slice wide monospaced code lines.
    ///   - colors: Palette used to resolve semantic and dynamic ``TextColor`` values.
    ///   - context: A top-down Core Graphics context to draw into.
    ///   - isBlank: Whether nothing is drawn yet where the text goes. Translucent text then draws as fast as
    ///     opaque text, and no darker where letters touch, but would cut holes into anything beneath it.
    public static func draw(
        _ layout: TextLayout, at origin: CGPoint, clip: CGRect, colors: any TextColorResolving,
        in context: CGContext, isBlank: Bool = false
    ) {
        let local = clip.offsetBy(dx: -origin.x, dy: -origin.y)
        let overhang = layout.prepared.overhang
        let visibleIndices = layout.lineIndices(
            overlapping: local.minY - overhang.below, local.maxY + overhang.above)
        guard !visibleIndices.isEmpty else { return }

        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        // Lines can reach into each other, so one decoration is beneath them all.
        let isBlank = isBlank && !layout.lines[visibleIndices].contains(where: \.hasInlineDecorations)

        let prepared = layout.prepared
        let ns = prepared.text as NSString
        let runs = prepared.runs
        var shaper = LineShaper(layout, colors: colors)
        defer { shaper.finish() }
        for lineIndex in visibleIndices {
            let line = layout.lines[lineIndex]
            let paraModel =
                prepared.paragraphs.indices.contains(line.paragraphIndex)
                ? prepared.paragraphs[line.paragraphIndex] : nil

            // Only the columns in view of a line that is very wide, such as minified JSON.
            var (range, x) = (line.range, line.x)
            if line.columnWidth > 0, !line.hasInlineDecorations, range.count > Self.slicedLineMinimumLength {
                func column(at x: CGFloat) -> Int { Int(min(max(0, (x - line.x) / line.columnWidth), CGFloat(range.count))) }
                let first = max(0, column(at: local.minX) - Self.sliceMargin)
                let end = min(range.count, column(at: local.maxX) + Self.sliceMargin)
                guard first < end else { continue }
                x += CGFloat(first) * line.columnWidth
                range = (range.lowerBound + first)..<(range.lowerBound + end)
            }

            if let paraModel, !paraModel.hasBiDiUnits, !line.bidiIsRTL,
                !line.isTruncated, !line.isJustified,
                !range.isEmpty,
                drawFastASCIIProseLine(
                    ns: ns, range: range, originX: x, tabOriginX: line.x,
                    baseline: line.baseline, runs: runs, clip: local, colors: colors, isBlank: isBlank, in: context)
            {
                continue
            }

            let ctLine =
                range == line.range
                ? shaper.shape(line, includeStyleIndex: line.hasInlineDecorations).line
                : CTLineCreateWithAttributedString(StyledText.attributedSlice(of: ns, range: range, runs: runs, colors: colors))

            var (decorations, attachments): ([TextDecoration], [PlacedTextAttachment]) = ([], [])
            if line.hasInlineDecorations {
                appendInlineDecorations(
                    of: ctLine, runs: runs, lineX: line.x, baseline: line.baseline,
                    isRTL: line.bidiIsRTL, into: &decorations, attachments: &attachments)
            }
            draw(
                decorations,
                around: {
                    // Keep fractional baseline in textPosition rather than CTM so sbix bitmap emoji snap identically
                    // to Core Text.
                    let color = runs[StyledRun.firstIndex(endingAfter: line.range.lowerBound, in: runs)...].first?.style.color
                    context.setFillColor(color.flatMap(colors.resolve) ?? CGColor(gray: 0, alpha: 0))
                    drawCTLine(ctLine, x: x, baseline: line.baseline, isBlank: isBlank, in: context)
                    draw(attachments, runs: runs, clip: local, colors: colors, in: context)
                }, clip: local, colors: colors, in: context)
        }

        context.restoreGState()
    }

    private static func draw(
        _ attachments: [PlacedTextAttachment], runs: [StyledRun], clip: CGRect, colors: any TextColorResolving, in context: CGContext
    ) {
        for placed in attachments where placed.frame.intersects(clip) {
            guard let content = placed.attachment.content as? any TextAttachmentDrawing,
                let color = colors.resolve(runs[StyledRun.firstIndex(endingAfter: placed.offset, in: runs)].style.color)
            else { continue }
            context.saveGState()
            content.draw(in: placed.frame, of: context, color: color, colors: colors)
            context.restoreGState()
        }
    }

    private static func drawCTLine(
        _ ctLine: CTLine, x: CGFloat, baseline: CGFloat, isBlank: Bool, in context: CGContext
    ) {
        context.saveGState()
        if isBlank, !hasColorGlyphs(ctLine) { context.setBlendMode(.copy) }
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: x, y: -baseline)
        CTLineDraw(ctLine, context)
        context.restoreGState()
    }

    // Replacing what is beneath translucent glyphs takes half as long as mixing them with it. Color glyphs are pictures,
    // whose empty corners would replace it too.
    private static func hasColorGlyphs(_ font: CTFont) -> Bool {
        CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
    }

    private static func hasColorGlyphs(_ ctLine: CTLine) -> Bool {
        (CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []).contains { run in
            let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as CFTypeRef?
            guard let font, CFGetTypeID(font) == CTFontGetTypeID() else { return true }
            return hasColorGlyphs(unsafeDowncast(font, to: CTFont.self))
        }
    }

    // Pure-ASCII lines without ligatures draw their glyphs straight from the width table: the same glyphs and
    // positions as CTLineDraw without shaping the line (1.6-2.3x faster bands on E-cores).
    private static func drawFastASCIIProseLine(
        ns: NSString, range: Range<Int>, originX: CGFloat, tabOriginX: CGFloat, baseline: CGFloat,
        runs: [StyledRun], clip: CGRect, colors: any TextColorResolving, isBlank: Bool, in context: CGContext
    ) -> Bool {
        var lineEnd = range.upperBound
        while lineEnd > range.lowerBound {
            let u = ns.character(at: lineEnd - 1)
            if u == 0x0A || u == 0x0D { lineEnd -= 1 } else { break }
        }
        let lineStart = range.lowerBound
        let len = lineEnd - lineStart

        let lo = StyledRun.firstIndex(endingAfter: lineStart, in: runs)
        guard lo < runs.count else { return false }

        var units = [UInt16](repeating: 0, count: len)
        ns.getCharacters(&units, range: NSRange(location: lineStart, length: len))

        struct DrawRun {
            let start: Int
            let end: Int
            let kerningEnd: Int
            let table: FontWidthTable
            let style: TextRunStyle
            let hasDecorations: Bool
        }
        let lineTabInterval = runs[lo].tabInterval
        var drawRuns: [DrawRun] = []
        var rIdx = lo
        while rIdx < runs.count, runs[rIdx].range.lowerBound < range.upperBound {
            let run = runs[rIdx]
            defer { rIdx += 1 }
            let hasDecorations = run.style.backgroundColor != nil || run.style.isUnderlined || run.style.isStruck
            // The line break counts too: a background shows beside it.
            guard run.style.tracking == 0, run.style.baselineOffset == 0,
                !hasDecorations || min(run.range.upperBound, range.upperBound) <= lineEnd
            else { return false }
            let s = max(lineStart, run.range.lowerBound) - lineStart
            let e = min(lineEnd, run.range.upperBound) - lineStart
            guard s < e else { continue }
            let tbl = FontWidthTable.table(for: run.font)
            guard !tbl.hasASCIILigatures else { return false }
            for i in s..<e {
                let u = units[i]
                if u == 0x09 {
                    // Core Text sets a tab apart, with a background of its own.
                    guard lineTabInterval > 0, run.tabInterval == lineTabInterval, !hasDecorations else {
                        return false
                    }
                    continue
                }
                if u < 0x20 || u >= 0x7F { return false }
                if u > 0x20, tbl.asciiGlyphs[Int(u)] == 0 { return false }
                if u == 0x3A, i > 0, i + 1 < len,
                    FontWidthTable.raisesColon(Int(units[i - 1])), FontWidthTable.raisesColon(Int(units[i + 1]))
                {
                    return false
                }
            }
            let kerningEnd =
                tbl.hasASCIIKerning
                ? min(len, StyledRun.kerningRange(ofRunAt: rIdx, in: runs).upperBound - lineStart) : 0
            drawRuns.append(
                DrawRun(
                    start: s, end: e, kerningEnd: kerningEnd, table: tbl, style: run.style, hasDecorations: hasDecorations))
        }
        guard !drawRuns.isEmpty else { return true }

        var x = originX
        let negBaseline = -baseline
        var glyphs: [CGGlyph] = []
        var positions: [CGPoint] = []
        glyphs.reserveCapacity(len)
        positions.reserveCapacity(len)
        var glyphEnds: [Int] = []
        var decorations: [TextDecoration] = []
        for dr in drawRuns {
            let tbl = dr.table
            let startX = x
            let isVisible = dr.style.color != .clear
            for i in dr.start..<dr.end {
                let b = Int(units[i])
                if b == 0x09 {
                    x =
                        tabOriginX
                        + FontWidthTable.nextTabX(
                            after: x - tabOriginX, tabInterval: lineTabInterval)
                    continue
                }
                if isVisible, b > 0x20 {
                    glyphs.append(tbl.asciiGlyphs[b])
                    positions.append(CGPoint(x: x, y: negBaseline))
                }
                var adv = CGFloat(tbl.asciiWidths[b])
                if i + 1 < dr.kerningEnd {
                    let next = Int(units[i + 1])
                    if next >= 0x20 {
                        adv += CGFloat(tbl.asciiKern[FontWidthTable.kernIndex(b, next)])
                    }
                }
                x += adv
            }
            glyphEnds.append(glyphs.count)
            if dr.hasDecorations {
                appendDecorations(
                    of: dr.style, font: tbl.font, ascent: CGFloat(tbl.baseMetrics.ascent),
                    descent: CGFloat(tbl.baseMetrics.descent), x: startX, width: x - startX, baseline: baseline,
                    into: &decorations)
            }
        }
        func drawGlyphs() {
            context.saveGState()
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            glyphs.withUnsafeBufferPointer { glyphs in
                positions.withUnsafeBufferPointer { positions in
                    var start = 0
                    for (dr, end) in zip(drawRuns, glyphEnds) {
                        defer { start = end }
                        guard start < end, let color = colors.resolve(dr.style.color),
                            let glyph = glyphs.baseAddress, let position = positions.baseAddress
                        else { continue }
                        context.setFillColor(color)
                        if isBlank { context.setBlendMode(hasColorGlyphs(dr.table.font) ? .normal : .copy) }
                        CTFontDrawGlyphs(dr.table.font, glyph + start, position + start, end - start, context)
                    }
                }
            }
            context.restoreGState()
        }
        draw(decorations, around: drawGlyphs, clip: clip, colors: colors, in: context)
        return true
    }

    static func appendInlineDecorations(
        of ctLine: CTLine, runs: [StyledRun], lineX: CGFloat, baseline: CGFloat, isRTL: Bool,
        into out: inout [TextDecoration], attachments: inout [PlacedTextAttachment]
    ) {
        let fontKey = kCTFontAttributeName as String
        var runX = TextLayoutEngine.visualStartX(of: ctLine, lineX: lineX, isRTL: isRTL)
        for run in (CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []) {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let runWidth = CGFloat(
                CTRunGetTypographicBounds(
                    run, CFRange(location: 0, length: 0), &ascent, &descent, nil))
            let start = runX
            runX += runWidth
            let attrs = CTRunGetAttributes(run) as NSDictionary
            guard let styleIdx = (attrs[StyledText.styleKey.rawValue] as? NSNumber)?.intValue,
                runs.indices.contains(styleIdx)
            else { continue }
            let style = runs[styleIdx].style
            if let attachment = style.attachment {
                let (size, isRTL) = (attachment.size, CTRunGetStatus(run).contains(.rightToLeft))
                attachments.append(
                    PlacedTextAttachment(
                        attachment: attachment,
                        // Tracking adds space after it.
                        frame: CGRect(
                            x: isRTL ? runX - size.width : start,
                            y: baseline - style.baselineOffset + attachment.descent - size.height,
                            width: size.width, height: size.height),
                        offset: runs[styleIdx].range.lowerBound))
            }
            guard style.backgroundColor != nil || style.isUnderlined || style.isStruck else {
                continue
            }
            guard let fontValue = attrs[fontKey] as CFTypeRef?,
                CFGetTypeID(fontValue) == CTFontGetTypeID()
            else {
                continue
            }
            let ctFont = unsafeDowncast(fontValue, to: CTFont.self)
            let runBaseline = baseline - style.baselineOffset
            appendDecorations(
                of: style, font: ctFont, ascent: ascent, descent: descent, x: start, width: runWidth, baseline: runBaseline,
                into: &out)
        }
    }

    /// The background, underline, and strikethrough of `width` points of text.
    private static func appendDecorations(
        of style: TextRunStyle, font: CTFont, ascent: CGFloat, descent: CGFloat, x: CGFloat, width: CGFloat,
        baseline: CGFloat, into out: inout [TextDecoration]
    ) {
        if let bgColor = style.backgroundColor {
            let insets = style.backgroundInsets
            out.append(
                TextDecoration(
                    kind: .background(cornerRadius: style.backgroundCornerRadius),
                    rect: CGRect(
                        x: x - insets.horizontal, y: baseline - ascent - insets.vertical,
                        width: width + insets.horizontal * 2, height: ascent + descent + insets.vertical * 2),
                    color: bgColor))
        }
        let thickness = max(1, CTFontGetUnderlineThickness(font))
        if style.isUnderlined {
            let y = baseline - CTFontGetUnderlinePosition(font)
            out.append(
                TextDecoration(
                    kind: .underline, rect: CGRect(x: x, y: y, width: width, height: thickness), color: style.color))
        }
        if style.isStruck {
            let y = baseline - CTFontGetXHeight(font) / 2 - thickness / 2
            out.append(
                TextDecoration(
                    kind: .strikethrough, rect: CGRect(x: x, y: y, width: width, height: thickness), color: style.color))
        }
    }

    /// Draws a line's text by `draw`, with its backgrounds behind and its other decorations over it.
    private static func draw(
        _ decorations: [TextDecoration], around draw: () -> Void, clip: CGRect, colors: any TextColorResolving,
        in context: CGContext
    ) {
        let visible = decorations.filter { $0.rect.intersects(clip) }
        for decoration in visible where decoration.isBehindText { drawDecoration(decoration, colors: colors, in: context) }
        draw()
        for decoration in visible where !decoration.isBehindText { drawDecoration(decoration, colors: colors, in: context) }
    }

    private static func drawDecoration(
        _ decoration: TextDecoration, colors: any TextColorResolving, in context: CGContext
    ) {
        guard let color = decoration.color.flatMap(colors.resolve) else { return }
        switch decoration.kind {
        case .background(let radius):
            context.setFillColor(color)
            if radius > 0 {
                context.addPath(
                    CGPath(
                        roundedRect: decoration.rect, cornerWidth: radius, cornerHeight: radius,
                        transform: nil))
                context.fillPath()
            } else {
                context.fill(decoration.rect)
            }
        case .underline, .strikethrough:
            context.setFillColor(color)
            context.fill(decoration.rect)
        }
    }
}
