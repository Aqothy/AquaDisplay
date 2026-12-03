import QuartzCore

// The bands of a sideways-scrolling region (wide code, tables) on both platforms: drawn one band width beyond
// the visible columns and redrawn only after a quarter band of horizontal scrolling.
@MainActor
final class ScrollableRegionTiles {
    let layer = CanvasItemLayer()
    private var drawnY: CGRect = .null
    private var visibleY: CGRect = .null
    private var contentWidth: CGFloat = 0
    private var drawnX: CGFloat = .nan
    private var drawnSpan: ClosedRange<CGFloat>?

    func show(
        itemID: String, region: CanvasScrollableRegion, key: LayoutKey,
        appearance: DisplayAppearance,
        scale: CGFloat,
        colorSpace: CGColorSpace, drawn: CGRect, visible: CGRect, columns: ClosedRange<CGFloat>,
        frameDraws: FrameBandDraws?
    ) {
        let frame = CGRect(x: 0, y: 0, width: region.contentWidth, height: region.frame.height)
        if layer.frame != frame { layer.frame = frame }
        layer.show(
            itemID: itemID, entry: PreparedEntry(itemID: itemID, key: key, content: region.content),
            appearance: appearance,
            drawsScrollableRegion: true, scale: scale, colorSpace: colorSpace)
        drawnY = drawn
        visibleY = visible
        contentWidth = region.contentWidth
        draw(columns: columns, frameDraws: frameDraws)
    }

    func scrolled(to columns: ClosedRange<CGFloat>) {
        guard contentWidth > 0, !drawnY.isNull else { return }
        if let span = drawnSpan, columns.lowerBound >= span.lowerBound,
            columns.upperBound <= span.upperBound,
            abs(columns.lowerBound - drawnX) <= CanvasItemLayer.bandWidth / 4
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
        let minX = max(0, columns.lowerBound - CanvasItemLayer.bandWidth)
        let maxX = min(contentWidth, columns.upperBound + CanvasItemLayer.bandWidth)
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
        let marginY = visibleY.isNull ? 512 : max(512, visibleY.height)
        layer.releaseBands(outside: rect.insetBy(dx: -CanvasItemLayer.bandWidth, dy: -marginY))
    }
}
