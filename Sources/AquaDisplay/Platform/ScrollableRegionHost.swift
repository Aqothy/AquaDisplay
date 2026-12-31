#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// The views of the parts that scroll sideways, such as wide code, by item.
@MainActor
final class ScrollableRegionHost {
    private let container: DisplayPlatformView
    private(set) var views: [String: DisplayScrollableRegionView] = [:]
    /// Making a scroll view takes five times as long as showing another item in one.
    private var spare: [DisplayScrollableRegionView] = []
    var onReaderScroll: (_ itemID: String, _ scrollX: CGFloat) -> Void = { _, _ in }

    init(container: DisplayPlatformView) { self.container = container }

    func scrollX(ofItem id: String) -> CGFloat { views[id]?.scrollX ?? 0 }

    func show(_ region: DisplayScrollableRegion, of entry: PreparedEntry, at origin: CGPoint, _ placement: Placement) {
        let id = entry.itemID
        let view = views[id] ?? spare.popLast() ?? DisplayScrollableRegionView(frame: .zero)
        if views[id] == nil {
            views[id] = view
            view.isHidden = false
            view.onReaderScroll = { [weak self] in self?.onReaderScroll(id, $0) }
            if view.superview == nil { container.addSubview(view) }
        }
        let frame = region.frame.offsetBy(dx: origin.x, dy: origin.y)
        view.resize(to: frame, contentWidth: region.contentWidth)
        view.scroll(toX: placement.controller.scrollableRegionOffsets[id] ?? 0)
        view.tiles.show(region, of: entry, at: frame, columns: view.visibleColumns, placement)
    }

    func remove(itemID: String) {
        guard let view = views.removeValue(forKey: itemID) else { return }
        view.isHidden = true
        view.scroll(toX: 0)
        view.tiles.layer.releaseBands(outside: .null)
        if spare.count < 8 { spare.append(view) } else { view.removeFromSuperview() }
    }

    func releaseBands(outside visible: CGRect) {
        for view in views.values {
            view.tiles.layer.releaseBands(outside: visible.offsetBy(dx: view.scrollX - view.frame.minX, dy: -view.frame.minY))
        }
    }
}
