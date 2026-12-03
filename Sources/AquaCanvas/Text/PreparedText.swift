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

// 16 bytes: `end` is the paragraph-local UTF-16 offset where the segment ends.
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

    @inline(__always)
    init(
        end: Int, totalWidth: Double, visibleWidth: Double, metricsIndex: UInt16,
        isPrimaryOpp: Bool, isHardBreak: Bool = false, hasTrailingSpace: Bool = false
    ) {
        self.end = UInt32(end)
        self.totalWidth = Float(totalWidth)
        self.visibleWidth = Float(visibleWidth)
        metricsAndFlags =
            (metricsIndex & 0x1FFF) | (isPrimaryOpp ? 0x2000 : 0) | (isHardBreak ? 0x4000 : 0)
            | (hasTrailingSpace ? 0x8000 : 0)
    }
}

public final class PreparedText: Sendable {
    private static let nextCacheID = Atomic<UInt64>(1)

    // Packed to 24 bytes (down from 56).
    public struct CodeLine: Equatable, Sendable {
        private let byteStart: Int32
        private let byteEnd: Int32
        private let utf16Start: Int32
        private let utf16End: Int32
        private let packedWidth: Float
        private let flags: UInt8

        public var byteRange: Range<Int> { Int(byteStart)..<Int(byteEnd) }
        public var utf16Range: Range<Int> { Int(utf16Start)..<Int(utf16End) }
        public var width: CGFloat { CGFloat(packedWidth) }
        public var isPureASCII: Bool { flags & 1 != 0 }
        public var hasTabs: Bool { flags & 2 != 0 }
        public var endsWithNewline: Bool { flags & 4 != 0 }

        public init(
            byteRange: Range<Int>, utf16Range: Range<Int>, width: CGFloat, isPureASCII: Bool,
            hasTabs: Bool, endsWithNewline: Bool
        ) {
            byteStart = Int32(truncatingIfNeeded: byteRange.lowerBound)
            byteEnd = Int32(truncatingIfNeeded: byteRange.upperBound)
            utf16Start = Int32(truncatingIfNeeded: utf16Range.lowerBound)
            utf16End = Int32(truncatingIfNeeded: utf16Range.upperBound)
            packedWidth = Float(width)
            flags = (isPureASCII ? 1 : 0) | (hasTabs ? 2 : 0) | (endsWithNewline ? 4 : 0)
        }
    }

    public struct CoreTextHardLine: Sendable {
        let start: Int32
        let end: Int32
        let visibleWidth: Float
        let metrics: LineFontMetrics
        let isHardBreak: Bool
        let bidiIsRTL: Bool
    }

    public struct Paragraph: Sendable {
        public let styled: StyledParagraph
        public let range: Range<Int>
        public let runSlice: Range<Int>
        public let isRTL: Bool
        public let defaultMetrics: LineFontMetrics
        public let extraMetrics: [LineFontMetrics]
        let content: Content
        public let isPureASCII: Bool
        public let hasInlineDecorations: Bool
        public let hasBiDiUnits: Bool

        // A paragraph is fitted from one or the other, so sharing a field saves a retain per copy.
        enum Content: Sendable {
            case segments([PreparedSegment])
            case coreTextHardLines([CoreTextHardLine])
        }

        public var segments: [PreparedSegment] {
            if case .segments(let segments) = content { segments } else { [] }
        }

        @inline(__always) func metrics(of segment: PreparedSegment) -> LineFontMetrics {
            switch segment.metricsIndex {
            case 0: .zero
            case 1: defaultMetrics
            case let index: extraMetrics[index - 2]
            }
        }
    }

    let cacheID = PreparedText.nextCacheID.wrappingAdd(1, ordering: .relaxed).oldValue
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

    public static let empty = PreparedText(StyledText(), options: .init(lineSpacing: 0))

    public init(
        _ styled: StyledText, options: TextLayoutEngine.Options, previous: PreparedText? = nil
    ) {
        text = styled.text
        length = styled.length
        runs = styled.runs
        links = styled.links
        self.options = options
        codeLines = nil
        codeFontTable = nil
        codeTabInterval = 0

        let styledParagraphs =
            styled.paragraphs.isEmpty ? [StyledParagraph(start: 0)] : styled.paragraphs
        var builtParagraphs: [Paragraph] = []
        builtParagraphs.reserveCapacity(styledParagraphs.count)
        var anyParaDec = false
        var anyBiDi = false
        var bytes = 128 + styled.runs.count * 48

        let reusable = previous.flatMap {
            $0.options.wraps == options.wraps
                && $0.options.fixedLineHeight == options.fixedLineHeight
                && $0.options.alignsRTLToWidth == options.alignsRTLToWidth
                && $0.codeLines == nil ? $0 : nil
        }
        let sharedPrefix =
            reusable.map { TextDiff.firstDifferingUTF16($0.text, styled.text) } ?? 0

        var fontTableCache: [(font: CTFont, table: FontWidthTable)] = []
        let asciiMode: Int =
            if options.wraps && !styled.runs.contains(where: { $0.tabInterval > 0 }) {
                styled.text.utf8.withContiguousStorageIfAvailable { buf -> Int in
                    if Self.isPurePrintableASCIIOrLF(buf) { return 1 }
                    let hasBOM =
                        buf.count > 3 && buf.starts(with: [0xEF, 0xBB, 0xBF]) && buf[3] != 0x2D
                    return hasBOM && Self.isPurePrintableASCIIOrLF(.init(rebasing: buf[3...]))
                        ? 2 : 0
                } ?? 0
            } else {
                0
            }

        func buildAll(prepareOne: (StyledParagraph, Range<Int>, Range<Int>) -> Paragraph) {
            let (oldParagraphs, oldRuns) = (reusable?.paragraphs ?? [], reusable?.runs ?? [])
            var runCursor = 0
            for pIdx in styledParagraphs.indices {
                let sp = styledParagraphs[pIdx]
                let pStart = sp.start
                let pEnd =
                    pIdx + 1 < styledParagraphs.count
                    ? styledParagraphs[pIdx + 1].start : styled.length
                guard pEnd > pStart else { continue }
                let pRange = pStart..<pEnd
                while runCursor < styled.runs.count,
                    styled.runs[runCursor].range.upperBound <= pStart
                { runCursor += 1 }
                var runEnd = runCursor
                while runEnd < styled.runs.count, styled.runs[runEnd].range.lowerBound < pEnd {
                    runEnd += 1
                }
                let runSlice = runCursor..<runEnd
                if !sp.quoteBars.isEmpty || sp.isRule || sp.taskMarker != nil { anyParaDec = true }

                // Its own exit: sharing the tail below costs streaming updates 5%.
                if pIdx < oldParagraphs.count {
                    let old = oldParagraphs[pIdx]
                    if old.range == pRange, pRange.upperBound <= sharedPrefix, old.styled == sp,
                        Self.sameRuns(
                            oldRuns, old.runSlice, styled.runs, runSlice, clippedTo: pRange)
                    {
                        builtParagraphs.append(old)
                        if old.hasBiDiUnits { anyBiDi = true }
                        bytes += Self.paragraphBytes(old)
                        continue
                    }
                }
                let para = prepareOne(sp, pRange, runSlice)
                if para.hasBiDiUnits { anyBiDi = true }
                bytes += Self.paragraphBytes(para)
                builtParagraphs.append(para)
            }
        }

        if asciiMode > 0 {
            let hasBOM = asciiMode == 2
            styled.text.utf8.withContiguousStorageIfAvailable { fullBytes in
                buildAll { sp, pRange, runSlice in
                    // The BOM is one UTF-16 unit but three UTF-8 bytes.
                    let bomLead = hasBOM && pRange.lowerBound == 0
                    let shift = hasBOM ? 2 : 0
                    let bytes = fullBytes[
                        (bomLead ? 3 : pRange.lowerBound + shift)..<(pRange.upperBound + shift)]
                    return Self.preparePureASCIIParagraph(
                        styled: sp, range: pRange, runSlice: runSlice, allRuns: styled.runs,
                        units: .init(rebasing: bytes),
                        fonts: RunFonts(runSlice, of: styled.runs, cache: &fontTableCache),
                        leadingBOM: bomLead)
                }
            }
        } else {
            let ns = styled.text as NSString
            var reusableTokenizer: CFStringTokenizer?
            var sparseCache = ParagraphMeasurer.SparseWordCache()
            buildAll { sp, pRange, runSlice in
                Self.prepareParagraph(
                    styled: sp, range: pRange, runSlice: runSlice, allRuns: styled.runs,
                    nsString: ns, options: options,
                    reusableTokenizer: &reusableTokenizer, fontTableCache: &fontTableCache,
                    sparseCache: &sparseCache)
            }
            if let reusableTokenizer { Self.tokenizers.checkIn(reusableTokenizer) }
        }

        paragraphs = builtParagraphs
        hasParagraphDecorations = anyParaDec
        hasComplexBiDi = anyBiDi
        retainedBytes = bytes
    }

    public init(code: String, colorSpans: [TextColorSpan] = [], style: TextStyle) {
        let codeFont = style.font(.code)
        let table = FontWidthTable.table(for: codeFont)
        let tabInterval = style.codeTabInterval
        var runs: [StyledRun] = []
        let total = code.utf16.count
        var cursor = 0
        func appendRun(to end: Int, color: TextColor = .primary) {
            guard end > cursor else { return }
            runs.append(
                .init(
                    range: cursor..<end, font: codeFont, style: TextRunStyle(color: color),
                    tabInterval: tabInterval))
            cursor = end
        }
        for span in colorSpans
        where span.range.lowerBound >= cursor && span.range.upperBound <= total {
            appendRun(to: span.range.lowerBound)
            appendRun(to: span.range.upperBound, color: span.color)
        }
        appendRun(to: total)

        text = code
        length = total
        self.runs = runs
        links = []
        options = .init(lineSpacing: 0, wraps: false, fixedLineHeight: style.codeLineHeight)
        codeFontTable = table
        codeTabInterval = tabInterval
        hasParagraphDecorations = false

        var lines: [CodeLine] = []
        var totalUTF16 = 0
        var anyBiDi = false
        let (asciiWidths, uniformAdv) = (table.asciiWidths, table.uniformASCIIAdvance)
        let fallbackAdv = max(1, CGFloat(asciiWidths[0x30]))

        func scanBytes(_ bytes: UnsafeBufferPointer<UInt8>) {
            guard let base = bytes.baseAddress else { return }
            let count = bytes.count
            lines.reserveCapacity(max(8, count / 40))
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
                if lineIsPureASCII {
                    if uniformAdv > 0 { advanceUniformText(to: contentEndByte) }
                    width = visibleX
                } else {
                    let measured = Self.measureNonASCIICodeLine(
                        code: code, byteRange: lineByteStart..<contentEndByte, table: table,
                        tabInterval: tabInterval)
                    width = CGFloat(measured.width)
                    if measured.hasBiDi { anyBiDi = true }
                }
                lines.append(
                    CodeLine(
                        byteRange: lineByteStart..<contentEndByte,
                        utf16Range: lineUTF16Start..<lineEndUTF16,
                        width: width, isPureASCII: lineIsPureASCII, hasTabs: lineHasTabs,
                        endsWithNewline: endsWithNewline))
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
                if b == 0x0A {
                    let contentEnd = (idx > lineByteStart && base[idx - 1] == 0x0D) ? idx - 1 : idx
                    totalUTF16 += 1
                    finishLine(
                        contentEndByte: contentEnd, lineEndUTF16: totalUTF16, endsWithNewline: true)
                    idx += 1
                    lineByteStart = idx
                    lineUTF16Start = totalUTF16
                    textStart = idx
                    colX = 0
                    visibleX = 0
                    lineIsPureASCII = true
                    lineHasTabs = false
                } else if b == 0x0D, idx + 1 < count, base[idx + 1] == 0x0A {
                    totalUTF16 += 1
                    idx += 1
                } else if b < 0x80 {
                    if b == 0x09 {
                        if uniformAdv > 0 {
                            advanceUniformText(to: idx)
                            textStart = idx + 1
                        }
                        lineHasTabs = true
                        colX = FontWidthTable.nextTabX(
                            after: colX, tabInterval: tabInterval, fallbackAdvance: fallbackAdv)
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

        var contiguous = code
        contiguous.withUTF8(scanBytes)
        paragraphs = [
            Paragraph(
                styled: StyledParagraph(start: 0), range: 0..<total, runSlice: runs.indices,
                isRTL: false,
                defaultMetrics: table.baseMetrics, extraMetrics: [], content: .segments([]),
                isPureASCII: false,
                hasInlineDecorations: false, hasBiDiUnits: anyBiDi)
        ]
        codeLines = lines
        hasComplexBiDi = anyBiDi
        retainedBytes = 128 + lines.count * MemoryLayout<CodeLine>.stride + runs.count * 48
    }

    public func fit(width: CGFloat, expectedLineCount: Int = 0) -> TextLayout {
        guard length > 0 else { return .empty }
        if let codeLines, let codeFontTable {
            return fitCode(codeLines, table: codeFontTable, width: width)
        }
        var fitter = LineFitter(prepared: self, width: width, expectedLineCount: expectedLineCount)
        for index in paragraphs.indices { fitter.fit(paragraphAt: index) }
        return TextLayout(
            prepared: self, availableWidth: width,
            size: CGSize(width: ceil(fitter.maxWidth), height: ceil(fitter.y)),
            lines: fitter.lines, hasComplexBiDi: hasComplexBiDi)
    }

    private func fitCode(_ codeLines: [CodeLine], table: FontWidthTable, width: CGFloat)
        -> TextLayout
    {
        let metrics = table.baseMetrics
        let lineHeight = options.fixedLineHeight ?? metrics.lineHeight
        let baselineShift =
            (lineHeight - CGFloat(metrics.ascent) - CGFloat(metrics.descent)) / 2
            + CGFloat(metrics.ascent)
        let usesFastBytes =
            runs.count == 1 && runs[0].style.color == .primary && table.uniformASCIIAdvance > 0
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
            lines: lines, hasComplexBiDi: hasComplexBiDi)
    }

    private struct RunFonts {
        var tables: [FontWidthTable] = []
        var hasInlineDecorations = false
        var hasTabs = false
        init(
            _ runSlice: Range<Int>, of runs: [StyledRun],
            cache: inout [(font: CTFont, table: FontWidthTable)]
        ) {
            tables.reserveCapacity(runSlice.count)
            for run in runs[runSlice] {
                let s = run.style
                if s.isInlineCode || s.isUnderlined || s.isStruck || s.linkIndex != nil {
                    hasInlineDecorations = true
                }
                if run.tabInterval > 0 { hasTabs = true }
                let font = run.font.font
                if let hit = cache.first(where: { $0.font === font || CFEqual($0.font, font) }) {
                    tables.append(hit.table)
                } else {
                    let t = FontWidthTable.table(for: font)
                    cache.append((font, t))
                    tables.append(t)
                }
            }
        }
        var defaultMetrics: LineFontMetrics { tables[0].baseMetrics }
    }

    private static func isPurePrintableASCIIOrLF(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = bytes.baseAddress else { return true }
        let count = bytes.count
        var i = 0
        let (spVec, hiVec) = (SIMD16<UInt8>(repeating: 0x20), SIMD16<UInt8>(repeating: 0x7E))
        let lfVec = SIMD16<UInt8>(repeating: 0x0A)
        while i + 16 <= count {
            let v = UnsafeRawPointer(base + i).loadUnaligned(as: SIMD16<UInt8>.self)
            if any((v .> hiVec) .| ((v .< spVec) .& (v .!= lfVec))) { return false }
            i += 16
        }
        while i < count {
            let b = base[i]
            if b > 0x7E || (b < 0x20 && b != 0x0A) { return false }
            i += 1
        }
        return true
    }

    // Fused single-pass ASCII UAX #14 tokenizer + space-splitter + width accumulator (zero intermediate array).
    private static func preparePureASCIIParagraph<Unit: UnsignedInteger>(
        styled: StyledParagraph, range: Range<Int>, runSlice: Range<Int>, allRuns: [StyledRun],
        units: UnsafeBufferPointer<Unit>, fonts: RunFonts, leadingBOM: Bool = false
    ) -> Paragraph {
        let (bomShift, n) = (leadingBOM ? 1 : 0, units.count)
        let origin = range.lowerBound + bomShift
        var segmentMetrics = SegmentMetrics(defaultMetrics: fonts.defaultMetrics)
        var segs: [PreparedSegment] = []

        if n == 0 {  // The paragraph is only the BOM.
            segs.append(
                PreparedSegment(
                    end: 1, totalWidth: 0, visibleWidth: 0,
                    metricsIndex: segmentMetrics.index(of: fonts.defaultMetrics),
                    isPrimaryOpp: true))
        } else {
            segs.reserveCapacity(max(8, n / 5))
            var runIdx = runSlice.lowerBound
            var tot: Double = 0
            var vis: Double = 0
            var visEnd = 0
            var segM = leadingBOM ? fonts.defaultMetrics : LineFontMetrics.zero
            var lb = ASCIILBState()

            asciiLBClass.withUnsafeBufferPointer { cBuf in
                asciiPairAction.withUnsafeBufferPointer { pBuf in
                    var i = 0
                    while i < n {
                        while runIdx + 1 < runSlice.upperBound,
                            origin + i >= allRuns[runIdx].range.upperBound
                        { runIdx += 1 }
                        let table = fonts.tables[runIdx - runSlice.lowerBound]
                        let (hasKern, runMetrics) = (table.hasASCIIKerning, table.baseMetrics)
                        let chunkEnd = min(n, max(i + 1, allRuns[runIdx].range.upperBound - origin))
                        segM.formMax(runMetrics)
                        table.asciiWidths.withUnsafeBufferPointer { wBuf in
                            table.asciiKern.withUnsafeBufferPointer { kBuf in
                                while i < chunkEnd {
                                    var u = Int(units[i])
                                    var c = cBuf[u]
                                    // Fast inner loop for contiguous AL (letter) runs: AL never breaks before any class.
                                    if c == 14 && i + 1 < chunkEnd {
                                        lb = ASCIILBState(nonSPBefore: 14)
                                        if hasKern {
                                            repeat {
                                                let next = Int(units[i + 1])
                                                tot +=
                                                    Double(wBuf[u])
                                                    + Double(kBuf[u &* 128 &+ next])
                                                i += 1
                                                u = next
                                                c = cBuf[u]
                                            } while c == 14 && i + 1 < chunkEnd
                                        } else {
                                            repeat {
                                                tot += Double(wBuf[u])
                                                i += 1
                                                u = Int(units[i])
                                                c = cBuf[u]
                                            } while c == 14 && i + 1 < chunkEnd
                                        }
                                        vis = tot
                                        visEnd = i
                                    }

                                    let nextIdx = i + 1
                                    if c == 0 {
                                        segs.append(
                                            PreparedSegment(
                                                end: nextIdx + bomShift, totalWidth: tot,
                                                visibleWidth: vis,
                                                metricsIndex: segmentMetrics.index(of: segM),
                                                isPrimaryOpp: true, isHardBreak: true))
                                        tot = 0
                                        vis = 0
                                        visEnd = nextIdx
                                        segM = nextIdx < chunkEnd ? runMetrics : .zero
                                        lb = ASCIILBState()
                                        i = nextIdx
                                        continue
                                    }
                                    var w = Double(wBuf[u])
                                    if hasKern, nextIdx < chunkEnd {
                                        w += Double(kBuf[u &* 128 &+ Int(units[nextIdx])])
                                    }
                                    tot += w
                                    if c != 1 {
                                        vis = tot
                                        visEnd = nextIdx
                                    }

                                    let (prevNonSP, prevInNum) = lb.advance(c)
                                    let nc = nextIdx < n ? cBuf[Int(units[nextIdx])] : 255
                                    if nc == 0 || nc == 1 {
                                        i = nextIdx
                                        continue
                                    }
                                    let action = nc == 255 ? 1 : pBuf[(Int(c) << 4) | Int(nc)]
                                    let allow =
                                        action == 1
                                        || (action > 1
                                            && Self.allowsBreak(
                                                action, units: units, cBuf: cBuf, i: i,
                                                nextIdx: nextIdx, n: n, prevNonSP: prevNonSP,
                                                prevInNum: prevInNum, numClosed: lb.numClosed))
                                    if allow || c == 1 {
                                        segs.append(
                                            PreparedSegment(
                                                end: nextIdx + bomShift, totalWidth: tot,
                                                visibleWidth: vis,
                                                metricsIndex: segmentMetrics.index(of: segM),
                                                isPrimaryOpp: allow,
                                                hasTrailingSpace: visEnd < nextIdx))
                                        tot = 0
                                        vis = 0
                                        visEnd = nextIdx
                                        segM = nextIdx < chunkEnd ? runMetrics : .zero
                                    }
                                    i = nextIdx
                                }
                            }
                        }
                    }
                }
            }
        }

        return Paragraph(
            styled: styled, range: range, runSlice: runSlice, isRTL: false,
            defaultMetrics: segmentMetrics.defaultMetrics, extraMetrics: segmentMetrics.extras,
            content: .segments(segs), isPureASCII: !leadingBOM,
            hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: false)
    }

    private static func prepareParagraph(
        styled: StyledParagraph, range: Range<Int>, runSlice: Range<Int>, allRuns: [StyledRun],
        nsString: NSString, options: TextLayoutEngine.Options,
        reusableTokenizer: inout CFStringTokenizer?,
        fontTableCache: inout [(font: CTFont, table: FontWidthTable)],
        sparseCache: inout ParagraphMeasurer.SparseWordCache
    ) -> Paragraph {
        let (pStart, pLen) = (range.lowerBound, range.count)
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

        if hasControlOrTab {
            return Paragraph(
                styled: styled, range: range, runSlice: runSlice, isRTL: isRTL,
                defaultMetrics: fonts.defaultMetrics, extraMetrics: [],
                content: .coreTextHardLines(
                    measureCoreTextHardLines(
                        units: units, pStart: pStart, nsString: nsString, runs: allRuns,
                        runSlice: runSlice, tables: fonts.tables, hasBiDi: hasBiDiUnits,
                        wraps: options.wraps)),
                isPureASCII: false,
                hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: hasBiDiUnits)
        }
        let leadingBOM =
            nonASCIICount == 1 && pLen > 1 && units[0] == 0xFEFF && units[1] != 0x2D
        if nonASCIICount == 0 || leadingBOM {
            return units.withUnsafeBufferPointer {
                preparePureASCIIParagraph(
                    styled: styled, range: range, runSlice: runSlice, allRuns: allRuns,
                    units: .init(rebasing: $0[(leadingBOM ? 1 : 0)...]), fonts: fonts,
                    leadingBOM: leadingBOM)
            }
        }

        let primaryOpps = tokenizeRange(
            nsString, range: CFRange(location: pStart, length: pLen), reusable: &reusableTokenizer)
        var measurer = ParagraphMeasurer(
            units: units, text: nsString, start: pStart, runs: allRuns, runSlice: runSlice,
            tables: fonts.tables)
        measurer.measure(hasBiDi: hasBiDiUnits, nonASCIICount: nonASCIICount, cache: &sparseCache)
        let (unitW, unitMetrics) = (measurer.widths, measurer.metrics)

        var segmentMetrics = SegmentMetrics(defaultMetrics: fonts.defaultMetrics)
        var segs: [PreparedSegment] = []
        segs.reserveCapacity(primaryOpps.count + 4)
        func emit(_ segStart: Int, _ segEnd: Int, isPrimary: Bool, isHard: Bool) {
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
            segs.append(
                PreparedSegment(
                    end: segEnd, totalWidth: tot, visibleWidth: vis,
                    metricsIndex: segmentMetrics.index(of: m), isPrimaryOpp: isPrimary,
                    isHardBreak: isHard,
                    hasTrailingSpace: visEnd < segEnd && !isHard
                        && FontWidthTable.isBreakableWhitespace(units[visEnd])))
        }
        var prev = 0
        for opp in primaryOpps where opp > prev {
            var segStart = prev
            var i = prev
            while i < opp {
                let u16 = units[i]
                if TextLayoutEngine.endsLine(u16) {
                    let breakEnd =
                        (u16 == 0x0D && i + 1 < opp && units[i + 1] == 0x0A) ? i + 2 : i + 1
                    emit(segStart, breakEnd, isPrimary: true, isHard: true)
                    segStart = breakEnd
                    i = breakEnd
                } else if FontWidthTable.isBreakableWhitespace(u16) {
                    while i < opp && FontWidthTable.isBreakableWhitespace(units[i]) { i += 1 }
                    if i < opp && !TextLayoutEngine.endsLine(units[i]) {
                        emit(segStart, i, isPrimary: false, isHard: false)
                        segStart = i
                    }
                } else {
                    i += 1
                }
            }
            if segStart < opp { emit(segStart, opp, isPrimary: true, isHard: false) }
            prev = opp
        }

        return Paragraph(
            styled: styled, range: range, runSlice: runSlice, isRTL: isRTL,
            defaultMetrics: segmentMetrics.defaultMetrics, extraMetrics: segmentMetrics.extras,
            content: .segments(segs), isPureASCII: false,
            hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: hasBiDiUnits)
    }

    // MARK: - UAX #14 ASCII Line-Break Tables

    private struct ASCIILBState {
        var nonSPBefore: UInt8 = 255
        var inNumeric = false
        var numClosed = false

        @inline(__always) mutating func advance(_ c: UInt8) -> (prevNonSP: UInt8, prevInNum: Bool) {
            let (prevNonSP, prevInNum) = (nonSPBefore, inNumeric)
            if c != 1 { nonSPBefore = c }
            inNumeric = c == 13 || ((c == 7 || c == 8) && prevInNum)
            numClosed = (c == 3 || c == 4) && prevInNum
            return (prevNonSP, prevInNum)
        }
    }

    private static let asciiLBClass: [UInt8] = {
        var t = [UInt8](repeating: 14, count: 128)  // 14 = AL
        t[0x0A] = 0
        t[0x20] = 1
        for c in "([{".utf8 { t[Int(c)] = 2 }
        for c in ")]".utf8 { t[Int(c)] = 3 }
        t[Int(UInt8(ascii: "}"))] = 4
        for c in "\"'".utf8 { t[Int(c)] = 5 }
        for c in "!?".utf8 { t[Int(c)] = 6 }
        t[Int(UInt8(ascii: "/"))] = 7
        for c in ",.:;".utf8 { t[Int(c)] = 8 }
        t[Int(UInt8(ascii: "-"))] = 9
        t[Int(UInt8(ascii: "|"))] = 10
        for c in "$+\\".utf8 { t[Int(c)] = 11 }
        t[Int(UInt8(ascii: "%"))] = 12
        for c in UInt8(ascii: "0")...UInt8(ascii: "9") { t[Int(c)] = 13 }
        return t
    }()

    // 16x16 UAX #14 ASCII pair action table: 0=never, 1=always, 2=SP(!OP), 3=SP+IS(next NU),
    // 4=SY(!prevInNum), 5=CL/CP(!numClosed), 6=IS(!prevInNum), 7=HY+AL(prev not SP/LF), 8=PR/PO+OP(not numeric after OP).
    private static let asciiPairAction: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 256)
        for nc in 2...14 where ![3, 4, 6, 7].contains(nc) { t[(1 << 4) | nc] = nc == 8 ? 3 : 2 }
        for c in [6, 10] { for nc in [2, 11, 12, 13, 14] { t[(c << 4) | nc] = 1 } }
        for nc in [2, 14] { t[(7 << 4) | nc] = 1 }
        for nc in [11, 12, 13] { t[(7 << 4) | nc] = 4 }
        for nc in [2, 13, 14] { t[(4 << 4) | nc] = 1 }
        for nc in [11, 12] {
            t[(4 << 4) | nc] = 5
            t[(3 << 4) | nc] = 5
            t[(8 << 4) | nc] = 6
        }
        t[(3 << 4) | 2] = 1
        t[(8 << 4) | 2] = 1
        for nc in [2, 11, 12] { t[(9 << 4) | nc] = 1 }
        t[(9 << 4) | 14] = 7
        for c in [11, 12] {
            t[(c << 4) | 11] = 1
            t[(c << 4) | 12] = 1
            t[(c << 4) | 2] = 8
        }
        return t
    }()

    @inline(__always)
    private static func allowsBreak<Unit: UnsignedInteger>(
        _ action: UInt8, units: UnsafeBufferPointer<Unit>, cBuf: UnsafeBufferPointer<UInt8>,
        i: Int, nextIdx: Int, n: Int, prevNonSP: UInt8, prevInNum: Bool, numClosed: Bool
    ) -> Bool {
        func lbClass(_ k: Int) -> UInt8 { k < n ? cBuf[Int(units[k])] : 255 }
        return switch action {
        case 2: prevNonSP != 2
        case 3: prevNonSP != 2 && lbClass(nextIdx + 1) == 13
        case 4, 6: !prevInNum
        case 5: !numClosed
        case 7: i > 0 && lbClass(i - 1) > 1
        case 8:
            lbClass(nextIdx + 1) != 13
                && !(lbClass(nextIdx + 1) == 8 && lbClass(nextIdx + 2) == 13)
        default: false
        }
    }

    static func tokenizeRange(
        _ text: NSString, range: CFRange, reusable: inout CFStringTokenizer?
    ) -> [Int] {
        let tok: CFStringTokenizer =
            reusable ?? tokenizers.checkOut()
            ?? CFStringTokenizerCreate(nil, text, range, kCFStringTokenizerUnitLineBreak, nil)
        CFStringTokenizerSetString(tok, text, range)
        reusable = tok
        var out: [Int] = []
        out.reserveCapacity(max(8, range.length / 5))
        while !CFStringTokenizerAdvanceToNextToken(tok).isEmpty {
            let r = CFStringTokenizerGetCurrentTokenRange(tok)
            out.append(r.location + r.length - range.location)
        }
        if out.last != range.length { out.append(range.length) }
        return out
    }

    // Reusing tokenizers avoids ~0.5 ms of NL/ICU setup per prepared text on iOS.
    private final class TokenizerPool: Sendable {
        private struct Idle: @unchecked Sendable { let tokenizer: CFStringTokenizer }
        private let idle = Mutex<[Idle]>([])
        func checkOut() -> CFStringTokenizer? { idle.withLock { $0.popLast() }?.tokenizer }
        func checkIn(_ tokenizer: CFStringTokenizer) {
            CFStringTokenizerSetString(tokenizer, "" as CFString, CFRange(location: 0, length: 0))
            let entry = Idle(tokenizer: tokenizer)
            idle.withLock { if $0.count < 8 { $0.append(entry) } }
        }
    }
    private static let tokenizers = TokenizerPool()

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
            let idx = UInt16(extras.count + 1)
            indices[metrics] = idx
            return idx
        }
    }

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

    private static func measureNonASCIICodeLine(
        code: String, byteRange: Range<Int>, table: FontWidthTable, tabInterval: CGFloat
    ) -> (width: Double, hasBiDi: Bool) {
        let utf8 = code.utf8
        let start = utf8.index(utf8.startIndex, offsetBy: byteRange.lowerBound)
        let text = code[start..<utf8.index(start, offsetBy: byteRange.count)]
        let run = StyledRun(
            range: 0..<text.utf16.count, font: CanvasFont(font: table.font), style: TextRunStyle(),
            tabInterval: tabInterval)
        let line = CTLineCreateWithAttributedString(
            StyledText.attributedSlice(of: String(text) as NSString, range: run.range, runs: [run]))
        let hasBiDi = (CTLineGetGlyphRuns(line) as? [CTRun] ?? []).contains(
            where: TextLayoutEngine.needsCoreTextCarets)
        return (LineFitter.visibleWidth(of: line), hasBiDi)
    }

    private static func sameRuns(
        _ a: [StyledRun], _ aRange: Range<Int>, _ b: [StyledRun], _ bRange: Range<Int>,
        clippedTo pRange: Range<Int>
    ) -> Bool {
        guard aRange.count == bRange.count else { return false }
        for k in 0..<aRange.count {
            let (x, y) = (a[aRange.lowerBound + k], b[bRange.lowerBound + k])
            guard
                max(x.range.lowerBound, pRange.lowerBound)
                    == max(y.range.lowerBound, pRange.lowerBound),
                min(x.range.upperBound, pRange.upperBound)
                    == min(y.range.upperBound, pRange.upperBound),
                x.style == y.style, x.tabInterval == y.tabInterval,
                x.font.font === y.font.font || CFEqual(x.font.font, y.font.font)
            else { return false }
        }
        return true
    }

    // Inlined, this cold path slows the non-ASCII one by 2%.
    @inline(never)
    private static func measureCoreTextHardLines(
        units: [UInt16], pStart: Int, nsString: NSString, runs: [StyledRun],
        runSlice: Range<Int>, tables: [FontWidthTable], hasBiDi: Bool, wraps: Bool
    ) -> [CoreTextHardLine] {
        let length = units.count
        var out: [CoreTextHardLine] = []
        var pos = 0
        var bidiIsRTL =
            hasBiDi && TextLayoutEngine.bidiParagraphIsRTL(nsString, startingAt: pStart)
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
            // Longer lines almost always wrap, and fitting reshapes those, so shaping them here is wasted.
            // A line that never wraps needs its full width.
            if !hasBiDi,
                let ascii = tabbedASCIIWidth(
                    units: units, range: pos..<hardEnd, pStart: pStart, runs: runs,
                    runSlice: runSlice, tables: tables)
            {
                (width, metrics) = ascii
            } else if !wraps || hardEnd - pos <= 256 {
                let dir: CTWritingDirection? =
                    hasBiDi ? (bidiIsRTL ? .rightToLeft : .leftToRight) : nil
                let slice = StyledText.attributedSlice(
                    of: nsString, range: (pStart + pos)..<(pStart + hardEnd), runs: runs,
                    baseWritingDirection: dir)
                let line = CTLineCreateWithAttributedString(slice)
                width = Float(LineFitter.visibleWidth(of: line))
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
                bidiIsRTL = TextLayoutEngine.bidiParagraphIsRTL(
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
        tables: [FontWidthTable]
    ) -> (Float, LineFontMetrics)? {
        var end = range.upperBound
        while end > range.lowerBound, TextLayoutEngine.endsLine(units[end - 1]) { end -= 1 }
        while end > range.lowerBound, units[end - 1] == 0x20 || units[end - 1] == 0x09 { end -= 1 }
        var interval: CGFloat?
        var metrics = LineFontMetrics.zero
        var x = 0.0
        for (run, table) in zip(runs[runSlice], tables) {
            let piece = range.clamped(
                to: max(0, run.range.lowerBound - pStart)..<(run.range.upperBound - pStart))
            if piece.isEmpty { continue }
            if table.hasASCIILigatures || (interval ?? run.tabInterval) != run.tabInterval {
                return nil
            }
            interval = run.tabInterval
            metrics.formMax(table.baseMetrics)
            for i in piece.clamped(to: range.lowerBound..<end) {
                let c = Int(units[i])
                if c == 0x09 {
                    let stop = run.tabInterval > 0 ? run.tabInterval : 28
                    x = (floor((x + 0.001) / stop) + 1) * stop
                    if run.tabInterval <= 0, x > 336 { return nil }
                } else if c >= 0x20 && c < 0x7F {
                    x += Double(table.asciiWidths[c])
                    if table.hasASCIIKerning, i + 1 < piece.upperBound,
                        (0x20..<0x7F).contains(units[i + 1])
                    {
                        x += Double(table.asciiKern[c * 128 + Int(units[i + 1])])
                    }
                } else {
                    return nil
                }
            }
        }
        return (Float(x), metrics)
    }

    private static func paragraphBytes(_ p: Paragraph) -> Int {
        switch p.content {
        case .segments(let segments): segments.count * MemoryLayout<PreparedSegment>.stride + 96
        case .coreTextHardLines(let lines): lines.count * MemoryLayout<CoreTextHardLine>.stride + 96
        }
    }
}
