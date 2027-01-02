import QuartzCore

/// What one call of ``DisplayItemMounter/place`` shows, and how.
@MainActor
struct Placement {
    let controller: DisplayController
    let visible: CGRect
    let drawn: CGRect
    let isDownward: Bool
    let appearance: DisplayAppearance
    let scale: CGFloat
    let colorSpace: CGColorSpace
    let showsContent: Bool
    let frameDraws = FrameBandDraws()

    /// What the reader sees.
    var shown: CGRect { showsContent ? visible : .null }
}

@MainActor
final class DisplayItemMounter {
    private static let drawnScreensAhead: CGFloat = 1.5
    private static let drawnScreensBehind: CGFloat = 0.5
    private static let preloadScreensAhead: CGFloat = 3.0
    private static let preloadScreensBehind: CGFloat = 1.0
    private static let keptScreensBeyondDrawn: CGFloat = 1
    private static let keptForVoiceOver = 256
    private static let placementStepScreens: CGFloat = 1.0 / 8

    let container: CALayer
    let imageHost = DisplayImageHost()
    let overlayHost: DisplayOverlayHost
    let regionPool: ViewPool<DisplayScrollableRegionView>
    private(set) var mounted: [String: MountedItem] = [:]
    private var hasSelection = false
    private var stamp = 0
    private var isStale = true
    private var placedTop: CGFloat = 0
    private var lastTop: CGFloat = 0
    private var placedWidth: CGFloat = 0
    private var readySpan: ClosedRange<CGFloat>?
    private var placedOnlyVisible = false
    var selectionColor: CGColor = CGColor(gray: 0.5, alpha: 0.3)
    var drawsSelection = true
    /// Whether VoiceOver may rest on an item that scrolled away. It keeps its place there only while the item's views
    /// exist, so the last items that were near the view stay mounted, without their drawings.
    var keepsPlaceForVoiceOver = false
    var tracksPlacementMetrics = false
    private(set) var placementMetrics = DisplayPlacementMetrics()
    /// The reader scrolled an item's region.
    var regionDidScroll: () -> Void = {}

    /// Items go into `container`, and views over them into the others.
    init(container: CALayer, regions: DisplayPlatformView, overlays: DisplayPlatformView) {
        self.container = container
        regionPool = ViewPool(container: regions)
        overlayHost = DisplayOverlayHost(container: overlays)
    }

    func invalidate() {
        isStale = true
    }

    /// Whether the items must be placed again.
    func setOverlayProvider(_ provider: (any DisplayOverlayProvider)?) -> Bool {
        guard overlayHost.setProvider(provider, for: Array(mounted.values)) else { return false }
        for item in mounted.values { item.hasCurrentOverlays = false }
        isStale = true
        return true
    }

    var imageProvider: (any DisplayImageProvider)? { imageHost.provider }

    @discardableResult
    func setImageProvider(_ provider: (any DisplayImageProvider)?) -> Bool {
        guard imageHost.setProvider(provider) else { return false }
        for item in mounted.values { item.layer.syncImageLayers(for: []) }
        isStale = true
        return true
    }

    func releaseOffscreen(keeping visible: CGRect) {
        for (id, item) in mounted {
            let (layer, frame) = (item.layer, item.layer.frame)
            guard frame.intersects(visible) else {
                if keepsPlaceForVoiceOver, !visible.isNull { releaseDrawings(of: item) } else { unmount(id) }
                continue
            }
            let local = visible.offsetBy(dx: -frame.minX, dy: -frame.minY)
            layer.releaseBands(outside: local)
            layer.syncImageLayers(for: layer.imageLayers.compactMap(\.slot).filter { $0.frame.intersects(local) })
            item.releaseRegion(outside: visible)
        }
        regionPool.drain()
        overlayHost.drainPool()
        imageHost.releaseOffscreen()
        SpareBitmaps.shared.removeAll()
        isStale = true
    }

    /// What the reader can scroll over without another placement.
    var readyRect: CGRect {
        readySpan.map { CGRect(x: 0, y: $0.lowerBound, width: placedWidth, height: $0.upperBound - $0.lowerBound) } ?? .null
    }

    func needsPlacement(visible: CGRect) -> Bool {
        if isStale || visible.width != placedWidth { return true }
        guard let readySpan, readySpan.contains(visible.minY), readySpan.contains(visible.maxY)
        else { return true }
        let distance = abs(visible.minY - placedTop)
        return distance > Self.placementStepScreens * max(1, visible.height) || distance > 0 && RasterQueue.shared.isDrawing
    }

    /// Lays out what is in view, which can move the view, and shows it.
    func place(_ controller: DisplayController, for host: any DisplayViewportHost) {
        controller.ensureVisibleItemsReady(in: host.shownRect)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let visible = host.shownRect
        place(
            controller, visible: visible, documentWidth: visible.width, appearance: controller.appearance, scale: host.scale,
            colorSpace: host.colorSpace, showsContent: !controller.isAwaitingInitialAlignment,
            until: controller.waitEnd())
        CATransaction.commit()
        controller.waitsForAll = false
    }

    func place(
        _ controller: DisplayController, visible: CGRect, documentWidth: CGFloat,
        appearance: DisplayAppearance,
        scale: CGFloat, colorSpace: CGColorSpace? = nil, showsContent: Bool, until end: DispatchTime = .distantFuture
    ) {
        hasSelection = drawsSelection && controller.selection != nil
        isStale = false
        imageHost.controller = controller
        let isDownward =
            abs(visible.minY - lastTop) > DisplayController.scrollDirectionThreshold
            ? visible.minY > lastTop : controller.isScrollingDown
        lastTop = visible.minY
        placedTop = visible.minY
        placedWidth = visible.width
        placedOnlyVisible = controller.drawsOnlyVisible
        let drawn = drawnRect(around: visible, width: documentWidth, isDownward: isDownward)
        stamp &+= 1
        let placement = Placement(
            controller: controller, visible: visible, drawn: drawn, isDownward: isDownward, appearance: appearance,
            scale: scale, colorSpace: colorSpace ?? DisplayRasterizer.defaultColorSpace, showsContent: showsContent)
        mountDrawnItems(placement)
        moveOrUnmountOthers(placement)
        placement.frameDraws.draw(until: end)
        if !placedOnlyVisible, imageHost.provider != nil { prefetchImages(placement) }
        imageHost.updateLoads()
        showNewOverlays()
        imageHost.reportArrivals()
    }

    /// More in the direction of the scroll.
    private func drawnRect(around visible: CGRect, width: CGFloat, isDownward: Bool) -> CGRect {
        guard !placedOnlyVisible else { return CGRect(x: 0, y: visible.minY, width: width, height: visible.height) }
        let screen = max(1, visible.height)
        return CGRect(
            x: 0, y: visible.minY - (isDownward ? Self.drawnScreensBehind : Self.drawnScreensAhead) * screen,
            width: width, height: visible.height + (Self.drawnScreensAhead + Self.drawnScreensBehind) * screen)
    }

    private func mountDrawnItems(_ placement: Placement) {
        let (controller, visible, drawn) = (placement.controller, placement.visible, placement.drawn)
        let geometry = controller.layout
        var (spanTop, spanBottom) = (drawn.minY, drawn.maxY)
        placementMetrics.staleVisibleItems = 0
        placementMetrics.visibleWidthLag = 0
        func noteUnready(_ frame: CGRect) {
            if frame.maxY <= visible.minY {
                spanTop = max(spanTop, frame.maxY)
            } else if frame.minY >= visible.maxY {
                spanBottom = min(spanBottom, frame.minY)
            } else {
                spanTop = visible.midY
                spanBottom = visible.midY
            }
        }
        for itemIndex in geometry.indices(overlapping: drawn) {
            let frame = geometry.frame(forItemAt: itemIndex)
            guard let entry = controller.preparedEntry(forItemAt: itemIndex) else {
                noteUnready(frame)
                continue
            }
            if controller.configuration.laysOutItems,
                entry.key != controller.currentKey(forItemAt: itemIndex)
            {
                noteUnready(frame)
            }
            if tracksPlacementMetrics, frame.intersects(visible) {
                placementMetrics.note(entry, height: frame.height, width: controller.itemWidth)
            }
            mount(itemIndex, frame: frame, entry: entry, placement)
        }
        readySpan = spanTop <= spanBottom ? spanTop...spanBottom : nil
    }

    /// Items beside the drawn part keep their layers for when the reader turns around.
    private func moveOrUnmountOthers(_ placement: Placement) {
        let controller = placement.controller
        let kept = placement.drawn.insetBy(dx: 0, dy: -Self.keptScreensBeyondDrawn * max(1, placement.visible.height))
        var oldestKept = Int.max
        if keepsPlaceForVoiceOver {
            let stamps = mounted.values.map(\.stamp).sorted(by: >)
            oldestKept = stamps.count > Self.keptForVoiceOver ? stamps[Self.keptForVoiceOver] + 1 : 0
        }
        for (id, item) in mounted where item.stamp != stamp {
            guard let index = controller.itemIndex.index(for: id) else {
                unmount(id)
                continue
            }
            let (old, new) = (item.layer.frame, controller.layout.frame(forItemAt: index))
            // Moving keeps the size the layer was drawn at. An item whose size changed
            // outside the drawn rect (re-prepared after a width change) would cover or
            // overhang neighbors, so its layer is dropped and drawn again once it enters drawn.
            if new.intersects(kept), old.size == new.size {
                for image in item.layer.imageLayers { image.distance = .infinity }
            } else if item.stamp >= oldestKept,
                item.layer.entry?.key.contentVersion == controller.currentKey(forItemAt: index).contentVersion
            {
                releaseDrawings(of: item)
            } else {
                unmount(id)
                continue
            }
            guard old != new else { continue }
            item.layer.frame.origin = new.origin
            item.moveRegion(dx: new.minX - old.minX, dy: new.minY - old.minY)
            // Only one kept for VoiceOver can have another size. Its overlays get their new places when it is drawn again,
            // and until then none may be among the next items.
            overlayHost.placeViews(of: item, above: old.size == new.size ? .infinity : new.maxY)
        }
    }

    /// Loads the images of items that are near the drawn part.
    private func prefetchImages(_ placement: Placement) {
        let (controller, visible) = (placement.controller, placement.visible)
        let screen = max(1, visible.height)
        let preload = CGRect(
            x: 0,
            y: visible.minY - (placement.isDownward ? Self.preloadScreensBehind : Self.preloadScreensAhead) * screen,
            width: placement.drawn.width,
            height: visible.height + (Self.preloadScreensAhead + Self.preloadScreensBehind) * screen)
        var prefetches: [(DisplayImageRequest, CGFloat)] = []
        for itemIndex in controller.layout.indices(overlapping: preload) {
            let frame = controller.layout.frame(forItemAt: itemIndex)
            guard !frame.intersects(placement.drawn), mounted[controller.items[itemIndex].id] == nil,
                let imageItem = controller.preparedEntry(forItemAt: itemIndex)?.content as? any ImagePreparedItem
            else { continue }
            for slot in imageItem.imageSlots() {
                let slotFrame = slot.frame.offsetBy(dx: frame.minX, dy: frame.minY)
                guard case .key(let key, _) = slot.source, slotFrame.intersects(preload) else { continue }
                let request = DisplayImageRequest(key: key, slot: slot, scale: placement.scale)
                prefetches.append((request, slotFrame.verticalDistance(to: visible)))
            }
        }
        imageHost.prefetch(Dictionary(prefetches, uniquingKeysWith: min))
    }

    /// Comes last, as the app's provider can change the list, or have it placed again.
    private func showNewOverlays() {
        for item in mounted.values {
            if let slots = exchange(&item.newSlots, with: nil) { overlayHost.show(slots, in: item) }
        }
    }

    func showSelection(_ controller: DisplayController) {
        guard drawsSelection, hasSelection || controller.selection != nil else { return }
        hasSelection = controller.selection != nil
        for (id, item) in mounted {
            guard let index = controller.itemIndex.index(for: id) else { continue }
            item.showSelection(controller.selectedRange(inItemAt: index), color: selectionColor)
        }
    }

    private func mount(_ index: Int, frame: CGRect, entry: PreparedEntry, _ placement: Placement) {
        let (controller, id) = (placement.controller, entry.itemID)
        let item = mounted[id] ?? MountedItem()
        let layer = item.layer
        if mounted[id] == nil {
            container.addSublayer(layer)
            mounted[id] = item
        }
        item.stamp = stamp
        // What reaches out of an item is over the one before it, whichever was shown first.
        layer.zPosition = CGFloat(index)
        layer.isHidden = false
        let target = CGRect(x: frame.minX, y: frame.minY, width: entry.key.width, height: frame.height)
        if layer.frame != target { layer.frame = target }
        let isNew = layer.show(entry, appearance: placement.appearance, scale: placement.scale, colorSpace: placement.colorSpace)
        let local = placement.drawn.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let localVisible = placement.shown.offsetBy(dx: -frame.minX, dy: -frame.minY)
        layer.drawBands(in: local, visible: localVisible, frameDraws: placement.frameDraws)
        let kept = local.insetBy(dx: 0, dy: -placement.visible.height)
        layer.releaseBands(outside: kept)
        var imageSlots = (entry.content as? any ImagePreparedItem)?.imageSlots() ?? []
        if !imageSlots.isEmpty || !layer.imageLayers.isEmpty {
            imageSlots.removeAll { !$0.frame.intersects(kept) }
            imageHost.show(
                imageSlots, in: layer, appearance: placement.appearance, scale: placement.scale, visible: localVisible,
                isResizing: controller.drawsOnlyVisible)
        }
        if let region = entry.scrollableRegion { show(region, of: entry, in: item, placement) } else { removeRegion(of: item) }
        item.showSelection(hasSelection ? controller.selectedRange(inItemAt: index) : nil, color: selectionColor)
        item.showFindMatches(controller.findHighlights(inItemAt: index))
        if isNew || !item.hasCurrentOverlays {
            item.hasCurrentOverlays = true
            item.newSlots = (entry.content as? any OverlayPreparedItem)?.overlaySlots() ?? []
        } else {
            overlayHost.placeViews(of: item)
        }
    }

    private func releaseDrawings(of item: MountedItem) {
        item.layer.isHidden = true
        item.layer.releaseBands(outside: .null)
        item.layer.syncImageLayers(for: [])
        removeRegion(of: item)
    }

    private func unmount(_ id: String) {
        guard let item = mounted.removeValue(forKey: id) else { return }
        item.newSlots = nil
        overlayHost.removeViews(from: item)
        releaseDrawings(of: item)
        item.layer.removeFromSuperlayer()
    }
}
