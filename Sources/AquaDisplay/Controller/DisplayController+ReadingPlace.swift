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
    /// Distance in points from the start of ``groupID`` to the viewport top.
    let offsetIntoGroup: CGFloat
    // Copied slices (or empty when the anchor cannot be removed) so holding a ReadingPlace never
    // shares the item index's arrays and triggers COW during splices.
    /// Fallback item IDs above ``anchorID``, checked nearest-first if ``anchorID`` is removed.
    var idsAbove: [String] = []
    /// Groups parallel to ``idsAbove``.
    var groupsAbove: [String] = []
}

extension DisplayController {
    /// Captures a scroll anchor for the viewport whose top is at document y-coordinate `top`.
    ///
    /// `includeFallbacks` records the items above the anchor in case the mutation removes it;
    /// `replacingRange` narrows that capture to the splice, the only items a splice can remove.
    func readingPlace(
        atViewportTop top: CGFloat, includeFallbacks: Bool = true, replacingRange: Range<Int>? = nil
    ) -> ReadingPlace? {
        itemIndex.readingPlace(
            atViewportTop: top, height: anchoredHeight, in: layout, includeFallbacks: includeFallbacks,
            replacingRange: replacingRange)
    }

    /// The height of the viewport an anchor must be visible in.
    var anchoredHeight: CGFloat { (host?.viewport ?? lastViewport)?.visibleHeight ?? 0 }

    func offset(for place: ReadingPlace) -> CGFloat? { itemIndex.offset(for: place, in: layout) }
    func offset(for saved: DisplaySavedPlace) -> CGFloat? { itemIndex.offset(for: saved, in: layout) }
}

extension DisplayLayout {
    /// The item a viewport `height` points tall with its top at `top` anchors on, chosen as
    /// browsers choose a scroll anchor: the first item in order that is at least partly visible
    /// (https://drafts.csswg.org/css-scroll-anchoring/#anchor-node-selection). `nil` when none is.
    func anchorIndex(atViewportTop top: CGFloat, height: CGFloat) -> Int? {
        let viewport = CGRect(x: 0, y: top, width: max(1, contentSize.width), height: max(1, height))
        return indices(overlapping: viewport).first
    }
}

// On the index value rather than the controller: reading class properties costs an exclusivity
// check per access, and this runs on every streaming size update.
extension ItemIndex {
    func readingPlace(
        atViewportTop top: CGFloat, height: CGFloat, in layout: any DisplayLayout, includeFallbacks: Bool,
        replacingRange: Range<Int>?
    ) -> ReadingPlace? {
        guard let idx = layout.anchorIndex(atViewportTop: top, height: height) else { return nil }
        let group = groups[idx]
        let start = groupStart(for: group) ?? idx
        let fallbacks: Range<Int> =
            if let range = replacingRange {
                range.contains(idx) ? max(0, range.lowerBound - 1)..<idx : 0..<0
            } else {
                includeFallbacks ? 0..<idx : 0..<0
            }
        return ReadingPlace(
            anchorID: ids[idx], offsetIntoItem: top - layout.frame(forItemAt: idx).minY,
            groupID: group, offsetIntoGroup: top - layout.frame(forItemAt: start).minY,
            idsAbove: Array(ids[fallbacks]), groupsAbove: Array(groups[fallbacks]))
    }

    func offset(for place: ReadingPlace, in layout: any DisplayLayout) -> CGFloat? {
        // The anchor keeps its distance from the viewport top, as in a browser, even when it
        // shrinks: an item split in two keeps the text under the viewport where it was.
        if let idx = index(for: place.anchorID) { return layout.frame(forItemAt: idx).minY + place.offsetIntoItem }
        if let start = groupStart(for: place.groupID) {
            let startY = layout.frame(forItemAt: start).minY
            return startY + min(place.offsetIntoGroup, groupBottom(from: start, in: layout) - startY)
        }
        for i in place.idsAbove.indices.reversed() {
            if let kept = index(for: place.idsAbove[i]) { return layout.frame(forItemAt: kept).maxY }
            if let start = groupStart(for: place.groupsAbove[i]) {
                return groupBottom(from: start, in: layout)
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

    private func groupBottom(from start: Int, in layout: any DisplayLayout) -> CGFloat {
        var bottom = layout.frame(forItemAt: start).maxY
        for i in (start + 1)..<groupEnd(from: start) {
            bottom = max(bottom, layout.frame(forItemAt: i).maxY)
        }
        return bottom
    }
}
