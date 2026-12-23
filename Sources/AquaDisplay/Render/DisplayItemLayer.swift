import AquaText
import IOSurface
import QuartzCore

final class DisplayBandLayer: CALayer {
    private(set) var generation = 0
    private(set) var shownGeneration: Int?
    var pendingGeneration: Int?
    private var oldestWanted = 0
    private var shownColorSpaceKey: ColorSpaceKey?

    var isCurrent: Bool { shownGeneration == generation }
    var isPending: Bool { pendingGeneration == generation }

    override init() {
        super.init()
        needsDisplayOnBoundsChange = false
        isOpaque = false
        // Bitmaps can be larger than the band (pooled surface sizes) or stale after a resize: pin their
        // top-left corner and clip. Gravity "bottom" is minimum Y, the visual top in UIKit and in the
        // flipped AppKit layer tree.
        contentsGravity = .bottomLeft
        masksToBounds = true
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func action(forKey event: String) -> (any CAAction)? { nil }

    func invalidate() {
        generation &+= 1
    }

    func wants(_ generation: Int) -> Bool {
        generation >= oldestWanted && shownGeneration.map { generation > $0 } ?? true
    }

    @MainActor
    func show(_ bitmap: BandBitmap?, generation: Int) {
        replaceContents(with: bitmap)
        shownGeneration = generation
        if pendingGeneration == generation { pendingGeneration = nil }
    }

    @MainActor
    func release() {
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
    static func discardRetiredSurfaces() {
        guard !retiredSurfaces.isEmpty else { return }
        let batch = retiredSurfaces
        retiredSurfaces.removeAll(keepingCapacity: true)
        releaseOffMain(consume batch)
    }

    @MainActor
    private func replaceContents(with bitmap: BandBitmap?) {
        let previousColorSpace = shownColorSpaceKey
        shownColorSpaceKey = bitmap?.colorSpaceKey
        let old: BandBitmap? = autoreleasepool {
            let previous = (contents as? IOSurface).flatMap { surface in
                previousColorSpace.map { BandBitmap(surface: surface, colorSpaceKey: $0) }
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
            BandRasterizer.recycleOffMain(consume batch)
        }
    }
}

final class DisplayItemLayer: CALayer {
    static let bandWidth: CGFloat = 768
    static let bandHeight: CGFloat = 512
    // Keep CAShapeLayer backing textures under Metal's 16,384 px limit even at 3x scale.
    static let maxSelectionLayerDimension: CGFloat = 4096

    private struct TileKey: Hashable {
        let col: Int
        let row: Int
    }

    /// All per-mounted-item state bundled into one value so `resetForReuse()` cannot forget a field.
    private struct MountedState {
        var itemID: String?
        var layoutKey: LayoutKey?
        var content: any DisplayPreparedItem = EmptyPreparedItem()
        var paintedRect: CGRect = .zero
        var colCount = 0
        var rowCount = 0
        var selectedRange: Range<Int>?
        var selectionColor: CGColor?
        var selectionWindow: CGRect = .null
        var drawnSelectionRect: CGRect = .null
        var appearance: DisplayAppearance?
        var bandColorSpace: CGColorSpace?
        var placedFrame: CGRect = .null
        var hasScrollableRegion = false
        var hasOverlays = false
        var overlaysKey: LayoutKey?
        var overlaysVisualRevision = 0
        var overlaysOrigin: CGPoint?
        var overlaysToShow: [DisplayOverlaySlot]?
    }

    private var mounted = MountedState()
    var itemID: String? { mounted.itemID }
    var layoutKey: LayoutKey? { mounted.layoutKey }
    var content: any DisplayPreparedItem { mounted.content }
    // The painted bounds split into a grid of bands (768 x 512 pt), created only where drawn.
    private var tiles: [TileKey: DisplayBandLayer] = [:]
    private var tilePool: [DisplayBandLayer] = []
    private static let maxPooledBands = 16
    // Created on first use: most items have neither, and hidden layers still cost every commit a visit.
    private var shape: CALayer?
    private var imageLayers: [(token: String, layer: DisplayImageLayer)] = []
    private var imageLayerPool: [DisplayImageLayer] = []
    private static let maxPooledImageLayers = 16
    private var selectionLayer: CAShapeLayer?
    var placementStamp = 0
    var placedFrame: CGRect {
        get { mounted.placedFrame }
        set { mounted.placedFrame = newValue }
    }
    var hasScrollableRegion: Bool {
        get { mounted.hasScrollableRegion }
        set { mounted.hasScrollableRegion = newValue }
    }
    var hasOverlays: Bool {
        get { mounted.hasOverlays }
        set { mounted.hasOverlays = newValue }
    }
    var overlaysKey: LayoutKey? {
        get { mounted.overlaysKey }
        set { mounted.overlaysKey = newValue }
    }
    var overlaysVisualRevision: Int {
        get { mounted.overlaysVisualRevision }
        set { mounted.overlaysVisualRevision = newValue }
    }
    var overlaysOrigin: CGPoint? {
        get { mounted.overlaysOrigin }
        set { mounted.overlaysOrigin = newValue }
    }
    /// The app's overlays that weren't shown yet.
    var overlaysToShow: [DisplayOverlaySlot]? {
        get { mounted.overlaysToShow }
        set { mounted.overlaysToShow = newValue }
    }

    override func action(forKey event: String) -> (any CAAction)? { nil }

    @MainActor
    func show(
        itemID: String, entry: PreparedEntry, appearance: DisplayAppearance,
        scale: CGFloat,
        colorSpace: CGColorSpace = DisplayRasterizer.defaultColorSpace
    ) {
        let sameItem =
            mounted.itemID == itemID && mounted.appearance === appearance
            && contentsScale == scale
            && mounted.bandColorSpace == colorSpace
        guard
            !sameItem || mounted.layoutKey != entry.key
                || mounted.content.visualRevision != entry.content.visualRevision
        else {
            return
        }
        let unchanged = sameItem ? entry.content.unchangedHeight(from: mounted.content) : 0
        mounted.itemID = itemID
        mounted.layoutKey = entry.key
        mounted.appearance = appearance
        contentsScale = scale
        mounted.bandColorSpace = colorSpace
        mounted.content = entry.content
        configureShape(appearance: appearance)
        configureBands(
            bounds: entry.content.paintedBounds(
                in: CGSize(width: bounds.width, height: entry.size.height)),
            scale: scale, unchangedHeight: unchanged)
        if mounted.selectedRange != nil { drawSelection() }
    }

    func showSelection(_ range: Range<Int>?, color: CGColor) {
        guard range != mounted.selectedRange || color != mounted.selectionColor else { return }
        mounted.selectedRange = range
        mounted.selectionColor = color
        drawSelection()
    }

    private var exceedsSelectionLayerCap: Bool {
        bounds.width > Self.maxSelectionLayerDimension
            || bounds.height > Self.maxSelectionLayerDimension
    }

    private func clampedSelectionWindow(for rect: CGRect, visible: CGRect) -> CGRect {
        let base = rect.intersection(bounds)
        guard !base.isNull, !base.isEmpty else { return .null }
        let limit = Self.maxSelectionLayerDimension
        let w = min(base.width, limit)
        let h = min(base.height, limit)
        let centerX = visible.isNull ? base.midX : visible.midX
        let centerY = visible.isNull ? base.midY : visible.midY
        let x =
            base.width <= limit
            ? base.minX
            : min(max(bounds.minX, centerX - w / 2), bounds.maxX - w)
        let y =
            base.height <= limit
            ? base.minY
            : min(max(bounds.minY, centerY - h / 2), bounds.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func drawSelection() {
        let hasRegion = (mounted.content as? any ScrollableRegionPreparedItem)?.scrollableRegion != nil
        guard let range = mounted.selectedRange, let color = mounted.selectionColor,
            !hasRegion,
            let selectable = mounted.content as? any SelectablePreparedItem
        else {
            selectionLayer?.isHidden = true
            selectionLayer?.path = nil
            mounted.drawnSelectionRect = .null
            return
        }
        let oversized = exceedsSelectionLayerCap
        let frame: CGRect
        if !oversized {
            frame = bounds
        } else if !mounted.selectionWindow.isNull {
            frame = mounted.selectionWindow
        } else {
            frame = CGRect(
                x: bounds.minX, y: bounds.minY,
                width: min(bounds.width, Self.maxSelectionLayerDimension),
                height: min(bounds.height, Self.maxSelectionLayerDimension))
        }
        let path = CGMutablePath()
        if oversized {
            for rect in selectable.selectionRects(for: range) {
                let clipped = rect.intersection(frame)
                guard !clipped.isNull, !clipped.isEmpty else { continue }
                path.addRect(clipped.offsetBy(dx: -frame.minX, dy: -frame.minY))
            }
        } else {
            for rect in selectable.selectionRects(for: range) { path.addRect(rect) }
        }
        let layer = selectionLayer ?? makeSelectionLayer()
        layer.frame = frame
        layer.fillColor = color
        layer.path = path
        layer.isHidden = false
        mounted.drawnSelectionRect = frame
    }

    @MainActor
    func drawBands(in rect: CGRect, visible: CGRect, frameDraws: FrameBandDraws? = nil) {
        if exceedsSelectionLayerCap {
            mounted.selectionWindow = clampedSelectionWindow(for: rect, visible: visible)
            if mounted.selectedRange != nil {
                let required =
                    visible.isNull ? mounted.selectionWindow : visible.intersection(mounted.selectionWindow)
                if !required.isNull, !required.isEmpty, !mounted.drawnSelectionRect.contains(required) {
                    drawSelection()
                }
            }
        }
        guard let appearance = mounted.appearance, mounted.colCount > 0, mounted.rowCount > 0,
            !rect.isNull, !rect.isEmpty
        else {
            return
        }
        let draws = frameDraws ?? FrameBandDraws()
        defer { if frameDraws == nil { draws.draw() } }
        let minCol = max(0, Int(floor((rect.minX - mounted.paintedRect.minX) / Self.bandWidth)))
        let maxCol = min(
            mounted.colCount - 1,
            Int(floor((rect.maxX - mounted.paintedRect.minX - 0.001) / Self.bandWidth)))
        let minRow = max(0, Int(floor((rect.minY - mounted.paintedRect.minY) / Self.bandHeight)))
        let maxRow = min(
            mounted.rowCount - 1,
            Int(floor((rect.maxY - mounted.paintedRect.minY - 0.001) / Self.bandHeight)))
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
        _ band: DisplayBandLayer, appearance: DisplayAppearance, visible: CGRect,
        draws: FrameBandDraws
    ) {
        guard !band.isCurrent else { return }
        let syncForVisible = !visible.isNull && band.frame.intersects(visible)
        guard syncForVisible || !band.isPending else { return }
        let raster = BandRaster(
            content: mounted.content, appearance: appearance, rect: band.frame,
            scale: contentsScale,
            colorSpace: mounted.bandColorSpace ?? DisplayRasterizer.defaultColorSpace)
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
    func releaseBands(outside rect: CGRect) {
        for (key, band) in tiles where !band.frame.intersects(rect) { recycle(key, band) }
    }

    @MainActor
    func resetForReuse() {
        mounted = MountedState()
        selectionLayer?.isHidden = true
        selectionLayer?.path = nil
        for (key, band) in tiles { recycle(key, band) }
        releaseImageLayers()
        shape?.isHidden = true
    }

    private func tileFrame(col: Int, row: Int) -> CGRect {
        let left = mounted.paintedRect.minX + CGFloat(col) * Self.bandWidth
        let top = mounted.paintedRect.minY + CGFloat(row) * Self.bandHeight
        return CGRect(
            x: left, y: top,
            width: min(Self.bandWidth, mounted.paintedRect.maxX - left),
            height: min(Self.bandHeight, mounted.paintedRect.maxY - top))
    }

    @MainActor
    private func tile(_ key: TileKey, frame: CGRect) -> DisplayBandLayer {
        if let existing = tiles[key] { return existing }
        let band = tilePool.popLast() ?? DisplayBandLayer()
        band.frame = frame
        band.contentsScale = contentsScale
        band.invalidate()
        tiles[key] = band
        addSublayer(band)
        return band
    }

    @MainActor
    private func recycle(_ key: TileKey, _ band: DisplayBandLayer) {
        tiles[key] = nil
        band.release()
        band.removeFromSuperlayer()
        if tilePool.count < Self.maxPooledBands { tilePool.append(band) }
    }

    @MainActor
    private func configureBands(bounds: CGRect, scale: CGFloat, unchangedHeight: CGFloat) {
        let hasPaint =
            !bounds.isNull && !bounds.isInfinite
            && bounds.width.isFinite && bounds.height.isFinite
            && bounds.width > 0 && bounds.height > 0
        mounted.paintedRect = hasPaint ? bounds : .zero
        mounted.rowCount = hasPaint ? Int(ceil(bounds.height / Self.bandHeight)) : 0
        mounted.colCount = hasPaint ? Int(ceil(bounds.width / Self.bandWidth)) : 0
        for (key, band) in tiles {
            guard key.row < mounted.rowCount, key.col < mounted.colCount else {
                recycle(key, band)
                continue
            }
            let frame = tileFrame(col: key.col, row: key.row)
            // A single-column band keeps its bitmap when only the painted width changed: its lines did not.
            let widthMatches = mounted.colCount == 1 || band.frame.width == frame.width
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

    private func makeShape() -> CALayer {
        let layer = CALayer()
        insertSublayer(layer, at: 0)
        shape = layer
        return layer
    }

    var hasImageLayers: Bool { !imageLayers.isEmpty }
    var imageLayerTokens: [String] { imageLayers.map(\.token) }

    @MainActor
    func syncImageLayers(for slots: [DisplayImageSlot]) -> (
        entries: [(token: String, layer: DisplayImageLayer)], removedTokens: [String]
    ) {
        // Zero-allocation fast path for steady-state scrolling when slot IDs match in order.
        if slots.count == imageLayers.count {
            var exactMatch = true
            for index in slots.indices where imageLayers[index].token != slots[index].id {
                exactMatch = false
                break
            }
            if exactMatch { return (imageLayers, []) }
        }

        // Disambiguate duplicate slot IDs within one item so every sublayer stays tracked.
        var usedTokens: Set<String> = []
        usedTokens.reserveCapacity(slots.count)
        let desiredTokens: [String] = slots.map { slot in
            if usedTokens.insert(slot.id).inserted { return slot.id }
            var suffix = 1
            while !usedTokens.insert("\(slot.id)#\(suffix)").inserted { suffix += 1 }
            return "\(slot.id)#\(suffix)"
        }

        var remaining = Dictionary(uniqueKeysWithValues: imageLayers.map { ($0.token, $0.layer) })
        let desiredSet = Set(desiredTokens)
        var removedTokens: [String] = []
        for (token, layer) in imageLayers where !desiredSet.contains(token) {
            remaining.removeValue(forKey: token)
            recycleImageLayer(layer)
            removedTokens.append(token)
        }

        let baseIndex = shape == nil ? 0 : 1
        var nextEntries: [(token: String, layer: DisplayImageLayer)] = []
        nextEntries.reserveCapacity(slots.count)
        for (offset, token) in desiredTokens.enumerated() {
            let targetIndex = UInt32(min(baseIndex + offset, sublayers?.count ?? 0))
            let layer: DisplayImageLayer
            if let existing = remaining.removeValue(forKey: token) {
                layer = existing
                if let sublayers, Int(targetIndex) < sublayers.count,
                    sublayers[Int(targetIndex)] !== layer
                {
                    insertSublayer(layer, at: targetIndex)
                }
            } else {
                layer = imageLayerPool.popLast() ?? DisplayImageLayer()
                insertSublayer(layer, at: targetIndex)
            }
            nextEntries.append((token: token, layer: layer))
        }
        imageLayers = nextEntries
        return (nextEntries, removedTokens)
    }

    @MainActor
    @discardableResult
    func releaseImageLayers() -> [String] {
        guard !imageLayers.isEmpty else { return [] }
        let removed = imageLayers.map(\.token)
        for entry in imageLayers { recycleImageLayer(entry.layer) }
        imageLayers.removeAll(keepingCapacity: true)
        return removed
    }

    @MainActor
    func drainImageLayerPool() {
        imageLayerPool.removeAll()
    }

    @MainActor
    private func recycleImageLayer(_ layer: DisplayImageLayer) {
        layer.resetForReuse()
        layer.removeFromSuperlayer()
        if imageLayerPool.count < Self.maxPooledImageLayers { imageLayerPool.append(layer) }
    }

    // Above the background shape and image layers, below the bands so text draws over the highlight.
    private func makeSelectionLayer() -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.masksToBounds = true
        layer.actions = [
            "path": NSNull(), "hidden": NSNull(), "bounds": NSNull(), "position": NSNull(),
            "fillColor": NSNull(),
        ]
        let baseIndex = (shape == nil ? 0 : 1) + imageLayers.count
        insertSublayer(layer, at: UInt32(min(baseIndex, sublayers?.count ?? 0)))
        selectionLayer = layer
        return layer
    }
}
