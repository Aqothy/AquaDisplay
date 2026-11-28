import CoreGraphics
import Foundation

extension CanvasController {
    public func setSelection(_ newSelection: CanvasSelection?) {
        guard newSelection != selection else { return }
        let hadSelection = selection != nil
        selection = newSelection
        host?.setNeedsSelectionDisplay()
        if hadSelection != (selection != nil) {
            syncBackfillPause()
        }
    }

    public func textPosition(
        atDocumentPoint point: CGPoint, columnX: CGFloat, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> TextPosition? {
        let y = min(max(0, point.y), layout.totalHeight - 1)
        guard let index = layout.index(at: y) else { return nil }
        if isItemSelectable(items[index]),
            let position = position(inItemAt: index, point: point, columnX: columnX, scrollX: scrollX)
        {
            return position
        }
        var above = index - 1
        while above >= 0 {
            if isItemSelectable(items[above]), let length = selectableLength(ofItemAt: above) {
                return TextPosition(itemID: items[above].id, offset: length)
            }
            above -= 1
        }
        var below = index + 1
        while below < items.count {
            if isItemSelectable(items[below]) { return TextPosition(itemID: items[below].id, offset: 0) }
            below += 1
        }
        return nil
    }

    private func position(
        inItemAt index: Int, point: CGPoint, columnX: CGFloat, scrollX: (String) -> CGFloat
    ) -> TextPosition? {
        guard let entry = preparedItems[items[index].id],
            let selectable = entry.content as? any SelectablePreparedItem
        else { return nil }
        var local = CGPoint(x: point.x - columnX, y: point.y - layout.offset(at: index))
        if let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion,
            local.y >= region.frame.minY
        {
            local.x += scrollX(items[index].id)
        }
        guard let offset = selectable.textOffset(closestTo: local) else { return nil }
        return TextPosition(itemID: items[index].id, offset: offset)
    }

    private func strictLocalPoint(
        for point: CGPoint, inItemAt index: Int, entry: PreparedEntry, columnX: CGFloat, scrollX: (String) -> CGFloat
    ) -> CGPoint? {
        var local = CGPoint(x: point.x - columnX, y: point.y - layout.offset(at: index))
        if let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion,
            local.y >= region.frame.minY
        {
            guard local.x >= region.frame.minX, local.x <= region.frame.maxX else { return nil }
            local.x += scrollX(items[index].id)
        }
        return local
    }

    public func strictTextPosition(
        atDocumentPoint point: CGPoint, columnX: CGFloat, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> TextPosition? {
        guard point.y >= 0, point.y < layout.totalHeight, let index = layout.index(at: point.y),
            isItemSelectable(items[index]), let entry = preparedItems[items[index].id],
            let selectable = entry.content as? any SelectablePreparedItem,
            let local = strictLocalPoint(for: point, inItemAt: index, entry: entry, columnX: columnX, scrollX: scrollX),
            let offset = selectable.strictTextOffset(at: local)
        else { return nil }
        return TextPosition(itemID: items[index].id, offset: offset)
    }

    public func link(
        atDocumentPoint point: CGPoint, columnX: CGFloat, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> URL? {
        guard point.y >= 0, let index = layout.index(at: point.y), let entry = preparedItems[items[index].id],
            let selectable = entry.content as? any SelectablePreparedItem,
            let local = strictLocalPoint(for: point, inItemAt: index, entry: entry, columnX: columnX, scrollX: scrollX)
        else { return nil }
        return selectable.link(at: local)
    }

    public func itemID(atDocumentPoint point: CGPoint, columnX: CGFloat) -> (id: String, localPoint: CGPoint)? {
        guard point.y >= 0, point.x >= columnX, point.x <= columnX + columnWidth,
            let index = layout.index(at: point.y)
        else { return nil }
        let local = CGPoint(x: point.x - columnX, y: point.y - layout.offset(at: index))
        return (items[index].id, local)
    }

    // MARK: Ranges

    public func orderedSelection() -> (start: (index: Int, offset: Int), end: (index: Int, offset: Int))? {
        guard let selection, let anchor = layout.index(for: selection.anchor.itemID),
            let focus = layout.index(for: selection.focus.itemID)
        else { return nil }
        let a = (index: anchor, offset: selection.anchor.offset)
        let b = (index: focus, offset: selection.focus.offset)
        return (a.index, a.offset) <= (b.index, b.offset) ? (a, b) : (b, a)
    }

    public var hasValidSelection: Bool {
        guard let ends = orderedSelection() else { return false }
        return ends.start.index != ends.end.index || ends.start.offset != ends.end.offset
    }

    public func selectedRange(inItemAt index: Int) -> Range<Int>? {
        guard selection != nil, isItemSelectable(items[index]), let ends = orderedSelection(),
            index >= ends.start.index, index <= ends.end.index
        else { return nil }
        let from = index == ends.start.index ? ends.start.offset : 0
        let to: Int
        if index == ends.end.index {
            to = ends.end.offset
        } else {
            guard let length = selectableLength(ofItemAt: index) else { return nil }
            to = length
        }
        return from < to ? from..<to : nil
    }

    public func selectionContext() -> CanvasSelectionContext? {
        guard let selection, let ends = orderedSelection() else { return nil }
        let text = selectedText()
        guard !text.isEmpty else { return nil }
        var itemIDs: [String] = []
        var groupIDs: [String] = []
        var seenGroups: Set<String> = []
        var selectionGroupIDs: [String] = []
        var seenSelectionGroups: Set<String> = []
        for index in ends.start.index...ends.end.index where selectedRange(inItemAt: index) != nil {
            let item = items[index]
            itemIDs.append(item.id)
            if seenGroups.insert(item.groupID).inserted {
                groupIDs.append(item.groupID)
            }
            if let sg = item.selectionGroupID, seenSelectionGroups.insert(sg).inserted {
                selectionGroupIDs.append(sg)
            }
        }
        return CanvasSelectionContext(
            selectedText: text, selection: selection, itemIDs: itemIDs, groupIDs: groupIDs,
            selectionGroupIDs: selectionGroupIDs)
    }

    public func selectedText() -> String {
        guard let selection, let anchorFirst = isBefore(selection.anchor, selection.focus) else { return "" }
        return anchorFirst
            ? text(from: selection.anchor, to: selection.focus) : text(from: selection.focus, to: selection.anchor)
    }

    public func text(from start: TextPosition, to end: TextPosition) -> String {
        guard let first = layout.index(for: start.itemID), let last = layout.index(for: end.itemID), first <= last
        else { return "" }
        var result = ""
        var hasPart = false
        for index in first...last {
            let item = items[index]
            guard isItemSelectable(item) else { continue }
            let text: String
            let from: Int
            let to: Int
            if let expandable = item as? any ExpandableCanvasItem,
                let rendered = expandable.renderedSelectableText(style: style)
            {
                text = rendered
                let renderedCount = text.utf16.count
                let sourceCount = (item as? any SelectableCanvasItem)?.selectableUTF16Length(style: style) ?? renderedCount
                from = index == first ? min(start.offset, renderedCount) : 0
                to = index == last ? (end.offset >= sourceCount ? renderedCount : min(end.offset, renderedCount)) : renderedCount
            } else {
                guard let itemText = selectableText(ofItemAt: index) else { continue }
                text = itemText
                let count = text.utf16.count
                from = index == first ? min(start.offset, count) : 0
                to = index == last ? min(end.offset, count) : count
            }
            guard from <= to else { continue }
            let utf16 = text.utf16
            let lower = utf16.index(utf16.startIndex, offsetBy: from)
            let upper = utf16.index(utf16.startIndex, offsetBy: to)
            if hasPart { result += "\n" }
            result += text[lower..<upper]
            hasPart = true
        }
        return result
    }

    // MARK: Positions as one text

    public var firstTextPosition: TextPosition? {
        items.firstIndex(where: isItemSelectable).map { TextPosition(itemID: items[$0].id, offset: 0) }
    }

    public var lastTextPosition: TextPosition? {
        guard let index = items.lastIndex(where: isItemSelectable), let length = selectableLength(ofItemAt: index)
        else { return nil }
        return TextPosition(itemID: items[index].id, offset: length)
    }

    public func position(from position: TextPosition, offset: Int) -> TextPosition? {
        guard var index = layout.index(for: position.itemID) else { return nil }
        let direction = offset
        var offset = position.offset + offset
        while true {
            guard let length = selectableLength(ofItemAt: index) else { return nil }
            if offset < 0 {
                guard let previous = items[..<index].lastIndex(where: isItemSelectable),
                    let previousLength = selectableLength(ofItemAt: previous)
                else { return nil }
                offset += previousLength + 1
                index = previous
            } else if offset > length {
                guard let next = items[(index + 1)...].firstIndex(where: isItemSelectable) else { return nil }
                offset -= length + 1
                index = next
            } else {
                if direction != 0, offset > 0, offset < length, let text = selectableText(ofItemAt: index) {
                    let ns = text as NSString
                    if !TextLayoutEngine.startsCluster(ns, at: offset) {
                        let cluster = TextLayoutEngine.clusterRange(in: ns, at: offset)
                        offset = direction > 0 ? NSMaxRange(cluster) : cluster.location
                    }
                }
                return TextPosition(itemID: items[index].id, offset: offset)
            }
        }
    }

    public func positionVertically(
        from position: TextPosition, lineOffset: Int, columnX: CGFloat, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> TextPosition? {
        guard var itemIndex = layout.index(for: position.itemID),
            let caret = caretRect(for: position, columnX: columnX, scrollX: scrollX)
        else { return nil }
        guard lineOffset != 0 else { return position }
        let targetX = caret.minX
        var remaining = abs(lineOffset)
        let step = lineOffset > 0 ? 1 : -1

        func columnKey(of segment: TextSegment) -> CGFloat {
            segment.hitRect?.minX ?? segment.origin.x
        }

        func itemLines(
            in itemIndex: Int, matchingColumnX: CGFloat? = nil
        ) -> [(segment: TextSegment, line: TextLine, top: CGFloat, bottom: CGFloat)]? {
            guard let entry = preparedItems[items[itemIndex].id],
                let selectable = entry.content as? any SelectablePreparedItem
            else { return nil }
            let itemTop = layout.offset(at: itemIndex)
            let segments = selectable.textSegments
            let hasRegion = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion != nil
            let activeColumnX: CGFloat?
            if let matchingColumnX {
                activeColumnX = matchingColumnX
            } else if segments.count > 1 {
                let localX = targetX - columnX + (hasRegion ? scrollX(items[itemIndex].id) : 0)
                activeColumnX = segments.min { a, b in
                    let aDist = a.hitRect.map { localX < $0.minX ? $0.minX - localX : (localX > $0.maxX ? localX - $0.maxX : 0) }
                        ?? abs(a.origin.x - localX)
                    let bDist = b.hitRect.map { localX < $0.minX ? $0.minX - localX : (localX > $0.maxX ? localX - $0.maxX : 0) }
                        ?? abs(b.origin.x - localX)
                    return aDist < bDist
                }.map(columnKey(of:))
            } else {
                activeColumnX = nil
            }
            var result: [(TextSegment, TextLine, CGFloat, CGFloat)] = []
            for segment in segments {
                if let colX = activeColumnX, segments.count > 1, abs(columnKey(of: segment) - colX) > 1 {
                    continue
                }
                for line in segment.layout.lines {
                    let top = itemTop + segment.origin.y + line.top
                    result.append((segment, line, top, top + line.height))
                }
            }
            return result.isEmpty ? nil : result
        }

        let currentColumnX: CGFloat? = {
            guard let selectable = preparedItems[items[itemIndex].id]?.content as? any SelectablePreparedItem else {
                return nil
            }
            let segments = selectable.textSegments
            guard segments.count > 1,
                let seg = segments.first(where: { position.offset >= $0.start && position.offset <= $0.end })
            else { return nil }
            return columnKey(of: seg)
        }()

        guard var currentLines = itemLines(in: itemIndex, matchingColumnX: currentColumnX),
            var lineIdx = currentLines.lastIndex(where: {
                position.offset >= $0.segment.start + $0.line.range.lowerBound
                    && position.offset <= $0.segment.start + $0.line.range.upperBound
            })
        else { return nil }

        while remaining > 0 {
            let count = currentLines.count
            let avail = step > 0 ? (count - 1 - lineIdx) : lineIdx
            if remaining <= avail {
                lineIdx += step * remaining
                remaining = 0
            } else {
                remaining -= avail + 1
                var nextItem = itemIndex + step
                while items.indices.contains(nextItem), !isItemSelectable(items[nextItem]) { nextItem += step }
                guard items.indices.contains(nextItem) else {
                    let boundary = step < 0 ? firstTextPosition : lastTextPosition
                    return boundary == position ? nil : boundary
                }
                guard let nextLines = itemLines(in: nextItem) else {
                    let length = selectableLength(ofItemAt: nextItem) ?? 0
                    return TextPosition(itemID: items[nextItem].id, offset: step < 0 ? length : 0)
                }
                itemIndex = nextItem
                currentLines = nextLines
                lineIdx = step > 0 ? 0 : nextLines.count - 1
            }
        }

        let chosen = currentLines[lineIdx]
        let docPoint = CGPoint(x: targetX, y: (chosen.top + chosen.bottom) / 2)
        return self.position(inItemAt: itemIndex, point: docPoint, columnX: columnX, scrollX: scrollX)
    }

    public func tokenBoundaryRange(for position: TextPosition) -> Range<Int>? {
        guard let index = layout.index(for: position.itemID), isItemSelectable(items[index]) else { return nil }
        if let selectable = preparedItems[position.itemID]?.content as? any SelectablePreparedItem {
            let segments = selectable.textSegments
            if segments.count > 1,
                let segment = segments.first(where: { position.offset >= $0.start && position.offset <= $0.end })
            {
                return segment.start..<segment.end
            }
        }
        guard let length = selectableLength(ofItemAt: index) else { return nil }
        return 0..<length
    }

    public func offset(from a: TextPosition, to b: TextPosition) -> Int {
        guard let first = layout.index(for: a.itemID), let second = layout.index(for: b.itemID) else { return 0 }
        if first == second { return b.offset - a.offset }
        if second < first { return -offset(from: b, to: a) }
        let startTail = (selectableLength(ofItemAt: first) ?? 0) - a.offset
        let middle = layout.selectableSpan(in: (first + 1)..<second)
        return startTail + middle + 1 + b.offset
    }

    // isStart/isEnd are set strictly on the endpoint items so off-screen endpoints never attach
    // UIKit grab handles to mid-selection visible items.
    public func taggedSelectionRects(
        from start: TextPosition, to end: TextPosition, columnX: CGFloat, scrollX: (String) -> CGFloat
    ) -> [(rect: CGRect, isStart: Bool, isEnd: Bool)] {
        guard let first = layout.index(for: start.itemID), let last = layout.index(for: end.itemID), first <= last
        else { return [] }

        var result: [(rect: CGRect, isStart: Bool, isEnd: Bool)] = []
        for index in first...last where isItemSelectable(items[index]) {
            guard let entry = preparedItems[items[index].id],
                let selectable = entry.content as? any SelectablePreparedItem,
                let length = selectableLength(ofItemAt: index)
            else { continue }
            let top = layout.offset(at: index)
            let region = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion
            let clip = region.map { $0.frame.offsetBy(dx: columnX, dy: top) }
            let from = index == first ? min(start.offset, length) : 0
            let to = index == last ? min(end.offset, length) : length
            guard from < to else {
                if first < last {
                    let isStartEndpoint = index == first
                    let endpoint = isStartEndpoint ? start : end
                    if isStartEndpoint || index == last,
                        let caret = caretRect(for: endpoint, columnX: columnX, scrollX: scrollX)
                    {
                        let handleRect = CGRect(x: caret.minX, y: caret.minY, width: 0, height: caret.height)
                        if clip.map({ handleRect.minX >= $0.minX && handleRect.minX <= $0.maxX }) ?? true {
                            result.append((rect: handleRect, isStart: isStartEndpoint, isEnd: !isStartEndpoint))
                        }
                    }
                }
                continue
            }
            let dx = columnX - (region != nil ? scrollX(items[index].id) : 0)
            var itemRects: [CGRect] = []
            for rect in selectable.selectionRects(for: from..<to) {
                var shifted = rect.offsetBy(dx: dx, dy: top)
                if let clip {
                    shifted = shifted.intersection(clip)
                    guard !shifted.isNull, shifted.width > 0 else { continue }
                }
                itemRects.append(shifted)
            }
            for (rectIndex, rect) in itemRects.enumerated() {
                result.append((
                    rect: rect,
                    isStart: index == first && rectIndex == 0,
                    isEnd: index == last && rectIndex == itemRects.count - 1
                ))
            }
        }
        return result
    }

    // Full-width column bands broken only at non-selectable items so UIKit receives O(breaks) rects
    // instead of one rect per line on giant selections.
    public func columnSelectionRects(
        from start: TextPosition, to end: TextPosition, columnX: CGFloat, scrollX: (String) -> CGFloat
    ) -> [(rect: CGRect, isStart: Bool, isEnd: Bool)] {
        guard let first = layout.index(for: start.itemID), let last = layout.index(for: end.itemID), first <= last
        else { return [] }
        let left = columnX
        let right = columnX + columnWidth
        func endpoint(_ position: TextPosition) -> (caret: CGRect, x: CGFloat, isRightToLeft: Bool)? {
            guard let caret = caretRect(for: position, columnX: columnX, scrollX: scrollX),
                let selectable = preparedItems[position.itemID]?.content as? any SelectablePreparedItem
            else { return nil }
            return (caret, min(max(caret.minX, left), right), selectable.isRightToLeft(at: position.offset))
        }
        let from = endpoint(start)
        let to = endpoint(end)
        if let from, let to, abs(from.caret.minY - to.caret.minY) < 0.5 {
            let rect = CGRect(
                x: min(from.x, to.x), y: from.caret.minY, width: abs(to.x - from.x), height: from.caret.height)
            return [(rect, true, true)]
        }
        var result: [(rect: CGRect, isStart: Bool, isEnd: Bool)] = []
        if let from {
            let x0 = from.isRightToLeft ? left : from.x
            let x1 = from.isRightToLeft ? from.x : right
            result.append((CGRect(x: x0, y: from.caret.minY, width: x1 - x0, height: from.caret.height), true, false))
        }
        let bandsBottom = to?.caret.minY ?? layout.offset(at: last) + layout.height(at: last)
        var top = from?.caret.maxY ?? layout.offset(at: first)
        func band(to bottom: CGFloat) {
            guard bottom > top else { return }
            result.append((CGRect(x: left, y: top, width: right - left, height: bottom - top), false, false))
        }
        for index in first...last where !isItemSelectable(items[index]) {
            let itemTop = layout.offset(at: index)
            band(to: min(itemTop, bandsBottom))
            top = max(top, itemTop + layout.height(at: index))
        }
        band(to: bandsBottom)
        if let to {
            let x0 = to.isRightToLeft ? to.x : left
            let x1 = to.isRightToLeft ? right : to.x
            result.append((CGRect(x: x0, y: to.caret.minY, width: x1 - x0, height: to.caret.height), false, true))
        }
        return result
    }

    public func selectionRects(
        from start: TextPosition, to end: TextPosition, columnX: CGFloat, scrollX: (String) -> CGFloat
    ) -> [CGRect] {
        taggedSelectionRects(from: start, to: end, columnX: columnX, scrollX: scrollX).map(\.rect)
    }

    public func currentSelectionRects(
        columnX: CGFloat, scrollX: (String) -> CGFloat, fullWidth: Bool = false
    ) -> [CGRect] {
        guard let selection, !selection.isEmpty, let anchorFirst = isBefore(selection.anchor, selection.focus) else {
            return []
        }
        let start = anchorFirst ? selection.anchor : selection.focus
        let end = anchorFirst ? selection.focus : selection.anchor
        guard fullWidth else { return selectionRects(from: start, to: end, columnX: columnX, scrollX: scrollX) }
        return columnSelectionRects(from: start, to: end, columnX: columnX, scrollX: scrollX).map(\.rect)
    }

    public func caretRect(
        for position: TextPosition, columnX: CGFloat, scrollX: (String) -> CGFloat = { _ in 0 }
    ) -> CGRect? {
        guard let index = layout.index(for: position.itemID), let entry = preparedItems[position.itemID],
            let selectable = entry.content as? any SelectablePreparedItem,
            let local = selectable.caretRect(for: position.offset)
        else { return nil }
        let hasRegion = (entry.content as? any ScrollableRegionPreparedItem)?.scrollableRegion != nil
        let dx = columnX - (hasRegion ? scrollX(position.itemID) : 0)
        return local.offsetBy(dx: dx, dy: layout.offset(at: index))
    }

    public func isBefore(_ a: TextPosition, _ b: TextPosition) -> Bool? {
        guard let first = layout.index(for: a.itemID), let second = layout.index(for: b.itemID) else { return nil }
        return (first, a.offset) < (second, b.offset)
    }

    // MARK: Granularity

    public func selectCurrentGroup() {
        guard let selection, let anchorIdx = layout.index(for: selection.anchor.itemID),
            items.indices.contains(anchorIdx), let groupID = items[anchorIdx].selectionGroupID,
            let first = items.firstIndex(where: { $0.selectionGroupID == groupID && isItemSelectable($0) }),
            let last = items.lastIndex(where: { $0.selectionGroupID == groupID && isItemSelectable($0) }),
            let length = selectableLength(ofItemAt: last)
        else { return selectAll() }
        setSelection(
            CanvasSelection(
                anchor: TextPosition(itemID: items[first].id, offset: 0),
                focus: TextPosition(itemID: items[last].id, offset: length)))
    }

    public func selectAll() {
        guard let first = items.firstIndex(where: isItemSelectable),
            let last = items.lastIndex(where: isItemSelectable), let length = selectableLength(ofItemAt: last)
        else { return }
        setSelection(
            CanvasSelection(
                anchor: TextPosition(itemID: items[first].id, offset: 0),
                focus: TextPosition(itemID: items[last].id, offset: length)))
    }

    public func wordRange(around position: TextPosition) -> CanvasSelection? {
        guard let index = layout.index(for: position.itemID), let text = selectableText(ofItemAt: index) else {
            return nil
        }
        let string = text as NSString
        guard string.length > 0 else { return CanvasSelection(caret: position) }
        let offset = min(position.offset, string.length - 1)
        var found: NSRange?
        let paragraph = string.paragraphRange(for: NSRange(location: offset, length: 0))
        string.enumerateSubstrings(in: paragraph, options: [.byWords, .substringNotRequired]) { _, range, _, stop in
            if NSLocationInRange(offset, range) {
                found = range
                stop.pointee = true
            }
        }
        let range = found.map { TextLayoutEngine.clusterRange(in: string, for: $0) }
            ?? TextLayoutEngine.clusterRange(in: string, at: offset)
        return CanvasSelection(
            anchor: TextPosition(itemID: position.itemID, offset: range.location),
            focus: TextPosition(itemID: position.itemID, offset: NSMaxRange(range)))
    }

    public func characterRange(around position: TextPosition) -> CanvasSelection? {
        guard let index = layout.index(for: position.itemID), let text = selectableText(ofItemAt: index) else {
            return nil
        }
        let string = text as NSString
        guard string.length > 0 else { return CanvasSelection(caret: position) }
        let offset = min(position.offset, string.length - 1)
        let range = TextLayoutEngine.clusterRange(in: string, at: offset)
        return CanvasSelection(
            anchor: TextPosition(itemID: position.itemID, offset: range.location),
            focus: TextPosition(itemID: position.itemID, offset: NSMaxRange(range)))
    }

    public func paragraphRange(around position: TextPosition) -> CanvasSelection? {
        guard let index = layout.index(for: position.itemID), let text = selectableText(ofItemAt: index) else {
            return nil
        }
        let string = text as NSString
        var range = string.paragraphRange(for: NSRange(location: min(position.offset, string.length), length: 0))
        while range.length > 0, string.character(at: NSMaxRange(range) - 1) == 0x0A { range.length -= 1 }
        return CanvasSelection(
            anchor: TextPosition(itemID: position.itemID, offset: range.location),
            focus: TextPosition(itemID: position.itemID, offset: NSMaxRange(range)))
    }

    // MARK: Item text

    public func selectableText(ofItemAt index: Int) -> String? {
        let item = items[index]
        guard let selectable = item as? any SelectableCanvasItem, selectable.isSelectable else { return nil }
        if let entry = preparedItems[item.id], entry.key.contentVersion == itemVersions[index],
            let preparedSelectable = entry.content as? any SelectablePreparedItem
        {
            return preparedSelectable.selectableString
        }
        return selectable.selectableText(style: style)
    }

    public func selectableLength(ofItemAt index: Int) -> Int? {
        let item = items[index]
        guard let selectable = item as? any SelectableCanvasItem, selectable.isSelectable else { return nil }
        if let entry = preparedItems[item.id], entry.key.contentVersion == itemVersions[index],
            let preparedSelectable = entry.content as? any SelectablePreparedItem
        {
            return preparedSelectable.selectableLength
        }
        return selectable.selectableUTF16Length(style: style)
    }
}

extension CanvasController {
    public struct AccessibleItem {
        public let id: String
        public let index: Int
        public let frame: CGRect
        public let label: String
        public let role: CanvasAccessibilityDescriptor.Role
    }

    public func accessibleItems(minY: CGFloat, maxY: CGFloat, columnX: CGFloat) -> [AccessibleItem] {
        guard let range = layout.indices(overlapping: max(0, minY), maxY) else { return [] }
        var result: [AccessibleItem] = []
        for index in range {
            let item = items[index]
            let (top, height) = layout.span(at: index)
            let frame = CGRect(x: columnX, y: top, width: columnWidth, height: height)
            if let accessible = item as? any AccessibleCanvasItem,
                let descriptor = accessible.accessibilityDescriptor(style: style)
            {
                result.append(
                    AccessibleItem(
                        id: item.id, index: index, frame: frame, label: descriptor.label, role: descriptor.role))
            } else if let text = selectableText(ofItemAt: index), !text.isEmpty {
                result.append(
                    AccessibleItem(id: item.id, index: index, frame: frame, label: text, role: .staticText))
            }
        }
        return result
    }
}
