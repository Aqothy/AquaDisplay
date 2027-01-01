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

extension TextLayout {
    func decorations(forLineAt index: Int) -> [TextDecoration] {
        let line = lines[index]
        return withRuns(line.range, of: line, x: line.x) { $0.flatMap { $0.decorations(baseline: line.baseline) } }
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

    /// As ``drawTopDown(_:origin:width:height:scale:colors:)``, but every line is drawn by Core Text.
    static func drawByCoreText(
        _ layout: TextLayout, origin: CGPoint, width: Int, height: Int, scale: Int, colors: any TextColorResolving
    ) throws -> CGContext {
        let ctx = try #require(topDownContext(width: width, height: height, scale: scale))
        ctx.translateBy(x: origin.x, y: origin.y)
        for (index, line) in layout.lines.enumerated() {
            let ctLine = layout.shaped(line, colors: colors)
            let decorations = layout.decorations(forLineAt: index)
            func paint(behindText: Bool) {
                for decoration in decorations where decoration.isBehindText == behindText {
                    guard let color = decoration.color.flatMap(colors.resolve) else { continue }
                    ctx.setFillColor(color)
                    if case .background(let radius) = decoration.kind, radius > 0 {
                        ctx.addPath(
                            CGPath(roundedRect: decoration.rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                        ctx.fillPath()
                    } else {
                        ctx.fill(decoration.rect)
                    }
                }
            }
            paint(behindText: true)
            ctx.saveGState()
            ctx.scaleBy(x: 1, y: -1)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: line.x, y: -line.baseline)
            CTLineDraw(ctLine, ctx)
            ctx.restoreGState()
            paint(behindText: false)
        }
        return ctx
    }

    static func topDownContext(width: Int, height: Int, scale: Int) -> CGContext? {
        guard let ctx = bitmapContext(width: width, height: height) else { return nil }
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        ctx.translateBy(x: 0, y: CGFloat(height) / CGFloat(scale))
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        return ctx
    }

    static func drawTopDown(
        _ layout: TextLayout, origin: CGPoint, width: Int, height: Int, scale: Int,
        colors: any TextColorResolving, isBlank: Bool = false
    ) throws -> CGContext {
        let ctx = try #require(topDownContext(width: width, height: height, scale: scale))
        let clip = CGRect(
            x: 0, y: 0, width: CGFloat(width) / CGFloat(scale),
            height: CGFloat(height) / CGFloat(scale))
        TextRenderer.draw(layout, at: origin, clip: clip, colors: colors, in: ctx, isBlank: isBlank)
        return ctx
    }

    /// How many bytes of two pictures of one size differ by more than `tolerance`. Few blocks differ at all,
    /// and tests are not optimized, so a loop over all bytes would take most of their time.
    static func differing(_ a: [UInt8], _ b: [UInt8], tolerance: Int) -> Int {
        a.withUnsafeBytes { a in
            b.withUnsafeBytes { b in
                stride(from: 0, to: min(a.count, b.count), by: 1_024).reduce(0) { total, start in
                    let block = start..<min(start + 1_024, a.count, b.count)
                    let (left, right) = (a.baseAddress?.advanced(by: start), b.baseAddress?.advanced(by: start))
                    if memcmp(left, right, block.count) == 0 { return total }
                    return total + block.count { abs(Int(a[$0]) - Int(b[$0])) > tolerance }
                }
            }
        }
    }

    static func assertPixelParity(_ ours: CGContext, _ reference: CGContext) {
        let a = pixels(ours)
        let b = pixels(reference)
        #expect(a.count == b.count)
        let differing = differing(a, b, tolerance: 24)
        #expect(
            Double(differing) / Double(max(1, a.count)) < 0.002,
            "\(differing) of \(a.count) bytes differ")
        #expect(a.contains { $0 != 0 })
    }
}

extension TextLayout {
    /// `line` as Core Text sets it in the text around it, as a framesetter does, with `colors` in the text itself.
    func shaped(_ line: TextLine, colors: (any TextColorResolving)? = nil) -> CTLine {
        let range = prepared.textLine(at: line.range.lowerBound).range
        let text = NSMutableAttributedString(
            attributedString: StyledText.attributedSlice(
                of: prepared.text as NSString, range: range, runs: prepared.runs,
                baseWritingDirection: line.bidiIsRTL ? .rightToLeft : .leftToRight))
        // Core Text would take the color of the context over that of the text.
        if colors != nil {
            text.removeAttribute(
                .init(kCTForegroundColorFromContextAttributeName as String), range: NSRange(location: 0, length: text.length))
        }
        for run in prepared.runs where run.range.overlaps(range) {
            guard let colors else { break }
            let own = run.range.clamped(to: range)
            text.addAttribute(
                .init(kCTForegroundColorAttributeName as String),
                value: colors.resolve(run.style.color) ?? CGColor(gray: 0, alpha: 0),
                range: NSRange(location: own.lowerBound - range.lowerBound, length: own.count))
        }
        return CTTypesetterCreateLine(
            CTTypesetterCreateWithAttributedString(text),
            CFRange(location: line.range.lowerBound - range.lowerBound, length: line.range.count))
    }
}
