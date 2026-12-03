import CoreGraphics
import CoreText
import Foundation
import Synchronization

public struct ShapedLineInfo: Sendable {
    public struct Run: Sendable {
        public let range: Range<Int>
        public let linkIndex: Int?
        public let isRightToLeft: Bool
        public let visualWidth: CGFloat
    }

    public let caretOffsets: [CGFloat]
    public let runs: [Run]
    public let hasComplexBiDi: Bool
}

public struct TextLayout: Sendable {
    // Shared bounded LRU cache across all TextLayouts (zero per-layout heap allocation).
    final class ShapedLineCache: Sendable {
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
                while s.order.count > 64 || (s.caretCount > (1 << 20) && s.order.count > 1) {
                    s.caretCount -=
                        s.entries.removeValue(forKey: s.order.removeFirst())?.caretOffsets.count
                        ?? 0
                }
            }
        }
    }

    public let prepared: PreparedText
    public let availableWidth: CGFloat
    public let size: CGSize
    public let lines: [TextLine]
    public let hasComplexBiDi: Bool

    public init(
        prepared: PreparedText, availableWidth: CGFloat, size: CGSize, lines: [TextLine],
        hasComplexBiDi: Bool = false
    ) {
        self.prepared = prepared
        self.availableWidth = availableWidth
        self.size = size
        self.lines = lines
        self.hasComplexBiDi = hasComplexBiDi
    }

    public var string: String { prepared.text }
    public var links: [URL] { prepared.links }
    public var retainedBytes: Int {
        prepared.retainedBytes + lines.count * MemoryLayout<TextLine>.stride
    }
    public static let empty = TextLayout(
        prepared: .empty, availableWidth: 0, size: .zero, lines: [])

    public func resized(toWidth width: CGFloat) -> TextLayout {
        if width == availableWidth { return self }
        if !prepared.options.wraps {
            return TextLayout(
                prepared: prepared, availableWidth: width, size: size, lines: lines,
                hasComplexBiDi: hasComplexBiDi)
        }
        let expected =
            width > 0
            ? Int(
                (Double(lines.count) * Double(availableWidth) / Double(width) * 1.05).rounded(.up))
            : 0
        return prepared.fit(width: width, expectedLineCount: min(expected, prepared.length + 1))
    }

    public func lineIndices(overlapping minY: CGFloat, _ maxY: CGFloat) -> Range<Int> {
        let low = firstLine { $0.bottom > minY }
        var end = low
        while end < lines.count, lines[end].top < maxY { end += 1 }
        return low..<end
    }

    public func shapedLine(at index: Int) -> ShapedLineInfo {
        let key = ShapedLineCache.Key(
            preparedID: prepared.cacheID, widthBits: Double(availableWidth).bitPattern,
            lineIndex: index)
        if let cached = ShapedLineCache.shared.info(for: key) { return cached }
        let line = lines[index]
        let baseDir: CTWritingDirection? =
            prepared.paragraphs[line.paragraphIndex].hasBiDiUnits
            ? (line.bidiIsRTL ? .rightToLeft : .leftToRight) : nil
        let attr = StyledText.attributedSlice(
            of: prepared.text as NSString, range: line.range, runs: prepared.runs,
            includeStyleIndex: true, baseWritingDirection: baseDir)
        let ctLine = CTLineCreateWithAttributedString(attr)
        let ctRuns = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []
        let lineComplexBiDi = ctRuns.contains(where: TextLayoutEngine.needsCoreTextCarets)
        let carets = TextLayoutEngine.caretOffsets(
            of: ctLine, range: 0..<line.range.count, string: attr.string as NSString,
            indent: line.x, width: line.width)
        var runInfos: [ShapedLineInfo.Run] = []
        runInfos.reserveCapacity(ctRuns.count)
        for run in ctRuns where CTRunGetGlyphCount(run) > 0 {
            let styleIdx =
                ((CTRunGetAttributes(run) as NSDictionary)[StyledText.styleKey.rawValue]
                as? NSNumber)?.intValue
            let linkIndex = styleIdx.flatMap { prepared.runs[$0].style.linkIndex }
            let sr = CTRunGetStringRange(run)
            let start = line.range.lowerBound + sr.location
            runInfos.append(
                .init(
                    range: start..<(start + sr.length),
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

    public func caretOffsets(forLineAt index: Int) -> [CGFloat] {
        let line = lines[index]
        if let byteRange = line.fastASCIIByteRange, !line.hasTabs,
            let adv = prepared.codeFontTable?.uniformASCIIAdvance
        {
            return (0...line.range.count).map { line.x + CGFloat(min($0, byteRange.count)) * adv }
        }
        return shapedLine(at: index).caretOffsets
    }

    public func paragraphDecorations(forLineAt index: Int) -> [TextDecoration] {
        guard prepared.hasParagraphDecorations else { return [] }
        let line = lines[index]
        let para = prepared.paragraphs[line.paragraphIndex].styled
        var result: [TextDecoration] = []
        if !para.quoteBars.isEmpty {
            let prevBars =
                index > 0
                ? prepared.paragraphs[lines[index - 1].paragraphIndex].styled.quoteBars : []
            for bar in para.quoteBars {
                let gap = prevBars.contains(bar) ? line.gapAbove : 0
                result.append(
                    .init(
                        kind: .quoteBar,
                        rect: CGRect(
                            x: bar, y: line.top - gap, width: prepared.options.quoteBarWidth,
                            height: line.height + gap)))
            }
        }
        if line.isParagraphStart, let task = para.taskMarker {
            let size = min(14, max(11, (line.height * 0.68).rounded()))
            result.append(
                .init(
                    kind: task.checked ? .taskChecked : .taskUnchecked,
                    rect: CGRect(
                        x: task.x, y: line.top + ((line.height - size) / 2).rounded(), width: size,
                        height: size)))
        }
        if para.isRule {
            result.append(
                .init(
                    kind: .rule,
                    rect: CGRect(
                        x: para.firstLineIndent, y: (line.top + line.height / 2).rounded(.down),
                        width: max(0, availableWidth - para.firstLineIndent), height: 1)))
        }
        return result
    }

    public func decorations(forLineAt index: Int) -> [TextDecoration] {
        var result = paragraphDecorations(forLineAt: index)
        let line = lines[index]
        if line.hasInlineDecorations {
            let attr = StyledText.attributedSlice(
                of: prepared.text as NSString, range: line.range, runs: prepared.runs,
                includeStyleIndex: true)
            TextRenderer.appendInlineDecorations(
                of: CTLineCreateWithAttributedString(attr), runs: prepared.runs,
                lineX: line.x, baseline: line.baseline, into: &result)
        }
        return result
    }

    public var decorations: [TextDecoration] {
        guard prepared.hasParagraphDecorations || lines.contains(where: \.hasInlineDecorations)
        else { return [] }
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
    public var length: Int { prepared.length }

    public func lineIndex(nearestY y: CGFloat) -> Int? {
        guard !lines.isEmpty else { return nil }
        let low = firstLine { $0.bottom > y }
        if low >= lines.count { return lines.count - 1 }
        if low > 0, y < lines[low].top {
            return y < (lines[low - 1].bottom + lines[low].top) / 2 ? low - 1 : low
        }
        return low
    }

    public func lineIndex(forUTF16Offset offset: Int) -> Int? {
        guard !lines.isEmpty else { return nil }
        let clamped = min(max(0, offset), length)
        let next = firstLine { $0.range.lowerBound > clamped }
        return max(0, next - 1)
    }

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
                localOffset = dx <= 0 ? 0 : min(contentLen, Int((dx / adv).rounded()))
            } else {
                let tab = prepared.codeTabInterval
                localOffset =
                    prepared.text.utf8.withContiguousStorageIfAvailable { s -> Int in
                        var curX: CGFloat = 0
                        for idx in byteRange {
                            let nextX =
                                s[idx] == 0x09
                                ? FontWidthTable.nextTabX(
                                    after: curX, tabInterval: tab, fallbackAdvance: adv)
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
            best =
                carets.enumerated().min { abs($0.element - point.x) < abs($1.element - point.x) }?
                .offset ?? 0
        }
        let offset = line.range.lowerBound + best
        return (offset == line.range.upperBound && line.endsWithNewline) ? offset - 1 : offset
    }

    public func caretX(forLocalOffset localOffset: Int, inLineAt index: Int) -> CGFloat {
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
                        ? FontWidthTable.nextTabX(after: x, tabInterval: tab, fallbackAdvance: adv)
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

    public func caretRect(for utf16Offset: Int) -> CGRect? {
        guard let index = lineIndex(forUTF16Offset: utf16Offset) else { return nil }
        let line = lines[index]
        let x = caretX(
            forLocalOffset: min(max(0, utf16Offset), length) - line.range.lowerBound,
            inLineAt: index)
        return CGRect(x: x, y: line.top, width: 2, height: line.height)
    }

    public func isRightToLeft(at utf16Offset: Int) -> Bool? {
        lineIndex(forUTF16Offset: utf16Offset).map { lines[$0].bidiIsRTL }
    }

    public func selectionRects(for range: Range<Int>) -> [CGRect] {
        guard !range.isEmpty, !lines.isEmpty else { return [] }
        let low = firstLine { $0.range.upperBound > range.lowerBound }
        guard low < lines.count, lines[low].range.lowerBound < range.upperBound else { return [] }
        let last = firstLine { $0.range.lowerBound >= range.upperBound } - 1
        var rects: [CGRect] = []
        if last - low > 512 {
            appendSelectionRects(forLineAt: low, range: range, to: &rects)
            let (midTop, midBottom) = (lines[low + 1].top, lines[last].top)
            if midBottom > midTop {
                rects.append(
                    CGRect(
                        x: 0, y: midTop, width: max(size.width, lines[low].height / 3),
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
            (index + 1 < lines.count && lines[index + 1].top - line.bottom <= 4)
            ? lines[index + 1].top : line.bottom
        let newlinePad: CGFloat =
            (line.endsWithNewline && range.upperBound >= line.range.upperBound)
            ? line.height / 3 : 0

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
                    rect.minX <= last.maxX + 0.5 && rect.maxX >= last.minX - 0.5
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
        let maxX = max(c0, c1) + newlinePad
        rects.append(
            CGRect(x: minX, y: line.top, width: max(0, maxX - minX), height: bottom - line.top))
    }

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
