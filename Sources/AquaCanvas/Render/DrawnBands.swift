import CoreGraphics

public struct DrawnBands: Sendable {
    public struct Drawing: Sendable {
        public let palette: TextPalette
        public let scale: CGFloat
        public let colorSpace: CGColorSpace

        public init(palette: TextPalette, scale: CGFloat, colorSpace: CGColorSpace) {
            self.palette = palette
            self.scale = scale
            self.colorSpace = colorSpace
        }
    }

    public let palette: TextPalette
    public let scale: CGFloat
    public let colorSpace: CGColorSpace
    public let bands: [(frame: CGRect, bitmap: BandBitmap?)]
    public let regionBands: [(frame: CGRect, bitmap: BandBitmap?)]

    private static let maxPreDrawnTailBands = 4
    private static let maxPreDrawnWideColumns = 2

    public init(
        palette: TextPalette,
        scale: CGFloat,
        colorSpace: CGColorSpace,
        bands: [(frame: CGRect, bitmap: BandBitmap?)],
        regionBands: [(frame: CGRect, bitmap: BandBitmap?)] = []
    ) {
        self.palette = palette
        self.scale = scale
        self.colorSpace = colorSpace
        self.bands = bands
        self.regionBands = regionBands
    }

    public static func drawInitial(
        _ entry: PreparedEntry, drawing: Drawing, maxBands: Int = 2
    ) -> DrawnBands? {
        guard maxBands > 0 else { return nil }
        let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion
        let drawsRegion = region == nil
        let bounds = entry.content.paintedBounds(
            drawsScrollableRegion: drawsRegion, itemWidth: entry.key.width, itemHeight: entry.height)
        let frames = CanvasItemLayer.bandFrames(in: bounds)
        var bands: [(frame: CGRect, bitmap: BandBitmap?)] = []
        for frame in frames.prefix(maxBands) {
            let raster = BandRaster(
                content: entry.content, palette: drawing.palette, drawsScrollableRegion: drawsRegion, rect: frame,
                scale: drawing.scale, colorSpace: drawing.colorSpace)
            bands.append((frame, BandRasterizer.bitmap(raster)))
        }
        var regionBands: [(frame: CGRect, bitmap: BandBitmap?)] = []
        if let region {
            let regionBounds = region.content.paintedBounds(
                drawsScrollableRegion: true, itemWidth: region.contentWidth, itemHeight: region.frame.height)
            if !regionBounds.isEmpty {
                let rowCount = min(maxBands, Int(ceil(regionBounds.height / CanvasItemLayer.bandHeight)))
                let colCount = min(maxPreDrawnWideColumns, Int(ceil(regionBounds.width / CanvasItemLayer.bandWidth)))
                for row in 0..<rowCount {
                    let top = regionBounds.minY + CGFloat(row) * CanvasItemLayer.bandHeight
                    let h = min(CanvasItemLayer.bandHeight, regionBounds.maxY - top)
                    for col in 0..<colCount {
                        let left = regionBounds.minX + CGFloat(col) * CanvasItemLayer.bandWidth
                        let frame = CGRect(
                            x: left, y: top, width: min(CanvasItemLayer.bandWidth, regionBounds.maxX - left), height: h)
                        let raster = BandRaster(
                            content: region.content, palette: drawing.palette, drawsScrollableRegion: true, rect: frame,
                            scale: drawing.scale, colorSpace: drawing.colorSpace)
                        regionBands.append((frame, BandRasterizer.bitmap(raster)))
                    }
                }
            }
        }
        guard !bands.isEmpty || !regionBands.isEmpty else { return nil }
        return DrawnBands(
            palette: drawing.palette, scale: drawing.scale, colorSpace: drawing.colorSpace,
            bands: bands, regionBands: regionBands)
    }

    public static func draw(
        _ entry: PreparedEntry, after previous: PreparedEntry?, palette: TextPalette, scale: CGFloat,
        colorSpace: CGColorSpace
    ) -> DrawnBands {
        let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion
        let drawsRegion = region == nil
        let bounds = entry.content.paintedBounds(
            drawsScrollableRegion: drawsRegion, itemWidth: entry.key.width, itemHeight: entry.height)
        let unchanged = previous.map { entry.content.unchangedHeight(from: $0.content) } ?? 0
        let oldFrames: [CGRect] = previous.map { prev in
            let prevDrawsRegion = (prev.content as? any ScrollableRegionPreparedItem)?.scrollableRegion == nil
            let oldBounds = prev.content.paintedBounds(
                drawsScrollableRegion: prevDrawsRegion, itemWidth: prev.key.width, itemHeight: prev.height)
            return CanvasItemLayer.bandFrames(in: oldBounds)
        } ?? []
        let frames = CanvasItemLayer.bandFrames(in: bounds)
        let firstTailIndex = max(0, frames.count - maxPreDrawnTailBands)
        var bands: [(frame: CGRect, bitmap: BandBitmap?)] = []
        for index in firstTailIndex..<frames.count {
            let frame = frames[index]
            if index < oldFrames.count, oldFrames[index] == frame, frame.maxY <= unchanged { continue }
            let raster = BandRaster(
                content: entry.content, palette: palette, drawsScrollableRegion: drawsRegion, rect: frame,
                scale: scale, colorSpace: colorSpace)
            bands.append((frame, BandRasterizer.bitmap(raster)))
        }
        var regionBands: [(frame: CGRect, bitmap: BandBitmap?)] = []
        if let region {
            let regionBounds = region.content.paintedBounds(
                drawsScrollableRegion: true, itemWidth: region.contentWidth, itemHeight: region.frame.height)
            if !regionBounds.isEmpty {
                let previousRegion = (previous?.content as? any ScrollableRegionPreparedItem)?.scrollableRegion
                let previousRegionBounds = previousRegion.map {
                    $0.content.paintedBounds(
                        drawsScrollableRegion: true, itemWidth: $0.contentWidth, itemHeight: $0.frame.height)
                }
                let regionUnchanged = previousRegion.map { region.content.unchangedHeight(from: $0.content) } ?? 0
                let rowCount = Int(ceil(regionBounds.height / CanvasItemLayer.bandHeight))
                let colCount = Int(ceil(regionBounds.width / CanvasItemLayer.bandWidth))
                let firstRow = max(0, rowCount - maxPreDrawnTailBands)
                let preDrawnCols = min(colCount, maxPreDrawnWideColumns)
                for row in firstRow..<rowCount {
                    let top = regionBounds.minY + CGFloat(row) * CanvasItemLayer.bandHeight
                    let h = min(CanvasItemLayer.bandHeight, regionBounds.maxY - top)
                    for col in 0..<preDrawnCols {
                        let left = regionBounds.minX + CGFloat(col) * CanvasItemLayer.bandWidth
                        let frame = CGRect(
                            x: left, y: top, width: min(CanvasItemLayer.bandWidth, regionBounds.maxX - left), height: h)
                        if let previousRegionBounds,
                            previousRegionBounds.origin == regionBounds.origin,
                            top < previousRegionBounds.maxY,
                            left < previousRegionBounds.maxX,
                            min(CanvasItemLayer.bandHeight, previousRegionBounds.maxY - top) == frame.height,
                            min(CanvasItemLayer.bandWidth, previousRegionBounds.maxX - left) == frame.width,
                            frame.maxY <= regionUnchanged
                        {
                            continue
                        }
                        let raster = BandRaster(
                            content: region.content, palette: palette, drawsScrollableRegion: true, rect: frame,
                            scale: scale, colorSpace: colorSpace)
                        regionBands.append((frame, BandRasterizer.bitmap(raster)))
                    }
                }
            }
        }
        return DrawnBands(palette: palette, scale: scale, colorSpace: colorSpace, bands: bands, regionBands: regionBands)
    }

    public var regionDrawn: DrawnBands? {
        guard !regionBands.isEmpty else { return nil }
        return DrawnBands(
            palette: palette, scale: scale, colorSpace: colorSpace, bands: regionBands, regionBands: [])
    }
}
