import QuartzCore

/// The bands of a part that scrolls sideways, drawn one band width beyond the visible columns.
@MainActor
final class ScrollableRegionTiles {
    static let minimumScrollChange: CGFloat = 0.5

    let layer = DisplayItemLayer()
    private var drawn: CGRect = .null
    private var visible: CGRect = .null

    func show(
        _ region: DisplayScrollableRegion, of entry: PreparedEntry, at frame: CGRect, columns: ClosedRange<CGFloat>,
        _ placement: Placement
    ) {
        let bounds = CGRect(x: 0, y: 0, width: region.contentWidth, height: region.frame.height)
        if layer.frame != bounds { layer.frame = bounds }
        layer.show(
            itemID: entry.itemID, entry: PreparedEntry(itemID: entry.itemID, key: entry.key, content: region.content),
            appearance: placement.appearance, scale: placement.scale, colorSpace: placement.colorSpace)
        drawn = placement.drawn.offsetBy(dx: 0, dy: -frame.minY)
        visible = placement.shown.offsetBy(dx: 0, dy: -frame.minY)
        draw(columns: columns, frameDraws: placement.frameDraws)
    }

    func draw(columns: ClosedRange<CGFloat>, frameDraws: FrameBandDraws? = nil) {
        func part(of rect: CGRect) -> CGRect {
            guard !rect.isNull else { return .null }
            return CGRect(x: columns.lowerBound, y: rect.minY, width: columns.upperBound - columns.lowerBound, height: rect.height)
        }
        let rect = part(of: drawn).insetBy(dx: -DisplayItemLayer.bandWidth, dy: 0)
        layer.drawBands(in: rect, visible: part(of: visible), frameDraws: frameDraws)
        layer.releaseBands(
            outside: rect.insetBy(dx: -DisplayItemLayer.bandWidth, dy: -max(DisplayItemLayer.bandHeight, visible.height)))
    }
}
