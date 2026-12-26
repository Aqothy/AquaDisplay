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
    func offset(for saved: DisplaySavedPlace) -> CGFloat? { itemIndex.offset(for: saved, in: layout) }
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

    func offset(for saved: DisplaySavedPlace, in layout: any DisplayLayout) -> CGFloat? {
        if let idx = index(for: saved.anchorID) {
            let frame = layout.frame(forItemAt: idx)
            return frame.minY + min(saved.offsetIntoItem, frame.height)
        }
        if let start = groupStart(for: saved.groupID) {
            let startY = layout.frame(forItemAt: start).minY
            // Stay strictly inside the group so an under-estimated expandable placeholder overlaps the viewport.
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
