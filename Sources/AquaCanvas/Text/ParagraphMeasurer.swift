import CoreGraphics
import CoreText
import Foundation

// Advance and font metrics per UTF-16 unit of a paragraph with non-ASCII text, which PreparedText sums into
// segments. Pure-ASCII windows come from FontWidthTable and the rest is shaped by Core Text in bounded
// windows. Mutating methods rather than nested functions over shared locals, which pay a dynamic exclusivity
// check per access.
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
    private let tables: [FontWidthTable]  // one per run in `runSlice`
    private var asciiRun = 0  // spans are measured in order

    init(
        units: [UInt16], text: NSString, start: Int, runs: [StyledRun], runSlice: Range<Int>, tables: [FontWidthTable]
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

    @inline(__always)
    private static func isSafeASCII(_ unit: UInt16) -> Bool {
        (unit >= 0x20 && unit < 0x7F) || unit == 0x0A
    }

    // Shapes non-ASCII or bidi text in bounded windows with context on each side. A window that is
    // plain ASCII (context included) comes straight from the width table.
    mutating func measure(hasBiDi: Bool) {
        let count = units.count
        var direction: CTWritingDirection? =
            hasBiDi ? (TextLayoutEngine.bidiParagraphIsRTL(text, startingAt: start) ? .rightToLeft : .leftToRight) : nil
        var windowStart = 0
        while windowStart < count {
            var windowEnd = min(count, windowStart + Self.window)
            for k in windowStart..<windowEnd where TextLayoutEngine.endsLine(units[k]) {
                windowEnd = k + 1
                break
            }
            let low =
                windowStart > 0 && !TextLayoutEngine.endsLine(units[windowStart - 1])
                ? max(0, windowStart - Self.context) : windowStart
            var high = min(count, windowEnd + Self.context)
            for k in windowEnd..<high where TextLayoutEngine.endsLine(units[k]) {
                high = k
                break
            }
            if !hasBiDi && units[low..<high].allSatisfy(Self.isSafeASCII) {
                measureASCII(windowStart..<windowEnd)
                windowStart = windowEnd
                continue
            }
            let slice = StyledText.attributedSlice(
                of: text, range: (start + low)..<(start + high), runs: runs, baseWritingDirection: direction)
            accumulate(CTLineCreateWithAttributedString(slice), valid: windowStart..<windowEnd, fixesRTL: true) {
                low + $0
            }
            fillClusterMetrics(windowStart..<windowEnd)
            if hasBiDi && windowEnd < count && TextLayoutEngine.isBiDiParagraphSeparator(units[windowEnd - 1]) {
                direction =
                    TextLayoutEngine.bidiParagraphIsRTL(text, startingAt: start + windowEnd) ? .rightToLeft : .leftToRight
            }
            windowStart = windowEnd
        }
    }

    private mutating func measureASCII(_ span: Range<Int>) {
        var unit = span.lowerBound
        while unit < span.upperBound {
            while asciiRun + 1 < tables.count, start + unit >= runs[runSlice.lowerBound + asciiRun].range.upperBound {
                asciiRun += 1
            }
            let runUpper = runs[runSlice.lowerBound + asciiRun].range.upperBound
            let table = tables[asciiRun]
            let chunkEnd = min(span.upperBound, max(unit + 1, runUpper - start))
            for j in unit..<chunkEnd {
                metrics[j] = table.baseMetrics
                let code = Int(units[j])
                if code == 0x0A { continue }
                var width = table.asciiWidths[code]
                if table.hasASCIIKerning, start + j + 1 < runUpper, j + 1 < units.count {
                    let next = Int(units[j + 1])
                    if next != 0x0A && next < 128 { width += table.asciiKern[code &* 128 &+ next] }
                }
                widths[j] = width
            }
            unit = chunkEnd
        }
    }

    // A cluster start Core Text gave no glyph (a line break, or a unit drawn by its neighbour's glyph) takes
    // its run's font metrics, so a line made only of such units still has a height.
    private mutating func fillClusterMetrics(_ range: Range<Int>) {
        var runIndex = runSlice.lowerBound
        for unit in range
        where metrics[unit].isZero && units[unit] != 0x2060 && TextLayoutEngine.startsCluster(text, at: start + unit) {
            while runIndex + 1 < runSlice.upperBound, start + unit >= runs[runIndex].range.upperBound { runIndex += 1 }
            metrics[unit] = tables[runIndex - runSlice.lowerBound].baseMetrics
        }
    }

    private mutating func accumulate(
        _ line: CTLine, valid: Range<Int>, fixesRTL: Bool, unitForStringIndex: (CFIndex) -> Int
    ) {
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let glyphCount = CTRunGetGlyphCount(run)
            guard glyphCount > 0 else { continue }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let runWidth = CTRunGetTypographicBounds(run, CFRange(), &ascent, &descent, &leading)
            let runMetrics = LineFontMetrics(ascent: Float(ascent), descent: Float(descent), leading: Float(leading))
            let isRTL = fixesRTL && CTRunGetStatus(run).contains(.rightToLeft)

            func add(_ positions: UnsafePointer<CGPoint>, _ indices: UnsafePointer<CFIndex>) {
                let runRight = Double(positions[0].x) + runWidth
                for glyph in 0..<glyphCount {
                    let width =
                        glyph + 1 < glyphCount
                        ? Double(positions[glyph + 1].x - positions[glyph].x) : runRight - Double(positions[glyph].x)
                    let index =
                        isRTL && width < 0 && glyph > 0 && indices[glyph - 1] > indices[glyph]
                        ? indices[glyph - 1] : indices[glyph]
                    let unit = unitForStringIndex(index)
                    guard valid.contains(unit) else { continue }
                    widths[unit] += Float(width)
                    metrics[unit].formMax(runMetrics)
                }
            }

            if let positions = CTRunGetPositionsPtr(run), let indices = CTRunGetStringIndicesPtr(run) {
                add(positions, indices)
            } else {
                var positions = [CGPoint](repeating: .zero, count: glyphCount)
                var indices = [CFIndex](repeating: 0, count: glyphCount)
                CTRunGetPositions(run, CFRange(), &positions)
                CTRunGetStringIndices(run, CFRange(), &indices)
                add(positions, indices)
            }
        }
    }
}
