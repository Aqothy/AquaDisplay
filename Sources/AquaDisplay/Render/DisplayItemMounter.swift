import QuartzCore

@MainActor
protocol DisplayItemMounterDelegate: AnyObject {
    func showScrollableRegion(
        itemID: String, region: DisplayScrollableRegion, key: LayoutKey, origin: CGPoint,
        drawn: CGRect,
        visible: CGRect)
    func removeScrollableRegion(itemID: String)
    func showScrollableRegionSelection(itemID: String, range: Range<Int>?, color: CGColor)
    func showOverlays(itemID: String, slots: [DisplayOverlaySlot], origin: CGPoint)
    func removeOverlays(itemID: String)
}

@MainActor
final class DisplayItemMounter {
    let container: CALayer
    weak var delegate: (any DisplayItemMounterDelegate)?
    private var mounted: [String: DisplayItemLayer] = [:]
    private var hasSelection = false
    private var pool: [DisplayItemLayer] = []
    private var stamp = 0
    private var isStale = true
    private var placedTop: CGFloat = 0
    private var lastTop: CGFloat = 0
    private var placedDrawn: CGRect = .null
    private var placedWidth: CGFloat = 0
    private var readySpan: ClosedRange<CGFloat>?
    private var preparedRect: CGRect = .null
    var selectionColor: CGColor = CGColor(gray: 0.5, alpha: 0.3)
    var drawsSelection = true
    var tracksPlacementMetrics = false
    private(set) var placementMetrics = DisplayPlacementMetrics()
    // Shared parallel visible-band draw batch active during `place(...)` so scrollable regions
    // join the same concurrentPerform pass as regular item bands.
    var activeFrameDraws: FrameBandDraws?

    init(container: CALayer) {
        self.container = container
    }

    func invalidate() {
        isStale = true
    }

    func prepare(_ rect: CGRect) {
        preparedRect = rect
    }

    func releaseOffscreen(keeping visible: CGRect) {
        for (id, layer) in mounted {
            if !layer.placedFrame.intersects(visible) {
                unmount(id, layer)
            } else {
                let local = visible.offsetBy(
                    dx: -layer.placedFrame.minX, dy: -layer.placedFrame.minY)
                layer.releaseBands(outside: local)
            }
        }
        pool.removeAll()
        isStale = true
    }

    func needsPlacement(visible: CGRect) -> Bool {
        if isStale || visible.width != placedWidth { return true }
        guard let readySpan, readySpan.contains(visible.minY), readySpan.contains(visible.maxY)
        else { return true }
        let step = max(1, visible.height) / 8
        if abs(visible.minY - placedTop) > step { return true }
        if !preparedRect.isNull {
            let coveredMinY = placedDrawn.minY - step
            let coveredMaxY = placedDrawn.maxY + step
            if preparedRect.minY < coveredMinY || preparedRect.maxY > coveredMaxY { return true }
        }
        return false
    }

    func place(
        _ controller: DisplayController, visible: CGRect, documentWidth: CGFloat,
        appearance: DisplayAppearance,
        scale: CGFloat, colorSpace: CGColorSpace? = nil, showsContent: Bool
    ) {
        let space = colorSpace ?? DisplayRasterizer.defaultColorSpace
        hasSelection = drawsSelection && controller.selection != nil
        isStale = false
        let geometry = controller.layout
        let screen = max(1, visible.height)
        let downward: Bool
        if abs(visible.minY - lastTop) > 4 {
            downward = visible.minY > lastTop
        } else {
            downward = controller.isScrollingDown
        }
        lastTop = visible.minY
        placedTop = visible.minY
        var drawn = CGRect(
            x: 0, y: visible.minY - (downward ? 0.5 : 1.5) * screen, width: documentWidth,
            height: visible.height + 2 * screen)
        if controller.isResizing {
            drawn = CGRect(x: 0, y: visible.minY, width: documentWidth, height: visible.height)
        } else if !preparedRect.isNull, preparedRect.height > 0 {
            drawn = drawn.union(preparedRect)
        }
        placedDrawn = drawn
        placedWidth = visible.width
        let kept = drawn.insetBy(dx: 0, dy: -screen)
        stamp &+= 1

        var spanTop = drawn.minY
        var spanBottom = drawn.maxY
        var missingLayouts: [Int] = []
        let frameDraws = FrameBandDraws()
        activeFrameDraws = frameDraws
        let trackMetrics = tracksPlacementMetrics
        var staleVisibleItems = 0
        var visibleWidthLag: CGFloat = 0
        if let range = geometry.indices(overlapping: max(0, drawn.minY), drawn.maxY) {
            for itemIndex in range {
                let (minY, height) = geometry.span(at: itemIndex)
                let frame = CGRect(x: 0, y: minY, width: documentWidth, height: height)
                guard let entry = controller.preparedEntry(forItemAt: itemIndex) else {
                    missingLayouts.append(itemIndex)
                    if frame.maxY <= visible.minY {
                        spanTop = max(spanTop, frame.maxY)
                    } else if frame.minY >= visible.maxY {
                        spanBottom = min(spanBottom, frame.minY)
                    } else {
                        spanTop = visible.midY
                        spanBottom = visible.midY
                    }
                    continue
                }
                if trackMetrics, frame.intersects(visible) {
                    if entry.key.width != controller.columnWidth {
                        staleVisibleItems += 1
                        visibleWidthLag = max(
                            visibleWidthLag, abs(entry.key.width - controller.columnWidth))
                    }
                    if entry.height != frame.height {
                        placementMetrics.misplacedItems += 1
                    }
                }
                mount(
                    controller.items[itemIndex], index: itemIndex, frame: frame, entry: entry,
                    controller: controller,
                    documentWidth: documentWidth, visible: visible, drawn: drawn,
                    appearance: appearance,
                    scale: scale,
                    colorSpace: space, showsContent: showsContent, frameDraws: frameDraws)
            }
        }
        activeFrameDraws = nil
        frameDraws.draw()
        readySpan = spanTop <= spanBottom ? spanTop...spanBottom : nil
        if trackMetrics {
            placementMetrics.staleVisibleItems = staleVisibleItems
            placementMetrics.visibleWidthLag = visibleWidthLag
        }
        if !missingLayouts.isEmpty { controller.prefetch(missingLayouts) }

        for (id, layer) in mounted where layer.placementStamp != stamp {
            if let index = geometry.index(for: id), controller.items[index].id == id {
                let (minY, height) = geometry.span(at: index)
                let frame = CGRect(x: 0, y: minY, width: documentWidth, height: height)
                if frame.minY < kept.maxY, frame.maxY > kept.minY {
                    if layer.placedFrame.minY != frame.minY {
                        layer.placedFrame.origin.y = frame.minY
                        layer.frame = layer.placedFrame
                        let origin = layer.placedFrame.origin
                        if layer.hasOverlays,
                            let entry = controller.preparedItems[id],
                            let overlayItem = entry.content as? any OverlayPreparedItem
                        {
                            layer.overlaysOrigin = origin
                            delegate?.showOverlays(
                                itemID: id, slots: overlayItem.overlaySlots(), origin: origin)
                        }
                        if layer.hasScrollableRegion,
                            let entry = controller.preparedItems[id],
                            let region = (entry.content as? any ScrollableRegionPreparedItem)?
                                .scrollableRegion
                        {
                            delegate?.showScrollableRegion(
                                itemID: id, region: region, key: entry.key, origin: origin,
                                drawn: drawn,
                                visible: visible)
                        }
                    }
                    continue
                }
            }
            unmount(id, layer)
        }
    }

    func showSelection(_ controller: DisplayController) {
        guard drawsSelection, hasSelection || controller.selection != nil else { return }
        hasSelection = controller.selection != nil
        let geometry = controller.layout
        for (id, layer) in mounted {
            guard let index = geometry.index(for: id), controller.items[index].id == id else {
                continue
            }
            let range = controller.selectedRange(inItemAt: index)
            layer.showSelection(range, color: selectionColor)
            if layer.hasScrollableRegion {
                delegate?.showScrollableRegionSelection(
                    itemID: id, range: range, color: selectionColor)
            }
        }
    }

    private func mount(
        _ item: any DisplayItem, index: Int, frame: CGRect, entry: PreparedEntry,
        controller: DisplayController,
        documentWidth: CGFloat, visible: CGRect, drawn: CGRect, appearance: DisplayAppearance,
        scale: CGFloat,
        colorSpace: CGColorSpace, showsContent: Bool, frameDraws: FrameBandDraws
    ) {
        let width = entry.key.width
        let x = max(0, ((documentWidth - width) / 2).rounded(.down))
        let layer: DisplayItemLayer
        if let existing = mounted[item.id] {
            layer = existing
        } else {
            layer = pool.popLast() ?? DisplayItemLayer()
            container.addSublayer(layer)
            mounted[item.id] = layer
        }
        layer.placementStamp = stamp
        let target = CGRect(x: x, y: frame.minY, width: width, height: frame.height)
        if layer.placedFrame != target {
            layer.placedFrame = target
            layer.frame = target
        }
        let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion
        layer.show(
            itemID: item.id, entry: entry, appearance: appearance,
            scale: scale, colorSpace: colorSpace)
        layer.showSelection(
            hasSelection ? controller.selectedRange(inItemAt: index) : nil, color: selectionColor)
        let local = drawn.offsetBy(dx: -x, dy: -frame.minY)
        let localVisible = showsContent ? visible.offsetBy(dx: -x, dy: -frame.minY) : .null
        layer.drawBands(in: local, visible: localVisible, frameDraws: frameDraws)
        layer.releaseBands(outside: local.insetBy(dx: 0, dy: -visible.height))
        let origin = CGPoint(x: x, y: frame.minY)
        if layer.overlaysKey != entry.key || layer.overlaysOrigin != origin {
            layer.overlaysKey = entry.key
            layer.overlaysOrigin = origin
            let slots = (entry.content as? any OverlayPreparedItem)?.overlaySlots() ?? []
            if !slots.isEmpty {
                layer.hasOverlays = true
                delegate?.showOverlays(itemID: item.id, slots: slots, origin: origin)
            } else if layer.hasOverlays {
                layer.hasOverlays = false
                delegate?.removeOverlays(itemID: item.id)
            }
        }
        if let region {
            layer.hasScrollableRegion = true
            delegate?.showScrollableRegion(
                itemID: item.id, region: region, key: entry.key, origin: origin, drawn: drawn,
                visible: showsContent ? visible : .null)
            delegate?.showScrollableRegionSelection(
                itemID: item.id,
                range: hasSelection ? controller.selectedRange(inItemAt: index) : nil,
                color: selectionColor)
        } else if layer.hasScrollableRegion {
            layer.hasScrollableRegion = false
            delegate?.removeScrollableRegion(itemID: item.id)
        }
    }

    private func unmount(_ id: String, _ layer: DisplayItemLayer) {
        mounted[id] = nil
        if layer.hasScrollableRegion { delegate?.removeScrollableRegion(itemID: id) }
        if layer.hasOverlays { delegate?.removeOverlays(itemID: id) }
        layer.removeFromSuperlayer()
        layer.resetForReuse()
        if pool.count < 48 { pool.append(layer) }
    }
}
