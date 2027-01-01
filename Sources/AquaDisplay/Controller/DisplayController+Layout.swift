import AquaText
import CoreGraphics
import Foundation
import Synchronization

/// Lays out one item, on any thread.
struct LayoutRequest: Sendable {
    let item: any DisplayItem
    let key: LayoutKey
    let context: DisplayContext
    let previous: DisplayPreviousPrepared?

    func prepare() -> PreparedEntry {
        PreparedEntry(
            itemID: item.id, key: key, content: item.prepare(for: key.constraint, context: context, previous: previous))
    }
}

/// A placeholder, and then the items that it stands for.
struct Expansion: Sendable {
    let source: any ExpandableDisplayItem
    let version: Int
    var items: [any DisplayItem] = []

    func expanded(_ context: DisplayContext) -> Expansion {
        Expansion(source: source, version: version, items: source.expand(context: context))
    }
}

/// Lays out the items in view before they are shown, and those near it in the background.
extension DisplayController {
    /// Returns the expected ``LayoutKey`` for the item at `index` under the current width and theme version.
    public func currentKey(forItemAt index: Int) -> LayoutKey {
        LayoutKey(
            contentVersion: itemVersions[index],
            constraint: layout.constraint(forViewportWidth: viewportWidth),
            themeVersion: appearance.themeVersion)
    }

    /// Caches an entry the app prepared itself, for example in a streaming worker, and sizes its item.
    ///
    /// Take the key from ``currentKey(forItemAt:)`` when preparing starts, and prepare for its
    /// ``LayoutKey/constraint``. If the item, the width, or the theme changes before the entry is
    /// stored, the entry is dropped, and a controller that lays out items prepares the item again.
    public func storePreparedItem(_ entry: PreparedEntry) { take([entry]) }

    /// Takes what was laid out of items that are still the same, in the same width and theme. With `showsOld`, others too,
    /// until those are laid out as they are now: a huge message that streams in would else stand still.
    private func take(_ entries: [PreparedEntry], showsOld: Bool = false) {
        var (updates, unseen): ([(index: Int, size: CGSize)], Set<Int>) = ([], [])
        for entry in entries {
            guard let index = itemIndex.index(for: entry.itemID), !(items[index] is any ExpandableDisplayItem) else { continue }
            let isCurrent = entry.key == currentKey(forItemAt: index)
            let isUsableOld =
                showsOld && !isPrepared(at: index) && entry.key.themeVersion == appearance.themeVersion
                && (preparedCache[entry.itemID].map { entry.key.contentVersion >= $0.key.contentVersion } ?? true)
            guard isCurrent || isUsableOld else { continue }
            if isUnseen(preparedCache.insert(entry), before: entry) { unseen.insert(index) }
            if isCurrent { measuredItemSizes[entry.itemID] = entry.size }
            updates.append((index, entry.size))
        }
        setSizes(updates, unseen: unseen)
        if preparedCache.isFull { dropFarPreparedItems() }
    }

    private var queryWidth: CGFloat {
        max(1, viewportWidth > 0 ? viewportWidth : ((host?.viewport ?? lastViewport)?.size.width ?? 1))
    }

    static let keptScreensAbove: CGFloat = 3
    static let keptScreensBelow: CGFloat = 4

    /// Around the view: what is laid out before the reader gets there, and kept when memory is short.
    private var nearView: CGRect {
        let screen = max(1, (host?.viewport ?? lastViewport)?.visibleHeight ?? Self.fallbackScreenHeight)
        let top = max(0, viewportTop - Self.keptScreensAbove * screen)
        return CGRect(x: 0, y: top, width: queryWidth, height: viewportTop + Self.keptScreensBelow * screen - top)
    }

    /// Keeps the layouts of what is near the view and of the selection's ends.
    func dropFarPreparedItems() {
        let ends = [selection?.anchor.itemID, selection?.focus.itemID].compactMap { $0 }
        preparedCache.keep(ends + layout.indices(overlapping: nearView).map { items[$0].id })
    }

    func layoutRequest(forItemAt index: Int) -> LayoutRequest {
        let (item, key) = (items[index], currentKey(forItemAt: index))
        let old = preparedCache[item.id].flatMap { $0.key.themeVersion == key.themeVersion ? $0 : nil }
        return LayoutRequest(
            item: item, key: key, context: context,
            previous: old.map { $0.key.contentVersion == key.contentVersion ? .resized($0.content) : .updated($0.content) })
    }

    /// Returns the cached ``PreparedEntry`` for `id`, or `nil` if not currently cached.
    public func preparedEntry(forItemID id: String) -> PreparedEntry? {
        preparedCache[id]
    }

    func preparedEntry(forItemAt index: Int) -> PreparedEntry? {
        preparedCache[items[index].id]
    }

    private func isPrepared(at index: Int) -> Bool { preparedEntry(forItemAt: index)?.key == currentKey(forItemAt: index) }

    /// The placeholders among `indices`.
    private func placeholders(at indices: [Int]) -> [Expansion] {
        indices.compactMap { index in
            (items[index] as? any ExpandableDisplayItem).map { Expansion(source: $0, version: itemVersions[index]) }
        }
    }

    /// Lays out what is in view before it is shown, so that the reader sees no empty item. See ``longestWait``.
    func ensureVisibleItemsReady(in visible: CGRect) {
        guard configuration.laysOutItems, itemWidth > 0, !isAwaitingInitialAlignment else { return }
        defer { shownFor = (layout.constraint(forViewportWidth: viewportWidth), appearance.themeVersion) }
        let indices = layout.indices(overlapping: visible)
        guard !indices.allSatisfy(isPrepared) else { return }
        let placeholders = placeholders(at: indices).filter { !lateLayouts.contains($0.source.id) }
        guard !placeholders.isEmpty else { return prepareNow(indices) }
        let context = context
        prepare(placeholders, id: \.source.id) {
            $0.expanded(context)
        } take: { controller, expanded, _ in
            controller.replace(expanded)
        }
        let top = host.map { $0.viewportTop - ($0.viewport?.topInset ?? 0) } ?? visible.minY
        prepareNow(layout.indices(overlapping: CGRect(origin: CGPoint(x: visible.minX, y: top), size: visible.size)))
    }

    /// Until when this frame waits, whatever for. See ``longestWait``.
    func waitEnd() -> DispatchTime {
        guard !waitsForAll else { return .distantFuture }
        if frameBegan + frameDuration <= .now() { frameBegan = .now() }
        return frameBegan + longestWait * frameDuration
    }

    private var frameDuration: Double { host?.frameDuration ?? 0 }

    /// Lays out the items in view, at a new width or theme.
    private func prepareItemsInView() {
        guard configuration.laysOutItems, !isAwaitingInitialAlignment, let viewport = host?.viewport ?? lastViewport else { return }
        prepareNow(layout.indices(overlapping: viewRect(viewport)))
    }

    func viewRect(_ viewport: DisplayViewport) -> CGRect {
        CGRect(
            x: 0, y: viewportTop - viewport.topInset, width: viewport.size.width,
            height: viewport.visibleHeight + viewport.topInset)
    }

    /// See ``longestWait``.
    private func prepareNow(_ indices: [Int]) {
        let requests = indices.filter(needsLayout).map(layoutRequest)
        prepare(requests, id: \.item.id) {
            $0.prepare()
        } take: { controller, entries, isLate in
            if isLate, !controller.isLiveScrolling {
                controller.keepingLine { controller.take(entries, showsOld: true) }
            } else {
                controller.take(entries, showsOld: isLate)
            }
        }
    }

    /// Does `work` for all of `inputs`, and takes what is ready in time for this frame. What is late is taken in once it is
    /// ready. If the view moved on before that was begun, it isn't done unless it still shows.
    private func prepare<Input: Sendable, Output: Sendable>(
        _ inputs: [Input], id: @escaping @Sendable (Input) -> String,
        _ work: @escaping @Sendable (Input) -> Output,
        take: @escaping @MainActor (_ controller: DisplayController, [Output], _ isLate: Bool) -> Void
    ) {
        guard !inputs.isEmpty else { return }
        let move = moves.load(ordering: .relaxed)
        let outputs = concurrentMap(inputs, until: waitEnd()) { [weak self] in
            self?.moves.load(ordering: .relaxed) == move
        } _: {
            work($0)
        } late: { [weak self] input, output in
            Task { @MainActor in
                guard let self, self.lateLayouts.remove(id(input)) != nil else { return }
                // A frame has waited for it already, and the next one may begin right now.
                self.frameBegan = .now() - self.longestWait * self.frameDuration
                self.updating {
                    if let output { take(self, [output], true) }
                    if output != nil || self.isInView(id(input)) { self.requestPlacement() }
                    self.requestWork()
                }
            }
        }
        for (input, output) in zip(inputs, outputs) where output == nil { lateLayouts.insert(id(input)) }
        take(self, outputs.compactMap { $0 }, false)
    }

    private func isInView(_ id: String) -> Bool {
        guard let index = itemIndex.index(for: id), let host else { return false }
        return layout.frame(forItemAt: index).intersects(host.shownRect)
    }

    /// Whether the item at `index` still has to be laid out as it is now. A late one already is being laid out.
    private func needsLayout(at index: Int) -> Bool {
        !isPrepared(at: index) && !(items[index] is any ExpandableDisplayItem) && !lateLayouts.contains(items[index].id)
    }

    /// Whether `entry` replaces a size that the reader never saw: a guess, by the item or the app, or from
    /// before the width or theme that the items in view were last prepared for.
    private func isUnseen(_ old: PreparedEntry?, before entry: PreparedEntry) -> Bool {
        guard let old else { return measuredItemSizes[entry.itemID] != entry.size }
        return entry.key.constraint == shownFor?.constraint && entry.key.themeVersion == shownFor?.themeVersion
            && (old.key.constraint != entry.key.constraint || old.key.themeVersion != entry.key.themeVersion)
    }

    /// Lays out what is near the view in the background, the nearest first and a few at a time, until all of it is.
    func prepareAhead() {
        guard layoutAhead == nil, configuration.laysOutItems, itemWidth > 0, !isAwaitingInitialAlignment, !drawsOnlyVisible,
            let viewport = host?.viewport
        else { return }
        let view = viewRect(viewport)
        let waiting = layout.indices(overlapping: nearView)
            .filter { !isPrepared(at: $0) && !lateLayouts.contains(items[$0].id) }
            .map { (index: $0, distance: layout.frame(forItemAt: $0).verticalDistance(to: view)) }
        let nearest = waiting.sorted { $0.distance < $1.distance }.prefix(DisplayConfiguration.defaultConcurrency).map(\.index)
        guard !nearest.isEmpty else { return }
        let (placeholders, requests, context) = (placeholders(at: nearest), nearest.filter(needsLayout).map(layoutRequest), context)
        layoutAhead = Task { [weak self] in
            let (entries, expanded) = await Task.detached(priority: .userInitiated) {
                (
                    concurrentMap(requests) { $0.prepare() },
                    concurrentMap(placeholders) { $0.expanded(context) }
                )
            }.value
            guard let self, !Task.isCancelled else { return }
            layoutAhead = nil
            updating {
                self.take(entries)
                self.replace(expanded)
                self.requestWork()
            }
        }
    }

    /// Whether only what is in view is laid out and drawn. The next width, or the next jump of a dragged scroller, would
    /// leave behind anything else, so that waits until the view rests.
    var drawsOnlyVisible: Bool { rest != nil }

    private func waitForRest() {
        rest?.cancel()
        rest = Task { [weak self] in
            try? await Task.sleep(for: Self.restDelay)
            guard let self, !Task.isCancelled else { return }
            rest = nil
            requestWork()
            requestPlacement()
        }
    }

    /// Longer than between two events of a drag, and too short to notice.
    private static let restDelay: Duration = .milliseconds(50)

    /// Updates ``appearance`` and triggers re-layout if ``DisplayAppearance/themeVersion`` changed,
    /// or re-rasterization only if colors changed while `themeVersion` stayed equal.
    public func setAppearance(_ newAppearance: DisplayAppearance) {
        guard appearance.themeVersion != newAppearance.themeVersion else {
            let visualChanged = appearance !== newAppearance
            appearance = newAppearance
            if visualChanged { requestPlacement() }
            return
        }
        updating {
            keepingLine {
                editSelection {
                    appearance = newAppearance
                    selectableSpans.forget(after: 0)
                }
                measuredItemSizes = [:]
                applyRememberedSizesIfMatching()
                prepareItemsInView()
            }
            requestWork()
            requestPlacement()
        }
    }

    /// Updates the caller-defined theme payload and `themeVersion` on ``appearance``.
    ///
    /// Bump `version` whenever `theme` changes item geometry (such as font sizes or spacing).
    public func setTheme(_ theme: (any Sendable)?, version: Int) {
        setAppearance(appearance.replacingTheme(theme, version: version))
    }

    func environmentDidChange() {
        if let onEnvironmentChange {
            onEnvironmentChange()
            return
        }
        setAppearance(appearance.with(themeVersion: appearance.themeVersion + 1))
    }

    func viewportDidMove(jumped: Bool = false) {
        loadPagesIfNeeded(viewportMoved: true)
        if jumped, configuration.laysOutItems, !isAwaitingInitialAlignment { waitForRest() }
        requestWork()
    }

    func setViewportWidth(_ newViewportWidth: CGFloat) {
        guard max(0, newViewportWidth) != viewportWidth else { return }
        setColumn(maxWidth: layout.maxWidth, padding: layout.horizontalPadding, viewportWidth: newViewportWidth)
    }

    func setColumn(maxWidth: CGFloat?, padding: CGFloat, viewportWidth: CGFloat) {
        let oldWidth = itemWidth
        (layout.maxWidth, layout.horizontalPadding) = (maxWidth, padding)
        layout.setViewportWidth(viewportWidth)
        defer { adjusting { host?.setDocumentHeight(layout.totalHeight) } }
        if itemWidth == 0 {
            measuredItemSizes = [:]
        } else if oldWidth == 0, isAwaitingInitialAlignment {
            applyRememberedSizesIfMatching()
        } else if itemWidth == oldWidth {
            requestPlacement()
        } else {
            measuredItemSizes = [:]
            // What was prepared at this width before is current again, so nothing will measure it.
            let constraint = layout.constraint(forViewportWidth: viewportWidth)
            for entry in preparedCache.entries.values where entry.key.constraint == constraint {
                guard let i = itemIndex.index(for: entry.itemID), entry.key == currentKey(forItemAt: i) else { continue }
                measuredItemSizes[entry.itemID] = entry.size
            }
            if configuration.laysOutItems, !isAwaitingInitialAlignment { waitForRest() }
            prepareItemsInView()
        }
    }

    var isLiveScrolling: Bool { host?.isLiveScrolling ?? false }

    func scrollableRegionDidScroll(itemID: String, scrollX: CGFloat) {
        // A removed item's region stays mounted, and can still be decelerating, until the next placement.
        if itemIndex.index(for: itemID) != nil { scrollableRegionOffsets[itemID] = scrollX }
    }

    /// Where a placeholder still shows what it was expanded from. Versions are never used again, so an equal one is that
    /// content.
    private func index(of expansion: Expansion) -> Int? {
        itemIndex.index(for: expansion.source.id).flatMap { itemVersions[$0] == expansion.version ? $0 : nil }
    }

    /// Puts the items that placeholders stand for in their place.
    func replace(_ expansions: [Expansion]) {
        // The app can change the list each time it is told.
        for expansion in expansions where index(of: expansion) != nil { onExpanded?(expansion.source, expansion.items) }
        updating {
            for expansion in expansions {
                guard let index = index(of: expansion) else { continue }
                splice(index..<index + 1, with: expansion.items, sizes: [:], prepared: [:])
            }
        }
    }
}
