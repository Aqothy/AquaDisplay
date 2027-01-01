import CoreGraphics
import Foundation

/// The item at the top of the view before a change, to put it back there right after.
struct ReadingPlace {
    /// Its offset is negative when the item starts below the top, as across a gap between items.
    let item: DisplaySavedPlace
    let itemHeight: CGFloat
    let viewportTop: CGFloat
    /// The items above and below it, the nearest first, in case the change removes it.
    var above: [Neighbor] = []
    var below: [Neighbor] = []
    typealias Neighbor = (id: String, group: String)
}

extension DisplayController {
    /// Where the reader is when `top` is at the top of the view: in the first item that shows at all, as browsers choose a
    /// scroll anchor (https://drafts.csswg.org/css-scroll-anchoring/#anchor-node-selection).
    ///
    /// `replacing` are the items that the change can remove. Items that `isUnseen` give way to those the reader sees, which
    /// they would push away as they get their real sizes.
    func readingPlace(
        atViewportTop top: CGFloat, height: CGFloat? = nil, replacing range: Range<Int> = 0..<0, withLine: Bool = false,
        isUnseen: (Int) -> Bool = { _ in false }
    ) -> ReadingPlace? {
        let view = CGRect(x: 0, y: top, width: max(1, viewportWidth), height: max(1, height ?? anchoredHeight))
        let visible = layout.indices(overlapping: view)
        guard let index = visible.first(where: { !isUnseen($0) }) ?? visible.first else { return nil }
        let (id, frame) = (itemIndex.ids[index], layout.frame(forItemAt: index))
        let offset = top - frame.minY
        let line = withLine && offset >= 0 ? textLine(at: offset, inItem: id) : nil
        var place = ReadingPlace(
            item: DisplaySavedPlace(
                anchorID: id, offsetIntoItem: offset, groupID: itemIndex.groupID(at: index),
                offsetIntoGroup: top - extent(ofGroupAt: index).top, characterOffset: line?.character,
                offsetIntoLine: line.map { offset - $0.top } ?? 0),
            itemHeight: frame.height, viewportTop: top)
        if range.contains(index) {
            func neighbor(_ index: Int) -> ReadingPlace.Neighbor { (itemIndex.ids[index], itemIndex.groupID(at: index)) }
            place.above = (max(0, range.lowerBound - 1)..<index).reversed().map(neighbor)
            place.below = (index + 1..<min(items.count, range.upperBound + 1)).map(neighbor)
        }
        return place
    }

    var anchoredHeight: CGFloat { host?.viewport?.visibleHeight ?? Self.fallbackScreenHeight }

    /// The line at the top of the view, which stays there when the width or the theme changes.
    func linePlace(atViewportTop top: CGFloat, height: CGFloat) -> ReadingPlace? {
        let place = readingPlace(atViewportTop: top, height: height, withLine: true)
        keptCharacter = place.flatMap { place in place.item.characterOffset.map { (place.item.anchorID, $0) } }
        return place
    }

    /// Where the view shows the line of `place` after its item was laid out again.
    func topOfLine(_ place: ReadingPlace) -> CGFloat? {
        let item = place.item
        guard let frame = itemIndex.index(for: item.anchorID).map(layout.frame(forItemAt:)) else { return nil }
        if item.offsetIntoItem < 0 { return max(0, frame.minY + item.offsetIntoItem) }
        if let line = item.characterOffset.flatMap({ lineTop(of: $0, inItem: item.anchorID) }) {
            return frame.minY + min(frame.height, max(0, line + min(0, item.offsetIntoLine)))
        }
        return frame.minY + (place.itemHeight > 0 ? min(1, item.offsetIntoItem / place.itemHeight) : 0) * frame.height
    }

    func offset(for place: ReadingPlace) -> CGFloat? {
        // The anchor keeps its distance from the viewport top, as in a browser, even when it
        // shrinks: an item split in two keeps the text under the viewport where it was.
        if let index = itemIndex.index(for: place.item.anchorID) { return layout.frame(forItemAt: index).minY + place.item.offsetIntoItem }
        if let (top, bottom) = extent(ofGroup: place.item.groupID) { return min(top + place.item.offsetIntoGroup, bottom) }
        guard !place.above.isEmpty || !place.below.isEmpty else { return nil }
        let groups = Dictionary(items.indices.map { (itemIndex.groupID(at: $0), $0) }, uniquingKeysWith: { first, _ in first })
        for (id, group) in place.above {
            if let kept = itemIndex.index(for: id) { return layout.frame(forItemAt: kept).maxY }
            if let kept = groups[group] { return extent(ofGroupAt: kept).bottom }
        }
        // Everything above went too: don't skip what stays below, whose first item may be on screen.
        return place.below.lazy.compactMap { self.itemIndex.index(for: $0.id) ?? groups[$0.group] }.first
            .map { min(place.viewportTop, layout.frame(forItemAt: $0).minY) }
    }

    /// Strictly inside the item or group, so that it is in view and gets its real height if its estimate was too low.
    func offset(for saved: DisplaySavedPlace) -> CGFloat? {
        guard let (top, bottom) = extent(of: saved) else { return nil }
        let line = saved.characterOffset.flatMap { lineTop(of: $0, inItem: saved.anchorID) }
        let isItem = itemIndex.index(for: saved.anchorID) != nil
        let offset = isItem ? line.map { $0 + saved.offsetIntoLine } ?? saved.offsetIntoItem : saved.offsetIntoGroup
        return top + min(offset, max(0, bottom - top - 1))
    }

    /// The top and bottom of a saved place's item, or of its group once the item has opened into that.
    func extent(of saved: DisplaySavedPlace) -> (top: CGFloat, bottom: CGFloat)? {
        guard let index = itemIndex.index(for: saved.anchorID) else { return extent(ofGroup: saved.groupID) }
        let frame = layout.frame(forItemAt: index)
        return (frame.minY, frame.maxY)
    }

    func extent(ofGroup group: String) -> (top: CGFloat, bottom: CGFloat)? {
        itemIndex.first(ofGroup: group).map(extent(ofGroupAt:))
    }

    private func extent(ofGroupAt index: Int) -> (top: CGFloat, bottom: CGFloat) {
        let group = itemIndex.group(around: index)
        return (layout.frame(forItemAt: group.lowerBound).minY, layout.frame(forItemAt: group.upperBound).maxY)
    }

    /// A character of the line at `y` in an item, and where that line starts, or `nil` without text there.
    ///
    /// The last one kept through a new width or theme, if it is on this line. The first one on the line can come before
    /// it, so keeping that instead would go further back each time.
    func textLine(at y: CGFloat, inItem id: String) -> (character: Int, top: CGFloat)? {
        let text = preparedCache[id]?.content as? any SelectablePreparedItem
        guard let character = text?.characterOffset(at: CGPoint(x: 0, y: y)), let top = lineTop(of: character, inItem: id)
        else { return nil }
        if let kept = keptCharacter, kept.itemID == id, lineTop(of: kept.offset, inItem: id) == top { return (kept.offset, top) }
        return (character, top)
    }

    /// Where the line that holds `character` starts in its item.
    func lineTop(of character: Int, inItem id: String) -> CGFloat? {
        (preparedCache[id]?.content as? any SelectablePreparedItem)?.caretRect(for: character)?.minY
    }

    /// Captures the current scroll anchor for persistence across view teardown or app restarts.
    ///
    /// Returns `nil` if the list is empty, initial alignment has not finished yet, or the
    /// controller is actively following the document end.
    public func savedPlace() -> DisplaySavedPlace? {
        guard !isAwaitingInitialAlignment, !isFollowing, !items.isEmpty else { return nil }
        return readingPlace(
            atViewportTop: viewportTop, withLine: true, isUnseen: { measuredItemSizes[items[$0].id] == nil }
        )?.item
    }
}
