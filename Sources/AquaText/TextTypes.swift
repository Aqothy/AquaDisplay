public import CoreGraphics
public import CoreText
import Foundation
import Synchronization

/// A `Sendable` wrapper around a Core Text font with metric accessors.
public struct TextFont: Hashable, @unchecked Sendable {
    private struct SystemFontKey: Hashable {
        let isMonospaced: Bool
        let sizeBits: UInt64
    }

    private static let maxCachedSystemFonts = 64
    private static let systemFontCache = Mutex<[SystemFontKey: TextFont]>([:])

    public let font: CTFont

    public init(font: CTFont) {
        self.font = font
    }

    private static func cachedSystemFont(isMonospaced: Bool, size: CGFloat) -> TextFont {
        let normalized = size == 0 ? 0 : size
        let key = SystemFontKey(
            isMonospaced: isMonospaced, sizeBits: Double(normalized).bitPattern)
        if let hit = systemFontCache.withLock({ $0[key] }) {
            return hit
        }
        let font: CTFont =
            if isMonospaced {
                CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil)
                    ?? CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
            } else {
                CTFontCreateUIFontForLanguage(.system, size, nil)
                    ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            }
        let wrapped = TextFont(font: font)
        return systemFontCache.withLock { cache in
            if cache.count >= maxCachedSystemFonts { cache.removeAll(keepingCapacity: true) }
            cache[key] = wrapped
            return wrapped
        }
    }

    /// Returns the platform system UI font, falling back to Helvetica if unavailable.
    public static func system(size: CGFloat = 15) -> TextFont {
        cachedSystemFont(isMonospaced: false, size: size)
    }

    /// Returns the platform fixed-pitch font, falling back to Menlo Regular if unavailable.
    public static func monospaced(size: CGFloat = 13) -> TextFont {
        cachedSystemFont(isMonospaced: true, size: size)
    }

    public static func == (lhs: TextFont, rhs: TextFont) -> Bool {
        lhs.font === rhs.font || CFEqual(lhs.font, rhs.font)
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(CFHash(font)) }

    public var pointSize: CGFloat { CTFontGetSize(font) }
    public var ascent: CGFloat { CTFontGetAscent(font) }
    /// Positive distance below the baseline, in points.
    public var descent: CGFloat { CTFontGetDescent(font) }
    public var leading: CGFloat { CTFontGetLeading(font) }
    /// Rounded-up single-line height (`ceil(ascent + descent + leading)`), in points.
    public var lineHeight: CGFloat { ceil(ascent + descent + leading) }

    /// Returns a copy of this font with the requested bold and italic traits applied.
    ///
    /// Returns `self` unchanged if both flags are `false` or the font family has no matching
    /// variant.
    public func with(bold: Bool, italic: Bool) -> TextFont {
        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        guard !traits.isEmpty, let styled = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits)
        else { return self }
        return TextFont(font: styled)
    }
}

/// Horizontal alignment applied to each line within a paragraph.
public enum TextAlignment: Equatable, Hashable, Sendable {
    /// Aligns left for left-to-right paragraphs and right for right-to-left paragraphs when
    /// ``TextLayoutOptions/alignsRTLToWidth`` is enabled.
    case natural
    /// Aligns every line to the left edge (after paragraph indent), regardless of script direction.
    case leading
    case center
    case trailing
}

/// How a ``StyledRun`` looks.
public struct TextRunStyle: Hashable, Sendable {
    /// How far a background reaches out of its text.
    static let backgroundInsets = CGSize(width: 3, height: 1)

    public var color: TextColor
    public var backgroundColor: TextColor?
    public var backgroundCornerRadius: CGFloat
    public var isUnderlined: Bool
    public var isStruck: Bool
    /// Index into ``StyledText/links``, or `nil` if the run is not a link.
    public var linkIndex: Int?
    /// What the run leaves room for, which ``StyledText/append(_:font:style:)`` sets.
    public internal(set) var attachment: TextAttachment?

    public init(
        color: TextColor = .primary, backgroundColor: TextColor? = nil, backgroundCornerRadius: CGFloat = 4,
        isUnderlined: Bool = false, isStruck: Bool = false, linkIndex: Int? = nil
    ) {
        self.color = color
        self.backgroundColor = backgroundColor
        self.backgroundCornerRadius = backgroundCornerRadius
        self.isUnderlined = isUnderlined
        self.isStruck = isStruck
        self.linkIndex = linkIndex
    }

    var isDecorated: Bool { backgroundColor != nil || isUnderlined || isStruck || linkIndex != nil || attachment != nil }
}

/// A background, an underline, or a strikethrough in a ``TextLayout``.
struct TextDecoration {
    enum Kind: Equatable {
        case background(cornerRadius: CGFloat)
        case underline
        case strikethrough
    }

    let kind: Kind
    /// In layout coordinates.
    let rect: CGRect
    let color: TextColor?

    var isBehindText: Bool { if case .background = kind { true } else { false } }
}

/// Paragraph-level layout geometry starting at a UTF-16 offset in a ``StyledText``.
///
/// Paragraphs in ``StyledText/paragraphs`` must be ordered by ascending ``start``.
public struct StyledParagraph: Equatable, Sendable {
    /// UTF-16 offset in ``StyledText/text`` where this paragraph begins.
    public var start: Int
    public var firstLineIndent: CGFloat
    /// Leading indent applied to wrapped continuation lines, in points.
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

/// Geometry and metadata for one laid-out line inside a ``TextLayout``.
///
/// Coordinates are top-down in points (y increases downward), and ``range`` is in UTF-16 code units.
public struct TextLine: Equatable, Sendable {
    public let top: CGFloat
    /// Baseline y-coordinate measured from the layout's top edge, in points.
    public let baseline: CGFloat
    /// Leading x-coordinate of the line's glyphs, including indent and alignment offset.
    public let x: CGFloat
    /// Visible width in points, excluding trailing whitespace.
    public let width: CGFloat
    /// The width of each character if all are equally wide, as in most lines of code, or 0. Then a place on the line
    /// needs no Core Text, which takes half a second for a line of 1 MB.
    let columnWidth: CGFloat
    // Small, as a live resize makes all lines of a long paragraph again in every frame.
    let packedHeight: Float
    let packedGapAbove: Float
    let packedParagraphIndex: Int32
    let start: Int32
    let end: Int32
    public let isParagraphStart: Bool
    let endsWithNewline: Bool
    let hasInlineDecorations: Bool
    /// Whether the text line that it is in runs from right to left.
    let bidiIsRTL: Bool

    public var height: CGFloat { CGFloat(packedHeight) }
    public var bottom: CGFloat { top + height }
    /// The space between it and the line above.
    public var gapAbove: CGFloat { CGFloat(packedGapAbove) }
    /// Its place in ``PreparedText/paragraphs``.
    public var paragraphIndex: Int { Int(packedParagraphIndex) }
    /// UTF-16 code unit range in ``PreparedText/text`` covered by this line.
    public var range: Range<Int> { Int(start)..<Int(end) }
}

/// A positioned ``TextLayout`` within a composite selectable item.
///
/// Composite items that render multiple text blocks expose one `TextSegment` per layout so
/// selection and hit-testing span all of them in a single UTF-16 offset space.
public struct TextSegment: Sendable {
    public let layout: TextLayout
    /// Top-left origin of ``layout`` in the owning item's coordinate space.
    public let origin: CGPoint
    /// Starting UTF-16 offset of this segment in the owning item's concatenated text.
    public let start: Int
    /// Optional explicit hit-testing bounds in item coordinates.
    ///
    /// When `nil`, hit-testing uses `CGRect(origin: origin, size: layout.size)`. Supply a larger
    /// rect (such as a padded card frame) when taps in surrounding padding should target this
    /// segment.
    public let hitRect: CGRect?

    public init(layout: TextLayout, origin: CGPoint, start: Int, hitRect: CGRect? = nil) {
        self.layout = layout
        self.origin = origin
        self.start = start
        self.hitRect = hitRect
    }

    public var end: Int { start + layout.length }
}
