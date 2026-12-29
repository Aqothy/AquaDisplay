public import CoreGraphics
import CoreText
public import Foundation
import Synchronization

/// On-demand Core Text shaping results for a single ``TextLine``, cached in an LRU table.
struct ShapedLineInfo: Sendable {
    /// A visual glyph run within a shaped line, ordered visually from left to right.
    struct Run: Sendable {
        /// UTF-16 range in ``PreparedText/text``.
        let range: Range<Int>
        let linkIndex: Int?
        let isRightToLeft: Bool
        /// Where it is drawn, in layout coordinates.
        let left: CGFloat
        let right: CGFloat
    }

    /// Caret x-positions in layout coordinates for every line-local UTF-16 offset (`0...line.range.count`).
    let caretOffsets: [CGFloat]
    let runs: [Run]
    let hasComplexBiDi: Bool

    /// Where `offset` is in `run`. At the run's ends, the text beside it can put the same offset elsewhere on the line.
    func caretX(_ offset: Int, in run: Run, lineStart: Int) -> CGFloat {
        if offset == run.range.lowerBound { return run.isRightToLeft ? run.right : run.left }
        if offset == run.range.upperBound { return run.isRightToLeft ? run.left : run.right }
        return caretOffsets[offset - lineStart]
    }
}

/// An immutable laid-out block of text fitted to a specific column width.
///
/// `TextLayout` owns the line array and bounding size produced by ``PreparedText/fit(width:expectedLineCount:)``.
/// All coordinates are top-down in points (origin at top-left, y increasing downward), and all
/// character indices and ranges are UTF-16 code unit offsets into ``string``.
///
/// Shaping of individual lines for caret geometry, selection rectangles, and links happens lazily
/// on demand and is shared across layouts in a bounded LRU cache.
public struct TextLayout: Sendable {
    private static let lineCountHeadroom = 1.05
    private static let maxPerLineSelectionRects = 512
    // A divisor, not a fraction: `1.0 / 3` differs by 1 ulp from `/ 3`.
    private static let lineBreakSelectionDivisor: CGFloat = 3
    private static let selectionGapTolerance: CGFloat = 4
    private static let selectionMergeTolerance: CGFloat = 0.5

    // Shared bounded LRU cache across all TextLayouts (zero per-layout heap allocation).
    final class ShapedLineCache: Sendable {
        private static let maxLines = 64
        private static let maxCaretOffsets = 1 << 20
        struct Key: Hashable {
            let preparedID: UInt64
            let widthBits: UInt64
            let lineIndex: Int
        }
        struct State {
            var entries: [Key: ShapedLineInfo] = [:]
            var order: [Key] = []
            var caretCount = 0
            mutating func touch(_ key: Key) {
                guard order.last != key else { return }
                if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
                order.append(key)
            }
        }
        static let shared = ShapedLineCache()
        let state = Mutex<State>(State())

        func info(for key: Key) -> ShapedLineInfo? {
            state.withLock { s in
                guard let info = s.entries[key] else { return nil }
                s.touch(key)
                return info
            }
        }

        func insert(_ info: ShapedLineInfo, for key: Key) {
            state.withLock { s in
                if let old = s.entries.updateValue(info, forKey: key) {
                    s.caretCount -= old.caretOffsets.count
                }
                s.touch(key)
                s.caretCount += info.caretOffsets.count
                while s.order.count > Self.maxLines || (s.caretCount > Self.maxCaretOffsets && s.order.count > 1) {
                    s.caretCount -=
                        s.entries.removeValue(forKey: s.order.removeFirst())?.caretOffsets.count
                        ?? 0
                }
            }
        }
    }

    public let prepared: PreparedText
    public let availableWidth: CGFloat
    /// Tight bounding size of ``lines``, rounded up to whole points.
    public let size: CGSize
    public let lines: [TextLine]
    public let isTruncated: Bool

    init(
        prepared: PreparedText, availableWidth: CGFloat, size: CGSize, lines: [TextLine],
        isTruncated: Bool = false
    ) {
        self.prepared = prepared
        self.availableWidth = availableWidth
        self.size = size
        self.lines = lines
        self.isTruncated = isTruncated
    }

    public var string: String { prepared.text }
    public var links: [URL] { prepared.links }
    /// Approximate heap memory retained by ``prepared`` plus ``lines``, in bytes.
    public var retainedBytes: Int {
        prepared.retainedBytes + lines.capacity * MemoryLayout<TextLine>.stride
    }
    public static let empty = TextLayout(
        prepared: .empty, availableWidth: 0, size: .zero, lines: [])

    /// Refits this layout to a new column width without re-measuring ``prepared``.
    ///
    /// Returns `self` unchanged if `width == availableWidth`. Non-wrapping, non-truncated layouts
    /// with `.natural` or `.leading` alignment reuse the existing ``lines`` array directly.
    public func resized(toWidth width: CGFloat) -> TextLayout {
        if width == availableWidth { return self }
        if !prepared.options.wraps && prepared.options.maximumNumberOfLines == 0
            && prepared.paragraphs.allSatisfy({
                $0.styled.alignment == .natural || $0.styled.alignment == .leading
            })
        {
            return TextLayout(
                prepared: prepared, availableWidth: width, size: size, lines: lines,
                isTruncated: isTruncated)
        }
        let expected: Int
        if TextLayoutEngine.hasFiniteWidth(availableWidth), width > 0 {
            let scaled =
                (Double(lines.count) * Double(availableWidth) / Double(width) * Self.lineCountHeadroom).rounded(.up)
            expected = Int(max(0, min(scaled, Double(prepared.length + 1))))
        } else {
            expected = lines.count
        }
        return prepared.fit(width: width, expectedLineCount: expected)
    }

    /// Returns the half-open index range of ``lines`` overlapping the vertical interval `minY..<maxY`.
    public func lineIndices(overlapping minY: CGFloat, _ maxY: CGFloat) -> Range<Int> {
        let low = firstLine { $0.bottom > minY }
        var end = low
        while end < lines.count, lines[end].top < maxY { end += 1 }
        return low..<end
    }

    func shapedLine(at index: Int) -> ShapedLineInfo {
        let key = ShapedLineCache.Key(
            preparedID: prepared.cacheID, widthBits: Double(availableWidth).bitPattern,
            lineIndex: index)
        if let cached = ShapedLineCache.shared.info(for: key) { return cached }
        let line = lines[index]
        var shaper = LineShaper(index..<(index + 1), of: self)
        let (ctLine, origin) = shaper.shape(line, includeStyleIndex: true, includeLineBreak: false)
        let ctRuns = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []
        let lineComplexBiDi = line.bidiIsRTL || ctRuns.contains(where: TextLayoutEngine.needsCoreTextCarets)
        // A copy, as reading single characters of a long Swift string is slow.
        let string = (prepared.text as NSString).substring(with: NSRange(line.range)) as NSString
        var carets = TextLayoutEngine.caretOffsets(
            of: ctLine, range: (line.range.lowerBound - origin)..<(line.range.upperBound - origin), string: string,
            indent: line.x, width: line.width, isRTL: line.bidiIsRTL)
        var runInfos: [ShapedLineInfo.Run] = []
        runInfos.reserveCapacity(ctRuns.count)
        // Trailing whitespace is left of a right-to-left line.
        var left = TextLayoutEngine.visualStartX(of: ctLine, lineX: line.x, isRTL: line.bidiIsRTL)
        for run in ctRuns where CTRunGetGlyphCount(run) > 0 {
            let right = left + CGFloat(CTRunGetTypographicBounds(run, CFRange(), nil, nil, nil))
            defer { left = right }
            let styleIdx =
                ((CTRunGetAttributes(run) as NSDictionary)[StyledText.styleKey.rawValue]
                as? NSNumber)?.intValue
            let linkIndex = styleIdx.flatMap { prepared.runs[$0].style.linkIndex }
            let sr = CTRunGetStringRange(run)
            let start = min(max(line.range.lowerBound, origin + sr.location), line.range.upperBound)
            let end = min(max(start, origin + sr.location + sr.length), line.range.upperBound)
            runInfos.append(
                .init(
                    range: start..<end,
                    linkIndex: linkIndex,
                    isRightToLeft: CTRunGetStatus(run).contains(.rightToLeft), left: left, right: right))
        }
        if line.bidiIsRTL || runInfos.contains(where: \.isRightToLeft) { placeCarets(&carets, betweenRuns: runInfos, of: line, string) }
        let info = ShapedLineInfo(caretOffsets: carets, runs: runInfos, hasComplexBiDi: lineComplexBiDi)
        ShapedLineCache.shared.insert(info, for: key)
        return info
    }

    /// Where two runs meet that differ in direction, one offset has two places. As in a text view, its caret goes with
    /// the text in the paragraph's direction. A number in Hebrew has that direction too in an English paragraph, but
    /// what isn't inside other text goes first. The line's ends are the paragraph's own.
    private func placeCarets(
        _ carets: inout [CGFloat], betweenRuns runs: [ShapedLineInfo.Run], of line: TextLine, _ string: NSString
    ) {
        guard let first = runs.first, let last = runs.last else { return }
        let isRTL = line.bidiIsRTL
        func place(_ offset: Int, at x: CGFloat) {
            let position = offset - line.range.lowerBound
            guard position == string.length || TextLayoutEngine.startsCluster(string, at: position) else { return }
            // All of a character has its caret.
            var next = position
            repeat {
                carets[next] = x
                next += 1
            } while next < string.length && !TextLayoutEngine.startsCluster(string, at: next)
        }
        func isInParagraphOrder(_ index: Int) -> Bool {
            let (before, after) = isRTL ? (runs[(index + 1)...], runs[..<index]) : (runs[..<index], runs[(index + 1)...])
            return before.allSatisfy { $0.range.upperBound <= runs[index].range.lowerBound }
                && after.allSatisfy { $0.range.lowerBound >= runs[index].range.upperBound }
        }
        let ranks = runs.indices.map { runs[$0].isRightToLeft != isRTL ? 0 : isInParagraphOrder($0) ? 2 : 1 }
        let (start, end) = isRTL ? (last.right, first.left) : (first.left, last.right)
        for rank in 0...2 {
            for (run, itsRank) in zip(runs, ranks) where itsRank == rank {
                place(run.range.lowerBound, at: run.isRightToLeft ? run.right : run.left)
                place(run.range.upperBound, at: run.isRightToLeft ? run.left : run.right)
            }
            if rank == 0 { place(line.range.lowerBound, at: start) }
        }
        // The line break is after the text, wherever that ends.
        for offset in line.range.reversed() where TextLayoutEngine.endsLine(string.character(at: offset - line.range.lowerBound)) {
            place(offset, at: end)
        }
        carets[carets.count - 1] = end
    }

    /// Computes inline background, underline, and strikethrough decorations for the line at `index`.
    ///
    /// Returns an empty array without calling Core Text when `lines[index].hasInlineDecorations`
    /// is `false`.
    public func decorations(forLineAt index: Int) -> [TextDecoration] {
        let line = lines[index]
        guard line.hasInlineDecorations else { return [] }
        var shaper = LineShaper(index..<(index + 1), of: self)
        let ctLine = shaper.shape(line, includeStyleIndex: true).line
        var result: [TextDecoration] = []
        TextRenderer.appendInlineDecorations(
            of: ctLine, runs: prepared.runs,
            lineX: line.x, baseline: line.baseline, isRTL: line.bidiIsRTL, into: &result)
        return result
    }

    /// Inline decorations across every line in the layout.
    public var decorations: [TextDecoration] {
        guard lines.contains(where: \.hasInlineDecorations) else { return [] }
        return lines.indices.flatMap { decorations(forLineAt: $0) }
    }

    private func firstLine(where predicate: (TextLine) -> Bool) -> Int {
        var low = 0
        var high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if predicate(lines[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}

extension TextLayout {
    /// Total UTF-16 code unit count of the backing string.
    public var length: Int { prepared.length }

    /// Returns the index of the line nearest vertically to `y`, or `nil` if the layout has no lines.
    ///
    /// Points inside the gap between two lines snap to whichever line edge is closer.
    public func lineIndex(nearestY y: CGFloat) -> Int? {
        guard !lines.isEmpty else { return nil }
        let low = firstLine { $0.bottom > y }
        if low >= lines.count { return lines.count - 1 }
        if low > 0, y < lines[low].top {
            return y < (lines[low - 1].bottom + lines[low].top) / 2 ? low - 1 : low
        }
        return low
    }

    /// Returns the index of the line containing `offset` (clamped to `0...length`), or `nil` if
    /// the layout is empty.
    public func lineIndex(forUTF16Offset offset: Int) -> Int? {
        guard !lines.isEmpty else { return nil }
        let clamped = min(max(0, offset), length)
        let next = firstLine { $0.range.lowerBound > clamped }
        return max(0, next - 1)
    }

    /// Hit-tests `point` (in layout coordinates) and returns the nearest UTF-16 caret offset.
    ///
    /// Points above `y == 0` clamp to `0`, and points at or below `size.height` clamp to ``length``.
    /// On lines ending with a hard newline, the returned offset stops before the newline so
    /// clicking past the end of a line places the caret at the line end rather than the next line.
    public func offset(closestTo point: CGPoint) -> Int {
        guard let index = lineIndex(nearestY: point.y) else { return 0 }
        if point.y < 0 { return 0 }
        if point.y >= size.height, index == lines.count - 1 { return length }
        let line = lines[index]

        if let byteRange = line.fastASCIIByteRange,
            let adv = prepared.codeFontTable?.uniformASCIIAdvance
        {
            let contentLen = byteRange.count
            guard contentLen > 0 else { return line.range.lowerBound }
            let dx = point.x - line.x
            let localOffset: Int
            if !line.hasTabs {
                let raw = (dx / adv).rounded()
                if !raw.isFinite || raw <= 0 {
                    localOffset = raw.isInfinite && raw > 0 ? contentLen : 0
                } else {
                    localOffset = Int(min(Double(contentLen), raw))
                }
            } else if !dx.isFinite {
                localOffset = dx > 0 ? contentLen : 0
            } else {
                let tab = prepared.codeTabInterval
                localOffset =
                    prepared.text.utf8.withContiguousStorageIfAvailable { s -> Int in
                        var curX: CGFloat = 0
                        for idx in byteRange {
                            let nextX =
                                s[idx] == 0x09
                                ? FontWidthTable.nextTabX(after: curX, tabInterval: tab)
                                : curX + adv
                            if dx < (curX + nextX) / 2 { return idx - byteRange.lowerBound }
                            curX = nextX
                        }
                        return contentLen
                    } ?? contentLen
            }
            return line.range.lowerBound + localOffset
        }

        let shaped = shapedLine(at: index)
        let carets = shaped.caretOffsets
        let best: Int
        if !shaped.hasComplexBiDi {
            var low = 0
            var high = carets.count
            while low < high {
                let mid = (low + high) / 2
                if carets[mid] < point.x { low = mid + 1 } else { high = mid }
            }
            var idx =
                if low == 0 {
                    0
                } else if low >= carets.count {
                    carets.count - 1
                } else {
                    abs(carets[low - 1] - point.x) <= abs(carets[low] - point.x) ? low - 1 : low
                }
            while idx > 0, carets[idx - 1] == carets[idx] { idx -= 1 }
            best = idx
        } else {
            // Where two carets share a place, the one in the text under the point.
            let run = shaped.runs.first { $0.left <= point.x && point.x < $0.right }
            func distance(_ index: Int) -> CGFloat {
                let isUnderPoint = run.map { ($0.range.lowerBound...$0.range.upperBound).contains(line.range.lowerBound + index) } ?? true
                return abs(carets[index] - point.x) + (isUnderPoint ? 0 : 0.01)
            }
            best = carets.indices.min { distance($0) < distance($1) } ?? 0
        }
        let offset = line.range.lowerBound + best
        if line.endsWithNewline, offset >= line.range.upperBound - 1 {
            var contentEnd = line.range.upperBound - 1
            if contentEnd > line.range.lowerBound {
                let ns = prepared.text as NSString
                if ns.character(at: contentEnd) == 0x0A, ns.character(at: contentEnd - 1) == 0x0D {
                    contentEnd -= 1
                }
            }
            if offset > contentEnd { return contentEnd }
        }
        return offset
    }

    /// The offset of the character drawn at `point`, or nearest to it on its line.
    ///
    /// On a character's far half, ``offset(closestTo:)`` is after it, which can be on the next line or,
    /// where the direction changes, elsewhere on this one.
    package func characterOffset(at point: CGPoint) -> Int {
        let caret = min(offset(closestTo: point), max(0, length - 1))
        guard point.y >= 0, point.y < size.height, let index = lineIndex(nearestY: point.y) else { return caret }
        let (line, start) = (lines[index], lines[index].range.lowerBound)
        guard line.fastASCIIByteRange == nil, !line.range.isEmpty else {
            let isPast = caret == line.range.upperBound || caretX(forLocalOffset: caret - start, inLineAt: index) > point.x
            return isPast && caret > start ? caret - 1 : caret
        }
        let shaped = shapedLine(at: index)
        var (first, found) = (start, min(caret, line.range.upperBound - 1))
        if shaped.hasComplexBiDi {
            if let run = shaped.runs.first(where: { $0.left <= point.x && point.x < $0.right }) {
                first = run.range.lowerBound
                for offset in run.range {
                    let x = shaped.caretX(offset, in: run, lineStart: start)
                    let next = shaped.caretX(offset + 1, in: run, lineStart: start)
                    if min(x, next) <= point.x, point.x < max(x, next) { found = offset }
                }
            }
        } else {
            let x = max(point.x, shaped.caretOffsets[0])
            var (low, high) = (1, line.range.count)
            while low < high {
                let middle = (low + high) / 2
                if shaped.caretOffsets[middle] <= x { low = middle + 1 } else { high = middle }
            }
            found = start + low - 1
        }
        // An invisible character shares the place of the one before it.
        let string = prepared.text as NSString
        while found > first, case let unit = string.character(at: found), FontWidthTable.isTrailingIgnorable(unit),
            !TextLayoutEngine.endsLine(unit)
        {
            found -= 1
        }
        return found
    }

    func caretX(forLocalOffset localOffset: Int, inLineAt index: Int) -> CGFloat {
        let line = lines[index]
        if let byteRange = line.fastASCIIByteRange,
            let adv = prepared.codeFontTable?.uniformASCIIAdvance
        {
            let clamped = min(max(0, localOffset), byteRange.count)
            if !line.hasTabs { return line.x + CGFloat(clamped) * adv }
            let tab = prepared.codeTabInterval
            if let fastX = prepared.text.utf8.withContiguousStorageIfAvailable({ s -> CGFloat in
                var x: CGFloat = 0
                for idx in byteRange.prefix(clamped) {
                    x =
                        s[idx] == 0x09
                        ? FontWidthTable.nextTabX(after: x, tabInterval: tab)
                        : x + adv
                }
                return line.x + x
            }) {
                return fastX
            }
        }
        let carets = shapedLine(at: index).caretOffsets
        return carets[min(max(0, localOffset), carets.count - 1)]
    }

    /// Returns a 2 pt wide vertical caret rectangle at `utf16Offset`, or `nil` if the layout is empty.
    public func caretRect(for utf16Offset: Int) -> CGRect? {
        guard let index = lineIndex(forUTF16Offset: utf16Offset) else { return nil }
        let line = lines[index]
        let x = caretX(
            forLocalOffset: min(max(0, utf16Offset), length) - line.range.lowerBound,
            inLineAt: index)
        return CGRect(x: x, y: line.top, width: 2, height: line.height)
    }

    /// The caret after the line before `utf16Offset`, if a line starts there: the two share an offset.
    package func lineEnd(at utf16Offset: Int) -> (caret: CGRect, hasLineBreak: Bool)? {
        guard let index = lineIndex(forUTF16Offset: utf16Offset), index > 0, lines[index].range.lowerBound == utf16Offset
        else { return nil }
        let line = lines[index - 1]
        let x = caretX(forLocalOffset: line.range.count, inLineAt: index - 1)
        return (CGRect(x: x, y: line.top, width: 2, height: line.height), line.endsWithNewline)
    }

    /// Returns whether the line containing `utf16Offset` has a right-to-left base direction, or
    /// `nil` if the layout is empty.
    public func isRightToLeft(at utf16Offset: Int) -> Bool? {
        lineIndex(forUTF16Offset: utf16Offset).map { lines[$0].bidiIsRTL }
    }

    /// A line with text that runs against its paragraph's direction, where selected text isn't all on the
    /// side of a caret that the paragraph's direction suggests.
    package struct MixedLine {
        /// The line's offsets, without a line break at its end.
        package let range: Range<Int>
        /// The horizontal extent of the line and its highlight.
        package let extent: ClosedRange<CGFloat>
        /// The parts of the line that a selection highlights.
        package let highlight: [ClosedRange<CGFloat>]

        package func shifted(by offset: Int = 0, x: (CGFloat) -> CGFloat) -> MixedLine {
            MixedLine(
                range: (range.lowerBound + offset)..<(range.upperBound + offset),
                extent: x(extent.lowerBound)...x(extent.upperBound),
                highlight: highlight.map { x($0.lowerBound)...x($0.upperBound) })
        }
    }

    /// The line at `utf16Offset` with `selected` highlighted, or `nil` if all its text runs in
    /// its paragraph's direction.
    package func mixedLine(at utf16Offset: Int, selected: Range<Int>) -> MixedLine? {
        guard let index = lineIndex(forUTF16Offset: utf16Offset) else { return nil }
        let line = lines[index]
        guard prepared.paragraphs[line.paragraphIndex].hasBiDiUnits else { return nil }
        let runs = shapedLine(at: index).runs
        guard runs.contains(where: { $0.isRightToLeft != line.bidiIsRTL }) else { return nil }
        let range = line.range.lowerBound..<(line.range.upperBound - (line.endsWithNewline ? 1 : 0))
        var rects = [CGRect(x: line.x, y: line.top, width: line.width, height: line.height)]
        let shown = selected.clamped(to: range)
        if !shown.isEmpty { appendSelectionRects(forLineAt: index, range: shown, to: &rects) }
        let extent = rects.reduce(rects[0]) { $0.union($1) }
        return MixedLine(
            range: range, extent: extent.minX...extent.maxX, highlight: rects.dropFirst().map { $0.minX...$0.maxX })
    }

    /// Returns highlight rectangles in layout coordinates covering the UTF-16 `range`.
    ///
    /// Produces disjoint per-run rectangles on mixed bidirectional lines. For selections spanning
    /// more than 512 lines, coalesces the interior lines into a single bounding rectangle to keep
    /// highlight construction O(1).
    public func selectionRects(for range: Range<Int>) -> [CGRect] {
        guard !range.isEmpty, !lines.isEmpty else { return [] }
        let low = firstLine { $0.range.upperBound > range.lowerBound }
        guard low < lines.count, lines[low].range.lowerBound < range.upperBound else { return [] }
        let last = firstLine { $0.range.lowerBound >= range.upperBound } - 1
        var rects: [CGRect] = []
        if last - low > Self.maxPerLineSelectionRects {
            appendSelectionRects(forLineAt: low, range: range, to: &rects)
            let (midTop, midBottom) = (lines[low + 1].top, lines[last].top)
            if midBottom > midTop {
                rects.append(
                    CGRect(
                        x: 0, y: midTop, width: max(size.width, lines[low].height / Self.lineBreakSelectionDivisor),
                        height: midBottom - midTop))
            }
            appendSelectionRects(forLineAt: last, range: range, to: &rects)
            return rects
        }
        rects.reserveCapacity(last - low + 1)
        for index in low...last { appendSelectionRects(forLineAt: index, range: range, to: &rects) }
        return rects
    }

    private func appendSelectionRects(
        forLineAt index: Int, range: Range<Int>, to rects: inout [CGRect]
    ) {
        let line = lines[index]
        let selected = range.clamped(to: line.range)
        let from = selected.lowerBound - line.range.lowerBound
        let to = selected.upperBound - line.range.lowerBound
        let bottom =
            (index + 1 < lines.count && lines[index + 1].top - line.bottom <= Self.selectionGapTolerance)
            ? lines[index + 1].top : line.bottom
        let newlinePad: CGFloat =
            (line.endsWithNewline && range.upperBound >= line.range.upperBound)
            ? line.height / Self.lineBreakSelectionDivisor : 0

        // A line break is after its line, which in a right-to-left one is on the left.
        let (padLeft, padRight) = line.bidiIsRTL ? (newlinePad, 0) : (0, newlinePad)

        if selected == line.range {
            rects.append(
                CGRect(
                    x: line.x - padLeft, y: line.top, width: max(0, line.width) + newlinePad,
                    height: bottom - line.top))
            return
        }
        if line.fastASCIIByteRange != nil {
            let x0 = caretX(forLocalOffset: from, inLineAt: index)
            let x1 = caretX(forLocalOffset: to, inLineAt: index) + newlinePad
            rects.append(
                CGRect(
                    x: min(x0, x1), y: line.top, width: abs(x1 - x0), height: bottom - line.top))
            return
        }
        let shaped = shapedLine(at: index)
        if shaped.hasComplexBiDi {
            var lineRects: [CGRect] = []
            for run in shaped.runs {
                let shown = selected.clamped(to: run.range)
                guard !shown.isEmpty else { continue }
                let start = shaped.caretX(shown.lowerBound, in: run, lineStart: line.range.lowerBound)
                let end = shaped.caretX(shown.upperBound, in: run, lineStart: line.range.lowerBound)
                let (minX, maxX) = (min(start, end), max(start, end))
                guard maxX > minX else { continue }
                let rect = CGRect(
                    x: minX, y: line.top, width: maxX - minX, height: bottom - line.top)
                if let last = lineRects.last,
                    rect.minX <= last.maxX + Self.selectionMergeTolerance
                        && rect.maxX >= last.minX - Self.selectionMergeTolerance
                {
                    lineRects[lineRects.count - 1] = last.union(rect)
                } else {
                    lineRects.append(rect)
                }
            }
            if !lineRects.isEmpty {
                lineRects[0].origin.x -= padLeft
                lineRects[0].size.width += padLeft
                lineRects[lineRects.count - 1].size.width += padRight
                rects += lineRects
                return
            }
        }
        let (c0, c1) = (shaped.caretOffsets[from], shaped.caretOffsets[to])
        let minX = from == 0 ? min(min(c0, c1), line.x) : min(c0, c1)
        let truncatedTailX =
            (line.isTruncated && range.upperBound > line.range.upperBound)
            ? max(max(c0, c1), line.x + line.width) : max(c0, c1)
        let maxX = truncatedTailX + padRight
        rects.append(
            CGRect(x: minX - padLeft, y: line.top, width: max(0, maxX - minX + padLeft), height: bottom - line.top))
    }

    /// Returns the link URL at `point` (in layout coordinates), or `nil` if no link covers `point`.
    public func link(at point: CGPoint) -> URL? {
        guard !links.isEmpty, let index = lineIndex(nearestY: point.y) else { return nil }
        let line = lines[index]
        guard line.hasInlineDecorations, point.y >= line.top, point.y < line.bottom else {
            return nil
        }
        return shapedLine(at: index).runs.lazy.filter { $0.left <= point.x && point.x < $0.right }
            .compactMap(\.linkIndex).first { links.indices.contains($0) }.map { links[$0] }
    }
}
