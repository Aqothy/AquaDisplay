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

    func place(
        _ controller: DisplayController, visible: CGRect, documentWidth: CGFloat,
        appearance: DisplayAppearance,
        scale: CGFloat, colorSpace: CGColorSpace? = nil, showsContent: Bool
    ) {
        let space = colorSpace ?? DisplayRasterizer.defaultColorSpace
        hasSelection = drawsSelection && controller.selection != nil
        isStale = false
        if failedImageReloads != controller.failedImageReloads {
            failedImageReloads = controller.failedImageReloads
            for image in mounted.values.flatMap(\.imageLayers) { image.forgetFailure() }
        }
        let geometry = controller.layout
        let screen = max(1, visible.height)
        let downward: Bool
        if abs(visible.minY - lastTop) > DisplayController.scrollDirectionThreshold {
            downward = visible.minY > lastTop
        } else {
            downward = controller.isScrollingDown
        }
        lastTop = visible.minY
        placedTop = visible.minY
        var drawn = CGRect(
            x: 0, y: visible.minY - (downward ? Self.drawnScreensBehind : Self.drawnScreensAhead) * screen,
            width: documentWidth, height: visible.height + (Self.drawnScreensAhead + Self.drawnScreensBehind) * screen)
        placedOnlyVisible = controller.drawsOnlyVisible
        if placedOnlyVisible {
            drawn = CGRect(x: 0, y: visible.minY, width: documentWidth, height: visible.height)
        } else if !preparedRect.isNull, preparedRect.height > 0 {
            let limit = visible.insetBy(dx: 0, dy: -Self.preparedDrawScreens * screen)
            let clamped = preparedRect.intersection(limit)
            if !clamped.isNull, clamped.height > 0 {
                drawn = drawn.union(clamped)
            } else {
                preparedRect = .null
            }
        }
        placedDrawn = drawn
        placedWidth = visible.width
        let kept = drawn.insetBy(dx: 0, dy: -Self.keptScreensBeyondDrawn * screen)
        stamp &+= 1

        var spanTop = drawn.minY
        var spanBottom = drawn.maxY
        var missingLayouts: [Int] = []
        let frameDraws = FrameBandDraws()
        activeFrameDraws = frameDraws
        let trackMetrics = tracksPlacementMetrics
        var staleVisibleItems = 0
        var visibleWidthLag: CGFloat = 0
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
            if trackMetrics, frame.intersects(visible) {
                let expectedWidth = controller.itemWidth
                if entry.key.width != expectedWidth {
                    staleVisibleItems += 1
                    visibleWidthLag = max(
                        visibleWidthLag, abs(entry.key.width - expectedWidth))
                }
                if entry.height != frame.height {
                    placementMetrics.misplacedItems += 1
                }
            }
            mount(
                controller.items[itemIndex], index: itemIndex, frame: frame, entry: entry,
                controller: controller,
                visible: visible, drawn: drawn,
                appearance: appearance,
                scale: scale,
                colorSpace: space, showsContent: showsContent, frameDraws: frameDraws)
        }
        activeFrameDraws = nil
        frameDraws.draw()
        readySpan = spanTop <= spanBottom ? spanTop...spanBottom : nil
        if trackMetrics {
            placementMetrics.staleVisibleItems = staleVisibleItems
            placementMetrics.visibleWidthLag = visibleWidthLag
        }
        if !missingLayouts.isEmpty { controller.prefetch(missingLayouts) }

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
            let frame = geometry.frame(forItemAt: index)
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
            // Only one kept for VoiceOver can be. Its overlays get their new places when it is drawn again, and until
            // then none may be among the next items.
            let isResized = layer.mounted.placedFrame.size != frame.size
            if isResized || layer.mounted.placedFrame.origin != frame.origin {
                layer.mounted.placedFrame.origin = frame.origin
                layer.frame = layer.mounted.placedFrame
                let origin = layer.mounted.placedFrame.origin
                if layer.mounted.hasOverlays {
                    layer.mounted.overlaysOrigin = isResized ? nil : origin
                    delegate?.moveOverlays(itemID: id, origin: origin, bottom: isResized ? frame.maxY : .infinity)
                }
                if layer.mounted.hasScrollableRegion,
                    let entry = controller.preparedEntry(forItemID: id),
                    let region = (entry.content as? any ScrollableRegionPreparedItem)?
                        .scrollableRegion
                {
                    delegate?.showScrollableRegion(
                        itemID: id, region: region, key: entry.key, origin: origin,
                        drawn: drawn,
                        visible: visible)
                }
            }
        }

        if !controller.drawsOnlyVisible, imageHost.provider != nil {
            let preload = CGRect(
                x: 0,
                y: visible.minY
                    - (downward ? Self.preloadScreensBehind : Self.preloadScreensAhead) * screen,
                width: documentWidth,
                height: visible.height
                    + (Self.preloadScreensAhead + Self.preloadScreensBehind) * screen)
            var prefetches: [(DisplayImageRequest, CGFloat)] = []
            for itemIndex in geometry.indices(overlapping: preload) {
                let frame = geometry.frame(forItemAt: itemIndex)
                let itemID = controller.items[itemIndex].id
                guard !frame.intersects(drawn), mounted[itemID] == nil,
                    let entry = controller.preparedEntry(forItemAt: itemIndex),
                    let imageItem = entry.content as? any ImagePreparedItem
                else { continue }
                for slot in imageItem.imageSlots() {
                    let slotFrame = slot.frame.offsetBy(dx: frame.minX, dy: frame.minY)
                    guard case .key(let key, _) = slot.source, slotFrame.intersects(preload) else { continue }
                    let request = DisplayImageRequest(key: key, slot: slot, scale: scale)
                    prefetches.append((request, slotFrame.verticalDistance(to: visible)))
                }
            }
            imageHost.prefetch(Dictionary(prefetches, uniquingKeysWith: min))
        }
        imageHost.updateLoads()
        // Last, as the app's provider can change the list, or have it placed again.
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

    private func mount(
        _ item: any DisplayItem, index: Int, frame: CGRect, entry: PreparedEntry,
        controller: DisplayController,
        visible: CGRect, drawn: CGRect, appearance: DisplayAppearance,
        scale: CGFloat,
        colorSpace: CGColorSpace, showsContent: Bool, frameDraws: FrameBandDraws
    ) {
        let layer: DisplayItemLayer
        if let existing = mounted[item.id] {
            layer = existing
        } else {
            layer = pool.popLast() ?? DisplayItemLayer()
            container.addSublayer(layer)
            mounted[item.id] = layer
        }
        layer.placementStamp = stamp
        layer.isHidden = false
        let target = CGRect(
            x: frame.minX, y: frame.minY, width: entry.key.width, height: frame.height)
        if layer.mounted.placedFrame != target {
            layer.mounted.placedFrame = target
            layer.frame = target
        }
        let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion
        layer.show(
            itemID: item.id, entry: entry, appearance: appearance,
            scale: scale, colorSpace: colorSpace)
        if drawsSelection {
            layer.showSelection(
                hasSelection ? controller.selectedRange(inItemAt: index) : nil,
                color: selectionColor)
        }
        let local = drawn.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let localVisible = showsContent ? visible.offsetBy(dx: -frame.minX, dy: -frame.minY) : .null
        layer.drawBands(in: local, visible: localVisible, frameDraws: frameDraws)
        let kept = local.insetBy(dx: 0, dy: -visible.height)
        layer.releaseBands(outside: kept)
        var imageSlots = (entry.content as? any ImagePreparedItem)?.imageSlots() ?? []
        if !imageSlots.isEmpty || !layer.imageLayers.isEmpty {
            imageSlots.removeAll { !$0.frame.intersects(kept) }
            imageHost.show(
                imageSlots, in: layer, appearance: appearance, scale: scale, visible: localVisible,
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
                visible: showsContent ? visible : .null)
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
