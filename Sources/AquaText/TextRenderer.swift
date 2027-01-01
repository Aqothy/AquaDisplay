public import CoreGraphics
import CoreText
import Foundation

/// Core Graphics renderer for ``TextLayout``.
public enum TextRenderer {
    private static let sliceMargin = 8

    /// Draws the lines of `layout` that intersect `clip` into a top-down Core Graphics context.
    ///
    /// Pass a flipped (top-down) `CGContext` where `y` increases downward. Only lines that can paint
    /// inside `clip` are shaped and painted.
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
        let indices = layout.lineIndices(
            overlapping: local.minY - layout.overhang.below, local.maxY + layout.overhang.above)
        guard !indices.isEmpty else { return }
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        // Lines can reach into each other, so one decoration is beneath them all.
        let isBlank = isBlank && !layout.lines[indices].contains(where: \.hasInlineDecorations)
        for line in layout.lines[indices] {
            // Only the columns in view of a line that is very wide, such as minified JSON.
            var (range, x) = (line.range, line.x)
            if line.columnWidth > 0, !line.hasInlineDecorations {
                func column(at x: CGFloat) -> Int { Int(min(max(0, (x - line.x) / line.columnWidth), CGFloat(range.count))) }
                let first = max(0, column(at: local.minX) - Self.sliceMargin)
                let end = min(range.count, column(at: local.maxX) + Self.sliceMargin)
                guard first < end else { continue }
                x += CGFloat(first) * line.columnWidth
                range = (range.lowerBound + first)..<(range.lowerBound + end)
            }
            layout.withRuns(range, of: line, x: x) {
                draw($0, x: x, baseline: line.baseline, clip: local, colors: colors, in: context, isBlank: isBlank)
            }
        }
        context.restoreGState()
    }

    /// Draws a line's text, with its backgrounds behind and its other decorations over it.
    private static func draw(
        _ runs: [LineRun], x: CGFloat, baseline: CGFloat, clip: CGRect, colors: any TextColorResolving, in context: CGContext,
        isBlank: Bool
    ) {
        let decorations = runs.flatMap { $0.decorations(baseline: baseline) }.filter { $0.rect.intersects(clip) }
        for decoration in decorations where decoration.isBehindText { draw(decoration, colors: colors, in: context) }
        context.saveGState()
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        for run in runs {
            guard let color = colors.resolve(run.style.color) else { continue }
            context.setFillColor(color)
            // Replacing what is beneath translucent glyphs takes half as long as mixing them with it. The empty corners of
            // pictures would replace it too.
            context.setBlendMode(isBlank && run.pictures == nil ? .copy : .normal)
            run.draw(lineX: x, baseline: baseline, in: context)
        }
        context.restoreGState()
        for placed in runs.compactMap({ $0.attachment(baseline: baseline) }) where placed.frame.intersects(clip) {
            guard let content = placed.attachment.content as? any TextAttachmentDrawing,
                let color = runs.first(where: { $0.start == placed.offset }).flatMap({ colors.resolve($0.style.color) })
            else { continue }
            context.saveGState()
            content.draw(in: placed.frame, of: context, color: color, colors: colors)
            context.restoreGState()
        }
        for decoration in decorations where !decoration.isBehindText { draw(decoration, colors: colors, in: context) }
    }

    private static func draw(_ decoration: TextDecoration, colors: any TextColorResolving, in context: CGContext) {
        guard let color = decoration.color.flatMap(colors.resolve) else { return }
        context.setFillColor(color)
        if case .background(let radius) = decoration.kind, radius > 0 {
            context.addPath(CGPath(roundedRect: decoration.rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
        } else {
            context.fill(decoration.rect)
        }
    }
}
