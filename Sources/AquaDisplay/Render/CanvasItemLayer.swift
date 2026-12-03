import IOSurface
import QuartzCore

public final class CanvasBandLayer: CALayer {
    public private(set) var generation = 0
    public private(set) var shownGeneration: Int?
    public var pendingGeneration: Int?
    private var oldestWanted = 0
    private var shownColorSpaceName: String?

    public var isCurrent: Bool { shownGeneration == generation }
    public var isPending: Bool { pendingGeneration == generation }

    public override init() {
        super.init()
        needsDisplayOnBoundsChange = false
        isOpaque = false
        // Bitmaps can be larger than the band (pooled surface sizes) or stale after a resize: pin their
        // top-left corner and clip. Gravity "bottom" is minimum Y, the visual top in UIKit and in the
        // flipped AppKit layer tree.
        contentsGravity = .bottomLeft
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
        replaceContents(with: bitmap)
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

    // Batch retired IOSurfaces on MainActor and recycle/release them off-main on the next runloop turn,
    // after CA::Transaction::commit() has dropped its own reference so the background thread holds
    // the final reference and VM teardown never stalls the main thread.
    @MainActor private static var retiredSurfaces: [BandBitmap] = []
    @MainActor private static var isSurfaceDrainScheduled = false

    @MainActor
    private func replaceContents(with bitmap: BandBitmap?) {
        let previousColorSpace = shownColorSpaceName
        shownColorSpaceName = bitmap?.colorSpaceName
        let old: BandBitmap? = autoreleasepool {
            let previous = (contents as? IOSurface).map {
                BandBitmap(surface: $0, colorSpaceName: previousColorSpace)
            }
            contents = bitmap?.surface
            return previous
        }
        guard let old else { return }
        Self.retiredSurfaces.append(old)
        guard !Self.isSurfaceDrainScheduled else { return }
        Self.isSurfaceDrainScheduled = true
        Task { @MainActor in
            Self.isSurfaceDrainScheduled = false
            guard !Self.retiredSurfaces.isEmpty else { return }
            let batch = Self.retiredSurfaces
            Self.retiredSurfaces.removeAll(keepingCapacity: true)
            Task.detached(priority: .utility) { BandRasterizer.recycle(batch) }
        }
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
                frames.append(
                    CGRect(x: left, y: top, width: min(bandWidth, bounds.maxX - left), height: h))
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
    // The painted bounds split into a grid of bands (768 × 512 pt), created only where drawn.
    private var tiles: [TileKey: CanvasBandLayer] = [:]
    private var tilePool: [CanvasBandLayer] = []
    private var paintedRect: CGRect = .zero
    private var colCount = 0
    private var rowCount = 0
    // Created on first use: most items have neither, and hidden layers still cost every commit a visit.
    private var shape: CALayer?
    private var selectionLayer: CAShapeLayer?
    private var selectedRange: Range<Int>?
    private var selectionColor: CGColor?
    private var appearance: DisplayAppearance?
    private var bandColorSpace: CGColorSpace?
    var placementStamp = 0
    var placedFrame: CGRect = .null
    var hasScrollableRegion = false
    var hasAccessories = false
    var accessoriesKey: LayoutKey?
    var accessoriesOrigin: CGPoint?

    public override func action(forKey event: String) -> (any CAAction)? { nil }

    @MainActor
    public func show(
        itemID: String, entry: PreparedEntry, appearance: DisplayAppearance,
        drawsScrollableRegion: Bool,
        scale: CGFloat,
        colorSpace: CGColorSpace = CanvasItemLayer.colorSpace
    ) {
        let sameItem =
            self.itemID == itemID && self.appearance === appearance
            && self.drawsScrollableRegion == drawsScrollableRegion && contentsScale == scale
            && bandColorSpace == colorSpace
        guard
            !sameItem || layoutKey != entry.key
                || content.visualRevision != entry.content.visualRevision
        else {
            return
        }
        let unchanged = sameItem ? entry.content.unchangedHeight(from: content) : 0
        self.itemID = itemID
        layoutKey = entry.key
        self.appearance = appearance
        self.drawsScrollableRegion = drawsScrollableRegion
        contentsScale = scale
        bandColorSpace = colorSpace
        content = entry.content
        configureShape(appearance: appearance)
        configureBands(
            bounds: entry.content.paintedBounds(
                drawsScrollableRegion: drawsScrollableRegion, itemWidth: bounds.width,
                itemHeight: entry.height),
            scale: scale, unchangedHeight: unchanged)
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
        guard let range = selectedRange, let color = selectionColor,
            drawsScrollableRegion || !hasRegion,
            let selectable = content as? any SelectablePreparedItem
        else {
            selectionLayer?.isHidden = true
            selectionLayer?.path = nil
            return
        }
        let path = CGMutablePath()
        for rect in selectable.selectionRects(for: range) { path.addRect(rect) }
        let layer = selectionLayer ?? makeSelectionLayer()
        layer.frame = bounds
        layer.fillColor = color
        layer.path = path
        layer.isHidden = false
    }

    public static let colorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    @MainActor
    public func drawBands(in rect: CGRect, visible: CGRect) {
        drawBands(in: rect, visible: visible, frameDraws: nil)
    }

    @MainActor
    func drawBands(in rect: CGRect, visible: CGRect, frameDraws: FrameBandDraws?) {
        guard let appearance, colCount > 0, rowCount > 0, !rect.isNull, !rect.isEmpty else {
            return
        }
        let draws = frameDraws ?? FrameBandDraws()
        defer { if frameDraws == nil { draws.draw() } }
        let minCol = max(0, Int(floor((rect.minX - paintedRect.minX) / Self.bandWidth)))
        let maxCol = min(
            colCount - 1, Int(floor((rect.maxX - paintedRect.minX - 0.001) / Self.bandWidth)))
        let minRow = max(0, Int(floor((rect.minY - paintedRect.minY) / Self.bandHeight)))
        let maxRow = min(
            rowCount - 1, Int(floor((rect.maxY - paintedRect.minY - 0.001) / Self.bandHeight)))
        guard minCol <= maxCol, minRow <= maxRow else { return }
        for row in minRow...maxRow {
            for col in minCol...maxCol {
                let frame = tileFrame(col: col, row: row)
                guard frame.intersects(rect) else { continue }
                submitBand(
                    tile(TileKey(col: col, row: row), frame: frame), appearance: appearance,
                    visible: visible, draws: draws)
            }
        }
    }

    @MainActor
    private func submitBand(
        _ band: CanvasBandLayer, appearance: DisplayAppearance, visible: CGRect,
        draws: FrameBandDraws
    ) {
        guard !band.isCurrent else { return }
        let syncForVisible = !visible.isNull && band.frame.intersects(visible)
        guard syncForVisible || !band.isPending else { return }
        let raster = BandRaster(
            content: content, appearance: appearance, drawsScrollableRegion: drawsScrollableRegion,
            rect: band.frame,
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
            let dx = max(0, band.frame.minX - visible.maxX, visible.minX - band.frame.maxX)
            distance = dx + dy
        }
        RasterQueue.shared.submit(band, raster: raster, priority: distance)
    }

    @MainActor
    public func releaseBands(outside rect: CGRect) {
        for (key, band) in tiles where !band.frame.intersects(rect) { recycle(key, band) }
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
        selectionLayer?.isHidden = true
        selectionLayer?.path = nil
        paintedRect = .zero
        colCount = 0
        rowCount = 0
        for (key, band) in tiles { recycle(key, band) }
        shape?.isHidden = true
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
    private func tile(_ key: TileKey, frame: CGRect) -> CanvasBandLayer {
        if let existing = tiles[key] { return existing }
        let band = tilePool.popLast() ?? CanvasBandLayer()
        band.frame = frame
        band.contentsScale = contentsScale
        band.invalidate()
        tiles[key] = band
        addSublayer(band)
        return band
    }

    @MainActor
    private func recycle(_ key: TileKey, _ band: CanvasBandLayer) {
        tiles[key] = nil
        band.release()
        band.removeFromSuperlayer()
        if tilePool.count < 16 { tilePool.append(band) }
    }

    @MainActor
    private func configureBands(bounds: CGRect, scale: CGFloat, unchangedHeight: CGFloat) {
        let hasPaint = !bounds.isNull && bounds.width > 0 && bounds.height > 0
        paintedRect = hasPaint ? bounds : .zero
        rowCount = hasPaint ? Int(ceil(bounds.height / Self.bandHeight)) : 0
        colCount = hasPaint ? Int(ceil(bounds.width / Self.bandWidth)) : 0
        for (key, band) in tiles {
            guard key.row < rowCount, key.col < colCount else {
                recycle(key, band)
                continue
            }
            let frame = tileFrame(col: key.col, row: key.row)
            // A single-column band keeps its bitmap when only the painted width changed: its lines did not.
            let widthMatches = colCount == 1 || band.frame.width == frame.width
            if band.isCurrent || band.isPending, band.frame.origin == frame.origin,
                band.frame.height == frame.height,
                widthMatches, frame.maxY <= unchangedHeight
            {
                if band.frame.width != frame.width { band.frame = frame }
                continue
            }
            if band.frame != frame { band.frame = frame }
            band.contentsScale = scale
            band.invalidate()
        }
    }

    private func configureShape(appearance: DisplayAppearance) {
        guard let bg = content.backgroundShape else {
            shape?.isHidden = true
            return
        }
        let shape = self.shape ?? makeShape()
        shape.isHidden = false
        shape.frame = bg.frame
        shape.backgroundColor = appearance.colors.resolve(bg.fill)
        shape.cornerRadius = bg.cornerRadius
        shape.borderWidth = bg.borderWidth
        shape.borderColor = bg.borderColor.flatMap(appearance.colors.resolve)
    }

    // Below the selection and the bands.
    private func makeShape() -> CALayer {
        let layer = CALayer()
        insertSublayer(layer, at: 0)
        shape = layer
        return layer
    }

    // Above the background shape, below the bands so text draws over the highlight.
    private func makeSelectionLayer() -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.actions = [
            "path": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull(),
            "fillColor": NSNull(),
        ]
        if let shape { insertSublayer(layer, above: shape) } else { insertSublayer(layer, at: 0) }
        selectionLayer = layer
        return layer
    }
}
