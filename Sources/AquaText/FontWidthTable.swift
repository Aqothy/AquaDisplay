import CoreGraphics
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

    let font: CTFont
    let baseMetrics: LineFontMetrics
    let isMonospace: Bool
    let uniformASCIIAdvance: CGFloat
    let asciiWidths: [Float]
    let asciiGlyphs: [CGGlyph]
    let asciiKern: [Float]
    let hasASCIIKerning: Bool
    let hasASCIILigatures: Bool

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
        let traits = CTFontGetSymbolicTraits(font)
        self.isMonospace = traits.contains(.traitMonoSpace)

        let ascii: [UInt16] = Array(0x20..<0x7F)
        let count = ascii.count
        var widths = [Float](repeating: 0, count: 128)
        var glyphTable = [CGGlyph](repeating: 0, count: 128)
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

        if self.isMonospace {
            let probe = "AVToTaWaVeYoLT,.:\";'fi12:34"
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: probe, attributes: [Self.fontKey: font]))
            let expected = probe.utf16.reduce(0.0) { $0 + Double(widths[Int($1)]) }
            let actual = CTLineGetTypographicBounds(line, nil, nil, nil)
            if abs(actual - expected) < 1e-4 {
                self.asciiKern = []
                self.hasASCIIKerning = false
                self.hasASCIILigatures = Self.probesASCIILigatures(
                    font: font, glyphTable: glyphTable)
                return
            }
        }

        var kern = [Float](repeating: 0, count: 128 * 128)
        var anyKern = false

        // Keep each batched CTLine below Core Text's 10,240-unit long-mode threshold.
        let rowsPerBatch = 6
        var rowStart = 0
        while rowStart < count {
            let rowEnd = min(count, rowStart + rowsPerBatch)
            var units: [UInt16] = []
            units.reserveCapacity((rowEnd - rowStart) * count * 3)
            for ri in rowStart..<rowEnd {
                let a = ascii[ri]
                for b in ascii {
                    units.append(a)
                    units.append(b)
                    units.append(0xFFFC)
                }
            }
            let str = String(utf16CodeUnits: units, count: units.count)
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: str, attributes: [Self.fontKey: font]))
            var unitAdv = [Double](repeating: 0, count: units.count)
            for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
                let gc = CTRunGetGlyphCount(run)
                guard gc > 0 else { continue }
                if let advPtr = CTRunGetAdvancesPtr(run), let idxPtr = CTRunGetStringIndicesPtr(run)
                {
                    for m in 0..<gc { unitAdv[idxPtr[m]] += Double(advPtr[m].width) }
                } else {
                    var ra = [CGSize](repeating: .zero, count: gc)
                    var ridx = [CFIndex](repeating: 0, count: gc)
                    CTRunGetAdvances(run, CFRange(), &ra)
                    CTRunGetStringIndices(run, CFRange(), &ridx)
                    for m in 0..<gc { unitAdv[ridx[m]] += Double(ra[m].width) }
                }
            }
            var off = 0
            for ri in rowStart..<rowEnd {
                let a = Int(ascii[ri])
                for b in ascii {
                    let bi = Int(b)
                    let k = Float(
                        (unitAdv[off] + unitAdv[off + 1]) - Double(widths[a]) - Double(widths[bi]))
                    if abs(k) > 1e-5 {
                        kern[a * 128 + bi] = k
                        anyKern = true
                    }
                    off += 3
                }
            }
            rowStart = rowEnd
        }
        self.asciiKern = anyKern ? kern : []
        self.hasASCIIKerning = anyKern
        self.hasASCIILigatures = Self.probesASCIILigatures(font: font, glyphTable: glyphTable)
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

    @inline(__always)
    static func nextTabX(after x: CGFloat, tabInterval: CGFloat, fallbackAdvance: CGFloat)
        -> CGFloat
    {
        guard tabInterval > 0 else { return x + fallbackAdvance }
        return (floor((x + 0.001) / tabInterval) + 1) * tabInterval
    }

    @inline(__always)
    static func isTrailingWhitespace(_ u: UInt16) -> Bool {
        u == 0x20 || u == 0x09 || u == 0xA0 || u == 0x1680
            || (u >= 0x2000 && u <= 0x200A)
            || u == 0x202F || u == 0x205F || u == 0x3000
    }

    @inline(__always)
    static func isBreakableWhitespace(_ u: UInt16) -> Bool {
        isTrailingWhitespace(u) && u != 0xA0 && u != 0x202F
    }

    @inline(__always)
    static func isTrailingIgnorable(_ u: UInt16) -> Bool {
        u == 0x00AD || (u >= 0x200B && u <= 0x200F) || (u >= 0x2060 && u <= 0x206F) || u == 0xFEFF
            || (u < 0x20 && u != 0x09) || (u >= 0x7F && u <= 0x9F)
    }
}
