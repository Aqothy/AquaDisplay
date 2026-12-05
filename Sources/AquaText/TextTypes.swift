import CoreGraphics
import CoreText
import Foundation

public struct TextFont: Equatable, @unchecked Sendable {
    public let font: CTFont

    public init(font: CTFont) {
        self.font = font
    }

    public static func system(size: CGFloat = 15) -> TextFont {
        let font =
            CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        return TextFont(font: font)
    }

    public static func monospaced(size: CGFloat = 13) -> TextFont {
        let font =
            CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil)
            ?? CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
        return TextFont(font: font)
    }

    public static func == (lhs: TextFont, rhs: TextFont) -> Bool {
        lhs.font === rhs.font || CFEqual(lhs.font, rhs.font)
    }

    public var pointSize: CGFloat { CTFontGetSize(font) }
    public var ascent: CGFloat { CTFontGetAscent(font) }
    public var descent: CGFloat { CTFontGetDescent(font) }
    public var leading: CGFloat { CTFontGetLeading(font) }
    public var lineHeight: CGFloat { ceil(ascent + descent + leading) }

    public func with(bold: Bool, italic: Bool) -> TextFont {
        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        guard !traits.isEmpty,
            let styled = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits)
        else { return self }
        return TextFont(font: styled)
    }
}

public struct TextEdgeInsets: Hashable, Sendable {
    public var horizontal: CGFloat
    public var vertical: CGFloat

    public init(horizontal: CGFloat = 0, vertical: CGFloat = 0) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    public static let zero = TextEdgeInsets()
}

public enum TextAlignment: Equatable, Hashable, Sendable {
    case natural
    case leading
    case center
    case trailing
    case justified
}

public struct TextRunStyle: Hashable, Sendable {
    public var color: TextColor
    public var backgroundColor: TextColor?
    public var backgroundCornerRadius: CGFloat
    public var backgroundInsets: TextEdgeInsets
    public var isUnderlined: Bool
    public var isStruck: Bool
    public var linkIndex: Int?
    public var tracking: CGFloat
    public var baselineOffset: CGFloat

    public init(
        color: TextColor = .primary,
        backgroundColor: TextColor? = nil,
        backgroundCornerRadius: CGFloat = 4,
        backgroundInsets: TextEdgeInsets = TextEdgeInsets(horizontal: 3, vertical: 1),
        isUnderlined: Bool = false,
        isStruck: Bool = false,
        linkIndex: Int? = nil,
        tracking: CGFloat = 0,
        baselineOffset: CGFloat = 0
    ) {
        self.color = color
        self.backgroundColor = backgroundColor
        self.backgroundCornerRadius = backgroundCornerRadius
        self.backgroundInsets = backgroundInsets
        self.isUnderlined = isUnderlined
        self.isStruck = isStruck
        self.linkIndex = linkIndex
        self.tracking = tracking
        self.baselineOffset = baselineOffset
    }
}

public struct TextDecoration: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case background(cornerRadius: CGFloat)
        case underline
        case strikethrough
    }

    public let kind: Kind
    public let rect: CGRect
    public var color: TextColor?

    public init(kind: Kind, rect: CGRect, color: TextColor? = nil) {
        self.kind = kind
        self.rect = rect
        self.color = color
    }

    public var isBehindText: Bool {
        switch kind {
        case .background: true
        case .underline, .strikethrough: false
        }
    }
}

public struct StyledParagraph: Equatable, Sendable {
    public var start: Int
    public var firstLineIndent: CGFloat
    public var headIndent: CGFloat
    public var spacingBefore: CGFloat
    public var alignment: TextAlignment

    public init(
        start: Int,
        firstLineIndent: CGFloat = 0,
        headIndent: CGFloat = 0,
        spacingBefore: CGFloat = 0,
        alignment: TextAlignment = .natural
    ) {
        self.start = start
        self.firstLineIndent = firstLineIndent
        self.headIndent = headIndent
        self.spacingBefore = spacingBefore
        self.alignment = alignment
    }
}

// Packed to 64 bytes: a 1 MB paragraph has ~26k lines, rebuilt every frame of a live resize. Geometry that
// feeds glyph positions stays CGFloat; heights and gaps are whole or small values that Float holds exactly.
public struct TextLine: Equatable, Sendable {
    public let top: CGFloat
    public let baseline: CGFloat
    public let x: CGFloat
    public let width: CGFloat
    private let packedHeight: Float
    private let packedGapAbove: Float
    private let start: Int32
    private let end: Int32
    private let packedParagraphIndex: Int32
    private let byteStart: Int32
    private let byteEnd: Int32  // -1 when the line has no ASCII byte range
    private let flags: UInt8

    private static let paragraphStartFlag: UInt8 = 1
    private static let newlineFlag: UInt8 = 2
    private static let inlineDecorationsFlag: UInt8 = 4
    private static let tabsFlag: UInt8 = 8
    private static let rtlFlag: UInt8 = 16
    private static let truncatedFlag: UInt8 = 32
    private static let justifiedFlag: UInt8 = 64

    public var height: CGFloat { CGFloat(packedHeight) }
    public var gapAbove: CGFloat { CGFloat(packedGapAbove) }
    public var range: Range<Int> { Int(start)..<Int(end) }
    public var paragraphIndex: Int { Int(packedParagraphIndex) }
    public var isParagraphStart: Bool { flags & Self.paragraphStartFlag != 0 }
    public var endsWithNewline: Bool { flags & Self.newlineFlag != 0 }
    public var hasInlineDecorations: Bool { flags & Self.inlineDecorationsFlag != 0 }
    public var hasTabs: Bool { flags & Self.tabsFlag != 0 }
    // Passed to CTParagraphStyle when shaping wrapped continuation lines standalone.
    public var bidiIsRTL: Bool { flags & Self.rtlFlag != 0 }
    public var isTruncated: Bool { flags & Self.truncatedFlag != 0 }
    public var isJustified: Bool { flags & Self.justifiedFlag != 0 }
    public var fastASCIIByteRange: Range<Int>? { byteEnd < 0 ? nil : Int(byteStart)..<Int(byteEnd) }

    public init(
        top: CGFloat,
        baseline: CGFloat,
        height: CGFloat,
        x: CGFloat,
        width: CGFloat,
        range: Range<Int>,
        paragraphIndex: Int = 0,
        gapAbove: CGFloat = 0,
        isParagraphStart: Bool = false,
        endsWithNewline: Bool,
        hasInlineDecorations: Bool = false,
        fastASCIIByteRange: Range<Int>? = nil,
        hasTabs: Bool = false,
        bidiIsRTL: Bool = false,
        isTruncated: Bool = false,
        isJustified: Bool = false
    ) {
        self.top = top
        self.baseline = baseline
        self.x = x
        self.width = width
        packedHeight = Float(height)
        packedGapAbove = Float(gapAbove)
        start = Int32(truncatingIfNeeded: range.lowerBound)
        end = Int32(truncatingIfNeeded: range.upperBound)
        packedParagraphIndex = Int32(truncatingIfNeeded: paragraphIndex)
        byteStart = Int32(truncatingIfNeeded: fastASCIIByteRange?.lowerBound ?? 0)
        byteEnd = fastASCIIByteRange.map { Int32(truncatingIfNeeded: $0.upperBound) } ?? -1
        flags =
            (isParagraphStart ? Self.paragraphStartFlag : 0)
            | (endsWithNewline ? Self.newlineFlag : 0)
            | (hasInlineDecorations ? Self.inlineDecorationsFlag : 0)
            | (hasTabs ? Self.tabsFlag : 0)
            | (bidiIsRTL ? Self.rtlFlag : 0)
            | (isTruncated ? Self.truncatedFlag : 0)
            | (isJustified ? Self.justifiedFlag : 0)
    }

    public var bottom: CGFloat { top + height }
}

public struct TextSegment: Sendable {
    public let layout: TextLayout
    public let origin: CGPoint
    public let start: Int
    public let hitRect: CGRect?

    public init(layout: TextLayout, origin: CGPoint, start: Int, hitRect: CGRect? = nil) {
        self.layout = layout
        self.origin = origin
        self.start = start
        self.hitRect = hitRect
    }

    public var end: Int { start + layout.length }
}
