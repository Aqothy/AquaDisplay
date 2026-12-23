import CoreGraphics
import CoreText
import Foundation

// Advance and font metrics per UTF-16 unit of a non-ASCII paragraph. Mutating methods avoid Swift's dynamic
// exclusivity checks on shared locals inside hot loops.
struct ParagraphMeasurer {
    private static let window = 2_048
    private static let context = 64

    let units: [UInt16]
    private(set) var widths: [Float]
    private(set) var metrics: [LineFontMetrics]
    private let text: NSString
    private let start: Int
    private let runs: [StyledRun]
    private let runSlice: Range<Int>
    private let tables: [FontWidthTable]
    private var asciiRun = 0
    private var clusterRun = 0

    init(
        units: [UInt16], text: NSString, start: Int, runs: [StyledRun], runSlice: Range<Int>,
        tables: [FontWidthTable]
    ) {
        self.units = units
        widths = [Float](repeating: 0, count: units.count)
        metrics = [LineFontMetrics](repeating: .zero, count: units.count)
        self.text = text
        self.start = start
        self.runs = runs
        self.runSlice = runSlice
        self.tables = tables
    }

    @inline(__always) private static func isSafeASCII(_ u: UInt16) -> Bool {
        (u >= 0x20 && u < 0x7F) || u == 0x0A || u == 0x0D
    }

    mutating func measure(hasBiDi: Bool, nonASCIICount: Int) {
        if !hasBiDi && nonASCIICount * 2 < units.count
            && !tables.contains(where: \.hasASCIILigatures)
        {
            measureSparse()
            return
        }
        let count = units.count
        var direction: CTWritingDirection? =
            hasBiDi
            ? (TextLayoutEngine.paragraphIsRTL(text, startingAt: start)
                ? .rightToLeft : .leftToRight) : nil
        var windowStart = 0
        while windowStart < count {
            var windowEnd = min(count, windowStart + Self.window)
            for k in windowStart..<windowEnd where TextLayoutEngine.endsLine(units[k]) {
                windowEnd =
                    units[k] == 0x0D && k + 1 < count && units[k + 1] == 0x0A ? k + 2 : k + 1
                break
            }
            let low =
                windowStart > 0 && !TextLayoutEngine.endsLine(units[windowStart - 1])
                ? max(0, windowStart - Self.context) : windowStart
            var high =
                windowEnd < count && !TextLayoutEngine.endsLine(units[windowEnd - 1])
                ? min(count, windowEnd + Self.context) : windowEnd
            for k in windowEnd..<high where TextLayoutEngine.endsLine(units[k]) {
                high = k
                break
            }
            let slice = StyledText.attributedSlice(
                of: text, range: (start + low)..<(start + high), runs: runs,
                baseWritingDirection: direction)
            accumulate(
                CTLineCreateWithAttributedString(slice),
                isRTL: direction == .rightToLeft,
                valid: windowStart..<windowEnd
            ) { low + $0 }
            fillClusterMetrics(windowStart..<windowEnd)
            if hasBiDi && windowEnd < count
                && TextLayoutEngine.isBiDiParagraphSeparator(units[windowEnd - 1])
            {
                direction =
                    TextLayoutEngine.paragraphIsRTL(text, startingAt: start + windowEnd)
                    ? .rightToLeft : .leftToRight
            }
            windowStart = windowEnd
        }
    }

    // Pure-ASCII words come straight from FontWidthTable; unique non-ASCII tokens batch into U+FFFC-separated CTLines.
    private mutating func measureSparse() {
        let count = units.count
        var batch: [SparseToken] = []
        var batchLen = 0
        var pos = 0
        var runCursor = runSlice.lowerBound

        while pos < count {
            let tokStart = pos
            var isASCII = true
            if units[pos] == 0x20, pos + 1 < count, units[pos + 1] >= 0x80 {
                isASCII = false
                pos += 1
            }
            while pos < count {
                let u = units[pos]
                pos += 1
                if u == 0x20 || u == 0x0A || u == 0x0D { break }
                if !Self.isSafeASCII(u) { isASCII = false }
            }
            var tokEnd = pos
            if isASCII, tokEnd - 1 > tokStart, units[tokEnd - 1] == 0x20, tokEnd < count,
                units[tokEnd] >= 0x80
            {
                tokEnd -= 1
                pos = tokEnd
            }
            if isASCII {
                measureASCII(tokStart..<tokEnd)
                continue
            }

            let tokLen = tokEnd - tokStart
            while runCursor + 1 < runSlice.upperBound,
                runs[runCursor].range.upperBound <= start + tokStart
            { runCursor += 1 }
            let tblIdx = runCursor - runSlice.lowerBound
            let runEnd = runs[runCursor].range.upperBound - start
            var shapedEnd = tokEnd
            var lastRun = runCursor
            while runs[lastRun].range.upperBound < start + tokEnd { lastRun += 1 }
            if units[tokEnd - 1] == 0x20,
                tokEnd < min(count, StyledRun.kerningRange(ofRunAt: lastRun, in: runs).upperBound - start)
            {
                // The space is kerned with what follows it, and can share its font if this one lacks both words.
                let (next, table) = (units[tokEnd], tables[lastRun - runSlice.lowerBound])
                let changesSpace =
                    next < 0x80
                    ? table.hasASCIIKerning && table.asciiKern[FontWidthTable.kernIndex(0x20, Int(next))] != 0
                    : !UTF16.isLeadSurrogate(next)
                if changesSpace { shapedEnd += 1 }
            }
            var cacheKey: [UInt16]?
            if tokLen <= 64, runEnd >= tokEnd {
                let key = Array(units[tokStart..<shapedEnd])
                if let cached = tables[tblIdx].cachedSparseWord(for: key) {
                    for k in 0..<tokLen {
                        widths[tokStart + k] = cached.widths[k]
                        metrics[tokStart + k] = cached.metrics[k]
                    }
                    continue
                }
                cacheKey = key
            }
            if tokLen > Self.window {
                var s = tokStart
                while s < tokEnd {
                    let e = min(tokEnd, s + Self.window)
                    let (low, high) = (
                        max(tokStart, s - Self.context), min(shapedEnd, e + Self.context)
                    )
                    let slice = StyledText.attributedSlice(
                        of: text, range: (start + low)..<(start + high), runs: runs)
                    accumulate(CTLineCreateWithAttributedString(slice), valid: s..<e) { low + $0 }
                    fillClusterMetrics(s..<e)
                    s = e
                }
                continue
            }
            if batchLen + tokLen + (batch.isEmpty ? 0 : 1) > Self.window {
                flushSparseBatch(&batch, &batchLen)
            }
            if !batch.isEmpty { batchLen += 1 }
            batch.append(SparseToken(span: tokStart..<tokEnd, shapedEnd: shapedEnd, tableIndex: tblIdx, cacheKey: cacheKey))
            batchLen += shapedEnd - tokStart
        }
        flushSparseBatch(&batch, &batchLen)
    }

    private struct SparseToken {
        let span: Range<Int>
        let shapedEnd: Int
        let tableIndex: Int
        let cacheKey: [UInt16]?
    }

    private mutating func flushSparseBatch(_ batch: inout [SparseToken], _ batchLen: inout Int) {
        guard !batch.isEmpty,
            let attributed = CFAttributedStringCreateMutable(nil, batchLen)
        else { return }
        let cfText = text as CFString
        var map: [Int] = []  // Paragraph unit per batch unit, -1 for separators.
        map.reserveCapacity(batchLen)
        var runIdx = runSlice.lowerBound + (batch.first?.tableIndex ?? 0)

        CFAttributedStringBeginEditing(attributed)
        for item in batch {
            let span = item.span
            if !map.isEmpty {
                CFAttributedStringReplaceString(
                    attributed, CFRange(location: map.count, length: 0), "\u{FFFC}" as CFString)
                CFAttributedStringSetAttribute(
                    attributed, CFRange(location: map.count, length: 1), kCTFontAttributeName,
                    runs[runIdx].font.font)
                map.append(-1)
            }
            let global = (start + span.lowerBound)..<(start + item.shapedEnd)
            CFAttributedStringReplaceString(
                attributed, CFRange(location: map.count, length: 0),
                CFStringCreateWithSubstring(
                    nil, cfText, CFRange(location: global.lowerBound, length: global.count)))
            while runs[runIdx].range.upperBound <= global.lowerBound { runIdx += 1 }
            for run in runs[runIdx..<runSlice.upperBound] {
                let piece = run.range.clamped(to: global)
                if piece.isEmpty { break }
                CFAttributedStringSetAttribute(
                    attributed,
                    CFRange(
                        location: map.count + piece.lowerBound - global.lowerBound,
                        length: piece.count), kCTFontAttributeName, run.font.font)
            }
            map.append(contentsOf: span)
            if item.shapedEnd > span.upperBound { map.append(-1) }
        }
        CFAttributedStringEndEditing(attributed)

        accumulate(CTLineCreateWithAttributedString(attributed), valid: 0..<units.count) { map[$0] }
        for item in batch {
            fillClusterMetrics(item.span)
            if let key = item.cacheKey {
                tables[item.tableIndex].storeSparseWord(
                    .init(widths: Array(widths[item.span]), metrics: Array(metrics[item.span])),
                    for: key)
            }
        }
        batch.removeAll(keepingCapacity: true)
        batchLen = 0
    }

    private mutating func measureASCII(_ span: Range<Int>) {
        var unit = span.lowerBound
        while unit < span.upperBound {
            while asciiRun + 1 < tables.count,
                start + unit >= runs[runSlice.lowerBound + asciiRun].range.upperBound
            { asciiRun += 1 }
            let runUpper = runs[runSlice.lowerBound + asciiRun].range.upperBound
            let table = tables[asciiRun]
            let kerned =
                table.hasASCIIKerning
                ? StyledRun.kerningRange(ofRunAt: runSlice.lowerBound + asciiRun, in: runs) : 0..<0
            let kerningEnd = min(units.count, kerned.upperBound - start)
            let chunkEnd = min(span.upperBound, max(unit + 1, runUpper - start))
            for j in unit..<chunkEnd {
                metrics[j] = table.baseMetrics
                let code = Int(units[j])
                var w = table.asciiWidths[code]
                if j + 1 < kerningEnd, units[j + 1] < FontWidthTable.asciiCount {
                    w += table.asciiKern[FontWidthTable.kernIndex(code, Int(units[j + 1]))]
                    if code == 0x3A, j > 0, kerned.contains(start + j - 1) {
                        w += table.raisedColonShift(Int(units[j - 1]), Int(units[j + 1]))
                    }
                }
                widths[j] = w
            }
            unit = chunkEnd
        }
    }

    // A cluster start Core Text gave no glyph takes its run's font metrics so lines of only such units keep height.
    // Advances across each composed cluster in one step so giant ZWJ/combining-mark clusters stay O(N).
    private mutating func fillClusterMetrics(_ range: Range<Int>) {
        var runIndex = runSlice.lowerBound + clusterRun
        if start + range.lowerBound < runs[runIndex].range.lowerBound {
            runIndex = runSlice.lowerBound
        }
        var unit = range.lowerBound
        while unit < range.upperBound {
            guard metrics[unit].isZero && !FontWidthTable.isTrailingIgnorable(units[unit]) else {
                unit += 1
                continue
            }
            let cluster = TextLayoutEngine.clusterRange(in: text, at: start + unit)
            if cluster.location == start + unit {
                while runIndex + 1 < runSlice.upperBound,
                    start + unit >= runs[runIndex].range.upperBound
                { runIndex += 1 }
                metrics[unit] = tables[runIndex - runSlice.lowerBound].baseMetrics
            }
            unit = max(unit + 1, min(range.upperBound, NSMaxRange(cluster) - start))
        }
        clusterRun = runIndex - runSlice.lowerBound
    }

    private mutating func accumulate(
        _ line: CTLine, isRTL lineIsRTL: Bool = false, valid: Range<Int>,
        unitForStringIndex: (CFIndex) -> Int
    ) {
        var runOriginX = Double(TextLayoutEngine.visualStartX(of: line, lineX: 0, isRTL: lineIsRTL))
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let glyphCount = CTRunGetGlyphCount(run)
            guard glyphCount > 0 else { continue }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let runWidth = CTRunGetTypographicBounds(run, CFRange(), &ascent, &descent, &leading)
            let runStart = runOriginX
            let runRight = runStart + runWidth
            runOriginX = runRight
            let runMetrics = LineFontMetrics(
                ascent: Float(ascent), descent: Float(descent), leading: Float(leading))
            let isRTL = CTRunGetStatus(run).contains(.rightToLeft)
            func add(_ positions: UnsafePointer<CGPoint>, _ indices: UnsafePointer<CFIndex>) {
                for g in 0..<glyphCount {
                    let prevX = g == 0 ? runStart : Double(positions[g].x)
                    let nextX = g + 1 < glyphCount ? Double(positions[g + 1].x) : runRight
                    let w = nextX - prevX
                    let prevIdx = g > 0 ? indices[g - 1] : indices[g]
                    let idx = isRTL && w < 0 && prevIdx > indices[g] ? prevIdx : indices[g]
                    var unit = unitForStringIndex(idx)
                    if isRTL, w > 0, prevIdx > indices[g],
                        valid.contains(unit),
                        let scalar = Unicode.Scalar(units[unit]),
                        scalar.properties.generalCategory == .nonspacingMark
                    {
                        let prevUnit = unitForStringIndex(prevIdx)
                        if valid.contains(prevUnit),
                            FontWidthTable.isTrailingWhitespace(units[prevUnit])
                        {
                            unit = prevUnit
                        }
                    }
                    guard valid.contains(unit) else { continue }
                    widths[unit] += Float(w)
                    metrics[unit].formMax(runMetrics)
                }
            }
            if let p = CTRunGetPositionsPtr(run), let idx = CTRunGetStringIndicesPtr(run) {
                add(p, idx)
            } else {
                var p = [CGPoint](repeating: .zero, count: glyphCount)
                var idx = [CFIndex](repeating: 0, count: glyphCount)
                CTRunGetPositions(run, CFRange(), &p)
                CTRunGetStringIndices(run, CFRange(), &idx)
                add(p, idx)
            }
        }
    }
}
