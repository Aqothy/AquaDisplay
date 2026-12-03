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
            layout, measuredItemSizes, rememberedSizes
        )
        preparedItems = [:]
        deferredBackfillResults = []
        items = []
        itemVersions = []
        itemSelectionGroups = []
        layout = ListLayout()
        measuredItemSizes = [:]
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
    @ObservationIgnored public internal(set) var layout: any DisplayLayout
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
    @ObservationIgnored public internal(set) var viewportWidth: CGFloat = 0
    @ObservationIgnored var preparedItems: [String: PreparedEntry] = [:]
    @ObservationIgnored var preparedBytes = 0
    @ObservationIgnored var nextTrimBytes = 32 * 1024 * 1024
    static let preparedByteBudget = 32 * 1024 * 1024
    @ObservationIgnored var measuredItemSizes: [String: CGSize] = [:]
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
        self.layout = configuration.layout
        self.appearance = appearance
        follow = FollowState(isFollowing: configuration.scrollBehavior.pinsToEnd)
    }

    public var context: DisplayContext { DisplayContext(appearance: appearance) }
    public var contentSize: CGSize { layout.contentSize }
    public var itemWidth: CGFloat { layout.constraint(forViewportWidth: viewportWidth).width }
    public var preparedCount: Int { preparedItems.count }
    public var preparedRetainedBytes: Int { preparedBytes }
    public var hasMeasuredSizes: Bool { !measuredItemSizes.isEmpty }

    public func itemConstraint(forViewportWidth width: CGFloat) -> DisplaySizeConstraint {
        layout.constraint(forViewportWidth: width)
    }

    public func itemFrame(forItemAt index: Int) -> CGRect {
        layout.frame(forItemAt: index)
    }

    public func setViewportWidth(_ width: CGFloat) {
        widthDidChange(width)
    }

    public func setLayout(_ newLayout: any DisplayLayout) {
        var next = newLayout
        next.setViewportWidth(viewportWidth)
        let currentWidth = viewportWidth > 0 ? viewportWidth : 600
        let constraint = next.constraint(forViewportWidth: currentWidth)
        let newConstraint = next.constraint(forViewportWidth: viewportWidth)
        var reusedSizes: [String: CGSize] = [:]
        if viewportWidth > 0 {
            for (index, item) in items.enumerated() {
                let expectedKey = LayoutKey(
                    contentVersion: itemVersions[index], constraint: newConstraint,
                    themeVersion: appearance.themeVersion)
                if let entry = preparedItems[item.id], entry.key == expectedKey {
                    reusedSizes[item.id] = entry.size
                }
            }
        }
        measuredItemSizes = reusedSizes
        changeGeometry {
            next.replace(
                ids: items.map(\.id), groups: items.map(\.groupID), measured: reusedSizes,
                selectableSpans: items.map(selectableSpan(for:))
            ) { index in
                items[index].estimatedSize(for: constraint, context: context)
            }
            layout = next
        }
        applyRememberedSizesIfMatching()
        if configuration.laysOutItems {
            scheduleWork()
            scheduleBackfill()
        }
    }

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
                let anchorPlace = layout.readingPlace(
                    atViewportTop: baselineTop, includeFallbacks: false, replacingRange: nil),
                let anchorIdx = layout.index(for: anchorPlace.anchorID)
            {
                let id = items[anchorIdx].id
                let frame = layout.frame(forItemAt: anchorIdx)
                let localY = max(0, baselineTop - frame.minY)
                let charOff = (preparedItems[id]?.content as? any SelectablePreparedItem)?
                    .textOffset(closestTo: CGPoint(x: 0, y: localY))
                resizeAnchor = (id, charOff, frame.height > 0 ? min(1, localY / frame.height) : 0)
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
                let frame = layout.frame(forItemAt: idx)
                let caretY = anchor.charOffset.flatMap {
                    (preparedItems[anchor.itemID]?.content as? any SelectablePreparedItem)?
                        .caretRect(for: $0)?.minY
                }
                move(
                    to: frame.minY
                        + (caretY.map { min(frame.height, max(0, $0)) }
                            ?? anchor.fraction * frame.height))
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
        if viewportWidth != viewport.size.width {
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

    public func setItems(_ newItems: [any DisplayItem], measuredSizes: [String: CGSize] = [:]) {
        var matchedPrefix = 0
        let versions = newItems.map { item in
            guard let i = layout.index(for: item.id) else { return 0 }
            if i == matchedPrefix { matchedPrefix += 1 }
            if items[i].isContentEqual(to: item) { return itemVersions[i] }
            measuredItemSizes.removeValue(forKey: item.id)
            return itemVersions[i] + 1
        }
        if matchedPrefix < items.count, !preparedItems.isEmpty || !measuredItemSizes.isEmpty {
            let newIDs = Set(newItems.lazy.map(\.id))
            var dropped: [PreparedEntry] = []
            for id in preparedItems.keys where !newIDs.contains(id) {
                if let old = removePreparedItem(for: id) { dropped.append(old) }
            }
            // Evicted items keep a measured size without a prepared entry.
            for id in measuredItemSizes.keys where !newIDs.contains(id) {
                measuredItemSizes.removeValue(forKey: id)
            }
            releaseOffMain(dropped)
        }
        changeGeometry {
            items = newItems
            itemVersions = versions
            itemSelectionGroups = newItems.map(\.selectionGroupID)
            let width = viewportWidth > 0 ? viewportWidth : 600
            let constraint = layout.constraint(forViewportWidth: width)
            let currentItemWidth = itemWidth
            layout.replace(
                ids: newItems.map(\.id), groups: newItems.map(\.groupID), measured: measuredSizes,
                selectableSpans: newItems.map(selectableSpan(for:))
            ) { index in
                if let remembered = rememberedSize(
                    for: newItems[index], itemWidth: currentItemWidth)
                {
                    return remembered
                }
                return newItems[index].estimatedSize(for: constraint, context: context)
            }
        }
        if selection != nil, !hasValidSelection { setSelection(nil) }
        scheduleWork()
    }

    public func setSizes(_ sizes: [String: CGSize]) {
        guard !sizes.isEmpty else { return }
        changeGeometry(preservesIDs: true) { layout.setSizes(sizes) }
    }

    public func recordMeasuredSizes(_ sizes: [String: CGSize]) {
        guard !sizes.isEmpty else { return }
        for (id, size) in sizes { measuredItemSizes[id] = size }
        setSizes(sizes)
    }

    public func replaceItems(
        _ range: Range<Int>, with replacement: [any DisplayItem],
        sizes: [String: CGSize] = [:], prebuilt: [String: PreparedEntry] = [:],
        shouldSchedule: Bool = true
    ) {
        var old: [String: (item: any DisplayItem, version: Int, size: CGSize)] = [:]
        for i in range { old[items[i].id] = (items[i], itemVersions[i], layout.size(at: i)) }
        let width = viewportWidth > 0 ? viewportWidth : 600
        let defaultConstraint = layout.constraint(forViewportWidth: width)
        var newVersions: [Int] = []
        newVersions.reserveCapacity(replacement.count)
        var newSizes: [CGSize] = []
        newSizes.reserveCapacity(replacement.count)

        for item in replacement {
            let id = item.id
            let previous = old[id]
            let sameContent = previous.map { $0.item.isContentEqual(to: item) } ?? false
            if let previous {
                newVersions.append(sameContent ? previous.version : previous.version + 1)
                if !sameContent { measuredItemSizes.removeValue(forKey: id) }
            } else {
                newVersions.append(0)
            }
            let entry = prebuilt[id]
            if let entry { storePreparedItem(entry) }
            let resolved =
                sizes[id] ?? entry?.size ?? (sameContent ? previous?.size : nil)
                ?? rememberedSize(for: item)
            newSizes.append(
                resolved ?? item.estimatedSize(for: defaultConstraint, context: context))
        }

        var remappedSelection: DisplaySelection?
        if !old.isEmpty {
            let kept = Set(replacement.lazy.map(\.id))
            for id in old.keys where !kept.contains(id) {
                removePreparedItem(for: id)
                measuredItemSizes.removeValue(forKey: id)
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
                sizes: newSizes, selectableSpans: replacement.map(selectableSpan(for:)))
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
        old: [String: (item: any DisplayItem, version: Int, size: CGSize)],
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
        _ updates: [(index: Int, item: any DisplayItem)], sizes: [String: CGSize] = [:],
        prebuilt: [String: PreparedEntry] = [:]
    ) {
        var resolvedSizes = sizes
        changeGeometry(preservesIDs: true) {
            for (index, item) in updates
            where items.indices.contains(index) && items[index].id == item.id {
                let changed = !items[index].isContentEqual(to: item)
                if changed {
                    itemVersions[index] &+= 1
                    if resolvedSizes[item.id] == nil && prebuilt[item.id] == nil {
                        measuredItemSizes.removeValue(forKey: item.id)
                    }
                }
                items[index] = item
                itemSelectionGroups[index] = item.selectionGroupID
                if let entry = prebuilt[item.id] {
                    storePreparedItem(entry)
                    resolvedSizes[item.id] = entry.size
                }
                if changed { layout.setSelectableSpan(selectableSpan(for: item), at: index) }
            }
            layout.setSizes(resolvedSizes)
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
                layout.readingPlace(
                    atViewportTop: top, includeFallbacks: true, replacingRange: replacingRange)
            } else {
                layout.readingPlace(
                    atViewportTop: top, includeFallbacks: !preservesIDs, replacingRange: nil)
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

    func adjusting(_ body: () -> Void) {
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

    func rememberedSize(for item: any DisplayItem, itemWidth: CGFloat? = nil) -> CGSize? {
        if let s = measuredItemSizes[item.id] { return s }
        let width = itemWidth ?? self.itemWidth
        guard let r = rememberedSizes, width > 0, r.width == width,
            r.themeVersion == appearance.themeVersion
        else { return nil }
        return r.itemSizes[item.id]
            ?? (item is any ExpandableDisplayItem ? r.groupSizes[item.groupID] : nil)
    }

    func applyRememberedSizesIfMatching() {
        let width = itemWidth
        guard let r = rememberedSizes, width > 0, r.width == width,
            r.themeVersion == appearance.themeVersion, !items.isEmpty
        else { return }
        var updates: [String: CGSize] = [:]
        for item in items where preparedItems[item.id] == nil && measuredItemSizes[item.id] == nil {
            if let s = r.itemSizes[item.id]
                ?? (item is any ExpandableDisplayItem ? r.groupSizes[item.groupID] : nil)
            {
                updates[item.id] = s
            }
        }
        if !updates.isEmpty { setSizes(updates) }
    }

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
