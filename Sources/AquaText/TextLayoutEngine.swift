public import CoreGraphics
import CoreText
package import Foundation

/// How ``PreparedText`` sets its lines.
public struct TextLayoutOptions: Equatable, Sendable {
    /// Extra vertical space inserted between consecutive lines of the same paragraph, in points.
    ///
    /// Ignored when ``fixedLineHeight`` is set.
    public var lineSpacing: CGFloat
    /// Whether lines wrap to fit the target column width.
    ///
    /// When `false`, lines break only at explicit newline characters.
    public var wraps: Bool
    /// Optional uniform line height in points, overriding each font's natural ascent and descent.
    public var fixedLineHeight: CGFloat?
    /// Whether right-to-left paragraphs using ``TextAlignment/natural`` right-align within the
    /// available column width.
    public var alignsRTLToWidth: Bool

    public init(
        lineSpacing: CGFloat = 0, wraps: Bool = true, fixedLineHeight: CGFloat? = nil, alignsRTLToWidth: Bool = true
    ) {
        self.lineSpacing = lineSpacing
        self.wraps = wraps
        self.fixedLineHeight = fixedLineHeight
        self.alignsRTLToWidth = alignsRTLToWidth
    }
}

/// Entry points for one-shot text layout along with Unicode cluster, BiDi, and Core Text caret helpers.
public enum TextLayoutEngine {
    /// Measures and wraps `text` to `width` in one call.
    ///
    /// If you will refit the same text at multiple widths (such as during live resize), keep the
    /// resulting ``TextLayout/prepared`` or call ``TextLayout/resized(toWidth:)`` instead of
    /// calling this repeatedly.
    ///
    /// - Parameters:
    ///   - text: The attributed text to lay out.
    ///   - width: Maximum column width in points.
    ///   - options: Wrapping and spacing.
    ///   - previous: Optional prior ``PreparedText`` to reuse unchanged leading paragraphs during
    ///     streaming updates.
    public static func layout(
        _ text: StyledText, width: CGFloat, options: TextLayoutOptions = TextLayoutOptions(),
        previous: PreparedText? = nil
    ) -> TextLayout {
        guard text.length > 0 else { return .empty }
        return PreparedText(text, options: options, previous: previous).fit(width: width)
    }

    // Matches Apple's composed character sequences plus UAX #29 GB3 (CR x LF) and GB4 controls.
    /// Returns whether UTF-16 offset `index` begins a grapheme cluster boundary in `string`.
    package static func startsCluster(_ string: NSString, at index: Int) -> Bool {
        if index == 0 { return true }
        let prev = string.character(at: index - 1)
        if prev == 0x0D, index < string.length, string.character(at: index) == 0x0A {
            return false
        }
        return endsCluster(prev)
            || CFStringGetRangeOfComposedCharactersAtIndex(string, index).location == index
    }

    /// Returns the UTF-16 range of the grapheme cluster containing `index` in `string`.
    ///
    /// Control characters form single-unit clusters (except CRLF pairs) so caret navigation never
    /// merges them with neighboring characters.
    package static func clusterRange(in string: NSString, at index: Int) -> NSRange {
        guard index >= 0, index < string.length else { return NSRange(location: index, length: 0) }
        let unit = string.character(at: index)
        if unit == 0x0D, index + 1 < string.length, string.character(at: index + 1) == 0x0A {
            return NSRange(location: index, length: 2)
        }
        if unit == 0x0A, index > 0, string.character(at: index - 1) == 0x0D {
            return NSRange(location: index - 1, length: 2)
        }
        if endsCluster(unit) { return NSRange(location: index, length: 1) }
        var range = string.rangeOfComposedCharacterSequence(at: index)
        while range.location < index, endsCluster(string.character(at: range.location)) {
            range.location += 1
            range.length -= 1
        }
        return range
    }

    /// Expands `range` outward to the nearest grapheme cluster boundaries in `string`.
    package static func clusterRange(in string: NSString, for range: NSRange) -> NSRange {
        guard range.length > 0 else { return range }
        let start = clusterRange(in: string, at: range.location).location
        let end = NSMaxRange(clusterRange(in: string, at: NSMaxRange(range) - 1))
        return NSRange(location: start, length: max(0, end - start))
    }

    static func endsLine(_ unit: unichar) -> Bool {
        switch unit {
        case 0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029: true
        default: false
        }
    }

    @inline(__always)
    static func isBiDiParagraphSeparator(_ unit: unichar) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x85 || unit == 0x2029
    }

    static func endsCluster(_ unit: unichar) -> Bool {
        unit < 0x20 || (unit >= 0x7F && unit <= 0x9F) || unit == 0x2028 || unit == 0x2029
    }

    /// Returns whether `u` falls in a Unicode block or format range that can trigger right-to-left
    /// reordering. A superset of the units of every right-to-left character and every explicit
    /// directional control.
    static func isBiDiCodeUnit(_ u: unichar) -> Bool {
        // One comparison for Latin letters, as this is asked for each character of a text.
        guard u >= 0x0590 else { return false }
        return u <= 0x08FF || (u >= 0x200E && u <= 0x200F) || (u >= 0x202A && u <= 0x202E)
            || (u >= 0x2066 && u <= 0x2069) || (u >= 0xD802 && u <= 0xD803)
            || (u >= 0xD83A && u <= 0xD83B)
            // Apple assigns right-to-left classes to some of its private-use characters.
            || (u >= 0xF882 && u <= 0xF89E)
            || (u >= 0xFB1D && u <= 0xFDFF) || (u >= 0xFE70 && u <= 0xFEFE)
    }

    /// Whether the paragraph that starts at UTF-16 offset `start` runs from right to left, by its first strong
    /// character (UAX #9), as in Core Text. A paragraph without one is left-to-right.
    static func paragraphIsRTL(_ string: NSString, startingAt start: Int) -> Bool {
        let count = NSMaxRange(string.paragraphRange(for: NSRange(location: start, length: 0))) - start
        guard count > 0 else { return false }
        let paragraph = NSAttributedString(string: string.substring(with: NSRange(location: start, length: count)))
        var levels = [UInt8](repeating: 0, count: count)
        var directions = levels
        _ = CFAttributedStringGetBidiLevelsAndResolvedDirections(
            paragraph, CFRange(location: 0, length: count), CTWritingDirection.natural.rawValue, &levels, &directions)
        return directions[0] == CTWritingDirection.rightToLeft.rawValue
    }

    static let unboundedWidth: CGFloat = 1e9

    static func hasFiniteWidth(_ width: CGFloat) -> Bool {
        width.isFinite && width < unboundedWidth
    }

    /// Where Core Text starts the line. One that wraps can still be wider than its room, at a letter that
    /// doesn't fit or, right to left, at a tab. It then starts before the room does.
    static func lineOriginX(
        indent: CGFloat, lineWidth: CGFloat, availableWidth: CGFloat, isRTL: Bool, wraps: Bool,
        alignment: TextAlignment
    ) -> CGFloat {
        guard hasFiniteWidth(availableWidth) else { return indent }
        let room = availableWidth - indent - lineWidth
        let shift = wraps ? room : max(0, room)
        return switch alignment {
        case .natural: isRTL ? indent + shift : indent
        case .leading: indent
        case .center: indent + shift / 2
        case .trailing: indent + shift
        }
    }

    /// Visual x-origin of the leftmost glyph run in `ctLine`, accounting for Core Text's negative
    /// left shift on RTL lines with trailing spaces (while leaving unshifted RTL trailing tabs at `lineX`).
    @inline(__always)
    static func visualStartX(of ctLine: CTLine, lineX: CGFloat, isRTL: Bool) -> CGFloat {
        guard isRTL else { return lineX }
        let totalW = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
        return lineX - CGFloat(CTLineGetPenOffsetForFlush(ctLine, 1.0, totalW))
    }

    static func needsCoreTextCarets(_ run: CTRun) -> Bool {
        !CTRunGetStatus(run).isDisjoint(with: [.rightToLeft, .nonMonotonic])
    }

    /// The carets of `string`, which is `range` of the text that `line` was set from.
    static func caretOffsets(
        of line: CTLine, range: Range<Int>, string: NSString, indent: CGFloat, width: CGFloat,
        isRTL: Bool
    ) -> [CGFloat] {
        var offsets = [CGFloat](repeating: .nan, count: range.count + 1)
        CTLineEnumerateCaretOffsets(line) { offset, index, leadingEdge, _ in
            let position = (leadingEdge ? index : index + 1) - range.lowerBound
            guard offsets.indices.contains(position) else { return }
            guard leadingEdge || offsets[position].isNaN else { return }
            if position < range.count, !startsCluster(string, at: position) { return }
            offsets[position] = indent + CGFloat(offset)
        }
        var last = isRTL ? indent + width : indent
        for i in offsets.indices {
            if offsets[i].isNaN {
                offsets[i] =
                    i == offsets.count - 1
                    ? (isRTL ? min(last, indent) : max(last, indent + width))
                    : last
            }
            last = offsets[i]
        }
        return offsets
    }
}
