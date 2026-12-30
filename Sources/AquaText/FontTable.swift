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

/// How far glyphs can paint past the edges of their line, in points.
package struct GlyphOverhang: Sendable {
    /// At least 2 points, as antialiasing also spreads.
    package private(set) var above: CGFloat = 2
    package private(set) var below: CGFloat = 2
    /// Past either side. Infinite if not known: then a line paints as wide as its item is, which only takes memory.
    package private(set) var sides: CGFloat = 2
    /// How far backgrounds alone reach past either side, or 0 without any.
    package private(set) var backgroundSides: CGFloat = 0

    init() {}

    /// The overhang of text set in `runs`.
    init(of runs: some Sequence<StyledRun>, hasTallGlyphs: Bool) {
        for run in runs {
            let table = FontTable.table(for: run.font)
            // What any script, or three stacked marks, needs in the system's fonts.
            let size = hasTallGlyphs ? CTFontGetSize(table.font) : 0
            formMax(
                above: table.overhang.above + 0.5 * size, below: table.overhang.below + 0.8 * size,
                sides: hasTallGlyphs ? .infinity : table.overhang.sides)
            guard run.style.backgroundColor != nil else { continue }
            let insets = run.style.backgroundInsets
            backgroundSides = max(backgroundSides, insets.horizontal + 1)
            formMax(above: insets.vertical + 1, below: insets.vertical + 1, sides: backgroundSides)
        }
    }

    /// Text is centered in lines of a fixed height, so it leaves those that are too low for `metrics` on both sides.
    func inLines(of height: CGFloat?, metrics: LineFontMetrics) -> GlyphOverhang {
        guard let height else { return self }
        let excess = max(0, (CGFloat(metrics.ascent + metrics.descent) - height) / 2)
        var overhang = self
        overhang.above += excess
        overhang.below += excess
        return overhang
    }

    /// Characters whose glyphs can rise or hang further than `FontTable.overhang`: stacked marks,
    /// complex scripts, and symbols that come from other fonts.
    static func isTall(_ unit: UInt16) -> Bool {
        switch unit {
        case 0..<0x200, 0x370..<0x460, 0x48A..<0x530, 0x1E00..<0x1F00, 0x2010..<0x2028, 0x2E80..<0xA000,
            0xAC00..<0xD800, 0xD83C..<0xFB00, 0xFE0F, 0xFF00...:
            false
        default: true
        }
    }

    mutating func formMax(_ other: GlyphOverhang) {
        formMax(above: other.above, below: other.below, sides: other.sides)
        backgroundSides = max(backgroundSides, other.backgroundSides)
    }

    private mutating func formMax(above: CGFloat, below: CGFloat, sides: CGFloat) {
        self.above = max(self.above, above)
        self.below = max(self.below, below)
        self.sides = max(self.sides, sides)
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
    private static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
    private static let cache = Mutex(CacheState())
    private static let printableASCII: Range<UInt16> = 0x20..<0x7F

    let font: CTFont
    let metrics: LineFontMetrics
    /// The widths of the ASCII characters.
    let letterWidths: [Float]
    /// The width that all of them have, or 0.
    let columnWidth: CGFloat
    /// How far letters, accented ones too, paint past this font's ascent and descent, and past their own sides. The font
    /// may leave some to another one.
    let overhang: (above: CGFloat, below: CGFloat, sides: CGFloat)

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
        overhang = Self.measureOverhang(of: font, metrics)
    }

    private static func measureOverhang(
        of font: CTFont, _ metrics: LineFontMetrics
    ) -> (above: CGFloat, below: CGFloat, sides: CGFloat) {
        // The letters that reach furthest in the system's fonts.
        let letters = String(decoding: 0x21..<0x7F, as: UTF8.self) + "ǺẲỄǛṨÅṌŮĪĥÇģỵȚḐḀЙƒ"
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: letters, attributes: [Self.fontKey: font]))
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        var sides: CGFloat = 0
        for letter in letters {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(letter), attributes: [Self.fontKey: font]))
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            if !ink.isNull { sides = max(sides, -ink.minX, ink.maxX - CTLineGetTypographicBounds(line, nil, nil, nil)) }
        }
        // With a point for antialiasing.
        return (
            max(0, ink.maxY - CGFloat(metrics.ascent)) + 1, max(0, -ink.minY - CGFloat(metrics.descent)) + 1, sides + 1
        )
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
