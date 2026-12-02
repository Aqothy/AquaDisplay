import CoreGraphics
import CoreText
import Foundation
import Synchronization

public struct TextColorSpan: Equatable, Sendable {
    public let range: Range<Int>
    public let color: TextColor

    public init(range: Range<Int>, color: TextColor) {
        self.range = range
        self.color = color
    }
}

// Non-primary segments split internal space runs inside a UAX #14 token to match Core Text's space-overflow break.
public struct PreparedSegment: Equatable, Sendable {
    public var end: UInt32
    public var totalWidth: Float
    public var visibleWidth: Float
    // Bits 0..12 = metrics index (0 = zero, 1 = paragraph default, 2+ = extraMetrics[i-2]);
    // bit 13 = isPrimaryOpp, bit 14 = isHardBreak, bit 15 = hasTrailingSpace.
    public var metricsAndFlags: UInt16

    @inline(__always) public var metricsIndex: Int { Int(metricsAndFlags & 0x1FFF) }
    @inline(__always) public var isPrimaryOpp: Bool { (metricsAndFlags & 0x2000) != 0 }
    @inline(__always) public var isHardBreak: Bool { (metricsAndFlags & 0x4000) != 0 }
    @inline(__always) public var hasTrailingSpace: Bool { (metricsAndFlags & 0x8000) != 0 }
}

public final class PreparedText: Sendable {
    public struct CodeLine: Equatable, Sendable {
        public var byteRange: Range<Int>
        public var utf16Range: Range<Int>
        public var width: CGFloat
        public var isPureASCII: Bool
        public var hasTabs: Bool
        public var endsWithNewline: Bool
    }

    public struct Paragraph: Sendable {
        public let styled: StyledParagraph
        public let range: Range<Int>
        public let runSlice: Range<Int>
        public let isRTL: Bool
        public let defaultMetrics: LineFontMetrics
        public let extraMetrics: [LineFontMetrics]
        public let segments: [PreparedSegment]
        public let usesCoreText: Bool
        public let isPureASCII: Bool
        public let hasInlineDecorations: Bool
        public let hasBiDiUnits: Bool
    }

    public let text: String
    public let length: Int
    public let runs: [StyledRun]
    public let links: [URL]
    public let options: TextLayoutEngine.Options
    public let paragraphs: [Paragraph]
    public let codeLines: [CodeLine]?
    public let codeFontTable: FontWidthTable?
    public let codeTabInterval: CGFloat
    public let hasParagraphDecorations: Bool
    public let hasComplexBiDi: Bool
    public let retainedBytes: Int

    public static let empty = PreparedText(emptyWith: .init(lineSpacing: 0))

    private init(emptyWith options: TextLayoutEngine.Options) {
        self.text = ""
        self.length = 0
        self.runs = []
        self.links = []
        self.options = options
        self.paragraphs = []
        self.codeLines = nil
        self.codeFontTable = nil
        self.codeTabInterval = 0
        self.hasParagraphDecorations = false
        self.hasComplexBiDi = false
        self.retainedBytes = 64
    }

    public init(_ styled: StyledText, options: TextLayoutEngine.Options, previous: PreparedText? = nil) {
        self.text = styled.text
        self.length = styled.length
        self.runs = styled.runs
        self.links = styled.links
        self.options = options

        guard styled.length > 0 else {
            self.paragraphs = []
            self.codeLines = nil
            self.codeFontTable = nil
            self.codeTabInterval = 0
            self.hasParagraphDecorations = false
            self.hasComplexBiDi = false
            self.retainedBytes = 64
            return
        }

        let styledParagraphs =
            styled.paragraphs.isEmpty
            ? [StyledParagraph(start: 0, firstLineIndent: 0, headIndent: 0, spacingBefore: 0, quoteBars: [])]
            : styled.paragraphs

        var builtParagraphs: [Paragraph] = []
        builtParagraphs.reserveCapacity(styledParagraphs.count)
        var anyParaDec = false
        var anyBiDi = false
        var bytes = 128 + styled.runs.count * 48

        let canReuseFromPrevious =
            previous.map {
                $0.options.wraps == options.wraps
                    && $0.options.fixedLineHeight == options.fixedLineHeight
                    && $0.options.alignsRTLToWidth == options.alignsRTLToWidth
                    && $0.codeLines == nil
            } ?? false

        // Compute the shared UTF-16 prefix once via SIMD memcmp so unchanged paragraphs reuse in O(1).
        let sharedTextUTF16Prefix =
            canReuseFromPrevious ? previous.map { TextDiff.firstDifferingUTF16($0.text, styled.text) } ?? 0 : 0

        var fontTableCache: [(font: CTFont, table: FontWidthTable)] = []
        let anyRunHasTabs = styled.runs.contains { $0.tabInterval > 0 }
        let wholePureASCII =
            options.wraps && !anyRunHasTabs
            && (styled.text.utf8.withContiguousStorageIfAvailable { Self.isPurePrintableASCIIOrLF($0) } ?? false)

        func buildAll(prepareOne: (StyledParagraph, Range<Int>, Range<Int>) -> Paragraph) {
            var runCursor = 0
            for pIdx in 0..<styledParagraphs.count {
                let sp = styledParagraphs[pIdx]
                let pStart = sp.start
                let pEnd = pIdx + 1 < styledParagraphs.count ? styledParagraphs[pIdx + 1].start : styled.length
                guard pEnd > pStart else { continue }
                let pRange = pStart..<pEnd

                while runCursor < styled.runs.count, styled.runs[runCursor].range.upperBound <= pStart {
                    runCursor += 1
                }
                var runEnd = runCursor
                while runEnd < styled.runs.count, styled.runs[runEnd].range.lowerBound < pEnd {
                    runEnd += 1
                }
                let runSlice = runCursor..<runEnd

                if !sp.quoteBars.isEmpty || sp.isRule || sp.taskMarker != nil {
                    anyParaDec = true
                }

                if canReuseFromPrevious, let prev = previous, pIdx < prev.paragraphs.count {
                    let prevP = prev.paragraphs[pIdx]
                    if prevP.range == pRange,
                        pRange.upperBound <= sharedTextUTF16Prefix,
                        prevP.styled == sp,
                        Self.sameRuns(prev.runs, prevP.runSlice, styled.runs, runSlice, clippedTo: pRange)
                    {
                        builtParagraphs.append(prevP)
                        if prevP.hasBiDiUnits { anyBiDi = true }
                        bytes += Self.paragraphBytes(prevP)
                        continue
                    }
                }

                let para = prepareOne(sp, pRange, runSlice)
                if para.hasBiDiUnits { anyBiDi = true }
                bytes += Self.paragraphBytes(para)
                builtParagraphs.append(para)
            }
        }

        if wholePureASCII {
            styled.text.utf8.withContiguousStorageIfAvailable { fullBytes in
                buildAll { sp, pRange, runSlice in
                    let slicePtr = UnsafeBufferPointer(
                        start: fullBytes.baseAddress.map { $0 + pRange.lowerBound }, count: pRange.count)
                    return Self.preparePureASCIIParagraph(
                        styled: sp, range: pRange, runSlice: runSlice, allRuns: styled.runs, units: slicePtr,
                        fonts: RunFonts(runSlice, of: styled.runs, cache: &fontTableCache))
                }
            }
        } else {
            let ns = styled.text as NSString
            let cf = ns as CFString
            var reusableTokenizer: CFStringTokenizer?
            buildAll { sp, pRange, runSlice in
                Self.prepareParagraph(
                    styled: sp, range: pRange, runSlice: runSlice, allRuns: styled.runs,
                    nsString: ns, cfString: cf, options: options,
                    reusableTokenizer: &reusableTokenizer, fontTableCache: &fontTableCache)
            }
            if let reusableTokenizer { Self.tokenizers.checkIn(reusableTokenizer) }
        }

        self.paragraphs = builtParagraphs
        self.codeLines = nil
        self.codeFontTable = nil
        self.codeTabInterval = 0
        self.hasParagraphDecorations = anyParaDec
        self.hasComplexBiDi = anyBiDi
        self.retainedBytes = bytes
    }

    public init(code: String, colorSpans: [TextColorSpan] = [], style: TextStyle) {
        let codeFont = style.font(.code)
        let table = FontWidthTable.table(for: codeFont)
        let tabInterval = style.codeTabInterval
        let options = TextLayoutEngine.Options(lineSpacing: 0, wraps: false, fixedLineHeight: style.codeLineHeight)

        var runs: [StyledRun] = []
        if !colorSpans.isEmpty {
            let total = code.utf16.count
            var cursor = 0
            for run in colorSpans where run.range.lowerBound >= cursor && run.range.upperBound <= total {
                if run.range.lowerBound > cursor {
                    runs.append(
                        StyledRun(
                            range: cursor..<run.range.lowerBound, font: codeFont, style: TextRunStyle(),
                            tabInterval: tabInterval))
                }
                if run.range.upperBound > run.range.lowerBound {
                    runs.append(
                        StyledRun(
                            range: run.range, font: codeFont, style: TextRunStyle(color: run.color),
                            tabInterval: tabInterval))
                }
                cursor = run.range.upperBound
            }
            if cursor < total {
                runs.append(
                    StyledRun(range: cursor..<total, font: codeFont, style: TextRunStyle(), tabInterval: tabInterval))
            }
        } else if !code.isEmpty {
            runs.append(
                StyledRun(
                    range: 0..<code.utf16.count, font: codeFont, style: TextRunStyle(), tabInterval: tabInterval))
        }

        self.text = code
        self.runs = runs
        self.links = []
        self.options = options
        self.codeFontTable = table
        self.codeTabInterval = tabInterval
        self.hasParagraphDecorations = false

        guard !code.isEmpty else {
            self.length = 0
            self.paragraphs = []
            self.codeLines = []
            self.hasComplexBiDi = false
            self.retainedBytes = 64
            return
        }

        var lines: [CodeLine] = []
        var totalUTF16 = 0
        var anyBiDi = false
        let asciiWidths = table.asciiWidths
        let fallbackAdv = max(1, CGFloat(asciiWidths[0x30]))

        func scanBytes<C: RandomAccessCollection>(_ bytes: C) where C.Element == UInt8, C.Index == Int {
            let count = bytes.count
            lines.reserveCapacity(max(8, count / 40))
            var idx = 0
            var lineByteStart = 0
            var lineUTF16Start = 0
            var colX: CGFloat = 0
            var visibleX: CGFloat = 0
            var lineIsPureASCII = true
            var lineHasTabs = false

            func finishLine(contentEndByte: Int, lineEndUTF16: Int, endsWithNewline: Bool) {
                let width: CGFloat
                if lineIsPureASCII {
                    width = visibleX
                } else {
                    let measured = Self.measureNonASCIICodeLine(
                        code: code, byteRange: lineByteStart..<contentEndByte, table: table, tabInterval: tabInterval)
                    width = measured.width
                    if measured.hasBiDi { anyBiDi = true }
                }
                lines.append(
                    CodeLine(
                        byteRange: lineByteStart..<contentEndByte,
                        utf16Range: lineUTF16Start..<lineEndUTF16,
                        width: width,
                        isPureASCII: lineIsPureASCII,
                        hasTabs: lineHasTabs,
                        endsWithNewline: endsWithNewline))
            }

            while idx < count {
                let b = bytes[idx]
                if b == 0x0A {
                    let contentEnd = (idx > lineByteStart && bytes[idx - 1] == 0x0D) ? idx - 1 : idx
                    totalUTF16 += 1
                    finishLine(contentEndByte: contentEnd, lineEndUTF16: totalUTF16, endsWithNewline: true)
                    idx += 1
                    lineByteStart = idx
                    lineUTF16Start = totalUTF16
                    colX = 0
                    visibleX = 0
                    lineIsPureASCII = true
                    lineHasTabs = false
                } else if b == 0x0D, idx + 1 < count, bytes[idx + 1] == 0x0A {
                    totalUTF16 += 1
                    idx += 1
                } else if b < 0x80 {
                    if b == 0x09 {
                        lineHasTabs = true
                        colX = FontWidthTable.nextTabX(after: colX, tabInterval: tabInterval, fallbackAdvance: fallbackAdv)
                    } else if b >= 0x20 && b <= 0x7E {
                        colX += CGFloat(asciiWidths[Int(b)])
                        if b != 0x20 { visibleX = colX }
                    } else {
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

        if code.utf8.withContiguousStorageIfAvailable({ scanBytes($0); return true }) == nil {
            scanBytes(Array(code.utf8))
        }

        self.length = totalUTF16
        self.paragraphs = [
            Paragraph(
                styled: StyledParagraph(start: 0, firstLineIndent: 0, headIndent: 0, spacingBefore: 0, quoteBars: []),
                range: 0..<totalUTF16, runSlice: runs.indices, isRTL: false,
                defaultMetrics: table.baseMetrics, extraMetrics: [], segments: [],
                usesCoreText: false, isPureASCII: !lines.contains(where: { !$0.isPureASCII }),
                hasInlineDecorations: false, hasBiDiUnits: anyBiDi)
        ]
        self.codeLines = lines
        self.hasComplexBiDi = anyBiDi
        self.retainedBytes = 128 + lines.count * MemoryLayout<CodeLine>.stride + runs.count * 48
    }

    // MARK: - Arithmetic Fit

    public func fit(width: CGFloat) -> TextLayout {
        fit(width: width, expectedLineCount: 0)
    }

    // `expectedLineCount` (from the layout at another width) sizes the line array once instead of regrowing
    // it: a live resize re-fits every visible item each frame.
    func fit(width: CGFloat, expectedLineCount: Int) -> TextLayout {
        guard length > 0 else { return .empty }
        if let codeLines { return fitCode(codeLines, width: width) }
        var fitter = LineFitter(prepared: self, width: width, expectedLineCount: expectedLineCount)
        for index in paragraphs.indices where !paragraphs[index].range.isEmpty {
            fitter.fit(paragraphAt: index)
        }
        return TextLayout(
            prepared: self, availableWidth: width,
            size: CGSize(width: ceil(fitter.maxWidth), height: ceil(fitter.y)), lines: fitter.lines,
            hasComplexBiDi: hasComplexBiDi)
    }

    private func fitCode(_ codeLines: [CodeLine], width: CGFloat) -> TextLayout {
        let lineHeight = options.fixedLineHeight ?? (codeFontTable?.baseMetrics.lineHeight ?? 16)
        let metrics = codeFontTable?.baseMetrics ?? LineFontMetrics(ascent: 12, descent: 3, leading: 0)
        let baselineShift = (lineHeight - CGFloat(metrics.ascent) - CGFloat(metrics.descent)) / 2 + CGFloat(metrics.ascent)
        let hasSyntaxColors = runs.count > 1 || (runs.first?.style.color != .primary)
        let usesFastBytes = !hasSyntaxColors && (codeFontTable?.uniformASCIIAdvance ?? 0) > 0
        var lines: [TextLine] = []
        lines.reserveCapacity(codeLines.count)
        var maxWidth: CGFloat = 0
        for (index, line) in codeLines.enumerated() {
            let top = CGFloat(index) * lineHeight
            maxWidth = max(maxWidth, line.width)
            lines.append(
                TextLine(
                    top: top, baseline: top + baselineShift, height: lineHeight, x: 0, width: line.width,
                    range: line.utf16Range, isParagraphStart: index == 0, endsWithNewline: line.endsWithNewline,
                    fastASCIIByteRange: line.isPureASCII && usesFastBytes ? line.byteRange : nil,
                    hasTabs: line.hasTabs))
        }
        return TextLayout(
            prepared: self, availableWidth: width,
            size: CGSize(width: ceil(maxWidth), height: ceil(CGFloat(max(1, codeLines.count)) * lineHeight)),
            lines: lines, hasComplexBiDi: hasComplexBiDi)
    }

    // MARK: - Paragraph Preparation

    private static func fontTable(_ font: CTFont, cache: inout [(font: CTFont, table: FontWidthTable)]) -> FontWidthTable {
        for index in cache.indices where cache[index].font === font || CFEqual(cache[index].font, font) {
            return cache[index].table
        }
        let table = FontWidthTable.table(for: font)
        cache.append((font, table))
        return table
    }

    // Width tables and flags of one paragraph's runs.
    private struct RunFonts {
        var tables: [FontWidthTable] = []
        var hasInlineDecorations = false
        var hasTabs = false

        init(_ runSlice: Range<Int>, of runs: [StyledRun], cache: inout [(font: CTFont, table: FontWidthTable)]) {
            tables.reserveCapacity(runSlice.count)
            for run in runs[runSlice] {
                let style = run.style
                if style.isInlineCode || style.isUnderlined || style.isStruck || style.linkIndex != nil {
                    hasInlineDecorations = true
                }
                if run.tabInterval > 0 { hasTabs = true }
                tables.append(PreparedText.fontTable(run.font.font, cache: &cache))
            }
        }

        var defaultMetrics: LineFontMetrics {
            tables.first?.baseMetrics ?? LineFontMetrics(ascent: 12, descent: 3, leading: 0)
        }
    }

    private static func isPurePrintableASCIIOrLF(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        guard let base = bytes.baseAddress else { return true }
        var i = 0
        let hiMask = SIMD16<UInt8>(repeating: 0x80)
        let spVec = SIMD16<UInt8>(repeating: 0x20)
        let lfVec = SIMD16<UInt8>(repeating: 0x0A)
        let delVec = SIMD16<UInt8>(repeating: 0x7F)
        let zeroVec = SIMD16<UInt8>(repeating: 0)
        while i + 16 <= count {
            var v = SIMD16<UInt8>()
            withUnsafeMutableBytes(of: &v) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: base + i, count: 16))
            }
            let nonASCII = (v & hiMask) .!= zeroVec
            let control = (v .< spVec) .& (v .!= lfVec)
            let del = v .== delVec
            if any(nonASCII .| control .| del) { return false }
            i += 16
        }
        while i < count {
            let b = base[i]
            if b >= 0x80 || (b < 0x20 && b != 0x0A) || b == 0x7F { return false }
            i += 1
        }
        return true
    }

    private static func preparePureASCIIParagraph<Unit: UnsignedInteger>(
        styled: StyledParagraph,
        range: Range<Int>,
        runSlice: Range<Int>,
        allRuns: [StyledRun],
        units: UnsafeBufferPointer<Unit>,
        fonts: RunFonts
    ) -> Paragraph {
        let pStart = range.lowerBound
        let pLen = range.count
        let runCount = runSlice.count
        var segmentMetrics = SegmentMetrics(defaultMetrics: fonts.defaultMetrics)
        var segs: [PreparedSegment] = []

        if runCount > 0 {
            let primaryOpps = fastASCIITokenizeBuffer(units)
            segs.reserveCapacity(primaryOpps.count + 4)
            var spanIdx = 0
            var curRunUpper = allRuns[runSlice.lowerBound].range.upperBound
            var curTbl = fonts.tables[0]
            var curMetrics = curTbl.baseMetrics
            var curHasKern = curTbl.hasASCIIKerning

            emitSegments(
                units: units, isASCIIOnly: true, primaryOpps: primaryOpps, metrics: &segmentMetrics, out: &segs
            ) { segStart, segEnd, isHard in
                var visEnd = segEnd
                while visEnd > segStart {
                    let u = units[visEnd - 1]
                    if u == 0x20 || u == 0x0A { visEnd -= 1 } else { break }
                }
                var tot: Double = 0
                var vis: Double = 0
                var m = LineFontMetrics.zero
                var i = segStart
                while i < segEnd {
                    if pStart + i >= curRunUpper && spanIdx + 1 < runCount {
                        while spanIdx + 1 < runCount, pStart + i >= curRunUpper {
                            spanIdx += 1
                            curRunUpper = allRuns[runSlice.lowerBound + spanIdx].range.upperBound
                        }
                        curTbl = fonts.tables[spanIdx]
                        curMetrics = curTbl.baseMetrics
                        curHasKern = curTbl.hasASCIIKerning
                    }
                    let chunkEnd = min(segEnd, max(i + 1, curRunUpper - pStart))
                    m.formMax(curMetrics)
                    let hasKern = curHasKern
                    let runUpper = curRunUpper
                    curTbl.asciiWidths.withUnsafeBufferPointer { wBuf in
                        curTbl.asciiKern.withUnsafeBufferPointer { kBuf in
                            for j in i..<chunkEnd {
                                let u = Int(units[j])
                                if u == 0x0A { continue }
                                var w = Double(wBuf[u])
                                if hasKern, j + 1 < pLen, pStart + j + 1 < runUpper {
                                    let nu = Int(units[j + 1])
                                    if nu != 0x0A && nu < 128 { w += Double(kBuf[u &* 128 &+ nu]) }
                                }
                                tot += w
                                if j < visEnd { vis = tot }
                            }
                        }
                    }
                    i = chunkEnd
                }
                return SegmentWidth(total: tot, visible: vis, metrics: m, hasTrailingSpace: visEnd < segEnd && !isHard)
            }
        }

        return Paragraph(
            styled: styled, range: range, runSlice: runSlice, isRTL: false,
            defaultMetrics: segmentMetrics.defaultMetrics, extraMetrics: segmentMetrics.extras, segments: segs,
            usesCoreText: false, isPureASCII: true,
            hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: false)
    }

    private static func prepareParagraph(
        styled: StyledParagraph,
        range: Range<Int>,
        runSlice: Range<Int>,
        allRuns: [StyledRun],
        nsString: NSString,
        cfString: CFString,
        options: TextLayoutEngine.Options,
        reusableTokenizer: inout CFStringTokenizer?,
        fontTableCache: inout [(font: CTFont, table: FontWidthTable)]
    ) -> Paragraph {
        let pStart = range.lowerBound
        let pLen = range.count
        let fonts = RunFonts(runSlice, of: allRuns, cache: &fontTableCache)

        var units = [UInt16](repeating: 0, count: pLen)
        nsString.getCharacters(&units, range: NSRange(location: pStart, length: pLen))

        var nonASCIICount = 0
        var hasBiDiUnits = false
        var hasControlOrTab = !options.wraps || fonts.hasTabs
        for u in units {
            if u >= 0x80 {
                nonASCIICount += 1
                if TextLayoutEngine.isBiDiCodeUnit(u) { hasBiDiUnits = true }
            } else if (u < 0x20 && u != 0x0A) || u == 0x7F {
                hasControlOrTab = true
            }
        }
        let isRTL =
            hasBiDiUnits && options.wraps && options.alignsRTLToWidth
            && TextLayoutEngine.paragraphIsRTL(nsString, startingAt: pStart)

        // Tabs or non-wrapping prose delegate straight to native CTTypesetter.
        if hasControlOrTab {
            return Paragraph(
                styled: styled, range: range, runSlice: runSlice, isRTL: isRTL,
                defaultMetrics: fonts.defaultMetrics, extraMetrics: [], segments: [],
                usesCoreText: true, isPureASCII: false,
                hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: hasBiDiUnits)
        }

        if nonASCIICount == 0 {
            return units.withUnsafeBufferPointer { uBuf in
                preparePureASCIIParagraph(
                    styled: styled, range: range, runSlice: runSlice, allRuns: allRuns, units: uBuf, fonts: fonts)
            }
        }

        let primaryOpps = tokenizeRange(
            cf: cfString, range: CFRange(location: pStart, length: pLen), baseOffset: pStart,
            reusable: &reusableTokenizer)

        var measurer = ParagraphMeasurer(
            units: units, text: nsString, start: pStart, runs: allRuns, runSlice: runSlice, tables: fonts.tables)
        measurer.measure(hasBiDi: hasBiDiUnits)
        let unitW = measurer.widths
        let unitMetrics = measurer.metrics

        var segmentMetrics = SegmentMetrics(defaultMetrics: fonts.defaultMetrics)
        var segs: [PreparedSegment] = []
        segs.reserveCapacity(primaryOpps.count + 4)
        units.withUnsafeBufferPointer { uBuf in
            emitSegments(
                units: uBuf, isASCIIOnly: false, primaryOpps: primaryOpps, metrics: &segmentMetrics, out: &segs
            ) { segStart, segEnd, isHard in
                let visEnd = Self.visibleEnd(in: units, from: segStart, to: segEnd)
                var tot: Double = 0
                var vis: Double = 0
                var m = LineFontMetrics.zero
                for i in segStart..<segEnd {
                    m.formMax(unitMetrics[i])
                    if !TextLayoutEngine.endsLine(units[i]) {
                        tot += Double(unitW[i])
                        if i < visEnd { vis = tot }
                    }
                }
                let hasBreakSpace =
                    visEnd < segEnd && !isHard && FontWidthTable.isBreakableWhitespace(units[visEnd])
                return SegmentWidth(total: tot, visible: vis, metrics: m, hasTrailingSpace: hasBreakSpace)
            }
        }

        return Paragraph(
            styled: styled, range: range, runSlice: runSlice, isRTL: isRTL,
            defaultMetrics: segmentMetrics.defaultMetrics, extraMetrics: segmentMetrics.extras, segments: segs,
            usesCoreText: false, isPureASCII: false,
            hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: hasBiDiUnits)
    }

    // MARK: - Tokenizer & Segment Emission

    private static let asciiLBClass: [UInt8] = {
        var t = [UInt8](repeating: 14, count: 128)  // 14 = AL
        t[0x0A] = 0  // LF
        t[0x20] = 1  // SP
        for c in "([{".utf8 { t[Int(c)] = 2 }  // OP
        for c in ")]".utf8 { t[Int(c)] = 3 }  // CP
        t[Int(UInt8(ascii: "}"))] = 4  // CL
        for c in "\"'".utf8 { t[Int(c)] = 5 }  // QU
        for c in "!?".utf8 { t[Int(c)] = 6 }  // EX
        t[Int(UInt8(ascii: "/"))] = 7  // SY
        for c in ",.:;".utf8 { t[Int(c)] = 8 }  // IS
        t[Int(UInt8(ascii: "-"))] = 9  // HY
        t[Int(UInt8(ascii: "|"))] = 10  // BA
        for c in "$+\\".utf8 { t[Int(c)] = 11 }  // PR
        t[Int(UInt8(ascii: "%"))] = 12  // PO
        for c in UInt8(ascii: "0")...UInt8(ascii: "9") { t[Int(c)] = 13 }  // NU
        return t
    }()

    // Pure-Swift UAX #14 ASCII line-break tokenizer matching Apple's ICU/CFStringTokenizer.
    public static func fastASCIITokenize(_ units: [UInt16]) -> [Int] {
        units.withUnsafeBufferPointer { fastASCIITokenizeBuffer($0) }
    }

    private static func fastASCIITokenizeBuffer<Unit: UnsignedInteger>(_ uBuf: UnsafeBufferPointer<Unit>) -> [Int] {
        let n = uBuf.count
        guard n > 0 else { return [] }
        var out: [Int] = []
        out.reserveCapacity(max(8, n / 5))
        var nonSPBefore: UInt8 = 255
        var inNumeric = false
        var numClosed = false

        asciiLBClass.withUnsafeBufferPointer { cBuf in
            var i = 0
            while i < n {
                let c = cBuf[Int(uBuf[i])]
                if c == 0 {
                    out.append(i + 1)
                    nonSPBefore = 255
                    inNumeric = false
                    numClosed = false
                    i += 1
                    continue
                }
                let prevNonSP = nonSPBefore
                let prevInNum = inNumeric
                if c != 1 {
                    nonSPBefore = c
                    if c == 13 {
                        inNumeric = true
                        numClosed = false
                    } else if (c == 7 || c == 8) && prevInNum {
                        inNumeric = true
                        numClosed = false
                    } else if (c == 3 || c == 4) && prevInNum {
                        inNumeric = false
                        numClosed = true
                    } else {
                        inNumeric = false
                        numClosed = false
                    }
                } else {
                    inNumeric = false
                    numClosed = false
                }

                let nextIdx = i + 1
                if nextIdx >= n {
                    out.append(n)
                    break
                }
                let nc = cBuf[Int(uBuf[nextIdx])]
                if nc == 0 || nc == 1 {
                    i += 1
                    continue
                }

                var allow = false
                if c == 1 {
                    if prevNonSP == 2 {
                        allow = false
                    } else if nc == 3 || nc == 4 || nc == 6 || nc == 7 {
                        allow = false
                    } else if nc == 8 {
                        allow = nextIdx + 1 < n && cBuf[Int(uBuf[nextIdx + 1])] == 13
                    } else {
                        allow = true
                    }
                } else {
                    switch c {
                    case 6, 10:
                        allow = nc == 14 || nc == 13 || nc == 11 || nc == 12 || nc == 2
                    case 7:
                        allow =
                            (prevInNum && (nc == 13 || nc == 11 || nc == 12))
                            ? false
                            : (nc == 14 || nc == 13 || nc == 11 || nc == 12 || nc == 2)
                    case 4:
                        allow =
                            (numClosed && (nc == 11 || nc == 12))
                            ? false
                            : (nc == 14 || nc == 13 || nc == 11 || nc == 12 || nc == 2)
                    case 3:
                        allow = (numClosed && (nc == 11 || nc == 12)) ? false : (nc == 11 || nc == 12 || nc == 2)
                    case 8:
                        allow = (prevInNum && (nc == 11 || nc == 12)) ? false : (nc == 11 || nc == 12 || nc == 2)
                    case 9:
                        if nc == 11 || nc == 12 || nc == 2 {
                            allow = true
                        } else if nc == 14 {
                            allow = i > 0 && cBuf[Int(uBuf[i - 1])] != 1 && cBuf[Int(uBuf[i - 1])] != 0
                        }
                    case 11, 12:
                        if nc == 11 || nc == 12 {
                            allow = true
                        } else if nc == 2 {
                            let afterOP = nextIdx + 1 < n ? cBuf[Int(uBuf[nextIdx + 1])] : 255
                            if afterOP == 13 {
                                allow = false
                            } else if afterOP == 8 && nextIdx + 2 < n && cBuf[Int(uBuf[nextIdx + 2])] == 13 {
                                allow = false
                            } else {
                                allow = true
                            }
                        }
                    default:
                        allow = false
                    }
                }
                if allow { out.append(nextIdx) }
                i += 1
            }
        }
        return out
    }

    static func tokenizeRange(
        cf: CFString, range: CFRange, baseOffset: Int, reusable: inout CFStringTokenizer?
    ) -> [Int] {
        let tok: CFStringTokenizer
        if let existing = reusable ?? tokenizers.checkOut() {
            CFStringTokenizerSetString(existing, cf, range)
            reusable = existing
            tok = existing
        } else if let created = CFStringTokenizerCreate(nil, cf, range, kCFStringTokenizerUnitLineBreak, nil) {
            reusable = created
            tok = created
        } else {
            return [(range.location + range.length) - baseOffset]
        }
        var out: [Int] = []
        out.reserveCapacity(max(8, range.length / 5))
        while !CFStringTokenizerAdvanceToNextToken(tok).isEmpty {
            let r = CFStringTokenizerGetCurrentTokenRange(tok)
            let localEnd = (r.location + r.length) - baseOffset
            if out.last != localEnd { out.append(localEnd) }
        }
        let rangeEnd = (range.location + range.length) - baseOffset
        if out.last != rangeEnd { out.append(rangeEnd) }
        return out
    }

    // Creating a line-break tokenizer sets up NL/ICU state, reads locale preferences and logs: ~0.5 ms on an
    // iPhone 14, which every prepared text with non-ASCII paragraphs would otherwise pay.
    private final class TokenizerPool: Sendable {
        // A checked-out tokenizer is used by one thread at a time.
        private struct Idle: @unchecked Sendable { let tokenizer: CFStringTokenizer }
        private let idle = Mutex<[Idle]>([])

        func checkOut() -> CFStringTokenizer? {
            idle.withLock { $0.popLast() }?.tokenizer
        }

        func checkIn(_ tokenizer: CFStringTokenizer) {
            // Drop the text so a pooled tokenizer does not keep a large string alive.
            CFStringTokenizerSetString(tokenizer, "" as CFString, CFRange(location: 0, length: 0))
            let entry = Idle(tokenizer: tokenizer)
            idle.withLock { if $0.count < 8 { $0.append(entry) } }
        }
    }

    private static let tokenizers = TokenizerPool()

    private struct SegmentWidth {
        var total: Double
        var visible: Double
        var metrics: LineFontMetrics
        var hasTrailingSpace: Bool
    }

    // A segment's metrics index: 0 = zero, 1 = the paragraph default, 2+ = `extras[index - 2]`.
    private struct SegmentMetrics {
        let defaultMetrics: LineFontMetrics
        private(set) var extras: [LineFontMetrics] = []
        private var indices: [LineFontMetrics: UInt16] = [:]

        init(defaultMetrics: LineFontMetrics) { self.defaultMetrics = defaultMetrics }

        mutating func index(of metrics: LineFontMetrics) -> UInt16 {
            if metrics.isZero { return 0 }
            if metrics == defaultMetrics { return 1 }
            if let existing = indices[metrics] { return existing }
            extras.append(metrics)
            let index = UInt16(extras.count + 1)
            indices[metrics] = index
            return index
        }
    }

    private static func emitSegments<Unit: UnsignedInteger>(
        units: UnsafeBufferPointer<Unit>,
        isASCIIOnly: Bool,
        primaryOpps: [Int],
        metrics: inout SegmentMetrics,
        out: inout [PreparedSegment],
        measure: (_ start: Int, _ end: Int, _ isHardBreak: Bool) -> SegmentWidth
    ) {
        func build(_ start: Int, _ end: Int, _ isPrimary: Bool, _ isHard: Bool) -> PreparedSegment {
            let width = measure(start, end, isHard)
            var flags = metrics.index(of: width.metrics) & 0x1FFF
            if isPrimary { flags |= 0x2000 }
            if isHard { flags |= 0x4000 }
            if width.hasTrailingSpace { flags |= 0x8000 }
            return PreparedSegment(
                end: UInt32(end), totalWidth: Float(width.total), visibleWidth: Float(width.visible),
                metricsAndFlags: flags)
        }

        var prev = 0
        for opp in primaryOpps where opp > prev {
            var segStart = prev
            var i = prev
            while i < opp {
                let u = units[i]
                if isASCIIOnly {
                    if u == 0x0A {
                        out.append(build(segStart, i + 1, true, true))
                        segStart = i + 1
                        i = segStart
                    } else if u == 0x20 {
                        while i < opp && units[i] == 0x20 { i += 1 }
                        if i < opp && units[i] != 0x0A {
                            out.append(build(segStart, i, false, false))
                            segStart = i
                        }
                    } else {
                        i += 1
                    }
                } else {
                    let u16 = UInt16(truncatingIfNeeded: u)
                    if TextLayoutEngine.endsLine(u16) {
                        let breakEnd = (u16 == 0x0D && i + 1 < opp && UInt16(truncatingIfNeeded: units[i + 1]) == 0x0A)
                            ? i + 2 : i + 1
                        out.append(build(segStart, breakEnd, true, true))
                        segStart = breakEnd
                        i = breakEnd
                    } else if FontWidthTable.isBreakableWhitespace(u16) {
                        while i < opp && FontWidthTable.isBreakableWhitespace(UInt16(truncatingIfNeeded: units[i])) {
                            i += 1
                        }
                        if i < opp && !TextLayoutEngine.endsLine(UInt16(truncatingIfNeeded: units[i])) {
                            out.append(build(segStart, i, false, false))
                            segStart = i
                        }
                    } else {
                        i += 1
                    }
                }
            }
            if segStart < opp {
                out.append(build(segStart, opp, true, false))
            }
            prev = opp
        }
    }

    // MARK: - Emergency Breaks

    static func visibleEnd(in units: [UInt16], from start: Int, to end: Int) -> Int {
        var v = end
        while v > start {
            let u = units[v - 1]
            if FontWidthTable.isTrailingWhitespace(u) || TextLayoutEngine.endsLine(u)
                || FontWidthTable.isTrailingIgnorable(u)
            {
                v -= 1
            } else {
                break
            }
        }
        return v
    }

    // MARK: - Code Non-ASCII Measurement

    private static func measureNonASCIICodeLine(
        code: String, byteRange: Range<Int>, table: FontWidthTable, tabInterval: CGFloat
    ) -> (width: CGFloat, hasBiDi: Bool) {
        guard !byteRange.isEmpty else { return (0, false) }
        let utf8 = code.utf8
        let sIdx = utf8.index(utf8.startIndex, offsetBy: byteRange.lowerBound)
        let eIdx = utf8.index(utf8.startIndex, offsetBy: byteRange.upperBound)
        let lineString = String(code[sIdx..<eIdx])
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let paraKey = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)
        var attrs: [NSAttributedString.Key: Any] = [fontKey: table.font]
        if tabInterval > 0 { attrs[paraKey] = StyledText.tabParagraphStyle(interval: tabInterval) }
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: lineString, attributes: attrs))
        let total = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
        let trailing = CGFloat(CTLineGetTrailingWhitespaceWidth(ctLine))
        var hasBiDi = false
        for run in (CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? [])
        where !CTRunGetStatus(run).isDisjoint(with: [.rightToLeft, .nonMonotonic]) {
            hasBiDi = true
            break
        }
        return (max(0, total - trailing), hasBiDi)
    }

    // MARK: - Helpers

    private static func sameRuns(
        _ a: [StyledRun], _ aRange: Range<Int>, _ b: [StyledRun], _ bRange: Range<Int>, clippedTo pRange: Range<Int>
    ) -> Bool {
        guard aRange.count == bRange.count else { return false }
        for (i, j) in zip(aRange, bRange) {
            let x = a[i]
            let y = b[j]
            let xLo = max(x.range.lowerBound, pRange.lowerBound)
            let xHi = min(x.range.upperBound, pRange.upperBound)
            let yLo = max(y.range.lowerBound, pRange.lowerBound)
            let yHi = min(y.range.upperBound, pRange.upperBound)
            guard xLo == yLo, xHi == yHi, x.style == y.style, x.tabInterval == y.tabInterval,
                x.font.font === y.font.font || CFEqual(x.font.font, y.font.font)
            else { return false }
        }
        return true
    }

    private static func paragraphBytes(_ p: Paragraph) -> Int {
        p.segments.count * MemoryLayout<PreparedSegment>.stride + 96
    }
}
