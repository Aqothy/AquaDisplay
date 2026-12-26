public import CoreGraphics
import Foundation

/// Visible scroll-view geometry reported by a ``DisplayViewportHost``.
public struct DisplayViewport: Equatable, Sendable {
    /// Full bounds size of the scroll viewport in points, including inset regions.
    public var size: CGSize
    public var topInset: CGFloat
    public var bottomInset: CGFloat

    public init(size: CGSize, topInset: CGFloat = 0, bottomInset: CGFloat = 0) {
        self.size = size
        self.topInset = topInset
        self.bottomInset = bottomInset
    }

    /// Unobscured height (`max(0, size.height - topInset - bottomInset)`), in points.
    public var visibleHeight: CGFloat { max(0, size.height - topInset - bottomInset) }
}

/// Platform scroll-view bridge driven by a ``DisplayController``.
///
/// Implemented by `DisplayDocumentView` on macOS and `DisplayScrollView` on iOS. Implement
/// this protocol directly only when hosting ``DisplayController`` inside a custom scroll container
/// or headless test harness.
@MainActor
public protocol DisplayViewportHost: AnyObject {
    /// Current viewport size and insets, or `nil` while unlaid out (`width <= 0` or `height <= 0`).
    var viewport: DisplayViewport? { get }
    /// Current vertical scroll position at the top of the unobscured viewport, in document coordinates.
    var viewportTop: CGFloat { get }
    /// Backing pixel scale factor of the display (for example `2` or `3`).
    var scale: CGFloat { get }
    /// Target display color space used to tag rasterized `IOSurface` bands.
    var colorSpace: CGColorSpace { get }
    /// Updates the scrollable document height to `height` points without triggering user-scroll handling.
    func setDocumentHeight(_ height: CGFloat)
    /// Programmatically scrolls the unobscured viewport top to `top` points.
    func setViewportTop(_ top: CGFloat)
    /// Shows or hides mounted content (kept hidden until initial scroll alignment finishes to avoid
    /// a visible jump on open).
    func setContentVisible(_ visible: Bool)
    /// Marks mounted items and bands as needing a placement pass on the next layout cycle.
    func setNeedsItemPlacement()
    /// Enables or disables per-frame ``DisplayController/frameDidTick()`` callbacks (used for
    /// custom frame hooks).
    func setNeedsFrameUpdates(_ needed: Bool)
    /// Refreshes visible selection highlights after a selection change.
    func setNeedsSelectionDisplay()
    /// Called before an item mutation changes the selected text, to notify the platform text input
    /// system (on iOS, `UITextInputDelegate.textWillChange(_:)`).
    func selectedTextWillChange()
    /// Called after the selected text changed, once the selection and prepared items are current.
    func selectedTextDidChange()
    /// Cancels any active scroll deceleration before starting a programmatic jump.
    func stopDeceleration()
    /// Whether the user is resizing the window, as `NSView.inLiveResize` and, from iPadOS 26,
    /// `UIWindowScene.Geometry.isInteractivelyResizing` report. Offscreen work waits until the host
    /// calls ``DisplayController/liveResizeDidEnd()``.
    var inLiveResize: Bool { get }
    /// Whether the user is in an active OS scroll gesture or momentum deceleration, such as
    /// `NSScrollView` live scroll or `UIScrollView.isTracking || isDecelerating`. Offscreen work
    /// waits until the first display frame after this turns false; hosts that don't deliver frame
    /// ticks call ``DisplayController/liveScrollDidEnd()`` instead.
    var isLiveScrolling: Bool { get }
    /// Whether the host calls ``DisplayController/frameDidTick()`` on each display frame while
    /// ``setNeedsFrameUpdates(_:)`` is `true`. Hosts that deliver display ticks let offscreen work
    /// yield while the viewport or content changes and resume on quiet frames without timers.
    var deliversFrameTicks: Bool { get }
}

extension DisplayViewportHost {
    public var colorSpace: CGColorSpace { DisplayRasterizer.defaultColorSpace }
    public func setNeedsSelectionDisplay() {}
    public func selectedTextWillChange() {}
    public func selectedTextDidChange() {}
    public func stopDeceleration() {}
    public var inLiveResize: Bool { false }
    public var isLiveScrolling: Bool { false }
    public var deliversFrameTicks: Bool { false }
}

/// Scroll-anchoring and live-follow policy for a ``DisplayController``.
public struct ScrollBehavior: Equatable, Sendable {
    public enum AnchorEdge: Equatable, Sendable {
        case top
        case bottom
    }

    /// Initial alignment edge when no ``DisplaySavedPlace`` is restored.
    public var anchorEdge: AnchorEdge
    /// Whether new or growing content keeps the viewport pinned to the bottom until the reader scrolls away.
    public var pinsToEnd: Bool

    public init(anchorEdge: AnchorEdge = .top, pinsToEnd: Bool = false) {
        self.anchorEdge = anchorEdge
        self.pinsToEnd = pinsToEnd
    }

    /// Top-anchored scrolling with no automatic end-pinning (feeds, articles, grids).
    public static let `default` = ScrollBehavior()
    /// Bottom-anchored scrolling that follows new content until the reader scrolls up (chats, live logs).
    public static let bottomPinned = ScrollBehavior(anchorEdge: .bottom, pinsToEnd: true)
}

/// Where ``DisplayController/scrollToItem(_:alignment:offset:)`` places the target item in the viewport.
public enum DisplayScrollAlignment: Equatable, Sendable {
    /// Places the item's top edge at the top of the viewport.
    case top
    /// Centers the item vertically in the viewport.
    case center
    /// Places the item's bottom edge at the bottom of the viewport.
    case bottom
}

/// Compact, persistable scroll position returned by ``DisplayController/savedPlace()``.
///
/// Pass a saved place to ``DisplayController/restoreSavedPlace(_:)`` before initial alignment to
/// reopen a feed or conversation at the reader's previous item and offset.
public struct DisplaySavedPlace: Equatable, Sendable {
    public let anchorID: String
    /// Distance in points from ``anchorID``'s top edge to the viewport top.
    public let offsetIntoItem: CGFloat
    /// Fallback group identifier used when an expandable placeholder has not yet expanded into ``anchorID``.
    public let groupID: String
    /// Distance in points from the start of ``groupID`` to the viewport top.
    public let offsetIntoGroup: CGFloat

    public init(
        anchorID: String, offsetIntoItem: CGFloat, groupID: String, offsetIntoGroup: CGFloat
    ) {
        self.anchorID = anchorID
        self.offsetIntoItem = offsetIntoItem
        self.groupID = groupID
        self.offsetIntoGroup = offsetIntoGroup
    }
}

/// Width- and theme-keyed snapshot of measured item and group sizes for instant scroll restoration.
///
/// Capture with ``DisplayController/snapshotMeasuredSizes(excludingItemIDs:excludingGroupIDs:)``
/// (or off-main via ``DisplayController/measuredSizesBuilder(excludingItemIDs:excludingGroupIDs:)``)
/// and pass back to ``DisplayController/seedMeasuredSizes(_:)`` on reopen so offscreen items use
/// exact prior heights instead of estimates.
public struct DisplayMeasuredSizes: Equatable, Sendable {
    /// Item column width in points at which these sizes were measured.
    public let width: CGFloat
    public let themeVersion: Int
    public var itemSizes: [String: CGSize]
    /// Aggregated sizes keyed by ``DisplayItem/groupID``, used to size unexpanded
    /// ``ExpandableDisplayItem`` placeholders accurately.
    public var groupSizes: [String: CGSize]

    public init(
        width: CGFloat,
        themeVersion: Int,
        itemSizes: [String: CGSize],
        groupSizes: [String: CGSize] = [:]
    ) {
        self.width = width
        self.themeVersion = themeVersion
        self.itemSizes = itemSizes
        self.groupSizes = groupSizes
    }
}

enum FollowState: Equatable, Sendable {
    case following
    case pausedForExpansion
    case detached

    init(isFollowing: Bool = true) {
        self = isFollowing ? .following : .detached
    }

    var isFollowing: Bool { self == .following }

    mutating func note(_ scroll: ScrollFollowPolicy.ReaderScroll) {
        self = scroll == .reachedEnd ? .following : .detached
    }

    mutating func noteEndVisible(_ isVisible: Bool) {
        if isVisible, self == .pausedForExpansion { self = .following }
    }

    mutating func noteExpansion() {
        self = .pausedForExpansion
    }

    mutating func noteJumpToEnd() {
        self = .following
    }
}

enum ScrollFollowPolicy {
    static let minimumMovement: CGFloat = 0.5
    static let nearEndDistance: CGFloat = 24

    enum ReaderScroll: Equatable, Sendable {
        case awayFromEnd
        case reachedEnd
    }

    static func readerScroll(
        from: CGFloat, to: CGFloat, endTop: CGFloat, isNearBottom: Bool
    ) -> ReaderScroll? {
        func clamped(_ top: CGFloat) -> CGFloat { min(max(top, 0), endTop) }
        let start = clamped(from)
        let stop = clamped(to)
        guard abs(stop - start) > minimumMovement else { return nil }
        return stop > start && isNearBottom ? .reachedEnd : .awayFromEnd
    }

    /// Credits streaming document growth accrued while the reader drags or flings toward the end,
    /// so reaching the prior end during live growth still re-pins when the gesture settles.
    struct LiveScrollCredit: Equatable, Sendable {
        enum Direction: Equatable, Sendable {
            case none
            case up
            case down
        }

        var direction: Direction = .none
        var growth: CGFloat = 0

        mutating func noteReaderMove(from: CGFloat, to: CGFloat, endTop: CGFloat) {
            let start = min(max(from, 0), endTop)
            let stop = min(max(to, 0), endTop)
            guard abs(stop - start) > ScrollFollowPolicy.minimumMovement else { return }
            if stop > start {
                direction = .down
            } else {
                direction = .up
                growth = 0
            }
        }

        mutating func noteEndChange(oldEnd: CGFloat, newEnd: CGFloat, anchorShift: CGFloat) {
            guard direction != .up else { return }
            growth = max(0, growth + (newEnd - oldEnd) - anchorShift)
        }

        func shouldReattach(top: CGFloat, endTop: CGFloat) -> Bool {
            direction == .down && growth > 0
                && (endTop - top - growth) <= ScrollFollowPolicy.nearEndDistance
        }
    }
}

/// What the app last heard about an edge that it loads pages at.
///
/// It hears again when the reader left the edge and is back, or when a page came that left the edge near: more items,
/// with another group at the edge. A row that shows the app is loading, and goes when no page came, must not have it
/// load again, as that would never end.
struct EdgeNotice {
    private var last: (groupID: String, count: Int, isLeft: Bool)?

    mutating func isDue(at item: (any DisplayItem)?, count: Int, isNear: Bool, _ viewportMoved: Bool) -> Bool {
        guard isNear, let groupID = item?.groupID else {
            if viewportMoved || item == nil { last = nil } else { last?.isLeft = true }
            return false
        }
        if let last, !(last.isLeft && viewportMoved), count <= last.count || groupID == last.groupID {
            self.last?.count = min(count, last.count)
            return false
        }
        last = (groupID, count, false)
        return true
    }

    /// `item` is at the edge now that the app was told, and may have added a row there that shows it is loading.
    mutating func wasGiven(at item: (any DisplayItem)?, isNear: Bool) {
        if isNear, let groupID = item?.groupID { last?.groupID = groupID } else { last?.isLeft = true }
    }
}

extension DisplayMeasuredSizes {
    func size(for item: any DisplayItem) -> CGSize? {
        itemSizes[item.id] ?? (item is any ExpandableDisplayItem ? groupSizes[item.groupID] : nil)
    }
}
