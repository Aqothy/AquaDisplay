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

    /// The overhang of lines set in the fonts of `tables`, on baselines up to `raise` higher and `drop`
    /// lower, with backgrounds that reach `backgroundInsets` past their text.
    init(
        of tables: [FontWidthTable], hasTallGlyphs: Bool, fixedLineHeight: CGFloat?,
        lineMetrics: [LineFontMetrics] = [], raise: CGFloat = 0, drop: CGFloat = 0, backgroundInsets: TextEdgeInsets? = nil
    ) {
        for table in tables {
            // What any script, or three stacked marks, needs in the system's fonts.
            let size = hasTallGlyphs ? CTFontGetSize(table.font) : 0
            formMax(
                above: table.overhang.above + 0.5 * size, below: table.overhang.below + 0.8 * size,
                sides: hasTallGlyphs || table.hasASCIILigatures ? .infinity : table.overhang.sides)
        }
        if let backgroundInsets {
            backgroundSides = backgroundInsets.horizontal + 1
            formMax(above: backgroundInsets.vertical + 1, below: backgroundInsets.vertical + 1, sides: backgroundSides)
        }
        if let fixedLineHeight {
            // Text is centered in its line, so it leaves a line that is too low on both sides.
            var metrics = lineMetrics.reduce(into: LineFontMetrics.zero) { $0.formMax($1) }
            for table in tables {
                var shifted = table.baseMetrics
                shifted.ascent += Float(raise)
                shifted.descent += Float(drop)
                metrics.formMax(shifted)
            }
            let excess = max(0, (CGFloat(metrics.ascent + metrics.descent) - fixedLineHeight) / 2)
            above += excess
            below += excess
        }
    }

    /// Characters whose glyphs can rise or hang further than `FontWidthTable.overhang`: stacked marks,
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

// Process-wide cached ASCII glyph advance, kerning, and metric table per CTFont.
final class FontWidthTable: @unchecked Sendable {
    private struct CacheKey: Hashable {
        let name: String
        let sizeBits: UInt64
        let traits: UInt32
    }

    // Per-font lock so concurrent workers requesting the same uncached font build once.
    private final class Slot: @unchecked Sendable {
        let font: CTFont
        let table = Mutex<FontWidthTable?>(nil)

        init(font: CTFont) {
            self.font = font
        }
    }

    private struct CacheState {
        var byPointer: [ObjectIdentifier: FontWidthTable] = [:]
        var slots: [CacheKey: [Slot]] = [:]
        var slotCount = 0
        var generation: UInt64 = 0
    }

    private static let maxCachedFonts = 128
    private static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
    private static let tableCache = Mutex<CacheState>(CacheState())

    struct SparseWordEntry: Sendable {
        let widths: [Float]
        let metrics: [LineFontMetrics]
    }

    private static let maxSparseWords = 2_048
    private let sparseWords = Mutex<[[UInt16]: SparseWordEntry]>([:])

    func cachedSparseWord(for key: [UInt16]) -> SparseWordEntry? {
        sparseWords.withLock { $0[key] }
    }

    func storeSparseWord(_ entry: SparseWordEntry, for key: [UInt16]) {
        sparseWords.withLock { cache in
            guard cache[key] == nil else { return }
            if cache.count >= Self.maxSparseWords { cache.removeAll(keepingCapacity: true) }
            cache[key] = entry
        }
    }

    static let asciiCount = 128

    @inline(__always) static func kernIndex(_ first: Int, _ second: Int) -> Int {
        first &* asciiCount &+ second
    }

    let font: CTFont
    let baseMetrics: LineFontMetrics
    /// How far letters, accented ones too, paint past this font's ascent and descent, and past their own sides. The font
    /// may leave some to another one.
    let overhang: (above: CGFloat, below: CGFloat, sides: CGFloat)
    let isMonospace: Bool
    let uniformASCIIAdvance: CGFloat
    let asciiWidths: [Float]
    let asciiGlyphs: [CGGlyph]
    let asciiKern: [Float]
    let hasASCIIKerning: Bool
    let hasASCIILigatures: Bool
    /// What `raisedColonShift` adds for the character before a colon and for the one after it.
    private let raisedColonShifts: (before: [Float], after: [Float])

    static func table(for font: TextFont) -> FontWidthTable {
        table(for: font.font)
    }

    static func table(for font: CTFont) -> FontWidthTable {
        let ptrID = ObjectIdentifier(font)
        if let hit = tableCache.withLock({ $0.byPointer[ptrID] }) {
            return hit
        }
        let name = CTFontCopyPostScriptName(font) as String
        let size = CTFontGetSize(font)
        let traits = CTFontGetSymbolicTraits(font).rawValue
        let key = CacheKey(name: name, sizeBits: Double(size).bitPattern, traits: traits)
        let (slot, generation) = tableCache.withLock { state -> (Slot, UInt64) in
            if let existing = state.slots[key]?.first(where: { CFEqual($0.font, font) }) {
                return (existing, state.generation)
            }
            if state.slotCount >= Self.maxCachedFonts {
                state.byPointer.removeAll(keepingCapacity: true)
                state.slots.removeAll(keepingCapacity: true)
                state.slotCount = 0
                state.generation &+= 1
            }
            let slot = Slot(font: font)
            state.slots[key, default: []].append(slot)
            state.slotCount += 1
            return (slot, state.generation)
        }
        let table = slot.table.withLock { cached in
            if let cached { return cached }
            let built = FontWidthTable(font: font)
            cached = built
            return built
        }
        // `table` retains `slot.font` while cached in `byPointer`, preventing ObjectIdentifier ABA reuse.
        if slot.font === font {
            tableCache.withLock { state in
                if state.generation == generation {
                    state.byPointer[ptrID] = table
                }
            }
        }
        return table
    }

    private init(font: CTFont) {
        self.font = font
        self.baseMetrics = LineFontMetrics(font: font)
        self.overhang = Self.measureOverhang(of: font, baseMetrics)
        let traits = CTFontGetSymbolicTraits(font)
        self.isMonospace = traits.contains(.traitMonoSpace)

        let ascii: [UInt16] = Array(0x20..<0x7F)
        let count = ascii.count
        var widths = [Float](repeating: 0, count: Self.asciiCount)
        var glyphTable = [CGGlyph](repeating: 0, count: Self.asciiCount)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var advs = [CGSize](repeating: .zero, count: count)
        let allMapped = CTFontGetGlyphsForCharacters(font, ascii, &glyphs, count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advs, count)
        let firstAdv = advs.first?.width ?? 0
        var uniform = allMapped && firstAdv > 0
        for i in 0..<count {
            let adv = advs[i].width
            let code = Int(ascii[i])
            widths[code] = Float(adv)
            glyphTable[code] = glyphs[i]
            if abs(adv - firstAdv) > 0.01 { uniform = false }
        }
        self.asciiWidths = widths
        self.asciiGlyphs = glyphTable
        self.uniformASCIIAdvance = uniform ? firstAdv : 0

        let hasPositioningTables =
            CTFontCopyTable(font, CTFontTableTag(kCTFontTableGPOS), []) != nil
            || CTFontCopyTable(font, CTFontTableTag(kCTFontTableKern), []) != nil
            || CTFontCopyTable(font, CTFontTableTag(kCTFontTableKerx), []) != nil
            || CTFontCopyTable(font, CTFontTableTag(kCTFontTableMorx), []) != nil
        if !hasPositioningTables {
            self.asciiKern = []
            self.hasASCIIKerning = false
            self.raisedColonShifts = ([], [])
            self.hasASCIILigatures = Self.probesASCIILigatures(font: font, glyphTable: glyphTable)
            return
        }

        if self.isMonospace {
            let probe = "AVToTaWaVeYoLT,.:\";'fi12:34"
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: probe, attributes: [Self.fontKey: font]))
            let expected = probe.utf16.reduce(0.0) { $0 + Double(widths[Int($1)]) }
            let actual = CTLineGetTypographicBounds(line, nil, nil, nil)
            if abs(actual - expected) < 1e-4 {
                self.asciiKern = []
                self.hasASCIIKerning = false
                self.raisedColonShifts = ([], [])
                self.hasASCIILigatures = Self.probesASCIILigatures(
                    font: font, glyphTable: glyphTable)
                return
            }
        }

        // Keeps a pair apart from the next. Some fonts kern letters with it, so only what comes before the second
        // letter of a pair is measured.
        let separator: UInt16 = 0x0D

        var kern = [Float](repeating: 0, count: Self.asciiCount * Self.asciiCount)
        var anyKern = false
        var swapsGlyphs = false
        // Keep each batched CTLine below Core Text's 10,240-unit long-mode threshold.
        let rowsPerBatch = 6
        var rowStart = 0
        var units: [UInt16] = []
        units.reserveCapacity(rowsPerBatch * count * 3)
        while rowStart < count {
            let rowEnd = min(count, rowStart + rowsPerBatch)
            units.removeAll(keepingCapacity: true)
            for ri in rowStart..<rowEnd {
                let a = ascii[ri]
                for b in ascii {
                    units.append(a)
                    units.append(b)
                    units.append(separator)
                }
            }
            let (unitAdv, unitGlyphs) = Self.shape(units, font: font)
            var off = 0
            for ri in rowStart..<rowEnd {
                let a = Int(ascii[ri])
                for b in ascii {
                    let bi = Int(b)
                    if unitGlyphs[off] != glyphTable[a] || unitGlyphs[off + 1] != glyphTable[bi] { swapsGlyphs = true }
                    let k = Float(unitAdv[off] - Double(widths[a]))
                    if abs(k) > 1e-5 {
                        kern[Self.kernIndex(a, bi)] = k
                        anyKern = true
                    }
                    off += 3
                }
            }
            rowStart = rowEnd
        }
        self.asciiKern = anyKern ? kern : []
        self.hasASCIIKerning = anyKern
        self.hasASCIILigatures = swapsGlyphs || Self.probesASCIILigatures(font: font, glyphTable: glyphTable)

        // "A:0" and "0:A" for every character that raises a colon, with "0" first.
        let raising = ascii.filter { Self.raisesColon(Int($0)) }
        let triples: [UInt16] = raising.flatMap { [$0, 0x3A, 0x30, separator, 0x30, 0x3A, $0, separator] }
        let advances = Self.shape(triples, font: font).advances
        func shift(_ first: Int) -> Float {
            let (a, b) = (Int(triples[first]), Int(triples[first + 2]))
            let pairs = widths[a] + kern[Self.kernIndex(a, 0x3A)] + widths[0x3A] + kern[Self.kernIndex(0x3A, b)]
            return Float(advances[first] + advances[first + 1]) - pairs
        }
        var shifts = (before: [Float](repeating: 0, count: Self.asciiCount), after: [Float](repeating: 0, count: Self.asciiCount))
        for (index, unit) in raising.enumerated() {
            shifts.before[Int(unit)] = shift(8 * index)
            shifts.after[Int(unit)] = shift(8 * index + 4) - shift(4)
        }
        self.raisedColonShifts = shifts
    }

    /// The widths and glyphs Core Text gives `units` in one line.
    private static func shape(_ units: [UInt16], font: CTFont) -> (advances: [Double], glyphs: [CGGlyph]) {
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: String(decoding: units, as: UTF16.self), attributes: [Self.fontKey: font]))
        var result = [Double](repeating: 0, count: units.count)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetAdvances(run, CFRange(), &advances)
            CTRunGetStringIndices(run, CFRange(), &indices)
            var runGlyphs = [CGGlyph](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(), &runGlyphs)
            for i in 0..<count {
                result[indices[i]] += Double(advances[i].width)
                glyphs[indices[i]] = runGlyphs[i]
            }
        }
        return (result, glyphs)
    }

    /// How wide Core Text makes the ASCII character at `index` of `units`, given the ones beside it in `kerned`.
    @inline(__always)
    func asciiWidth(at index: Int, in units: [UInt16], kerned: Range<Int>) -> Float {
        let code = Int(units[index])
        guard index + 1 < kerned.upperBound, units[index + 1] < Self.asciiCount else { return asciiWidths[code] }
        let next = Int(units[index + 1])
        let width = asciiWidths[code] + asciiKern[Self.kernIndex(code, next)]
        return code == 0x3A && kerned.contains(index - 1) ? width + raisedColonShift(Int(units[index - 1]), next) : width
    }

    /// The system font raises a colon that stands between two of these characters, as in "12:30".
    static func raisesColon(_ unit: Int) -> Bool { (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit) }

    /// How much wider a colon between `before` and `after` makes its line than the kerning of its pairs says.
    func raisedColonShift(_ before: Int, _ after: Int) -> Float {
        guard Self.raisesColon(before), Self.raisesColon(after) else { return 0 }
        return raisedColonShifts.before[before] + raisedColonShifts.after[after]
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

    // Detects both N-to-1 typographic ligatures (fi, fl) and N-to-N monospace calt ligatures
    // (such as Fira Code / JetBrains Mono ->, ===, !==) by comparing shaped glyph IDs.
    private static func probesASCIILigatures(font: CTFont, glyphTable: [CGGlyph]) -> Bool {
        let probe = "fi fl ff ffi ffl -> === !== <= >="
        let units = Array(probe.utf16)
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: probe, attributes: [Self.fontKey: font]))
        guard CTLineGetGlyphCount(line) == units.count else { return true }
        var offset = 0
        for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var runGlyphs = [CGGlyph](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(), &runGlyphs)
            for i in 0..<count {
                if offset >= units.count || runGlyphs[i] != glyphTable[Int(units[offset])] {
                    return true
                }
                offset += 1
            }
        }
        return offset != units.count
    }

    /// Core Text's default paragraph style sets this many tab stops...
    static let coreTextTabStopCount: CGFloat = 12
    /// ...this many points apart.
    static let coreTextTabInterval: CGFloat = 28

    @inline(__always)
    static func nextTabX(after x: CGFloat, tabInterval: CGFloat) -> CGFloat {
        (floor((x + 0.001) / tabInterval) + 1) * tabInterval
    }

    @inline(__always)
    static func isTrailingWhitespace(_ u: UInt16) -> Bool {
        u == 0x20 || u == 0x09 || u == 0xA0 || u == 0x1680
            || (u >= 0x2000 && u <= 0x200A)
            || u == 0x202F || u == 0x205F || u == 0x3000
    }

    @inline(__always)
    static func isBreakableWhitespace(_ u: UInt16) -> Bool {
        isTrailingWhitespace(u) && !isNonBreakingSpace(u)
    }

    @inline(__always)
    static func isNonBreakingSpace(_ u: UInt16) -> Bool { u == 0xA0 || u == 0x202F }

    @inline(__always)
    static func isInvisibleAtLineEnd(_ u: UInt16) -> Bool {
        isTrailingWhitespace(u) || TextLayoutEngine.endsLine(u) || isTrailingIgnorable(u)
    }

    @inline(__always)
    static func isTrailingIgnorable(_ u: UInt16) -> Bool {
        u == 0x00AD || (u >= 0x200B && u <= 0x200F) || (u >= 0x2060 && u <= 0x206F) || u == 0xFEFF
            || (u < 0x20 && u != 0x09) || (u >= 0x7F && u <= 0x9F)
    }
}
