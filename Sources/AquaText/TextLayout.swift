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
        /// Visual advance width in points (populated only when ``ShapedLineInfo/hasComplexBiDi`` is `true`).
        let visualWidth: CGFloat
    }

    /// Caret x-positions in layout coordinates for every line-local UTF-16 offset (`0...line.range.count`).
    let caretOffsets: [CGFloat]
    let runs: [Run]
    let hasComplexBiDi: Bool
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
    let hasComplexBiDi: Bool
    public let isTruncated: Bool

    init(
        prepared: PreparedText, availableWidth: CGFloat, size: CGSize, lines: [TextLine],
        hasComplexBiDi: Bool = false, isTruncated: Bool = false
    ) {
        self.prepared = prepared
        self.availableWidth = availableWidth
        self.size = size
        self.lines = lines
        self.hasComplexBiDi = hasComplexBiDi
        self.isTruncated = isTruncated
    }

    public var string: String { prepared.text }
    public var links: [URL] { prepared.links }
    /// Approximate heap memory retained by ``prepared`` plus ``lines``, in bytes.
    public var retainedBytes: Int {
        prepared.retainedBytes + lines.count * MemoryLayout<TextLine>.stride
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
                hasComplexBiDi: hasComplexBiDi, isTruncated: isTruncated)
        }
        let expected: Int
        if TextLayoutEngine.hasFiniteWidth(availableWidth), width > 0 {
            let scaled =
                (Double(lines.count) * Double(availableWidth) / Double(width) * Self.lineCountHeadroom).rounded(.up)
            expected = Int(min(scaled, Double(prepared.length + 1)))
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
        let ctLine = TextLayoutEngine.shapedCTLine(
            for: prepared, line: line, layoutWidth: availableWidth, colors: nil,
            includeStyleIndex: true)
        let lineString =
            (prepared.text as NSString).substring(
                with: NSRange(location: line.range.lowerBound, length: line.range.count))
            as NSString
        let ctRuns = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []
        let lineComplexBiDi = ctRuns.contains(where: TextLayoutEngine.needsCoreTextCarets)
        let carets = TextLayoutEngine.caretOffsets(
            of: ctLine, range: 0..<line.range.count, string: lineString,
            indent: line.x, width: line.width, isRTL: line.bidiIsRTL)
        var runInfos: [ShapedLineInfo.Run] = []
        runInfos.reserveCapacity(ctRuns.count)
        let lineLen = line.range.count
        for run in ctRuns where CTRunGetGlyphCount(run) > 0 {
            let styleIdx =
                ((CTRunGetAttributes(run) as NSDictionary)[StyledText.styleKey.rawValue]
                as? NSNumber)?.intValue
            let linkIndex = styleIdx.flatMap { prepared.runs[$0].style.linkIndex }
            let sr = CTRunGetStringRange(run)
            let localStart = min(max(0, sr.location), lineLen)
            let localEnd = min(max(localStart, sr.location + sr.length), lineLen)
            let start = line.range.lowerBound + localStart
            runInfos.append(
                .init(
                    range: start..<(line.range.lowerBound + localEnd),
                    linkIndex: linkIndex,
                    isRightToLeft: CTRunGetStatus(run).contains(.rightToLeft),
                    visualWidth: lineComplexBiDi
                        ? CGFloat(CTRunGetTypographicBounds(run, CFRange(), nil, nil, nil)) : 0))
        }
        let info = ShapedLineInfo(
            caretOffsets: carets, runs: runInfos, hasComplexBiDi: lineComplexBiDi)
        ShapedLineCache.shared.insert(info, for: key)
        return info
    }

    /// Computes inline background, underline, and strikethrough decorations for the line at `index`.
    ///
    /// Returns an empty array without calling Core Text when `lines[index].hasInlineDecorations`
    /// is `false`.
    public func decorations(forLineAt index: Int) -> [TextDecoration] {
        let line = lines[index]
        guard line.hasInlineDecorations else { return [] }
        let ctLine = TextLayoutEngine.shapedCTLine(
            for: prepared, line: line, layoutWidth: availableWidth, colors: nil,
            includeStyleIndex: true)
        var result: [TextDecoration] = []
        TextRenderer.appendInlineDecorations(
            of: ctLine, runs: prepared.runs,
            lineX: line.x, baseline: line.baseline, into: &result)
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
                        guard let base = s.baseAddress else { return contentLen }
                        var curX: CGFloat = 0
                        var idx = byteRange.lowerBound
                        let upper = byteRange.upperBound
                        while idx < upper {
                            let nextTab: Int
                            if let found = memchr(base + idx, 0x09, upper - idx) {
                                nextTab = base.distance(to: found.assumingMemoryBound(to: UInt8.self))
                            } else {
                                nextTab = upper
                            }
                            let runLen = nextTab - idx
                            if runLen > 0 {
                                let runEndX = curX + CGFloat(runLen) * adv
                                if dx < runEndX {
                                    let raw = ((dx - curX) / adv).rounded()
                                    if !raw.isFinite || raw <= 0 {
                                        return idx - byteRange.lowerBound
                                    }
                                    return (idx + Int(min(Double(runLen), raw))) - byteRange.lowerBound
                                }
                                curX = runEndX
                                idx = nextTab
                            }
                            if idx < upper {
                                let nextX = FontWidthTable.nextTabX(
                                    after: curX, tabInterval: tab, fallbackAdvance: adv)
                                if dx < (curX + nextX) / 2 { return idx - byteRange.lowerBound }
                                curX = nextX
                                idx += 1
                            }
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
            best =
                carets.enumerated().min { abs($0.element - point.x) < abs($1.element - point.x) }?
                .offset ?? 0
        }
        let offset = line.range.lowerBound + best
        return (offset == line.range.upperBound && line.endsWithNewline) ? offset - 1 : offset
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
                guard let base = s.baseAddress else { return line.x }
                var x: CGFloat = 0
                var idx = byteRange.lowerBound
                let upper = byteRange.lowerBound + clamped
                while idx < upper {
                    if let found = memchr(base + idx, 0x09, upper - idx) {
                        let tabIdx = base.distance(to: found.assumingMemoryBound(to: UInt8.self))
                        x += CGFloat(tabIdx - idx) * adv
                        x = FontWidthTable.nextTabX(after: x, tabInterval: tab, fallbackAdvance: adv)
                        idx = tabIdx + 1
                    } else {
                        x += CGFloat(upper - idx) * adv
                        break
                    }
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

    /// Returns whether the line containing `utf16Offset` has a right-to-left base direction, or
    /// `nil` if the layout is empty.
    public func isRightToLeft(at utf16Offset: Int) -> Bool? {
        lineIndex(forUTF16Offset: utf16Offset).map { lines[$0].bidiIsRTL }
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

        if selected == line.range {
            rects.append(
                CGRect(
                    x: line.x, y: line.top, width: max(0, line.width) + newlinePad,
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
            var runLeft = line.x
            for run in shaped.runs {
                let runRight = runLeft + run.visualWidth
                defer { runLeft = runRight }
                let (lo, hi) = (
                    max(selected.lowerBound, run.range.lowerBound),
                    min(selected.upperBound, run.range.upperBound)
                )
                guard lo < hi else { continue }
                let loX =
                    lo == run.range.lowerBound
                    ? (run.isRightToLeft ? runRight : runLeft)
                    : shaped.caretOffsets[lo - line.range.lowerBound]
                let hiX =
                    hi == run.range.upperBound
                    ? (run.isRightToLeft ? runLeft : runRight)
                    : shaped.caretOffsets[hi - line.range.lowerBound]
                let (minX, maxX) = (min(loX, hiX), max(loX, hiX))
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
                lineRects[lineRects.count - 1].size.width += newlinePad
                rects += lineRects
                return
            }
        }
        let (c0, c1) = (shaped.caretOffsets[from], shaped.caretOffsets[to])
        let minX = from == 0 ? min(min(c0, c1), line.x) : min(c0, c1)
        let truncatedTailX =
            (line.isTruncated && range.upperBound > line.range.upperBound)
            ? max(max(c0, c1), line.x + line.width) : max(c0, c1)
        let maxX = truncatedTailX + newlinePad
        rects.append(
            CGRect(x: minX, y: line.top, width: max(0, maxX - minX), height: bottom - line.top))
    }

    /// Returns the link URL at `point` (in layout coordinates), or `nil` if no link covers `point`.
    public func link(at point: CGPoint) -> URL? {
        guard !links.isEmpty, let index = lineIndex(nearestY: point.y) else { return nil }
        let line = lines[index]
        guard line.hasInlineDecorations, point.y >= line.top, point.y < line.bottom else {
            return nil
        }
        let shaped = shapedLine(at: index)
        var runLeft = line.x
        for run in shaped.runs {
            let runRight = runLeft + run.visualWidth
            defer { runLeft = runRight }
            guard let link = run.linkIndex, links.indices.contains(link) else { continue }
            let (minX, maxX): (CGFloat, CGFloat)
            if shaped.hasComplexBiDi {
                (minX, maxX) = (runLeft, runRight)
            } else {
                let from = shaped.caretOffsets[run.range.lowerBound - line.range.lowerBound]
                let to = shaped.caretOffsets[run.range.upperBound - line.range.lowerBound]
                (minX, maxX) = (min(from, to), max(from, to))
            }
            if point.x >= minX, point.x < maxX { return links[link] }
        }
        return nil
    }
}
