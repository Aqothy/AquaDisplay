import AquaText
import CoreGraphics
import Foundation

/// Finds text in all items and goes from match to match.
extension DisplayController {
    struct FindState {
        var query = ""
        var isCaseSensitive = false
        /// Has each item of the list while there is a query.
        var matches = FindMatches()
        /// The one that the reader is at, if there are any.
        var activeIndex = 0
        /// Whether the reader went to the active one, so that a longer query stays there.
        var hasStepped = false
        /// Where the reader was before a search moved the view, until they move it. As the query is typed, each search starts
        /// there.
        var origin: Place?
        /// The IDs of items that changed since `task` began.
        var changed: Set<String> = []
        var task: Task<Void, Never>?
    }

    /// The matches in one item.
    struct FindHighlights: Equatable {
        let ranges: [Range<Int>]
        /// Its index in `ranges`.
        let active: Int?
    }

    /// What the find bar covers at the top right of the view.
    private static let findBarArea = CGSize(width: 364, height: 48)

    var findMatches: FindMatches { find.matches }
    var activeFindMatch: DisplayFindMatch? { find.matches.isEmpty ? nil : find.matches[find.activeIndex] }

    func findHighlights(inItemAt index: Int) -> FindHighlights? {
        guard !find.matches.isEmpty, let part = find.matches.items[index].parts.first, part.id == items[index].id else { return nil }
        let active = find.activeIndex - find.matches.start(ofItemAt: index)
        return FindHighlights(ranges: part.ranges, active: part.ranges.indices.contains(active) ? active : nil)
    }

    /// The text of an item that isn't a ``TextItem``, which has attachments with words, as search finds it.
    nonisolated static func searchableText(of item: any DisplayItem, context: DisplayContext) -> String? {
        if let item = item as? any SelectableDisplayItem, item.isSelectable, let text = item.selectableText(context: context) { return text }
        let descriptor = (item as? any AccessibleDisplayItem)?.accessibilityDescriptor(context: context)
        return descriptor?.role == .image ? nil : descriptor?.label
    }

    /// Goes to the first match from where the reader is, or from `start` on.
    @discardableResult
    func search(for query: String, isCaseSensitive: Bool = false, from start: DisplayFindMatch? = nil) -> Task<Void, Never> {
        guard !query.isEmpty else {
            goToOrigin()
            clearFind()
            return Task {}
        }
        (find.query, find.isCaseSensitive) = (query, isCaseSensitive)
        if start != nil { (find.hasStepped, find.origin) = (true, nil) }
        // The old matches show until there are new ones.
        if find.matches.items.isEmpty { find.matches.update(from: 0) { $0 = items.map { FindItem(id: $0.id) } } }
        return searchItems(at: Array(items.indices), isRefresh: false, from: start)
    }

    func clearFind() {
        find.task?.cancel()
        find = FindState()
        requestPlacement()
        onFindResultsDidChange?()
    }

    /// The selection if it can be searched for, as a match is in one line.
    var selectedMatch: (text: String, match: DisplayFindMatch)? {
        guard let (start, end) = orderedSelectionEnds, start.itemID == end.itemID, start.offset < end.offset else { return nil }
        let text = selectedText()
        guard !text.contains(where: \.isNewline) else { return nil }
        return (text, DisplayFindMatch(itemID: start.itemID, listItemID: start.itemID, range: start.offset..<end.offset))
    }

    func stepFindMatch(forward: Bool) {
        let count = find.matches.count
        guard count > 0 else { return }
        find.activeIndex = (find.activeIndex + (forward ? 1 : count - 1)) % count
        find.hasStepped = true
        showFindMatches(goesToActive: true)
        find.origin = nil
    }

    /// Searches `replacement`, which is now in the place of `range`. What was found in items with the same ID, or in a
    /// placeholder that expanded, shows until then.
    func searchReplaced(_ range: Range<Int>, with replacement: [any DisplayItem]) {
        guard !find.query.isEmpty else { return }
        let old = Dictionary(find.matches.items[range].flatMap(\.parts).map { ($0.id, $0) }) { first, _ in first }
        updateMatches(from: range.lowerBound, isRefresh: true) { found in
            found.replaceSubrange(range, with: replacement.map { FindItem(id: $0.id, parts: old[$0.id].map { [$0] } ?? []) })
        }
        find.changed.formUnion(replacement.map(\.id))
        if find.task == nil { searchChanged() }
    }

    private func searchChanged() { searchItems(at: find.changed.compactMap(itemIndex.index), isRefresh: true) }

    /// A refresh leaves the reader where they are.
    @discardableResult
    private func searchItems(at indices: [Int], isRefresh: Bool, from start: DisplayFindMatch? = nil) -> Task<Void, Never> {
        find.task?.cancel()
        find.changed = []
        let (searched, versions) = (indices.map { (items[$0], find.matches.items[$0]) }, indices.map { itemVersions[$0] })
        let search = TextSearch(query: find.query, isCaseSensitive: find.isCaseSensitive, context: context)
        let task = Task { [weak self] in
            let found = await search.search(searched)
            guard let self, !Task.isCancelled else { return }
            find.task = nil
            let changes = zip(versions, found).flatMap { version, item -> [(index: Int, item: FindItem)] in
                if let index = itemIndex.index(for: item.id), itemVersions[index] == version { return [(index, item)] }
                // It changed or expanded in the meantime. This shows until that is searched too.
                return item.parts.compactMap { part in itemIndex.index(for: part.id).map { ($0, FindItem(id: part.id, parts: [part])) } }
            }
            updateMatches(from: changes.map(\.index).min() ?? items.count, isRefresh: isRefresh, start: start) { items in
                for (index, item) in changes { items[index] = item }
            }
            showFindMatches(goesToActive: !isRefresh)
            if !find.changed.isEmpty { searchChanged() }
        }
        find.task = task
        return task
    }

    private func updateMatches(
        from index: Int, isRefresh: Bool, start: DisplayFindMatch? = nil, _ change: (inout [FindItem]) -> Void
    ) {
        let active = start ?? activeFindMatch
        find.matches.update(from: index, change)
        if !isRefresh, !find.matches.isEmpty { goToOrigin() }
        find.activeIndex = max(0, min(firstPosition(from: active, isRefresh: isRefresh), find.matches.count - 1))
    }

    private func showFindMatches(goesToActive: Bool) {
        updating {
            if goesToActive, let match = activeFindMatch {
                let (top, origin) = (viewportTop, find.origin ?? (isFollowingEnd ? .end : savedPlace().map { .item($0, nil) }))
                goTo(match)
                if viewportTop != top { find.origin = origin }
            }
            requestPlacement()
        }
        onFindResultsDidChange?()
    }

    private func goToOrigin() {
        switch find.origin {
        case .end: jumpToEnd()
        case let origin?: go(to: origin)
        case nil: break
        }
    }

    private func index(of match: DisplayFindMatch) -> Int? {
        itemIndex.index(for: match.itemID) ?? itemIndex.index(for: match.listItemID)
    }

    /// That of the first match from the `active` one on if the reader went to that and still sees it, or else from the top of
    /// the view on.
    private func firstPosition(from active: DisplayFindMatch?, isRefresh: Bool) -> Int {
        let view = CGRect(x: 0, y: viewportTop, width: viewportWidth, height: anchoredHeight)
        if let active, let index = index(of: active),
            isRefresh || find.hasStepped && rect(of: active).map({ $0.maxY > view.minY && $0.minY < view.maxY }) == true
        {
            return find.matches.position(from: active, inItemAt: index)
        }
        guard let first = layout.indices(overlapping: view).first else { return 0 }
        return (find.matches.start(ofItemAt: first)..<find.matches.start(ofItemAt: first + 1)).partitionPoint {
            (rect(of: find.matches[$0])?.minY ?? view.minY) >= view.minY
        }
    }

    /// Where `match` is in the document, or `nil` if its item isn't laid out.
    func rect(of match: DisplayFindMatch) -> CGRect? {
        guard let index = index(of: match), isPrepared(at: index), let content = preparedEntry(forItemAt: index)?.content else { return nil }
        let origin = layout.frame(forItemAt: index).origin
        let rects = content.findRects([match.range])
        return rects.isEmpty ? nil : rects.reduce(CGRect.null) { $0.union($1) }.offsetBy(dx: origin.x, dy: origin.y)
    }

    /// Leaves the view where it is if `match` is in it.
    private func goTo(_ match: DisplayFindMatch) {
        // A placeholder expands the first time, and then the item with the match is laid out.
        for _ in 0..<2 {
            guard let index = index(of: match), !isPrepared(at: index) else { break }
            scrollToItem(items[index].id, alignment: .center)
        }
        guard let rect = rect(of: match), let index = itemIndex.index(for: match.itemID) else { return }
        let (top, height, frame) = (viewportTop, anchoredHeight, layout.frame(forItemAt: index))
        let isCovered = rect.minY < top + Self.findBarArea.height && rect.maxX > viewportWidth - Self.findBarArea.width
        if rect.minY < top || rect.maxY > top + height || isCovered {
            scrollToItem(match.itemID, offset: rect.midY - frame.minY - height / 2)
        }
        guard let region = preparedCache[match.itemID]?.scrollableRegion else { return }
        let (left, width) = (frame.minX + region.frame.minX, region.frame.width)
        let shown = scrollableRegionOffsets[match.itemID] ?? 0
        if rect.minX - left < shown || rect.maxX - left > shown + width {
            scrollableRegionOffsets[match.itemID] = max(0, min(rect.midX - left - width / 2, region.contentWidth - width))
        }
    }
}

extension DisplayPreparedItem {
    /// Where the text in `ranges`, which are in order, is in `visible`. An item that only VoiceOver has text for is one match
    /// as a whole.
    func findRects(_ ranges: ArraySlice<Range<Int>>, in visible: CGRect = .infinite) -> [CGRect] {
        guard !ranges.isEmpty else { return [] }
        var segments = (self as? any SelectablePreparedItem)?.textSegments ?? []
        if let item = self as? TextItem.Prepared { segments = [TextSegment(layout: item.layout, origin: item.origin, start: 0)] }
        guard !segments.isEmpty else { return [backgroundShape?.frame ?? CGRect(origin: .zero, size: size)] }
        return segments.filter { $0.box.intersects(visible) }.flatMap { segment -> [CGRect] in
            let (layout, origin) = (segment.layout, segment.origin)
            let lines = layout.lineIndices(overlapping: visible.minY - origin.y, visible.maxY - origin.y)
            guard let first = layout.lines[lines].first, let last = layout.lines[lines].last else { return [] }
            let shown = (segment.start + first.range.lowerBound)..<(segment.start + last.range.upperBound)
            let inLines = ranges[ranges.indices.partitionPoint { ranges[$0].upperBound > shown.lowerBound }...]
                .prefix { $0.lowerBound < shown.upperBound }
                .map { ($0.clamped(to: shown).lowerBound - segment.start)..<($0.clamped(to: shown).upperBound - segment.start) }
            return layout.highlightRects(for: inLines).map { $0.offsetBy(dx: origin.x, dy: origin.y) }
        }
    }
}
