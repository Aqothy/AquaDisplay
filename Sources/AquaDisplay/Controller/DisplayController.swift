import CoreGraphics
import Foundation
import Observation
import Synchronization

@MainActor
@Observable
public final class DisplayController {
    // Nonisolated to avoid the Swift isolated-deinit back-deployment runtime bug (swiftlang/swift#88036).
    nonisolated deinit {
        let retained = (
            preparedItems, deferredBackfillResults, items, itemVersions, itemSelectionGroups,
            layout, measuredItemHeights, rememberedSizes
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

    @ObservationIgnored public let configuration: DisplayConfiguration
    @ObservationIgnored public private(set) weak var host: (any DisplayViewportHost)?
    @ObservationIgnored public private(set) var items: [any DisplayItem] = []
    @ObservationIgnored public private(set) var itemVersions: [Int] = []
    // Mirrors `items[i].selectionGroupID`: avoids 19x slower existential dispatch during select-in-group.
    @ObservationIgnored var itemSelectionGroups: [String?] = []
    @ObservationIgnored public internal(set) var layout = ListLayout()
    @ObservationIgnored var follow: FollowState
    @ObservationIgnored private var isAdjusting = false
    @ObservationIgnored private var updateDepth = 0
    @ObservationIgnored private var baselineTop: CGFloat = 0
    @ObservationIgnored public private(set) var lastViewport: DisplayViewport?
    @ObservationIgnored public private(set) var isAwaitingInitialAlignment = true
    @ObservationIgnored private var detachedPlace: ReadingPlace?
    @ObservationIgnored private var detachedTop: CGFloat = 0
    @ObservationIgnored public var pendingRestorePlace: DisplaySavedPlace?
    @ObservationIgnored public private(set) var endJump:
        (start: ContinuousClock.Instant, distance: CGFloat)?
    @ObservationIgnored private var externalNeedsFrameUpdates = false
    @ObservationIgnored private var didNotifyLeadingEdge = false
    @ObservationIgnored private var revealTimeoutTask: Task<Void, Never>?

    @ObservationIgnored public var appearance: DisplayAppearance = .fallback
    @ObservationIgnored public var appearanceProvider:
        (@MainActor (_ base: DisplayAppearance) -> DisplayAppearance)?
    @ObservationIgnored public var onEnvironmentChange: (@MainActor () -> Void)?
    @ObservationIgnored public var columnWidth: CGFloat = 0
    @ObservationIgnored var preparedItems: [String: PreparedEntry] = [:]
    @ObservationIgnored var preparedBytes = 0
    @ObservationIgnored var nextTrimBytes = 32 * 1024 * 1024
    static let preparedByteBudget = 32 * 1024 * 1024
    @ObservationIgnored var measuredItemHeights: [String: CGFloat] = [:]
    @ObservationIgnored var rememberedSizes: DisplayMeasuredSizes?
    @ObservationIgnored let layoutInbox = LayoutInbox()
    @ObservationIgnored var urgentGeneration = 0
    @ObservationIgnored var lastScheduledTop: CGFloat = 0
    @ObservationIgnored var isScrollingDown = true
    @ObservationIgnored public var openStarted = ContinuousClock.now
    @ObservationIgnored var backfillResumeTask: Task<Void, Never>?
    @ObservationIgnored var isResizing = false
    @ObservationIgnored var resizeSettleTask: Task<Void, Never>?
    @ObservationIgnored var isBackfillTemporarilyPaused = false
    @ObservationIgnored var needsBackfillRebuild = false
    @ObservationIgnored var deferredBackfillResults: [LayoutQueue.Result] = []
    @ObservationIgnored lazy var queue = LayoutQueue(concurrency: configuration.concurrency) {
        [weak self, inbox = layoutInbox] result, isBackfill in
        let shouldSchedule = inbox.state.withLock { s -> Bool in
            s.items.append((result, isBackfill))
            guard !s.isDrainScheduled else { return false }
            s.isDrainScheduled = true
            return true
        }
        if shouldSchedule { Task { @MainActor [weak self] in self?.drainInbox() } }
    }

    @ObservationIgnored public var scrollableRegionOffsets: [String: CGFloat] = [:]
    @ObservationIgnored public var selection: DisplaySelection?
    @ObservationIgnored public var onFrameTick: (() -> Void)?
    @ObservationIgnored public var onNearLeadingEdge: (() -> Void)?
    @ObservationIgnored public var onReaderScroll: ((ScrollFollowPolicy.ReaderScroll) -> Void)?
    @ObservationIgnored public var onExpanded:
        ((_ source: any ExpandableDisplayItem, _ expanded: [any DisplayItem]) -> Void)?
    @ObservationIgnored public var onDetach: ((_ savedPlace: DisplaySavedPlace?) -> Void)?
    @ObservationIgnored public var onDidShow: (() -> Void)?
    @ObservationIgnored public var onWarm: (() -> Void)?
    @ObservationIgnored public var isInitialAlignmentBlocked: (() -> Bool)?

    public init(
        configuration: DisplayConfiguration = DisplayConfiguration(),
        appearance: DisplayAppearance = .fallback
    ) {
        self.configuration = configuration
        self.appearance = appearance
        follow = FollowState(isFollowing: configuration.scrollBehavior.pinsToEnd)
    }

    public var context: DisplayContext { DisplayContext(appearance: appearance) }
    public var preparedCount: Int { preparedItems.count }
    public var preparedRetainedBytes: Int { preparedBytes }
    public var hasMeasuredSizes: Bool { !measuredItemHeights.isEmpty }

    public func resolveAppearance(_ base: DisplayAppearance) -> DisplayAppearance {
        let baseWithTheme = base.with(theme: appearance.theme, themeVersion: appearance.themeVersion)
        return appearanceProvider?(baseWithTheme) ?? baseWithTheme
    }

    public var isFollowing: Bool { configuration.scrollBehavior.pinsToEnd && follow.isFollowing }
    public var isUpdating: Bool { isAdjusting || updateDepth > 0 }
    private var isFollowingEnd: Bool {
        configuration.scrollBehavior.pinsToEnd && (isAwaitingInitialAlignment || follow.isFollowing)
    }

    public func updating(_ body: () -> Void) {
        updateDepth += 1
        body()
        updateDepth -= 1
        if updateDepth == 0 { host?.setNeedsItemPlacement() }
    }

    public func setNeedsFrameUpdates(_ needed: Bool) {
        externalNeedsFrameUpdates = needed
        updateFrameUpdates()
    }

    func updateFrameUpdates() {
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

    public func attach(_ host: any DisplayViewportHost) {
        self.host = host
        lastViewport = nil
        host.setContentVisible(!isAwaitingInitialAlignment)
        adjusting { host.setDocumentHeight(layout.totalHeight) }
        if let viewport = host.viewport { viewportBecameAvailable(viewport) }
        alignInitialIfPossible()
        queue.setBackfillPaused(shouldPauseBackfill)
        if !isAwaitingInitialAlignment { scheduleBackfill() }
        host.setNeedsItemPlacement()
        updateFrameUpdates()
    }

    public func detach(_ host: any DisplayViewportHost) {
        guard self.host === host else { return }
        if endJump != nil, let viewport = host.viewport {
            endJump = nil
            move(to: endTop(viewport))
        }
        detachedTop = host.viewport != nil ? host.viewportTop : baselineTop
        detachedPlace = layout.readingPlace(atViewportTop: detachedTop)
        onDetach?(isAwaitingInitialAlignment ? nil : savedPlace())
        let stale = deferredBackfillResults
        deferredBackfillResults = []
        releaseOffMain(stale)
        dropFarPreparedItems(from: detachedTop, screen: host.viewport?.visibleHeight ?? 800)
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
                let id = items[anchorIdx].id
                let (minY, height) = layout.span(at: anchorIdx)
                let localY = max(0, baselineTop - minY)
                let charOff = (preparedItems[id]?.content as? any SelectablePreparedItem)?
                    .textOffset(closestTo: CGPoint(x: 0, y: localY))
                resizeAnchor = (id, charOff, height > 0 ? min(1, localY / height) : 0)
            }
            if widthChanged { widthDidChange(viewport.size.width) }
            if endJump != nil {
                stepEndJump()
            } else if isAwaitingInitialAlignment {
                move(to: initialTargetTop(viewport).top)
            } else if isFollowingEnd
                || (configuration.scrollBehavior.pinsToEnd
                    && viewport.bottomInset != last.bottomInset
                    && isNearEnd(top: baselineTop, last))
            {
                move(to: endTop(viewport))
            } else if let anchor = resizeAnchor, let idx = layout.index(for: anchor.itemID) {
                let (newMinY, newH) = layout.span(at: idx)
                let caretY = anchor.charOffset.flatMap {
                    (preparedItems[anchor.itemID]?.content as? any SelectablePreparedItem)?
                        .caretRect(for: $0)?.minY
                }
                move(to: newMinY + (caretY.map { min(newH, max(0, $0)) } ?? anchor.fraction * newH))
            } else {
                move(to: baselineTop)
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
                from: from, to: top, endTop: endTop(viewport),
                isNearBottom: isNearEnd(top: top, viewport))
        {
            if configuration.scrollBehavior.pinsToEnd { follow.note(scroll) }
            endJump = nil
            onReaderScroll?(scroll)
        }
        updateEndVisibility()
        viewportDidMove()
    }

    private func viewportBecameAvailable(_ viewport: DisplayViewport) {
        lastViewport = viewport
        let wasAwaiting = isAwaitingInitialAlignment
        if columnWidth != columnWidth(for: viewport.size.width) {
            widthDidChange(viewport.size.width)
        }
        if !isAwaitingInitialAlignment {
            if !wasAwaiting {
                let top =
                    isFollowingEnd
                    ? endTop(viewport) : detachedPlace.flatMap(layout.offset(for:)) ?? detachedTop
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

    public func setItems(_ newItems: [any DisplayItem], measuredHeights: [String: CGFloat] = [:]) {
        var matchedPrefix = 0
        let versions = newItems.map { item in
            guard let i = layout.index(for: item.id) else { return 0 }
            if i == matchedPrefix { matchedPrefix += 1 }
            if items[i].isContentEqual(to: item) { return itemVersions[i] }
            measuredItemHeights.removeValue(forKey: item.id)
            return itemVersions[i] + 1
        }
        if matchedPrefix < items.count, !preparedItems.isEmpty || !measuredItemHeights.isEmpty {
            let newIDs = Set(newItems.lazy.map(\.id))
            var dropped: [PreparedEntry] = []
            for id in preparedItems.keys where !newIDs.contains(id) {
                if let old = removePreparedItem(for: id) { dropped.append(old) }
            }
            // Evicted items keep a measured height without a prepared entry.
            for id in measuredItemHeights.keys where !newIDs.contains(id) {
                measuredItemHeights.removeValue(forKey: id)
            }
            releaseOffMain(dropped)
        }
        changeGeometry {
            items = newItems
            itemVersions = versions
            itemSelectionGroups = newItems.map(\.selectionGroupID)
            let width = columnWidth > 0 ? columnWidth : 600
            layout.replace(
                ids: newItems.map(\.id), groups: newItems.map(\.groupID), measured: measuredHeights,
                selectableSpans: newItems.map(selectableSpan(for:))
            ) {
                rememberedHeight(for: newItems[$0])
                    ?? newItems[$0].estimatedHeight(width: width, context: context)
            }
        }
        if selection != nil, !hasValidSelection { setSelection(nil) }
        scheduleWork()
    }

    public func setHeights(_ heights: [String: CGFloat]) {
        guard !heights.isEmpty else { return }
        changeGeometry(preservesIDs: true) { layout.setHeights(heights) }
    }

    public func recordMeasuredHeights(_ heights: [String: CGFloat]) {
        guard !heights.isEmpty else { return }
        for (id, height) in heights { measuredItemHeights[id] = height }
        setHeights(heights)
    }

    public func replaceItems(
        _ range: Range<Int>, with replacement: [any DisplayItem],
        heights: [String: CGFloat] = [:], prebuilt: [String: PreparedEntry] = [:],
        shouldSchedule: Bool = true
    ) {
        var old: [String: (item: any DisplayItem, version: Int, height: CGFloat)] = [:]
        for i in range { old[items[i].id] = (items[i], itemVersions[i], layout.height(at: i)) }
        let width = columnWidth > 0 ? columnWidth : 600
        var newVersions: [Int] = []
        newVersions.reserveCapacity(replacement.count)
        var newHeights: [CGFloat] = []
        newHeights.reserveCapacity(replacement.count)

        for item in replacement {
            let id = item.id
            let previous = old[id]
            let sameContent = previous.map { $0.item.isContentEqual(to: item) } ?? false
            if let previous {
                newVersions.append(sameContent ? previous.version : previous.version + 1)
                if !sameContent { measuredItemHeights.removeValue(forKey: id) }
            } else {
                newVersions.append(0)
            }
            let entry = prebuilt[id]
            if let entry { storePreparedItem(entry) }
            let h =
                heights[id] ?? entry?.height ?? (sameContent ? previous?.height : nil)
                ?? rememberedHeight(for: item)
            newHeights.append(h ?? item.estimatedHeight(width: width, context: context))
        }

        var remappedSelection: DisplaySelection?
        if !old.isEmpty {
            let kept = Set(replacement.lazy.map(\.id))
            for id in old.keys where !kept.contains(id) {
                removePreparedItem(for: id)
                measuredItemHeights.removeValue(forKey: id)
            }
            if let current = selection {
                let a = remapRemovedPosition(
                    current.anchor, old: old, kept: kept, replacement: replacement)
                let f = remapRemovedPosition(
                    current.focus, old: old, kept: kept, replacement: replacement)
                if a != current.anchor || f != current.focus {
                    remappedSelection = DisplaySelection(anchor: a, focus: f)
                }
            }
        }
        changeGeometry(replacingRange: range) {
            items.replaceSubrange(range, with: replacement)
            itemVersions.replaceSubrange(range, with: newVersions)
            itemSelectionGroups.replaceSubrange(range, with: replacement.map(\.selectionGroupID))
            layout.replaceItems(
                range, ids: replacement.map(\.id), groups: replacement.map(\.groupID),
                heights: newHeights, selectableSpans: replacement.map(selectableSpan(for:)))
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
        old: [String: (item: any DisplayItem, version: Int, height: CGFloat)],
        kept: Set<String>, replacement: [any DisplayItem]
    ) -> TextPosition {
        guard !kept.contains(position.itemID), let removed = old[position.itemID]?.item else {
            return position
        }
        let matching = replacement.filter { $0.groupID == removed.groupID && isItemSelectable($0) }
        guard let first = matching.first, let last = matching.last else { return position }
        if position.offset <= 0 { return TextPosition(itemID: first.id, offset: 0) }
        let lastLen =
            (last as? any SelectableDisplayItem)?.selectableUTF16Length(context: context) ?? 0
        if let oldLen = (removed as? any SelectableDisplayItem)?.selectableUTF16Length(
            context: context),
            position.offset >= oldLen
        {
            return TextPosition(itemID: last.id, offset: lastLen)
        }
        var remaining = position.offset
        for (idx, item) in matching.enumerated() {
            if idx > 0 { remaining = max(0, remaining - 1) }
            let len =
                (item as? any SelectableDisplayItem)?.selectableUTF16Length(context: context) ?? 0
            if remaining <= len { return TextPosition(itemID: item.id, offset: remaining) }
            remaining -= len
        }
        return TextPosition(itemID: last.id, offset: lastLen)
    }

    public func updateItems(
        _ updates: [(index: Int, item: any DisplayItem)], heights: [String: CGFloat] = [:],
        prebuilt: [String: PreparedEntry] = [:]
    ) {
        var resolvedHeights = heights
        changeGeometry(preservesIDs: true) {
            for (index, item) in updates
            where items.indices.contains(index) && items[index].id == item.id {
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
                    resolvedHeights[item.id] = entry.height
                }
                if changed { layout.setSelectableSpan(selectableSpan(for: item), at: index) }
            }
            layout.setHeights(resolvedHeights)
        }
    }

    func isItemSelectable(_ item: any DisplayItem) -> Bool {
        (item as? any SelectableDisplayItem)?.isSelectable ?? false
    }

    private func selectableSpan(for item: any DisplayItem) -> Int {
        guard let s = item as? any SelectableDisplayItem, s.isSelectable else { return 0 }
        return 1 + (s.selectableUTF16Length(context: context) ?? 0)
    }

    func changeGeometry(
        preservesIDs: Bool = false, replacingRange: Range<Int>? = nil, _ change: () -> Void
    ) {
        let follows = isFollowingEnd
        let top = host?.viewportTop ?? detachedTop
        let place: ReadingPlace? =
            if follows {
                nil
            } else if let replacingRange {
                layout.readingPlace(atViewportTop: top, replacingRange: replacingRange)
            } else {
                layout.readingPlace(atViewportTop: top, includeFallbacks: !preservesIDs)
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

    public func jumpToEnd(animated: Bool) {
        pendingRestorePlace = nil
        if configuration.scrollBehavior.pinsToEnd { follow.noteJumpToEnd() }
        endJump = nil
        guard let host, let viewport = host.viewport else { return }
        if isAwaitingInitialAlignment {
            move(to: endTop(viewport))
            scheduleWork()
            alignInitialIfPossible()
            return
        }
        let distance = endTop(viewport) - host.viewportTop
        guard animated, host.animatesJumps, abs(distance) > ScrollFollowPolicy.minimumMovement
        else {
            move(to: endTop(viewport))
            updateFrameUpdates()
            return
        }
        host.stopDeceleration()
        endJump = (.now, distance)
        updateFrameUpdates()
    }

    func stepEndJump() {
        guard let jump = endJump, let viewport = host?.viewport else {
            endJump = nil
            return
        }
        let c = jump.start.duration(to: .now).components
        let progress = min(1, (Double(c.seconds) + Double(c.attoseconds) / 1e18) / 0.3)
        move(to: endTop(viewport) - jump.distance * pow(1 - progress, 3))
        if progress >= 1 {
            endJump = nil
            updateFrameUpdates()
        }
    }

    public func noteExpansion() { follow.noteExpansion() }
    public func columnWidth(for viewportWidth: CGFloat) -> CGFloat {
        configuration.scrollBehavior.columnWidth(viewportWidth)
    }
    public var viewportTop: CGFloat { host?.viewportTop ?? detachedTop }
    public func endTop(_ viewport: DisplayViewport) -> CGFloat {
        max(0, layout.totalHeight - viewport.visibleHeight)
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

    private func adjusting(_ body: () -> Void) {
        let was = isAdjusting
        isAdjusting = true
        body()
        isAdjusting = was
    }

    func notifyEdgeProximityIfNeeded() {
        guard !isAwaitingInitialAlignment, let viewport = lastViewport else { return }
        if viewportTop < max(240, viewport.visibleHeight) {
            if !didNotifyLeadingEdge {
                didNotifyLeadingEdge = true
                onNearLeadingEdge?()
            }
        } else {
            didNotifyLeadingEdge = false
        }
    }

    public func savedPlace() -> DisplaySavedPlace? {
        guard !isAwaitingInitialAlignment, !isFollowing, !layout.isEmpty else { return nil }
        let top = host.map { $0.viewport != nil ? $0.viewportTop : baselineTop } ?? detachedTop
        return layout.readingPlace(atViewportTop: top).map {
            DisplaySavedPlace(
                anchorID: $0.anchorID, offsetIntoItem: $0.offsetIntoItem, groupID: $0.groupID,
                offsetIntoGroup: $0.offsetIntoGroup)
        }
    }

    public func restoreSavedPlace(_ saved: DisplaySavedPlace) {
        if isAwaitingInitialAlignment { pendingRestorePlace = saved }
    }

    public func seedMeasuredSizes(_ sizes: DisplayMeasuredSizes) {
        rememberedSizes = sizes
        applyRememberedSizesIfMatching()
    }

    func rememberedHeight(for item: any DisplayItem) -> CGFloat? {
        if let h = measuredItemHeights[item.id] { return h }
        guard let r = rememberedSizes, columnWidth > 0, r.width == columnWidth,
            r.themeVersion == appearance.themeVersion
        else { return nil }
        return r.itemHeights[item.id]
            ?? (item is any ExpandableDisplayItem ? r.groupHeights[item.groupID] : nil)
    }

    func applyRememberedSizesIfMatching() {
        guard let r = rememberedSizes, columnWidth > 0, r.width == columnWidth,
            r.themeVersion == appearance.themeVersion, !items.isEmpty
        else { return }
        var updates: [String: CGFloat] = [:]
        for item in items where preparedItems[item.id] == nil && measuredItemHeights[item.id] == nil
        {
            if let h = r.itemHeights[item.id]
                ?? (item is any ExpandableDisplayItem ? r.groupHeights[item.groupID] : nil)
            {
                updates[item.id] = h
            }
        }
        if !updates.isEmpty { setHeights(updates) }
    }

    public func measuredSizesBuilder(
        excludingItemIDs: Set<String> = [], excludingGroupIDs: Set<String> = []
    ) -> @Sendable () -> DisplayMeasuredSizes? {
        let (width, themeVersion, snapshotItems, measured, remembered) = (
            columnWidth, appearance.themeVersion, items, measuredItemHeights, rememberedSizes
        )
        return {
            guard width > 0 else { return nil }
            let base = remembered.flatMap {
                $0.width == width && $0.themeVersion == themeVersion ? $0 : nil
            }
            var itemHeights = base?.itemHeights ?? [:]
            var groupHeights = base?.groupHeights ?? [:]
            for (id, h) in measured where !excludingItemIDs.contains(id) { itemHeights[id] = h }
            for id in excludingItemIDs { itemHeights.removeValue(forKey: id) }
            for g in excludingGroupIDs { groupHeights.removeValue(forKey: g) }
            guard !itemHeights.isEmpty || !groupHeights.isEmpty else { return nil }
            var totals: [String: (sum: CGFloat, complete: Bool)] = [:]
            for item in snapshotItems
            where !excludingGroupIDs.contains(item.groupID) && !(item is any ExpandableDisplayItem) {
                var e = totals[item.groupID] ?? (0, true)
                if let h = itemHeights[item.id] { e.sum += h } else { e.complete = false }
                totals[item.groupID] = e
            }
            for (g, e) in totals where e.complete && e.sum > 0 { groupHeights[g] = e.sum }
            return DisplayMeasuredSizes(
                width: width, themeVersion: themeVersion, itemHeights: itemHeights,
                groupHeights: groupHeights)
        }
    }

    public func snapshotMeasuredSizes(
        excludingItemIDs: Set<String> = [], excludingGroupIDs: Set<String> = []
    ) -> DisplayMeasuredSizes? {
        measuredSizesBuilder(
            excludingItemIDs: excludingItemIDs, excludingGroupIDs: excludingGroupIDs)()
    }

    func initialTargetTop(_ viewport: DisplayViewport) -> (top: CGFloat, restored: Bool) {
        if let saved = pendingRestorePlace, let offset = layout.offset(for: saved) {
            return (min(max(0, offset), endTop(viewport)), true)
        }
        return (configuration.scrollBehavior.anchorEdge == .bottom ? endTop(viewport) : 0, false)
    }

    private func updateEndVisibility() {
        guard let host, let viewport = host.viewport, !layout.isEmpty, !isAwaitingInitialAlignment
        else {
            if !isEndVisible { isEndVisible = true }
            return
        }
        let visible = isNearEnd(top: host.viewportTop, viewport)
        if isEndVisible != visible { isEndVisible = visible }
        if configuration.scrollBehavior.pinsToEnd { follow.noteEndVisible(visible) }
    }

    public func alignInitialIfPossible() {
        guard isAwaitingInitialAlignment, let host, let viewport = host.viewport,
            viewport.visibleHeight > 0,
            !layout.isEmpty, isInitialScreenReady(viewport)
        else { return }
        let target = initialTargetTop(viewport)
        if target.restored, configuration.scrollBehavior.pinsToEnd,
            !isNearEnd(top: target.top, viewport)
        {
            follow.note(.awayFromEnd)
        }
        pendingRestorePlace = nil
        isAwaitingInitialAlignment = false
        revealTimeoutTask?.cancel()
        revealTimeoutTask = nil
        move(to: target.top)
        host.setContentVisible(true)
        host.setNeedsItemPlacement()
        displayDidShow()
    }
}
