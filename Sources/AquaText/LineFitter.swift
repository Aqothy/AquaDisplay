import CoreGraphics
import CoreText
import Foundation

// Greedy line breaking over a paragraph's prepared segments. Mutating methods avoid Swift's dynamic exclusivity
// checks (`swift_beginAccess`) that nested closures over mutable locals otherwise pay inside the hot loop.
struct LineFitter {
    private static let minTruncationSlice = 128
    private static let unboundedTruncationSlice = 4_096
    // Segment widths are measured independently and can differ slightly from the shaped truncated line.
    private static let truncationWidthSlack = 32.0
    private static let breakContextLength = 64
    private static let breakWindowLength = 2_048

    let prepared: PreparedText
    let width: CGFloat
    private let ns: NSString
    private let wraps: Bool
    private let lineSpacing: CGFloat
    private let fixedLineHeight: CGFloat?
    private let alignsRTLToWidth: Bool
    private let finiteWidth: Bool
    private let maxLines: Int
    private(set) var lines: [TextLine] = []
    private(set) var y: CGFloat = 0
    private(set) var maxWidth: CGFloat = 0
    private(set) var isTruncated = false
    private(set) var reachedLineLimit = false

    private var paragraphIndex = 0
    private var base = 0
    private var paragraphLength = 0
    private var firstLineIndent: CGFloat = 0
    private var headIndent: CGFloat = 0
    private var spacingBefore: CGFloat = 0
    private var alignment: TextAlignment = .natural
    private var hasSpecialEmit = false
    private var justifiesWrapped = false
    private var defaultMetrics = LineFontMetrics.zero
    private var alignsRight = false
    private var hasInlineDecorations = false
    private var hasBiDiUnits = false
    private var isFirstLine = true
    private var bidiIsRTL = false

    init(prepared: PreparedText, width: CGFloat, expectedLineCount: Int) {
        self.prepared = prepared
        self.width = width
        ns = prepared.text as NSString
        let options = prepared.options
        wraps = options.wraps
        lineSpacing = options.fixedLineHeight != nil ? 0 : options.lineSpacing
        fixedLineHeight = options.fixedLineHeight
        alignsRTLToWidth = options.alignsRTLToWidth
        finiteWidth = TextLayoutEngine.hasFiniteWidth(width)
        maxLines = options.maximumNumberOfLines
        lines.reserveCapacity(max(8, prepared.paragraphs.count * 2, expectedLineCount))
    }

    mutating func fit(paragraphAt index: Int) {
        let para = prepared.paragraphs[index]
        paragraphIndex = index
        base = para.range.lowerBound
        paragraphLength = para.range.count
        firstLineIndent = para.styled.firstLineIndent
        headIndent = para.styled.headIndent
        spacingBefore = para.styled.spacingBefore
        alignment = para.styled.alignment
        defaultMetrics = para.defaultMetrics
        alignsRight = wraps && alignsRTLToWidth && width.isFinite && para.isRTL
        let simpleIndentOnly = alignment == .leading || (alignment == .natural && !alignsRight)
        hasSpecialEmit = maxLines > 0 || !simpleIndentOnly
        justifiesWrapped = alignment == .justified && finiteWidth
        hasInlineDecorations = para.hasInlineDecorations
        hasBiDiUnits = para.hasBiDiUnits
        isFirstLine = true
        bidiIsRTL = para.isRTL
        switch para.content {
        case .segments(let segments): fitSegments(segments, of: para)
        case .coreTextHardLines(let hardLines): fit(hardLines)
        }
    }

    private var availableWidth: Double {
        wraps
            ? Double(max(1, width - (isFirstLine ? firstLineIndent : headIndent)))
            : .greatestFiniteMagnitude
    }

    private var baseDirection: CTWritingDirection? {
        hasBiDiUnits ? (bidiIsRTL ? .rightToLeft : .leftToRight) : nil
    }

    private mutating func emit(
        _ start: Int, _ end: Int, visibleWidth: Double, metrics: LineFontMetrics, isHardBreak: Bool
    ) {
        if hasSpecialEmit {
            emitSpecial(
                start, end, visibleWidth: visibleWidth, metrics: metrics, isHardBreak: isHardBreak)
            return
        }
        let indent = isFirstLine ? firstLineIndent : headIndent
        let gapAbove: CGFloat =
            lines.isEmpty ? 0 : lineSpacing + (isFirstLine ? spacingBefore : 0)
        y += gapAbove
        let m = metrics.isZero ? defaultMetrics : metrics
        let lineHeight = fixedLineHeight ?? m.lineHeight
        let ascent = CGFloat(m.ascent)
        let baseline =
            y + (fixedLineHeight.map { ($0 - ascent - CGFloat(m.descent)) / 2 } ?? 0) + ascent
        let lineWidth = max(0, CGFloat(visibleWidth))
        lines.append(
            TextLine(
                top: y, baseline: baseline, height: lineHeight, x: indent, width: lineWidth,
                range: (base + start)..<(base + end), paragraphIndex: paragraphIndex,
                gapAbove: gapAbove,
                isParagraphStart: isFirstLine, endsWithNewline: isHardBreak,
                hasInlineDecorations: hasInlineDecorations, bidiIsRTL: bidiIsRTL))
        maxWidth = max(maxWidth, indent + lineWidth)
        y += lineHeight
        isFirstLine = false
        if isHardBreak, hasBiDiUnits, end < paragraphLength,
            TextLayoutEngine.isBiDiParagraphSeparator(ns.character(at: base + end - 1))
        {
            bidiIsRTL = TextLayoutEngine.paragraphIsRTL(ns, startingAt: base + end)
        }
    }

    // Cold path for alignment/truncation kept out-of-line so the common LTR emit path stays tight.
    @inline(never)
    private mutating func emitSpecial(
        _ start: Int, _ end: Int, visibleWidth: Double, metrics: LineFontMetrics, isHardBreak: Bool
    ) {
        let indent = isFirstLine ? firstLineIndent : headIndent
        let lineAvailW: CGFloat = finiteWidth ? max(1, width - indent) : width
        var range = (base + start)..<(base + end)
        var rawWidth = max(0, CGFloat(visibleWidth))
        var resolvedMetrics = metrics
        var lineEndsWithNewline = isHardBreak
        var lineTruncated = false

        if maxLines > 0, lines.count + 1 == maxLines {
            let hasOverflow = !wraps && finiteWidth && visibleWidth > Double(lineAvailW)
            if base + end < prepared.length || hasOverflow {
                let trunc = truncatedLineGeometry(from: start, availableWidth: lineAvailW)
                range = trunc.range
                rawWidth = trunc.width
                resolvedMetrics = trunc.metrics
                lineEndsWithNewline = false
                lineTruncated = true
                isTruncated = true
            }
            reachedLineLimit = true
        }

        let gapAbove: CGFloat =
            lines.isEmpty ? 0 : lineSpacing + (isFirstLine ? spacingBefore : 0)
        y += gapAbove
        let m = resolvedMetrics.isZero ? defaultMetrics : resolvedMetrics
        let lineHeight = fixedLineHeight ?? m.lineHeight
        let ascent = CGFloat(m.ascent)
        let baseline =
            y + (fixedLineHeight.map { ($0 - ascent - CGFloat(m.descent)) / 2 } ?? 0) + ascent
        let isJustified =
            justifiesWrapped && !lineTruncated && !lineEndsWithNewline
            && end < paragraphLength && rawWidth > 0 && rawWidth < lineAvailW
        let lineWidth = isJustified ? lineAvailW : rawWidth
        let x =
            isJustified
            ? indent
            : TextLayoutEngine.lineOriginX(
                indent: indent, lineWidth: lineWidth, availableWidth: width, isRTL: alignsRight,
                alignment: alignment)
        lines.append(
            TextLine(
                top: y, baseline: baseline, height: lineHeight, x: x, width: lineWidth,
                range: range, paragraphIndex: paragraphIndex, gapAbove: gapAbove,
                isParagraphStart: isFirstLine, endsWithNewline: lineEndsWithNewline,
                hasInlineDecorations: hasInlineDecorations, bidiIsRTL: bidiIsRTL,
                isTruncated: lineTruncated, isJustified: isJustified))
        maxWidth = max(maxWidth, x + lineWidth)
        y += lineHeight
        isFirstLine = false
        if lineEndsWithNewline, hasBiDiUnits, end < paragraphLength,
            TextLayoutEngine.isBiDiParagraphSeparator(ns.character(at: base + end - 1))
        {
            bidiIsRTL = TextLayoutEngine.paragraphIsRTL(ns, startingAt: base + end)
        }
    }

    @inline(never)
    private func truncatedLineGeometry(from start: Int, availableWidth: CGFloat) -> (
        range: Range<Int>, width: CGFloat, metrics: LineFontMetrics
    ) {
        let isFiniteLimit = TextLayoutEngine.hasFiniteWidth(availableWidth)
        var maxChars =
            isFiniteLimit ? max(Self.minTruncationSlice, Int(ceil(availableWidth))) : Self.unboundedTruncationSlice
        var trimmedBySegments = false
        // Bound the Core Text input slice using pre-measured segment widths so long lines do not
        // shape hundreds of hidden tail characters only to truncate them away.
        if isFiniteLimit, !hasBiDiUnits,
            case .segments(let segments) = prepared.paragraphs[paragraphIndex].content,
            !segments.isEmpty
        {
            var lo = 0
            var hi = segments.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if Int(segments[mid].end) <= start { lo = mid + 1 } else { hi = mid }
            }
            var cumW = 0.0
            let limitW = Double(availableWidth) + Self.truncationWidthSlack
            var idx = lo
            if idx < segments.count {
                let firstStart = idx == 0 ? 0 : Int(segments[idx - 1].end)
                if firstStart < start { idx += 1 }
            }
            while idx < segments.count {
                let seg = segments[idx]
                if seg.isHardBreak {
                    maxChars = min(maxChars, max(1, Int(seg.end) - start))
                    break
                }
                let visW = seg.visibleWidth > 0 ? cumW + Double(seg.visibleWidth) : cumW
                if visW > limitW {
                    let bound = max(1, Int(seg.end) - start)
                    if bound < maxChars {
                        maxChars = bound
                        trimmedBySegments = true
                    }
                    break
                }
                cumW += Double(seg.totalWidth)
                idx += 1
            }
        }
        let remaining = max(0, paragraphLength - start)
        let scanLen = min(remaining, maxChars)
        var scanEnd = start
        if scanLen > 0 {
            withUnsafeTemporaryAllocation(of: UInt16.self, capacity: scanLen) { buf in
                guard let basePtr = buf.baseAddress else { return }
                ns.getCharacters(basePtr, range: NSRange(location: base + start, length: scanLen))
                var offset = 0
                while offset < scanLen && !TextLayoutEngine.endsLine(basePtr[offset]) { offset += 1 }
                // CTLineCreateTruncatedLine adds baseLine's trailing whitespace to its width budget,
                // so strip trailing spaces when we artificially capped the slice mid-line.
                if trimmedBySegments, offset == scanLen, start + offset < paragraphLength {
                    while offset > 0, FontWidthTable.isTrailingWhitespace(basePtr[offset - 1]) {
                        offset -= 1
                    }
                }
                scanEnd = start + offset
                if scanEnd < paragraphLength, offset > 0,
                    UTF16.isLeadSurrogate(basePtr[offset - 1])
                {
                    scanEnd += 1
                }
            }
        }
        let sourceRange = (base + start)..<(base + scanEnd)
        let ctLine = TextLayoutEngine.truncatedCTLine(
            for: prepared, range: sourceRange, availableWidth: availableWidth,
            baseWritingDirection: baseDirection, colors: nil, includeStyleIndex: false)
        return (sourceRange, max(0, CGFloat(Self.visibleWidth(of: ctLine))), Self.metrics(of: ctLine))
    }

    // Pre-measured short hard lines emit in O(1) during resize; only wrapping lines fall back to chunked CTTypesetter.
    private mutating func fit(_ hardLines: [PreparedText.CoreTextHardLine]) {
        for hard in hardLines {
            let (start, hardEnd) = (Int(hard.start), Int(hard.end))
            bidiIsRTL = hard.bidiIsRTL
            if !wraps || (hard.visibleWidth.isFinite && Double(hard.visibleWidth) <= availableWidth) {
                emit(
                    start, hardEnd, visibleWidth: Double(hard.visibleWidth), metrics: hard.metrics,
                    isHardBreak: hard.isHardBreak)
                if reachedLineLimit { return }
                continue
            }
            let direction = baseDirection
            var chunkStart = start
            while chunkStart < hardEnd {
                var chunkEnd = min(hardEnd, chunkStart + 4_096)
                if chunkEnd < hardEnd {
                    var cut = chunkEnd
                    while cut > chunkStart + 2_048, ns.character(at: base + cut - 1) != 0x20 { cut -= 1 }
                    if cut > chunkStart + 2_048 { chunkEnd = cut }
                    if UTF16.isLeadSurrogate(ns.character(at: base + chunkEnd - 1)) {
                        chunkEnd += 1
                    }
                }
                let typesetter = CTTypesetterCreateWithAttributedString(
                    StyledText.attributedSlice(
                        of: ns, range: (base + chunkStart)..<(base + chunkEnd),
                        runs: prepared.runs, baseWritingDirection: direction))
                let chunkLength = chunkEnd - chunkStart
                var local = 0
                while local < chunkLength {
                    let count = max(
                        1,
                        min(
                            CTTypesetterSuggestLineBreak(typesetter, local, availableWidth),
                            chunkLength - local))
                    let line = CTTypesetterCreateLine(
                        typesetter, CFRange(location: local, length: count))
                    let segStart = chunkStart + local
                    let segEnd = segStart + count
                    emit(
                        segStart, segEnd, visibleWidth: Self.visibleWidth(of: line),
                        metrics: Self.metrics(of: line),
                        isHardBreak: TextLayoutEngine.endsLine(ns.character(at: base + segEnd - 1)))
                    if reachedLineLimit { return }
                    local += count
                }
                chunkStart = chunkEnd
            }
        }
    }

    private mutating func fitSegments(
        _ segments: [PreparedSegment], of para: PreparedText.Paragraph
    ) {
        let count = segments.count
        let length = para.range.count
        var segIdx = 0
        var lineStart = 0
        var breaksInside = false

        while segIdx < count && !reachedLineLimit {
            let availW = availableWidth
            var k = segIdx
            var lineW: Double = 0
            var lineVisW: Double = 0
            var lastPrimary = -1
            var lastPrimaryVisW: Double = 0
            var lastPrimaryMetrics = LineFontMetrics.zero
            var lineMetrics = LineFontMetrics.zero

            if breaksInside {
                let s0 = segments[segIdx]
                let segEnd = Int(s0.end)
                if para.isPureASCII {
                    let res = breakOverwideASCII(
                        para, from: lineStart, to: segEnd, maxWidth: availW)
                    if !res.fitsWhole {
                        emit(
                            lineStart, res.end, visibleWidth: res.visW, metrics: res.metrics,
                            isHardBreak: s0.isHardBreak && res.end >= segEnd)
                        lineStart = res.end
                        if res.end >= segEnd {
                            segIdx += 1
                            breaksInside = false
                        }
                        continue
                    }
                    breaksInside = false
                    if s0.isHardBreak {
                        emit(
                            lineStart, segEnd, visibleWidth: res.visW, metrics: res.metrics,
                            isHardBreak: true)
                        lineStart = segEnd
                        segIdx += 1
                        continue
                    }
                    lineMetrics = res.metrics
                    lineVisW = res.visW
                    if s0.isPrimaryOpp {
                        lastPrimary = segIdx
                        lastPrimaryVisW = lineVisW
                        lastPrimaryMetrics = lineMetrics
                    }
                    lineW = res.totW
                    k = segIdx + 1
                } else {
                    breakOverwideCoreText(
                        para, segments: segments, lineStart: &lineStart, segIdx: &segIdx)
                    breaksInside = false
                    continue
                }
            }

            var broke = false
            while k < count {
                let seg = segments[k]
                let segMetrics = para.metrics(of: seg)
                let candidateVisW =
                    seg.visibleWidth > 0 ? lineW + Double(seg.visibleWidth) : lineVisW

                if seg.isHardBreak, candidateVisW <= availW || seg.visibleWidth == 0 {
                    lineMetrics.formMax(segMetrics)
                    emit(
                        lineStart, Int(seg.end), visibleWidth: candidateVisW, metrics: lineMetrics,
                        isHardBreak: true)
                    lineStart = Int(seg.end)
                    segIdx = k + 1
                    broke = true
                    break
                }
                let nextW = lineW + Double(seg.totalWidth)
                if nextW <= availW {
                    lineMetrics.formMax(segMetrics)
                    lineVisW = candidateVisW
                    if seg.isPrimaryOpp {
                        lastPrimary = k
                        lastPrimaryVisW = lineVisW
                        lastPrimaryMetrics = lineMetrics
                    }
                    lineW = nextW
                    k += 1
                    continue
                }
                // Core Text's space rule: an overflow inside trailing whitespace still ends the line here.
                if seg.hasTrailingSpace, candidateVisW <= availW {
                    lineMetrics.formMax(segMetrics)
                    var last = k
                    while last + 1 < count, !segments[last + 1].isHardBreak,
                        segments[last + 1].hasTrailingSpace,
                        segments[last + 1].visibleWidth == 0
                    {
                        last += 1
                        lineMetrics.formMax(para.metrics(of: segments[last]))
                    }
                    let end = Int(segments[last].end)
                    emit(
                        lineStart, end, visibleWidth: candidateVisW, metrics: lineMetrics,
                        isHardBreak: false)
                    lineStart = end
                    segIdx = last + 1
                    broke = true
                    break
                }
                if lastPrimary >= segIdx {
                    let end = Int(segments[lastPrimary].end)
                    emit(
                        lineStart, end, visibleWidth: lastPrimaryVisW, metrics: lastPrimaryMetrics,
                        isHardBreak: false)
                    lineStart = end
                    segIdx = lastPrimary + 1
                } else {
                    segIdx = k
                    breaksInside = true
                }
                broke = true
                break
            }
            if !broke {
                emit(
                    lineStart, length, visibleWidth: lineVisW, metrics: lineMetrics,
                    isHardBreak: false)
                segIdx = count
            }
        }
    }

    private func breakOverwideASCII(
        _ para: PreparedText.Paragraph, from start: Int, to end: Int, maxWidth: Double
    ) -> (end: Int, totW: Double, visW: Double, metrics: LineFontMetrics, fitsWhole: Bool) {
        let runs = prepared.runs
        let pStart = para.range.lowerBound
        let pLen = para.range.count
        let target = pStart + start
        var lo = para.runSlice.lowerBound
        var hi = para.runSlice.upperBound - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if runs[mid].range.upperBound <= target { lo = mid + 1 } else { hi = mid }
        }
        func scan(_ unitAt: (Int) -> Int) -> (
            end: Int, totW: Double, visW: Double, metrics: LineFontMetrics, fitsWhole: Bool
        ) {
            var visEnd = end
            while visEnd > start {
                let u = unitAt(pStart + visEnd - 1)
                if u == 0x20 || u == 0x0A { visEnd -= 1 } else { break }
            }
            var rIdx = lo
            var table = FontWidthTable.table(for: runs[rIdx].font)
            var tot: Double = 0
            var vis: Double = 0
            var m = LineFontMetrics.zero
            var i = start
            while i < end {
                let globalI = pStart + i
                if globalI >= runs[rIdx].range.upperBound, rIdx + 1 < para.runSlice.upperBound {
                    while rIdx + 1 < para.runSlice.upperBound,
                        globalI >= runs[rIdx].range.upperBound
                    {
                        rIdx += 1
                    }
                    table = FontWidthTable.table(for: runs[rIdx].font)
                }
                let u = unitAt(globalI)
                m.formMax(table.baseMetrics)
                var w = Double(table.asciiWidths[u])
                if table.hasASCIIKerning, globalI + 1 < runs[rIdx].range.upperBound, i + 1 < pLen {
                    w += Double(table.asciiKern[FontWidthTable.kernIndex(u, unitAt(globalI + 1))])
                }
                if tot + w > maxWidth {
                    // Spaces only trail a segment, and Core Text lets them overhang the line.
                    if i >= visEnd { return (end, tot, vis, m, false) }
                    return i > start ? (i, tot, vis, m, false) : (i + 1, w, w, m, false)
                }
                tot += w
                if i < visEnd { vis = tot }
                i += 1
            }
            return (end, tot, vis, m, true)
        }
        if prepared.text.utf8.count == prepared.length,
            let result = prepared.text.utf8.withContiguousStorageIfAvailable({ bytes in
                scan { Int(bytes[$0]) }
            })
        {
            return result
        }
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 256) { buf in
            guard let base = buf.baseAddress else { return scan { Int(ns.character(at: $0)) } }
            var chunkStart = Int.max
            var chunkEnd = Int.min
            return scan { idx in
                if idx < chunkStart || idx >= chunkEnd {
                    let len = min(buf.count, pStart + pLen - idx)
                    ns.getCharacters(base, range: NSRange(location: idx, length: len))
                    chunkStart = idx
                    chunkEnd = idx + len
                }
                return Int(buf[idx - chunkStart])
            }
        }
    }

    // Reuses one 2,048-unit CTTypesetter across all wrapped lines of an over-wide non-ASCII segment
    // so long unbroken tokens stay O(N) instead of O(N * lines).
    private mutating func breakOverwideCoreText(
        _ para: PreparedText.Paragraph, segments: [PreparedSegment],
        lineStart: inout Int, segIdx: inout Int
    ) {
        let pLen = para.range.count
        let segCount = segments.count

        while segIdx < segCount && !reachedLineLimit {
            let start = lineStart
            var contextStart = max(0, start - Self.breakContextLength)
            for k in stride(from: start - 1, through: contextStart, by: -1)
            where TextLayoutEngine.endsLine(ns.character(at: base + k)) {
                contextStart = k + 1
                break
            }
            while contextStart < start && UTF16.isTrailSurrogate(ns.character(at: base + contextStart)) {
                contextStart += 1
            }
            var windowEnd = min(pLen, start + Self.breakWindowLength)
            var hitWindowHardBreak = false
            for k in start..<windowEnd {
                let u = ns.character(at: base + k)
                if TextLayoutEngine.endsLine(u) {
                    windowEnd = u == 0x0D && k + 1 < pLen && ns.character(at: base + k + 1) == 0x0A ? k + 2 : k + 1
                    hitWindowHardBreak = true
                    break
                }
            }
            if windowEnd < pLen && UTF16.isLeadSurrogate(ns.character(at: base + windowEnd - 1)) { windowEnd += 1 }
            let direction = baseDirection
            let typesetter = CTTypesetterCreateWithAttributedString(
                StyledText.attributedSlice(
                    of: ns, range: (base + contextStart)..<(base + windowEnd),
                    runs: prepared.runs, baseWritingDirection: direction))
            let reuseLimit =
                (windowEnd < pLen && !hitWindowHardBreak)
                ? windowEnd - Self.breakContextLength : windowEnd
            var emittedInWindow = 0

            while lineStart < windowEnd && !reachedLineLimit {
                let localStart = lineStart - contextStart
                let count = max(
                    1,
                    min(
                        CTTypesetterSuggestLineBreak(typesetter, localStart, availableWidth),
                        windowEnd - lineStart))
                if emittedInWindow > 0 && lineStart + count > reuseLimit { break }
                let line = CTTypesetterCreateLine(
                    typesetter, CFRange(location: localStart, length: count))
                let end = lineStart + count
                emit(
                    lineStart, end, visibleWidth: Self.visibleWidth(of: line),
                    metrics: Self.metrics(of: line),
                    isHardBreak: TextLayoutEngine.endsLine(ns.character(at: base + end - 1)))
                emittedInWindow += 1
                lineStart = end
                while segIdx < segCount && Int(segments[segIdx].end) <= end { segIdx += 1 }
                let stillInside =
                    segIdx < segCount
                    && (segIdx == 0 || lineStart > Int(segments[segIdx - 1].end))
                if !stillInside { return }
                if baseDirection != direction { break }
            }
        }
    }

    static func visibleWidth(of line: CTLine) -> Double {
        max(
            0,
            CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
        )
    }

    static func metrics(of line: CTLine) -> LineFontMetrics {
        var metrics = LineFontMetrics.zero
        for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
            var a: CGFloat = 0
            var d: CGFloat = 0
            var l: CGFloat = 0
            _ = CTRunGetTypographicBounds(run, CFRange(), &a, &d, &l)
            if CTRunGetGlyphCount(run) > 0 {
                var firstPos = CGPoint.zero
                CTRunGetPositions(run, CFRange(location: 0, length: 1), &firstPos)
                if firstPos.y != 0 {
                    a = max(0, a + firstPos.y)
                    d = max(0, d - firstPos.y)
                }
            }
            metrics.formMax(LineFontMetrics(ascent: Float(a), descent: Float(d), leading: Float(l)))
        }
        return metrics
    }
}
