import CoreGraphics
import CoreText
import Foundation

extension PreparedText {
    /// Wrapping code lines up to this long are shaped to measure them; longer ones almost always
    /// wrap, and fitting reshapes those anyway.
    private static let measuredWrappingLineLength = 256

    // Inlined, this cold path slows the non-ASCII one by 2%.
    @inline(never)
    static func measureCoreTextHardLines(
        units: [UInt16], pStart: Int, nsString: NSString, runs: [StyledRun],
        runSlice: Range<Int>, tables: [FontWidthTable], hasBiDi: Bool, wraps: Bool
    ) -> [CoreTextHardLine] {
        let length = units.count
        var out: [CoreTextHardLine] = []
        var pos = 0
        var bidiIsRTL =
            hasBiDi && TextLayoutEngine.paragraphIsRTL(nsString, startingAt: pStart)
        var runCursor = runSlice.lowerBound
        while pos < length {
            var hardEnd = pos
            while hardEnd < length && !TextLayoutEngine.endsLine(units[hardEnd]) { hardEnd += 1 }
            let isHard = hardEnd < length
            if isHard {
                hardEnd =
                    units[hardEnd] == 0x0D && hardEnd + 1 < length && units[hardEnd + 1] == 0x0A
                    ? hardEnd + 2 : hardEnd + 1
            }
            let (width, metrics, columnWidth): (Float, LineFontMetrics, CGFloat)
            // Longer lines almost always wrap, and fitting reshapes those, so shaping them here is wasted. Only
            // fitting knows whether a non-breaking space at the end has room. A line that never wraps needs its width.
            let trailing = units[visibleEnd(in: units, from: pos, to: hardEnd)..<hardEnd]
            let isMeasured =
                hardEnd - pos <= Self.measuredWrappingLineLength && !trailing.contains(where: FontWidthTable.isNonBreakingSpace)
            if !hasBiDi,
                let ascii = tabbedASCIIWidth(
                    units: units, range: pos..<hardEnd, pStart: pStart, runs: runs,
                    runSlice: runSlice, runCursor: &runCursor, tables: tables)
            {
                (width, metrics, columnWidth) = ascii
            } else if !wraps || isMeasured {
                let dir: CTWritingDirection? =
                    hasBiDi ? (bidiIsRTL ? .rightToLeft : .leftToRight) : nil
                let slice = StyledText.attributedSlice(
                    of: nsString, range: (pStart + pos)..<(pStart + hardEnd), runs: runs,
                    baseWritingDirection: dir)
                let line = CTLineCreateWithAttributedString(slice)
                width = Float(LineFitter.visibleWidth(of: line, isRTL: bidiIsRTL))
                (metrics, columnWidth) = (LineFitter.metrics(of: line), 0)
            } else {
                (width, metrics, columnWidth) = (.infinity, .zero, 0)
            }
            out.append(
                .init(
                    start: Int32(pos), end: Int32(hardEnd), visibleWidth: width, columnWidth: columnWidth, metrics: metrics,
                    isHardBreak: isHard, bidiIsRTL: bidiIsRTL))
            if isHard, hasBiDi, hardEnd < length,
                TextLayoutEngine.isBiDiParagraphSeparator(units[hardEnd - 1])
            {
                bidiIsRTL = TextLayoutEngine.paragraphIsRTL(
                    nsString, startingAt: pStart + hardEnd)
            }
            pos = hardEnd
        }
        return out
    }

    // A tabbed ASCII line's width without Core Text, so wrapping lines are shaped only to break them. Nil when
    // it needs shaping: other characters, ligatures, or a tab past Core Text's default stops (12, every 28 pt).
    private static func tabbedASCIIWidth(
        units: [UInt16], range: Range<Int>, pStart: Int, runs: [StyledRun], runSlice: Range<Int>,
        runCursor: inout Int, tables: [FontWidthTable]
    ) -> (width: Float, metrics: LineFontMetrics, columnWidth: CGFloat)? {
        var end = range.upperBound
        while end > range.lowerBound,
            units[end - 1] == 0x20 || units[end - 1] == 0x09
                || TextLayoutEngine.endsLine(units[end - 1])
        { end -= 1 }
        while runCursor < runSlice.upperBound, runs[runCursor].range.upperBound - pStart <= range.lowerBound {
            runCursor += 1
        }
        guard runCursor < runSlice.upperBound else { return (0, .zero, 0) }
        let interval = runs[runCursor].tabInterval
        var metrics = LineFontMetrics.zero
        var x = 0.0
        var columnWidth: CGFloat?
        let hasTabs = units[range].contains(0x09)
        var idx = runCursor
        while idx < runSlice.upperBound {
            let run = runs[idx]
            let runLo = run.range.lowerBound - pStart
            if runLo >= range.upperBound { break }
            let runHi = run.range.upperBound - pStart
            let table = tables[idx - runSlice.lowerBound]
            let kerned = table.hasASCIIKerning ? StyledRun.kerningRange(ofRunAt: idx, in: runs) : 0..<0
            let kerningEnd = min(range.upperBound, kerned.upperBound - pStart)
            idx += 1
            let piece = range.clamped(to: runLo..<runHi)
            if piece.isEmpty { continue }
            if table.hasASCIILigatures || run.tabInterval != interval || run.style.tracking != 0
                || run.style.baselineOffset != 0
            {
                return nil
            }
            metrics.formMax(table.baseMetrics)
            let advance = table.hasASCIIKerning ? 0 : table.uniformASCIIAdvance
            columnWidth = columnWidth == nil || columnWidth == advance ? advance : 0
            for i in piece.clamped(to: range.lowerBound..<end) {
                let c = Int(units[i])
                if c == 0x09 {
                    x = FontWidthTable.nextTabX(
                        after: x, tabInterval: interval > 0 ? interval : FontWidthTable.coreTextTabInterval)
                    if interval <= 0, x > FontWidthTable.coreTextTabInterval * FontWidthTable.coreTextTabStopCount {
                        return nil
                    }
                } else if c >= 0x20 && c < 0x7F {
                    x += Double(table.asciiWidths[c])
                    if i + 1 < kerningEnd, (0x20..<0x7F).contains(units[i + 1]) {
                        x += Double(table.asciiKern[FontWidthTable.kernIndex(c, Int(units[i + 1]))])
                        if c == 0x3A, i > range.lowerBound, kerned.contains(pStart + i - 1) {
                            x += Double(table.raisedColonShift(Int(units[i - 1]), Int(units[i + 1])))
                        }
                    }
                } else {
                    return nil
                }
            }
        }
        return (Float(x), metrics, hasTabs ? 0 : columnWidth ?? 0)
    }
}
