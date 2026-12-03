import CoreGraphics
import CoreText
import Foundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

public struct TextStyle: Sendable {
    public enum FontRole: Int, CaseIterable, Sendable {
        case body, code, bullet, callout, caption, heading1, heading2, heading3, heading4, heading5,
            heading6
    }

    public let version: Int
    private let fonts: [CanvasFont]
    public let codeColumnWidth: CGFloat

    public let lineSpacing: CGFloat = 2
    public let blockSpacing: CGFloat = 16
    public let listIndent: CGFloat = 20
    public let listItemSpacing: CGFloat = 8
    public let quoteIndent: CGFloat = 14
    public let quoteBarWidth: CGFloat = 3
    public let codeLineSpacing: CGFloat = 4

    public func font(_ role: FontRole, bold: Bool = false, italic: Bool = false) -> CanvasFont {
        fonts[role.rawValue * 4 + (bold ? 1 : 0) + (italic ? 2 : 0)]
    }

    public func headingRole(level: Int) -> FontRole {
        [.heading1, .heading2, .heading3, .heading4, .heading5, .heading6][
            max(1, min(6, level)) - 1]
    }

    public var codeLineHeight: CGFloat { font(.code).lineHeight + codeLineSpacing }

    // 4-column tab grid; Core Text's default 12 stops at 28 pt misalign and stall past 336 pt.
    public var codeTabInterval: CGFloat { 4 * codeColumnWidth }

    public init(version: Int, baseFont: (FontRole) -> CTFont) {
        self.version = version
        var fonts: [CanvasFont] = []
        for role in FontRole.allCases {
            let base = CanvasFont(font: baseFont(role))
            for index in 0..<4 {
                fonts.append(base.with(bold: index & 1 != 0, italic: index & 2 != 0))
            }
        }
        self.fonts = fonts
        let code = fonts[FontRole.code.rawValue * 4].font
        var zero: UniChar = 0x30
        var glyph: CGGlyph = 0
        CTFontGetGlyphsForCharacters(code, &zero, &glyph, 1)
        codeColumnWidth = CGFloat(CTFontGetAdvancesForGlyphs(code, .horizontal, &glyph, nil, 1))
    }
}

extension TextStyle {
    @MainActor private static var cached: TextStyle?
    @MainActor private static var cachedFonts: [CTFont] = []

    @MainActor public static func current() -> TextStyle {
        let base = platformFonts()
        let fonts = FontRole.allCases.map(base)
        if let cached, fonts == cachedFonts { return cached }
        let style = TextStyle(version: (cached?.version ?? 0) + 1, baseFont: base)
        cached = style
        cachedFonts = fonts
        return style
    }

    @MainActor private static func platformFonts() -> (FontRole) -> CTFont {
        #if os(macOS)
            typealias PlatformFont = NSFont
        #else
            typealias PlatformFont = UIFont
        #endif
        func preferred(_ style: PlatformFont.TextStyle) -> CTFont {
            PlatformFont.preferredFont(forTextStyle: style) as CTFont
        }
        let callout = PlatformFont.preferredFont(forTextStyle: .callout)
        let fonts: [FontRole: CTFont] = [
            .body: preferred(.body),
            .code: PlatformFont.monospacedSystemFont(ofSize: callout.pointSize, weight: .regular)
                as CTFont,
            .bullet: preferred(.headline),
            .callout: callout as CTFont,
            .caption: preferred(.caption1),
            .heading1: preferred(.title2),
            .heading2: preferred(.title3),
            .heading3: preferred(.headline),
            .heading4: preferred(.body),
            .heading5: preferred(.callout),
            .heading6: preferred(.subheadline),
        ]
        let body = preferred(.body)
        return { fonts[$0] ?? body }
    }
}
