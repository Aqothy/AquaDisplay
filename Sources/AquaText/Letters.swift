import CoreGraphics
import CoreText
import Foundation

/// A part of a line in one font and style.
struct LineRun {
    let font: CTFont
    let style: TextRunStyle
    /// The UTF-16 offset at which the run of the styled text starts.
    let start: Int
    let x: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    fileprivate(set) var width: CGFloat = 0
    /// Those of letters that Core Text doesn't have to shape.
    fileprivate(set) var glyphs: [CGGlyph] = []
    fileprivate(set) var positions: [CGPoint] = []
    /// All others.
    fileprivate var shaped: CTRun?
    /// Those that are pictures, whatever the color. Core Text only puts them on whole pixels as a line of their own.
    fileprivate(set) var pictures: CTLine?

    /// Those in `range` of `line` from left to right, as Core Text shapes them. The first is at `x`.
    static func runs(
        _ range: Range<Int>, of line: TextLine, x: CGFloat, in prepared: PreparedText, _ typesetter: CTTypesetter, from start: Int
    ) -> [LineRun] {
        let ctLine = CTTypesetterCreateLine(typesetter, CFRange(location: range.lowerBound - start, length: range.count))
        var x = TextLayoutEngine.visualStartX(of: ctLine, lineX: x, isRTL: line.bidiIsRTL)
        return (CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []).compactMap { shaped in
            var (ascent, descent) = (CGFloat(0), CGFloat(0))
            let (start, width) = (x, CTRunGetTypographicBounds(shaped, CFRange(), &ascent, &descent, nil))
            x += width
            let attributes = CTRunGetAttributes(shaped) as NSDictionary
            guard let index = attributes[StyledText.styleKey] as? Int, CTRunGetGlyphCount(shaped) > 0 else { return nil }
            let styled = prepared.runs[index]
            // Another than the run's own if that lacks a character.
            let font = attributes[kCTFontAttributeName].map { unsafeDowncast($0 as AnyObject, to: CTFont.self) } ?? styled.font.font
            var run = LineRun(
                font: font, style: styled.style, start: styled.range.lowerBound, x: start, ascent: ascent, descent: descent)
            (run.width, run.shaped) = (width, shaped)
            if CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) {
                run.pictures = CTTypesetterCreateLine(typesetter, CTRunGetStringRange(shaped))
            }
            return run
        }
    }

    /// Its background, underline, and strikethrough.
    func decorations(baseline: CGFloat) -> [TextDecoration] {
        guard style.isDecorated else { return [] }
        var decorations: [TextDecoration] = []
        if let color = style.backgroundColor {
            decorations.append(
                TextDecoration(
                    kind: .background(cornerRadius: style.backgroundCornerRadius),
                    rect: CGRect(x: x, y: baseline - ascent, width: width, height: ascent + descent)
                        .insetBy(dx: -TextRunStyle.backgroundInsets.width, dy: -TextRunStyle.backgroundInsets.height),
                    color: color))
        }
        let thickness = max(1, CTFontGetUnderlineThickness(font))
        func add(_ kind: TextDecoration.Kind, y: CGFloat) {
            decorations.append(
                TextDecoration(kind: kind, rect: CGRect(x: x, y: y, width: width, height: thickness), color: style.color))
        }
        if style.isUnderlined { add(.underline, y: baseline - CTFontGetUnderlinePosition(font)) }
        if style.isStruck { add(.strikethrough, y: baseline - CTFontGetXHeight(font) / 2 - thickness / 2) }
        return decorations
    }

    func attachment(baseline: CGFloat) -> PlacedTextAttachment? {
        style.attachment.map { attachment in
            let origin = CGPoint(x: x, y: baseline + attachment.descent - attachment.size.height)
            return PlacedTextAttachment(attachment: attachment, frame: CGRect(origin: origin, size: attachment.size), offset: start)
        }
    }

    /// Draws its glyphs in the fill color of `context`, whose y increases upward from 0 at the top of the layout.
    func draw(lineX: CGFloat, baseline: CGFloat, in context: CGContext) {
        if let pictures {
            context.textPosition = CGPoint(x: x, y: -baseline)
            CTLineDraw(pictures, context)
        } else if let shaped {
            context.textPosition = CGPoint(x: lineX, y: -baseline)
            CTRunDraw(shaped, context, CFRange())
        } else {
            CTFontDrawGlyphs(font, glyphs, positions, glyphs.count, context)
        }
    }
}

/// A line of letters whose glyphs don't depend on each other, each as wide as the layout added it up.
///
/// Core Text would find out both again, which takes longer than to draw them.
struct Letters {
    private(set) var runs: [LineRun] = []

    /// `range` of `line`, which starts at `x`. Returns `nil` if only Core Text can tell how it is drawn.
    init?(_ range: Range<Int>, of line: TextLine, x: CGFloat, in prepared: PreparedText) {
        guard !range.isEmpty, !line.bidiIsRTL else { return nil }
        guard
            let built: [LineRun] = prepared.withUnits(in: range, { units in
                var (runs, x, offset, index) = ([LineRun](), x, 0, StyledRun.firstIndex(endingAfter: range.lowerBound, in: prepared.runs))
                var table = FontTable.table(for: prepared.runs[index].font)
                while offset < units.count {
                    let styled = prepared.runs[index]
                    guard let pairs = table.pairs, let glyphs = table.letterGlyphs, styled.style.attachment == nil
                    else { return nil }
                    let end = min(units.count, styled.range.upperBound - range.lowerBound)
                    index += 1
                    // One in another font leaves the letters before it as they are.
                    var after: UInt16 = 0
                    let next = end < units.count ? FontTable.table(for: prepared.runs[index].font) : table
                    if CFEqual(next.font, table.font), end < units.count { after = units[end] }
                    var run = LineRun(
                        font: table.font, style: styled.style, start: styled.range.lowerBound, x: x, ascent: CTFontGetAscent(table.font),
                        descent: CTFontGetDescent(table.font))
                    run.glyphs.reserveCapacity(end - offset)
                    run.positions.reserveCapacity(end - offset)
                    while offset < end {
                        let unit = units[offset]
                        offset += 1
                        // It is as wide as nothing, but has a background.
                        if TextLayoutEngine.endsLine(unit) { continue }
                        let width = pairs[unit, offset < end ? units[offset] : after]
                        if width.isNaN { return nil }
                        if unit > 0x20 {
                            run.glyphs.append(glyphs[Int(unit)])
                            run.positions.append(CGPoint(x: x, y: -line.baseline))
                        }
                        x += width
                    }
                    run.width = x - run.x
                    runs.append(run)
                    table = next
                }
                return runs
            })
        else { return nil }
        runs = built
    }
}
