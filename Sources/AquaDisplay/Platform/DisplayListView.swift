import CoreGraphics
import Foundation

#if os(macOS)
    typealias DisplayListView = DisplayDocumentView
#else
    typealias DisplayListView = DisplayScrollView
#endif

/// What the views of both platforms do alike.
extension DisplayListView {
    /// Enables recording diagnostic counters into ``placementMetrics`` on each placement pass.
    public var tracksPlacementMetrics: Bool {
        get { mounter.tracksPlacementMetrics }
        set { mounter.tracksPlacementMetrics = newValue }
    }

    public var placementMetrics: DisplayPlacementMetrics { mounter.placementMetrics }

    /// Active nested horizontal scroll views keyed by owning item ID.
    public var scrollableRegionViews: [String: DisplayPlatformScrollView] { scrollableRegions }

    public var overlayProvider: (any DisplayOverlayProvider)? {
        get { mounter.overlayHost.provider }
        set { if mounter.setOverlayProvider(newValue) { setNeedsItemPlacement() } }
    }

    /// Optional asynchronous image loader for ``ImagePreparedItem`` slots.
    public var imageProvider: (any DisplayImageProvider)? {
        get { mounter.imageProvider }
        set { if mounter.setImageProvider(newValue) { setNeedsItemPlacement() } }
    }

    /// Re-runs ``DisplayOverlayProvider/configureOverlayView(_:for:)`` on every currently
    /// mounted overlay view without remounting or re-laying out items.
    public func reloadOverlays() { mounter.mounted.values.forEach(mounter.overlayHost.configure) }

    var scrollableRegions: [String: DisplayScrollableRegionView] { mounter.mounted.compactMapValues(\.region) }

    /// Whether the app handles a click or a tap at `point` itself.
    func isTaken(at point: CGPoint) -> Bool {
        controller.itemID(atDocumentPoint: point).map { onTapItem?($0.id, $0.localPoint) == true } ?? false
    }

    /// As a click or a tap at `point` would.
    func openLink(_ url: URL, at point: CGPoint?) {
        if point.map(isTaken) != true { openURL(url) }
    }
}
