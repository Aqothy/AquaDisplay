import CoreGraphics
import CoreText
import Foundation

public struct CanvasFont: @unchecked Sendable {
    public let font: CTFont

    public init(font: CTFont) {
        self.font = font
    }

    public var pointSize: CGFloat { CTFontGetSize(font) }
    public var ascent: CGFloat { CTFontGetAscent(font) }
    public var descent: CGFloat { CTFontGetDescent(font) }
    public var leading: CGFloat { CTFontGetLeading(font) }
    public var lineHeight: CGFloat { ceil(ascent + descent + leading) }

    public func with(bold: Bool, italic: Bool) -> CanvasFont {
        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        guard !traits.isEmpty,
            let styled = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits)
        else { return self }
        return CanvasFont(font: styled)
    }
}

public enum TextColor: Hashable, Sendable {
    case primary
    case secondary
    case tertiary
    case clear
    case rgba(red: Float, green: Float, blue: Float, alpha: Float)
}

public struct TextRunStyle: Hashable, Sendable {
    public var color: TextColor
    public var isInlineCode: Bool
    public var isStruck: Bool
    public var isUnderlined: Bool
    public var linkIndex: Int?

    public init(
        color: TextColor = .primary,
        isInlineCode: Bool = false,
        isStruck: Bool = false,
        isUnderlined: Bool = false,
        linkIndex: Int? = nil
    ) {
        self.color = color
        self.isInlineCode = isInlineCode
        self.isStruck = isStruck
        self.isUnderlined = isUnderlined
        self.linkIndex = linkIndex
    }
}

public struct TextDecoration: Sendable {
    public enum Kind: Sendable {
        case inlineCodeBackground
        case quoteBar
        case rule
        case taskUnchecked
        case taskChecked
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
        case .inlineCodeBackground, .quoteBar, .rule, .taskUnchecked, .taskChecked: true
        case .underline, .strikethrough: false
        }
    }
}

public struct StyledParagraph: Sendable {
    public struct TaskMarker: Equatable, Sendable {
        public var x: CGFloat
        public var checked: Bool

        public init(x: CGFloat, checked: Bool) {
            self.x = x
            self.checked = checked
        }
    }

    public var start: Int
    public var firstLineIndent: CGFloat
    public var headIndent: CGFloat
    public var spacingBefore: CGFloat
    public var quoteBars: [CGFloat]
    public var isRule: Bool
    public var taskMarker: TaskMarker?

    public init(
        start: Int,
        firstLineIndent: CGFloat = 0,
        headIndent: CGFloat = 0,
        spacingBefore: CGFloat = 0,
        quoteBars: [CGFloat] = [],
        isRule: Bool = false,
        taskMarker: TaskMarker? = nil
    ) {
        self.start = start
        self.firstLineIndent = firstLineIndent
        self.headIndent = headIndent
        self.spacingBefore = spacingBefore
        self.quoteBars = quoteBars
        self.isRule = isRule
        self.taskMarker = taskMarker
    }
}

public struct TextLine: Equatable, Sendable {
    public let top: CGFloat
    public let baseline: CGFloat
    public let height: CGFloat
    public let x: CGFloat
    public let width: CGFloat
    public let range: Range<Int>
    public let paragraphIndex: Int
    public let gapAbove: CGFloat
    public let isParagraphStart: Bool
    public let endsWithNewline: Bool
    public let hasInlineDecorations: Bool
    public let fastASCIIByteRange: Range<Int>?
    public let hasTabs: Bool
    // Passed to CTParagraphStyle when shaping wrapped continuation lines standalone.
    public let bidiIsRTL: Bool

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
        bidiIsRTL: Bool = false
    ) {
        self.top = top
        self.baseline = baseline
        self.height = height
        self.x = x
        self.width = width
        self.range = range
        self.paragraphIndex = paragraphIndex
        self.gapAbove = gapAbove
        self.isParagraphStart = isParagraphStart
        self.endsWithNewline = endsWithNewline
        self.hasInlineDecorations = hasInlineDecorations
        self.fastASCIIByteRange = fastASCIIByteRange
        self.hasTabs = hasTabs
        self.bidiIsRTL = bidiIsRTL
    }

    public var bottom: CGFloat { top + height }
}
