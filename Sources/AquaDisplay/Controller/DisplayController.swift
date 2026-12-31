public import CoreGraphics
import Foundation
public import Observation

/// Main-actor coordinator that owns the item list, virtualized ``ListLayout``, background
/// layout, scroll anchoring, and cross-item text selection.
///
/// Create one `DisplayController` per scrollable surface, populate it with
/// ``setItems(_:measuredSizes:)`` (or incremental splices via ``replaceItems(_:with:sizes:prepared:)``
/// and ``updateItems(_:sizes:prepared:)``, batched with ``updating(_:)``), and pass it to
/// ``DisplayView``, `DisplayDocumentView` (macOS), or `DisplayScrollView` (iOS).
///
/// `DisplayController` conforms to `Observable` with ``isEndVisible`` tracked so SwiftUI views can
/// show or hide a "scroll to bottom" button without re-rendering on every scroll tick.
@MainActor
@Observable
public final class DisplayController {
    /// Observed property indicating whether the document bottom is within 24 points of the bottom
    /// of the visible viewport.
    public internal(set) var isEndVisible = true

    @ObservationIgnored public let configuration: DisplayConfiguration
    @ObservationIgnored public internal(set) weak var host: (any DisplayViewportHost)?
    @ObservationIgnored public internal(set) var items: [any DisplayItem] = []
    @ObservationIgnored var itemVersions: [Int] = []
    /// Monotonic counter so a ``LayoutKey`` never matches a previously removed item with the same ID.
    @ObservationIgnored var lastContentVersion = 0
    @ObservationIgnored var itemIndex = ItemIndex()
    @ObservationIgnored var selectableSpans = SelectableSpans()
    @ObservationIgnored public internal(set) var layout: ListLayout
    @ObservationIgnored var follow: FollowState
    @ObservationIgnored var liveScrollCredit = ScrollFollowPolicy.LiveScrollCredit()
    /// The newest content when ``liveScrollCredit`` was last empty.
    @ObservationIgnored var creditedVersion = 0
    @ObservationIgnored var isAdjusting = false
    @ObservationIgnored private(set) var updateDepth = 0
    struct RevealState {
        var pendingRestore: DisplaySavedPlace?
        /// How ``DisplayController/scrollToItem(_:alignment:offset:)`` asked for `pendingRestore`, if it did.
        var pendingAlignment: DisplayScrollAlignment?
        var opensAtEnd = false
        /// Set while the app holds the first screen back.
        var timeout: Task<Void, Never>?
        var isDue = false
    }

    @ObservationIgnored private var needsPlacement = false
    @ObservationIgnored private var needsWork = false
    @ObservationIgnored var pendingSelectionEdit: SelectionEdit?
    // Owned by the controller during a drag so item mutations keep the drag anchor on its text.
    @ObservationIgnored var dragAnchor: DisplaySelection?
    /// Where the controller last put the view or saw it. While there is no viewport, the reading place.
    @ObservationIgnored var baselineTop: CGFloat = 0 { didSet { lostPlace = nil } }
    /// The character that was at the top of the view when the width or the theme last changed.
    @ObservationIgnored var keptCharacter: (itemID: String, offset: Int)?
    /// Where the reader was when the view was away and every item around them went, in case they return.
    @ObservationIgnored var lostPlace: ReadingPlace?
    /// What the items in view were last prepared for.
    @ObservationIgnored var shownFor: (constraint: DisplaySizeConstraint, themeVersion: Int)?
    @ObservationIgnored public internal(set) var lastViewport: DisplayViewport?
    /// `nil` once the first screen is shown.
    @ObservationIgnored var reveal: RevealState? = RevealState()
    /// One made without a viewport, to be made again in the next, where the rows it goes to get their real heights.
    @ObservationIgnored var unseenJump: UnseenJump?
    @ObservationIgnored private(set) var needsFrameUpdates = false
    /// How often ``reloadFailedImages()`` was called.
    @ObservationIgnored private(set) var failedImageReloads = 0
    @ObservationIgnored let olderPages = PageLoader()
    @ObservationIgnored let newerPages = PageLoader()

    /// Whether content is still held hidden while waiting for initial visible items to prepare and
    /// initial scroll alignment to complete.
    public var isAwaitingInitialAlignment: Bool { reveal != nil }

    /// Colors and theme items are prepared and drawn with; change it through
    /// ``setAppearance(_:)`` or ``setTheme(_:version:)`` so affected items re-measure.
    @ObservationIgnored public internal(set) var appearance: DisplayAppearance = .fallback
    /// Optional hook invoked whenever the platform host resolves system Light/Dark colors, letting
    /// you attach custom `TextColorToken` mappings or a custom theme via
    /// ``DisplayAppearance/with(colors:theme:themeVersion:)``.
    @ObservationIgnored public var appearanceProvider: (@MainActor (_ base: DisplayAppearance) -> DisplayAppearance)?
    /// Optional callback invoked when system typography environment traits change (such as Dynamic
    /// Type or Bold Text on iOS).
    ///
    /// When `nil`, ``environmentDidChange()`` automatically increments ``DisplayAppearance/themeVersion``.
    @ObservationIgnored public var onEnvironmentChange: (@MainActor () -> Void)?
    /// Most recent viewport width in points applied to ``layout``.
    @ObservationIgnored public internal(set) var viewportWidth: CGFloat = 0
    @ObservationIgnored var preparedCache = PreparedCache()
    @ObservationIgnored var measuredItemSizes: [String: CGSize] = [:]
    /// How many seconds a scroll waits for the layout of what comes into view. Only a huge message takes longer, and is
    /// empty until it is ready.
    @ObservationIgnored var longestWait = 1.0 / 60
    /// What a scroll went on without, and is still being laid out.
    @ObservationIgnored var lateLayouts: Set<LayoutKey> = []
    static let fallbackViewportWidth: CGFloat = 600
    static let fallbackScreenHeight: CGFloat = 800
    static let scrollDirectionThreshold: CGFloat = 4
    static let edgeMinimumDistance: CGFloat = 240
    @ObservationIgnored var rememberedSizes: DisplayMeasuredSizes?
    @ObservationIgnored var isScrollingDown = true
    /// How long the app can hold back the first screen.
    @ObservationIgnored var revealTimeout: Duration = .seconds(1)
    /// What ``prepareAhead()`` waits for.
    @ObservationIgnored var layoutAhead: Task<Void, Never>?
    /// Set while the view changes too fast to prepare what is beyond it. See ``drawsOnlyVisible``.
    @ObservationIgnored var rest: Task<Void, Never>?

    @ObservationIgnored var scrollableRegionOffsets: [String: CGFloat] = [:]
    /// Active cross-item text selection, or `nil` when nothing is selected. Change it with
    /// ``setSelection(_:)``.
    ///
    /// Item mutations keep it current, and the host hears
    /// ``DisplayViewportHost/selectedTextWillChange()`` and
    /// ``DisplayViewportHost/selectedTextDidChange()`` exactly when the selected text changes. A new
    /// theme also moves it, and the host hears of that without a comparison of all the text. Text
    /// appended after the selection stays unselected, as in platform text views.
    @ObservationIgnored public internal(set) var selection: DisplaySelection?
    /// Per-frame callback driven while ``setNeedsFrameUpdates(_:)`` is enabled.
    @ObservationIgnored public var onFrameTick: (() -> Void)?
    /// Loads the next older page, which goes above all other items. Return no items when there are no more.
    ///
    /// Called when the top is within one screen (or at least 240 pt) of the view, one page at a time, until it no
    /// longer is. If it throws, it is called again once the reader left the top and is back. Set it again to retry at
    /// once, or to go on after the last page. That, or a list with none of the old items, cancels a page on its way.
    ///
    /// A row can show that it is loading. By the time that goes, the list may show something else:
    ///
    /// ```swift
    /// controller.loadOlder = { [weak controller] in
    ///     controller?.replaceItems(0..<0, with: [loadingRow])
    ///     defer {
    ///         if controller?.items.first?.id == loadingRow.id { controller?.replaceItems(0..<1, with: []) }
    ///     }
    ///     return try await api.olderMessages().map(makeRow)
    /// }
    /// ```
    public var loadOlder: DisplayPageLoad? {
        get { olderPages.load }
        set {
            olderPages.load = newValue
            loadPagesIfNeeded(viewportMoved: false)
        }
    }
    /// Loads the next newer page: ``loadOlder`` for the bottom.
    public var loadNewer: DisplayPageLoad? {
        get { newerPages.load }
        set {
            newerPages.load = newValue
            loadPagesIfNeeded(viewportMoved: false)
        }
    }
    @ObservationIgnored var onReaderScroll: ((ScrollFollowPolicy.ReaderScroll) -> Void)?
    /// Callback invoked right before an ``ExpandableDisplayItem`` is replaced by its expanded
    /// children, allowing callers to update their backing model if needed.
    @ObservationIgnored public var onExpanded:
        ((_ source: any ExpandableDisplayItem, _ expanded: [any DisplayItem]) -> Void)?
    /// Callback invoked when the host detaches (for example when navigating away) or another host
    /// takes its place, passing the ``DisplaySavedPlace`` to persist, or `nil` if initial alignment
    /// never finished or the view was following the end.
    @ObservationIgnored public var onDetach: ((_ savedPlace: DisplaySavedPlace?) -> Void)?
    /// Callback invoked when an image was loaded or found in the provider's cache, with its size in pixels, which may be
    /// that of a smaller copy. An image that comes into view again is told again.
    ///
    /// For an ``ImageItem`` whose proportions aren't known yet: give it a guess, then update it with these, and store them
    /// with your content, so that the row has its height from the start the next time.
    @ObservationIgnored public var onImageLoad: ((_ key: DisplayImageKey, _ size: CGSize) -> Void)?
    /// Callback invoked once when initial alignment finishes and content becomes visible.
    @ObservationIgnored public var onDidShow: (() -> Void)?
    /// Called after ``onDidShow``.
    @ObservationIgnored public var onVisibleItemsReady: (() -> Void)?
    /// Optional predicate that holds the initial reveal while it returns `true`, for at most one
    /// second. Receives the saved place passed to ``restoreSavedPlace(_:)``, if any, so a caller can
    /// wait until content needed for that place has arrived.
    @ObservationIgnored public var isInitialAlignmentBlocked: ((_ pendingRestore: DisplaySavedPlace?) -> Bool)?

    public init(
        configuration: DisplayConfiguration = DisplayConfiguration(),
        appearance: DisplayAppearance = .fallback
    ) {
        self.configuration = configuration
        self.layout = configuration.layout
        self.appearance = appearance
        follow = FollowState(pinsToEnd: configuration.scrollBehavior.pinsToEnd)
    }

    public var context: DisplayContext { DisplayContext(appearance: appearance) }
    /// Current item constraint width in points for ``viewportWidth``.
    public var itemWidth: CGFloat { layout.constraint(forViewportWidth: viewportWidth).width }
    public var preparedCount: Int { preparedCache.entries.count }
    public var preparedRetainedBytes: Int { preparedCache.entries.values.reduce(0) { $0 + $1.content.retainedBytes } }
    public var hasMeasuredSizes: Bool { !measuredItemSizes.isEmpty }
    var effectiveViewportWidth: CGFloat { viewportWidth > 0 ? viewportWidth : Self.fallbackViewportWidth }

    /// Changes the width and padding of the column, and keeps prepared items that are still as wide.
    public func setLayout(_ newLayout: ListLayout) {
        updating {
            var next = newLayout
            next.setViewportWidth(viewportWidth)
            let currentWidth = effectiveViewportWidth
            let constraint = next.constraint(forViewportWidth: currentWidth)
            let newConstraint = next.constraint(forViewportWidth: viewportWidth)
            var reusedSizes: [String: CGSize] = [:]
            for (index, item) in items.enumerated() {
                guard let entry = preparedCache[item.id] else { continue }
                let expectedKey = LayoutKey(
                    contentVersion: itemVersions[index], constraint: newConstraint,
                    themeVersion: appearance.themeVersion)
                if viewportWidth > 0, entry.key == expectedKey {
                    reusedSizes[item.id] = entry.size
                } else {
                    // The new layout estimates this item. Kept, the entry would turn current again
                    // when the width returns to its constraint, and nothing would replace the estimate.
                    preparedCache.remove(item.id)
                }
            }
            measuredItemSizes = reusedSizes
            changeGeometry {
                let current = items
                let sizes = current.map { item in
                    reusedSizes[item.id] ?? item.estimatedSize(for: constraint, context: context)
                }
                next.replaceSizes(in: 0..<next.count, with: sizes)
                layout = next
            }
            applyRememberedSizesIfMatching()
            requestWork()
        }
    }

    func resolveAppearance(_ base: DisplayAppearance) -> DisplayAppearance {
        let baseWithTheme = base.with(theme: appearance.theme, themeVersion: appearance.themeVersion)
        return appearanceProvider?(baseWithTheme) ?? baseWithTheme
    }

    /// Whether the controller is currently pinned to follow new content at the document end.
    public var isFollowing: Bool { follow.isFollowing }
    var isUpdating: Bool { isAdjusting || updateDepth > 0 }
    var isFollowingEnd: Bool {
        follow != .off && (isAwaitingInitialAlignment || follow.isFollowing)
    }

    /// Batches multiple item or geometry mutations: preparation is scheduled once and items are
    /// placed once, when the outermost `updating` call exits, so prepared entries stored inside the
    /// batch are not prepared again. The host hears about a change to the selected text once.
    ///
    /// Returns what `body` returns. If `body` throws, the mutations it made before throwing are
    /// finished as if it had returned.
    @discardableResult
    public func updating<Result>(_ body: () throws -> Result) rethrows -> Result {
        updateDepth += 1
        defer {
            updateDepth -= 1
            if updateDepth == 0 { finishUpdate() }
        }
        return try body()
    }

    private func finishUpdate() {
        finishSelectionEdit()
        alignInitialIfPossible()
        let (needsPlacement, needsWork) = (needsPlacement, needsWork)
        (self.needsPlacement, self.needsWork) = (false, false)
        // Placing lays out the items in view, so that is done first.
        if needsPlacement { host?.setNeedsItemPlacement() }
        if needsWork { prepareAhead() }
        #if DEBUG
            assertInvariants()
        #endif
        loadPagesIfNeeded(viewportMoved: false)
    }

    func requestPlacement() {
        if updateDepth > 0 { needsPlacement = true } else { host?.setNeedsItemPlacement() }
    }

    func requestWork() {
        if updateDepth > 0 { needsWork = true } else { prepareAhead() }
    }

    /// Loads the images on and near the screen again that couldn't be loaded, for example when the reader taps one
    /// or pulls to refresh.
    public func reloadFailedImages() {
        failedImageReloads += 1
        requestPlacement()
    }

    /// Requests or cancels continuous per-frame ``onFrameTick`` callbacks from the attached host.
    public func setNeedsFrameUpdates(_ needed: Bool) {
        needsFrameUpdates = needed
        host?.setNeedsFrameUpdates(needed)
    }

    /// Called by the platform host on each frame.
    public func frameDidTick() { onFrameTick?() }
}
