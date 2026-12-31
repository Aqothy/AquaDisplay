import AquaText
import IOSurface
import QuartzCore

/// Shows a part of an item as a bitmap.
final class DisplayBandLayer: CALayer {
    /// Counts what it is to show, so that a bitmap of what that was before isn't put in.
    private(set) var generation = 0
    private(set) var isCurrent = false
    /// Whether its bitmap is drawn in the background.
    var isPending = false
    private var bitmap: BandBitmap?

    override init() {
        super.init()
        needsDisplayOnBoundsChange = false
        isOpaque = false
        // The bitmap can be larger, or of an earlier size: its top left shows. Gravity "bottom" is minimum Y, which is
        // the visual top in UIKit and in the flipped AppKit layer tree.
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

    /// What it shows isn't what it is to show any more.
    func invalidate() {
        generation += 1
        (isCurrent, isPending) = (false, false)
    }

    @MainActor
    func show(_ bitmap: BandBitmap?) {
        contents = bitmap?.surface
        if let old = self.bitmap { SpareBitmaps.shared.add(old) }
        self.bitmap = bitmap
        (isCurrent, isPending) = (true, false)
    }

    @MainActor
    func release() {
        show(nil)
        invalidate()
    }
}

final class DisplayItemLayer: CALayer {
    static let bandWidth: CGFloat = 768
    static let bandHeight: CGFloat = 256

    private struct TileKey: Hashable {
        let col: Int
        let row: Int
    }

    /// All per-mounted-item state bundled into one value so `resetForReuse()` cannot forget a field.
    struct MountedState {
        var itemID: String?
        var layoutKey: LayoutKey?
        var content: any DisplayPreparedItem = EmptyPreparedItem()
        var paintedRect: CGRect = .zero
        var colCount = 0
        var rowCount = 0
        var selectedRange: Range<Int>?
        var selectionColor: CGColor?
        /// The part that has a highlight: what shows and a screen around it, as a layer can only be 16,384 pixels tall.
        var selectionRect: CGRect = .null
        var appearance: DisplayAppearance?
        var bandColorSpace: CGColorSpace?
        var placedFrame: CGRect = .null
        var hasScrollableRegion = false
        var hasOverlays = false
        var overlaysKey: LayoutKey?
        var overlaysVisualRevision = 0
        var overlaysOrigin: CGPoint?
        /// The app's overlays that weren't shown yet.
        var overlaysToShow: [DisplayOverlaySlot]?
    }

    var mounted = MountedState()
    var itemID: String? { mounted.itemID }
    var layoutKey: LayoutKey? { mounted.layoutKey }
    var content: any DisplayPreparedItem { mounted.content }
    // The painted bounds split into a grid of bands, created only where drawn.
    private var tiles: [TileKey: DisplayBandLayer] = [:]
    // Created on first use: most items have neither, and hidden layers still cost every commit a visit.
    private var shape: CALayer?
    private(set) var imageLayers: [DisplayImageLayer] = []
    private var selectionLayer: CAShapeLayer?
    var placementStamp = 0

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
        let isSameWidth = mounted.layoutKey?.width == entry.key.width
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
            scale: scale, unchangedHeight: unchanged, isSameWidth: isSameWidth)
        if mounted.selectedRange != nil { drawSelection() }
    }

    func showSelection(_ range: Range<Int>?, color: CGColor) {
        guard range != mounted.selectedRange || color != mounted.selectionColor else { return }
        mounted.selectedRange = range
        mounted.selectionColor = color
        drawSelection()
    }

    private func drawSelection() {
        selectionLayer?.path = nil
        let rect = mounted.selectionRect
        guard let range = mounted.selectedRange, let color = mounted.selectionColor, !rect.isNull,
            // A region that scrolls sideways draws its own.
            (mounted.content as? any ScrollableRegionPreparedItem)?.scrollableRegion == nil,
            let text = mounted.content as? any SelectablePreparedItem
        else { return }
        let path = CGMutablePath()
        for line in text.selectionRects(for: range) where line.intersects(rect) {
            path.addRect(line.intersection(rect).offsetBy(dx: -rect.minX, dy: -rect.minY))
        }
        let layer = selectionLayer ?? makeSelectionLayer()
        layer.frame = rect
        layer.fillColor = color
        layer.path = path
    }

    @MainActor
    func drawBands(in rect: CGRect, visible: CGRect, frameDraws: FrameBandDraws? = nil) {
        let shown = visible.intersection(bounds)
        if !shown.isEmpty, !mounted.selectionRect.contains(shown) {
            mounted.selectionRect = visible.insetBy(dx: -visible.width, dy: -visible.height).intersection(bounds)
            if mounted.selectedRange != nil { drawSelection() }
        }
        guard let appearance = mounted.appearance, !rect.isNull, !rect.isEmpty else { return }
        let draws = frameDraws ?? FrameBandDraws()
        defer { if frameDraws == nil { draws.draw() } }
        let minCol = max(0, Int(floor((rect.minX - mounted.paintedRect.minX) / Self.bandWidth)))
        let maxCol = min(
            mounted.colCount - 1,
            Int(floor((rect.maxX - mounted.paintedRect.minX) / Self.bandWidth)))
        let minRow = max(0, Int(floor((rect.minY - mounted.paintedRect.minY) / Self.bandHeight)))
        let maxRow = min(
            mounted.rowCount - 1,
            Int(floor((rect.maxY - mounted.paintedRect.minY) / Self.bandHeight)))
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
        let isVisible = !visible.isNull && band.frame.intersects(visible)
        guard isVisible || !band.isPending else { return }
        let raster = BandRaster(
            content: mounted.content, appearance: appearance, rect: band.frame, scale: contentsScale,
            colorSpace: mounted.bandColorSpace ?? DisplayRasterizer.defaultColorSpace)
        if isVisible {
            draws.add(band, raster)
        } else {
            RasterQueue.shared.submit(band, raster, distance: visible.isNull ? 0 : band.frame.verticalDistance(to: visible))
        }
    }

    @MainActor
    func releaseBands(outside rect: CGRect) {
        for (key, band) in tiles where !band.frame.intersects(rect) { remove(band, at: key) }
    }

    @MainActor
    func resetForReuse() {
        mounted = MountedState()
        selectionLayer?.path = nil
        releaseBands(outside: .null)
        syncImageLayers(for: [])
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
        let band = DisplayBandLayer()
        band.frame = frame
        band.contentsScale = contentsScale
        tiles[key] = band
        addSublayer(band)
        return band
    }

    @MainActor
    private func remove(_ band: DisplayBandLayer, at key: TileKey) {
        tiles[key] = nil
        band.release()
        band.removeFromSuperlayer()
    }

    @MainActor
    private func configureBands(bounds: CGRect, scale: CGFloat, unchangedHeight: CGFloat, isSameWidth: Bool) {
        let hasPaint =
            !bounds.isNull && !bounds.isInfinite
            && bounds.width.isFinite && bounds.height.isFinite
            && bounds.width > 0 && bounds.height > 0
        mounted.paintedRect = hasPaint ? bounds : .zero
        mounted.rowCount = hasPaint ? Int(ceil(bounds.height / Self.bandHeight)) : 0
        mounted.colCount = hasPaint ? Int(ceil(bounds.width / Self.bandWidth)) : 0
        for (key, band) in tiles {
            guard key.row < mounted.rowCount, key.col < mounted.colCount else {
                remove(band, at: key)
                continue
            }
            let frame = tileFrame(col: key.col, row: key.row)
            // A single-column band keeps its bitmap when only the painted width changed: its lines did not. A wider item
            // may show what the edge of the narrower one cut off.
            let widthMatches = band.frame.width == frame.width || mounted.colCount == 1 && isSameWidth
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

    /// Gives each of `slots` a layer, in order: the one it had, if any.
    @MainActor
    func syncImageLayers(for slots: [DisplayImageSlot]) {
        guard !imageLayers.elementsEqual(slots, by: { $0.slot?.id == $1.id }) else { return }
        // Slots are told apart by order too, since an app may use an ID twice.
        var unused = Dictionary(grouping: imageLayers) { $0.slot?.id }
        imageLayers = slots.map { slot in
            guard let first = unused[slot.id]?.first else { return DisplayImageLayer() }
            unused[slot.id]?.removeFirst()
            return first
        }
        for layer in unused.values.joined() {
            layer.release()
            layer.removeFromSuperlayer()
        }
        let start = shape == nil ? 0 : 1
        for (index, layer) in zip(start..., imageLayers) {
            let current = sublayers ?? []
            if index >= current.count || current[index] !== layer { insertSublayer(layer, at: UInt32(index)) }
        }
    }

    // Above the background shape and image layers, below the bands so text draws over the highlight.
    private func makeSelectionLayer() -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.masksToBounds = true
        layer.actions = [
            "path": NSNull(), "bounds": NSNull(), "position": NSNull(),
            "fillColor": NSNull(),
        ]
        let baseIndex = (shape == nil ? 0 : 1) + imageLayers.count
        insertSublayer(layer, at: UInt32(min(baseIndex, sublayers?.count ?? 0)))
        selectionLayer = layer
        return layer
    }
}
