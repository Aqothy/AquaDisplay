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
    func columnSelectionRects(
        from start: TextPosition, to end: TextPosition,
        firstOnly: Bool = false
    ) -> [SelectionBand] {
        guard let first = itemIndex.index(for: start.itemID), let last = itemIndex.index(for: end.itemID),
            first <= last
        else { return [] }
        let column = layout.frame(forItemAt: first)
        let from = selectionEnd(start, in: start.offset..<(first == last ? end.offset : .max), column: column)
        let to = selectionEnd(
            end, in: (first == last ? start.offset : 0)..<end.offset, column: column, isEnd: true)
        if let from, let to, abs(from.caret.minY - to.caret.minY) < 0.5 {
            let band = CGRect(
                x: min(from.x, to.x), y: from.caret.minY, width: abs(to.x - from.x), height: from.caret.height)
            // Two columns can be beside each other in an item.
            let line = from.mixedLine?.range == to.mixedLine?.range ? from.mixedLine : nil
            return bands(band, on: line, to: to.hasLineBreak ? [to.x] : [], startX: from.x, endX: to.x, isRightToLeft: from.isRightToLeft)
        }
        // UIKit would put a handle that has no place, as its item isn't laid out, on all of the first or last band.
        let ending = layout.frame(forItemAt: last)
        var result = [SelectionBand(rect: CGRect(origin: column.origin, size: .zero), isStart: true)]
        if let from {
            let edge = from.isRightToLeft ? column.minX : column.maxX
            let band = CGRect(
                x: min(from.x, edge), y: from.caret.minY, width: abs(edge - from.x), height: from.caret.height)
            result = bands(band, on: from.mixedLine, to: [edge], startX: from.x, isRightToLeft: from.isRightToLeft)
        }
        let bottom = to?.caret.minY ?? ending.maxY
        var top = from?.caret.maxY ?? column.minY
        func addBand(to bottom: CGFloat) {
            guard bottom > top else { return }
            result.append(SelectionBand(rect: CGRect(x: column.minX, y: top, width: column.width, height: bottom - top)))
        }
        if firstOnly { return from == nil ? [SelectionBand(rect: column, isStart: true)] : result }
        for index in first...last where !isSelectable(at: index) {
            let gap = layout.frame(forItemAt: index)
            addBand(to: min(gap.minY, bottom))
            top = max(top, gap.maxY)
        }
        addBand(to: bottom)
        if let to {
            let edge = to.isRightToLeft ? column.maxX : column.minX
            let band = CGRect(x: min(to.x, edge), y: to.caret.minY, width: abs(edge - to.x), height: to.caret.height)
            result += bands(
                band, on: to.mixedLine, to: to.hasLineBreak ? [edge, to.x] : [edge], endX: to.x, isRightToLeft: to.isRightToLeft)
        } else {
            result.append(SelectionBand(rect: CGRect(x: ending.maxX, y: ending.maxY, width: 0, height: 0), isEnd: true))
        }
        return result
    }

    /// The end of a selection at `position`, which has `selected` of that item's text.
    private func selectionEnd(
        _ position: TextPosition, in selected: Range<Int>, column: CGRect, isEnd: Bool = false
    ) -> SelectionEnd? {
        guard let index = itemIndex.index(for: position.itemID),
            let text = textContent(ofItemAt: index), var caret = caretRect(for: position)
        else { return nil }
        var (offset, hasLineBreak) = (position.offset, false)
        // Where a line starts, nothing on it is selected, and the selection ends on the line before.
        if isEnd, !selected.isEmpty, let end = text.content.lineEnd(at: offset) {
            offset -= 1
            caret = end.caret.offsetBy(dx: text.origin.x, dy: text.origin.y)
            hasLineBreak = end.hasLineBreak
        }
        let isRightToLeft = text.content.isRightToLeft(at: offset)
        let x = hasLineBreak ? (isRightToLeft ? column.minX : column.maxX) : min(max(caret.minX, column.minX), column.maxX)
        let shown = text.region ?? column
        return SelectionEnd(
            caret: caret, x: x, isRightToLeft: isRightToLeft,
            mixedLine: text.content.mixedLine(at: offset, selected: selected)?.shifted {
                min(max($0 + text.origin.x, shown.minX), shown.maxX)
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

    /// Whether the paragraph at `position` runs from right to left.
    func isRightToLeft(at position: TextPosition) -> Bool {
        itemIndex.index(for: position.itemID).flatMap(textContent)?
            .content.isRightToLeft(at: position.offset) ?? false
    }
}
