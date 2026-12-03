import CoreGraphics
import CoreText
import Foundation

public enum TextLayoutEngine {
    public struct Options: Equatable, Sendable {
        public var lineSpacing: CGFloat
        public var wraps: Bool
        public var fixedLineHeight: CGFloat?
        public var quoteBarWidth: CGFloat
        public var alignsRTLToWidth: Bool

        public init(
            lineSpacing: CGFloat, wraps: Bool = true, fixedLineHeight: CGFloat? = nil,
            quoteBarWidth: CGFloat = 3, alignsRTLToWidth: Bool = true
        ) {
            self.lineSpacing = lineSpacing
            self.wraps = wraps
            self.fixedLineHeight = fixedLineHeight
            self.quoteBarWidth = quoteBarWidth
            self.alignsRTLToWidth = alignsRTLToWidth
        }
    }

    public static func layout(
        _ text: StyledText, width: CGFloat, options: Options, previous: PreparedText? = nil
    ) -> TextLayout {
        guard text.length > 0 else { return .empty }
        return PreparedText(text, options: options, previous: previous).fit(width: width)
    }

    // Matches Apple's composed character sequences plus UAX #29 GB4 control boundaries.
    public static func startsCluster(_ string: NSString, at index: Int) -> Bool {
        index == 0 || endsCluster(string.character(at: index - 1))
            || CFStringGetRangeOfComposedCharactersAtIndex(string, index).location == index
    }

    public static func clusterRange(in string: NSString, at index: Int) -> NSRange {
        guard index >= 0, index < string.length else { return NSRange(location: index, length: 0) }
        if endsCluster(string.character(at: index)) { return NSRange(location: index, length: 1) }
        var range = string.rangeOfComposedCharacterSequence(at: index)
        while range.location < index, endsCluster(string.character(at: range.location)) {
            range.location += 1
            range.length -= 1
        }
        return range
    }

    public static func clusterRange(in string: NSString, for range: NSRange) -> NSRange {
        guard range.length > 0 else { return range }
        let start = clusterRange(in: string, at: range.location).location
        let end = NSMaxRange(clusterRange(in: string, at: NSMaxRange(range) - 1))
        return NSRange(location: start, length: max(0, end - start))
    }

    public static func endsLine(_ unit: unichar) -> Bool {
        switch unit {
        case 0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029: true
        default: false
        }
    }

    @inline(__always)
    public static func isBiDiParagraphSeparator(_ unit: unichar) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x85 || unit == 0x2029
    }

    public static func endsCluster(_ unit: unichar) -> Bool {
        unit < 0x20 || (unit >= 0x7F && unit <= 0x9F) || unit == 0x2028 || unit == 0x2029
    }

    public static func isBiDiCodeUnit(_ u: unichar) -> Bool {
        (u >= 0x0590 && u <= 0x08FF) || (u >= 0x200E && u <= 0x200F) || (u >= 0x202A && u <= 0x202E)
            || (u >= 0x2066 && u <= 0x2069) || (u >= 0xD802 && u <= 0xD803)
            || (u >= 0xD83A && u <= 0xD83B)
            || (u >= 0xFB1D && u <= 0xFDFF) || (u >= 0xFE70 && u <= 0xFEFC)
    }

    @inline(__always)
    private static func strongDirection(of u: unichar) -> Bool? {
        if endsLine(u) || (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A) { return false }
        if u >= 0x0590 {
            if u == 0x061C || u == 0x200F || u == 0xD802 || u == 0xD803 || u == 0xD83A
                || u == 0xD83B
                || (u >= 0xFB1D && u <= 0xFDFF) || (u >= 0xFE70 && u <= 0xFEFC)
            {
                return true
            }
            if u <= 0x08FF { return UnicodeScalar(u)?.properties.isAlphabetic == true ? true : nil }
            if u == 0x200E || UnicodeScalar(u)?.properties.isAlphabetic == true { return false }
        } else if u >= 0x00C0, UnicodeScalar(u)?.properties.isAlphabetic == true {
            return false
        }
        return nil
    }

    public static func paragraphIsRTL(_ string: NSString, startingAt start: Int) -> Bool {
        scanIsRTL(string, startingAt: start, bidiParagraph: false)
    }

    public static func bidiParagraphIsRTL(_ string: NSString, startingAt start: Int) -> Bool {
        scanIsRTL(string, startingAt: start, bidiParagraph: true)
    }

    private static func scanIsRTL(_ string: NSString, startingAt start: Int, bidiParagraph: Bool)
        -> Bool
    {
        let length = string.length
        var i = max(0, start)
        while i < length {
            let u = string.character(at: i)
            if bidiParagraph {
                if isBiDiParagraphSeparator(u) { return false }
                if endsLine(u) {
                    i += 1
                    continue
                }
                if u >= 0xD800 && u <= 0xDBFF, i + 1 < length {
                    let lo = string.character(at: i + 1)
                    if lo >= 0xDC00 && lo <= 0xDFFF {
                        let cp = 0x10000 + ((UInt32(u - 0xD800) << 10) | UInt32(lo - 0xDC00))
                        if (cp >= 0x10800 && cp <= 0x10FFF) || (cp >= 0x1E800 && cp <= 0x1EFFF) {
                            return true
                        }
                        if UnicodeScalar(cp)?.properties.isAlphabetic == true { return false }
                        i += 2
                        continue
                    }
                }
            }
            if let isRTL = strongDirection(of: u) { return isRTL }
            i += 1
        }
        return false
    }

    public static func lineOriginX(
        indent: CGFloat, lineWidth: CGFloat, availableWidth: CGFloat, isRTL: Bool
    ) -> CGFloat {
        isRTL && availableWidth.isFinite ? max(indent, availableWidth - lineWidth) : indent
    }

    public static func needsCoreTextCarets(_ run: CTRun) -> Bool {
        !CTRunGetStatus(run).isDisjoint(with: [.rightToLeft, .nonMonotonic])
    }

    public static func caretOffsets(
        of line: CTLine, range: Range<Int>, string: NSString, indent: CGFloat, width: CGFloat
    ) -> [CGFloat] {
        enumeratedCaretOffsets(of: line, range: range, string: string, indent: indent, width: width)
    }

    public static func enumeratedCaretOffsets(
        of line: CTLine, range: Range<Int>, string: NSString? = nil, indent: CGFloat, width: CGFloat
    ) -> [CGFloat] {
        var offsets = [CGFloat](repeating: .nan, count: range.count + 1)
        let start = range.lowerBound
        CTLineEnumerateCaretOffsets(line) { offset, index, leadingEdge, _ in
            let position: Int
            if leadingEdge {
                if let string, !startsCluster(string, at: index) { return }
                position = index - start
            } else {
                let next = index + 1
                if let string, next < string.length, !startsCluster(string, at: next) { return }
                position = next - start
            }
            guard offsets.indices.contains(position) else { return }
            if leadingEdge || offsets[position].isNaN {
                offsets[position] = indent + CGFloat(offset)
            }
        }
        var last = indent
        for i in offsets.indices {
            if offsets[i].isNaN {
                offsets[i] = i == offsets.count - 1 ? max(last, indent + width) : last
            }
            last = offsets[i]
        }
        return offsets
    }
}
