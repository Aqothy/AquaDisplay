import AquaText
public import CoreGraphics
public import Foundation

#if os(macOS)
    import AppKit
#endif

extension DisplayController {
    /// Updates ``selection``, and notifies the host to redraw selection highlights. An offset past either end of an item's text is
    /// clamped to that end.
    ///
    /// Starting a selection of a non-empty range on a ``ScrollBehavior/bottomPinned`` controller
    /// also pauses end-following so streaming text does not pull the selection out from under the
    /// reader. Extending it (the same anchor, or any change during a drag) doesn't pause again.
    public func setSelection(_ newSelection: DisplaySelection?) {
        let newSelection = newSelection.map {
            DisplaySelection(anchor: clampedToText($0.anchor), focus: clampedToText($0.focus))
        }
        guard newSelection != selection else { return }
        let old = selection
        selection = newSelection
        // A drag that autoscrolls to the end resumes following; pausing again at each later step
        // made the view chase the end in steps while the end's visibility flipped.
        if let newSelection, !newSelection.isEmpty,
            old.map({ $0.isEmpty || ($0.anchor != newSelection.anchor && dragAnchor == nil) }) ?? true
        {
            follow.note(.awayFromEnd)
        }
        host?.setNeedsSelectionDisplay()
    }

    /// `selection` within its items' text as it is now, on whole characters.
    func clamped(_ selection: DisplaySelection) -> DisplaySelection {
        func clamped(_ position: TextPosition) -> TextPosition {
            let position = clampedToText(position)
            guard let index = itemIndex.index(for: position.itemID), let text = selectionSource(ofItemAt: index)?.text
            else { return position }
            let character = TextLayoutEngine.clusterRange(in: text as NSString, at: position.offset)
            return TextPosition(itemID: position.itemID, offset: character.location)
        }
        return DisplaySelection(anchor: clamped(selection.anchor), focus: clamped(selection.focus))
    }

    private func clampedToText(_ position: TextPosition) -> TextPosition {
        guard let index = itemIndex.index(for: position.itemID), let length = selectableLength(ofItemAt: index)
        else { return position }
        guard position.offset > length else {
            return TextPosition(itemID: position.itemID, offset: max(0, position.offset))
        }
        // An unexpanded placeholder can have more text than it says.
        let count = selectionSource(ofItemAt: index)?.text.utf16.count ?? 0
        return TextPosition(itemID: position.itemID, offset: min(position.offset, max(length, count)))
    }

    /// Returns the nearest selectable ``TextPosition`` for `point` in document coordinates.
    ///
    /// If `point` lands on a non-selectable item or whitespace, snaps to the end of the nearest
    /// selectable item above it, or the start of the nearest selectable item below it.
    public func textPosition(atDocumentPoint point: CGPoint) -> TextPosition? {
        nearestPosition(to: point) { $0.textOffset(closestTo: $1) }
    }

    /// The position of the character drawn at `point`, or nearest to it. ``textPosition(atDocumentPoint:)``
    /// is after the character on its far half.
    func characterPosition(atDocumentPoint point: CGPoint) -> TextPosition? {
        nearestPosition(to: point) { $0.characterOffset(at: $1) }
    }

    private func nearestPosition(to point: CGPoint, offset: (any SelectablePreparedItem, CGPoint) -> Int?) -> TextPosition? {
        guard let index = layout.indexClosest(to: point) else { return nil }
        if isSelectable(at: index), let text = textContent(ofItemAt: index),
            let offset = offset(text.content, text.local(point))
        {
            return TextPosition(itemID: items[index].id, offset: offset)
        }
        return selectableIndex(from: index - 1, step: -1).map(endPosition)
            ?? selectableIndex(from: index + 1, step: 1).map { TextPosition(itemID: items[$0].id, offset: 0) }
    }

    /// The item at `index` if its text can be selected, or else the next one where that is so, or before with a `step` of -1.
    private func selectableIndex(from index: Int, step: Int) -> Int? {
        stride(from: index, to: step > 0 ? items.count : -1, by: step).first(where: isSelectable)
    }

    private func endPosition(ofItemAt index: Int) -> TextPosition {
        TextPosition(itemID: items[index].id, offset: selectableLength(ofItemAt: index) ?? 0)
    }

    /// The text of the item at `point`, and `point` in its coordinates.
    func textItem(at point: CGPoint) -> (index: Int, content: any SelectablePreparedItem, point: CGPoint)? {
        guard let index = layout.index(at: point), let text = textContent(ofItemAt: index),
            text.region.map({ ($0.minX...$0.maxX).contains(point.x) }) ?? true
        else { return nil }
        return (index, text.content, text.local(point))
    }

    /// Whether the item at or beside `point` can be selected. In one that can't, two taps or a long press select nothing,
    /// though the nearest text is that of another item.
    func isSelectable(at point: CGPoint) -> Bool { layout.indexClosest(to: point).map(isSelectable) ?? false }

    /// Whether `point` is on a line of text that can be selected.
    func isOnText(at point: CGPoint) -> Bool {
        textItem(at: point).map { isSelectable(at: $0.index) && $0.content.isOnText(at: $0.point) } ?? false
    }

    /// Returns the link URL at `point` in document coordinates, or `nil` if no link covers `point`.
    public func link(atDocumentPoint point: CGPoint) -> URL? {
        textItem(at: point).flatMap { $0.content.link(at: $0.point) }
    }

    /// Returns the item ID and item-local point at `point` in document coordinates, or `nil` if
    /// `point` does not fall inside any item frame.
    public func itemID(atDocumentPoint point: CGPoint) -> (id: String, localPoint: CGPoint)? {
        guard let i = layout.index(at: point) else { return nil }
        let frame = layout.frame(forItemAt: i)
        return (items[i].id, CGPoint(x: point.x - frame.minX, y: point.y - frame.minY))
    }

    /// The image of the item with `itemID` at `point`, in the item's coordinates as ``DisplayView/onTapItem`` gets them.
    public func imageSlot(inItem itemID: String, at point: CGPoint) -> DisplayImageSlot? {
        (preparedEntry(forItemID: itemID)?.content as? any ImagePreparedItem)?.imageSlots()
            .last { $0.frame.contains(point) }
    }

    var orderedSelectionEnds: (start: TextPosition, end: TextPosition)? {
        selection.map { isBefore($0.focus, $0.anchor) == true ? ($0.focus, $0.anchor) : ($0.anchor, $0.focus) }
    }

    /// Returns the active selection's endpoints sorted in document order as `(index, utf16Offset)`
    /// pairs, or `nil` if there is no selection or either endpoint no longer exists in ``layout``.
    public func orderedSelection() -> (
        start: (index: Int, offset: Int), end: (index: Int, offset: Int)
    )? {
        guard let sel = selection, let a = itemIndex.index(for: sel.anchor.itemID),
            let f = itemIndex.index(for: sel.focus.itemID)
        else { return nil }
        let (p0, p1) = ((index: a, offset: sel.anchor.offset), (index: f, offset: sel.focus.offset))
        return (p0.index, p0.offset) <= (p1.index, p1.offset) ? (p0, p1) : (p1, p0)
    }

    /// A caret is a selection too, of nothing.
    var hasNonEmptySelection: Bool {
        orderedSelection().map { $0.start != $0.end } ?? false
    }

    /// Returns the selected UTF-16 range within the item at `index`, or `nil` if that item is not
    /// part of the current selection.
    public func selectedRange(inItemAt index: Int) -> Range<Int>? {
        orderedSelection().flatMap { part(ofItemAt: index, from: $0.start, to: $0.end) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private typealias TextPlace = (index: Int, offset: Int)

    private func place(of position: TextPosition) -> TextPlace? {
        itemIndex.index(for: position.itemID).map { ($0, position.offset) }
    }

    /// What of the text of the item at `index` is between two places, or `nil` if the item isn't. `length` is that of its text.
    private func part(ofItemAt index: Int, length: Int? = nil, from start: TextPlace, to end: TextPlace) -> Range<Int>? {
        guard start.index <= index, index <= end.index, let length = length ?? selectableLength(ofItemAt: index) else { return nil }
        let lower = index == start.index ? min(max(0, start.offset), length) : 0
        let upper = index == end.index ? min(max(0, end.offset), length) : length
        return lower <= upper ? lower..<upper : nil
    }

    /// What the app's menu items are told about the selection, or `nil` if nothing is selected.
    func selectionContext() -> DisplaySelectionContext? {
        guard let selection else { return nil }
        let text = selectedText()
        return text.isEmpty ? nil : DisplaySelectionContext(selectedText: text, selection: selection)
    }

    /// The selected text as Copy puts it on the pasteboard: each item's
    /// ``SelectableDisplayItem/copiedText(_:of:context:)``, followed by its
    /// ``SelectableDisplayItem/copyBreak``, as Chrome copies blocks. An unexpanded placeholder
    /// copies as the items it expands into.
    public func selectedText() -> String {
        guard let ends = orderedSelection(), ends.start != ends.end else { return "" }
        let (context, selected) = (context, ends.start.index...ends.end.index)
        let expanded = mapPlaceholders(in: selected) { index, placeholder in
            Self.copiedExpansion(
                of: placeholder, from: index == ends.start.index ? ends.start.offset : nil,
                to: index == ends.end.index ? ends.end.offset : nil, context: context)
        }
        let copies = selected.flatMap { index -> [(text: String, breakAfter: CopyBreak)] in
            if let copies = expanded[index] { return copies }
            guard let item = items[index] as? any SelectableDisplayItem, let text = selectableText(ofItemAt: index),
                let part = part(ofItemAt: index, length: text.utf16.count, from: ends.start, to: ends.end)
            else { return [] }
            return [(item.copiedText(part, of: text, context: context), item.copyBreak)]
        }
        var (copied, owesBlankLine) = ("", nil as Bool?)
        for (text, breakAfter) in copies {
            if let owesBlankLine {
                if copied.utf8.last != UInt8(ascii: "\n") { copied += "\n" }
                if owesBlankLine { copied += "\n" }
            }
            copied += text
            owesBlankLine = !text.isEmpty && breakAfter == .paragraph
        }
        return copied
    }

    private func mapPlaceholders<R: Sendable>(
        in range: ClosedRange<Int>, _ transform: @Sendable (Int, any ExpandableDisplayItem) -> R?
    ) -> [Int: R] {
        var placeholders: [(index: Int, item: any ExpandableDisplayItem)] = []
        for i in range {
            if let item = items[i] as? any ExpandableDisplayItem, isSelectable(item) { placeholders.append((i, item)) }
        }
        let results = concurrentMap(placeholders) { transform($0.index, $0.item) }
        var byIndex: [Int: R] = [:]
        for (placeholder, result) in zip(placeholders, results) { byIndex[placeholder.index] = result }
        return byIndex
    }

    /// Expands `placeholder` once and copies the selected portion of its children as they copy
    /// themselves. Returns them apart, as what comes before an empty one decides the break after it.
    private nonisolated static func copiedExpansion(
        of placeholder: any ExpandableDisplayItem, from: Int?, to: Int?, context: DisplayContext
    ) -> [(text: String, breakAfter: CopyBreak)] {
        let parts = placeholder.expand(context: context).compactMap { item -> (item: any SelectableDisplayItem, text: String)? in
            guard let item = item as? any SelectableDisplayItem, item.isSelectable else { return nil }
            return item.selectableText(context: context).map { (item, $0) }
        }
        let total = max(0, parts.reduce(parts.count - 1) { $0 + $1.text.utf16.count })
        let end = (placeholder as? any SelectableDisplayItem)?.selectableUTF16Length(context: context) ?? total
        func offsetInParts(_ offset: Int) -> Int { offset == end ? total : min(max(0, offset), total) }
        let (lower, upper) = (from.map(offsetInParts) ?? 0, to.map(offsetInParts) ?? total)
        guard lower <= upper else { return [] }
        var next = 0
        return parts.compactMap { item, text in
            let (start, end) = (next, next + text.utf16.count)
            next = end + 1
            guard end >= lower, start <= upper else { return nil }
            let selected = (max(lower, start) - start)..<(min(upper, end) - start)
            return (item.copiedText(selected, of: text, context: context), item.copyBreak)
        }
    }

    /// The text between ordered positions `start` and `end` as positions count it: each item's
    /// selectable text, joined by `"\n"`. This is the document UIKit's text input reads; Copy uses
    /// ``selectedText()``.
    ///
    /// Works even across offscreen or unexpanded ``ExpandableDisplayItem`` entries, rendering
    /// several unexpanded placeholders in parallel.
    public func text(from start: TextPosition, to end: TextPosition) -> String {
        guard let first = itemIndex.index(for: start.itemID), let last = itemIndex.index(for: end.itemID), first <= last
        else { return "" }
        let context = context
        let rendered = mapPlaceholders(in: first...last) { $1.expandedText(context: context) }
        return (first...last).compactMap { index in
            let source =
                rendered[index].map { SelectionSource(rendered: $0, of: items[index], context: context) }
                ?? selectionSource(ofItemAt: index)
            return source?.part(from: index == first ? start.offset : nil, to: index == last ? end.offset : nil)
        }.joined(separator: "\n")
    }

    struct SelectionSource {
        let text: String
        /// Length an unexpanded placeholder says it has, which stands for the end of `text`. As the text can
        /// be longer, a larger offset is one in it.
        var renderedLength: Int?

        init(text: String) { self.text = text }

        init(rendered: String, of item: any DisplayItem, context: DisplayContext) {
            text = rendered
            renderedLength =
                (item as? any SelectableDisplayItem)?.selectableUTF16Length(context: context)
                ?? rendered.utf16.count
        }

        private func clamped(_ offset: Int, _ count: Int) -> Int {
            offset == renderedLength ? count : min(max(0, offset), count)
        }

        func offsetInText(_ offset: Int) -> Int { clamped(offset, text.utf16.count) }

        func offset(inText offset: Int) -> Int { offset == text.utf16.count ? renderedLength ?? offset : offset }

        func part(from: Int?, to: Int?) -> Substring? {
            if from == nil, to == nil { return text[...] }
            let utf16 = text.utf16
            let count = utf16.count
            let lower = from.map { clamped($0, count) } ?? 0
            let upper = to.map { clamped($0, count) } ?? count
            guard lower <= upper else { return nil }
            if lower == 0, upper == count { return text[...] }
            return text[utf16.index(utf16.startIndex, offsetBy: lower)..<utf16.index(utf16.startIndex, offsetBy: upper)]
        }
    }

    /// `nil` for an item that can't be selected.
    func selectionSource(ofItemAt index: Int) -> SelectionSource? {
        guard isSelectable(at: index) else { return nil }
        if let placeholder = items[index] as? any ExpandableDisplayItem {
            return SelectionSource(rendered: placeholder.expandedText(context: context), of: placeholder, context: context)
        }
        return selectableText(ofItemAt: index).map(SelectionSource.init(text:))
    }

    /// Position at offset `0` of the first selectable item in the layout, or `nil` if none exist.
    public var firstTextPosition: TextPosition? {
        selectableIndex(from: 0, step: 1).map { TextPosition(itemID: items[$0].id, offset: 0) }
    }

    var lastTextPosition: TextPosition? { selectableIndex(from: items.count - 1, step: -1).map(endPosition) }

    /// Moves `position` forward or backward by `delta` UTF-16 code units across item boundaries,
    /// counting 1 unit for each inter-item newline and snapping to grapheme cluster boundaries.
    ///
    /// Returns `nil` if the moved position falls before the first selectable item or past the last.
    public func position(from position: TextPosition, offset delta: Int) -> TextPosition? {
        guard var index = itemIndex.index(for: position.itemID) else { return nil }
        // An unexpanded placeholder can have more text than it says.
        var least = clampedToText(position).offset
        var offset = least + delta
        while let length = selectableLength(ofItemAt: index).map({ max($0, least) }) {
            least = 0
            if (0...length).contains(offset) {
                if delta != 0, offset > 0, offset < length, let text = selectableText(ofItemAt: index) as NSString?,
                    !TextLayoutEngine.startsCluster(text, at: offset)
                {
                    let character = TextLayoutEngine.clusterRange(in: text, at: offset)
                    offset = delta > 0 ? NSMaxRange(character) : character.location
                }
                return TextPosition(itemID: items[index].id, offset: offset)
            }
            let step = offset < 0 ? -1 : 1
            guard let next = selectableIndex(from: index + step, step: step) else { return nil }
            offset += offset < 0 ? endPosition(ofItemAt: next).offset + 1 : -length - 1
            index = next
        }
        return nil
    }

    /// `position` moved up or down by lines at the same `x`. Past the first or last line, it is where the text starts or ends.
    func positionVertically(from position: TextPosition, lineOffset: Int) -> TextPosition? {
        guard let start = caretRect(for: position) else { return nil }
        let isUp = lineOffset < 0
        var (moved, line) = (position, start)
        for _ in 0..<abs(lineOffset) {
            let last = line
            var y = isUp ? line.minY + 0.5 : line.maxY - 0.5
            // Over spacing, and items without lines, until it is on another.
            while line == last {
                y += isUp ? -1 : 1
                guard y > 0, y < layout.totalHeight else {
                    let end = isUp ? firstTextPosition : lastTextPosition
                    return end == position ? nil : end
                }
                let point = CGPoint(x: start.minX, y: y)
                guard let index = layout.indexClosest(to: point) else { return nil }
                let (id, length) = (items[index].id, selectableLength(ofItemAt: index))
                guard let length else {
                    let frame = layout.frame(forItemAt: index)
                    y = isUp ? frame.minY + 0.5 : frame.maxY - 0.5
                    continue
                }
                if preparedCache[id] == nil { return TextPosition(itemID: id, offset: isUp ? length : 0) }
                guard
                    let hit = length == 0
                        ? TextPosition(itemID: id, offset: 0) : textPosition(atDocumentPoint: point)
                else { continue }
                if let caret = caretRect(for: hit), caret.minY < y, y < caret.maxY {
                    (moved, line) = (hit, caret)
                } else if let caret = caretRect(for: hit, isLineEnd: true), caret.minY < y, y < caret.maxY {
                    // The end of a wrapped line is the start of the next one, where its caret would be drawn.
                    (moved, line) = (self.position(from: hit, offset: -1) ?? hit, caret)
                }
            }
        }
        return moved
    }

    /// Returns the UTF-16 range of the segment (or item) bounding `position`, used to keep word
    /// and sentence tokenization from bleeding across adjacent cells or items.
    func tokenBoundaryRange(for position: TextPosition) -> Range<Int>? {
        guard let index = itemIndex.index(for: position.itemID), let length = selectableLength(ofItemAt: index) else { return nil }
        let segments = (preparedCache[position.itemID]?.content as? any SelectablePreparedItem)?.textSegments
        return segments?.first { ($0.start...$0.end).contains(position.offset) }.map { $0.start..<$0.end } ?? 0..<length
    }

    /// Returns the signed UTF-16 code unit distance from `a` to `b`, counting 1 unit per inter-item
    /// newline separator.
    public func offset(from a: TextPosition, to b: TextPosition) -> Int {
        guard let first = itemIndex.index(for: a.itemID), let second = itemIndex.index(for: b.itemID)
        else { return 0 }
        if first == second { return b.offset - a.offset }
        if second < first { return -offset(from: b, to: a) }
        return max(0, (selectableLength(ofItemAt: first) ?? 0) - a.offset)
            + selectableSpan(in: (first + 1)..<second) + 1 + b.offset
    }

    /// Returns per-line selection highlight rectangles in document coordinates between ordered
    /// positions `start` and `end`, clipped to any nested ``DisplayScrollableRegion`` viewports.
    public func selectionRects(from start: TextPosition, to end: TextPosition) -> [CGRect] {
        guard let start = place(of: start), let end = place(of: end), start.index <= end.index else { return [] }
        return (start.index...end.index).flatMap { selectionRects(inItemAt: $0, from: start, to: end) }
    }

    private func selectionRects(inItemAt index: Int, from start: TextPlace, to end: TextPlace) -> [CGRect] {
        part(ofItemAt: index, from: start, to: end).map { rects(of: $0, inItemAt: index) } ?? []
    }

    /// Where `part` of the text of the item at `index` is, line by line, also of an item that can't be selected.
    func rects(of part: Range<Int>, inItemAt index: Int) -> [CGRect] {
        guard let text = textContent(ofItemAt: index), !part.isEmpty else { return [] }
        let rects = text.content.selectionRects(for: part).map { $0.offsetBy(dx: text.origin.x, dy: text.origin.y) }
        guard let region = text.region else { return rects }
        return rects.map { $0.intersection(region) }.filter { $0.width > 0 }
    }

    /// Whether `point` is on a highlight, or close enough to mean it.
    func hasSelectionRect(near point: CGPoint) -> Bool {
        guard let ends = orderedSelection() else { return false }
        let near = CGRect(origin: point, size: .zero).insetBy(dx: -2, dy: -2)
        return layout.indices(overlapping: near).contains { index in
            selectionRects(inItemAt: index, from: ends.start, to: ends.end).contains { $0.intersects(near) }
        }
    }

    /// Returns highlight rectangles in document coordinates for the current ``selection``, or an
    /// empty array when no selection is active.
    ///
    /// Pass `fullWidth: true` for coalesced column bands (used by iOS selection geometry).
    public func currentSelectionRects(fullWidth: Bool = false) -> [CGRect] {
        guard let (start, end) = orderedSelectionEnds else { return [] }
        return fullWidth
            ? columnSelectionRects(from: start, to: end).map(\.rect) : selectionRects(from: start, to: end)
    }

    /// Returns the caret rectangle in document coordinates for `position`, or `nil` if the item is
    /// not currently prepared or selectable. An item without text has one along its leading edge.
    ///
    /// Where a line wraps, its end and the start of the next line are the same position. The caret is
    /// at the start of the next line, or with `isLineEnd` at the end of the line that wraps.
    public func caretRect(for position: TextPosition, isLineEnd: Bool = false) -> CGRect? {
        guard let index = itemIndex.index(for: position.itemID), isSelectable(at: index), let text = textContent(ofItemAt: index)
        else { return nil }
        if isLineEnd, let end = text.content.lineEnd(at: position.offset) {
            return end.caret.offsetBy(dx: text.origin.x, dy: text.origin.y)
        }
        if let caret = text.content.caretRect(for: position.offset) { return caret.offsetBy(dx: text.origin.x, dy: text.origin.y) }
        let frame = layout.frame(forItemAt: index)
        return selectableLength(ofItemAt: index) == 0 ? CGRect(x: frame.minX, y: frame.minY, width: 2, height: frame.height) : nil
    }

    /// The text of an item where it is in the document.
    struct TextContent {
        let content: any SelectablePreparedItem
        /// Where its coordinates start, which is left of the item if the reader scrolled wide text sideways.
        let origin: CGPoint
        /// The part of the document that wide text scrolls in.
        let region: CGRect?

        func local(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - origin.x, y: point.y - origin.y) }
    }

    /// That of an item that is prepared.
    func textContent(ofItemAt index: Int) -> TextContent? {
        guard let entry = preparedCache[items[index].id], let content = entry.content as? any SelectablePreparedItem else { return nil }
        let origin = layout.frame(forItemAt: index).origin
        guard let region = entry.scrollableRegion else { return TextContent(content: content, origin: origin, region: nil) }
        // As far as it goes at this width.
        let scrollX = min(max(0, scrollableRegionOffsets[entry.itemID] ?? 0), max(0, region.contentWidth - region.frame.width))
        return TextContent(
            content: content, origin: CGPoint(x: origin.x - scrollX, y: origin.y),
            region: region.frame.offsetBy(dx: origin.x, dy: origin.y))
    }

    func isBefore(_ a: TextPosition, _ b: TextPosition) -> Bool? {
        guard let f = itemIndex.index(for: a.itemID), let s = itemIndex.index(for: b.itemID) else {
            return nil
        }
        return (f, a.offset) < (s, b.offset)
    }

    /// Selects every selectable item sharing the current selection anchor's
    /// ``DisplayItem/selectionGroupID``, falling back to ``selectAll()`` when no group is active.
    public func selectCurrentGroup() {
        guard let selection, let idx = itemIndex.index(for: selection.anchor.itemID),
            let groupID = items[idx].selectionGroupID
        else { return selectAll() }
        let isSelectableInGroup = {
            self.items[$0].selectionGroupID == groupID && self.isSelectable(at: $0)
        }
        guard let first = items.indices.first(where: isSelectableInGroup),
            let last = items.indices.last(where: isSelectableInGroup),
            let len = selectableLength(ofItemAt: last)
        else { return selectAll() }
        setSelection(
            DisplaySelection(
                anchor: TextPosition(itemID: itemIndex.ids[first], offset: 0),
                focus: TextPosition(itemID: itemIndex.ids[last], offset: len)))
    }

    /// Selects from ``firstTextPosition`` through ``lastTextPosition``.
    public func selectAll() {
        guard let first = firstTextPosition, let last = lastTextPosition else { return }
        setSelection(DisplaySelection(anchor: first, focus: last))
    }

    /// Returns the word selection covering `position` (expanded to grapheme cluster boundaries),
    /// or `nil` if the item is not selectable.
    public func wordRange(around position: TextPosition) -> DisplaySelection? {
        rangeAround(position) { string, offset in
            let para = string.paragraphRange(for: NSRange(location: offset, length: 0))
            #if os(macOS)
                let word = NSAttributedString(string: string.substring(with: para))
                    .doubleClick(at: offset - para.location)
                return TextLayoutEngine.clusterRange(
                    in: string, for: NSRange(location: para.location + word.location, length: word.length))
            #else
                var found: NSRange?
                string.enumerateSubstrings(in: para, options: [.byWords, .substringNotRequired]) {
                    _, r, _, stop in
                    if NSLocationInRange(offset, r) {
                        found = r
                        stop.pointee = true
                    }
                }
                return found.map { TextLayoutEngine.clusterRange(in: string, for: $0) }
                    ?? TextLayoutEngine.clusterRange(in: string, at: offset)
            #endif
        }
    }

    func characterRange(around position: TextPosition) -> DisplaySelection? {
        rangeAround(position) { TextLayoutEngine.clusterRange(in: $0, at: $1) }
    }

    /// With `includingBreak`, it goes on to the item's next paragraph, as a triple-click in a text view does.
    func paragraphRange(around position: TextPosition, includingBreak: Bool = false) -> DisplaySelection? {
        guard let i = itemIndex.index(for: position.itemID), let text = selectableText(ofItemAt: i)
        else { return nil }
        let ns = text as NSString
        var start = 0
        var end = 0
        var contentsEnd = 0
        ns.getParagraphStart(
            &start, end: &end, contentsEnd: &contentsEnd,
            for: NSRange(location: min(max(0, position.offset), ns.length), length: 0))
        return DisplaySelection(
            anchor: .init(itemID: position.itemID, offset: start),
            focus: .init(itemID: position.itemID, offset: includingBreak ? end : contentsEnd))
    }

    private func rangeAround(_ position: TextPosition, range: (NSString, Int) -> NSRange)
        -> DisplaySelection?
    {
        guard let i = itemIndex.index(for: position.itemID), let text = selectableText(ofItemAt: i)
        else { return nil }
        let ns = text as NSString
        guard ns.length > 0 else { return DisplaySelection(caret: position) }
        let r = range(ns, min(max(0, position.offset), ns.length - 1))
        return DisplaySelection(
            anchor: .init(itemID: position.itemID, offset: r.location),
            focus: .init(itemID: position.itemID, offset: NSMaxRange(r)))
    }

    /// Returns the plain selectable text for the item at `index`, preferring the up-to-date
    /// prepared item when cached and falling back to ``SelectableDisplayItem/selectableText(context:)``.
    public func selectableText(ofItemAt index: Int) -> String? {
        guard let item = items[index] as? any SelectableDisplayItem, item.isSelectable else { return nil }
        return currentSelectablePrepared(id: item.id, at: index)?.selectableString ?? item.selectableText(context: context)
    }

    /// Returns the UTF-16 selectable text length for the item at `index`, preferring the up-to-date
    /// prepared item when cached.
    public func selectableLength(ofItemAt index: Int) -> Int? {
        guard let item = items[index] as? any SelectableDisplayItem, item.isSelectable else { return nil }
        return currentSelectablePrepared(id: item.id, at: index)?.selectableLength
            ?? item.selectableUTF16Length(context: context)
    }

    func currentSelectablePrepared(id: String, at index: Int) -> (any SelectablePreparedItem)? {
        guard let entry = preparedCache[id], entry.key.contentVersion == itemVersions[index],
            entry.key.themeVersion == appearance.themeVersion
        else { return nil }
        return entry.content as? any SelectablePreparedItem
    }
}
