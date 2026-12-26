public import CoreGraphics
import Foundation
public import Observation
import Synchronization

/// Main-actor coordinator that owns the item list, virtualized ``DisplayLayout``, off-main layout
/// queue, scroll anchoring, and cross-item text selection.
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
    // Nonisolated to avoid the Swift isolated-deinit back-deployment runtime bug (swiftlang/swift#88036).
    nonisolated deinit {
        let retained: [any Sendable] = [
            preparedCache.takeAll(), deferredBackfillResults, items, itemVersions, layout,
            measuredItemSizes, rememberedSizes,
        ]
        let index = itemIndex.take()
        deferredBackfillResults = []
        items = []
        itemVersions = []
        layout = ListLayout()
        measuredItemSizes = [:]
        rememberedSizes = nil
        releaseOffMain(consume retained)
        // Noncopyable, so the task takes `index` by move.
        Task.detached(priority: .utility) { withExtendedLifetime(index) {} }
    }

    final class LayoutInbox: Sendable {
        typealias Item = (result: LayoutQueue.Result, isBackfill: Bool)
        struct State {
            var items: [Item] = []
            var isDrainScheduled = false
            var finishedBackfillGeneration: Int?
        }
        let state = Mutex<State>(State())
    }

    /// Observed property indicating whether the document bottom is within 24 points of the bottom
    /// of the visible viewport.
    public private(set) var isEndVisible = true

    @ObservationIgnored public let configuration: DisplayConfiguration
    @ObservationIgnored public private(set) weak var host: (any DisplayViewportHost)?
    @ObservationIgnored public private(set) var items: [any DisplayItem] = []
    @ObservationIgnored private(set) var itemVersions: [Int] = []
    /// Monotonic counter so a ``LayoutKey`` never matches a previously removed item with the same ID.
    @ObservationIgnored private var lastContentVersion = 0
    @ObservationIgnored var itemIndex = ItemIndex()
    @ObservationIgnored var selectableSpans = SelectableSpans()
    @ObservationIgnored public internal(set) var layout: any DisplayLayout
    @ObservationIgnored var follow: FollowState
    @ObservationIgnored private(set) var liveScrollCredit = ScrollFollowPolicy.LiveScrollCredit()
    /// The newest content when ``liveScrollCredit`` was last empty.
    @ObservationIgnored private var creditedVersion = 0
    @ObservationIgnored private var isAdjusting = false
    @ObservationIgnored private(set) var updateDepth = 0
    struct DeferredUpdates: OptionSet {
        let rawValue: UInt8
        static let placement = Self(rawValue: 1 << 0)
        static let work = Self(rawValue: 1 << 1)
        static let backfill = Self(rawValue: 1 << 2)
    }

    struct RevealState {
        var pendingRestore: DisplaySavedPlace?
        /// How ``DisplayController/scrollToItem(_:alignment:offset:)`` asked for `pendingRestore`, if it did.
        var pendingAlignment: DisplayScrollAlignment?
        var opensAtEnd = false
        var clockStart: ContinuousClock.Instant?
        var timeoutTask: Task<Void, Never>?
    }

    @ObservationIgnored var deferredUpdates: DeferredUpdates = []
    @ObservationIgnored var pendingSelectionEdit: SelectionEdit?
    // Owned by the controller during a drag so item mutations keep the drag anchor on its text.
    @ObservationIgnored var dragAnchor: DisplaySelection?
    /// Where the controller last put the view or saw it. While there is no viewport, the reading place.
    @ObservationIgnored private var baselineTop: CGFloat = 0 { didSet { lostPlace = nil } }
    /// Where the reader was when the view was away and every item around them went, in case they return.
    @ObservationIgnored private var lostPlace: ReadingPlace?
    /// What the items in view were last prepared for.
    @ObservationIgnored var shownFor: (constraint: DisplaySizeConstraint, themeVersion: Int)?
    @ObservationIgnored public private(set) var lastViewport: DisplayViewport?
    /// `nil` once the first screen is shown.
    @ObservationIgnored var reveal: RevealState? = RevealState()
    /// One made without a viewport, to be made again in the next, where the rows it goes to get their real heights.
    @ObservationIgnored private var unseenJump: UnseenJump?
    @ObservationIgnored private var externalNeedsFrameUpdates = false
    /// How often ``reloadFailedImages()`` was called.
    @ObservationIgnored private(set) var failedImageReloads = 0
    @ObservationIgnored var lastRequestedFrameUpdates = false
    @ObservationIgnored private var leadingEdgeNotice = EdgeNotice()
    @ObservationIgnored private var trailingEdgeNotice = EdgeNotice()
    @ObservationIgnored private var isNotifyingEdges = false

    /// Whether content is still held hidden while waiting for initial visible items to prepare and
    /// initial scroll alignment to complete.
    public var isAwaitingInitialAlignment: Bool { reveal != nil }

    /// Stays idle before the first screen is shown, and when the app lays out the items.
    @ObservationIgnored var backfill: BackfillState = .idle {
        didSet { if reveal != nil || !configuration.laysOutItems { backfill = .idle } }
    }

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
    static let fallbackViewportWidth: CGFloat = 600
    static let fallbackScreenHeight: CGFloat = 800
    static let scrollDirectionThreshold: CGFloat = 4
    static let maxExpandedItemsPerFrame = 32
    static let edgeMinimumDistance: CGFloat = 240
    @ObservationIgnored var rememberedSizes: DisplayMeasuredSizes?
    @ObservationIgnored let layoutInbox = LayoutInbox()
    @ObservationIgnored var urgentGeneration = 0
    @ObservationIgnored var backfillGeneration = 0
    @ObservationIgnored var lastScheduledTop: CGFloat = 0
    @ObservationIgnored var lastScheduledHeight: CGFloat = 0
    @ObservationIgnored var isScrollingDown = true
    // Initial alignment reveals unconditionally once `revealTimeout` elapses so slow items cannot leave the view blank.
    static let revealTimeout: Duration = .seconds(1)
    enum Activity: Equatable {
        case idle
        case active(quietFramesRemaining: Int, widthChanged: Bool, jumped: Bool)

        var widthChanged: Bool {
            if case .active(_, let changed, _) = self { return changed }
            return false
        }

        /// The reader last moved by more than a screen, as when dragging the scroller.
        var jumped: Bool {
            if case .active(_, _, let jumped) = self { return jumped }
            return false
        }

        /// The next width or jump would leave behind whatever is drawn beyond the view. It is drawn once the view rests.
        var drawsOnlyVisible: Bool { widthChanged || jumped }
    }

    enum BackfillState: Equatable {
        case idle
        case running
        case needsRebuild
    }

    /// Display ticks without activity required before offscreen backfill resumes. On a 120 Hz
    /// display, 60 Hz input or streaming commits arrive every second frame (tick 0 closes the
    /// active frame, tick 1 passes the intervening 8.3 ms frame, tick 2 confirms no 60 Hz update
    /// arrived on the following frame).
    static let quietFramesToResume = 3
    /// Backfill results coalesced in ``LayoutInbox`` before waking the main actor, unless urgent
    /// work arrives or backfill finishes/pauses a batch.
    nonisolated static let backfillDrainBatchSize = 32
    @ObservationIgnored var activity: Activity = .idle
    @ObservationIgnored var liveResizeChangedWidth = false
    @ObservationIgnored var hasPendingInboxDrain = false
    @ObservationIgnored var deferredBackfillResults: [LayoutQueue.Result] = []
    @ObservationIgnored lazy var queue = LayoutQueue(concurrency: configuration.concurrency) {
        [weak self, inbox = layoutInbox] result, isBackfill, backfillStopped, finishedGeneration in
        let shouldSchedule = inbox.state.withLock { s -> Bool in
            s.items.append((result, isBackfill))
            if let finishedGeneration {
                s.finishedBackfillGeneration = max(
                    s.finishedBackfillGeneration ?? 0, finishedGeneration)
            }
            guard !s.isDrainScheduled else { return false }
            guard !isBackfill || backfillStopped || s.items.count >= Self.backfillDrainBatchSize
            else { return false }
            s.isDrainScheduled = true
            return true
        }
        if shouldSchedule { Task { @MainActor [weak self] in self?.drainInbox() } }
    }

    @ObservationIgnored var scrollableRegionOffsets: [String: CGFloat] = [:]
    /// Active cross-item text selection, or `nil` when nothing is selected. Change it with
    /// ``setSelection(_:)``.
    ///
    /// Item mutations keep it current, and the host hears
    /// ``DisplayViewportHost/selectedTextWillChange()`` and
    /// ``DisplayViewportHost/selectedTextDidChange()`` exactly when the selected text changes. Text
    /// appended after the selection stays unselected, as in platform text views.
    @ObservationIgnored public internal(set) var selection: DisplaySelection?
    /// Per-frame callback driven while ``setNeedsFrameUpdates(_:)`` is enabled.
    @ObservationIgnored public var onFrameTick: (() -> Void)?
    /// Callback to load an older page: fired when the top edge comes within one screen (or at least 240 pt) of the
    /// view, and again when new items at that edge leave it that near.
    ///
    /// Items that the callback itself adds, such as a row that shows the app is loading, don't fire it again. Those
    /// added later do, so check whether a page is loading already.
    @ObservationIgnored public var onNearLeadingEdge: (() -> Void)?
    /// Callback to load a newer page: ``onNearLeadingEdge`` for the bottom edge.
    @ObservationIgnored public var onNearTrailingEdge: (() -> Void)?
    @ObservationIgnored var onReaderScroll: ((ScrollFollowPolicy.ReaderScroll) -> Void)?
    /// Callback invoked right before an ``ExpandableDisplayItem`` is replaced by its expanded
    /// children, allowing callers to update their backing model if needed.
    @ObservationIgnored public var onExpanded:
        ((_ source: any ExpandableDisplayItem, _ expanded: [any DisplayItem]) -> Void)?
    /// Callback invoked when the host detaches (for example when navigating away) or another host
    /// takes its place, passing the ``DisplaySavedPlace`` to persist, or `nil` if initial alignment
    /// never finished or the view was following the end.
    @ObservationIgnored public var onDetach: ((_ savedPlace: DisplaySavedPlace?) -> Void)?
    /// Callback invoked once when initial alignment finishes and content becomes visible.
    @ObservationIgnored public var onDidShow: (() -> Void)?
    /// Callback invoked whenever all currently visible items have up-to-date prepared entries
    /// (for example to start UI tests or measurements once the screen is fully rendered).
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
        follow = FollowState(isFollowing: configuration.scrollBehavior.pinsToEnd)
    }

    public var context: DisplayContext { DisplayContext(appearance: appearance) }
    /// Current item constraint width in points for ``viewportWidth``.
    public var itemWidth: CGFloat { layout.constraint(forViewportWidth: viewportWidth).width }
    public var preparedCount: Int { preparedCache.count }
    public var preparedRetainedBytes: Int { preparedCache.bytes }
    public var hasMeasuredSizes: Bool { !measuredItemSizes.isEmpty }
    var effectiveViewportWidth: CGFloat { viewportWidth > 0 ? viewportWidth : Self.fallbackViewportWidth }

    /// Swaps the active ``DisplayLayout`` at runtime (for example switching between ``ListLayout``
    /// and ``WaterfallLayout``) while preserving cached prepared items whose constraint still matches.
    public func setLayout(_ newLayout: any DisplayLayout) {
        updating {
            var next = newLayout
            next.setViewportWidth(viewportWidth)
            let currentWidth = effectiveViewportWidth
            let constraint = next.constraint(forViewportWidth: currentWidth)
            let newConstraint = next.constraint(forViewportWidth: viewportWidth)
            var reusedSizes: [String: CGSize] = [:]
            var stale: [PreparedEntry] = []
            for (index, item) in items.enumerated() {
                guard let entry = preparedCache[item.id] else { continue }
                let expectedKey = LayoutKey(
                    contentVersion: itemVersions[index], constraint: newConstraint,
                    themeVersion: appearance.themeVersion)
                if viewportWidth > 0, entry.key == expectedKey {
                    reusedSizes[item.id] = entry.size
                } else if let dropped = preparedCache.remove(item.id) {
                    // The new layout estimates this item. Kept, the entry would turn current again
                    // when the width returns to its constraint, and nothing would replace the estimate.
                    stale.append(dropped)
                }
            }
            releaseOffMain(consume stale)
            clearMeasuredItemSizes(replacingWith: reusedSizes)
            changeGeometry {
                let current = items
                let sizes = current.map { item in
                    reusedSizes[item.id] ?? item.estimatedSize(for: constraint, context: context)
                }
                next.replaceSizes(in: 0..<next.count, with: sizes)
                layout = next
            }
            applyRememberedSizesIfMatching()
            if configuration.laysOutItems {
                requestWork()
                scheduleBackfill()
            }
        }
    }

    func resolveAppearance(_ base: DisplayAppearance) -> DisplayAppearance {
        let baseWithTheme = base.with(theme: appearance.theme, themeVersion: appearance.themeVersion)
        return appearanceProvider?(baseWithTheme) ?? baseWithTheme
    }

    /// Whether the controller is currently pinned to follow new content at the document end.
    public var isFollowing: Bool { configuration.scrollBehavior.pinsToEnd && follow.isFollowing }
    var isUpdating: Bool { isAdjusting || updateDepth > 0 }
    private var isFollowingEnd: Bool {
        configuration.scrollBehavior.pinsToEnd && (isAwaitingInitialAlignment || follow.isFollowing)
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
        let pending = deferredUpdates
        deferredUpdates = []
        updateFrameUpdates()
        // Place before scheduling off-main work: a host that places synchronously (macOS) prepares
        // visible items in `ensureVisibleItemsReady`, so `scheduleWork()` and `scheduleBackfill()`
        // skip them instead of duplicating them in the background.
        if pending.contains(.placement) { host?.setNeedsItemPlacement() }
        if pending.contains(.work) { scheduleWork() }
        if pending.contains(.backfill) { scheduleBackfill() }
        #if DEBUG
            assertInvariants()
        #endif
        notifyEdgeProximityIfNeeded(viewportMoved: false)
    }

    func requestPlacement() {
        if updateDepth > 0 {
            deferredUpdates.insert(.placement)
        } else {
            host?.setNeedsItemPlacement()
        }
    }

    private func requestWork() {
        if updateDepth > 0 {
            deferredUpdates.insert(.work)
        } else {
            scheduleWork()
        }
    }

    /// Loads the images on and near the screen again that couldn't be loaded, for example when the reader taps one
    /// or pulls to refresh.
    public func reloadFailedImages() {
        failedImageReloads += 1
        requestPlacement()
    }

    /// Requests or cancels continuous per-frame ``onFrameTick`` callbacks from the attached host.
    public func setNeedsFrameUpdates(_ needed: Bool) {
        externalNeedsFrameUpdates = needed
        updateFrameUpdates()
    }

    var desiredFrameUpdates: Bool {
        let needsActivityTicks =
            activity != .idle || hasPendingInboxDrain
            || (!isAwaitingInitialAlignment && (isLiveWidthResizing || isLiveScrolling || isBackfillHeldForNothing))
        return externalNeedsFrameUpdates || needsActivityTicks
    }

    func updateFrameUpdates() {
        let needed = desiredFrameUpdates
        lastRequestedFrameUpdates = needed
        host?.setNeedsFrameUpdates(needed)
    }

    func updateFrameUpdatesIfNeeded() {
        if desiredFrameUpdates != lastRequestedFrameUpdates { updateFrameUpdates() }
    }

    /// Invokes ``onFrameTick``, drains any remaining batched
    /// layout results, and tracks quiet frames so offscreen work resumes once motion and updates
    /// stop. Called by the platform host on each display link tick.
    public func frameDidTick() {
        onFrameTick?()
        if hasPendingInboxDrain { drainInbox() }
        advanceActivityQuiescence()
    }

    private func startRevealClockIfNeeded() {
        guard let reveal, reveal.timeoutTask == nil else { return }
        let start = reveal.clockStart ?? .now
        self.reveal?.clockStart = start
        self.reveal?.timeoutTask = Task { [weak self] in
            try? await Task.sleep(until: start + Self.revealTimeout, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.alignInitialIfPossible()
        }
    }

    /// Binds a platform ``DisplayViewportHost`` to this controller and syncs document height,
    /// initial alignment, and background layout work.
    ///
    /// A host attached before is detached first. SwiftUI adds a view's replacement before it removes the
    /// view, and AppKit and UIKit move a view between windows without taking it out in between.
    public func attach(_ host: any DisplayViewportHost) {
        if let previous = self.host { detach(previous) }
        updating {
            self.host = host
            lastViewport = nil
            host.setContentVisible(!isAwaitingInitialAlignment)
            adjusting { host.setDocumentHeight(layout.totalHeight) }
            if let viewport = host.viewport { viewportBecameAvailable(viewport) }
            alignInitialIfPossible()
            setBackfillPaused(shouldPauseBackfill)
            if !isAwaitingInitialAlignment { scheduleBackfill() }
            requestPlacement()
            updateFrameUpdates()
        }
    }

    /// Unbinds `host`, notifies ``onDetach``, trims far offscreen prepared items, and cancels
    /// queued background work.
    public func detach(_ host: any DisplayViewportHost) {
        guard self.host === host else { return }
        baselineTop = viewportTop
        onDetach?(isAwaitingInitialAlignment ? nil : savedPlace())
        let stale = deferredBackfillResults
        deferredBackfillResults = []
        let pendingInbox = layoutInbox.state.withLock { s -> [LayoutQueue.Result] in
            let dropped = s.items.map(\.result)
            s.items.removeAll()
            s.isDrainScheduled = false
            s.finishedBackfillGeneration = nil
            return dropped
        }
        releaseOffMain(consume stale)
        releaseOffMain(consume pendingInbox)
        dropFarPreparedItems(
            from: baselineTop, screen: host.viewport?.visibleHeight ?? Self.fallbackScreenHeight)
        reveal?.timeoutTask?.cancel()
        reveal?.timeoutTask = nil
        reveal?.clockStart = nil
        backfill = .idle
        activity = .idle
        resetLiveScrollCredit()
        liveResizeChangedWidth = false
        hasPendingInboxDrain = false
        setBackfillPaused(false)
        urgentGeneration &+= 1
        backfillGeneration &+= 1
        let (uGen, bGen) = (urgentGeneration, backfillGeneration)
        queue.enqueueCancelAll(urgentGeneration: uGen, backfillGeneration: bGen)
        host.setNeedsFrameUpdates(false)
        if self.host === host { self.host = nil }
    }

    /// Notifies the controller that ``host``'s viewport size, insets, or scroll offset changed.
    ///
    /// Called by `DisplayDocumentView` and `DisplayScrollView` on scroll, resize, and inset
    /// changes. Handles character-anchored width resize, follow-state transitions, and scheduling
    /// visible layout work.
    public func viewportDidChange() {
        guard let host, !isAdjusting else { return }
        guard let viewport = host.viewport else {
            lastViewport?.size.height = 0  // However tall it opens again, that is a new height.
            return
        }
        let top = host.viewportTop
        guard let last = lastViewport else {
            updating {
                viewportBecameAvailable(viewport)
                alignInitialIfPossible()
            }
            return
        }
        if viewport != last {
            updating {
                lastViewport = viewport
                let widthChanged = viewport.size.width != last.size.width
                let resizeAnchor =
                    widthChanged && !isFollowingEnd && !isAwaitingInitialAlignment
                    ? ResizeAnchor(atViewportTop: baselineTop, height: last.visibleHeight, in: self) : nil
                if widthChanged { setViewportWidth(viewport.size.width) }
                if isAwaitingInitialAlignment {
                    move(to: initialTargetTop(viewport).top)
                } else if makeUnseenJump() {
                    // It moved the view.
                } else if isFollowingEnd
                    || (configuration.scrollBehavior.pinsToEnd
                        && viewport.bottomInset != last.bottomInset
                        && isNearEnd(top: baselineTop, last))
                {
                    move(to: endTop(viewport))
                } else if let restoredTop = resizeAnchor?.viewportTop(in: self) {
                    move(to: restoredTop)
                } else {
                    move(to: baselineTop)
                }
                alignInitialIfPossible()
                viewportDidMove()
            }
            return
        }
        let from = baselineTop
        guard abs(top - from) > ScrollFollowPolicy.minimumMovement else { return }
        // From past the end the rubber band returns to the end, but AppKit's settles on the end
        // as it was a frame earlier, short of an end the document has grown past since: that is
        // not the reader leaving the end, so the view goes to the end in the same pass.
        if isFollowingEnd, liveStretch(at: from) > 0, top < endTop(viewport) {
            move(to: endTop(viewport))
            viewportDidMove()
            return
        }
        baselineTop = top
        if abs(top - from) > Self.scrollDirectionThreshold { isScrollingDown = top > from }
        if !isAwaitingInitialAlignment, !items.isEmpty,
            let scroll = ScrollFollowPolicy.readerScroll(
                from: from, to: top, endTop: endTop(viewport),
                isNearBottom: isNearEnd(top: top, viewport))
        {
            if configuration.scrollBehavior.pinsToEnd {
                follow.note(scroll)
                if isLiveScrolling, !follow.isFollowing {
                    liveScrollCredit.noteReaderMove(from: from, to: top, endTop: endTop(viewport))
                } else {
                    resetLiveScrollCredit()
                }
            }
            onReaderScroll?(scroll)
        } else if !isLiveScrolling {
            resetLiveScrollCredit()
        }
        updateEndVisibility()
        viewportDidMove(jumped: abs(top - from) > viewport.visibleHeight)
    }

    private func viewportBecameAvailable(_ viewport: DisplayViewport) {
        updating {
            lastViewport = viewport
            let wasAwaiting = isAwaitingInitialAlignment
            let (top, place) = (baselineTop, readingPlace(atViewportTop: baselineTop, includeFallbacks: false))
            let widthChanged = viewportWidth != viewport.size.width
            let resizeAnchor =
                widthChanged && !wasAwaiting
                ? ResizeAnchor(atViewportTop: baselineTop, height: anchoredHeight, in: self) : nil
            if widthChanged { setViewportWidth(viewport.size.width) }
            if !isAwaitingInitialAlignment {
                if !makeUnseenJump(), !wasAwaiting {
                    move(
                        to: isFollowingEnd
                            ? endTop(viewport)
                            : resizeAnchor?.viewportTop(in: self) ?? place.flatMap { offset(for: $0) } ?? top)
                }
            } else if !items.isEmpty {
                move(to: initialTargetTop(viewport).top)
            } else {
                baselineTop = host?.viewportTop ?? 0
                updateEndVisibility()
            }
            if !isAwaitingInitialAlignment, backfill == .needsRebuild { scheduleBackfill() }
            viewportDidMove()
        }
    }

    /// Position of the item with `id` in ``items``, or `nil` if there is none.
    ///
    /// When IDs repeat, returns the first occurrence.
    public func index(forItemID id: String) -> Int? { itemIndex.index(for: id) }

    /// Replaces the full item list while preserving cached prepared items and scroll anchoring for
    /// items whose ID and content did not change.
    ///
    /// Common incremental edits (no-ops, in-place content updates, and single-range inserts or
    /// deletions such as appends and prepends) automatically route to the faster ``updateItems(_:sizes:prepared:)``
    /// and ``replaceItems(_:with:sizes:prepared:)`` paths so callers don't pay a full index and
    /// layout rebuild.
    ///
    /// Pass `measuredSizes` when you already know exact item sizes for the current constraint.
    /// Removed items have their cached prepared entries released off the main thread.
    public func setItems(_ newItems: [any DisplayItem], measuredSizes: [String: CGSize] = [:]) {
        if measuredSizes.isEmpty, routeIncrementalSetItems(newItems) { return }
        updating {
            let ids = newItems.map(\.id)
            let oldIndices = itemIndex.indices(of: ids)
            var matchedPrefix = 0
            var hasChangedContent = false
            let versions = newItems.indices.map { n in
                guard let i = oldIndices[n] else { return nextContentVersion() }
                if i == matchedPrefix { matchedPrefix += 1 }
                if items[i].isContentEqual(to: newItems[n]) { return itemVersions[i] }
                hasChangedContent = true
                forgetSizes(of: items[i])
                return nextContentVersion()
            }
            if oldIndices.allSatisfy({ $0 == nil }) { (leadingEdgeNotice, trailingEdgeNotice) = (.init(), .init()) }
            beginSelectionEdit { _ in
                let (oldCount, newCount) = (items.count, newItems.count)
                var prefix = 0
                while prefix < min(oldCount, newCount), oldIndices[prefix] == prefix,
                    versions[prefix] == itemVersions[prefix]
                {
                    prefix += 1
                }
                var suffix = 0
                while suffix < min(oldCount, newCount) - prefix,
                    oldIndices[newCount - 1 - suffix] == oldCount - 1 - suffix,
                    versions[newCount - 1 - suffix] == itemVersions[oldCount - 1 - suffix]
                {
                    suffix += 1
                }
                return PendingSplice(
                    range: prefix..<(oldCount - suffix),
                    items: Array(newItems[prefix..<(newCount - suffix)]))
            }
            var dropped: [PreparedEntry] = []
            if matchedPrefix < items.count, !preparedCache.isEmpty || !measuredItemSizes.isEmpty {
                if ids.isEmpty {
                    let cleared = preparedCache.takeAll()
                    releaseOffMain(consume cleared)
                    clearMeasuredItemSizes()
                    resetLiveScrollCredit()
                } else {
                    let newIDs = Set(ids)
                    dropped = preparedCache.removeAll(notIn: newIDs)
                    // Evicted items keep a measured size without a prepared entry.
                    for id in measuredItemSizes.keys where !newIDs.contains(id) {
                        measuredItemSizes.removeValue(forKey: id)
                    }
                }
            }
            var oldItems: [any DisplayItem] = []
            changeGeometry {
                let constraint = layout.constraint(forViewportWidth: effectiveViewportWidth)
                let remembered = rememberedSizes(matching: itemWidth)
                let ctx = context
                // A local: reading the class property per element costs an access check each time.
                let oldLayout = layout
                let sizes = ids.indices.map { n in
                    if let size = measuredSizes[ids[n]], size.height.isFinite { return size }
                    if let old = oldIndices[n] { return oldLayout.size(at: old) }
                    let item = newItems[n]
                    return measuredItemSizes[item.id] ?? remembered?.size(for: item)
                        ?? item.estimatedSize(for: constraint, context: ctx)
                }
                oldItems = items
                items = newItems
                itemVersions = versions
                let hasCustomGroups = zip(newItems, ids).contains { $0.groupID != $1 }
                itemIndex.replaceAll(ids: ids, groups: hasCustomGroups ? newItems.map(\.groupID) : nil)
                selectableSpans.forget(after: 0)
                layout.replaceSizes(in: 0..<layout.count, with: sizes)
            }
            finishSelectionEdit()
            let oldCount = oldItems.count
            if matchedPrefix < oldCount, !scrollableRegionOffsets.isEmpty {
                scrollableRegionOffsets = scrollableRegionOffsets.filter {
                    itemIndex.index(for: $0.key) != nil
                }
            }
            releaseOffMain(consume dropped, consume oldItems)
            if selection != nil, orderedSelection() == nil { setSelection(nil) }
            if configuration.laysOutItems, !isAwaitingInitialAlignment,
                hasChangedContent || matchedPrefix < oldCount || newItems.count != oldCount
            {
                backfill = .needsRebuild
                syncBackfillPause()
            }
            requestWork()
        }
    }

    private func routeIncrementalSetItems(_ newItems: [any DisplayItem]) -> Bool {
        guard !items.isEmpty, !newItems.isEmpty, !itemIndex.hasDuplicateIDs else { return false }
        let oldCount = items.count
        let newCount = newItems.count
        let minCount = min(oldCount, newCount)
        var prefix = 0
        while prefix < minCount,
            items[prefix].id == newItems[prefix].id,
            items[prefix].groupID == newItems[prefix].groupID,
            items[prefix].isContentEqual(to: newItems[prefix])
        {
            prefix += 1
        }
        if prefix == oldCount, prefix == newCount { return true }
        var suffix = 0
        while suffix < minCount - prefix,
            items[oldCount - 1 - suffix].id == newItems[newCount - 1 - suffix].id,
            items[oldCount - 1 - suffix].groupID == newItems[newCount - 1 - suffix].groupID,
            items[oldCount - 1 - suffix].isContentEqual(to: newItems[newCount - 1 - suffix])
        {
            suffix += 1
        }
        let oldRange = prefix..<(oldCount - suffix)
        let newRange = prefix..<(newCount - suffix)
        if oldRange.count == newRange.count {
            for offset in 0..<oldRange.count
            where items[oldRange.lowerBound + offset].id != newItems[newRange.lowerBound + offset].id {
                return false
            }
            var updates: [(index: Int, item: any DisplayItem)] = []
            updates.reserveCapacity(oldRange.count)
            for i in oldRange
            where !items[i].isContentEqual(to: newItems[i]) || items[i].groupID != newItems[i].groupID {
                updates.append((i, newItems[i]))
            }
            updateItems(updates)
            return true
        }
        if oldRange.isEmpty {
            guard newRange.allSatisfy({ itemIndex.index(for: newItems[$0].id) == nil }) else {
                return false
            }
            replaceItems(oldRange, with: Array(newItems[newRange]))
            return true
        }
        if newRange.isEmpty {
            replaceItems(oldRange, with: [])
            return true
        }
        return false
    }

    /// Updates item sizes in ``layout`` while keeping the viewport anchored to the current reading place.
    ///
    /// Unknown IDs and non-finite heights are ignored.
    public func setSizes(_ sizes: [String: CGSize]) {
        setSizes(indexed(sizes))
    }

    /// `unseen` are the items whose sizes so far the reader never saw.
    func setSizes(_ updates: [(index: Int, size: CGSize)], unseen: Set<Int> = []) {
        updating {
            let guessed = isLiveScrolling ? unseen.filter { !isNewSinceCredit(at: $0) } : []
            guard !guessed.isEmpty else { return setSizes(updates, unseen: unseen, isGrowth: true) }
            setSizes(updates.filter { guessed.contains($0.index) }, unseen: unseen, isGrowth: false)
            setSizes(updates.filter { !guessed.contains($0.index) }, unseen: unseen, isGrowth: true)
        }
    }

    private func setSizes(_ updates: [(index: Int, size: CGSize)], unseen: Set<Int>, isGrowth: Bool) {
        guard !updates.isEmpty else { return }
        let skipPlacement = areUpdatesBelowKeptBand(updates)
        changeGeometry(preservesIDs: true, unseen: unseen, isGrowth: isGrowth, skipsPlacement: skipPlacement) {
            layout.setSizes(updates)
        }
    }

    func resetLiveScrollCredit() {
        liveScrollCredit = .init()
        creditedVersion = lastContentVersion
    }

    /// Whether the item came or changed since the credit was last empty. The first real size of any other only
    /// corrects a guess, so the document didn't grow by it.
    func isNewSinceCredit(at index: Int) -> Bool { itemVersions[index] > creditedVersion }

    private func keptBandBottom() -> CGFloat? {
        guard !isAwaitingInitialAlignment, !isFollowingEnd,
            let viewport = host?.viewport,
            layout is ListLayout || layout is WaterfallLayout
        else { return nil }
        return viewportTop + viewport.visibleHeight + Self.keptScreensBelow * viewport.visibleHeight
    }

    private func areUpdatesBelowKeptBand(_ updates: [(index: Int, size: CGSize)]) -> Bool {
        guard let keepBottom = keptBandBottom() else { return false }
        for update in updates where layout.frame(forItemAt: update.index).minY <= keepBottom {
            return false
        }
        return true
    }

    private func areItemUpdatesBelowKeptBand(
        _ updates: [(index: Int, item: any DisplayItem)]
    ) -> Bool {
        guard let keepBottom = keptBandBottom() else { return false }
        for (index, item) in updates
        where items.indices.contains(index) && items[index].id == item.id {
            if layout.frame(forItemAt: index).minY <= keepBottom { return false }
        }
        return true
    }

    // A loop, not `compactMap`: a main-actor closure pays a runtime executor check per call, and
    // this runs on every streaming size update.
    private func indexed(_ sizes: [String: CGSize]) -> [(index: Int, size: CGSize)] {
        var updates: [(index: Int, size: CGSize)] = []
        updates.reserveCapacity(sizes.count)
        for (id, size) in sizes where size.height.isFinite {
            if let index = itemIndex.index(for: id) { updates.append((index, size)) }
        }
        return updates
    }

    /// Splices `replacement` into `range` of ``items`` while anchoring scroll position and keeping
    /// any selection on its text.
    ///
    /// - Parameters:
    ///   - range: Index range in ``items`` to replace (use `items.count..<items.count` to append).
    ///   - replacement: New items to insert.
    ///   - sizes: Optional known sizes keyed by item ID.
    ///   - prepared: Optional prepared items already built for the current width and theme, keyed
    ///     by item ID. The controller stamps their post-splice ``LayoutKey``, caches them, and uses
    ///     them for selection edits without falling back to un-prepared text builders.
    public func replaceItems(
        _ range: Range<Int>, with replacement: [any DisplayItem],
        sizes: [String: CGSize] = [:], prepared: [String: any DisplayPreparedItem] = [:]
    ) {
        updating {
            splice(range, with: replacement, sizes: sizes, prepared: prepared)
            if replacement.contains(where: { prepared[$0.id] == nil }) { backfill = .needsRebuild }
            noteActivity()
            requestWork()
        }
    }

    func splice(
        _ range: Range<Int>, with replacement: [any DisplayItem],
        sizes: [String: CGSize], prepared: [String: any DisplayPreparedItem], isGrowth: Bool = true
    ) {
        beginSelectionEdit { _ in PendingSplice(range: range, items: replacement, prepared: prepared) }
        var old: [String: (item: any DisplayItem, version: Int, size: CGSize)] = [:]
        old.reserveCapacity(range.count)
        for i in range { old[items[i].id] = (items[i], itemVersions[i], layout.size(at: i)) }
        let defaultConstraint = layout.constraint(forViewportWidth: effectiveViewportWidth)
        let currentConstraint = viewportWidth > 0 ? layout.constraint(forViewportWidth: viewportWidth) : nil
        let hasMatchingRemembered = rememberedSizes(matching: itemWidth) != nil
        let themeVersion = appearance.themeVersion
        var newVersions: [Int] = []
        newVersions.reserveCapacity(replacement.count)
        var newSizes: [CGSize] = []
        newSizes.reserveCapacity(replacement.count)
        var discardedEntries: [PreparedEntry] = []

        for item in replacement {
            let id = item.id
            let previous = old[id]
            let sameContent = previous.map { $0.item.isContentEqual(to: item) } ?? false
            let version: Int
            if let previous, sameContent {
                version = previous.version
            } else {
                if let previous { forgetSizes(of: previous.item) }
                version = nextContentVersion()
            }
            newVersions.append(version)
            let preparedContent = prepared[id]
            if let preparedContent, let currentConstraint {
                let entry = PreparedEntry(
                    itemID: id,
                    key: LayoutKey(
                        contentVersion: version, constraint: currentConstraint,
                        themeVersion: themeVersion),
                    content: preparedContent)
                if let replaced = preparedCache.insert(entry) { discardedEntries.append(replaced) }
                measuredItemSizes[id] = entry.size
            }
            let resolved =
                sizes[id] ?? preparedContent?.size ?? (sameContent ? previous?.size : nil)
                ?? measuredItemSizes[id] ?? (hasMatchingRemembered ? rememberedSizes?.size(for: item) : nil)
            newSizes.append(
                resolved ?? item.estimatedSize(for: defaultConstraint, context: context))
        }

        if !old.isEmpty {
            let kept = Set(replacement.lazy.map(\.id))
            for id in old.keys where !kept.contains(id) {
                if let dropped = preparedCache.remove(id) { discardedEntries.append(dropped) }
                measuredItemSizes.removeValue(forKey: id)
                scrollableRegionOffsets.removeValue(forKey: id)
            }
        }
        changeGeometry(replacingRange: range, isGrowth: isGrowth) {
            items.replaceSubrange(range, with: replacement)
            itemVersions.replaceSubrange(range, with: newVersions)
            itemIndex.replace(range, ids: replacement.map(\.id), groups: replacement.map(\.groupID))
            selectableSpans.forget(after: range.lowerBound)
            layout.replaceSizes(in: range, with: newSizes)
        }
        // Nor do what they were replaced with, when that gets its real sizes.
        if !isGrowth { creditedVersion = lastContentVersion }
        finishSelectionEdit()
        releaseOffMain(consume discardedEntries, consume old)
        if !prepared.isEmpty { trimPreparedItems() }
        if selection != nil, orderedSelection() == nil { setSelection(nil) }
    }

    /// Updates existing items in place by index without modifying item IDs or rebuilding the
    /// layout index.
    ///
    /// Entries whose `index` is out of bounds or whose `item.id` does not match `items[index].id`
    /// are ignored. Changed items given neither a finite size nor a prepared item, and changed
    /// placeholders, are scheduled for preparation. When `prepared` holds an item's prepared output
    /// for the current width and theme, the controller stamps its post-update ``LayoutKey``, caches
    /// it, and avoids falling back to un-prepared text builders during selection edits.
    public func updateItems(
        _ updates: [(index: Int, item: any DisplayItem)], sizes: [String: CGSize] = [:],
        prepared: [String: any DisplayPreparedItem] = [:]
    ) {
        updating {
            var resolvedSizes = sizes
            var needsPreparation = false
            let currentConstraint =
                viewportWidth > 0 ? layout.constraint(forViewportWidth: viewportWidth) : nil
            let themeVersion = appearance.themeVersion
            var discardedEntries: [PreparedEntry] = []
            var discardedItems: [any DisplayItem] = []

            let skipPlacement =
                areItemUpdatesBelowKeptBand(updates)
                && (sizes.isEmpty || areUpdatesBelowKeptBand(indexed(sizes)))
            changeGeometry(preservesIDs: true, skipsPlacement: skipPlacement) {
                let tracksSelection = selection != nil || dragAnchor != nil
                let batches =
                    tracksSelection
                    ? Self.contiguousUpdateRuns(updates, matching: items)
                    : [updates]
                for batch in batches {
                    if tracksSelection, let first = batch.first, let last = batch.last {
                        let range = first.index..<(last.index + 1)
                        beginSelectionEdit { window in
                            range.upperBound > window.lowerBound
                                && range.lowerBound <= window.upperBound
                                ? PendingSplice(
                                    range: range, items: batch.map(\.item), prepared: prepared)
                                : nil
                        }
                    }
                    var groups: [Int: String] = [:]
                    for (index, item) in batch
                    where items.indices.contains(index) && items[index].id == item.id {
                        let changed = !items[index].isContentEqual(to: item)
                        let preparedContent = prepared[item.id]
                        if changed {
                            itemVersions[index] = nextContentVersion()
                            forgetSizes(of: items[index])
                            // A placeholder still needs expanding whatever its size.
                            let hasSize = sizes[item.id]?.height.isFinite == true
                            if preparedContent == nil, !hasSize || item is any ExpandableDisplayItem {
                                needsPreparation = true
                            }
                            discardedItems.append(items[index])
                        }
                        items[index] = item
                        if let preparedContent {
                            if let currentConstraint {
                                let entry = PreparedEntry(
                                    itemID: item.id,
                                    key: LayoutKey(
                                        contentVersion: itemVersions[index],
                                        constraint: currentConstraint,
                                        themeVersion: themeVersion),
                                    content: preparedContent)
                                if let replaced = preparedCache.insert(entry) {
                                    discardedEntries.append(replaced)
                                }
                                measuredItemSizes[item.id] = entry.size
                            }
                            resolvedSizes[item.id] = preparedContent.size
                        }
                        groups[index] = itemIndex.groupID(at: index) == item.groupID ? nil : item.groupID
                        if changed { selectableSpans.forget(after: index) }
                    }
                    itemIndex.setGroups(groups)
                    if tracksSelection { finishSelectionEdit() }
                }
                layout.setSizes(indexed(resolvedSizes))
            }
            releaseOffMain(consume discardedEntries, consume discardedItems)
            if !prepared.isEmpty { trimPreparedItems() }
            if needsPreparation {
                backfill = .needsRebuild
                if !skipPlacement { requestWork() }
            }
            noteActivity()
        }
    }

    private static func contiguousUpdateRuns(
        _ updates: [(index: Int, item: any DisplayItem)], matching items: [any DisplayItem]
    ) -> [[(index: Int, item: any DisplayItem)]] {
        var byIndex: [Int: any DisplayItem] = [:]
        byIndex.reserveCapacity(updates.count)
        for (index, item) in updates
        where items.indices.contains(index) && items[index].id == item.id {
            byIndex[index] = item
        }
        guard byIndex.count > 1 else {
            return byIndex.first.map { [[(index: $0.key, item: $0.value)]] } ?? []
        }
        var runs: [[(index: Int, item: any DisplayItem)]] = []
        for index in byIndex.keys.sorted() {
            guard let item = byIndex[index] else { continue }
            if let last = runs.last?.last, last.index + 1 == index {
                runs[runs.count - 1].append((index, item))
            } else {
                runs.append([(index, item)])
            }
        }
        return runs
    }

    private func nextContentVersion() -> Int {
        lastContentVersion &+= 1
        return lastContentVersion
    }

    func clearMeasuredItemSizes(replacingWith replacement: [String: CGSize] = [:]) {
        let old = measuredItemSizes
        measuredItemSizes = replacement
        if old.count > 256 { releaseOffMain(consume old) }
    }

    func isSelectable(_ item: any DisplayItem) -> Bool {
        (item as? any SelectableDisplayItem)?.isSelectable ?? false
    }

    func isSelectable(at index: Int) -> Bool { isSelectable(items[index]) }

    func selectableSpan(in range: Range<Int>) -> Int {
        selectableSpans.sum(in: range) { selectableSpan(of: items[$0]) }
    }

    /// Its length, and 1 for the break to the next item.
    private func selectableSpan(of item: any DisplayItem) -> Int {
        guard let item = item as? any SelectableDisplayItem, item.isSelectable else { return 0 }
        return 1 + (item.selectableUTF16Length(context: context) ?? 0)
    }

    /// `isGrowth` unless the change only replaces guessed sizes with real ones.
    func changeGeometry(
        preservesIDs: Bool = false, replacingRange: Range<Int>? = nil, unseen: Set<Int> = [],
        isGrowth: Bool = true, skipsPlacement: Bool = false, _ change: () -> Void
    ) {
        let follows = isFollowingEnd
        let top = viewportTop
        let oldEnd = host?.viewport.map { endTop($0) }
        // A live scroll's rubber band holds the viewport past an edge, and the gesture's next
        // event puts it as far past that edge again: moving it in between shows each line twice.
        let stretch = liveStretch(at: top)
        let place: ReadingPlace? =
            if follows || stretch != 0 {
                nil
            } else if let replacingRange {
                readingPlace(atViewportTop: top, replacingRange: replacingRange)
            } else {
                readingPlace(atViewportTop: top, includeFallbacks: !preservesIDs, isUnseen: unseen.contains)
            }
        change()
        adjusting { host?.setDocumentHeight(layout.totalHeight) }
        if let viewport = host?.viewport {
            if isAwaitingInitialAlignment {
                move(to: initialTargetTop(viewport).top)
            } else if stretch != 0 {
                move(to: stretch < 0 ? top : endTop(viewport) + stretch)
            } else if follows {
                move(to: endTop(viewport))
            } else {
                let target = place.flatMap { offset(for: $0) } ?? top
                // Hosts keep a live scroll's position past an edge, which only a stretch needs.
                move(to: isLiveScrolling ? min(max(target, 0), endTop(viewport)) : target)
                if isGrowth, isLiveScrolling, configuration.scrollBehavior.pinsToEnd, let oldEnd {
                    liveScrollCredit.noteEndChange(
                        oldEnd: oldEnd, newEnd: endTop(viewport), anchorShift: baselineTop - top)
                }
            }
        } else {
            let place = lostPlace ?? place
            let target = place.flatMap { offset(for: $0) }
            baselineTop = target ?? top
            if target == nil { lostPlace = place }
        }
        alignInitialIfPossible()
        if !skipsPlacement { requestPlacement() }
    }

    /// Scrolls to the bottom of the document and resumes end-following when
    /// ``ScrollBehavior/pinsToEnd`` is enabled.
    public func jumpToEnd() {
        reveal?.pendingRestore = nil
        reveal?.opensAtEnd = true
        resetLiveScrollCredit()
        if configuration.scrollBehavior.pinsToEnd { follow.noteJumpToEnd() }
        unseenJump = nil
        guard let host, let viewport = host.viewport else {
            // In the last point of the last item, the end of a view of any height.
            baselineTop = max(0, layout.totalHeight - 1)
            if !isAwaitingInitialAlignment { unseenJump = .end }
            updateFrameUpdates()
            return
        }
        host.stopDeceleration()
        if isAwaitingInitialAlignment {
            move(to: endTop(viewport))
            scheduleWork()
            alignInitialIfPossible()
        } else {
            // The real heights of the items there decide where the end is, and can bring others into view. In one
            // update, so that no page loads at the end until the view is there.
            updating {
                var height: CGFloat
                repeat {
                    height = layout.totalHeight
                    move(to: endTop(viewport))
                    ensureVisibleItemsReady(in: viewRect(viewport))
                } while layout.totalHeight != height
            }
            requestPlacement()
            viewportDidMove()
        }
        updateFrameUpdates()
    }

    /// Scrolls so that the item with `id` is aligned in the viewport according to `alignment` (as
    /// near as the document's edges allow), shifted by `offset` points. Does nothing if no item has
    /// that `id`.
    ///
    /// It stays there while the items around it get their real heights. Before the first screen is shown, that screen
    /// opens there.
    public func scrollToItem(
        _ id: String, alignment: DisplayScrollAlignment = .top, offset: CGFloat = 0
    ) {
        guard let index = itemIndex.index(for: id) else { return }
        let place = DisplaySavedPlace(
            anchorID: id, offsetIntoItem: offset, groupID: items[index].groupID, offsetIntoGroup: 0)
        reveal?.opensAtEnd = false
        reveal?.pendingAlignment = alignment
        reveal?.pendingRestore = place
        resetLiveScrollCredit()
        unseenJump = nil
        guard let host, let viewport = host.viewport else {
            baselineTop = scrollTop(for: place, alignment: alignment, visibleHeight: anchoredHeight) ?? baselineTop
            if !isAwaitingInitialAlignment {
                unseenJump = .item(id, alignment: alignment, offset: offset)
            }
            updateFrameUpdates()
            return
        }
        host.stopDeceleration()
        arrive(at: place, alignment: alignment, viewport)
        if isAwaitingInitialAlignment {
            scheduleWork()
            alignInitialIfPossible()
        } else {
            if configuration.scrollBehavior.pinsToEnd { follow.note(isEndVisible ? .reachedEnd : .awayFromEnd) }
            requestPlacement()
            viewportDidMove()
        }
        updateFrameUpdates()
    }

    /// Goes to `place` and prepares what is in view there, until that no longer moves it.
    private func arrive(at place: DisplaySavedPlace, alignment: DisplayScrollAlignment?, _ viewport: DisplayViewport) {
        var target: CGFloat {
            scrollTop(for: place, alignment: alignment, visibleHeight: viewport.visibleHeight)
                .map { min($0, endTop(viewport)) } ?? viewportTop
        }
        var state: (CGFloat, CGFloat, CGFloat) { (target, viewportTop, layout.totalHeight) }
        updating {
            var before: (CGFloat, CGFloat, CGFloat)
            repeat {
                move(to: target)
                before = state
                ensureVisibleItemsReady(in: viewRect(viewport))
            } while state != before
        }
    }

    /// The viewport top that shows `place`, or `nil` if its item and group are gone. Without an `alignment`, the
    /// place is one that the reader left.
    private func scrollTop(
        for place: DisplaySavedPlace, alignment: DisplayScrollAlignment?, visibleHeight: CGFloat
    ) -> CGFloat? {
        guard let alignment else { return offset(for: place).map { max(0, $0) } }
        guard let (top, bottom) = itemIndex.extent(of: place, in: layout) else { return nil }
        let base =
            switch alignment {
            case .top: top
            case .center: (top + bottom - visibleHeight) / 2
            case .bottom: bottom - visibleHeight
            }
        return max(0, base + place.offsetIntoItem)
    }

    private enum UnseenJump {
        case end
        case item(String, alignment: DisplayScrollAlignment, offset: CGFloat)
    }

    /// Makes the jump that had no viewport. Returns `false` if there is none, or its item is gone.
    private func makeUnseenJump() -> Bool {
        defer { unseenJump = nil }
        switch unseenJump {
        case nil: return false
        case .end: jumpToEnd()
        case .item(let id, let alignment, let offset):
            guard itemIndex.index(for: id) != nil else { return false }
            scrollToItem(id, alignment: alignment, offset: offset)
        }
        return true
    }

    /// Temporarily pauses end-following while an item expands in place, automatically resuming once
    /// the document end becomes visible again.
    public func noteExpansion() { follow.noteExpansion() }
    /// Current unobscured viewport top offset in document coordinates.
    public var viewportTop: CGFloat {
        if let host, host.viewport != nil { host.viewportTop } else { baselineTop }
    }
    /// Returns the maximum vertical scroll offset (`max(0, totalHeight - visibleHeight)`) for `viewport`.
    func endTop(_ viewport: DisplayViewport) -> CGFloat {
        max(0, layout.totalHeight - viewport.visibleHeight)
    }

    /// How far a live scroll holds `top` past the scrollable range: negative above it, and zero
    /// inside it or when not live scrolling. Under half a pixel is the host aligning to pixels.
    private func liveStretch(at top: CGFloat) -> CGFloat {
        guard let host, host.isLiveScrolling, let viewport = host.viewport else { return 0 }
        let stretch = top - min(max(top, 0), endTop(viewport))
        return abs(stretch) > 0.5 / max(1, host.scale) ? stretch : 0
    }

    private func isNearEnd(top: CGFloat, _ viewport: DisplayViewport) -> Bool {
        layout.totalHeight - (top + viewport.visibleHeight) <= ScrollFollowPolicy.nearEndDistance
    }

    private func move(to top: CGFloat) {
        guard let host else { return }
        adjusting { host.setViewportTop(top) }
        baselineTop = host.viewportTop
        lastViewport = host.viewport
        updateEndVisibility()
    }

    func adjusting(_ body: () -> Void) {
        let was = isAdjusting
        isAdjusting = true
        body()
        isAdjusting = was
    }

    /// `viewportMoved` when that brought an edge near or took it away, and not a change to the items.
    func notifyEdgeProximityIfNeeded(viewportMoved: Bool) {
        guard !isNotifyingEdges else { return }
        isNotifyingEdges = true
        defer { isNotifyingEdges = false }
        if let onNearLeadingEdge,
            leadingEdgeNotice.isDue(at: items.first, count: items.count, isNear: isNearLeadingEdge, viewportMoved)
        {
            onNearLeadingEdge()
            leadingEdgeNotice.wasGiven(at: items.first, isNear: isNearLeadingEdge)
        }
        if let onNearTrailingEdge,
            trailingEdgeNotice.isDue(at: items.last, count: items.count, isNear: isNearTrailingEdge, viewportMoved)
        {
            onNearTrailingEdge()
            trailingEdgeNotice.wasGiven(at: items.last, isNear: isNearTrailingEdge)
        }
    }

    private var isNearLeadingEdge: Bool { isNearEdge { _ in viewportTop } }
    private var isNearTrailingEdge: Bool { isNearEdge { layout.totalHeight - viewportTop - $0.visibleHeight } }

    private func isNearEdge(_ distance: (DisplayViewport) -> CGFloat) -> Bool {
        guard !isAwaitingInitialAlignment, let viewport = lastViewport else { return false }
        return distance(viewport) < max(Self.edgeMinimumDistance, viewport.visibleHeight)
    }

    /// Captures the current scroll anchor for persistence across view teardown or app restarts.
    ///
    /// Returns `nil` if the list is empty, initial alignment has not finished yet, or the
    /// controller is actively following the document end.
    public func savedPlace() -> DisplaySavedPlace? {
        guard !isAwaitingInitialAlignment, !isFollowing, !items.isEmpty else { return nil }
        return readingPlace(
            atViewportTop: viewportTop, includeFallbacks: false,
            isUnseen: { measuredItemSizes[items[$0].id] == nil }
        ).map {
            DisplaySavedPlace(
                anchorID: $0.anchorID, offsetIntoItem: $0.offsetIntoItem, groupID: $0.groupID,
                offsetIntoGroup: $0.offsetIntoGroup)
        }
    }

    /// Schedules `saved` to be restored when initial alignment completes.
    ///
    /// Has no effect after initial alignment has already completed.
    public func restoreSavedPlace(_ saved: DisplaySavedPlace) {
        reveal?.pendingRestore = saved
        reveal?.pendingAlignment = nil
    }

    /// Seeds previously recorded item and group sizes so offscreen items use exact heights before
    /// background backfill runs.
    ///
    /// Applied while the active ``itemWidth`` and ``DisplayAppearance/themeVersion`` match `sizes`: now,
    /// when the first viewport arrives, when the theme changes, and to items added later. An item already
    /// prepared keeps its size until it is prepared again, and a remembered size stops applying once its
    /// item's content changes.
    public func seedMeasuredSizes(_ sizes: DisplayMeasuredSizes) {
        rememberedSizes = sizes
        applyRememberedSizesIfMatching()
    }

    private func forgetSizes(of item: any DisplayItem) {
        measuredItemSizes.removeValue(forKey: item.id)
        rememberedSizes?.itemSizes.removeValue(forKey: item.id)
        rememberedSizes?.groupSizes.removeValue(forKey: item.groupID)
    }

    func applyRememberedSizesIfMatching() {
        guard !items.isEmpty, let remembered = rememberedSizes(matching: itemWidth) else { return }
        let hasPrepared = !preparedCache.isEmpty
        let hasMeasured = !measuredItemSizes.isEmpty
        let hasGroups = !remembered.groupSizes.isEmpty
        var updates: [(index: Int, size: CGSize)] = []
        updates.reserveCapacity(min(items.count, remembered.itemSizes.count + remembered.groupSizes.count))
        for i in items.indices {
            let item = items[i]
            let id = item.id
            if hasPrepared, preparedCache[id] != nil { continue }
            if hasMeasured, measuredItemSizes[id] != nil { continue }
            if let size = remembered.itemSizes[id]
                ?? (hasGroups && item is any ExpandableDisplayItem ? remembered.groupSizes[item.groupID] : nil),
                size.height.isFinite
            {
                updates.append((i, size))
            }
        }
        setSizes(updates)
    }

    private func rememberedSizes(matching width: CGFloat) -> DisplayMeasuredSizes? {
        guard let remembered = rememberedSizes, width > 0, remembered.width == width,
            remembered.themeVersion == appearance.themeVersion
        else { return nil }
        return remembered
    }

    /// Captures state on the main actor and returns a `Sendable` closure that builds a
    /// ``DisplayMeasuredSizes`` snapshot off the main thread.
    ///
    /// Use this when persisting large lists during app backgrounding or tab switching so
    /// aggregating group totals does not stall the main thread.
    public func measuredSizesBuilder(
        excludingItemIDs: Set<String> = [], excludingGroupIDs: Set<String> = []
    ) -> @Sendable () -> DisplayMeasuredSizes? {
        let (width, themeVersion, snapshotItems, measured, remembered) = (
            itemWidth, appearance.themeVersion, items, measuredItemSizes, rememberedSizes
        )
        return {
            guard width > 0 else { return nil }
            let base = remembered.flatMap {
                $0.width == width && $0.themeVersion == themeVersion ? $0 : nil
            }
            var itemSizes = base?.itemSizes ?? [:]
            var groupSizes = base?.groupSizes ?? [:]
            for (id, s) in measured where !excludingItemIDs.contains(id) { itemSizes[id] = s }
            for id in excludingItemIDs { itemSizes.removeValue(forKey: id) }
            for g in excludingGroupIDs { groupSizes.removeValue(forKey: g) }
            guard !itemSizes.isEmpty || !groupSizes.isEmpty else { return nil }
            var totals: [String: (sum: CGFloat, complete: Bool)] = [:]
            for item in snapshotItems
            where !excludingGroupIDs.contains(item.groupID) && !(item is any ExpandableDisplayItem) {
                var e = totals[item.groupID] ?? (0, true)
                if let s = itemSizes[item.id] { e.sum += s.height } else { e.complete = false }
                totals[item.groupID] = e
            }
            for (g, e) in totals where e.complete && e.sum > 0 {
                groupSizes[g] = CGSize(width: width, height: e.sum)
            }
            return DisplayMeasuredSizes(
                width: width, themeVersion: themeVersion, itemSizes: itemSizes,
                groupSizes: groupSizes)
        }
    }

    /// Synchronously builds a ``DisplayMeasuredSizes`` snapshot for the current width and theme
    /// version, or returns `nil` if no measured sizes exist yet.
    public func snapshotMeasuredSizes(
        excludingItemIDs: Set<String> = [], excludingGroupIDs: Set<String> = []
    ) -> DisplayMeasuredSizes? {
        measuredSizesBuilder(
            excludingItemIDs: excludingItemIDs, excludingGroupIDs: excludingGroupIDs)()
    }

    func initialTargetTop(_ viewport: DisplayViewport) -> (top: CGFloat, restored: Bool) {
        if let reveal, let place = reveal.pendingRestore,
            let top = scrollTop(for: place, alignment: reveal.pendingAlignment, visibleHeight: viewport.visibleHeight)
        {
            return (min(top, endTop(viewport)), true)
        }
        return (reveal?.opensAtEnd == true || configuration.scrollBehavior.anchorEdge == .bottom ? endTop(viewport) : 0, false)
    }

    private func updateEndVisibility() {
        guard let host, let viewport = host.viewport, !items.isEmpty, !isAwaitingInitialAlignment
        else {
            if !isEndVisible { isEndVisible = true }
            return
        }
        let visible = isNearEnd(top: host.viewportTop, viewport)
        if isEndVisible != visible { isEndVisible = visible }
        if configuration.scrollBehavior.pinsToEnd { follow.noteEndVisible(visible) }
    }

    func alignInitialIfPossible() {
        // An update ends first: opening placeholders here would move the items that it still has to change.
        guard updateDepth == 0, let reveal, let host, let viewport = host.viewport,
            viewport.visibleHeight > 0, itemWidth > 0, !items.isEmpty
        else { return }
        guard isInitialScreenReady(viewport) else { return startRevealClockIfNeeded() }
        let target = initialTargetTop(viewport)
        reveal.timeoutTask?.cancel()
        self.reveal = nil
        move(to: target.top)
        if target.restored, let place = reveal.pendingRestore {
            // After the timeout, what is in view may not be ready.
            arrive(at: place, alignment: reveal.pendingAlignment, viewport)
            if configuration.scrollBehavior.pinsToEnd, !isEndVisible { follow.note(.awayFromEnd) }
        }
        host.setContentVisible(true)
        requestPlacement()
        displayDidShow()
    }
}

private struct ResizeAnchor {
    let itemID: String
    let offset: CGFloat
    let characterOffset: Int?
    let lineDeltaY: CGFloat
    let fraction: CGFloat

    @MainActor init?(atViewportTop top: CGFloat, height: CGFloat, in controller: DisplayController) {
        guard let index = controller.layout.anchorIndex(atViewportTop: top, height: height) else { return nil }
        itemID = controller.items[index].id
        let frame = controller.layout.frame(forItemAt: index)
        let localY = top - frame.minY
        offset = localY
        if localY < 0 {
            characterOffset = nil
            lineDeltaY = 0
            fraction = 0
            return
        }
        let text = controller.preparedCache[itemID]?.content as? any SelectablePreparedItem
        characterOffset = text?.textOffset(closestTo: CGPoint(x: 0, y: localY))
        let lineY = characterOffset.flatMap { text?.caretRect(for: $0)?.minY }
        lineDeltaY = lineY.map { min(0, localY - $0) } ?? 0
        fraction = frame.height > 0 ? min(1, localY / frame.height) : 0
    }

    @MainActor func viewportTop(in controller: DisplayController) -> CGFloat? {
        guard let index = controller.itemIndex.index(for: itemID) else { return nil }
        let frame = controller.layout.frame(forItemAt: index)
        if offset < 0 { return max(0, frame.minY + offset) }
        let text = controller.preparedCache[itemID]?.content as? any SelectablePreparedItem
        if let lineY = characterOffset.flatMap({ text?.caretRect(for: $0)?.minY }) {
            return frame.minY + min(frame.height, max(0, lineY + lineDeltaY))
        }
        return frame.minY + fraction * frame.height
    }
}
