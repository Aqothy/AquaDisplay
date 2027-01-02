import CoreGraphics
import Foundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// An item near the view, with all that shows it.
@MainActor
final class MountedItem {
    let layer = DisplayItemLayer()
    /// Its part that scrolls sideways, such as wide code.
    var region: DisplayScrollableRegionView?
    var overlays: [(slot: DisplayOverlaySlot, view: DisplayPlatformView)] = []
    /// What it is to show over it next.
    var newSlots: [DisplayOverlaySlot]?
    var hasCurrentOverlays = false
    /// The last placement that it was near the view in.
    var stamp = 0

    func showSelection(_ range: Range<Int>?, color: CGColor) {
        layer.showSelection(range, color: color)
        region?.tiles.layer.showSelection(range, color: color)
    }

    func showFindMatches(_ matches: DisplayController.FindHighlights?) {
        layer.showFindMatches(matches)
        region?.tiles.layer.showFindMatches(matches)
    }

    func moveRegion(dx: CGFloat, dy: CGFloat) {
        if let region { region.frame = region.frame.offsetBy(dx: dx, dy: dy) }
    }

    func releaseRegion(outside visible: CGRect) {
        guard let region else { return }
        region.tiles.layer.releaseBands(outside: visible.offsetBy(dx: region.scrollX - region.frame.minX, dy: -region.frame.minY))
    }
}

/// Views for the next items that need one. Making one takes longer than showing something else in it, and SwiftUI lays out
/// one again that is added. So they stay where they are, hidden.
@MainActor
final class ViewPool<View: DisplayPlatformView> {
    private let container: DisplayPlatformView
    private var spare: [String: [View]] = [:]

    init(container: DisplayPlatformView) { self.container = container }

    func take(_ kind: String = "", or make: () -> View) -> View {
        let view = spare[kind]?.popLast() ?? make()
        view.isHidden = false
        if view.superview !== container { container.addSubview(view) }
        return view
    }

    func put(_ view: View, _ kind: String = "", canReuse: Bool = true) {
        view.isHidden = true
        if canReuse, spare[kind, default: []].count < 16 { spare[kind, default: []].append(view) } else { view.removeFromSuperview() }
    }

    func drain() {
        for view in spare.values.joined() { view.removeFromSuperview() }
        spare = [:]
    }
}

/// Shows the app's views over the items that want them.
@MainActor
final class DisplayOverlayHost {
    private let pool: ViewPool<DisplayPlatformView>
    private(set) var provider: (any DisplayOverlayProvider)?
    #if os(macOS)
        // Overridable by tests, which can't turn it on.
        var isVoiceOverOn: @MainActor () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    #endif

    init(container: DisplayPlatformView) { pool = ViewPool(container: container) }

    /// Returns whether `items` are to show theirs again.
    func setProvider(_ newProvider: (any DisplayOverlayProvider)?, for items: [MountedItem]) -> Bool {
        if let provider, provider === newProvider {
            items.forEach(configure)
            return false
        }
        items.forEach(removeViews)
        drainPool()
        provider = newProvider
        return newProvider != nil
    }

    func configure(_ item: MountedItem) {
        for view in item.overlays.map(\.view) {
            // The app's provider can change the list or scroll, which can give the views left to other items.
            guard let slot = item.overlays.first(where: { $0.view === view })?.slot else { continue }
            provider?.configureOverlayView(view, for: slot)
        }
    }

    /// Gives `item` views for `slots`. One that it has already stays.
    func show(_ slots: [DisplayOverlaySlot], in item: MountedItem) {
        guard let provider else { return }
        var unused = exchange(&item.overlays, with: [])
        let kept = slots.map { slot in
            unused.firstIndex { $0.slot.id == slot.id && $0.slot.reuseIdentifier == slot.reuseIdentifier }.map { unused.remove(at: $0).view }
        }
        unused.forEach(recycle)
        item.overlays = zip(slots, kept).map { slot, view in
            (slot, view ?? pool.take(slot.reuseIdentifier) { provider.makeOverlayView(reuseIdentifier: slot.reuseIdentifier) })
        }
        placeViews(of: item)
        configure(item)
    }

    /// Puts them where the item is, but not below `bottom`.
    func placeViews(of item: MountedItem, above bottom: CGFloat = .infinity) {
        let origin = item.layer.frame.origin
        for (slot, view) in item.overlays {
            var frame = slot.frame.offsetBy(dx: origin.x, dy: origin.y)
            frame.origin.y = min(frame.minY, max(origin.y, bottom - frame.height))
            if view.frame != frame { view.frame = frame }
        }
    }

    func removeViews(from item: MountedItem) { exchange(&item.overlays, with: []).forEach(recycle) }

    func drainPool() { pool.drain() }

    private func recycle(_ overlay: (slot: DisplayOverlaySlot, view: DisplayPlatformView)) {
        provider?.prepareOverlayViewForReuse(overlay.view, reuseIdentifier: overlay.slot.reuseIdentifier)
        #if os(macOS)
            // VoiceOver stays on a view that is hidden, and would press another item's button once that has the view.
            // UIKit's moves on by itself.
            let canReuse = !isVoiceOverOn()
        #else
            let canReuse = true
        #endif
        pool.put(overlay.view, overlay.slot.reuseIdentifier, canReuse: canReuse)
    }
}

extension DisplayItemMounter {
    func show(_ region: DisplayScrollableRegion, of entry: PreparedEntry, in item: MountedItem, _ placement: Placement) {
        let view = item.region ?? regionPool.take { DisplayScrollableRegionView(frame: .zero) }
        item.region = view
        view.onReaderScroll = { [weak self, weak controller = placement.controller] in
            controller?.scrollableRegionDidScroll(itemID: entry.itemID, scrollX: $0)
            self?.regionDidScroll()
        }
        let origin = item.layer.frame.origin
        let frame = region.frame.offsetBy(dx: origin.x, dy: origin.y)
        view.resize(to: frame, contentWidth: region.contentWidth)
        view.scroll(toX: placement.controller.scrollableRegionOffsets[entry.itemID] ?? 0)
        view.tiles.show(region, of: entry, at: frame, columns: view.visibleColumns, placement)
    }

    func removeRegion(of item: MountedItem) {
        guard let view = exchange(&item.region, with: nil) else { return }
        view.scroll(toX: 0)
        view.tiles.layer.releaseBands(outside: .null)
        regionPool.put(view)
    }
}
