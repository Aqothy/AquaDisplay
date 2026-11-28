import IOSurface
import QuartzCore

public final class CanvasBandLayer: CALayer {
    public private(set) var generation = 0
    public private(set) var shownGeneration: Int?
    public var pendingGeneration: Int?
    private var oldestWanted = 0

    public var isCurrent: Bool { shownGeneration == generation }
    public var isPending: Bool { pendingGeneration == generation }

    public override init() {
        super.init()
        needsDisplayOnBoundsChange = false
        isOpaque = false
        // In a flipped macOS superlayer, .bottomLeft anchors unscaled stale bitmaps to visual top-left.
        #if os(macOS)
            contentsGravity = .bottomLeft
        #else
            contentsGravity = .topLeft
        #endif
        masksToBounds = true
    }

    public override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func action(forKey event: String) -> (any CAAction)? { nil }

    public func invalidate() {
        generation &+= 1
    }

    public func wants(_ generation: Int) -> Bool {
        generation >= oldestWanted && shownGeneration.map { generation > $0 } ?? true
    }

    @MainActor
    public func show(_ bitmap: BandBitmap?, generation: Int) {
        replaceContents(with: bitmap?.surface)
        shownGeneration = generation
        if pendingGeneration == generation { pendingGeneration = nil }
    }

    @MainActor
    public func release() {
        replaceContents(with: nil)
        shownGeneration = nil
        pendingGeneration = nil
        generation &+= 1
        oldestWanted = generation
    }

    // Release old IOSurfaces off the main thread to avoid VM teardown stalls during flings.
    // Drain the ObjC autorelease from reading `contents` while `old` still retains the surface,
    // so the background task is guaranteed to hold the final reference.
    @MainActor
    private func replaceContents(with surface: IOSurface?) {
        let old: BandBitmap? = autoreleasepool {
            let previous = (contents as? IOSurface).map(BandBitmap.init(surface:))
            contents = surface
            return previous
        }
        guard let old else { return }
        Task.detached(priority: .userInitiated) { withExtendedLifetime(old) {} }
    }
}

public final class CanvasItemLayer: CALayer {
    public static let bandWidth: CGFloat = 768
    public static let bandHeight: CGFloat = 512

    public static func bandFrames(in bounds: CGRect) -> [CGRect] {
        guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return [] }
        let rows = Int(ceil(bounds.height / bandHeight))
        let cols = Int(ceil(bounds.width / bandWidth))
        var frames: [CGRect] = []
        frames.reserveCapacity(rows * cols)
        for row in 0..<rows {
            let top = bounds.minY + CGFloat(row) * bandHeight
            let h = min(bandHeight, bounds.maxY - top)
            for col in 0..<cols {
                let left = bounds.minX + CGFloat(col) * bandWidth
                frames.append(CGRect(x: left, y: top, width: min(bandWidth, bounds.maxX - left), height: h))
            }
        }
        return frames
    }

    private struct TileKey: Hashable {
        let col: Int
        let row: Int
    }

    public private(set) var itemID: String?
    public private(set) var layoutKey: LayoutKey?
    public private(set) var content: any CanvasPreparedItem = EmptyPreparedItem()
    public private(set) var drawsScrollableRegion = true
    private var linearBands: [CanvasBandLayer] = []
    private var isSparseGrid = false
    private var tiles: [TileKey: CanvasBandLayer] = [:]
    private var tilePool: [CanvasBandLayer] = []
    private var paintedRect: CGRect = .zero
    private var colCount = 0
    private var rowCount = 0
    private let shape = CALayer()
    private let selectionLayer = CAShapeLayer()
    private var selectedRange: Range<Int>?
    private var selectionColor: CGColor?
    private var palette: TextPalette?
    private var bandColorSpace: CGColorSpace?
    var placementStamp = 0
    var placedFrame: CGRect = .null
    var hasScrollableRegion = false
    var hasAccessories = false
    var accessoriesKey: LayoutKey?
    var accessoriesOrigin: CGPoint?

    public override init() {
        super.init()
        shape.isHidden = true
        selectionLayer.isHidden = true
        selectionLayer.actions = [
            "path": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull(), "fillColor": NSNull(),
        ]
        addSublayer(shape)
        addSublayer(selectionLayer)
    }

    public override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func action(forKey event: String) -> (any CAAction)? { nil }

    @MainActor
    public func show(
        itemID: String, entry: PreparedEntry, palette: TextPalette, drawsScrollableRegion: Bool, scale: CGFloat,
        colorSpace: CGColorSpace = CanvasItemLayer.colorSpace, drawn: DrawnBands? = nil
    ) {
        let sameItem =
            self.itemID == itemID && self.palette === palette
            && self.drawsScrollableRegion == drawsScrollableRegion && contentsScale == scale
            && bandColorSpace == colorSpace
        guard !sameItem || layoutKey != entry.key || content.visualRevision != entry.content.visualRevision else {
            return
        }
        let unchanged = sameItem ? entry.content.unchangedHeight(from: content) : 0
        self.itemID = itemID
        layoutKey = entry.key
        self.palette = palette
        self.drawsScrollableRegion = drawsScrollableRegion
        contentsScale = scale
        bandColorSpace = colorSpace
        content = entry.content
        configureShape(palette: palette)
        let bitmaps =
            drawn.flatMap {
                $0.palette === palette && $0.scale == scale && $0.colorSpace == colorSpace ? $0.bands : nil
            } ?? []
        configureBands(
            bounds: entry.content.paintedBounds(
                drawsScrollableRegion: drawsScrollableRegion, itemWidth: bounds.width, itemHeight: entry.height),
            scale: scale, unchangedHeight: unchanged, drawn: bitmaps)
        if selectedRange != nil { drawSelection() }
    }

    public func showSelection(_ range: Range<Int>?, color: CGColor) {
        guard range != selectedRange || color != selectionColor else { return }
        selectedRange = range
        selectionColor = color
        drawSelection()
    }

    private func drawSelection() {
        let hasRegion = (content as? any ScrollableRegionPreparedItem)?.scrollableRegion != nil
        guard let range = selectedRange, let color = selectionColor, drawsScrollableRegion || !hasRegion,
            let selectable = content as? any SelectablePreparedItem
        else {
            selectionLayer.isHidden = true
            selectionLayer.path = nil
            return
        }
        let path = CGMutablePath()
        for rect in selectable.selectionRects(for: range) { path.addRect(rect) }
        selectionLayer.frame = bounds
        selectionLayer.fillColor = color
        selectionLayer.path = path
        selectionLayer.isHidden = false
    }

    public static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    @MainActor
    public func drawBands(in rect: CGRect, visible: CGRect) {
        drawBands(in: rect, visible: visible, frameDraws: nil)
    }

    @MainActor
    func drawBands(in rect: CGRect, visible: CGRect, frameDraws: FrameBandDraws?) {
        guard let palette, colCount > 0, rowCount > 0, !rect.isNull, !rect.isEmpty else { return }
        let draws = frameDraws ?? FrameBandDraws()
        defer { if frameDraws == nil { draws.draw() } }
        if !isSparseGrid {
            for band in linearBands where !band.isCurrent && band.frame.intersects(rect) {
                submitBand(band, palette: palette, visible: visible, is2D: false, draws: draws)
            }
            return
        }
        let minCol = max(0, Int(floor((rect.minX - paintedRect.minX) / Self.bandWidth)))
        let maxCol = min(colCount - 1, Int(floor((rect.maxX - paintedRect.minX - 0.001) / Self.bandWidth)))
        let minRow = max(0, Int(floor((rect.minY - paintedRect.minY) / Self.bandHeight)))
        let maxRow = min(rowCount - 1, Int(floor((rect.maxY - paintedRect.minY - 0.001) / Self.bandHeight)))
        guard minCol <= maxCol, minRow <= maxRow else { return }
        for row in minRow...maxRow {
            for col in minCol...maxCol {
                let frame = tileFrame(col: col, row: row)
                guard frame.intersects(rect) else { continue }
                let band = acquireTile(for: TileKey(col: col, row: row), frame: frame, scale: contentsScale)
                submitBand(band, palette: palette, visible: visible, is2D: true, draws: draws)
            }
        }
    }

    @MainActor
    private func submitBand(
        _ band: CanvasBandLayer, palette: TextPalette, visible: CGRect, is2D: Bool, draws: FrameBandDraws
    ) {
        guard !band.isCurrent else { return }
        let syncForVisible = !visible.isNull && band.frame.intersects(visible)
        guard syncForVisible || !band.isPending else { return }
        let raster = BandRaster(
            content: content, palette: palette, drawsScrollableRegion: drawsScrollableRegion, rect: band.frame,
            scale: contentsScale, colorSpace: bandColorSpace ?? Self.colorSpace)
        if syncForVisible {
            draws.add(band, raster)
            return
        }
        let distance: CGFloat
        if visible.isNull {
            distance = 0
        } else {
            let dy = max(0, band.frame.minY - visible.maxY, visible.minY - band.frame.maxY)
            let dx = is2D ? max(0, band.frame.minX - visible.maxX, visible.minX - band.frame.maxX) : 0
            distance = dx + dy
        }
        RasterQueue.shared.submit(band, raster: raster, priority: distance)
    }

    @MainActor
    public func releaseBands(outside rect: CGRect) {
        if !isSparseGrid {
            for band in linearBands where (band.contents != nil || band.isPending) && !band.frame.intersects(rect) {
                band.release()
            }
            return
        }
        var toRecycle: [(TileKey, CanvasBandLayer)] = []
        for (key, band) in tiles where !band.frame.intersects(rect) {
            toRecycle.append((key, band))
        }
        for (key, band) in toRecycle { recycleTile(key, band) }
    }

    @MainActor
    public func resetForReuse() {
        itemID = nil
        layoutKey = nil
        content = EmptyPreparedItem()
        bandColorSpace = nil
        placedFrame = .null
        hasScrollableRegion = false
        hasAccessories = false
        accessoriesKey = nil
        accessoriesOrigin = nil
        selectedRange = nil
        selectionLayer.isHidden = true
        selectionLayer.path = nil
        paintedRect = .zero
        colCount = 0
        rowCount = 0
        for band in linearBands { band.release() }
        if !tiles.isEmpty {
            let oldTiles = Array(tiles)
            for (key, band) in oldTiles { recycleTile(key, band) }
        }
        isSparseGrid = false
        shape.isHidden = true
        masksToBounds = false
    }

    private func tileFrame(col: Int, row: Int) -> CGRect {
        let left = paintedRect.minX + CGFloat(col) * Self.bandWidth
        let top = paintedRect.minY + CGFloat(row) * Self.bandHeight
        return CGRect(
            x: left, y: top,
            width: min(Self.bandWidth, paintedRect.maxX - left),
            height: min(Self.bandHeight, paintedRect.maxY - top))
    }

    @MainActor
    private func acquireTile(for key: TileKey, frame: CGRect, scale: CGFloat) -> CanvasBandLayer {
        if let existing = tiles[key] { return existing }
        let band = tilePool.popLast() ?? CanvasBandLayer()
        band.frame = frame
        band.contentsScale = scale
        band.invalidate()
        tiles[key] = band
        addSublayer(band)
        return band
    }

    @MainActor
    private func recycleTile(_ key: TileKey, _ band: CanvasBandLayer) {
        tiles[key] = nil
        band.release()
        band.removeFromSuperlayer()
        if tilePool.count < 16 { tilePool.append(band) }
    }

    @MainActor
    private func configureBands(
        bounds: CGRect, scale: CGFloat, unchangedHeight: CGFloat,
        drawn: [(frame: CGRect, bitmap: BandBitmap?)]
    ) {
        if !bounds.isNull, bounds.width > 0, bounds.height > 0 {
            paintedRect = bounds
            rowCount = Int(ceil(bounds.height / Self.bandHeight))
            colCount = Int(ceil(bounds.width / Self.bandWidth))
        } else {
            paintedRect = .zero
            rowCount = 0
            colCount = 0
        }
        let useSparse = colCount > 1 || rowCount > 16
        if useSparse != isSparseGrid {
            if useSparse {
                while let band = linearBands.popLast() {
                    band.release()
                    band.removeFromSuperlayer()
                    if tilePool.count < 16 { tilePool.append(band) }
                }
            } else if !tiles.isEmpty {
                let oldTiles = Array(tiles)
                for (key, band) in oldTiles { recycleTile(key, band) }
            }
            isSparseGrid = useSparse
        }

        if !useSparse {
            let count = rowCount
            while linearBands.count < count {
                let band = tilePool.popLast() ?? CanvasBandLayer()
                linearBands.append(band)
                addSublayer(band)
            }
            while linearBands.count > count {
                let band = linearBands.removeLast()
                band.release()
                band.removeFromSuperlayer()
                if tilePool.count < 16 { tilePool.append(band) }
            }
            for row in 0..<count {
                updateBand(
                    linearBands[row], frame: tileFrame(col: 0, row: row), scale: scale,
                    unchangedHeight: unchangedHeight, drawn: drawn, requiresExactWidth: false)
            }
            return
        }

        var staleTiles: [(TileKey, CanvasBandLayer)] = []
        for (key, band) in tiles {
            guard key.row < rowCount, key.col < colCount else {
                staleTiles.append((key, band))
                continue
            }
            updateBand(
                band, frame: tileFrame(col: key.col, row: key.row), scale: scale,
                unchangedHeight: unchangedHeight, drawn: drawn, requiresExactWidth: true)
        }
        for (key, band) in staleTiles { recycleTile(key, band) }
        for item in drawn {
            guard let bitmap = item.bitmap else { continue }
            let col = Int(((item.frame.minX - paintedRect.minX) / Self.bandWidth).rounded())
            let row = Int(((item.frame.minY - paintedRect.minY) / Self.bandHeight).rounded())
            guard col >= 0, col < colCount, row >= 0, row < rowCount else { continue }
            let expected = tileFrame(col: col, row: row)
            guard expected == item.frame else { continue }
            let key = TileKey(col: col, row: row)
            if tiles[key] == nil {
                let band = acquireTile(for: key, frame: expected, scale: scale)
                band.show(bitmap, generation: band.generation)
            }
        }
    }

    @MainActor
    private func updateBand(
        _ band: CanvasBandLayer, frame: CGRect, scale: CGFloat, unchangedHeight: CGFloat,
        drawn: [(frame: CGRect, bitmap: BandBitmap?)], requiresExactWidth: Bool
    ) {
        if let bitmap = drawn.first(where: { $0.frame == frame })?.bitmap {
            band.frame = frame
            band.contentsScale = scale
            band.invalidate()
            band.show(bitmap, generation: band.generation)
            return
        }
        let widthMatches = !requiresExactWidth || band.frame.width == frame.width
        if band.isCurrent || band.isPending, band.frame.origin == frame.origin,
            band.frame.height == frame.height, widthMatches, frame.maxY <= unchangedHeight
        {
            if band.frame.width != frame.width { band.frame = frame }
            return
        }
        if band.frame != frame { band.frame = frame }
        band.contentsScale = scale
        band.invalidate()
    }

    private func configureShape(palette: TextPalette) {
        guard let bg = content.backgroundShape else {
            shape.isHidden = true
            masksToBounds = false
            return
        }
        shape.isHidden = false
        shape.frame = bg.frame
        shape.backgroundColor = bg.fill.resolve(with: palette)
        shape.cornerRadius = bg.cornerRadius
        shape.maskedCorners = Self.allCorners
        shape.borderWidth = bg.borderWidth
        shape.borderColor = bg.borderColor?.resolve(with: palette)
        masksToBounds = false
    }

    private static let allCorners: CACornerMask = [
        .layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner,
    ]
}
