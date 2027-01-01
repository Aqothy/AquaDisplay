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
    /// Returns the tight rectangle that ``draw(in:clip:displayContext:)`` paints in an item of `itemSize`. It may reach
    /// past the item's edges.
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

    /// Computes ``paintedBounds(in:)`` around `layout` positioned at `origin`.
    ///
    /// Marks, slanted letters, and backgrounds can paint outside of their line, and then also of the item, as in Apple's
    /// labels and text views. Text that is itself too large for the item is cut at its edge.
    public static func tightTextBounds(_ layout: TextLayout, at origin: CGPoint, in itemSize: CGSize) -> CGRect {
        guard !layout.lines.isEmpty, itemSize.width > 0, itemSize.height > 0 else { return .zero }
        let overhang = layout.overhang
        let item = CGRect(origin: .zero, size: itemSize).integral
        let (right, bottom) = (origin.x + layout.size.width, origin.y + layout.size.height)
        var minX = origin.x + layout.minX < 0 ? 0 : (origin.x + layout.minX - overhang.sides).rounded(.down)
        let maxX = right > item.maxX ? item.maxX : (right + overhang.sides).rounded(.up)
        var minY = origin.y < 0 ? 0 : (origin.y - overhang.above).rounded(.down)
        let maxY = bottom > item.maxY ? item.maxY : (bottom + overhang.below).rounded(.up)
        guard minX < maxX, minY < maxY else { return .zero }
        // Bands of growing text stay where they are, whatever its first ones held.
        if maxX > DisplayItemLayer.bandWidth { minX = min(0, minX) }
        if maxY > DisplayItemLayer.bandHeight { minY = min(0, minY) }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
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
    /// Plain concatenated selectable text across all ``textSegments``. An item that leaves room between those for
    /// separators returns its own, with them.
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
        nearestSegment(to: point).map { $0.start + $0.layout.offset(closestTo: $0.local(point)) }
    }

    /// Returns the UTF-16 offset of the character drawn at `point` (in item coordinates), or nearest to it.
    func characterOffset(at point: CGPoint) -> Int? {
        nearestSegment(to: point).map { $0.start + $0.layout.characterOffset(at: $0.local(point)) }
    }

    /// The segment closest to `point`. One beside it is closer than any above or below it.
    private func nearestSegment(to point: CGPoint) -> TextSegment? {
        func distance(_ segment: TextSegment) -> (CGFloat, CGFloat) {
            let box = segment.box
            return (max(box.minY - point.y, 0, point.y - box.maxY), max(box.minX - point.x, 0, point.x - box.maxX))
        }
        let segments = textSegments
        return segments.first { $0.hitRect?.contains(point) == true } ?? segments.min { distance($0) < distance($1) }
    }

    /// Whether `point` (in item coordinates) is over a line of text, or where ``TextSegment/hitRect`` says that it is.
    func isOnText(at point: CGPoint) -> Bool {
        guard let segment = textSegments.first(where: { $0.box.contains(point) }) else { return false }
        let (layout, local) = (segment.layout, segment.local(point))
        return segment.hitRect != nil
            || layout.lineIndex(nearestY: local.y).map { layout.lines[$0] }.map { line in
                (line.top...line.bottom).contains(local.y) && (line.x...line.x + line.width).contains(local.x)
            } == true
    }

    /// The segment with a line that `utf16Offset` is on.
    private func segment(at utf16Offset: Int) -> TextSegment? {
        textSegments.first { !$0.layout.lines.isEmpty && ($0.start...$0.end).contains(utf16Offset) }
    }

    /// Returns the caret rectangle in item coordinates for `utf16Offset`, or `nil` if out of range.
    public func caretRect(for utf16Offset: Int) -> CGRect? {
        segment(at: utf16Offset).flatMap { segment in
            segment.layout.caretRect(for: utf16Offset - segment.start)?.offsetBy(dx: segment.origin.x, dy: segment.origin.y)
        }
    }

    /// The caret after the line before `utf16Offset`, if a line starts there.
    func lineEnd(at utf16Offset: Int) -> (caret: CGRect, hasLineBreak: Bool)? {
        segment(at: utf16Offset).flatMap { segment in
            segment.layout.lineEnd(at: utf16Offset - segment.start).map {
                ($0.caret.offsetBy(dx: segment.origin.x, dy: segment.origin.y), $0.hasLineBreak)
            }
        }
    }

    /// Returns whether the line containing `utf16Offset` has a right-to-left base writing direction.
    public func isRightToLeft(at utf16Offset: Int) -> Bool {
        segment(at: utf16Offset).flatMap { $0.layout.isRightToLeft(at: utf16Offset - $0.start) } ?? false
    }

    /// The line at `utf16Offset` with `selected` highlighted, in item coordinates, or `nil` if its text
    /// runs in one direction.
    func mixedLine(at utf16Offset: Int, selected: Range<Int>) -> TextLayout.MixedLine? {
        segment(at: utf16Offset).flatMap { segment in
            let inSegment = selected.clamped(to: segment.start..<segment.end)
            return segment.layout.mixedLine(
                at: utf16Offset - segment.start,
                selected: (inSegment.lowerBound - segment.start)..<(inSegment.upperBound - segment.start)
            )?.shifted(by: segment.start) { $0 + segment.origin.x }
        }
    }

    /// Returns selection highlight rectangles in item coordinates covering the UTF-16 `range`,
    /// clipped vertically to ``DisplayPreparedItem/size``.
    public func selectionRects(for range: Range<Int>) -> [CGRect] {
        textSegments.flatMap { segment -> [CGRect] in
            let inSegment = range.clamped(to: segment.start..<segment.end)
            guard !inSegment.isEmpty else { return [] }
            return segment.layout.selectionRects(for: (inSegment.lowerBound - segment.start)..<(inSegment.upperBound - segment.start))
                .compactMap {
                    var rect = $0.offsetBy(dx: segment.origin.x, dy: segment.origin.y)
                    guard rect.minY < size.height else { return nil }
                    rect.size.height = min(rect.height, size.height - rect.minY)
                    return rect
                }
        }
    }

    /// The links in its text in reading order. One with parts in other styles is one link.
    var linkRanges: [(range: Range<Int>, url: URL)] {
        textSegments.flatMap { segment in
            var ranges: [(link: Int, range: Range<Int>)] = []
            for run in segment.layout.prepared.runs {
                guard let link = run.style.linkIndex, segment.layout.links.indices.contains(link) else { continue }
                if let last = ranges.last, last.link == link, last.range.upperBound == run.range.lowerBound {
                    ranges[ranges.count - 1].range = last.range.lowerBound..<run.range.upperBound
                } else {
                    ranges.append((link, run.range))
                }
            }
            return ranges.map { ($0.range.lowerBound + segment.start..<$0.range.upperBound + segment.start, segment.layout.links[$0.link]) }
        }
    }

    /// Returns the link URL at `point` (in item coordinates), or `nil` if no link covers `point`.
    public func link(at point: CGPoint) -> URL? {
        textSegments.lazy.filter { $0.hitRect?.contains(point) ?? true }.compactMap { $0.layout.link(at: $0.local(point)) }.first
    }
}

extension TextSegment {
    /// Where a point hits it.
    var box: CGRect { hitRect ?? CGRect(origin: origin, size: layout.size) }

    func local(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - origin.x, y: point.y - origin.y) }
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
