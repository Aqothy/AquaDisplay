import CoreGraphics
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
    /// animated end-jumps and custom frame hooks).
    func setNeedsFrameUpdates(_ needed: Bool)
    /// Refreshes visible selection highlights after a selection change.
    func setNeedsSelectionDisplay()
    /// Notifies the platform text input system before selected text content mutates.
    func selectedTextWillChange()
    /// Notifies the platform text input system after selected text content mutates.
    func selectedTextDidChange()
    /// Whether ``DisplayController/jumpToEnd(animated:)`` may animate smoothly via frame ticks.
    var animatesJumps: Bool { get }
    /// Cancels any active scroll deceleration before starting a programmatic jump.
    func stopDeceleration()
}

extension DisplayViewportHost {
    public var colorSpace: CGColorSpace { DisplayRasterizer.defaultColorSpace }
    public func setNeedsSelectionDisplay() {}
    public func selectedTextWillChange() {}
    public func selectedTextDidChange() {}
    public var animatesJumps: Bool { false }
    public func stopDeceleration() {}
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

/// Ephemeral scroll anchor captured before a layout mutation and resolved immediately afterward.
///
/// Includes fallback IDs above the anchor so the viewport stays anchored even if the top item is
/// deleted or replaced during a splice. For persisting scroll position across view teardown or app
/// relaunches, use ``DisplaySavedPlace``.
public struct ReadingPlace: Equatable, Sendable {
    public let anchorID: String
    /// Distance in points from ``anchorID``'s top edge to the viewport top.
    public let offsetIntoItem: CGFloat
    public let groupID: String
    /// Distance in points from the start of ``groupID`` to the viewport top.
    public let offsetIntoGroup: CGFloat
    // Copied slices (or empty when the anchor cannot be removed) so holding a ReadingPlace
    // never shares a layout's backing arrays and triggers COW during splices.
    /// Fallback item identifiers above ``anchorID`` checked in reverse order if ``anchorID`` is removed.
    public let idsAbove: [String]
    /// Fallback group identifiers parallel to ``idsAbove``.
    public let groupsAbove: [String]

    public init(
        anchorID: String,
        offsetIntoItem: CGFloat,
        groupID: String,
        offsetIntoGroup: CGFloat,
        idsAbove: [String] = [],
        groupsAbove: [String] = []
    ) {
        self.anchorID = anchorID
        self.offsetIntoItem = offsetIntoItem
        self.groupID = groupID
        self.offsetIntoGroup = offsetIntoGroup
        self.idsAbove = idsAbove
        self.groupsAbove = groupsAbove
    }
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

/// State machine tracking whether a ``ScrollBehavior/bottomPinned`` controller is following the end
/// of the document.
public struct FollowState: Equatable, Sendable {
    public private(set) var isFollowing: Bool
    /// Whether scrolling or resizing until the end becomes visible automatically resumes following
    /// (`false` after an explicit upward reader scroll).
    public private(set) var resumesWhenEndBecomesVisible: Bool

    public init(isFollowing: Bool = true) {
        self.isFollowing = isFollowing
        self.resumesWhenEndBecomesVisible = isFollowing
    }

    /// Updates state in response to a classified user scroll gesture.
    public mutating func note(_ scroll: ScrollFollowPolicy.ReaderScroll) {
        switch scroll {
        case .awayFromEnd:
            isFollowing = false
            resumesWhenEndBecomesVisible = false
        case .reachedEnd:
            isFollowing = true
            resumesWhenEndBecomesVisible = true
        }
    }

    /// Re-enables following when the end becomes visible and ``resumesWhenEndBecomesVisible`` is `true`.
    public mutating func noteEndVisible(_ isVisible: Bool) {
        if isVisible, resumesWhenEndBecomesVisible { isFollowing = true }
    }

    /// Temporarily pauses following while content expands in place, resuming automatically once the
    /// end is visible again.
    public mutating func noteExpansion() {
        isFollowing = false
        resumesWhenEndBecomesVisible = true
    }

    /// Immediately resumes following after an explicit jump to the end.
    public mutating func noteJumpToEnd() {
        isFollowing = true
        resumesWhenEndBecomesVisible = true
    }
}

/// Thresholds and classification rules used to distinguish intentional reader scrolling from
/// sub-point jitter when tracking ``FollowState``.
public enum ScrollFollowPolicy {
    /// Minimum vertical movement in points required to register as a scroll.
    public static let minimumMovement: CGFloat = 0.5
    /// Distance in points from the document bottom considered "at the end".
    public static let nearEndDistance: CGFloat = 24

    /// Direction outcome of a reader-initiated scroll.
    public enum ReaderScroll: Equatable, Sendable {
        /// The reader scrolled away from the end or stopped before reaching it.
        case awayFromEnd
        /// The reader scrolled downward into the near-end zone.
        case reachedEnd
    }

    /// Classifies a scroll from `from` to `to` (clamped to `0...endTop`), returning `nil` if the
    /// movement does not exceed ``minimumMovement``.
    public static func readerScroll(
        from: CGFloat, to: CGFloat, endTop: CGFloat, isNearBottom: Bool
    ) -> ReaderScroll? {
        func clamped(_ top: CGFloat) -> CGFloat { min(max(top, 0), endTop) }
        let start = clamped(from)
        let stop = clamped(to)
        guard abs(stop - start) > minimumMovement else { return nil }
        return stop > start && isNearBottom ? .reachedEnd : .awayFromEnd
    }
}
