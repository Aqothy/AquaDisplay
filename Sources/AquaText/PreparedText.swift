public import CoreGraphics
import CoreText
public import Foundation
import Synchronization

/// A foreground color override for a UTF-16 range inside monospaced code text.
///
/// Pass sorted, non-overlapping spans to
/// ``PreparedText/init(code:font:lineHeight:tabInterval:colorSpans:defaultColor:previous:)`` for syntax
/// highlighting without building a full ``StyledText``.
public struct TextColorSpan: Equatable, Sendable {
    public let range: Range<Int>
    public let color: TextColor

    public init(range: Range<Int>, color: TextColor) {
        self.range = range
        self.color = color
    }
}

// 16 bytes: `end` is the paragraph-local UTF-16 offset where the segment ends.
struct PreparedSegment: Equatable, Sendable {
    var end: UInt32
    var totalWidth: Float
    var visibleWidth: Float
    // Bits 0..12 = metrics index (0 = zero, 1 = paragraph default, 2+ = extraMetrics[i-2]);
    // bit 13 = isPrimaryOpp, bit 14 = isHardBreak,
    // bit 15 = hasTrailingSpace (when !isHardBreak) or nextLineIsRTL (when isHardBreak), bit 16 = isInsideWord.
    var metricsAndFlags: UInt32

    @inline(__always) var metricsIndex: Int { Int(metricsAndFlags & 0x1FFF) }
    @inline(__always) var isPrimaryOpp: Bool { (metricsAndFlags & 0x2000) != 0 }
    @inline(__always) var isHardBreak: Bool { (metricsAndFlags & 0x4000) != 0 }
    @inline(__always) var hasTrailingSpace: Bool { (metricsAndFlags & 0xC000) == 0x8000 }
    @inline(__always) var nextLineIsRTL: Bool {
        get { (metricsAndFlags & 0xC000) == 0xC000 }
        set {
            assert(isHardBreak)
            metricsAndFlags = metricsAndFlags & ~0x8000 | (newValue ? 0x8000 : 0)
        }
    }
    /// Whether a long word goes on after this piece of it.
    @inline(__always) var isInsideWord: Bool { (metricsAndFlags & 0x10000) != 0 }

    @inline(__always)
    init(
        end: Int, totalWidth: Double, visibleWidth: Double, metricsIndex: UInt16,
        isPrimaryOpp: Bool, isHardBreak: Bool, hasTrailingSpace: Bool, nextLineIsRTL: Bool, isInsideWord: Bool
    ) {
        self.end = UInt32(end)
        self.totalWidth = Float(totalWidth)
        self.visibleWidth = Float(visibleWidth)
        let bit15 = isHardBreak ? nextLineIsRTL : hasTrailingSpace
        metricsAndFlags =
            UInt32(metricsIndex & 0x1FFF) | (isPrimaryOpp ? 0x2000 : 0) | (isHardBreak ? 0x4000 : 0)
            | (bit15 ? 0x8000 : 0) | (isInsideWord ? 0x10000 : 0)
    }
}

/// Width-independent pre-measured text ready for fast line fitting at any column width.
///
/// `PreparedText` separates one-time text segmentation and width measurement from line wrapping.
/// Construct it once off the main thread, then call ``fit(width:expectedLineCount:)`` repeatedly
/// (for example on every frame of a live window resize) without re-measuring or re-shaping the
/// underlying text.
///
/// `PreparedText` stores unresolved ``TextColor`` values so the same instance stays valid across
/// Light and Dark appearance changes.
public final class PreparedText: Sendable {
    private static let nextCacheID = Atomic<UInt64>(1)

    struct CoreTextHardLine: Sendable {
        let start: Int32
        let end: Int32
        let visibleWidth: Float
        let columnWidth: CGFloat
        let metrics: LineFontMetrics
        let isHardBreak: Bool
        let bidiIsRTL: Bool
    }

    /// Pre-measured layout metadata for one paragraph of a ``PreparedText``.
    public struct Paragraph: Sendable {
        public let styled: StyledParagraph
        /// UTF-16 range of this paragraph in ``PreparedText/text``.
        public let range: Range<Int>
        let runSlice: Range<Int>
        package let isRTL: Bool
        let defaultMetrics: LineFontMetrics
        let extraMetrics: [LineFontMetrics]
        let content: Content
        let hasInlineDecorations: Bool
        let hasBiDiUnits: Bool
        let overhang: GlyphOverhang

        // A paragraph is fitted from one or the other, so sharing a field saves a retain per copy.
        enum Content: Sendable {
            case segments([PreparedSegment])
            case coreTextHardLines([CoreTextHardLine])
        }

        var segments: [PreparedSegment] {
            if case .segments(let segments) = content { segments } else { [] }
        }

        var hardLines: [CoreTextHardLine] {
            if case .coreTextHardLines(let lines) = content { lines } else { [] }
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
    /// UTF-16 code unit length of ``text``.
    public let length: Int
    public let runs: [StyledRun]
    public let links: [URL]
    public let options: TextLayoutOptions
    public let paragraphs: [Paragraph]
    /// The most any line's glyphs can leave their line.
    package let overhang: GlyphOverhang
    /// Approximate heap memory retained by this prepared text, in bytes.
    public let retainedBytes: Int

    public static let empty = PreparedText(StyledText(), options: TextLayoutOptions())

    /// Measures `styled` once for subsequent line fitting at any width.
    ///
    /// Pass the prior `PreparedText` as `previous` during streaming updates, to measure only from the first line whose
    /// text or style changed.
    ///
    /// - Parameters:
    ///   - styled: The attributed text to measure.
    ///   - options: Wrapping, line spacing, line limit, and truncation options.
    ///   - previous: An optional previous measurement of an earlier prefix of the same text.
    public init(
        _ styled: StyledText, options: TextLayoutOptions = TextLayoutOptions(),
        previous: PreparedText? = nil
    ) {
        text = styled.text
        length = styled.length
        runs = styled.runs
        links = styled.links
        self.options = options

        let styledParagraphs =
            styled.paragraphs.isEmpty ? [StyledParagraph(start: 0)] : styled.paragraphs
        var builtParagraphs: [Paragraph] = []
        builtParagraphs.reserveCapacity(styledParagraphs.count)
        var bytes =
            256 + styled.text.utf8.count
            + styled.runs.capacity * MemoryLayout<StyledRun>.stride
            + styledParagraphs.count * MemoryLayout<Paragraph>.stride

        let reusable = previous.flatMap {
            $0.options.wraps == options.wraps
                && $0.options.fixedLineHeight == options.fixedLineHeight
                && $0.options.alignsRTLToWidth == options.alignsRTLToWidth ? $0 : nil
        }
        let sharedEnd =
            reusable.map { TextDiff.firstDifferingUTF16(($0.text, $0.runs), (styled.text, styled.runs)) } ?? 0

        let string = styled.text as NSString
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

            let old = reusable.flatMap { pIdx < $0.paragraphs.count ? $0.paragraphs[pIdx] : nil }.flatMap { $0.styled == sp ? $0 : nil }
            let para =
                if let old, old.range == pRange, pEnd <= sharedEnd {
                    old
                } else {
                    Self.prepareParagraph(
                        styled: sp, range: pRange, runSlice: runSlice, allRuns: styled.runs, preparedID: cacheID, nsString: string,
                        options: options, old: old,
                        sharedLength: max(0, min(sharedEnd, pEnd, old?.range.upperBound ?? 0) - pStart))
                }
            bytes += Self.paragraphBytes(para)
            builtParagraphs.append(para)
        }

        paragraphs = builtParagraphs
        overhang = builtParagraphs.reduce(into: GlyphOverhang()) { $0.formMax($1.overhang) }
        retainedBytes = bytes
    }

    /// Measures source code, whose lines don't wrap.
    ///
    /// - Parameters:
    ///   - code: The raw source code string.
    ///   - font: Monospaced font applied to all lines.
    ///   - lineHeight: Fixed line height in points, or `nil` to use `font.lineHeight`.
    ///   - tabInterval: Regular tab stop spacing in points, or `0` to advance one character width.
    ///   - colorSpans: Optional sorted, non-overlapping syntax-highlighting color spans in UTF-16
    ///     offsets. Out-of-order or overlapping spans are skipped.
    ///   - defaultColor: Color applied to ranges not covered by `colorSpans`.
    ///   - previous: The code before it changed, to measure only from the first line that differs.
    public convenience init(
        code: String, font: TextFont, lineHeight: CGFloat? = nil, tabInterval: CGFloat = 0,
        colorSpans: [TextColorSpan] = [], defaultColor: TextColor = .primary, previous: PreparedText? = nil
    ) {
        let characterWidth = CGFloat(FontWidthTable.table(for: font).asciiWidths[0x30])
        self.init(
            StyledText(
                code: code, font: font, tabInterval: tabInterval > 0 ? tabInterval : max(1, characterWidth),
                colorSpans: colorSpans, defaultColor: defaultColor),
            options: TextLayoutOptions(wraps: false, fixedLineHeight: lineHeight ?? font.lineHeight), previous: previous)
    }

    /// Wraps this prepared text to `width` using pre-measured segment widths.
    ///
    /// Pass a positive `expectedLineCount` hint when resizing an existing layout to pre-size the
    /// output line array. Pass `.greatestFiniteMagnitude` or `.infinity` for unconstrained width.
    public func fit(width: CGFloat, expectedLineCount: Int = 0) -> TextLayout {
        guard length > 0 else { return .empty }
        var fitter = LineFitter(prepared: self, width: width, expectedLineCount: expectedLineCount)
        for index in paragraphs.indices {
            fitter.fit(paragraphAt: index)
            if fitter.reachedLineLimit { break }
        }
        return TextLayout(
            prepared: self, availableWidth: width,
            size: CGSize(width: ceil(fitter.maxWidth), height: ceil(fitter.y)), minX: fitter.minX,
            lines: fitter.lines,
            isTruncated: fitter.isTruncated)
    }

    struct RunFonts {
        var tables: [FontWidthTable] = []
        var hasInlineDecorations = false
        var hasTabs = false
        var hasCustomShaping = false
        var hasAttachments = false
        /// The room that the attachments need.
        private var attachmentMetrics = LineFontMetrics.zero
        private var backgroundInsets: TextEdgeInsets?
        /// How far the baseline goes up and down.
        private var (raise, drop) = (CGFloat(0), CGFloat(0))
        init(_ runSlice: Range<Int>, of runs: [StyledRun]) {
            tables.reserveCapacity(runSlice.count)
            for run in runs[runSlice] {
                let s = run.style
                if let attachment = s.attachment {
                    hasAttachments = true
                    attachmentMetrics.formMax(
                        LineFontMetrics(
                            ascent: Float(attachment.ascent + s.baselineOffset), descent: Float(attachment.descent - s.baselineOffset),
                            leading: 0))
                }
                if s.backgroundColor != nil || s.isUnderlined || s.isStruck || s.linkIndex != nil || s.attachment != nil {
                    hasInlineDecorations = true
                }
                if run.tabInterval > 0 { hasTabs = true }
                if s.tracking != 0 || s.baselineOffset != 0 { hasCustomShaping = true }
                (raise, drop) = (max(raise, s.baselineOffset), max(drop, -s.baselineOffset))
                if s.backgroundColor != nil {
                    let (widest, own) = (backgroundInsets ?? .zero, s.backgroundInsets)
                    backgroundInsets = TextEdgeInsets(
                        horizontal: max(widest.horizontal, own.horizontal), vertical: max(widest.vertical, own.vertical))
                }
                tables.append(FontWidthTable.table(for: run.font))
            }
        }

        var defaultMetrics: LineFontMetrics { tables[0].baseMetrics }

        func overhang(
            hasTallGlyphs: Bool, fixedLineHeight: CGFloat?, lineMetrics: [LineFontMetrics] = []
        ) -> GlyphOverhang {
            GlyphOverhang(
                of: tables, hasTallGlyphs: hasTallGlyphs, fixedLineHeight: fixedLineHeight,
                lineMetrics: lineMetrics.reduce(into: attachmentMetrics) { $0.formMax($1) }, raise: raise, drop: drop, backgroundInsets: backgroundInsets)
        }
    }

    struct SegmentMetrics {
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

    /// The first `sharedLength` characters are as in `old`, whose measured lines are kept.
    private static func prepareParagraph(
        styled: StyledParagraph, range: Range<Int>, runSlice: Range<Int>, allRuns: [StyledRun], preparedID: UInt64,
        nsString: NSString, options: TextLayoutOptions, old: Paragraph?, sharedLength: Int
    ) -> Paragraph {
        let (pStart, pLen) = (range.lowerBound, range.count)
        let fonts = RunFonts(runSlice, of: allRuns)
        var units = [UInt16](repeating: 0, count: pLen)
        nsString.getCharacters(&units, range: NSRange(location: pStart, length: pLen))

        var nonASCIICount = 0
        var hasBiDiUnits = false
        var hasTallGlyphs = false
        var hasControlOrTab = !options.wraps || fonts.hasTabs || fonts.hasCustomShaping
        for u in units {
            if u >= 0x80 {
                nonASCIICount += 1
                if TextLayoutEngine.isBiDiCodeUnit(u) { hasBiDiUnits = true }
                if GlyphOverhang.isTall(u) { hasTallGlyphs = true }
            } else if (u < 0x20 && u != 0x0A && u != 0x0D) || u == 0x7F {
                hasControlOrTab = true
            }
        }
        let isRTL = hasBiDiUnits && TextLayoutEngine.paragraphIsRTL(nsString, startingAt: pStart)
        // Lines were measured in another way if there was no right-to-left text yet.
        let kept = old.flatMap { $0.hasBiDiUnits == hasBiDiUnits ? $0 : nil }
        // A line feed after the shared text would belong to the line before it. And a line's direction can come from any
        // text up to the next paragraph separator.
        func staysMeasured(to end: Int) -> Bool {
            end < sharedLength && (!hasBiDiUnits || TextLayoutEngine.isBiDiParagraphSeparator(units[end - 1]))
        }

        if hasControlOrTab {
            let hardLines = measureCoreTextHardLines(
                units: units, pStart: pStart, nsString: nsString, runs: allRuns,
                runSlice: runSlice, tables: fonts.tables, hasBiDi: hasBiDiUnits,
                wraps: options.wraps,
                kept: (kept?.hardLines ?? []).prefixThrough { $0.isHardBreak && staysMeasured(to: Int($0.end)) })
            return Paragraph(
                styled: styled, range: range, runSlice: runSlice, isRTL: isRTL,
                defaultMetrics: fonts.defaultMetrics, extraMetrics: [],
                content: .coreTextHardLines(hardLines),
                hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: hasBiDiUnits,
                overhang: fonts.overhang(
                    hasTallGlyphs: hasTallGlyphs, fixedLineHeight: options.fixedLineHeight,
                    lineMetrics: hardLines.map(\.metrics)))
        }

        var segs = Array((kept?.segments ?? []).prefixThrough { $0.isHardBreak && staysMeasured(to: Int($0.end)) })
        let keptEnd = segs.last.map { Int($0.end) } ?? 0
        var currentBiDiIsRTL = isRTL
        if hasBiDiUnits, keptEnd > 0 {
            currentBiDiIsRTL = TextLayoutEngine.paragraphIsRTL(nsString, startingAt: pStart + keptEnd)
            segs[segs.count - 1].nextLineIsRTL = currentBiDiIsRTL
        }
        var segmentMetrics = SegmentMetrics(defaultMetrics: fonts.defaultMetrics)
        // In the order in which the segments came, so those of the kept ones are the first.
        for metrics in kept?.extraMetrics.prefix(max(0, (segs.lazy.map(\.metricsIndex).max() ?? 0) - 1)) ?? [] {
            _ = segmentMetrics.index(of: metrics)
        }
        let primaryOpps = tokenizeRange(nsString, range: CFRange(location: pStart + keptEnd, length: pLen - keptEnd))
        var measurer = ParagraphMeasurer(
            units: units, from: keptEnd, preparedID: preparedID, text: nsString, start: pStart, runs: allRuns, runSlice: runSlice,
            tables: fonts.tables, isRTL: hasBiDiUnits ? currentBiDiIsRTL : nil, nonASCIICount: nonASCIICount,
            hasAttachments: fonts.hasAttachments)
        segs.reserveCapacity(segs.count + primaryOpps.count + 4)
        func emit(_ start: Int, _ segEnd: Int, isPrimary: Bool, isHard: Bool) {
            var segStart = start
            let visEnd = Self.visibleEnd(in: units, from: segStart, to: segEnd)
            // Lines end inside a long word, so it is measured in pieces. Core Text breaks other words, where a
            // character's width can depend on more than the ones beside it.
            if visEnd - segStart > Self.wordPieceLength, !hasBiDiUnits, units[segStart..<visEnd].allSatisfy({ $0 < 0x80 }) {
                while visEnd - segStart > Self.wordPieceLength {
                    segStart += Self.wordPieceLength
                    let piece = measurer.nextSegment(to: segStart, visibleEnd: segStart)
                    segs.append(
                        PreparedSegment(
                            end: segStart, totalWidth: piece.total, visibleWidth: piece.visible,
                            metricsIndex: segmentMetrics.index(of: piece.metrics), isPrimaryOpp: false,
                            isHardBreak: false, hasTrailingSpace: false, nextLineIsRTL: false, isInsideWord: true))
                }
            }
            let (tot, vis, m) = measurer.nextSegment(to: segEnd, visibleEnd: visEnd)
            if isHard, hasBiDiUnits, segEnd < pLen,
                TextLayoutEngine.isBiDiParagraphSeparator(units[segEnd - 1])
            {
                currentBiDiIsRTL = TextLayoutEngine.paragraphIsRTL(nsString, startingAt: pStart + segEnd)
            }
            let trailing = isHard ? [] : units[visEnd..<segEnd]
            segs.append(
                PreparedSegment(
                    end: segEnd, totalWidth: tot, visibleWidth: vis,
                    metricsIndex: segmentMetrics.index(of: m), isPrimaryOpp: isPrimary,
                    isHardBreak: isHard,
                    hasTrailingSpace: trailing.contains(where: FontWidthTable.isBreakableWhitespace),
                    nextLineIsRTL: isHard && currentBiDiIsRTL, isInsideWord: false))
        }
        var prev = keptEnd
        for opp in primaryOpps.lazy.map({ $0 + keptEnd }) where opp > prev {
            var segStart = prev
            var i = prev
            while i < opp {
                let u16 = units[i]
                // A non-breaking space needs room, unlike the spaces after it, so they are a segment of their own.
                if i > segStart, FontWidthTable.isNonBreakingSpace(units[i - 1]), FontWidthTable.isInvisibleAtLineEnd(u16) {
                    emit(segStart, i, isPrimary: false, isHard: false)
                    segStart = i
                }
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
            content: .segments(segs),
            hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: hasBiDiUnits,
            overhang: fonts.overhang(
                hasTallGlyphs: hasTallGlyphs, fixedLineHeight: options.fixedLineHeight,
                lineMetrics: segmentMetrics.extras))
    }

    static func tokenizeRange(_ text: NSString, range: CFRange) -> [Int] {
        let tok: CFStringTokenizer =
            tokenizers.checkOut() ?? CFStringTokenizerCreate(nil, text, range, kCFStringTokenizerUnitLineBreak, nil)
        defer { tokenizers.checkIn(tok) }
        CFStringTokenizerSetString(tok, text, range)
        var out: [Int] = []
        out.reserveCapacity(max(8, range.length / 5))
        while !CFStringTokenizerAdvanceToNextToken(tok).isEmpty {
            let r = CFStringTokenizerGetCurrentTokenRange(tok)
            out.append(r.location + r.length - range.location)
        }
        if out.last != range.length { out.append(range.length) }
        return out
    }

    /// How many characters of a long word are measured together.
    static let wordPieceLength = 32

    // Reusing tokenizers avoids ~0.5 ms of NL/ICU setup per prepared text on iOS.
    private final class TokenizerPool: Sendable {
        private static let capacity = 8
        private struct Idle: @unchecked Sendable { let tokenizer: CFStringTokenizer }
        private let idle = Mutex<[Idle]>([])
        func checkOut() -> CFStringTokenizer? { idle.withLock { $0.popLast() }?.tokenizer }
        func checkIn(_ tokenizer: CFStringTokenizer) {
            CFStringTokenizerSetString(tokenizer, "" as CFString, CFRange(location: 0, length: 0))
            let entry = Idle(tokenizer: tokenizer)
            idle.withLock { if $0.count < Self.capacity { $0.append(entry) } }
        }
    }
    private static let tokenizers = TokenizerPool()

    static func visibleEnd(in units: [UInt16], from start: Int, to end: Int) -> Int {
        var v = end
        while v > start, FontWidthTable.isInvisibleAtLineEnd(units[v - 1]) { v -= 1 }
        return v
    }

    /// What a paragraph takes beside its own fields: an array, whose header has 32 bytes.
    private static func paragraphBytes(_ p: Paragraph) -> Int {
        switch p.content {
        case .segments(let segments): 32 + segments.capacity * MemoryLayout<PreparedSegment>.stride
        case .coreTextHardLines(let lines): 32 + lines.capacity * MemoryLayout<CoreTextHardLine>.stride
        }
    }
}

extension Array {
    /// Up to the last element for which `isLast` holds, with it.
    fileprivate func prefixThrough(last isLast: (Element) -> Bool) -> ArraySlice<Element> {
        self[..<(lastIndex(where: isLast).map { $0 + 1 } ?? 0)]
    }
}
