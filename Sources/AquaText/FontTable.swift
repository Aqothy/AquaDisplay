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

    private static let maxCachedFonts = 128
    private static let cache = Mutex(CacheState())
    private static let printableASCII: Range<UInt16> = 0x20..<0x7F

    let font: CTFont
    let metrics: LineFontMetrics
    /// The widths of the ASCII characters.
    let letterWidths: [Float]
    /// The width that all of them have, or 0.
    let columnWidth: CGFloat
    /// What any of them paints, from where it starts on the baseline.
    let letterInk: CGRect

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
        let hasAll = CTFontGetGlyphsForCharacters(font, ascii, &glyphs, ascii.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, ascii.count)
        letterWidths = [Float](repeating: 0, count: Int(Self.printableASCII.lowerBound)) + advances.map { Float($0.width) } + [0]
        let first = advances[0].width
        columnWidth = hasAll && first > 0 && advances.allSatisfy { abs($0.width - first) <= 0.01 } ? first : 0
        letterInk = CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, nil, ascii.count)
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
