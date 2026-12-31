package import CoreGraphics
import CoreText
import Foundation
import Synchronization

struct LineFontMetrics: Hashable, Sendable {
    var ascent: Float
    var descent: Float
    var leading: Float

    static let zero = LineFontMetrics(ascent: 0, descent: 0, leading: 0)

    init(ascent: Float, descent: Float, leading: Float) {
        self.ascent = ascent
        self.descent = descent
        self.leading = leading
    }

    init(font: CTFont) {
        self.ascent = Float(CTFontGetAscent(font))
        self.descent = Float(CTFontGetDescent(font))
        self.leading = Float(CTFontGetLeading(font))
    }

    @inline(__always)
    mutating func formMax(_ other: LineFontMetrics) {
        if other.ascent > ascent { ascent = other.ascent }
        if other.descent > descent { descent = other.descent }
        if other.leading > leading { leading = other.leading }
    }

    @inline(__always)
    var lineHeight: CGFloat {
        ceil(CGFloat(ascent) + CGFloat(descent) + CGFloat(leading))
    }

    @inline(__always)
    var isZero: Bool {
        ascent == 0 && descent == 0 && leading == 0
    }
}

/// How far glyphs and backgrounds paint past the edges of their line, in points.
package struct GlyphOverhang: Sendable {
    /// At least 1 point, as antialiasing also spreads.
    package private(set) var above: CGFloat = 1
    package private(set) var below: CGFloat = 1
    /// Past either side.
    package private(set) var sides: CGFloat = 1

    mutating func formMax(above: CGFloat, below: CGFloat, sides: CGFloat) {
        self.above = max(self.above, above + 1)
        self.below = max(self.below, below + 1)
        self.sides = max(self.sides, sides + 1)
    }

    mutating func formMax(_ other: GlyphOverhang) {
        (above, below, sides) = (max(above, other.above), max(below, other.below), max(sides, other.sides))
    }
}

/// What a font's letters measure, kept for each font.
final class FontTable: @unchecked Sendable {
    private struct CacheKey: Hashable {
        let name: String
        let sizeBits: UInt64
        let traits: UInt32
    }

    private struct CacheState {
        /// These keep their fonts, so no other font gets the same pointer.
        var byPointer: [ObjectIdentifier: FontTable] = [:]
        var tables: [CacheKey: [FontTable]] = [:]
    }

    /// How Core Text sets a few characters among those around them.
    struct Piece {
        let range: Range<Int>
        /// How much wider the line gets by each of them, and by those around them.
        private(set) var advances: [CGFloat]
        let metrics: LineFontMetrics
        /// From where the first of them starts on the baseline.
        let ink: CGRect
        let isInOneFont: Bool

        func copy() -> Piece {
            var piece = self
            piece.advances.withUnsafeMutableBufferPointer { _ in }
            return piece
        }

        /// Of the characters in `range` of `text`.
        init(_ range: Range<Int>, of text: NSAttributedString) {
            self.range = range
            let line = CTLineCreateWithAttributedString(text)
            var advances = [CGFloat](repeating: 0, count: text.length)
            FontTable.forEachGlyph(of: line) { index, _, advance in advances[index] += advance }
            self.advances = advances
            metrics = LineBreaker.metrics(of: line, in: range)
            ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                .offsetBy(dx: -advances[..<range.lowerBound].reduce(0, +), dy: 0)
            isInOneFont = CFArrayGetCount(CTLineGetGlyphRuns(line)) == 1
        }
    }

    /// Characters, then zeros. Eight bytes at once are quicker to hash.
    typealias Key = SIMD4<UInt64>
    static let maxKeyLength = 16
    static let maxPieceLength = 64
    /// About 1 MB for each font at most.
    private static let maxPieces = 4_096
    private static let maxCachedFonts = 128
    private static let cache = Mutex(CacheState())
    private static let printableASCII: Range<UInt16> = 0x20..<0x7F

    let font: CTFont
    let metrics: LineFontMetrics
    /// The widths of the ASCII characters.
    let letterWidths: [CGFloat]
    /// The width that all of them have, or 0.
    let columnWidth: CGFloat
    /// What any of them paints, from where it starts on the baseline.
    let letterInk: CGRect
    let pairs: Pairs?
    /// The glyphs of the ASCII characters, or `nil` if the font draws some of them together, as "fi".
    let letterGlyphs: [CGGlyph]?
    private let pieces: Mutex<[Key: Piece]>

    /// What it is a copy of.
    private let original: FontTable?

    /// Shares nothing with this one that is used often, and asks it for the pieces that it doesn't have.
    func copy() -> FontTable { FontTable(copying: self) }

    private init(copying other: FontTable) {
        (font, metrics, letterWidths) = (other.font, other.metrics, other.letterWidths)
        (columnWidth, letterInk, pairs) = (other.columnWidth, other.letterInk, other.pairs.map { $0.copy() })
        letterGlyphs = other.letterGlyphs
        original = other
        pieces = Mutex([:])
    }

    /// What Core Text measures for `key`, kept as most come again.
    func piece(_ key: Key, measure: () -> Piece) -> Piece {
        if let piece = pieces.withLock({ $0[key] }) { return piece }
        let piece = original?.piece(key, measure: measure).copy() ?? measure()
        pieces.withLock { pieces in
            if pieces.count == Self.maxPieces { pieces.removeAll(keepingCapacity: true) }
            pieces[key] = piece
        }
        return piece
    }

    /// Whether the width of a character only depends on the next one. A line break has none.
    func isLetter(_ unit: UInt16) -> Bool { pairs?[unit, 0].isNaN == false || TextLayoutEngine.endsLine(unit) }

    static func table(for font: TextFont) -> FontTable { table(for: font.font) }

    static func table(for font: CTFont) -> FontTable {
        let pointer = ObjectIdentifier(font)
        if let hit = cache.withLock({ $0.byPointer[pointer] }) { return hit }
        let key = CacheKey(
            name: CTFontCopyPostScriptName(font) as String, sizeBits: Double(CTFontGetSize(font)).bitPattern,
            traits: CTFontGetSymbolicTraits(font).rawValue)
        return cache.withLock { state in
            if let equal = state.tables[key]?.first(where: { CFEqual($0.font, font) }) { return equal }
            if state.byPointer.count >= maxCachedFonts { state = CacheState() }
            let table = FontTable(font: font)
            state.tables[key, default: []].append(table)
            state.byPointer[pointer] = table
            return table
        }
    }

    private init(font: CTFont) {
        self.font = font
        original = nil
        pieces = Mutex([:])
        metrics = LineFontMetrics(font: font)
        let ascii = Array(Self.printableASCII)
        var glyphs = [CGGlyph](repeating: 0, count: ascii.count)
        var ink = [CGRect](repeating: .zero, count: ascii.count)
        let hasAll = CTFontGetGlyphsForCharacters(font, ascii, &glyphs, ascii.count)
        // As Core Text sets each of them alone, since it narrows the space of some fonts.
        let alone = Self.set(ascii.flatMap { [$0, 0x0D] }, font, glyphs, isApart: true).advances
        let widths = ascii.indices.map { alone[2 * $0] }
        let all = CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &ink, ascii.count)
        let left = -min(0, ink.map(\.minX).min() ?? 0), right = max(0, zip(ink, widths).map { $0.maxX - $1 }.max() ?? 0)
        letterInk = CGRect(x: -left, y: all.minY, width: left + right, height: all.height)
        letterWidths = [CGFloat](repeating: 0, count: Int(Self.printableASCII.lowerBound)) + widths + [0]
        let first = widths[0]
        columnWidth = hasAll && first > 0 && widths.allSatisfy { abs($0 - first) <= 0.01 } ? first : 0
        let measured = hasAll ? Self.measurePairs(of: font, glyphs, widths) : nil
        pairs = hasAll && columnWidth > 0 ? Pairs(columnWidth) : measured
        letterGlyphs = measured.map { _ in [CGGlyph](repeating: 0, count: Int(Self.printableASCII.lowerBound)) + glyphs }
    }

    /// How wide Core Text sets each ASCII character before each other one. Every pair is measured once, as Core Text looks
    /// through all the kerning of the system's font for each letter.
    struct Pairs {
        private var widths: [CGFloat]

        func copy() -> Pairs {
            var pairs = self
            pairs.widths.withUnsafeMutableBufferPointer { _ in }
            return pairs
        }

        init(_ width: CGFloat? = nil) {
            widths = Array(repeating: .nan, count: 0x80 * 0x80)
            guard let width else { return }
            for letter in printableASCII { for next in [0, 0x0D] + printableASCII { set(letter, next, width) } }
        }

        /// `next` is 0 for none. Not a number if the width also depends on other characters.
        subscript(letter: UInt16, next: UInt16) -> CGFloat {
            (letter | next) < 0x80 ? widths[Int(next) << 7 | Int(letter)] : .nan
        }

        /// Some fonts kern letters before a line break too, which a return stands for with all other control characters.
        mutating func set(_ letter: UInt16, _ next: UInt16, _ width: CGFloat) {
            for next in next == 0x0D ? 1..<0x20 : next..<next + 1 { widths[Int(next) << 7 | Int(letter)] = width }
        }
    }

    /// `nil` if the font draws some of them together, as "fi".
    private static func measurePairs(of font: CTFont, _ glyphs: [CGGlyph], _ widths: [CGFloat]) -> Pairs? {
        // A return keeps a pair apart from the next. Each line stays below the length from which Core Text sets text in parts.
        var pairs = Pairs()
        let ascii = Array(printableASCII)
        for start in stride(from: 0, to: ascii.count, by: 30) {
            var units: [UInt16] = []
            for a in ascii[start..<min(start + 30, ascii.count)] { for b in ascii { units += [a, b, 0x0D] } }
            let (advances, isOther) = set(units, font, glyphs)
            if isOther.contains(true) { return nil }
            for index in stride(from: 0, to: units.count, by: 3) {
                pairs.set(units[index], units[index + 1], advances[index])
                if units[index] == ascii[0] { pairs.set(units[index + 1], 0x0D, advances[index + 1]) }
            }
        }
        for (letter, width) in zip(ascii, widths) { pairs.set(letter, 0, width) }
        // The system's font raises a colon between digits, so its width depends on both sides, and theirs on it.
        var units: [UInt16] = []
        for a in "0Aa".utf16 { for b in ascii { for c in "0Aa".utf16 { units += [a, b, c, 0x0D] } } }
        for (unit, isOther) in zip(units, set(units, font, glyphs).isOther) where isOther {
            for other in [0, 0x0D] + ascii {
                pairs.set(unit, other, .nan)
                if other >= 0x20 { pairs.set(other, unit, .nan) }
            }
        }
        return pairs
    }

    /// How far apart Core Text sets `units`, and for which of them it takes another glyph than for each alone. Returns
    /// between them are in another font if they are `isApart`, as some fonts kern letters before a return.
    private static func set(
        _ units: [UInt16], _ font: CTFont, _ glyphs: [CGGlyph], isApart: Bool = false
    ) -> (advances: [CGFloat], isOther: [Bool]) {
        let key = NSAttributedString.Key(kCTFontAttributeName as String)
        let text = NSMutableAttributedString(string: String(decoding: units, as: UTF16.self), attributes: [key: font])
        if isApart {
            let other = CTFontCreateCopyWithAttributes(font, CTFontGetSize(font) + 1, nil, nil)
            for index in units.indices where units[index] == 0x0D {
                text.addAttribute(key, value: other, range: NSRange(location: index, length: 1))
            }
        }
        let line = CTLineCreateWithAttributedString(text)
        var (advances, isOther) = ([CGFloat](repeating: 0, count: units.count), units.map { $0 >= 0x20 })
        forEachGlyph(of: line) { index, glyph, advance in
            guard units[index] >= 0x20 else { return }
            advances[index] += advance
            isOther[index] = glyph != glyphs[Int(units[index] - 0x20)]
        }
        return (advances, isOther)
    }

    private static func forEachGlyph(of line: CTLine, _ body: (_ index: Int, _ glyph: CGGlyph, _ advance: CGFloat) -> Void) {
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            CTRunGetAdvances(run, CFRange(), &advances)
            CTRunGetStringIndices(run, CFRange(), &indices)
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            for glyph in 0..<count { body(indices[glyph], glyphs[glyph], advances[glyph].width) }
        }
    }

    @inline(__always)
    static func isTrailingWhitespace(_ u: UInt16) -> Bool {
        u == 0x20 || u == 0x09 || u == 0xA0 || u == 0x1680
            || (u >= 0x2000 && u <= 0x200A)
            || u == 0x202F || u == 0x205F || u == 0x3000
    }

    static func isInvisibleAtLineEnd(_ u: UInt16) -> Bool {
        isTrailingWhitespace(u) || TextLayoutEngine.endsLine(u) || isTrailingIgnorable(u)
    }

    @inline(__always)
    static func isTrailingIgnorable(_ u: UInt16) -> Bool {
        u == 0x00AD || (u >= 0x200B && u <= 0x200F) || (u >= 0x2060 && u <= 0x206F) || u == 0xFEFF
            || (u < 0x20 && u != 0x09) || (u >= 0x7F && u <= 0x9F)
    }
}
