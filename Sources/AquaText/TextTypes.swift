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
        return with(traits)
    }

    /// The fixed-width font that AppKit's text views use for inline code, which isn't italic if this font has none.
    func forCode(bold: Bool, italic: Bool) -> TextFont {
        let own = with(.traitMonoSpace).with(bold: bold, italic: italic)
        if CTFontGetSymbolicTraits(own.font).contains(.traitMonoSpace) { return own }
        return .monospaced(size: pointSize).with(bold: bold, italic: false)
    }

    private func with(_ traits: CTFontSymbolicTraits) -> TextFont {
        guard !traits.isEmpty, let styled = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits)
        else { return self }
        return TextFont(font: styled)
    }
}

/// Symmetric horizontal and vertical padding in points, used for inline background fills.
public struct TextEdgeInsets: Hashable, Sendable {
    public var horizontal: CGFloat
    public var vertical: CGFloat

    public init(horizontal: CGFloat = 0, vertical: CGFloat = 0) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    public static let zero = TextEdgeInsets()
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
    /// Stretches wrapped non-final lines across the full available width.
    ///
    /// Hard-break lines and the final line of a paragraph fall back to natural alignment.
    case justified
}

/// Visual and typographic attributes for a ``StyledRun``.
public struct TextRunStyle: Hashable, Sendable, CustomDebugStringConvertible {
    private static let defaultBackgroundCornerRadius: CGFloat = 4
    private static let defaultBackgroundInsets = TextEdgeInsets(horizontal: 3, vertical: 1)

    private struct Extras: Hashable, Sendable {
        var backgroundColor: TextColor?
        var backgroundCornerRadius: CGFloat = TextRunStyle.defaultBackgroundCornerRadius
        var backgroundInsets = TextRunStyle.defaultBackgroundInsets
        var linkIndex: Int?
        var tracking: CGFloat = 0
        var baselineOffset: CGFloat = 0
        var attachment: TextAttachment?

        static let `default` = Extras()
    }

    // Boxes rare decoration/shaping attributes to keep `StyledRun` small.
    private final class Box: Hashable, Sendable {
        let value: Extras
        init(_ value: Extras) { self.value = value }
        static func == (lhs: Box, rhs: Box) -> Bool { lhs === rhs || lhs.value == rhs.value }
        func hash(into hasher: inout Hasher) { hasher.combine(value) }
    }

    public var color: TextColor
    public var isUnderlined: Bool
    public var isStruck: Bool
    private var extras: Box?

    public var backgroundColor: TextColor? {
        get { extras?.value.backgroundColor }
        set { updateExtras { $0.backgroundColor = newValue } }
    }

    public var backgroundCornerRadius: CGFloat {
        get { extras?.value.backgroundCornerRadius ?? Self.defaultBackgroundCornerRadius }
        set { updateExtras { $0.backgroundCornerRadius = newValue } }
    }

    public var backgroundInsets: TextEdgeInsets {
        get { extras?.value.backgroundInsets ?? Self.defaultBackgroundInsets }
        set { updateExtras { $0.backgroundInsets = newValue } }
    }

    /// Index into ``StyledText/links``, or `nil` if the run is not a link.
    public var linkIndex: Int? {
        get { extras?.value.linkIndex }
        set { updateExtras { $0.linkIndex = newValue } }
    }

    /// Additional inter-character spacing in points (`kCTTrackingAttributeName`).
    ///
    /// Leaving this at `0` keeps ASCII prose on the fast glyph-width path.
    public var tracking: CGFloat {
        get { extras?.value.tracking ?? 0 }
        set { updateExtras { $0.tracking = newValue } }
    }

    /// Vertical offset from the line baseline in points (`kCTBaselineOffsetAttributeName`).
    ///
    /// Positive values raise the run upward. Leaving this at `0` keeps ASCII prose on the fast
    /// glyph-width path.
    public var baselineOffset: CGFloat {
        get { extras?.value.baselineOffset ?? 0 }
        set { updateExtras { $0.baselineOffset = newValue } }
    }

    /// What the run leaves room for, which ``StyledText/append(_:font:style:)`` sets.
    public internal(set) var attachment: TextAttachment? {
        get { extras?.value.attachment }
        set { updateExtras { $0.attachment = newValue } }
    }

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
        self.isUnderlined = isUnderlined
        self.isStruck = isStruck
        let candidate = Extras(
            backgroundColor: backgroundColor,
            backgroundCornerRadius: backgroundCornerRadius,
            backgroundInsets: backgroundInsets,
            linkIndex: linkIndex,
            tracking: tracking,
            baselineOffset: baselineOffset)
        self.extras = candidate == .default ? nil : Box(candidate)
    }

    private mutating func updateExtras(_ mutate: (inout Extras) -> Void) {
        var next = extras?.value ?? .default
        mutate(&next)
        extras = next == .default ? nil : Box(next)
    }

    public var debugDescription: String {
        "AquaText.TextRunStyle(color: \(String(reflecting: color)), backgroundColor: \(String(reflecting: backgroundColor)), backgroundCornerRadius: \(backgroundCornerRadius), backgroundInsets: \(String(reflecting: backgroundInsets)), isUnderlined: \(isUnderlined), isStruck: \(isStruck), linkIndex: \(String(reflecting: linkIndex)), tracking: \(tracking), baselineOffset: \(baselineOffset), attachment: \(String(reflecting: attachment)))"
    }
}

/// A resolved inline decoration rectangle in a ``TextLayout``'s top-down coordinate space.
public struct TextDecoration: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case background(cornerRadius: CGFloat)
        case underline
        case strikethrough
    }

    public let kind: Kind
    /// Frame in layout coordinates (origin at top-left, y increasing downward).
    public let rect: CGRect
    public var color: TextColor?

    public init(kind: Kind, rect: CGRect, color: TextColor? = nil) {
        self.kind = kind
        self.rect = rect
        self.color = color
    }

    /// `true` for backgrounds painted behind glyphs, `false` for underlines and strikethroughs.
    public var isBehindText: Bool {
        switch kind {
        case .background: true
        case .underline, .strikethrough: false
        }
    }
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

// Packed, as a live resize rebuilds all lines of a long paragraph every frame. Geometry that feeds glyph positions
// stays CGFloat; heights and gaps are whole or small values that Float holds exactly.
/// Geometry and metadata for one laid-out line inside a ``TextLayout``.
///
/// Coordinates are top-down in points (y increases downward), and ``range`` is in UTF-16 code units.
public struct TextLine: Equatable, Sendable {
    public private(set) var top: CGFloat
    /// Baseline y-coordinate measured from the layout's top edge, in points.
    public private(set) var baseline: CGFloat
    /// Leading x-coordinate of the line's glyphs, including indent and alignment offset.
    public let x: CGFloat
    /// Visible width in points, excluding trailing whitespace.
    public let width: CGFloat
    /// The width of each character if all are equally wide, as in most lines of code, or 0. Then a place on the line
    /// needs no Core Text, which takes half a second for a line of 1 MB.
    let columnWidth: CGFloat
    private let packedHeight: Float
    private let packedGapAbove: Float
    private let start: Int32
    private let end: Int32
    private let packedParagraphIndex: Int32
    private let flags: UInt8

    private static let paragraphStartFlag: UInt8 = 1
    private static let newlineFlag: UInt8 = 2
    private static let inlineDecorationsFlag: UInt8 = 4
    private static let rtlFlag: UInt8 = 8
    private static let truncatedFlag: UInt8 = 16
    private static let justifiedFlag: UInt8 = 32

    public var height: CGFloat { CGFloat(packedHeight) }
    /// Vertical gap inserted above this line (paragraph spacing or line spacing), in points.
    public var gapAbove: CGFloat { CGFloat(packedGapAbove) }
    /// UTF-16 code unit range in ``PreparedText/text`` covered by this line.
    public var range: Range<Int> { Int(start)..<Int(end) }
    public var paragraphIndex: Int { Int(packedParagraphIndex) }
    public var isParagraphStart: Bool { flags & Self.paragraphStartFlag != 0 }
    var endsWithNewline: Bool { flags & Self.newlineFlag != 0 }
    var hasInlineDecorations: Bool { flags & Self.inlineDecorationsFlag != 0 }
    // Passed to CTParagraphStyle when shaping wrapped continuation lines standalone.
    /// Resolved base writing direction for this line (`true` for right-to-left).
    var bidiIsRTL: Bool { flags & Self.rtlFlag != 0 }
    public var isTruncated: Bool { flags & Self.truncatedFlag != 0 }
    var isJustified: Bool { flags & Self.justifiedFlag != 0 }

    func moved(by distance: CGFloat) -> TextLine {
        var line = self
        line.top += distance
        line.baseline += distance
        return line
    }

    init(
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
        columnWidth: CGFloat = 0,
        bidiIsRTL: Bool = false,
        isTruncated: Bool = false,
        isJustified: Bool = false
    ) {
        self.top = top
        self.baseline = baseline
        self.x = x
        self.width = width
        self.columnWidth = columnWidth
        packedHeight = Float(height)
        packedGapAbove = Float(gapAbove)
        start = Int32(truncatingIfNeeded: range.lowerBound)
        end = Int32(truncatingIfNeeded: range.upperBound)
        packedParagraphIndex = Int32(truncatingIfNeeded: paragraphIndex)
        flags =
            (isParagraphStart ? Self.paragraphStartFlag : 0)
            | (endsWithNewline ? Self.newlineFlag : 0)
            | (hasInlineDecorations ? Self.inlineDecorationsFlag : 0)
            | (bidiIsRTL ? Self.rtlFlag : 0)
            | (isTruncated ? Self.truncatedFlag : 0)
            | (isJustified ? Self.justifiedFlag : 0)
    }

    public var bottom: CGFloat { top + height }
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
