import CoreGraphics
import CoreText
import Foundation

// Greedy line breaking over a paragraph's prepared segments. A value type driven through mutating
// methods so the hot loop pays static exclusivity enforcement only: nested functions and closures that
// captured these mutable locals paid a dynamic `swift_beginAccess` per access (half of `fit`).
struct LineFitter {
    let prepared: PreparedText
    let width: CGFloat
    private let ns: NSString
    private(set) var lines: [TextLine] = []
    private(set) var y: CGFloat = 0
    private(set) var maxWidth: CGFloat = 0

    // Per-paragraph constants, copied out so emitting a line touches no reference-counted storage.
    private var paragraphIndex = 0
    private var base = 0
    private var paragraphLength = 0
    private var firstLineIndent: CGFloat = 0
    private var headIndent: CGFloat = 0
    private var spacingBefore: CGFloat = 0
    private var defaultMetrics = LineFontMetrics.zero
    private var alignsRight = false
    private var hasInlineDecorations = false
    private var hasBiDiUnits = false
    // Per-paragraph state.
    private var isFirstLine = true
    private var bidiIsRTL = false
    private var units: [UInt16]?

    init(prepared: PreparedText, width: CGFloat, expectedLineCount: Int) {
        self.prepared = prepared
        self.width = width
        ns = prepared.text as NSString
        lines.reserveCapacity(max(8, prepared.paragraphs.count * 2, expectedLineCount))
    }

    mutating func fit(paragraphAt index: Int) {
        let para = prepared.paragraphs[index]
        let options = prepared.options
        paragraphIndex = index
        base = para.range.lowerBound
        paragraphLength = para.range.count
        firstLineIndent = para.styled.firstLineIndent
        headIndent = para.styled.headIndent
        spacingBefore = para.styled.spacingBefore
        defaultMetrics = para.defaultMetrics
        alignsRight = options.wraps && options.alignsRTLToWidth && width.isFinite && para.isRTL
        hasInlineDecorations = para.hasInlineDecorations
        hasBiDiUnits = para.hasBiDiUnits
        isFirstLine = true
        units = nil
        bidiIsRTL = para.hasBiDiUnits ? TextLayoutEngine.bidiParagraphIsRTL(ns, startingAt: para.range.lowerBound) : false
        if para.usesCoreText {
            fitWithTypesetter(para)
        } else {
            fitSegments(para)
        }
    }

    private var availableWidth: Double {
        guard prepared.options.wraps else { return .greatestFiniteMagnitude }
        return Double(max(1, width - (isFirstLine ? firstLineIndent : headIndent)))
    }

    private var baseDirection: CTWritingDirection? {
        hasBiDiUnits ? (bidiIsRTL ? .rightToLeft : .leftToRight) : nil
    }

    private mutating func paragraphUnits() -> [UInt16] {
        if let units { return units }
        var buffer = [UInt16](repeating: 0, count: paragraphLength)
        ns.getCharacters(&buffer, range: NSRange(location: base, length: paragraphLength))
        units = buffer
        return buffer
    }

    private mutating func emit(_ start: Int, _ end: Int, visibleWidth: Double, metrics: LineFontMetrics, isHardBreak: Bool) {
        let options = prepared.options
        let indent = isFirstLine ? firstLineIndent : headIndent
        let gapAbove: CGFloat = lines.isEmpty ? 0 : options.lineSpacing + (isFirstLine ? spacingBefore : 0)
        y += gapAbove
        let m = metrics.isZero ? defaultMetrics : metrics
        let lineHeight = options.fixedLineHeight ?? m.lineHeight
        let ascent = CGFloat(m.ascent)
        let baseline = y + (options.fixedLineHeight.map { ($0 - ascent - CGFloat(m.descent)) / 2 } ?? 0) + ascent
        let lineWidth = max(0, CGFloat(visibleWidth))
        let x = TextLayoutEngine.lineOriginX(
            indent: indent, lineWidth: lineWidth, availableWidth: width, isRTL: alignsRight)
        lines.append(
            TextLine(
                top: y, baseline: baseline, height: lineHeight, x: x, width: lineWidth,
                range: (base + start)..<(base + end), paragraphIndex: paragraphIndex, gapAbove: gapAbove,
                isParagraphStart: isFirstLine, endsWithNewline: isHardBreak,
                hasInlineDecorations: hasInlineDecorations, bidiIsRTL: bidiIsRTL))
        maxWidth = max(maxWidth, x + lineWidth)
        y += lineHeight
        isFirstLine = false
        if isHardBreak, hasBiDiUnits, end < paragraphLength, end > start,
            TextLayoutEngine.isBiDiParagraphSeparator(paragraphUnits()[end - 1])
        {
            bidiIsRTL = TextLayoutEngine.bidiParagraphIsRTL(ns, startingAt: base + end)
        }
    }

    // Tabs, control characters and non-wrapping prose: Core Text breaks hard lines in bounded chunks.
    private mutating func fitWithTypesetter(_ para: PreparedText.Paragraph) {
        let units = paragraphUnits()
        let length = para.range.count
        var position = 0
        while position < length {
            var hardEnd = position
            while hardEnd < length && !TextLayoutEngine.endsLine(units[hardEnd]) { hardEnd += 1 }
            if hardEnd < length {
                hardEnd = units[hardEnd] == 0x0D && hardEnd + 1 < length && units[hardEnd + 1] == 0x0A ? hardEnd + 2 : hardEnd + 1
            }
            let direction = baseDirection
            var chunkStart = position
            while chunkStart < hardEnd {
                var chunkEnd = min(hardEnd, chunkStart + 4_096)
                if chunkEnd < hardEnd {
                    var cut = chunkEnd
                    while cut > chunkStart + 2_048, units[cut - 1] != 0x20 { cut -= 1 }
                    if cut > chunkStart + 2_048 { chunkEnd = cut }
                    if units[chunkEnd - 1] >= 0xD800 && units[chunkEnd - 1] <= 0xDBFF { chunkEnd += 1 }
                }
                let typesetter = CTTypesetterCreateWithAttributedString(
                    StyledText.attributedSlice(
                        of: ns, range: (para.range.lowerBound + chunkStart)..<(para.range.lowerBound + chunkEnd),
                        runs: prepared.runs, baseWritingDirection: direction))
                let chunkLength = chunkEnd - chunkStart
                var local = 0
                while local < chunkLength {
                    let count = max(1, min(CTTypesetterSuggestLineBreak(typesetter, local, availableWidth), chunkLength - local))
                    let line = CTTypesetterCreateLine(typesetter, CFRange(location: local, length: count))
                    let start = chunkStart + local
                    let end = start + count
                    emit(
                        start, end, visibleWidth: Self.visibleWidth(of: line), metrics: Self.metrics(of: line),
                        isHardBreak: TextLayoutEngine.endsLine(units[end - 1]))
                    local += count
                }
                chunkStart = chunkEnd
            }
            position = hardEnd
        }
    }

    private mutating func fitSegments(_ para: PreparedText.Paragraph) {
        let segments = para.segments
        let count = segments.count
        let length = para.range.count
        var segIdx = 0
        var lineStart = 0
        // Set while the line start sits inside segment `segIdx` because it was wider than a line.
        var breaksInside = false

        func metrics(_ segment: PreparedSegment) -> LineFontMetrics {
            switch segment.metricsIndex {
            case 0: .zero
            case 1: para.defaultMetrics
            case let index: para.extraMetrics[index - 2]
            }
        }

        while segIdx < count {
            let availW = availableWidth
            var k = segIdx
            var lineW: Double = 0
            var lineVisW: Double = 0
            var lastPrimary = -1
            var lastPrimaryVisW: Double = 0
            var lastPrimaryMetrics = LineFontMetrics.zero
            var lineMetrics = LineFontMetrics.zero

            if breaksInside {
                let segEnd = Int(segments[segIdx].end)
                if para.isPureASCII {
                    let result = breakOverwideASCII(para, from: lineStart, to: segEnd, maxWidth: availW)
                    if !result.fitsWhole {
                        emit(lineStart, result.end, visibleWidth: result.visW, metrics: result.metrics, isHardBreak: result.hitHardBreak)
                        lineStart = result.end
                        if result.end >= segEnd {
                            segIdx += 1
                            breaksInside = false
                        }
                        continue
                    }
                    breaksInside = false
                    if segments[segIdx].isHardBreak {
                        emit(lineStart, segEnd, visibleWidth: result.visW, metrics: result.metrics, isHardBreak: true)
                        lineStart = segEnd
                        segIdx += 1
                        continue
                    }
                    lineMetrics = result.metrics
                    if result.visW > 0 { lineVisW = result.visW }
                    if segments[segIdx].isPrimaryOpp {
                        lastPrimary = segIdx
                        lastPrimaryVisW = lineVisW
                        lastPrimaryMetrics = lineMetrics
                    }
                    lineW = result.totW
                    k = segIdx + 1
                } else {
                    let result = coreTextBreak(para, from: lineStart, maxWidth: availW)
                    emit(lineStart, result.end, visibleWidth: result.visW, metrics: result.metrics, isHardBreak: result.hitHardBreak)
                    lineStart = result.end
                    while segIdx < count && Int(segments[segIdx].end) <= result.end { segIdx += 1 }
                    breaksInside = segIdx < count && lineStart < Int(segments[segIdx].end)
                    continue
                }
            }

            var broke = false
            while k < count {
                let segment = segments[k]
                let segMetrics = metrics(segment)
                let candidateVisW = segment.visibleWidth > 0 ? lineW + Double(segment.visibleWidth) : lineVisW

                if segment.isHardBreak, candidateVisW <= availW || segment.visibleWidth == 0 {
                    lineMetrics.formMax(segMetrics)
                    emit(lineStart, Int(segment.end), visibleWidth: candidateVisW, metrics: lineMetrics, isHardBreak: true)
                    lineStart = Int(segment.end)
                    segIdx = k + 1
                    broke = true
                    break
                }
                let nextW = lineW + Double(segment.totalWidth)
                if nextW <= availW {
                    lineMetrics.formMax(segMetrics)
                    lineVisW = candidateVisW
                    if segment.isPrimaryOpp {
                        lastPrimary = k
                        lastPrimaryVisW = lineVisW
                        lastPrimaryMetrics = lineMetrics
                    }
                    lineW = nextW
                    k += 1
                    continue
                }
                // Core Text's space rule: an overflow inside trailing whitespace still ends the line here.
                if segment.hasTrailingSpace, candidateVisW <= availW {
                    lineMetrics.formMax(segMetrics)
                    var last = k
                    while last + 1 < count, !segments[last + 1].isHardBreak, segments[last + 1].hasTrailingSpace,
                        segments[last + 1].visibleWidth == 0
                    {
                        last += 1
                        lineMetrics.formMax(metrics(segments[last]))
                    }
                    emit(lineStart, Int(segments[last].end), visibleWidth: candidateVisW, metrics: lineMetrics, isHardBreak: false)
                    lineStart = Int(segments[last].end)
                    segIdx = last + 1
                    broke = true
                    break
                }
                if lastPrimary >= segIdx {
                    emit(lineStart, Int(segments[lastPrimary].end), visibleWidth: lastPrimaryVisW, metrics: lastPrimaryMetrics, isHardBreak: false)
                    lineStart = Int(segments[lastPrimary].end)
                    segIdx = lastPrimary + 1
                } else {
                    // No break opportunity fits: break inside segment k from the line start.
                    segIdx = k
                    breaksInside = true
                }
                broke = true
                break
            }
            if !broke {
                emit(lineStart, length, visibleWidth: lineVisW, metrics: lineMetrics, isHardBreak: false)
                segIdx = count
            }
        }
    }

    // MARK: Emergency breaks

    private mutating func breakOverwideASCII(
        _ para: PreparedText.Paragraph, from start: Int, to end: Int, maxWidth: Double
    ) -> (end: Int, totW: Double, visW: Double, metrics: LineFontMetrics, hitHardBreak: Bool, fitsWhole: Bool) {
        let units = paragraphUnits()
        let runs = prepared.runs
        let pStart = para.range.lowerBound
        let pLen = para.range.count
        let visEnd = PreparedText.visibleEnd(in: units, from: start, to: end)
        var rIdx = para.runSlice.lowerBound
        while rIdx + 1 < para.runSlice.upperBound, pStart + start >= runs[rIdx].range.upperBound { rIdx += 1 }
        var table = FontWidthTable.table(for: runs[rIdx].font)
        var tot: Double = 0
        var vis: Double = 0
        var m = LineFontMetrics.zero
        var i = start
        while i < end {
            let globalI = pStart + i
            if globalI >= runs[rIdx].range.upperBound, rIdx + 1 < para.runSlice.upperBound {
                while rIdx + 1 < para.runSlice.upperBound, globalI >= runs[rIdx].range.upperBound { rIdx += 1 }
                table = FontWidthTable.table(for: runs[rIdx].font)
            }
            let u = Int(units[i])
            m.formMax(table.baseMetrics)
            if u == 0x0A { return (i + 1, tot, vis, m, true, i + 1 >= end) }
            var w = Double(table.asciiWidths[u])
            if table.hasASCIIKerning, globalI + 1 < runs[rIdx].range.upperBound, i + 1 < pLen {
                let next = Int(units[i + 1])
                if next != 0x0A && next < 128 { w += Double(table.asciiKern[u * 128 + next]) }
            }
            if tot + w > maxWidth {
                if i >= visEnd && vis <= maxWidth { return (end, tot, vis, m, false, false) }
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

    private mutating func coreTextBreak(
        _ para: PreparedText.Paragraph, from start: Int, maxWidth: Double
    ) -> (end: Int, visW: Double, metrics: LineFontMetrics, hitHardBreak: Bool) {
        let units = paragraphUnits()
        let pStart = para.range.lowerBound
        let pLen = para.range.count
        var contextStart = max(0, start - 64)
        for k in stride(from: start - 1, through: contextStart, by: -1) where TextLayoutEngine.endsLine(units[k]) {
            contextStart = k + 1
            break
        }
        while contextStart < start && units[contextStart] >= 0xDC00 && units[contextStart] <= 0xDFFF { contextStart += 1 }
        var windowEnd = min(pLen, start + 2_048)
        for k in start..<windowEnd where TextLayoutEngine.endsLine(units[k]) {
            windowEnd = units[k] == 0x0D && k + 1 < pLen && units[k + 1] == 0x0A ? k + 2 : k + 1
            break
        }
        if windowEnd < pLen && windowEnd > start && units[windowEnd - 1] >= 0xD800 && units[windowEnd - 1] <= 0xDBFF {
            windowEnd += 1
        }
        let typesetter = CTTypesetterCreateWithAttributedString(
            StyledText.attributedSlice(
                of: ns, range: (pStart + contextStart)..<(pStart + windowEnd), runs: prepared.runs,
                baseWritingDirection: baseDirection))
        let localStart = start - contextStart
        let count = max(1, min(CTTypesetterSuggestLineBreak(typesetter, localStart, maxWidth), windowEnd - start))
        let line = CTTypesetterCreateLine(typesetter, CFRange(location: localStart, length: count))
        var metrics = Self.metrics(of: line)
        if metrics.isZero { metrics = para.defaultMetrics }
        let end = start + count
        return (end, Self.visibleWidth(of: line), metrics, end > start && TextLayoutEngine.endsLine(units[end - 1]))
    }

    private static func visibleWidth(of line: CTLine) -> Double {
        max(0, CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line))
    }

    private static func metrics(of line: CTLine) -> LineFontMetrics {
        var metrics = LineFontMetrics.zero
        for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            _ = CTRunGetTypographicBounds(run, CFRange(), &ascent, &descent, &leading)
            metrics.formMax(LineFontMetrics(ascent: Float(ascent), descent: Float(descent), leading: Float(leading)))
        }
        return metrics
    }
}
