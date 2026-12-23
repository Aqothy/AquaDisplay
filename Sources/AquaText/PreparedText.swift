public import CoreGraphics
import CoreText
public import Foundation
import Synchronization

/// A foreground color override for a UTF-16 range inside monospaced code text.
///
/// Pass sorted, non-overlapping spans to
/// ``PreparedText/init(code:font:lineHeight:tabInterval:colorSpans:defaultColor:)`` for syntax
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
    // bit 15 = hasTrailingSpace (when !isHardBreak) or nextLineIsRTL (when isHardBreak).
    var metricsAndFlags: UInt16

    @inline(__always) var metricsIndex: Int { Int(metricsAndFlags & 0x1FFF) }
    @inline(__always) var isPrimaryOpp: Bool { (metricsAndFlags & 0x2000) != 0 }
    @inline(__always) var isHardBreak: Bool { (metricsAndFlags & 0x4000) != 0 }
    @inline(__always) var hasTrailingSpace: Bool { (metricsAndFlags & 0xC000) == 0x8000 }
    @inline(__always) var nextLineIsRTL: Bool { (metricsAndFlags & 0xC000) == 0xC000 }

    @inline(__always)
    init(
        end: Int, totalWidth: Double, visibleWidth: Double, metricsIndex: UInt16,
        isPrimaryOpp: Bool, isHardBreak: Bool = false, hasTrailingSpace: Bool = false,
        nextLineIsRTL: Bool = false
    ) {
        self.end = UInt32(end)
        self.totalWidth = Float(totalWidth)
        self.visibleWidth = Float(visibleWidth)
        let bit15 = isHardBreak ? nextLineIsRTL : hasTrailingSpace
        metricsAndFlags =
            (metricsIndex & 0x1FFF) | (isPrimaryOpp ? 0x2000 : 0) | (isHardBreak ? 0x4000 : 0)
            | (bit15 ? 0x8000 : 0)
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

    // Packed to 24 bytes (down from 56).
    /// A pre-scanned line inside a monospaced code ``PreparedText``.
    public struct CodeLine: Equatable, Sendable {
        private let byteStart: Int32
        private let byteEnd: Int32
        private let utf16Start: Int32
        private let utf16End: Int32
        private let packedWidth: Float
        private let flags: UInt8

        /// UTF-8 byte range excluding any trailing line break.
        public var byteRange: Range<Int> { Int(byteStart)..<Int(byteEnd) }
        /// UTF-16 code unit range including any trailing line break.
        var utf16Range: Range<Int> { Int(utf16Start)..<Int(utf16End) }
        /// Visible width in points, excluding trailing spaces.
        public var width: CGFloat { CGFloat(packedWidth) }
        var isPureASCII: Bool { flags & 1 != 0 }
        var hasTabs: Bool { flags & 2 != 0 }
        var endsWithNewline: Bool { flags & 4 != 0 }

        init(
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

    struct CoreTextHardLine: Sendable {
        let start: Int32
        let end: Int32
        let visibleWidth: Float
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
        let isPureASCII: Bool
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

        @inline(__always) func metrics(of segment: PreparedSegment) -> LineFontMetrics {
            switch segment.metricsIndex {
            case 0: .zero
            case 1: defaultMetrics
            case let index: extraMetrics[index - 2]
            }
        }

        func withRunSlice(_ newRunSlice: Range<Int>) -> Paragraph {
            Paragraph(
                styled: styled, range: range, runSlice: newRunSlice, isRTL: isRTL,
                defaultMetrics: defaultMetrics, extraMetrics: extraMetrics, content: content,
                isPureASCII: isPureASCII, hasInlineDecorations: hasInlineDecorations,
                hasBiDiUnits: hasBiDiUnits, overhang: overhang)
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
    /// Pre-scanned lines when constructed via ``init(code:font:lineHeight:tabInterval:colorSpans:defaultColor:)``, or `nil` for prose.
    public let codeLines: [CodeLine]?
    let codeFontTable: FontWidthTable?
    let codeTabInterval: CGFloat
    /// The most any line's glyphs can leave their line.
    package let overhang: GlyphOverhang
    /// Approximate heap memory retained by this prepared text, in bytes.
    public let retainedBytes: Int

    public static let empty = PreparedText(StyledText(), options: TextLayoutOptions())

    /// Measures `styled` once for subsequent line fitting at any width.
    ///
    /// Pass the prior `PreparedText` as `previous` during streaming updates to reuse unchanged
    /// leading paragraphs in O(1) without re-tokenizing or re-measuring them.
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
        codeLines = nil
        codeFontTable = nil
        codeTabInterval = 0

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
                && $0.options.alignsRTLToWidth == options.alignsRTLToWidth
                && $0.codeLines == nil ? $0 : nil
        }
        let sharedPrefix =
            reusable.map { TextDiff.firstDifferingUTF16($0.text, styled.text, aUTF16Length: $0.length) }
            ?? 0

        var fontTableCache: [(font: CTFont, table: FontWidthTable)] = []
        // Width tables hold single-glyph advances, so fonts with ASCII ligatures are measured by
        // Core Text instead.
        let isPureASCII =
            options.wraps
            && !styled.runs.contains(where: {
                $0.tabInterval > 0 || $0.style.tracking != 0 || $0.style.baselineOffset != 0
                    || RunFonts.table(for: $0.font.font, cache: &fontTableCache).hasASCIILigatures
            })
            && styled.text.utf8.withContiguousStorageIfAvailable(Self.isPurePrintableASCIIOrLF) == true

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

                // Its own exit: sharing the tail below costs streaming updates 5%.
                if pIdx < oldParagraphs.count {
                    let old = oldParagraphs[pIdx]
                    if old.range == pRange, pRange.upperBound <= sharedPrefix, old.styled == sp,
                        Self.sameRuns(
                            oldRuns, old.runSlice, styled.runs, runSlice, clippedTo: pRange)
                    {
                        builtParagraphs.append(
                            old.runSlice == runSlice ? old : old.withRunSlice(runSlice))
                        bytes += Self.paragraphBytes(old)
                        continue
                    }
                }
                let para = prepareOne(sp, pRange, runSlice)
                bytes += Self.paragraphBytes(para)
                builtParagraphs.append(para)
            }
        }

        if isPureASCII {
            styled.text.utf8.withContiguousStorageIfAvailable { bytes in
                buildAll { sp, pRange, runSlice in
                    Self.preparePureASCIIParagraph(
                        styled: sp, range: pRange, runSlice: runSlice, allRuns: styled.runs,
                        units: .init(rebasing: bytes[pRange]),
                        fonts: RunFonts(runSlice, of: styled.runs, cache: &fontTableCache),
                        fixedLineHeight: options.fixedLineHeight)
                }
            }
        } else {
            var fullNS: NSString? =
                reusable != nil && styled.length > 4096 ? nil : (styled.text as NSString)
            var reusableTokenizer: CFStringTokenizer?
            var trailingCursor: (utf16: Int, byte: Int)?
            buildAll { sp, pRange, runSlice in
                // On streaming appends into a large non-ASCII document, stepping backwards from
                // `endIndex` once and then advancing forward avoids bridging the entire string to
                // `NSString` (which rebuilds Swift's `_StringBreadcrumbs` from byte 0) while
                // keeping multi-paragraph appends O(K) instead of O(K^2).
                if fullNS == nil, styled.length - pRange.lowerBound < pRange.lowerBound,
                    let para = Self.prepareTrailingParagraphFromUTF8(
                        styled: sp, range: pRange, runSlice: runSlice, allRuns: styled.runs,
                        text: styled.text, textLength: styled.length, options: options,
                        reusableTokenizer: &reusableTokenizer, fontTableCache: &fontTableCache,
                        trailingCursor: &trailingCursor)
                {
                    return para
                }
                let ns: NSString
                if let existing = fullNS {
                    ns = existing
                } else {
                    let bridged = styled.text as NSString
                    fullNS = bridged
                    ns = bridged
                }
                return Self.prepareParagraph(
                    styled: sp, range: pRange, runSlice: runSlice, allRuns: styled.runs,
                    nsString: ns, options: options,
                    reusableTokenizer: &reusableTokenizer, fontTableCache: &fontTableCache)
            }
            if let reusableTokenizer { Self.tokenizers.checkIn(reusableTokenizer) }
        }

        paragraphs = builtParagraphs
        overhang = builtParagraphs.reduce(into: GlyphOverhang()) { $0.formMax($1.overhang) }
        retainedBytes = bytes
    }

    /// Measures non-wrapping source code using a fast SIMD UTF-8 line scanner.
    ///
    /// Lines never wrap (`options.wraps == false`). Pure-ASCII lines with uniform font advance
    /// bypass Core Text completely during measurement and hit-testing.
    ///
    /// - Parameters:
    ///   - code: The raw source code string.
    ///   - font: Monospaced font applied to all lines.
    ///   - lineHeight: Fixed line height in points, or `nil` to use `font.lineHeight`.
    ///   - tabInterval: Regular tab stop spacing in points, or `0` to advance one character width.
    ///   - colorSpans: Optional sorted, non-overlapping syntax-highlighting color spans in UTF-16
    ///     offsets. Out-of-order or overlapping spans are skipped.
    ///   - defaultColor: Color applied to ranges not covered by `colorSpans`.
    public init(
        code: String,
        font: TextFont,
        lineHeight: CGFloat? = nil,
        tabInterval: CGFloat = 0,
        colorSpans: [TextColorSpan] = [],
        defaultColor: TextColor = .primary
    ) {
        let table = FontWidthTable.table(for: font)
        let effectiveTabInterval =
            tabInterval > 0
            ? tabInterval
            : (table.uniformASCIIAdvance > 0
                ? table.uniformASCIIAdvance : max(1, CGFloat(table.asciiWidths[0x30])))
        let scanned = Self.scanCodeLines(code: code, table: table, tabInterval: effectiveTabInterval)
        let runTabInterval =
            tabInterval > 0 || scanned.lines.contains(where: \.hasTabs) ? effectiveTabInterval : 0
        var runs: [StyledRun] = []
        let total = code.utf16.count
        var cursor = 0
        func appendRun(to end: Int, color: TextColor = defaultColor) {
            guard end > cursor else { return }
            runs.append(
                .init(
                    range: cursor..<end, font: font, style: TextRunStyle(color: color),
                    tabInterval: runTabInterval))
            cursor = end
        }
        for span in colorSpans
        where span.range.lowerBound >= cursor && span.range.upperBound <= total {
            appendRun(to: span.range.lowerBound)
            appendRun(to: span.range.upperBound, color: span.color)
        }
        appendRun(to: total)

        text = scanned.text
        length = total
        self.runs = runs
        links = []
        options = TextLayoutOptions(
            lineSpacing: 0, wraps: false, fixedLineHeight: lineHeight ?? font.lineHeight)
        codeFontTable = table
        codeTabInterval = effectiveTabInterval
        overhang = GlyphOverhang(
            of: [table], hasTallGlyphs: scanned.hasTallGlyphs, fixedLineHeight: options.fixedLineHeight)
        paragraphs = [
            Paragraph(
                styled: StyledParagraph(start: 0), range: 0..<total, runSlice: runs.indices,
                isRTL: false,
                defaultMetrics: table.baseMetrics, extraMetrics: [], content: .segments([]),
                isPureASCII: false,
                hasInlineDecorations: false, hasBiDiUnits: scanned.hasBiDi, overhang: overhang)
        ]
        codeLines = scanned.lines
        retainedBytes =
            256 + code.utf8.count
            + scanned.lines.capacity * MemoryLayout<CodeLine>.stride
            + runs.capacity * MemoryLayout<StyledRun>.stride
    }

    /// Wraps this prepared text to `width` using pre-measured segment widths.
    ///
    /// Pass a positive `expectedLineCount` hint when resizing an existing layout to pre-size the
    /// output line array. Pass `.greatestFiniteMagnitude` or `.infinity` for unconstrained width.
    public func fit(width: CGFloat, expectedLineCount: Int = 0) -> TextLayout {
        guard length > 0 else { return .empty }
        if let codeLines, let codeFontTable {
            return fitCode(codeLines, table: codeFontTable, width: width)
        }
        var fitter = LineFitter(prepared: self, width: width, expectedLineCount: expectedLineCount)
        for index in paragraphs.indices {
            fitter.fit(paragraphAt: index)
            if fitter.reachedLineLimit { break }
        }
        return TextLayout(
            prepared: self, availableWidth: width,
            size: CGSize(width: ceil(fitter.maxWidth), height: ceil(fitter.y)),
            lines: fitter.lines,
            isTruncated: fitter.isTruncated)
    }

    struct RunFonts {
        var tables: [FontWidthTable] = []
        var hasInlineDecorations = false
        var hasTabs = false
        var hasCustomShaping = false
        private var backgroundInset: CGFloat = 0
        /// How far the baseline goes up and down.
        private var (raise, drop) = (CGFloat(0), CGFloat(0))
        init(
            _ runSlice: Range<Int>, of runs: [StyledRun],
            cache: inout [(font: CTFont, table: FontWidthTable)]
        ) {
            tables.reserveCapacity(runSlice.count)
            for run in runs[runSlice] {
                let s = run.style
                if s.backgroundColor != nil || s.isUnderlined || s.isStruck || s.linkIndex != nil {
                    hasInlineDecorations = true
                }
                if run.tabInterval > 0 { hasTabs = true }
                if s.tracking != 0 || s.baselineOffset != 0 { hasCustomShaping = true }
                (raise, drop) = (max(raise, s.baselineOffset), max(drop, -s.baselineOffset))
                if s.backgroundColor != nil { backgroundInset = max(backgroundInset, s.backgroundInsets.vertical) }
                tables.append(Self.table(for: run.font.font, cache: &cache))
            }
        }

        static func table(
            for font: CTFont, cache: inout [(font: CTFont, table: FontWidthTable)]
        ) -> FontWidthTable {
            for i in cache.indices {
                if cache[i].font === font || CFEqual(cache[i].font, font) {
                    return cache[i].table
                }
            }
            let table = FontWidthTable.table(for: font)
            cache.append((font, table))
            return table
        }
        var defaultMetrics: LineFontMetrics { tables[0].baseMetrics }

        func overhang(
            hasTallGlyphs: Bool, fixedLineHeight: CGFloat?, lineMetrics: [LineFontMetrics] = []
        ) -> GlyphOverhang {
            GlyphOverhang(
                of: tables, hasTallGlyphs: hasTallGlyphs, fixedLineHeight: fixedLineHeight,
                lineMetrics: lineMetrics, raise: raise, drop: drop, backgroundInset: backgroundInset)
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

    private static func prepareTrailingParagraphFromUTF8(
        styled: StyledParagraph, range: Range<Int>, runSlice: Range<Int>, allRuns: [StyledRun],
        text: String, textLength: Int, options: TextLayoutOptions,
        reusableTokenizer: inout CFStringTokenizer?,
        fontTableCache: inout [(font: CTFont, table: FontWidthTable)],
        trailingCursor: inout (utf16: Int, byte: Int)?
    ) -> Paragraph? {
        let result = text.utf8.withContiguousStorageIfAvailable { bytes -> Paragraph? in
            func advanceForward(from start: (utf16: Int, byte: Int), to targetUTF16: Int) -> Int? {
                var idx = start.byte
                var u16 = start.utf16
                while u16 < targetUTF16, idx < bytes.count {
                    let b = bytes[idx]
                    if b < 0x80 {
                        u16 += 1
                        idx += 1
                    } else if b >= 0xF0 {
                        u16 += 2
                        idx += 4
                    } else if b >= 0xE0 {
                        u16 += 1
                        idx += 3
                    } else {
                        u16 += 1
                        idx += 2
                    }
                }
                return u16 == targetUTF16 && idx <= bytes.count ? idx : nil
            }
            func walkBackward(utf16FromEnd: Int) -> Int? {
                var idx = bytes.count
                var rem = utf16FromEnd
                while rem > 0, idx > 0 {
                    idx -= 1
                    let b = bytes[idx]
                    if b < 0x80 {
                        rem -= 1
                    } else if b >= 0xF0 {
                        rem -= 2
                    } else if b >= 0xC0 {
                        rem -= 1
                    }
                }
                return rem == 0 ? idx : nil
            }
            let byteStart: Int
            if let cursor = trailingCursor, cursor.utf16 <= range.lowerBound,
                let pos = advanceForward(from: cursor, to: range.lowerBound)
            {
                byteStart = pos
            } else if let pos = walkBackward(utf16FromEnd: textLength - range.lowerBound) {
                byteStart = pos
            } else {
                return nil
            }
            guard
                let byteEnd = advanceForward(
                    from: (range.lowerBound, byteStart), to: range.upperBound),
                byteStart <= byteEnd
            else { return nil }
            trailingCursor = (range.upperBound, byteEnd)
            let slice = UnsafeBufferPointer(rebasing: bytes[byteStart..<byteEnd])
            let fonts = RunFonts(runSlice, of: allRuns, cache: &fontTableCache)
            if options.wraps, !fonts.hasTabs, !fonts.hasCustomShaping,
                !fonts.tables.contains(where: \.hasASCIILigatures),
                isPurePrintableASCIIOrLF(slice)
            {
                return preparePureASCIIParagraph(
                    styled: styled, range: range, runSlice: runSlice, allRuns: allRuns,
                    units: slice, fonts: fonts, fixedLineHeight: options.fixedLineHeight)
            }
            let pStart = range.lowerBound
            let pLen = range.count
            let localRuns = allRuns[runSlice].map { r in
                StyledRun(
                    range: max(0, r.range.lowerBound - pStart)..<min(pLen, r.range.upperBound - pStart),
                    font: r.font, style: r.style, tabInterval: r.tabInterval)
            }
            let localNS = String(decoding: slice, as: UTF8.self) as NSString
            let local = prepareParagraph(
                styled: styled, range: 0..<pLen, runSlice: localRuns.indices, allRuns: localRuns,
                nsString: localNS, options: options,
                reusableTokenizer: &reusableTokenizer, fontTableCache: &fontTableCache)
            return Paragraph(
                styled: local.styled, range: range, runSlice: runSlice, isRTL: local.isRTL,
                defaultMetrics: local.defaultMetrics, extraMetrics: local.extraMetrics,
                content: local.content, isPureASCII: local.isPureASCII,
                hasInlineDecorations: local.hasInlineDecorations, hasBiDiUnits: local.hasBiDiUnits,
                overhang: local.overhang)
        }
        return result.flatMap { $0 }
    }

    private static func prepareParagraph(
        styled: StyledParagraph, range: Range<Int>, runSlice: Range<Int>, allRuns: [StyledRun],
        nsString: NSString, options: TextLayoutOptions,
        reusableTokenizer: inout CFStringTokenizer?,
        fontTableCache: inout [(font: CTFont, table: FontWidthTable)]
    ) -> Paragraph {
        let (pStart, pLen) = (range.lowerBound, range.count)
        let fonts = RunFonts(runSlice, of: allRuns, cache: &fontTableCache)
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

        if hasControlOrTab {
            let hardLines = measureCoreTextHardLines(
                units: units, pStart: pStart, nsString: nsString, runs: allRuns,
                runSlice: runSlice, tables: fonts.tables, hasBiDi: hasBiDiUnits,
                wraps: options.wraps)
            return Paragraph(
                styled: styled, range: range, runSlice: runSlice, isRTL: isRTL,
                defaultMetrics: fonts.defaultMetrics, extraMetrics: [],
                content: .coreTextHardLines(hardLines), isPureASCII: false,
                hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: hasBiDiUnits,
                overhang: fonts.overhang(
                    hasTallGlyphs: hasTallGlyphs, fixedLineHeight: options.fixedLineHeight,
                    lineMetrics: hardLines.map(\.metrics)))
        }
        if nonASCIICount == 0, !fonts.tables.contains(where: \.hasASCIILigatures) {
            return units.withUnsafeBufferPointer {
                preparePureASCIIParagraph(
                    styled: styled, range: range, runSlice: runSlice, allRuns: allRuns,
                    units: $0, fonts: fonts, fixedLineHeight: options.fixedLineHeight)
            }
        }

        let primaryOpps = tokenizeRange(
            nsString, range: CFRange(location: pStart, length: pLen), reusable: &reusableTokenizer)
        var measurer = ParagraphMeasurer(
            units: units, text: nsString, start: pStart, runs: allRuns, runSlice: runSlice,
            tables: fonts.tables)
        measurer.measure(hasBiDi: hasBiDiUnits, nonASCIICount: nonASCIICount)
        let (unitW, unitMetrics) = (measurer.widths, measurer.metrics)

        var segmentMetrics = SegmentMetrics(defaultMetrics: fonts.defaultMetrics)
        var segs: [PreparedSegment] = []
        segs.reserveCapacity(primaryOpps.count + 4)
        var currentBiDiIsRTL = isRTL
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
            if isHard, hasBiDiUnits, segEnd < pLen,
                TextLayoutEngine.isBiDiParagraphSeparator(units[segEnd - 1])
            {
                currentBiDiIsRTL = TextLayoutEngine.paragraphIsRTL(nsString, startingAt: pStart + segEnd)
            }
            var hasTrailingSpace = false
            if !isHard && visEnd < segEnd {
                var sawBreakable = false
                var sawNonBreakable = false
                for i in visEnd..<segEnd {
                    let u = units[i]
                    if u == 0xA0 || u == 0x202F {
                        sawNonBreakable = true
                        break
                    }
                    if FontWidthTable.isBreakableWhitespace(u) { sawBreakable = true }
                }
                hasTrailingSpace = sawBreakable && !sawNonBreakable
            }
            segs.append(
                PreparedSegment(
                    end: segEnd, totalWidth: tot, visibleWidth: vis,
                    metricsIndex: segmentMetrics.index(of: m), isPrimaryOpp: isPrimary,
                    isHardBreak: isHard,
                    hasTrailingSpace: hasTrailingSpace,
                    nextLineIsRTL: isHard && currentBiDiIsRTL))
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
            hasInlineDecorations: fonts.hasInlineDecorations, hasBiDiUnits: hasBiDiUnits,
            overhang: fonts.overhang(
                hasTallGlyphs: hasTallGlyphs, fixedLineHeight: options.fixedLineHeight,
                lineMetrics: segmentMetrics.extras))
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

    private static func paragraphBytes(_ p: Paragraph) -> Int {
        switch p.content {
        case .segments(let segments):
            segments.capacity * MemoryLayout<PreparedSegment>.stride + 128
        case .coreTextHardLines(let lines):
            lines.capacity * MemoryLayout<CoreTextHardLine>.stride + 128
        }
    }
}
