import CoreGraphics
import CoreText
import Foundation

@testable import AquaText

struct TextTestRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: Range<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound)
        return range.lowerBound + Int(next() % span)
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[int(in: 0..<items.count)]
    }
}

enum TextTestFonts {
    static let body: TextFont = {
        let font =
            CTFontCreateUIFontForLanguage(.system, 15, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, 15, nil)
        return TextFont(font: font)
    }()

    static let code: TextFont = {
        let font =
            CTFontCreateUIFontForLanguage(.userFixedPitch, 13, nil)
            ?? CTFontCreateWithName("Menlo-Regular" as CFString, 13, nil)
        return TextFont(font: font)
    }()

    static var codeTabInterval: CGFloat {
        var zero: UniChar = 0x30
        var glyph: CGGlyph = 0
        CTFontGetGlyphsForCharacters(code.font, &zero, &glyph, 1)
        return 4 * CGFloat(CTFontGetAdvancesForGlyphs(code.font, .horizontal, &glyph, nil, 1))
    }

    static let blackColors: TextColorMap = {
        let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        return TextColorMap(primary: black, secondary: black, tertiary: black)
    }()
}
