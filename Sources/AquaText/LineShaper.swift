import CoreGraphics
import CoreText
import Foundation

/// Shapes some lines of a layout, from first to last, as Core Text sets them.
///
/// Where text runs in both directions, the order of a line's text also depends on the text around it, as numbers and
/// punctuation take their direction from the letters beside them. So such lines are cut from their paragraph, which is
/// shaped once for all of them.
struct LineShaper {
    /// How far from a line text can be and still decide its order, so that a very long paragraph isn't shaped whole.
    private static let contextLength = 256

    private struct Paragraph {
        let typesetter: CTTypesetter
        /// The offset of its first character.
        let origin: Int
        /// The lines that can be cut from it.
        let lines: Range<Int>
    }

    private let prepared: PreparedText
    private let layoutWidth: CGFloat
    private let colors: (any TextColorResolving)?
    /// Where the last line ends.
    private let end: Int
    private var paragraph: Paragraph?

    init(_ lines: Range<Int>, of layout: TextLayout, colors: (any TextColorResolving)? = nil) {
        prepared = layout.prepared
        layoutWidth = layout.availableWidth
        end = layout.lines[lines.upperBound - 1].range.upperBound
        self.colors = colors
    }

    /// `line`, whose indices count from `origin` in the text.
    ///
    /// For its carets, leave the line break out: left of a number that ends a right-to-left line, Core Text gives the
    /// break half of the first digit.
    mutating func shape(
        _ line: TextLine, includeStyleIndex: Bool, includeLineBreak: Bool = true
    ) -> (line: CTLine, origin: Int) {
        let hasBiDiUnits =
            prepared.paragraphs.indices.contains(line.paragraphIndex) && prepared.paragraphs[line.paragraphIndex].hasBiDiUnits
        let direction: CTWritingDirection? = hasBiDiUnits ? (line.bidiIsRTL ? .rightToLeft : .leftToRight) : nil
        if line.isTruncated {
            let cut = TextLayoutEngine.truncatedCTLine(
                for: prepared, range: line.range,
                availableWidth: TextLayoutEngine.lineAvailableWidth(for: line, in: prepared, layoutWidth: layoutWidth),
                baseWritingDirection: direction, colors: colors, includeStyleIndex: includeStyleIndex)
            return (cut.line, cut.origin)
        }
        func slice(_ range: Range<Int>) -> NSAttributedString {
            StyledText.attributedSlice(
                of: prepared.text as NSString, range: range, runs: prepared.runs, colors: colors,
                includeStyleIndex: includeStyleIndex, baseWritingDirection: direction)
        }
        var (ctLine, origin): (CTLine, Int)
        if direction == nil || line.range.isEmpty {
            (ctLine, origin) = (CTLineCreateWithAttributedString(slice(line.range)), line.range.lowerBound)
        } else {
            let paragraph = paragraph.flatMap { $0.lines.contains(line.range) ? $0 : nil } ?? shapeParagraph(from: line, slice)
            self.paragraph = paragraph
            origin = paragraph.origin
            let string = prepared.text as NSString
            var last = line.range.upperBound - 1
            while !includeLineBreak, last > line.range.lowerBound, TextLayoutEngine.endsLine(string.character(at: last)) {
                last -= 1
            }
            ctLine = CTTypesetterCreateLine(
                paragraph.typesetter, CFRange(location: line.range.lowerBound - origin, length: last + 1 - line.range.lowerBound))
        }
        if line.isJustified, line.width > 0 {
            ctLine = CTLineCreateJustifiedLine(ctLine, 1.0, Double(line.width)) ?? ctLine
        }
        return (ctLine, origin)
    }

    /// The paragraph of `line`, as far as the lines to shape reach.
    private func shapeParagraph(from line: TextLine, _ slice: (Range<Int>) -> NSAttributedString) -> Paragraph {
        let string = prepared.text as NSString
        let start = Self.contextStart(of: line.range.lowerBound, in: string)
        let lastShaped = max(end, line.range.upperBound)
        let limit = min(string.length, lastShaped + Self.contextLength)
        var reach = line.range.upperBound
        while reach < limit, !TextLayoutEngine.isBiDiParagraphSeparator(string.character(at: reach - 1)) { reach += 1 }
        return Paragraph(
            typesetter: CTTypesetterCreateWithAttributedString(slice(start..<reach)), origin: start,
            lines: line.range.lowerBound..<min(reach, lastShaped))
    }

    /// Where the text begins that decides the order of a line starting at `lineStart`.
    static func contextStart(of lineStart: Int, in string: NSString) -> Int {
        let limit = max(0, lineStart - contextLength)
        var start = lineStart
        while start > limit, !TextLayoutEngine.isBiDiParagraphSeparator(string.character(at: start - 1)) { start -= 1 }
        return start
    }
}
