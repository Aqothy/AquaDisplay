import CoreGraphics
import Foundation

/// The item at the top of the view before a change, to put it back there right after.
/// ``DisplaySavedPlace`` is the one to store.
struct ReadingPlace: Sendable {
    let anchorID: String
    /// Distance in points from ``anchorID``'s top edge to the viewport top: negative when the
    /// anchor starts below the top, as across a gap between items.
    var offsetIntoItem: CGFloat
    let groupID: String
    let offsetIntoGroup: CGFloat
    let viewportTop: CGFloat
    /// The items above and below the anchor, the nearest first, in case the change removes it.
    var above: [Neighbor] = []
    var below: [Neighbor] = []
    typealias Neighbor = (id: String, group: String)
}

extension DisplayController {
    /// Where the reader is when `top` is at the top of the view. `replacing` are the items that the change can remove.
    /// Items that `isUnseen` give way to those the reader sees, which they would push away as they get their real sizes.
    func readingPlace(
        atViewportTop top: CGFloat, replacing range: Range<Int> = 0..<0, isUnseen: (Int) -> Bool = { _ in false }
    ) -> ReadingPlace? {
        guard let index = layout.anchorIndex(atViewportTop: top, height: anchoredHeight, isUnseen: isUnseen) else { return nil }
        var place = ReadingPlace(
            anchorID: itemIndex.ids[index], offsetIntoItem: top - layout.frame(forItemAt: index).minY,
            groupID: itemIndex.groupID(at: index), offsetIntoGroup: top - extent(ofGroupAt: index).top, viewportTop: top)
        if range.contains(index) {
            func neighbor(_ index: Int) -> ReadingPlace.Neighbor { (itemIndex.ids[index], itemIndex.groupID(at: index)) }
            place.above = (max(0, range.lowerBound - 1)..<index).reversed().map(neighbor)
            place.below = (index + 1..<min(items.count, range.upperBound + 1)).map(neighbor)
        }
        return place
    }

    var anchoredHeight: CGFloat { host?.viewport?.visibleHeight ?? Self.fallbackScreenHeight }

    func offset(for place: ReadingPlace) -> CGFloat? {
        // The anchor keeps its distance from the viewport top, as in a browser, even when it
        // shrinks: an item split in two keeps the text under the viewport where it was.
        if let index = itemIndex.index(for: place.anchorID) { return layout.frame(forItemAt: index).minY + place.offsetIntoItem }
        if let (top, bottom) = extent(ofGroup: place.groupID) { return min(top + place.offsetIntoGroup, bottom) }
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

    private func extent(ofGroup group: String) -> (top: CGFloat, bottom: CGFloat)? {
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
}

extension ListLayout {
    /// The item a viewport `height` points tall with its top at `top` anchors on, chosen as
    /// browsers choose a scroll anchor: the first item in order that is at least partly visible
    /// (https://drafts.csswg.org/css-scroll-anchoring/#anchor-node-selection). `nil` when none is.
    func anchorIndex(atViewportTop top: CGFloat, height: CGFloat, isUnseen: (Int) -> Bool = { _ in false }) -> Int? {
        let viewport = CGRect(x: 0, y: top, width: max(1, viewportWidth), height: max(1, height))
        let visible = indices(overlapping: viewport)
        return visible.first { !isUnseen($0) } ?? visible.first
    }
}

extension DisplayController {
    /// Captures the current scroll anchor for persistence across view teardown or app restarts.
    ///
    /// Returns `nil` if the list is empty, initial alignment has not finished yet, or the
    /// controller is actively following the document end.
    public func savedPlace() -> DisplaySavedPlace? {
        guard !isAwaitingInitialAlignment, !isFollowing, !items.isEmpty else { return nil }
        return readingPlace(
            atViewportTop: viewportTop,
            isUnseen: { measuredItemSizes[items[$0].id] == nil }
        ).map { place in
            let line = place.offsetIntoItem < 0 ? nil : textLine(at: place.offsetIntoItem, inItem: place.anchorID)
            return DisplaySavedPlace(
                anchorID: place.anchorID, offsetIntoItem: place.offsetIntoItem, groupID: place.groupID,
                offsetIntoGroup: place.offsetIntoGroup, characterOffset: line?.character,
                offsetIntoLine: line.map { place.offsetIntoItem - $0.top } ?? 0)
        }
    }

    /// Schedules `saved` to be restored when initial alignment completes.
    ///
    /// Has no effect after initial alignment has already completed.
    public func restoreSavedPlace(_ saved: DisplaySavedPlace) {
        reveal?.pendingRestore = saved
        reveal?.pendingAlignment = nil
    }
}

/// The character at the top of the view, which stays there when the width or the theme changes.
struct LineAnchor {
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
        let line = controller.textLine(at: localY, inItem: itemID)
        characterOffset = line?.character
        lineDeltaY = line.map { min(0, localY - $0.top) } ?? 0
        fraction = frame.height > 0 ? min(1, localY / frame.height) : 0
        controller.keptCharacter = characterOffset.map { [itemID] in (itemID, $0) }
    }

    @MainActor func viewportTop(in controller: DisplayController) -> CGFloat? {
        guard let index = controller.itemIndex.index(for: itemID) else { return nil }
        let frame = controller.layout.frame(forItemAt: index)
        if offset < 0 { return max(0, frame.minY + offset) }
        if let line = characterOffset.flatMap({ controller.lineTop(of: $0, inItem: itemID) }) {
            return frame.minY + min(frame.height, max(0, line + lineDeltaY))
        }
        return frame.minY + fraction * frame.height
    }
}
