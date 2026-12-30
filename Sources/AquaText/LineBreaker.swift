import CoreGraphics
import CoreText
import Foundation

/// Breaks a text into lines as Core Text does, and sets them below each other.
struct LineBreaker {
    /// How many characters are shaped at once. It only changes how long that takes, as Core Text goes through all of them for
    /// each line.
    private static let pieceLength = 2_048

    /// Without this, Core Text can end lines too early in text of more than 10,240 characters.
    private static var typesetterOptions: CFDictionary { [kCTTypesetterOptionAllowUnboundedLayout: true] as CFDictionary }

    private let prepared: PreparedText
    private let options: TextLayoutOptions
    private let string: NSString
    private let width: CGFloat
    private var buffer = CFStringInlineBuffer()
    private var paragraphIndex = 0
    private var isFull = false
    private(set) var lines: [TextLine]
    private(set) var isTruncated = false
    /// The most of any line.
    private(set) var overhang: GlyphOverhang

    /// Goes on after `lines`, which have `overhang`.
    init(_ prepared: PreparedText, width: CGFloat, after lines: [TextLine], overhang: GlyphOverhang) {
        self.prepared = prepared
        self.width = width
        self.lines = lines
        self.overhang = overhang
        options = prepared.options
        string = prepared.text as NSString
        CFStringInitInlineBuffer(string, &buffer, CFRange(location: 0, length: string.length))
    }

    mutating func addLines() {
        let start = lines.last?.range.upperBound ?? 0
        for (index, paragraph) in prepared.paragraphs.enumerated() where paragraph.range.upperBound > start {
            paragraphIndex = index
            var range = max(start, paragraph.range.lowerBound)..<paragraph.range.upperBound
            // Each by itself, as in Core Text the text before it can change where its lines end.
            while !range.isEmpty, !isFull {
                let end = LineShaper.paragraph(around: range.lowerBound..<range.lowerBound, in: string).upperBound
                let part = range.clamped(to: range.lowerBound..<end)
                addLines(
                    of: part, isRTL: paragraph.hasBiDiUnits ? TextLayoutEngine.paragraphIsRTL(string, startingAt: part.lowerBound) : nil)
                range = part.upperBound..<range.upperBound
            }
        }
    }

    private var paragraph: PreparedText.Paragraph { prepared.paragraphs[paragraphIndex] }

    private func indent(at start: Int) -> CGFloat {
        start == paragraph.range.lowerBound ? paragraph.styled.firstLineIndent : paragraph.styled.headIndent
    }

    private func room(at start: Int) -> CGFloat { max(1, width - indent(at: start)) }

    /// `isRTL` is the direction of all of `range`, or `nil` if no text in it runs from right to left.
    private mutating func addLines(of range: Range<Int>, isRTL: Bool?) {
        // Letters depend on those before them, so each piece starts with the last line.
        var (start, context, length) = (range.lowerBound, range.lowerBound, Self.pieceLength)
        while start < range.upperBound, !isFull {
            if isRTL == nil, let line = monospacedLine(from: start, in: range) {
                add(line.range, line.size, isRTL: false)
                start = line.range.upperBound
                context = start
                continue
            }
            var end = range.upperBound
            if start + length < end { end = max(start + 1, TextLayoutEngine.clusterRange(in: string, at: start + length).location) }
            let text = StyledText.attributedSlice(
                of: string, range: context..<end, runs: prepared.runs,
                baseWritingDirection: isRTL.map { $0 ? .rightToLeft : .leftToRight })
            let typesetter =
                CTTypesetterCreateWithAttributedStringAndOptions(text, Self.typesetterOptions)
                ?? CTTypesetterCreateWithAttributedString(text)
            var ends: [Int] = []
            var next = start
            while next < end {
                let room = options.wraps ? room(at: next) : .greatestFiniteMagnitude
                next += max(1, CTTypesetterSuggestLineBreak(typesetter, next - context, room))
                next = adjusted(next, from: ends.last ?? start, limit: end)
                ends.append(next)
            }
            if end < range.upperBound {
                // The text after the cut can change where the last line ends, and the one before it.
                ends.removeLast(min(2, ends.count))
                guard !ends.isEmpty else {
                    length *= 2
                    continue
                }
            }
            let origin = context
            for end in ends where !isFull {
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start - origin, length: end - start))
                add(start..<end, LineSize(of: line, isRTL: isRTL ?? false), isRTL: isRTL ?? false)
                (start, context) = (end, endsLine(end) ? end : start)
            }
            length = Self.pieceLength
        }
    }

    /// Where the line from `start` ends that Core Text ends at `end`.
    private mutating func adjusted(_ end: Int, from start: Int, limit: Int) -> Int {
        // It can part a return from its line feed.
        if endsLine(end) { return end < limit && unit(at: end - 1) == 0x0D && unit(at: end) == 0x0A ? end + 1 : end }
        // It moves a rest of the text line that shows nothing to a line of its own, which would be blank.
        var rest = end
        while rest < limit {
            guard FontTable.isInvisibleAtLineEnd(unit(at: rest)) else { return beforeNoBreakSpaces(end, from: start) }
            rest += 1
            if endsLine(rest) { return adjusted(rest, from: start, limit: limit) }
        }
        return rest
    }

    /// On a line that is full at a space, Core Text leaves a no-break space that follows. Apple's text views start the next
    /// line with it.
    private mutating func beforeNoBreakSpaces(_ end: Int, from start: Int) -> Int {
        var first = end
        while first > start, [0xA0, 0x202F].contains(unit(at: first - 1)) { first -= 1 }
        return first > start && unit(at: first - 1) == 0x20 ? first : end
    }

    private mutating func unit(at offset: Int) -> UInt16 { CFStringGetCharacterFromInlineBuffer(&buffer, offset) }

    private mutating func endsLine(_ offset: Int) -> Bool { TextLayoutEngine.endsLine(unit(at: offset - 1)) }

    /// The text line from `start` if it fits and all its letters are equally wide, which takes no shaping.
    private mutating func monospacedLine(
        from start: Int, in range: Range<Int>
    ) -> (range: Range<Int>, size: LineSize, columnWidth: CGFloat)? {
        let runs = prepared.runs
        var index = StyledRun.firstIndex(endingAfter: start, in: runs)
        let columnWidth = FontTable.table(for: runs[index].font).columnWidth
        guard columnWidth > 0 else { return nil }
        let columns = options.wraps ? Int(min(room(at: start) / columnWidth, CGFloat(range.count))) : range.count
        var (metrics, ink, offset, visibleEnd, isAtEnd) = (LineFontMetrics.zero, CGRect.null, start, start, false)
        while offset < range.upperBound, !isAtEnd {
            let run = runs[index]
            let font = FontTable.table(for: run.font)
            guard font.columnWidth == columnWidth, run.style.attachment == nil, run.style.tracking == 0, run.style.baselineOffset == 0
            else { return nil }
            metrics.formMax(font.metrics)
            ink = ink.union(font.letterInk)
            while offset < min(range.upperBound, run.range.upperBound), !isAtEnd {
                let unit = unit(at: offset)
                offset += 1
                isAtEnd = TextLayoutEngine.endsLine(unit)
                guard isAtEnd || (0x20..<0x7F).contains(unit) else { return nil }
                if !isAtEnd, unit > 0x20 { visibleEnd = offset }
                if visibleEnd - start > columns { return nil }
            }
            index += 1
        }
        let end = isAtEnd ? adjusted(offset, from: start, limit: range.upperBound) : offset
        let width = CGFloat(visibleEnd - start) * columnWidth
        ink.size.width += max(0, width - columnWidth)
        return (start..<end, LineSize(width: width, metrics: metrics, ink: ink), columnWidth)
    }

    private mutating func add(_ range: Range<Int>, _ size: LineSize, isRTL: Bool) {
        var (range, size) = (range, size)
        let styled = paragraph.styled
        let (isFirst, isFinite) = (range.lowerBound == paragraph.range.lowerBound, TextLayoutEngine.hasFiniteWidth(width))
        let (indent, room) = (indent(at: range.lowerBound), isFinite ? room(at: range.lowerBound) : width)
        var isCut = false
        if lines.count + 1 == options.maximumNumberOfLines {
            isFull = true
            isCut = range.upperBound < prepared.length || !options.wraps && isFinite && size.width > room
        }
        if isCut {
            let line: CTLine
            let shown = size.width > room ? Int(CGFloat(range.count) * room / size.width) : range.count
            (line, range) = truncatedLine(from: range.lowerBound, showing: shown, room: room, isRTL: isRTL)
            let metrics = size.metrics
            size = LineSize(of: line, isRTL: isRTL)
            if size.metrics.isZero { size.metrics = metrics }
            isTruncated = true
        }
        let isJustified =
            styled.alignment == .justified && isFinite && !isCut && !endsLine(range.upperBound)
            && range.upperBound < paragraph.range.upperBound && size.width > 0 && size.width < room
        let width = isJustified ? room : size.width
        let x = TextLayoutEngine.lineOriginX(
            indent: indent, lineWidth: width, availableWidth: self.width,
            isRTL: isRTL && options.wraps && options.alignsRTLToWidth, wraps: options.wraps, alignment: styled.alignment)

        let gap = lines.isEmpty ? 0 : (options.fixedLineHeight == nil ? options.lineSpacing : 0) + (isFirst ? styled.spacingBefore : 0)
        let top = (lines.last?.bottom ?? 0) + gap
        let height = options.fixedLineHeight ?? size.metrics.lineHeight
        let (ascent, descent) = (CGFloat(size.metrics.ascent), CGFloat(size.metrics.descent))
        let baseline = top + (options.fixedLineHeight.map { ($0 - ascent - descent) / 2 } ?? 0) + ascent
        let insets = paragraph.backgroundInsets
        let painted = CGRect(x: 0, y: -descent, width: size.width, height: ascent + descent)
            .insetBy(dx: -insets.width, dy: -insets.height).union(size.ink)
        overhang.formMax(
            above: painted.maxY - (baseline - top), below: -painted.minY - (top + height - baseline),
            sides: max(-painted.minX, painted.maxX - size.width))
        // For long lines of code. Lines that wrap are short.
        let columnWidth = options.wraps || isCut ? 0 : monospacedLine(from: range.lowerBound, in: range)?.columnWidth ?? 0
        lines.append(
            TextLine(
                top: top, baseline: baseline, height: height, x: x, width: width, range: range,
                paragraphIndex: paragraphIndex, gapAbove: gap, isParagraphStart: isFirst,
                endsWithNewline: !isCut && endsLine(range.upperBound), hasInlineDecorations: paragraph.hasInlineDecorations,
                columnWidth: columnWidth, bidiIsRTL: isRTL, isTruncated: isCut, isJustified: isJustified))
    }

    /// The text line from `start` cut to `room`, where about `count` characters fit. More than twice as many are only shaped
    /// if the line isn't full.
    private func truncatedLine(
        from start: Int, showing count: Int, room: CGFloat, isRTL: Bool
    ) -> (line: CTLine, range: Range<Int>) {
        let limit = paragraph.range.upperBound
        var length = 2 * max(1, count)
        while true {
            var end = start
            while end < min(limit, start + length), !TextLayoutEngine.endsLine(string.character(at: end)) { end += 1 }
            let isWhole = end == limit || TextLayoutEngine.endsLine(string.character(at: end))
            if !isWhole { end = max(start + 1, TextLayoutEngine.clusterRange(in: string, at: end).location) }
            let (line, _, isFilled) = TextLayoutEngine.truncatedCTLine(
                for: prepared, range: start..<end, availableWidth: room,
                baseWritingDirection: paragraph.hasBiDiUnits ? (isRTL ? .rightToLeft : .leftToRight) : nil, colors: nil,
                includeStyleIndex: false)
            if isFilled || isWhole { return (line, start..<end) }
            length *= 2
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

/// What a line of text measures.
private struct LineSize {
    var width: CGFloat
    var metrics: LineFontMetrics
    /// What its glyphs paint, from the left end of its text on the baseline.
    var ink: CGRect

    init(width: CGFloat, metrics: LineFontMetrics, ink: CGRect) {
        (self.width, self.metrics, self.ink) = (width, metrics, ink)
    }

    init(of line: CTLine, isRTL: Bool) {
        width = CGFloat(LineBreaker.visibleWidth(of: line, isRTL: isRTL))
        metrics = LineBreaker.metrics(of: line)
        ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        // From right to left, the spaces at the end of the line come first.
        if isRTL { ink = ink.offsetBy(dx: width - CTLineGetTypographicBounds(line, nil, nil, nil), dy: 0) }
    }
}
