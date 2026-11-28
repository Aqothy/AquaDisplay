import CoreGraphics
import CoreText
import Foundation
import Synchronization

public struct LineFontMetrics: Hashable, Sendable {
    public var ascent: Float
    public var descent: Float
    public var leading: Float

    public static let zero = LineFontMetrics(ascent: 0, descent: 0, leading: 0)

    public init(ascent: Float, descent: Float, leading: Float) {
        self.ascent = ascent
        self.descent = descent
        self.leading = leading
    }

    public init(font: CTFont) {
        self.ascent = Float(CTFontGetAscent(font))
        self.descent = Float(CTFontGetDescent(font))
        self.leading = Float(CTFontGetLeading(font))
    }

    @inline(__always)
    public mutating func formMax(_ other: LineFontMetrics) {
        if other.ascent > ascent { ascent = other.ascent }
        if other.descent > descent { descent = other.descent }
        if other.leading > leading { leading = other.leading }
    }

    @inline(__always)
    public var lineHeight: CGFloat {
        ceil(CGFloat(ascent) + CGFloat(descent) + CGFloat(leading))
    }

    @inline(__always)
    public var isZero: Bool {
        ascent == 0 && descent == 0 && leading == 0
    }
}

public final class FontWidthTable: @unchecked Sendable {
    private struct CacheKey: Hashable {
        let name: String
        let sizeBits: UInt64
        let traits: UInt32
    }

    private struct NonASCIICache {
        var clusters: [String: (width: Float, metrics: LineFontMetrics)] = [:]
        var pairKern: [String: Float] = [:]
        var bmpClusters: [UInt16: (width: Float, metrics: LineFontMetrics)] = [:]
        var bmpPairKern: [UInt32: Float] = [:]
    }

    // Per-font lock so concurrent workers requesting the same uncached font build once.
    private final class Slot: @unchecked Sendable {
        let font: CTFont
        let table = Mutex<FontWidthTable?>(nil)

        init(font: CTFont) {
            self.font = font
        }
    }

    private static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
    private static let tableCache = Mutex<[CacheKey: [Slot]]>([:])

    public let font: CTFont
    public let baseMetrics: LineFontMetrics
    public let isMonospace: Bool
    public let uniformASCIIAdvance: CGFloat
    public let asciiWidths: [Float]
    public let asciiGlyphs: [CGGlyph]
    public let asciiKern: [Float]
    public let hasASCIIKerning: Bool
    public let hasASCIILigatures: Bool
    // ASCII characters with 3-char contextual width shifts (e.g. SF Pro `:` between digits).
    public let contextualASCIIChars: Set<UInt16>

    private let nonASCII = Mutex<NonASCIICache>(NonASCIICache())

    public static func table(for font: CanvasFont) -> FontWidthTable {
        table(for: font.font)
    }

    public static func table(for font: CTFont) -> FontWidthTable {
        let name = CTFontCopyPostScriptName(font) as String
        let size = CTFontGetSize(font)
        let traits = CTFontGetSymbolicTraits(font).rawValue
        let key = CacheKey(name: name, sizeBits: Double(size).bitPattern, traits: traits)
        let slot = tableCache.withLock { entries in
            if let slot = entries[key]?.first(where: { CFEqual($0.font, font) }) { return slot }
            let slot = Slot(font: font)
            entries[key, default: []].append(slot)
            return slot
        }
        return slot.table.withLock { table in
            if let table { return table }
            let built = FontWidthTable(font: font)
            table = built
            return built
        }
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

        var kern = [Float](repeating: 0, count: 128 * 128)
        var anyKern = false

        if self.isMonospace {
            let probe = "AVToTaWaVeYoLT,.:\";'fi12:34"
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: probe, attributes: [Self.fontKey: font]))
            let expected = probe.utf16.reduce(0.0) { $0 + Double(widths[Int($1)]) }
            let actual = CTLineGetTypographicBounds(line, nil, nil, nil)
            if abs(actual - expected) < 1e-4 {
                self.asciiKern = kern
                self.hasASCIIKerning = false
                self.hasASCIILigatures = false
                self.contextualASCIIChars = []
                return
            }
        }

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
                var ra = [CGSize](repeating: .zero, count: gc)
                var ridx = [CFIndex](repeating: 0, count: gc)
                CTRunGetAdvances(run, CFRange(), &ra)
                CTRunGetStringIndices(run, CFRange(), &ridx)
                for m in 0..<gc { unitAdv[ridx[m]] += Double(ra[m].width) }
            }
            var off = 0
            for ri in rowStart..<rowEnd {
                let a = Int(ascii[ri])
                for b in ascii {
                    let bi = Int(b)
                    let k = Float((unitAdv[off] + unitAdv[off + 1]) - Double(widths[a]) - Double(widths[bi]))
                    if abs(k) > 1e-5 {
                        kern[a * 128 + bi] = k
                        anyKern = true
                    }
                    off += 3
                }
            }
            rowStart = rowEnd
        }
        self.asciiKern = kern
        self.hasASCIIKerning = anyKern

        // Use CTRunGetPositions + CTRunGetTypographicBounds so GPOS/calt shifts are caught.
        var contextual: Set<UInt16> = []
        let contexts: [(UInt16, UInt16)] = [(0x31, 0x32), (0x30, 0x30), (0x41, 0x41), (0x61, 0x61), (0x66, 0x69)]
        var probeUnits: [UInt16] = []
        probeUnits.reserveCapacity(contexts.count * count * 4)
        var probeMeta: [(UInt16, UInt16, UInt16)] = []
        probeMeta.reserveCapacity(contexts.count * count)
        for (l, r) in contexts {
            for c in ascii {
                probeUnits.append(l)
                probeUnits.append(c)
                probeUnits.append(r)
                probeUnits.append(0xFFFC)
                probeMeta.append((l, c, r))
            }
        }
        let probeStr = String(utf16CodeUnits: probeUnits, count: probeUnits.count)
        let probeLine = CTLineCreateWithAttributedString(
            NSAttributedString(string: probeStr, attributes: [Self.fontKey: font]))
        var probeAdv = [Double](repeating: 0, count: probeUnits.count)
        for run in (CTLineGetGlyphRuns(probeLine) as? [CTRun] ?? []) {
            let gc = CTRunGetGlyphCount(run)
            guard gc > 0 else { continue }
            var pos = [CGPoint](repeating: .zero, count: gc)
            var ridx = [CFIndex](repeating: 0, count: gc)
            CTRunGetPositions(run, CFRange(), &pos)
            CTRunGetStringIndices(run, CFRange(), &ridx)
            let rw = CTRunGetTypographicBounds(run, CFRange(), nil, nil, nil)
            let right = Double(pos[0].x) + rw
            for m in 0..<gc {
                probeAdv[ridx[m]] += (m + 1 < gc) ? Double(pos[m + 1].x - pos[m].x) : (right - Double(pos[m].x))
            }
        }
        for (idx, (l, c, r)) in probeMeta.enumerated() {
            let off = idx * 4
            let actual = probeAdv[off] + probeAdv[off + 1] + probeAdv[off + 2]
            let predicted =
                Double(widths[Int(l)]) + Double(widths[Int(c)]) + Double(widths[Int(r)])
                + Double(kern[Int(l) * 128 + Int(c)]) + Double(kern[Int(c) * 128 + Int(r)])
            if abs(actual - predicted) > 0.005 {
                contextual.insert(c)
            }
        }
        self.contextualASCIIChars = contextual
        let ligProbe = "fi fl ff ffi ffl"
        let ligLine = CTLineCreateWithAttributedString(
            NSAttributedString(string: ligProbe, attributes: [Self.fontKey: font]))
        self.hasASCIILigatures = CTLineGetGlyphCount(ligLine) != ligProbe.utf16.count
    }

    public func nonASCIICluster(_ s: String) -> (width: Float, metrics: LineFontMetrics) {
        if let hit = nonASCII.withLock({ $0.clusters[s] }) {
            return hit
        }
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: s, attributes: [Self.fontKey: font]))
        let w = Float(CTLineGetTypographicBounds(line, nil, nil, nil))
        var m = LineFontMetrics.zero
        for run in (CTLineGetGlyphRuns(line) as? [CTRun] ?? []) {
            var a: CGFloat = 0
            var d: CGFloat = 0
            var l: CGFloat = 0
            _ = CTRunGetTypographicBounds(run, CFRange(), &a, &d, &l)
            m.formMax(LineFontMetrics(ascent: Float(a), descent: Float(d), leading: Float(l)))
        }
        let value = (w, m)
        nonASCII.withLock { $0.clusters[s] = value }
        return value
    }

    public func bmpCluster(
        _ u: UInt16, local: inout [UInt16: (width: Float, metrics: LineFontMetrics)]
    ) -> (width: Float, metrics: LineFontMetrics) {
        if let hit = local[u] { return hit }
        if let hit = nonASCII.withLock({ $0.bmpClusters[u] }) {
            local[u] = hit
            return hit
        }
        let s = String(utf16CodeUnits: [u], count: 1)
        let value = nonASCIICluster(s)
        nonASCII.withLock { $0.bmpClusters[u] = value }
        local[u] = value
        return value
    }

    public func bmpPairKern(
        _ a: UInt16, _ b: UInt16, widthA: Float, widthB: Float, local: inout [UInt32: Float]
    ) -> Float {
        let key = (UInt32(a) << 16) | UInt32(b)
        if let hit = local[key] { return hit }
        if let hit = nonASCII.withLock({ $0.bmpPairKern[key] }) {
            local[key] = hit
            return hit
        }
        let s = String(utf16CodeUnits: [a, b], count: 2)
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: s, attributes: [Self.fontKey: font]))
        let w = Float(CTLineGetTypographicBounds(line, nil, nil, nil))
        let k = w - widthA - widthB
        nonASCII.withLock { $0.bmpPairKern[key] = k }
        local[key] = k
        return k
    }

    public func nonASCIIPairKern(_ a: String, _ b: String, widthA: Float, widthB: Float) -> Float {
        let key = a + "\u{0}" + b
        if let hit = nonASCII.withLock({ $0.pairKern[key] }) {
            return hit
        }
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: a + b, attributes: [Self.fontKey: font]))
        let w = Float(CTLineGetTypographicBounds(line, nil, nil, nil))
        let k = w - widthA - widthB
        nonASCII.withLock { $0.pairKern[key] = k }
        return k
    }

    @inline(__always)
    public static func nextTabX(after x: CGFloat, tabInterval: CGFloat, fallbackAdvance: CGFloat) -> CGFloat {
        guard tabInterval > 0 else { return x + fallbackAdvance }
        return (floor((x + 0.001) / tabInterval) + 1) * tabInterval
    }

    // Core Text's default paragraph style defines 12 stops at 28 pt (up to 336 pt) and zero advance beyond.
    @inline(__always)
    public static func coreTextTabStop(after x: Double, tabInterval: CGFloat) -> Double {
        if tabInterval > 0 {
            let interval = Double(tabInterval)
            return (floor((x + 0.001) / interval) + 1) * interval
        }
        guard x < 336.0 - 1e-4 else { return x }
        return (floor((x + 1e-4) / 28.0) + 1) * 28.0
    }

    @inline(__always)
    public static func isTrailingWhitespace(_ u: UInt16) -> Bool {
        u == 0x20 || u == 0x09 || u == 0xA0 || u == 0x1680
            || (u >= 0x2000 && u <= 0x200A)
            || u == 0x202F || u == 0x205F || u == 0x3000
    }

    @inline(__always)
    public static func isBreakableWhitespace(_ u: UInt16) -> Bool {
        isTrailingWhitespace(u) && u != 0xA0 && u != 0x202F
    }

    @inline(__always)
    public static func isTrailingIgnorable(_ u: UInt16) -> Bool {
        u == 0x00AD || (u >= 0x200B && u <= 0x200F) || (u >= 0x2060 && u <= 0x206F) || u == 0xFEFF
            || (u < 0x20 && u != 0x09) || (u >= 0x7F && u <= 0x9F)
    }

    @inline(__always)
    public static func scalarNeedsInContextShaping(_ v: UInt32) -> Bool {
        if v >= 0x0080 && v <= 0x009F { return true }
        if v < 0x0300 { return false }
        if v <= 0x036F { return true }
        if v >= 0x0590 && v <= 0x109F { return true }
        if v >= 0x1100 && v <= 0x11FF { return true }
        if v >= 0x1700 && v <= 0x1CFF { return true }
        if v >= 0x1DC0 && v <= 0x1DFF { return true }
        if v >= 0x200B && v <= 0x206F { return true }
        if v >= 0x20D0 && v <= 0x20FF { return true }
        if v >= 0xA800 && v <= 0xABFF { return true }
        if v >= 0xFB1D && v <= 0xFDFF { return true }
        if v >= 0xFE00 && v <= 0xFEFF { return true }
        if v >= 0x10800 && v <= 0x11FFF { return true }
        if v >= 0x1E800 && v <= 0x1EDFF { return true }
        if v >= 0xE0000 && v <= 0xE007F { return true }
        return false
    }
}
