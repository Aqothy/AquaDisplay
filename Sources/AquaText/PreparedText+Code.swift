import CoreGraphics
import CoreText
import Foundation

extension PreparedText {
    /// Wrapping code lines up to this long are shaped to measure them; longer ones almost always
    /// wrap, and fitting reshapes those anyway.
    private static let measuredWrappingLineLength = 256

    static func scanCodeLines(
        code: String, table: FontWidthTable, tabInterval: CGFloat
    ) -> (lines: [CodeLine], hasBiDi: Bool, hasTallGlyphs: Bool, text: String) {
        var lines: [CodeLine] = []
        var totalUTF16 = 0
        var anyBiDi = false
        var anyTallGlyph = false
        let uniformAdv = table.uniformASCIIAdvance

        func scanBytes(_ bytes: UnsafeBufferPointer<UInt8>) {
            guard let base = bytes.baseAddress else { return }
            let count = bytes.count
            var idx = 0
            var lineByteStart = 0
            var lineUTF16Start = 0
            var textStart = 0  // After the line's last tab, for uniform-width fonts.
            var colX: CGFloat = 0
            var visibleX: CGFloat = 0
            var lineIsPureASCII = true
            var lineHasTabs = false
            let (spVec, hiVec) = (SIMD16<UInt8>(repeating: 0x20), SIMD16<UInt8>(repeating: 0x7E))

            // Uniform-width text is measured by its length, up to the next tab or line end.
            func advanceUniformText(to end: Int) {
                var visibleEnd = end
                while visibleEnd > textStart && base[visibleEnd - 1] == 0x20 { visibleEnd -= 1 }
                if visibleEnd > textStart {
                    visibleX = colX + CGFloat(visibleEnd - textStart) * uniformAdv
                }
                colX += CGFloat(end - textStart) * uniformAdv
            }

            func finishLine(contentEndByte: Int, lineEndUTF16: Int, endsWithNewline: Bool) {
                let width: CGFloat
                if lineIsPureASCII, uniformAdv > 0 {
                    advanceUniformText(to: contentEndByte)
                    width = visibleX
                } else {
                    let measured = Self.measureCodeLine(
                        bytes: UnsafeBufferPointer(rebasing: bytes[lineByteStart..<contentEndByte]),
                        table: table, tabInterval: tabInterval)
                    width = CGFloat(measured.width)
                    if measured.hasBiDi { anyBiDi = true }
                    if measured.hasTallGlyphs { anyTallGlyph = true }
                }
                lines.append(
                    CodeLine(
                        byteRange: lineByteStart..<contentEndByte,
                        utf16Range: lineUTF16Start..<lineEndUTF16,
                        width: width, isPureASCII: lineIsPureASCII, hasTabs: lineHasTabs,
                        endsWithNewline: endsWithNewline))
            }

            func lineBreakLength(at idx: Int) -> (bytes: Int, utf16: Int)? {
                switch base[idx] {
                case 0x0A: (1, 1)
                case 0x0D: idx + 1 < count && base[idx + 1] == 0x0A ? (2, 2) : (1, 1)
                case 0xE2 where idx + 2 < count && base[idx + 1] == 0x80 && base[idx + 2] & 0xFE == 0xA8:
                    (3, 1)  // U+2028 and U+2029.
                default: nil
                }
            }

            while idx < count {
                // Skips printable ASCII in uniform-width fonts, 16 bytes at a time.
                if uniformAdv > 0 {
                    let runStart = idx
                    while idx + 16 <= count {
                        let v = UnsafeRawPointer(base + idx).loadUnaligned(as: SIMD16<UInt8>.self)
                        if any((v .< spVec) .| (v .> hiVec)) { break }
                        idx += 16
                    }
                    while idx < count, base[idx] >= 0x20, base[idx] <= 0x7E { idx += 1 }
                    totalUTF16 += idx - runStart
                    if idx >= count { break }
                }
                let b = base[idx]
                if let length = lineBreakLength(at: idx) {
                    totalUTF16 += length.utf16
                    finishLine(contentEndByte: idx, lineEndUTF16: totalUTF16, endsWithNewline: true)
                    idx += length.bytes
                    lineByteStart = idx
                    lineUTF16Start = totalUTF16
                    textStart = idx
                    colX = 0
                    visibleX = 0
                    lineIsPureASCII = true
                    lineHasTabs = false
                } else if b < 0x80 {
                    if b == 0x09 {
                        advanceUniformText(to: idx)
                        textStart = idx + 1
                        lineHasTabs = true
                        colX = FontWidthTable.nextTabX(after: colX, tabInterval: tabInterval)
                    } else if b < 0x20 || b == 0x7F {
                        lineIsPureASCII = false
                    }
                    totalUTF16 += 1
                    idx += 1
                } else {
                    lineIsPureASCII = false
                    let charLen = b < 0xE0 ? 2 : (b < 0xF0 ? 3 : 4)
                    totalUTF16 += charLen == 4 ? 2 : 1
                    idx = min(count, idx + charLen)
                }
            }
            if lineByteStart < count {
                finishLine(contentEndByte: count, lineEndUTF16: totalUTF16, endsWithNewline: false)
            }
        }

        var contiguous = code
        contiguous.withUTF8(scanBytes)
        return (lines, anyBiDi, anyTallGlyph, contiguous)
    }

    func fitCode(_ codeLines: [CodeLine], table: FontWidthTable, width: CGFloat) -> TextLayout {
        let metrics = table.baseMetrics
        let lineHeight = options.fixedLineHeight ?? metrics.lineHeight
        let baselineShift =
            (lineHeight - CGFloat(metrics.ascent) - CGFloat(metrics.descent)) / 2
            + CGFloat(metrics.ascent)
        let usesFastBytes = table.uniformASCIIAdvance > 0
        var lines: [TextLine] = []
        lines.reserveCapacity(codeLines.count)
        var maxWidth: CGFloat = 0
        for (i, line) in codeLines.enumerated() {
            let top = CGFloat(i) * lineHeight
            maxWidth = max(maxWidth, line.width)
            lines.append(
                TextLine(
                    top: top, baseline: top + baselineShift, height: lineHeight, x: 0,
                    width: line.width,
                    range: line.utf16Range, isParagraphStart: i == 0,
                    endsWithNewline: line.endsWithNewline,
                    fastASCIIByteRange: line.isPureASCII && usesFastBytes ? line.byteRange : nil,
                    hasTabs: line.hasTabs))
        }
        return TextLayout(
            prepared: self, availableWidth: width,
            size: CGSize(
                width: ceil(maxWidth), height: ceil(CGFloat(codeLines.count) * lineHeight)),
            lines: lines)
    }

    private static func measureCodeLine(
        bytes: UnsafeBufferPointer<UInt8>, table: FontWidthTable, tabInterval: CGFloat
    ) -> (width: Double, hasBiDi: Bool, hasTallGlyphs: Bool) {
        let text = String(decoding: bytes, as: UTF8.self)
        let run = StyledRun(
            range: 0..<text.utf16.count, font: TextFont(font: table.font), style: TextRunStyle(),
            tabInterval: tabInterval)
        var runCursor = 0
        if let (width, _) = tabbedASCIIWidth(
            units: Array(text.utf16), range: run.range, pStart: 0, runs: [run], runSlice: 0..<1, runCursor: &runCursor,
            tables: [table])
        {
            return (Double(width), false, false)
        }
        let line = CTLineCreateWithAttributedString(
            StyledText.attributedSlice(of: text as NSString, range: run.range, runs: [run]))
        let hasBiDi = (CTLineGetGlyphRuns(line) as? [CTRun] ?? []).contains(
            where: TextLayoutEngine.needsCoreTextCarets)
        return (LineFitter.visibleWidth(of: line), hasBiDi, text.utf16.contains(where: GlyphOverhang.isTall))
    }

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
            let (width, metrics): (Float, LineFontMetrics)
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
                (width, metrics) = ascii
            } else if !wraps || isMeasured {
                let dir: CTWritingDirection? =
                    hasBiDi ? (bidiIsRTL ? .rightToLeft : .leftToRight) : nil
                let slice = StyledText.attributedSlice(
                    of: nsString, range: (pStart + pos)..<(pStart + hardEnd), runs: runs,
                    baseWritingDirection: dir)
                let line = CTLineCreateWithAttributedString(slice)
                width = Float(LineFitter.visibleWidth(of: line, isRTL: bidiIsRTL))
                metrics = LineFitter.metrics(of: line)
            } else {
                (width, metrics) = (.infinity, .zero)
            }
            out.append(
                .init(
                    start: Int32(pos), end: Int32(hardEnd), visibleWidth: width, metrics: metrics,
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
    ) -> (Float, LineFontMetrics)? {
        var end = range.upperBound
        while end > range.lowerBound,
            units[end - 1] == 0x20 || units[end - 1] == 0x09
                || TextLayoutEngine.endsLine(units[end - 1])
        { end -= 1 }
        while runCursor < runSlice.upperBound, runs[runCursor].range.upperBound - pStart <= range.lowerBound {
            runCursor += 1
        }
        guard runCursor < runSlice.upperBound else { return (0, .zero) }
        let interval = runs[runCursor].tabInterval
        var metrics = LineFontMetrics.zero
        var x = 0.0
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
        return (Float(x), metrics)
    }
}
