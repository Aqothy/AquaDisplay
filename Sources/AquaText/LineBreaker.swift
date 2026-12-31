import CoreGraphics
import CoreText
import Foundation

/// Breaks a text into lines as Core Text does, and sets them below each other.
struct LineBreaker {
    /// How many characters are shaped at once. It only changes how long that takes, as Core Text goes through all of them for
    /// each line.
    private static let pieceLength = 2_048

    /// How many characters around a place can change how the text there is set, and whether a line can end there.
    private static let wordContext = 16

    /// How much wider than its room Core Text lets a line be, in points, as sums are rounded.
    fileprivate static let tolerance: CGFloat = 0.0002

    /// Without this, Core Text can end lines too early in text of more than 10,240 characters.
    private static var typesetterOptions: CFDictionary { [kCTTypesetterOptionAllowUnboundedLayout: true] as CFDictionary }

    /// The UTF-16 units from `origin` on, indexed by offset in the full text.
    private struct Units: Sendable {
        let origin: Int
        let storage: [UInt16]

        var indices: Range<Int> { origin..<(origin + storage.count) }
        subscript(_ offset: Int) -> UInt16 { storage[offset - origin] }
        subscript(_ range: Range<Int>) -> ArraySlice<UInt16> {
            storage[(range.lowerBound - origin)..<(range.upperBound - origin)]
        }
        subscript(_ range: ClosedRange<Int>) -> ArraySlice<UInt16> {
            storage[(range.lowerBound - origin)...(range.upperBound - origin)]
        }
        func firstIndex(in range: Range<Int>, where predicate: (UInt16) -> Bool) -> Int? {
            self[range].firstIndex(where: predicate).map { $0 + origin }
        }
        func lastIndex(in range: Range<Int>, where predicate: (UInt16) -> Bool) -> Int? {
            self[range].lastIndex(where: predicate).map { $0 + origin }
        }
    }

    /// What the parts of a long text share, which the cores lay out at once.
    private struct Source: Sendable {
        let prepared: PreparedText
        let width: CGFloat
        let units: Units
        var tables: [FontTable] = []
        /// Which of the tables each run has.
        var tableIndices: [Int] = []
    }

    private let source: Source
    private let string: NSString
    private var tokenizer: CFStringTokenizer?
    private var paragraphIndex = 0
    private var direction: (range: Range<Int>, isRTL: Bool)?
    private var isFull = false
    private(set) var lines: [TextLine]
    private(set) var isTruncated = false
    /// The most of any line.
    private(set) var overhang: GlyphOverhang

    /// Goes on after `lines`, which have `overhang`.
    init(
        _ prepared: PreparedText, width: CGFloat, after lines: [TextLine] = [], overhang: GlyphOverhang = GlyphOverhang()
    ) {
        let after = lines.last?.range.upperBound ?? 0
        let origin =
            after > 0 && TextLayoutEngine.isBiDiParagraphSeparator(prepared.string.character(at: after - 1)) ? after - 1 : 0
        var source = Source(
            prepared: prepared, width: width,
            units: Units(origin: origin, storage: prepared.string.units(in: origin..<prepared.length)))
        for run in prepared.runs {
            let table = FontTable.table(for: run.font)
            let index = source.tables.firstIndex { $0 === table }
            source.tableIndices.append(index ?? source.tables.count)
            if index == nil { source.tables.append(table) }
        }
        self.init(source, after: lines, overhang: overhang)
    }

    private init(_ source: Source, after lines: [TextLine], overhang: GlyphOverhang) {
        self.source = source
        self.lines = lines
        self.overhang = overhang
        string = source.prepared.string
    }

    private var prepared: PreparedText { source.prepared }
    private var options: TextLayoutOptions { source.prepared.options }
    private var units: Units { source.units }
    private var width: CGFloat { source.width }

    /// How many characters each core lays out at once, which takes it a tenth of a millisecond or more. In a debug build,
    /// cores would mostly wait for each other, as it counts references for each letter.
    #if DEBUG
        private static let partLength = Int(Int32.max)
    #else
        private static let partLength = 16_384
    #endif

    mutating func addLines(partLength: Int = Self.partLength) {
        let start = lines.last?.range.upperBound ?? 0
        let starts = options.maximumNumberOfLines > 0 ? [start] : partStarts(from: start, length: partLength)
        guard starts.count > 1 else { return addLines(from: start, to: prepared.length) }
        // Where a line ends only depends on where it starts. So the cores lay out parts of a long text at once, from places
        // where a line can start, and each part goes on from the first of its lines that the one before it comes to.
        let ends = starts.dropFirst() + [prepared.length]
        let parts = concurrentMap(Array(zip(starts, ends))) { [source, lines, overhang] part in
            var source = source
            // Cores that count the references to one object wait for each other.
            source.tables = source.tables.map { $0.copy() }
            var breaker = LineBreaker(source, after: part.0 == start ? lines : [], overhang: overhang)
            breaker.addLines(from: part.0, to: part.1)
            return breaker
        }
        self = parts[0]
        for (part, end) in zip(parts, ends).dropFirst() { join(part, to: end) }
    }

    private func partStarts(from start: Int, length: Int) -> [Int] {
        [start] + stride(from: start + length, to: prepared.length, by: length).compactMap { offset in
            units.firstIndex(in: offset..<min(offset + length, prepared.length - 1)) { $0 == 0x20 || $0 == 0x0A }.map { $0 + 1 }
        }
    }

    /// Goes on with the lines of `part`, which is the text up to `end`, from where the lines so far meet one of them.
    private mutating func join(_ part: LineBreaker, to end: Int) {
        overhang.formMax(part.overhang)
        // Not its first line, which was set without the one before it.
        var index = 1
        func meets(_ start: Int) -> Bool {
            while index < part.lines.count, part.lines[index].range.lowerBound < start { index += 1 }
            return index < part.lines.count && part.lines[index].range.lowerBound == start
        }
        addLines(from: lines.last?.range.upperBound ?? 0, to: end, until: meets)
        guard let last = lines.last, meets(last.range.upperBound) else { return }
        let distance = last.bottom - part.lines[index - 1].bottom
        lines += part.lines[index...].lazy.map { $0.moved(by: distance) }
    }

    private var paragraph: PreparedText.Paragraph { prepared.paragraphs[paragraphIndex] }

    private func indent(at start: Int) -> CGFloat {
        start == paragraph.range.lowerBound ? paragraph.styled.firstLineIndent : paragraph.styled.headIndent
    }

    private func room(at start: Int) -> CGFloat { max(1, width - indent(at: start)) }

    /// Adds the lines from `start` on, until one starts at `end` or after it, or where `isEnd` says.
    private mutating func addLines(from start: Int, to end: Int, until isEnd: (Int) -> Bool = { _ in false }) {
        var (start, length) = (start, Self.pieceLength)
        while start < end, !isFull, !isEnd(start) {
            while paragraph.range.upperBound <= start { paragraphIndex += 1 }
            if !paragraph.hasBiDiUnits, let line = lineOfLetters(from: start) {
                add(start..<line.end, line.size, isRTL: false)
                start = line.end
                continue
            }
            // Letters depend on those before them. Each text line is set by itself, as in Core Text the text before it can
            // change where its lines end.
            var context = start
            while start - context < Self.wordContext, !startsTextLine(context) { context -= 1 }
            if context < start { context = TextLayoutEngine.clusterRange(in: string, at: context).location }
            var pieceEnd = min(start + length, paragraph.range.upperBound)
            let textLineEnd = units.firstIndex(in: start..<pieceEnd, where: TextLayoutEngine.isBiDiParagraphSeparator)
                .map { adjusted($0 + 1, from: start, limit: paragraph.range.upperBound) }
            let isCut = textLineEnd == nil && pieceEnd < paragraph.range.upperBound
            if isCut { pieceEnd = max(start + 1, TextLayoutEngine.clusterRange(in: string, at: pieceEnd).location) }
            pieceEnd = textLineEnd ?? pieceEnd
            let isRTL = paragraph.hasBiDiUnits ? isRTL(at: start) : nil
            let text = StyledText.attributedSlice(
                of: string, range: context..<pieceEnd, runs: prepared.runs,
                baseWritingDirection: isRTL.map { $0 ? .rightToLeft : .leftToRight })
            let typesetter =
                CTTypesetterCreateWithAttributedStringAndOptions(text, Self.typesetterOptions)
                ?? CTTypesetterCreateWithAttributedString(text)
            var ends: [Int] = []
            var next = start
            while next < pieceEnd {
                let room = options.wraps ? room(at: next) : .greatestFiniteMagnitude
                next += max(1, CTTypesetterSuggestLineBreak(typesetter, next - context, room))
                next = adjusted(next, from: ends.last ?? start, limit: pieceEnd)
                ends.append(next)
            }
            if isCut {
                // The text after the cut can change where the last line ends, and the one before it.
                ends.removeLast(min(2, ends.count))
                guard !ends.isEmpty else {
                    length *= 2
                    continue
                }
            }
            for lineEnd in ends where start < end && !isFull && !isEnd(start) {
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start - context, length: lineEnd - start))
                add(start..<lineEnd, LineSize(of: line, isRTL: isRTL ?? false), isRTL: isRTL ?? false)
                start = lineEnd
            }
            length = Self.pieceLength
        }
    }

    private func startsTextLine(_ offset: Int) -> Bool { offset == paragraph.range.lowerBound || endsLine(offset) }

    /// The direction of the text line that `offset` is in.
    private mutating func isRTL(at offset: Int) -> Bool {
        if let direction, direction.range.contains(offset) { return direction.isRTL }
        let before = units.lastIndex(
            in: max(paragraph.range.lowerBound, units.origin)..<offset, where: TextLayoutEngine.isBiDiParagraphSeparator)
        let start = before.map { $0 + 1 } ?? paragraph.range.lowerBound
        let end = units.firstIndex(in: offset..<paragraph.range.upperBound, where: TextLayoutEngine.isBiDiParagraphSeparator)
        let isRTL = TextLayoutEngine.paragraphIsRTL(string, startingAt: start)
        direction = (start..<(end.map { $0 + 1 } ?? paragraph.range.upperBound), isRTL)
        return isRTL
    }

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

    private static func isWordBody(_ unit: UInt16) -> Bool {
        (0x61...0x7A).contains(unit) || (0x41...0x5A).contains(unit) || (0x30...0x39).contains(unit)
            || unit == 0x5F || unit == 0x27 || unit == 0x22 || unit == 0x28 || unit == 0x5B
    }

    private static func isWordTail(_ unit: UInt16) -> Bool {
        isWordBody(unit) || unit == 0x2E || unit == 0x2C || unit == 0x3A || unit == 0x3B || unit == 0x29 || unit == 0x5D
    }

    private static func isBreakableBeforeSpace(_ unit: UInt16) -> Bool {
        unit > 0x20 && unit < 0x7F && unit != 0x28 && unit != 0x5B && unit != 0x7B
    }

    private func endsLine(_ offset: Int) -> Bool { TextLayoutEngine.endsLine(units[offset - 1]) }

    /// The line from `start`, if adding up its letters tells where it ends. Core Text adds them up too, but takes long to find
    /// out how wide each is.
    private mutating func lineOfLetters(from start: Int) -> (end: Int, size: LineSize)? {
        // In the middle of a word, a letter that depends on the one before it, as after a raised colon, is another one at the
        // start of a line.
        let table = source.tables[source.tableIndices[StyledRun.firstIndex(endingAfter: start, in: prepared.runs)]]
        let limit = paragraph.range.upperBound
        guard startsTextLine(start) || units[start - 1] == 0x20
                || table.isLetter(units[start]) && (table.isLetter(units[start - 1]) || units[start - 1] >= 0x7F),
            let (line, word) = addUp(start..<limit, room: options.wraps ? room(at: start) : .infinity),
            line.end > start
        else { return nil }
        if line.end == limit || endsLine(line.end) {
            return (endsLine(line.end) ? adjusted(line.end, from: start, limit: limit) : line.end, line.size)
        }
        // Between two words of non-breaking ASCII, a line always ends at the space. Asking the tokenizer took half of the time.
        let isInWord =
            units[word.start..<line.end].allSatisfy(Self.isWordBody)
            && (line.end == word.start ? Self.isWordBody(units[line.end]) : Self.isWordTail(units[line.end]))
            && (word.start == start || word.start > start + 1 && Self.isBreakableBeforeSpace(units[word.start - 2]))
        guard var end = isInWord ? word.start : lineEnd(from: start, before: line.end) else { return nil }
        // A word wider than the line is parted between any two letters.
        if end == start { return units[line.end - 1] < 0x7F && units[line.end] < 0x7F ? line : nil }
        end = adjusted(end, from: start, limit: limit)
        return end == word.start ? word : addUp(start..<end, room: .infinity).map { (end, $0.line.size) }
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
        let (units, runs, tables, tableIndices) = (units, prepared.runs, source.tables, source.tableIndices)
        var (size, offset) = (LineSize(), range.lowerBound)
        var word = (start: offset, size: size)
        var runIndex = StyledRun.firstIndex(endingAfter: offset, in: runs)
        while offset < range.upperBound {
            let table = tables[tableIndices[runIndex]]
            guard let pairs = table.pairs, runs[runIndex].style.tracking == 0,
                runs[runIndex].style.baselineOffset == 0
            else { return nil }
            let (runEnd, afterRun) = (runs[runIndex].range.upperBound, unitAfterRun(runIndex))
            let end = min(range.upperBound, runEnd)
            var hasLetters = false
            while offset < end {
                // Most of any text, so its sums are kept in registers.
                var (x, visible, advance) = (size.fullWidth, size.width, CGFloat.nan)
                let (storage, origin) = (units.storage, units.origin)
                var (i, iEnd, iRunEnd) = (offset - origin, end - origin, runEnd - origin)
                while i < iEnd {
                    let unit = storage[i]
                    advance = pairs[unit, i + 1 < iRunEnd ? storage[i + 1] : afterRun]
                    guard x + advance <= room + Self.tolerance else { break }
                    if !hasLetters { size.add(table) }
                    hasLetters = true
                    x += advance
                    i += 1
                    if unit == 0x20 {
                        (size.fullWidth, size.width) = (x, visible)
                        word = (i + origin, size)
                    } else {
                        visible = x
                    }
                }
                offset = i + origin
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
        source.tableIndices[index] == source.tableIndices[other] && prepared.runs[index].style.attachment == nil && prepared.runs[other].style.attachment == nil
    }

    /// The character at `offset` and those after it whose widths depend on more than the next one, as Core Text sets them. What
    /// they measure is up to `limit`. Returns `nil` if there are many, or if one is a space that isn't plain.
    private func piece(at offset: Int, limit: Int) -> FontTable.Piece? {
        let runIndex = StyledRun.firstIndex(endingAfter: offset, in: prepared.runs)
        let table = source.tables[source.tableIndices[runIndex]]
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
            if size.metrics == .zero { size.metrics = metrics }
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
