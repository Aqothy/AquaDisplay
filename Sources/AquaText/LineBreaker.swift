import CoreGraphics
import CoreText
import Foundation

/// Breaks a text into lines as Core Text does, and sets them below each other.
struct LineBreaker {
    /// How many characters are shaped at once. It only changes how long that takes, as Core Text goes through all of them for
    /// each line.
    private static let pieceLength = 2_048

    /// How many characters after a place in a word can change whether a line can end there.
    private static let wordContext = 16

    /// How much wider than its room Core Text lets a line be, in points, as sums are rounded.
    fileprivate static let tolerance: CGFloat = 0.0002

    /// Without this, Core Text can end lines too early in text of more than 10,240 characters.
    private static var typesetterOptions: CFDictionary { [kCTTypesetterOptionAllowUnboundedLayout: true] as CFDictionary }

    private let prepared: PreparedText
    private let options: TextLayoutOptions
    private let units: [UInt16]
    private let string: NSString
    private let width: CGFloat
    private var tokenizer: CFStringTokenizer?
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
        // Swift's strings take long to find a character by its offset if any isn't ASCII.
        units = Array(prepared.text.utf16)
        string = NSString(characters: units, length: units.count)
    }

    mutating func addLines() {
        let start = lines.last?.range.upperBound ?? 0
        for (index, paragraph) in prepared.paragraphs.enumerated() where paragraph.range.upperBound > start {
            paragraphIndex = index
            var range = max(start, paragraph.range.lowerBound)..<paragraph.range.upperBound
            // Each by itself, as in Core Text the text before it can change where its lines end.
            while !range.isEmpty, !isFull {
                let last = units[range].firstIndex(where: TextLayoutEngine.isBiDiParagraphSeparator) ?? range.upperBound - 1
                let part = range.lowerBound..<adjusted(last + 1, from: range.lowerBound, limit: range.upperBound)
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
            if isRTL == nil, let line = lineOfLetters(from: start, in: range) {
                add(start..<line.end, line.size, isRTL: false)
                (start, context) = (line.end, endsLine(line.end) ? line.end : start)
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
    private func adjusted(_ end: Int, from start: Int, limit: Int) -> Int {
        // It can part a return from its line feed.
        if endsLine(end) { return end < limit && units[end - 1] == 0x0D && units[end] == 0x0A ? end + 1 : end }
        // It moves a rest of the text line that shows nothing to a line of its own, which would be blank.
        var rest = end
        while rest < limit {
            guard FontTable.isInvisibleAtLineEnd(units[rest]) else { return beforeNoBreakSpaces(end, from: start) }
            rest += 1
            if endsLine(rest) { return adjusted(rest, from: start, limit: limit) }
        }
        return rest
    }

    /// On a line that is full at a space, Core Text leaves a no-break space that follows. Apple's text views start the next
    /// line with it.
    private func beforeNoBreakSpaces(_ end: Int, from start: Int) -> Int {
        var first = end
        while first > start, [0xA0, 0x202F].contains(units[first - 1]) { first -= 1 }
        return first > start && units[first - 1] == 0x20 ? first : end
    }

    private func endsLine(_ offset: Int) -> Bool { TextLayoutEngine.endsLine(units[offset - 1]) }

    /// The line from `start`, if adding up its letters tells where it ends. Core Text adds them up too, but takes long to find
    /// out how wide each is.
    private mutating func lineOfLetters(from start: Int, in range: Range<Int>) -> (end: Int, size: LineSize)? {
        // In the middle of a word, a letter that depends on the one before it, as after a raised colon, is another one at the
        // start of a line.
        let table = FontTable.table(for: prepared.runs[StyledRun.firstIndex(endingAfter: start, in: prepared.runs)].font)
        guard start == range.lowerBound || units[start - 1] == 0x20
                || table.isLetter(units[start]) && (table.isLetter(units[start - 1]) || units[start - 1] >= 0x7F),
            let (line, word) = addUp(start..<range.upperBound, room: options.wraps ? room(at: start) : .infinity),
            line.end > start
        else { return nil }
        if line.end == range.upperBound || endsLine(line.end) {
            return (endsLine(line.end) ? adjusted(line.end, from: start, limit: range.upperBound) : line.end, line.size)
        }
        guard var end = lineEnd(from: start, before: line.end, in: range) else { return nil }
        // A word wider than the line is parted between any two letters.
        if end == start { return units[line.end - 1] < 0x7F && units[line.end] < 0x7F ? line : nil }
        end = adjusted(end, from: start, limit: range.upperBound)
        return end == word.start ? word : addUp(start..<end, room: .infinity).map { (end, $0.line.size) }
    }

    /// Where the line from `start` ends if the character at `offset` doesn't fit: after it if that is a space, or else at the
    /// last place where Apple's tokenizer ends lines. Returns `nil` if only Core Text can tell.
    private mutating func lineEnd(from start: Int, before offset: Int, in range: Range<Int>) -> Int? {
        var end = offset
        while end < range.upperBound, units[end] == 0x20 { end += 1 }
        // Others may go with the spaces.
        if end > offset { return end < range.upperBound && FontTable.isInvisibleAtLineEnd(units[end]) && !endsLine(end + 1) ? nil : end }
        // With the letter before it, as a hyphen inside a word isn't like one that begins it.
        let first = max(range.lowerBound, start - 1)
        let line = CFRange(location: first, length: min(range.upperBound, offset + Self.wordContext) - first)
        if let tokenizer { CFStringTokenizerSetString(tokenizer, string, line) } else {
            tokenizer = CFStringTokenizerCreate(nil, string, line, kCFStringTokenizerUnitLineBreak, nil)
        }
        CFStringTokenizerGoToTokenAtIndex(tokenizer, offset)
        return max(start, CFStringTokenizerGetCurrentTokenRange(tokenizer).location)
    }

    /// Adds up the letters in `range` until a line break, or one that doesn't fit into `room`. `word` is the last one, and what
    /// comes before it. Returns `nil` if only Core Text can tell.
    private func addUp(
        _ range: Range<Int>, room: CGFloat
    ) -> (line: (end: Int, size: LineSize), word: (start: Int, size: LineSize))? {
        var (size, offset) = (LineSize(), range.lowerBound)
        var word = (start: offset, size: size)
        var runIndex = StyledRun.firstIndex(endingAfter: offset, in: prepared.runs)
        while offset < range.upperBound {
            let run = prepared.runs[runIndex]
            let table = FontTable.table(for: run.font)
            guard let pairs = table.pairs, run.style.tracking == 0, run.style.baselineOffset == 0 else { return nil }
            let (end, afterRun) = (min(range.upperBound, run.range.upperBound), unitAfterRun(runIndex))
            var hasLetters = false
            while offset < end {
                let unit = units[offset]
                let next = offset + 1 < run.range.upperBound ? units[offset + 1] : afterRun
                let isLineBreak = TextLayoutEngine.endsLine(unit)
                var advance = isLineBreak ? 0 : pairs[unit, next]
                if advance == nil, table.isLetter(unit) {
                    advance = piece(at: offset + 1, limit: .max)?.advances[0]
                    guard advance != nil else { return nil }
                }
                if let advance {
                    guard size.add(advance, isSpace: isLineBreak || unit == 0x20, room: room) else { return ((offset, size), word) }
                    if !hasLetters { size.add(table) }
                    hasLetters = true
                    offset += 1
                    if unit == 0x20 { word = (offset, size) }
                    if isLineBreak { return ((offset, size), word) }
                    continue
                }
                if let attachment = run.style.attachment {
                    guard size.add(attachment, room: room) else { return ((offset, size), word) }
                    offset += 1
                    continue
                }
                guard let piece = piece(at: offset, limit: range.upperBound) else { return nil }
                let start = size.fullWidth
                for index in piece.range where offset < end {
                    guard size.add(piece.advances[index], isSpace: units[offset] == 0x20, room: room) else {
                        return ((offset, size), word)
                    }
                    if index == piece.range.lowerBound { size.add(piece, at: start) }
                    offset += 1
                }
            }
            runIndex += 1
        }
        return ((offset, size), word)
    }

    /// The character that follows a run, or 0 if it is in another font, which leaves the letters before it as they are.
    private func unitAfterRun(_ index: Int) -> UInt16 {
        guard index + 1 < prepared.runs.count, isOneFont(index, index + 1) else { return 0 }
        return units[prepared.runs[index + 1].range.lowerBound]
    }

    private func isOneFont(_ index: Int, _ other: Int) -> Bool {
        let (run, other) = (prepared.runs[index], prepared.runs[other])
        return run.style.attachment == nil && other.style.attachment == nil
            && FontTable.table(for: run.font) === FontTable.table(for: other.font)
    }

    /// The character at `offset` and those after it whose widths depend on more than the next one, as Core Text sets them. What
    /// they measure is up to `limit`. Returns `nil` if there are many, or if one is a space that isn't plain.
    private func piece(at offset: Int, limit: Int) -> FontTable.Piece? {
        let runIndex = StyledRun.firstIndex(endingAfter: offset, in: prepared.runs)
        let table = FontTable.table(for: prepared.runs[runIndex].font)
        func isInFont(_ other: Int) -> Bool {
            guard units.indices.contains(other) else { return false }
            return prepared.runs[runIndex].range.contains(other)
                || isOneFont(runIndex, StyledRun.firstIndex(endingAfter: other, in: prepared.runs))
        }
        var end = offset
        // The letter after them depends on them too.
        while isInFont(end), end == offset || !table.isLetter(units[end]) || units[end] > 0x20 && !table.isLetter(units[end - 1]) {
            let isJoiner = units[end] == 0x200D
            guard end - offset < FontTable.maxPieceLength, isJoiner || !FontTable.isInvisibleAtLineEnd(units[end]) else { return nil }
            end += 1
        }
        // With the characters around them.
        let hasBefore = offset > paragraph.range.lowerBound && !endsLine(offset) && isInFont(offset - 1)
        if hasBefore, !table.isLetter(units[offset - 1]) { return nil }
        let text = (hasBefore ? offset - 1 : offset)..<(isInFont(end) ? end + 1 : end)
        func measure(to end: Int) -> FontTable.Piece {
            FontTable.Piece(
                offset - text.lowerBound..<end - text.lowerBound,
                of: StyledText.attributedSlice(of: string, range: text, runs: prepared.runs))
        }
        guard text.count <= FontTable.maxKeyLength else { return measure(to: min(end, limit)) }
        var characters = SIMD16<UInt16>()
        for (index, unit) in units[text].enumerated() { characters[index] = unit }
        let piece = table.piece(unsafeBitCast(characters, to: FontTable.Key.self)) { measure(to: end) }
        // One in another font only counts for the height of the line that it is in.
        return end > limit && !piece.isInOneFont ? measure(to: limit) : piece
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
        let columnWidth =
            options.wraps || isCut ? 0 : size.columnWidth ?? addUp(range, room: .infinity)?.line.size.columnWidth ?? 0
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

    static func metrics(of line: CTLine, in range: Range<Int>? = nil) -> LineFontMetrics {
        var metrics = LineFontMetrics.zero
        for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
            let own = CTRunGetStringRange(run)
            if let range, !range.overlaps(own.location..<own.location + own.length) { continue }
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

extension CGRect {
    fileprivate func stretched(by width: CGFloat) -> CGRect {
        CGRect(x: minX, y: minY, width: self.width + width, height: height)
    }
}

/// What a line of text measures.
struct LineSize {
    var width: CGFloat = 0
    /// With the spaces at its end.
    var fullWidth: CGFloat = 0
    var metrics = LineFontMetrics.zero
    /// What its glyphs paint, from the left end of its text on the baseline.
    var ink: CGRect { width > 0 && !letterInk.isNull ? pieceInk.union(letterInk.stretched(by: width)) : pieceInk }
    private var pieceInk = CGRect.null
    /// What any of its other letters paints.
    private var letterInk = CGRect.null
    /// The width of each of its letters, if they are all as wide.
    private(set) var columnWidth: CGFloat?

    init() {}

    /// Puts a letter at the end if it fits into `room`.
    mutating func add(_ advance: CGFloat, isSpace: Bool, room: CGFloat) -> Bool {
        guard fullWidth + advance <= room + LineBreaker.tolerance else { return false }
        fullWidth += advance
        if !isSpace { width = fullWidth }
        return true
    }

    mutating func add(_ attachment: TextAttachment, room: CGFloat) -> Bool {
        guard add(attachment.size.width, isSpace: false, room: room) else { return false }
        let (ascent, descent) = (Float(attachment.size.height - attachment.descent), Float(attachment.descent))
        metrics.formMax(LineFontMetrics(ascent: ascent, descent: descent, leading: 0))
        columnWidth = 0
        return true
    }

    /// There are letters of `table`.
    mutating func add(_ table: FontTable) {
        metrics.formMax(table.metrics)
        letterInk = letterInk.union(table.letterInk)
        columnWidth = columnWidth == nil || columnWidth == table.columnWidth ? table.columnWidth : 0
    }

    /// `piece` starts at `x`.
    mutating func add(_ piece: FontTable.Piece, at x: CGFloat) {
        metrics.formMax(piece.metrics)
        pieceInk = pieceInk.union(piece.ink.offsetBy(dx: x, dy: 0))
        columnWidth = 0
    }

    init(of line: CTLine, isRTL: Bool) {
        fullWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
        width = CGFloat(LineBreaker.visibleWidth(of: line, isRTL: isRTL))
        metrics = LineBreaker.metrics(of: line)
        pieceInk = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        // From right to left, the spaces at the end of the line come first.
        if isRTL { pieceInk = pieceInk.offsetBy(dx: width - fullWidth, dy: 0) }
    }
}
