import CoreGraphics
import CoreText
import Foundation

// Advance and font metrics per UTF-16 unit of a paragraph, from its start to its end. They are measured a piece at
// a time, because all of them take 16 bytes per unit. Mutating methods avoid Swift's dynamic exclusivity checks on
// shared locals inside hot loops.
struct ParagraphMeasurer {
    private static let window = 2_048
    private static let context = 64
    private static let pieceLength = 16_384

    /// Values for the units measured last.
    private struct Piece<Value> {
        private(set) var units = 0..<0
        private var values: [Value] = []

        mutating func start(_ range: Range<Int>, with value: Value) {
            values.removeAll(keepingCapacity: true)
            units = range.lowerBound..<range.lowerBound
            extend(to: range.upperBound, with: value)
        }

        mutating func extend(to end: Int, with value: Value) {
            guard end > units.upperBound else { return }
            values.append(contentsOf: repeatElement(value, count: end - units.upperBound))
            units = units.lowerBound..<end
        }

        subscript(unit: Int) -> Value {
            @inline(__always) get { values[unit - units.lowerBound] }
            @inline(__always) _modify { yield &values[unit - units.lowerBound] }
        }
    }

    let units: [UInt16]
    private var widths = Piece<Float>()
    private var metrics = Piece<LineFontMetrics>()
    private var nextUnit = 0
    private let isSparse: Bool
    /// The direction of the text at the next piece, if there is any right-to-left text.
    private var direction: CTWritingDirection?
    private let preparedID: UInt64
    private let text: NSString
    private let start: Int
    private let runs: [StyledRun]
    private let runSlice: Range<Int>
    private let tables: [FontWidthTable]
    private var asciiRun = 0
    private var sparseRun: Int
    private var clusterRun = 0

    /// From the start of the line at `first`, whose direction is `isRTL` if there is any right-to-left text.
    init(
        units: [UInt16], from first: Int, preparedID: UInt64, text: NSString, start: Int, runs: [StyledRun], runSlice: Range<Int>,
        tables: [FontWidthTable], isRTL: Bool?, nonASCIICount: Int, hasAttachments: Bool
    ) {
        self.units = units
        nextUnit = first
        widths.start(first..<first, with: 0)
        metrics.start(first..<first, with: .zero)
        // Core Text measures attachments with the text around them, as it draws them.
        isSparse =
            isRTL == nil && nonASCIICount * 2 < units.count && !hasAttachments && !tables.contains(where: \.hasASCIILigatures)
        direction = isRTL.map { $0 ? .rightToLeft : .leftToRight }
        sparseRun = runSlice.lowerBound
        self.preparedID = preparedID
        self.text = text
        self.start = start
        self.runs = runs
        self.runSlice = runSlice
        self.tables = tables
    }

    @inline(__always) private static func isSafeASCII(_ u: UInt16) -> Bool {
        (u >= 0x20 && u < 0x7F) || u == 0x0A || u == 0x0D
    }

    /// The width and metrics of the next unit.
    @inline(__always)
    mutating func next() -> (width: Float, metrics: LineFontMetrics) {
        if nextUnit == widths.units.upperBound {
            if isSparse { measureSparsePiece() } else { measureWindow() }
        }
        defer { nextUnit += 1 }
        return (widths[nextUnit], metrics[nextUnit])
    }

    /// The width and metrics of the units up to `end`, and how wide they are up to `visibleEnd`.
    mutating func nextSegment(to end: Int, visibleEnd: Int) -> (total: Double, visible: Double, metrics: LineFontMetrics) {
        var (total, visible, segmentMetrics) = (0.0, 0.0, LineFontMetrics.zero)
        while nextUnit < end {
            let unit = nextUnit
            let (width, unitMetrics) = next()
            segmentMetrics.formMax(unitMetrics)
            if TextLayoutEngine.endsLine(units[unit]) { continue }
            total += Double(width)
            if unit < visibleEnd { visible = total }
        }
        return (total, visible, segmentMetrics)
    }

    private mutating func measureWindow() {
        let count = units.count
        let windowStart = nextUnit
        var windowEnd = min(count, windowStart + Self.window)
        for k in windowStart..<windowEnd where TextLayoutEngine.endsLine(units[k]) {
            windowEnd =
                units[k] == 0x0D && k + 1 < count && units[k + 1] == 0x0A ? k + 2 : k + 1
            break
        }
        widths.start(windowStart..<windowEnd, with: 0)
        metrics.start(windowStart..<windowEnd, with: .zero)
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
        let typesetter = CTTypesetterCreateWithAttributedString(slice)
        accumulate(
            CTTypesetterCreateLine(typesetter, CFRange()),
            isRTL: direction == .rightToLeft,
            valid: windowStart..<windowEnd
        ) { low + $0 }
        fillClusterMetrics(windowStart..<windowEnd)
        // Lines are drawn from it if it has all of them, and all of the text that decides their order.
        func isEnd(_ offset: Int) -> Bool {
            if direction == nil { return offset == 0 || offset == count || TextLayoutEngine.endsLine(units[offset - 1]) }
            return start + offset == 0 || start + offset == text.length
                || TextLayoutEngine.isBiDiParagraphSeparator(text.character(at: start + offset - 1))
        }
        if isEnd(low), isEnd(high) {
            LineShaper.keep(typesetter, of: (start + low)..<(start + high), direction, preparedID: preparedID)
        }
        if direction != nil && windowEnd < count
            && TextLayoutEngine.isBiDiParagraphSeparator(units[windowEnd - 1])
        {
            direction =
                TextLayoutEngine.paragraphIsRTL(text, startingAt: start + windowEnd)
                ? .rightToLeft : .leftToRight
        }
    }

    // Pure-ASCII words come straight from FontWidthTable; unique non-ASCII tokens batch into U+FFFC-separated CTLines.
    private mutating func measureSparsePiece() {
        let count = units.count
        var batch: [SparseToken] = []
        var batchLen = 0
        var pos = nextUnit
        let pieceEnd = min(count, pos + Self.pieceLength)
        widths.start(pos..<pieceEnd, with: 0)
        metrics.start(pos..<pieceEnd, with: .zero)

        var asciiStart: Int?
        while pos < pieceEnd {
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
                if isASCII, pos - tokStart == Self.pieceLength { break }
            }
            var tokEnd = pos
            if isASCII, tokEnd - 1 > tokStart, units[tokEnd - 1] == 0x20, tokEnd < count,
                units[tokEnd] >= 0x80
            {
                tokEnd -= 1
                pos = tokEnd
            }
            widths.extend(to: tokEnd, with: 0)
            metrics.extend(to: tokEnd, with: .zero)
            if isASCII {
                if asciiStart == nil { asciiStart = tokStart }
                continue
            }
            if let pending = asciiStart {
                measureASCII(pending..<tokStart)
                asciiStart = nil
            }

            let tokLen = tokEnd - tokStart
            while sparseRun + 1 < runSlice.upperBound,
                runs[sparseRun].range.upperBound <= start + tokStart
            { sparseRun += 1 }
            let tblIdx = sparseRun - runSlice.lowerBound
            let runEnd = runs[sparseRun].range.upperBound - start
            var shapedEnd = tokEnd
            var lastRun = sparseRun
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
        if let pending = asciiStart { measureASCII(pending..<pos) }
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
                    .init(widths: item.span.map { widths[$0] }, metrics: item.span.map { metrics[$0] }),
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
            let kerned = StyledRun.kerningRange(
                ofRunAt: runSlice.lowerBound + asciiRun, in: runs, from: start, count: units.count, table: table)
            let chunkEnd = min(span.upperBound, max(unit + 1, runUpper - start))
            for j in unit..<chunkEnd {
                metrics[j] = table.baseMetrics
                widths[j] = table.asciiWidth(at: j, in: units, kerned: kerned)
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
