import AquaText
import CoreGraphics

/// A rectangle of the highlight that UIKit draws, and the handles that are on it.
struct SelectionBand {
    var rect: CGRect
    var isStart = false
    var isEnd = false
    /// Whether the paragraph of its handle runs from right to left, so that the start is on the right.
    var isRightToLeft = false
}

extension DisplayController {
    /// One end of a selection, on the line that it highlights last or first.
    private struct SelectionEnd {
        /// As tall as the line.
        let caret: CGRect
        /// Where the highlight ends, inside the column.
        let x: CGFloat
        let isRightToLeft: Bool
        let mixedLine: TextLayout.MixedLine?
        /// The line break is selected too, which the space beside the line stands for.
        let hasLineBreak: Bool
    }

    /// The highlight from `start` to `end`, as wide as the column, with one band for all text between two items that
    /// can't be selected. So UIKit gets few, however much is selected. With `firstOnly`, it stops at the first.
    ///
    /// In more than one column (such as ``WaterfallLayout``), each line has its own.
    func columnSelectionRects(
        from start: TextPosition, to end: TextPosition, scrollX: (String) -> CGFloat = { _ in 0 },
        firstOnly: Bool = false
    ) -> [SelectionBand] {
        guard let first = itemIndex.index(for: start.itemID), let last = itemIndex.index(for: end.itemID),
            first <= last
        else { return [] }
        guard layout is ListLayout || first == last else {
            return lineSelectionBands(from: start, to: end, scrollX: scrollX)
        }
        let column = layout.frame(forItemAt: first)
        let from = selectionEnd(start, in: start.offset..<(first == last ? end.offset : .max), column: column, scrollX: scrollX)
        let to = selectionEnd(
            end, in: (first == last ? start.offset : 0)..<end.offset, column: column, isEnd: true, scrollX: scrollX)
        if let from, let to, abs(from.caret.minY - to.caret.minY) < 0.5 {
            let band = CGRect(
                x: min(from.x, to.x), y: from.caret.minY, width: abs(to.x - from.x), height: from.caret.height)
            // Two columns can be beside each other in an item.
            let line = from.mixedLine?.range == to.mixedLine?.range ? from.mixedLine : nil
            return bands(band, on: line, to: to.hasLineBreak ? [to.x] : [], startX: from.x, endX: to.x, isRightToLeft: from.isRightToLeft)
        }
        var result: [SelectionBand] = []
        if let from {
            let edge = from.isRightToLeft ? column.minX : column.maxX
            let band = CGRect(
                x: min(from.x, edge), y: from.caret.minY, width: abs(edge - from.x), height: from.caret.height)
            result = bands(band, on: from.mixedLine, to: [edge], startX: from.x, isRightToLeft: from.isRightToLeft)
        }
        let bottom = to?.caret.minY ?? layout.frame(forItemAt: last).maxY
        var top = from?.caret.maxY ?? column.minY
        func addBand(to bottom: CGFloat) {
            guard bottom > top else { return }
            result.append(SelectionBand(rect: CGRect(x: column.minX, y: top, width: column.width, height: bottom - top)))
        }
        if firstOnly, !result.isEmpty { return result }
        for index in first...last where !isSelectable(at: index) {
            let gap = layout.frame(forItemAt: index)
            addBand(to: min(gap.minY, bottom))
            if firstOnly, !result.isEmpty { return result }
            top = max(top, gap.maxY)
        }
        addBand(to: bottom)
        if let to {
            let edge = to.isRightToLeft ? column.maxX : column.minX
            let band = CGRect(x: min(to.x, edge), y: to.caret.minY, width: abs(edge - to.x), height: to.caret.height)
            result += bands(
                band, on: to.mixedLine, to: to.hasLineBreak ? [edge, to.x] : [edge], endX: to.x, isRightToLeft: to.isRightToLeft)
        }
        return result
    }

    /// The end of a selection at `position`, which has `selected` of that item's text.
    private func selectionEnd(
        _ position: TextPosition, in selected: Range<Int>, column: CGRect, isEnd: Bool = false,
        scrollX: (String) -> CGFloat
    ) -> SelectionEnd? {
        guard let index = itemIndex.index(for: position.itemID),
            let (content, dx, region) = selectableContent(ofItemAt: index, scrollX: scrollX),
            var caret = caretRect(at: position.offset, ofItemAt: index, in: content, dx: dx)
        else { return nil }
        var (offset, hasLineBreak) = (position.offset, false)
        // Where a line starts, nothing on it is selected, and the selection ends on the line before.
        if isEnd, !selected.isEmpty, let end = content.lineEnd(at: offset) {
            offset -= 1
            caret = end.caret.offsetBy(dx: dx, dy: layout.frame(forItemAt: index).minY)
            hasLineBreak = end.hasLineBreak
        }
        let isRightToLeft = content.isRightToLeft(at: offset)
        let x = hasLineBreak ? (isRightToLeft ? column.minX : column.maxX) : min(max(caret.minX, column.minX), column.maxX)
        let shown = region ?? column
        return SelectionEnd(
            caret: caret, x: x, isRightToLeft: isRightToLeft,
            mixedLine: content.mixedLine(at: offset, selected: selected)?.shifted {
                min(max($0 + dx, shown.minX), shown.maxX)
            },
            hasLineBreak: hasLineBreak)
    }

    /// `band` for a selection that starts at `startX` or ends at `endX` on it. On a line that mixes directions, the
    /// selected text where it is drawn, and the space from the line to `edges` of the column.
    private func bands(
        _ band: CGRect, on line: TextLayout.MixedLine?, to edges: [CGFloat], startX: CGFloat? = nil, endX: CGFloat? = nil,
        isRightToLeft: Bool
    ) -> [SelectionBand] {
        guard let line else {
            return [SelectionBand(rect: band, isStart: startX != nil, isEnd: endX != nil, isRightToLeft: isRightToLeft)]
        }
        let (left, right) = (line.extent.lowerBound, line.extent.upperBound)
        let spans =
            line.highlight
            + edges.map { $0 < right ? min($0, left)...left : right...$0 }
        var bands = spans.filter { $0.lowerBound < $0.upperBound }.map {
            SelectionBand(
                rect: CGRect(x: $0.lowerBound, y: band.minY, width: $0.upperBound - $0.lowerBound, height: band.height),
                isRightToLeft: isRightToLeft)
        }
        if bands.isEmpty {
            let caret = CGRect(x: startX ?? endX ?? band.minX, y: band.minY, width: 0, height: band.height)
            bands = [SelectionBand(rect: caret, isRightToLeft: isRightToLeft)]
        }
        func nearest(_ x: CGFloat) -> Int? {
            func distance(_ index: Int) -> CGFloat { min(abs(bands[index].rect.minX - x), abs(bands[index].rect.maxX - x)) }
            return bands.indices.min { distance($0) < distance($1) }
        }
        let (start, last) = (startX.flatMap(nearest), endX.flatMap(nearest))
        if let start { bands[start].isStart = true }
        if let last { bands[last].isEnd = true }
        return bands
    }

    /// Each line's highlight, with handles only on ends that are laid out.
    private func lineSelectionBands(
        from start: TextPosition, to end: TextPosition, scrollX: (String) -> CGFloat
    ) -> [SelectionBand] {
        var bands = selectionRects(from: start, to: end, scrollX: scrollX).map { SelectionBand(rect: $0) }
        guard !bands.isEmpty else { return [] }
        if caretRect(for: start, scrollX: scrollX) != nil {
            bands[0].isStart = true
            bands[0].isRightToLeft = isRightToLeft(at: start)
        }
        if caretRect(for: end, scrollX: scrollX) != nil {
            bands[bands.count - 1].isEnd = true
            bands[bands.count - 1].isRightToLeft = isRightToLeft(at: end)
        }
        return bands
    }

    /// Whether the paragraph at `position` runs from right to left.
    func isRightToLeft(at position: TextPosition) -> Bool {
        itemIndex.index(for: position.itemID).flatMap { selectableContent(ofItemAt: $0, scrollX: { _ in 0 }) }?
            .content.isRightToLeft(at: position.offset) ?? false
    }
}
