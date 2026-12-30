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

    /// The characters of a word, then zeros. Eight bytes at once are quicker to hash.
    typealias Word = SIMD4<UInt64>
    static let maxWordLength = 16
    /// At most 1 MB for each font.
    private static let maxWords = 8_192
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
    private let words = Mutex<[Word: LineSize]>([:])

    /// What Core Text measures for `word`, kept as most words come again.
    func size(of word: Word, measure: () -> LineSize) -> LineSize {
        if let size = words.withLock({ $0[word] }) { return size }
        let size = measure()
        words.withLock { words in
            if words.count == Self.maxWords { words.removeAll(keepingCapacity: true) }
            words[word] = size
        }
        return size
    }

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
        metrics = LineFontMetrics(font: font)
        let ascii = Array(Self.printableASCII)
        var glyphs = [CGGlyph](repeating: 0, count: ascii.count)
        var advances = [CGSize](repeating: .zero, count: ascii.count)
        var ink = [CGRect](repeating: .zero, count: ascii.count)
        let hasAll = CTFontGetGlyphsForCharacters(font, ascii, &glyphs, ascii.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, ascii.count)
        let all = CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &ink, ascii.count)
        let left = -min(0, ink.map(\.minX).min() ?? 0), right = max(0, zip(ink, advances).map { $0.maxX - $1.width }.max() ?? 0)
        letterInk = CGRect(x: -left, y: all.minY, width: left + right, height: all.height)
        letterWidths = [CGFloat](repeating: 0, count: Int(Self.printableASCII.lowerBound)) + advances.map(\.width) + [0]
        let first = advances[0].width
        columnWidth = hasAll && first > 0 && advances.allSatisfy { abs($0.width - first) <= 0.01 } ? first : 0
        pairs = hasAll && columnWidth == 0 ? Self.measurePairs(of: font, glyphs) : nil
    }

    /// How wide Core Text sets each ASCII character before each other one. Every pair is measured once, as Core Text looks
    /// through all the kerning of the system's font for each letter.
    struct Pairs {
        private var widths = [CGFloat](repeating: 0, count: (printableASCII.count + 1) * printableASCII.count)
        /// Characters whose width depends on the ones on both sides. The system's font raises a colon between digits.
        var dependsOnBoth = [Bool](repeating: false, count: Int(printableASCII.upperBound))

        /// Before a line break if `next` is 0x1F, as some fonts kern that too.
        subscript(letter: Int, next: Int) -> CGFloat {
            get { widths[(next - 0x1F) * printableASCII.count + letter - 0x20] }
            set { widths[(next - 0x1F) * printableASCII.count + letter - 0x20] = newValue }
        }
    }

    /// `nil` if the font draws some of them together, as "fi".
    private static func measurePairs(of font: CTFont, _ glyphs: [CGGlyph]) -> Pairs? {
        // A return keeps a pair apart from the next. Each line stays below the length from which Core Text sets text in parts.
        var pairs = Pairs()
        let ascii = Array(printableASCII)
        for start in stride(from: 0, to: ascii.count, by: 30) {
            var units: [UInt16] = []
            for a in ascii[start..<min(start + 30, ascii.count)] { for b in ascii { units += [a, b, 0x0D] } }
            let (advances, isOther) = set(units, font, glyphs)
            if isOther.contains(true) { return nil }
            for index in stride(from: 0, to: units.count, by: 3) {
                pairs[Int(units[index]), Int(units[index + 1])] = advances[index]
                pairs[Int(units[index + 1]), 0x1F] = advances[index + 1]
            }
        }
        var units: [UInt16] = []
        for a in "0Aa".utf16 { for b in ascii { for c in "0Aa".utf16 { units += [a, b, c, 0x0D] } } }
        for (unit, isOther) in zip(units, set(units, font, glyphs).isOther) where isOther { pairs.dependsOnBoth[Int(unit)] = true }
        return pairs
    }

    /// How far apart Core Text sets `units`, and for which of them it takes another glyph than for each alone.
    private static func set(
        _ units: [UInt16], _ font: CTFont, _ glyphs: [CGGlyph]
    ) -> (advances: [CGFloat], isOther: [Bool]) {
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(
                string: String(decoding: units, as: UTF16.self),
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        var (widths, isOther) = ([CGFloat](repeating: 0, count: units.count), units.map { $0 >= 0x20 })
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            var set = [CGGlyph](repeating: 0, count: count)
            CTRunGetAdvances(run, CFRange(), &advances)
            CTRunGetStringIndices(run, CFRange(), &indices)
            CTRunGetGlyphs(run, CFRange(), &set)
            for (glyph, index) in indices.enumerated() where units[index] >= 0x20 {
                widths[index] += advances[glyph].width
                isOther[index] = set[glyph] != glyphs[Int(units[index] - 0x20)]
            }
        }
        return (widths, isOther)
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
