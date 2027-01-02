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

    /// Where a band is among the others.
    private struct BandPlace: Hashable {
        let column: Int
        let row: Int
    }

    private(set) var entry: PreparedEntry?
    var itemID: String? { entry?.itemID }
    private var appearance: DisplayAppearance?
    private var colorSpace: CGColorSpace?
    /// The part that is drawn.
    private var painted: CGRect = .null
    /// What was near the view, as bands are made only where something shows.
    private var bands: [BandPlace: DisplayBandLayer] = [:]
    private var selection: (range: Range<Int>, color: CGColor)?
    private var findMatches: DisplayController.FindHighlights?
    /// The part that has highlights: what shows and a screen around it, as a layer can only be 16,384 pixels tall.
    private var highlightedRect: CGRect = .null
    // Created on first use: most items have neither, and hidden layers still cost every commit a visit.
    private var shape: CALayer?
    private var selectionLayer: CAShapeLayer?
    private var findLayer: CAShapeLayer?
    private var activeFindLayer: CAShapeLayer?
    private(set) var imageLayers: [DisplayImageLayer] = []

    override init() {
        super.init()
        // So that its frame is exactly the one it was given.
        anchorPoint = .zero
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func action(forKey event: String) -> (any CAAction)? { nil }

    /// Whether that is not what it showed already.
    @MainActor @discardableResult
    func show(
        _ entry: PreparedEntry, appearance: DisplayAppearance, scale: CGFloat, colorSpace: CGColorSpace = DisplayRasterizer.defaultColorSpace
    ) -> Bool {
        let looksSame =
            self.entry?.itemID == entry.itemID && self.appearance === appearance && contentsScale == scale
            && self.colorSpace == colorSpace
        guard !looksSame || self.entry?.key != entry.key || self.entry?.content.visualRevision != entry.content.visualRevision
        else { return false }
        let unchangedHeight = looksSame ? self.entry.map { entry.content.unchangedHeight(from: $0.content) } ?? 0 : 0
        let isSameWidth = self.entry?.key.width == entry.key.width
        (self.entry, self.appearance, self.colorSpace, contentsScale) = (entry, appearance, colorSpace, scale)
        showShape(entry.content.backgroundShape, appearance)
        let bounds = entry.content.paintedBounds(in: CGSize(width: self.bounds.width, height: entry.size.height))
        let area = bounds.width * bounds.height
        painted = area > 0 && area.isFinite ? bounds : .null
        keepBands(above: unchangedHeight, isSameWidth: isSameWidth)
        drawSelection()
        drawFindMatches()
        return true
    }

    func showSelection(_ range: Range<Int>?, color: CGColor) {
        guard range != selection?.range || range != nil && color != selection?.color else { return }
        selection = range.map { ($0, color) }
        drawSelection()
    }

    private func drawSelection() {
        selectionLayer?.path = nil
        let rect = highlightedRect
        // A region that scrolls sideways draws its own.
        guard let selection, !rect.isNull, let entry, entry.scrollableRegion == nil,
            let text = entry.content as? any SelectablePreparedItem
        else { return }
        fill(text.selectionRects(for: selection.range), selection.color, in: \.selectionLayer)
    }

    func showFindMatches(_ matches: DisplayController.FindHighlights?) {
        guard matches != findMatches else { return }
        findMatches = matches
        drawFindMatches()
    }

    private func drawFindMatches() {
        findLayer?.path = nil
        activeFindLayer?.path = nil
        let rect = highlightedRect
        guard let findMatches, !rect.isNull, let entry, entry.scrollableRegion == nil, let appearance else { return }
        let (ranges, active) = (findMatches.ranges, findMatches.active ?? findMatches.ranges.endIndex)
        let others = [ranges[..<active], ranges[active...].dropFirst()].flatMap { entry.content.findRects($0, in: rect) }
        fill(others, appearance.findMatchColor, cornerRadius: 2.5, in: \.findLayer)
        fill(entry.content.findRects(ranges[active...].prefix(1), in: rect), appearance.activeFindMatchColor, cornerRadius: 2.5, in: \.activeFindLayer)
    }

    /// The layer is made on first use.
    private func fill(
        _ rects: [CGRect], _ color: CGColor, cornerRadius: CGFloat = 0, in layer: ReferenceWritableKeyPath<DisplayItemLayer, CAShapeLayer?>
    ) {
        let (shown, path) = (highlightedRect, CGMutablePath())
        for rect in rects where rect.intersects(shown) {
            let rect = rect.intersection(shown).offsetBy(dx: -shown.minX, dy: -shown.minY)
            let radius = min(cornerRadius, rect.width / 2, rect.height / 2)
            path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
        }
        guard !path.isEmpty else { return }
        let filled = self[keyPath: layer] ?? makeHighlightLayer()
        self[keyPath: layer] = filled
        (filled.frame, filled.fillColor, filled.path) = (shown, color, path)
    }

    @MainActor
    func drawBands(in rect: CGRect, visible: CGRect, frameDraws: FrameBandDraws? = nil) {
        let shown = visible.intersection(bounds)
        if !shown.isEmpty, !highlightedRect.contains(shown) || !bounds.contains(highlightedRect) {
            highlightedRect = visible.insetBy(dx: -visible.width, dy: -visible.height).intersection(bounds)
            drawSelection()
            drawFindMatches()
        }
        guard let entry, let appearance, let colorSpace else { return }
        let draws = frameDraws ?? FrameBandDraws()
        for place in places(in: rect) {
            let band = bands[place] ?? makeBand(at: place)
            let isVisible = band.frame.intersects(visible)
            guard !band.isCurrent, isVisible || !band.isPending else { continue }
            let raster = BandRaster(
                content: entry.content, appearance: appearance, rect: band.frame, scale: contentsScale, colorSpace: colorSpace)
            if isVisible {
                draws.add(band, raster)
            } else {
                RasterQueue.shared.submit(band, raster, distance: visible.isNull ? 0 : band.frame.verticalDistance(to: visible))
            }
        }
        if frameDraws == nil { draws.draw() }
    }

    @MainActor
    func releaseBands(outside rect: CGRect) {
        for (place, band) in bands where !band.frame.intersects(rect) { remove(band, at: place) }
    }

    /// Those of the bands that show `rect`.
    private func places(in rect: CGRect) -> [BandPlace] {
        let rect = rect.intersection(painted)
        guard !rect.isEmpty else { return [] }
        func steps(from start: CGFloat, to end: CGFloat, by length: CGFloat) -> Range<Int> {
            Int(start / length)..<Int((end / length).rounded(.up))
        }
        let columns = steps(from: rect.minX - painted.minX, to: rect.maxX - painted.minX, by: Self.bandWidth)
        return steps(from: rect.minY - painted.minY, to: rect.maxY - painted.minY, by: Self.bandHeight).flatMap { row in
            columns.map { BandPlace(column: $0, row: row) }
        }
    }

    private func frame(ofBandAt place: BandPlace) -> CGRect {
        CGRect(
            x: painted.minX + CGFloat(place.column) * Self.bandWidth, y: painted.minY + CGFloat(place.row) * Self.bandHeight,
            width: Self.bandWidth, height: Self.bandHeight
        ).intersection(painted)
    }

    @MainActor
    private func makeBand(at place: BandPlace) -> DisplayBandLayer {
        let band = DisplayBandLayer()
        band.frame = frame(ofBandAt: place)
        band.contentsScale = contentsScale
        bands[place] = band
        addSublayer(band)
        return band
    }

    @MainActor
    private func remove(_ band: DisplayBandLayer, at place: BandPlace) {
        bands[place] = nil
        band.release()
        band.removeFromSuperlayer()
    }

    /// Keeps the drawings of bands that end above `unchangedHeight`, and has the others drawn again.
    @MainActor
    private func keepBands(above unchangedHeight: CGFloat, isSameWidth: Bool) {
        for (place, band) in bands {
            let (old, new) = (band.frame, frame(ofBandAt: place))
            guard !new.isEmpty else {
                remove(band, at: place)
                continue
            }
            // A band of the only column keeps its bitmap when only the painted width changed: its lines did not. A wider item
            // may show what the edge of the narrower one cut off.
            let isAsWide = old.width == new.width || painted.width <= Self.bandWidth && isSameWidth
            let isKept =
                (band.isCurrent || band.isPending) && old.origin == new.origin && old.height == new.height && isAsWide
                && new.maxY <= unchangedHeight
            if old != new { band.frame = new }
            if !isKept {
                band.contentsScale = contentsScale
                band.invalidate()
            }
        }
    }

    private func showShape(_ background: DisplayBackgroundShape?, _ appearance: DisplayAppearance) {
        shape?.isHidden = background == nil
        guard let background else { return }
        let shape = self.shape ?? makeShape()
        shape.frame = background.frame
        shape.backgroundColor = appearance.colors.resolve(background.fill)
        shape.cornerRadius = background.cornerRadius
        shape.borderWidth = background.borderWidth
        shape.borderColor = background.borderColor.flatMap(appearance.colors.resolve)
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

    // Above the background shape and image layers, below the bands so text draws over the highlights.
    private func makeHighlightLayer() -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.masksToBounds = true
        layer.actions = [
            "path": NSNull(), "bounds": NSNull(), "position": NSNull(),
            "fillColor": NSNull(),
        ]
        let baseIndex = (shape == nil ? 0 : 1) + imageLayers.count
        insertSublayer(layer, at: UInt32(min(baseIndex, sublayers?.count ?? 0)))
        return layer
    }
}
