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
    /// Those that would reach below `bottom` end there.
    func moveOverlays(itemID: String, origin: CGPoint, bottom: CGFloat)
    func removeOverlays(itemID: String)
}

extension DisplayItemMounterDelegate {
    func showScrollableRegionSelection(itemID: String, range: Range<Int>?, color: CGColor) {}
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
    private static let maxPooledLayers = 48

    let container: CALayer
    let imageHost = DisplayImageHost()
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
    var activeFrameDraws: FrameBandDraws?
    private var newOverlays: [String] = []
    private var failedImageReloads = 0

    init(container: CALayer) {
        self.container = container
    }

    func invalidate() {
        isStale = true
    }

    func invalidateOverlays() {
        for layer in mounted.values {
            layer.mounted.overlaysKey = nil
            layer.mounted.overlaysOrigin = nil
        }
        isStale = true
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
        pool.removeAll()
        for layer in mounted.values { layer.drainImageLayerPool() }
        imageHost.releaseOffscreen()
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

    /// What one call of `place` shows, and how.
    @MainActor private struct Placement {
        let controller: DisplayController
        let visible: CGRect
        let drawn: CGRect
        let isDownward: Bool
        let appearance: DisplayAppearance
        let scale: CGFloat
        let colorSpace: CGColorSpace
        let showsContent: Bool
        let frameDraws = FrameBandDraws()
    }

    func place(
        _ controller: DisplayController, visible: CGRect, documentWidth: CGFloat,
        appearance: DisplayAppearance,
        scale: CGFloat, colorSpace: CGColorSpace? = nil, showsContent: Bool
    ) {
        hasSelection = drawsSelection && controller.selection != nil
        isStale = false
        imageHost.controller = controller
        if failedImageReloads != controller.failedImageReloads {
            failedImageReloads = controller.failedImageReloads
            for image in mounted.values.flatMap(\.imageLayers) { image.forgetFailure() }
        }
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
        var missingLayouts: [Int] = []
        activeFrameDraws = placement.frameDraws
        placementMetrics.staleVisibleItems = 0
        placementMetrics.visibleWidthLag = 0
        func noteUnready(_ index: Int, _ frame: CGRect) {
            missingLayouts.append(index)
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
                noteUnready(itemIndex, frame)
                continue
            }
            if controller.configuration.laysOutItems,
                entry.key != controller.currentKey(forItemAt: itemIndex)
            {
                noteUnready(itemIndex, frame)
            }
            if tracksPlacementMetrics, frame.intersects(visible) {
                placementMetrics.note(entry, height: frame.height, width: controller.itemWidth)
            }
            mount(itemIndex, frame: frame, entry: entry, placement)
        }
        activeFrameDraws = nil
        placement.frameDraws.draw()
        readySpan = spanTop <= spanBottom ? spanTop...spanBottom : nil
        if !missingLayouts.isEmpty { controller.prefetch(missingLayouts) }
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
                layer.mounted.overlaysKey?.contentVersion == controller.currentKey(forItemAt: index).contentVersion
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
        if layer.mounted.hasOverlays {
            layer.mounted.overlaysOrigin = isResized ? nil : origin
            delegate?.moveOverlays(itemID: id, origin: origin, bottom: isResized ? frame.maxY : .infinity)
        }
        if layer.mounted.hasScrollableRegion, let entry = placement.controller.preparedEntry(forItemID: id),
            let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion
        {
            delegate?.showScrollableRegion(
                itemID: id, region: region, key: entry.key, origin: origin, drawn: placement.drawn, visible: placement.visible)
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
        for itemID in exchange(&newOverlays, with: []) {
            guard let layer = mounted[itemID], let slots = layer.mounted.overlaysToShow, let origin = layer.mounted.overlaysOrigin
            else { continue }
            layer.mounted.overlaysToShow = nil
            delegate?.showOverlays(itemID: itemID, slots: slots, origin: origin)
        }
    }

    func showSelection(_ controller: DisplayController) {
        guard drawsSelection, hasSelection || controller.selection != nil else { return }
        hasSelection = controller.selection != nil
        for (id, layer) in mounted {
            guard let index = controller.itemIndex.index(for: id) else { continue }
            let range = controller.selectedRange(inItemAt: index)
            layer.showSelection(range, color: selectionColor)
            if layer.mounted.hasScrollableRegion {
                delegate?.showScrollableRegionSelection(
                    itemID: id, range: range, color: selectionColor)
            }
        }
    }

    private func mount(_ index: Int, frame: CGRect, entry: PreparedEntry, _ placement: Placement) {
        let (controller, visible, drawn) = (placement.controller, placement.visible, placement.drawn)
        let item = controller.items[index]
        let layer: DisplayItemLayer
        if let existing = mounted[item.id] {
            layer = existing
        } else {
            layer = pool.popLast() ?? DisplayItemLayer()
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
        let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion
        layer.show(
            itemID: item.id, entry: entry, appearance: placement.appearance,
            scale: placement.scale, colorSpace: placement.colorSpace)
        if drawsSelection {
            layer.showSelection(
                hasSelection ? controller.selectedRange(inItemAt: index) : nil,
                color: selectionColor)
        }
        let local = drawn.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let localVisible = placement.showsContent ? visible.offsetBy(dx: -frame.minX, dy: -frame.minY) : .null
        layer.drawBands(in: local, visible: localVisible, frameDraws: placement.frameDraws)
        let kept = local.insetBy(dx: 0, dy: -visible.height)
        layer.releaseBands(outside: kept)
        var imageSlots = (entry.content as? any ImagePreparedItem)?.imageSlots() ?? []
        if !imageSlots.isEmpty || !layer.imageLayers.isEmpty {
            imageSlots.removeAll { !$0.frame.intersects(kept) }
            imageHost.show(
                imageSlots, in: layer, appearance: placement.appearance, scale: placement.scale, visible: localVisible,
                isResizing: controller.isResizing)
        }
        let origin = frame.origin
        let overlaysChanged =
            layer.mounted.overlaysKey != entry.key
            || layer.mounted.overlaysVisualRevision != entry.content.visualRevision
        if overlaysChanged {
            layer.mounted.overlaysKey = entry.key
            layer.mounted.overlaysVisualRevision = entry.content.visualRevision
            layer.mounted.overlaysOrigin = origin
            let slots = (entry.content as? any OverlayPreparedItem)?.overlaySlots() ?? []
            layer.mounted.overlaysToShow = slots.isEmpty ? nil : slots
            if !slots.isEmpty {
                layer.mounted.hasOverlays = true
                newOverlays.append(item.id)
            } else if layer.mounted.hasOverlays {
                layer.mounted.hasOverlays = false
                delegate?.removeOverlays(itemID: item.id)
            }
        } else if layer.mounted.overlaysOrigin != origin {
            layer.mounted.overlaysOrigin = origin
            if layer.mounted.hasOverlays {
                delegate?.moveOverlays(itemID: item.id, origin: origin, bottom: .infinity)
            }
        }
        if let region {
            layer.mounted.hasScrollableRegion = true
            delegate?.showScrollableRegion(
                itemID: item.id, region: region, key: entry.key, origin: origin, drawn: drawn,
                visible: placement.showsContent ? visible : .null)
            if drawsSelection {
                delegate?.showScrollableRegionSelection(
                    itemID: item.id,
                    range: hasSelection ? controller.selectedRange(inItemAt: index) : nil,
                    color: selectionColor)
            }
        } else if layer.mounted.hasScrollableRegion {
            layer.mounted.hasScrollableRegion = false
            delegate?.removeScrollableRegion(itemID: item.id)
        }
    }

    private func releaseDrawings(_ id: String, _ layer: DisplayItemLayer) {
        layer.isHidden = true
        layer.releaseBands(outside: .null)
        layer.syncImageLayers(for: [])
        if layer.mounted.hasScrollableRegion { delegate?.removeScrollableRegion(itemID: id) }
        layer.mounted.hasScrollableRegion = false
    }

    private func unmount(_ id: String, _ layer: DisplayItemLayer) {
        mounted[id] = nil
        if layer.mounted.hasScrollableRegion { delegate?.removeScrollableRegion(itemID: id) }
        if layer.mounted.hasOverlays { delegate?.removeOverlays(itemID: id) }
        layer.removeFromSuperlayer()
        layer.resetForReuse()
        if pool.count < Self.maxPooledLayers { pool.append(layer) }
    }
}
