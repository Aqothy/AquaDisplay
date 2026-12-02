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

        public init(range: Range<Int>, linkIndex: Int?, isRightToLeft: Bool, visualWidth: CGFloat) {
            self.range = range
            self.linkIndex = linkIndex
            self.isRightToLeft = isRightToLeft
            self.visualWidth = visualWidth
        }
    }

    public let caretOffsets: [CGFloat]
    public let runs: [Run]
    public let hasComplexBiDi: Bool

    public init(caretOffsets: [CGFloat], runs: [Run], hasComplexBiDi: Bool) {
        self.caretOffsets = caretOffsets
        self.runs = runs
        self.hasComplexBiDi = hasComplexBiDi
    }
}

public struct TextLayout: Sendable {
    // Bounded by both line count and total caret entries so giant single lines cannot exhaust RAM.
    final class ShapedLineCache: Sendable {
        struct State {
            var entries: [Int: ShapedLineInfo] = [:]
            var order: [Int] = []
            var caretCount = 0

            mutating func touch(_ lineIndex: Int) {
                guard order.last != lineIndex else { return }
                if let idx = order.firstIndex(of: lineIndex) {
                    order.remove(at: idx)
                }
                order.append(lineIndex)
            }
        }

        static let maxCachedLines = 64
        static let maxCachedCarets = 1 << 20
        let state = Mutex<State>(State())

        func info(for lineIndex: Int) -> ShapedLineInfo? {
            state.withLock { state in
                guard let info = state.entries[lineIndex] else { return nil }
                state.touch(lineIndex)
                return info
            }
        }

        func insert(_ info: ShapedLineInfo, for lineIndex: Int) {
            state.withLock { state in
                if let replaced = state.entries.updateValue(info, forKey: lineIndex) {
                    state.caretCount -= replaced.caretOffsets.count
                }
                state.touch(lineIndex)
                state.caretCount += info.caretOffsets.count
                while state.order.count > Self.maxCachedLines
                    || (state.caretCount > Self.maxCachedCarets && state.order.count > 1)
                {
                    let oldest = state.order.removeFirst()
                    state.caretCount -= state.entries.removeValue(forKey: oldest)?.caretOffsets.count ?? 0
                }
            }
        }
    }

    public let prepared: PreparedText
    public let availableWidth: CGFloat
    public let size: CGSize
    public let lines: [TextLine]
    public let hasComplexBiDi: Bool
    private let shapedCache = ShapedLineCache()

    public init(
        prepared: PreparedText,
        availableWidth: CGFloat,
        size: CGSize,
        lines: [TextLine],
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

    public static let empty = TextLayout(prepared: .empty, availableWidth: 0, size: .zero, lines: [])

    public func resized(toWidth width: CGFloat) -> TextLayout {
        if width == availableWidth { return self }
        if !prepared.options.wraps {
            return TextLayout(
                prepared: prepared, availableWidth: width, size: size, lines: lines,
                hasComplexBiDi: hasComplexBiDi)
        }
        let expected = width > 0 ? Int((Double(lines.count) * Double(availableWidth) / Double(width) * 1.05).rounded(.up)) : 0
        return prepared.fit(width: width, expectedLineCount: min(expected, prepared.length + 1))
    }

    public func lines(overlapping minY: CGFloat, _ maxY: CGFloat) -> ArraySlice<TextLine> {
        lines[lineIndices(overlapping: minY, maxY)]
    }

    public func lineIndices(overlapping minY: CGFloat, _ maxY: CGFloat) -> Range<Int> {
        var low = 0
        var high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].bottom <= minY { low = middle + 1 } else { high = middle }
        }
        var end = low
        while end < lines.count, lines[end].top < maxY { end += 1 }
        return low..<end
    }

    public func shapedLine(at index: Int) -> ShapedLineInfo {
        if let cached = shapedCache.info(for: index) { return cached }
        let line = lines[index]
        let ns = prepared.text as NSString
        let baseDir: CTWritingDirection? =
            if prepared.paragraphs.indices.contains(line.paragraphIndex),
                prepared.paragraphs[line.paragraphIndex].hasBiDiUnits
            {
                line.bidiIsRTL ? .rightToLeft : .leftToRight
            } else {
                nil
            }
        let attr = StyledText.attributedSlice(
            of: ns, range: line.range, runs: prepared.runs, includeStyleIndex: true,
            baseWritingDirection: baseDir)
        let ctLine = CTLineCreateWithAttributedString(attr)
        let localRange = 0..<line.range.count
        let lineNS = attr.string as NSString
        let ctRuns = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []
        let lineComplexBiDi = ctRuns.contains(where: TextLayoutEngine.needsCoreTextCarets)
        let carets = TextLayoutEngine.caretOffsets(
            of: ctLine, range: localRange, string: lineNS, indent: line.x, width: line.width)
        var runInfos: [ShapedLineInfo.Run] = []
        runInfos.reserveCapacity(ctRuns.count)
        for run in ctRuns {
            guard CTRunGetGlyphCount(run) > 0 else { continue }
            let attrs = CTRunGetAttributes(run) as NSDictionary
            let styleIdx = (attrs[StyledText.styleKey.rawValue] as? NSNumber)?.intValue
            let linkIdx = styleIdx.flatMap { prepared.runs.indices.contains($0) ? prepared.runs[$0].style.linkIndex : nil }
            let sr = CTRunGetStringRange(run)
            let isRTL = lineComplexBiDi && CTRunGetStatus(run).contains(.rightToLeft)
            let visW: CGFloat =
                (lineComplexBiDi || linkIdx != nil)
                ? CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil)) : 0
            runInfos.append(
                ShapedLineInfo.Run(
                    range: (line.range.lowerBound + sr.location)..<(line.range.lowerBound + sr.location + sr.length),
                    linkIndex: linkIdx,
                    isRightToLeft: isRTL,
                    visualWidth: visW))
        }
        let info = ShapedLineInfo(caretOffsets: carets, runs: runInfos, hasComplexBiDi: lineComplexBiDi)
        shapedCache.insert(info, for: index)
        return info
    }

    public func caretOffsets(forLineAt index: Int) -> [CGFloat] {
        let line = lines[index]
        if let byteRange = line.fastASCIIByteRange, !line.hasTabs,
            let adv = prepared.codeFontTable?.uniformASCIIAdvance, adv > 0
        {
            let contentCount = byteRange.count
            var offsets = [CGFloat](repeating: 0, count: line.range.count + 1)
            for i in 0...contentCount {
                offsets[i] = line.x + CGFloat(i) * adv
            }
            let endX = line.x + CGFloat(contentCount) * adv
            if contentCount + 1 <= line.range.count {
                for i in (contentCount + 1)...line.range.count { offsets[i] = endX }
            }
            return offsets
        }
        return shapedLine(at: index).caretOffsets
    }

    public func paragraphDecorations(forLineAt index: Int) -> [TextDecoration] {
        guard prepared.hasParagraphDecorations else { return [] }
        let line = lines[index]
        guard prepared.paragraphs.indices.contains(line.paragraphIndex) else { return [] }
        let para = prepared.paragraphs[line.paragraphIndex].styled
        var result: [TextDecoration] = []
        if !para.quoteBars.isEmpty {
            let prevBars: [CGFloat] =
                if index > 0, prepared.paragraphs.indices.contains(lines[index - 1].paragraphIndex) {
                    prepared.paragraphs[lines[index - 1].paragraphIndex].styled.quoteBars
                } else {
                    []
                }
            for bar in para.quoteBars {
                let joinsAbove = prevBars.contains(bar)
                result.append(
                    TextDecoration(
                        kind: .quoteBar,
                        rect: CGRect(
                            x: bar, y: line.top - (joinsAbove ? line.gapAbove : 0),
                            width: prepared.options.quoteBarWidth,
                            height: line.height + (joinsAbove ? line.gapAbove : 0))))
            }
        }
        if line.isParagraphStart, let task = para.taskMarker {
            let boxSize = min(14, max(11, (line.height * 0.68).rounded()))
            let boxY = line.top + ((line.height - boxSize) / 2).rounded()
            result.append(
                TextDecoration(
                    kind: task.checked ? .taskChecked : .taskUnchecked,
                    rect: CGRect(x: task.x, y: boxY, width: boxSize, height: boxSize)))
        }
        if para.isRule {
            result.append(
                TextDecoration(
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
            let ns = prepared.text as NSString
            let attr = StyledText.attributedSlice(
                of: ns, range: line.range, runs: prepared.runs, includeStyleIndex: true)
            let ctLine = CTLineCreateWithAttributedString(attr)
            TextRenderer.appendInlineDecorations(
                of: ctLine, runs: prepared.runs, lineX: line.x, baseline: line.baseline, into: &result)
        }
        return result
    }

    public var decorations: [TextDecoration] {
        guard prepared.hasParagraphDecorations || lines.contains(where: \.hasInlineDecorations) else { return [] }
        var all: [TextDecoration] = []
        for idx in lines.indices {
            all.append(contentsOf: decorations(forLineAt: idx))
        }
        return all
    }
}

public extension TextLayout {
    var length: Int { prepared.length }

    func lineIndex(nearestY y: CGFloat) -> Int? {
        guard !lines.isEmpty else { return nil }
        var low = 0
        var high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].bottom <= y { low = middle + 1 } else { high = middle }
        }
        if low >= lines.count { return lines.count - 1 }
        if low > 0, y < lines[low].top {
            let midpoint = (lines[low - 1].bottom + lines[low].top) / 2
            return y < midpoint ? low - 1 : low
        }
        return low
    }

    func lineIndex(forUTF16Offset offset: Int) -> Int? {
        guard !lines.isEmpty else { return nil }
        let clamped = min(max(0, offset), length)
        var low = 0
        var high = lines.count
        while low + 1 < high {
            let mid = (low + high) / 2
            if lines[mid].range.lowerBound <= clamped { low = mid } else { high = mid }
        }
        return low
    }

    func offset(closestTo point: CGPoint) -> Int {
        guard let index = lineIndex(nearestY: point.y) else { return 0 }
        if point.y < 0 { return 0 }
        if point.y >= size.height, index == lines.count - 1 { return length }
        let line = lines[index]

        if let byteRange = line.fastASCIIByteRange,
            let table = prepared.codeFontTable, table.uniformASCIIAdvance > 0
        {
            let contentLen = byteRange.count
            guard contentLen > 0 else { return line.range.lowerBound }
            let localOffset: Int
            if !line.hasTabs {
                let dx = point.x - line.x
                localOffset = dx <= 0 ? 0 : min(contentLen, Int((dx / table.uniformASCIIAdvance).rounded()))
            } else {
                let targetX = point.x - line.x
                let adv = table.uniformASCIIAdvance
                let tab = prepared.codeTabInterval
                localOffset =
                    prepared.text.utf8.withContiguousStorageIfAvailable { storage -> Int in
                        var curX: CGFloat = 0
                        for idx in byteRange {
                            let b = storage[idx]
                            let nextX =
                                b == 0x09
                                ? FontWidthTable.nextTabX(after: curX, tabInterval: tab, fallbackAdvance: adv)
                                : curX + adv
                            if targetX < (curX + nextX) / 2 { return idx - byteRange.lowerBound }
                            curX = nextX
                        }
                        return contentLen
                    } ?? contentLen
            }
            return line.range.lowerBound + min(localOffset, contentLen)
        }

        let shaped = shapedLine(at: index)
        let carets = shaped.caretOffsets
        let best: Int
        if !shaped.hasComplexBiDi, !carets.isEmpty {
            var low = 0
            var high = carets.count
            while low < high {
                let mid = (low + high) / 2
                if carets[mid] < point.x { low = mid + 1 } else { high = mid }
            }
            if low == 0 {
                best = 0
            } else if low >= carets.count {
                var idx = carets.count - 1
                while idx > 0, carets[idx - 1] == carets[idx] { idx -= 1 }
                best = idx
            } else {
                let rightDist = abs(carets[low] - point.x)
                let leftDist = abs(carets[low - 1] - point.x)
                var idx = leftDist <= rightDist ? low - 1 : low
                while idx > 0, carets[idx - 1] == carets[idx] { idx -= 1 }
                best = idx
            }
        } else {
            var chosen = 0
            var distance = CGFloat.infinity
            for (position, x) in carets.enumerated() where abs(x - point.x) < distance {
                distance = abs(x - point.x)
                chosen = position
            }
            best = chosen
        }
        let offset = line.range.lowerBound + best
        if offset == line.range.upperBound, line.endsWithNewline { return offset - 1 }
        return offset
    }

    func caretX(forLocalOffset localOffset: Int, inLineAt index: Int) -> CGFloat {
        let line = lines[index]
        if let byteRange = line.fastASCIIByteRange,
            let table = prepared.codeFontTable, table.uniformASCIIAdvance > 0
        {
            let clamped = min(max(0, localOffset), byteRange.count)
            if !line.hasTabs {
                return line.x + CGFloat(clamped) * table.uniformASCIIAdvance
            }
            let adv = table.uniformASCIIAdvance
            let tab = prepared.codeTabInterval
            if let fastX = prepared.text.utf8.withContiguousStorageIfAvailable({ storage -> CGFloat in
                let target = min(byteRange.upperBound, byteRange.lowerBound + clamped)
                var x: CGFloat = 0
                for idx in byteRange.lowerBound..<target {
                    x =
                        storage[idx] == 0x09
                        ? FontWidthTable.nextTabX(after: x, tabInterval: tab, fallbackAdvance: adv) : x + adv
                }
                return line.x + x
            }) {
                return fastX
            }
        }
        let carets = shapedLine(at: index).caretOffsets
        guard !carets.isEmpty else { return line.x }
        return carets[min(max(0, localOffset), carets.count - 1)]
    }

    func caretRect(for utf16Offset: Int) -> CGRect? {
        guard let index = lineIndex(forUTF16Offset: utf16Offset) else { return nil }
        let line = lines[index]
        let clamped = min(max(0, utf16Offset), length)
        let local = clamped - line.range.lowerBound
        let x = caretX(forLocalOffset: local, inLineAt: index)
        return CGRect(x: x, y: line.top, width: 2, height: line.height)
    }

    func isRightToLeft(at utf16Offset: Int) -> Bool? {
        lineIndex(forUTF16Offset: utf16Offset).map { lines[$0].bidiIsRTL }
    }

    func selectionRects(for range: Range<Int>) -> [CGRect] {
        guard !range.isEmpty, !lines.isEmpty else { return [] }
        var low = 0
        var high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].range.upperBound <= range.lowerBound { low = mid + 1 } else { high = mid }
        }
        guard low < lines.count, lines[low].range.lowerBound < range.upperBound else { return [] }

        var last = low
        var endHigh = lines.count
        while last + 1 < endHigh {
            let mid = (last + endHigh) / 2
            if lines[mid].range.lowerBound < range.upperBound { last = mid } else { endHigh = mid }
        }

        if last - low > 512 {
            var rects: [CGRect] = []
            rects.append(contentsOf: singleLineSelectionRects(at: low, range: range))
            let midTop = lines[low + 1].top
            let midBottom = lines[last].top
            if midBottom > midTop {
                rects.append(
                    CGRect(x: 0, y: midTop, width: max(size.width, lines[low].height / 3), height: midBottom - midTop))
            }
            rects.append(contentsOf: singleLineSelectionRects(at: last, range: range))
            return rects
        }

        var rects: [CGRect] = []
        rects.reserveCapacity(last - low + 1)
        for index in low...last {
            rects.append(contentsOf: singleLineSelectionRects(at: index, range: range))
        }
        return rects
    }

    private func singleLineSelectionRects(at index: Int, range: Range<Int>) -> [CGRect] {
        let line = lines[index]
        guard line.range.lowerBound < range.upperBound, line.range.upperBound > range.lowerBound else { return [] }
        let from = max(range.lowerBound, line.range.lowerBound) - line.range.lowerBound
        let to = min(range.upperBound, line.range.upperBound) - line.range.lowerBound
        var bottom = line.bottom
        if index + 1 < lines.count, lines[index + 1].top - line.bottom <= 4 {
            bottom = lines[index + 1].top
        }

        if from == 0 && to >= line.range.count {
            var width = max(0, line.width)
            if line.endsWithNewline && range.upperBound >= line.range.upperBound {
                width += line.height / 3
            }
            return [CGRect(x: line.x, y: line.top, width: width, height: bottom - line.top)]
        }

        if let byteRange = line.fastASCIIByteRange,
            let table = prepared.codeFontTable, table.uniformASCIIAdvance > 0
        {
            let contentLen = byteRange.count
            let x0 = caretX(forLocalOffset: min(from, contentLen), inLineAt: index)
            var x1 = caretX(forLocalOffset: min(to, contentLen), inLineAt: index)
            if line.endsWithNewline, range.upperBound >= line.range.upperBound {
                x1 += line.height / 3
            }
            return [CGRect(x: min(x0, x1), y: line.top, width: max(0, abs(x1 - x0)), height: bottom - line.top)]
        }

        let shaped = shapedLine(at: index)
        if shaped.hasComplexBiDi {
            let selStart = max(range.lowerBound, line.range.lowerBound)
            let selEnd = min(range.upperBound, line.range.upperBound)
            var lineRects: [CGRect] = []
            var runLeft = line.x
            for run in shaped.runs {
                let runRight = runLeft + run.visualWidth
                defer { runLeft = runRight }
                let lo = max(selStart, run.range.lowerBound)
                let hi = min(selEnd, run.range.upperBound)
                guard lo < hi else { continue }
                let loX: CGFloat
                let hiX: CGFloat
                if lo == run.range.lowerBound {
                    loX = run.isRightToLeft ? runRight : runLeft
                } else {
                    loX = shaped.caretOffsets[lo - line.range.lowerBound]
                }
                if hi == run.range.upperBound {
                    hiX = run.isRightToLeft ? runLeft : runRight
                } else {
                    hiX = shaped.caretOffsets[hi - line.range.lowerBound]
                }
                let minX = min(loX, hiX)
                let maxX = max(loX, hiX)
                guard maxX > minX else { continue }
                let rect = CGRect(x: minX, y: line.top, width: maxX - minX, height: bottom - line.top)
                if let last = lineRects.last, rect.minX <= last.maxX + 0.5 && rect.maxX >= last.minX - 0.5 {
                    lineRects[lineRects.count - 1] = last.union(rect)
                } else {
                    lineRects.append(rect)
                }
            }
            if !lineRects.isEmpty {
                if line.endsWithNewline, range.upperBound >= line.range.upperBound {
                    lineRects[lineRects.count - 1].size.width += line.height / 3
                }
                return lineRects
            }
        }

        let carets = shaped.caretOffsets
        var minX = min(carets[min(from, carets.count - 1)], carets[min(to, carets.count - 1)])
        var maxX = max(carets[min(from, carets.count - 1)], carets[min(to, carets.count - 1)])
        if line.endsWithNewline, range.upperBound >= line.range.upperBound {
            maxX += line.height / 3
        }
        if from == 0 { minX = min(minX, line.x) }
        return [CGRect(x: minX, y: line.top, width: max(0, maxX - minX), height: bottom - line.top)]
    }

    func link(at point: CGPoint) -> URL? {
        guard !links.isEmpty, let index = lineIndex(nearestY: point.y) else { return nil }
        let line = lines[index]
        guard line.hasInlineDecorations, point.y >= line.top, point.y < line.bottom else { return nil }
        let shaped = shapedLine(at: index)
        var runLeft = line.x
        for run in shaped.runs {
            let runRight = runLeft + run.visualWidth
            defer { runLeft = runRight }
            guard let link = run.linkIndex, links.indices.contains(link) else { continue }
            let minX: CGFloat
            let maxX: CGFloat
            if shaped.hasComplexBiDi {
                minX = runLeft
                maxX = runRight
            } else {
                let from = run.range.lowerBound - line.range.lowerBound
                let to = run.range.upperBound - line.range.lowerBound
                guard shaped.caretOffsets.indices.contains(from), shaped.caretOffsets.indices.contains(to) else {
                    continue
                }
                minX = min(shaped.caretOffsets[from], shaped.caretOffsets[to])
                maxX = max(shaped.caretOffsets[from], shaped.caretOffsets[to])
            }
            if point.x >= minX, point.x < maxX { return links[link] }
        }
        return nil
    }
}
