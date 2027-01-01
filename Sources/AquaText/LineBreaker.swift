import CoreGraphics
import CoreText
import Foundation

/// Breaks a text into lines as Core Text does, and sets them below each other.
struct LineBreaker {
    /// How many characters around a place can change how the text there is set, and whether a line can end there.
    private static let wordContext = 16

    /// How much wider than its room Core Text lets a line be, in points, as sums are rounded.
    fileprivate static let tolerance: CGFloat = 0.0002

    private let prepared: PreparedText
    private let width: CGFloat
    private let units: [UInt16]
    private var tables: [FontTable] = []
    /// Which of the tables each run has.
    private var tableIndices: [Int] = []
    private var tokenizer: CFStringTokenizer?
    private var paragraphIndex = 0
    /// The one that lines were last set in.
    private var textLine = (range: 0..<0, hasBiDiUnits: false, isRTL: false)
    private(set) var lines: [TextLine]
    /// The most of any line.
    private(set) var overhang: GlyphOverhang

    /// Goes on after `lines`, which have `overhang`.
    init(
        _ prepared: PreparedText, width: CGFloat, after lines: [TextLine] = [], overhang: GlyphOverhang = GlyphOverhang()
    ) {
        self.prepared = prepared
        self.width = width
        self.lines = lines
        self.overhang = overhang
        units = prepared.string.units(in: 0..<prepared.length)
        for run in prepared.runs {
            let table = FontTable.table(for: run.font)
            let index = tables.firstIndex { CFEqual($0.font, table.font) }
            tableIndices.append(index ?? tables.count)
            if index == nil { tables.append(table) }
        }
    }

    private var string: NSString { prepared.string }
    private var options: TextLayoutOptions { prepared.options }
    private var paragraph: PreparedText.Paragraph { prepared.paragraphs[paragraphIndex] }

    private func indent(at start: Int) -> CGFloat {
        start == paragraph.range.lowerBound ? paragraph.styled.firstLineIndent : paragraph.styled.headIndent
    }

    private func room(at start: Int) -> CGFloat { max(1, width - indent(at: start)) }

    /// Adds all lines that there are after ``lines``.
    mutating func addLines() {
        var start = lines.last?.range.upperBound ?? 0
        while start < prepared.length {
            while paragraph.range.upperBound <= start { paragraphIndex += 1 }
            if prepared.hasBiDiUnits { findTextLine(at: start) }
            if !textLine.hasBiDiUnits, let line = lineOfLetters(from: start) {
                add(start..<line.end, line.size, isRTL: false)
                start = line.end
            } else {
                start = addShapedLines(from: start)
            }
        }
        // It would keep the text.
        if let tokenizer { CFStringTokenizerSetString(tokenizer, "" as CFString, CFRange()) }
    }

    private mutating func findTextLine(at start: Int) {
        guard !textLine.range.contains(start) else { return }
        let range = prepared.textLine(around: start..<start + 1)
        let hasBiDiUnits = prepared.hasBiDiUnits(in: range)
        textLine = (range, hasBiDiUnits, hasBiDiUnits && TextLayoutEngine.paragraphIsRTL(string, startingAt: range.lowerBound))
    }

    /// Adds lines as Core Text sets them, up to the end of the text line that `start` is in, or of a part of that if it is
    /// long. Returns where the last one ends.
    private mutating func addShapedLines(from start: Int) -> Int {
        findTextLine(at: start)
        let (whole, _, isRTL) = textLine
        let limit = min(whole.upperBound, paragraph.range.upperBound)
        var (length, ends) = (LineShaper.maxLength, [Int]())
        while true {
            var part = whole
            if whole.count > LineShaper.maxLength {
                // Letters depend on those before them.
                var context = max(whole.lowerBound, start - Self.wordContext)
                if context > whole.lowerBound { context = TextLayoutEngine.clusterRange(in: string, at: context).location }
                let end = min(start + length, limit)
                part = context..<(end == limit ? end : max(start + 1, TextLayoutEngine.clusterRange(in: string, at: end).location))
            }
            let shaped =
                part == whole
                ? LineShaper.textLine(whole, of: prepared, isRTL: isRTL) : LineShaper(part, of: prepared, isRTL: isRTL)
            let end = min(part.upperBound, limit)
            shaped.withTypesetter { typesetter in
                var next = start
                while next < end {
                    let room = options.wraps ? room(at: next) : .greatestFiniteMagnitude
                    next += max(1, CTTypesetterSuggestLineBreak(typesetter, next - part.lowerBound, room))
                    next = adjusted(min(next, end), from: ends.last ?? start, limit: end)
                    ends.append(next)
                }
            }
            // The text after a part can change where the last line ends, and the one before it.
            if end < limit { ends.removeLast(min(2, ends.count)) }
            guard let last = ends.last else {
                length *= 2
                continue
            }
            var from = start
            for end in ends {
                let size = shaped.withLine(from..<end) { LineSize(of: $0, isRTL: isRTL) }
                add(from..<end, size, isRTL: isRTL)
                from = end
            }
            return last
        }
    }

    private func startsTextLine(_ offset: Int) -> Bool { offset == paragraph.range.lowerBound || endsLine(offset) }

    /// Where the line from `start` ends that Core Text ends at `end`.
    private func adjusted(_ end: Int, from start: Int, limit: Int) -> Int {
        // It can part a return from its line feed.
        if endsLine(end) { return end < limit && units[end - 1] == 0x0D && units[end] == 0x0A ? end + 1 : end }
        // It moves a rest of the text line that shows nothing to a line of its own, which would be blank.
        var rest = end
        while rest < limit {
            guard FontTable.isInvisibleAtLineEnd(units[rest]) else {
                return rest == end ? beforeNoBreakSpaces(end, from: start) : end
            }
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

    /// ASCII characters that let no line end before or after them in a word, and those of them that one can begin with.
    private static let inWords = mask(letters + "\"#&'*<=>@^_`~),.:;]")
    private static let startWords = mask(letters + "\"#&'*<=>@^_`~")
    /// Those that let a line end after a space that follows them.
    private static let endWords = mask(letters + "\"#&'*<=>@^_`~),.:;]!$%+-/?\\|}")
    private static let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"

    private static func mask(_ characters: String) -> UInt128 { characters.utf8.reduce(0) { $0 | 1 << UInt128($1) } }

    private func isIn(_ mask: UInt128, _ offset: Int) -> Bool { mask >> units[offset] & 1 == 1 }

    private func endsLine(_ offset: Int) -> Bool { TextLayoutEngine.endsLine(units[offset - 1]) }

    /// The line from `start`, if adding up its letters tells where it ends. Core Text adds them up too, but takes long to find
    /// out how wide each is.
    private mutating func lineOfLetters(from start: Int) -> (end: Int, size: LineSize)? {
        // In the middle of a word, a letter that depends on the one before it, as after a raised colon, is another one at the
        // start of a line.
        let table = tables[tableIndices[StyledRun.firstIndex(endingAfter: start, in: prepared.runs)]]
        let limit = paragraph.range.upperBound
        guard startsTextLine(start) || units[start - 1] == 0x20
                || table.isLetter(units[start]) && (table.isLetter(units[start - 1]) || units[start - 1] >= 0x7F),
            let (line, word) = addUp(start..<limit, room: options.wraps ? room(at: start) : .infinity),
            line.end > start
        else { return nil }
        if line.end == limit || endsLine(line.end) {
            return (endsLine(line.end) ? adjusted(line.end, from: start, limit: limit) : line.end, line.size)
        }
        // Before most words, a line always ends at the space. Asking the tokenizer took half of the time.
        let isInWord =
            isIn(Self.startWords, word.start) && (word.start...line.end).allSatisfy { isIn(Self.inWords, $0) }
            && (word.start == start || word.start > start + 1 && isIn(Self.endWords, word.start - 2))
        guard var end = isInWord ? word.start : lineEnd(from: start, before: line.end) else { return nil }
        // A word wider than the line is parted between any two letters.
        if end == start { return units[line.end - 1] < 0x7F && units[line.end] < 0x7F ? line : nil }
        end = adjusted(end, from: start, limit: limit)
        return end == word.start ? (end, word.size) : addUp(start..<end, room: .infinity).map { (end, $0.line.size) }
    }

    /// Making one takes longer than to lay out a short message, so each thread keeps its own.
    private static func threadTokenizer() -> CFStringTokenizer? {
        let (kept, key) = (Thread.current.threadDictionary, "AquaText.LineBreaker")
        if let tokenizer = kept[key] { return unsafeDowncast(tokenizer as AnyObject, to: CFStringTokenizer.self) }
        let tokenizer = CFStringTokenizerCreate(nil, "" as CFString, CFRange(), kCFStringTokenizerUnitLineBreak, nil)
        kept[key] = tokenizer
        return tokenizer
    }

    /// Where the line from `start` ends if the character at `offset` doesn't fit: after it if that is a space, or else at the
    /// last place where Apple's tokenizer ends lines. Returns `nil` if only Core Text can tell.
    private mutating func lineEnd(from start: Int, before offset: Int) -> Int? {
        let limit = paragraph.range.upperBound
        var end = offset
        while end < limit, units[end] == 0x20 { end += 1 }
        // Others may go with the spaces.
        if end > offset { return end < limit && FontTable.isInvisibleAtLineEnd(units[end]) && !endsLine(end + 1) ? nil : end }
        // With the letter before it, as a hyphen inside a word isn't like one that begins it.
        let first = startsTextLine(start) ? start : start - 1
        let line = CFRange(location: first, length: min(limit, offset + Self.wordContext) - first)
        if tokenizer == nil { tokenizer = Self.threadTokenizer() }
        guard let tokenizer else { return nil }
        CFStringTokenizerSetString(tokenizer, string, line)
        CFStringTokenizerGoToTokenAtIndex(tokenizer, offset)
        return max(start, CFStringTokenizerGetCurrentTokenRange(tokenizer).location)
    }

    /// Adds up the letters in `range` until a line break, or one that doesn't fit into `room`. `word` is the last one, and what
    /// comes before it. Returns `nil` if only Core Text can tell.
    private func addUp(
        _ range: Range<Int>, room: CGFloat
    ) -> (line: (end: Int, size: LineSize), word: (start: Int, size: LineSize))? {
        let (units, runs) = (units, prepared.runs)
        var (size, offset) = (LineSize(), range.lowerBound)
        var word = (start: offset, size: size)
        var runIndex = StyledRun.firstIndex(endingAfter: offset, in: runs)
        while offset < range.upperBound {
            let table = tables[tableIndices[runIndex]]
            guard let pairs = table.pairs else { return nil }
            let (runEnd, afterRun) = (runs[runIndex].range.upperBound, unitAfterRun(runIndex))
            let end = min(range.upperBound, runEnd)
            var hasLetters = false
            while offset < end {
                // Most of any text, so its sums are kept in registers.
                var (x, visible, advance) = (size.fullWidth, size.width, CGFloat.nan)
                while offset < end {
                    let unit = units[offset]
                    advance = pairs[unit, offset + 1 < runEnd ? units[offset + 1] : afterRun]
                    guard x + advance <= room + Self.tolerance else { break }
                    if !hasLetters { size.add(table) }
                    hasLetters = true
                    x += advance
                    offset += 1
                    if unit == 0x20 {
                        (size.fullWidth, size.width) = (x, visible)
                        word = (offset, size)
                    } else {
                        visible = x
                    }
                }
                (size.fullWidth, size.width) = (x, visible)
                if offset == end { break }
                if !advance.isNaN { return ((offset, size), word) }

                let unit = units[offset]
                if TextLayoutEngine.endsLine(unit) {
                    if !hasLetters { size.add(table) }
                    return ((offset + 1, size), word)
                }
                if table.isLetter(unit) {
                    // It depends on what follows it.
                    guard let piece = piece(at: offset + 1, limit: .max) else { return nil }
                    guard size.add(piece.advances[0], isSpace: unit == 0x20, room: room) else { return ((offset, size), word) }
                    if !hasLetters { size.add(table) }
                    hasLetters = true
                    offset += 1
                    if unit == 0x20 { word = (offset, size) }
                    continue
                }
                if let attachment = runs[runIndex].style.attachment {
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
        tableIndices[index] == tableIndices[other] && prepared.runs[index].style.attachment == nil && prepared.runs[other].style.attachment == nil
    }

    /// The character at `offset` and those after it whose widths depend on more than the next one, as Core Text sets them. What
    /// they measure is up to `limit`. Returns `nil` if there are many, or if one is a space that isn't plain.
    private func piece(at offset: Int, limit: Int) -> FontTable.Piece? {
        let runIndex = StyledRun.firstIndex(endingAfter: offset, in: prepared.runs)
        let table = tables[tableIndices[runIndex]]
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
        let styled = paragraph.styled
        let isFirst = range.lowerBound == paragraph.range.lowerBound
        let x = TextLayoutEngine.lineOriginX(
            indent: indent(at: range.lowerBound), lineWidth: size.width, availableWidth: width,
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
            options.wraps ? 0 : size.columnWidth ?? addUp(range, room: .infinity)?.line.size.columnWidth ?? 0
        lines.append(
            TextLine(
                top: top, baseline: baseline, height: height, x: x, width: size.width, columnWidth: columnWidth,
                start: Int32(range.lowerBound), end: Int32(range.upperBound), endsWithNewline: endsLine(range.upperBound),
                hasInlineDecorations: paragraph.hasInlineDecorations, bidiIsRTL: isRTL))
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
            metrics.formMax(LineFontMetrics(ascent: Float(a), descent: Float(d), leading: Float(l)))
        }
        return metrics
    }
}

extension NSString {
    /// Copied at once, as going through `utf16` of a string takes several times as long.
    func units(in range: Range<Int>) -> [UInt16] {
        [UInt16](unsafeUninitializedCapacity: range.count) { buffer, count in
            CFStringGetCharacters(self, CFRange(location: range.lowerBound, length: range.count), buffer.baseAddress)
            count = range.count
        }
    }
}

/// What a line of text measures.
struct LineSize {
    var width: CGFloat = 0
    /// With the spaces at its end.
    var fullWidth: CGFloat = 0
    var metrics = LineFontMetrics.zero
    /// What its glyphs paint, from the left end of its text on the baseline.
    var ink: CGRect {
        guard width > 0, !letterInk.isNull else { return pieceInk }
        return pieceInk.union(CGRect(x: letterInk.minX, y: letterInk.minY, width: letterInk.width + width, height: letterInk.height))
    }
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
