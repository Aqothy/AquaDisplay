import CoreGraphics
import CoreText
import Foundation

public enum TextRenderer {
    public static func draw(
        _ layout: TextLayout, at origin: CGPoint, clip: CGRect, palette: TextPalette,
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
        let hasParaDec = prepared.hasParagraphDecorations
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
            let para = paraModel?.styled

            if hasParaDec {
                for dec in layout.paragraphDecorations(forLineAt: lineIndex)
                where dec.rect.intersects(local) {
                    drawDecoration(dec, palette: palette, in: context)
                }
            }

            if para?.isRule == true { continue }

            // Horizontally slice very wide untabbed ASCII code lines (e.g. minified JSON)
            // so only the visible columns are shaped and drawn by Core Text.
            if let byteRange = line.fastASCIIByteRange, !line.hasTabs, byteRange.count > 256,
                let table = prepared.codeFontTable, table.uniformASCIIAdvance > 0
            {
                let adv = table.uniformASCIIAdvance
                let margin = max(64, adv * 8)
                let firstCol = max(0, Int(floor((local.minX - line.x - margin) / adv)))
                let lastCol = min(
                    byteRange.count, max(0, Int(ceil((local.maxX - line.x + margin) / adv))))
                guard firstCol < lastCol else { continue }
                let sliceRange =
                    (line.range.lowerBound + firstCol)..<(line.range.lowerBound + lastCol)
                let attr = StyledText.attributedSlice(
                    of: ns, range: sliceRange, runs: runs, palette: palette)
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

            if let paraModel, !paraModel.hasBiDiUnits, !line.hasInlineDecorations, !line.bidiIsRTL,
                !line.hasTabs,
                !line.range.isEmpty, line.range.count <= 1_024,
                drawFastASCIIProseLine(
                    ns: ns, line: line, runs: runs, palette: palette, tableFor: tableFor,
                    in: context)
            {
                continue
            }

            let baseDir: CTWritingDirection? =
                if let paraModel, paraModel.hasBiDiUnits {
                    line.bidiIsRTL ? .rightToLeft : .leftToRight
                } else {
                    nil
                }
            let attr = StyledText.attributedSlice(
                of: ns, range: line.range, runs: runs, palette: palette,
                includeStyleIndex: line.hasInlineDecorations, baseWritingDirection: baseDir)
            let ctLine = CTLineCreateWithAttributedString(attr)

            var inlineDecorations: [TextDecoration] = []
            if line.hasInlineDecorations {
                appendInlineDecorations(
                    of: ctLine, runs: runs, lineX: line.x, baseline: line.baseline,
                    into: &inlineDecorations)
                for dec in inlineDecorations where dec.isBehindText && dec.rect.intersects(local) {
                    drawDecoration(dec, palette: palette, in: context)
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
                    drawDecoration(dec, palette: palette, in: context)
                }
            }
        }

        context.restoreGState()
    }

    // Pure-ASCII lines without ligatures draw their glyphs straight from the width table: the same glyphs and
    // positions as CTLineDraw without shaping the line (1.6–2.3× faster bands on E-cores).
    private static func drawFastASCIIProseLine(
        ns: NSString, line: TextLine, runs: [StyledRun], palette: TextPalette,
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
            let color: CGColor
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
            guard !tbl.hasASCIILigatures, let color = palette.color(run.style.color) else {
                return false
            }
            for i in s..<e {
                let u = units[i]
                if u < 0x20 || u >= 0x7F { return false }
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
                if b > 0x20, tbl.asciiGlyphs[b] != 0 {
                    glyphs.append(tbl.asciiGlyphs[b])
                    positions.append(CGPoint(x: x, y: negBaseline))
                }
                var adv = CGFloat(tbl.asciiWidths[b])
                if tbl.hasASCIIKerning, i + 1 < dr.end {
                    adv += CGFloat(tbl.asciiKern[b &* 128 &+ Int(units[i + 1])])
                }
                x += adv
            }
            if !glyphs.isEmpty {
                context.setFillColor(dr.color)
                CTFontDrawGlyphs(tbl.font, glyphs, positions, glyphs.count, context)
            }
        }
        context.restoreGState()
        return true
    }

    public static func appendInlineDecorations(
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
            guard style.isInlineCode || style.isUnderlined || style.isStruck else { continue }
            guard let fontValue = attrs[fontKey] as CFTypeRef?,
                CFGetTypeID(fontValue) == CTFontGetTypeID()
            else {
                continue
            }
            let ctFont = unsafeDowncast(fontValue, to: CTFont.self)
            var firstPos = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &firstPos)
            let start = lineX + firstPos.x
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let runWidth = CGFloat(
                CTRunGetTypographicBounds(
                    run, CFRange(location: 0, length: 0), &ascent, &descent, nil))
            let thickness = max(1, CTFontGetUnderlineThickness(ctFont))
            if style.isInlineCode {
                out.append(
                    TextDecoration(
                        kind: .inlineCodeBackground,
                        rect: CGRect(
                            x: start - 3, y: baseline - ascent - 1, width: runWidth + 6,
                            height: ascent + descent + 2)))
            }
            if style.isUnderlined {
                out.append(
                    TextDecoration(
                        kind: .underline,
                        rect: CGRect(
                            x: start, y: baseline - CTFontGetUnderlinePosition(ctFont),
                            width: runWidth,
                            height: thickness),
                        color: style.color))
            }
            if style.isStruck {
                out.append(
                    TextDecoration(
                        kind: .strikethrough,
                        rect: CGRect(
                            x: start, y: baseline - CTFontGetXHeight(ctFont) / 2 - thickness / 2,
                            width: runWidth,
                            height: thickness),
                        color: style.color))
            }
        }
    }

    private static func drawDecoration(
        _ decoration: TextDecoration, palette: TextPalette, in context: CGContext
    ) {
        switch decoration.kind {
        case .inlineCodeBackground:
            context.setFillColor(palette.inlineCodeBackground)
            context.addPath(
                CGPath(
                    roundedRect: decoration.rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
            context.fillPath()
        case .quoteBar:
            context.setFillColor(palette.tertiary)
            context.fill(decoration.rect)
        case .rule:
            context.setFillColor(palette.separator)
            context.fill(decoration.rect)
        case .taskUnchecked:
            let box = decoration.rect.insetBy(dx: 0.75, dy: 0.75)
            context.setStrokeColor(palette.secondary)
            context.setLineWidth(1.25)
            context.addPath(
                CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil))
            context.strokePath()
        case .taskChecked:
            let box = decoration.rect.insetBy(dx: 0.75, dy: 0.75)
            let boxPath = CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil)
            context.setFillColor(palette.inlineCodeBackground)
            context.addPath(boxPath)
            context.fillPath()
            context.setStrokeColor(palette.primary)
            context.setLineWidth(1.25)
            context.addPath(boxPath)
            context.strokePath()
            context.setLineWidth(1.6)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            let r = decoration.rect
            context.beginPath()
            context.move(to: CGPoint(x: r.minX + r.width * 0.25, y: r.minY + r.height * 0.52))
            context.addLine(to: CGPoint(x: r.minX + r.width * 0.43, y: r.minY + r.height * 0.70))
            context.addLine(to: CGPoint(x: r.minX + r.width * 0.75, y: r.minY + r.height * 0.30))
            context.strokePath()
        case .underline, .strikethrough:
            guard let color = decoration.color.flatMap(palette.color) else { return }
            context.setFillColor(color)
            context.fill(decoration.rect)
        }
    }
}
