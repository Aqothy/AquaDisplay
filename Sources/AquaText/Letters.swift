import CoreGraphics
import CoreText
import Foundation

/// A line of letters whose glyphs don't depend on each other, each as wide as the layout added it up.
///
/// Core Text would find out both again, which takes longer than to draw them.
struct Letters {
    struct Run {
        let font: CTFont
        let style: TextRunStyle
        let x: CGFloat
        fileprivate(set) var width: CGFloat = 0
        fileprivate(set) var glyphs: [CGGlyph] = []
        fileprivate(set) var positions: [CGPoint] = []
    }
    private(set) var runs: [Run] = []

    /// `range` of `line`, which starts at `x`. Returns `nil` if only Core Text can tell how it is drawn.
    init?(_ range: Range<Int>, of line: TextLine, x: CGFloat, in prepared: PreparedText) {
        guard !range.isEmpty, !line.isTruncated, !line.isJustified, !line.bidiIsRTL else { return nil }
        let units = [UniChar](unsafeUninitializedCapacity: range.count) { buffer, count in
            count = range.count
            CFStringGetCharacters(prepared.string, CFRange(location: range.lowerBound, length: count), buffer.baseAddress)
        }
        var (x, offset, index) = (x, 0, StyledRun.firstIndex(endingAfter: range.lowerBound, in: prepared.runs))
        var table = FontTable.table(for: prepared.runs[index].font)
        while offset < units.count {
            let styled = prepared.runs[index]
            guard let pairs = table.pairs, let glyphs = table.letterGlyphs, styled.style.attachment == nil,
                styled.style.tracking == 0, styled.style.baselineOffset == 0
            else { return nil }
            let end = min(units.count, styled.range.upperBound - range.lowerBound)
            index += 1
            // One in another font leaves the letters before it as they are.
            var after: UInt16 = 0
            let next = end < units.count ? FontTable.table(for: prepared.runs[index].font) : table
            if next === table, end < units.count { after = units[end] }
            var run = Run(font: table.font, style: styled.style, x: x)
            run.glyphs.reserveCapacity(end - offset)
            run.positions.reserveCapacity(end - offset)
            while offset < end {
                let unit = units[offset]
                offset += 1
                // It is as wide as nothing, but has a background.
                if TextLayoutEngine.endsLine(unit) { continue }
                let width = pairs[unit, offset < end ? units[offset] : after]
                if width.isNaN { return nil }
                run.glyphs.append(glyphs[Int(unit)])
                run.positions.append(CGPoint(x: x, y: -line.baseline))
                x += width
            }
            run.width = x - run.x
            runs.append(run)
            table = next
        }
    }

    func draw(colors: any TextColorResolving, isBlank: Bool, in context: CGContext) {
        context.saveGState()
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        for run in runs {
            guard let color = colors.resolve(run.style.color) else { continue }
            context.setFillColor(color)
            context.setBlendMode(isBlank && !TextRenderer.hasColorGlyphs(run.font) ? .copy : .normal)
            CTFontDrawGlyphs(run.font, run.glyphs, run.positions, run.glyphs.count, context)
        }
        context.restoreGState()
    }
}
