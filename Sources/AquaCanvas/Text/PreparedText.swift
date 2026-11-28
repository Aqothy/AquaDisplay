import CoreGraphics
import CoreText
import Foundation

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

        let ns = styled.text as NSString
        let cf = ns as CFString
        var reusableTokenizer: CFStringTokenizer?
        var fontTableCache: [(font: CTFont, table: FontWidthTable)] = []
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
                    Self.sameStyledParagraph(prevP.styled, sp),
                    Self.sameRuns(prev.runs, prevP.runSlice, styled.runs, runSlice),
                    Self.sameTextSlice(prev.text, styled.text, utf16Range: pRange)
                {
                    builtParagraphs.append(prevP)
                    if prevP.hasBiDiUnits { anyBiDi = true }
                    bytes += Self.paragraphBytes(prevP)
                    continue
                }
            }

            let para = Self.prepareParagraph(
                styled: sp,
                range: pRange,
                runSlice: runSlice,
                allRuns: styled.runs,
                nsString: ns,
                cfString: cf,
                options: options,
                reusableTokenizer: &reusableTokenizer,
                fontTableCache: &fontTableCache)
            if para.hasBiDiUnits { anyBiDi = true }
            bytes += Self.paragraphBytes(para)
            builtParagraphs.append(para)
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
        guard length > 0 else { return .empty }

        if let codeLines {
            let lineHeight = options.fixedLineHeight ?? (codeFontTable?.baseMetrics.lineHeight ?? 16)
            let metrics = codeFontTable?.baseMetrics ?? LineFontMetrics(ascent: 12, descent: 3, leading: 0)
            let baselineShift = (lineHeight - CGFloat(metrics.ascent) - CGFloat(metrics.descent)) / 2 + CGFloat(metrics.ascent)
            let hasSyntaxColors = runs.count > 1 || (runs.first?.style.color != .primary)
            var outLines: [TextLine] = []
            outLines.reserveCapacity(codeLines.count)
            var maxW: CGFloat = 0
            for (idx, cl) in codeLines.enumerated() {
                let top = CGFloat(idx) * lineHeight
                if cl.width > maxW { maxW = cl.width }
                let fastBytes: Range<Int>? =
                    (cl.isPureASCII && !hasSyntaxColors && (codeFontTable?.uniformASCIIAdvance ?? 0) > 0)
                    ? cl.byteRange : nil
                outLines.append(
                    TextLine(
                        top: top,
                        baseline: top + baselineShift,
                        height: lineHeight,
                        x: 0,
                        width: cl.width,
                        range: cl.utf16Range,
                        paragraphIndex: 0,
                        gapAbove: 0,
                        isParagraphStart: idx == 0,
                        endsWithNewline: cl.endsWithNewline,
                        hasInlineDecorations: false,
                        fastASCIIByteRange: fastBytes,
                        hasTabs: cl.hasTabs))
            }
            let totalH = CGFloat(max(1, codeLines.count)) * lineHeight
            return TextLayout(
                prepared: self,
                availableWidth: width,
                size: CGSize(width: ceil(maxW), height: ceil(totalH)),
                lines: outLines,
                hasComplexBiDi: hasComplexBiDi)
        }

        var outLines: [TextLine] = []
        outLines.reserveCapacity(max(8, paragraphs.count * 2))
        var y: CGFloat = 0
        var maxWidth: CGFloat = 0
        let ns = text as NSString
        let wraps = options.wraps
        let lineSpacing = options.lineSpacing
        let fixedLineHeight = options.fixedLineHeight
        let alignsRTL = wraps && options.alignsRTLToWidth && width.isFinite

        for (pIdx, para) in paragraphs.enumerated() {
            let pStart = para.range.lowerBound
            let pLen = para.range.count
            guard pLen > 0 else { continue }
            let isRTL = alignsRTL && para.isRTL
            let defM = para.defaultMetrics
            var isFirstLineOfPara = true
            var curBidiIsRTL =
                para.hasBiDiUnits ? TextLayoutEngine.bidiParagraphIsRTL(ns, startingAt: pStart) : false

            var paraUnits: [UInt16]?
            func unitsBuffer() -> [UInt16] {
                if let existing = paraUnits { return existing }
                var buf = [UInt16](repeating: 0, count: pLen)
                ns.getCharacters(&buf, range: NSRange(location: pStart, length: pLen))
                paraUnits = buf
                return buf
            }

            func emitLine(localStart: Int, localEnd: Int, visibleWidth: CGFloat, metrics: LineFontMetrics, isHardBreak: Bool) {
                let indent = isFirstLineOfPara ? para.styled.firstLineIndent : para.styled.headIndent
                let gapAbove: CGFloat =
                    outLines.isEmpty
                    ? 0
                    : (lineSpacing + (isFirstLineOfPara ? para.styled.spacingBefore : 0))
                y += gapAbove
                let m = metrics.isZero ? defM : metrics
                let lineH = fixedLineHeight ?? m.lineHeight
                let asc = CGFloat(m.ascent)
                let desc = CGFloat(m.descent)
                let baseline = y + (fixedLineHeight.map { ($0 - asc - desc) / 2 } ?? 0) + asc
                let visW = max(0, visibleWidth)
                let lineX = TextLayoutEngine.lineOriginX(
                    indent: indent, lineWidth: visW, availableWidth: width, isRTL: isRTL)
                let globalRange = (pStart + localStart)..<(pStart + localEnd)
                outLines.append(
                    TextLine(
                        top: y,
                        baseline: baseline,
                        height: lineH,
                        x: lineX,
                        width: visW,
                        range: globalRange,
                        paragraphIndex: pIdx,
                        gapAbove: gapAbove,
                        isParagraphStart: isFirstLineOfPara,
                        endsWithNewline: isHardBreak,
                        hasInlineDecorations: para.hasInlineDecorations,
                        bidiIsRTL: curBidiIsRTL))
                maxWidth = max(maxWidth, lineX + visW)
                y += lineH
                isFirstLineOfPara = false
                if isHardBreak && para.hasBiDiUnits && localEnd < pLen && localEnd > localStart {
                    let uBuf = unitsBuffer()
                    if TextLayoutEngine.isBiDiParagraphSeparator(uBuf[localEnd - 1]) {
                        curBidiIsRTL = TextLayoutEngine.bidiParagraphIsRTL(ns, startingAt: pStart + localEnd)
                    }
                }
            }

            if para.usesCoreText {
                let uBuf = unitsBuffer()
                var pos = 0
                while pos < pLen {
                    var hardEnd = pos
                    while hardEnd < pLen && !TextLayoutEngine.endsLine(uBuf[hardEnd]) { hardEnd += 1 }
                    if hardEnd < pLen {
                        hardEnd =
                            (uBuf[hardEnd] == 0x0D && hardEnd + 1 < pLen && uBuf[hardEnd + 1] == 0x0A)
                            ? hardEnd + 2 : hardEnd + 1
                    }
                    let baseDir: CTWritingDirection? =
                        para.hasBiDiUnits ? (curBidiIsRTL ? .rightToLeft : .leftToRight) : nil
                    var chunkStart = pos
                    while chunkStart < hardEnd {
                        var chunkEnd = min(hardEnd, chunkStart + 4_096)
                        if chunkEnd < hardEnd {
                            var cut = chunkEnd
                            while cut > chunkStart + 2_048 {
                                if uBuf[cut - 1] == 0x20 { break }
                                cut -= 1
                            }
                            if cut > chunkStart + 2_048 { chunkEnd = cut }
                            if chunkEnd < hardEnd && uBuf[chunkEnd - 1] >= 0xD800 && uBuf[chunkEnd - 1] <= 0xDBFF {
                                chunkEnd += 1
                            }
                        }
                        let subAttr = StyledText.attributedSlice(
                            of: ns, range: (pStart + chunkStart)..<(pStart + chunkEnd), runs: runs,
                            baseWritingDirection: baseDir)
                        let ts = CTTypesetterCreateWithAttributedString(subAttr)
                        let chunkLen = chunkEnd - chunkStart
                        var local = 0
                        while local < chunkLen {
                            let indent = isFirstLineOfPara ? para.styled.firstLineIndent : para.styled.headIndent
                            let availW = wraps ? Double(max(1, width - indent)) : Double.greatestFiniteMagnitude
                            let count = max(
                                1, min(CTTypesetterSuggestLineBreak(ts, local, availW), chunkLen - local))
                            let ctLine = CTTypesetterCreateLine(ts, CFRange(location: local, length: count))
                            let visW = max(
                                0,
                                CTLineGetTypographicBounds(ctLine, nil, nil, nil)
                                    - CTLineGetTrailingWhitespaceWidth(ctLine))
                            var metrics = LineFontMetrics.zero
                            for run in (CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []) {
                                var ra: CGFloat = 0
                                var rd: CGFloat = 0
                                var rl: CGFloat = 0
                                _ = CTRunGetTypographicBounds(run, CFRange(), &ra, &rd, &rl)
                                metrics.formMax(
                                    LineFontMetrics(ascent: Float(ra), descent: Float(rd), leading: Float(rl)))
                            }
                            let lineStartLocal = chunkStart + local
                            let lineEndLocal = lineStartLocal + count
                            let hitHard = lineEndLocal > lineStartLocal && TextLayoutEngine.endsLine(uBuf[lineEndLocal - 1])
                            emitLine(
                                localStart: lineStartLocal, localEnd: lineEndLocal,
                                visibleWidth: CGFloat(visW), metrics: metrics, isHardBreak: hitHard)
                            local += count
                        }
                        chunkStart = chunkEnd
                    }
                    pos = hardEnd
                }
                continue
            }

            let segs = para.segments
            let segCount = segs.count
            guard segCount > 0 else { continue }
            var segIdx = 0
            var lineStart = 0
            var partialActive = false

            @inline(__always)
            func segMetrics(_ seg: PreparedSegment) -> LineFontMetrics {
                let idx = seg.metricsIndex
                if idx == 0 { return .zero }
                if idx == 1 { return defM }
                return para.extraMetrics[idx - 2]
            }

            segs.withUnsafeBufferPointer { sBuf in
                while segIdx < segCount {
                    let indent = isFirstLineOfPara ? para.styled.firstLineIndent : para.styled.headIndent
                    let availW = wraps ? Double(max(1, width - indent)) : Double.greatestFiniteMagnitude
                    var k = segIdx
                    var lineW: Double = 0
                    var lineVisW: Double = 0
                    var lastPrimarySeg = -1
                    var lastPrimaryVisW: Double = 0
                    var lastPrimaryMetrics = LineFontMetrics.zero
                    var curMetrics = LineFontMetrics.zero
                    var broke = false

                    if partialActive {
                        let segEnd = Int(sBuf[segIdx].end)
                        if para.isPureASCII {
                            let res = Self.breakOverwideASCII(
                                para: para, from: lineStart, to: segEnd, maxWidth: availW,
                                units: unitsBuffer(), allRuns: runs)
                            if res.fitsWhole {
                                if sBuf[segIdx].isHardBreak {
                                    emitLine(
                                        localStart: lineStart, localEnd: segEnd, visibleWidth: CGFloat(res.visW),
                                        metrics: res.metrics, isHardBreak: true)
                                    lineStart = segEnd
                                    segIdx += 1
                                    partialActive = false
                                    continue
                                }
                                curMetrics = res.metrics
                                if res.visW > 0 { lineVisW = res.visW }
                                if sBuf[segIdx].isPrimaryOpp {
                                    lastPrimarySeg = segIdx
                                    lastPrimaryVisW = lineVisW
                                    lastPrimaryMetrics = curMetrics
                                }
                                lineW = res.totW
                                k = segIdx + 1
                                partialActive = false
                            } else {
                                emitLine(
                                    localStart: lineStart, localEnd: res.end, visibleWidth: CGFloat(res.visW),
                                    metrics: res.metrics, isHardBreak: res.hitHardBreak)
                                lineStart = res.end
                                if res.end >= segEnd {
                                    segIdx += 1
                                    partialActive = false
                                }
                                continue
                            }
                        } else {
                            let baseDir: CTWritingDirection? =
                                para.hasBiDiUnits ? (curBidiIsRTL ? .rightToLeft : .leftToRight) : nil
                            let em = Self.ctLineBreak(
                                para: para, from: lineStart, maxWidth: availW, baseDir: baseDir,
                                units: unitsBuffer(), ns: ns, allRuns: runs)
                            emitLine(
                                localStart: lineStart, localEnd: em.end, visibleWidth: CGFloat(em.visW),
                                metrics: em.metrics, isHardBreak: em.hitHardBreak)
                            lineStart = em.end
                            while segIdx < segCount && Int(sBuf[segIdx].end) <= em.end { segIdx += 1 }
                            partialActive = segIdx < segCount && lineStart < Int(sBuf[segIdx].end)
                            continue
                        }
                    }

                    while k < segCount {
                        let seg = sBuf[k]
                        let sm = segMetrics(seg)
                        let segTot = Double(seg.totalWidth)
                        let segVis = Double(seg.visibleWidth)
                        let candVisW = segVis > 0 ? (lineW + segVis) : lineVisW

                        if seg.isHardBreak {
                            if candVisW <= availW || segVis == 0 {
                                curMetrics.formMax(sm)
                                emitLine(
                                    localStart: lineStart, localEnd: Int(seg.end),
                                    visibleWidth: CGFloat(candVisW),
                                    metrics: curMetrics, isHardBreak: true)
                                lineStart = Int(seg.end)
                                segIdx = k + 1
                                broke = true
                                break
                            }
                        }

                        let nextTotal = lineW + segTot
                        if nextTotal <= availW {
                            curMetrics.formMax(sm)
                            lineVisW = candVisW
                            if seg.isPrimaryOpp {
                                lastPrimarySeg = k
                                lastPrimaryVisW = lineVisW
                                lastPrimaryMetrics = curMetrics
                            }
                            lineW = nextTotal
                            k += 1
                            continue
                        }

                        // CoreText space shortcut: overflow landed inside trailing whitespace of segment k.
                        if seg.hasTrailingSpace && (candVisW <= availW) {
                            curMetrics.formMax(sm)
                            var endSeg = k
                            while endSeg + 1 < segCount && !sBuf[endSeg + 1].isHardBreak
                                && sBuf[endSeg + 1].hasTrailingSpace && sBuf[endSeg + 1].visibleWidth == 0
                            {
                                endSeg += 1
                                curMetrics.formMax(segMetrics(sBuf[endSeg]))
                            }
                            let endOff = Int(sBuf[endSeg].end)
                            emitLine(
                                localStart: lineStart, localEnd: endOff,
                                visibleWidth: CGFloat(candVisW),
                                metrics: curMetrics, isHardBreak: false)
                            lineStart = endOff
                            segIdx = endSeg + 1
                            broke = true
                            break
                        }

                        if lastPrimarySeg >= segIdx {
                            let endOff = Int(sBuf[lastPrimarySeg].end)
                            emitLine(
                                localStart: lineStart, localEnd: endOff,
                                visibleWidth: CGFloat(lastPrimaryVisW),
                                metrics: lastPrimaryMetrics, isHardBreak: false)
                            lineStart = endOff
                            segIdx = lastPrimarySeg + 1
                            broke = true
                            break
                        }

                        let segEnd = Int(seg.end)
                        if para.isPureASCII {
                            let res = Self.breakOverwideASCII(
                                para: para, from: lineStart, to: segEnd, maxWidth: availW,
                                units: unitsBuffer(), allRuns: runs)
                            emitLine(
                                localStart: lineStart, localEnd: res.end, visibleWidth: CGFloat(res.visW),
                                metrics: res.metrics, isHardBreak: res.hitHardBreak)
                            lineStart = res.end
                            while segIdx < segCount && Int(sBuf[segIdx].end) <= res.end { segIdx += 1 }
                            if segIdx < segCount && lineStart < Int(sBuf[segIdx].end) { partialActive = true }
                        } else {
                            let baseDir: CTWritingDirection? =
                                para.hasBiDiUnits ? (curBidiIsRTL ? .rightToLeft : .leftToRight) : nil
                            let em = Self.ctLineBreak(
                                para: para, from: lineStart, maxWidth: availW, baseDir: baseDir,
                                units: unitsBuffer(), ns: ns, allRuns: runs)
                            emitLine(
                                localStart: lineStart, localEnd: em.end, visibleWidth: CGFloat(em.visW),
                                metrics: em.metrics, isHardBreak: em.hitHardBreak)
                            lineStart = em.end
                            while segIdx < segCount && Int(sBuf[segIdx].end) <= em.end { segIdx += 1 }
                            if segIdx < segCount && lineStart < Int(sBuf[segIdx].end) { partialActive = true }
                        }
                        broke = true
                        break
                    }

                    if !broke {
                        emitLine(
                            localStart: lineStart, localEnd: pLen, visibleWidth: CGFloat(lineVisW),
                            metrics: curMetrics, isHardBreak: false)
                        segIdx = segCount
                    }
                }
            }
        }

        return TextLayout(
            prepared: self,
            availableWidth: width,
            size: CGSize(width: ceil(maxWidth), height: ceil(y)),
            lines: outLines,
            hasComplexBiDi: hasComplexBiDi)
    }

    // MARK: - Paragraph Preparation

    private static func lookupFontTableIndex(
        _ font: CTFont,
        cache: inout [(font: CTFont, table: FontWidthTable)]
    ) -> Int {
        for idx in cache.indices where cache[idx].font === font || CFEqual(cache[idx].font, font) {
            return idx
        }
        let idx = cache.count
        cache.append((font, FontWidthTable.table(for: font)))
        return idx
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

        var hasInlineDec = false
        var hasTabs = false
        let runCount = runSlice.count
        var runTableIndices = [Int](repeating: 0, count: runCount)
        for offset in 0..<runCount {
            let run = allRuns[runSlice.lowerBound + offset]
            let st = run.style
            if st.isInlineCode || st.isUnderlined || st.isStruck || st.linkIndex != nil {
                hasInlineDec = true
            }
            if run.tabInterval > 0 { hasTabs = true }
            runTableIndices[offset] = lookupFontTableIndex(run.font.font, cache: &fontTableCache)
        }
        let defaultMetrics =
            runCount > 0
            ? fontTableCache[runTableIndices[0]].table.baseMetrics
            : LineFontMetrics(ascent: 12, descent: 3, leading: 0)

        var units = [UInt16](repeating: 0, count: pLen)
        nsString.getCharacters(&units, range: NSRange(location: pStart, length: pLen))

        var nonASCIICount = 0
        var hasBiDiUnits = false
        var hasControlOrTab = !options.wraps || hasTabs
        for i in 0..<pLen {
            let u = units[i]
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
                defaultMetrics: defaultMetrics, extraMetrics: [], segments: [],
                usesCoreText: true, isPureASCII: false,
                hasInlineDecorations: hasInlineDec, hasBiDiUnits: hasBiDiUnits)
        }

        let pureASCII = nonASCIICount == 0
        let primaryOpps: [Int] =
            if pureASCII {
                fastASCIITokenize(units)
            } else {
                tokenizeRange(
                    cf: cfString, range: CFRange(location: pStart, length: pLen), baseOffset: pStart,
                    reusable: &reusableTokenizer)
            }

        var segs: [PreparedSegment] = []
        segs.reserveCapacity(primaryOpps.count + 4)
        var extras: [LineFontMetrics] = []
        var extraMap: [LineFontMetrics: UInt16] = [:]

        @inline(__always)
        func packFlags(metrics m: LineFontMetrics, isPrimary: Bool, isHard: Bool, hasTrail: Bool) -> UInt16 {
            let mIdx: UInt16
            if m.isZero {
                mIdx = 0
            } else if m == defaultMetrics {
                mIdx = 1
            } else if let existing = extraMap[m] {
                mIdx = existing
            } else {
                extras.append(m)
                let idx = UInt16(extras.count + 1)
                extraMap[m] = idx
                mIdx = idx
            }
            var v = mIdx & 0x1FFF
            if isPrimary { v |= 0x2000 }
            if isHard { v |= 0x4000 }
            if hasTrail { v |= 0x8000 }
            return v
        }

        // Fast path 1: 100% pure ASCII paragraphs use the per-font width/kern table directly.
        if pureASCII {
            var spanIdx = 0
            units.withUnsafeBufferPointer { uBuf in
                emitSegments(units: units, startOffset: 0, primaryOpps: primaryOpps, out: &segs) {
                    segStart, segEnd, isPrimary, isHard in
                    var visEnd = segEnd
                    while visEnd > segStart && (uBuf[visEnd - 1] == 0x20 || uBuf[visEnd - 1] == 0x0A) {
                        visEnd -= 1
                    }
                    var tot: Double = 0
                    var vis: Double = 0
                    var m = LineFontMetrics.zero
                    for i in segStart..<segEnd {
                        let globalI = pStart + i
                        while spanIdx + 1 < runCount, globalI >= allRuns[runSlice.lowerBound + spanIdx].range.upperBound {
                            spanIdx += 1
                        }
                        let run = allRuns[runSlice.lowerBound + spanIdx]
                        let tbl = fontTableCache[runTableIndices[spanIdx]].table
                        m.formMax(tbl.baseMetrics)
                        let u = Int(uBuf[i])
                        if u == 0x0A { continue }
                        var w = Double(tbl.asciiWidths[u])
                        if tbl.hasASCIIKerning, globalI + 1 < run.range.upperBound, i + 1 < pLen {
                            let nu = Int(uBuf[i + 1])
                            if nu != 0x0A && nu < 128 { w += Double(tbl.asciiKern[u * 128 + nu]) }
                        }
                        tot += w
                        if i < visEnd { vis = tot }
                    }
                    return PreparedSegment(
                        end: UInt32(segEnd), totalWidth: Float(tot), visibleWidth: Float(vis),
                        metricsAndFlags: packFlags(
                            metrics: m, isPrimary: isPrimary, isHard: isHard, hasTrail: visEnd < segEnd && !isHard))
                }
            }
            return Paragraph(
                styled: styled, range: range, runSlice: runSlice, isRTL: false,
                defaultMetrics: defaultMetrics, extraMetrics: extras, segments: segs,
                usesCoreText: false, isPureASCII: true,
                hasInlineDecorations: hasInlineDec, hasBiDiUnits: false)
        }

        // Path 2: Any paragraph containing non-ASCII or BiDi (including sparse BOM + 1 MB ASCII).
        // Shape in bounded 2 KB windows (using FontWidthTable for pure-ASCII chunks and CTLine for
        // non-ASCII chunks), extract compact PreparedSegments for 0.01 ms resize, then discard unit arrays.
        var unitW = [Float](repeating: 0, count: pLen)
        var unitMetrics = [LineFontMetrics](repeating: .zero, count: pLen)
        var chunkDir: CTWritingDirection? =
            hasBiDiUnits
            ? (TextLayoutEngine.bidiParagraphIsRTL(nsString, startingAt: pStart) ? .rightToLeft : .leftToRight)
            : nil
        var s = 0
        var asciiRunIdx = 0
        while s < pLen {
            var e = min(pLen, s + 2_048)
            for k in s..<e where TextLayoutEngine.endsLine(units[k]) {
                e = k + 1
                break
            }
            let lo = (s > 0 && !TextLayoutEngine.endsLine(units[s - 1])) ? max(0, s - 64) : s
            var hi = min(pLen, e + 64)
            for k in e..<hi where TextLayoutEngine.endsLine(units[k]) {
                hi = k
                break
            }
            var chunkPureASCII = !hasBiDiUnits
            if chunkPureASCII {
                for k in lo..<hi {
                    let u = units[k]
                    if u >= 0x80 || (u < 0x20 && u != 0x0A) || u == 0x7F {
                        chunkPureASCII = false
                        break
                    }
                }
            }
            if chunkPureASCII {
                for u in s..<e {
                    let globalU = pStart + u
                    while asciiRunIdx + 1 < runCount,
                        globalU >= allRuns[runSlice.lowerBound + asciiRunIdx].range.upperBound
                    {
                        asciiRunIdx += 1
                    }
                    let run = allRuns[runSlice.lowerBound + asciiRunIdx]
                    let tbl = fontTableCache[runTableIndices[asciiRunIdx]].table
                    unitMetrics[u] = tbl.baseMetrics
                    let cu = Int(units[u])
                    if cu == 0x0A { continue }
                    var w = tbl.asciiWidths[cu]
                    if tbl.hasASCIIKerning, globalU + 1 < run.range.upperBound, u + 1 < pLen {
                        let nu = Int(units[u + 1])
                        if nu != 0x0A && nu < 128 { w += tbl.asciiKern[cu * 128 + nu] }
                    }
                    unitW[u] = w
                }
                s = e
                continue
            }
            let subAttr = StyledText.attributedSlice(
                of: nsString, range: (pStart + lo)..<(pStart + hi), runs: allRuns,
                baseWritingDirection: chunkDir)
            let line = CTLineCreateWithAttributedString(subAttr)
            for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
                let gc = CTRunGetGlyphCount(run)
                guard gc > 0 else { continue }
                var pos = [CGPoint](repeating: .zero, count: gc)
                var idx = [CFIndex](repeating: 0, count: gc)
                CTRunGetPositions(run, CFRange(), &pos)
                CTRunGetStringIndices(run, CFRange(), &idx)
                var ra: CGFloat = 0
                var rd: CGFloat = 0
                var rl: CGFloat = 0
                let rw = CTRunGetTypographicBounds(run, CFRange(), &ra, &rd, &rl)
                let rm = LineFontMetrics(ascent: Float(ra), descent: Float(rd), leading: Float(rl))
                let runRight = Double(pos[0].x) + rw
                let isRTLRun = CTRunGetStatus(run).contains(.rightToLeft)
                for m in 0..<gc {
                    var u = lo + idx[m]
                    let w = (m + 1 < gc) ? Double(pos[m + 1].x - pos[m].x) : (runRight - Double(pos[m].x))
                    if isRTLRun && w < 0 && m > 0 && idx[m - 1] > idx[m] {
                        u = lo + idx[m - 1]
                    }
                    guard u >= s && u < e else { continue }
                    unitW[u] += Float(w)
                    unitMetrics[u].formMax(rm)
                }
            }
            var rIdx = runSlice.lowerBound
            for u in s..<e where unitMetrics[u].isZero && units[u] != 0x2060
                && TextLayoutEngine.startsCluster(nsString, at: pStart + u)
            {
                let gU = pStart + u
                while rIdx + 1 < runSlice.upperBound, gU >= allRuns[rIdx].range.upperBound { rIdx += 1 }
                unitMetrics[u] = fontTableCache[runTableIndices[rIdx - runSlice.lowerBound]].table.baseMetrics
            }
            if hasBiDiUnits && e < pLen && e > s && TextLayoutEngine.isBiDiParagraphSeparator(units[e - 1]) {
                chunkDir =
                    TextLayoutEngine.bidiParagraphIsRTL(nsString, startingAt: pStart + e)
                    ? .rightToLeft : .leftToRight
            }
            s = e
        }

        emitSegments(units: units, startOffset: 0, primaryOpps: primaryOpps, out: &segs) {
            segStart, segEnd, isPrimary, isHard in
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
            return PreparedSegment(
                end: UInt32(segEnd), totalWidth: Float(tot), visibleWidth: Float(vis),
                metricsAndFlags: packFlags(metrics: m, isPrimary: isPrimary, isHard: isHard, hasTrail: hasBreakSpace))
        }

        return Paragraph(
            styled: styled, range: range, runSlice: runSlice, isRTL: isRTL,
            defaultMetrics: defaultMetrics, extraMetrics: extras, segments: segs,
            usesCoreText: false, isPureASCII: false,
            hasInlineDecorations: hasInlineDec, hasBiDiUnits: hasBiDiUnits)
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
        let n = units.count
        guard n > 0 else { return [] }
        var out: [Int] = []
        out.reserveCapacity(max(8, n / 5))
        var nonSPBefore: UInt8 = 255
        var inNumeric = false
        var numClosed = false

        units.withUnsafeBufferPointer { uBuf in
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
        }
        return out
    }

    static func tokenizeRange(
        cf: CFString, range: CFRange, baseOffset: Int, reusable: inout CFStringTokenizer?
    ) -> [Int] {
        let tok: CFStringTokenizer
        if let existing = reusable {
            CFStringTokenizerSetString(existing, cf, range)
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

    private static func emitSegments(
        units: [UInt16],
        startOffset: Int,
        primaryOpps: [Int],
        out: inout [PreparedSegment],
        build: (_ start: Int, _ end: Int, _ isPrimary: Bool, _ isHardBreak: Bool) -> PreparedSegment
    ) {
        var prev = startOffset
        for opp in primaryOpps where opp > prev {
            var segStart = prev
            var i = prev
            while i < opp {
                let u = units[i]
                if TextLayoutEngine.endsLine(u) {
                    let breakEnd = (u == 0x0D && i + 1 < opp && units[i + 1] == 0x0A) ? i + 2 : i + 1
                    out.append(build(segStart, breakEnd, true, true))
                    segStart = breakEnd
                    i = breakEnd
                } else if FontWidthTable.isBreakableWhitespace(u) {
                    while i < opp && FontWidthTable.isBreakableWhitespace(units[i]) { i += 1 }
                    if i < opp && !TextLayoutEngine.endsLine(units[i]) {
                        out.append(build(segStart, i, false, false))
                        segStart = i
                    }
                } else {
                    i += 1
                }
            }
            if segStart < opp {
                out.append(build(segStart, opp, true, false))
            }
            prev = opp
        }
    }

    // MARK: - Emergency Breaks

    @inline(__always)
    private static func visibleEnd(in units: [UInt16], from start: Int, to end: Int) -> Int {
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

    private static func breakOverwideASCII(
        para: Paragraph, from start: Int, to end: Int, maxWidth: Double,
        units: [UInt16], allRuns: [StyledRun]
    ) -> (end: Int, totW: Double, visW: Double, metrics: LineFontMetrics, hitHardBreak: Bool, fitsWhole: Bool) {
        let pStart = para.range.lowerBound
        let pLen = para.range.count
        let visEnd = visibleEnd(in: units, from: start, to: end)
        var rIdx = para.runSlice.lowerBound
        while rIdx + 1 < para.runSlice.upperBound, pStart + start >= allRuns[rIdx].range.upperBound { rIdx += 1 }
        var curTbl = FontWidthTable.table(for: allRuns[rIdx].font)
        var tot: Double = 0
        var vis: Double = 0
        var m = LineFontMetrics.zero
        var i = start
        while i < end {
            let globalI = pStart + i
            if globalI >= allRuns[rIdx].range.upperBound, rIdx + 1 < para.runSlice.upperBound {
                while rIdx + 1 < para.runSlice.upperBound, globalI >= allRuns[rIdx].range.upperBound { rIdx += 1 }
                curTbl = FontWidthTable.table(for: allRuns[rIdx].font)
            }
            let u = Int(units[i])
            m.formMax(curTbl.baseMetrics)
            if u == 0x0A { return (i + 1, tot, vis, m, true, i + 1 >= end) }
            var w = Double(curTbl.asciiWidths[u])
            if curTbl.hasASCIIKerning && globalI + 1 < allRuns[rIdx].range.upperBound && i + 1 < pLen {
                let nu = Int(units[i + 1])
                if nu != 0x0A && nu < 128 { w += Double(curTbl.asciiKern[u * 128 + nu]) }
            }
            if tot + w > maxWidth {
                if i >= visEnd && vis <= maxWidth {
                    return (end, tot, vis, m, false, false)
                }
                if i > start {
                    if u == 0x20 || u == 0x09 {
                        var e = i
                        while e < end && (units[e] == 0x20 || units[e] == 0x09) { e += 1 }
                        return (e, tot, vis, m, false, false)
                    }
                    return (i, tot, vis, m, false, false)
                }
                return (i + 1, w, i < visEnd ? w : 0, m, false, false)
            }
            tot += w
            if i < visEnd { vis = tot }
            i += 1
        }
        return (end, tot, vis, m, false, true)
    }

    private static func ctLineBreak(
        para: Paragraph, from start: Int, maxWidth: Double, baseDir: CTWritingDirection?,
        units: [UInt16], ns: NSString, allRuns: [StyledRun]
    ) -> (end: Int, visW: Double, metrics: LineFontMetrics, hitHardBreak: Bool) {
        let pStart = para.range.lowerBound
        let pLen = para.range.count
        var ctxStart = max(0, start - 64)
        for k in stride(from: start - 1, through: ctxStart, by: -1) where TextLayoutEngine.endsLine(units[k]) {
            ctxStart = k + 1
            break
        }
        while ctxStart < start && units[ctxStart] >= 0xDC00 && units[ctxStart] <= 0xDFFF {
            ctxStart += 1
        }
        var windowEnd = min(pLen, start + 2_048)
        for k in start..<windowEnd where TextLayoutEngine.endsLine(units[k]) {
            windowEnd = (units[k] == 0x0D && k + 1 < pLen && units[k + 1] == 0x0A) ? k + 2 : k + 1
            break
        }
        if windowEnd < pLen && windowEnd > start && units[windowEnd - 1] >= 0xD800 && units[windowEnd - 1] <= 0xDBFF {
            windowEnd += 1
        }
        let subAttr = StyledText.attributedSlice(
            of: ns, range: (pStart + ctxStart)..<(pStart + windowEnd), runs: allRuns,
            baseWritingDirection: baseDir)
        let typesetter = CTTypesetterCreateWithAttributedString(subAttr)
        let localStart = start - ctxStart
        let count = max(1, min(CTTypesetterSuggestLineBreak(typesetter, localStart, maxWidth), windowEnd - start))
        let ctLine = CTTypesetterCreateLine(typesetter, CFRange(location: localStart, length: count))
        let visW = max(
            0,
            CTLineGetTypographicBounds(ctLine, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(ctLine))
        var metrics = LineFontMetrics.zero
        for run in (CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []) {
            var ra: CGFloat = 0
            var rd: CGFloat = 0
            var rl: CGFloat = 0
            _ = CTRunGetTypographicBounds(run, CFRange(), &ra, &rd, &rl)
            metrics.formMax(LineFontMetrics(ascent: Float(ra), descent: Float(rd), leading: Float(rl)))
        }
        if metrics.isZero { metrics = para.defaultMetrics }
        let end = start + count
        let hitHard = end > start && TextLayoutEngine.endsLine(units[end - 1])
        return (end, visW, metrics, hitHard)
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

    private static func sameStyledParagraph(_ a: StyledParagraph, _ b: StyledParagraph) -> Bool {
        a.start == b.start && a.firstLineIndent == b.firstLineIndent && a.headIndent == b.headIndent
            && a.spacingBefore == b.spacingBefore && a.quoteBars == b.quoteBars && a.isRule == b.isRule
            && a.taskMarker?.x == b.taskMarker?.x && a.taskMarker?.checked == b.taskMarker?.checked
    }

    private static func sameRuns(
        _ a: [StyledRun], _ aRange: Range<Int>, _ b: [StyledRun], _ bRange: Range<Int>
    ) -> Bool {
        guard aRange.count == bRange.count else { return false }
        for (i, j) in zip(aRange, bRange) where a[i] != b[j] { return false }
        return true
    }

    private static func sameTextSlice(_ a: String, _ b: String, utf16Range: Range<Int>) -> Bool {
        let aUTF16 = a.utf16
        let bUTF16 = b.utf16
        guard utf16Range.upperBound <= aUTF16.count, utf16Range.upperBound <= bUTF16.count else { return false }
        let aLo = aUTF16.index(aUTF16.startIndex, offsetBy: utf16Range.lowerBound)
        let aHi = aUTF16.index(aLo, offsetBy: utf16Range.count)
        let bLo = bUTF16.index(bUTF16.startIndex, offsetBy: utf16Range.lowerBound)
        let bHi = bUTF16.index(bLo, offsetBy: utf16Range.count)
        return a[aLo..<aHi] == b[bLo..<bHi]
    }

    private static func paragraphBytes(_ p: Paragraph) -> Int {
        p.segments.count * MemoryLayout<PreparedSegment>.stride + 96
    }
}
