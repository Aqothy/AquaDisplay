import CoreGraphics
import CoreText
import Foundation
import Testing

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

enum TextTestRender {
    static func bitmapContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    static func pixels(_ context: CGContext) -> [UInt8] {
        guard let data = context.data else { return [] }
        return Array(
            UnsafeBufferPointer(
                start: data.assumingMemoryBound(to: UInt8.self),
                count: context.bytesPerRow * context.height))
    }

    static func drawTopDown(
        _ layout: TextLayout, origin: CGPoint, width: Int, height: Int, scale: Int,
        colors: any TextColorResolving
    ) throws -> CGContext {
        let ctx = try #require(bitmapContext(width: width, height: height))
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.translateBy(x: 0, y: CGFloat(height) / CGFloat(scale))
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let clip = CGRect(
            x: 0, y: 0, width: CGFloat(width) / CGFloat(scale),
            height: CGFloat(height) / CGFloat(scale))
        TextRenderer.draw(layout, at: origin, clip: clip, colors: colors, in: ctx)
        return ctx
    }

    static func assertPixelParity(_ ours: CGContext, _ reference: CGContext) {
        let a = pixels(ours)
        let b = pixels(reference)
        #expect(a.count == b.count)
        let differing = zip(a, b).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 24 ? 1 : 0) }
        #expect(
            Double(differing) / Double(max(1, a.count)) < 0.002,
            "\(differing) of \(a.count) bytes differ")
        #expect(a.contains { $0 != 0 })
    }
}
