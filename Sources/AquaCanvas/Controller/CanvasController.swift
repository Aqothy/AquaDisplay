import CoreGraphics
import Foundation
import Observation
import Synchronization

@MainActor
@Observable
public final class CanvasController {
    // Nonisolated to avoid the Swift isolated-deinit back-deployment runtime bug (swiftlang/swift#88036).
    nonisolated deinit {
        // Free large layout and item graphs off the main thread so switching views never stalls UI.
        let retained = (
            preparedItems, deferredBackfillResults,
            items, itemVersions, itemSelectionGroups, layout, measuredItemHeights, rememberedSizes
        )
        preparedItems = [:]
        deferredBackfillResults = []
        items = []
        itemVersions = []
        itemSelectionGroups = []
        layout = ListLayout()
        measuredItemHeights = [:]
        rememberedSizes = nil
        Task.detached(priority: .utility) { withExtendedLifetime(retained) {} }
    }

    final class LayoutInbox: Sendable {
        struct State {
            var items: [(result: LayoutQueue.Result, isBackfill: Bool)] = []
            var isDrainScheduled = false
        }

        let state = Mutex<State>(State())
    }

    public private(set) var isEndVisible = true

    @ObservationIgnored public let configuration: CanvasConfiguration
    @ObservationIgnored public private(set) weak var host: (any CanvasViewportHost)?
    @ObservationIgnored public private(set) var items: [any CanvasItem] = []
    @ObservationIgnored public private(set) var itemVersions: [Int] = []
    // Mirrors `items[i].selectionGroupID`: select-in-group over a long chat reads it per item, and the
    // existential call per item is 19× slower (0.45 vs 0.024 ms for 10k items; 31–37 ms hangs on an iPhone 14).
    @ObservationIgnored var itemSelectionGroups: [String?] = []
    @ObservationIgnored public internal(set) var layout = ListLayout()
    @ObservationIgnored var follow: FollowState
    @ObservationIgnored private var isAdjusting = false
    @ObservationIgnored private var updateDepth = 0
    @ObservationIgnored private var baselineTop: CGFloat = 0
    @ObservationIgnored public private(set) var lastViewport: CanvasViewport?
    @ObservationIgnored public private(set) var isAwaitingInitialAlignment = true
    @ObservationIgnored private var detachedPlace: ReadingPlace?
    @ObservationIgnored private var detachedTop: CGFloat = 0
    @ObservationIgnored public var pendingRestorePlace: CanvasSavedPlace?
    @ObservationIgnored public private(set) var endJump: (start: ContinuousClock.Instant, distance: CGFloat)?
    @ObservationIgnored private var externalNeedsFrameUpdates = false
    @ObservationIgnored private var didNotifyLeadingEdge = false
    @ObservationIgnored private var revealTimeoutTask: Task<Void, Never>?

    @ObservationIgnored public var style: TextStyle
    @ObservationIgnored public var palette: TextPalette?
    @ObservationIgnored public var columnWidth: CGFloat = 0
    @ObservationIgnored public var preparedItems: [String: PreparedEntry] = [:]
    @ObservationIgnored public var measuredItemHeights: [String: CGFloat] = [:]
    @ObservationIgnored public var rememberedSizes: CanvasMeasuredSizes?
    @ObservationIgnored let layoutInbox = LayoutInbox()
    @ObservationIgnored var urgentGeneration = 0
    @ObservationIgnored var lastScheduledTop: CGFloat = 0
    @ObservationIgnored public var isScrollingDown = true
    @ObservationIgnored public var openStarted = ContinuousClock.now
    @ObservationIgnored var backfillResumeTask: Task<Void, Never>?
    // Set while the column width keeps changing (live resize): every off-screen band drawn in that time is
    // redrawn at the next width, so placement draws only what is visible until the width settles.
    @ObservationIgnored var isResizing = false
    @ObservationIgnored var resizeSettleTask: Task<Void, Never>?
    @ObservationIgnored var isBackfillTemporarilyPaused = false
    @ObservationIgnored var needsBackfillRebuild = false
    @ObservationIgnored var deferredBackfillResults: [LayoutQueue.Result] = []
    @ObservationIgnored lazy var queue = LayoutQueue(concurrency: configuration.concurrency) {
        [weak self, inbox = layoutInbox] result, isBackfill in
        let shouldSchedule = inbox.state.withLock { state -> Bool in
            state.items.append((result, isBackfill))
            guard !state.isDrainScheduled else { return false }
            state.isDrainScheduled = true
            return true
        }
        if shouldSchedule {
            Task { @MainActor [weak self] in self?.drainInbox() }
        }
    }

    @ObservationIgnored public var scrollableRegionOffsets: [String: CGFloat] = [:]
    @ObservationIgnored public var selection: CanvasSelection?

    @ObservationIgnored public var onFrameTick: (() -> Void)?
    @ObservationIgnored public var onNearLeadingEdge: (() -> Void)?
    @ObservationIgnored public var onReaderScroll: ((ScrollFollowPolicy.ReaderScroll) -> Void)?
    @ObservationIgnored public var onExpanded: ((_ source: any ExpandableCanvasItem, _ expanded: [any CanvasItem]) -> Void)?
    @ObservationIgnored public var onDetach: ((_ savedPlace: CanvasSavedPlace?) -> Void)?
    @ObservationIgnored public var onDidShow: (() -> Void)?
    @ObservationIgnored public var onWarm: (() -> Void)?
    @ObservationIgnored public var isInitialAlignmentBlocked: (() -> Bool)?

    public init(configuration: CanvasConfiguration = CanvasConfiguration()) {
        self.configuration = configuration
        self.follow = FollowState(isFollowing: configuration.scrollBehavior.pinsToEnd)
        self.style = TextStyle.current()
    }

    public var isFollowing: Bool { configuration.scrollBehavior.pinsToEnd && follow.isFollowing }
    public var isUpdating: Bool { isAdjusting || updateDepth > 0 }

    public func updating(_ body: () -> Void) {
        updateDepth += 1
        body()
        updateDepth -= 1
        if updateDepth == 0 { host?.setNeedsItemPlacement() }
    }

    private var isFollowingEnd: Bool {
        guard configuration.scrollBehavior.pinsToEnd else { return false }
        return isAwaitingInitialAlignment || follow.isFollowing
    }

    public func setNeedsFrameUpdates(_ needed: Bool) {
        externalNeedsFrameUpdates = needed
        updateFrameUpdates()
    }

    public func updateFrameUpdates() {
        host?.setNeedsFrameUpdates(endJump != nil || externalNeedsFrameUpdates)
    }

    public func frameDidTick() {
        if endJump != nil { stepEndJump() }
        onFrameTick?()
    }

    public func beginRevealTimeout(duration: Duration = .seconds(1.05)) {
        openStarted = .now
        revealTimeoutTask?.cancel()
        revealTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.alignInitialIfPossible()
        }
    }

    // MARK: Host

    public func attach(_ host: any CanvasViewportHost) {
        self.host = host
        lastViewport = nil
        host.setContentVisible(!isAwaitingInitialAlignment)
        adjusting { host.setDocumentHeight(layout.totalHeight) }
        if let viewport = host.viewport {
            viewportBecameAvailable(viewport)
        }
        alignInitialIfPossible()
        queue.setBackfillPaused(shouldPauseBackfill)
        if !isAwaitingInitialAlignment { scheduleBackfill() }
        host.setNeedsItemPlacement()
        updateFrameUpdates()
    }

    public func detach(_ host: any CanvasViewportHost) {
        guard self.host === host else { return }
        if endJump != nil, let viewport = host.viewport {
            endJump = nil
            move(to: endTop(viewport))
        }
        detachedTop = host.viewport != nil ? host.viewportTop : baselineTop
        detachedPlace = layout.readingPlace(atViewportTop: detachedTop)
        let saved = isAwaitingInitialAlignment ? nil : savedPlace()
        onDetach?(saved)
        let stale = deferredBackfillResults
        deferredBackfillResults = []
        if !stale.isEmpty {
            Task.detached(priority: .utility) { withExtendedLifetime(stale) {} }
        }
        backfillResumeTask?.cancel()
        backfillResumeTask = nil
        resizeSettleTask?.cancel()
        resizeSettleTask = nil
        isResizing = false
        revealTimeoutTask?.cancel()
        revealTimeoutTask = nil
        isBackfillTemporarilyPaused = false
        queue.setBackfillPaused(false)
        Task { await queue.cancelAll() }
        host.setNeedsFrameUpdates(false)
        self.host = nil
    }

    public func viewportDidChange() {
        guard let host, !isAdjusting, let viewport = host.viewport else { return }
        let top = host.viewportTop
        guard let last = lastViewport else {
            viewportBecameAvailable(viewport)
            alignInitialIfPossible()
            return
        }
        if viewport != last {
            lastViewport = viewport
            let widthChanged = viewport.size.width != last.size.width
            var resizeAnchor: (itemID: String, charOffset: Int?, fraction: CGFloat)?
            if widthChanged, !isFollowingEnd, !isAwaitingInitialAlignment,
                let anchorIdx = layout.index(at: baselineTop)
            {
                let itemID = items[anchorIdx].id
                let (itemMinY, itemHeight) = layout.span(at: anchorIdx)
                let localY = max(0, baselineTop - itemMinY)
                let charOffset = (preparedItems[itemID]?.content as? any SelectablePreparedItem)?
                    .textOffset(closestTo: CGPoint(x: 0, y: localY))
                let fraction = itemHeight > 0 ? min(1, localY / itemHeight) : 0
                resizeAnchor = (itemID: itemID, charOffset: charOffset, fraction: fraction)
            }
            if widthChanged { widthDidChange(viewport.size.width) }
            if endJump != nil {
                stepEndJump()
            } else if isAwaitingInitialAlignment {
                move(to: initialTargetTop(viewport).top)
            } else {
                // Keep end pinned across keyboard inset changes when already inside the near-bottom zone.
                let pinsToEnd =
                    isFollowingEnd
                    || (configuration.scrollBehavior.pinsToEnd && viewport.bottomInset != last.bottomInset
                        && isNearEnd(top: baselineTop, last))
                if pinsToEnd {
                    move(to: endTop(viewport))
                } else if let anchor = resizeAnchor, let idx = layout.index(for: anchor.itemID) {
                    let (newMinY, newHeight) = layout.span(at: idx)
                    let localY: CGFloat
                    if let charOff = anchor.charOffset,
                        let caret = (preparedItems[anchor.itemID]?.content as? any SelectablePreparedItem)?
                            .caretRect(for: charOff)
                    {
                        localY = min(newHeight, max(0, caret.minY))
                    } else {
                        localY = anchor.fraction * newHeight
                    }
                    move(to: newMinY + localY)
                } else {
                    move(to: baselineTop)
                }
            }
            alignInitialIfPossible()
            viewportDidMove()
            return
        }
        let from = baselineTop
        guard abs(top - from) > ScrollFollowPolicy.minimumMovement else { return }
        baselineTop = top
        if abs(top - from) > 4 { isScrollingDown = top > from }
        if !isAwaitingInitialAlignment, !layout.isEmpty,
            let scroll = ScrollFollowPolicy.readerScroll(
                from: from, to: top, endTop: endTop(viewport), isNearBottom: isNearEnd(top: top, viewport))
        {
            if configuration.scrollBehavior.pinsToEnd {
                follow.note(scroll)
            }
            endJump = nil
            onReaderScroll?(scroll)
        }
        updateEndVisibility()
        viewportDidMove()
    }

    private func viewportBecameAvailable(_ viewport: CanvasViewport) {
        lastViewport = viewport
        let wasAwaitingInitial = isAwaitingInitialAlignment
        if columnWidth != columnWidth(for: viewport.size.width) { widthDidChange(viewport.size.width) }
        if !isAwaitingInitialAlignment {
            // If widthDidChange seeded remembered sizes and completed initial alignment, keep that target.
            if !wasAwaitingInitial {
                let top = isFollowingEnd ? endTop(viewport) : detachedPlace.flatMap(layout.offset(for:)) ?? detachedTop
                detachedPlace = nil
                move(to: top)
            }
        } else {
            detachedPlace = nil
            if !layout.isEmpty {
                move(to: initialTargetTop(viewport).top)
            } else {
                baselineTop = host?.viewportTop ?? 0
                updateEndVisibility()
            }
        }
        viewportDidMove()
    }

    // MARK: Items and heights

    public func setItems(_ newItems: [any CanvasItem], measuredHeights: [String: CGFloat] = [:]) {
        let versions = nextVersions(for: newItems)
        let newIDs = Set(newItems.lazy.map(\.id))
        for oldID in preparedItems.keys where !newIDs.contains(oldID) {
            removePreparedItem(for: oldID)
            measuredItemHeights.removeValue(forKey: oldID)
        }
        changeGeometry {
            items = newItems
            itemVersions = versions
            itemSelectionGroups = newItems.map(\.selectionGroupID)
            let width = columnWidth > 0 ? columnWidth : 600
            let spans = newItems.map { selectableSpan(for: $0) }
            layout.replace(
                ids: newItems.map(\.id), groups: newItems.map(\.groupID), measured: measuredHeights,
                selectableSpans: spans
            ) { index in
                rememberedHeight(for: newItems[index])
                    ?? newItems[index].estimatedHeight(width: width, style: style)
            }
        }
        if selection != nil, !hasValidSelection {
            setSelection(nil)
        }
        scheduleWork()
    }

    public func setHeights(_ heights: [String: CGFloat]) {
        guard !heights.isEmpty else { return }
        changeGeometry(preservesIDs: true) { layout.setHeights(heights) }
    }

    public func replaceItems(
        _ range: Range<Int>,
        with replacement: [any CanvasItem],
        heights: [String: CGFloat] = [:],
        prebuilt: [String: PreparedEntry] = [:],
        shouldSchedule: Bool = true
    ) {
        var old: [String: (item: any CanvasItem, version: Int, height: CGFloat)] = [:]
        for index in range {
            old[items[index].id] = (items[index], itemVersions[index], layout.height(at: index))
        }
        let width = columnWidth > 0 ? columnWidth : 600
        var newVersions: [Int] = []
        newVersions.reserveCapacity(replacement.count)
        var newHeights: [CGFloat] = []
        newHeights.reserveCapacity(replacement.count)

        for item in replacement {
            let id = item.id
            let previous = old[id]
            let sameContent = previous.map { $0.item.isContentEqual(to: item) } ?? false
            let version: Int
            if let previous {
                version = sameContent ? previous.version : previous.version + 1
                if !sameContent { measuredItemHeights.removeValue(forKey: id) }
            } else {
                version = 0
            }
            newVersions.append(version)

            let entry = prebuilt[id]
            if let entry {
                storePreparedItem(entry)
                measuredItemHeights[id] = entry.height
            }
            let reusedHeight: CGFloat? =
                if let explicit = heights[id] {
                    explicit
                } else if let entry {
                    entry.height
                } else if let previous {
                    sameContent ? previous.height : nil
                } else {
                    rememberedHeight(for: item)
                }
            newHeights.append(reusedHeight ?? item.estimatedHeight(width: width, style: style))
        }

        var remappedSelection: CanvasSelection?
        if !old.isEmpty {
            let kept = Set(replacement.lazy.map(\.id))
            for id in old.keys where !kept.contains(id) {
                removePreparedItem(for: id)
                measuredItemHeights.removeValue(forKey: id)
            }
            if let current = selection {
                let newAnchor = remapRemovedPosition(current.anchor, old: old, kept: kept, replacement: replacement)
                let newFocus = remapRemovedPosition(current.focus, old: old, kept: kept, replacement: replacement)
                if newAnchor != current.anchor || newFocus != current.focus {
                    remappedSelection = CanvasSelection(anchor: newAnchor, focus: newFocus)
                }
            }
        }
        changeGeometry(replacingRange: range) {
            items.replaceSubrange(range, with: replacement)
            itemVersions.replaceSubrange(range, with: newVersions)
            itemSelectionGroups.replaceSubrange(range, with: replacement.map(\.selectionGroupID))
            layout.replaceItems(
                range, ids: replacement.map(\.id), groups: replacement.map(\.groupID), heights: newHeights,
                selectableSpans: replacement.map { selectableSpan(for: $0) })
        }
        if let remappedSelection {
            selection = remappedSelection
            host?.setNeedsSelectionDisplay()
        } else if selection != nil, !hasValidSelection {
            setSelection(nil)
        }
        if shouldSchedule { scheduleWork() }
    }

    private func remapRemovedPosition(
        _ position: TextPosition,
        old: [String: (item: any CanvasItem, version: Int, height: CGFloat)],
        kept: Set<String>,
        replacement: [any CanvasItem]
    ) -> TextPosition {
        guard !kept.contains(position.itemID), let removed = old[position.itemID]?.item else { return position }
        let matching = replacement.filter { $0.groupID == removed.groupID && isItemSelectable($0) }
        guard let first = matching.first, let last = matching.last else { return position }
        if position.offset <= 0 {
            return TextPosition(itemID: first.id, offset: 0)
        }
        if let oldLength = (removed as? any SelectableCanvasItem)?.selectableUTF16Length(style: style),
            position.offset >= oldLength
        {
            let lastLength = (last as? any SelectableCanvasItem)?.selectableUTF16Length(style: style) ?? 0
            return TextPosition(itemID: last.id, offset: lastLength)
        }
        var remaining = position.offset
        for (idx, item) in matching.enumerated() {
            if idx > 0 { remaining = max(0, remaining - 1) }
            let len = (item as? any SelectableCanvasItem)?.selectableUTF16Length(style: style) ?? 0
            if remaining <= len {
                return TextPosition(itemID: item.id, offset: remaining)
            }
            remaining -= len
        }
        let lastLength = (last as? any SelectableCanvasItem)?.selectableUTF16Length(style: style) ?? 0
        return TextPosition(itemID: last.id, offset: lastLength)
    }

    public func updateItems(
        _ updates: [(index: Int, item: any CanvasItem)],
        heights: [String: CGFloat] = [:],
        prebuilt: [String: PreparedEntry] = [:]
    ) {
        var resolvedHeights = heights
        changeGeometry(preservesIDs: true) {
            for (index, item) in updates where items.indices.contains(index) && items[index].id == item.id {
                let changed = !items[index].isContentEqual(to: item)
                if changed {
                    itemVersions[index] &+= 1
                    if resolvedHeights[item.id] == nil && prebuilt[item.id] == nil {
                        measuredItemHeights.removeValue(forKey: item.id)
                    }
                }
                items[index] = item
                itemSelectionGroups[index] = item.selectionGroupID
                if let entry = prebuilt[item.id] {
                    storePreparedItem(entry)
                    measuredItemHeights[item.id] = entry.height
                    resolvedHeights[item.id] = entry.height
                }
                if changed { layout.setSelectableSpan(selectableSpan(for: item), at: index) }
            }
            layout.setHeights(resolvedHeights)
        }
    }

    func isItemSelectable(_ item: any CanvasItem) -> Bool {
        (item as? any SelectableCanvasItem)?.isSelectable ?? false
    }

    private func selectableSpan(for item: any CanvasItem) -> Int {
        guard let selectable = item as? any SelectableCanvasItem, selectable.isSelectable else { return 0 }
        let len = selectable.selectableUTF16Length(style: style) ?? 0
        return 1 + len
    }

    private func nextVersions(for newItems: [any CanvasItem]) -> [Int] {
        newItems.map { item in
            guard let index = layout.index(for: item.id), items.indices.contains(index), items[index].id == item.id
            else { return 0 }
            return items[index].isContentEqual(to: item) ? itemVersions[index] : itemVersions[index] + 1
        }
    }

    public func changeGeometry(
        preservesIDs: Bool = false, replacingRange: Range<Int>? = nil, _ change: () -> Void
    ) {
        let follows = isFollowingEnd
        let top = host?.viewportTop ?? detachedTop
        let place: ReadingPlace?
        if follows {
            place = nil
        } else if let replacingRange {
            place = layout.readingPlace(atViewportTop: top, replacingRange: replacingRange)
        } else {
            place = layout.readingPlace(atViewportTop: top, includeFallbacks: !preservesIDs)
        }
        change()
        guard let host else { return }
        adjusting { host.setDocumentHeight(layout.totalHeight) }
        if let viewport = host.viewport {
            if endJump != nil {
                stepEndJump()
            } else if isAwaitingInitialAlignment {
                move(to: initialTargetTop(viewport).top)
            } else if follows {
                move(to: endTop(viewport))
            } else {
                move(to: place.flatMap(layout.offset(for:)) ?? top)
            }
        }
        alignInitialIfPossible()
        host.setNeedsItemPlacement()
    }

    // MARK: Following & navigation

    public func jumpToEnd(animated: Bool) {
        pendingRestorePlace = nil
        if configuration.scrollBehavior.pinsToEnd {
            follow.noteJumpToEnd()
        }
        endJump = nil
        guard let host, let viewport = host.viewport else { return }
        if isAwaitingInitialAlignment {
            move(to: endTop(viewport))
            scheduleWork()
            alignInitialIfPossible()
            return
        }
        let distance = endTop(viewport) - host.viewportTop
        guard animated, host.animatesJumps, abs(distance) > ScrollFollowPolicy.minimumMovement else {
            move(to: endTop(viewport))
            updateFrameUpdates()
            return
        }
        host.stopDeceleration()
        endJump = (.now, distance)
        updateFrameUpdates()
    }

    public func stepEndJump() {
        guard let jump = endJump, let viewport = host?.viewport else {
            endJump = nil
            return
        }
        let elapsed = jump.start.duration(to: .now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        let progress = min(1, seconds / 0.3)
        let remaining = pow(1 - progress, 3)
        move(to: endTop(viewport) - jump.distance * remaining)
        if progress >= 1 {
            endJump = nil
            updateFrameUpdates()
        }
    }

    public func noteExpansion() {
        follow.noteExpansion()
    }

    // MARK: Viewport math

    public func columnWidth(for viewportWidth: CGFloat) -> CGFloat {
        configuration.scrollBehavior.columnWidth(viewportWidth)
    }

    public var viewportTop: CGFloat { host?.viewportTop ?? detachedTop }

    public func endTop(_ viewport: CanvasViewport) -> CGFloat {
        max(0, layout.totalHeight - viewport.visibleHeight)
    }

    private func isNearEnd(top: CGFloat, _ viewport: CanvasViewport) -> Bool {
        layout.totalHeight - (top + viewport.visibleHeight) <= ScrollFollowPolicy.nearEndDistance
    }

    private func move(to top: CGFloat) {
        guard let host else { return }
        adjusting { host.setViewportTop(top) }
        baselineTop = host.viewportTop
        lastViewport = host.viewport
        updateEndVisibility()
    }

    // Suppresses platform scroll callbacks triggered inside our own document/offset setters.
    private func adjusting(_ body: () -> Void) {
        let wasAdjusting = isAdjusting
        isAdjusting = true
        body()
        isAdjusting = wasAdjusting
    }

    func notifyEdgeProximityIfNeeded() {
        guard !isAwaitingInitialAlignment, let viewport = lastViewport else { return }
        let threshold = max(240, viewport.visibleHeight)
        if viewportTop < threshold {
            if !didNotifyLeadingEdge {
                didNotifyLeadingEdge = true
                onNearLeadingEdge?()
            }
        } else {
            didNotifyLeadingEdge = false
        }
    }

    // MARK: Saved place & measured sizes

    public func savedPlace() -> CanvasSavedPlace? {
        guard !isAwaitingInitialAlignment, !isFollowing, !layout.isEmpty else { return nil }
        let top = host.map { $0.viewport != nil ? $0.viewportTop : baselineTop } ?? detachedTop
        guard let place = layout.readingPlace(atViewportTop: top) else { return nil }
        return CanvasSavedPlace(
            anchorID: place.anchorID, offsetIntoItem: place.offsetIntoItem, groupID: place.groupID,
            offsetIntoGroup: place.offsetIntoGroup)
    }

    public func restoreSavedPlace(_ saved: CanvasSavedPlace) {
        guard isAwaitingInitialAlignment else { return }
        pendingRestorePlace = saved
    }

    public func seedMeasuredSizes(_ sizes: CanvasMeasuredSizes) {
        rememberedSizes = sizes
        applyRememberedSizesIfMatching()
    }

    func rememberedHeight(for item: any CanvasItem) -> CGFloat? {
        if let height = measuredItemHeights[item.id] { return height }
        guard let remembered = rememberedSizes, columnWidth > 0,
            remembered.width == columnWidth, remembered.styleVersion == style.version
        else { return nil }
        if let height = remembered.itemHeights[item.id] { return height }
        if item is any ExpandableCanvasItem { return remembered.groupHeights[item.groupID] }
        return nil
    }

    public func applyRememberedSizesIfMatching() {
        guard let remembered = rememberedSizes, columnWidth > 0,
            remembered.width == columnWidth, remembered.styleVersion == style.version, !items.isEmpty
        else { return }
        var updates: [String: CGFloat] = [:]
        for item in items where preparedItems[item.id] == nil && measuredItemHeights[item.id] == nil {
            if let height = remembered.itemHeights[item.id] {
                updates[item.id] = height
            } else if item is any ExpandableCanvasItem, let height = remembered.groupHeights[item.groupID] {
                updates[item.id] = height
            }
        }
        if !updates.isEmpty { setHeights(updates) }
    }

    public func measuredSizesBuilder(
        excludingItemIDs: Set<String> = [],
        excludingGroupIDs: Set<String> = []
    ) -> @Sendable () -> CanvasMeasuredSizes? {
        let width = columnWidth
        let styleVersion = style.version
        let snapshotItems = items
        let measured = measuredItemHeights
        let remembered = rememberedSizes
        return {
            guard width > 0 else { return nil }
            var itemHeights: [String: CGFloat] = [:]
            var groupHeights: [String: CGFloat] = [:]
            if let remembered, remembered.width == width, remembered.styleVersion == styleVersion {
                itemHeights = remembered.itemHeights
                groupHeights = remembered.groupHeights
            }
            for (id, height) in measured where !excludingItemIDs.contains(id) {
                itemHeights[id] = height
            }
            for id in excludingItemIDs { itemHeights.removeValue(forKey: id) }
            for groupID in excludingGroupIDs { groupHeights.removeValue(forKey: groupID) }
            guard !itemHeights.isEmpty || !groupHeights.isEmpty else { return nil }

            var totals: [String: (sum: CGFloat, complete: Bool)] = [:]
            for item in snapshotItems where !excludingGroupIDs.contains(item.groupID) {
                if item is any ExpandableCanvasItem { continue }
                var entry = totals[item.groupID] ?? (0, true)
                if let height = itemHeights[item.id] {
                    entry.sum += height
                } else {
                    entry.complete = false
                }
                totals[item.groupID] = entry
            }
            for (groupID, entry) in totals where entry.complete && entry.sum > 0 {
                groupHeights[groupID] = entry.sum
            }
            return CanvasMeasuredSizes(
                width: width, styleVersion: styleVersion, itemHeights: itemHeights, groupHeights: groupHeights)
        }
    }

    public func snapshotMeasuredSizes(
        excludingItemIDs: Set<String> = [],
        excludingGroupIDs: Set<String> = []
    ) -> CanvasMeasuredSizes? {
        measuredSizesBuilder(excludingItemIDs: excludingItemIDs, excludingGroupIDs: excludingGroupIDs)()
    }

    public func initialTargetTop(_ viewport: CanvasViewport) -> (top: CGFloat, restored: Bool) {
        if let saved = pendingRestorePlace, let offset = layout.offset(for: saved) {
            return (min(max(0, offset), endTop(viewport)), true)
        }
        switch configuration.scrollBehavior.anchorEdge {
        case .bottom:
            return (endTop(viewport), false)
        case .top:
            return (0, false)
        }
    }

    private func updateEndVisibility() {
        guard let host, let viewport = host.viewport, !layout.isEmpty, !isAwaitingInitialAlignment else {
            if !isEndVisible { isEndVisible = true }
            return
        }
        let visible = isNearEnd(top: host.viewportTop, viewport)
        if isEndVisible != visible { isEndVisible = visible }
        if configuration.scrollBehavior.pinsToEnd {
            follow.noteEndVisible(visible)
        }
    }

    public func alignInitialIfPossible() {
        guard isAwaitingInitialAlignment, let host, let viewport = host.viewport, viewport.visibleHeight > 0,
            !layout.isEmpty, isInitialScreenReady(viewport)
        else { return }
        let target = initialTargetTop(viewport)
        if target.restored, configuration.scrollBehavior.pinsToEnd, !isNearEnd(top: target.top, viewport) {
            follow.note(.awayFromEnd)
        }
        pendingRestorePlace = nil
        isAwaitingInitialAlignment = false
        revealTimeoutTask?.cancel()
        revealTimeoutTask = nil
        move(to: target.top)
        host.setContentVisible(true)
        host.setNeedsItemPlacement()
        canvasDidShow()
    }
}
