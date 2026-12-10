public import CoreGraphics
import CoreText
import Foundation

/// Core Graphics renderer for ``TextLayout``.
public enum TextRenderer {
    /// Untabbed ASCII code lines longer than this are drawn in horizontal slices.
    private static let slicedLineMinimumLength = 256
    /// Columns drawn past each side of the clip, as points and as a multiple of the advance,
    /// whichever is more, so glyphs overhanging the edge are drawn whole.
    private static let sliceMarginPoints: CGFloat = 64
    private static let sliceMarginAdvances: CGFloat = 8

    /// Draws the lines of `layout` that intersect `clip` into a top-down Core Graphics context.
    ///
    /// Pass a flipped (top-down) `CGContext` where `y` increases downward. Only lines overlapping
    /// `clip` are shaped and painted. Pure-ASCII prose lines without ligatures or inline
    /// decorations bypass Core Text line shaping and draw glyphs directly from cached glyph widths.
    ///
    /// - Parameters:
    ///   - layout: The laid-out text to paint.
    ///   - origin: Top-left point of `layout` in `context`'s coordinate space.
    ///   - clip: Visible rectangle in `context`'s coordinate space used to cull offscreen lines
    ///     and horizontally slice wide monospaced code lines.
    ///   - colors: Palette used to resolve semantic and dynamic ``TextColor`` values.
    ///   - context: A top-down Core Graphics context to draw into.
    public static func draw(
        _ layout: TextLayout, at origin: CGPoint, clip: CGRect, colors: any TextColorResolving,
        in context: CGContext
    ) {
        let local = clip.offsetBy(dx: -origin.x, dy: -origin.y)
        let visibleIndices = layout.lineIndices(overlapping: local.minY, local.maxY)
        guard !visibleIndices.isEmpty else { return }

        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)

        let prepared = layout.prepared
        let ns = prepared.text as NSString
        let runs = prepared.runs
        var cachedFont: CTFont?
        var cachedTable: FontWidthTable?
        func tableFor(_ font: CTFont) -> FontWidthTable {
            if let cf = cachedFont, let ct = cachedTable, cf === font || CFEqual(cf, font) {
                return ct
            }
            let t = FontWidthTable.table(for: font)
            cachedFont = font
            cachedTable = t
            return t
        }

        for lineIndex in visibleIndices {
            let line = layout.lines[lineIndex]
            let paraModel =
                prepared.paragraphs.indices.contains(line.paragraphIndex)
                ? prepared.paragraphs[line.paragraphIndex] : nil

            if !line.hasInlineDecorations, isFullyTransparent(range: line.range, runs: runs) {
                continue
            }

            // Horizontally slice very wide untabbed ASCII code lines (e.g. minified JSON)
            // so only the visible columns are shaped and drawn by Core Text.
            if let byteRange = line.fastASCIIByteRange, !line.hasTabs, byteRange.count > Self.slicedLineMinimumLength,
                let table = prepared.codeFontTable, table.uniformASCIIAdvance > 0
            {
                let adv = table.uniformASCIIAdvance
                let margin = max(Self.sliceMarginPoints, adv * Self.sliceMarginAdvances)
                let rawFirst = floor((local.minX - line.x - margin) / adv)
                let rawLast = ceil((local.maxX - line.x + margin) / adv)
                let maxCol = Double(byteRange.count)
                let firstCol =
                    rawFirst.isFinite ? Int(min(maxCol, max(0, rawFirst))) : (rawFirst < 0 ? 0 : byteRange.count)
                let lastCol =
                    rawLast.isFinite ? Int(min(maxCol, max(0, rawLast))) : (rawLast > 0 ? byteRange.count : 0)
                guard firstCol < lastCol else { continue }
                let sliceRange =
                    (line.range.lowerBound + firstCol)..<(line.range.lowerBound + lastCol)
                let attr = StyledText.attributedSlice(
                    of: ns, range: sliceRange, runs: runs, colors: colors)
                let ctLine = CTLineCreateWithAttributedString(attr)
                context.saveGState()
                context.scaleBy(x: 1, y: -1)
                context.textMatrix = .identity
                context.textPosition = CGPoint(
                    x: line.x + CGFloat(firstCol) * adv, y: -line.baseline)
                CTLineDraw(ctLine, context)
                context.restoreGState()
                continue
            }

            if let paraModel, !paraModel.hasBiDiUnits, !line.bidiIsRTL,
                !line.hasTabs, !line.isTruncated, !line.isJustified,
                !line.range.isEmpty, line.range.count <= 1_024,
                drawFastASCIIProseLine(
                    ns: ns, line: line, runs: runs, colors: colors, tableFor: tableFor,
                    in: context)
            {
                continue
            }

            let ctLine = TextLayoutEngine.shapedCTLine(
                for: prepared, line: line, layoutWidth: layout.availableWidth,
                colors: colors, includeStyleIndex: line.hasInlineDecorations)

            var inlineDecorations: [TextDecoration] = []
            if line.hasInlineDecorations {
                appendInlineDecorations(
                    of: ctLine, runs: runs, lineX: line.x, baseline: line.baseline,
                    into: &inlineDecorations)
                for dec in inlineDecorations where dec.isBehindText && dec.rect.intersects(local) {
                    drawDecoration(dec, colors: colors, in: context)
                }
            }

            // Keep fractional baseline in textPosition rather than CTM so sbix bitmap emoji snap identically to Core Text.
            context.saveGState()
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: line.x, y: -line.baseline)
            CTLineDraw(ctLine, context)
            context.restoreGState()

            if !inlineDecorations.isEmpty {
                for dec in inlineDecorations where !dec.isBehindText && dec.rect.intersects(local) {
                    drawDecoration(dec, colors: colors, in: context)
                }
            }
        }

        context.restoreGState()
    }

    private static func isFullyTransparent(range: Range<Int>, runs: [StyledRun]) -> Bool {
        guard !range.isEmpty, !runs.isEmpty else { return false }
        var low = 0
        var high = runs.count
        while low < high {
            let mid = (low + high) / 2
            if runs[mid].range.upperBound <= range.lowerBound { low = mid + 1 } else { high = mid }
        }
        guard low < runs.count else { return false }
        var idx = low
        var sawAny = false
        while idx < runs.count, runs[idx].range.lowerBound < range.upperBound {
            if runs[idx].style.color != .clear { return false }
            sawAny = true
            idx += 1
        }
        return sawAny
    }

    // Pure-ASCII lines without ligatures draw their glyphs straight from the width table: the same glyphs and
    // positions as CTLineDraw without shaping the line (1.6-2.3x faster bands on E-cores).
    private static func drawFastASCIIProseLine(
        ns: NSString, line: TextLine, runs: [StyledRun], colors: any TextColorResolving,
        tableFor: (CTFont) -> FontWidthTable, in context: CGContext
    ) -> Bool {
        var lineEnd = line.range.upperBound
        while lineEnd > line.range.lowerBound && ns.character(at: lineEnd - 1) == 0x0A {
            lineEnd -= 1
        }
        let lineStart = line.range.lowerBound
        let len = lineEnd - lineStart
        guard len > 0 else { return true }

        var lo = 0
        var hi = runs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if runs[mid].range.upperBound <= lineStart { lo = mid + 1 } else { hi = mid }
        }
        guard lo < runs.count else { return false }

        var units = [UInt16](repeating: 0, count: len)
        ns.getCharacters(&units, range: NSRange(location: lineStart, length: len))

        struct DrawRun {
            let start: Int
            let end: Int
            let table: FontWidthTable
            let color: CGColor?
        }
        var drawRuns: [DrawRun] = []
        var rIdx = lo
        while rIdx < runs.count, runs[rIdx].range.lowerBound < lineEnd {
            let run = runs[rIdx]
            rIdx += 1
            let s = max(lineStart, run.range.lowerBound) - lineStart
            let e = min(lineEnd, run.range.upperBound) - lineStart
            guard s < e else { continue }
            let tbl = tableFor(run.font.font)
            guard !tbl.hasASCIILigatures, run.style.tracking == 0, run.style.baselineOffset == 0,
                run.style.backgroundColor == nil, !run.style.isUnderlined, !run.style.isStruck
            else { return false }
            let color = colors.resolve(run.style.color)
            for i in s..<e {
                let u = units[i]
                if u < 0x20 || u >= 0x7F { return false }
                if u > 0x20, tbl.asciiGlyphs[Int(u)] == 0 { return false }
                // SF Pro raises ':' vertically between digits via GPOS calt (e.g. "12:34").
                if u == 0x3A, i > s, i + 1 < e,
                    units[i - 1] >= 0x30 && units[i - 1] <= 0x39,
                    units[i + 1] >= 0x30 && units[i + 1] <= 0x39
                {
                    return false
                }
            }
            drawRuns.append(DrawRun(start: s, end: e, table: tbl, color: color))
        }
        guard !drawRuns.isEmpty else { return true }

        context.saveGState()
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        var x = line.x
        let negBaseline = -line.baseline
        var glyphs: [CGGlyph] = []
        var positions: [CGPoint] = []
        glyphs.reserveCapacity(len)
        positions.reserveCapacity(len)
        for dr in drawRuns {
            glyphs.removeAll(keepingCapacity: true)
            positions.removeAll(keepingCapacity: true)
            let tbl = dr.table
            for i in dr.start..<dr.end {
                let b = Int(units[i])
                if dr.color != nil, b > 0x20, tbl.asciiGlyphs[b] != 0 {
                    glyphs.append(tbl.asciiGlyphs[b])
                    positions.append(CGPoint(x: x, y: negBaseline))
                }
                var adv = CGFloat(tbl.asciiWidths[b])
                if tbl.hasASCIIKerning, i + 1 < dr.end {
                    adv += CGFloat(tbl.asciiKern[FontWidthTable.kernIndex(b, Int(units[i + 1]))])
                }
                x += adv
            }
            if let color = dr.color, !glyphs.isEmpty {
                context.setFillColor(color)
                CTFontDrawGlyphs(tbl.font, glyphs, positions, glyphs.count, context)
            }
        }
        context.restoreGState()
        return true
    }

    static func appendInlineDecorations(
        of ctLine: CTLine, runs: [StyledRun], lineX: CGFloat, baseline: CGFloat,
        into out: inout [TextDecoration]
    ) {
        let fontKey = kCTFontAttributeName as String
        for run in (CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []) {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attrs = CTRunGetAttributes(run) as NSDictionary
            guard let styleIdx = (attrs[StyledText.styleKey.rawValue] as? NSNumber)?.intValue,
                runs.indices.contains(styleIdx)
            else { continue }
            let style = runs[styleIdx].style
            guard style.backgroundColor != nil || style.isUnderlined || style.isStruck else {
                continue
            }
            guard let fontValue = attrs[fontKey] as CFTypeRef?,
                CFGetTypeID(fontValue) == CTFontGetTypeID()
            else {
                continue
            }
            let ctFont = unsafeDowncast(fontValue, to: CTFont.self)
            var firstPos = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &firstPos)
            let start = lineX + firstPos.x
            let runBaseline = baseline - firstPos.y
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let runWidth = CGFloat(
                CTRunGetTypographicBounds(
                    run, CFRange(location: 0, length: 0), &ascent, &descent, nil))
            let thickness = max(1, CTFontGetUnderlineThickness(ctFont))
            if let bgColor = style.backgroundColor {
                let h = style.backgroundInsets.horizontal
                let v = style.backgroundInsets.vertical
                out.append(
                    TextDecoration(
                        kind: .background(cornerRadius: style.backgroundCornerRadius),
                        rect: CGRect(
                            x: start - h, y: runBaseline - ascent - v, width: runWidth + h * 2,
                            height: ascent + descent + v * 2),
                        color: bgColor))
            }
            if style.isUnderlined {
                out.append(
                    TextDecoration(
                        kind: .underline,
                        rect: CGRect(
                            x: start, y: runBaseline - CTFontGetUnderlinePosition(ctFont),
                            width: runWidth,
                            height: thickness),
                        color: style.color))
            }
            if style.isStruck {
                out.append(
                    TextDecoration(
                        kind: .strikethrough,
                        rect: CGRect(
                            x: start, y: runBaseline - CTFontGetXHeight(ctFont) / 2 - thickness / 2,
                            width: runWidth,
                            height: thickness),
                        color: style.color))
            }
        }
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
