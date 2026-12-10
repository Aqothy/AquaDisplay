import QuartzCore

// The bands of a horizontally scrolling region on both platforms: drawn one band width beyond
// the visible columns and redrawn only after a quarter band of horizontal scrolling.
@MainActor
final class ScrollableRegionTiles {
    /// Horizontal scrolling within the drawn span that redraws the bands.
    private static let redrawStep = DisplayItemLayer.bandWidth / 4
    /// Hidden scroller views a host keeps for reuse.
    static let maxPooledScrollers = 8
    /// Programmatic horizontal scrolls smaller than this many points are skipped.
    static let minimumScrollChange: CGFloat = 0.5

    let layer = DisplayItemLayer()
    private var drawnY: CGRect = .null
    private var visibleY: CGRect = .null
    private var contentWidth: CGFloat = 0
    private var drawnX: CGFloat = .nan
    private var drawnSpan: ClosedRange<CGFloat>?

    func show(
        itemID: String, region: DisplayScrollableRegion, key: LayoutKey,
        appearance: DisplayAppearance,
        scale: CGFloat,
        colorSpace: CGColorSpace, drawn: CGRect, visible: CGRect, columns: ClosedRange<CGFloat>,
        frameDraws: FrameBandDraws?
    ) {
        let frame = CGRect(x: 0, y: 0, width: region.contentWidth, height: region.frame.height)
        if layer.frame != frame { layer.frame = frame }
        layer.show(
            itemID: itemID, entry: PreparedEntry(itemID: itemID, key: key, content: region.content),
            appearance: appearance, scale: scale, colorSpace: colorSpace)
        drawnY = drawn
        visibleY = visible
        contentWidth = region.contentWidth
        draw(columns: columns, frameDraws: frameDraws)
    }

    func scrolled(to columns: ClosedRange<CGFloat>) {
        guard contentWidth > 0, !drawnY.isNull else { return }
        if let span = drawnSpan, columns.lowerBound >= span.lowerBound,
            columns.upperBound <= span.upperBound,
            abs(columns.lowerBound - drawnX) <= Self.redrawStep
        {
            return
        }
        draw(columns: columns, frameDraws: nil)
    }

    func releaseOffscreen(keeping visible: CGRect) {
        layer.releaseBands(outside: visible)
        drawnX = .nan
        drawnSpan = nil
    }

    func reset() {
        drawnY = .null
        visibleY = .null
        contentWidth = 0
        drawnX = .nan
        drawnSpan = nil
        layer.resetForReuse()
    }

    private func draw(columns: ClosedRange<CGFloat>, frameDraws: FrameBandDraws?) {
        let maxX = max(0, min(contentWidth, columns.upperBound + DisplayItemLayer.bandWidth))
        let minX = min(maxX, max(0, columns.lowerBound - DisplayItemLayer.bandWidth))
        drawnX = columns.lowerBound
        drawnSpan = minX...maxX
        let rect = CGRect(
            x: minX, y: drawnY.minY, width: max(0, maxX - minX), height: drawnY.height)
        let visible =
            visibleY.isNull
            ? .null
            : CGRect(
                x: columns.lowerBound, y: visibleY.minY,
                width: columns.upperBound - columns.lowerBound,
                height: visibleY.height)
        layer.drawBands(in: rect, visible: visible, frameDraws: frameDraws)
        let marginY = visibleY.isNull ? DisplayItemLayer.bandHeight : max(DisplayItemLayer.bandHeight, visibleY.height)
        layer.releaseBands(outside: rect.insetBy(dx: -DisplayItemLayer.bandWidth, dy: -marginY))
    }
}
