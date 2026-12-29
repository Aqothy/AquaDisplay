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
    /// The characters of `range`, all in one run. Those in `kerned` can be kerned with each other.
    private struct Characters {
        let range: Range<Int>
        let table: FontWidthTable
        /// From `unitsStart` on, which is the character before `range` if there is one.
        let units: [UInt16]
        let unitsStart: Int
        let kerned: Range<Int>
    }
    private var characters: Characters?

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
        nextBiDiIsRTL: Bool? = nil, columnWidth: CGFloat = 0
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
                hasInlineDecorations: hasInlineDecorations, columnWidth: columnWidth, bidiIsRTL: bidiIsRTL))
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
        var (ctLine, _, isFilled) = TextLayoutEngine.truncatedCTLine(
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

    // Pre-measured short hard lines emit in O(1) during resize; only wrapping lines fall back to Core Text.
    private mutating func fit(_ hardLines: [PreparedText.CoreTextHardLine]) {
        for hard in hardLines {
            let (start, end) = (Int(hard.start), Int(hard.end))
            bidiIsRTL = hard.bidiIsRTL
            if !wraps || (hard.visibleWidth.isFinite && Double(hard.visibleWidth) <= availableWidth) {
                emit(
                    start, end, visibleWidth: Double(hard.visibleWidth), metrics: hard.metrics,
                    isHardBreak: hard.isHardBreak, columnWidth: hard.columnWidth)
            } else {
                _ = breakWithCoreText(from: start, past: end)
            }
            if reachedLineLimit { return }
        }
    }

    /// Adds the lines Core Text makes of the text from `start`, up to the first one that ends at `end` or later.
    /// Returns where that is.
    private mutating func breakWithCoreText(from start: Int, past end: Int) -> Int {
        var lineStart = start
        var lineLength = Int(min(10_000, 2.75 * availableWidth / defaultMetrics.lineHeight))
        while lineStart < end, !reachedLineLimit {
            // Letters can join or be kerned with what is before them.
            var low = max(0, lineStart - Self.breakContextLength)
            for k in low..<lineStart where TextLayoutEngine.endsLine(ns.character(at: base + k)) { low = k + 1 }
            if low < lineStart, UTF16.isTrailSurrogate(ns.character(at: base + low)) { low += 1 }
            let wanted = end - lineStart + lineLength + 2 * Self.breakContextLength
            var high = min(paragraphLength, lineStart + min(wanted, Self.chunkLength(forLinesOf: lineLength)))
            var isCut = high < paragraphLength
            for k in lineStart..<high where TextLayoutEngine.endsLine(ns.character(at: base + k)) {
                let isPair = ns.character(at: base + k) == 0x0D && k + 1 < paragraphLength && ns.character(at: base + k + 1) == 0x0A
                (high, isCut) = (isPair ? k + 2 : k + 1, false)
                break
            }
            let typesetter = CTTypesetterCreateWithAttributedString(
                StyledText.attributedSlice(
                    of: ns, range: (base + low)..<(base + high), runs: prepared.runs,
                    baseWritingDirection: baseDirection))
            let chunkStart = lineStart
            var lineCount = 0
            while lineStart < min(end, high), !reachedLineLimit {
                let count = suggestedLength(of: typesetter, from: low, at: lineStart - low, limit: high - low)
                // Too near the cut to know where this line breaks: it starts the next chunk, which
                // is longer if this one held no whole line.
                if isCut, lineStart + count > high - Self.breakContextLength {
                    lineLength = lineCount == 0 ? lineLength * 2 : (lineStart - chunkStart) / lineCount
                    break
                }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: lineStart - low, length: count))
                emit(
                    lineStart, lineStart + count, visibleWidth: Self.visibleWidth(of: line, isRTL: bidiIsRTL),
                    metrics: Self.metrics(of: line),
                    isHardBreak: TextLayoutEngine.endsLine(ns.character(at: base + lineStart + count - 1)))
                lineStart += count
                lineCount += 1
            }
        }
        return lineStart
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
        // What is left of a piece of a word whose start is on the line before.
        var remainder: PreparedSegment?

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
                // Long segments in a row go together, so that Core Text shapes them once.
                var last = segIdx
                while last + 1 < count, Double(segments[last + 1].visibleWidth) > availW { last += 1 }
                lineStart = breakWithCoreText(from: lineStart, past: Int(segments[last].end))
                while segIdx < count, Int(segments[segIdx].end) <= lineStart { segIdx += 1 }
                breaksInside = segIdx > 0 && lineStart > Int(segments[segIdx - 1].end)
                continue
            }

            let first = remainder ?? segments[segIdx]
            remainder = nil
            var broke = false
            while k < count {
                let seg = k == segIdx ? first : segments[k]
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
                // Core Text's space rule: an overflow inside trailing whitespace still ends the line here, with
                // whatever invisible follows. So does one in an invisible rest, which would be a blank line.
                var last = k
                while last + 1 < count, !segments[last].isHardBreak, segments[last + 1].visibleWidth == 0 { last += 1 }
                let isInvisibleRest = seg.visibleWidth == 0 && (last + 1 == count || segments[last].isHardBreak)
                if seg.hasTrailingSpace || isInvisibleRest, candidateVisW <= availW {
                    for segment in segments[k...last] { lineMetrics.formMax(para.metrics(of: segment)) }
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
                } else if k == segIdx || segments[k - 1].isInsideWord,
                    case let start = k == segIdx ? lineStart : Int(segments[k - 1].end),
                    let (end, used) = breakInside(start..<Int(seg.end), available: availW - lineW, isLineEmpty: k == segIdx)
                {
                    if end > start { lineMetrics.formMax(segMetrics) }
                    emit(lineStart, end, visibleWidth: lineW + used, metrics: lineMetrics, isHardBreak: false)
                    lineStart = end
                    segIdx = k
                    remainder = seg
                    remainder?.visibleWidth -= Float(used)
                    remainder?.totalWidth -= Float(used)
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

    /// Where a line with room for `available` ends in `range`, a piece of a word, and how wide that part is. The last
    /// character always stays for the next line. Returns `nil` if only Core Text knows, or if nothing fits on an empty line.
    private mutating func breakInside(
        _ range: Range<Int>, available: Double, isLineEmpty: Bool
    ) -> (end: Int, width: Double)? {
        guard range.count <= PreparedText.wordPieceLength, !hasBiDiUnits else { return nil }
        let start = base + range.lowerBound
        if characters.map({ !$0.range.contains(start) || $0.range.upperBound < base + range.upperBound }) ?? true {
            let runs = prepared.runs
            let run = StyledRun.firstIndex(endingAfter: start, in: runs)
            let table = FontWidthTable.table(for: runs[run].font)
            let low = max(base, start - 1)
            let high = min(base + paragraphLength, start + 1_024)
            // Runs in other colors or links are measured alike.
            var lastRun = run
            while runs[lastRun].range.upperBound < high, runs[lastRun + 1].font == runs[run].font { lastRun += 1 }
            var units = [UInt16](repeating: 0, count: high - low)
            ns.getCharacters(&units, range: NSRange(location: low, length: units.count))
            func kerned(_ run: Int) -> Range<Int> {
                StyledRun.kerningRange(ofRunAt: run, in: runs, from: low, count: units.count, table: table)
            }
            characters = Characters(
                range: start..<min(high, runs[lastRun].range.upperBound), table: table, units: units, unitsStart: low,
                kerned: kerned(run).lowerBound..<kerned(lastRun).upperBound)
        }
        guard let characters, !characters.table.hasASCIILigatures, characters.range.upperBound >= base + range.upperBound
        else { return nil }
        let (units, offset) = (characters.units, base - characters.unitsStart)
        guard units[(range.lowerBound + offset)..<(range.upperBound + offset)].allSatisfy({ $0 < 0x80 }) else { return nil }
        var (end, width) = (range.lowerBound, 0.0)
        // Spaces and the line's end come after the word.
        while end + 1 < range.upperBound, units[end + 1 + offset] > 0x20 {
            let next = width + Double(characters.table.asciiWidth(at: end + offset, in: units, kerned: characters.kerned))
            if next > available, !isLineEmpty || end > range.lowerBound { break }
            (end, width) = (end + 1, next)
        }
        return isLineEmpty && end == range.lowerBound ? nil : (end, width)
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
