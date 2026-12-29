public import AquaText
public import CoreGraphics
public import Foundation

/// An immutable prepared snapshot of a ``DisplayItem``, ready for off-main tiled rasterization.
///
/// Produced by ``DisplayItem/prepare(for:context:previous:)`` and cached by ``DisplayController``.
/// Conform to optional capability protocols (``SelectablePreparedItem``,
/// ``ScrollableRegionPreparedItem``, ``OverlayPreparedItem``) to opt into text selection, nested
/// horizontal scrolling, or pooled native overlay views.
public protocol DisplayPreparedItem: Sendable {
    /// Final laid-out size of the item in points.
    var size: CGSize { get }
    /// Optional rounded or bordered background rendered as a zero-bitmap `CALayer` behind bands.
    var backgroundShape: DisplayBackgroundShape? { get }
    /// Optional monotonic revision token that triggers overlay reconfiguration even when
    /// ``LayoutKey`` stays the same. Defaults to `0`.
    var visualRevision: Int { get }
    /// Approximate heap memory retained by this prepared item in bytes, used to enforce
    /// ``DisplayController``'s memory budget. Defaults to `0`.
    var retainedBytes: Int { get }
    /// Returns the tight rectangle within `itemSize` that ``draw(in:clip:displayContext:)`` paints.
    ///
    /// Returning a smaller rect avoids allocating `IOSurface` pixels for empty margins or pure
    /// ``backgroundShape`` areas. Returning `.zero` skips band allocation completely.
    func paintedBounds(in itemSize: CGSize) -> CGRect
    /// Draws the portion of the item intersecting `clip` into a top-down Core Graphics context.
    ///
    /// Called on background raster queues. Must be thread-safe and must not read AppKit or UIKit
    /// view state. Resolve colors through `displayContext.colors`.
    func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext)
    /// Returns the height from the top of the item whose pixels are guaranteed unchanged compared
    /// to `previous`, or `.infinity` if the entire item is visually identical.
    ///
    /// Bands completely above the returned y-coordinate are reused without re-rasterization during
    /// streaming updates. Defaults to `0`.
    func unchangedHeight(from previous: any DisplayPreparedItem) -> CGFloat
}

extension DisplayPreparedItem {
    public var backgroundShape: DisplayBackgroundShape? { nil }
    public var visualRevision: Int { 0 }
    public var retainedBytes: Int { 0 }

    public func paintedBounds(in itemSize: CGSize) -> CGRect {
        let rect = CGRect(
            x: 0, y: 0, width: max(0, itemSize.width), height: max(0, itemSize.height))
        return rect.isEmpty ? .zero : rect
    }

    public func unchangedHeight(from previous: any DisplayPreparedItem) -> CGFloat { 0 }

    /// Clamps `rect` to `itemSize` on integral point boundaries and aligns multi-tile bounds to
    /// origin `0` along tiled axes so band tiling stays consistent.
    static func clampPaintedBounds(_ rect: CGRect, in itemSize: CGSize) -> CGRect {
        let itemRect = CGRect(
            x: 0, y: 0, width: max(0, itemSize.width), height: max(0, itemSize.height))
        guard !itemRect.isEmpty else { return .zero }
        var clipped = rect.integral.intersection(itemRect)
        guard !clipped.isNull, !clipped.isEmpty else { return .zero }
        if clipped.maxX > DisplayItemLayer.bandWidth {
            clipped = CGRect(x: 0, y: clipped.minY, width: clipped.maxX, height: clipped.height)
        }
        if clipped.maxY > DisplayItemLayer.bandHeight {
            clipped = CGRect(x: clipped.minX, y: 0, width: clipped.width, height: clipped.maxY)
        }
        return clipped
    }

    /// Computes tight ``paintedBounds(in:)`` around `layout` positioned at `origin`, padded slightly
    /// for glyph overhang and antialiasing.
    ///
    /// Pass `expandsToFullWidth: true` when the item also paints full-width decorations (such as
    /// horizontal rules or quote bars) alongside the text.
    public static func tightTextBounds(
        _ layout: TextLayout, at origin: CGPoint, in itemSize: CGSize,
        expandsToFullWidth: Bool = false
    ) -> CGRect {
        guard !layout.lines.isEmpty else { return .zero }
        let outset = TextPaintOutset.self
        let overhang = layout.prepared.overhang
        let (top, bottom) = (origin.y - overhang.above, origin.y + layout.size.height + overhang.below)
        if expandsToFullWidth {
            let minY = min(top, origin.y - outset.fullWidthVertical)
            let maxY = max(bottom, origin.y + layout.size.height + outset.fullWidthVertical)
            return clampPaintedBounds(
                CGRect(x: 0, y: minY, width: itemSize.width, height: maxY - minY), in: itemSize)
        }
        // Scanning every line for the leftmost costs more than it saves on long text.
        let minLineX: CGFloat =
            if layout.lines.count <= outset.maxScannedLines {
                layout.lines.reduce(CGFloat.infinity) { min($0, $1.x) }
            } else {
                0
            }
        // Italics and swashes can also paint past the sides of a line.
        let rect = CGRect(
            x: origin.x + minLineX - outset.horizontal, y: top,
            width: max(0, layout.size.width - minLineX) + 2 * outset.horizontal, height: bottom - top)
        return clampPaintedBounds(rect, in: itemSize)
    }
}

/// Opt-in capability for a ``DisplayPreparedItem`` that supports native text selection, carets,
/// and link hit-testing.
///
/// Provide ``textSegments`` ordered by ascending `TextSegment.start`. Default implementations
/// handle string concatenation, hit-testing, caret geometry, BiDi selection rectangles, and links.
public protocol SelectablePreparedItem: DisplayPreparedItem {
    /// Positioned text layouts composing this item's selectable text in ascending offset order.
    var textSegments: [TextSegment] { get }
    /// Plain concatenated selectable text across all ``textSegments``.
    var selectableString: String { get }
    /// Total UTF-16 length across all ``textSegments``.
    var selectableLength: Int { get }
}

extension SelectablePreparedItem {
    public var selectableString: String {
        let segments = textSegments
        if segments.count == 1 { return segments[0].layout.string }
        return segments.map(\.layout.string).joined()
    }

    public var selectableLength: Int {
        textSegments.last?.end ?? 0
    }

    /// Returns the nearest UTF-16 offset to `point` (in item coordinates), snapping to the closest
    /// segment even when `point` lies in whitespace outside text bounds.
    public func textOffset(closestTo point: CGPoint) -> Int? {
        nearestSegment(to: point).map { $0.start + $0.layout.offset(closestTo: $1) }
    }

    /// Returns the UTF-16 offset of the character drawn at `point` (in item coordinates), or nearest to it.
    func characterOffset(at point: CGPoint) -> Int? {
        nearestSegment(to: point).map { $0.start + $0.layout.characterOffset(at: $1) }
    }

    /// The segment closest to `point`, and `point` in its coordinates.
    private func nearestSegment(to point: CGPoint) -> (TextSegment, CGPoint)? {
        let segments = textSegments
        let segment =
            segments.first { $0.hitRect?.contains(point) == true }
            ?? segments.min { Self.distance(point, $0) < Self.distance(point, $1) }
        return segment.map { ($0, CGPoint(x: point.x - $0.origin.x, y: point.y - $0.origin.y)) }
    }

    /// Returns the UTF-16 offset at `point` only when `point` falls directly over glyphs or an
    /// explicit `TextSegment.hitRect`, or `nil` in surrounding whitespace.
    public func strictTextOffset(at point: CGPoint) -> Int? {
        guard
            let segment = textSegments.first(where: { segment in
                (segment.hitRect ?? CGRect(origin: segment.origin, size: segment.layout.size))
                    .contains(point)
            })
        else { return nil }
        let segmentLocal = CGPoint(x: point.x - segment.origin.x, y: point.y - segment.origin.y)
        if segment.hitRect == nil {
            guard let lineIdx = segment.layout.lineIndex(nearestY: segmentLocal.y) else {
                return nil
            }
            let line = segment.layout.lines[lineIdx]
            guard segmentLocal.y >= line.top, segmentLocal.y <= line.bottom,
                segmentLocal.x >= line.x, segmentLocal.x <= line.x + line.width
            else { return nil }
        }
        return segment.start + segment.layout.offset(closestTo: segmentLocal)
    }

    /// Returns whether `point` (in item coordinates) falls inside any selectable segment's bounds.
    public func containsSelectablePoint(_ point: CGPoint) -> Bool {
        textSegments.contains { segment in
            (segment.hitRect ?? CGRect(origin: segment.origin, size: segment.layout.size)).contains(
                point)
        }
    }

    /// Returns the caret rectangle in item coordinates for `utf16Offset`, or `nil` if out of range.
    public func caretRect(for utf16Offset: Int) -> CGRect? {
        for segment in textSegments where utf16Offset >= segment.start && utf16Offset <= segment.end {
            let local = utf16Offset - segment.start
            if let rect = segment.layout.caretRect(for: local) {
                return rect.offsetBy(dx: segment.origin.x, dy: segment.origin.y)
            }
        }
        return nil
    }

    /// The caret after the line before `utf16Offset`, if a line starts there.
    func lineEnd(at utf16Offset: Int) -> (caret: CGRect, hasLineBreak: Bool)? {
        guard let segment = textSegments.first(where: { utf16Offset > $0.start && utf16Offset <= $0.end }),
            let end = segment.layout.lineEnd(at: utf16Offset - segment.start)
        else { return nil }
        return (end.caret.offsetBy(dx: segment.origin.x, dy: segment.origin.y), end.hasLineBreak)
    }

    /// Returns whether the line containing `utf16Offset` has a right-to-left base writing direction.
    public func isRightToLeft(at utf16Offset: Int) -> Bool {
        for segment in textSegments where utf16Offset >= segment.start && utf16Offset <= segment.end {
            if let isRTL = segment.layout.isRightToLeft(at: utf16Offset - segment.start) {
                return isRTL
            }
        }
        return false
    }

    /// The line at `utf16Offset` with `selected` highlighted, in item coordinates, or `nil` if its text
    /// runs in one direction.
    func mixedLine(at utf16Offset: Int, selected: Range<Int>) -> TextLayout.MixedLine? {
        guard let segment = textSegments.first(where: { utf16Offset >= $0.start && utf16Offset <= $0.end })
        else { return nil }
        let inSegment = selected.clamped(to: segment.start..<segment.end)
        return segment.layout.mixedLine(
            at: utf16Offset - segment.start,
            selected: (inSegment.lowerBound - segment.start)..<(inSegment.upperBound - segment.start)
        )?.shifted(by: segment.start) { $0 + segment.origin.x }
    }

    /// Returns selection highlight rectangles in item coordinates covering the UTF-16 `range`,
    /// clipped vertically to ``DisplayPreparedItem/size``.
    public func selectionRects(for range: Range<Int>) -> [CGRect] {
        var rects: [CGRect] = []
        for segment in textSegments {
            let from = max(range.lowerBound, segment.start)
            let to = min(range.upperBound, segment.end)
            guard from < to else { continue }
            for rect in segment.layout.selectionRects(
                for: (from - segment.start)..<(to - segment.start))
            {
                let shifted = rect.offsetBy(dx: segment.origin.x, dy: segment.origin.y)
                guard shifted.minY < size.height else { continue }
                if shifted.maxY > size.height {
                    rects.append(
                        CGRect(
                            x: shifted.minX, y: shifted.minY, width: shifted.width,
                            height: size.height - shifted.minY))
                } else {
                    rects.append(shifted)
                }
            }
        }
        return rects
    }

    /// Returns the link URL at `point` (in item coordinates), or `nil` if no link covers `point`.
    public func link(at point: CGPoint) -> URL? {
        for segment in textSegments where segment.hitRect.map({ $0.contains(point) }) ?? true {
            let local = CGPoint(x: point.x - segment.origin.x, y: point.y - segment.origin.y)
            if let url = segment.layout.link(at: local) { return url }
        }
        return nil
    }

    /// A segment beside `point` is closer than any above or below it.
    private static func distance(_ point: CGPoint, _ segment: TextSegment) -> (CGFloat, CGFloat) {
        let box = segment.hitRect ?? CGRect(origin: segment.origin, size: segment.layout.size)
        let dx = max(box.minX - point.x, 0, point.x - box.maxX)
        let dy = max(box.minY - point.y, 0, point.y - box.maxY)
        return (dy, dx)
    }
}

/// Opt-in capability for a ``DisplayPreparedItem`` that embeds a nested horizontally scrollable region.
public protocol ScrollableRegionPreparedItem: DisplayPreparedItem {
    /// The nested horizontal region to mount, or `nil` if the content fits without horizontal scrolling.
    var scrollableRegion: DisplayScrollableRegion? { get }
}

/// Opt-in capability for a ``DisplayPreparedItem`` that hosts pooled native overlay views.
public protocol OverlayPreparedItem: DisplayPreparedItem {
    /// Returns the overlay slots to mount over this item while it is near the viewport.
    func overlaySlots() -> [DisplayOverlaySlot]
}

/// A blank prepared item that allocates no raster bands and draws nothing.
///
/// Useful for spacers, invisible placeholders, or items that render only via overlays.
public struct EmptyPreparedItem: DisplayPreparedItem {
    /// Clamped size in points (width at least `0`, height at least `1`).
    public let size: CGSize

    public init(size: CGSize) {
        self.size = CGSize(width: max(0, size.width), height: max(1, size.height))
    }

    public init(width: CGFloat = 0, height: CGFloat = 1) {
        self.init(size: CGSize(width: width, height: height))
    }

    public func paintedBounds(in itemSize: CGSize) -> CGRect {
        .zero
    }

    public func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
}

private enum TextPaintOutset {
    static let horizontal: CGFloat = 4
    static let fullWidthVertical: CGFloat = 4
    static let maxScannedLines = 32
}
