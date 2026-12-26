import AquaText
public import CoreGraphics
public import Foundation

#if os(macOS)
    import AppKit
#endif

extension DisplayController {
    /// Updates ``selection``, pauses offscreen backfill while a selection is active, and notifies
    /// the host to redraw selection highlights. An offset past either end of an item's text is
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
        if configuration.scrollBehavior.pinsToEnd, let newSelection, !newSelection.isEmpty,
            old.map({ $0.isEmpty || ($0.anchor != newSelection.anchor && dragAnchor == nil) }) ?? true
        {
            follow.note(.awayFromEnd)
            resetLiveScrollCredit()
        }
        host?.setNeedsSelectionDisplay()
        if (old != nil) != (selection != nil) { syncBackfillPause() }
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
    ///
    /// - Parameters:
    ///   - point: Hit point in document coordinates.
    ///   - scrollX: Closure returning the current horizontal scroll offset of a nested
    ///     ``DisplayScrollableRegion`` by item ID.
    public func textPosition(
        atDocumentPoint point: CGPoint, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> TextPosition? {
        nearestPosition(to: point, scrollX: scrollX) { $0.textOffset(closestTo: $1) }
    }

    /// The position of the character drawn at `point`, or nearest to it. ``textPosition(atDocumentPoint:scrollX:)``
    /// is after the character on its far half.
    func characterPosition(atDocumentPoint point: CGPoint, scrollX: (String) -> CGFloat = { _ in 0 }) -> TextPosition? {
        nearestPosition(to: point, scrollX: scrollX) { $0.characterOffset(at: $1) }
    }

    private func nearestPosition(
        to point: CGPoint, scrollX: (String) -> CGFloat, offset: (any SelectablePreparedItem, CGPoint) -> Int?
    ) -> TextPosition? {
        guard let index = layout.indexClosest(to: point) else { return nil }
        if isSelectable(at: index),
            let pos = position(inItemAt: index, point: point, scrollX: scrollX, offset: offset)
        {
            return pos
        }
        for above in stride(from: index - 1, through: 0, by: -1)
        where isSelectable(at: above) {
            if let len = selectableLength(ofItemAt: above) {
                return TextPosition(itemID: items[above].id, offset: len)
            }
        }
        for below in (index + 1)..<items.count where isSelectable(at: below) {
            return TextPosition(itemID: items[below].id, offset: 0)
        }
        return nil
    }

    func localPoint(
        for point: CGPoint, inItemAt index: Int, entry: PreparedEntry,
        scrollX: (String) -> CGFloat, strict: Bool
    ) -> CGPoint? {
        let frame = layout.frame(forItemAt: index)
        var local = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        if let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion,
            local.y >= region.frame.minY, local.y <= region.frame.maxY
        {
            if strict, local.x < region.frame.minX || local.x > region.frame.maxX { return nil }
            local.x += scrollX(items[index].id)
        }
        return local
    }

    private func position(
        inItemAt index: Int, point: CGPoint, scrollX: (String) -> CGFloat,
        offset: (any SelectablePreparedItem, CGPoint) -> Int? = { $0.textOffset(closestTo: $1) }
    ) -> TextPosition? {
        guard let entry = preparedCache[items[index].id],
            let s = entry.content as? any SelectablePreparedItem,
            let local = localPoint(
                for: point, inItemAt: index, entry: entry, scrollX: scrollX, strict: false),
            let offset = offset(s, local)
        else { return nil }
        return TextPosition(itemID: items[index].id, offset: offset)
    }

    /// Returns a ``TextPosition`` only when `point` falls directly over selectable glyphs or a
    /// segment's explicit `hitRect`, or `nil` in margins and non-selectable items.
    func strictTextPosition(
        atDocumentPoint point: CGPoint, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> TextPosition? {
        guard let i = layout.index(at: point),
            isSelectable(at: i), let entry = preparedCache[items[i].id],
            let s = entry.content as? any SelectablePreparedItem,
            let local = localPoint(
                for: point, inItemAt: i, entry: entry, scrollX: scrollX, strict: true),
            let offset = s.strictTextOffset(at: local)
        else { return nil }
        return TextPosition(itemID: items[i].id, offset: offset)
    }

    /// Returns the link URL at `point` in document coordinates, or `nil` if no link covers `point`.
    public func link(
        atDocumentPoint point: CGPoint, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> URL? {
        guard let i = layout.index(at: point),
            let entry = preparedCache[items[i].id],
            let s = entry.content as? any SelectablePreparedItem,
            let local = localPoint(
                for: point, inItemAt: i, entry: entry, scrollX: scrollX, strict: true)
        else { return nil }
        return s.link(at: local)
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

    var hasNonEmptySelection: Bool {
        orderedSelection().map { $0.start != $0.end } ?? false
    }

    /// Returns the selected UTF-16 range within the item at `index`, or `nil` if that item is not
    /// part of the current selection.
    public func selectedRange(inItemAt index: Int) -> Range<Int>? {
        guard selection != nil, isSelectable(at: index), let ends = orderedSelection(),
            (ends.start.index...ends.end.index).contains(index)
        else { return nil }
        let from = index == ends.start.index ? ends.start.offset : 0
        guard
            let to = index == ends.end.index ? ends.end.offset : selectableLength(ofItemAt: index),
            from < to
        else { return nil }
        return from..<to
    }

    /// Builds a ``DisplaySelectionContext`` snapshot for the current non-empty selection, or `nil`
    /// if nothing is selected.
    public func selectionContext() -> DisplaySelectionContext? {
        guard let selection, let ends = orderedSelection() else { return nil }
        let text = selectedText()
        guard !text.isEmpty else { return nil }
        var itemIDs: [String] = []
        var groupIDs: [String] = []
        var seenGroups: Set<String> = []
        var selGroups: [String] = []
        var seenSelGroups: Set<String> = []
        let first = ends.start.index
        let last = ends.end.index
        for i in first...last where isSelectable(at: i) {
            if i == first || i == last {
                let from = i == first ? ends.start.offset : 0
                guard let to = i == last ? ends.end.offset : selectableLength(ofItemAt: i),
                    from < to
                else { continue }
            } else if (selectableLength(ofItemAt: i) ?? 0) <= 0 {
                continue
            }
            let item = items[i]
            itemIDs.append(item.id)
            if seenGroups.insert(item.groupID).inserted { groupIDs.append(item.groupID) }
            if let sg = item.selectionGroupID, seenSelGroups.insert(sg).inserted {
                selGroups.append(sg)
            }
        }
        return DisplaySelectionContext(
            selectedText: text, selection: selection, itemIDs: itemIDs, groupIDs: groupIDs,
            selectionGroupIDs: selGroups)
    }

    /// The selected text as Copy puts it on the pasteboard: each item's
    /// ``SelectableDisplayItem/copiedText(_:of:context:)``, followed by its
    /// ``SelectableDisplayItem/copyBreak``, as Chrome copies blocks. An unexpanded placeholder
    /// copies as the items it expands into.
    public func selectedText() -> String {
        guard let ends = orderedSelection(), ends.start != ends.end else { return "" }
        let (first, last) = (ends.start.index, ends.end.index)
        let (startOffset, endOffset) = (ends.start.offset, ends.end.offset)
        let ctx = context
        let expandedCopies = mapPlaceholders(in: first...last) { i, placeholder in
            Self.copiedExpansion(
                of: placeholder, from: i == first ? startOffset : nil, to: i == last ? endOffset : nil,
                context: ctx)
        }
        var copied = CopiedText()
        for i in first...last {
            if !expandedCopies.isEmpty, let fragment = expandedCopies[i] {
                copied.append(fragment)
                continue
            }
            guard let item = items[i] as? any SelectableDisplayItem, item.isSelectable,
                let text = selectableText(of: item, at: i, context: ctx)
            else { continue }
            let count = text.utf16.count
            let lower = i == first ? min(max(0, startOffset), count) : 0
            let upper = i == last ? min(max(0, endOffset), count) : count
            guard lower <= upper else { continue }
            copied.append(item.copiedText(lower..<upper, of: text, context: ctx), breakAfter: item.copyBreak)
        }
        return copied.text
    }

    private static let parallelPlaceholderThreshold = 4

    private func mapPlaceholders<R: Sendable>(
        in range: ClosedRange<Int>, _ transform: @Sendable (Int, any ExpandableDisplayItem) -> R?
    ) -> [Int: R] {
        var placeholders: [(index: Int, item: any ExpandableDisplayItem)] = []
        for i in range {
            if let item = items[i] as? any ExpandableDisplayItem, isSelectable(item) { placeholders.append((i, item)) }
        }
        var byIndex: [Int: R] = [:]
        if placeholders.count >= Self.parallelPlaceholderThreshold {
            let results = concurrentMap(placeholders) { transform($0.index, $0.item) }
            for (placeholder, result) in zip(placeholders, results) { byIndex[placeholder.index] = result }
        } else {
            for placeholder in placeholders {
                byIndex[placeholder.index] = transform(placeholder.index, placeholder.item)
            }
        }
        return byIndex
    }

    /// Expands `placeholder` once and copies the selected portion of its children as they copy
    /// themselves, matching ``selectedText()`` after expansion.
    private nonisolated static func copiedExpansion(
        of placeholder: any ExpandableDisplayItem, from: Int?, to: Int?, context: DisplayContext
    ) -> CopiedText {
        let expanded = placeholder.expand(context: context)
        var copied = CopiedText()
        if from == nil, to == nil {
            for case let item as any SelectableDisplayItem in expanded where item.isSelectable {
                guard let part = item.selectableText(context: context) else { continue }
                let range = 0..<part.utf16.count
                copied.append(item.copiedText(range, of: part, context: context), breakAfter: item.copyBreak)
            }
            return copied
        }
        var parts: [(item: any SelectableDisplayItem, text: String, length: Int)] = []
        var total = 0
        for case let item as any SelectableDisplayItem in expanded where item.isSelectable {
            guard let part = item.selectableText(context: context) else { continue }
            let length = part.utf16.count
            if !parts.isEmpty { total += 1 }
            total += length
            parts.append((item, part, length))
        }
        let renderedLength =
            (placeholder as? any SelectableDisplayItem)?.selectableUTF16Length(context: context) ?? total
        let lower = from.map { $0 == renderedLength ? total : min(max(0, $0), total) } ?? 0
        let upper = to.map { $0 == renderedLength ? total : min(max(0, $0), total) } ?? total
        guard lower <= upper else { return copied }
        var start = 0
        for part in parts {
            let end = start + part.length
            if end >= lower, start <= upper {
                let selected = (max(lower, start) - start)..<(min(upper, end) - start)
                copied.append(
                    part.item.copiedText(selected, of: part.text, context: context),
                    breakAfter: part.item.copyBreak)
            }
            start = end + 1
        }
        return copied
    }

    /// The text between ordered positions `start` and `end` as positions count it: each item's
    /// selectable text, joined by `"\n"`. This is the document UIKit's text input reads; Copy uses
    /// ``selectedText()``.
    ///
    /// Works even across offscreen or unexpanded ``ExpandableDisplayItem`` entries, rendering
    /// several unexpanded placeholders in parallel.
    public func text(from start: TextPosition, to end: TextPosition) -> String {
        guard let first = itemIndex.index(for: start.itemID), let last = itemIndex.index(for: end.itemID),
            first <= last
        else { return "" }
        let ctx = context
        let preRendered = mapPlaceholders(in: first...last) { $1.renderedSelectableText(context: ctx) }
        var result = ""
        var hasPart = false
        for i in first...last {
            let source: SelectionSource
            if let rendered = preRendered[i] {
                source = SelectionSource(rendered: rendered, of: items[i], context: ctx)
            } else if let found = selectionSource(ofItemAt: i, rendersPlaceholder: false) {
                source = found
            } else {
                continue
            }
            if i > first, i < last {
                if hasPart { result += "\n" }
                result += source.text
                hasPart = true
                continue
            }
            guard let part = source.part(from: i == first ? start.offset : nil, to: i == last ? end.offset : nil)
            else { continue }
            if hasPart { result += "\n" }
            result += part
            hasPart = true
        }
        return result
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

        func utf8Offset(of offset: Int) -> Int {
            let utf16 = text.utf16
            let index = utf16.index(utf16.startIndex, offsetBy: clamped(offset, utf16.count))
            return text.utf8.distance(from: text.startIndex, to: index)
        }

        func utf16Offset(ofUTF8 byte: Int) -> Int {
            let index = text.utf8.index(text.startIndex, offsetBy: byte)
            if index == text.endIndex, let renderedLength { return renderedLength }
            return text.utf16.distance(from: text.startIndex, to: index)
        }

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

    func selectionSource(ofItemAt index: Int, rendersPlaceholder: Bool = true) -> SelectionSource? {
        if rendersPlaceholder, let placeholder = items[index] as? any ExpandableDisplayItem,
            let rendered = placeholder.renderedSelectableText(context: context)
        {
            return SelectionSource(rendered: rendered, of: items[index], context: context)
        }
        return selectableText(ofItemAt: index).map(SelectionSource.init(text:))
    }

    /// Position at offset `0` of the first selectable item in the layout, or `nil` if none exist.
    public var firstTextPosition: TextPosition? {
        (0..<items.count).first { isSelectable(at: $0) }.map {
            TextPosition(itemID: itemIndex.ids[$0], offset: 0)
        }
    }

    var lastTextPosition: TextPosition? {
        for i in stride(from: items.count - 1, through: 0, by: -1) where isSelectable(at: i) {
            if let len = selectableLength(ofItemAt: i) {
                return TextPosition(itemID: itemIndex.ids[i], offset: len)
            }
        }
        return nil
    }

    /// Moves `position` forward or backward by `delta` UTF-16 code units across item boundaries,
    /// counting 1 unit for each inter-item newline and snapping to grapheme cluster boundaries.
    ///
    /// Returns `nil` if the moved position falls before the first selectable item or past the last.
    public func position(from position: TextPosition, offset delta: Int) -> TextPosition? {
        guard var index = itemIndex.index(for: position.itemID) else { return nil }
        var start = clampedToText(position).offset
        var off = start + delta
        while true {
            guard let length = selectableLength(ofItemAt: index) else { return nil }
            let len = max(length, start)
            start = 0
            if off < 0 {
                guard
                    let prev = stride(from: index - 1, through: 0, by: -1).first(where: {
                        isSelectable(at: $0)
                    }),
                    let prevLen = selectableLength(ofItemAt: prev)
                else { return nil }
                off += prevLen + 1
                index = prev
            } else if off > len {
                guard
                    let next = ((index + 1)..<items.count).first(where: {
                        isSelectable(at: $0)
                    })
                else { return nil }
                off -= len + 1
                index = next
            } else {
                if delta != 0, off > 0, off < len, let text = selectableText(ofItemAt: index) {
                    let ns = text as NSString
                    if off < ns.length, !TextLayoutEngine.startsCluster(ns, at: off) {
                        let c = TextLayoutEngine.clusterRange(in: ns, at: off)
                        off = delta > 0 ? NSMaxRange(c) : c.location
                    }
                }
                return TextPosition(itemID: items[index].id, offset: off)
            }
        }
    }

    /// Moves `position` vertically by `lineOffset` visual lines while preserving the horizontal
    /// caret column across wrapped lines and adjacent selectable items.
    func positionVertically(
        from position: TextPosition, lineOffset: Int, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> TextPosition? {
        guard var current = itemIndex.index(for: position.itemID),
            let caret = caretRect(for: position, scrollX: scrollX)
        else { return nil }
        guard lineOffset != 0 else { return position }
        let (targetX, step) = (caret.minX, lineOffset > 0 ? 1 : -1)
        var remaining = abs(lineOffset)
        func colKey(_ s: TextSegment) -> CGFloat { s.hitRect?.minX ?? s.origin.x }

        /// The column of `segments` nearest item-local `x`, for items that set text in columns.
        func nearestColumn(to x: CGFloat, in segments: [TextSegment]) -> CGFloat? {
            func distance(_ segment: TextSegment) -> CGFloat {
                let box = segment.hitRect ?? CGRect(origin: segment.origin, size: segment.layout.size)
                return max(box.minX - x, 0, x - box.maxX)
            }
            // Where two columns touch, `x` is the start of the second, as for `CGRect.contains`.
            return segments.reversed().min { distance($0) < distance($1) }.map(colKey)
        }

        func itemLines(in idx: Int, matchingColumnX: CGFloat? = nil) -> [(
            segment: TextSegment, line: TextLine, midY: CGFloat
        )]? {
            guard let entry = preparedCache[items[idx].id],
                let s = entry.content as? any SelectablePreparedItem
            else { return nil }
            let frame = layout.frame(forItemAt: idx)
            let segs = s.textSegments
            let hasRegion =
                (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion != nil
            var activeCol = matchingColumnX
            if activeCol == nil, segs.count > 1 {
                let localX = targetX - frame.minX + (hasRegion ? scrollX(items[idx].id) : 0)
                activeCol = nearestColumn(to: localX, in: segs)
            }
            let out = segs.flatMap { seg -> [(TextSegment, TextLine, CGFloat)] in
                if let col = activeCol, segs.count > 1, abs(colKey(seg) - col) > 1 { return [] }
                return seg.layout.lines.map {
                    (seg, $0, frame.minY + seg.origin.y + $0.top + $0.height / 2)
                }
            }
            return out.isEmpty ? nil : out
        }

        let startCol = (preparedCache[items[current].id]?.content as? any SelectablePreparedItem)
            .flatMap { s -> CGFloat? in
                s.textSegments.count > 1
                    ? s.textSegments.first {
                        (position.offset >= $0.start && position.offset <= $0.end)
                    }.map(colKey) : nil
            }
        var lines = itemLines(in: current, matchingColumnX: startCol) ?? []
        // An item without text counts as one line.
        guard
            var lineIdx = lines.isEmpty
                ? 0
                : lines.lastIndex(where: {
                    position.offset >= $0.segment.start + $0.line.range.lowerBound
                        && position.offset <= $0.segment.start + $0.line.range.upperBound
                })
        else { return nil }

        while remaining > 0 {
            let avail = step > 0 ? max(0, lines.count - 1 - lineIdx) : lineIdx
            if remaining <= avail {
                lineIdx += step * remaining
                break
            }
            remaining -= avail + 1
            var next = current + step
            while items.indices.contains(next), !isSelectable(at: next) { next += step }
            guard items.indices.contains(next) else {
                let b = step < 0 ? firstTextPosition : lastTextPosition
                return b == position ? nil : b
            }
            let isEmpty = selectableLength(ofItemAt: next) == 0
            guard let nextLines = itemLines(in: next) ?? (isEmpty && remaining > 0 ? [] : nil) else {
                return TextPosition(
                    itemID: items[next].id,
                    offset: step < 0 ? (selectableLength(ofItemAt: next) ?? 0) : 0)
            }
            current = next
            lines = nextLines
            lineIdx = step > 0 ? 0 : max(0, nextLines.count - 1)
        }
        let target = lines[lineIdx]
        let found = self.position(
            inItemAt: current, point: CGPoint(x: targetX, y: target.midY), scrollX: scrollX)
        // The end of a wrapped line is the start of the next one, where its caret would be drawn.
        if let found, lines.indices.contains(lineIdx + 1), !target.line.range.isEmpty,
            found.offset == target.segment.start + target.line.range.upperBound,
            found.offset == lines[lineIdx + 1].segment.start + lines[lineIdx + 1].line.range.lowerBound
        {
            return self.position(from: found, offset: -1)
        }
        return found
    }

    /// Returns the UTF-16 range of the segment (or item) bounding `position`, used to keep word
    /// and sentence tokenization from bleeding across adjacent cells or items.
    func tokenBoundaryRange(for position: TextPosition) -> Range<Int>? {
        guard let i = itemIndex.index(for: position.itemID), isSelectable(at: i) else {
            return nil
        }
        if let segs = (preparedCache[position.itemID]?.content as? any SelectablePreparedItem)?
            .textSegments, segs.count > 1,
            let seg = segs.first(where: { position.offset >= $0.start && position.offset <= $0.end }
            )
        {
            return seg.start..<seg.end
        }
        return selectableLength(ofItemAt: i).map { 0..<$0 }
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
    public func selectionRects(
        from start: TextPosition, to end: TextPosition, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> [CGRect] {
        guard let first = itemIndex.index(for: start.itemID), let last = itemIndex.index(for: end.itemID),
            first <= last
        else { return [] }
        let startBound = (index: first, offset: start.offset)
        let endBound = (index: last, offset: end.offset)
        var result: [CGRect] = []
        for i in first...last where isSelectable(at: i) {
            result.append(
                contentsOf: selectionRects(
                    inItemAt: i, start: startBound, end: endBound, scrollX: scrollX))
        }
        return result
    }

    private func selectionRects(
        inItemAt index: Int, start: (index: Int, offset: Int), end: (index: Int, offset: Int),
        scrollX: (String) -> CGFloat
    ) -> [CGRect] {
        guard let (content, dx, region) = selectableContent(ofItemAt: index, scrollX: scrollX),
            let len = selectableLength(ofItemAt: index)
        else { return [] }
        let (from, to) = (
            index == start.index ? min(max(0, start.offset), len) : 0,
            index == end.index ? min(max(0, end.offset), len) : len
        )
        guard from < to else { return [] }
        let minY = layout.frame(forItemAt: index).minY
        var result: [CGRect] = []
        for rect in content.selectionRects(for: from..<to) {
            var shifted = rect.offsetBy(dx: dx, dy: minY)
            if let region {
                shifted = shifted.intersection(region)
                guard !shifted.isNull, shifted.width > 0 else { continue }
            }
            result.append(shifted)
        }
        return result
    }

    func hasSelectionRect(
        near point: CGPoint, tolerance: CGFloat = 2, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> Bool {
        guard let ends = orderedSelection(), ends.start != ends.end else { return false }
        let probe = CGRect(
            x: point.x - tolerance, y: point.y - tolerance,
            width: tolerance * 2, height: tolerance * 2)
        for i in layout.indices(overlapping: probe)
        where i >= ends.start.index && i <= ends.end.index && isSelectable(at: i) {
            if selectionRects(inItemAt: i, start: ends.start, end: ends.end, scrollX: scrollX)
                .contains(where: { $0.insetBy(dx: -tolerance, dy: -tolerance).contains(point) })
            {
                return true
            }
        }
        return false
    }

    func firstSelectionRect(scrollX: (String) -> CGFloat = { _ in 0 }) -> CGRect? {
        guard let ends = orderedSelection(), ends.start != ends.end else { return nil }
        for i in ends.start.index...ends.end.index where isSelectable(at: i) {
            if let rect = selectionRects(
                inItemAt: i, start: ends.start, end: ends.end, scrollX: scrollX
            ).first {
                return rect
            }
        }
        return nil
    }

    /// Returns coalesced column-width selection bands tagged with `isStart` and `isEnd` handle
    /// flags for UIKit's `UITextInput` selection rects.
    ///
    /// Bands break only at non-selectable items, so UIKit receives one rect per break rather than
    /// per line on giant selections. Pass `firstOnly: true` to stop at the first rectangle.
    ///
    /// On multi-column layouts (such as ``WaterfallLayout``), falls back to exact per-item
    /// ``selectionRects(from:to:scrollX:)``.
    func columnSelectionRects(
        from start: TextPosition, to end: TextPosition, scrollX: (String) -> CGFloat = { _ in 0 },
        firstOnly: Bool = false
    ) -> [(rect: CGRect, isStart: Bool, isEnd: Bool)] {
        guard let first = itemIndex.index(for: start.itemID), let last = itemIndex.index(for: end.itemID),
            first <= last
        else { return [] }
        let firstFrame = layout.frame(forItemAt: first)
        let lastFrame = layout.frame(forItemAt: last)
        let isSingleColumn = layout is ListLayout || first == last
        guard isSingleColumn else {
            if firstOnly {
                let startBound = (index: first, offset: start.offset)
                let endBound = (index: last, offset: end.offset)
                for i in first...last where isSelectable(at: i) {
                    if let rect = selectionRects(
                        inItemAt: i, start: startBound, end: endBound, scrollX: scrollX
                    ).first {
                        return [(rect: rect, isStart: i == first, isEnd: i == last)]
                    }
                }
                return []
            }
            let rects = selectionRects(from: start, to: end, scrollX: scrollX)
            let startLen = selectableLength(ofItemAt: first) ?? 0
            let hasStart =
                !selectionRects(
                    from: start, to: TextPosition(itemID: start.itemID, offset: startLen),
                    scrollX: scrollX
                ).isEmpty
            let hasEnd =
                !selectionRects(
                    from: TextPosition(itemID: end.itemID, offset: 0), to: end, scrollX: scrollX
                ).isEmpty
            return rects.enumerated().map { idx, rect in
                (
                    rect: rect, isStart: hasStart && idx == 0,
                    isEnd: hasEnd && idx == rects.count - 1
                )
            }
        }
        let (left, right) = (firstFrame.minX, firstFrame.maxX)
        func endpoint(
            _ p: TextPosition, ofItemAt index: Int
        ) -> (caret: CGRect, x: CGFloat, rtl: Bool, mixedLine: TextLayout.MixedLine?)? {
            guard let (content, dx, region) = selectableContent(ofItemAt: index, scrollX: scrollX),
                let caret = caretRect(at: p.offset, ofItemAt: index, in: content, dx: dx)
            else { return nil }
            let low = index == first ? start.offset : 0
            let line = content.mixedLine(at: p.offset, selected: low..<max(low, index == last ? end.offset : .max))
                .map { line in
                    let (low, high) = region.map { ($0.minX, $0.maxX) } ?? (left, right)
                    return line.shifted { min(max($0 + dx, low), high) }
                }
            return (caret, min(max(caret.minX, left), right), content.isRightToLeft(at: p.offset), line)
        }
        /// Highlights `band` for a selection that starts at `startX` or ends at `endX` on it. On a line
        /// that mixes directions, highlights the selected text where it is drawn, and the space from the
        /// line to the column's `edge`.
        func highlight(
            _ band: CGRect, _ line: TextLayout.MixedLine?, to edge: CGFloat? = nil, startX: CGFloat? = nil,
            endX: CGFloat? = nil
        ) -> [(rect: CGRect, isStart: Bool, isEnd: Bool)] {
            guard let line else { return [(band, startX != nil, endX != nil)] }
            var spans = line.highlight
            let (lineLeft, lineRight) = (line.extent.lowerBound, line.extent.upperBound)
            if edge == left { spans.append(min(left, lineLeft)...lineLeft) }
            if edge == right { spans.append(lineRight...max(lineRight, right)) }
            var pieces = spans.filter { $0.lowerBound < $0.upperBound }.map {
                CGRect(x: $0.lowerBound, y: band.minY, width: $0.upperBound - $0.lowerBound, height: band.height)
            }
            if pieces.isEmpty { pieces = [CGRect(x: startX ?? endX ?? band.minX, y: band.minY, width: 0, height: band.height)] }
            func nearest(_ x: CGFloat) -> Int? {
                func distance(_ i: Int) -> CGFloat { min(abs(pieces[i].minX - x), abs(pieces[i].maxX - x)) }
                return pieces.indices.min { distance($0) < distance($1) }
            }
            let (startPiece, endPiece) = (startX.flatMap(nearest), endX.flatMap(nearest))
            return pieces.indices.map { (pieces[$0], $0 == startPiece, $0 == endPiece) }
        }
        let (from, to) = (endpoint(start, ofItemAt: first), endpoint(end, ofItemAt: last))
        if let from, let to, abs(from.caret.minY - to.caret.minY) < 0.5 {
            let band = CGRect(
                x: min(from.x, to.x), y: from.caret.minY, width: abs(to.x - from.x), height: from.caret.height)
            let isOneLine = from.mixedLine?.range == to.mixedLine?.range
            return highlight(band, isOneLine ? from.mixedLine : nil, startX: from.x, endX: to.x)
        }
        var result: [(rect: CGRect, isStart: Bool, isEnd: Bool)] = []
        if let from {
            let (x0, x1) = from.rtl ? (left, from.x) : (from.x, right)
            result = highlight(
                CGRect(x: x0, y: from.caret.minY, width: x1 - x0, height: from.caret.height),
                from.mixedLine, to: from.rtl ? left : right, startX: from.x)
            if firstOnly { return result }
        }
        let bandsBottom = to?.caret.minY ?? lastFrame.maxY
        var top = from?.caret.maxY ?? firstFrame.minY
        func band(to bottom: CGFloat) {
            if bottom > top {
                result.append(
                    (
                        CGRect(x: left, y: top, width: right - left, height: bottom - top), false,
                        false
                    ))
            }
        }
        for i in first...last where !isSelectable(at: i) {
            let itemFrame = layout.frame(forItemAt: i)
            band(to: min(itemFrame.minY, bandsBottom))
            if firstOnly, !result.isEmpty { return result }
            top = max(top, itemFrame.maxY)
        }
        band(to: bandsBottom)
        if firstOnly, !result.isEmpty { return result }
        if let to {
            let (x0, x1) = to.rtl ? (to.x, right) : (left, to.x)
            result += highlight(
                CGRect(x: x0, y: to.caret.minY, width: x1 - x0, height: to.caret.height),
                to.mixedLine, to: to.rtl ? right : left, endX: to.x)
        }
        return result
    }

    /// Returns highlight rectangles in document coordinates for the current ``selection``, or an
    /// empty array when no selection is active.
    ///
    /// Pass `fullWidth: true` for coalesced column bands (used by iOS selection geometry).
    public func currentSelectionRects(
        scrollX: (String) -> CGFloat = { _ in 0 }, fullWidth: Bool = false
    ) -> [CGRect] {
        guard let sel = selection, !sel.isEmpty, let anchorFirst = isBefore(sel.anchor, sel.focus)
        else { return [] }
        let (start, end) = anchorFirst ? (sel.anchor, sel.focus) : (sel.focus, sel.anchor)
        return fullWidth
            ? columnSelectionRects(from: start, to: end, scrollX: scrollX).map(\.rect)
            : selectionRects(from: start, to: end, scrollX: scrollX)
    }

    /// Returns the caret rectangle in document coordinates for `position`, or `nil` if the item is
    /// not currently prepared or selectable. An item without text has one along its leading edge.
    public func caretRect(
        for position: TextPosition, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> CGRect? {
        guard let i = itemIndex.index(for: position.itemID),
            let (content, dx, _) = selectableContent(ofItemAt: i, scrollX: scrollX)
        else { return nil }
        return caretRect(at: position.offset, ofItemAt: i, in: content, dx: dx)
    }

    private func caretRect(
        at offset: Int, ofItemAt index: Int, in content: any SelectablePreparedItem, dx: CGFloat
    ) -> CGRect? {
        let frame = layout.frame(forItemAt: index)
        guard let local = content.caretRect(for: offset) else {
            return selectableLength(ofItemAt: index) == 0
                ? CGRect(x: frame.minX, y: frame.minY, width: 2, height: frame.height) : nil
        }
        return local.offsetBy(dx: dx, dy: frame.minY)
    }

    /// The prepared text of a selectable item, where its x-coordinates start in the document, and the
    /// region it scrolls in, if any.
    private func selectableContent(
        ofItemAt index: Int, scrollX: (String) -> CGFloat
    ) -> (content: any SelectablePreparedItem, dx: CGFloat, region: CGRect?)? {
        guard isSelectable(at: index), let entry = preparedCache[items[index].id],
            let content = entry.content as? any SelectablePreparedItem
        else { return nil }
        let frame = layout.frame(forItemAt: index)
        let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion?.frame
        return (
            content, frame.minX - (region != nil ? scrollX(entry.itemID) : 0),
            region?.offsetBy(dx: frame.minX, dy: frame.minY)
        )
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
        return selectableText(of: item, at: index, context: context)
    }

    private func selectableText(
        of item: any SelectableDisplayItem, at index: Int, context: DisplayContext
    ) -> String? {
        currentSelectablePrepared(id: item.id, at: index)?.selectableString ?? item.selectableText(context: context)
    }

    /// Returns the UTF-16 selectable text length for the item at `index`, preferring the up-to-date
    /// prepared item when cached.
    public func selectableLength(ofItemAt index: Int) -> Int? {
        guard let item = items[index] as? any SelectableDisplayItem, item.isSelectable else { return nil }
        return currentSelectablePrepared(id: item.id, at: index)?.selectableLength
            ?? item.selectableUTF16Length(context: context)
    }

    private func currentSelectablePrepared(id: String, at index: Int) -> (any SelectablePreparedItem)? {
        guard let entry = preparedCache[id], entry.key.contentVersion == itemVersions[index],
            entry.key.themeVersion == appearance.themeVersion
        else { return nil }
        return entry.content as? any SelectablePreparedItem
    }

    /// Resolved accessibility snapshot for one visible item, returned by ``accessibleItems(in:)``.
    public struct AccessibleItem {
        public let id: String
        public let index: Int
        public let frame: CGRect
        public let label: String
        public let role: DisplayAccessibilityDescriptor.Role
    }

    /// VoiceOver's items: those with `ids`, those in `visible` and a screen beyond either edge, and the nearest one
    /// before and after each however tall the items are, so moving to the next or previous element always
    /// finds the right one. Reaching an element scrolls it into view, which moves this window along.
    func accessibleItems(around visible: CGRect, and ids: [String] = []) -> [AccessibleItem] {
        let listed = Set(layout.indices(overlapping: visible.insetBy(dx: 0, dy: -visible.height)))
            .union(ids.compactMap { itemIndex.index(for: $0) })
        var found: [Int: AccessibleItem] = [:]
        for index in listed {
            found[index] = accessibleItem(at: index)
            for step in [-1, 1] where !listed.contains(index + step) {
                if let item = nearestAccessibleItem(from: index + step, step: step) { found[item.index] = item }
            }
        }
        return found.values.sorted { $0.index < $1.index }
    }

    /// Returns VoiceOver accessibility descriptors for items overlapping `rect` in document
    /// coordinates.
    public func accessibleItems(in rect: CGRect) -> [AccessibleItem] {
        layout.indices(overlapping: rect).compactMap(accessibleItem(at:))
    }

    /// The links in the text of the item at `index` in reading order, with their UTF-16 offsets in it. One with parts in
    /// other styles is one link.
    func links(inItemAt index: Int) -> [(range: Range<Int>, text: String, url: URL)] {
        guard let item = currentSelectablePrepared(id: items[index].id, at: index) else { return [] }
        var found: [(range: Range<Int>, text: String, url: URL)] = []
        for segment in item.textSegments where !segment.layout.links.isEmpty {
            var ranges: [(link: Int, range: Range<Int>)] = []
            for run in segment.layout.prepared.runs {
                guard let link = run.style.linkIndex, segment.layout.links.indices.contains(link) else { continue }
                if let last = ranges.last, last.link == link, last.range.upperBound == run.range.lowerBound {
                    ranges[ranges.count - 1].range = last.range.lowerBound..<run.range.upperBound
                } else {
                    ranges.append((link, run.range))
                }
            }
            let string = segment.layout.string as NSString
            for (link, range) in ranges {
                found.append(
                    (range.lowerBound + segment.start..<range.upperBound + segment.start,
                        string.substring(with: NSRange(range)), segment.layout.links[link]))
            }
        }
        return found
    }

    /// The parts of its lines that a link, or other text, covers, in document coordinates.
    func textRects(_ range: Range<Int>, inItem id: String, scrollX: (String) -> CGFloat) -> [CGRect] {
        guard let index = itemIndex.index(for: id) else { return [] }
        return selectionRects(
            inItemAt: index, start: (index, range.lowerBound), end: (index, range.upperBound), scrollX: scrollX)
    }

    private func nearestAccessibleItem(from start: Int, step: Int) -> AccessibleItem? {
        let end = step > 0 ? min(items.count, start + 64) : max(-1, start - 64)
        for i in stride(from: start, to: end, by: step) where items.indices.contains(i) {
            if let item = accessibleItem(at: i) { return item }
        }
        return nil
    }

    private func accessibleItem(at i: Int) -> AccessibleItem? {
        let item = items[i]
        let frame = layout.frame(forItemAt: i)
        if let d = (item as? any AccessibleDisplayItem)?.accessibilityDescriptor(context: context) {
            return AccessibleItem(id: item.id, index: i, frame: frame, label: d.label, role: d.role)
        }
        if let text = selectableText(ofItemAt: i), !text.isEmpty {
            return AccessibleItem(id: item.id, index: i, frame: frame, label: text, role: .staticText)
        }
        return nil
    }
}

private struct CopiedText: Sendable {
    private(set) var text = ""
    private var hasPart = false
    private var owesBlankLine = false

    mutating func append(_ part: String, breakAfter: CopyBreak) {
        append(part, nextOwesBlankLine: !part.isEmpty && breakAfter == .paragraph)
    }

    mutating func append(_ fragment: CopiedText) {
        guard fragment.hasPart else { return }
        append(fragment.text, nextOwesBlankLine: fragment.owesBlankLine)
    }

    private mutating func append(_ part: String, nextOwesBlankLine: Bool) {
        if hasPart {
            if text.utf8.last != UInt8(ascii: "\n") { text += "\n" }
            if owesBlankLine { text += "\n" }
        }
        text += part
        owesBlankLine = nextOwesBlankLine
        hasPart = true
    }
}
