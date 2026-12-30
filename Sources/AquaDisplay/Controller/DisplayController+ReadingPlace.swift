import CoreGraphics
import Foundation

/// Scroll anchor captured before a mutation and resolved immediately afterward.
///
/// Records fallback items above the anchor so the viewport stays put even when the mutation
/// removes the anchor itself. ``DisplaySavedPlace`` is the persistable counterpart.
struct ReadingPlace: Equatable, Sendable {
    let anchorID: String
    /// Distance in points from ``anchorID``'s top edge to the viewport top: negative when the
    /// anchor starts below the top, as across a gap between items.
    let offsetIntoItem: CGFloat
    let groupID: String
    let offsetIntoGroup: CGFloat
    let viewportTop: CGFloat
    // Copied slices so a splice's ReadingPlace never shares ItemIndex's arrays and triggers COW.
    /// The items around the anchor, in case the mutation removes it, and the anchor's index in them.
    var ids: [String] = []
    var groups: [String] = []
    var anchorIndex = 0
}

extension DisplayController {
    /// Captures a scroll anchor for the viewport whose top is at document y-coordinate `top`.
    ///
    /// `includeFallbacks` records the items around the anchor in case the mutation removes it;
    /// `replacingRange` narrows that capture to the splice, the only items a splice can remove. Items that
    /// `isUnseen` give way to those the reader sees, which they would push away as they get their real sizes.
    func readingPlace(
        atViewportTop top: CGFloat, includeFallbacks: Bool = true, replacingRange: Range<Int>? = nil,
        isUnseen: (Int) -> Bool = { _ in false }
    ) -> ReadingPlace? {
        itemIndex.readingPlace(
            atViewportTop: top, height: anchoredHeight, in: layout, includeFallbacks: includeFallbacks,
            replacingRange: replacingRange, isUnseen: isUnseen)
    }

    var anchoredHeight: CGFloat { host?.viewport?.visibleHeight ?? Self.fallbackScreenHeight }

    func offset(for place: ReadingPlace) -> CGFloat? { itemIndex.offset(for: place, in: layout) }

    func offset(for saved: DisplaySavedPlace) -> CGFloat? {
        let line = saved.characterOffset.flatMap { lineTop(of: $0, inItem: saved.anchorID) }
        return itemIndex.offset(for: saved, lineTop: line, in: layout)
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

extension DisplayLayout {
    /// The item a viewport `height` points tall with its top at `top` anchors on, chosen as
    /// browsers choose a scroll anchor: the first item in order that is at least partly visible
    /// (https://drafts.csswg.org/css-scroll-anchoring/#anchor-node-selection). `nil` when none is.
    func anchorIndex(atViewportTop top: CGFloat, height: CGFloat, isUnseen: (Int) -> Bool = { _ in false }) -> Int? {
        let viewport = CGRect(x: 0, y: top, width: max(1, contentSize.width), height: max(1, height))
        let visible = indices(overlapping: viewport)
        return visible.first { !isUnseen($0) } ?? visible.first
    }
}

// On the index value rather than the controller: reading class properties costs an exclusivity
// check per access, and this runs on every streaming size update.
extension ItemIndex {
    func readingPlace(
        atViewportTop top: CGFloat, height: CGFloat, in layout: any DisplayLayout, includeFallbacks: Bool,
        replacingRange: Range<Int>?, isUnseen: (Int) -> Bool = { _ in false }
    ) -> ReadingPlace? {
        guard let idx = layout.anchorIndex(atViewportTop: top, height: height, isUnseen: isUnseen) else { return nil }
        let group = groupID(at: idx)
        let start = groupStart(for: group) ?? idx
        let fallbacks: Range<Int> =
            if let range = replacingRange {
                range.contains(idx) ? max(0, range.lowerBound - 1)..<min(ids.count, range.upperBound + 1) : 0..<0
            } else {
                includeFallbacks ? 0..<ids.count : 0..<0
            }
        return ReadingPlace(
            anchorID: ids[idx], offsetIntoItem: top - layout.frame(forItemAt: idx).minY,
            groupID: group, offsetIntoGroup: top - layout.frame(forItemAt: start).minY,
            viewportTop: top, ids: Array(ids[fallbacks]), groups: hasCustomGroups ? groupSlice(fallbacks) : [],
            anchorIndex: idx - fallbacks.lowerBound)
    }

    func offset(for place: ReadingPlace, in layout: any DisplayLayout) -> CGFloat? {
        // The anchor keeps its distance from the viewport top, as in a browser, even when it
        // shrinks: an item split in two keeps the text under the viewport where it was.
        if let idx = index(for: place.anchorID) { return layout.frame(forItemAt: idx).minY + place.offsetIntoItem }
        if let start = groupStart(for: place.groupID) {
            let startY = layout.frame(forItemAt: start).minY
            return startY + min(place.offsetIntoGroup, groupBottom(from: start, in: layout) - startY)
        }
        guard !place.ids.isEmpty else { return nil }
        func start(ofGroupAt i: Int) -> Int? {
            hasCustomGroups ? groupStart(for: place.groups.isEmpty ? place.ids[i] : place.groups[i]) : nil
        }
        for i in (0..<place.anchorIndex).reversed() {
            if let kept = index(for: place.ids[i]) { return layout.frame(forItemAt: kept).maxY }
            if let start = start(ofGroupAt: i) { return groupBottom(from: start, in: layout) }
        }
        // Everything above went too: don't skip what stays below, whose first item may be on screen.
        for i in (place.anchorIndex + 1)..<place.ids.count {
            if let kept = index(for: place.ids[i]) ?? start(ofGroupAt: i) {
                return min(place.viewportTop, layout.frame(forItemAt: kept).minY)
            }
        }
        return nil
    }

    /// Strictly inside the item or group, so that it is in view and gets its real height if its estimate was too low.
    /// `lineTop` is where the saved line starts in the item, if that is known.
    func offset(for saved: DisplaySavedPlace, lineTop: CGFloat?, in layout: any DisplayLayout) -> CGFloat? {
        if let idx = index(for: saved.anchorID) {
            let frame = layout.frame(forItemAt: idx)
            let offset = lineTop.map { $0 + saved.offsetIntoLine } ?? saved.offsetIntoItem
            return frame.minY + min(offset, max(0, frame.height - 1))
        }
        if let start = groupStart(for: saved.groupID) {
            let startY = layout.frame(forItemAt: start).minY
            let height = groupBottom(from: start, in: layout) - startY
            return startY + min(saved.offsetIntoGroup, max(0, height - 1))
        }
        return nil
    }

    /// The top and bottom of a saved place's item, or of its group once the item has opened into that.
    func extent(of saved: DisplaySavedPlace, in layout: any DisplayLayout) -> (top: CGFloat, bottom: CGFloat)? {
        if let idx = index(for: saved.anchorID) {
            let frame = layout.frame(forItemAt: idx)
            return (frame.minY, frame.maxY)
        }
        return groupStart(for: saved.groupID).map {
            (layout.frame(forItemAt: $0).minY, groupBottom(from: $0, in: layout))
        }
    }

    private func groupBottom(from start: Int, in layout: any DisplayLayout) -> CGFloat {
        var bottom = layout.frame(forItemAt: start).maxY
        for i in (start + 1)..<groupEnd(from: start) {
            bottom = max(bottom, layout.frame(forItemAt: i).maxY)
        }
        return bottom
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
            atViewportTop: viewportTop, includeFallbacks: false,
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
