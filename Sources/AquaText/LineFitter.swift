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
    private var alignsRTL = false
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
        alignsRTL = wraps && alignsRTLToWidth && width.isFinite
        let simpleIndentOnly =
            alignment == .leading || (alignment == .natural && !(alignsRTL && para.hasBiDiUnits))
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
        _ start: Int, _ end: Int, visibleWidth: Double, metrics: LineFontMetrics, isHardBreak: Bool,
        nextBiDiIsRTL: Bool? = nil
    ) {
        if hasSpecialEmit {
            emitSpecial(
                start, end, visibleWidth: visibleWidth, metrics: metrics, isHardBreak: isHardBreak,
                nextBiDiIsRTL: nextBiDiIsRTL)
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
        if isHardBreak, hasBiDiUnits {
            advanceBiDiDirection(after: end, nextBiDiIsRTL: nextBiDiIsRTL)
        }
    }

    @inline(__always)
    private mutating func advanceBiDiDirection(after end: Int, nextBiDiIsRTL: Bool?) {
        if let nextBiDiIsRTL {
            bidiIsRTL = nextBiDiIsRTL
        } else if end < paragraphLength,
            TextLayoutEngine.isBiDiParagraphSeparator(ns.character(at: base + end - 1))
        {
            bidiIsRTL = TextLayoutEngine.paragraphIsRTL(ns, startingAt: base + end)
        }
    }

    // Cold path for alignment/truncation kept out-of-line so the common LTR emit path stays tight.
    @inline(never)
    private mutating func emitSpecial(
        _ start: Int, _ end: Int, visibleWidth: Double, metrics: LineFontMetrics, isHardBreak: Bool,
        nextBiDiIsRTL: Bool? = nil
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
                indent: indent, lineWidth: lineWidth, availableWidth: width,
                isRTL: alignsRTL && bidiIsRTL, wraps: wraps, alignment: alignment)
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
        if lineEndsWithNewline, hasBiDiUnits {
            advanceBiDiDirection(after: end, nextBiDiIsRTL: nextBiDiIsRTL)
        }
    }

    @inline(never)
    private func truncatedLineGeometry(from start: Int, availableWidth: CGFloat) -> (
        range: Range<Int>, width: CGFloat, metrics: LineFontMetrics
    ) {
        let isFiniteLimit = TextLayoutEngine.hasFiniteWidth(availableWidth)
        var maxChars =
            isFiniteLimit ? max(Self.minTruncationSlice, Int(ceil(availableWidth))) : Self.unboundedTruncationSlice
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
            var segmentBound: Int?
            while idx < segments.count {
                let seg = segments[idx]
                if seg.isHardBreak {
                    segmentBound = max(1, Int(seg.end) - start)
                    break
                }
                let visW = seg.visibleWidth > 0 ? cumW + Double(seg.visibleWidth) : cumW
                if visW > limitW {
                    segmentBound = max(1, Int(seg.end) - start)
                    break
                }
                cumW += Double(seg.totalWidth)
                idx += 1
            }
            maxChars = min(
                Self.unboundedTruncationSlice,
                segmentBound ?? max(1, paragraphLength - start))
        }
        func scanSliceEnd(limit: Int) -> Int {
            var end = start
            while end < min(paragraphLength, start + limit), !TextLayoutEngine.endsLine(ns.character(at: base + end)) {
                end += 1
            }
            let splitsPair =
                end > start && end < paragraphLength && UTF16.isLeadSurrogate(ns.character(at: base + end - 1))
            return splitsPair ? end + 1 : end
        }
        var scanEnd = scanSliceEnd(limit: maxChars)
        var sourceRange = (base + start)..<(base + scanEnd)
        var (ctLine, isFilled) = TextLayoutEngine.truncatedCTLine(
            for: prepared, range: sourceRange, availableWidth: availableWidth,
            baseWritingDirection: baseDirection, colors: nil, includeStyleIndex: false)
        // If a non-segmented slice hit `maxChars` (e.g. dense zero-width characters) before filling
        // `availableWidth` or reaching a line break, expand up to the safety cap once.
        if !isFilled, isFiniteLimit, maxChars < Self.unboundedTruncationSlice,
            scanEnd < paragraphLength, !TextLayoutEngine.endsLine(ns.character(at: base + scanEnd))
        {
            scanEnd = scanSliceEnd(limit: Self.unboundedTruncationSlice)
            sourceRange = (base + start)..<(base + scanEnd)
            ctLine = TextLayoutEngine.truncatedCTLine(
                for: prepared, range: sourceRange, availableWidth: availableWidth,
                baseWritingDirection: baseDirection, colors: nil, includeStyleIndex: false).line
        }
        return (
            sourceRange,
            max(0, CGFloat(Self.visibleWidth(of: ctLine, isRTL: bidiIsRTL))),
            Self.metrics(of: ctLine)
        )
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
            let expectedLineLength = Int(min(10_000, 2.75 * availableWidth / defaultMetrics.lineHeight))
            var chunkLimit = Self.chunkLength(forLinesOf: expectedLineLength)
            while chunkStart < hardEnd {
                let chunkEnd = min(hardEnd, chunkStart + chunkLimit)
                let typesetter = CTTypesetterCreateWithAttributedString(
                    StyledText.attributedSlice(
                        of: ns, range: (base + chunkStart)..<(base + chunkEnd),
                        runs: prepared.runs, baseWritingDirection: direction))
                let chunkLength = chunkEnd - chunkStart
                var local = 0
                var lineCount = 0
                while local < chunkLength {
                    let count = suggestedLength(of: typesetter, from: chunkStart, at: local, limit: chunkLength)
                    // Too near the cut to know where this line breaks: it starts the next chunk, which
                    // is longer if this one held no whole line.
                    if chunkEnd < hardEnd, local + count > chunkLength - Self.breakContextLength {
                        chunkLimit = local == 0 ? chunkLimit * 2 : Self.chunkLength(forLinesOf: local / lineCount)
                        break
                    }
                    let line = CTTypesetterCreateLine(
                        typesetter, CFRange(location: local, length: count))
                    let segStart = chunkStart + local
                    let segEnd = segStart + count
                    emit(
                        segStart, segEnd, visibleWidth: Self.visibleWidth(of: line, isRTL: bidiIsRTL),
                        metrics: Self.metrics(of: line),
                        isHardBreak: TextLayoutEngine.endsLine(ns.character(at: base + segEnd - 1)))
                    if reachedLineLimit { return }
                    local += count
                    lineCount += 1
                }
                chunkStart += local
            }
        }
    }

    /// How long Core Text makes the line at `local` in a typesetter for the text from `origin`, with the rest
    /// of the text line if that shows nothing. Core Text moves such a rest that doesn't fit to a line of
    /// its own, which would be blank.
    private func suggestedLength(of typesetter: CTTypesetter, from origin: Int, at local: Int, limit: Int) -> Int {
        let count = max(1, CTTypesetterSuggestLineBreak(typesetter, local, availableWidth))
        var end = origin + local + count
        while end < paragraphLength, FontWidthTable.isInvisibleAtLineEnd(ns.character(at: base + end)) {
            let last = ns.character(at: base + end - 1)
            if TextLayoutEngine.endsLine(last), last != 0x0D || ns.character(at: base + end) != 0x0A { break }
            end += 1
        }
        let isWhole = end >= paragraphLength || TextLayoutEngine.endsLine(ns.character(at: base + end - 1))
        return min(isWhole ? end - origin - local : count, limit - local)
    }

    /// How much text to shape at once: whole lines and a little more. Core Text goes through all of it for
    /// each line, but what is left after the last whole line is shaped again. Beyond 10,240 units it
    /// shapes lazily and misjudges where lines break.
    private static func chunkLength(forLinesOf length: Int) -> Int {
        let length = max(1, length)
        let slack = breakContextLength + 32 + length / 32
        let lineCount = min(max(5, 2_000 / length), max(1, (10_000 - slack) / length))
        return lineCount * length + slack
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
                            isHardBreak: true, nextBiDiIsRTL: s0.nextLineIsRTL)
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
                        isHardBreak: true, nextBiDiIsRTL: seg.nextLineIsRTL)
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
                // Core Text's space rule: an overflow inside trailing whitespace still ends the line here,
                // with whatever invisible follows, which would otherwise be a blank line.
                if seg.hasTrailingSpace, candidateVisW <= availW {
                    lineMetrics.formMax(segMetrics)
                    var last = k
                    while last + 1 < count, !segments[last].isHardBreak, segments[last + 1].visibleWidth == 0 {
                        last += 1
                        lineMetrics.formMax(para.metrics(of: segments[last]))
                    }
                    let end = Int(segments[last].end)
                    emit(
                        lineStart, end, visibleWidth: candidateVisW, metrics: lineMetrics,
                        isHardBreak: segments[last].isHardBreak, nextBiDiIsRTL: segments[last].nextLineIsRTL)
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
                if u == 0x20 || u == 0x0A || u == 0x0D { visEnd -= 1 } else { break }
            }
            var rIdx = lo
            var table = FontWidthTable.table(for: runs[rIdx].font)
            var kerned = StyledRun.kerningRange(ofRunAt: rIdx, in: runs)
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
                    kerned = StyledRun.kerningRange(ofRunAt: rIdx, in: runs)
                }
                let u = unitAt(globalI)
                var w = Double(table.asciiWidths[u])
                if table.hasASCIIKerning, globalI + 1 < kerned.upperBound, i + 1 < pLen {
                    w += Double(table.asciiKern[FontWidthTable.kernIndex(u, unitAt(globalI + 1))])
                    if u == 0x3A, kerned.contains(globalI - 1) {
                        w += Double(table.raisedColonShift(unitAt(globalI - 1), unitAt(globalI + 1)))
                    }
                }
                // A line takes at least one character. Spaces only trail a segment, and Core Text lets them
                // overhang the line.
                if tot + w > maxWidth, i > start, i < visEnd { return (i, tot, vis, m, false) }
                m.formMax(table.baseMetrics)
                tot += w
                if u != 0x20 && u != 0x0A && u != 0x0D { vis = tot }
                i += 1
            }
            return (end, tot, vis, m, tot <= maxWidth)
        }
        if prepared.text.utf8.count == prepared.length,
            let result = prepared.text.utf8.withContiguousStorageIfAvailable({ bytes in
                scan { Int(bytes[$0]) }
            })
        {
            return result
        }
        return scan { Int(ns.character(at: $0)) }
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
                let count = suggestedLength(
                    of: typesetter, from: contextStart, at: localStart, limit: windowEnd - contextStart)
                if emittedInWindow > 0 && lineStart + count > reuseLimit { break }
                let line = CTTypesetterCreateLine(
                    typesetter, CFRange(location: localStart, length: count))
                let end = lineStart + count
                emit(
                    lineStart, end, visibleWidth: Self.visibleWidth(of: line, isRTL: bidiIsRTL),
                    metrics: Self.metrics(of: line),
                    isHardBreak: TextLayoutEngine.endsLine(ns.character(at: base + end - 1)))
                emittedInWindow += 1
                lineStart = end
                while segIdx > 0 && Int(segments[segIdx - 1].end) > end { segIdx -= 1 }
                while segIdx < segCount && Int(segments[segIdx].end) <= end { segIdx += 1 }
                let stillInside =
                    segIdx < segCount
                    && (segIdx == 0 || lineStart > Int(segments[segIdx - 1].end))
                if !stillInside { return }
                if baseDirection != direction { break }
            }
        }
    }

    static func visibleWidth(of line: CTLine, isRTL: Bool = false) -> Double {
        let total = CTLineGetTypographicBounds(line, nil, nil, nil)
        if isRTL {
            return max(0, total - CTLineGetPenOffsetForFlush(line, 1.0, total))
        }
        return max(0, total - CTLineGetTrailingWhitespaceWidth(line))
    }

    static func metrics(of line: CTLine) -> LineFontMetrics {
        var metrics = LineFontMetrics.zero
        for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
            var a: CGFloat = 0
            var d: CGFloat = 0
            var l: CGFloat = 0
            _ = CTRunGetTypographicBounds(run, CFRange(), &a, &d, &l)
            let shift = TextLayoutEngine.baselineOffset(of: run)
            if shift != 0 {
                a = max(0, a + shift)
                d = max(0, d - shift)
            }
            metrics.formMax(LineFontMetrics(ascent: Float(a), descent: Float(d), leading: Float(l)))
        }
        return metrics
    }
}
