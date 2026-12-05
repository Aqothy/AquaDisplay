public import AquaText
import CoreGraphics
import Foundation

public protocol DisplayPreparedItem: Sendable {
    var size: CGSize { get }
    var backgroundShape: DisplayBackgroundShape? { get }
    var visualRevision: Int { get }
    var retainedBytes: Int { get }
    func paintedBounds(in itemSize: CGSize) -> CGRect
    func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext)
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

    public static func clampPaintedBounds(_ rect: CGRect, in itemSize: CGSize) -> CGRect {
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

    public static func tightTextBounds(
        _ layout: TextLayout, at origin: CGPoint, in itemSize: CGSize,
        expandsToFullWidth: Bool = false
    ) -> CGRect {
        guard !layout.lines.isEmpty else { return .zero }
        if expandsToFullWidth {
            return clampPaintedBounds(
                CGRect(x: 0, y: origin.y - 4, width: itemSize.width, height: layout.size.height + 8),
                in: itemSize)
        }
        let minLineX: CGFloat =
            if layout.lines.count <= 32 {
                layout.lines.reduce(CGFloat.infinity) { min($0, $1.x) }
            } else {
                0
            }
        let rect = CGRect(
            x: origin.x + minLineX - 4, y: origin.y - 2,
            width: max(0, layout.size.width - minLineX) + 8, height: layout.size.height + 4)
        return clampPaintedBounds(rect, in: itemSize)
    }
}

public protocol SelectablePreparedItem: DisplayPreparedItem {
    var textSegments: [TextSegment] { get }
    var selectableString: String { get }
    var selectableLength: Int { get }
}

extension SelectablePreparedItem {
    public var selectableString: String {
        let segments = textSegments
        if segments.isEmpty { return "" }
        if segments.count == 1 { return segments[0].layout.string }
        return segments.map(\.layout.string).joined()
    }

    public var selectableLength: Int {
        textSegments.last?.end ?? 0
    }

    public func textOffset(closestTo point: CGPoint) -> Int? {
        let segments = textSegments
        guard !segments.isEmpty else { return nil }
        let segment =
            segments.first { $0.hitRect?.contains(point) == true }
            ?? segments.min { Self.segmentDistance(point, $0) < Self.segmentDistance(point, $1) }
        guard let segment else { return nil }
        let local = CGPoint(x: point.x - segment.origin.x, y: point.y - segment.origin.y)
        return segment.start + segment.layout.offset(closestTo: local)
    }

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

    public func containsSelectablePoint(_ point: CGPoint) -> Bool {
        textSegments.contains { segment in
            (segment.hitRect ?? CGRect(origin: segment.origin, size: segment.layout.size)).contains(
                point)
        }
    }

    public func caretRect(for utf16Offset: Int) -> CGRect? {
        for segment in textSegments where utf16Offset >= segment.start && utf16Offset <= segment.end
        {
            let local = utf16Offset - segment.start
            if let rect = segment.layout.caretRect(for: local) {
                return rect.offsetBy(dx: segment.origin.x, dy: segment.origin.y)
            }
        }
        return nil
    }

    public func isRightToLeft(at utf16Offset: Int) -> Bool {
        for segment in textSegments where utf16Offset >= segment.start && utf16Offset <= segment.end
        {
            if let isRTL = segment.layout.isRightToLeft(at: utf16Offset - segment.start) {
                return isRTL
            }
        }
        return false
    }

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

    public func link(at point: CGPoint) -> URL? {
        for segment in textSegments where segment.hitRect.map({ $0.contains(point) }) ?? true {
            let local = CGPoint(x: point.x - segment.origin.x, y: point.y - segment.origin.y)
            if let url = segment.layout.link(at: local) { return url }
        }
        return nil
    }

    private static func segmentDistance(_ point: CGPoint, _ segment: TextSegment) -> CGFloat {
        let box = segment.hitRect ?? CGRect(origin: segment.origin, size: segment.layout.size)
        let dx = max(box.minX - point.x, 0, point.x - box.maxX)
        let dy = max(box.minY - point.y, 0, point.y - box.maxY)
        return dy * 1_000 + dx
    }
}

public protocol ScrollableRegionPreparedItem: DisplayPreparedItem {
    var scrollableRegion: DisplayScrollableRegion? { get }
}

public protocol OverlayPreparedItem: DisplayPreparedItem {
    func overlaySlots() -> [DisplayOverlaySlot]
}

public struct EmptyPreparedItem: DisplayPreparedItem {
    public let size: CGSize

    public init(size: CGSize) {
        self.size = CGSize(width: max(0, size.width), height: max(1, size.height))
    }

    public init(width: CGFloat = 0, height: CGFloat = 1) {
        self.size = CGSize(width: max(0, width), height: max(1, height))
    }

    public func paintedBounds(in itemSize: CGSize) -> CGRect {
        .zero
    }

    public func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
}
