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
    private static let preparedDrawScreens: CGFloat = 3
    private static let preparedPlacementScreens: CGFloat = 2
    private static let keptScreensBeyondDrawn: CGFloat = 1
    private static let keptForVoiceOver = 256
    private static let placementStepScreens: CGFloat = 1.0 / 8

    let container: CALayer
    let imageHost = DisplayImageHost()
    let overlayHost: DisplayOverlayHost
    let regionHost: ScrollableRegionHost
    private var mounted: [String: DisplayItemLayer] = [:]
    private var hasSelection = false
    private var stamp = 0
    private var isStale = true
    private var placedTop: CGFloat = 0
    private var lastTop: CGFloat = 0
    private var placedDrawn: CGRect = .null
    private var placedWidth: CGFloat = 0
    private var readySpan: ClosedRange<CGFloat>?
    private var preparedRect: CGRect = .null
    private var placedOnlyVisible = false
    var selectionColor: CGColor = CGColor(gray: 0.5, alpha: 0.3)
    var drawsSelection = true
    /// Whether VoiceOver may rest on an item that scrolled away. It keeps its place there only while the item's views
    /// exist, so the last items that were near the view stay mounted, without their drawings.
    var keepsPlaceForVoiceOver = false
    var mountedIDs: some Collection<String> { mounted.keys }
    var tracksPlacementMetrics = false
    private(set) var placementMetrics = DisplayPlacementMetrics()
    // Shared parallel visible-band draw batch active during `place(...)` so scrollable regions
    // join the same concurrentPerform pass as regular item bands.
    private var newOverlays: [String: [DisplayOverlaySlot]] = [:]

    init(container: CALayer, overlayHost: DisplayOverlayHost, regionHost: ScrollableRegionHost) {
        self.container = container
        self.overlayHost = overlayHost
        self.regionHost = regionHost
    }

    func invalidate() {
        isStale = true
    }

    /// Whether the items must be placed again.
    func setOverlayProvider(_ provider: (any DisplayOverlayProvider)?) -> Bool {
        guard overlayHost.setProvider(provider) else { return false }
        for layer in mounted.values { layer.mounted.hasCurrentOverlays = false }
        isStale = true
        return true
    }

    var imageProvider: (any DisplayImageProvider)? { imageHost.provider }

    @discardableResult
    func setImageProvider(_ provider: (any DisplayImageProvider)?) -> Bool {
        guard imageHost.setProvider(provider) else { return false }
        for layer in mounted.values { layer.syncImageLayers(for: []) }
        isStale = true
        return true
    }

    func prepare(_ rect: CGRect) {
        preparedRect = rect
    }

    func releaseOffscreen(keeping visible: CGRect) {
        for (id, layer) in mounted {
            if !layer.mounted.placedFrame.intersects(visible) {
                if keepsPlaceForVoiceOver, !visible.isNull { releaseDrawings(id, layer) } else { unmount(id, layer) }
            } else {
                let local = visible.offsetBy(
                    dx: -layer.mounted.placedFrame.minX, dy: -layer.mounted.placedFrame.minY)
                layer.releaseBands(outside: local)
                layer.syncImageLayers(for: layer.imageLayers.compactMap(\.slot).filter { $0.frame.intersects(local) })
            }
        }
        regionHost.releaseBands(outside: visible)
        overlayHost.drainPool()
        imageHost.releaseOffscreen()
        SpareBitmaps.shared.removeAll()
        preparedRect = .null
        isStale = true
    }

    func needsPlacement(visible: CGRect) -> Bool {
        if isStale || visible.width != placedWidth { return true }
        guard let readySpan, readySpan.contains(visible.minY), readySpan.contains(visible.maxY)
        else { return true }
        let screen = max(1, visible.height)
        let step = Self.placementStepScreens * screen
        if abs(visible.minY - placedTop) > step { return true }
        if !placedOnlyVisible, !preparedRect.isNull {
            let nearVisible = visible.insetBy(dx: 0, dy: -Self.preparedPlacementScreens * screen)
            if preparedRect.intersects(nearVisible) {
                let coveredMinY = placedDrawn.minY - step
                let coveredMaxY = placedDrawn.maxY + step
                if preparedRect.minY < coveredMinY || preparedRect.maxY > coveredMaxY { return true }
            }
        }
        return false
    }

    func place(
        _ controller: DisplayController, visible: CGRect, documentWidth: CGFloat,
        appearance: DisplayAppearance,
        scale: CGFloat, colorSpace: CGColorSpace? = nil, showsContent: Bool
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
        placedDrawn = drawnRect(around: visible, width: documentWidth, isDownward: isDownward)
        stamp &+= 1
        let placement = Placement(
            controller: controller, visible: visible, drawn: placedDrawn, isDownward: isDownward, appearance: appearance,
            scale: scale, colorSpace: colorSpace ?? DisplayRasterizer.defaultColorSpace, showsContent: showsContent)
        mountDrawnItems(placement)
        moveOrUnmountOthers(placement)
        placement.frameDraws.draw()
        if !placedOnlyVisible, imageHost.provider != nil { prefetchImages(placement) }
        imageHost.updateLoads()
        showNewOverlays()
        imageHost.reportArrivals()
    }

    /// More in the direction of the scroll, and what the platform view asked to have ready.
    private func drawnRect(around visible: CGRect, width: CGFloat, isDownward: Bool) -> CGRect {
        guard !placedOnlyVisible else { return CGRect(x: 0, y: visible.minY, width: width, height: visible.height) }
        let screen = max(1, visible.height)
        let drawn = CGRect(
            x: 0, y: visible.minY - (isDownward ? Self.drawnScreensBehind : Self.drawnScreensAhead) * screen,
            width: width, height: visible.height + (Self.drawnScreensAhead + Self.drawnScreensBehind) * screen)
        guard !preparedRect.isNull, preparedRect.height > 0 else { return drawn }
        let clamped = preparedRect.intersection(visible.insetBy(dx: 0, dy: -Self.preparedDrawScreens * screen))
        guard !clamped.isNull, clamped.height > 0 else {
            preparedRect = .null
            return drawn
        }
        return drawn.union(clamped)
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
            let stamps = mounted.values.map(\.placementStamp).sorted(by: >)
            oldestKept = stamps.count > Self.keptForVoiceOver ? stamps[Self.keptForVoiceOver] + 1 : 0
        }
        for (id, layer) in mounted where layer.placementStamp != stamp {
            guard let index = controller.itemIndex.index(for: id) else {
                unmount(id, layer)
                continue
            }
            let frame = controller.layout.frame(forItemAt: index)
            // Moving keeps the size the layer was drawn at. An item whose size changed
            // outside the drawn rect (re-prepared after a width change) would cover or
            // overhang neighbors, so its layer is dropped and drawn again once it enters drawn.
            if frame.intersects(kept), layer.mounted.placedFrame.size == frame.size {
                for image in layer.imageLayers { image.distance = .infinity }
            } else if layer.placementStamp >= oldestKept,
                layer.layoutKey?.contentVersion == controller.currentKey(forItemAt: index).contentVersion
            {
                releaseDrawings(id, layer)
            } else {
                unmount(id, layer)
                continue
            }
            move(id, layer, to: frame, placement)
        }
    }

    private func move(_ id: String, _ layer: DisplayItemLayer, to frame: CGRect, _ placement: Placement) {
        // Only one kept for VoiceOver can be. Its overlays get their new places when it is drawn again, and until
        // then none may be among the next items.
        let isResized = layer.mounted.placedFrame.size != frame.size
        guard isResized || layer.mounted.placedFrame.origin != frame.origin else { return }
        let origin = frame.origin
        layer.mounted.placedFrame.origin = origin
        layer.frame = layer.mounted.placedFrame
        overlayHost.move(itemID: id, origin: origin, bottom: isResized ? frame.maxY : .infinity)
        if regionHost.views[id] != nil, let entry = placement.controller.preparedEntry(forItemID: id), let region = entry.scrollableRegion {
            regionHost.show(region, of: entry, at: origin, placement)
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
        while let (itemID, slots) = newOverlays.popFirst() {
            guard let layer = mounted[itemID] else { continue }
            overlayHost.show(itemID: itemID, slots: slots, origin: layer.mounted.placedFrame.origin)
        }
    }

    func showSelection(_ controller: DisplayController) {
        guard drawsSelection, hasSelection || controller.selection != nil else { return }
        hasSelection = controller.selection != nil
        for (id, layer) in mounted {
            guard let index = controller.itemIndex.index(for: id) else { continue }
            let range = controller.selectedRange(inItemAt: index)
            layer.showSelection(range, color: selectionColor)
            regionHost.views[id]?.tiles.layer.showSelection(range, color: selectionColor)
        }
    }

    private func mount(_ index: Int, frame: CGRect, entry: PreparedEntry, _ placement: Placement) {
        let (controller, visible, drawn) = (placement.controller, placement.visible, placement.drawn)
        let item = controller.items[index]
        let layer: DisplayItemLayer
        if let existing = mounted[item.id] {
            layer = existing
        } else {
            layer = DisplayItemLayer()
            container.addSublayer(layer)
            mounted[item.id] = layer
        }
        layer.placementStamp = stamp
        // What reaches out of an item is over the one before it, whichever was shown first.
        layer.zPosition = CGFloat(index)
        layer.isHidden = false
        let target = CGRect(
            x: frame.minX, y: frame.minY, width: entry.key.width, height: frame.height)
        if layer.mounted.placedFrame != target {
            layer.mounted.placedFrame = target
            layer.frame = target
        }
        let isNew = layer.show(
            itemID: item.id, entry: entry, appearance: placement.appearance,
            scale: placement.scale, colorSpace: placement.colorSpace)
        let selectedRange = hasSelection ? controller.selectedRange(inItemAt: index) : nil
        layer.showSelection(selectedRange, color: selectionColor)
        let local = drawn.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let localVisible = placement.shown.offsetBy(dx: -frame.minX, dy: -frame.minY)
        layer.drawBands(in: local, visible: localVisible, frameDraws: placement.frameDraws)
        let kept = local.insetBy(dx: 0, dy: -visible.height)
        layer.releaseBands(outside: kept)
        var imageSlots = (entry.content as? any ImagePreparedItem)?.imageSlots() ?? []
        if !imageSlots.isEmpty || !layer.imageLayers.isEmpty {
            imageSlots.removeAll { !$0.frame.intersects(kept) }
            imageHost.show(
                imageSlots, in: layer, appearance: placement.appearance, scale: placement.scale, visible: localVisible,
                isResizing: controller.drawsOnlyVisible)
        }
        if isNew || !layer.mounted.hasCurrentOverlays {
            layer.mounted.hasCurrentOverlays = true
            let slots = (entry.content as? any OverlayPreparedItem)?.overlaySlots() ?? []
            newOverlays[item.id] = slots.isEmpty ? nil : slots
            if slots.isEmpty { overlayHost.remove(itemID: item.id) }
        } else {
            overlayHost.move(itemID: item.id, origin: frame.origin, bottom: .infinity)
        }
        if let region = entry.scrollableRegion {
            regionHost.show(region, of: entry, at: frame.origin, placement)
            regionHost.views[item.id]?.tiles.layer.showSelection(selectedRange, color: selectionColor)
        } else {
            regionHost.remove(itemID: item.id)
        }
    }

    private func releaseDrawings(_ id: String, _ layer: DisplayItemLayer) {
        layer.isHidden = true
        layer.releaseBands(outside: .null)
        layer.syncImageLayers(for: [])
        regionHost.remove(itemID: id)
    }

    private func unmount(_ id: String, _ layer: DisplayItemLayer) {
        mounted[id] = nil
        regionHost.remove(itemID: id)
        overlayHost.remove(itemID: id)
        layer.releaseBands(outside: .null)
        layer.syncImageLayers(for: [])
        layer.removeFromSuperlayer()
    }
}
