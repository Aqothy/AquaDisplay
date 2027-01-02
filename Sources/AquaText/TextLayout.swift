public import CoreGraphics
import CoreText
public import Foundation
import Synchronization

/// Where the characters of a ``TextLine`` are.
struct ShapedLineInfo: Sendable {
    /// Text beside each other in one style and direction.
    struct Run: Sendable {
        /// UTF-16 range in ``PreparedText/text``.
        let range: Range<Int>
        let linkIndex: Int?
        let isRightToLeft: Bool
        /// Where it is drawn, in layout coordinates.
        let left: CGFloat
        let right: CGFloat
    }

    let line: TextLine
    /// How many UTF-16 units `line` has before its line break.
    let contentLength: Int
    /// From left to right.
    let runs: [Run]
    /// Whether no character is left of one before it.
    let isInOrder: Bool
    /// Where each offset from the start of `line` is, or empty if all characters are equally wide.
    let caretOffsets: [CGFloat]

    /// The caret at `offset` from the start of `line`.
    func caretX(_ offset: Int) -> CGFloat {
        caretOffsets.isEmpty
            ? line.x + CGFloat(min(max(0, offset), contentLength)) * line.columnWidth
            : caretOffsets[min(max(0, offset), caretOffsets.count - 1)]
    }

    /// Where `offset` of the whole text is in `run`. At the run's ends, the text beside it can put the same offset elsewhere
    /// on the line.
    func caretX(_ offset: Int, in run: Run) -> CGFloat {
        if offset == run.range.lowerBound { return run.isRightToLeft ? run.right : run.left }
        if offset == run.range.upperBound { return run.isRightToLeft ? run.left : run.right }
        return caretX(offset - line.range.lowerBound)
    }
}

/// An immutable laid-out block of text fitted to a specific column width.
///
/// `TextLayout` owns the line array and bounding size produced by ``PreparedText/fit(width:)``.
/// All coordinates are top-down in points (origin at top-left, y increasing downward), and all
/// character indices and ranges are UTF-16 code unit offsets into ``string``.
///
/// Shaping of individual lines for caret geometry, selection rectangles, and links happens lazily
/// on demand.
public struct TextLayout: Sendable {
    // A divisor, not a fraction: `1.0 / 3` differs by 1 ulp from `/ 3`.
    private static let lineBreakSelectionDivisor: CGFloat = 3
    private static let selectionMergeTolerance: CGFloat = 0.5

    /// The lines shaped last, as each step of a drag that selects asks for the same ones several times.
    private static let shapedLines = Mutex<[ShapedLineKey: ShapedLineInfo]>([:])
    private static let maxShapedLines = 64
    private static let maxCaretOffsets = 1 << 20
    private struct ShapedLineKey: Hashable {
        let preparedID: UInt64
        let width: CGFloat
        let index: Int
    }

    public let prepared: PreparedText
    public let availableWidth: CGFloat
    /// Tight bounding size of ``lines``, rounded up to whole points.
    public let size: CGSize
    /// Where the leftmost of ``lines`` starts.
    package let minX: CGFloat
    public let lines: [TextLine]
    /// The most any line's glyphs can leave their line.
    package let overhang: GlyphOverhang

    init(
        prepared: PreparedText, availableWidth: CGFloat, size: CGSize, minX: CGFloat = 0, lines: [TextLine],
        overhang: GlyphOverhang = GlyphOverhang()
    ) {
        self.prepared = prepared
        self.availableWidth = availableWidth
        self.size = size
        self.minX = minX
        self.lines = lines
        self.overhang = overhang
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
    /// Returns `self` unchanged if `width == availableWidth`. Lines that don't wrap and begin at the left stay as they are.
    public func resized(toWidth width: CGFloat) -> TextLayout {
        if width == availableWidth { return self }
        if !prepared.options.wraps, prepared.paragraphs.allSatisfy({ [.natural, .leading].contains($0.styled.alignment) }) {
            return TextLayout(
                prepared: prepared, availableWidth: width, size: size, minX: minX, lines: lines, overhang: overhang)
        }
        return prepared.fit(width: width)
    }

    /// The first `count` lines, the last of which ends with "…" if there is more, as in a label.
    ///
    /// What is cut off isn't in ``string`` any more, so keep the text for VoiceOver and for copying.
    public func cut(toLines count: Int) -> TextLayout {
        guard count > 0, lines.count > count else { return self }
        let (last, string) = (lines[count - 1], prepared.string)
        func cut(at end: Int) -> TextLayout {
            var end = TextLayoutEngine.clusterRange(in: string, at: end).location
            while end > last.range.lowerBound, FontTable.isInvisibleAtLineEnd(string.character(at: end - 1)) { end -= 1 }
            return PreparedText(StyledText(prepared, cutAt: end), options: prepared.options).fit(width: availableWidth)
        }
        // There can also be room for the start of the next word.
        let limit = last.endsWithNewline ? last.range.upperBound : lines[count].range.upperBound
        let tooFar = (last.range.lowerBound + 1..<limit + 1).partitionPoint { cut(at: $0).lines.count > count }
        return cut(at: tooFar - 1)
    }

    /// Returns the half-open index range of ``lines`` overlapping the vertical interval `minY..<maxY`.
    public func lineIndices(overlapping minY: CGFloat, _ maxY: CGFloat) -> Range<Int> {
        let low = firstLine { $0.bottom > minY }
        var end = low
        while end < lines.count, lines[end].top < maxY { end += 1 }
        return low..<end
    }

    func shapedLine(at index: Int) -> ShapedLineInfo {
        let key = ShapedLineKey(preparedID: prepared.cacheID, width: availableWidth, index: index)
        if let known = Self.shapedLines.withLock({ $0[key] }) { return known }
        let line = lines[index]
        let info: ShapedLineInfo
        if line.columnWidth > 0 {
            info = lineOfColumns(line)
        } else {
            let shaped = LineShaper.around(line, of: prepared)
            // Without the line break: left of a number that ends a right-to-left line, Core Text gives it half of the first digit.
            let end = line.range.lowerBound + max(1, contentLength(of: line))
            info = shaped.withLine(line.range.lowerBound..<end) { shapedLine(line, $0, origin: shaped.range.lowerBound) }
        }
        Self.shapedLines.withLock { known in
            let caretCount = known.values.reduce(info.caretOffsets.count) { $0 + $1.caretOffsets.count }
            if known.count == Self.maxShapedLines || caretCount > Self.maxCaretOffsets { known.removeAll() }
            known[key] = info
        }
        return info
    }

    /// One whose characters are all as wide, so that Core Text needn't tell where they are.
    private func lineOfColumns(_ line: TextLine) -> ShapedLineInfo {
        let content = line.range.prefix(contentLength(of: line))
        func x(_ offset: Int) -> CGFloat { line.x + CGFloat(offset - content.lowerBound) * line.columnWidth }
        let runs = prepared.runs[StyledRun.firstIndex(endingAfter: content.lowerBound, in: prepared.runs)...]
            .prefix { $0.range.lowerBound < content.upperBound }
            .map { run in
                let range = run.range.clamped(to: content)
                return ShapedLineInfo.Run(
                    range: range, linkIndex: run.style.linkIndex, isRightToLeft: false, left: x(range.lowerBound),
                    right: x(range.upperBound))
            }
        return ShapedLineInfo(line: line, contentLength: content.count, runs: runs, isInOrder: true, caretOffsets: [])
    }

    private func shapedLine(_ line: TextLine, _ ctLine: CTLine, origin: Int) -> ShapedLineInfo {
        let ctRuns = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []
        let isInOrder = !line.bidiIsRTL && ctRuns.allSatisfy { CTRunGetStatus($0).isDisjoint(with: [.rightToLeft, .nonMonotonic]) }
        // A copy, as reading single characters of a long Swift string is slow.
        let string = prepared.string.substring(with: NSRange(line.range)) as NSString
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
            let styleIndex = (CTRunGetAttributes(run) as NSDictionary)[StyledText.styleKey] as? Int
            let linkIndex = styleIndex.flatMap { prepared.runs[$0].style.linkIndex }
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
        return ShapedLineInfo(
            line: line, contentLength: contentLength(of: line), runs: runInfos, isInOrder: isInOrder, caretOffsets: carets)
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

    /// Those in `range` of `line`, from left to right. The first is at `x`.
    func withRuns<Result>(_ range: Range<Int>, of line: TextLine, x: CGFloat, _ body: ([LineRun]) -> Result) -> Result {
        if let letters = Letters(range, of: line, x: x, in: prepared) { return body(letters.runs) }
        let shaped = range == line.range ? LineShaper.around(line, of: prepared) : LineShaper(range, of: prepared, isRTL: false)
        return shaped.withTypesetter { body(LineRun.runs(range, of: line, x: x, in: prepared, $0, from: shaped.range.lowerBound)) }
    }

    /// The attachments in the order of the text, and where they are.
    public var attachments: [PlacedTextAttachment] {
        guard lines.contains(where: \.hasInlineDecorations) else { return [] }
        var lastLine: Int?
        return prepared.runs.filter { $0.style.attachment != nil }.flatMap { run -> [PlacedTextAttachment] in
            guard let index = lineIndex(forUTF16Offset: run.range.lowerBound), index != lastLine else { return [] }
            lastLine = index
            let line = lines[index]
            // A line has them from left to right.
            return withRuns(line.range, of: line, x: line.x) { $0.compactMap { $0.attachment(baseline: line.baseline) } }
                .sorted { $0.offset < $1.offset }
        }
    }

    private func firstLine(where predicate: (TextLine) -> Bool) -> Int { lines.indices.partitionPoint { predicate(lines[$0]) } }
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
        let (line, x) = (shapedLine(at: index), point.x)
        let offsets = 0..<line.contentLength + 1
        let start = line.line.range.lowerBound
        if line.isInOrder {
            let next = offsets.partitionPoint { !(line.caretX($0) < x) }
            let isBefore = next > 0 && (next == offsets.count || x - line.caretX(next - 1) <= line.caretX(next) - x)
            let nearest = line.caretX(isBefore ? next - 1 : next)
            // All of a character has its caret.
            return start + offsets.partitionPoint { line.caretX($0) >= nearest }
        }
        // Where two carets share a place, the one in the text under the point.
        let run = line.runs.first { $0.left <= x && x < $0.right }
        func distance(_ offset: Int) -> CGFloat {
            let isUnderPoint = run.map { ($0.range.lowerBound...$0.range.upperBound).contains(start + offset) } ?? true
            return abs(line.caretX(offset) - x) + (isUnderPoint ? 0 : 0.01)
        }
        return start + (offsets.min { distance($0) < distance($1) } ?? 0)
    }

    /// How many UTF-16 units `line` has before its line break.
    private func contentLength(of line: TextLine) -> Int {
        guard line.endsWithNewline else { return line.range.count }
        let (string, last) = (prepared.string, line.range.upperBound - 1)
        let isPair = line.range.count > 1 && string.character(at: last) == 0x0A && string.character(at: last - 1) == 0x0D
        return line.range.count - (isPair ? 2 : 1)
    }

    /// The offset of the character drawn at `point`, or nearest to it on its line.
    ///
    /// On a character's far half, ``offset(closestTo:)`` is after it, which can be on the next line or,
    /// where the direction changes, elsewhere on this one.
    package func characterOffset(at point: CGPoint) -> Int {
        let caret = min(offset(closestTo: point), max(0, length - 1))
        guard point.y >= 0, point.y < size.height, let index = lineIndex(nearestY: point.y), !lines[index].range.isEmpty
        else { return caret }
        let (line, range) = (shapedLine(at: index), lines[index].range)
        var (first, found) = (range.lowerBound, min(caret, range.upperBound - 1))
        if line.isInOrder {
            let x = max(point.x, line.caretX(0))
            found = first + (1..<range.count).partitionPoint { line.caretX($0) > x } - 1
        } else if let run = line.runs.first(where: { $0.left <= point.x && point.x < $0.right }) {
            first = run.range.lowerBound
            for offset in run.range {
                let (x, next) = (line.caretX(offset, in: run), line.caretX(offset + 1, in: run))
                if min(x, next) <= point.x, point.x < max(x, next) { found = offset }
            }
        }
        // An invisible character shares the place of the one before it.
        let string = prepared.string
        while found > first, case let unit = string.character(at: found), FontTable.isTrailingIgnorable(unit),
            !TextLayoutEngine.endsLine(unit)
        {
            found -= 1
        }
        return found
    }

    /// Returns a 2 pt wide vertical caret rectangle at `utf16Offset`, or `nil` if the layout is empty.
    public func caretRect(for utf16Offset: Int) -> CGRect? {
        lineIndex(forUTF16Offset: utf16Offset).map { caretRect(at: min(max(0, utf16Offset), length), inLineAt: $0) }
    }

    private func caretRect(at offset: Int, inLineAt index: Int) -> CGRect {
        let line = lines[index]
        return CGRect(x: shapedLine(at: index).caretX(offset - line.range.lowerBound), y: line.top, width: 2, height: line.height)
    }

    /// The caret after the line before `utf16Offset`, if a line starts there: the two share an offset.
    package func lineEnd(at utf16Offset: Int) -> (caret: CGRect, hasLineBreak: Bool)? {
        guard let index = lineIndex(forUTF16Offset: utf16Offset), index > 0, lines[index].range.lowerBound == utf16Offset
        else { return nil }
        return (caretRect(at: utf16Offset, inLineAt: index - 1), lines[index - 1].endsWithNewline)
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
        guard prepared.hasBiDiUnits, let index = lineIndex(forUTF16Offset: utf16Offset) else { return nil }
        let line = lines[index]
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
    /// Produces disjoint per-run rectangles on mixed bidirectional lines.
    public func selectionRects(for range: Range<Int>) -> [CGRect] {
        guard !range.isEmpty, !lines.isEmpty else { return [] }
        let low = firstLine { $0.range.upperBound > range.lowerBound }
        guard low < lines.count, lines[low].range.lowerBound < range.upperBound else { return [] }
        let last = firstLine { $0.range.lowerBound >= range.upperBound } - 1
        var rects: [CGRect] = []
        rects.reserveCapacity(last - low + 1)
        for index in low...last { appendSelectionRects(forLineAt: index, range: range, to: &rects) }
        return rects
    }

    /// Where `ranges`, which are in order, are on their lines, by the widths that the lines were set with. Next to quotes, carets
    /// can be a point off from these, and Core Text takes 100 times longer to tell where they are.
    package func highlightRects(for ranges: [Range<Int>]) -> [CGRect] {
        guard !ranges.isEmpty else { return [] }
        return prepared.withUnits(in: 0..<length) { units in
            let breaker = LineBreaker(prepared, width: 0, units: units)
            var rects: [CGRect] = []
            // Up to where the line is added up.
            var (current, offset, x) = (-1, 0, CGFloat(0))
            for range in ranges {
                for index in firstLine(where: { $0.range.upperBound > range.lowerBound })..<firstLine(where: { $0.range.lowerBound >= range.upperBound }) {
                    let line = lines[index]
                    let part = range.clamped(to: line.range)
                    if index != current { (current, offset, x) = (index, line.range.lowerBound, line.x) }
                    // A dash can be drawn together with the next one, and then has no width of its own.
                    if !prepared.hasBiDiUnits, let before = breaker.width(of: offset..<part.lowerBound), let width = breaker.width(of: part), width > 0 {
                        rects.append(CGRect(x: x + before, y: line.top, width: width, height: line.height))
                        (offset, x) = (part.upperBound, x + before + width)
                    } else {
                        rects += selectionRects(for: part).map { CGRect(x: $0.minX, y: line.top, width: $0.width, height: line.height) }
                    }
                }
            }
            return rects
        }
    }

    private func appendSelectionRects(forLineAt index: Int, range: Range<Int>, to rects: inout [CGRect]) {
        let line = lines[index]
        let selected = range.clamped(to: line.range)
        // Down to the next line, as Apple's text views highlight the space between lines and paragraphs too.
        let bottom = index + 1 < lines.count ? lines[index + 1].top : line.bottom
        func rect(from start: CGFloat, to end: CGFloat) -> CGRect {
            CGRect(x: min(start, end), y: line.top, width: abs(end - start), height: bottom - line.top)
        }
        var parts: [CGRect] = []
        if selected == line.range {
            parts = [rect(from: line.x, to: line.x + max(0, line.width))]
        } else {
            let shaped = shapedLine(at: index)
            for run in shaped.runs {
                let shown = selected.clamped(to: run.range)
                guard !shown.isEmpty else { continue }
                let part = rect(from: shaped.caretX(shown.lowerBound, in: run), to: shaped.caretX(shown.upperBound, in: run))
                guard part.width > 0 else { continue }
                if let last = parts.last, part.minX <= last.maxX + Self.selectionMergeTolerance {
                    parts[parts.count - 1] = last.union(part)
                } else {
                    parts.append(part)
                }
            }
            if parts.isEmpty {
                let start = line.range.lowerBound
                parts = [rect(from: shaped.caretX(selected.lowerBound - start), to: shaped.caretX(selected.upperBound - start))]
            }
        }
        if line.endsWithNewline, range.upperBound >= line.range.upperBound {
            // The line break is after its line, which in a right-to-left one is on the left.
            let (last, width) = (line.bidiIsRTL ? 0 : parts.count - 1, line.height / Self.lineBreakSelectionDivisor)
            parts[last].size.width += width
            if line.bidiIsRTL { parts[last].origin.x -= width }
        }
        rects += parts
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
